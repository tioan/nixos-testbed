# The test bed's library: mkTest and what it is built from.
#
#   mkTest {
#     pkgs;                       # nixpkgs for x86_64-linux
#     app = {
#       name;                     # names the clients and the database
#       port ? 8000;
#       rev ? null;               # source revision, for report.md
#       version ? null;
#       client ? { };             # per-client switches, see fixtures.clients
#       allowedGroups ? all fixture groups;
#       environment ? { } | (context: { });   # package and image forms
#       units ? [ ];              # module form: units to wait for on `app`
#       # exactly one of:
#       module = { config, ... }: { };        # reads config.testbed.app.context
#       package = drv; command = "...";
#       image = { imageFile; image; extraOptions ? [ ]; };
#     };
#     script;                     # Python, runs after tb.start(); string or
#                                 # ({ nodes, meta }: string)
#     needs ? [ ];                # extras: [ "mailpit" ]
#     dbs ? [ ];                  # [ "postgresql" "mariadb" ]
#     idps ? [ "pocket-id" "keycloak" ];
#     proxies ? [ "nginx" "traefik" ];
#     engines ? [ "chromium" "firefox" "webkit" ];
#     overrides ? { };            # NixOS modules per role or component:
#                                 # idp proxy db extras app client all
#                                 # pocket-id keycloak nginx traefik
#                                 # postgresql mariadb mailpit
#     extraNodes ? { };           # more machines, merged into `nodes`
#     testModule ? { };           # a module of the test itself, merged in
#                                 # (e.g. node.specialArgs, defaults)
#     nixpkgsRev ? ...;           # for report.md
#   }
#
# returns { "<idp>-<proxy>[-<db>]" = <runNixOSTest derivation>; ... }.
{ lib }:
let
  components = {
    common = ../components/common.nix;
    pocket-id = ../components/pocket-id.nix;
    keycloak = ../components/keycloak.nix;
    proxy = ../components/proxy.nix;
    nginx = ../components/nginx.nix;
    traefik = ../components/traefik.nix;
    postgresql = ../components/postgresql.nix;
    mariadb = ../components/mariadb.nix;
    mailpit = ../components/mailpit.nix;
    client = ../components/client.nix;
    app = ../components/app.nix;
  };

  fixtures = import ./fixtures.nix;

  allIdps = [
    "pocket-id"
    "keycloak"
  ];
  allProxies = [
    "nginx"
    "traefik"
  ];
  allEngines = [
    "chromium"
    "firefox"
    "webkit"
  ];

  # Modules from `overrides` for the given keys (each a module or a list).
  pick = overrides: keys: lib.concatMap (k: lib.toList (overrides.${k} or [ ])) (keys ++ [ "all" ]);

  idpPort = {
    pocket-id = 1411;
    keycloak = 8080;
  };

  waitUnits = {
    pocket-id = [ "testbed-pocket-id-seed.service" ];
    keycloak = [ "keycloak.service" ];
    nginx = [ "nginx.service" ];
    traefik = [ "traefik.service" ];
    postgresql = [ "testbed-postgresql-passwords.service" ];
    mariadb = [ "testbed-mariadb-users.service" ];
    mailpit = [ "mailpit-testbed.service" ];
  };

  versionOf = {
    pocket-id = n: n.services.pocket-id.package;
    keycloak = n: n.services.keycloak.package;
    nginx = n: n.services.nginx.package;
    traefik = n: n.services.traefik.package;
    postgresql = n: n.services.postgresql.package;
    mariadb = n: n.services.mysql.package;
  };

  # helper/testbed.py as a Python package (for extraPythonPackages).
  helperPackage =
    ps:
    ps.buildPythonPackage {
      pname = "testbed-helper";
      version = "0.1.0";
      format = "other";
      src = ../helper;
      dontBuild = true;
      installPhase = ''
        install -Dm644 testbed.py $out/${ps.python.sitePackages}/testbed.py
      '';
    };

  pkgVersion = p: if p == null then "unknown" else p.version or (lib.getVersion p);

  mkOne =
    {
      pkgs,
      app,
      script,
      needs,
      idp,
      proxy,
      db,
      engines,
      overrides,
      extraNodes,
      testModule,
      nixpkgsRev,
      combination,
    }:
    let
      hasMail = lib.elem "mailpit" needs;
      appForm =
        if app ? module then
          "module"
        else if app ? image then
          "image"
        else if app ? package then
          "package"
        else
          throw "testbed: app ${app.name} needs one of module, image or package";
      clients = fixtures.clients app.name (app.client or { });
      front =
        { nodes, ... }:
        {
          testbed.frontAddress = nodes.proxy.networking.primaryIPAddress;
        };
    in
    pkgs.testers.runNixOSTest {
      imports = [ testModule ];
      name = "testbed-${app.name}-${combination}";

      # The script helper as a package of the driver's Python, so the
      # driver's type check sees it.
      extraPythonPackages = p: [ (helperPackage p) ];

      nodes = {
        idp = {
          imports = [
            components.${idp}
            front
          ]
          ++ pick overrides [
            "idp"
            idp
          ];
          testbed.${idp}.enable = true;
          testbed.clients = {
            ${clients.confidential.id} = clients.confidential;
            ${clients.public.id} = clients.public;
          };
          virtualisation.memorySize = if idp == "keycloak" then 2048 else 1024;
        };

        proxy = {
          imports = [
            components.${proxy}
          ]
          ++ pick overrides [
            "proxy"
            proxy
          ];
          testbed.${proxy}.enable = true;
          testbed.proxy.routes = {
            ${fixtures.hosts.idp} = "http://idp:${toString idpPort.${idp}}";
            ${fixtures.hosts.app} = "http://app:${toString (app.port or 8000)}";
          };
        };

        app =
          { config, ... }:
          {
            imports = [
              components.app
              front
            ]
            ++ lib.optional (appForm == "module") app.module
            ++ pick overrides [ "app" ];
            testbed.app = {
              enable = true;
              inherit (app) name;
              port = app.port or 8000;
              inherit idp db;
              smtp = hasMail;
              client = app.client or { };
              environment =
                let
                  e = app.environment or { };
                in
                if lib.isFunction e then e config.testbed.app.context else e;
            }
            // lib.optionalAttrs (app ? allowedGroups) { inherit (app) allowedGroups; }
            // lib.optionalAttrs (appForm == "package") { inherit (app) package command; }
            // lib.optionalAttrs (appForm == "image") { inherit (app) image; };
            virtualisation.memorySize = lib.mkDefault 1024;
            virtualisation.diskSize = lib.mkIf (appForm == "image") (lib.mkDefault 4096);
          };

        client = {
          imports = [
            components.client
            front
          ]
          ++ pick overrides [ "client" ];
          testbed.client.enable = true;
          virtualisation.memorySize = 3072;
          virtualisation.diskSize = 4096;
        };
      }
      // lib.optionalAttrs (db != null) {
        db = {
          imports = [
            components.${db}
          ]
          ++ pick overrides [
            "db"
            db
          ];
          testbed.${db} = {
            enable = true;
            databases = [ (fixtures.database app.name) ];
          };
          virtualisation.memorySize = 1024;
        };
      }
      // lib.optionalAttrs hasMail {
        extras = {
          imports = [
            components.mailpit
          ]
          ++ pick overrides [
            "extras"
            "mailpit"
          ];
          testbed.mailpit.enable = true;
        };
      }
      // extraNodes;

      testScript =
        { nodes, ... }:
        let
          meta = {
            test = "testbed-${app.name}";
            inherit
              combination
              idp
              engines
              nixpkgsRev
              ;
            app = app.name;
            appRev = app.rev or null;
            appUrl = "https://${fixtures.hosts.app}";
            idpUrl = "https://${fixtures.hosts.idp}";
            inherit (nodes.app.testbed.app.context.oidc) discovery;
            inherit (fixtures) users;
            passwords = lib.mapAttrs (u: _: fixtures.password u) fixtures.users;
            pocketIdApiKey = fixtures.pocketId.apiKey;
            playwright = pkgs.python3Packages.playwright.version;
            versions = {
              ${idp} = pkgVersion (versionOf.${idp} nodes.idp);
              ${proxy} = pkgVersion (versionOf.${proxy} nodes.proxy);
            }
            // lib.optionalAttrs (db != null) { ${db} = pkgVersion (versionOf.${db} nodes.db); }
            // lib.optionalAttrs hasMail { mailpit = pkgs.mailpit.version; }
            // lib.optionalAttrs (app ? version) { ${app.name} = app.version; };
            waitFor = {
              idp = waitUnits.${idp};
              proxy = waitUnits.${proxy};
              db = if db != null then waitUnits.${db} else [ ];
              extras = lib.optionals hasMail waitUnits.mailpit;
              app =
                {
                  package = [ "testbed-app.service" ];
                  image = [ "podman-testbed-app.service" ];
                  module = app.units or [ ];
                }
                .${appForm};
            };
          };
          userScript = if lib.isFunction script then script { inherit nodes meta; } else script;
        in
        ''
          import json

          from testbed import Testbed

          meta = json.loads(${builtins.toJSON (builtins.toJSON meta)})
          tb = Testbed(meta, {name: globals().get(name) for name in ("idp", "proxy", "db", "extras", "app", "client", ${
            lib.concatMapStringsSep ", " (n: ''"${n}"'') (lib.attrNames extraNodes)
          })})
          tb.start()

          ${userScript}

          tb.write_report()
        '';
    };

  mkTest =
    {
      pkgs,
      app,
      script,
      needs ? [ ],
      dbs ? [ ],
      idps ? allIdps,
      proxies ? allProxies,
      engines ? allEngines,
      overrides ? { },
      extraNodes ? { },
      testModule ? { },
      nixpkgsRev ? lib.trivial.revisionWithDefault "unknown",
    }:
    let
      combos = lib.cartesianProduct {
        idp = idps;
        proxy = proxies;
        db = if dbs == [ ] then [ null ] else dbs;
      };
    in
    lib.listToAttrs (
      map (
        c:
        let
          combination = "${c.idp}-${c.proxy}" + lib.optionalString (c.db != null) "-${c.db}";
        in
        lib.nameValuePair combination (mkOne {
          inherit
            pkgs
            app
            script
            needs
            engines
            overrides
            extraNodes
            testModule
            nixpkgsRev
            combination
            ;
          inherit (c) idp proxy db;
        })
      ) combos
    );
in
{
  inherit
    mkTest
    components
    fixtures
    allIdps
    allProxies
    allEngines
    ;
  inherit helperPackage;
  ca = pkgs: pkgs.callPackage ./ca.nix { };
  helper = ../helper;
}
