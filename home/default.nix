{ config, lib, pkgs, ... }:
{
  imports = [
    ./base.nix
    ./backup
    ./ctf.nix
    ./dev
    ./media.nix
    ./profiles
  ];
}
