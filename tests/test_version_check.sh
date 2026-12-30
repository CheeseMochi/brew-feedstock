#!/bin/bash
# tests/test_version_check.sh — Validate version-check.yml's retry of checks
# that never got a runner. Offline: `gh` is a fake that serves canned API
# responses and logs what would have been dispatched.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
RETRY="$PROJECT_DIR/.github/scripts/retry_unstarted_checks.py"
WORKFLOW="$PROJECT_DIR/.github/workflows/version-check.yml"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/test-version-check-XXXXXX")
trap 'rm -rf "$WORK"' EXIT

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

# --- fake gh -------------------------------------------------------------
mkdir -p "$WORK/bin" "$WORK/api"
export FAKE_API="$WORK/api" FAKE_LOG="$WORK/gh.log"
cat > "$WORK/bin/gh" <<'EOF'
#!/bin/bash
case "$1 $2" in
    "api "*/workflows/*/runs\?*head_sha=*)
        wf="${2#*/workflows/}"; cat "$FAKE_API/${wf%%/*}.runs" ;;
    "api "*/runs/*/jobs*)
        id="${2#*/runs/}"; cat "$FAKE_API/${id%%/*}.jobs" ;;
    "pr list") echo 10 ;;
    "workflow run"|"pr edit"|"pr create"|"pr comment") echo "$*" >> "$FAKE_LOG" ;;
    *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$WORK/bin/gh"
export PATH="$WORK/bin:$PATH"

# runs <workflow> [<id>:<status>:<conclusion> ...]   newest first, like the API
runs() {
    local wf="$1" out="" run id status conclusion
    shift
    for run in "$@"; do
        IFS=: read -r id status conclusion <<< "$run"
        [ "$conclusion" = null ] || conclusion="\"$conclusion\""
        out="$out${out:+,}{\"id\":$id,\"status\":\"$status\",\"conclusion\":$conclusion}"
    done
    echo "{\"workflow_runs\":[$out]}" > "$FAKE_API/$wf.runs"
}

NO_RUNNER='{"jobs":[{"name":"e2e","conclusion":"cancelled","steps":[]}]}'
HAS_STEPS='{"jobs":[{"name":"e2e","conclusion":"failure","steps":[{"name":"Set up job","conclusion":"success"}]}]}'
echo "$NO_RUNNER"   > "$FAKE_API/1.jobs"
echo "$NO_RUNNER"   > "$FAKE_API/2.jobs"
echo "$HAS_STEPS"   > "$FAKE_API/3.jobs"
echo '{"jobs":[]}'  > "$FAKE_API/4.jobs"

# ============================================================
# WHICH CHECKS GET RETRIED
# ============================================================

echo ""
echo "=== retry_unstarted_checks.py ==="

# expect <description> <retried|left alone> [e2e.yml runs...]
expect() {
    local desc="$1" want="$2" got
    shift 2
    runs test.yml 3:completed:success
    runs e2e.yml "$@"
    : > "$FAKE_LOG"
    python3 "$RETRY" bot/bump-brew-7.0 abc123 > "$WORK/out" 2>&1 || cat "$WORK/out"
    case "$(cat "$FAKE_LOG")" in
        "") got="left alone" ;;
        "workflow run e2e.yml --ref bot/bump-brew-7.0") got="retried" ;;
        *) got="unexpected: $(cat "$FAKE_LOG")" ;;
    esac
    check "$desc: $want" "$got" "$want"
}

expect "never got a runner (cancelled)"         retried      1:completed:cancelled
expect "never got a runner (failure)"           retried      1:completed:failure
expect "several runs, none got a runner"        retried      1:completed:cancelled 2:completed:cancelled
expect "action_required beside an unstarted run" retried     9:completed:action_required 1:completed:cancelled
expect "no run for this commit"                 retried
expect "passed"                                 "left alone" 3:completed:success
expect "really failed"                          "left alone" 3:completed:failure
expect "cancelled after its steps began"        "left alone" 3:completed:cancelled
expect "queued"                                 "left alone" 5:queued:null
expect "running"                                "left alone" 5:in_progress:null
expect "retry queued after an unstarted run"    "left alone" 5:queued:null 1:completed:cancelled
expect "action_required beside a real failure"  "left alone" 9:completed:action_required 3:completed:failure
expect "workflow file error (no jobs at all)"   "left alone" 4:completed:startup_failure

# ============================================================
# THE WORKFLOW STEP ITSELF
# ============================================================

echo ""
echo "=== version-check.yml: Open or update version-bump PR ==="

# The step's `run: |` block is the last thing in the file.
awk '/name: Open or update version-bump PR/ { step = 1 }
     body { sub(/^          /, ""); print }
     step && /^        run: \|/ { body = 1 }' "$WORKFLOW" > "$WORK/step.sh"
check "step script extracted" "$(head -1 "$WORK/step.sh")" "set -euo pipefail"

(
    git init -q --bare "$WORK/origin.git"
    git init -q "$WORK/clone"
    cd "$WORK/clone"
    git config user.name "github-actions[bot]"
    git config user.email "github-actions[bot]@users.noreply.github.com"
    git config commit.gpgsign false
    git symbolic-ref HEAD refs/heads/main
    git remote add origin "$WORK/origin.git"
    mkdir -p recipe .github/scripts
    cp "$RETRY" .github/scripts/
    echo 7.0.13 | tee recipe/meta.yaml > recipe/build.sh
    git add . && git commit -q -m main
    git checkout -q -b bot/bump-brew-7.0
    echo 7.0.14 | tee recipe/meta.yaml > recipe/build.sh
    git commit -q -a -m bump
    git push -q origin main bot/bump-brew-7.0
    git checkout -q main
) > "$WORK/setup.log" 2>&1 || { cat "$WORK/setup.log"; exit 1; }

# run_step <version>: what the daily job does once the bump script has edited recipe/
run_step() {
    : > "$FAKE_LOG"
    (
        cd "$WORK/clone"
        git checkout -q -f main
        echo "$1" | tee recipe/meta.yaml > recipe/build.sh
        OLD_VERSION=7.0.13 NEW_VERSION="$1" bash "$WORK/step.sh"
    ) > "$WORK/step.log" 2>&1 || { echo "step failed:"; cat "$WORK/step.log"; }
}
remote_sha() { git --git-dir="$WORK/origin.git" rev-parse bot/bump-brew-7.0; }

before=$(remote_sha)

runs test.yml 1:completed:cancelled
runs e2e.yml 2:completed:cancelled
run_step 7.0.14
check "same bump, unstarted checks: both dispatched, nothing else" "$(cat "$FAKE_LOG")" \
"workflow run test.yml --ref bot/bump-brew-7.0
workflow run e2e.yml --ref bot/bump-brew-7.0"
check "same bump, unstarted checks: branch not pushed" "$(remote_sha)" "$before"

runs test.yml 3:completed:success
runs e2e.yml 3:completed:failure
run_step 7.0.14
check "same bump, finished checks: nothing dispatched" "$(cat "$FAKE_LOG")" ""
check "same bump, finished checks: branch not pushed" "$(remote_sha)" "$before"

run_step 7.0.15
check "newer bump: still pushed" "$([ "$(remote_sha)" != "$before" ] && echo yes)" "yes"
check "newer bump: each check dispatched once" "$(grep -c '^workflow run' "$FAKE_LOG")" "2"

echo ""
echo "--- Version check: $PASS passed, $FAIL failed ---"

[ "$FAIL" -eq 0 ] && exit 0 || exit 1
