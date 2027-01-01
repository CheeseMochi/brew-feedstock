#!/bin/bash
# tests/test_patch.sh — Validate the patch file applies cleanly against brew source.
# Clones brew into a temp dir, runs patch --dryrun, checks target files modified.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
PATCH_FILE="$PROJECT_DIR/recipe/conda-brew-path-rewrite.patch"
VERSION="$(grep -m1 '{% set version = ' "$PROJECT_DIR/recipe/meta.yaml" | sed -E 's/.*"([^"]+)".*/\1/')"

PASS=0
FAIL=0

check() {
    local desc="$1" result="$2" expected="$3"
    if [ "$result" = "$expected" ]; then
        echo "   PASS $desc"
        PASS=$((PASS + 1))
    else
        echo "   FAIL $desc (expected: '$expected', got: '$result')"
        FAIL=$((FAIL + 1))
    fi
}

check_contains() {
    local desc="$1" haystack="$2" needle="$3"
    # `--` so a needle anchored on a diff's leading '-' (i.e. asserting a line
    # was *removed* by the patch, not just mentioned) isn't parsed as options.
    if echo "$haystack" | grep -qF -- "$needle"; then
        echo "   PASS $desc"
        PASS=$((PASS + 1))
    else
        echo "   FAIL $desc (contains: '$needle')"
        FAIL=$((FAIL + 1))
    fi
}

TMPDIR_PATCH=$(mktemp -d "${TMPDIR:-/tmp}/condabrew-patch-test-XXXXXX")
trap 'rm -rf "$TMPDIR_PATCH"' EXIT

echo ""
echo "=== Patch validation ==="

# Check patch file exists and is non-empty
if [ ! -s "$PATCH_FILE" ]; then
    echo "   FAIL patch file missing or empty"
    exit 1
fi
echo "   PASS patch file exists and non-empty"
PASS=$((PASS + 1))

# Read patch file to validate structure
patch_content="$(cat "$PATCH_FILE")"

check_contains "patch has unified diff header (diff --git)" "$patch_content" "diff --git"
check_contains "targets bottle_specification.rb" "$patch_content" "bottle_specification.rb"
check_contains "targets formula_installer.rb" "$patch_content" "formula_installer.rb"
# Upstream split keg_relocate.rb into keg_relocate/*.rb between 7.0.13 and 7.0.24.
check_contains "targets keg_relocate/placeholders.rb" "$patch_content" "+++ b/Library/Homebrew/keg_relocate/placeholders.rb"
check_contains "targets keg_relocate/build_prefix.rb" "$patch_content" "+++ b/Library/Homebrew/keg_relocate/build_prefix.rb"
check_contains "targets bin/brew" "$patch_content" "bin/brew"

# Check for key changes the patch should introduce:
# 1. compatible_locations? unconditionally allows pouring (relocation handles
#    the actual path rewriting regardless of Cellar/prefix length)
# 2. forces skip_linkage = false
# 3. adds /opt/homebrew as a replacement pair
# 4. downgrades relocate_build_prefix's size-mismatch raise to a warning+skip.
#    A conda prefix is always longer than /opt/homebrew, and the in-place
#    null-padded rewrite can only shrink or hold length, so any bottle with
#    literal build-prefix strings in its binaries (openssl@3) hits this. A
#    published build that lost this hunk aborted every such install -- see
#    test_e2e.sh Step 3c for the runtime half of this guard.
check_contains "makes compatible_locations? unconditionally true" "$patch_content" "bottle is compatible regardless of its declared cellar"
check_contains "sets skip_linkage to false" "$patch_content" "+    skip_linkage = false"
check_contains "aligns HOMEBREW_PREFIX with resolved repository in bin/brew" "$patch_content" 'HOMEBREW_PREFIX="${HOMEBREW_REPOSITORY}"'
check_contains "warns and skips instead of raising on build-prefix size mismatch" "$patch_content" "Skipping build-prefix patch for"
# brew 7.0+ raises ArgumentError up front for a longer prefix (before any
# per-file size check), so the guard returns early rather than replacing the raise.
check_contains "guards relocate_build_prefix against a longer prefix" "$patch_content" "+    if new_prefix.to_s.bytesize > old_prefix.to_s.bytesize"

echo ""

# Clone brew source and dry-run patch
echo "Cloning brew $VERSION source for dry-run..."
if git clone --depth 1 --branch "$VERSION" https://github.com/Homebrew/brew.git \
        "$TMPDIR_PATCH/brew-source" > /dev/null 2>&1; then
    echo "   Clone successful"

    # Apply patch with --dryrun inside the brew clone (paths are relative)
    DRYRUN_OK=false
    if (cd "$TMPDIR_PATCH/brew-source" && patch --dry-run -p1 --forward < "$PATCH_FILE" > "$TMPDIR_PATCH/patch.out" 2>&1); then
        DRYRUN_OK=true
    fi

    if [ "$DRYRUN_OK" = true ]; then
        echo "   PASS patch applies cleanly (--dryrun)"
        PASS=$((PASS + 1))
    else
        echo "   FAIL patch does NOT apply cleanly (--dryrun)"
        cat "$TMPDIR_PATCH/patch.out"
        FAIL=$((FAIL + 1))
    fi

    # Apply patch for real and diff against originals to confirm changes are meaningful
    if [ -d "$TMPDIR_PATCH/brew-source/Library/Homebrew" ]; then
        # Pre-patch snapshot of key files
        for target_file in \
            Library/Homebrew/bottle_specification.rb \
            Library/Homebrew/formula_installer.rb \
            Library/Homebrew/keg_relocate/placeholders.rb \
            Library/Homebrew/keg_relocate/build_prefix.rb \
            bin/brew; do
            target="$TMPDIR_PATCH/brew-source/$target_file"
            if [ -f "$target" ]; then
                cp "$target" "${target}.orig"
            fi
        done

        # Actually apply patch (not dry-run) to verify changes are meaningful
        (cd "$TMPDIR_PATCH/brew-source" && patch -p1 --forward < "$PATCH_FILE" > "$TMPDIR_PATCH/apply.out" 2>&1) || true

        # Diff against originals to confirm real changes occurred
        for target_file in \
            Library/Homebrew/bottle_specification.rb \
            Library/Homebrew/formula_installer.rb \
            Library/Homebrew/keg_relocate/placeholders.rb \
            Library/Homebrew/keg_relocate/build_prefix.rb \
            bin/brew; do
            target="$TMPDIR_PATCH/brew-source/$target_file"
            if [ -f "${target}.orig" ] && [ -f "$target" ]; then
                if ! diff -q "${target}.orig" "$target" > /dev/null 2>&1; then
                    echo "   PASS $target_file was modified by patch"
                    PASS=$((PASS + 1))
                else
                    echo "   FAIL $target_file unchanged after patch"
                    FAIL=$((FAIL + 1))
                fi
            fi
        done

        # The literal-path pairs must be added beside upstream's :repository
        # pair, not replace it. Checked in the patched source, not the patch
        # text, so losing the line fails however it was lost. The needle is the
        # placeholder -> location line; the reverse mapping has its arguments
        # the other way round and doesn't match.
        check_contains "keeps upstream's :repository replacement pair" \
            "$(cat "$TMPDIR_PATCH/brew-source/Library/Homebrew/keg_relocate/placeholders.rb" 2>/dev/null || true)" \
            "add_replacement_pair(:repository, REPOSITORY_PLACEHOLDER, HOMEBREW_REPOSITORY.to_s)"

        # Cleanup orig files
        rm -f "$TMPDIR_PATCH/brew-source/Library/Homebrew/"*.orig
        rm -f "$TMPDIR_PATCH/brew-source/Library/Homebrew/keg_relocate/"*.orig
        rm -f "$TMPDIR_PATCH/brew-source/bin/"*.orig
    fi
else
    echo "   WARN brew clone failed (network), skipping dry-run"
    echo "   SKIP patch dry-run (could not clone brew source)"
    FAIL=$((FAIL + 1))
fi

echo ""
echo "--- Patch: $PASS passed, $FAIL failed ---"

[ "$FAIL" -eq 0 ] && exit 0 || exit 1
