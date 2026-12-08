#!/bin/bash
# Decide which tests a CI run needs, for .github/workflows/ci.yml.
#
#   scripts/ci-plan.sh             write the plan to $GITHUB_OUTPUT
#   scripts/ci-plan.sh --self-test check the release-only rule against cases
#
# A pull request runs the fast tests. A push to main, or a run started by hand,
# runs every test, split across three parallel jobs.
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
# arguments to scripts/test.sh, and whether it also runs lint, the project check
# and the script self-tests, which one job per run does. Each job builds the tests itself, which takes
# about seven minutes on a hosted runner, so a split pays only where the tests
# it separates run longer than that. The full suite is split by the suites'
# measured run time on a hosted runner, about 25 minutes run one after
# another: the microphone cleaner alone (about 7 minutes), four more suites
# that run the echo cancellers or draw whole windows (about 6), and everything
# else (about 7). The last part skips the suites the others run, so a new suite
# always runs somewhere.
SPLIT_A='MicrophoneCleanerTests'
SPLIT_B='EchoEvalTests|MicrophoneRedoTests|CleanerReportingTests|WindowDrawingTests'
FAST='{"part":"fast","tests":"--fast","checks":"1"}'
ALL_A="{\"part\":\"all, 1 of 3\",\"tests\":\"--filter \\\\.($SPLIT_A)/\",\"checks\":\"0\"}"
ALL_B="{\"part\":\"all, 2 of 3\",\"tests\":\"--filter \\\\.($SPLIT_B)/\",\"checks\":\"0\"}"
ALL_C="{\"part\":\"all, 3 of 3\",\"tests\":\"--skip \\\\.($SPLIT_A|$SPLIT_B)/\",\"checks\":\"1\"}"
CHECKS='{"part":"checks only","tests":"","checks":"1"}'

# A suite named above that no longer exists would leave its part running
# nothing, so the plan fails instead.
for suite in $(printf '%s|%s' "$SPLIT_A" "$SPLIT_B" | tr '|' ' '); do
    if ! grep -rqE "(struct|class|final class|actor|enum) $suite\b" Tests; then
        echo "ci-plan: suite $suite is not declared under Tests/; update the split" >&2
        exit 1
    fi
done

if [ "$EVENT_NAME" = pull_request ]; then
    plan="[$FAST]"
    reason="a pull request runs the fast tests"
else
    plan="[$ALL_A,$ALL_B,$ALL_C]"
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
