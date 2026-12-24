{
  description = "Home Manager configuration of bbarker";

  inputs = {
    # Specify the source of Home Manager and Nixpkgs.
    nixpkgs.url = "github:nixos/nixpkgs/nixos-NIX_VERSION_PLACEHOLDER";
    home-manager = {
      # url = "github:nix-community/home-manager";
      url = "github:nix-community/home-manager/release-NIX_VERSION_PLACEHOLDER";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    claude-code.url = "github:sadjow/claude-code-nix";
    codex-cli-nix.url = "github:sadjow/codex-cli-nix";
    # Source of Antigravity (agy) and T3 Code. No nixpkgs "follows": it keeps its own pin.
    llm-agents.url = "github:numtide/llm-agents.nix";
    unison-lang = {
      url = "github:ceedubs/unison-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # nixGL for GPU support on non-NixOS systems (Pop!_OS, Ubuntu, etc.)
    # nixGL overrides nvidia_x11 with `kernel = null`, which nixpkgs 26.05
    # refuses, so it keeps the last release it builds with; a wrapper that
    # loads the host's driver needs nothing from our pin.
    nixpkgs-nixgl.url = "github:nixos/nixpkgs/nixos-25.05";
    nixgl = {
      url = "github:nix-community/nixGL";
      inputs.nixpkgs.follows = "nixpkgs-nixgl";
    };
  };

  outputs = { nixpkgs, home-manager, claude-code, codex-cli-nix, llm-agents, unison-lang, nixgl, nixpkgs-nixgl, ... }:
    let
      system = "SYSTEM_PLACEHOLDER";
      isLinux = builtins.match ".*linux.*" system != null;
      isImpure = builtins.hasAttr "currentTime" builtins;

      pkgs = import nixpkgs {
        inherit system;
        overlays = [
          claude-code.overlays.default
          codex-cli-nix.overlays.default
          (final: prev: {
            antigravity-cli =
              llm-agents.packages.${final.stdenv.hostPlatform.system}.antigravity-cli;
            # Built with the public T3 Connect settings, which nixpkgs omits.
            # No bundled agents: it uses the ones on the user's PATH.
            t3code-connect =
              llm-agents.packages.${final.stdenv.hostPlatform.system}.t3code.override {
                providerPackages = [ ];
              };
          })
          # Its tree-sitter override passes `extraGrammars`, which nixpkgs 26.05
          # removed; only unison-ucm is used from it.
          (final: prev: builtins.removeAttrs (unison-lang.overlay final prev) [ "tree-sitter" ])
          (final: prev: {
            unison-ucm = prev.unison-ucm.overrideAttrs (old: rec {
              version = "2.0.2";
              # unison-nix's check greps `ucm version` for "unison version:",
              # which 2.0 prints as "ucm version:".
              installCheckPhase = ''
                export XDG_DATA_HOME="$TMP/.local/share"
                $out/bin/ucm version | grep -qE '(unison|ucm) version: release/${version}' || \
                  { echo 1>&2 'ERROR: ucm is not the expected version or does not function properly'; exit 1; }
                echo 'ls' | PATH="" $out/bin/ucm --codebase-create $TMP > /dev/null || \
                  { echo 1>&2 'ERROR: could not run ls on a fresh ucm codebase'; exit 1; }
              '';
              src = let
                platform = {
                  aarch64-darwin = { sys = "macos-arm64"; hash = "sha256-tBIWTybCuukYensixP4wko5ZBhdXFWLTK5Spa1DPKe4="; };
                  x86_64-darwin = { sys = "macos-x64"; hash = "sha256-G/OZU3S0v0pT0oEGE3Ll9uobyBznTYlqNnRUpj3oEXQ="; };
                  x86_64-linux = { sys = "linux-x64"; hash = "sha256-+6xitO85OKNfGOddavJUiDboln7FyRzd8FAvlYFoI/4="; };
                  aarch64-linux = { sys = "linux-arm64"; hash = "sha256-HuWIP9UjTW51LIBfQ1XWd5wlndDfDDOhCH7kFFlRKtQ="; };
                }.${final.stdenv.hostPlatform.system};
              in final.fetchurl {
                url = "https://github.com/unisonweb/unison/releases/download/release/${version}/ucm-${platform.sys}.tar.gz";
                inherit (platform) hash;
              };
            });
          })
        ] ++ (if (isLinux && isImpure) then [
          (final: prev: {
            nixgl = import "${nixgl}/default.nix" {
              pkgs = import nixpkgs-nixgl { inherit system; config.allowUnfree = true; };
              enable32bits = system == "x86_64-linux";
              enableIntelX86Extensions = system == "x86_64-linux";
            };
          })
        ] else []);
        config.allowUnfree = true;
      };
    # ai-sh = pkgs.rustPlatform.buildRustPackage rec {
    #   pname = "ai-sh";
    #   version = "0.1.3";

    #   src = pkgs.fetchFromGitHub {
    #     owner = "abhayvishwakarma";
    #     repo = "ai-shell";
    #     rev = "v${version}";
    #     sha256 = "sha256-3ZdNwXNFqgFMSrGRqQOXXcNNmwmKzRJFjHwRGVnXyZY=";
    #   };

    #   cargoSha256 = "sha256-nnOUKUJZgTXQKlNMmMnXxZKkANLRXwzVWKzKZPwxsxc=";

    nativeBuildInputs = [ pkgs.pkg-config ];
    #   buildInputs = [ pkgs.openssl ];

    #   # If there are any features you want to enable, add them here
    #   # cargoFeatures = [ "some-feature" ];

    #   meta = with pkgs.lib; {
    #     description = "A CLI tool to generate shell commands using AI";
    #     homepage = "https://github.com/abhayvishwakarma/ai-shell";
    #     license = licenses.mit;
    #   };
    # };

    in {
      homeConfigurations."bbarker" = home-manager.lib.homeManagerConfiguration {
        inherit pkgs;

        # Specify your home configuration modules here, for example,
        # the path to your home.nix.
        modules = [ ./home.nix ];

        # nixGL is available via pkgs overlay when on Linux+impure
        # extraSpecialArgs = { };
      };
    };
}
