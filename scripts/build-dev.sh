#!/bin/bash
set -euo pipefail

fail() {
    printf 'Reticle Dev: %s\n' "$*" >&2
    exit 1
}

cd "$(dirname "$0")/.."
root=$(pwd -P)
build="$root/.build"
target="$build/Reticle Dev.app"
identifier=dev.reticle.Reticle.development
action=${1:-app}
case "$action" in
    build|test|app) ;;
    *) fail "Use build, test or app." ;;
esac
[[ $# -le 1 ]] || fail "Unexpected arguments."
[[ ! -L "$build" ]] || fail "Refusing to use a symlink for .build."
mkdir -p "$build"

# Accept only signed local builds. Never replace an unfamiliar directory or a link.
verify_dev_app() {
    local app="$1" plist="$1/Contents/Info.plist" signature
    [[ -d "$app" && ! -L "$app" && ! -L "$app/Contents" && -f "$plist" && ! -L "$plist" ]] || return 1
    [[ "$(plutil -extract CFBundleIdentifier raw "$plist")" == "$identifier" &&
       "$(plutil -extract CFBundleName raw "$plist")" == "Reticle Dev" &&
       "$(plutil -extract CFBundleExecutable raw "$plist")" == "ReticleApp" &&
       "$(plutil -extract CFBundleURLTypes.0.CFBundleURLSchemes.0 raw "$plist")" == "reticle-dev" ]] || return 1
    codesign --verify --deep --strict "$app" || return 1
    signature=$(codesign --display --verbose=2 "$app" 2>&1) || return 1
    grep -Fxq "Identifier=$identifier" <<<"$signature" && grep -Fxq 'Signature=adhoc' <<<"$signature"
}

check_target() {
    if [[ -e "$target" || -L "$target" ]]; then
        verify_dev_app "$target" || fail "Unrecognized app at $target. Move it aside before rebuilding."
    fi
}

if [[ "$action" == app ]]; then check_target; fi
flags=(-c debug --scratch-path "$build")
# Two integration tests launch the reticle-mcp product beside the test bundle.
swift build "${flags[@]}"
case "$action" in
    build) exit 0 ;;
    test) exec swift test "${flags[@]}" ;;
esac

bin=$(swift build "${flags[@]}" --show-bin-path)
for product in ReticleApp reticle reticle-mcp; do
    [[ -f "$bin/$product" && -x "$bin/$product" ]] || fail "Missing product $product."
done

stage=$(mktemp -d "$build/.reticle-dev.XXXXXX")
app="$stage/Reticle Dev.app"
prior="$stage/previous.app"
cleanup() {
    if [[ -d "$prior" ]]; then
        if [[ ! -e "$target" && ! -L "$target" ]]; then
            mv "$prior" "$target" || return
        elif [[ -d "$app" ]]; then
            printf 'Previous app retained at %s\n' "$prior" >&2
            return
        fi
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

umask 022
contents="$app/Contents"
tools="$contents/SharedSupport/bin"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources" "$tools"
install -m 755 "$bin/ReticleApp" "$contents/MacOS/ReticleApp"
for product in reticle reticle-mcp; do
    install -m 755 "$bin/$product" "$tools/$product"
    codesign --force --sign - --timestamp=none "$tools/$product"
    codesign --verify --strict "$tools/$product"
done
install -m 755 scripts/reticle-pty "$tools/reticle-pty"
install -m 644 LICENSE APP-LICENSE.txt THIRD-PARTY-NOTICES.txt assets/reticle-mark.svg "$resources/"
export CLANG_MODULE_CACHE_PATH="$build/reticle-icon-cache"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
/bin/bash scripts/generate-icon.sh "$resources/AppIcon.icns"
[[ -s "$resources/AppIcon.icns" ]] || fail "Missing app icon."

# Expand the same values XcodeGen sets for the development target.
plist="$contents/Info.plist"
install -m 644 Info.plist "$plist"
plutil -replace CFBundleIdentifier -string "$identifier" "$plist"
plutil -replace CFBundleName -string 'Reticle Dev' "$plist"
plutil -replace CFBundleDisplayName -string 'Reticle Dev' "$plist"
plutil -replace CFBundleURLTypes.0.CFBundleURLName -string dev.reticle.url.development "$plist"
plutil -replace CFBundleURLTypes.0.CFBundleURLSchemes -json '["reticle-dev"]' "$plist"
plutil -lint "$plist"
printf 'APPL????' > "$contents/PkgInfo"
codesign --force --sign - --timestamp=none --entitlements Config/Reticle.entitlements "$app"
verify_dev_app "$app" || fail "The new bundle failed signature or identity verification."

# Keep the previous app intact until packaging and verification both succeed.
check_target
if [[ -d "$target" ]]; then mv "$target" "$prior"; fi
mv "$app" "$target"
printf 'Built %s\n' "$target"
