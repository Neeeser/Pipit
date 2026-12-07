#!/bin/bash
# Decide which tests a CI run needs, for .github/workflows/ci.yml.
#
#   scripts/ci-plan.sh             write the plan to $GITHUB_OUTPUT
#   scripts/ci-plan.sh --self-test check the release-only rule against cases
#
# A pull request runs the fast tests. A push to main, or a run started by hand,
# runs every test, split across parallel jobs.
#
# A release commit changes only the files below, none of which the Swift
# package reads, so its tests would repeat its parent's exactly. When the
# parent commit passed the full suite in CI, the commit runs no tests: lint, the
# project check and the release script checks still run, and the
# "Build and test" check passes. The release workflow skips its own test run
# on that check, so a release still ships only code that passed the full suite.
# A commit whose parent has no such run tests as usual.
#
# In CI the checkout is the commit under test with its first parent: for a
# push, the previous commit on main; for a pull request, GitHub's merge commit,
# whose first parent is the base branch.
#
# It runs in GitHub Actions with EVENT_NAME, GH_TOKEN and GITHUB_REPOSITORY set.
set -euo pipefail

# Paths a release pull request changes (see scripts/prepare-release.sh).
release_only() {
    local path any=0
    while IFS= read -r path; do
        [ -z "$path" ] && continue
        any=1
        case "$path" in
            VERSION | CHANGELOG.md | project.yml | Pipit.xcodeproj/*) ;;
            *) return 1 ;;
        esac
    done
    [ "$any" = 1 ]
}

if [ "${1:-}" = "--self-test" ]; then
    failed=0
    check() {
        local want="$1" got=no
        shift
        if printf '%s\n' "$@" | release_only; then got=yes; fi
        if [ "$got" = "$want" ]; then
            echo "PASS: $* -> $got"
        else
            echo "FAIL: $* -> $got, wanted $want"
            failed=1
        fi
    }
    check yes VERSION CHANGELOG.md project.yml Pipit.xcodeproj/project.pbxproj
    check yes CHANGELOG.md
    check no VERSION Sources/PipitCore/Version.swift
    check no Package.resolved VERSION
    check no .github/workflows/ci.yml
    check no Pipit.xcodeproj.bak
    check no ""
    exit "$failed"
fi

# Each part is one job of the matrix in ci.yml: a name for the check, the
# arguments to scripts/test.sh, and whether the build is optimised (see
# PIPIT_OPTIMIZE in scripts/spm-env.sh). The slow suites spend their time in
# audio arithmetic, which optimisation makes several times faster than the
# extra compile time costs; the fast suites do not.
FAST='{"part":"fast","tests":"--fast","optimize":"0"}'
SLOW='{"part":"slow","tests":"--slow","optimize":"1"}'
CHECKS='{"part":"checks only","tests":"","optimize":"0"}'

if [ "$EVENT_NAME" = pull_request ]; then
    plan="[$FAST]"
    reason="a pull request runs the fast tests"
else
    plan="[$FAST,$SLOW]"
    reason="$EVENT_NAME runs every test"
fi

if git diff --name-only HEAD^1 HEAD | release_only; then
    parent="$(git rev-parse HEAD^1)"
    # A successful push or hand-started run of this workflow on the parent
    # whose "Build and test" job passed. A run started by hand to build the
    # notarized app skips that job, so the job is checked and not the run.
    passed=no
    for run in $(gh api "repos/$GITHUB_REPOSITORY/actions/workflows/ci.yml/runs?head_sha=$parent&status=success" \
        --jq '.workflow_runs[] | select(.event == "push" or .event == "workflow_dispatch") | .id'); do
        if gh api "repos/$GITHUB_REPOSITORY/actions/runs/$run/jobs" \
            --jq '.jobs[] | select(.name == "Build and test" and .conclusion == "success") | .id' | grep -q .; then
            passed=yes
            break
        fi
    done
    if [ "$passed" = yes ]; then
        plan="[$CHECKS]"
        reason="only release files changed, and the parent $parent passed every test in run $run"
    else
        reason="$reason; only release files changed, but the parent $parent has no passing run, so it tests"
    fi
fi

echo "plan: $reason"
{
    echo "matrix=$plan"
    echo "reason=$reason"
} >>"${GITHUB_OUTPUT:-/dev/stdout}"
