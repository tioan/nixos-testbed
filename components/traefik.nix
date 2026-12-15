# Traefik as the test bed's reverse proxy: one router per entry of
# `testbed.proxy.routes` on a TLS entry point, with the test CA's server
# certificate. Traefik passes websocket upgrades by itself.
{
  config,
  lib,
  ...
}:
let
  cfg = config.testbed.traefik;
  p = config.testbed.proxy;
  inherit (config.testbed) ca;
  name = host: lib.replaceStrings [ "." ] [ "-" ] host;
in
{
  imports = [ ./proxy.nix ];

  options.testbed.traefik.enable = lib.mkEnableOption "Traefik as the test bed's reverse proxy";

  config = lib.mkIf cfg.enable {
    services.traefik = {
      enable = true;
      staticConfigOptions = {
        entryPoints.websecure = {
          address = ":443";
          # The test network is trusted: keep what a client sends, as a
          # proxy chain would.
          forwardedHeaders.insecure = true;
        };
        log.level = "INFO";
        accessLog = { };
      };
      dynamicConfigOptions = {
        tls.certificates = [
          {
            certFile = "${ca}/server.crt";
            keyFile = "${ca}/server.key";
          }
        ];
        tls.stores.default.defaultCertificate = {
          certFile = "${ca}/server.crt";
          keyFile = "${ca}/server.key";
        };
        http = {
          middlewares.strip-forwarded.headers.customRequestHeaders = {
            X-Forwarded-For = "";
            X-Forwarded-Proto = "";
            X-Forwarded-Host = "";
            X-Forwarded-Port = "";
            X-Forwarded-Server = "";
            X-Real-Ip = "";
          };
          routers = lib.mapAttrs' (
            host: _:
            lib.nameValuePair (name host) {
              rule = "Host(`${host}`)";
              entryPoints = [ "websecure" ];
              service = name host;
              tls = { };
              middlewares = lib.optional (!p.forwardedHeaders) "strip-forwarded";
            }
          ) p.routes;
          services = lib.mapAttrs' (
            host: upstream:
            lib.nameValuePair (name host) {
              loadBalancer.servers = [ { url = upstream; } ];
              loadBalancer.passHostHeader = true;
            }
          ) p.routes;
        };
      };
    };
    networking.firewall.allowedTCPPorts = [ 443 ];
  };
}
