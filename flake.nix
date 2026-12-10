{
  description = "OpenTofu modules development environment";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.05";

  outputs =
    { nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      tools = with pkgs; [
        awscli2
        git
        nil
        nixfmt
        opentofu
        shellcheck
        statix
        tflint
        tofu-ls
      ];
      requiredTools = [
        "aws"
        "git"
        "nil"
        "nixfmt"
        "shellcheck"
        "statix"
        "tflint"
        "tofu"
        "tofu-ls"
      ];
    in
    {
      devShells.${system}.default = pkgs.mkShell {
        packages = tools;
      };

      checks.${system}.dev-shell-tools =
        pkgs.runCommand "dev-shell-tools"
          {
            nativeBuildInputs = tools;
          }
          ''
            for tool in ${pkgs.lib.escapeShellArgs requiredTools}; do
              command -v "$tool" >/dev/null
            done
            touch "$out"
          '';
    };
}
