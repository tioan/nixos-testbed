"""Headless browser for the test bed's client node (Playwright).

Usage: testbed-browser <engine> '<json flow>' | testbed-browser versions

<engine> is chromium, firefox or webkit. The flow is one JSON object:

  {"steps": [<step>, ...]}

and every step one of

  {"do": "login", "idp": "keycloak"|"pocket-id", "start": URL, "user": NAME,
   "password": PW?, "ota": URL?, "passkey": bool?}
  {"do": "goto", "url": URL}
  {"do": "me", "url": URL}                      GET with the context's cookies
  {"do": "logout", "url": URL}                  the app's logout, follows redirects
  {"do": "probe_login", "idp": ..., "start": URL}
        opens start and says whether the provider asks for credentials again

All steps run in one fresh browser context (for Chromium and Firefox a
persistent one, so the test CA in the prepared NSS databases is trusted). The result is one JSON
object on stdout: {"engine", "steps": [{...}, ...]}; every step reports
the final URL, the status of the last document and a short page text.
"""

import json
import os
import re
import shutil
import sys
import tempfile
import urllib.parse

from playwright.sync_api import TimeoutError as PlaywrightTimeout
from playwright.sync_api import sync_playwright

TIMEOUT = 45_000
FIREFOX_PROFILE = os.environ.get("TESTBED_FIREFOX_PROFILE", "/var/lib/testbed-browser/firefox-profile")


def host_of(url):
    """The host of a URL; never a substring test, since a redirect URL
    carries other hosts in its query."""
    return urllib.parse.urlsplit(url).hostname or ""


def path_of(url):
    return urllib.parse.urlsplit(url).path


def text_of(page, limit=2000):
    try:
        return page.inner_text("body", timeout=5_000)[:limit]
    except Exception:  # noqa: BLE001 - a page without body is still a result
        return ""


class Flow:
    def __init__(self, engine, context):
        self.engine = engine
        self.context = context
        self.page = context.pages[0] if context.pages else context.new_page()
        self.page.set_default_timeout(TIMEOUT)
        self.last_status = None
        self.page.on("response", self._on_response)

    def _on_response(self, response):
        if response.request.resource_type == "document" and response.frame == self.page.main_frame:
            self.last_status = response.status

    def result(self, **extra):
        return {
            "url": self.page.url,
            "status": self.last_status,
            "text": text_of(self.page),
            **extra,
        }

    def wait_away_from(self, host, timeout=TIMEOUT):
        try:
            self.page.wait_for_url(lambda u: host_of(u) != host, timeout=timeout)
        except PlaywrightTimeout:
            pass
        self.page.wait_for_load_state("load")

    # Keycloak: the password form.
    def keycloak_form(self, user, password):
        self.page.wait_for_selector("#username, #kc-page-title, body", timeout=TIMEOUT)
        if self.page.locator("#username").count() == 0:
            return False
        self.page.fill("#username", user)
        self.page.fill("#password", password)
        self.page.click("#kc-login")
        return True

    # Pocket ID: one-time login code, optionally a passkey on a virtual
    # authenticator (Chromium only, through CDP).
    def pocket_id(self, step):
        idp_host = host_of(step["ota"])
        # /lc/<code> only fills in Pocket ID's code form; exchange the code
        # the way that form does, in this browser context, so the session
        # cookie lands in the browser.
        code = step["ota"].rstrip("/").rsplit("/", 1)[-1]
        r = self.context.request.post(f"https://{idp_host}/api/one-time-access-token/{code}", fail_on_status_code=False)
        if r.status != 200:
            raise SystemExit(f"one-time code exchange: {r.status} {r.text()[:300]}")
        if not step.get("passkey"):
            return {}
        if self.engine != "chromium":
            raise SystemExit("passkeys need the CDP virtual authenticator: chromium only")
        cdp = self.context.new_cdp_session(self.page)
        cdp.send("WebAuthn.enable")
        auth = cdp.send(
            "WebAuthn.addVirtualAuthenticator",
            {
                "options": {
                    "protocol": "ctap2",
                    "transport": "internal",
                    "hasResidentKey": True,
                    "hasUserVerification": True,
                    "isUserVerified": True,
                    "automaticPresenceSimulation": True,
                }
            },
        )
        self.page.goto(f"https://{idp_host}/settings/account")
        self.page.get_by_role("button", name=re.compile(r"add passkey", re.I)).click()
        # The ceremony runs on the virtual authenticator without a prompt.
        self.page.wait_for_timeout(3_000)
        creds = cdp.send("WebAuthn.getCredentials", {"authenticatorId": auth["authenticatorId"]})
        if not creds["credentials"]:
            raise SystemExit("passkey registration left no credential on the authenticator")
        # Forget the session; the passkey stays on the authenticator.
        self.context.clear_cookies()
        self.page.goto(step["start"])
        self.page.wait_for_load_state("networkidle")
        if host_of(self.page.url) == idp_host:
            self.page.get_by_role("button", name=re.compile(r"authenticate|sign in|passkey", re.I)).first.click()
        return {"passkeys": len(creds["credentials"]), "used_passkey": True}

    def pocket_id_consent(self, idp_host):
        """Confirm Pocket ID's "Sign in to <client>?" page if it shows."""
        try:
            self.page.wait_for_url(lambda u: host_of(u) != idp_host or path_of(u).startswith(("/interaction", "/authorize")), timeout=15_000)
        except PlaywrightTimeout:
            return False
        if host_of(self.page.url) != idp_host:
            return False
        button = self.page.get_by_role("button", name=re.compile(r"^\s*sign in\s*$", re.I))
        try:
            button.first.wait_for(timeout=10_000)
        except PlaywrightTimeout:
            return False
        button.first.click()
        return True

    def login(self, step):
        extra = {}
        if step["idp"] == "pocket-id":
            extra = self.pocket_id(step)
            idp_host = host_of(step["ota"])
            if extra.get("used_passkey"):
                extra["consent"] = self.pocket_id_consent(idp_host)
                self.wait_away_from(idp_host)
                return self.result(**extra)
        self.page.goto(step["start"])
        if step["idp"] == "keycloak":
            extra["form"] = self.keycloak_form(step["user"], step["password"])
        else:
            extra["consent"] = self.pocket_id_consent(idp_host)
        start_host = host_of(step["start"])
        try:
            self.page.wait_for_url(lambda u: host_of(u) == start_host and not path_of(u).startswith("/login"), timeout=20_000)
        except PlaywrightTimeout:
            pass
        self.page.wait_for_load_state("load")
        return self.result(**extra)

    def me(self, step):
        r = self.context.request.get(step["url"], fail_on_status_code=False)
        try:
            body = r.json()
        except Exception:  # noqa: BLE001
            body = r.text()[:2000]
        return {"url": step["url"], "status": r.status, "json": body}

    def goto(self, step):
        self.page.goto(step["url"])
        self.page.wait_for_load_state("load")
        return self.result()

    def logout(self, step):
        self.page.goto(step["url"])
        self.page.wait_for_load_state("networkidle")
        # Keycloak asks to confirm a logout without id_token_hint.
        if self.page.locator("#kc-logout").count():
            self.page.click("#kc-logout")
            self.page.wait_for_load_state("networkidle")
        return self.result()

    def probe_login(self, step):
        """Whether the provider still knows the browser after a logout:
        Keycloak shows its password form again; Pocket ID's interaction page
        looks the same either way, so ask its API for the session."""
        if step["idp"] == "pocket-id":
            r = self.context.request.get(f"{step['idp_url']}/api/users/me", fail_on_status_code=False)
            return {"url": r.url, "status": r.status, "asks_credentials": r.status == 401}
        self.page.goto(step["start"])
        self.page.wait_for_load_state("networkidle")
        return self.result(asks_credentials=self.page.locator("#password").count() > 0)

def launch(p, engine, data_dir):
    """Chromium and Firefox in a persistent context (their NSS databases
    trust the test CA); WebKit in a plain one: it trusts the system store,
    and its persistent context does not see the CA's NSS database anyway."""
    if engine == "webkit":
        browser = p.webkit.launch(headless=True)
        return browser.new_context(locale="en-US")
    if engine == "firefox":
        shutil.copytree(FIREFOX_PROFILE, data_dir, dirs_exist_ok=True)
    return getattr(p, engine).launch_persistent_context(data_dir, headless=True, locale="en-US")


def versions():
    out = {}
    with sync_playwright() as p:
        for engine in ("chromium", "firefox", "webkit"):
            b = getattr(p, engine).launch(headless=True)
            out[engine] = b.version
            b.close()
    print(json.dumps(out))


def main():
    if sys.argv[1:] == ["versions"]:
        return versions()
    engine, flow = sys.argv[1], json.loads(sys.argv[2])
    results = []
    data_dir = tempfile.mkdtemp(prefix=f"testbed-{engine}-")
    try:
        with sync_playwright() as p:
            context = launch(p, engine, data_dir)
            f = Flow(engine, context)
            for step in flow["steps"]:
                action = step["do"]
                try:
                    results.append({"do": action, **getattr(f, action)(step)})
                except PlaywrightTimeout as e:
                    results.append({"do": action, "error": str(e).splitlines()[0], **f.result()})
                    break
            context.close()
    finally:
        shutil.rmtree(data_dir, ignore_errors=True)
    print(json.dumps({"engine": engine, "steps": results}))


if __name__ == "__main__":
    main()
