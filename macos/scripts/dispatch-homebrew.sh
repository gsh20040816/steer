#!/bin/bash
# Run only the trusted default-branch workflow. No Tap or signing credentials here.
set -euo pipefail
[[ "$1" == check || "$1" == publish ]]
[[ "$GITHUB_REF_TYPE" == tag && "$GITHUB_REF_NAME" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-alpha\.[0-9]+)?$ ]]
run=$(gh api -X POST -H 'X-GitHub-Api-Version: 2026-03-10' \
    "repos/$GITHUB_REPOSITORY/actions/workflows/homebrew.yml/dispatches" \
    -f ref="$DEFAULT_BRANCH" -f "inputs[tag]=$GITHUB_REF_NAME" -f "inputs[mode]=$1")
id=$(jq -er '.workflow_run_id | numbers' <<< "$run")
jq -r '.html_url' <<< "$run" | tee -a "$GITHUB_STEP_SUMMARY"
while true; do
    result=$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$id" --jq '.conclusion // "pending"')
    case "$result" in
        success) exit 0 ;;
        pending) sleep 10 ;;
        *) echo "::error::Homebrew $1 failed: $result"; exit 1 ;;
    esac
done
