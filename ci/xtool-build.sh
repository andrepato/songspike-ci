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

# Directories xtool/SwiftPM may read resource bundles from.
# Learned on the first Mac run (Build 9, run 46174421910): xtool
# drives SwiftPM's NATIVE build system, whose products live in
# .build/<triple>/<config> (e.g. .build/arm64-apple-ios/release) —
# no *-iphoneos dir ever exists there, so the original
# SwiftBuild-layout find returned nothing and no stub landed.
# Discovery is therefore layered:
#   1. explicit override (XTOOL_PRODUCTS_DIR);
#   2. SwiftBuild layout: *-iphoneos dirs under .build;
#   3. native layout: .build/*-apple-ios*/<config> dirs that exist;
#   4. evidence: the parent of every real *.bundle this build
#      already produced under .build is a products dir by
#      definition — stub next to the real bundles;
#   5. the two canonical candidate products dirs even if absent
#      (stub_bundle creates them; harmless if unused).
products_dirs() {
    {
        if [ -n "${XTOOL_PRODUCTS_DIR:-}" ]; then
            echo "$XTOOL_PRODUCTS_DIR" | tr ':' '\n'
        fi
        find .build -type d -name "*-iphoneos" 2>/dev/null
        for d in .build/*-apple-ios/release .build/*-apple-ios/debug \
                 .build/*-apple-ios-simulator/release \
                 .build/*-apple-ios-simulator/debug; do
            [ -d "$d" ] && echo "$d"
        done
        find .build -type d -name "*.bundle" \
            -not -path "./.build/checkouts/*" \
            -not -path "./.build/repositories/*" 2>/dev/null \
            | sed -e 's|/[^/]*\.bundle$||'
        echo ".build/arm64-apple-ios/release"
        echo ".build/out/Products/Release-iphoneos"
    } | sort -u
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
        note "diagnostics: .build tree (depth 3):"
        find .build -maxdepth 3 -type d 2>/dev/null | head -60 >&2
        note "diagnostics: real bundle parents under .build:"
        find .build -type d -name "*.bundle" -not -path "./.build/checkouts/*" 2>/dev/null | head -20 >&2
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

# Remove placeholders again — a placeholder must never ship, and
# a marker must not ride inside a real bundle either. A bundle
# dir holding ONLY the marker is removed whole; a real bundle
# that grew around a stub loses just the marker file. Applied to
# the fabricated app output and to the build products (the
# assemble step copies bundles out of the products dir).
clean_placeholders() {
    local root="$1" marker_file dir
    [ -d "$root" ] || return 0
    find "$root" -type f -name "$MARKER" 2>/dev/null | while IFS= read -r marker_file; do
        dir="$(dirname "$marker_file")"
        if [ "$(find "$dir" -type f | wc -l | tr -d ' ')" = "1" ]; then
            rm -rf "$dir"
        else
            rm -f "$marker_file"
        fi
    done
}
clean_placeholders xtool
clean_placeholders .build
if [ -d xtool ] && find xtool -type f -name "$MARKER" | grep -q .; then
    fail "placeholder bundles remain in xtool/ output"
fi

# --- dSYM generation ---------------------------------------------------
# The release objects are compiled WITH DWARF (SwiftPM's default
# --debug-info-format is dwarf) and the linked app executable carries a
# full STABS debug map — verified on Build 15's shipped binary: 719 OSO
# entries covering every target (Cmlx 182, MLXLMCommon 126, MLX 44,
# SongSpikeApp 23, ACEStepCore 20, ...). Nothing ever linked that map
# into a .dSYM, because SwiftPM/xtool do not run dsymutil — and the .o
# files the map points at exist only on this runner, so it must happen
# HERE. Output goes under .build/ so the workflow's Collect step
# (find . -name '*.app.dSYM') picks it up without copying onto itself.
# The inner DWARF file is renamed to the shipped executable name
# (SongSpike — the Assemble step renames SongSpikeApp -> SongSpike);
# matching is by UUID, which the rename does not touch.
if [ "$(uname)" = "Darwin" ]; then
    APP_EXE="xtool/SongSpikeApp.app/SongSpikeApp"
    [ -f "$APP_EXE" ] || fail "no app executable at $APP_EXE for dsymutil"
    command -v dsymutil >/dev/null || fail "dsymutil not found on this runner"
    DSYM_DIR=".build/SongSpike.app.dSYM"
    rm -rf "$DSYM_DIR"
    note "dsymutil: linking DWARF from .build objects"
    dsymutil "$APP_EXE" -o "$DSYM_DIR" \
        || fail "dsymutil failed"
    mv "$DSYM_DIR/Contents/Resources/DWARF/SongSpikeApp" \
       "$DSYM_DIR/Contents/Resources/DWARF/SongSpike"
    # Prove the dSYM is real, not a shell: UUID must match the
    # executable's, and it must contain compile units.
    APP_UUID=$(dwarfdump --uuid "$APP_EXE" | awk '{print $2}')
    DSYM_UUID=$(dwarfdump --uuid "$DSYM_DIR/Contents/Resources/DWARF/SongSpike" | awk '{print $2}')
    [ "$APP_UUID" = "$DSYM_UUID" ] \
        || fail "dSYM UUID $DSYM_UUID != app UUID $APP_UUID"
    UNITS=$(dwarfdump --debug-info "$DSYM_DIR" 2>/dev/null | grep -c DW_TAG_compile_unit)
    [ "${UNITS:-0}" -gt 0 ] \
        || fail "dSYM contains no compile units — empty shell"
    note "dSYM OK: uuid $DSYM_UUID, $UNITS compile units, $(du -sh "$DSYM_DIR" | cut -f1)"
fi
note "done; $(wc -l < "$SEEN_FILE" | tr -d ' ') bundle name(s) needed stubs"
