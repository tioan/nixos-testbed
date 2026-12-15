# The client node: Playwright with Chromium, Firefox and WebKit, headless,
# as `testbed-browser` (helper/browser.py), plus curl and jq for the test
# script. Chromium and Firefox keep their own trust stores (NSS); a oneshot
# puts the test CA into root's NSS database and into a Firefox profile
# template that every run copies. WebKit uses the system trust store.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.testbed.client;
  python = pkgs.python3.withPackages (ps: [ ps.playwright ]);
  browser = pkgs.writeShellScriptBin "testbed-browser" ''
    export PLAYWRIGHT_BROWSERS_PATH=${pkgs.playwright-driver.browsers}
    export PLAYWRIGHT_SKIP_VALIDATE_HOST_REQUIREMENTS=true
    export TESTBED_FIREFOX_PROFILE=/var/lib/testbed-browser/firefox-profile
    exec ${python.interpreter} ${../helper/browser.py} "$@"
  '';
  certutil = "${pkgs.nssTools}/bin/certutil";
in
{
  imports = [ ./common.nix ];

  options.testbed.client = {
    enable = lib.mkEnableOption "the test bed's browser client";
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = browser;
      description = "The `testbed-browser` command.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [
      browser
      pkgs.curl
      pkgs.jq
    ];

    # WebKit (WPE) needs an EGL display: Mesa's software renderer.
    hardware.graphics.enable = true;

    # A crashing engine should not fill the disk with a core dump.
    systemd.coredump.settings.Coredump.Storage = "none";

    # Some engines want a font to lay out pages.
    fonts.enableDefaultPackages = true;

    systemd.services.testbed-browser-trust = {
      description = "Put the test CA into the browsers' NSS databases";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        StateDirectory = "testbed-browser";
      };
      script = ''
        for db in /root/.pki/nssdb /var/lib/testbed-browser/firefox-profile; do
          mkdir -p "$db"
          if [ ! -f "$db/cert9.db" ]; then
            ${certutil} -N --empty-password -d "sql:$db"
          fi
          ${certutil} -A -n testbed-ca -t "C,," -i ${config.testbed.ca}/ca.crt -d "sql:$db"
        done
      '';
    };
  };
}
