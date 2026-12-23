#!/usr/bin/env python3
"""Checks the command line of a real app:
python3 tests/cli.py "<path to Screenshot Note (Local).app>" <folder ID> "<directory of that folder>" [--restart]

Needs a Mac with a display and screen recording allowed for that app, so it does not run on CI. Takes one screenshot of
the whole screen, checks the saved note and deletes it again; the area selection opens for a moment. Give it a folder
that is not in the cloud (the screenshot would be uploaded) and saves each note to its own file. `--restart` also
quits the app to check the folder list without it; the next command starts it again.
Not covered: Esc in the area selection, recording. See docs/CLI.md for the exit codes.
"""

import json
import plistlib
import re
import subprocess
import sys
import time
import uuid
from pathlib import Path

if len(sys.argv) < 4:
    sys.exit(__doc__)
app, folder, notes = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
assert notes.is_dir(), f"{notes} is not a directory"
info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
bundle = info["CFBundleIdentifier"]
if not bundle.endswith((".local", ".staging")):
    sys.exit("Use a local or staging build, not the production app.")
binary = str(app / "Contents/MacOS" / info["CFBundleExecutable"])


def run(*args, code=0):
    result = subprocess.run([binary, *args], capture_output=True, text=True, timeout=60)
    assert result.returncode == code, f"{args}: exit {result.returncode}, expected {code}: {result.stderr.strip()}"
    return result.stdout


def running():
    return subprocess.run(["pgrep", "-f", re.escape(binary) + "$"], capture_output=True).returncode == 0


def wait(condition, message, seconds=20):
    end = time.time() + seconds
    while not (value := condition()):
        assert time.time() < end, message
        time.sleep(0.2)
    return value


# An unknown folder is refused before anything is captured; starts the app when it is not running.
unknown = ["--capture", "--save-now", "--folder", "no-such-folder"]
before = set(notes.rglob("*"))
run(*unknown, code=4)
assert set(notes.rglob("*")) == before, "an unknown folder still saved something"
folders = run("--list-folders")
assert folders.count("\n") == 1 and folders.endswith("\n"), "the folder list is not one line"
assert folders.strip() == json.dumps(
    json.loads(folders), sort_keys=True, separators=(",", ":"), ensure_ascii=False
).replace("/", "\\/"), "the folder list is not plain JSON with sorted keys"
assert all(set(folder) == {"id", "name"} for folder in json.loads(folders)) 
assert folder in [item["id"] for item in json.loads(folders)], f"no folder {folder} in {folders}"
print("PASS: --list-folders prints one line of JSON; an unknown folder exits with 4")

for wrong in (["--capture", "--no-such-option"], ["--fullscreen"], ["--record", "--seconds", "7"]):
    run(*wrong, code=64)
run("--capture", "--title", "x" * 201, code=64)
print("PASS: wrong options and a long title exit with 64")

selection = subprocess.Popen([binary, "--capture", "--save-now"], stderr=subprocess.DEVNULL)
try:
    time.sleep(1.5)
    assert selection.poll() is None, "the area selection ended; a click or Esc cancels it, so leave the Mac alone and run this again"
    run("--capture", "--fullscreen", "--save-now", code=3)
finally:
    selection.terminate()
    selection.wait()
time.sleep(1)
print("PASS: a capture during another one exits with 3")

title, note = f"CLI test {uuid.uuid4().hex[:8]}", "Note from the command line, ěšč"
try:
    run("--capture", "--fullscreen", "--save-now", "--folder", folder, "--title", title, "--note", note)
    saved = wait(lambda: list(notes.rglob(f"*{title}*.md")), f"no note “{title}” in {notes}")
    files = list(notes.rglob(f"*{title}*"))
    assert len(saved) == 1 and note in saved[0].read_text(), "the note has another text"
    assert any(file.suffix == ".png" and file.stat().st_size > 10_000 for file in files), "the note has no screenshot"
finally:
    for file in list(notes.rglob(f"*{title}*")):
        file.unlink()
print("PASS: --capture --fullscreen --save-now saves a note with the title, the text and the screenshot")

if "--restart" in sys.argv:
    assert running(), "the running app was not found"
    subprocess.run(["osascript", "-e", f'tell application id "{bundle}" to quit'], check=True, timeout=30)
    wait(lambda: not running(), "the app did not quit")
    assert run("--list-folders") == folders, "the saved folder list differs from the one of the running app"
    time.sleep(1)
    assert not running(), "--list-folders started the app"
    run(*unknown, code=4)
    assert running(), "the command did not start the app"
    print("PASS: without the app the folder list is the same and does not start it; a capture command does")
