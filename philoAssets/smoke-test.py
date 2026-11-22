#!/usr/bin/env python3
"""External smoke test for the assets stack, run from any machine before and after a change.

Read-only and secret-free: it requests public URLs (through Cloudflare and directly at the
origin server) and never logs in or writes anything on the servers.

    ./smoke-test.py snapshot                     # run all checks, save a snapshot
    ./smoke-test.py compare <snapshot.json>      # run the same checks on the same pages, diff

The origin's public IP comes from --origin-ip or the ASSETS_ORIGIN_IP env var.
Exit code 1 when any check FAILs; CHANGED lines are differences from the snapshot to review.
"""

import argparse
import hashlib
import html
import http.client
import json
import os
import random
import re
import socket
import ssl
import sys
import time
import urllib.parse
from datetime import datetime, timezone

PORTAL = "www.philosophie.ch"
ASSETS = "assets.philosophie.ch"
FILEBROWSER = "fb-assets.philosophie.ch"
UA = "philo-assets-smoke-test/1.0"
TIMEOUT = 20
HEAD_BYTES = 65536          # bytes read (and hashed) from each asset; never the whole file
MIN_CERT_DAYS = 14
PICK = {"image": 3, "pdf": 2, "av": 1}
KINDS = {
    "image": {"webp", "png", "jpg", "jpeg", "gif", "svg"},
    "pdf": {"pdf"},
    "av": {"mp3", "mp4", "webm", "m4a", "mov", "oga", "ogg", "wav"},
}
# Response headers compared between runs (volatile ones such as date or cf-cache-status are not).
STABLE_HEADERS = ("content-type", "content-length", "cache-control", "x-robots-tag",
                  "x-content-type-options", "content-range", "location",
                  "cf-mitigated")  # set when Cloudflare challenged or blocked the request
ASSET_RE = re.compile(r"https://" + re.escape(ASSETS) + r"(/[^\"'\s<>)]+)")
SNAPSHOT_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "smoke-snapshots")


# ---------------------------------------------------------------- HTTP helpers

class PinnedHTTPS(http.client.HTTPSConnection):
    """HTTPS to a fixed IP, with SNI and certificate checks for the real hostname."""

    def __init__(self, host, ip, **kw):
        super().__init__(host, **kw)
        self._ip = ip

    def connect(self):
        sock = socket.create_connection((self._ip, self.port), self.timeout)
        self.sock = self._context.wrap_socket(sock, server_hostname=self.host)


def fetch(host, path, ip=None, scheme="https", headers=None, limit=HEAD_BYTES, host_header=None):
    """GET and return (status, headers, body); limit=None reads all, 0 reads nothing."""
    if scheme == "https":
        conn = PinnedHTTPS(host, ip, timeout=TIMEOUT) if ip else \
            http.client.HTTPSConnection(host, timeout=TIMEOUT)
    else:
        conn = http.client.HTTPConnection(ip or host, timeout=TIMEOUT)
    try:
        conn.request("GET", path, headers={"User-Agent": UA, "Host": host_header or host,
                                           **(headers or {})})
        resp = conn.getresponse()
        body = b"" if limit == 0 else resp.read(limit)
        return resp.status, {k.lower(): v for k, v in resp.getheaders()}, body
    finally:
        conn.close()


def observe(status, headers, body=None):
    obs = {"status": status}
    obs.update({h: headers[h] for h in STABLE_HEADERS if h in headers})
    if body is not None and status in (200, 206):
        obs["head_sha256"] = hashlib.sha256(body).hexdigest()[:16]
    return obs


def error_name(exc):
    return type(exc).__name__


# ---------------------------------------------------------------- results

class Results:
    def __init__(self):
        self.items = []  # (id, verdict, observed, detail)

    def add(self, cid, ok, observed, detail="", info=False):
        verdict = "INFO" if info else ("PASS" if ok else "FAIL")
        self.items.append((cid, verdict, observed, detail))
        print(f"{verdict:7} {cid}: {detail or short(observed)}", flush=True)

    def skip(self, cid, detail):
        self.items.append((cid, "SKIP", None, detail))
        print(f"{'SKIP':7} {cid}: {detail}", flush=True)

    def observed(self):
        return {cid: obs for cid, verdict, obs, _ in self.items if obs is not None}

    def failed(self):
        return [cid for cid, verdict, _, _ in self.items if verdict == "FAIL"]


def short(obs):
    return ", ".join(f"{k}={v}" for k, v in obs.items()) if isinstance(obs, dict) else str(obs)


# ---------------------------------------------------------------- discovery

def page_assets(url):
    """Signed asset links on a portal page: {path: (kind, path_with_query)}."""
    parts = urllib.parse.urlsplit(url)
    status, headers, body = fetch(parts.netloc, parts.path or "/", limit=None)
    if status != 200:
        mitigated = f", cf-mitigated={headers['cf-mitigated']}" if "cf-mitigated" in headers else ""
        print(f"  note: {url} returned {status}{mitigated}; no assets taken from it", flush=True)
        return {}
    found = {}
    for m in ASSET_RE.finditer(html.unescape(body.decode("utf-8", "replace"))):
        path, _, query = m.group(1).partition("?")
        if "md5=" not in query:
            continue
        ext = path.rsplit(".", 1)[-1].lower()
        kind = next((k for k, exts in KINDS.items() if ext in exts), None)
        if kind:
            found.setdefault(path, (kind, f"{path}?{query}"))
    return found


def discover(extra_pages, max_pages):
    """Pick assets of each kind from the home page, given pages and random sitemap pages."""
    picked = {}  # path -> {"kind", "page", "url_path"}

    def take(page, assets):
        for path, (kind, url_path) in assets.items():
            if sum(1 for a in picked.values() if a["kind"] == kind) < PICK[kind] and path not in picked:
                picked[path] = {"kind": kind, "page": page, "url_path": url_path}

    def complete():
        return all(sum(1 for a in picked.values() if a["kind"] == k) >= n for k, n in PICK.items())

    for page in [f"https://{PORTAL}/", *extra_pages]:
        take(page, page_assets(page))
    _, _, sitemap = fetch(PORTAL, "/sitemap.xml", limit=None)
    locs = re.findall(r"<loc>([^<]+)</loc>", sitemap.decode("utf-8", "replace"))
    random.shuffle(locs)
    for i, page in enumerate(locs[:max_pages], 1):
        if complete():
            break
        print(f"  discovering: page {i}/{max_pages}", end="\r", flush=True)
        take(page, page_assets(page))
        time.sleep(0.3)
    print(" " * 40, end="\r")
    return picked


def rediscover(snapshot):
    """Fresh signed links for the snapshot's assets, from the same pages."""
    fresh, by_page = {}, {}
    for path, a in snapshot["assets"].items():
        if a["page"] not in by_page:
            by_page[a["page"]] = page_assets(a["page"])
        if path in by_page[a["page"]]:
            fresh[path] = {**a, "url_path": by_page[a["page"]][path][1]}
    return fresh


# ---------------------------------------------------------------- checks

def check_chain(res, ip):
    for route, via in (("cloudflare", None), ("origin", ip)):
        cid = f"access-mode[{route}]"
        try:
            status, headers, body = fetch(ASSETS, "/.well-known/access-mode", ip=via)
            res.add(cid, status == 200 and body.strip() == b"signed_url", observe(status, headers))
        except Exception as e:
            res.add(cid, False, {"error": error_name(e)}, str(e))


def check_assets(res, ip, assets):
    sizes = {}
    images = sum(1 for a in assets.values() if a["kind"] == "image")
    res.add("discovery images", images > 0, {"found": images > 0},
            f"{images} image link(s) found on portal pages", info=images > 0)
    for path, a in sorted(assets.items(), key=lambda kv: (kv[1]["kind"], kv[0])):
        for route, via in (("cloudflare", None), ("origin", ip)):
            cid = f"asset[{route}] {a['kind']} {path}"
            try:
                status, headers, body = fetch(ASSETS, a["url_path"], ip=via)
                obs = observe(status, headers, body)
                res.add(cid, status == 200 and int(headers.get("content-length", "0")) > 0, obs)
                if status == 200:
                    sizes[path] = int(headers.get("content-length", "0"))
            except Exception as e:
                res.add(cid, False, {"error": error_name(e)}, str(e))
    if not any(a["kind"] == "av" for a in assets.values()):
        res.skip("asset av", "no audio/video link found; pass --page with a page that has one")
    return sizes


def check_range(res, ip, assets, sizes):
    if not sizes:
        res.skip("range", "no asset served, nothing to test")
        return
    path = max(sizes, key=sizes.get)
    for route, via in (("cloudflare", None), ("origin", ip)):
        cid = f"range[{route}] {path}"
        try:
            status, headers, body = fetch(ASSETS, assets[path]["url_path"], ip=via,
                                          headers={"Range": "bytes=0-1023"})
            ok = status == 206 and len(body) == 1024 and \
                headers.get("content-range", "").startswith("bytes 0-1023/")
            res.add(cid, ok, observe(status, headers, body))
        except Exception as e:
            res.add(cid, False, {"error": error_name(e)}, str(e))


def check_protection(res, ip, assets):
    path = next((p for p, a in sorted(assets.items()) if a["kind"] == "image"), None)
    if not path:
        res.skip("protection", "no image link found")
        return
    query = urllib.parse.parse_qs(assets[path]["url_path"].partition("?")[2])
    tampered = f"{path}?md5=AAAAAAAAAAAAAAAAAAAAAA&expires={query.get('expires', ['0'])[0]}"
    for name, url_path in (("unsigned", path), ("tampered", tampered)):
        for route, via in (("cloudflare", None), ("origin", ip)):
            cid = f"protection[{route}] {name}"
            try:
                # The 403 must come from nginx-static (its error page names nginx), not from
                # a Cloudflare block or challenge page, which is also a 403.
                status, headers, body = fetch(ASSETS, url_path, ip=via, limit=4096)
                from_nginx = b"<center>nginx" in body
                res.add(cid, status == 403 and from_nginx, {"status": status, "from_nginx": from_nginx},
                        "" if from_nginx or status != 403 else "403 not from nginx-static (Cloudflare block?)")
            except Exception as e:
                res.add(cid, False, {"error": error_name(e)}, str(e))


def check_tls(res, ip):
    for host in (ASSETS, FILEBROWSER):
        cid = f"tls[origin] {host}"
        ctx = ssl.create_default_context()
        ctx.set_alpn_protocols(["h2", "http/1.1"])
        try:
            with socket.create_connection((ip, 443), TIMEOUT) as sock, \
                    ctx.wrap_socket(sock, server_hostname=host) as tls:
                cert, alpn = tls.getpeercert(), tls.selected_alpn_protocol()
            days = int((ssl.cert_time_to_seconds(cert["notAfter"]) - time.time()) // 86400)
            issuer = dict(x[0] for x in cert["issuer"]).get("organizationName", "?")
            obs = {"issuer": issuer, "alpn": alpn}
            res.add(cid, days >= MIN_CERT_DAYS, obs, f"{short(obs)}, expires in {days} days")
        except Exception as e:
            res.add(cid, False, {"error": error_name(e)}, str(e))


def check_edges(res, ip):
    # Port 80 redirects to HTTPS.
    try:
        status, headers, _ = fetch(ASSETS, "/smoke-test", ip=ip, scheme="http", limit=0)
        res.add("http80[origin] redirect", status in (301, 308) and
                headers.get("location", "").startswith(f"https://{ASSETS}/"), observe(status, headers))
    except Exception as e:
        res.add("http80[origin] redirect", False, {"error": error_name(e)}, str(e))
    # Let's Encrypt HTTP-01 path reaches NPM (a redirect is fine, Let's Encrypt follows it).
    try:
        status, _, _ = fetch(ASSETS, "/.well-known/acme-challenge/smoke-test", ip=ip, scheme="http", limit=0)
        res.add("http80[origin] acme-challenge", status < 500, {"status": status})
    except Exception as e:
        res.add("http80[origin] acme-challenge", False, {"error": error_name(e)}, str(e))
    # Bare IP gets no response at all (NPM default site set to 444).
    try:
        status, _, _ = fetch(ip, "/", ip=ip, scheme="http", limit=0)
        res.add("bare-ip[origin] http", False, {"status": status}, f"answered {status}, expected no response")
    except (http.client.RemoteDisconnected, ConnectionResetError):
        res.add("bare-ip[origin] http", True, {"result": "no response"})
    except Exception as e:
        res.add("bare-ip[origin] http", False, {"error": error_name(e)}, str(e))
    # Unknown hostname over TLS is refused during the handshake.
    ctx = ssl.create_default_context()
    ctx.check_hostname, ctx.verify_mode = False, ssl.CERT_NONE
    try:
        with socket.create_connection((ip, 443), TIMEOUT) as sock, \
                ctx.wrap_socket(sock, server_hostname="smoke-test.invalid"):
            res.add("bogus-sni[origin] tls", False, {"result": "handshake accepted"})
    except ssl.SSLError:
        res.add("bogus-sni[origin] tls", True, {"result": "handshake refused"})
    except Exception as e:
        res.add("bogus-sni[origin] tls", False, {"error": error_name(e)}, str(e))
    # Admin UI port is not reachable from outside.
    try:
        socket.create_connection((ip, 81), 5).close()
        res.add("port81[origin] closed", False, {"result": "open"}, "NPM admin port reachable from outside")
    except OSError:
        res.add("port81[origin] closed", True, {"result": "unreachable"})


def check_filebrowser(res, ip):
    for route, via in (("cloudflare", None), ("origin", ip)):
        cid = f"filebrowser[{route}] login page"
        try:
            status, headers, body = fetch(FILEBROWSER, "/", ip=via)
            res.add(cid, status == 200 and b"FileBrowser" in body,
                    {"status": status, "content-type": headers.get("content-type")})
        except Exception as e:
            res.add(cid, False, {"error": error_name(e)}, str(e))


# ---------------------------------------------------------------- main

def run_checks(ip, assets):
    res = Results()
    check_chain(res, ip)
    sizes = check_assets(res, ip, assets)
    check_range(res, ip, assets, sizes)
    check_protection(res, ip, assets)
    check_tls(res, ip)
    check_edges(res, ip)
    check_filebrowser(res, ip)
    return res


def compare(before, now):
    changes = []
    for cid, old in before.items():
        new = now.get(cid)
        if new is None:
            changes.append(f"{cid}: not run this time")
            continue
        for key in sorted(set(old) | set(new)):
            if old.get(key) != new.get(key):
                changes.append(f"{cid}: {key}: {old.get(key)} -> {new.get(key)}")
    changes += [f"{cid}: new check" for cid in now if cid not in before]
    return changes


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("mode", choices=["snapshot", "compare"])
    ap.add_argument("snapshot_file", nargs="?", help="snapshot to compare against (compare mode)")
    ap.add_argument("--origin-ip", default=os.environ.get("ASSETS_ORIGIN_IP"),
                    help="public IP of the assets server (default: $ASSETS_ORIGIN_IP)")
    ap.add_argument("--page", action="append", default=[],
                    help="extra portal page to take assets from (snapshot mode, repeatable)")
    ap.add_argument("--max-pages", type=int, default=40,
                    help="random sitemap pages to scan for missing asset kinds (default 40)")
    args = ap.parse_args()
    if not args.origin_ip:
        ap.error("the origin IP is required: --origin-ip or ASSETS_ORIGIN_IP")
    if args.mode == "compare" and not args.snapshot_file:
        ap.error("compare needs the snapshot file")

    if args.mode == "snapshot":
        assets = discover(args.page, args.max_pages)
        counts = {k: sum(1 for a in assets.values() if a["kind"] == k) for k in PICK}
        print("Assets: " + ", ".join(f"{k}={n}" for k, n in counts.items()) + "\n")
        res = run_checks(args.origin_ip, assets)
        os.makedirs(SNAPSHOT_DIR, exist_ok=True)
        out = os.path.join(SNAPSHOT_DIR, datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ") + ".json")
        with open(out, "w") as f:
            json.dump({"created": datetime.now(timezone.utc).isoformat(timespec="seconds"),
                       "assets": {p: {"kind": a["kind"], "page": a["page"]} for p, a in assets.items()},
                       "results": res.observed()}, f, indent=1)
        print(f"\nSnapshot saved: {out}")
    else:
        with open(args.snapshot_file) as f:
            snapshot = json.load(f)
        assets = rediscover(snapshot)
        for path in sorted(set(snapshot["assets"]) - set(assets)):
            print(f"{'SKIP':7} {path}: no longer linked from {snapshot['assets'][path]['page']}")
        print(f"Comparing with snapshot from {snapshot['created']}\n")
        res = run_checks(args.origin_ip, assets)
        gone = {cid for cid in snapshot["results"] if any(p in cid for p in set(snapshot["assets"]) - set(assets))}
        changes = compare({k: v for k, v in snapshot["results"].items() if k not in gone}, res.observed())
        print(f"\n{len(changes)} difference(s) from the snapshot" + (":" if changes else ""))
        for line in changes:
            print(f"CHANGED {line}")

    failed = res.failed()
    print(f"\n{len(failed)} check(s) failed" + (": " + ", ".join(failed) if failed else ""))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
