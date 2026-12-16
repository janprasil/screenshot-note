#!/bin/zsh
set -eu
cd -- "${0:A:h}"
# ./build.sh [--env local|staging|production] [--install]; bez --env platí SCREENSHOT_NOTE_ENV (CI), jinak produkce.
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
# Každé prostředí má vlastní název, bundle ID i data; „Screenshot Note (Staging).app“ vedle produkční appky.
app_name="$(python3 scripts/configure-build.py --app-name)"
# Build outside synced Documents folders to avoid Finder/resource-fork metadata.
build_root=$(mktemp -d "${TMPDIR%/}/screenshot-note-build.XXXXXX")
app="$build_root/$app_name.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
# Staging a lokální build mají v ikoně odznak S / L, produkce původní ikonu.
case "$environment" in
 test) swift scripts/badge-icon.swift Assets/AppIcon.icns "$app/Contents/Resources/AppIcon.icns" S F08C00;;
 local) swift scripts/badge-icon.swift Assets/AppIcon.icns "$app/Contents/Resources/AppIcon.icns" L 2E9E5B;;
 *) cp -X Assets/AppIcon.icns "$app/Contents/Resources/AppIcon.icns";;
esac
# Code style: fix with `swift format -i -r --parallel Package.swift Sources scripts Assets`.
swift format lint --strict -r --parallel Package.swift Sources scripts Assets
python3 tests/localization-keys.py
python3 tests/test-inventory.py
cp -R -X Localizations/en.lproj Localizations/cs.lproj "$app/Contents/Resources/"
cp -X Info.plist "$app/Contents/Info.plist"
python3 scripts/configure-build.py "$app/Contents/Info.plist"
# SwiftPM kompiluje appku i Native Messaging helper; .app se skládá zde.
swift build -c release
bin="$(swift build -c release --show-bin-path)"
cp -X "$bin/ScreenshotNote" "$app/Contents/MacOS/ScreenshotNote"
cp -X "$bin/screenshot-note-bridge" "$app/Contents/MacOS/screenshot-note-bridge"
# Bez Metadata.appintents systém akce Zkratek nevidí; Xcode ho generuje sám, SwiftPM ne.
# Procesor je jen v plném Xcode; s Command Line Tools se akce lokálně vynechají, v CI build selže.
if xcrun --find appintentsmetadataprocessor >/dev/null 2>&1; then
 intents_dir="$build_root/intents";mkdir -p "$intents_dir"
 print -rl -- "$PWD"/Sources/ScreenshotNote/*.swift >"$intents_dir/sources.txt"
 print -rl -- "$bin"/ScreenshotNote.build/*.swiftconstvalues >"$intents_dir/constvalues.txt"
 xcrun appintentsmetadataprocessor --output "$intents_dir" --toolchain-dir "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain" \
  --module-name ScreenshotNote --sdk-root "$(xcrun --sdk macosx --show-sdk-path)" \
  --xcode-version "$(xcodebuild -version | awk '/Build version/{print $3}')" --platform-family macOS \
  --deployment-target 13.0 --target-triple "$(uname -m)-apple-macos13.0" \
  --source-file-list "$intents_dir/sources.txt" --swift-const-vals-list "$intents_dir/constvalues.txt"
 # Nedokumentovaný postup: když metadata nevzniknou nebo jsou bez akcí, build selže místo tichého rozbití.
 python3 tests/appintents-metadata.py "$intents_dir/Metadata.appintents"
 ditto "$intents_dir/Metadata.appintents" "$app/Contents/Resources/Metadata.appintents"
elif [[ -n "${CI:-}" ]]; then
 print -u2 "appintentsmetadataprocessor not found; CI builds require full Xcode"; exit 1
else
 print -u2 "Warning: full Xcode is not selected, Shortcuts actions are left out (sudo xcode-select -s /Applications/Xcode.app)."
fi
# Sparkle jako framework v bundlu; appka není v sandboxu, XPC služby nepotřebuje.
mkdir -p "$app/Contents/Frameworks"
ditto "$bin/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
rm -rf "$app/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices" "$app/Contents/Frameworks/Sparkle.framework/XPCServices"
# MIT licence Sparkle i appky musí jít s každou kopií; O aplikaci soubor otevírá.
scripts/third-party-notices.sh "$app/Contents/Resources/THIRD-PARTY-NOTICES.txt"
xattr -cr "$app"
# Stabilní podpis drží přístup do Klíčenky napříč buildy; ad-hoc podpis se mění s každým buildem.
# Hardened runtime brání vložení cizích knihoven přes DYLD_* proměnné.
# Lokálně má přednost Apple Development, ať se nezmění podpis nainstalované appky.
identities=$(security find-identity -v -p codesigning 2>/dev/null || true)
identity="${SIGNING_IDENTITY:-$(print -r -- "$identities" | awk '/Apple Development/ {print $2; exit}')}"
identity="${identity:-$(print -r -- "$identities" | awk '/Developer ID Application/ {print $2; exit}')}"
# Hardened runtime vždy; ad-hoc podpis nemá Team ID, proto appka dostane výjimku z library validation kvůli Sparkle.
runtime=(--options runtime);app_entitlements=()
# Notarizace vyžaduje u Developer ID důvěryhodné časové razítko.
print -r -- "$identities" | grep -F -- "${identity:--}" | grep -q 'Developer ID Application' && runtime+=(--timestamp)
[[ -z "$identity" || "$identity" == "-" ]] && app_entitlements=(--entitlements scripts/adhoc.entitlements)
# Podpis zevnitř ven bez --deep: helpery Sparkle, framework, bridge a nakonec appka.
sparkle="$app/Contents/Frameworks/Sparkle.framework"
for part in "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app" "$sparkle"; do
 codesign --force "${runtime[@]}" --sign "${identity:--}" "$part"
done
codesign --force "${runtime[@]}" --sign "${identity:--}" "$app/Contents/MacOS/screenshot-note-bridge"
codesign --force "${runtime[@]}" "${app_entitlements[@]}" --sign "${identity:--}" "$app"
codesign --verify --strict --deep "$app"
# Kouřový test produkční binárky: start, lokalizace a odmítnutí starých testovacích přepínačů.
"$app/Contents/MacOS/ScreenshotNote" --language-check >/dev/null
# Hardened runtime zahodí DYLD_INSERT_LIBRARIES; bez něj by dyld chybějící knihovnu nenašel a start selhal.
for signed in "$app/Contents/MacOS/ScreenshotNote" "$app/Contents/MacOS/screenshot-note-bridge"; do
 codesign -dv "$signed" 2>&1 | grep -q 'flags=.*runtime' || { print -u2 "Missing hardened runtime: $signed"; exit 1 }
done
# Bez SIP (GitHub runnery) systém DYLD_* nefiltruje ani s runtime; tam stačí kontrola příznaku výše.
if csrutil status 2>/dev/null | grep -q enabled; then
 DYLD_INSERT_LIBRARIES=/nonexistent/inject.dylib "$app/Contents/MacOS/ScreenshotNote" --language-check >/dev/null || { print -u2 "App accepts DYLD_INSERT_LIBRARIES"; exit 1 }
fi
smoke=0;"$app/Contents/MacOS/ScreenshotNote" --self-test 2>/dev/null || smoke=$?
[[ $smoke == 64 ]] || { print -u2 "App binary must reject test flags (exit $smoke)"; exit 1 }
# Testy běží v kopii bundlu (stejný Info.plist, lproj, helper i podpis) s testovacím hostem místo appky.
tests_app="$build_root/$app_name Tests.app"
ditto "$app" "$tests_app"
# Testovací host odkazy z webu neobsluhuje; schéma nesmí registrovat.
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$tests_app/Contents/Info.plist"
cp -X "$bin/ScreenshotNoteTestHost" "$tests_app/Contents/MacOS/ScreenshotNote"
codesign --force "${runtime[@]}" "${app_entitlements[@]}" --sign "${identity:--}" "$tests_app"
tests="$tests_app/Contents/MacOS/ScreenshotNote"
test_log="$build_root/tests.log"
(
 setopt pipefail
 { "$tests" --self-test && "$tests" --folder-transfer-self-test && "$tests" --bridge-self-test && "$tests" --link-self-test && "$tests" --context-self-test && "$tests" --folder-sync-self-test && "$tests" --folder-safety-self-test } | tee "$test_log"
)
# Každý PASS z tests/expected-passes.txt musí v běhu zaznít znovu a každý nový PASS v něm musí být uvedený.
python3 tests/test-inventory.py --log "$test_log"
print "Testy: $tests"
print "Vytvořeno: $app"
# --install nahradí ~/Applications kopii stejného prostředí; předchozí verzi zálohuje. Jiná prostředí nechá běžet.
if (( install )); then
 installed="$HOME/Applications/$app_name.app"
 backup="$HOME/Library/Application Support/$app_name/App Updates/$(date +%Y%m%d-%H%M%S)"
 # Jen procesy z instalované kopie tohoto prostředí; cesta se porovnává přesně (pgrep -f by závorky v názvu bral jako regex).
 installed_pids() { for pid in $(pgrep -x ScreenshotNote); do [[ "$(ps -o comm= -p "$pid")" == "$installed/Contents/MacOS/ScreenshotNote" ]] && print -r -- "$pid"; done; true }
 osascript -e 'tell application id "'"$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")"'" to quit' 2>/dev/null || true
 for _ in {1..20}; do [[ -n "$(installed_pids)" ]] || break; sleep 0.25; done
 for pid in $(installed_pids); do kill "$pid" 2>/dev/null || true; done
 mkdir -p "$backup" "$HOME/Applications"
 [[ -d "$installed" ]] && ditto "$installed" "$backup/previous-installed.app" && rm -rf "$installed"
 ditto "$app" "$installed"
 open "$installed"
 print "Nainstalováno: $installed (záloha: $backup)"
fi
