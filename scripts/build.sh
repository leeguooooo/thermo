#!/bin/sh
# Builds release binaries, assembles and signs Thermo.app, and optionally notarizes,
# packages a DMG and updates the Sparkle appcast.
#
#   scripts/build.sh                       ad-hoc signed  -> dist.noindex/
#   SIGN_ID="Developer ID Application: Name (TEAMID)" scripts/build.sh
#                                          Developer ID signed (helper then only trusts this team)
#   SIGN_ID=… NOTARY_PROFILE=thermo [NOTARY_KEYCHAIN=…] scripts/build.sh
#                                          + notarize and staple app, DMG and CLI zip
#   APPCAST_URL=https://host/path/appcast.xml …
#                                          enable Sparkle updates; writes releases/appcast.xml
#                                          (upload everything in releases/ to that directory)
#   ARCHS="arm64 x86_64" scripts/build.sh  universal binaries
#   THERMO_BUILD_CONFIGURATION=debug …    local review using existing debug outputs
#   THERMO_BUILD_JOBS=1 …                 bound compiler concurrency on constrained hosts
#   THERMO_BUILD_STAGE=compile …          stop before signing; compile and assemble on a machine without the keys
#   THERMO_BUILD_STAGE=sign …             sign and package that output (copied into dist.noindex/) without compiling
#                                          (same commit, version and APPCAST_URL, or it refuses)
#   THERMO_PROBE_MODULE=1 …               also pack the test-only probe module (never for a release)
set -eu

cd "$(dirname "$0")/.."
SIGN_ID="${SIGN_ID:--}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
# Some setups only find the profile when the keychain is named explicitly.
NOTARY_KEYCHAIN="${NOTARY_KEYCHAIN:-}"
APPCAST_URL="${APPCAST_URL:-}"
# Optional Sparkle key path, or '-' for a secret supplied over stdin. Default remains Keychain.
SPARKLE_ED_KEY_FILE="${SPARKLE_ED_KEY_FILE:-}"
ARCHS="${ARCHS:-}"
CONFIGURATION="${THERMO_BUILD_CONFIGURATION:-release}"
case "$CONFIGURATION" in release|debug) ;; *) echo "invalid build configuration: $CONFIGURATION" >&2; exit 2 ;; esac
STAGE_MODE="${THERMO_BUILD_STAGE:-all}"
case "$STAGE_MODE" in all|compile|sign) ;; *) echo "invalid build stage: $STAGE_MODE" >&2; exit 2 ;; esac
[ "$STAGE_MODE" != compile ] || [ -z "$NOTARY_PROFILE" ] || { echo "the compile stage does not notarize" >&2; exit 2; }
[ "$STAGE_MODE" = all ] || [ "$CONFIGURATION" = release ] || { echo "build stages are for release builds" >&2; exit 2; }
BUILD_JOB_COUNT="${THERMO_BUILD_JOBS:-}"
if [ -n "$BUILD_JOB_COUNT" ]; then
    case "$BUILD_JOB_COUNT" in *[!0-9]*) echo "THERMO_BUILD_JOBS must be a positive decimal integer" >&2; exit 2 ;; esac
    [ "$BUILD_JOB_COUNT" -gt 0 ] 2>/dev/null || { echo "THERMO_BUILD_JOBS must be a positive decimal integer" >&2; exit 2; }
    set -- --jobs "$BUILD_JOB_COUNT"
else
    set --
fi
SOURCE_INFO="$(sh scripts/source-info.sh .)"
read -r SOURCE_COMMIT SOURCE_STATE BUILD <<EOF
$SOURCE_INFO
EOF
VERSION="$(sed -n 's/.*static let string = "\(.*\)"/\1/p' Sources/ThermoKit/Version.swift)"
DIST="${THERMO_DIST_DIR:-dist.noindex}"
RELEASES=releases
SPARKLE_BIN=.build/artifacts/sparkle/Sparkle/bin

# Everything the sign stage takes over from the compile stage, with where it came from.
UNSIGNED_STAMP="$DIST/unsigned.txt"
UNSIGNED_SOURCE="$SOURCE_INFO $VERSION ${ARCHS:-native} ${APPCAST_URL:-none}"
unsigned_files() {
    (cd "$DIST" && { find Thermo.app thermo thermo-helper ModuleCheck ThirdPartyNotices -type f -exec shasum -a 256 {} +
        find Thermo.app -type l -exec sh -c 'for l; do printf "%s -> %s\n" "$l" "$(readlink "$l")"; done' sh {} +; } | LC_ALL=C sort)
}

if [ "$STAGE_MODE" = sign ]; then
    case "$SOURCE_INFO" in *" clean "*) ;; *) echo "the sign stage needs a clean checkout" >&2; exit 1 ;; esac
    [ -f "$UNSIGNED_STAMP" ] || { echo "no output of the compile stage in $DIST" >&2; exit 1; }
    [ "$(head -1 "$UNSIGNED_STAMP")" = "$UNSIGNED_SOURCE" ] || {
        echo "compiled from: $(head -1 "$UNSIGNED_STAMP")" >&2; echo "this checkout: $UNSIGNED_SOURCE" >&2; exit 1; }
    [ "$(tail -n +2 "$UNSIGNED_STAMP")" = "$(unsigned_files)" ] || { echo "the compiled products changed after the compile stage" >&2; exit 1; }
    # Used once: signing changes the products, so a second run needs a fresh copy.
    rm "$UNSIGNED_STAMP"
    rm -f "$DIST/Thermo-$VERSION.zip" "$DIST/Thermo-$VERSION.dmg" "$DIST/thermo-cli-$VERSION.zip"
    rm -f "$DIST/thermo-cli-macos-universal.tar.gz" "$DIST/thermo-cli-macos-universal.tar.gz.sha256" \
        "$DIST/Thermo-$VERSION-SHA256SUMS.txt"
    APP="$DIST/Thermo.app"; C="$APP/Contents"; MODULE_CHECK="$DIST/ModuleCheck"
else
swift scripts/check-build-output.swift "$DIST"
# Source targets keep trusted native features separate without changing process placement.
NATIVE_PACKAGE_GRAPH="$(swift package dump-package)"
printf '%s\n' "$NATIVE_PACKAGE_GRAPH" | python3 scripts/verify-native-boundaries.py --complete --source-root .

arch_flags=""
for a in $ARCHS; do arch_flags="$arch_flags --arch $a"; done

# shellcheck disable=SC2086
swift build -c "$CONFIGURATION" $arch_flags "$@"
# shellcheck disable=SC2086
BIN="$(swift build -c "$CONFIGURATION" $arch_flags "$@" --show-bin-path)"
# The WebAssembly runner is its own package: WasmKit needs macOS 15, the app supports 13 and only
# starts the runner on 15 and later.
# shellcheck disable=SC2086
swift build -c "$CONFIGURATION" $arch_flags "$@" --package-path Runtimes/WasmRunner --product ThermoWasmRunner
# `thermo dev build` (#48) assembles module source with it; same macOS 15 package as the runner.
# shellcheck disable=SC2086
swift build -c "$CONFIGURATION" $arch_flags "$@" --package-path Runtimes/WasmRunner --product thermo-wat2wasm
# shellcheck disable=SC2086
WASM_BIN="$(swift build -c "$CONFIGURATION" $arch_flags "$@" --package-path Runtimes/WasmRunner --show-bin-path)"

[ "$(sh scripts/source-info.sh .)" = "$SOURCE_INFO" ] &&
    [ "$(sed -n 's/.*static let string = "\(.*\)"/\1/p' Sources/ThermoKit/Version.swift)" = "$VERSION" ] || {
    echo "Source metadata changed during compilation; products were not packaged." >&2
    exit 1
}

mkdir -p "$DIST"
# Replace only our generated products; preserve unrelated files in a custom output directory.
rm -rf "$DIST/Thermo.app"
rm -f "$DIST/thermo" "$DIST/thermo-helper" "$DIST/ModuleCheck" "$UNSIGNED_STAMP"
rm -f "$DIST/Thermo-$VERSION.zip" "$DIST/Thermo-$VERSION.dmg" "$DIST/thermo-cli-$VERSION.zip"
rm -f "$DIST/thermo-cli-macos-universal.tar.gz" "$DIST/thermo-cli-macos-universal.tar.gz.sha256" \
    "$DIST/Thermo-$VERSION-SHA256SUMS.txt"
cp "$BIN/thermo" "$BIN/thermo-helper" "$DIST/"

# --- App bundle -------------------------------------------------------------
# CLI + helper live in Contents/Helpers: "thermo" next to "Thermo" would collide on
# case-insensitive APFS.
APP="$DIST/Thermo.app"
C="$APP/Contents"
mkdir -p "$C/MacOS" "$C/Helpers" "$C/Resources" "$C/Frameworks" "$C/Library/LaunchDaemons"
cp "$BIN/ThermoApp" "$C/MacOS/Thermo"
cp "$BIN/thermo-helper" "$BIN/thermo" "$BIN/thermo-capture-script" "$C/Helpers/"
cp "$WASM_BIN/ThermoWasmRunner" "$WASM_BIN/thermo-wat2wasm" "$C/Helpers/"
cp Resources/dev.thermo.helper.plist "$C/Library/LaunchDaemons/"
cp Resources/AppIcon.icns "$C/Resources/"
python3 scripts/math-renderer/verify.py
ditto Resources/CaptureMath "$C/Resources/CaptureMath"
python3 scripts/word-template/verify.py
ditto Resources/CaptureWord "$C/Resources/CaptureWord"
# Offline web apps (PDF, Photo Studio, Time Tracking). Built once per pinned commit; a release must include them.
[ -f .build/webapps/pdf/index.html ] || scripts/build-web-apps.sh
ditto .build/webapps "$C/Resources/WebApps"
ditto Resources/ThirdPartyNotices "$C/Resources/ThirdPartyNotices"
ditto Resources/ThirdPartyNotices "$DIST/ThirdPartyNotices"
cp THIRD_PARTY_LICENSES "$C/Resources/THIRD_PARTY_LICENSES"
ditto "$BIN/Sparkle.framework" "$C/Frameworks/Sparkle.framework"
# Not sandboxed, so Sparkle's XPC services are unnecessary.
rm -rf "$C/Frameworks/Sparkle.framework/Versions/B/XPCServices" "$C/Frameworks/Sparkle.framework/XPCServices"
# Never hide a failed Mach-O rewrite (for example when disk space runs out).
xcrun vtool -show-build "$C/MacOS/Thermo" >/dev/null
if ! otool -l "$C/MacOS/Thermo" | awk '$1 == "path" && $2 == "@executable_path/../Frameworks" { found = 1 } END { exit !found }'; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$C/MacOS/Thermo"
fi
xcrun vtool -show-build "$C/MacOS/Thermo" >/dev/null

# --- Modules ----------------------------------------------------------------
# One line per module: "<SwiftPM product> <module id> <module.json>". Each becomes a sandboxed
# ExtensionKit bundle in Contents/Extensions, found by the kernel only inside this app.
MODULES="SearchPreviewModule dev.thermo.search-preview Sources/SearchPreviewModule/module.json"
if [ "${THERMO_PROBE_MODULE:-}" = 1 ]; then
    [ -z "$NOTARY_PROFILE" ] || { echo "THERMO_PROBE_MODULE is not for a release" >&2; exit 1; }
    MODULES="$MODULES
ProbeModule dev.thermo.probe.a Sources/ProbeModule/module.json"
fi
MODULE_COUNT=0
if [ -n "$MODULES" ]; then
    mkdir -p "$C/Extensions"
    cp Resources/Modules/dev.thermo.module.appextensionpoint "$C/Extensions/"
    while read -r product id manifest; do
        [ -n "$product" ] || continue
        sh scripts/assemble-module.sh "$BIN/$product" "$id" "$C/Extensions/$product.appex" "$manifest" "$VERSION" "$BUILD"
        MODULE_COUNT=$((MODULE_COUNT + 1))
    done <<EOF
$MODULES
EOF
fi
MODULE_CHECK="$BIN/ModuleCheck"
"$MODULE_CHECK" "$APP" "$MODULE_COUNT"

# Release products ship without symbol tables (a third of their size; the DMG has to stay under
# the 25 MiB Pages limit). The symbols stay in $DIST/symbols as dSYMs for crash reports.
if [ "$CONFIGURATION" = release ]; then
    rm -rf "$DIST/symbols" && mkdir -p "$DIST/symbols"
    dsymutil "$C/MacOS/Thermo" -o "$DIST/symbols/Thermo-app.dSYM"
    dsymutil "$C/Helpers/thermo" -o "$DIST/symbols/thermo-cli.dSYM"
    dsymutil "$C/Helpers/thermo-helper" -o "$DIST/symbols/thermo-helper.dSYM"
    dsymutil "$C/Helpers/thermo-capture-script" -o "$DIST/symbols/thermo-capture-script.dSYM"
    dsymutil "$C/Helpers/ThermoWasmRunner" -o "$DIST/symbols/ThermoWasmRunner.dSYM"
    dsymutil "$C/Helpers/thermo-wat2wasm" -o "$DIST/symbols/thermo-wat2wasm.dSYM"
    strip "$C/MacOS/Thermo" "$C/Helpers/thermo" "$C/Helpers/thermo-helper" "$C/Helpers/thermo-capture-script" "$C/Helpers/ThermoWasmRunner" \
        "$C/Helpers/thermo-wat2wasm"
    for module in "$C"/Extensions/*.appex; do
        [ -d "$module" ] || continue
        name="$(basename "$module" .appex)"
        dsymutil "$module/Contents/MacOS/$name" -o "$DIST/symbols/$name.dSYM"
        strip "$module/Contents/MacOS/$name"
    done
    cp "$C/Helpers/thermo" "$C/Helpers/thermo-helper" "$DIST/"
fi

sed -e "s/__VERSION__/$VERSION/g" -e "s/__BUILD__/$BUILD/g" Resources/Info.plist > "$C/Info.plist"
/usr/libexec/PlistBuddy -c "Add :ThermoBuildWorkingTree string $SOURCE_STATE" "$C/Info.plist"
if [ "$SOURCE_COMMIT" != unknown ]; then
    /usr/libexec/PlistBuddy -c "Add :ThermoBuildSourceCommit string $SOURCE_COMMIT" "$C/Info.plist"
fi
if [ -n "$APPCAST_URL" ]; then
    /usr/libexec/PlistBuddy -c "Set :SUFeedURL $APPCAST_URL" "$C/Info.plist"
else
    /usr/libexec/PlistBuddy -c "Delete :SUFeedURL" "$C/Info.plist"
fi

# --- Signing (inside-out) ---------------------------------------------------
# Generated copies may inherit Finder/resource-fork attributes from synced folders.
# Clear them on the generated bundle only, before signing; leave source assets untouched.
# Read-only source files (e.g. 0444 license texts) arrive read-only; make the copies writable first.
chmod -R u+w "$APP"
xattr -cr "$APP"
if [ "$STAGE_MODE" = compile ]; then
    cp "$MODULE_CHECK" "$DIST/ModuleCheck"
    { echo "$UNSIGNED_SOURCE"; unsigned_files; } > "$UNSIGNED_STAMP.tmp"
    mv "$UNSIGNED_STAMP.tmp" "$UNSIGNED_STAMP"
    echo "compiled $VERSION ($BUILD), not signed; copy $DIST/ and run the sign stage"
    exit 0
fi
fi
if [ "$SIGN_ID" = "-" ]; then TS="--timestamp=none"; else TS="--timestamp"; fi
sign() { codesign --force --options runtime $TS -s "$SIGN_ID" "$@"; }
SP="$C/Frameworks/Sparkle.framework/Versions/B"
sign "$SP/Autoupdate"
sign "$SP/Updater.app"
sign "$C/Frameworks/Sparkle.framework"
sign -i dev.thermo.cli    "$DIST/thermo"
sign -i dev.thermo.helper "$DIST/thermo-helper"
sign -i dev.thermo.cli    "$C/Helpers/thermo"
sign -i dev.thermo.helper "$C/Helpers/thermo-helper"
sign -i dev.thermo.capture-script "$C/Helpers/thermo-capture-script"
# No entitlements: it drops to the pure-computation sandbox itself after reading the module.
sign -i dev.thermo.wasm-runner "$C/Helpers/ThermoWasmRunner"
sign -i dev.thermo.wat2wasm "$C/Helpers/thermo-wat2wasm"
for module in "$C"/Extensions/*.appex; do
    [ -d "$module" ] || continue
    # The sandbox comes from the module's own manifest: sandboxed, read-only where it declared reads.
    module_entitlements="$(mktemp)"
    "$MODULE_CHECK" --entitlements "$module/Contents/Resources/module.json" > "$module_entitlements"
    sign -i "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$module/Contents/Info.plist")" \
        --entitlements "$module_entitlements" "$module"
    rm -f "$module_entitlements"
done
sign -i dev.thermo.app --entitlements Resources/Thermo.entitlements "$APP"
"$MODULE_CHECK" --signed "$APP"
scripts/verify-artifacts.sh "$DIST" "$ARCHS"

notarize() {
    xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" ${NOTARY_KEYCHAIN:+--keychain "$NOTARY_KEYCHAIN"} --wait
}

if [ -n "$NOTARY_PROFILE" ]; then
    [ "$SIGN_ID" != "-" ] || { echo "NOTARY_PROFILE needs SIGN_ID (Developer ID)" >&2; exit 1; }

    # App
    ZIP="$DIST/Thermo-$VERSION.zip"
    ditto -c -k --keepParent "$APP" "$ZIP"
    notarize "$ZIP"
    xcrun stapler staple "$APP"
    rm "$ZIP" && ditto -c -k --keepParent "$APP" "$ZIP"   # re-zip with the stapled ticket

    # DMG with an Applications shortcut
    DMG="$DIST/Thermo-$VERSION.dmg"
    STAGE="$(mktemp -d)"
    ditto "$APP" "$STAGE/Thermo.app"
    ln -s /Applications "$STAGE/Applications"
    hdiutil create -quiet -volname "Thermo $VERSION" -srcfolder "$STAGE" -fs HFS+ -format ULMO -ov "$DMG"
    rm -rf "$STAGE"
    codesign --force $TS -s "$SIGN_ID" "$DMG"
    notarize "$DMG"
    xcrun stapler staple "$DMG"

    # Standalone CLI (tickets cannot be stapled to bare Mach-O files; Gatekeeper checks online)
    CLI_ZIP="$DIST/thermo-cli-$VERSION.zip"
    CLI_NOTARY_STAGE="$(mktemp -d "$DIST/.thermo-cli-XXXXXX")"
    cp "$DIST/thermo" "$CLI_NOTARY_STAGE/thermo"
    ditto Resources/ThirdPartyNotices "$CLI_NOTARY_STAGE/ThirdPartyNotices"
    ditto -c -k "$CLI_NOTARY_STAGE" "$CLI_ZIP"
    rm -rf "$CLI_NOTARY_STAGE"
    notarize "$CLI_ZIP"

    # Public CLI mirror and GitHub Release use the same signed universal archive.
    CLI_ARCHIVE=thermo-cli-macos-universal.tar.gz
    tar --exclude .DS_Store -czf "$DIST/$CLI_ARCHIVE" -C "$DIST" thermo thermo-helper ThirdPartyNotices
    (cd "$DIST" && shasum -a 256 "$CLI_ARCHIVE" > "$CLI_ARCHIVE.sha256")

    spctl -a -vv "$APP"
    spctl -a -vv -t open --context context:primary-signature "$DMG"

    # Public assets only: CLI_ZIP is a notarization intermediate, not a download.
    # Commit the manifest only after every required public product can be hashed.
    (
        cd "$DIST"
        manifest_tmp="$(mktemp .thermo-checksums-XXXXXX)"
        trap 'rm -f "$manifest_tmp"' 0
        shasum -a 256 "Thermo-$VERSION.dmg" "Thermo-$VERSION.zip" "$CLI_ARCHIVE" > "$manifest_tmp"
        mv "$manifest_tmp" "Thermo-$VERSION-SHA256SUMS.txt"
    )

    # Sparkle appcast: keep every release in releases/ so the feed has history.
    if [ -n "$APPCAST_URL" ]; then
        mkdir -p "$RELEASES"
        cp "$DMG" "$DIST/$CLI_ARCHIVE" "$DIST/$CLI_ARCHIVE.sha256" "$RELEASES/"
        cp install.sh "$RELEASES/install.sh"
        scripts/release-notes.sh "$VERSION" > "$RELEASES/Thermo-$VERSION.html"
        if [ -n "$SPARKLE_ED_KEY_FILE" ]; then
            "$SPARKLE_BIN/generate_appcast" --ed-key-file "$SPARKLE_ED_KEY_FILE" \
                --download-url-prefix "${APPCAST_URL%/*}/" -o "$RELEASES/appcast.xml" "$RELEASES"
        else
            "$SPARKLE_BIN/generate_appcast" --account dev.thermo \
                --download-url-prefix "${APPCAST_URL%/*}/" -o "$RELEASES/appcast.xml" "$RELEASES"
        fi
        echo "appcast: upload the contents of $RELEASES/ to ${APPCAST_URL%/*}/"
    fi
fi

echo "built $VERSION ($BUILD):"
ls -la "$DIST"
