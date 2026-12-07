#!/bin/bash
# Keep one GitHub issue open for as long as a workflow fails on main.
#
#   scripts/report-main-status.sh fail "<issue title>"
#   scripts/report-main-status.sh pass "<issue title>"
#
# A pull request runs the fast tests only, so a test that fails only in the
# full run on main stays invisible from pull requests. On a failure this opens
# an issue with the given title, or comments on the one already open, and
# assigns whoever pushed the commit so GitHub notifies them. On a pass it closes
# that issue with a comment. The title is the key: each workflow passes its own.
#
# It runs in GitHub Actions with GH_TOKEN, GITHUB_REPOSITORY, GITHUB_SHA,
# GITHUB_RUN_ID, GITHUB_SERVER_URL and GITHUB_ACTOR set, and needs
# `issues: write`.
set -euo pipefail

if [ "$#" -ne 2 ] || { [ "$1" != fail ] && [ "$1" != pass ]; }; then
    echo "usage: $0 fail|pass <issue title>" >&2
    exit 2
fi
STATE="$1"
TITLE="$2"
RUN_URL="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
COMMIT="$(printf '%s' "$GITHUB_SHA" | cut -c1-7)"

# The exact title, among open issues, rather than a search: the search index
# lags behind an issue opened a minute ago.
OPEN="$(gh issue list --repo "$GITHUB_REPOSITORY" --state open --limit 200 \
    --json number,title --jq ".[] | select(.title == \"$TITLE\") | .number" | head -1)"

if [ "$STATE" = fail ]; then
    if [ -n "$OPEN" ]; then
        gh issue comment "$OPEN" --repo "$GITHUB_REPOSITORY" \
            --body "Still failing at $COMMIT: $RUN_URL"
        echo "commented on #$OPEN"
        exit 0
    fi
    BODY="$(printf '%s\n\n%s\n\n%s\n' \
        "The workflow failed on main at $COMMIT: $RUN_URL" \
        "Pull requests run a smaller set of checks than main, so a pull request can pass while main fails. A release waits for main to pass." \
        "This issue closes itself when the workflow passes on main again.")"
    # Assigning the person who pushed makes GitHub notify them. An account
    # that cannot be assigned, such as a bot, still gets the issue opened.
    if ! gh issue create --repo "$GITHUB_REPOSITORY" --title "$TITLE" --label ci \
        --assignee "$GITHUB_ACTOR" --body "$BODY"; then
        gh issue create --repo "$GITHUB_REPOSITORY" --title "$TITLE" --label ci --body "$BODY"
    fi
    exit 0
fi

if [ -n "$OPEN" ]; then
    gh issue close "$OPEN" --repo "$GITHUB_REPOSITORY" \
        --comment "Passing again at $COMMIT: $RUN_URL"
    echo "closed #$OPEN"
fi
