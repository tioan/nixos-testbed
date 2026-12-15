"""Seed Pocket ID with the test bed's fixtures through its admin API.

Usage: seed_pocket_id.py <seed.json>; POCKET_ID_URL and POCKET_ID_API_KEY
in the environment. Idempotent enough for one boot: it waits for the API,
then creates groups, users and clients with the fixture ids and secrets.
"""

import json
import os
import sys
import time
import urllib.error
import urllib.request

BASE = os.environ["POCKET_ID_URL"].rstrip("/")
KEY = os.environ["POCKET_ID_API_KEY"]


def api(method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(
        f"{BASE}/api{path}",
        data=data,
        method=method,
        headers={"X-API-Key": KEY, "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            raw = resp.read()
    except urllib.error.HTTPError as e:
        raise SystemExit(f"{method} {path}: {e.code} {e.read().decode(errors='replace')}")
    return json.loads(raw) if raw else None


def wait():
    for _ in range(120):
        try:
            api("GET", "/users")
            return
        except (urllib.error.URLError, ConnectionError, SystemExit):
            time.sleep(1)
    raise SystemExit("Pocket ID's API did not come up")


def main():
    seed = json.load(open(sys.argv[1]))
    wait()

    group_ids = {}
    for name in sorted(set(seed["groups"].values())):
        g = api("POST", "/user-groups", {"name": name, "friendlyName": name})
        group_ids[name] = g["id"]

    for username, u in seed["users"].items():
        api(
            "POST",
            "/users",
            {
                "id": u["id"],
                "username": username,
                "email": u["email"],
                "emailVerified": u["emailVerified"],
                "firstName": u["firstName"],
                "lastName": u["lastName"],
                "displayName": f"{u['firstName']} {u['lastName']}",
                "isAdmin": False,
                "userGroupIds": [group_ids[g] for g in u["groups"]],
            },
        )

    for c in seed["clients"]:
        api(
            "POST",
            "/oidc/clients",
            {
                "id": c["id"],
                "name": c["id"],
                "callbackURLs": c["redirectUris"],
                "logoutCallbackURLs": c["postLogoutRedirectUris"],
                "backchannelLogoutURL": c.get("backchannelLogoutUrl") or "",
                "isPublic": c["public"],
                "pkceEnabled": c["pkce"],
                "skipConsent": True,
                "isGroupRestricted": c["groupRestricted"],
                "credentials": {},
            },
        )
        if not c["public"]:
            api("POST", f"/oidc/clients/{c['id']}/secrets", {"secret": c["secret"]})
        if c["groupRestricted"]:
            api(
                "PUT",
                f"/oidc/clients/{c['id']}/allowed-user-groups",
                {"userGroupIds": list(group_ids.values())},
            )
    print(f"seeded {len(group_ids)} groups, {len(seed['users'])} users, {len(seed['clients'])} clients")


if __name__ == "__main__":
    main()
