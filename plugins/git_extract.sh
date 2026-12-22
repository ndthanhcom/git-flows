#!/usr/bin/env bash
# @mbf-module: git_extract
# @mbf-api: 1
# mbf:requires log exec
# ==============================================================================
# mbf plugin: git_extract
# Extract sequential commits from the current branch of a source Git repository
# into a blank Git repository (initialized on `master`) using `git format-patch`
# and `git am --3way`.
# ==============================================================================

# mbf:state_start
MBF_REQUIREMENTS="${MBF_REQUIREMENTS:+${MBF_REQUIREMENTS} }git"
MBF_GIT_EXTRACT_USER_NAME="${MBF_GIT_EXTRACT_USER_NAME:-}"
MBF_GIT_EXTRACT_USER_EMAIL="${MBF_GIT_EXTRACT_USER_EMAIL:-}"
# mbf:state_end

# Resolve a filesystem path to an absolute path (works even if the target directory
# does not exist yet, as long as an ancestor exists).
function _mbf_git_extract_abspath() {
    local target="${1:-}"
    [ -n "$target" ] || return 1

    if [ -d "$target" ]; then
        (cd "$target" && pwd -P)
        return $?
    fi

    local parent base
    parent="$(dirname "$target")"
    base="$(basename "$target")"
    if [ -d "$parent" ]; then
        local abs_parent
        abs_parent="$(cd "$parent" && pwd -P)" || return 1
        if [ "$abs_parent" == "/" ]; then
            printf '/%s\n' "$base"
        else
            printf '%s/%s\n' "$abs_parent" "$base"
        fi
        return 0
    fi

    if command -v realpath >/dev/null 2>&1; then
        realpath -m "$target" 2>/dev/null && return 0
    fi

    local resolved_parent
    resolved_parent="$(_mbf_git_extract_abspath "$parent")" || return 1
    if [ "$resolved_parent" == "/" ]; then
        printf '/%s\n' "$base"
    else
        printf '%s/%s\n' "$resolved_parent" "$base"
    fi
}

# Verify that `<repo_dir>` is a valid Git repository
function _mbf_git_extract_require_repo() {
    local repo_dir="${1:-}"
    local label="${2:-Repository}"
    if [ -z "$repo_dir" ] || [ ! -d "$repo_dir" ]; then
        mbf::log::error "${label} directory not found: '${repo_dir}'"
        return 1
    fi
    if ! git -C "$repo_dir" rev-parse --git-dir >/dev/null 2>&1; then
        mbf::log::error "${label} is not a Git repository: '${repo_dir}'"
        return 1
    fi
    return 0
}

# Return the current branch name of `<repo_dir>` (or `HEAD` when detached)
function _mbf_git_extract_current_branch() {
    local repo_dir="$1"
    local branch=""
    branch="$(git -C "$repo_dir" symbolic-ref --short HEAD 2>/dev/null || true)"
    if [ -z "$branch" ]; then
        branch="HEAD"
    fi
    printf '%s\n' "$branch"
}

# Resolve and validate start/end commits on `<source_repo>`.
# Outputs: `<start_sha>|<end_sha>|<range_mode>|<range_expr>|<commit_count>|<merge_count>`
# Usage: _mbf_git_extract_resolve_range <source_repo> <start_ref> <end_ref> <first_parent> [paths...]
function _mbf_git_extract_resolve_range() {
    local source_repo="$1"
    local start_ref="$2"
    local end_ref="$3"
    local first_parent="${4:-0}"
    shift 4 2>/dev/null || true
    local -a paths=("$@")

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

    local range_mode="" range_expr="" rev_target=""
    if git -C "$source_repo" rev-parse --verify "${start_sha}^" >/dev/null 2>&1; then
        range_mode="range"
        range_expr="${start_sha}^..${end_sha}"
        rev_target="$range_expr"
    else
        range_mode="root"
        range_expr="root..${end_sha}"
        rev_target="$end_sha"
    fi

    local -a rev_args=()
    [ "$first_parent" -eq 1 ] && rev_args+=(--first-parent)
    rev_args+=("$rev_target")
    if [ "${#paths[@]}" -gt 0 ]; then
        rev_args+=(-- "${paths[@]}")
    fi

    local commit_count=0 merge_count=0
    commit_count="$(git -C "$source_repo" rev-list --count "${rev_args[@]}" 2>/dev/null || echo 0)"
    merge_count="$(git -C "$source_repo" rev-list --merges --count "${rev_args[@]}" 2>/dev/null || echo 0)"

    printf '%s|%s|%s|%s|%s|%s\n' "$start_sha" "$end_sha" "$range_mode" "$range_expr" "$commit_count" "$merge_count"
}

# Check whether a mid-history extraction (`range_mode == "range"`) onto a blank
# target repo touches files that already existed in `<start_sha>^`.
# Such patches expect prior file context and will fail to apply onto a blank repo.
# Usage: _mbf_git_extract_check_mid_history <source_repo> <start_sha> <range_expr> <first_parent> [paths...]
function _mbf_git_extract_check_mid_history() {
    local source_repo="$1"
    local start_sha="$2"
    local range_expr="$3"
    local first_parent="${4:-0}"
    shift 4 2>/dev/null || true
    local -a paths=("$@")

    local -a log_args=(--name-only --format=)
    [ "$first_parent" -eq 1 ] && log_args+=(-m --first-parent)
    log_args+=("$range_expr")
    if [ "${#paths[@]}" -gt 0 ]; then
        log_args+=(-- "${paths[@]}")
    fi

    local -a pre_existing=()
    local -A seen_files=()
    local file=""
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        [ -n "${seen_files[$file]:-}" ] && continue
        seen_files["$file"]=1
        if git -C "$source_repo" cat-file -e "${start_sha}^:${file}" 2>/dev/null; then
            pre_existing+=("$file")
        fi
    done < <(git -C "$source_repo" log "${log_args[@]}" 2>/dev/null)

    if [ "${#pre_existing[@]}" -gt 0 ]; then
        mbf::log::error "Mid-history extraction onto a blank repo touches ${#pre_existing[@]} file(s) that existed before ${start_sha:0:7}:"
        local idx limit="${#pre_existing[@]}"
        [ "$limit" -gt 10 ] && limit=10
        for ((idx = 0; idx < limit; idx++)); do
            mbf::log::error "  - ${pre_existing[$idx]}"
        done
        if [ "${#pre_existing[@]}" -gt 10 ]; then
            mbf::log::error "  ... and $((${#pre_existing[@]} - 10)) more"
        fi
        mbf::log::error "Use an earlier <start-commit>, filter with --path, or target a repo that already contains the base history."
        return 1
    fi
    return 0
}

# Initialize (if needed) and validate a target blank Git repository on `master`,
# optionally setting local `user.name` and `user.email`.
# Usage: _mbf_git_extract_init_target <target_repo> [user_name] [user_email]
function _mbf_git_extract_init_target() {
    local target_repo="${1:-}"
    local user_name="${2:-}"
    local user_email="${3:-}"

    if [ -z "$target_repo" ]; then
        mbf::log::error "Target repository path is required"
        return 1
    fi

    local is_existing_git=0
    if [ -d "$target_repo" ]; then
        if git -C "$target_repo" rev-parse --git-dir >/dev/null 2>&1; then
            is_existing_git=1
            if [ -n "$(git -C "$target_repo" status --porcelain 2>/dev/null)" ]; then
                mbf::log::error "Target repo (${target_repo}) has uncommitted changes. Commit or stash them first."
                return 1
            fi
        else
            local entries=""
            entries="$(ls -A "$target_repo" 2>/dev/null || true)"
            if [ -n "$entries" ]; then
                mbf::log::error "Target directory (${target_repo}) exists, is not a Git repo, and is not empty."
                return 1
            fi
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

    if [ -n "$user_name" ]; then
        mbf::exec::run git -C "$target_repo" config user.name "$user_name" || return 1
    fi
    if [ -n "$user_email" ]; then
        mbf::exec::run git -C "$target_repo" config user.email "$user_email" || return 1
    fi

    return 0
}

# Ensure a valid Git committer identity exists before running `git am`.
# If missing (e.g. skipped optional prompt and no global/env identity), prompt
# via `mbf::exec::prompt` for `user.name` and `user.email` and save locally.
# Usage: _mbf_git_extract_ensure_committer <target_repo>
function _mbf_git_extract_ensure_committer() {
    local target_repo="$1"
    local eff_name="" eff_email=""

    eff_name="${GIT_COMMITTER_NAME:-$(git -C "$target_repo" config user.name 2>/dev/null || true)}"
    eff_email="${GIT_COMMITTER_EMAIL:-$(git -C "$target_repo" config user.email 2>/dev/null || true)}"

    if [ -z "$eff_name" ]; then
        mbf::log::warn "Git committer user.name is not configured (required by 'git am')."
        if ! mbf::exec::prompt eff_name "Enter Git user.name for target repo" || [ -z "$eff_name" ]; then
            mbf::log::error "Missing Git user.name. Pass --name <name> or configure git user.name."
            return 1
        fi
        mbf::exec::run git -C "$target_repo" config user.name "$eff_name" || return 1
    fi

    if [ -z "$eff_email" ]; then
        mbf::log::warn "Git committer user.email is not configured (required by 'git am')."
        if ! mbf::exec::prompt eff_email "Enter Git user.email for target repo" || [ -z "$eff_email" ]; then
            mbf::log::error "Missing Git user.email. Pass --email <email> or configure git user.email."
            return 1
        fi
        mbf::exec::run git -C "$target_repo" config user.email "$eff_email" || return 1
    fi

    return 0
}

# Print usage instructions for `mbf::git_extract::run`
function _mbf_git_extract_usage() {
    cat <<'EOF'
Usage: mbf git_extract run [options] <source-repo> <target-repo> <start-commit> [end-commit]

Extract sequential commits from the current branch of <source-repo> into a
blank (or clean) <target-repo> (initialized on `master`).

Arguments:
  <source-repo>         Path to the source Git repository
  <target-repo>         Path to the target blank repository (created & initialized if missing)
  <start-commit>        First commit to extract (inclusive)
  [end-commit]          Last commit to extract (inclusive, default: current branch HEAD)

Options:
  -s, --source <dir>    Source Git repository path
  -t, --target <dir>    Target Git repository path
  -f, --start <rev>     Start commit (inclusive)
  -e, --end <rev>       End commit (inclusive, default: HEAD)
  -p, --path <path>     Filter commits/patches to path (repeatable)
      --first-parent    Follow only first-parent commits (linearize merge commits)
      --preserve-dates  Set committer date to author date (`git am --committer-date-is-author-date`)
      --allow-empty     Preserve empty commits instead of dropping them (`git am --empty=keep`)
      --name <name>     Optional git user.name for the target repo
      --email <mail>    Optional git user.email for the target repo
      --no-prompt       Skip optional interactive prompts for user.name / user.email
  -n, --dry-run         Preview extraction without modifying the target repository
  -h, --help            Show this help message
EOF
}

# Preview the sequential commits that would be extracted from `<source_repo>`.
# Usage: mbf::git_extract::preview [options] <source_repo> <start_commit> [end_commit=HEAD]
function mbf::git_extract::preview() {
    local source_repo="" start_commit="" end_commit=""
    local first_parent=0
    local -a paths=()
    local -a positional=()

    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help)
                printf 'Usage: mbf git_extract preview [--first-parent] [-p|--path <path>]... <source-repo> <start-commit> [end-commit=HEAD]\n'
                return 0
                ;;
            -p|--path)
                [ $# -ge 2 ] || { mbf::log::error "Option '$1' requires a path argument"; return 1; }
                paths+=("$2"); shift 2
                ;;
            --path=*)
                paths+=("${1#*=}"); shift 1
                ;;
            --first-parent)
                first_parent=1; shift 1
                ;;
            --)
                shift
                while [ $# -gt 0 ]; do
                    positional+=("$1"); shift
                done
                ;;
            -*)
                mbf::log::error "Unknown option for preview: $1"
                return 1
                ;;
            *)
                positional+=("$1"); shift 1
                ;;
        esac
    done

    source_repo="${positional[0]:-.}"
    start_commit="${positional[1]:-}"
    end_commit="${positional[2]:-HEAD}"

    if [ -z "$start_commit" ]; then
        mbf::log::error "Usage: mbf git_extract preview [--first-parent] [-p|--path <path>]... <source-repo> <start-commit> [end-commit=HEAD]"
        return 1
    fi

    _mbf_git_extract_require_repo "$source_repo" "Source repository" || return 1
    source_repo="$(_mbf_git_extract_abspath "$source_repo")" || return 1

    local branch range_info start_sha end_sha range_mode range_expr commit_count merge_count
    branch="$(_mbf_git_extract_current_branch "$source_repo")"
    range_info="$(_mbf_git_extract_resolve_range "$source_repo" "$start_commit" "$end_commit" "$first_parent" ${paths[@]+"${paths[@]}"})" || return 1
    IFS='|' read -r start_sha end_sha range_mode range_expr commit_count merge_count <<< "$range_info"

    mbf::log::info "Source: ${source_repo} (branch: ${branch})"
    mbf::log::info "Range : ${range_expr} (${commit_count} commit(s))"
    if [ "${#paths[@]}" -gt 0 ]; then
        mbf::log::info "Paths : ${paths[*]}"
    fi
    if [ "$first_parent" -eq 0 ] && [ "$merge_count" -gt 0 ]; then
        mbf::log::warn "Range contains ${merge_count} merge commit(s). Use --first-parent to preserve merge diffs linearly."
    fi

    if [ "$commit_count" -eq 0 ]; then
        mbf::log::warn "No commits found in the specified range."
        return 0
    fi

    local -a log_args=(--reverse --oneline)
    [ "$first_parent" -eq 1 ] && log_args+=(--first-parent)
    if [ "$range_mode" == "range" ]; then
        log_args+=("$range_expr")
    else
        log_args+=("$end_sha")
    fi
    if [ "${#paths[@]}" -gt 0 ]; then
        log_args+=(-- "${paths[@]}")
    fi

    git -C "$source_repo" log "${log_args[@]}"
}

# Extract sequential commits from `<source_repo>` into a blank/clean `<target_repo>`.
# Usage: mbf::git_extract::run [options] <source_repo> <target_repo> <start_commit> [end_commit]
function mbf::git_extract::run() {
    local source_repo="" target_repo="" start_commit="" end_commit=""
    local user_name="${MBF_GIT_EXTRACT_USER_NAME:-}"
    local user_email="${MBF_GIT_EXTRACT_USER_EMAIL:-}"
    local first_parent=0 preserve_dates=0 allow_empty=0 no_prompt=0
    local local_dryrun="${MBF_DRYRUN:-0}"
    local -a paths=()
    local -a positional=()

    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help)
                _mbf_git_extract_usage
                return 0
                ;;
            -s|--source)
                [ $# -ge 2 ] || { mbf::log::error "Option '$1' requires a directory argument"; return 1; }
                source_repo="$2"; shift 2
                ;;
            --source=*)
                source_repo="${1#*=}"; shift 1
                ;;
            -t|--target)
                [ $# -ge 2 ] || { mbf::log::error "Option '$1' requires a directory argument"; return 1; }
                target_repo="$2"; shift 2
                ;;
            --target=*)
                target_repo="${1#*=}"; shift 1
                ;;
            -f|--start)
                [ $# -ge 2 ] || { mbf::log::error "Option '$1' requires a commit argument"; return 1; }
                start_commit="$2"; shift 2
                ;;
            --start=*)
                start_commit="${1#*=}"; shift 1
                ;;
            -e|--end)
                [ $# -ge 2 ] || { mbf::log::error "Option '$1' requires a commit argument"; return 1; }
                end_commit="$2"; shift 2
                ;;
            --end=*)
                end_commit="${1#*=}"; shift 1
                ;;
            -p|--path)
                [ $# -ge 2 ] || { mbf::log::error "Option '$1' requires a path argument"; return 1; }
                paths+=("$2"); shift 2
                ;;
            --path=*)
                paths+=("${1#*=}"); shift 1
                ;;
            --first-parent)
                first_parent=1; shift 1
                ;;
            --preserve-dates)
                preserve_dates=1; shift 1
                ;;
            --allow-empty)
                allow_empty=1; shift 1
                ;;
            --name)
                [ $# -ge 2 ] || { mbf::log::error "Option '--name' requires a value"; return 1; }
                user_name="$2"; shift 2
                ;;
            --name=*)
                user_name="${1#*=}"; shift 1
                ;;
            --email)
                [ $# -ge 2 ] || { mbf::log::error "Option '--email' requires a value"; return 1; }
                user_email="$2"; shift 2
                ;;
            --email=*)
                user_email="${1#*=}"; shift 1
                ;;
            --no-prompt)
                no_prompt=1; shift 1
                ;;
            -n|--dry-run)
                local_dryrun=1; shift 1
                ;;
            --)
                shift
                while [ $# -gt 0 ]; do
                    positional+=("$1"); shift
                done
                ;;
            -*)
                mbf::log::error "Unknown option: $1"
                _mbf_git_extract_usage >&2
                return 1
                ;;
            *)
                positional+=("$1"); shift 1
                ;;
        esac
    done

    local pos_idx=0
    if [ -z "$source_repo" ] && [ "$pos_idx" -lt "${#positional[@]}" ]; then
        source_repo="${positional[$pos_idx]}"; pos_idx=$((pos_idx + 1))
    fi
    if [ -z "$target_repo" ] && [ "$pos_idx" -lt "${#positional[@]}" ]; then
        target_repo="${positional[$pos_idx]}"; pos_idx=$((pos_idx + 1))
    fi
    if [ -z "$start_commit" ] && [ "$pos_idx" -lt "${#positional[@]}" ]; then
        start_commit="${positional[$pos_idx]}"; pos_idx=$((pos_idx + 1))
    fi
    if [ -z "$end_commit" ] && [ "$pos_idx" -lt "${#positional[@]}" ]; then
        end_commit="${positional[$pos_idx]}"; pos_idx=$((pos_idx + 1))
    fi
    [ -n "$end_commit" ] || end_commit="HEAD"

    if [ -z "$source_repo" ] || [ -z "$target_repo" ] || [ -z "$start_commit" ]; then
        mbf::log::error "Missing required arguments: <source-repo>, <target-repo>, and <start-commit>"
        _mbf_git_extract_usage >&2
        return 1
    fi

    _mbf_git_extract_require_repo "$source_repo" "Source repository" || return 1
    source_repo="$(_mbf_git_extract_abspath "$source_repo")" || return 1
    target_repo="$(_mbf_git_extract_abspath "$target_repo")" || return 1

    if [ "$source_repo" == "$target_repo" ]; then
        mbf::log::error "Source and target repositories must be different directories (${source_repo})"
        return 1
    fi

    local branch range_info start_sha end_sha range_mode range_expr commit_count merge_count
    branch="$(_mbf_git_extract_current_branch "$source_repo")"
    range_info="$(_mbf_git_extract_resolve_range "$source_repo" "$start_commit" "$end_commit" "$first_parent" ${paths[@]+"${paths[@]}"})" || return 1
    IFS='|' read -r start_sha end_sha range_mode range_expr commit_count merge_count <<< "$range_info"

    if [ "$first_parent" -eq 0 ] && [ "$merge_count" -gt 0 ]; then
        mbf::log::warn "Range contains ${merge_count} merge commit(s) which 'git format-patch' skips by default. Pass --first-parent to include merge diffs linearly."
    fi

    if [ "$commit_count" -eq 0 ]; then
        mbf::log::warn "No commits found in the specified range (${range_expr})."
        return 0
    fi

    # Determine whether target is blank (does not exist yet or has no HEAD commit)
    local target_is_blank=1
    if [ -d "$target_repo" ] && git -C "$target_repo" rev-parse --verify HEAD >/dev/null 2>&1; then
        target_is_blank=0
    fi

    # Pre-flight check: mid-history extraction onto a blank repo must not modify pre-existing files
    if [ "$target_is_blank" -eq 1 ] && [ "$range_mode" == "range" ]; then
        _mbf_git_extract_check_mid_history "$source_repo" "$start_sha" "$range_expr" "$first_parent" ${paths[@]+"${paths[@]}"} || return 1
    fi

    # Optional user.name and user.email prompts (skipped during --dry-run or --no-prompt)
    if [ "$local_dryrun" -eq 0 ] && [ "$no_prompt" -eq 0 ]; then
        if [ -z "$user_name" ]; then
            mbf::exec::prompt user_name "Git user.name for target repo (optional, press Enter to skip)" "" || true
        fi
        if [ -z "$user_email" ]; then
            mbf::exec::prompt user_email "Git user.email for target repo (optional, press Enter to skip)" "" || true
        fi
    fi

    local prev_dryrun="${MBF_DRYRUN:-0}"
    MBF_DRYRUN="$local_dryrun"

    mbf::log::debug_plugin "git_extract: source='${source_repo}' branch='${branch}' target='${target_repo}' range='${range_expr}' commits=${commit_count} first_parent=${first_parent} preserve_dates=${preserve_dates}"

    if ! _mbf_git_extract_init_target "$target_repo" "$user_name" "$user_email"; then
        MBF_DRYRUN="$prev_dryrun"
        return 1
    fi

    if mbf::is_dryrun "Would export ${commit_count} commit(s) from ${source_repo} (${branch}: ${range_expr}) and apply to ${target_repo} (master)"; then
        MBF_DRYRUN="$prev_dryrun"
        return 0
    fi

    # If committer identity is still missing (skipped + no global/env config), prompt via mbf::exec::prompt
    if ! _mbf_git_extract_ensure_committer "$target_repo"; then
        MBF_DRYRUN="$prev_dryrun"
        return 1
    fi

    local patch_file=""
    if ! mbf::exec::tmpfile patch_file; then
        mbf::log::error "Failed to create temporary patch file"
        MBF_DRYRUN="$prev_dryrun"
        return 1
    fi

    local -a fp_args=()
    if [ "$first_parent" -eq 1 ]; then
        # `git format-patch` skips merge commits; `git log -m --first-parent --pretty=email`
        # emits linear diffs for both normal and merge commits along the first-parent chain.
        fp_args=(log --reverse --first-parent -m --root --pretty=email --patch --binary --full-index --stat)
        if [ "$range_mode" == "range" ]; then
            fp_args+=("$range_expr")
        else
            fp_args+=("$end_sha")
        fi
    else
        fp_args=(format-patch --binary --stdout)
        if [ "$range_mode" == "range" ]; then
            fp_args+=("$range_expr")
        else
            fp_args+=(--root "$end_sha")
        fi
    fi
    if [ "${#paths[@]}" -gt 0 ]; then
        fp_args+=(-- "${paths[@]}")
    fi

    mbf::log::info "Exporting ${commit_count} commit(s) from ${source_repo} (branch: ${branch}, ${range_expr})..."
    local export_rc=0
    git -C "$source_repo" "${fp_args[@]}" > "$patch_file" || export_rc=$?
    if [ "$export_rc" -ne 0 ]; then
        mbf::log::error "Failed to generate patches from ${source_repo} (exit ${export_rc})"
        MBF_DRYRUN="$prev_dryrun"
        return 1
    fi

    if [ ! -s "$patch_file" ]; then
        mbf::log::warn "No patchable commits found in range (${range_expr})."
        MBF_DRYRUN="$prev_dryrun"
        return 0
    fi

    local -a am_args=(am --3way)
    [ "$preserve_dates" -eq 1 ] && am_args+=(--committer-date-is-author-date)
    if git am -h 2>&1 | grep -q -- '--empty'; then
        if [ "$allow_empty" -eq 1 ]; then
            am_args+=(--empty=keep)
        else
            am_args+=(--empty=drop)
        fi
    fi

    mbf::log::info "Applying patches to ${target_repo}..."
    if git -C "$target_repo" "${am_args[@]}" < "$patch_file"; then
        mbf::log::ok "Extracted ${commit_count} commit(s) cleanly into ${target_repo}."
        MBF_DRYRUN="$prev_dryrun"
        return 0
    else
        mbf::log::error "Patch conflict encountered in ${target_repo}."
        mbf::log::info "Resolve the conflicts, then run:"
        mbf::log::info "  git -C \"${target_repo}\" add <resolved-files>"
        mbf::log::info "  git -C \"${target_repo}\" am --continue"
        mbf::log::info "Or abort with:"
        mbf::log::info "  git -C \"${target_repo}\" am --abort"
        MBF_DRYRUN="$prev_dryrun"
        return 1
    fi
}

# CLI entrypoint for `mbf git_extract` (invoked dynamically by `bin/mbf`)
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
            local subcmd="${words[2]:-}"
            if [ "$cword" -eq 2 ]; then
                compgen -W "run preview" -- "$cur"
            elif [[ "$cur" == -* ]] && [ "$subcmd" == "run" ]; then
                compgen -W "-s --source -t --target -f --start -e --end -p --path --first-parent --preserve-dates --allow-empty --name --email --no-prompt -n --dry-run -h --help" -- "$cur"
            elif [[ "$cur" == -* ]] && [ "$subcmd" == "preview" ]; then
                compgen -W "-p --path --first-parent -h --help" -- "$cur"
            elif [ "$cword" -le 4 ] && [[ "$subcmd" =~ ^(run|preview)$ ]]; then
                compgen -d -- "$cur"
            fi
            ;;
        run)     mbf::git_extract::run "$@" ;;
        preview) mbf::git_extract::preview "$@" ;;
        -h|--help)
            _mbf_git_extract_usage
            ;;
        *)
            mbf::log::error "Unknown command: mbf git_extract ${sub}"
            mbf::git_extract::cli --helper >&2
            return 1
            ;;
    esac
}
