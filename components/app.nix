# The app node: runs the app under test in one of three forms and hands it
# what the test bed knows as `testbed.app.context` (also as TESTBED_*
# environment variables for the package and image forms):
#
#   module   the consumer's own NixOS module (it reads testbed.app.context)
#   package  a package plus a command, run by a generic systemd unit
#   image    an OCI image file (dockerTools.pullImage or buildImage), run
#            with podman on the host network
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.testbed.app;
  inherit (config.testbed) fixtures;
  ctx = cfg.context;

  baseEnv = {
    TESTBED_APP_URL = ctx.url;
    TESTBED_APP_PORT = toString cfg.port;
    TESTBED_IDP = cfg.idp;
    TESTBED_OIDC_ISSUER = ctx.oidc.issuer;
    TESTBED_OIDC_CLIENT_ID = ctx.oidc.clientId;
    TESTBED_OIDC_CLIENT_SECRET = ctx.oidc.clientSecret;
    TESTBED_OIDC_PUBLIC_CLIENT_ID = ctx.oidc.publicClientId;
    TESTBED_OIDC_REDIRECT_URI = ctx.oidc.redirectUri;
    TESTBED_OIDC_SCOPES = ctx.oidc.scopes;
    TESTBED_ALLOWED_GROUPS = lib.concatStringsSep "," ctx.allowedGroups;
  }
  // lib.optionalAttrs (ctx.db != null) {
    TESTBED_DB_TYPE = ctx.db.type;
    TESTBED_DB_HOST = ctx.db.host;
    TESTBED_DB_PORT = toString ctx.db.port;
    TESTBED_DB_NAME = ctx.db.name;
    TESTBED_DB_USER = ctx.db.user;
    TESTBED_DB_PASSWORD = ctx.db.password;
    TESTBED_DB_URL = ctx.db.url;
  }
  // lib.optionalAttrs (ctx.smtp != null) {
    TESTBED_SMTP_HOST = ctx.smtp.host;
    TESTBED_SMTP_PORT = toString ctx.smtp.port;
  }
  // config.testbed.caEnvironment;

  env = baseEnv // cfg.environment;
in
{
  imports = [ ./common.nix ];

  options.testbed.app = {
    enable = lib.mkEnableOption "the app under test";
    name = lib.mkOption {
      type = lib.types.strMatching "[a-z][a-z0-9-]*";
      description = "Name of the app; names its clients and its database.";
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 8000;
      description = "Port the app listens on (plain HTTP, for the proxy).";
    };
    idp = lib.mkOption {
      type = lib.types.enum [
        "pocket-id"
        "keycloak"
      ];
      description = "Which provider this combination uses.";
    };
    db = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.enum [
          "postgresql"
          "mariadb"
        ]
      );
      default = null;
      description = "Which database server this combination uses, if any.";
    };
    smtp = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Whether Mailpit runs on the extras node.";
    };
    client = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      description = "Per-client switches, see fixtures.clients.";
    };
    allowedGroups = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = lib.attrValues fixtures.groups;
      description = "Groups the app lets in (informational for the app).";
    };
    package = lib.mkOption {
      type = lib.types.nullOr lib.types.package;
      default = null;
      description = "Package form: the app's package.";
    };
    command = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Package form: the command line that starts the app.";
    };
    image = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.submodule {
          options = {
            imageFile = lib.mkOption {
              type = lib.types.package;
              description = "Image archive, e.g. from dockerTools.pullImage (fetched at build time).";
            };
            image = lib.mkOption {
              type = lib.types.str;
              description = "Image name and tag inside the archive.";
            };
            extraOptions = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
            };
          };
        }
      );
      default = null;
      description = "Image form: the OCI image to run.";
    };
    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Extra environment for the package and image forms.";
    };
    context = lib.mkOption {
      type = lib.types.attrs;
      readOnly = true;
      description = "What the app needs to know: OIDC, database, SMTP, URL.";
    };
  };

  config = lib.mkIf cfg.enable (
    lib.mkMerge [
      {
        testbed.app.context =
          let
            clients = fixtures.clients cfg.name cfg.client;
            dbf = fixtures.database cfg.name;
          in
          {
            url = "https://${fixtures.hosts.app}";
            inherit (cfg) allowedGroups;
            oidc = {
              issuer =
                if cfg.idp == "keycloak" then
                  "https://${fixtures.hosts.idp}/realms/${fixtures.keycloak.realm}"
                else
                  "https://${fixtures.hosts.idp}";
              discovery = "${ctx.oidc.issuer}/.well-known/openid-configuration";
              clientId = clients.confidential.id;
              clientSecret = clients.confidential.secret;
              publicClientId = clients.public.id;
              redirectUri = lib.head clients.confidential.redirectUris;
              scopes = if cfg.idp == "keycloak" then "openid profile email" else "openid profile email groups";
              inherit clients;
            };
            db =
              if cfg.db == null then
                null
              else
                dbf
                // rec {
                  type = cfg.db;
                  host = "db";
                  port = if cfg.db == "postgresql" then 5432 else 3306;
                  url =
                    if cfg.db == "postgresql" then
                      "postgresql://${dbf.user}:${dbf.password}@${host}:${toString port}/${dbf.name}"
                    else
                      "mysql://${dbf.user}:${dbf.password}@${host}:${toString port}/${dbf.name}";
                };
            smtp =
              if cfg.smtp then
                {
                  host = "extras";
                  port = 1025;
                }
              else
                null;
          };
        networking.firewall.allowedTCPPorts = [ cfg.port ];
      }

      (lib.mkIf (cfg.package != null) {
        systemd.services.testbed-app = {
          description = "App under test (${cfg.name})";
          wantedBy = [ "multi-user.target" ];
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          environment = env;
          path = [ cfg.package ];
          serviceConfig = {
            ExecStart = cfg.command;
            DynamicUser = true;
            StateDirectory = "testbed-app";
            WorkingDirectory = "/var/lib/testbed-app";
            Restart = "on-failure";
            RestartSec = 2;
          };
          # Databases on another node may still be starting.
          startLimitIntervalSec = 0;
        };
      })

      (lib.mkIf (cfg.image != null) {
        virtualisation.podman.enable = true;
        virtualisation.oci-containers = {
          backend = "podman";
          containers.testbed-app = {
            inherit (cfg.image) image imageFile;
            # Inside the container only the test CA is trusted (offline anyway).
            environment = env // {
              SSL_CERT_FILE = "${config.testbed.ca}/ca.crt";
              REQUESTS_CA_BUNDLE = "${config.testbed.ca}/ca.crt";
            };
            extraOptions = [ "--network=host" ] ++ cfg.image.extraOptions;
            volumes = [ "${config.testbed.ca}:${config.testbed.ca}:ro" ];
          };
        };
      })
    ]
  );
}
