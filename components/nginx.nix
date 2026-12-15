# nginx as the test bed's reverse proxy: one TLS virtual host per entry of
# `testbed.proxy.routes`, all with the test CA's server certificate.
{
  config,
  lib,
  ...
}:
let
  cfg = config.testbed.nginx;
  p = config.testbed.proxy;
  inherit (config.testbed) ca;
in
{
  imports = [ ./proxy.nix ];

  options.testbed.nginx.enable = lib.mkEnableOption "nginx as the test bed's reverse proxy";

  config = lib.mkIf cfg.enable {
    services.nginx = {
      enable = true;
      recommendedTlsSettings = true;
      # Large enough for the providers' cookies and JWT-carrying redirects.
      appendHttpConfig = ''
        proxy_buffer_size 16k;
        proxy_buffers 8 16k;
        large_client_header_buffers 4 32k;
      '';
      virtualHosts = lib.mapAttrs (_host: upstream: {
        onlySSL = true;
        sslCertificate = "${ca}/server.crt";
        sslCertificateKey = "${ca}/server.key";
        locations."/" = {
          proxyPass = upstream;
          proxyWebsockets = p.websockets;
          # recommendedProxySettings would add X-Forwarded-*; set them here
          # so the switch can leave them out.
          extraConfig = ''
            proxy_set_header Host $host;
          ''
          + lib.optionalString p.forwardedHeaders ''
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_set_header X-Forwarded-Host $host;
          ''
          + lib.optionalString (!p.forwardedHeaders) ''
            proxy_set_header X-Forwarded-For "";
            proxy_set_header X-Forwarded-Proto "";
            proxy_set_header X-Forwarded-Host "";
          '';
        };
      }) p.routes;
    };
    networking.firewall.allowedTCPPorts = [ 443 ];
  };
}
