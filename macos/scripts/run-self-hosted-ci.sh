#!/bin/bash
# Run macos.yml on the self-hosted Mac and wait for it. Writes passed=true only
# when that run succeeds; in every other case ci.yml uses a GitHub-hosted runner.
set -euo pipefail

poll="${POLL_SECONDS:-15}"
max_offline=8   # consecutive polls, about 2 minutes
max_polls=120   # about 30 minutes, including time queued behind another run

# Prints the number of online steer-mac runners, or "unknown" if the query fails.
online() {
    GH_TOKEN="$RUNNER_STATUS_TOKEN" gh api "repos/$GITHUB_REPOSITORY/actions/runners?per_page=100" \
        --jq '[.runners[] | select(.status == "online" and any(.labels[]; .name == "steer-mac"))] | length' \
        2>/dev/null || echo unknown
}

hosted() {
    echo "::notice::$1; using a GitHub-hosted runner"
    exit 0
}

[[ -n "${RUNNER_STATUS_TOKEN:-}" ]] || hosted "MACOS_RUNNER_STATUS_TOKEN is not set"
case "$(online)" in
    unknown) hosted "Could not query the self-hosted Mac" ;;
    0) hosted "The self-hosted Mac is offline" ;;
esac

run=$(gh api -X POST -H 'X-GitHub-Api-Version: 2026-03-10' \
    "repos/$GITHUB_REPOSITORY/actions/workflows/macos.yml/dispatches" \
    -f ref="$DISPATCH_REF" -f "inputs[runner]=steer-mac" -f "inputs[sha]=$GITHUB_SHA") ||
    hosted "Could not start the self-hosted run"
id=$(jq -er '.workflow_run_id | numbers' <<< "$run") || hosted "The self-hosted run has no ID"
echo "run_id=$id" >> "$GITHUB_OUTPUT"
jq -r '.html_url' <<< "$run" | tee -a "$GITHUB_STEP_SUMMARY"

offline=0
for ((i = 0; i < max_polls; i++)); do
    result=$(gh api "repos/$GITHUB_REPOSITORY/actions/runs/$id" --jq '.conclusion // "pending"' 2>/dev/null) || result=pending
    case "$result" in
        success)
            echo "passed=true" >> "$GITHUB_OUTPUT"
            echo "The self-hosted run succeeded."
            exit 0
            ;;
        pending) ;;
        *) hosted "The self-hosted run ended with $result" ;;
    esac
    case "$(online)" in
        0) offline=$((offline + 1)) ;;
        unknown) ;;
        *) offline=0 ;;
    esac
    ((offline < max_offline)) || hosted "The self-hosted Mac went offline"
    sleep "$poll"
done
hosted "The self-hosted run did not finish in time"
