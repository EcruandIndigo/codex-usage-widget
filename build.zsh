#!/bin/zsh
# Build and test in a new directory without changing the running widget.
set -euo pipefail
root=${0:A:h}
src="$root/Sources/TokenUsageWidget"
out=$(mktemp -d "${TMPDIR:-/tmp}/codex-usage.XXXXXXXX")
app="$out/Codex Usage.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$root/Info.plist" "$app/Contents/"
cp "$root/openai.svg" "$root/outrun-background.png" "$app/Contents/Resources/"
flags=(-fobjc-arc -fmodules-cache-path="$out/modules" -framework Cocoa -framework QuartzCore -lsqlite3)
clang -O2 $flags "$src/main.m" -o "$app/Contents/MacOS/TokenUsageWidget"
clang $flags "$src/widget-tests.m" -o "$out/widget-tests"
"$out/widget-tests"
clang $flags "$src/ui-tests.m" -o "$out/ui-tests"
OUTRUN_ASSETS="$root" "$out/ui-tests"
codesign --force --deep --sign - "$app"
codesign --verify --deep --strict "$app"
"$app/Contents/MacOS/TokenUsageWidget" --self-test
printf '%s\n' "$app"
