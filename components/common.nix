# Shared by every node of the test bed: the fixtures, the test CA and its
# trust, and the names that point at the reverse proxy. Each component
# module imports this one.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.testbed;
in
{
  options.testbed = {
    fixtures = lib.mkOption {
      type = lib.types.attrs;
      default = import ../lib/fixtures.nix;
      defaultText = lib.literalExpression "import ./lib/fixtures.nix";
      description = "Users, groups and clients of the test bed.";
    };

    ca = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ../lib/ca.nix { inherit (cfg.fixtures) domain; };
      defaultText = lib.literalExpression "pkgs.callPackage ./lib/ca.nix { }";
      description = "The test CA: ca.crt, server.crt, server.key, truststore.p12.";
    };

    frontAddress = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "192.168.1.3";
      description = ''
        Address of the reverse proxy. Every name in `testbed.fixtures.hosts`
        resolves to it, so browser, app and provider see the same issuer.
      '';
    };

    clients = lib.mkOption {
      type = lib.types.attrsOf lib.types.attrs;
      default = { };
      description = ''
        OIDC clients the provider on this node registers, keyed by client
        id; values as returned by `fixtures.clients`.
      '';
    };

    caEnvironment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      readOnly = true;
      description = "Variables that make OpenSSL, Node and the JVM trust the test CA.";
    };
  };

  config = {
    security.pki.certificateFiles = [ "${cfg.ca}/ca.crt" ];

    networking.extraHosts = lib.mkIf (cfg.frontAddress != null) (
      lib.concatMapStrings (h: "${cfg.frontAddress} ${h}\n") (lib.attrValues cfg.fixtures.hosts)
    );

    testbed.caEnvironment = {
      SSL_CERT_FILE = "/etc/ssl/certs/ca-certificates.crt";
      REQUESTS_CA_BUNDLE = "/etc/ssl/certs/ca-certificates.crt";
      NODE_EXTRA_CA_CERTS = "${cfg.ca}/ca.crt";
      JAVA_TOOL_OPTIONS = "-Djavax.net.ssl.trustStore=${cfg.ca}/truststore.p12 -Djavax.net.ssl.trustStorePassword=changeit -Djavax.net.ssl.trustStoreType=PKCS12";
    };

    environment.variables = {
      inherit (cfg.caEnvironment) NODE_EXTRA_CA_CERTS;
    };

    # Test VMs: no time spent on documentation.
    documentation.enable = lib.mkDefault false;
  };
}
