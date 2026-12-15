# Pocket ID as OIDC provider, behind the reverse proxy as
# https://idp.testbed.test. The static API key (fixtures.pocketId.apiKey)
# makes the seed unit and the test script admin; the seed creates the
# fixture users, groups and the clients in `testbed.clients`.
#
# Logins: Pocket ID has no passwords. The test script mints a one-time
# login code through the admin API (POST /api/users/<id>/one-time-access-token)
# and the browser opens /lc/<code>; Chromium can also register and use a
# passkey on a CDP virtual authenticator.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.testbed.pocket-id;
  inherit (config.testbed) fixtures;
  seed = pkgs.writeText "pocket-id-seed.json" (
    builtins.toJSON {
      inherit (fixtures) users groups;
      clients = lib.attrValues config.testbed.clients;
    }
  );
in
{
  imports = [ ./common.nix ];

  options.testbed.pocket-id = {
    enable = lib.mkEnableOption "Pocket ID as the test bed's OIDC provider";
    port = lib.mkOption {
      type = lib.types.port;
      default = 1411;
      description = "Port Pocket ID listens on (plain HTTP, for the proxy).";
    };
  };

  config = lib.mkIf cfg.enable {
    services.pocket-id = {
      enable = true;
      settings = {
        APP_URL = "https://${fixtures.hosts.idp}";
        HOST = "0.0.0.0";
        PORT = toString cfg.port;
        TRUST_PROXY = true;
        ANALYTICS_DISABLED = true;
      };
      credentials = {
        STATIC_API_KEY = pkgs.writeText "pocket-id-api-key" fixtures.pocketId.apiKey;
        ENCRYPTION_KEY = pkgs.writeText "pocket-id-encryption-key" fixtures.pocketId.encryptionKey;
      };
    };

    networking.firewall.allowedTCPPorts = [ cfg.port ];

    systemd.services.testbed-pocket-id-seed = {
      description = "Seed Pocket ID with the test bed's fixtures";
      after = [ "pocket-id.service" ];
      requires = [ "pocket-id.service" ];
      wantedBy = [ "multi-user.target" ];
      environment = {
        POCKET_ID_URL = "http://127.0.0.1:${toString cfg.port}";
        POCKET_ID_API_KEY = fixtures.pocketId.apiKey;
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.python3.interpreter} ${../helper/seed_pocket_id.py} ${seed}";
      };
    };
  };
}
