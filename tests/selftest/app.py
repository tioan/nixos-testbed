"""Stub OIDC client for the test bed's self-test.

A confidential client with the authorization code flow and PKCE (S256),
configured only through the TESTBED_* variables of components/app.nix.
It verifies the ID token's signature against the provider's JWKS (any of
RS256, PS256, ES256), refuses users outside TESTBED_ALLOWED_GROUPS with
403, records each login in the database and sends one mail per login.

Routes: /login, /callback, /me (claims as JSON, 401 without session),
/logout (RP-initiated logout at the provider), / (status page), /db
(number of recorded logins), /ws (websocket echo, for the proxy switch).
"""

import base64
import hashlib
import http.server
import json
import os
import secrets
import smtplib
import socketserver
import urllib.parse
import urllib.request
from email.message import EmailMessage

import jwt

E = os.environ
APP_URL = E["TESTBED_APP_URL"]
ISSUER = E["TESTBED_OIDC_ISSUER"]
CLIENT_ID = E["TESTBED_OIDC_CLIENT_ID"]
CLIENT_SECRET = E["TESTBED_OIDC_CLIENT_SECRET"]
REDIRECT = E["TESTBED_OIDC_REDIRECT_URI"]
SCOPES = E["TESTBED_OIDC_SCOPES"]
ALLOWED = set(filter(None, E.get("TESTBED_ALLOWED_GROUPS", "").split(",")))

SESSIONS = {}  # sid -> {"claims": ..., "id_token": ...}
PENDING = {}  # state -> {"verifier": ..., "nonce": ...}
_discovery = None


def discovery():
    global _discovery
    if _discovery is None:
        with urllib.request.urlopen(f"{ISSUER}/.well-known/openid-configuration", timeout=20) as r:
            _discovery = json.load(r)
    return _discovery


def db():
    kind = E.get("TESTBED_DB_TYPE")
    if not kind:
        return None
    args = dict(
        host=E["TESTBED_DB_HOST"],
        port=int(E["TESTBED_DB_PORT"]),
        user=E["TESTBED_DB_USER"],
        password=E["TESTBED_DB_PASSWORD"],
    )
    if kind == "postgresql":
        import psycopg

        return psycopg.connect(dbname=E["TESTBED_DB_NAME"], **args)
    import pymysql

    return pymysql.connect(database=E["TESTBED_DB_NAME"], **args)


def db_init():
    conn = db()
    if conn is None:
        return
    with conn.cursor() as cur:
        cur.execute("CREATE TABLE IF NOT EXISTS logins (sub VARCHAR(255), name VARCHAR(255))")
    conn.commit()
    conn.close()


def db_record(sub, name):
    conn = db()
    if conn is None:
        return
    with conn.cursor() as cur:
        cur.execute("INSERT INTO logins (sub, name) VALUES (%s, %s)", (sub, name))
    conn.commit()
    conn.close()


def db_count():
    conn = db()
    if conn is None:
        return None
    with conn.cursor() as cur:
        cur.execute("SELECT COUNT(*) FROM logins")
        n = cur.fetchone()[0]
    conn.close()
    return n


def send_mail(to, name):
    host = E.get("TESTBED_SMTP_HOST")
    if not host or not to:
        return
    msg = EmailMessage()
    msg["From"] = "selftest@testbed.test"
    msg["To"] = to
    msg["Subject"] = f"Login of {name}"
    msg.set_content(f"{name} logged in to the self-test app.")
    with smtplib.SMTP(host, int(E["TESTBED_SMTP_PORT"]), timeout=20) as s:
        s.send_message(msg)


def b64url(b):
    return base64.urlsafe_b64encode(b).rstrip(b"=").decode()


class Handler(http.server.BaseHTTPRequestHandler):
    def send(self, code, body, ctype="text/html; charset=utf-8", headers=()):
        data = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def redirect(self, url, headers=()):
        self.send_response(302)
        self.send_header("Location", url)
        self.send_header("Content-Length", "0")
        for k, v in headers:
            self.send_header(k, v)
        self.end_headers()

    def session(self):
        for part in self.headers.get("Cookie", "").split(";"):
            k, _, v = part.strip().partition("=")
            if k == "sid" and v in SESSIONS:
                return v, SESSIONS[v]
        return None, None

    def log_message(self, fmt, *args):
        print(f"{self.address_string()} {fmt % args}", flush=True)

    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        q = dict(urllib.parse.parse_qsl(url.query))
        route = getattr(self, "route_" + (url.path.strip("/") or "index"), None)
        if route is None:
            return self.send(404, "not found\n", "text/plain")
        try:
            route(q)
        except Exception as e:  # noqa: BLE001 - the test reads the message
            self.send(500, f"error: {type(e).__name__}: {e}\n", "text/plain")

    def route_index(self, q):
        _, s = self.session()
        who = s["claims"].get("preferred_username") if s else None
        self.send(200, f"<h1>testbed self-test</h1><p>user: {who or 'anonymous'}</p>")

    def route_login(self, q):
        state, nonce = secrets.token_urlsafe(16), secrets.token_urlsafe(16)
        verifier = secrets.token_urlsafe(48)
        PENDING[state] = {"verifier": verifier, "nonce": nonce}
        params = {
            "response_type": "code",
            "client_id": CLIENT_ID,
            "redirect_uri": REDIRECT,
            "scope": SCOPES,
            "state": state,
            "nonce": nonce,
            "code_challenge": b64url(hashlib.sha256(verifier.encode()).digest()),
            "code_challenge_method": "S256",
        }
        self.redirect(discovery()["authorization_endpoint"] + "?" + urllib.parse.urlencode(params))

    def route_callback(self, q):
        if "error" in q:
            return self.send(403, f"refused by the provider: {q['error']}\n", "text/plain")
        pending = PENDING.pop(q.get("state", ""), None)
        if pending is None:
            return self.send(400, "unknown state\n", "text/plain")
        d = discovery()
        body = urllib.parse.urlencode(
            {
                "grant_type": "authorization_code",
                "code": q["code"],
                "redirect_uri": REDIRECT,
                "code_verifier": pending["verifier"],
            }
        ).encode()
        auth = base64.b64encode(f"{CLIENT_ID}:{CLIENT_SECRET}".encode()).decode()
        req = urllib.request.Request(
            d["token_endpoint"],
            data=body,
            headers={"Authorization": f"Basic {auth}", "Content-Type": "application/x-www-form-urlencoded"},
        )
        with urllib.request.urlopen(req, timeout=20) as r:
            tokens = json.load(r)
        id_token = tokens["id_token"]
        header = jwt.get_unverified_header(id_token)
        key = jwt.PyJWKClient(d["jwks_uri"]).get_signing_key_from_jwt(id_token)
        claims = jwt.decode(
            id_token,
            key.key,
            algorithms=[header["alg"]],
            audience=CLIENT_ID,
            issuer=ISSUER,
            # The VMs' clocks drift a few seconds apart, as real hosts do.
            leeway=30,
        )
        if claims.get("nonce") != pending["nonce"]:
            return self.send(400, "nonce mismatch\n", "text/plain")
        claims["_alg"] = header["alg"]
        groups = {g.lstrip("/") for g in claims.get("groups", [])}
        if ALLOWED and not groups & ALLOWED:
            return self.send(403, f"refused: {claims.get('preferred_username')} is in none of the allowed groups\n", "text/plain")
        sid = secrets.token_urlsafe(24)
        SESSIONS[sid] = {"claims": claims, "id_token": id_token}
        name = claims.get("preferred_username", claims["sub"])
        db_record(claims["sub"], name)
        send_mail(claims.get("email"), name)
        self.redirect(APP_URL + "/", headers=[("Set-Cookie", f"sid={sid}; Path=/; Secure; HttpOnly; SameSite=Lax")])

    def route_me(self, q):
        _, s = self.session()
        if s is None:
            return self.send(401, json.dumps({"error": "no session"}), "application/json")
        self.send(200, json.dumps(s["claims"]), "application/json")

    def route_logout(self, q):
        sid, s = self.session()
        SESSIONS.pop(sid, None)
        clear = [("Set-Cookie", "sid=; Path=/; Max-Age=0; Secure; HttpOnly")]
        end = discovery().get("end_session_endpoint")
        if s is None or not end:
            return self.redirect(APP_URL + "/", headers=clear)
        params = {"id_token_hint": s["id_token"], "post_logout_redirect_uri": APP_URL + "/", "client_id": CLIENT_ID}
        self.redirect(end + "?" + urllib.parse.urlencode(params), headers=clear)

    def route_db(self, q):
        self.send(200, json.dumps({"logins": db_count()}), "application/json")

    def route_headers(self, q):
        self.send(200, json.dumps(dict(self.headers.items())), "application/json")

    def route_ws(self, q):
        # A minimal websocket handshake: enough to see the proxy pass the upgrade.
        if self.headers.get("Upgrade", "").lower() != "websocket":
            return self.send(426, "upgrade required\n", "text/plain")
        accept = base64.b64encode(
            hashlib.sha1((self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
        ).decode()
        self.send_response(101)
        self.send_header("Upgrade", "websocket")
        self.send_header("Connection", "Upgrade")
        self.send_header("Sec-WebSocket-Accept", accept)
        self.end_headers()


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


if __name__ == "__main__":
    db_init()
    port = int(E.get("TESTBED_APP_PORT", "8000"))
    print(f"self-test app on :{port}, issuer {ISSUER}", flush=True)
    Server(("0.0.0.0", port), Handler).serve_forever()
