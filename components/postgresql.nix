# PostgreSQL for the app under test: one database and one user per entry
# of `testbed.postgresql.databases`, reachable over TCP with a fixed
# password. Override the major version with services.postgresql.package.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.testbed.postgresql;
  sql = lib.concatMapStrings (d: ''
    ALTER ROLE "${d.user}" WITH LOGIN PASSWORD '${d.password}';
  '') cfg.databases;
in
{
  imports = [ ./common.nix ];

  options.testbed.postgresql = {
    enable = lib.mkEnableOption "PostgreSQL for the app under test";
    databases = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = [ ];
      description = "Entries of fixtures.database: { name, user, password }; name and user are the same.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.postgresql = {
      enable = true;
      enableTCPIP = true;
      ensureDatabases = map (d: d.name) cfg.databases;
      ensureUsers = map (d: {
        name = d.user;
        ensureDBOwnership = true;
      }) cfg.databases;
      authentication = ''
        host all all 0.0.0.0/0 scram-sha-256
        host all all ::/0 scram-sha-256
      '';
    };
    systemd.services.testbed-postgresql-passwords = {
      description = "Set the test bed's database passwords";
      after = [ "postgresql-setup.service" ];
      requires = [ "postgresql-setup.service" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = "postgres";
        ExecStart = "${config.services.postgresql.package}/bin/psql -v ON_ERROR_STOP=1 -f ${pkgs.writeText "passwords.sql" sql}";
      };
    };
    networking.firewall.allowedTCPPorts = [ 5432 ];
  };
}
