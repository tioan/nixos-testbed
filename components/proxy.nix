# Options shared by the reverse proxies (nginx.nix, traefik.nix): which
# name goes where, and the switches a test can turn.
{ lib, ... }:
{
  imports = [ ./common.nix ];

  options.testbed.proxy = {
    routes = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        "idp.testbed.test" = "http://idp:1411";
        "app.testbed.test" = "http://app:8000";
      };
      description = "Upstream URL per host name, served over HTTPS with the test CA.";
    };
    forwardedHeaders = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Send X-Forwarded-Proto/Host/For upstream. Off: the proxy strips
        them, to test an app that must not depend on them.
      '';
    };
    websockets = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Pass websocket upgrades through.";
    };
  };
}
