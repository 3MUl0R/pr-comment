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
    # Use a temp file to preserve trailing newlines in file contents
    MSG_TMPFILE=$(mktemp)
    trap 'rm -f "$MSG_TMPFILE"' EXIT
    first_file=true

    while IFS= read -r raw_pattern; do
      # Strip trailing carriage return only
      raw_pattern="${raw_pattern%$'\r'}"
      [[ -z "$raw_pattern" ]] && continue

      # Expand globs only when metacharacters are present; otherwise treat as literal
      files_to_read=()
      if [[ "$raw_pattern" == *'*'* ]] || [[ "$raw_pattern" == *'?'* ]] || [[ "$raw_pattern" == *'['* ]]; then
        shopt -s nullglob
        for f in $raw_pattern; do
          [[ -f "$f" ]] && files_to_read+=("$f")
        done
        shopt -u nullglob
        if [[ ${#files_to_read[@]} -eq 0 ]]; then
          echo "::warning::No files matched glob: $raw_pattern"
        fi
      else
        files_to_read=("$raw_pattern")
      fi

      for filepath in "${files_to_read[@]}"; do
        if [[ -f "$filepath" ]]; then
          if [[ "$first_file" != "true" ]]; then
            printf '\n' >> "$MSG_TMPFILE"
          fi
          cat "$filepath" >> "$MSG_TMPFILE"
          first_file=false
        else
          echo "::warning::File not found: $filepath"
        fi
      done
    done <<< "$INPUT_MESSAGE_PATH"

    if [[ -s "$MSG_TMPFILE" ]]; then
      MESSAGE=$(<"$MSG_TMPFILE")
    fi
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
  # Search for comments containing our marker OR the legacy pr-comment marker.
  # Uses jq --arg to avoid shell injection via message-id.
  LEGACY_MARKER="${MSG_MARKER//add-pr-comment/pr-comment}"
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
        REPL="$INPUT_REPLACE"
      else
        REPL=$(printf '%s\n' "$INPUT_REPLACE" | sed -n "$((i + 1))p")
        REPL="${REPL%$'\r'}"
      fi
    fi
    [[ -z "$REPL" ]] && REPL="$MESSAGE"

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

        # Compile the regex with the requested modifiers
        my $re;
        if    ($mods =~ /i/ && $mods =~ /s/ && $mods =~ /m/) { $re = qr/(?ism:$pat)/; }
        elsif ($mods =~ /i/ && $mods =~ /s/)                 { $re = qr/(?is:$pat)/;  }
        elsif ($mods =~ /i/ && $mods =~ /m/)                 { $re = qr/(?im:$pat)/;  }
        elsif ($mods =~ /s/ && $mods =~ /m/)                 { $re = qr/(?sm:$pat)/;  }
        elsif ($mods =~ /i/)                                  { $re = qr/(?i:$pat)/;   }
        elsif ($mods =~ /s/)                                  { $re = qr/(?s:$pat)/;   }
        elsif ($mods =~ /m/)                                  { $re = qr/(?m:$pat)/;   }
        else                                                  { $re = qr/$pat/;        }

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
