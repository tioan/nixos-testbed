# nixos-testbed

A reusable, offline test bed of NixOS VM tests for web apps that log in
through OpenID Connect. One test names what the app needs; the flake builds
one `runNixOSTest` per combination of

- **OIDC provider:** Pocket ID, Keycloak
- **reverse proxy:** nginx, Traefik (TLS from a generated test CA)
- **database:** PostgreSQL, MariaDB (optional; SQLite is the app's own file)
- **extras:** Mailpit as SMTP catcher
- **browser:** Playwright with Chromium, Firefox and WebKit, headless

Everything is pinned through `flake.lock`, nothing reaches the network
during a test, and no value in here is a secret (they all say
`testbed-not-a-secret-…`).

## Nodes

| Node | Runs |
|---|---|
| `idp` | Pocket ID or Keycloak, seeded from the fixtures |
| `proxy` | nginx or Traefik: `https://idp.testbed.test` and `https://app.testbed.test` |
| `db` | PostgreSQL or MariaDB, one database and user for the app (if `dbs` is set) |
| `extras` | Mailpit, SMTP on 1025, API on 8025 (if `needs` has `"mailpit"`) |
| `app` | the app under test |
| `client` | `testbed-browser` (Playwright), curl, jq |

Every node trusts the test CA (`security.pki`), and both names resolve to
the proxy on every node, so browser and app see the same issuer. The CA
also comes as a JVM trust store (`JAVA_TOOL_OPTIONS`) and for Node
(`NODE_EXTRA_CA_CERTS`); the app gets both in its environment.

## Use

```nix
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
  inputs.testbed.url = "github:tioan/nixos-testbed";
  inputs.testbed.inputs.nixpkgs.follows = "nixpkgs";

  outputs = { nixpkgs, testbed, ... }: {
    legacyPackages.x86_64-linux.testbed.myapp = testbed.lib.mkTest {
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      nixpkgsRev = nixpkgs.rev;
      app = {
        name = "myapp";
        port = 8080;
        rev = "0123abc";                    # goes into report.md
        package = myapp;                    # or: module = ...; or: image = ...;
        command = "${myapp}/bin/myapp serve";
        environment = ctx: {
          OIDC_ISSUER = ctx.oidc.issuer;
          OIDC_CLIENT_ID = ctx.oidc.clientId;
          OIDC_CLIENT_SECRET = ctx.oidc.clientSecret;
          DATABASE_URL = ctx.db.url;
        };
      };
      dbs = [ "postgresql" ];
      needs = [ "mailpit" ];
      script = ''
        with tb.step("alice logs in"):
            r = tb.login("alice")              # Chromium, Firefox and WebKit
            tb.expect_status(r, 200)
            tb.expect_claim(r, "email", "alice@testbed.test")
        with tb.step("carol is refused"):
            tb.expect_status(tb.login("carol"), 401)
      '';
    };
  };
}
```

`mkTest` returns `{ pocket-id-nginx-postgresql = <test>; keycloak-traefik-postgresql = <test>; … }`,
keys `<idp>-<proxy>[-<db>]`. The full argument list is at the top of
[`lib/default.nix`](lib/default.nix).

### App forms

- `module`: a NixOS module of your own; it reads `config.testbed.app.context`
  (`oidc.{issuer,discovery,clientId,clientSecret,publicClientId,redirectUri,scopes}`,
  `db.{type,host,port,name,user,password,url}`, `smtp.{host,port}`, `url`).
  Name the units to wait for in `app.units`.
- `package`: a package and a command line, run by a generic systemd unit
  (`DynamicUser`, state in `/var/lib/testbed-app`). Build it from an
  upstream source at a pinned commit with your patch files (`fetchFromGitHub`
  plus `patches`) to test a change before it is merged.
- `image`: an OCI image archive (`dockerTools.pullImage` by digest, fetched
  at build time, or `dockerTools.buildImage`), run with podman on the host
  network.

The package and image forms also get every value as `TESTBED_*` variables
(see [`components/app.nix`](components/app.nix)).

### The script helper

The test script runs with `tb` (an instance of `Testbed` from
[`helper/testbed.py`](helper/testbed.py)) already started:

| Call | Does |
|---|---|
| `tb.login(user, browser=None, passkey=False)` | logs in through `<app>/login`; per engine `{"login": …, "me": …}` (`/me` is the app's claims endpoint, adjust with `tb.app_url`) |
| `tb.login_url(url, user, browser=None)` | opens a login URL from outside the app (device flow, a CLI) and completes the provider's login |
| `tb.logout(user, browser=None)` | login, the app's `/logout`, and whether the provider asks for credentials again |
| `tb.expect_status(results, code)`, `tb.expect_claim(results, claim, value)` | assertions over every engine |
| `tb.mail_last(to)` | the newest message to `to` in Mailpit |
| `tb.ota(user)` | a Pocket ID one-time login URL (admin API) |
| `with tb.step(name):` | a pass/fail line in `report.md` |
| `tb.note(text)` | a note in `report.md` |

Logins: Keycloak through its password form. Pocket ID has no passwords:
the script mints a one-time login code through the admin API (static API
key) and the browser opens `/lc/<code>`; with `passkey=True` Chromium
registers a passkey on a CDP virtual authenticator and logs in with it.

### Fixtures

[`lib/fixtures.nix`](lib/fixtures.nix) is the one source: the Keycloak
realm, the Pocket ID seed and the app's context are derived from it.

| User | Groups | Notes |
|---|---|---|
| `alice` | `testbed-admins` | |
| `bob` | `testbed-viewers` | |
| `carol` | none | must be refused |
| `dave` | `testbed-viewers` | `email_verified=false` |
| `erin` | `testbed-viewers` | non-ASCII name, `+` in the email |

Per app one confidential client `<app>-confidential` and one public client
`<app>-public`. Switches (`app.client`): `signing` (RS256, PS256, ES256),
`pkce`, `groupsFullPath`, `groupRestricted`, `redirectPaths`,
`postLogoutPaths`, `frontchannelLogoutPath`, `backchannelLogoutUrl`.
Keycloak honours all of them, Pocket ID those it has.

### Overrides

`overrides` adds NixOS modules per role (`idp`, `proxy`, `db`, `extras`,
`app`, `client`, `all`) or component (`pocket-id`, `keycloak`, `nginx`,
`traefik`, `postgresql`, `mariadb`, `mailpit`), for example another
package, a database major version or a deployment's own proxy settings.
Proxy switches: `testbed.proxy.forwardedHeaders` (strip X-Forwarded-* when
false) and `testbed.proxy.websockets`.

### Composing by hand

Systems with several nodes of their own can use the parts without
`mkTest`: every component is `nixosModules.<name>` (and all in
`nixosModules.default`), the fixtures are `lib.fixtures`, the CA is
`packages.<system>.testbed-ca`, and the helper directory is `lib.helper`.
`mkTest` also takes `extraNodes` (more machines) and `testModule` (a module of
the test itself, merged into `runNixOSTest`, for example
`{ node.specialArgs = { inherit inputs; }; }` when a node imports modules
that need flake inputs).

```nix
pkgs.testers.runNixOSTest {
  name = "my-system";
  nodes = {
    idp = { imports = [ testbed.nixosModules.keycloak ];
            testbed.keycloak.enable = true;
            testbed.clients.my = (testbed.lib.fixtures.clients "my" { }).confidential; };
    proxy = { imports = [ testbed.nixosModules.nginx ];
              testbed.nginx.enable = true;
              testbed.proxy.routes."idp.testbed.test" = "http://idp:8080"; };
    client = { nodes, ... }: { imports = [ testbed.nixosModules.client ];
               testbed.client.enable = true;
               testbed.frontAddress = nodes.proxy.networking.primaryIPAddress; };
    server = { /* the system under test */ };
  };
  testScript = ''
    import sys; sys.path.insert(0, "${testbed.lib.helper}")
    from testbed import Testbed
    # build `meta` like lib/default.nix does, or call testbed-browser directly
  '';
}
```

## Report

Every test writes `report.md` into its output: nixpkgs revision, the app's
revision, the versions of provider, proxy, database, Mailpit and browsers,
the combination and pass/fail per step. It is written to be pasted into a
pull request as "Tested against …".

## Run

```bash
nix build -L .#checks.x86_64-linux.testbed-selftest           # default combination
nix build -L .#legacyPackages.x86_64-linux.testbed.selftest.keycloak-traefik-mariadb
nix flake check
```

All combinations of the self-test:

```bash
nix eval --raw .#legacyPackages.x86_64-linux.testbed.selftest --apply 'm: builtins.concatStringsSep "\n" (builtins.attrNames m)' \
  | sed 's|^|.#legacyPackages.x86_64-linux.testbed.selftest.|' | xargs nix build -L --no-link --print-out-paths
```

The tests need an x86_64-linux machine with KVM. Resources of one
combination: see the pull request that added them (measured, about 8 GB
RAM with Keycloak).

### Interactive

```bash
nix run .#legacyPackages.x86_64-linux.testbed.selftest.keycloak-nginx-postgresql.driverInteractive
```

The driver keeps the VMs' state in its working directory: run it from a
directory under `${XDG_CACHE_HOME:-$HOME/.cache}/nixos-testbed/<run>`
and remove that afterwards, for example

```bash
run="${XDG_CACHE_HOME:-$HOME/.cache}/nixos-testbed/$(date +%s)"
mkdir -p "$run" && cd "$run" && trap 'rm -rf "$run"' EXIT
nix run <testbed>#legacyPackages.x86_64-linux.testbed.selftest.keycloak-nginx-postgresql.driverInteractive
```

To reach the proxy from a browser outside, forward a port of the proxy
node (`proxy.forward_port(8443, 443)` in the driver) and point
`idp.testbed.test` and `app.testbed.test` at `127.0.0.1` on that machine,
trusting `packages.x86_64-linux.testbed-ca`'s `ca.crt`.

## Planned

S3 (Garage), Valkey, forward auth (oauth2-proxy), sub-path deployments and
missing-header variants, Kanidm as a third provider, maybe Caddy.

## Licence

MIT
