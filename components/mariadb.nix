# MariaDB for the app under test: one database and one user per entry of
# `testbed.mariadb.databases`, reachable over TCP with a fixed password.
# Override the version with services.mysql.package.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.testbed.mariadb;
  sql = lib.concatMapStrings (d: ''
    CREATE DATABASE IF NOT EXISTS `${d.name}`;
    CREATE USER IF NOT EXISTS '${d.user}'@'%' IDENTIFIED BY '${d.password}';
    ALTER USER '${d.user}'@'%' IDENTIFIED BY '${d.password}';
    GRANT ALL PRIVILEGES ON `${d.name}`.* TO '${d.user}'@'%';
  '') cfg.databases;
in
{
  imports = [ ./common.nix ];

  options.testbed.mariadb = {
    enable = lib.mkEnableOption "MariaDB for the app under test";
    databases = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = [ ];
      description = "Entries of fixtures.database: { name, user, password }.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.mysql = {
      enable = true;
      package = lib.mkDefault pkgs.mariadb;
      settings.mysqld.bind-address = "0.0.0.0";
    };
    systemd.services.testbed-mariadb-users = {
      description = "Create the test bed's databases and users";
      after = [ "mysql.service" ];
      requires = [ "mysql.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.bash}/bin/bash -c '${config.services.mysql.package}/bin/mariadb < ${pkgs.writeText "users.sql" sql}'";
      };
    };
    networking.firewall.allowedTCPPorts = [ 3306 ];
  };
}
