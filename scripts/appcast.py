#!/usr/bin/env python3
"""Build the Sparkle appcast from GitHub releases and their .sparkle metadata assets.

  appcast.py sparkle-meta DMG VERSION BUILD < sign_update-output > DMG.sparkle
  appcast.py feed --repo OWNER/NAME --out appcast.xml
  appcast.py sign appcast.xml   (SPARKLE_ED_PRIVATE_KEY, SPARKLE_ED_PUBLIC_KEY in env)

Stable releases (vX.Y.Z) become items without a channel, release candidates
(vX.Y.Z-rc.N) items in the "rc" channel. Releases without a .sparkle asset
(older ones, the rolling staging build) are skipped. The feed is signed afterwards
with `sign`, so it must not change after that.

`sign` does what Sparkle's macOS-only `sign_update` does to an XML feed: an Ed25519
signature over the file bytes, appended as a sparkle-signatures comment. It uses
OpenSSL, so the appcast can be built on Linux runners.
"""
import argparse
import base64
import binascii
import email.utils
import datetime as dt
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.request
from xml.sax.saxutils import escape, quoteattr

STABLE = re.compile(r"^v(\d+)\.(\d+)\.(\d+)$")
RC = re.compile(r"^v(\d+)\.(\d+)\.(\d+)-rc\.(\d+)$")
SIGNATURE = re.compile(r'^sparkle:edSignature="([A-Za-z0-9+/=]+)" length="(\d+)"$')
DMG = re.compile(r"^Screenshot-Note-(\d+\.\d+\.\d+)\.dmg$")
MINIMUM_SYSTEM = "13.0"
KEEP = {"stable": 10, "rc": 5}


def sparkle_meta(dmg, version, build, signed):
    """Metadata JSON from sign_update output; checks it matches the DMG name and version."""
    match = SIGNATURE.match(signed.strip())
    name = DMG.match(dmg)
    if not match:
        raise ValueError("Unexpected sign_update output")
    if not name or name[1] != version:
        raise ValueError("DMG name must be Screenshot-Note-<version>.dmg")
    if not re.fullmatch(r"[1-9]\d{0,8}", build):
        raise ValueError("Build must be a positive integer")
    return {"file": dmg, "version": version, "build": build, "edSignature": match[1], "length": int(match[2])}


def channel(tag):
    if STABLE.match(tag):
        return "stable"
    if RC.match(tag):
        return "rc"
    return None


def items(releases, metadata):
    """Appcast entries, newest first, limited per channel.

    releases: GitHub release objects; metadata: {asset download URL: parsed .sparkle JSON}.
    """
    picked = {"stable": [], "rc": []}
    for release in sorted(releases, key=lambda r: r["published_at"] or "", reverse=True):
        kind = channel(release["tag_name"])
        if release.get("draft") or kind is None or release["prerelease"] != (kind == "rc"):
            continue
        assets = {a["name"]: a["browser_download_url"] for a in release["assets"]}
        meta = next((metadata[url] for name, url in assets.items() if name.endswith(".dmg.sparkle") and url in metadata), None)
        if meta is None or meta["file"] not in assets or len(picked[kind]) >= KEEP[kind]:
            continue
        if not release["tag_name"].startswith(f"v{meta['version']}"):
            raise ValueError(f"{release['tag_name']}: metadata is for {meta['version']}")
        picked[kind].append({
            "title": f"Screenshot Note {release['tag_name'][1:]}",
            "channel": kind,
            "published": release["published_at"],
            "notes": release["html_url"],
            "url": assets[meta["file"]],
            "version": meta["build"],
            "short": meta["version"],
            "signature": meta["edSignature"],
            "length": meta["length"],
        })
    return sorted(picked["stable"] + picked["rc"], key=lambda i: i["published"], reverse=True)


def render(entries, link):
    out = ['<?xml version="1.0" encoding="utf-8"?>',
           '<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">',
           "<channel>", "<title>Screenshot Note</title>", f"<link>{escape(link)}</link>"]
    for e in entries:
        date = email.utils.format_datetime(dt.datetime.fromisoformat(e["published"].replace("Z", "+00:00")))
        out += ["<item>", f"<title>{escape(e['title'])}</title>", f"<pubDate>{date}</pubDate>"]
        if e["channel"] == "rc":
            out.append("<sparkle:channel>rc</sparkle:channel>")
        out += [f"<sparkle:version>{escape(e['version'])}</sparkle:version>",
                f"<sparkle:shortVersionString>{escape(e['short'])}</sparkle:shortVersionString>",
                f"<sparkle:minimumSystemVersion>{MINIMUM_SYSTEM}</sparkle:minimumSystemVersion>",
                f"<sparkle:fullReleaseNotesLink>{escape(e['notes'])}</sparkle:fullReleaseNotesLink>",
                f"<enclosure url={quoteattr(e['url'])} length=\"{e['length']}\" type=\"application/octet-stream\" sparkle:edSignature={quoteattr(e['signature'])}/>",
                "</item>"]
    out += ["</channel>", "</rss>"]
    return "\n".join(out) + "\n"


# DER headers of Ed25519 keys (RFC 8410); 32 key bytes follow them.
PRIVATE_DER = bytes.fromhex("302e020100300506032b657004220420")
PUBLIC_DER = bytes.fromhex("302a300506032b6570032100")
SIGNATURES = "<!-- sparkle-signatures:"


def ed_key(value, name):
    try:
        raw = base64.b64decode(value.strip(), validate=True)
    except binascii.Error:
        raw = b""
    # Sparkle exports a 32-byte seed; the older 96-byte format does not contain the seed.
    if len(raw) != 32:
        raise ValueError(f"{name} must be a base64 32-byte Ed25519 key")
    return raw


def pem(der, kind):
    body = base64.encodebytes(der).decode().strip()
    return f"-----BEGIN {kind}-----\n{body}\n-----END {kind}-----\n"


def openssl(*args):
    return subprocess.run(["openssl", "pkeyutl", *args], capture_output=True)


def sign_feed(data, private_key, public_key):
    """Signed feed bytes in sign_update's format; the signature is verified with the public key."""
    if SIGNATURES.encode() in data:
        raise ValueError("Feed is already signed")
    seed, public = ed_key(private_key, "SPARKLE_ED_PRIVATE_KEY"), ed_key(public_key, "SPARKLE_ED_PUBLIC_KEY")
    with tempfile.TemporaryDirectory() as tmp:
        paths = {name: os.path.join(tmp, name) for name in ("key.pem", "pub.pem", "data", "sig")}
        # The private key goes only into a 0600 file in a temporary directory.
        fd = os.open(paths["key.pem"], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(pem(PRIVATE_DER + seed, "PRIVATE KEY"))
        with open(paths["pub.pem"], "w") as f:
            f.write(pem(PUBLIC_DER + public, "PUBLIC KEY"))
        with open(paths["data"], "wb") as f:
            f.write(data)
        signed = openssl("-sign", "-rawin", "-inkey", paths["key.pem"], "-in", paths["data"], "-out", paths["sig"])
        if signed.returncode != 0:
            raise ValueError("openssl could not sign the feed: " + signed.stderr.decode(errors="replace").strip()[:300])
        # A different public key in the app would reject the signed feed.
        verified = openssl("-verify", "-rawin", "-pubin", "-inkey", paths["pub.pem"], "-in", paths["data"], "-sigfile", paths["sig"])
        if verified.returncode != 0:
            raise ValueError("Signature does not verify with SPARKLE_ED_PUBLIC_KEY")
        with open(paths["sig"], "rb") as f:
            signature = f.read()
    if len(signature) != 64:
        raise ValueError("Unexpected Ed25519 signature length")
    trailer = f"{SIGNATURES}\nedSignature: {base64.b64encode(signature).decode()}\nlength: {len(data)}\n-->\n"
    return data + trailer.encode()


def fetch(url, token, accept="application/vnd.github+json"):
    request = urllib.request.Request(url, headers={"Accept": accept, "Authorization": f"Bearer {token}", "User-Agent": "screenshot-note-appcast"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return response.read()


def feed(repo, token):
    releases = []
    for page in range(1, 6):
        batch = json.loads(fetch(f"https://api.github.com/repos/{repo}/releases?per_page=100&page={page}", token))
        releases += batch
        if len(batch) < 100:
            break
    metadata = {}
    for release in releases:
        for asset in release["assets"]:
            if asset["name"].endswith(".dmg.sparkle"):
                # The asset API returns the content even for fresh releases, where the CDN may not have the file yet.
                metadata[asset["browser_download_url"]] = json.loads(fetch(asset["url"], token, "application/octet-stream"))
    return render(items(releases, metadata), f"https://github.com/{repo}/releases")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    meta = sub.add_parser("sparkle-meta")
    meta.add_argument("dmg")
    meta.add_argument("version")
    meta.add_argument("build")
    cast = sub.add_parser("feed")
    cast.add_argument("--repo", required=True)
    cast.add_argument("--out", required=True)
    sign = sub.add_parser("sign")
    sign.add_argument("file")
    args = parser.parse_args()
    try:
        if args.command == "sparkle-meta":
            print(json.dumps(sparkle_meta(os.path.basename(args.dmg), args.version, args.build, sys.stdin.read())))
        elif args.command == "sign":
            with open(args.file, "rb") as f:
                signed = sign_feed(f.read(), os.environ.get("SPARKLE_ED_PRIVATE_KEY", ""), os.environ.get("SPARKLE_ED_PUBLIC_KEY", ""))
            with open(args.file, "wb") as f:
                f.write(signed)
            print("Appcast signed and verified")
        else:
            xml = feed(args.repo, os.environ["GH_TOKEN"])
            with open(args.out, "w", encoding="utf-8") as f:
                f.write(xml)
            print(f"Appcast: {xml.count('<item>')} items")
    except ValueError as error:
        sys.exit(str(error))
