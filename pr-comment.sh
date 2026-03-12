#!/usr/bin/env bash
set -euo pipefail

# ─── Validate required tools ────────────────────────────────────────────────
for tool in gh jq perl; do
  if ! command -v "$tool" &>/dev/null; then
    echo "::error::Required tool '$tool' is not installed."
    exit 1
  fi
done

# ─── Resolve repo ────────────────────────────────────────────────────────────
REPO="${INPUT_REPO_OWNER}/${INPUT_REPO_NAME}"
API="repos/${REPO}"

# ─── GHES support ────────────────────────────────────────────────────────────
if [[ -n "${INPUT_GITHUB_HOST:-}" ]]; then
  export GH_HOST="$INPUT_GITHUB_HOST"
fi
if [[ -n "${INPUT_GITHUB_ENTERPRISE_TOKEN:-}" ]]; then
  export GH_ENTERPRISE_TOKEN="$INPUT_GITHUB_ENTERPRISE_TOKEN"
fi

# ─── Resolve issue/PR number ─────────────────────────────────────────────────
ISSUE_NUMBER=""

if [[ -n "${INPUT_ISSUE:-}" ]]; then
  ISSUE_NUMBER="$INPUT_ISSUE"
elif [[ -f "${GITHUB_EVENT_PATH:-}" ]]; then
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

# ─── Validate mutually exclusive inputs ──────────────────────────────────────
if [[ -n "${INPUT_MESSAGE:-}" ]] && [[ -n "${INPUT_MESSAGE_PATH:-}" ]]; then
  echo "::error::Cannot specify both 'message' and 'message-path'. Use one or the other."
  exit 1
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
    # Support glob expansion like the original action
    while IFS= read -r raw_pattern; do
      # Strip trailing carriage return only (preserve all other whitespace)
      raw_pattern="${raw_pattern%$'\r'}"
      [[ -z "$raw_pattern" ]] && continue
      # Expand globs; if no match, the pattern is treated as a literal path
      shopt -s nullglob
      expanded=( $raw_pattern )
      shopt -u nullglob
      if [[ ${#expanded[@]} -eq 0 ]]; then
        expanded=( "$raw_pattern" )
      fi
      for filepath in "${expanded[@]}"; do
        if [[ -f "$filepath" ]]; then
          [[ -n "$MESSAGE" ]] && MESSAGE+=$'\n'
          # Read file preserving trailing newlines by appending a sentinel
          content=$(cat "$filepath"; echo _SENTINEL_)
          content="${content%_SENTINEL_}"
          # Strip only the final trailing newline (cat adds one)
          content="${content%$'\n'}"
          MESSAGE+="$content"
        else
          echo "::warning::File not found: $filepath"
        fi
      done
    done <<< "$INPUT_MESSAGE_PATH"
  elif [[ -n "${INPUT_MESSAGE:-}" ]]; then
    MESSAGE="$INPUT_MESSAGE"
  fi
fi

# Preformatted: wrap in code block
if [[ "${INPUT_PREFORMATTED:-false}" == "true" ]] && [[ -n "$MESSAGE" ]]; then
  MESSAGE=$(printf '```\n%s\n```' "$MESSAGE")
fi

# ─── Message ID header ──────────────────────────────────────────────────────
# Use the same marker format as mshick/add-pr-comment for backward compatibility
if [[ -n "${INPUT_MESSAGE_ID:-}" ]]; then
  MSG_MARKER="<!-- add-pr-comment:${INPUT_MESSAGE_ID} -->"
else
  MSG_MARKER="<!-- add-pr-comment -->"
fi

# ─── Find existing comment ──────────────────────────────────────────────────
EXISTING_ID=""
EXISTING_BODY=""

if [[ "${INPUT_ALLOW_REPEATS:-false}" != "true" ]]; then
  # Search through all comments for our marker using jq --arg to avoid injection
  # Output as compact JSON objects, one per line
  RESULT=$(gh api "${API}/issues/${ISSUE_NUMBER}/comments" --paginate \
    --jq "$(jq -n --arg marker "$MSG_MARKER" '$marker' | sed 's/^"//' | sed 's/"$//' | xargs -I{} echo ".[] | select(.body | contains(\"{}\")) | {id, body}")" \
    2>/dev/null || true)

  # Safer approach: dump all comments and filter with jq using --arg
  if [[ -z "$RESULT" ]]; then
    RESULT=$(gh api "${API}/issues/${ISSUE_NUMBER}/comments" --paginate 2>/dev/null \
      | jq --arg marker "$MSG_MARKER" -c '.[] | select(.body | contains($marker)) | {id, body}' 2>/dev/null \
      | head -1 || true)
  fi

  if [[ -n "$RESULT" ]]; then
    # Extract from the first matching compact JSON object
    EXISTING_ID=$(echo "$RESULT" | head -1 | jq -r '.id')
    EXISTING_BODY=$(echo "$RESULT" | head -1 | jq -r '.body')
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
  # Strip the marker header (first two lines: marker + blank line)
  WORK_BODY=$(printf '%s' "$EXISTING_BODY" | tail -n +3)

  # Process each find/replace pair
  i=0
  while IFS= read -r pattern; do
    # Strip trailing CR only
    pattern="${pattern%$'\r'}"
    [[ -z "$pattern" ]] && continue

    # Parse inline modifiers like /gi, /m, /s (same as original message.ts#L82)
    # Format: pattern/modifiers — if trailing /flags found, extract them
    MODIFIERS="gi"
    if [[ "$pattern" =~ ^(.+)/([gimsuy]{1,6})$ ]]; then
      pattern="${BASH_REMATCH[1]}"
      MODIFIERS="${BASH_REMATCH[2]}"
    fi

    # Get the corresponding replacement line, or fall back to MESSAGE
    REPL=""
    if [[ -n "${INPUT_REPLACE:-}" ]]; then
      # Extract line i+1; if only one replacement line and multiple patterns,
      # use the full replacement text (original behavior from message.ts#L101)
      REPL_LINE_COUNT=$(printf '%s\n' "$INPUT_REPLACE" | wc -l)
      if [[ "$REPL_LINE_COUNT" -le 1 ]] && [[ $i -gt 0 ]]; then
        # Single replacement for multiple patterns: reuse it
        REPL="$INPUT_REPLACE"
      else
        REPL=$(printf '%s\n' "$INPUT_REPLACE" | sed -n "$((i + 1))p")
        # Strip trailing CR
        REPL="${REPL%$'\r'}"
      fi
    fi
    [[ -z "$REPL" ]] && REPL="$MESSAGE"

    # Use perl with env vars to avoid shell injection — pattern and replacement
    # are passed via environment, not interpolated into the perl source
    WORK_BODY=$(
      PERL_PATTERN="$pattern" PERL_REPL="$REPL" PERL_MODS="$MODIFIERS" \
      perl -e '
        my $pat  = $ENV{PERL_PATTERN};
        my $repl = $ENV{PERL_REPL};
        my $mods = $ENV{PERL_MODS};
        local $/;
        my $text = <STDIN>;
        # Build the replacement as a literal string (no interpolation)
        $repl =~ s/\\/\\\\/g;
        # Apply with eval to support modifier flags
        eval "\$text =~ s/\$pat/\$repl/$mods";
        print $text;
      ' <<< "$WORK_BODY" 2>/dev/null || printf '%s' "$WORK_BODY"
    )
    i=$((i + 1))
  done <<< "$INPUT_FIND"

  MESSAGE="$WORK_BODY"
fi

# ─── Check we have a message ────────────────────────────────────────────────
# Deferred until after find/replace, which can produce a message without
# an explicit message input (parity with original main.ts#L94)
if [[ -z "$MESSAGE" ]]; then
  echo "::error::No message provided. Set message, message-path, a status-specific message, or use find/replace on an existing comment."
  exit 1
fi

# ─── Compose final body ─────────────────────────────────────────────────────
BODY=$(printf '%s\n\n%s' "$MSG_MARKER" "$MESSAGE")

# ─── Create or update comment ───────────────────────────────────────────────
if [[ -n "$EXISTING_ID" ]]; then
  if [[ "${INPUT_REFRESH_POSITION:-false}" == "true" ]]; then
    # Delete and recreate to move to bottom
    # Fail on delete errors (don't silently create duplicates)
    gh api "${API}/issues/comments/${EXISTING_ID}" -X DELETE
    COMMENT_RESULT=$(gh api "${API}/issues/${ISSUE_NUMBER}/comments" -f body="$BODY" --jq '.id')
    echo "Refreshed comment #${EXISTING_ID} -> #${COMMENT_RESULT}"
    # Original reports comment-updated for refresh mode (main.ts#L126)
    echo "comment-updated=true" >> "$GITHUB_OUTPUT"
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
