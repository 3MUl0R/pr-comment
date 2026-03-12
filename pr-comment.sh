#!/usr/bin/env bash
set -euo pipefail

# ─── Resolve repo ────────────────────────────────────────────────────────────
REPO="${INPUT_REPO_OWNER}/${INPUT_REPO_NAME}"
API="repos/${REPO}"

# ─── Resolve issue/PR number ─────────────────────────────────────────────────
ISSUE_NUMBER=""

if [[ -n "${INPUT_ISSUE:-}" ]]; then
  ISSUE_NUMBER="$INPUT_ISSUE"
elif [[ -f "$GITHUB_EVENT_PATH" ]]; then
  # Try pull_request.number first, then issue.number
  ISSUE_NUMBER=$(jq -r '.pull_request.number // .issue.number // empty' "$GITHUB_EVENT_PATH" 2>/dev/null || true)
fi

# If still empty, look up PRs associated with this commit
if [[ -z "$ISSUE_NUMBER" ]] && [[ -n "${GITHUB_SHA:-}" ]]; then
  ISSUE_NUMBER=$(gh api "${API}/commits/${GITHUB_SHA}/pulls" --jq '.[0].number' 2>/dev/null || true)
fi

if [[ -z "$ISSUE_NUMBER" ]]; then
  echo "::notice::No issue or PR number found. Use a pull_request event, provide an issue input, or ensure the commit is associated with a PR."
  echo "comment-created=false" >> "$GITHUB_OUTPUT"
  exit 0
fi

# ─── Build message ───────────────────────────────────────────────────────────
MESSAGE=""

# Status-specific messages take priority
case "${INPUT_STATUS:-}" in
  success)   [[ -n "${INPUT_MESSAGE_SUCCESS:-}" ]]   && MESSAGE="$INPUT_MESSAGE_SUCCESS" ;;
  failure)   [[ -n "${INPUT_MESSAGE_FAILURE:-}" ]]    && MESSAGE="$INPUT_MESSAGE_FAILURE" ;;
  cancelled) [[ -n "${INPUT_MESSAGE_CANCELLED:-}" ]]  && MESSAGE="$INPUT_MESSAGE_CANCELLED" ;;
  skipped)   [[ -n "${INPUT_MESSAGE_SKIPPED:-}" ]]    && MESSAGE="$INPUT_MESSAGE_SKIPPED" ;;
esac

# Fall back to message or message-path
if [[ -z "$MESSAGE" ]]; then
  if [[ -n "${INPUT_MESSAGE_PATH:-}" ]]; then
    while IFS= read -r filepath; do
      filepath=$(echo "$filepath" | xargs)  # trim whitespace
      [[ -z "$filepath" ]] && continue
      if [[ -f "$filepath" ]]; then
        [[ -n "$MESSAGE" ]] && MESSAGE+=$'\n'
        MESSAGE+=$(cat "$filepath")
      else
        echo "::warning::File not found: $filepath"
      fi
    done <<< "$INPUT_MESSAGE_PATH"
  elif [[ -n "${INPUT_MESSAGE:-}" ]]; then
    MESSAGE="$INPUT_MESSAGE"
  fi
fi

if [[ -z "$MESSAGE" ]]; then
  echo "::error::No message provided. Set message, message-path, or a status-specific message."
  exit 1
fi

# Preformatted: wrap in code block
if [[ "${INPUT_PREFORMATTED:-false}" == "true" ]]; then
  MESSAGE=$(printf '```\n%s\n```' "$MESSAGE")
fi

# ─── Message ID header ──────────────────────────────────────────────────────
# Hidden HTML comment used to identify this comment for updates
if [[ -n "${INPUT_MESSAGE_ID:-}" ]]; then
  MSG_MARKER="<!-- pr-comment:${INPUT_MESSAGE_ID} -->"
else
  MSG_MARKER="<!-- pr-comment -->"
fi

# ─── Find existing comment ──────────────────────────────────────────────────
EXISTING_ID=""
EXISTING_BODY=""

if [[ "${INPUT_ALLOW_REPEATS:-false}" != "true" ]]; then
  # Search through all comments for our marker
  RESULT=$(gh api "${API}/issues/${ISSUE_NUMBER}/comments" --paginate --jq "
    .[] | select(.body | contains(\"${MSG_MARKER}\")) | {id, body}
  " 2>/dev/null || true)

  if [[ -n "$RESULT" ]]; then
    EXISTING_ID=$(echo "$RESULT" | jq -r '.id' | head -1)
    EXISTING_BODY=$(echo "$RESULT" | jq -r '.body' | head -1)
    echo "Found existing comment: $EXISTING_ID"
  fi
fi

# update-only: exit if no existing comment
if [[ -z "$EXISTING_ID" ]] && [[ "${INPUT_UPDATE_ONLY:-false}" == "true" ]]; then
  echo "::notice::No existing comment found and update-only is true, skipping."
  echo "comment-created=false" >> "$GITHUB_OUTPUT"
  exit 0
fi

# ─── Find and replace ───────────────────────────────────────────────────────
if [[ -n "${INPUT_FIND:-}" ]] && [[ -n "$EXISTING_BODY" ]]; then
  # Strip the header from existing body for replacement
  WORK_BODY=$(echo "$EXISTING_BODY" | tail -n +3)

  # Process each find/replace pair
  i=0
  while IFS= read -r pattern; do
    pattern=$(echo "$pattern" | xargs)
    [[ -z "$pattern" ]] && continue

    # Get the corresponding replacement (or fall back to MESSAGE)
    REPL=""
    if [[ -n "${INPUT_REPLACE:-}" ]]; then
      REPL=$(echo "$INPUT_REPLACE" | sed -n "$((i + 1))p" | xargs)
    fi
    [[ -z "$REPL" ]] && REPL="$MESSAGE"

    # Use perl for regex replacement (available on all GitHub runners)
    WORK_BODY=$(echo "$WORK_BODY" | perl -pe "s/${pattern}/${REPL}/gi" 2>/dev/null || echo "$WORK_BODY")
    i=$((i + 1))
  done <<< "$INPUT_FIND"

  MESSAGE="$WORK_BODY"
fi

# ─── Compose final body ─────────────────────────────────────────────────────
BODY=$(printf '%s\n\n%s' "$MSG_MARKER" "$MESSAGE")

# ─── Create or update comment ───────────────────────────────────────────────
if [[ -n "$EXISTING_ID" ]]; then
  if [[ "${INPUT_REFRESH_POSITION:-false}" == "true" ]]; then
    # Delete and recreate to move to bottom
    gh api "${API}/issues/comments/${EXISTING_ID}" -X DELETE 2>/dev/null || true
    COMMENT_RESULT=$(gh api "${API}/issues/${ISSUE_NUMBER}/comments" -f body="$BODY" --jq '.id')
    echo "Deleted #${EXISTING_ID} and created #${COMMENT_RESULT}"
    echo "comment-created=true" >> "$GITHUB_OUTPUT"
  else
    COMMENT_RESULT=$(gh api "${API}/issues/comments/${EXISTING_ID}" -X PATCH -f body="$BODY" --jq '.id')
    echo "Updated comment #${COMMENT_RESULT}"
    echo "comment-updated=true" >> "$GITHUB_OUTPUT"
  fi
else
  COMMENT_RESULT=$(gh api "${API}/issues/${ISSUE_NUMBER}/comments" -f body="$BODY" --jq '.id')
  echo "Created comment #${COMMENT_RESULT}"
  echo "comment-created=true" >> "$GITHUB_OUTPUT"
fi

if [[ -n "${COMMENT_RESULT:-}" ]]; then
  echo "comment-id=${COMMENT_RESULT}" >> "$GITHUB_OUTPUT"
else
  echo "comment-created=false" >> "$GITHUB_OUTPUT"
  echo "comment-updated=false" >> "$GITHUB_OUTPUT"
fi
