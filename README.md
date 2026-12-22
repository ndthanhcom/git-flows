# Git Flows

<!-- mbf:manifest:start -->
| Field | Value | Requirement |
| :--- | :--- | :--- |
| **name** | `git_extract` | Mandatory |
| **version** | `1.0.0` | Mandatory |
| **mbf-compat** | `>=1.0.0 <2.0.0` | Mandatory |
| **plugins** | `plugins/git_extract.sh` | Optional |
| **requires** | `log`, `exec` | Optional |
| **mbf-api** | `1` | Optional |
| **system-deps** | `git` | Optional |
<!-- mbf:manifest:end -->

An [MBF (Micro Bash Framework)](https://github.com/ndthanhcom/mbf) plugin (`git_extract`) for extracting sequential commits from the **current branch** of a source Git repository (`master` for a whole codebase, or a feature branch for a specific module) into a different **blank Git repository** (initialized on `master`) so it is easier to clean up or spin out a project.

## Features

- **Current-branch to `master` extraction**: Defaults `<end-commit>` to `HEAD` on the current branch (whether `master` or a feature branch) and initializes the new blank target repository on `master`.
- **Mid-history extraction modes**: Automatically defaults to `--base start` when a mid-history extraction onto a blank repo touches pre-existing files, with explicit override options:
  - `--base start` *(default when pre-existing files are touched)*: Snapshot the full codebase at `<start-commit>` as commit #1 (preserving its message & author), then replay `<start-commit>..end`.
  - `--base all`: Snapshot the full codebase at `<start-commit>^` as commit #1, then replay `<start-commit>..end`.
  - `--base touched`: Snapshot only the pre-existing files touched by your range at `<start-commit>^` as commit #1, then replay `<start-commit>..end`.
  - `--only-new`: Automatically exclude files that existed before `<start-commit>` (extract only newly added files).
  - `-x, --exclude <path>`: Exclude specific paths (repeatable).
  - `--base none` *(alias: `--force`)*: Bypass the default `--base start` behavior and run `git am --3way` directly.
  - **Auto-skip failed files** *(default)*: If a commit patch fails, skips only the individual failed file(s) and commits the remaining clean files in that commit (skipping the commit only if zero files can apply); pass `--stop-on-fail` to halt on the first conflict for manual resolution.
- **Merge commit & path filtering**: Supports `--first-parent` (linearizing merge commits along the first-parent chain) and repeatable `-p`/`--path <path>` + `-x`/`--exclude <path>` filters.
- **Empty commit & date handling**: Cleanly drops empty commits by default (`--empty=drop`) or preserves them with `--allow-empty`, and preserves committer dates with `--preserve-dates`.
- **Optional & fallback target identity**: Prompts interactively for optional `user.name` and `user.email` (press Enter to skip), never prompts during `--dry-run`, and prompts via `mbf::exec::prompt` if committer identity is missing (no local, global, or env identity).
- **MBF native**: Compatible with `mbf plugin add`, `mbf doctor`, `mbf export`, `mbf::strict`, `--dry-run`, `preview`, and live tab completion.

---

## Installation

```bash
# From GitHub (HTTPS shorthand)
mbf plugin add github.com/ndthanhcom/git-flows

# Or via Git SSH
mbf plugin add git@github.com:ndthanhcom/git-flows.git

# Or from a local clone
mbf plugin add ./git-flows
```

---

## Command Reference

```text
mbf git_extract preview [--first-parent] [-p|--path <path>]... [-x|--exclude <path>]... <source-repo> <start-commit> [end-commit=HEAD]
mbf git_extract run     [options] <source-repo> <target-repo> <start-commit> [end-commit=HEAD]
```

| Option | Description |
| :--- | :--- |
| `-s, --source <dir>` | Source Git repository path (or positional arg 1) |
| `-t, --target <dir>` | Target blank repository path (or positional arg 2; created & initialized on `master` if missing) |
| `-f, --start <rev>` | First commit to extract, inclusive (or positional arg 3) |
| `-e, --end <rev>` | Last commit to extract, inclusive (or positional arg 4; default: `HEAD`) |
| `-p, --path <path>` | Include only matching path(s) (repeatable) |
| `-x, --exclude <path>` | Exclude matching path(s) (repeatable) |
| `--base <start\|all\|touched\|none>` | Seed blank repo with a base snapshot before replaying mid-history commits (auto-defaults to `start` if pre-existing files are touched; `none` disables it) |
| `--only-new` | Auto-exclude files that existed before `<start-commit>` |
| `--force` | Alias for `--base none` |
| `--stop-on-fail` | Stop on the first failed patch for manual resolution (default: skip only failed files and continue) |
| `--first-parent` | Follow only first-parent commits and linearize merge commits |
| `--preserve-dates` | Set committer date to author date (`--committer-date-is-author-date`) |
| `--allow-empty` | Preserve empty commits instead of dropping them (`--empty=keep`) |
| `--name <name>` | Optional local `git config user.name` for target repo (or `MBF_GIT_EXTRACT_USER_NAME`) |
| `--email <email>` | Optional local `git config user.email` for target repo (or `MBF_GIT_EXTRACT_USER_EMAIL`) |
| `--no-prompt` | Skip optional interactive prompts for `user.name` / `user.email` |
| `-n, --dry-run` | Preview actions without prompting or modifying the target directory |

---

## Examples

### 1. Preview & Dry-Run Before Extracting

Inspect exactly which commits will be extracted from the current branch before touching disk:

```bash
# List commits from abc1234 to current branch HEAD
mbf git_extract preview ./old-repo abc1234

# Preview a specific commit range with path & exclude filters
mbf git_extract preview --first-parent --path src/auth --exclude src/auth/legacy ./old-repo abc1234 def5678

# Dry-run the full extraction (no prompts, no target directory created)
mbf git_extract run --dry-run ./old-repo ./new-repo abc1234
```

### 2. Extract Full History from `master` into a Clean Repo

Extract from the root commit (or an early commit) to `HEAD` on `master`:

```bash
# Interactive: prompts for optional user.name and user.email (press Enter to skip)
mbf git_extract run ./old-repo ./new-repo $(git -C ./old-repo rev-list --max-parents=0 HEAD)

# Explicit range with custom target repo identity and preserved commit dates
mbf git_extract run ./old-repo ./new-repo abc1234 def5678 \
  --preserve-dates \
  --name "Jane Doe" \
  --email "jane@example.com" \
  --no-prompt
```

### 3. Spin Out a Feature Branch into a New Standalone Repo

Checkout your feature branch in `./monorepo`, then extract its sequential commits into a new blank repo (automatically initialized on `master`):

```bash
git -C ./monorepo checkout feature/auth-module

# Extracts feature commits from f1a2b3c..HEAD into ./auth-service (branch: master)
mbf git_extract run ./monorepo ./auth-service f1a2b3c
```

### 4. Mid-History Extraction onto a Blank Repo

When `<start-commit>` is mid-history and subsequent commits modify files that already existed before `<start-commit>`, `git_extract` handles it cleanly:

```bash
# Default behavior (auto-selects --base start):
# Snapshots the full codebase at d992385 as commit #1 (preserving its message & author),
# then replays d992385..HEAD cleanly on top.
mbf git_extract run ./old-repo ./new-repo d992385

# --base all:
# Snapshots the full codebase at d992385^ (parent) as commit #1,
# then replays d992385 (as commit #2) through HEAD.
mbf git_extract run --base all ./old-repo ./new-repo d992385

# --base touched:
# Snapshots ONLY the pre-existing files modified in your range (from d992385^) as commit #1,
# skipping untouched legacy files, then replays d992385..HEAD.
mbf git_extract run --base touched ./old-repo ./new-repo d992385

# --only-new:
# Ignores all pre-existing files from before d992385 and extracts only brand-new files added in d992385..HEAD.
mbf git_extract run --only-new ./old-repo ./new-repo d992385

# --exclude:
# Explicitly exclude noisy shared files (e.g. lockfiles or root configs).
mbf git_extract run --exclude package-lock.json --exclude README.md ./old-repo ./new-repo d992385

# --force:
# Skip automatic --base start and run `git am --3way` directly (auto-skipping only failed files in each commit).
mbf git_extract run --force ./old-repo ./new-repo d992385

# --force --stop-on-fail:
# Stop on the first patch conflict so you can resolve it manually with `git am --continue`.
mbf git_extract run --force --stop-on-fail ./old-repo ./new-repo d992385
```

### 5. Monorepo Module Extraction with Merge Linearization & Filters

Extract a single module from a monorepo that contains merge commits, excluding tests/fixtures, preserving original commit dates and empty marker commits:

```bash
mbf git_extract run ./monorepo ./billing-service d992385 HEAD \
  --base start \
  --path packages/billing \
  --path docs/billing.md \
  --exclude packages/billing/fixtures \
  --first-parent \
  --preserve-dates \
  --allow-empty \
  --no-prompt
```

### 6. Non-Interactive / Automation & MBF Script Usage

Use environment variables or named flags in automated scripts:

```bash
# Via environment variables
MBF_GIT_EXTRACT_USER_NAME="Release Bot" \
MBF_GIT_EXTRACT_USER_EMAIL="bot@example.com" \
  mbf git_extract run --no-prompt ./old-repo ./new-repo abc1234
```

Or import directly into your own MBF script (compatible with `mbf export`):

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
  --base start \
  --path modules/auth \
  --exclude modules/auth/legacy \
  --preserve-dates \
  --no-prompt
```

### 7. Resolving Patch Conflicts (When Using `--stop-on-fail`)

By default, only the individual files that fail to apply within a commit are skipped while the rest of that commit's clean files are still committed. If you pass `--stop-on-fail` and `git am --3way` stops on a conflict, `git_extract` leaves the target repo in an active `am` session and prints the exact recovery commands:

```bash
# After fixing conflicts in ./new-repo:
git -C ./new-repo add <resolved-files>
git -C ./new-repo am --continue

# Or abort and restore the target repo:
git -C ./new-repo am --abort
```

---

## Verifying Extracted Changes

After extraction completes, compare the old and new repositories (excluding `.git`) to confirm all expected files and changes were extracted properly:

```bash
diff -wrql -x .git ./old-repo ./new-repo
```

> **Note:** Because failed files within a patch are skipped by default so extraction can finish without interruption, some files or changes may be missing or out of sync in the new repository if warnings were logged during `git am`. Always review any `skipping failed file` warnings and double-check the `diff -wrql -x .git` output (and run `--stop-on-fail` if you prefer to resolve conflicts manually).

---

## Validation & Testing

```bash
mbf doctor plugins/git_extract.sh
bash test/test_git_extract.sh
```
