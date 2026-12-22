#!/usr/bin/env bash
# @mbf-module: git_extract
# @mbf-api: 1
# mbf:requires log exec
# ==============================================================================
# mbf plugin: git_extract
# Extract sequential commits from the current branch of a source Git repository
# into a blank Git repository (initialized on `master`) using `git format-patch`
# (or `git log --first-parent -m`) and `git am --3way`.
# ==============================================================================

# mbf:state_start
MBF_REQUIREMENTS="${MBF_REQUIREMENTS:+${MBF_REQUIREMENTS} }git"
MBF_GIT_EXTRACT_USER_NAME="${MBF_GIT_EXTRACT_USER_NAME:-}"
MBF_GIT_EXTRACT_USER_EMAIL="${MBF_GIT_EXTRACT_USER_EMAIL:-}"
# mbf:state_end

# ------------------------------------------------------------------------------
# Internal Helpers
# ------------------------------------------------------------------------------

# Resolve a path to an absolute path (works even if the leaf does not exist yet).
function _mbf_git_extract_abspath() {
    local target="${1:-}"
    [ -n "$target" ] || return 1

    if [ -d "$target" ]; then
        (cd "$target" && pwd -P)
        return $?
    fi

    local parent base abs_parent
    parent="$(dirname "$target")"
    base="$(basename "$target")"
    if [ -d "$parent" ]; then
        abs_parent="$(cd "$parent" && pwd -P)" || return 1
        [ "$abs_parent" == "/" ] && printf '/%s\n' "$base" || printf '%s/%s\n' "$abs_parent" "$base"
        return 0
    fi

    if command -v realpath >/dev/null 2>&1; then
        realpath -m "$target" 2>/dev/null && return 0
    fi

    abs_parent="$(_mbf_git_extract_abspath "$parent")" || return 1
    [ "$abs_parent" == "/" ] && printf '/%s\n' "$base" || printf '%s/%s\n' "$abs_parent" "$base"
}

# Verify `<repo_dir>` is an existing Git repository.
function _mbf_git_extract_require_repo() {
    local repo_dir="${1:-}" label="${2:-Repository}"
    if [ -z "$repo_dir" ] || [ ! -d "$repo_dir" ]; then
        mbf::log::error "${label} directory not found: '${repo_dir}'"
        return 1
    fi
    if ! git -C "$repo_dir" rev-parse --git-dir >/dev/null 2>&1; then
        mbf::log::error "${label} is not a Git repository: '${repo_dir}'"
        return 1
    fi
}

# Print the current branch name of `<repo_dir>` (or `HEAD` if detached).
function _mbf_git_extract_current_branch() {
    local branch=""
    branch="$(git -C "$1" symbolic-ref --short HEAD 2>/dev/null || true)"
    printf '%s\n' "${branch:-HEAD}"
}

# Combine include paths and exclude patterns into Git pathspecs (one per line).
# Usage: _mbf_git_extract_build_pathspecs <num_paths> [paths...] [excludes...]
function _mbf_git_extract_build_pathspecs() {
    local num_paths="${1:-0}"
    shift 1 2>/dev/null || true

    local i=0
    local -a inc=() exc=()
    while [ $# -gt 0 ]; do
        if [ "$i" -lt "$num_paths" ]; then
            inc+=("$1")
        else
            exc+=(":(exclude)${1}")
        fi
        i=$((i + 1))
        shift
    done

    # If only exclusions are given, anchor with `.` so Git matches all other files.
    if [ "${#inc[@]}" -eq 0 ] && [ "${#exc[@]}" -gt 0 ]; then
        inc+=(".")
    fi

    local item
    for item in ${inc[@]+"${inc[@]}"} ${exc[@]+"${exc[@]}"}; do
        printf '%s\n' "$item"
    done
}

# Resolve and validate `<start_ref>`..`<end_ref>` in `<source_repo>`.
# Outputs: `<start_sha>|<end_sha>|<range_mode>|<range_expr>|<commit_count>|<merge_count>`
function _mbf_git_extract_resolve_range() {
    local source_repo="$1" start_ref="$2" end_ref="$3" first_parent="${4:-0}"
    shift 4 2>/dev/null || true
    local -a pathspecs=("$@")

    local start_sha="" end_sha="" head_sha=""
    if ! start_sha="$(git -C "$source_repo" rev-parse --verify "${start_ref}^{commit}" 2>/dev/null)"; then
        mbf::log::error "Start commit '${start_ref}' not found in ${source_repo}"
        return 1
    fi
    if ! end_sha="$(git -C "$source_repo" rev-parse --verify "${end_ref}^{commit}" 2>/dev/null)"; then
        mbf::log::error "End commit '${end_ref}' not found in ${source_repo}"
        return 1
    fi
    if ! git -C "$source_repo" merge-base --is-ancestor "$start_sha" "$end_sha" 2>/dev/null; then
        mbf::log::error "Start commit (${start_ref} -> ${start_sha:0:7}) is not an ancestor of end commit (${end_ref} -> ${end_sha:0:7})"
        return 1
    fi

    head_sha="$(git -C "$source_repo" rev-parse --verify "HEAD^{commit}" 2>/dev/null || true)"
    if [ -n "$head_sha" ] && ! git -C "$source_repo" merge-base --is-ancestor "$end_sha" "$head_sha" 2>/dev/null; then
        mbf::log::warn "End commit (${end_ref} -> ${end_sha:0:7}) is not on the current branch HEAD (${head_sha:0:7})"
    fi

    local range_mode="root" range_expr="root..${end_sha}" rev_target="$end_sha"
    if git -C "$source_repo" rev-parse --verify "${start_sha}^" >/dev/null 2>&1; then
        range_mode="range"
        range_expr="${start_sha}^..${end_sha}"
        rev_target="$range_expr"
    fi

    local -a rev_args=()
    [ "$first_parent" -eq 1 ] && rev_args+=(--first-parent)
    rev_args+=("$rev_target")
    [ "${#pathspecs[@]}" -gt 0 ] && rev_args+=(-- "${pathspecs[@]}")

    local commit_count=0 merge_count=0
    commit_count="$(git -C "$source_repo" rev-list --count "${rev_args[@]}" 2>/dev/null || echo 0)"
    merge_count="$(git -C "$source_repo" rev-list --merges --count "${rev_args[@]}" 2>/dev/null || echo 0)"

    printf '%s|%s|%s|%s|%s|%s\n' "$start_sha" "$end_sha" "$range_mode" "$range_expr" "$commit_count" "$merge_count"
}

# List unique files touched in `<range_expr>` that already existed at `<start_sha>^`.
function _mbf_git_extract_preexisting_files() {
    local source_repo="$1" start_sha="$2" range_expr="$3" first_parent="${4:-0}"
    shift 4 2>/dev/null || true
    local -a pathspecs=("$@")

    local -a log_args=(--name-only --format=)
    [ "$first_parent" -eq 1 ] && log_args+=(-m --first-parent)
    log_args+=("$range_expr")
    [ "${#pathspecs[@]}" -gt 0 ] && log_args+=(-- "${pathspecs[@]}")

    local -A seen=()
    local file=""
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        [ -n "${seen[$file]:-}" ] && continue
        seen["$file"]=1
        if git -C "$source_repo" cat-file -e "${start_sha}^:${file}" 2>/dev/null; then
            printf '%s\n' "$file"
        fi
    done < <(git -C "$source_repo" log "${log_args[@]}" 2>/dev/null)
}

# Initialize (if needed) and validate a target Git repository on `master`.
function _mbf_git_extract_init_target() {
    local target_repo="${1:-}" user_name="${2:-}" user_email="${3:-}"
    [ -n "$target_repo" ] || { mbf::log::error "Target repository path is required"; return 1; }

    local is_existing_git=0
    if [ -d "$target_repo" ]; then
        if git -C "$target_repo" rev-parse --git-dir >/dev/null 2>&1; then
            is_existing_git=1
            if [ -n "$(git -C "$target_repo" status --porcelain 2>/dev/null)" ]; then
                mbf::log::error "Target repo (${target_repo}) has uncommitted changes. Commit or stash them first."
                return 1
            fi
        elif [ -n "$(ls -A "$target_repo" 2>/dev/null || true)" ]; then
            mbf::log::error "Target directory (${target_repo}) exists, is not a Git repo, and is not empty."
            return 1
        fi
    fi

    if [ "$is_existing_git" -eq 0 ]; then
        mbf::log::info "Initializing blank Git repository (master) at ${target_repo}..."
        mbf::exec::run mkdir -p "$target_repo" || return 1
        if ! MBF_EXEC_QUIET=1 mbf::exec::run git -C "$target_repo" init -b master; then
            mbf::exec::run git -C "$target_repo" init || return 1
            mbf::exec::run git -C "$target_repo" symbolic-ref HEAD refs/heads/master || return 1
        fi
    fi

    [ -n "$user_name" ]  && { mbf::exec::run git -C "$target_repo" config user.name "$user_name" || return 1; }
    [ -n "$user_email" ] && { mbf::exec::run git -C "$target_repo" config user.email "$user_email" || return 1; }
    return 0
}

# Ensure a valid Git committer identity exists before creating commits or running `git am`.
function _mbf_git_extract_ensure_committer() {
    local target_repo="$1"
    local eff_name="${GIT_COMMITTER_NAME:-$(git -C "$target_repo" config user.name 2>/dev/null || true)}"
    local eff_email="${GIT_COMMITTER_EMAIL:-$(git -C "$target_repo" config user.email 2>/dev/null || true)}"

    if [ -z "$eff_name" ]; then
        mbf::log::warn "Git committer user.name is not configured (required by Git)."
        if ! mbf::exec::prompt eff_name "Enter Git user.name for target repo" || [ -z "$eff_name" ]; then
            mbf::log::error "Missing Git user.name. Pass --name <name> or configure git user.name."
            return 1
        fi
        mbf::exec::run git -C "$target_repo" config user.name "$eff_name" || return 1
    fi

    if [ -z "$eff_email" ]; then
        mbf::log::warn "Git committer user.email is not configured (required by Git)."
        if ! mbf::exec::prompt eff_email "Enter Git user.email for target repo" || [ -z "$eff_email" ]; then
            mbf::log::error "Missing Git user.email. Pass --email <email> or configure git user.email."
            return 1
        fi
        mbf::exec::run git -C "$target_repo" config user.email "$eff_email" || return 1
    fi
}

# Seed an initial base commit in `<target_repo>` from `<snap_rev>` in `<source_repo>`.
# Usage: _mbf_git_extract_seed_base <source_repo> <target_repo> <snap_rev> <commit_msg> <preserve_dates> [pathspecs...]
function _mbf_git_extract_seed_base() {
    local source_repo="$1" target_repo="$2" snap_rev="$3" commit_msg="$4" preserve_dates="${5:-0}"
    shift 5 2>/dev/null || true
    local -a snap_specs=("$@")

    local -a archive_args=(archive --format=tar "$snap_rev")
    [ "${#snap_specs[@]}" -gt 0 ] && archive_args+=(-- "${snap_specs[@]}")

    mbf::log::info "Seeding base snapshot from ${snap_rev:0:7} into ${target_repo}..."
    if ! git -C "$source_repo" "${archive_args[@]}" | tar -x -C "$target_repo"; then
        mbf::log::error "Failed to extract base snapshot from ${snap_rev:0:7}"
        return 1
    fi

    git -C "$target_repo" add -A || return 1
    if [ -z "$(git -C "$target_repo" status --porcelain 2>/dev/null)" ]; then
        mbf::log::warn "Base snapshot from ${snap_rev:0:7} matched no files; skipping base commit."
        return 0
    fi

    local author_name author_email author_date
    author_name="$(git -C "$source_repo" show -s --format='%an' "$snap_rev")"
    author_email="$(git -C "$source_repo" show -s --format='%ae' "$snap_rev")"
    author_date="$(git -C "$source_repo" show -s --format='%aI' "$snap_rev")"

    if [ "$preserve_dates" -eq 1 ]; then
        GIT_AUTHOR_NAME="$author_name" GIT_AUTHOR_EMAIL="$author_email" \
        GIT_AUTHOR_DATE="$author_date" GIT_COMMITTER_DATE="$author_date" \
            git -C "$target_repo" commit -q -m "$commit_msg"
    else
        GIT_AUTHOR_NAME="$author_name" GIT_AUTHOR_EMAIL="$author_email" \
        GIT_AUTHOR_DATE="$author_date" \
            git -C "$target_repo" commit -q -m "$commit_msg"
    fi
}

# Apply only the clean files from the current failed `git am` patch, skipping
# individual files that fail to apply. Prints `<applied_count>|<skipped_count>`.
# Usage: _mbf_git_extract_apply_clean_files <target_repo> <patch_file> <patch_num> <subject>
function _mbf_git_extract_apply_clean_files() {
    local target_repo="$1" cur_patch="$2" patch_num="$3" subject="$4"

    # Reset working tree & index to clean state (without aborting the `git am` session)
    if git -C "$target_repo" rev-parse --verify HEAD >/dev/null 2>&1; then
        git -C "$target_repo" reset --hard -q HEAD 2>/dev/null || true
    else
        git -C "$target_repo" read-tree --empty 2>/dev/null || true
    fi
    git -C "$target_repo" clean -fdq 2>/dev/null || true

    # Extract exact file paths from patch (handles spaces, binary files, and renames)
    local -a patch_files=()
    local entry="" old_path="" new_path="" rest=""
    while IFS= read -r -d '' entry; do
        rest="${entry#*$'\t'}"
        rest="${rest#*$'\t'}"
        if [ -z "$rest" ]; then
            IFS= read -r -d '' old_path || true
            IFS= read -r -d '' new_path || true
            [ -n "$new_path" ] && patch_files+=("$new_path")
        else
            patch_files+=("$rest")
        fi
    done < <(git apply --numstat -z "$cur_patch" 2>/dev/null)

    local applied=0 skipped=0 pfile=""
    for pfile in ${patch_files[@]+"${patch_files[@]}"}; do
        if git -C "$target_repo" apply --check --index --include="$pfile" "$cur_patch" 2>/dev/null; then
            if git -C "$target_repo" apply --index --include="$pfile" "$cur_patch" 2>/dev/null; then
                applied=$((applied + 1))
                continue
            fi
        fi
        MBF_LOG_STDERR=1 mbf::log::warn "Patch #${patch_num} (${subject}): skipping failed file '${pfile}'"
        skipped=$((skipped + 1))
    done

    printf '%d|%d\n' "$applied" "$skipped"
}

# Apply a patch mailbox to `<target_repo>` via `git am --3way`.
# When `<skip_failed>` is 1 (default), skips only individual files that fail to
# apply within each patch (committing the remaining clean files via `git am --continue`,
# or skipping the commit via `git am --skip` if no files in that patch could apply).
# Usage: _mbf_git_extract_apply_patches <target_repo> <patch_file> <preserve_dates> <allow_empty> <skip_failed>
function _mbf_git_extract_apply_patches() {
    local target_repo="$1" patch_file="$2" preserve_dates="$3" allow_empty="$4" skip_failed="$5"

    local -a am_args=(am --3way)
    [ "$preserve_dates" -eq 1 ] && am_args+=(--committer-date-is-author-date)
    if git am -h 2>&1 | grep -q -- '--empty'; then
        [ "$allow_empty" -eq 1 ] && am_args+=(--empty=keep) || am_args+=(--empty=drop)
    fi

    mbf::log::info "Applying patches to ${target_repo}..."
    if git -C "$target_repo" "${am_args[@]}" < "$patch_file"; then
        mbf::log::ok "Extracted commits cleanly into ${target_repo}."
        return 0
    fi

    if [ "$skip_failed" -eq 0 ]; then
        mbf::log::error "Patch conflict encountered in ${target_repo}."
        mbf::log::info "Resolve the conflicts, then run:"
        mbf::log::info "  git -C \"${target_repo}\" add <resolved-files>"
        mbf::log::info "  git -C \"${target_repo}\" am --continue"
        mbf::log::info "Or abort with:"
        mbf::log::info "  git -C \"${target_repo}\" am --abort"
        return 1
    fi

    local rebase_dir=""
    rebase_dir="$(git -C "$target_repo" rev-parse --git-path rebase-apply 2>/dev/null || true)"
    [ -n "$rebase_dir" ] && [ ! -d "$rebase_dir" ] && rebase_dir="${target_repo}/${rebase_dir}"
    if [ -z "$rebase_dir" ] || [ ! -d "$rebase_dir" ]; then
        mbf::log::error "git am failed without an active rebase-apply session in ${target_repo}."
        return 1
    fi

    local total_skipped_files=0 total_skipped_commits=0
    local cur_next="" prev_next="" subject="" cur_patch="" counts="" applied_cnt=0 skipped_cnt=0
    while [ -d "$rebase_dir" ]; do
        cur_next="$(cat "${rebase_dir}/next" 2>/dev/null || true)"
        if [ -n "$prev_next" ] && [ "$cur_next" == "$prev_next" ]; then
            mbf::log::error "git am recovery did not advance past patch #${cur_next}; aborting."
            git -C "$target_repo" am --abort 2>/dev/null || true
            return 1
        fi
        prev_next="$cur_next"

        subject="$(head -n 1 "${rebase_dir}/msg-clean" 2>/dev/null || true)"
        subject="${subject:-<unknown>}"
        cur_patch="${rebase_dir}/patch"

        applied_cnt=0
        skipped_cnt=0
        if [ -s "$cur_patch" ]; then
            counts="$(_mbf_git_extract_apply_clean_files "$target_repo" "$cur_patch" "${cur_next:-?}" "$subject")"
            IFS='|' read -r applied_cnt skipped_cnt <<< "$counts"
            total_skipped_files=$((total_skipped_files + skipped_cnt))
        fi

        if [ "$applied_cnt" -gt 0 ]; then
            if GIT_EDITOR=true git -C "$target_repo" am --continue; then
                break
            fi
        else
            mbf::log::warn "Skipping patch #${cur_next:-?} (${subject}): no files could be applied cleanly"
            total_skipped_commits=$((total_skipped_commits + 1))
            if git -C "$target_repo" am --skip; then
                break
            fi
        fi
    done

    mbf::log::ok "Extracted commits into ${target_repo} (skipped ${total_skipped_files} failed file(s), ${total_skipped_commits} empty/unapplicable commit(s))."
    return 0
}

# Print usage instructions for `mbf::git_extract::run`.
function _mbf_git_extract_usage() {
    cat <<'EOF'
Usage: mbf git_extract run [options] <source-repo> <target-repo> <start-commit> [end-commit]

Extract sequential commits from the current branch of <source-repo> into a
blank (or clean) <target-repo> (initialized on `master`).

Arguments:
  <source-repo>            Path to the source Git repository
  <target-repo>            Path to the target blank repository (created & initialized if missing)
  <start-commit>           First commit to extract (inclusive)
  [end-commit]             Last commit to extract (inclusive, default: current branch HEAD)

Options:
  -s, --source <dir>       Source Git repository path
  -t, --target <dir>       Target Git repository path
  -f, --start <rev>        Start commit (inclusive)
  -e, --end <rev>          End commit (inclusive, default: HEAD)
  -p, --path <path>        Include only matching path(s) (repeatable)
  -x, --exclude <path>     Exclude matching path(s) (repeatable)
      --base <mode>        Seed blank repo before replaying mid-history commits:
                             start   = (default if pre-existing files touched) snapshot tree at <start>, replay <start>..end
                             all     = snapshot full tree at <start>^, replay <start>..end
                             touched = snapshot only pre-existing touched files at <start>^
      --only-new           Exclude files that existed before <start-commit>
      --force              Bypass default --base start and run `git am` directly
      --stop-on-fail       Stop on the first failed patch instead of skipping failed files (default: skip failed files)
      --first-parent       Follow only first-parent commits (linearize merge commits)
      --preserve-dates     Set committer date to author date
      --allow-empty        Preserve empty commits instead of dropping them
      --name <name>        Optional git user.name for the target repo
      --email <mail>       Optional git user.email for the target repo
      --no-prompt          Skip optional interactive prompts for user.name / user.email
  -n, --dry-run            Preview extraction without modifying the target repository
  -h, --help               Show this help message
EOF
}

# ------------------------------------------------------------------------------
# Public Plugin Functions
# ------------------------------------------------------------------------------

# Preview sequential commits that would be extracted from `<source_repo>`.
# Usage: mbf::git_extract::preview [options] <source_repo> <start_commit> [end_commit=HEAD]
function mbf::git_extract::preview() {
    local first_parent=0
    local -a paths=() excludes=() positional=()

    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help)
                printf 'Usage: mbf git_extract preview [--first-parent] [-p|--path <path>]... [-x|--exclude <path>]... <source-repo> <start-commit> [end-commit=HEAD]\n'
                return 0
                ;;
            -p|--path)    [ $# -ge 2 ] || { mbf::log::error "Option '$1' requires a path"; return 1; }; paths+=("$2"); shift 2 ;;
            --path=*)     paths+=("${1#*=}"); shift 1 ;;
            -x|--exclude) [ $# -ge 2 ] || { mbf::log::error "Option '$1' requires a path"; return 1; }; excludes+=("$2"); shift 2 ;;
            --exclude=*)  excludes+=("${1#*=}"); shift 1 ;;
            --first-parent) first_parent=1; shift 1 ;;
            --)           shift; positional+=("$@"); break ;;
            -*)           mbf::log::error "Unknown option for preview: $1"; return 1 ;;
            *)            positional+=("$1"); shift 1 ;;
        esac
    done

    local source_repo="${positional[0]:-.}"
    local start_commit="${positional[1]:-}"
    local end_commit="${positional[2]:-HEAD}"

    if [ -z "$start_commit" ]; then
        mbf::log::error "Usage: mbf git_extract preview [--first-parent] [-p|--path <path>]... [-x|--exclude <path>]... <source-repo> <start-commit> [end-commit=HEAD]"
        return 1
    fi

    _mbf_git_extract_require_repo "$source_repo" "Source repository" || return 1
    source_repo="$(_mbf_git_extract_abspath "$source_repo")" || return 1

    local -a pathspecs=()
    local spec=""
    while IFS= read -r spec; do
        [ -n "$spec" ] && pathspecs+=("$spec")
    done < <(_mbf_git_extract_build_pathspecs "${#paths[@]}" ${paths[@]+"${paths[@]}"} ${excludes[@]+"${excludes[@]}"})

    local branch range_info start_sha end_sha range_mode range_expr commit_count merge_count
    branch="$(_mbf_git_extract_current_branch "$source_repo")"
    range_info="$(_mbf_git_extract_resolve_range "$source_repo" "$start_commit" "$end_commit" "$first_parent" ${pathspecs[@]+"${pathspecs[@]}"})" || return 1
    IFS='|' read -r start_sha end_sha range_mode range_expr commit_count merge_count <<< "$range_info"

    mbf::log::info "Source: ${source_repo} (branch: ${branch})"
    mbf::log::info "Range : ${range_expr} (${commit_count} commit(s))"
    [ "${#pathspecs[@]}" -gt 0 ] && mbf::log::info "Filter: ${pathspecs[*]}"
    if [ "$first_parent" -eq 0 ] && [ "$merge_count" -gt 0 ]; then
        mbf::log::warn "Range contains ${merge_count} merge commit(s). Use --first-parent to preserve merge diffs linearly."
    fi
    [ "$commit_count" -gt 0 ] || { mbf::log::warn "No commits found in the specified range."; return 0; }

    local -a log_args=(--reverse --oneline)
    [ "$first_parent" -eq 1 ] && log_args+=(--first-parent)
    [ "$range_mode" == "range" ] && log_args+=("$range_expr") || log_args+=("$end_sha")
    [ "${#pathspecs[@]}" -gt 0 ] && log_args+=(-- "${pathspecs[@]}")

    git -C "$source_repo" log "${log_args[@]}"
}

# Extract sequential commits from `<source_repo>` into a blank/clean `<target_repo>`.
# Usage: mbf::git_extract::run [options] <source_repo> <target_repo> <start_commit> [end_commit]
function mbf::git_extract::run() {
    local source_repo="" target_repo="" start_commit="" end_commit=""
    local user_name="${MBF_GIT_EXTRACT_USER_NAME:-}"
    local user_email="${MBF_GIT_EXTRACT_USER_EMAIL:-}"
    local base_mode="" only_new=0 force=0 skip_failed=1
    local first_parent=0 preserve_dates=0 allow_empty=0 no_prompt=0
    local local_dryrun="${MBF_DRYRUN:-0}"
    local -a paths=() excludes=() positional=()

    # 1. Parse flags & positional arguments
    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help)        _mbf_git_extract_usage; return 0 ;;
            -s|--source)      [ $# -ge 2 ] || { mbf::log::error "Option '$1' requires a value"; return 1; }; source_repo="$2"; shift 2 ;;
            --source=*)       source_repo="${1#*=}"; shift 1 ;;
            -t|--target)      [ $# -ge 2 ] || { mbf::log::error "Option '$1' requires a value"; return 1; }; target_repo="$2"; shift 2 ;;
            --target=*)       target_repo="${1#*=}"; shift 1 ;;
            -f|--start)       [ $# -ge 2 ] || { mbf::log::error "Option '$1' requires a value"; return 1; }; start_commit="$2"; shift 2 ;;
            --start=*)        start_commit="${1#*=}"; shift 1 ;;
            -e|--end)         [ $# -ge 2 ] || { mbf::log::error "Option '$1' requires a value"; return 1; }; end_commit="$2"; shift 2 ;;
            --end=*)          end_commit="${1#*=}"; shift 1 ;;
            -p|--path)        [ $# -ge 2 ] || { mbf::log::error "Option '$1' requires a value"; return 1; }; paths+=("$2"); shift 2 ;;
            --path=*)         paths+=("${1#*=}"); shift 1 ;;
            -x|--exclude)     [ $# -ge 2 ] || { mbf::log::error "Option '$1' requires a value"; return 1; }; excludes+=("$2"); shift 2 ;;
            --exclude=*)      excludes+=("${1#*=}"); shift 1 ;;
            --base)           [ $# -ge 2 ] || { mbf::log::error "Option '--base' requires all|start|touched"; return 1; }; base_mode="$2"; shift 2 ;;
            --base=*)         base_mode="${1#*=}"; shift 1 ;;
            --only-new)       only_new=1; shift 1 ;;
            --force)          force=1; shift 1 ;;
            --stop-on-fail)   skip_failed=0; shift 1 ;;
            --first-parent)   first_parent=1; shift 1 ;;
            --preserve-dates) preserve_dates=1; shift 1 ;;
            --allow-empty)    allow_empty=1; shift 1 ;;
            --name)           [ $# -ge 2 ] || { mbf::log::error "Option '--name' requires a value"; return 1; }; user_name="$2"; shift 2 ;;
            --name=*)         user_name="${1#*=}"; shift 1 ;;
            --email)          [ $# -ge 2 ] || { mbf::log::error "Option '--email' requires a value"; return 1; }; user_email="$2"; shift 2 ;;
            --email=*)        user_email="${1#*=}"; shift 1 ;;
            --no-prompt)      no_prompt=1; shift 1 ;;
            -n|--dry-run)     local_dryrun=1; shift 1 ;;
            --)               shift; positional+=("$@"); break ;;
            -*)               mbf::log::error "Unknown option: $1"; _mbf_git_extract_usage >&2; return 1 ;;
            *)                positional+=("$1"); shift 1 ;;
        esac
    done

    local i=0
    [ -z "$source_repo" ]  && [ "$i" -lt "${#positional[@]}" ] && { source_repo="${positional[$i]}";  i=$((i + 1)); }
    [ -z "$target_repo" ]  && [ "$i" -lt "${#positional[@]}" ] && { target_repo="${positional[$i]}";  i=$((i + 1)); }
    [ -z "$start_commit" ] && [ "$i" -lt "${#positional[@]}" ] && { start_commit="${positional[$i]}"; i=$((i + 1)); }
    [ -z "$end_commit" ]   && [ "$i" -lt "${#positional[@]}" ] && { end_commit="${positional[$i]}";   i=$((i + 1)); }
    [ -n "$end_commit" ] || end_commit="HEAD"

    if [ -n "$base_mode" ] && [[ ! "$base_mode" =~ ^(all|start|touched)$ ]]; then
        mbf::log::error "Invalid --base mode '${base_mode}' (expected: all, start, or touched)"
        return 1
    fi
    if [ -n "$base_mode" ] && [ "$only_new" -eq 1 ]; then
        mbf::log::error "Options --base and --only-new cannot be combined"
        return 1
    fi
    if [ -z "$source_repo" ] || [ -z "$target_repo" ] || [ -z "$start_commit" ]; then
        mbf::log::error "Missing required arguments: <source-repo>, <target-repo>, and <start-commit>"
        _mbf_git_extract_usage >&2
        return 1
    fi

    # 2. Validate repositories & resolve commit range
    _mbf_git_extract_require_repo "$source_repo" "Source repository" || return 1
    source_repo="$(_mbf_git_extract_abspath "$source_repo")" || return 1
    target_repo="$(_mbf_git_extract_abspath "$target_repo")" || return 1
    if [ "$source_repo" == "$target_repo" ]; then
        mbf::log::error "Source and target repositories must be different directories (${source_repo})"
        return 1
    fi

    local -a pathspecs=()
    local spec=""
    while IFS= read -r spec; do
        [ -n "$spec" ] && pathspecs+=("$spec")
    done < <(_mbf_git_extract_build_pathspecs "${#paths[@]}" ${paths[@]+"${paths[@]}"} ${excludes[@]+"${excludes[@]}"})

    local branch range_info start_sha end_sha range_mode range_expr commit_count merge_count
    branch="$(_mbf_git_extract_current_branch "$source_repo")"
    range_info="$(_mbf_git_extract_resolve_range "$source_repo" "$start_commit" "$end_commit" "$first_parent" ${pathspecs[@]+"${pathspecs[@]}"})" || return 1
    IFS='|' read -r start_sha end_sha range_mode range_expr commit_count merge_count <<< "$range_info"

    if [ "$first_parent" -eq 0 ] && [ "$merge_count" -gt 0 ]; then
        mbf::log::warn "Range contains ${merge_count} merge commit(s) which 'git format-patch' skips by default. Pass --first-parent to include merge diffs linearly."
    fi
    if [ "$commit_count" -eq 0 ]; then
        mbf::log::warn "No commits found in the specified range (${range_expr})."
        return 0
    fi

    # 3. Evaluate mid-history policy for blank target repos
    local target_is_blank=1
    if [ -d "$target_repo" ] && git -C "$target_repo" rev-parse --verify HEAD >/dev/null 2>&1; then
        target_is_blank=0
    fi

    local -a pre_existing=()
    if [ "$target_is_blank" -eq 1 ] && [ "$range_mode" == "range" ]; then
        local pre_file=""
        while IFS= read -r pre_file; do
            [ -n "$pre_file" ] && pre_existing+=("$pre_file")
        done < <(_mbf_git_extract_preexisting_files "$source_repo" "$start_sha" "$range_expr" "$first_parent" ${pathspecs[@]+"${pathspecs[@]}"})
    fi

    if [ "$only_new" -eq 1 ] && [ "${#pre_existing[@]}" -gt 0 ]; then
        mbf::log::info "Excluding ${#pre_existing[@]} pre-existing file(s) (--only-new)."
        excludes+=("${pre_existing[@]}")
        pathspecs=()
        while IFS= read -r spec; do
            [ -n "$spec" ] && pathspecs+=("$spec")
        done < <(_mbf_git_extract_build_pathspecs "${#paths[@]}" ${paths[@]+"${paths[@]}"} ${excludes[@]+"${excludes[@]}"})
    elif [ "$target_is_blank" -eq 1 ] && [ "$range_mode" == "range" ] && [ -z "$base_mode" ] && [ "$force" -eq 0 ] && [ "${#pre_existing[@]}" -gt 0 ]; then
        mbf::log::info "Mid-history extraction onto a blank repo touches ${#pre_existing[@]} file(s) from before ${start_sha:0:7}; defaulting to --base start (override with --base all|touched, --only-new, --exclude, or --force)."
        base_mode="start"
    fi

    # 4. Optional identity prompts (skipped during --dry-run or --no-prompt)
    if [ "$local_dryrun" -eq 0 ] && [ "$no_prompt" -eq 0 ]; then
        [ -z "$user_name" ]  && { mbf::exec::prompt user_name  "Git user.name for target repo (optional, press Enter to skip)" "" || true; }
        [ -z "$user_email" ] && { mbf::exec::prompt user_email "Git user.email for target repo (optional, press Enter to skip)" "" || true; }
    fi

    local prev_dryrun="${MBF_DRYRUN:-0}"
    MBF_DRYRUN="$local_dryrun"

    mbf::log::debug_plugin "git_extract: src='${source_repo}' branch='${branch}' dst='${target_repo}' range='${range_expr}' base='${base_mode:-none}' only_new=${only_new} force=${force}"

    if ! _mbf_git_extract_init_target "$target_repo" "$user_name" "$user_email"; then
        MBF_DRYRUN="$prev_dryrun"
        return 1
    fi

    if mbf::is_dryrun "Would extract ${commit_count} commit(s) from ${source_repo} (${branch}: ${range_expr}${base_mode:+, base=${base_mode}}) into ${target_repo} (master)"; then
        MBF_DRYRUN="$prev_dryrun"
        return 0
    fi

    if ! _mbf_git_extract_ensure_committer "$target_repo"; then
        MBF_DRYRUN="$prev_dryrun"
        return 1
    fi

    # 5. Seed base snapshot commit when --base is requested on a blank target repo
    local replay_expr="$range_expr" replay_mode="$range_mode"
    if [ -n "$base_mode" ] && [ "$target_is_blank" -eq 1 ]; then
        local snap_rev="" snap_msg=""
        local -a snap_specs=()
        case "$base_mode" in
            start)
                snap_rev="$start_sha"
                snap_msg="$(git -C "$source_repo" show -s --format='%B' "$start_sha")"
                snap_specs=(${pathspecs[@]+"${pathspecs[@]}"})
                replay_mode="range"
                replay_expr="${start_sha}..${end_sha}"
                ;;
            all)
                if [ "$range_mode" == "range" ]; then
                    snap_rev="$(git -C "$source_repo" rev-parse "${start_sha}^")"
                    snap_msg="Initial base snapshot from ${snap_rev:0:7}"
                    snap_specs=(${pathspecs[@]+"${pathspecs[@]}"})
                else
                    mbf::log::info "Start commit is root; skipping --base all snapshot."
                fi
                ;;
            touched)
                if [ "$range_mode" == "range" ] && [ "${#pre_existing[@]}" -gt 0 ]; then
                    snap_rev="$(git -C "$source_repo" rev-parse "${start_sha}^")"
                    snap_msg="Initial base snapshot (touched files) from ${snap_rev:0:7}"
                    snap_specs=("${pre_existing[@]}")
                fi
                ;;
        esac

        if [ -n "$snap_rev" ]; then
            if ! _mbf_git_extract_seed_base "$source_repo" "$target_repo" "$snap_rev" "$snap_msg" "$preserve_dates" ${snap_specs[@]+"${snap_specs[@]}"}; then
                MBF_DRYRUN="$prev_dryrun"
                return 1
            fi
            if [ "$base_mode" == "start" ] && [ "$start_sha" == "$end_sha" ]; then
                mbf::log::ok "Extracted base snapshot commit ${start_sha:0:7} cleanly into ${target_repo}."
                MBF_DRYRUN="$prev_dryrun"
                return 0
            fi
        fi
    fi

    # 6. Export patches & apply with `git am --3way`
    local patch_file=""
    if ! mbf::exec::tmpfile patch_file; then
        mbf::log::error "Failed to create temporary patch file"
        MBF_DRYRUN="$prev_dryrun"
        return 1
    fi

    local -a fp_args=()
    if [ "$first_parent" -eq 1 ]; then
        fp_args=(log --reverse --first-parent -m --root --pretty=email --patch --binary --full-index --stat)
        [ "$replay_mode" == "range" ] && fp_args+=("$replay_expr") || fp_args+=("$end_sha")
    else
        fp_args=(format-patch --binary --stdout)
        [ "$replay_mode" == "range" ] && fp_args+=("$replay_expr") || fp_args+=(--root "$end_sha")
    fi
    [ "${#pathspecs[@]}" -gt 0 ] && fp_args+=(-- "${pathspecs[@]}")

    mbf::log::info "Exporting patches from ${source_repo} (branch: ${branch}, ${replay_expr})..."
    local export_rc=0
    git -C "$source_repo" "${fp_args[@]}" > "$patch_file" || export_rc=$?
    if [ "$export_rc" -ne 0 ]; then
        mbf::log::error "Failed to generate patches from ${source_repo} (exit ${export_rc})"
        MBF_DRYRUN="$prev_dryrun"
        return 1
    fi

    if [ ! -s "$patch_file" ]; then
        mbf::log::warn "No patchable commits found in range (${replay_expr})."
        MBF_DRYRUN="$prev_dryrun"
        return 0
    fi

    local apply_rc=0
    _mbf_git_extract_apply_patches "$target_repo" "$patch_file" "$preserve_dates" "$allow_empty" "$skip_failed" || apply_rc=$?
    MBF_DRYRUN="$prev_dryrun"
    return "$apply_rc"
}

# CLI entrypoint for `mbf git_extract` (invoked dynamically by `bin/mbf`).
# Usage: mbf::git_extract::cli [--helper | --complete | run | preview] [args...]
function mbf::git_extract::cli() {
    local sub="${1:-}"
    shift 1 2>/dev/null || true

    case "$sub" in
        ""|--helper)
            printf '  %-43s %s\n' \
                "mbf git_extract run <src> <dst> <start> [end]" "Extract sequential commits into a blank repo" \
                "mbf git_extract preview <src> <start> [end]" "Preview commits in range on current branch"
            ;;
        --complete)
            local cword="${1:-2}"
            shift 1 2>/dev/null || true
            local -a words=("$@")
            local cur="${words[$cword]:-}"
            local prev="${words[$((cword - 1))]:-}"
            local subcmd="${words[2]:-}"
            if [ "$cword" -eq 2 ]; then
                compgen -W "run preview" -- "$cur"
            elif [ "$prev" == "--base" ]; then
                compgen -W "all start touched" -- "$cur"
            elif [[ "$cur" == -* ]] && [ "$subcmd" == "run" ]; then
                compgen -W "-s --source -t --target -f --start -e --end -p --path -x --exclude --base --only-new --force --stop-on-fail --first-parent --preserve-dates --allow-empty --name --email --no-prompt -n --dry-run -h --help" -- "$cur"
            elif [[ "$cur" == -* ]] && [ "$subcmd" == "preview" ]; then
                compgen -W "-p --path -x --exclude --first-parent -h --help" -- "$cur"
            elif [ "$cword" -le 4 ] && [[ "$subcmd" =~ ^(run|preview)$ ]]; then
                compgen -d -- "$cur"
            fi
            ;;
        run)       mbf::git_extract::run "$@" ;;
        preview)   mbf::git_extract::preview "$@" ;;
        -h|--help) _mbf_git_extract_usage ;;
        *)
            mbf::log::error "Unknown command: mbf git_extract ${sub}"
            mbf::git_extract::cli --helper >&2
            return 1
            ;;
    esac
}
