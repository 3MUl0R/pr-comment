# PR Comment

A lightweight GitHub Action to add, update, or manage pull request comments.

**Zero dependencies** — pure shell + GitHub CLI. No Node.js, no `node_modules`, no build step. Immune to Node.js version deprecations.

## Usage

### Basic

```yaml
- uses: 3MUl0R/pr-comment@v1
  with:
    message: |
      Deployment succeeded!
      Version: ${{ env.VERSION }}
```

### Status-aware messages

```yaml
- uses: 3MUl0R/pr-comment@v1
  if: success() || failure()
  with:
    message-success: "Deploy succeeded"
    message-failure: "Deploy failed"
```

### Update instead of duplicate

```yaml
- uses: 3MUl0R/pr-comment@v1
  with:
    message-id: "deploy-status"
    message: "Latest deploy: ${{ env.VERSION }}"
```

### Read message from file

```yaml
- uses: 3MUl0R/pr-comment@v1
  with:
    message-path: coverage-report.txt
    preformatted: true
```

## Inputs

| Input | Default | Description |
|-------|---------|-------------|
| `message` | | Comment body |
| `message-path` | | Path(s) to file(s) to use as message (newline-separated) |
| `message-id` | | Unique ID for finding/updating existing comments |
| `refresh-message-position` | `false` | Delete + recreate to move updated comment to bottom |
| `repo-token` | `${{ github.token }}` | GitHub token |
| `repo-owner` | `${{ github.repository_owner }}` | Repository owner |
| `repo-name` | `${{ github.event.repository.name }}` | Repository name |
| `allow-repeats` | `false` | Allow duplicate comments |
| `status` | `${{ job.status }}` | Job status for status-specific messages |
| `message-success` | | Message when status is `success` |
| `message-failure` | | Message when status is `failure` |
| `message-cancelled` | | Message when status is `cancelled` |
| `message-skipped` | | Message when status is `skipped` |
| `issue` | | Explicit issue/PR number |
| `update-only` | `false` | Only update existing comments, don't create new |
| `preformatted` | `false` | Wrap message in a code block |
| `find` | | Regex pattern(s) to find in existing comment (one per line) |
| `replace` | | Replacement(s) for find patterns (one per line) |

## Outputs

| Output | Description |
|--------|-------------|
| `comment-created` | `true` if a new comment was created |
| `comment-updated` | `true` if an existing comment was updated |
| `comment-id` | ID of the created or updated comment |

## Why?

Most PR comment actions are built on Node.js and ship hundreds of dependencies. Every few years, GitHub deprecates the Node.js version and every action needs updating. This action uses only `bash`, `jq`, and `gh` — all pre-installed on GitHub runners — so it never needs a Node.js migration.

## License

MIT
