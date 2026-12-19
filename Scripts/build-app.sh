#!/bin/bash
set -euo pipefail

project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root"

# Keep Clang's module cache inside the workspace. This also works in
# sandboxed developer environments where the default user cache is read-only.
export CLANG_MODULE_CACHE_PATH="$project_root/.build/clang-module-cache"
mkdir -p build
app_path="$project_root/build/Dimmer.app"
if [[ ${1:-} == --archive ]]; then
    # Never include leftover files from a developer's installed or local app.
    stage="$(mktemp -d "$project_root/build/dimmer.XXXXXXXX")"
    trap 'rm -rf "$stage"' EXIT
    app_path="$stage/Dimmer.app"
fi

mkdir -p "$app_path/Contents/MacOS"
executable="$app_path/Contents/MacOS/Dimmer"
if [[ ${1:-} == --archive ]]; then
    # Newer SwiftPM versions use one products directory for every
    # architecture, so copy each executable out before building the next.
    for arch in arm64 x86_64; do
        swift build -c release --arch "$arch"
        binary_dir="$(swift build -c release --arch "$arch" --show-bin-path)"
        cp "$binary_dir/Dimmer" "$stage/Dimmer-$arch"
    done
    lipo -create "$stage/Dimmer-arm64" "$stage/Dimmer-x86_64" -output "$executable"
    chmod +x "$executable"
else
    swift build --disable-sandbox -c release
    binary_dir="$(swift build --disable-sandbox -c release --show-bin-path)"
    cp "$binary_dir/Dimmer" "$executable"
fi
cp "$project_root/Resources/Info.plist" "$app_path/Contents/Info.plist"

# Ad-hoc only: this is not a Developer ID signature or notarization.
codesign --force --sign - "$app_path"

if [[ ${1:-} != --archive ]]; then
    echo "Built $app_path"
    exit 0
fi

ditto -c -k --norsrc --keepParent "$app_path" "$stage/Dimmer.zip"
ditto -x -k "$stage/Dimmer.zip" "$stage/check"
app="$stage/check/Dimmer.app"
plist="$app/Contents/Info.plist"
plutil -lint "$plist"
test "$(plutil -extract CFBundleExecutable raw "$plist")" = Dimmer
test "$(plutil -extract LSMinimumSystemVersion raw "$plist")" = 14.0
version="$(plutil -extract CFBundleShortVersionString raw "$plist")"
if [[ ${GITHUB_REF_TYPE:-} == tag ]]; then
    test "$GITHUB_REF_NAME" = "v$version"
fi
test -x "$app/Contents/MacOS/Dimmer"
# Newer lipo versions reject more than one architecture per -verify_arch.
for arch in arm64 x86_64; do
    lipo "$app/Contents/MacOS/Dimmer" -verify_arch "$arch"
done
codesign --verify --strict --all-architectures "$app"

mv "$stage/Dimmer.zip" build/Dimmer.zip
echo "Dimmer v$version"
shasum -a 256 build/Dimmer.zip
