#!/usr/bin/env bash
# Enable GitHub native auto-merge for Dependabot, including major updates.
# Merge commits only: the Protect main ruleset allows merge, not squash or rebase.
#
# Usage:
#   dependabot-auto-merge.sh enable PR_NUMBER
#   dependabot-auto-merge.sh refresh
#
# Classic branch protection requires the CI job names. GitHub only counts a
# workflow job toward those checks when the run's event is push, pull_request,
# pull_request_review, pull_request_target, deployment, or deployment_status.
# A workflow_dispatch run can pass on the head and still leave the pull request
# at "Expected". A push made with GITHUB_TOKEN does not start those workflows
# (a synchronize run is held for approval), and the extra commit makes
# Dependabot stop rebasing the branch.
#
# When a Dependabot pull request is behind main, refresh closes and reopens it.
# Dependabot rebases on reopen, and that push is from dependabot[bot], so the
# new pull_request checks are the ones branch protection accepts. Conflicts are
# left alone: Dependabot already rebases those after a push to the target branch.

set -euo pipefail

if [ -z "${REPO:-}" ]; then
  echo "REPO is required" >&2
  exit 1
fi

enable_auto_merge() {
  local number="$1"
  local output method state

  if output=$(gh pr merge "$number" --repo "$REPO" --auto --merge 2>&1); then
    printf '%s\n' "$output"
    return 0
  fi
  printf '%s\n' "$output" >&2

  method=$(gh pr view "$number" --repo "$REPO" --json autoMergeRequest --jq '.autoMergeRequest.mergeMethod // ""')
  if [ "$method" = "MERGE" ]; then
    echo "Auto-merge already enabled for #$number"
    return 0
  fi

  state=$(gh pr view "$number" --repo "$REPO" --json state --jq '.state')
  if [ "$state" = "MERGED" ] || [ "$state" = "CLOSED" ]; then
    echo "#$number is $state"
    return 0
  fi

  return 1
}

# Dependabot checks for changes, and rebases, when its pull request is reopened.
# Closing and reopening does not add a commit, so Dependabot keeps ownership.
ask_dependabot_to_rebase() {
  local number="$1"
  local sha="$2"
  local marker="dependabot-auto-merge: rebase head ${sha}"

  if gh api "repos/${REPO}/issues/${number}/comments" --paginate --jq '.[].body' | grep -F "$marker" >/dev/null; then
    echo "#$number already asked Dependabot to rebase head ${sha}"
    return 0
  fi

  echo "#$number is behind main; reopening so Dependabot rebases"
  gh pr close "$number" --repo "$REPO" --comment "Closing for a moment so Dependabot rebases onto main. ${marker}"
  gh pr reopen "$number" --repo "$REPO" --comment "Reopened for a Dependabot rebase. ${marker}"
}

refresh_open_pull_requests() {
  local failed=0 found=0 number sha draft status behind

  while IFS=' ' read -r number sha draft status; do
    [ -z "${number:-}" ] && continue
    found=1
    if [ "$draft" = "true" ]; then
      echo "Skipping draft #$number"
      continue
    fi

    behind=$(gh api --jq '.behind_by' "repos/${REPO}/compare/main...${sha}")
    if [ "$status" = "DIRTY" ]; then
      echo "#$number conflicts with main; Dependabot rebases conflicted pull requests itself"
    elif [ "$behind" -gt 0 ]; then
      ask_dependabot_to_rebase "$number" "$sha" || failed=1
    else
      echo "#$number is current with main"
    fi

    if [ "$status" = "DIRTY" ]; then
      enable_auto_merge "$number" || echo "Auto-merge stays off for conflicting #$number until Dependabot rebases"
      continue
    fi
    enable_auto_merge "$number" || failed=1
  done < <(
    gh pr list \
      --repo "$REPO" \
      --base main \
      --state open \
      --author "app/dependabot" \
      --limit 100 \
      --json number,headRefOid,isDraft,mergeStateStatus \
      --jq '.[] | "\(.number) \(.headRefOid) \(.isDraft) \(.mergeStateStatus)"'
  )

  if [ "$found" -eq 0 ]; then
    echo "No open Dependabot pull requests"
  fi
  return "$failed"
}

mode=${1:-}
case "$mode" in
  enable)
    number=${2:-}
    case "$number" in
      ''|*[!0-9]*)
        echo "enable requires a pull request number" >&2
        exit 1
        ;;
    esac
    enable_auto_merge "$number"
    ;;
  refresh)
    refresh_open_pull_requests
    ;;
  *)
    echo "usage: $0 enable PR_NUMBER | refresh" >&2
    exit 1
    ;;
esac
