#!/usr/bin/env python3
"""Declaratively reconcile Kanidm persons, groups and OAuth2 clients.

Reads current state from the REST API (token from a logged-in `kanidm-tools` container),
writes through the `kanidm` CLI in that container. Input JSON on stdin:
  {"domain": "...", "apply": false, "secrets": false,
   "persons": [{"name", "displayname", "mail": [...]}],
   "groups": [{"name", "members": [...]}  or  {"name", "state": "absent"}],
   "oauth2": [{"name", "displayname", "landing", "redirects": [...],
               "pkce": true, "legacy_crypto": false, "prefer_short_username": false,
               "image": "file.png",
               "scope_maps": {"group": ["openid", ...]},
               "claim_maps": {"claim": {"join": "ssv", "groups": {"group": ["value", ...]}}},
               "purge_claim_maps": false}],
   "logo_dir": "/root/kanidm-logos"}
Output JSON: {"changes": [...], "secrets": {client: secret}}  (secrets only if requested)
Objects not listed are left alone (built-in accounts/groups exist). Extra person keys are ignored.
Explicit removal: a group with state "absent" is deleted; purge_claim_maps deletes every claim
map of the client that is not declared in claim_maps.
"""
import json
import os
import re
import ssl
import subprocess
import sys
import urllib.error
import urllib.request

TOOLS = ["podman", "exec", "kanidm-tools", "kanidm"]
BASE = "https://127.0.0.1:8443"
CTX = ssl._create_unverified_context()  # self-signed until TinyCA; localhost only

spec = json.load(sys.stdin)
domain = spec["domain"]
apply = spec.get("apply", False)
logo_dir = spec.get("logo_dir", "/root/kanidm-logos")
changes = []


def token():
    raw = subprocess.run(["podman", "exec", "kanidm-tools", "cat", "/root/.cache/kanidm_tokens"],
                         check=True, capture_output=True, text=True).stdout
    return json.loads(raw)["instances"][""]["tokens"][f"idm_admin@{domain}"]


TOKEN = token()


def get(path):
    req = urllib.request.Request(BASE + path, headers={"Authorization": "Bearer " + TOKEN})
    try:
        body = urllib.request.urlopen(req, context=CTX).read().decode()
    except urllib.error.HTTPError as e:
        if e.code in (400, 404):
            return None
        raise
    data = json.loads(body) if body else None
    return (data or {}).get("attrs") if data else None


def get_image(name):
    req = urllib.request.Request(BASE + f"/ui/images/oauth2/{name}", headers={"Authorization": "Bearer " + TOKEN})
    try:
        return urllib.request.urlopen(req, context=CTX).read()
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return None
        raise


def cli(*args):
    changes.append("kanidm " + " ".join(args))
    if apply:
        r = subprocess.run(TOOLS + list(args) + ["-D", "idm_admin"], capture_output=True, text=True)
        if r.returncode != 0:
            sys.stderr.write(f"FAILED: kanidm {' '.join(args)}\n{r.stderr[-2000:]}\n")
            sys.exit(1)


def short(values):
    """'lior@kanidm.example' -> 'lior' for comparison with declared names."""
    return sorted(v.split("@")[0] for v in values or [])


for p in spec.get("persons", []):
    cur = get(f"/v1/person/{p['name']}")
    if cur is None:
        cli("person", "create", p["name"], p["displayname"])
        cur = get(f"/v1/person/{p['name']}") if apply else {"displayname": [p["displayname"]]}
    if cur.get("displayname", [None])[0] != p["displayname"]:
        cli("person", "update", p["name"], "--displayname", p["displayname"])
    if sorted(cur.get("mail", [])) != sorted(p.get("mail", [])):
        args = ["person", "update", p["name"]]
        for m in p.get("mail", []):
            args += ["--mail", m]
        cli(*args)

for g in spec.get("groups", []):
    if g.get("state") == "absent":
        continue  # deleted after the OAuth2 clients (their claim maps may reference the group)
    cur = get(f"/v1/group/{g['name']}")
    if cur is None:
        cli("group", "create", g["name"])
        cur = (get(f"/v1/group/{g['name']}") if apply else None) or {}
    if short(cur.get("member")) != sorted(g.get("members", [])):
        if g.get("members"):
            cli("group", "set-members", g["name"], *g["members"])
        else:
            cli("group", "purge-members", g["name"])

SCOPE_RE = re.compile(r'^(?P<group>[^:]+):\s*\{(?P<scopes>.*)\}$')
CLAIM_RE = re.compile(r'^(?P<claim>[^:]+):(?P<group>[^:]+):(?P<sep>.?):(?P<values>.*)$')
JOIN_SEP = {"csv": ",", "ssv": " ", "array": ";"}

for c in spec.get("oauth2", []):
    cur = get(f"/v1/oauth2/{c['name']}")
    if cur is None:
        cli("system", "oauth2", "create", c["name"], c["displayname"], c["landing"])
        # re-read what `create` actually set (plan mode: assume display name + landing only)
        cur = get(f"/v1/oauth2/{c['name']}") if apply else {
            "displayname": [c["displayname"]], "oauth2_rs_origin_landing": [c["landing"]]}
    if cur.get("displayname", [None])[0] != c["displayname"]:
        cli("system", "oauth2", "set-displayname", c["name"], c["displayname"])
    if cur.get("oauth2_rs_origin_landing", [None])[0] not in (c["landing"], c["landing"] + "/"):
        cli("system", "oauth2", "set-landing-url", c["name"], c["landing"])
    have = {u.rstrip("/") for u in cur.get("oauth2_rs_origin", [])}
    want = {u.rstrip("/") for u in c["redirects"]}
    for u in sorted(want - have):
        cli("system", "oauth2", "add-redirect-url", c["name"], u)
    for u in sorted(have - want):
        cli("system", "oauth2", "remove-redirect-url", c["name"], u)
    # Kanidm 1.12 enforces PKCE for confidential clients; clients that cannot send a
    # code challenge (zot) need the documented "insecure" opt-out, or the authorize
    # request fails with invalid_request ("No PKCE code challenge was provided").
    pkce_disabled = "oauth2_allow_insecure_client_disable_pkce" in cur
    if c.get("pkce", True) is False and not pkce_disabled:
        cli("system", "oauth2", "warning-insecure-client-disable-pkce", c["name"])
    elif c.get("pkce", True) is not False and pkce_disabled:
        cli("system", "oauth2", "enable-pkce", c["name"])
    # Defguard accepts only RS256 ID tokens (Kanidm defaults to ES256), and shows the
    # full SPN as the username unless short usernames are on. Both are per-client
    # opt-ins stored as boolean attrs; absent/false means the Kanidm default, so
    # clients that don't declare them are left untouched.
    def enabled(attr):
        return any(v.lower() == "true" for v in cur.get(attr, []))

    legacy_crypto = enabled("oauth2_jwt_legacy_crypto_enable")
    if c.get("legacy_crypto", False) and not legacy_crypto:
        cli("system", "oauth2", "warning-enable-legacy-crypto", c["name"])
    elif not c.get("legacy_crypto", False) and legacy_crypto:
        cli("system", "oauth2", "warning-disable-legacy-crypto", c["name"])
    short_username = enabled("oauth2_prefer_short_username")
    if c.get("prefer_short_username", False) and not short_username:
        cli("system", "oauth2", "prefer-short-username", c["name"])
    elif not c.get("prefer_short_username", False) and short_username:
        cli("system", "oauth2", "prefer-spn-username", c["name"])
    maps = {}
    for line in cur.get("oauth2_rs_scope_map", []):
        m = SCOPE_RE.match(line)
        if m:
            maps[m["group"].split("@")[0]] = sorted(s.strip().strip('"') for s in m["scopes"].split(","))
    for group, scopes in c.get("scope_maps", {}).items():
        if maps.get(group) != sorted(scopes):
            cli("system", "oauth2", "update-scope-map", c["name"], group, *scopes)
    for group in sorted(set(maps) - set(c.get("scope_maps", {}))):
        cli("system", "oauth2", "delete-scope-map", c["name"], group)
    # Custom claims are static values per group. Kanidm has no given_name/family_name,
    # so clients that require them (Defguard) get them from a per-person group. Only
    # declared claims are managed; the join is (re)set whenever a claim's values change.
    # REST shows each as `claim:group@spn:<join char>:"v1<join>v2"` (ssv join = " ").
    claims = {}
    for line in cur.get("oauth2_rs_claim_map", []):
        m = CLAIM_RE.match(line)
        if m:
            vals = sorted(v for v in m["values"].strip('"').split(m["sep"] or None) if v)
            claims.setdefault(m["claim"], {})[m["group"].split("@")[0]] = (m["sep"], vals)
    for claim, cm in c.get("claim_maps", {}).items():
        have = claims.get(claim, {})
        sep = JOIN_SEP[cm.get("join", "array")]
        for group, values in cm["groups"].items():
            if have.get(group) != (sep, sorted(values)):
                cli("system", "oauth2", "update-claim-map", c["name"], claim, group, *values)
                cli("system", "oauth2", "update-claim-map-join", c["name"], claim, cm.get("join", "array"))
        for group in sorted(set(have) - set(cm["groups"])):
            cli("system", "oauth2", "delete-claim-map", c["name"], claim, group)
    if c.get("purge_claim_maps", False):
        declared = c.get("claim_maps", {})
        for claim in sorted(claims):
            for group in sorted(claims[claim]):
                if group not in declared.get(claim, {}).get("groups", {}):
                    cli("system", "oauth2", "delete-claim-map", c["name"], claim, group)
    image = c.get("image")
    if image:
        path = os.path.join(logo_dir, image)
        if not os.path.exists(path):
            sys.stderr.write(f"Logo not found: {path}\n")
            sys.exit(1)
        with open(path, "rb") as f:
            want = f.read()
        if get_image(c["name"]) != want:
            cli("system", "oauth2", "set-image", c["name"], path)

for g in spec.get("groups", []):
    if g.get("state") == "absent" and get(f"/v1/group/{g['name']}") is not None:
        cli("group", "delete", g["name"])

secrets = {}
if spec.get("secrets"):
    for c in spec.get("oauth2", []):
        r = subprocess.run(TOOLS + ["system", "oauth2", "show-basic-secret", c["name"], "-D", "idm_admin"],
                           capture_output=True, text=True, check=True)
        lines = [ln.strip() for ln in r.stdout.splitlines() if ln.strip()]
        secrets[c["name"]] = lines[-1] if lines else ""

print(json.dumps({"changes": changes, "secrets": secrets}))
