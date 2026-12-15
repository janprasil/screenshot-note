#!/bin/zsh
# Licences of the app and the code it bundles (MIT requires the notice in every copy).
# Usage: scripts/third-party-notices.sh <output file>; run after swift build, which checks out Sparkle.
set -eu
out=${1:A}
cd -- "${0:A:h}/.."
sparkle=.build/checkouts/Sparkle/LICENSE
[[ -f $sparkle ]] || { print -u2 "missing $sparkle: run swift build first"; exit 1 }
version=$(python3 -c 'import json;print(next(p["state"]["version"] for p in json.load(open("Package.resolved"))["pins"] if p["identity"]=="sparkle"))')
{
  print -r -- "Screenshot Note for Mac: licences and third-party software"
  print -r -- "=========================================================="
  print
  print -r -- "The app is distributed under the MIT License. It includes the software listed below,"
  print -r -- "each under its own licence. The full texts follow."
  print
  print -r -- "- Screenshot Note (this app): MIT License"
  print -r -- "- ScreenshotNoteLink (pairing with the iPhone app, https://github.com/janprasil/screenshot-note-ios): MIT License, same text"
  print -r -- "- Sparkle $version (software updates, https://sparkle-project.org): MIT License, with the notices of the code it bundles"
  print
  print
  print -r -- "Screenshot Note and ScreenshotNoteLink"
  print -r -- "--------------------------------------"
  print
  cat LICENSE
  print
  print
  print -r -- "Sparkle"
  print -r -- "-------"
  print
  cat $sparkle
} > "$out"
