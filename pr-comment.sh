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
  # For GHES, gh expects GH_ENTERPRISE_TOKEN. If not explicitly provided,
  # fall back to the repo-token so users don't need to set both.
  if [[ -z "${INPUT_GITHUB_ENTERPRISE_TOKEN:-}" ]]; then
    export GH_ENTERPRISE_TOKEN="${GH_TOKEN}"
  else
    export GH_ENTERPRISE_TOKEN="$INPUT_GITHUB_ENTERPRISE_TOKEN"
  fi
fi
if [[ -n "${INPUT_GITHUB_ENTERPRISE_TOKEN:-}" ]] && [[ -z "${INPUT_GITHUB_HOST:-}" ]]; then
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

# ─── Temp file for building the final body ───────────────────────────────────
# Using a temp file throughout avoids shell command-substitution stripping
# trailing newlines from file contents.
BODY_TMPFILE=$(mktemp)
trap 'rm -f "$BODY_TMPFILE"' EXIT

# ─── Build message ───────────────────────────────────────────────────────────
MESSAGE=""
USE_BODY_FILE=false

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
    # Support glob expansion like the original action.
    # Write directly to temp file to preserve trailing newlines.
    first_file=true

    while IFS= read -r raw_pattern; do
      # Strip trailing carriage return only
      raw_pattern="${raw_pattern%$'\r'}"
      [[ -z "$raw_pattern" ]] && continue

      # Expand globs only when metacharacters are present; otherwise treat as literal.
      # Use compgen -G for safe expansion that handles spaces in directory names.
      files_to_read=()
      if [[ "$raw_pattern" == *'*'* ]] || [[ "$raw_pattern" == *'?'* ]] || [[ "$raw_pattern" == *'['* ]]; then
        while IFS= read -r match; do
          [[ -f "$match" ]] && files_to_read+=("$match")
        done < <(compgen -G "$raw_pattern" 2>/dev/null || true)
        if [[ ${#files_to_read[@]} -eq 0 ]]; then
          echo "::warning::No files matched glob: $raw_pattern"
        fi
      else
        files_to_read=("$raw_pattern")
      fi

      for filepath in "${files_to_read[@]}"; do
        if [[ -f "$filepath" ]]; then
          if [[ "$first_file" != "true" ]]; then
            printf '\n' >> "$BODY_TMPFILE"
          fi
          cat "$filepath" >> "$BODY_TMPFILE"
          first_file=false
        else
          echo "::warning::File not found: $filepath"
        fi
      done
    done <<< "$INPUT_MESSAGE_PATH"

    if [[ -s "$BODY_TMPFILE" ]]; then
      # Mark that we have file-based content; we'll use the temp file path
      # directly when sending to avoid losing trailing newlines.
      USE_BODY_FILE=true
      MESSAGE="(from file)"  # non-empty sentinel for later checks
    fi
  elif [[ -n "${INPUT_MESSAGE:-}" ]]; then
    MESSAGE="$INPUT_MESSAGE"
  fi
fi

# Preformatted: wrap in code block
if [[ "${INPUT_PREFORMATTED:-false}" == "true" ]]; then
  if [[ "$USE_BODY_FILE" == "true" ]]; then
    # Wrap temp file content in code block
    WRAPPED_TMPFILE=$(mktemp)
    printf '```\n' > "$WRAPPED_TMPFILE"
    cat "$BODY_TMPFILE" >> "$WRAPPED_TMPFILE"
    printf '\n```' >> "$WRAPPED_TMPFILE"
    mv "$WRAPPED_TMPFILE" "$BODY_TMPFILE"
  elif [[ -n "$MESSAGE" ]]; then
    MESSAGE=$(printf '```\n%s\n```' "$MESSAGE")
  fi
fi

# ─── Message ID header ──────────────────────────────────────────────────────
# Use the same marker format as mshick/add-pr-comment for backward compatibility
if [[ -n "${INPUT_MESSAGE_ID:-}" ]]; then
  MSG_MARKER="<!-- add-pr-comment:${INPUT_MESSAGE_ID} -->"
  # Build legacy marker directly from the input, not by string replacement,
  # to avoid corrupting message-ids that contain "add-pr-comment"
  LEGACY_MARKER="<!-- pr-comment:${INPUT_MESSAGE_ID} -->"
else
  MSG_MARKER="<!-- add-pr-comment -->"
  LEGACY_MARKER="<!-- pr-comment -->"
fi

# ─── Find existing comment ──────────────────────────────────────────────────
EXISTING_ID=""
EXISTING_BODY=""

if [[ "${INPUT_ALLOW_REPEATS:-false}" != "true" ]]; then
  # Search for comments containing our marker OR the legacy pr-comment marker.
  # Uses jq --arg to avoid shell injection via message-id.
  RESULT=$(gh api "${API}/issues/${ISSUE_NUMBER}/comments" --paginate 2>/dev/null \
    | jq --arg marker "$MSG_MARKER" --arg legacy "$LEGACY_MARKER" -c \
      '.[] | select((.body | contains($marker)) or (.body | contains($legacy))) | {id, body}' 2>/dev/null \
    | head -1 || true)

  if [[ -n "$RESULT" ]]; then
    EXISTING_ID=$(printf '%s' "$RESULT" | jq -r '.id')
    EXISTING_BODY=$(printf '%s' "$RESULT" | jq -r '.body')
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
    # Supported: g (global), i (case-insensitive), m (multiline), s (dotall)
    # Unsupported: u, y — these are JavaScript-specific and not available in Perl
    MODIFIERS="gi"
    if [[ "$pattern" =~ ^(.+)/([gimsuy]{1,6})$ ]]; then
      pattern="${BASH_REMATCH[1]}"
      MODIFIERS="${BASH_REMATCH[2]}"
      # Warn about unsupported modifiers
      if [[ "$MODIFIERS" == *u* ]] || [[ "$MODIFIERS" == *y* ]]; then
        echo "::warning::Modifiers 'u' and 'y' are not supported and will be ignored in pattern: ${BASH_REMATCH[0]}"
      fi
    fi

    # Get the corresponding replacement line, or fall back to MESSAGE
    REPL=""
    if [[ -n "${INPUT_REPLACE:-}" ]]; then
      # Extract line i+1; if only one replacement line and multiple patterns,
      # use the full replacement text (original behavior from message.ts#L101)
      REPL_LINE_COUNT=$(printf '%s\n' "$INPUT_REPLACE" | wc -l)
      if [[ "$REPL_LINE_COUNT" -le 1 ]] && [[ $i -gt 0 ]]; then
        REPL="$INPUT_REPLACE"
      else
        REPL=$(printf '%s\n' "$INPUT_REPLACE" | sed -n "$((i + 1))p")
        REPL="${REPL%$'\r'}"
      fi
    fi
    if [[ -z "$REPL" ]]; then
      if [[ "$USE_BODY_FILE" == "true" ]]; then
        REPL=$(<"$BODY_TMPFILE")
      else
        REPL="$MESSAGE"
      fi
    fi

    # Use perl safely: pattern and replacement are passed via environment
    # variables, never interpolated into Perl source code.
    # The regex is compiled from $ENV, and replacement is treated as a
    # literal string (no Perl interpolation of $1, @array, etc.).
    WORK_BODY=$(
      PERL_PATTERN="$pattern" PERL_REPL="$REPL" PERL_MODS="$MODIFIERS" \
      perl -e '
        use strict;
        use warnings;
        my $pat  = $ENV{PERL_PATTERN};
        my $repl = $ENV{PERL_REPL};
        my $mods = $ENV{PERL_MODS};
        local $/;
        my $text = <STDIN>;

        # Build modifier string from supported flags only (g handled separately)
        my $inline_mods = "";
        $inline_mods .= "i" if $mods =~ /i/;
        $inline_mods .= "s" if $mods =~ /s/;
        $inline_mods .= "m" if $mods =~ /m/;

        # Compile the regex with inline modifiers
        my $re;
        if ($inline_mods ne "") {
          $re = qr/(?$inline_mods:$pat)/;
        } else {
          $re = qr/$pat/;
        }

        # Apply replacement as literal text (no interpolation)
        if ($mods =~ /g/) {
          $text =~ s/$re/\Q$repl\E/g;
        } else {
          $text =~ s/$re/\Q$repl\E/;
        }
        print $text;
      ' <<< "$WORK_BODY" 2>/dev/null || printf '%s' "$WORK_BODY"
    )
    i=$((i + 1))
  done <<< "$INPUT_FIND"

  MESSAGE="$WORK_BODY"
  USE_BODY_FILE=false  # find/replace result is in MESSAGE now
fi

# ─── Check we have a message ────────────────────────────────────────────────
# Deferred until after find/replace, which can produce a message without
# an explicit message input (parity with original main.ts#L94)
if [[ -z "$MESSAGE" ]]; then
  echo "::error::No message provided. Set message, message-path, a status-specific message, or use find/replace on an existing comment."
  exit 1
fi

# ─── Compose final body ─────────────────────────────────────────────────────
# Write the final body to a temp file, then build a JSON payload using jq
# and send via gh api --input. This avoids shell variable round-tripping
# which would strip trailing newlines from file-based content.
FINAL_BODY_FILE=$(mktemp)
JSON_PAYLOAD_FILE=$(mktemp)
trap 'rm -f "$BODY_TMPFILE" "$FINAL_BODY_FILE" "$JSON_PAYLOAD_FILE"' EXIT

if [[ "$USE_BODY_FILE" == "true" ]]; then
  # Message came from file(s) — prepend marker to the temp file content
  printf '%s\n\n' "$MSG_MARKER" > "$FINAL_BODY_FILE"
  cat "$BODY_TMPFILE" >> "$FINAL_BODY_FILE"
else
  printf '%s\n\n%s' "$MSG_MARKER" "$MESSAGE" > "$FINAL_BODY_FILE"
fi

# Build JSON payload from file content using jq (preserves all whitespace)
jq -Rs '{body: .}' < "$FINAL_BODY_FILE" > "$JSON_PAYLOAD_FILE"

# ─── Create or update comment ───────────────────────────────────────────────
if [[ -n "$EXISTING_ID" ]]; then
  if [[ "${INPUT_REFRESH_POSITION:-false}" == "true" ]]; then
    # Delete and recreate to move to bottom
    # Fail on delete errors (don't silently create duplicates)
    gh api "${API}/issues/comments/${EXISTING_ID}" -X DELETE
    COMMENT_RESULT=$(gh api "${API}/issues/${ISSUE_NUMBER}/comments" --input "$JSON_PAYLOAD_FILE" --jq '.id')
    echo "Refreshed comment #${EXISTING_ID} -> #${COMMENT_RESULT}"
    # Original reports comment-updated for refresh mode (main.ts#L126)
    echo "comment-updated=true" >> "$GITHUB_OUTPUT"
  else
    COMMENT_RESULT=$(gh api "${API}/issues/comments/${EXISTING_ID}" -X PATCH --input "$JSON_PAYLOAD_FILE" --jq '.id')
    echo "Updated comment #${COMMENT_RESULT}"
    echo "comment-updated=true" >> "$GITHUB_OUTPUT"
  fi
else
  COMMENT_RESULT=$(gh api "${API}/issues/${ISSUE_NUMBER}/comments" --input "$JSON_PAYLOAD_FILE" --jq '.id')
  echo "Created comment #${COMMENT_RESULT}"
  echo "comment-created=true" >> "$GITHUB_OUTPUT"
fi

if [[ -n "${COMMENT_RESULT:-}" ]]; then
  echo "comment-id=${COMMENT_RESULT}" >> "$GITHUB_OUTPUT"
else
  echo "comment-created=false" >> "$GITHUB_OUTPUT"
  echo "comment-updated=false" >> "$GITHUB_OUTPUT"
fi
