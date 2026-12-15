# Keycloak as OIDC provider, behind the reverse proxy as
# https://idp.testbed.test/realms/testbed. One realm, imported at start,
# derived from the fixtures and `testbed.clients`: users with passwords
# (fixtures.password), the two groups, and per client the switches of
# fixtures.clients (signing algorithm, PKCE, groups claim plain or full
# path, front- and back-channel logout). The groups mapper sits on each
# client, so no extra scope is needed. Keys for PS256/ES256 are created by
# Keycloak on first use.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.testbed.keycloak;
  inherit (config.testbed) fixtures;
  bool = b: if b then "true" else "false";

  client =
    c:
    {
      clientId = c.id;
      name = c.id;
      enabled = true;
      protocol = "openid-connect";
      publicClient = c.public;
      standardFlowEnabled = true;
      directAccessGrantsEnabled = false;
      inherit (c) redirectUris;
      webOrigins = [ "+" ];
      frontchannelLogout = c.frontchannelLogoutPath != null;
      attributes = {
        "post.logout.redirect.uris" = lib.concatStringsSep "##" c.postLogoutRedirectUris;
        "id.token.signed.response.alg" = c.signing;
        "access.token.signed.response.alg" = c.signing;
        "backchannel.logout.session.required" = "true";
      }
      // lib.optionalAttrs c.pkce { "pkce.code.challenge.method" = "S256"; }
      // lib.optionalAttrs (c.frontchannelLogoutPath != null) {
        "frontchannel.logout.url" = "https://${fixtures.hosts.app}${c.frontchannelLogoutPath}";
      }
      // lib.optionalAttrs (c.backchannelLogoutUrl != null) {
        "backchannel.logout.url" = c.backchannelLogoutUrl;
      };
      protocolMappers = [
        {
          name = "groups";
          protocol = "openid-connect";
          protocolMapper = "oidc-group-membership-mapper";
          config = {
            "full.path" = bool c.groupsFullPath;
            "id.token.claim" = "true";
            "access.token.claim" = "true";
            "userinfo.token.claim" = "true";
            "introspection.token.claim" = "true";
            "claim.name" = "groups";
          };
        }
      ];
    }
    // lib.optionalAttrs (!c.public) { inherit (c) secret; };

  realm = {
    inherit (fixtures.keycloak) realm;
    enabled = true;
    groups = map (name: { inherit name; }) (lib.attrValues fixtures.groups);
    users = lib.mapAttrsToList (username: u: {
      inherit username;
      inherit (u)
        id
        email
        emailVerified
        firstName
        lastName
        ;
      enabled = true;
      credentials = [
        {
          type = "password";
          value = fixtures.password username;
          temporary = false;
        }
      ];
      groups = map (g: "/${g}") u.groups;
      requiredActions = [ ];
    }) fixtures.users;
    clients = map client (lib.attrValues config.testbed.clients);
  };
  realmFile = pkgs.writeText "${fixtures.keycloak.realm}-realm.json" (builtins.toJSON realm);
  # Keycloak wants the import file named <realm>-realm.json, and the module
  # names its tmpfiles rule after the file's base name (a derivation's
  # string context is not allowed in an attribute name). So the module gets
  # a placeholder with the right name from this repository, and the rule
  # then points at the generated realm.
  placeholder = ./keycloak/testbed-realm.json;
  importTarget = "/run/keycloak/data/import/${fixtures.keycloak.realm}-realm.json";
in
{
  imports = [ ./common.nix ];

  options.testbed.keycloak = {
    enable = lib.mkEnableOption "Keycloak as the test bed's OIDC provider";
    port = lib.mkOption {
      type = lib.types.port;
      default = 8080;
      description = "Port Keycloak listens on (plain HTTP, for the proxy).";
    };
    realm = lib.mkOption {
      type = lib.types.attrs;
      readOnly = true;
      description = "The imported realm, for reference in tests.";
    };
  };

  config = lib.mkIf cfg.enable {
    testbed.keycloak.realm = realm;

    services.keycloak = {
      enable = true;
      initialAdminPassword = fixtures.keycloak.adminPassword;
      realmFiles = [ placeholder ];
      database.passwordFile = "${pkgs.writeText "keycloak-db-password" (
        fixtures.notASecret "keycloak-db"
      )}";
      settings = {
        hostname = "https://${fixtures.hosts.idp}";
        http-enabled = true;
        http-host = "0.0.0.0";
        http-port = cfg.port;
        proxy-headers = "xforwarded";
        health-enabled = true;
        truststore-paths = "${config.testbed.ca}/ca.crt";
      };
    };

    systemd.tmpfiles.settings."10-keycloak".${importTarget}."L+".argument = lib.mkForce "${realmFile}";

    assertions = [
      {
        assertion = fixtures.keycloak.realm == "testbed";
        message = "testbed: the Keycloak realm must be named testbed (see placeholder in keycloak.nix)";
      }
    ];

    networking.firewall.allowedTCPPorts = [ cfg.port ];
  };
}
