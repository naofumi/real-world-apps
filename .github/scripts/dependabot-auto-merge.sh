#!/usr/bin/env bash
# Enable GitHub native auto-merge for Dependabot, including major updates.
# Merge commits only: the Protect main ruleset allows merge, not squash or rebase.
#
# Usage:
#   dependabot-auto-merge.sh enable PR_NUMBER
#   dependabot-auto-merge.sh refresh
#
# refresh runs after main moves. It merges main into open Dependabot pull
# requests that are behind, so their checks run again, then arms auto-merge.
# Conflicting pull requests are left untouched: Dependabot rebases those
# itself and regenerates lockfiles. A git merge would both fail on the
# lockfile and stop Dependabot from rebasing over the extra commit.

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
  if [ "$state" = "MERGED" ]; then
    echo "#$number is already merged"
    return 0
  fi

  return 1
}

update_if_behind() {
  local number="$1"
  local sha="$2"
  local behind output

  behind=$(gh api --jq '.behind_by' "repos/${REPO}/compare/main...${sha}")
  if [ "$behind" -eq 0 ]; then
    echo "#$number is current with main"
    return 0
  fi

  echo "#$number is ${behind} commit(s) behind main; merging main into the pull request branch"
  if output=$(gh pr update-branch "$number" --repo "$REPO" 2>&1); then
    printf '%s\n' "$output"
    return 0
  fi
  printf '%s\n' "$output" >&2
  if printf '%s\n' "$output" | grep -Eqi 'not behind|no new commits|already up.to.date'; then
    return 0
  fi

  # The repository has "Always suggest updating pull request branches" off.
  # Updating still works when branch protection requires an up-to-date head;
  # otherwise GitHub rejects the call and native auto-merge proceeds for a
  # pull request that is allowed to merge while behind.
  echo "Could not update #$number; continuing so auto-merge can still be enabled"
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
    if [ "$status" = "DIRTY" ]; then
      echo "#$number conflicts with main; leaving the rebase to Dependabot"
      # Arm auto-merge when GitHub allows it. A conflict can reject the call;
      # Dependabot's rebase then fires pull_request_target, which tries again.
      enable_auto_merge "$number" || echo "Auto-merge stays off for conflicting #$number until it is rebased"
      continue
    fi
    update_if_behind "$number" "$sha"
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
