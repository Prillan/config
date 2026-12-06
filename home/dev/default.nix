{ config, lib, pkgs, ... }:
with lib;
let
  cfg = config.dev;
in
{
  options.dev = {
    treesitGrammars = mkOption {
      description = ''
        tree-sitter languages to build into Emacs, e.g. "python". Each entry
        must name a `pkgs.tree-sitter.builtGrammars.tree-sitter-<lang>'.
        Collected across modules, so a language profile can declare the
        grammars its `*-ts-mode' needs.
      '';
      type = types.listOf types.str;
      default = [ ];
    };
    githubUser = mkOption {
      description = "GitHub username, used for `github.user` and forge/ghub token lookups";
      type = types.str;
      default = "Prillan";
    };

    dotEmacs = mkOption {
      description = "submodule example";
      type = types.submodule {
        options = {
          extraLines = mkOption {
            description = "extra lines to put in .emacs";
            type = types.lines;
            default = "";
          };
        };
      };
      default = { };
    };
  };

  config = {
    programs.jq.enable = true;

    # Languages dotfiles/emacs.el remaps to *-ts-mode unconditionally.
    # Language-gated modes add their own in home/profiles/dev/langs.
    dev.treesitGrammars = [ "bash" "css" "javascript" "json" "yaml" ];

    home.packages = [
      pkgs.binutils
      pkgs.gh
      pkgs.git-crypt
      pkgs.hyperfine
      # pkgs.kcat # uncomment when fixed upstream
      pkgs.ncdu
      pkgs.redis
    ];

    home.file.".emacs".text =
      let
        base = builtins.readFile ../../dotfiles/emacs.el;
        extra = cfg.dotEmacs.extraLines;
      in
      ''
        ${base}
        ;; Begin lines from dev.dotEmacs.extraLines ;;
        ${extra}
        ;; End lines from dev.dotEmacs.extraLines   ;;

        ;; Supposedly has to be at the end of the file
        (use-package envrc
          :hook (after-init . envrc-global-mode))
      '';

    dev.dotEmacs.extraLines = ''
      (setq +forge/gh-executable "${pkgs.gh}/bin/gh")
    '';

    programs.emacs = {
      enable = true;
      package = mkDefault pkgs.emacs-unstable-nox;
      extraPackages = epkgs: [
        # Auto-complete
        epkgs.flycheck

        # Searching
        epkgs.ag

        # Navigation
        epkgs.multiple-cursors

        # Git
        epkgs.magit
        epkgs.magit-todos
        epkgs.forge

        # Projects
        epkgs.envrc
        epkgs.projectile
        epkgs.projectile-ripgrep

        # Tree-sitter grammars, collected from dev.treesitGrammars
        (epkgs.treesit-grammars.with-grammars (
          g: map (lang: g."tree-sitter-${lang}") (unique cfg.treesitGrammars)
        ))

        # Themes
        epkgs.catppuccin-theme

        # Other
        epkgs.browse-at-remote
        epkgs.dap-mode
        epkgs.dtrt-indent
        epkgs.edit-server
        epkgs.consult
        epkgs.embark
        epkgs.embark-consult
        epkgs.general
        epkgs.marginalia
        epkgs.no-littering
        epkgs.orderless
        epkgs.vertico
        epkgs.po-mode
        epkgs.rainbow-delimiters
        epkgs.restclient
        epkgs.ripgrep
        epkgs.string-inflection
      ];
    };

    programs.direnv = {
      enable = true;
      enableZshIntegration = true;
      nix-direnv.enable = true;
    };
    xdg.configFile."direnv/lib/layout-uv.sh".source = pkgs.writeScript "layout-uv.sh" ''
      # From https://github.com/direnv/direnv/wiki/Python#uv
      layout_uv() {
        if [[ -d ".venv" ]]; then
          VIRTUAL_ENV="$(pwd)/.venv"
        fi

        if [[ -z $VIRTUAL_ENV || ! -d $VIRTUAL_ENV ]]; then
          if [[ ! -f "pyproject.toml" ]]; then
            log_status "No uv project exists. Executing \`uv init\` to create one."
            ${pkgs.uv}/bin/uv init --no-readme
            rm main.py
            ${pkgs.uv}/bin/uv venv
          else
            uv sync
          fi
          VIRTUAL_ENV="$(pwd)/.venv"
        fi

        PATH_add ${pkgs.uv}/bin
        if [ -d ".venv/bin" ]; then
          PATH_add .venv/bin
        elif [ -d ".venv/Scripts" ]; then
          PATH_add .venv/Scripts
        fi
        export UV_ACTIVE=1 # or VENV_ACTIVE=1
        export VIRTUAL_ENV
      }
    '';

    programs.git = {
      enable = true;
      ignores = import ./gitignores.nix;
      settings.user.email = "rasmus@precenth.eu";
      settings.user.name = "Rasmus Précenth";
      settings.github.user = cfg.githubUser;
      signing = {
        key = "6A3950D91C1FA0F728D115E73E4C7B34D80F07F7";
        signByDefault = true;
      };
    };

    services.emacs.enable = true;
    services.emacs.socketActivation.enable = true;
    systemd.user.services.emacs.Service.Environment = "XMODIFIERS=";
    systemd.user.services.emacs.Service.Type = lib.mkForce "simple";
  };
}
