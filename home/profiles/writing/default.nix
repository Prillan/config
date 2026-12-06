{ lib, config, pkgs, ... }:
with builtins;
with lib;
let cfg = config.profiles.writing;
in
{
  options.profiles.writing = {
    enable = mkEnableOption "writing with LaTeX etc.";
  };

  config = mkIf cfg.enable {
    home.packages = [
      (pkgs.texliveMedium.withPackages (ps: [ ps.collection-langeuropean ]))
    ];
    programs.emacs.extraPackages = epkgs: [
      # Latex
      epkgs.auctex
    ];
  };
}
