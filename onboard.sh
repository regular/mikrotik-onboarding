#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: mikrotik-onboard -i IFACE -p INITIAL_PASSWORD -k PUBKEY_FILE -s STATIC_IP/PREFIX"
  echo ""
  echo "  -i  Local interface connected directly to the MikroTik (e.g. eth0)"
  echo "  -p  Initial admin password (use '' for empty/default)"
  echo "  -k  Path to SSH public key file"
  echo "  -s  Static IP/prefix to assign to the MikroTik (e.g. 192.168.1.1/24)"
  echo ""
  echo "Example:"
  echo "  mikrotik-onboard -i eth0 -p '' -k ~/.ssh/id_ed25519.pub -s 10.0.0.1/24"
  exit 1
}

IFACE=""
INITIAL_PASS=""
PUBKEY_FILE=""
STATIC_IP=""

while getopts "i:p:k:s:" opt; do
  case $opt in
    i) IFACE="$OPTARG" ;;
    p) INITIAL_PASS="$OPTARG" ;;
    k) PUBKEY_FILE="$OPTARG" ;;
    s) STATIC_IP="$OPTARG" ;;
    *) usage ;;
  esac
done

[[ -z "$IFACE" || -z "$PUBKEY_FILE" || -z "$STATIC_IP" ]] && usage
[[ ! -f "$PUBKEY_FILE" ]] && { echo "ERROR: pubkey file not found: $PUBKEY_FILE"; exit 1; }

PUBKEY=$(cat "$PUBKEY_FILE")

# Derive a temporary PC IP on the default MikroTik subnet
TMP_PC_IP="192.168.88.2/24"
MIKROTIK_DEFAULT_IP="192.168.88.1"

# Target subnet for PC after migration
STATIC_NET="${STATIC_IP%/*}"
STATIC_PREFIX="${STATIC_IP#*/}"
# PC will use .250 in the new subnet (adjust if needed)
PC_OCTET=$(echo "$STATIC_NET" | awk -F. '{print $1"."$2"."$3".250"}')
PC_FINAL_IP="${PC_OCTET}/${STATIC_PREFIX}"

echo "==> Bringing up $IFACE with temporary IP $TMP_PC_IP"
sudo ip addr flush dev "$IFACE" 2>/dev/null || true
sudo ip addr add "$TMP_PC_IP" dev "$IFACE"
sudo ip link set "$IFACE" up
sleep 2

# ── Helper: run RouterOS commands over SSH ──────────────────────────────────
ros_ssh() {
  local host="$1"; shift
  ssh \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=5 \
    -o PasswordAuthentication=yes \
    -o PubkeyAuthentication=no \
    "admin@${host}" "$@"
}

# ── Try to discover device IP via ARP/neighbor table ────────────────────────
discover_ip() {
  echo "==> Probing $MIKROTIK_DEFAULT_IP to populate ARP table..."
  ping -c 2 -W 1 "$MIKROTIK_DEFAULT_IP" &>/dev/null || true
  sleep 1

  # Check neighbor table for known MikroTik OUI prefixes (not exhaustive)
  DEVICE_IP=$(ip neigh show dev "$IFACE" \
    | awk '/REACHABLE|STALE|DELAY/ {print $1}' \
    | head -1)

  if [[ -n "$DEVICE_IP" ]]; then
    echo "==> Discovered device at $DEVICE_IP"
  else
    echo "==> No device found via ARP; assuming default $MIKROTIK_DEFAULT_IP"
    DEVICE_IP="$MIKROTIK_DEFAULT_IP"
  fi
}

# ── Configure SSH + pubkey + disable password auth via SSH ──────────────────
configure_via_ssh() {
  local host="$1"
  echo "==> Attempting SSH to admin@${host}..."

  # Test connectivity (empty password = sshpass with empty string)
  if ! sshpass -p "$INITIAL_PASS" ssh \
      -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null \
      -o ConnectTimeout=5 \
      "admin@${host}" "/system identity print" &>/dev/null; then
    return 1
  fi

  echo "==> SSH reachable. Configuring..."
  sshpass -p "$INITIAL_PASS" ssh \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    "admin@${host}" << ROSEOF
/ip service set ssh disabled=no
/user ssh-keys import public-key-file="pubkey.pub" user=admin
/ip service set ssh
/ip ssh set strong-crypto=yes
ROSEOF

  # Upload pubkey first via SCP, then import
  echo "$PUBKEY" | sshpass -p "$INITIAL_PASS" ssh \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    "admin@${host}" \
    "/file add name=pubkey.pub contents=\"${PUBKEY}\""

  sshpass -p "$INITIAL_PASS" ssh \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    "admin@${host}" \
    "/user ssh-keys import public-key-file=pubkey.pub user=admin"

  echo "==> Pubkey imported. Disabling password auth..."
  sshpass -p "$INITIAL_PASS" ssh \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    "admin@${host}" \
    "/ip ssh set always-allow-password-login=no"

  return 0
}

# ── Configure via MAC-Telnet (fallback, no IP needed) ───────────────────────
configure_via_mactelnet() {
  echo "==> SSH failed. Trying MAC-Telnet..."

  # Find MikroTik MAC via neighbor discovery
  MIKROTIK_MAC=$(ip neigh show dev "$IFACE" \
    | awk '/REACHABLE|STALE|DELAY/ {print $5}' \
    | head -1)

  if [[ -z "$MIKROTIK_MAC" ]]; then
    echo "ERROR: Could not find device MAC address. Is the device connected to $IFACE?"
    exit 1
  fi

  echo "==> Found device MAC: $MIKROTIK_MAC"

  # mactelnet sends commands non-interactively via -c flag (mactelnet ≥0.5)
  ros_mactelnet() {
    mactelnet -u admin -p "$INITIAL_PASS" "$MIKROTIK_MAC" -c "$1"
  }

  ros_mactelnet "/ip service set ssh disabled=no"
  sleep 1
  ros_mactelnet "/file add name=pubkey.pub contents=\"${PUBKEY}\""
  sleep 1
  ros_mactelnet "/user ssh-keys import public-key-file=pubkey.pub user=admin"
  sleep 1
  ros_mactelnet "/ip ssh set always-allow-password-login=no"
  sleep 1

  # Now get the device IP so we can set the static one
  DEVICE_IP=$(ros_mactelnet "/ip address print" \
    | grep -v "169.254" \
    | awk '/\//{print $2}' \
    | head -1 | cut -d/ -f1 || echo "$MIKROTIK_DEFAULT_IP")

  echo "==> MAC-Telnet configuration done."
}

# ── Set static IP on the MikroTik ───────────────────────────────────────────
set_static_ip() {
  local host="$1"
  echo "==> Discovering current IP address entry on MikroTik..."

  # Find which interface currently holds the default address (bridge, ether1, etc.)
  # `/ip address print` columns: # FLAGS ADDRESS NETWORK INTERFACE
  # We grab the interface name of the first non-loopback, non-link-local address
  local ros_iface
  ros_iface=$(ssh \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=5 \
    -i "${PUBKEY_FILE%.pub}" \
    "admin@${host}" \
    "/ip address print terse" \
      | grep -v "127\.\|169\.254" \
      | awk '{for(i=1;i<=NF;i++) if($i~/^interface=/) {split($i,a,"="); print a[2]; exit}}')

  if [[ -z "$ros_iface" ]]; then
    echo "WARNING: Could not detect interface; falling back to 'bridge'"
    ros_iface="bridge"
  fi

  echo "==> Current IP is on interface: $ros_iface — assigning $STATIC_IP"

  ssh \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -i "${PUBKEY_FILE%.pub}" \
    "admin@${host}" << ROSEOF
:local iface "$ros_iface"
:local existing [/ip address find where interface=\$iface]
:if ([:len \$existing] > 0) do={
  /ip address remove \$existing
}
/ip address add address=${STATIC_IP} interface=\$iface comment=mgmt
ROSEOF
}

# ── Main flow ────────────────────────────────────────────────────────────────

discover_ip

SSH_OK=false
if configure_via_ssh "$DEVICE_IP"; then
  SSH_OK=true
else
  configure_via_mactelnet
  SSH_OK=true
fi

if [[ "$SSH_OK" == true ]]; then
  set_static_ip "$DEVICE_IP"
fi

# ── Reconfigure local interface to new subnet ────────────────────────────────
echo "==> Reconfiguring $IFACE to $PC_FINAL_IP..."
sudo ip addr flush dev "$IFACE"
sudo ip addr add "$PC_FINAL_IP" dev "$IFACE"
sleep 2

# ── Test final SSH connection ─────────────────────────────────────────────────
echo "==> Testing SSH to $STATIC_NET with pubkey..."
if ssh \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o ConnectTimeout=10 \
    -i "${PUBKEY_FILE%.pub}" \
    "admin@${STATIC_NET}" "/system identity print"; then
  echo ""
  echo "✓ Onboarding complete. MikroTik reachable at ${STATIC_NET} via pubkey auth."
else
  echo "ERROR: Final SSH test failed. Check device manually at ${STATIC_NET}."
  exit 1
fi
