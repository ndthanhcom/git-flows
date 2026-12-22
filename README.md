# Git Flows

<!-- mbf:manifest:start -->
| Field | Value | Requirement |
| :--- | :--- | :--- |
| **name** | `git_extract` | Mandatory |
| **version** | `1.2.0` | Mandatory |
| **mbf-compat** | `>=1.0.0 <2.0.0` | Mandatory |
| **plugins** | `plugins/git_extract.sh` | Optional |
| **requires** | `log`, `exec` | Optional |
| **mbf-api** | `1` | Optional |
| **system-deps** | `git` | Optional |
<!-- mbf:manifest:end -->

An [MBF (Micro Bash Framework)](https://github.com/ndthanhcom/mbf) plugin (`git_extract`) for extracting sequential commits from the **current branch** of a source Git repository (`master` for a whole codebase, or a feature branch for a specific module) into a different **blank Git repository** (initialized on `master`) so it is easier to clean up or spin out a project.

## Features

- **Current-branch to `master` extraction**: Defaults `<end-commit>` to `HEAD` on the current branch (whether `master` or a feature branch) and initializes the new blank target repository on `master`.
- **Merge commit & path filtering**: Supports `--first-parent` (linearizing merge commits along the first-parent chain) and repeatable `-p`/`--path <path>` filtering for extracting a specific module or directory.
- **Empty commit handling**: Cleanly drops empty commits by default (`--empty=drop`) or preserves them when `--allow-empty` (`--empty=keep`) is passed.
- **Mid-history safety check**: Detects when a non-root range modifies files that existed prior to `<start-commit>` before applying onto a blank repo, failing fast with the list of pre-existing files.
- **Optional & fallback target identity**: Prompts interactively for optional `user.name` and `user.email` (press Enter to skip), never prompts during `--dry-run`, and prompts via `mbf::exec::prompt` if committer identity is missing (no local, global, or env identity) so `git am` does not fail unexpectedly.
- **Date preservation**: Supports `--preserve-dates` (`git am --committer-date-is-author-date`).
- **MBF native**: Full compatibility with `mbf plugin add`, `mbf doctor`, `mbf export`, `mbf::strict`, `--dry-run`, `preview`, and live tab completion.

## Installation

```bash
# From GitHub
mbf plugin add github.com/ndthanhcom/git_extract

# Or from a local clone
mbf plugin add ./git_extract
```

## CLI Usage

```bash
# Preview sequential commits on the current branch
mbf git_extract preview ./old-repo abc1234
mbf git_extract preview --first-parent --path src/auth ./old-repo abc1234 def5678

# Extract commits into a new blank repo (initialized on master; prompts for optional identity)
mbf git_extract run ./old-repo ./new-repo abc1234

# Extract a module with path filtering, first-parent linearization, preserved dates, and empty commits
mbf git_extract run ./old-repo ./new-repo abc1234 def5678 \
  --path src/auth \
  --first-parent \
  --preserve-dates \
  --allow-empty \
  --name "Jane Doe" \
  --email "jane@example.com" \
  --no-prompt

# Simulate extraction without prompting or modifying the target directory
mbf git_extract run --dry-run ./old-repo ./new-repo abc1234
```

## Using in Your Own MBF Scripts

```bash
#!/usr/bin/env bash
source "$(mbf --init)"
mbf::strict
mbf::use git_extract

mbf::git_extract::run \
  --source ./monorepo \
  --target ./extracted-module \
  --start abc1234 \
  --end HEAD \
  --path modules/auth \
  --preserve-dates \
  --no-prompt
```

## Validation & Testing

```bash
mbf doctor plugins/git_extract.sh
bash test/test_git_extract.sh
```
