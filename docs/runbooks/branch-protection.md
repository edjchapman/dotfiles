# Runbook: branch protection on `main`

The `main` branch is protected so that:

- **Direct pushes are blocked.** All changes go via PR.
- **All 12 CI checks must pass** before merge: `ShellCheck`, `shfmt`, `yamllint`, `markdownlint`, `gitleaks`, `pre-commit (all hooks)`, four `chezmoi templates (…)` matrix cells, `plist XML validation`, and `brew bundle check (macOS)`. The `bats unit tests` job and the dedicated `docs.yml` workflow also run on PRs but are **not** required checks — `docs.yml` only runs on docs-path changes, so requiring it would block every non-docs PR.
- **Branches must be up to date with `main`** before merging (`strict: true`). This forces CI to re-run on the merge candidate, not the stale branch state.
- **Linear history.** No merge commits — only squash merges.
- **Conversation resolution required.** Inline review threads must be resolved before merge.
- **No force pushes**, **no deletions** of `main`.
- **Admin bypass enabled** (`enforce_admins: false`). You can always merge in emergencies.

!!! warning "Use admin bypass sparingly"
    `enforce_admins: false` is a fire-escape, not a daily-driver. Bypassing the 12 required checks defeats their purpose. Reserve for genuine emergencies (CI broken in a way that blocks all PRs) and document the reason in the PR description.

Repo-level merge settings reinforce this:

- Squash-merge only (`merge-commit` and `rebase-merge` disabled).
- Auto-delete branch on merge.
- Squash commit defaults: title from PR title, message blank.

!!! warning "Keep the squash message blank"
    GitHub skips every push-triggered workflow for a commit whose message contains `[skip ci]`. Dependabot PR bodies quote upstream commit titles, so with the PR body as the squash message, merging #253 put that marker on `main` and CI, Docs, Release and Auto-rebase never ran ([#260](https://github.com/edjchapman/dotfiles/issues/260)). The PR description stays on the PR. A footer release-please must read (`BREAKING CHANGE:`, `Release-As:`) has to be typed into the merge dialog; for a breaking change, `!` in the title does the same job.

## Check stages

```mermaid
flowchart LR
    PR["PR opened / pushed"]

    subgraph LINT["Lint stage"]
        SC["ShellCheck"]
        SF["shfmt"]
        YL["yamllint"]
        ML["markdownlint"]
    end

    subgraph SECRET["Secret stage"]
        GL["gitleaks"]
        PC["pre-commit (all hooks)"]
    end

    subgraph TMPL["Template stage"]
        T1["chezmoi templates<br/>personal/arm64"]
        T2["chezmoi templates<br/>personal/amd64"]
        T3["chezmoi templates<br/>work/arm64"]
        T4["chezmoi templates<br/>work/amd64"]
    end

    subgraph FMT["Format / validation stage"]
        PL["plist XML validation"]
        BB["brew bundle check (macOS)"]
    end

    GATE["Merge gate<br/>(all 12 required)"]

    PR --> LINT
    PR --> SECRET
    PR --> TMPL
    PR --> FMT
    LINT --> GATE
    SECRET --> GATE
    TMPL --> GATE
    FMT --> GATE
```

## Recovering the protection

If branch protection ever gets removed (manually disabled, repo cloned to a new owner, etc.), recreate it with:

```bash
gh api -X PATCH repos/edjchapman/dotfiles \
  -F allow_merge_commit=false \
  -F allow_rebase_merge=false \
  -F allow_squash_merge=true \
  -F delete_branch_on_merge=true \
  -f squash_merge_commit_title=PR_TITLE \
  -f squash_merge_commit_message=BLANK

gh api -X PUT repos/edjchapman/dotfiles/branches/main/protection --input - <<'JSON'
{
  "required_status_checks": {
    "strict": true,
    "contexts": [
      "ShellCheck",
      "shfmt",
      "yamllint",
      "markdownlint",
      "gitleaks",
      "pre-commit (all hooks)",
      "chezmoi templates (personal / amd64)",
      "chezmoi templates (personal / arm64)",
      "chezmoi templates (work / amd64)",
      "chezmoi templates (work / arm64)",
      "plist XML validation",
      "brew bundle check (macOS)"
    ]
  },
  "enforce_admins": false,
  "required_pull_request_reviews": {
    "dismiss_stale_reviews": false,
    "require_code_owner_reviews": false,
    "required_approving_review_count": 0,
    "require_last_push_approval": false
  },
  "restrictions": null,
  "required_linear_history": true,
  "allow_force_pushes": false,
  "allow_deletions": false,
  "required_conversation_resolution": true,
  "lock_branch": false,
  "allow_fork_syncing": false
}
JSON
```

## Verifying current state

```bash
gh api repos/edjchapman/dotfiles/branches/main/protection -q '.required_status_checks.contexts'
gh api repos/edjchapman/dotfiles -q '.allow_squash_merge,.allow_merge_commit,.allow_rebase_merge,.delete_branch_on_merge,.squash_merge_commit_title,.squash_merge_commit_message'
```

## Updating the required-checks list

If a new CI job is added in `.github/workflows/ci.yml`, it will run on every PR but **will not be required** until added to the protection list. To require a new check, re-run the `gh api -X PUT …/protection` command with the updated `contexts` array.
