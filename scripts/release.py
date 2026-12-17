#!/usr/bin/env python3
"""Plan nightly release candidates and weekly promotions from Conventional Commits.

  release.py rc [--force]             -> next vX.Y.Z-rc.N if HEAD has releasable changes (--force: any new commit)
  release.py promote --min-age-days 7 -> oldest-enough newest RC to promote to vX.Y.Z
  release.py staging [--if-changed]   -> staging build of HEAD, versioned after the nearest tag
  release.py hotfix                   -> patch release of a release/* branch cut from the latest stable tag

Results are printed as key=value lines (and appended to $GITHUB_OUTPUT when set).
Release notes are written to the file given by --notes.
"""
import argparse
import datetime as dt
import json
import os
import re
import subprocess
import sys

STABLE = re.compile(r"^v(\d+)\.(\d+)\.(\d+)$")
RC = re.compile(r"^v(\d+)\.(\d+)\.(\d+)-rc\.(\d+)$")
HEADER = re.compile(r"^(?P<type>[a-z]+)(?:\((?P<scope>[^)]*)\))?(?P<bang>!)?: (?P<subject>.+)$")
STAGING_ASSETS = {"Screenshot-Note-staging.dmg", "Screenshot-Note-staging.dmg.sha256"}
RELEASABLE = {"feat", "fix", "perf", "revert"}
SECTIONS = [("breaking", "Breaking Changes"), ("feat", "Features"), ("fix", "Bug Fixes"), ("perf", "Performance"), ("revert", "Reverts"),
            ("other", "Other Changes")]


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout


def parse_commit(subject, body):
    """Return (type, scope, subject, breaking) or None for non-conventional commits."""
    match = HEADER.match(subject.strip())
    if not match:
        return None
    breaking = bool(match["bang"]) or bool(re.search(r"^BREAKING[ -]CHANGE:", body, re.M))
    return match["type"], match["scope"], match["subject"], breaking


def bump(version, commits):
    """Semver bump from parsed commits; None when nothing is releasable."""
    major, minor, patch = version
    if any(c[3] for c in commits):
        return (major + 1, 0, 0)
    if any(c[0] == "feat" for c in commits):
        return (major, minor + 1, 0)
    if any(c[0] in RELEASABLE for c in commits):
        return (major, minor, patch + 1)
    return None


def notes(commits, title):
    lines = [f"## {title}", ""]
    for key, heading in SECTIONS:
        items = [c for c in commits if (c[3] if key == "breaking" else c[0] == key and not c[3])]
        if items:
            lines += [f"### {heading}", ""]
            lines += [f"- {f'**{c[1]}:** ' if c[1] else ''}{c[2]}" for c in items]
            lines.append("")
    return "\n".join(lines).rstrip() + "\n"


def commits_between(start, end):
    """Parsed non-merge commits in start..end (start may be None).

    Commits without a Conventional Commits header (e.g. a PR merged past the title check)
    come back as type "other": listed in the notes, never releasable on their own.
    """
    rng = f"{start}..{end}" if start else end
    raw = git("log", "--no-merges", "--format=%s%x1f%b%x1e", rng)
    entries = [entry.strip("\n").split("\x1f", 1) for entry in raw.split("\x1e") if entry.strip()]
    return [parse_commit(*entry) or ("other", None, entry[0].strip(), False) for entry in entries]


def tags():
    return git("tag", "--list", "v*").split()


def latest_stable(all_tags):
    stable = sorted((tuple(map(int, m.groups())), t) for t in all_tags if (m := STABLE.match(t)))
    return stable[-1] if stable else ((0, 0, 0), None)


def fmt(version):
    return ".".join(map(str, version))


def notarized(tag):
    """Only commits that carry the packaging script produce notarized DMGs."""
    return subprocess.run(["git", "cat-file", "-e", f"{tag}:scripts/package-dmg.sh"], capture_output=True).returncode == 0


def build_number(ref):
    return git("rev-list", "--count", "--first-parent", ref).strip()


CHERRY = re.compile(r"^\(cherry picked from commit ([0-9a-f]{40})\)$", re.M)


def cherry_sources(start, end):
    """{commit: source on main or None} for commits in start..end, from cherry-pick -x trailers."""
    raw = git("log", "--format=%H%x1f%B%x1e", f"{start}..{end}")
    entries = [e.strip("\n").split("\x1f", 1) for e in raw.split("\x1e") if e.strip()]
    return {sha: (m[-1] if (m := CHERRY.findall(body)) else None) for sha, body in entries}


def is_ancestor(commit, ref):
    return subprocess.run(["git", "merge-base", "--is-ancestor", commit, ref], capture_output=True).returncode == 0


def missing_hotfixes(stable_tag, sha):
    """Hotfix sources on main that the stable release has but the RC at sha lacks."""
    if not stable_tag or is_ancestor(stable_tag, sha):
        return []
    base = git("merge-base", stable_tag, sha).strip()
    return [src for src in cherry_sources(base, stable_tag).values() if src and not is_ancestor(src, sha)]


def plan_rc(head, force=False):
    all_tags = tags()
    stable_version, stable_tag = latest_stable(all_tags)
    # An RC whose version a hotfix has taken meanwhile cannot be promoted; the same commit gets a higher RC.
    live = [t for t in git("tag", "--points-at", head).split() if STABLE.match(t) or ((m := RC.match(t)) and tuple(map(int, m.groups()[:3])) > stable_version)]
    if live:
        return {"release": "false", "reason": "HEAD is already tagged"}
    try:
        previous = git("describe", "--tags", "--abbrev=0", "--match", "v*", head).strip()
    except subprocess.CalledProcessError:
        previous = None
    if (m := RC.match(previous or "")) and tuple(map(int, m.groups()[:3])) <= stable_version:
        previous = stable_tag
    new = commits_between(previous, head)
    # A manual --force releases commits without feat/fix too (otherwise no RC would ever take them), but only when there are new ones.
    if not bump((0, 0, 0), new) and not (force and new):
        return {"release": "false", "reason": f"no feat/fix/perf/revert since {previous}"}
    version = bump(stable_version, commits_between(stable_tag, head)) or bump(stable_version, [("fix", None, "", False)])
    rc = max((int(m[4]) for t in all_tags if (m := RC.match(t)) and tuple(map(int, m.groups()[:3])) == version), default=0) + 1
    tag = f"v{fmt(version)}-rc.{rc}"
    return {
        "release": "true", "tag": tag, "version": fmt(version), "build": build_number(head), "sha": git("rev-parse", head).strip(),
        "notes_body": notes(commits_between(previous, head), f"Changes since {previous}" if previous else "Changes"),
    }


def plan_promote(min_age_days, now=None):
    now = now or dt.datetime.now(dt.timezone.utc)
    stable_version, stable_tag = latest_stable(tags())
    releases = json.loads(subprocess.run(["gh", "release", "list", "--limit", "200", "--json", "tagName,isPrerelease,publishedAt"], check=True, capture_output=True, text=True).stdout)
    candidates = []
    for release in releases:
        match = RC.match(release["tagName"])
        if not (match and release["isPrerelease"] and release["publishedAt"]):
            continue
        version, number = tuple(map(int, match.groups()[:3])), int(match[4])
        published = dt.datetime.fromisoformat(release["publishedAt"].replace("Z", "+00:00"))
        # An RC built before the hotfix's fix would bring the bug back.
        if (version > stable_version and now - published >= dt.timedelta(days=min_age_days) and notarized(release["tagName"])
                and not missing_hotfixes(stable_tag, release["tagName"])):
            candidates.append((version, number, release["tagName"]))
    if not candidates:
        return {"release": "false", "reason": f"no notarized release candidate newer than v{fmt(stable_version)} is {min_age_days}+ days old"}
    version, _, rc_tag = max(candidates)
    sha = git("rev-list", "-n", "1", rc_tag).strip()
    title = f"Changes since {stable_tag}" if stable_tag else "Changes"
    return {"release": "true", "tag": f"v{fmt(version)}", "version": fmt(version), "rc_tag": rc_tag, "sha": sha,
            "notes_body": notes(commits_between(stable_tag, sha), title)}


def plan_hotfix(head, main_ref="origin/main"):
    """Patch release from a hotfix branch; only on top of the newest stable line."""
    if any(t for t in git("tag", "--points-at", head).split() if STABLE.match(t) or RC.match(t)):
        return {"release": "false", "reason": "HEAD is already tagged"}
    stable_version, stable_tag = latest_stable(tags())
    base_version, base_tag = latest_stable(git("tag", "--merged", head, "--list", "v*").split())
    if base_tag is None or base_tag != stable_tag:
        return {"release": "false", "reason": f"hotfix must build on the latest stable {stable_tag}, branch has {base_tag}"}
    # The branch must start directly from the tag, otherwise it carries unreleased commits from main.
    sources = cherry_sources(base_tag, head)
    if any(is_ancestor(c, main_ref) for c in sources):
        return {"release": "false", "reason": f"branch contains commits from {main_ref}; cut it from {base_tag}"}
    # A fix goes to main first; promote then checks that the RC contains it.
    unsourced = [c[:7] for c, src in sources.items() if not (src and is_ancestor(src, main_ref))]
    if unsourced:
        return {"release": "false", "reason": f"commits {', '.join(unsourced)} are not cherry-picked (-x) from {main_ref}"}
    commits = commits_between(base_tag, head)
    if any(c[3] for c in commits):
        return {"release": "false", "reason": "breaking change cannot ship as a hotfix"}
    if not bump((0, 0, 0), commits):
        return {"release": "false", "reason": f"no feat/fix/perf/revert since {base_tag}"}
    version = (base_version[0], base_version[1], base_version[2] + 1)
    build = build_number(head)
    # Sparkle compares the build; the next release from main must have a higher number.
    if int(build) >= int(build_number(main_ref)):
        return {"release": "false", "reason": f"hotfix build {build} is not below {main_ref} build {build_number(main_ref)}"}
    return {
        "release": "true", "tag": f"v{fmt(version)}", "version": fmt(version), "build": build, "sha": git("rev-parse", head).strip(),
        "notes_body": notes(commits, f"Hotfix since {base_tag}"),
    }


def plan_staging(head, if_changed=False):
    sha = git("rev-parse", head).strip()
    if if_changed:
        # Only a complete release is skipped; after a failed upload it is built again.
        current = subprocess.run(["gh", "release", "view", "staging", "--json", "body,assets"], capture_output=True, text=True)
        if current.returncode == 0:
            data = json.loads(current.stdout)
            assets = {a["name"] for a in data["assets"]}
            if sha in data["body"] and STAGING_ASSETS <= assets:
                return {"release": "false", "reason": f"staging already built from {sha}"}
    try:
        tag = git("describe", "--tags", "--abbrev=0", "--match", "v*", head).strip()
    except subprocess.CalledProcessError:
        tag = ""
    match = STABLE.match(tag) or RC.match(tag)
    version = fmt(tuple(map(int, match.groups()[:3]))) if match else "0.0.0"
    return {"release": "true", "tag": "staging", "version": version, "build": build_number(head), "sha": sha}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["rc", "staging", "promote", "hotfix"])
    parser.add_argument("--if-changed", action="store_true")
    parser.add_argument("--force", action="store_true", help="rc: release even without feat/fix/perf/revert commits")
    parser.add_argument("--head", default="HEAD")
    parser.add_argument("--main-ref", default="origin/main")
    parser.add_argument("--min-age-days", type=float, default=7)
    parser.add_argument("--notes", default="release-notes.md")
    args = parser.parse_args()
    if args.mode == "rc":
        result = plan_rc(args.head, args.force)
    elif args.mode == "hotfix":
        result = plan_hotfix(args.head, args.main_ref)
    elif args.mode == "staging":
        result = plan_staging(args.head, args.if_changed)
    else:
        result = plan_promote(args.min_age_days)
    body = result.pop("notes_body", None)
    if body is not None:
        with open(args.notes, "w") as handle:
            handle.write(body)
        result["notes"] = args.notes
    output = "\n".join(f"{key}={value}" for key, value in result.items())
    print(output)
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a") as handle:
            handle.write(output + "\n")


if __name__ == "__main__":
    sys.exit(main())
