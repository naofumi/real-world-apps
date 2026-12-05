#!/usr/bin/env bash
# Arm native auto-merge for every open Dependabot pull request.
# Merge commits only: the Protect main ruleset allows merge, not squash.
#
# Usage: dependabot-auto-merge.sh refresh
#
# GH_TOKEN is the workflow token and is used only to enable auto-merge.
# UPDATE_TOKEN, when set, is a user or GitHub App token used to merge main
# into a behind pull request. That push is not made by GITHUB_TOKEN, so the
# repository's pull_request workflows run and their checks count.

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

  # GitHub refuses to schedule auto-merge when the pull request is already
  # mergeable. Merge it now instead of treating that as a failure.
  if printf '%s\n' "$output" | grep -Eqi 'in clean status|already mergeable'; then
    echo "#$number is already mergeable; merging now"
    gh pr merge "$number" --repo "$REPO" --merge
    return $?
  fi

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

# Merge main into a behind pull request using UPDATE_TOKEN.
# Returns 0 when the branch is current, the token is unset, or the update was accepted.
update_if_behind() {
  local number="$1"
  local sha="$2"
  local status="$3"
  local behind output

  if [ "$status" = "DIRTY" ]; then
    echo "#$number conflicts with main; leaving it for Dependabot"
    return 0
  fi

  behind=$(gh api --jq '.behind_by' "repos/${REPO}/compare/main...${sha}")
  if [ "$behind" -eq 0 ]; then
    echo "#$number is current with main"
    return 0
  fi

  if [ -z "${UPDATE_TOKEN:-}" ]; then
    echo "#$number is ${behind} commit(s) behind main. Not updating with GITHUB_TOKEN; set the DEPENDABOT_UPDATE_TOKEN secret so pull_request CI can run."
    return 0
  fi

  echo "#$number is ${behind} commit(s) behind main; merging main with DEPENDABOT_UPDATE_TOKEN"
  if output=$(GH_TOKEN="$UPDATE_TOKEN" gh pr update-branch "$number" --repo "$REPO" 2>&1); then
    printf '%s\n' "$output"
    return 0
  fi
  printf '%s\n' "$output" >&2
  echo "Could not update #$number"
  return 0
}

refresh_open_pull_requests() {
  local failed=0 found=0 number sha draft status

  while IFS=' ' read -r number sha draft status; do
    [ -z "${number:-}" ] && continue
    found=1
    if [ "$draft" = "true" ]; then
      echo "Skipping draft #$number"
      continue
    fi
    update_if_behind "$number" "$sha" "$status"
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
  refresh)
    refresh_open_pull_requests
    ;;
  *)
    echo "usage: $0 refresh" >&2
    exit 1
    ;;
esac
