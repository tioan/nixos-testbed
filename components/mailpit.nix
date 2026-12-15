# Mailpit as the SMTP catcher: SMTP on 1025 (no TLS, no auth), web UI and
# API on 8025. The test script reads mail with mail_last(to).
{ config, lib, ... }:
let
  cfg = config.testbed.mailpit;
in
{
  imports = [ ./common.nix ];

  options.testbed.mailpit.enable = lib.mkEnableOption "Mailpit as the test bed's SMTP catcher";

  config = lib.mkIf cfg.enable {
    services.mailpit.instances.testbed = {
      listen = "0.0.0.0:8025";
      smtp = "0.0.0.0:1025";
    };
    networking.firewall.allowedTCPPorts = [
      1025
      8025
    ];
  };
}
