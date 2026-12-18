#!/bin/bash
set -euo pipefail

# Find and watch a GitHub Actions run, exiting 0 only when it concludes
# "success". Any other conclusion fails the calling job so the GitLab
# pipeline reflects the GitHub build result.
#
# Usage:
#   watch-github-run.sh find --sha <commit> [--event <event>] [--branch <branch>] [--since <iso8601>]
#       Poll until a matching run appears and print its run id.
#   watch-github-run.sh <run_id>
#       Watch an existing run until it finishes.

REPO="justacalico/newtube"
WORKFLOW="build.yml"

# Wait out a GitHub API rate-limit window (capped) so retries are not
# spent inside a window where every call would be rejected anyway. The
# rate_limit endpoint itself does not count against the limit. Pass the
# stderr of the failed call so secondary limits (which leave the core
# quota untouched) are detected too.
rate_limit_wait() {
  local err="${1:-}" remaining reset now delay=0
  remaining=$(gh api rate_limit -q '.resources.core.remaining' 2>/dev/null || true)
  if [ "$remaining" = "0" ]; then
    reset=$(gh api rate_limit -q '.resources.core.reset' 2>/dev/null || true)
    now=$(date +%s)
    if [ -n "${reset:-}" ] && [ "$reset" -gt "$now" ] 2>/dev/null; then
      delay=$((reset - now + 10))
      if [ "$delay" -gt 900 ]; then
        delay=900
      fi
    fi
  elif printf '%s' "$err" | grep -qi 'rate limit'; then
    # Secondary/abuse limits keep remaining > 0; back off generously.
    delay=60
  fi
  if [ "$delay" -gt 0 ]; then
    echo "GitHub API rate limited; waiting ${delay}s" >&2
    sleep "$delay"
  fi
}

find_run() {
  local sha="$1" event="$2" branch="$3" since="$4" run_id="" runs=""
  local -a args=(-f "head_sha=$sha" -f per_page=10)
  [ -n "$event" ] && args+=(-f "event=$event")
  [ -n "$branch" ] && args+=(-f "branch=$branch")

  echo "Looking for GitHub run (sha=$sha event=${event:-any})..." >&2
  local err_file
  err_file=$(mktemp)
  for _ in {1..60}; do
    sleep 5
    if ! runs=$(gh api --method GET "repos/$REPO/actions/workflows/$WORKFLOW/runs" "${args[@]}" \
      -q '.workflow_runs[] | "\(.id) \(.created_at)"' 2>"$err_file"); then
      runs=""
      if [ ! -s "${err_file}.shown" ]; then
        cat "$err_file" >&2
        : >"${err_file}.shown"
      fi
      rate_limit_wait "$(cat "$err_file")"
    fi
    if [ -n "$since" ]; then
      # Skip runs created before the trigger so a stale run for the same
      # commit is not picked up while the new one is still registering.
      run_id=$(printf '%s\n' "$runs" | awk -v s="$since" '$2 >= s {print $1; exit}')
    else
      run_id=$(printf '%s\n' "$runs" | awk 'NR == 1 {print $1}')
    fi
    if [ -n "$run_id" ]; then
      rm -f "$err_file"
      echo "$run_id"
      return 0
    fi
  done
  rm -f "$err_file"
  return 1
}

# True when every unfinished job never received a hosted runner. A real
# build failure has a runner name, so this stays false and the run fails.
runner_not_acquired() {
  local run_id="$1" id runner ann bad=0
  while IFS=$'\t' read -r id runner; do
    [ -n "$id" ] || continue
    bad=1
    if [ -n "$runner" ]; then
      return 1
    fi
    ann=$(gh api "repos/$REPO/check-runs/$id/annotations" -q '.[].message' 2>/dev/null || true)
    if ! printf '%s\n' "$ann" | grep -q 'not acquired by Runner'; then
      return 1
    fi
  done < <(gh api "repos/$REPO/actions/runs/$run_id/jobs" \
    -q '.jobs[] | select(.conclusion != "success" and .conclusion != "skipped" and .conclusion != null) | [.id, (.runner_name // "")] | @tsv')
  [ "$bad" -eq 1 ]
}

rerun_unacquired() {
  local run_id="$1" id runner
  while IFS=$'\t' read -r id runner; do
    [ -n "$id" ] || continue
    [ -z "$runner" ] || continue
    echo "Rerunning job $id (no hosted runner was assigned)" >&2
    gh run rerun "$run_id" -R "$REPO" --job "$id"
  done < <(gh api "repos/$REPO/actions/runs/$run_id/jobs" \
    -q '.jobs[] | select(.conclusion != "success" and .conclusion != "skipped" and .conclusion != null) | [.id, (.runner_name // "")] | @tsv')
}

watch_run() {
  local run_id="$1" conclusion="" attempt err_file api_err status reruns=0
  echo "Watching GitHub run $run_id..."
  for attempt in $(seq 1 12); do
    # --exit-status does not treat every non-success conclusion as a
    # failure, so always verify the conclusion from the API afterwards.
    gh run watch "$run_id" -R "$REPO" --exit-status 2>&1 || true

    err_file=$(mktemp)
    if conclusion=$(gh api "repos/$REPO/actions/runs/$run_id" -q '.conclusion' 2>"$err_file"); then
      api_err=""
    else
      api_err=$(cat "$err_file")
      conclusion=""
    fi
    rm -f "$err_file"
    case "$conclusion" in
      success)
        return 0
        ;;
      failure | cancelled)
        if [ "$reruns" -lt 3 ] && runner_not_acquired "$run_id"; then
          reruns=$((reruns + 1))
          echo "Hosted runner was not acquired, rerunning ($reruns/3)" >&2
          rerun_unacquired "$run_id"
          for _ in 1 2 3 4 5 6; do
            status=$(gh api "repos/$REPO/actions/runs/$run_id" -q '.status' 2>/dev/null || true)
            if [ "$status" = "queued" ] || [ "$status" = "in_progress" ] || [ "$status" = "pending" ]; then
              break
            fi
            sleep 5
          done
          continue
        fi
        echo "GitHub run $run_id concluded: $conclusion" >&2
        return 1
        ;;
      timed_out | startup_failure | action_required | stale | skipped | neutral)
        echo "GitHub run $run_id concluded: $conclusion" >&2
        return 1
        ;;
      *)
        if [ "$attempt" -lt 12 ]; then
          echo "gh run watch lost connection (attempt $attempt), retrying..." >&2
          rate_limit_wait "$api_err"
          sleep 10
        fi
        ;;
    esac
  done

  echo "Could not determine conclusion for GitHub run $run_id" >&2
  return 1
}

case "${1:-}" in
  find)
    shift
    SHA=""
    EVENT=""
    BRANCH=""
    SINCE=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --sha)
          SHA="$2"
          shift 2
          ;;
        --event)
          EVENT="$2"
          shift 2
          ;;
        --branch)
          BRANCH="$2"
          shift 2
          ;;
        --since)
          SINCE="$2"
          shift 2
          ;;
        *)
          echo "Unknown option: $1" >&2
          exit 1
          ;;
      esac
    done
    [ -n "$SHA" ] || {
      echo "find requires --sha" >&2
      exit 1
    }
    find_run "$SHA" "$EVENT" "$BRANCH" "$SINCE"
    ;;
  "")
    echo "Usage: watch-github-run.sh find --sha <commit> [--event <event>] [--branch <branch>] [--since <iso8601>]" >&2
    echo "       watch-github-run.sh <run_id>" >&2
    exit 1
    ;;
  *)
    watch_run "$1"
    ;;
esac
