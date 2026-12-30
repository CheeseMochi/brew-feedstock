#!/usr/bin/env python3
# Dispatches test.yml / e2e.yml again for a bump branch when their tests never
# started, e.g. GitHub cancelled the job because no macOS runner picked it up.
# Used by .github/workflows/version-check.yml (see RELEASING.md).
#
# Usage:
#   retry_unstarted_checks.py <branch> <commit-sha>
#
# Needs `gh` logged in with actions: write, run from inside the checkout.

import json
import subprocess
import sys

WORKFLOWS = ("test.yml", "e2e.yml")


def gh(*args):
    return subprocess.run(
        ["gh", *args], check=True, stdout=subprocess.PIPE, text=True
    ).stdout


def never_started(run):
    """True if the run is over and no job got as far as its first step."""
    if run["status"] != "completed":
        return False
    path = f"repos/{{owner}}/{{repo}}/actions/runs/{run['id']}/jobs"
    jobs = json.loads(gh("api", path))["jobs"]
    # No jobs at all means GitHub rejected the workflow file. A retry can't fix
    # that, so it counts as a real failure.
    return bool(jobs) and not any(job.get("steps") for job in jobs)


def needs_retry(workflow, sha):
    path = f"repos/{{owner}}/{{repo}}/actions/workflows/{workflow}/runs?head_sha={sha}"
    runs = json.loads(gh("api", path))["workflow_runs"]
    # The bot's own pushes also leave pull_request runs waiting for approval.
    # They never ran anything, so they say nothing about the commit.
    runs = [r for r in runs if r["conclusion"] != "action_required"]
    # One run that passed, failed for real or is still going is enough to leave
    # the check alone. No runs left means the dispatch itself never happened.
    return all(never_started(r) for r in runs)


def main():
    if len(sys.argv) != 3:
        sys.exit("usage: retry_unstarted_checks.py <branch> <commit-sha>")
    branch, sha = sys.argv[1:]

    for workflow in WORKFLOWS:
        if needs_retry(workflow, sha):
            print(f"{workflow}: tests never started on {sha} -- dispatching again")
            gh("workflow", "run", workflow, "--ref", branch)
        else:
            print(f"{workflow}: passed, failed or still going on {sha} -- left alone")


if __name__ == "__main__":
    main()
