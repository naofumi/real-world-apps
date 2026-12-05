#!/usr/bin/env bash
# Enable GitHub native auto-merge for Dependabot, including major updates.
# Merge commits only: the Protect main ruleset allows merge, not squash or rebase.
#
# Usage:
#   dependabot-auto-merge.sh enable PR_NUMBER
#   dependabot-auto-merge.sh refresh
#
# refresh runs after main moves. It merges main into open Dependabot pull
# requests that are behind, then starts the CI workflows on that new head.
# A push made with GITHUB_TOKEN does not start pull_request workflows, so the
# required checks would never attach to the updated commit. workflow_dispatch
# does run when the caller is GITHUB_TOKEN, and those check runs are recorded
# on the branch tip.
#
# Conflicting pull requests are left untouched. Dependabot rebases those
# itself, which pushes as dependabot[bot] and starts CI normally. A git merge
# cannot regenerate a lockfile and would stop Dependabot from rebasing.

set -euo pipefail

if [ -z "${REPO:-}" ]; then
  echo "REPO is required" >&2
  exit 1
fi

ci_workflows=(
  rails-erb-ci.yml
  polyglot-ci.yml
  go-htmx-ci.yml
)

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

dispatch_ci() {
  local ref="$1"
  local workflow output attempt

  for workflow in "${ci_workflows[@]}"; do
    attempt=1
    while true; do
      if output=$(gh workflow run "$workflow" --repo "$REPO" --ref "$ref" 2>&1); then
        echo "Dispatched $workflow on $ref"
        if [ -n "$output" ]; then
          printf '%s\n' "$output"
        fi
        break
      fi
      printf '%s\n' "$output" >&2
      if [ "$attempt" -ge 12 ]; then
        echo "Could not dispatch $workflow on $ref" >&2
        return 1
      fi
      attempt=$((attempt + 1))
      sleep 5
    done
  done
}

# Merge main into a behind pull request and start CI on the new head.
# Returns 0 when the branch is current, the update was refused, or CI was dispatched.
# Returns 1 when the branch moved but CI could not be started. Auto-merge must
# not be armed in that case: the new head would have no required checks.
update_if_behind() {
  local number="$1"
  local sha="$2"
  local ref="$3"
  local behind output new_sha attempt

  behind=$(gh api --jq '.behind_by' "repos/${REPO}/compare/main...${sha}")
  if [ "$behind" -eq 0 ]; then
    echo "#$number is current with main"
    return 0
  fi

  echo "#$number is ${behind} commit(s) behind main; merging main into the pull request branch"
  if ! output=$(gh pr update-branch "$number" --repo "$REPO" 2>&1); then
    printf '%s\n' "$output" >&2
    if printf '%s\n' "$output" | grep -Eqi 'not behind|no new commits|already up.to.date'; then
      return 0
    fi
    # "Always suggest updating pull request branches" is off. The API still
    # accepts the call when protection requires an up-to-date head. Otherwise
    # GitHub rejects it, and auto-merge can proceed for a pull request that is
    # allowed to merge while behind, using the checks already on its head.
    echo "Could not update #$number; continuing so auto-merge can still be enabled"
    return 0
  fi
  printf '%s\n' "$output"

  new_sha=$sha
  attempt=1
  while [ "$attempt" -le 12 ]; do
    new_sha=$(gh pr view "$number" --repo "$REPO" --json headRefOid --jq '.headRefOid')
    if [ "$new_sha" != "$sha" ]; then
      break
    fi
    attempt=$((attempt + 1))
    sleep 5
  done
  if [ "$new_sha" = "$sha" ]; then
    echo "Update of #$number was accepted but the head did not move" >&2
    return 1
  fi

  echo "#$number head is now $new_sha; starting CI"
  dispatch_ci "$ref"
}

refresh_open_pull_requests() {
  local failed=0 found=0 number sha draft status ref

  while IFS=' ' read -r number sha draft status ref; do
    [ -z "${number:-}" ] && continue
    found=1
    if [ "$draft" = "true" ]; then
      echo "Skipping draft #$number"
      continue
    fi
    if [ "$status" = "DIRTY" ]; then
      echo "#$number conflicts with main; leaving the rebase to Dependabot"
      # Dependabot's rebase pushes as dependabot[bot], which starts CI.
      # Arm auto-merge when GitHub allows it. A conflict can reject the call;
      # the rebase then fires pull_request_target, which tries again.
      enable_auto_merge "$number" || echo "Auto-merge stays off for conflicting #$number until it is rebased"
      continue
    fi
    if ! update_if_behind "$number" "$sha" "$ref"; then
      failed=1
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
      --json number,headRefOid,isDraft,mergeStateStatus,headRefName \
      --jq '.[] | "\(.number) \(.headRefOid) \(.isDraft) \(.mergeStateStatus) \(.headRefName)"'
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
