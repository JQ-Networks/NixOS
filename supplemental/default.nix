{ config, pkgs, lib, ... }: {
  imports = [
    ./nftables
    ./ngtun
    ./bird2
    ./paas
    ./rename-interfaces
  ];
}
