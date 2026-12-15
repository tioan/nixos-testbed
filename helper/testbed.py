"""Test script helper of the test bed (runs in the NixOS test driver).

mkTest puts this directory on sys.path and creates `tb = Testbed(...)`
before the test's own script; a hand-written test can do the same:

    import sys; sys.path.insert(0, "<nixos-testbed>/helper")
    from testbed import Testbed
    tb = Testbed(meta, {"idp": idp, "proxy": proxy, "app": app, "client": client})

`meta` is the JSON that lib.mkTest builds (lib.testMeta): the
combination, fixtures, URLs and component versions.

The browser runs on the client node (`testbed-browser`, helper/browser.py);
every login runs in Chromium, Firefox and WebKit unless one is named.
"""

import contextlib
import json
import os
import shlex
import time
from pathlib import Path


class StepFailed(AssertionError):
    pass


class Testbed:
    def __init__(self, meta, nodes):
        self.meta = meta
        self.nodes = {k: v for k, v in nodes.items() if v is not None}
        self.client = self.nodes["client"]
        self.idp_kind = meta["idp"]
        self.engines = meta["engines"]
        self.app_url = meta["appUrl"]
        self.idp_url = meta["idpUrl"]
        self.steps = []
        self.notes = []
        self.browser_versions = {}
        self.started = time.monotonic()

    # --- setup -------------------------------------------------------------

    def start(self):
        for node in self.nodes.values():
            node.start()
        waits = self.meta["waitFor"]
        for name, units in waits.items():
            node = self.nodes.get(name)
            if node is None:
                continue
            for unit in units:
                node.wait_for_unit(unit, timeout=600)
        self.client.wait_for_unit("testbed-browser-trust.service")
        self.client.wait_until_succeeds(f"curl -sf {self.meta['discovery']} >/dev/null", timeout=600)
        self.client.wait_until_succeeds(f"curl -sf -o /dev/null {self.app_url}/", timeout=300)
        self.browser_versions = json.loads(self.client.succeed("testbed-browser versions"))

    # --- report ------------------------------------------------------------

    @contextlib.contextmanager
    def step(self, name):
        """Record a named step for report.md; re-raises a failure."""
        t0 = time.monotonic()
        try:
            yield
        except BaseException as e:
            self.steps.append((name, False, f"{type(e).__name__}: {e}"[:500], time.monotonic() - t0))
            self.write_report()
            raise
        self.steps.append((name, True, "", time.monotonic() - t0))

    def memory(self):
        """MiB in use (MemTotal - MemAvailable) per node, now."""
        out = {}
        for name, node in self.nodes.items():
            try:
                rc, text = node.execute("awk '/MemTotal/{t=$2}/MemAvailable/{a=$2}END{print int((t-a)/1024)}' /proc/meminfo")
                if rc == 0:
                    out[name] = int(text.strip())
            except Exception:  # noqa: BLE001 - a node that is gone has no figure
                pass
        return out

    def note(self, text):
        """A line for the report's notes."""
        self.notes.append(text)

    def write_report(self):
        m = self.meta
        lines = [
            f"# Test bed report: {m['test']}",
            "",
            f"Combination: `{m['combination']}`",
            "",
            "Tested against:",
            "",
            f"- nixpkgs {m['nixpkgsRev']}",
        ]
        if m.get("appRev"):
            lines.append(f"- {m['app']} {m['appRev']}")
        for name, version in m["versions"].items():
            lines.append(f"- {name} {version}")
        for engine in self.engines:
            if engine in self.browser_versions:
                lines.append(f"- {engine} {self.browser_versions[engine]} (Playwright {m['playwright']})")
        lines += ["", "| Step | Result | Time | Note |", "|---|---|---|---|"]
        for name, ok, note, secs in self.steps:
            note = note.replace("|", "\\|").replace("\n", " ")
            lines.append(f"| {name} | {'pass' if ok else 'FAIL'} | {secs:.0f} s | {note} |")
        mem = self.memory()
        if mem:
            total = sum(mem.values())
            lines += ["", f"Memory in use at the end (MiB): {', '.join(f'{k} {v}' for k, v in mem.items())}; total {total}"]
        if self.notes:
            lines += ["", "Notes:", ""] + [f"- {n}" for n in self.notes]
        lines += ["", f"Total: {time.monotonic() - self.started:.0f} s", ""]
        text = "\n".join(lines)
        out = Path(os.environ.get("out", "."))
        out.mkdir(parents=True, exist_ok=True)
        (out / "report.md").write_text(text)
        print(text)

    # --- browser -----------------------------------------------------------

    def _engines(self, browser):
        if browser is None:
            return list(self.engines)
        return [browser] if isinstance(browser, str) else list(browser)

    def run_browser(self, engine, steps):
        arg = shlex.quote(json.dumps({"steps": steps}))
        out = self.client.succeed(f"testbed-browser {engine} {arg}")
        return json.loads(out.strip().splitlines()[-1])["steps"]

    def ota(self, user):
        """A one-time login URL for `user` at Pocket ID (admin API)."""
        uid = self.meta["users"][user]["id"]
        key = self.meta["pocketIdApiKey"]
        out = self.client.succeed(
            f"curl -sf -X POST -H 'X-API-Key: {key}' -H 'Content-Type: application/json' "
            f"-d '{{\"ttl\": 900}}' {self.idp_url}/api/users/{uid}/one-time-access-token"
        )
        return f"{self.idp_url}/lc/{json.loads(out)['token']}"

    def _login_step(self, user, start, engine, passkey=False):
        step = {"do": "login", "idp": self.idp_kind, "start": start, "user": user}
        if self.idp_kind == "keycloak":
            step["password"] = self.meta["passwords"][user]
        else:
            step["ota"] = self.ota(user)
            step["passkey"] = passkey and engine == "chromium"
        return step

    def login(self, user, browser=None, passkey=False):
        """Log `user` in to the app; per engine {"login": ..., "me": ...}."""
        results = {}
        for engine in self._engines(browser):
            login, me = self.run_browser(
                engine,
                [
                    self._login_step(user, f"{self.app_url}/login", engine, passkey),
                    {"do": "me", "url": f"{self.app_url}/me"},
                ],
            )
            results[engine] = {"login": login, "me": me}
        return results

    def login_url(self, url, user, browser=None):
        """Open `url` (a device-flow or CLI login URL), log in as `user`,
        return the final page per engine."""
        results = {}
        for engine in self._engines(browser):
            (login,) = self.run_browser(engine, [self._login_step(user, url, engine)])
            results[engine] = login
        return results

    def logout(self, user, browser=None):
        """Log in, log out through the app, then see whether the provider
        asks for credentials again. Per engine {"me_before", "me_after",
        "provider_asks"}."""
        results = {}
        for engine in self._engines(browser):
            steps = self.run_browser(
                engine,
                [
                    self._login_step(user, f"{self.app_url}/login", engine),
                    {"do": "me", "url": f"{self.app_url}/me"},
                    {"do": "logout", "url": f"{self.app_url}/logout"},
                    {"do": "me", "url": f"{self.app_url}/me"},
                    {"do": "probe_login", "idp": self.idp_kind, "start": f"{self.app_url}/login", "idp_url": self.idp_url},
                ],
            )
            results[engine] = {
                "me_before": steps[1]["status"],
                "me_after": steps[3]["status"] if len(steps) > 3 else None,
                "provider_asks": steps[4].get("asks_credentials") if len(steps) > 4 else None,
                "steps": steps,
            }
        return results

    # --- expectations ------------------------------------------------------

    @staticmethod
    def expect_status(results, code, what="me"):
        """Every engine's `what` (default the /me call) has status `code`."""
        for engine, r in results.items():
            got = r[what]["status"] if isinstance(r.get(what), dict) else r.get(what)
            if got != code:
                raise StepFailed(f"{engine}: {what} status {got}, expected {code}: {json.dumps(r)[:1500]}")

    @staticmethod
    def expect_claim(results, claim, value):
        """Every engine's /me has claim == value (or contains it, for lists)."""
        for engine, r in results.items():
            claims = r["me"].get("json") or {}
            got = claims.get(claim)
            ok = value in got if isinstance(got, list) else got == value
            if not ok:
                raise StepFailed(f"{engine}: claim {claim} = {got!r}, expected {value!r}")

    # --- mail --------------------------------------------------------------

    def mail_last(self, to):
        """The newest message to `to` in Mailpit, or None."""
        q = shlex.quote(f"to:{to}")
        out = self.client.succeed(
            f"curl -sf -G --data-urlencode query={q} http://extras:8025/api/v1/search"
        )
        msgs = json.loads(out).get("messages") or []
        if not msgs:
            return None
        mid = msgs[0]["ID"]
        return json.loads(self.client.succeed(f"curl -sf http://extras:8025/api/v1/message/{mid}"))
