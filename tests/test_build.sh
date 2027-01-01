#!/bin/bash
# tests/test_build.sh — Validate the conda-build output artifact.
# Runs: conda-build recipe/ , extracts tarball, checks paths.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
RECIPE_DIR="$PROJECT_DIR/recipe"

# CEP-16 sharded repodata is still buggy as of 2026 -- shard fetches can 404
# and conda-build's internal solver calls don't reliably pick up a
# `conda config --set plugins.use_sharded_repodata false` change the way a
# plain `conda install` does.
export CONDA_PLUGINS_USE_SHARDED_REPODATA=0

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

check_exists() {
    local desc="$1" path="$2"
    if [ -e "$path" ]; then
        echo "   PASS $desc ($path)"
        PASS=$((PASS + 1))
    else
        echo "   FAIL $desc (not found: $path)"
        FAIL=$((FAIL + 1))
    fi
}

# Confirm conda-brew-path-rewrite.patch actually landed in the *built
# artifact* -- conda-build applies patches inside its own isolated build
# sandbox, which is not guaranteed to have the same `patch` on PATH as this
# test's shell, so a passing patch dry-run (test_patch.sh) does not prove the
# real build picked it up. This caught a real bug where the sandbox fell back
# to macOS's ancient BSD patch, which silently skipped every hunk.
check_file_contains() {
    local desc="$1" file="$2" needle="$3"
    if [ -f "$file" ] && grep -qF -- "$needle" "$file"; then
        echo "   PASS $desc"
        PASS=$((PASS + 1))
    else
        echo "   FAIL $desc (missing '$needle' in $file -- patch did not apply in the built artifact)"
        FAIL=$((FAIL + 1))
    fi
}

# Inverse of check_file_contains: some hunks must *remove* upstream code, not
# merely add something beside it. Reports FAIL for a missing file too, so a
# wrong path can't masquerade as a passing absence check.
check_file_lacks() {
    local desc="$1" file="$2" needle="$3"
    if [ -f "$file" ] && ! grep -qF -- "$needle" "$file"; then
        echo "   PASS $desc"
        PASS=$((PASS + 1))
    else
        echo "   FAIL $desc (found '$needle' in $file, or file missing)"
        FAIL=$((FAIL + 1))
    fi
}

echo ""
echo "=== Build validation ==="

# Create temp dir for build artifacts and extraction
BUILD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/condabrew-build-test-XXXXXX")
trap 'rm -rf "$BUILD_DIR"' EXIT

echo "Running: conda-build recipe/ "

conda-build -c conda-forge "$RECIPE_DIR" \
    > "$BUILD_DIR/build.log" 2>&1 || {
    echo "   FAIL conda-build failed:"
    cat "$BUILD_DIR/build.log"
    exit 1
}

# Find the built package artifact
package_path=""

# Try standard conda-bld output locations first
CONDABREW_ENV_PREFIX="${CONDA_PREFIX:-}"
# Multiple build numbers can accumulate in conda-bld/ across rebuilds (e.g.
# brew-5.1.11-0.conda and brew-5.1.11-1.conda side by side) -- an unquoted
# glob here would expand to multiple words and silently pick whichever sorts
# first alphabetically (the stale, lowest build number), not the one just
# built. `ls -t | head -1` picks the most recently modified instead.
package_path=$(ls -t "$CONDABREW_ENV_PREFIX"/conda-bld/osx-arm64/brew-*.conda 2>/dev/null | head -1)
if [ -z "$package_path" ]; then
    package_path=$(ls -t "$CONDABREW_ENV_PREFIX"/conda-bld/osx-arm64/brew-*.tar.bz2 2>/dev/null | head -1)
fi

# Fallback: search recursively for any brew artifact. A permission error on
# some unrelated build/test sandbox dir elsewhere under conda-bld must not
# kill this script outright (set -e + pipefail would otherwise propagate it).
if [ -z "$package_path" ] && [ -n "$CONDABREW_ENV_PREFIX" ]; then
    package_path=$( { find "$CONDABREW_ENV_PREFIX" -name "brew-*.conda" -o -name "brew-*.tar.bz2"; } 2>/dev/null | head -1 || true)
fi

# Last fallback: check BUILD_DIR for any output
if [ -z "$package_path" ]; then
    package_path=$(find "$BUILD_DIR" \( -name "*.conda" -o -name "*.tar.bz2" \) 2>/dev/null | head -1)
fi

if [ -z "$package_path" ] || [ ! -f "$package_path" ]; then
    echo "   FAIL no build artifact found"
    cat "$BUILD_DIR/build.log"
    exit 1
fi

echo "   Package output: $package_path"
echo "   PASS artifact exists at: $package_path"

# Extract and validate contents
EXTRACT_DIR="$BUILD_DIR/pkg-extract"
mkdir -p "$EXTRACT_DIR"

case "$package_path" in
    *.conda)
        # .conda is a zip container holding pkg-*.tar.zst (the actual files)
        # and info-*.tar.zst (metadata) -- a plain `tar xf` opens the outer
        # zip "successfully" without erroring, but leaves the nested zstd
        # tarball (where homebrew/ actually lives) unextracted. Unzip, then
        # extract the nested pkg tarball.
        if unzip -q "$package_path" -d "$EXTRACT_DIR" 2>/dev/null; then
            pkg_tar_zst=$(find "$EXTRACT_DIR" -maxdepth 1 -name "pkg-*.tar.zst" | head -1)
            if [ -n "$pkg_tar_zst" ] && tar xf "$pkg_tar_zst" -C "$EXTRACT_DIR" 2>/dev/null; then
                echo "   PASS package extracted (.conda: unzip + zstd tar)"
            else
                echo "   FAIL could not extract nested pkg-*.tar.zst from .conda package"
                exit 1
            fi
        else
            echo "   FAIL could not unzip .conda package"
            exit 1
        fi
        ;;
    *.tar.bz2)
        if tar xf "$package_path" -C "$EXTRACT_DIR" 2>/dev/null; then
            echo "   PASS package extracted with tar"
        else
            echo "   FAIL could not extract .tar.bz2 package"
            exit 1
        fi
        ;;
    *)
        echo "   FAIL unrecognized package format: $package_path"
        exit 1
        ;;
esac

# Check key paths in extracted package
homebrew_dir="$EXTRACT_DIR/homebrew"

check_exists "$homebrew_dir/bin/brew exists" "$homebrew_dir/bin/brew"
check_exists "$homebrew_dir/etc/homebrew/brew.env exists" "$homebrew_dir/etc/homebrew/brew.env"
check "Library/Homebrew/ contains ruby files" \
    "$(ls "$homebrew_dir/Library/Homebrew/"*.rb 1>/dev/null 2>&1 && echo y || echo n)" "y"

# conda's activate/deactivate hooks live at the package root (etc/conda/...),
# not under homebrew/ -- these were silently never being packaged at all
# (build.sh never copied them from the recipe), so HOMEBREW_NO_AUTO_UPDATE
# was never actually set on `conda activate`, and `brew install` would run
# an implicit `brew update` that re-clones Homebrew's repo and undoes every
# patch, every time.
check_exists "etc/conda/activate.d/brew-activate.sh exists" \
    "$EXTRACT_DIR/etc/conda/activate.d/brew-activate.sh"
check_exists "etc/conda/deactivate.d/brew-deactivate.sh exists" \
    "$EXTRACT_DIR/etc/conda/deactivate.d/brew-deactivate.sh"
check_file_contains "brew.env sets HOMEBREW_NO_AUTO_UPDATE" \
    "$homebrew_dir/etc/homebrew/brew.env" "HOMEBREW_NO_AUTO_UPDATE=1"
# Without this, NO_AUTO_UPDATE also freezes the formula metadata cached in the
# user's shared Homebrew cache, and brew 7.0.2x rejects bottles it lists as
# having no build provenance attestation.
check_file_contains "brew.env keeps formula metadata fresh (HOMEBREW_FORCE_API_AUTO_UPDATE)" \
    "$homebrew_dir/etc/homebrew/brew.env" "HOMEBREW_FORCE_API_AUTO_UPDATE=1"
# bin/brew skips any line that doesn't start with HOMEBREW_, so an `export `
# prefix disables the setting while the check above still passes.
check_file_lacks "brew.env has no 'export' prefix (bin/brew would skip the line)" \
    "$homebrew_dir/etc/homebrew/brew.env" "export "

echo ""
echo "--- Patch landed in built artifact ---"
check_file_contains "bottle_specification.rb: compatible_locations? unconditionally true" \
    "$homebrew_dir/Library/Homebrew/bottle_specification.rb" "bottle is compatible regardless of its declared cellar"
check_file_contains "formula_installer.rb: skip_linkage forced false" \
    "$homebrew_dir/Library/Homebrew/formula_installer.rb" "Always run relocation"
check_file_contains "keg_relocate/placeholders.rb: /opt/homebrew replacement pair" \
    "$homebrew_dir/Library/Homebrew/keg_relocate/placeholders.rb" "default_macos_arm"
# A conda prefix is always longer than /opt/homebrew, and relocate_build_prefix
# rewrites in place with null padding (can only shrink or hold length), so every
# bottle carrying literal build-prefix strings in its binaries -- openssl@3 --
# trips the size mismatch. Upstream raises and aborts the install; this patch
# must warn and skip instead. A published build that lost this hunk shipped and
# broke `brew install openssl@3`; test_e2e.sh Step 3c is the runtime half.
check_file_contains "keg_relocate/build_prefix.rb: size mismatch warns and skips" \
    "$homebrew_dir/Library/Homebrew/keg_relocate/build_prefix.rb" "Skipping build-prefix patch for"
# brew 7.0+ raises ArgumentError up front for a longer prefix; the patch returns
# early ahead of it, so upstream's (now unreachable) raises stay in the file.
check_file_contains "keg_relocate/build_prefix.rb: longer-prefix guard returns early" \
    "$homebrew_dir/Library/Homebrew/keg_relocate/build_prefix.rb" "if new_prefix.to_s.bytesize > old_prefix.to_s.bytesize"
check_file_contains "bin/brew: HOMEBREW_PREFIX aligned with resolved repository" \
    "$homebrew_dir/bin/brew" 'HOMEBREW_PREFIX="${HOMEBREW_REPOSITORY}"'

# Verify no portable Ruby binaries are bundled (Ruby 4.0.x comes from conda)
vendor_count=$(find "$homebrew_dir/Library/Homebrew/vendor" -maxdepth 1 -type d \
    -name "portable-ruby-*" 2>/dev/null | wc -l | tr -d ' ')
if [ "$vendor_count" -eq 0 ]; then
    echo "   PASS no portable Ruby binaries bundled (Ruby 4.0.x from conda, count=$vendor_count)"
else
    echo "   WARN portable Ruby binaries found (count=$vendor_count, expected 0)"
fi

# Validate meta.yaml structure with Python
echo ""
echo "--- YAML validation ---"
if python3 -c "
import re, yaml, sys
with open('$RECIPE_DIR/meta.yaml') as f:
    raw = f.read()
# meta.yaml is Jinja-templated (conda-build renders it before use) -- strip
# {% set %} lines and substitute {{ version }} so plain yaml.safe_load works
# here too, rather than pulling in conda-build's renderer for this check.
m = re.search(r'{% set version = \"([^\"]+)\" %}', raw)
version = m.group(1) if m else ''
raw = re.sub(r'{%.*?%}\n?', '', raw)
raw = raw.replace('{{ version }}', version)
meta = yaml.safe_load(raw)
assert meta['package']['name'] == 'brew', 'Wrong package name'
assert 'version' in meta['package'], 'Missing version'
assert 'source' in meta, 'Missing source'
assert 'build' in meta, 'Missing build'
assert 'test' in meta, 'Missing test'
print('meta.yaml: valid structure')
" > "$BUILD_DIR/yaml.log" 2>&1; then
    echo "   PASS meta.yaml has valid conda recipe structure"
else
    echo "   FAIL meta.yaml validation:"
    cat "$BUILD_DIR/yaml.log"
fi

echo ""
echo "--- Build: $PASS passed, $FAIL failed ---"

[ "$FAIL" -eq 0 ] && exit 0 || exit 1
