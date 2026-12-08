#!/usr/bin/env python3
"""Pull upstream signatures into zot for every mirrored image.

zot syncs signatures and other referrers on demand: only when a client asks for them.
This walks the local catalog and asks for each tagged image's cosign signature and
attestation (legacy sha256-<digest>.sig/.att tags) and its OCI referrers, so zot copies
whatever the upstream registry publishes. Missing signatures (404) are normal.
"""
import http.client
import json
import sys
import urllib.error
import urllib.request

ZOT = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:5000"
MANIFEST_TYPES = ", ".join([
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.docker.distribution.manifest.v2+json",
])


def request(path, method="GET", accept=MANIFEST_TYPES):
    req = urllib.request.Request(ZOT + path, method=method, headers={"Accept": accept})
    try:
        with urllib.request.urlopen(req, timeout=300) as resp:
            return resp.status, resp.headers, resp.read()
    except urllib.error.HTTPError as err:
        return err.code, err.headers, b""
    except (OSError, http.client.HTTPException) as err:
        print(f"{method} {path}: {err}", file=sys.stderr)
        return 0, {}, b""


def main():
    _, _, body = request("/v2/_catalog", accept="application/json")
    found = total = 0
    for repo in json.loads(body).get("repositories", []):
        _, _, body = request(f"/v2/{repo}/tags/list", accept="application/json")
        tags = json.loads(body or b"{}").get("tags") or []
        for tag in tags:
            if tag.startswith("sha256-"):
                continue
            status, headers, _ = request(f"/v2/{repo}/manifests/{tag}", method="HEAD")
            digest = headers.get("Docker-Content-Digest") if status == 200 else None
            if not digest:
                continue
            total += 1
            legacy = digest.replace(":", "-")
            for suffix in ("sig", "att"):
                status, _, _ = request(f"/v2/{repo}/manifests/{legacy}.{suffix}")
                found += status == 200
            request(f"/v2/{repo}/referrers/{digest}", accept="application/vnd.oci.image.index.v1+json")
    print(f"checked {total} images, {found} cosign signatures/attestations present")


if __name__ == "__main__":
    main()
