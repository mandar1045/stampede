#!/usr/bin/env bash
# Comments on the pull request with how this branch compares with the base
# branch, as one comment that each new push updates.
set -uo pipefail

marker='<!-- stampede -->'

{
  echo "$marker"
  echo "## Load test"
  echo

  if [ -f stampede-base.json ] && [ -f stampede-head.json ]; then
    mix stampede.compare stampede-base.json stampede-head.json --format markdown \
      --max-regression "${STAMPEDE_MAX_REGRESSION:-20}" 2>&1 | grep -v '^\*\* (exit)'
  elif [ -f stampede-head.json ]; then
    echo "The base branch has no load test to compare with yet."
  else
    echo "The load test didn't run. See the job's log."
  fi

  echo
  echo "The HTML report is in the [run's artifacts](${STAMPEDE_RUN_URL:-})."
} > stampede-comment.md

existing=$(gh api "repos/$STAMPEDE_REPO/issues/$STAMPEDE_PR/comments" --paginate \
  --jq ".[] | select(.body | startswith(\"$marker\")) | .id" | head -n 1)

if [ -n "$existing" ]; then
  gh api -X PATCH "repos/$STAMPEDE_REPO/issues/comments/$existing" -F body=@stampede-comment.md > /dev/null
else
  gh api -X POST "repos/$STAMPEDE_REPO/issues/$STAMPEDE_PR/comments" -F body=@stampede-comment.md > /dev/null
fi
