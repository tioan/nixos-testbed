# The one source of the test bed's users, groups and clients. The Keycloak
# realm, the Pocket ID seed and the app's environment are all derived from
# this attrset; nothing here is a secret (every value says so).
let
  domain = "testbed.test";
  notASecret = name: "testbed-not-a-secret-${name}";
in
{
  inherit domain notASecret;

  hosts = {
    idp = "idp.${domain}";
    app = "app.${domain}";
  };

  groups = {
    admins = "testbed-admins";
    viewers = "testbed-viewers";
  };

  # The fixed ids keep Pocket ID's `sub` claim the same in every run.
  users = {
    alice = {
      id = "a11ce000-0000-4000-8000-000000000001";
      firstName = "Alice";
      lastName = "Admin";
      email = "alice@${domain}";
      emailVerified = true;
      groups = [ "testbed-admins" ];
    };
    bob = {
      id = "b0b00000-0000-4000-8000-000000000002";
      firstName = "Bob";
      lastName = "Viewer";
      email = "bob@${domain}";
      emailVerified = true;
      groups = [ "testbed-viewers" ];
    };
    # In no group: an app that requires one of the test bed's groups must
    # refuse her (Pocket ID refuses her already for group-restricted clients).
    carol = {
      id = "ca201000-0000-4000-8000-000000000003";
      firstName = "Carol";
      lastName = "Nogroup";
      email = "carol@${domain}";
      emailVerified = true;
      groups = [ ];
    };
    dave = {
      id = "da7e0000-0000-4000-8000-000000000004";
      firstName = "Dave";
      lastName = "Unverified";
      email = "dave@${domain}";
      emailVerified = false;
      groups = [ "testbed-viewers" ];
    };
    # Non-ASCII name and a `+` in the address.
    erin = {
      id = "e2100000-0000-4000-8000-000000000005";
      firstName = "Érin";
      lastName = "Ñúñez-Øster";
      email = "erin+testbed@${domain}";
      emailVerified = true;
      groups = [ "testbed-viewers" ];
    };
  };

  # Every user's password at Keycloak (Pocket ID has none: passkeys and
  # one-time login codes).
  password = user: notASecret "password-${user}";

  # One confidential and one public client per app. `options` are the
  # per-client switches; Pocket ID honours the ones it has (PKCE, groups
  # restriction, logout URLs), Keycloak all of them.
  clients =
    app: options:
    let
      o = {
        signing = "RS256"; # RS256, PS256 or ES256 (Keycloak)
        pkce = true; # PKCE required
        groupsFullPath = false; # groups claim "/testbed-admins" instead of "testbed-admins" (Keycloak)
        groupRestricted = true; # Pocket ID: only the test bed's groups may log in
        redirectPaths = [ "/callback" ];
        postLogoutPaths = [ "/" ];
        frontchannelLogoutPath = null; # e.g. "/frontchannel-logout"
        backchannelLogoutUrl = null; # e.g. "http://app:8000/backchannel-logout"
      }
      // options;
      base = "https://app.${domain}";
    in
    {
      confidential = o // {
        id = "${app}-confidential";
        secret = notASecret "client-${app}";
        public = false;
        redirectUris = map (p: base + p) o.redirectPaths;
        postLogoutRedirectUris = map (p: base + p) o.postLogoutPaths;
      };
      public = o // {
        id = "${app}-public";
        secret = null;
        public = true;
        pkce = true;
        redirectUris = map (p: base + p) o.redirectPaths;
        postLogoutRedirectUris = map (p: base + p) o.postLogoutPaths;
      };
    };

  pocketId = {
    # STATIC_API_KEY: the seed and the test script act as admin with it.
    apiKey = notASecret "pocket-id-api-key";
    encryptionKey = notASecret "pocket-id-encryption-key-32bytes";
  };

  keycloak = {
    realm = "testbed";
    adminPassword = notASecret "keycloak-admin";
  };

  database = app: {
    name = app;
    user = app;
    password = notASecret "db-${app}";
  };
}
