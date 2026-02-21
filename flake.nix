{
  description = "MikroTik SSH onboarding tool";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }: let
    system = "x86_64-linux";
    pkgs = nixpkgs.legacyPackages.${system};
  in {
    apps.${system}.default = {
      type = "app";
      program = "${self.packages.${system}.mikrotik-onboard}/bin/mikrotik-onboard";
    };

    packages.${system}.mikrotik-onboard = pkgs.writeShellApplication {
      name = "mikrotik-onboard";
      runtimeInputs = with pkgs; [
        iproute2
        openssh
        sshpass
        mactelnet
        coreutils
        gnugrep
        gawk
      ];
      text = builtins.readFile ./onboard.sh;
    };
  };
}
