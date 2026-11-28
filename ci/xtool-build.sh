#!/usr/bin/env bash
# xtool-build.sh — wrapper around `xtool dev build` that works
# around the SwiftPM resource-bundle planning gap (Build 9).
#
# Problem: xtool plans a resource bundle for EVERY SwiftPM target
# that declares resources — including platform-conditional targets
# SwiftBuild never builds for iOS (apple/swift-crypto's shim
# targets, pulled in transitively by swift-transformers' Hub).
# Those bundle directories never materialize in the build
# products, and xtool's app-fabrication step hard-fails:
#   Error: The file "swift-crypto_CXKCPShims.bundle" couldn't be
#   opened because there is no such file.
# (Pinning swift-crypto versions only changes WHICH name fails.)
#
# Fix: run xtool; when it fails on a missing bundle, create a
# placeholder bundle directory (marked with a marker file) in
# every candidate products dir, then pre-create placeholders for
# ALL planned bundles (walked generically from the SwiftPM
# dependency graph — no name lists to maintain) and retry the
# incremental build. Placeholders are only created where no real
# bundle exists, and any placeholder that lands in the xtool/
# output is removed again before this script exits successfully.
#
# Usage: bash ci/xtool-build.sh -c release   (args pass to xtool)
# Env:   XTOOL_PRODUCTS_DIR — colon-separated extra dirs to stub.

set -uo pipefail

MARKER=".xtool-placeholder"
MAX_ATTEMPTS=6
LOG_DIR=".build/xtool-wrapper-logs"
SEEN_FILE="$LOG_DIR/stubbed.txt"
mkdir -p "$LOG_DIR"
: > "$SEEN_FILE"

note() { echo "[xtool-build] $*"; }
fail() { note "ERROR: $*"; exit 1; }

# Directories xtool/SwiftBuild may read resource bundles from:
# the *-iphoneos products dirs under .build, plus any explicit
# override.
products_dirs() {
    if [ -n "${XTOOL_PRODUCTS_DIR:-}" ]; then
        echo "$XTOOL_PRODUCTS_DIR" | tr ':' '\n'
    fi
    find .build -type d -name "*-iphoneos" 2>/dev/null
}

# Create a placeholder for bundle $1 in every products dir where
# no real bundle already exists. $2=1 logs the stub.
stub_bundle() {
    local name="$1" verbose="${2:-0}" dir
    while IFS= read -r dir; do
        [ -n "$dir" ] || continue
        if [ ! -d "$dir/$name" ]; then
            mkdir -p "$dir/$name"
            : > "$dir/$name/$MARKER"
            [ "$verbose" = 1 ] && note "stubbed $name in $dir"
        fi
    done <<EOF
$(products_dirs)
EOF
}

# Every planned bundle in the dependency graph:
# "<package>_<target>.bundle" for each target declaring resources.
planned_bundles() {
    python3 - <<'PYEOF' 2>/dev/null
import json, os, subprocess, sys

roots = ["."]
checkouts = ".build/checkouts"
if os.path.isdir(checkouts):
    for name in sorted(os.listdir(checkouts)):
        path = os.path.join(checkouts, name)
        if os.path.isdir(path):
            roots.append(path)

seen = set()
for root in roots:
    try:
        out = subprocess.run(
            ["swift", "package", "--package-path", root, "dump-package"],
            capture_output=True, text=True, timeout=120)
        manifest = json.loads(out.stdout)
    except Exception:
        continue
    pkg = manifest.get("name", "")
    for target in manifest.get("targets", []):
        if target.get("resources"):
            bundle = f"{pkg}_{target['name']}.bundle"
            if bundle not in seen:
                seen.add(bundle)
                print(bundle)
PYEOF
}

# Extract the missing bundle name from an xtool log. macOS error
# strings use curly quotes, so match byte-tolerantly.
missing_bundle() {
    LC_ALL=C grep -oE '[A-Za-z0-9_.+-]+\.bundle.{1,3} couldn.{1,3}t be opened because there is no such file' "$1" \
        | LC_ALL=C grep -oE '^[A-Za-z0-9_.+-]+\.bundle' | tail -1 || true
}

attempt=1
prestubbed=0
while :; do
    log="$LOG_DIR/xtool-build-$attempt.log"
    note "attempt $attempt: xtool dev build $*"
    xtool dev build "$@" 2>&1 | tee "$log"
    rc=${PIPESTATUS[0]}
    [ "$rc" -eq 0 ] && break

    name="$(missing_bundle "$log")"
    [ -n "$name" ] || fail "xtool failed (exit $rc) — not a missing-bundle error; see $log"
    if grep -qxF "$name" "$SEEN_FILE"; then
        fail "xtool still cannot open $name after stubbing (products dirs: $(products_dirs | tr '\n' ' ')) — set XTOOL_PRODUCTS_DIR to the real products dir"
    fi
    [ "$attempt" -lt "$MAX_ATTEMPTS" ] || fail "gave up after $attempt attempts (last missing: $name)"
    echo "$name" >> "$SEEN_FILE"
    stub_bundle "$name" 1
    if [ "$prestubbed" = 0 ]; then
        prestubbed=1
        note "pre-stubbing all planned bundles from the dependency graph"
        while IFS= read -r bundle; do
            [ -n "$bundle" ] && stub_bundle "$bundle" 0
        done <<EOF
$(planned_bundles)
EOF
    fi
    attempt=$((attempt + 1))
done

# Remove any placeholder bundles from the fabricated app output —
# a placeholder must never ship.
if [ -d xtool ]; then
    find xtool -type f -name "$MARKER" | while IFS= read -r marker_file; do
        rm -rf "$(dirname "$marker_file")"
    done
    if find xtool -type f -name "$MARKER" | grep -q .; then
        fail "placeholder bundles remain in xtool/ output"
    fi
fi
note "done; $(wc -l < "$SEEN_FILE" | tr -d ' ') bundle name(s) needed stubs"
