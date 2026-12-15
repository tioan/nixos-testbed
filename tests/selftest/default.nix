# The test bed's self-test: the stub OIDC client of app.py (package form)
# against every provider × proxy combination, on PostgreSQL and MariaDB,
# with Mailpit. In each combination:
#   - alice logs in with Chromium, Firefox and WebKit (groups claim, ID
#     token signature, a row in the database, a mail in Mailpit);
#   - erin's non-ASCII name and `+` address come through;
#   - carol (no group) is refused;
#   - logout through the provider's end-session endpoint ends the
#     provider's session too (Keycloak: password form again; Pocket ID:
#     /api/users/me is 401);
#   - Pocket ID only: alice logs in with a passkey (Chromium, virtual
#     authenticator);
#   - websocket upgrade and X-Forwarded-* reach the app through the proxy.
{
  pkgs,
  testbed,
  nixpkgsRev ? "unknown",
}:
let
  python = pkgs.python3.withPackages (ps: [
    ps.pyjwt
    ps.cryptography
    ps.psycopg
    ps.pymysql
  ]);
  app = pkgs.writeShellApplication {
    name = "testbed-selftest-app";
    text = ''exec ${python.interpreter} ${./app.py} "$@"'';
  };
in
testbed.mkTest {
  inherit pkgs nixpkgsRev;
  app = {
    name = "selftest";
    package = app;
    command = "${app}/bin/testbed-selftest-app";
  };
  needs = [ "mailpit" ];
  dbs = [
    "postgresql"
    "mariadb"
  ];
  script = ''
    with tb.step("alice logs in (all engines)"):
        r = tb.login("alice")
        tb.expect_status(r, 200)
        tb.expect_claim(r, "preferred_username", "alice")
        tb.expect_claim(r, "email", "alice@testbed.test")
        tb.expect_claim(r, "_alg", "RS256")
        for engine, res in r.items():
            groups = [g.lstrip("/") for g in res["me"]["json"].get("groups", [])]
            assert "testbed-admins" in groups, (engine, groups)

    with tb.step("logins recorded in the database"):
        n = json.loads(client.succeed("curl -sf https://app.testbed.test/db"))["logins"]
        assert n == len(tb.engines), n

    with tb.step("login mail in Mailpit"):
        m = tb.mail_last("alice@testbed.test")
        assert m is not None and "alice" in m["Subject"], m

    with tb.step("erin: non-ASCII name, + in the address (chromium)"):
        r = tb.login("erin", browser="chromium")
        tb.expect_status(r, 200)
        tb.expect_claim(r, "email", "erin+testbed@testbed.test")
        tb.expect_claim(r, "given_name", "Érin")

    with tb.step("carol (no group) is refused (all engines)"):
        r = tb.login("carol")
        tb.expect_status(r, 401)
        for engine, res in r.items():
            print(engine, "carol ends at", res["login"]["url"], res["login"]["status"])

    with tb.step("logout (all engines)"):
        r = tb.logout("alice")
        for engine, res in r.items():
            assert res["me_before"] == 200, (engine, res)
            assert res["me_after"] == 401, (engine, res)
            assert res["provider_asks"], (engine, "provider session survived logout", res)
        asks = {e: res["provider_asks"] for e, res in r.items()}
        print("provider asks for credentials after logout:", asks)
        tb.note(f"Provider asks for credentials again after logout: {asks}")

    if tb.idp_kind == "pocket-id":
        with tb.step("alice logs in with a passkey (chromium, virtual authenticator)"):
            r = tb.login("alice", browser="chromium", passkey=True)
            tb.expect_status(r, 200)
            assert r["chromium"]["login"].get("used_passkey"), r

    with tb.step("websocket upgrade through the proxy"):
        client.succeed(
            "(curl -s -o /dev/null -w '%{http_code}' --http1.1 "
            "-H 'Connection: Upgrade' -H 'Upgrade: websocket' "
            "-H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "
            "--max-time 5 https://app.testbed.test/ws || true) | grep -q 101"
        )

    with tb.step("X-Forwarded-* reach the app"):
        h = json.loads(client.succeed("curl -sf https://app.testbed.test/headers"))
        h = {k.lower(): v for k, v in h.items()}
        assert h.get("x-forwarded-proto") == "https", h
  '';
}
