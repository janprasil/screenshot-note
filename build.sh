#!/bin/zsh
set -eu
cd -- "${0:A:h}"
# ./build.sh [--env local|staging|production] [--install]; without --env SCREENSHOT_NOTE_ENV applies (CI), otherwise production.
install=0
while (( $# )); do
 case "$1" in
  --install) install=1;;
  --env)
   (( $# >= 2 )) || { print -u2 "--env needs local, staging or production"; exit 2 }
   case "$2" in
    local) export SCREENSHOT_NOTE_ENV=local;;
    staging) export SCREENSHOT_NOTE_ENV=test SCREENSHOT_NOTE_WEB_ORIGIN="${SCREENSHOT_NOTE_WEB_ORIGIN:-https://sn-staging.cfy.performance4.cz}";;
    production) export SCREENSHOT_NOTE_ENV=production;;
    *) print -u2 "Unknown environment: $2 (local, staging, production)"; exit 2;;
   esac
   shift;;
  *) print -u2 "Unknown argument: $1"; exit 2;;
 esac
 shift
done
environment="${SCREENSHOT_NOTE_ENV:-production}"
# Each environment has its own name, bundle ID and data; "Screenshot Note (Staging).app" sits next to the production app.
app_name="$(python3 scripts/configure-build.py --app-name)"
# Build outside synced Documents folders to avoid Finder/resource-fork metadata.
build_root=$(mktemp -d "${TMPDIR%/}/screenshot-note-build.XXXXXX")
app="$build_root/$app_name.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
# Staging and local builds get an S / L badge on the icon, production keeps the original icon.
case "$environment" in
 test) swift scripts/badge-icon.swift Assets/AppIcon.icns "$app/Contents/Resources/AppIcon.icns" S F08C00;;
 local) swift scripts/badge-icon.swift Assets/AppIcon.icns "$app/Contents/Resources/AppIcon.icns" L 2E9E5B;;
 *) cp -X Assets/AppIcon.icns "$app/Contents/Resources/AppIcon.icns";;
esac
# Code style: fix with `swift format -i -r --parallel Package.swift Sources scripts Assets`.
swift format lint --strict -r --parallel Package.swift Sources scripts Assets
python3 tests/localization-keys.py
python3 tests/test-inventory.py
python3 tests/english-comments.py
cp -R -X Localizations/en.lproj Localizations/cs.lproj "$app/Contents/Resources/"
cp -X Info.plist "$app/Contents/Info.plist"
python3 scripts/configure-build.py "$app/Contents/Info.plist"
# SwiftPM compiles the app and the Native Messaging helper; the .app is assembled here.
swift build -c release
bin="$(swift build -c release --show-bin-path)"
cp -X "$bin/ScreenshotNote" "$app/Contents/MacOS/ScreenshotNote"
cp -X "$bin/screenshot-note-bridge" "$app/Contents/MacOS/screenshot-note-bridge"
# Without Metadata.appintents the system does not see the Shortcuts actions; Xcode generates it, SwiftPM does not.
# The processor ships only with full Xcode; with Command Line Tools the actions are left out locally, in CI the build fails.
if xcrun --find appintentsmetadataprocessor >/dev/null 2>&1; then
 intents_dir="$build_root/intents";mkdir -p "$intents_dir"
 print -rl -- "$PWD"/Sources/ScreenshotNote/*.swift >"$intents_dir/sources.txt"
 print -rl -- "$bin"/ScreenshotNote.build/*.swiftconstvalues >"$intents_dir/constvalues.txt"
 xcrun appintentsmetadataprocessor --output "$intents_dir" --toolchain-dir "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain" \
  --module-name ScreenshotNote --sdk-root "$(xcrun --sdk macosx --show-sdk-path)" \
  --xcode-version "$(xcodebuild -version | awk '/Build version/{print $3}')" --platform-family macOS \
  --deployment-target 13.0 --target-triple "$(uname -m)-apple-macos13.0" \
  --source-file-list "$intents_dir/sources.txt" --swift-const-vals-list "$intents_dir/constvalues.txt"
 # Undocumented tool: when no metadata is produced or it has no actions, the build fails instead of breaking silently.
 python3 tests/appintents-metadata.py "$intents_dir/Metadata.appintents"
 ditto "$intents_dir/Metadata.appintents" "$app/Contents/Resources/Metadata.appintents"
elif [[ -n "${CI:-}" ]]; then
 print -u2 "appintentsmetadataprocessor not found; CI builds require full Xcode"; exit 1
else
 print -u2 "Warning: full Xcode is not selected, Shortcuts actions are left out (sudo xcode-select -s /Applications/Xcode.app)."
fi
# Sparkle as a framework in the bundle; the app is not sandboxed, so it needs no XPC services.
mkdir -p "$app/Contents/Frameworks"
ditto "$bin/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
rm -rf "$app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices" "$app/Contents/Frameworks/Sparkle.framework/XPCServices"
# The MIT licenses of Sparkle and the app must ship with every copy; About opens the file.
scripts/third-party-notices.sh "$app/Contents/Resources/THIRD-PARTY-NOTICES.txt"
xattr -cr "$app"
# A stable signature keeps Keychain access across builds; an ad-hoc signature changes with every build.
# Hardened runtime prevents injecting foreign libraries via DYLD_* variables.
# Locally Apple Development takes precedence so the installed app's signature does not change.
identities=$(security find-identity -v -p codesigning 2>/dev/null || true)
identity="${SIGNING_IDENTITY:-$(print -r -- "$identities" | awk '/Apple Development/ {print $2; exit}')}"
identity="${identity:-$(print -r -- "$identities" | awk '/Developer ID Application/ {print $2; exit}')}"
# Hardened runtime always; an ad-hoc signature has no Team ID, so the app gets a library validation exception for Sparkle.
runtime=(--options runtime);app_entitlements=()
# Notarization requires a trusted timestamp with Developer ID.
print -r -- "$identities" | grep -F -- "${identity:--}" | grep -q 'Developer ID Application' && runtime+=(--timestamp)
[[ -z "$identity" || "$identity" == "-" ]] && app_entitlements=(--entitlements scripts/adhoc.entitlements)
# Sign inside out without --deep: Sparkle helpers, the framework, the bridge and finally the app.
sparkle="$app/Contents/Frameworks/Sparkle.framework"
for part in "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app" "$sparkle"; do
 codesign --force "${runtime[@]}" --sign "${identity:--}" "$part"
done
codesign --force "${runtime[@]}" --sign "${identity:--}" "$app/Contents/MacOS/screenshot-note-bridge"
codesign --force "${runtime[@]}" "${app_entitlements[@]}" --sign "${identity:--}" "$app"
codesign --verify --strict --deep "$app"
# Smoke test of the production binary: launch, localization and rejection of the old test flags.
"$app/Contents/MacOS/ScreenshotNote" --language-check >/dev/null
# Hardened runtime drops DYLD_INSERT_LIBRARIES; without it dyld would not find the missing library and launch would fail.
for signed in "$app/Contents/MacOS/ScreenshotNote" "$app/Contents/MacOS/screenshot-note-bridge"; do
 codesign -dv "$signed" 2>&1 | grep -q 'flags=.*runtime' || { print -u2 "Missing hardened runtime: $signed"; exit 1 }
done
# Without SIP (GitHub runners) the system does not filter DYLD_* even with the runtime; the flag check above is enough there.
if csrutil status 2>/dev/null | grep -q enabled; then
 DYLD_INSERT_LIBRARIES=/nonexistent/inject.dylib "$app/Contents/MacOS/ScreenshotNote" --language-check >/dev/null || { print -u2 "App accepts DYLD_INSERT_LIBRARIES"; exit 1 }
fi
smoke=0;"$app/Contents/MacOS/ScreenshotNote" --self-test 2>/dev/null || smoke=$?
[[ $smoke == 64 ]] || { print -u2 "App binary must reject test flags (exit $smoke)"; exit 1 }
# Tests run in a copy of the bundle (same Info.plist, lproj, helper and signature) with the test host instead of the app.
tests_app="$build_root/$app_name Tests.app"
ditto "$app" "$tests_app"
# The test host does not handle links from the web; it must not register the scheme.
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$tests_app/Contents/Info.plist"
cp -X "$bin/ScreenshotNoteTestHost" "$tests_app/Contents/MacOS/ScreenshotNote"
codesign --force "${runtime[@]}" "${app_entitlements[@]}" --sign "${identity:--}" "$tests_app"
tests="$tests_app/Contents/MacOS/ScreenshotNote"
test_log="$build_root/tests.log"
(
 setopt pipefail
 { "$tests" --self-test && "$tests" --folder-transfer-self-test && "$tests" --bridge-self-test && "$tests" --link-self-test && "$tests" --context-self-test && "$tests" --video-self-test && "$tests" --folder-sync-self-test && "$tests" --folder-safety-self-test } | tee "$test_log"
)
# Every PASS from tests/expected-passes.txt must be reported again in the run, and every new PASS must be listed there.
python3 tests/test-inventory.py --log "$test_log"
print "Testy: $tests"
print "Vytvořeno: $app"
# --install replaces the ~/Applications copy of the same environment and backs up the previous version. Other environments keep running.
if (( install )); then
 installed="$HOME/Applications/$app_name.app"
 backup="$HOME/Library/Application Support/$app_name/App Updates/$(date +%Y%m%d-%H%M%S)"
 # Only processes of this environment's installed copy; the path is compared exactly (pgrep -f would treat the parentheses in the name as a regex).
 installed_pids() { for pid in $(pgrep -x ScreenshotNote); do [[ "$(ps -o comm= -p "$pid")" == "$installed/Contents/MacOS/ScreenshotNote" ]] && print -r -- "$pid"; done; true }
 osascript -e 'tell application id "'"$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")"'" to quit' 2>/dev/null || true
 for _ in {1..20}; do [[ -n "$(installed_pids)" ]] || break; sleep 0.25; done
 for pid in $(installed_pids); do kill "$pid" 2>/dev/null || true; done
 mkdir -p "$backup" "$HOME/Applications"
 [[ -d "$installed" ]] && ditto "$installed" "$backup/previous-installed.app" && rm -rf "$installed"
 ditto "$app" "$installed"
 open "$installed"
 print "Installed: $installed (backup: $backup)"
fi
