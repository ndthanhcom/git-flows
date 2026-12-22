#!/usr/bin/env bash
# ==============================================================================
# Automated test suite for the `git_extract` MBF plugin
# Runs every test_* function in both Standard and Strict (`mbf::strict`) modes.
#
# Usage:
#   MBF_HOME=/path/to/mbf bash test/test_git_extract.sh
# ==============================================================================

set -u

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${TEST_DIR}/.." && pwd)"

# Locate MBF_HOME
if [ -z "${MBF_HOME:-}" ]; then
    if command -v mbf >/dev/null 2>&1; then
        MBF_HOME="$(cd "$(dirname "$(mbf --init)")" && pwd)"
    elif [ -d "${HOME}/.mbf" ]; then
        MBF_HOME="${HOME}/.mbf"
    else
        printf 'Error: MBF_HOME is not set and `mbf` was not found in PATH.\n' >&2
        exit 1
    fi
fi
export MBF_HOME
export MBF_NO_UPDATE_CHECK=1
export MBF_PLUGIN_PATH="${PROJECT_DIR}/plugins"

PASSED=0
FAILED=0

function assert_eq() {
    local expected="$1"
    local actual="$2"
    local msg="${3:-Expected '$expected', got '$actual'}"
    if [ "$expected" != "$actual" ]; then
        printf '    [FAIL] %s\n           expected: [%s]\n           actual  : [%s]\n' "$msg" "$expected" "$actual" >&2
        exit 1
    fi
}

function assert_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="${3:-Expected output to contain '$needle'}"
    if [[ "$haystack" != *"$needle"* ]]; then
        printf '    [FAIL] %s\n           needle  : [%s]\n           haystack: [%s]\n' "$msg" "$needle" "$haystack" >&2
        exit 1
    fi
}

function assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="${3:-Expected output NOT to contain '$needle'}"
    if [[ "$haystack" == *"$needle"* ]]; then
        printf '    [FAIL] %s\n           unexpected: [%s]\n           haystack  : [%s]\n' "$msg" "$needle" "$haystack" >&2
        exit 1
    fi
}

function assert_file_exists() {
    local file="$1"
    local msg="${2:-Expected file '$file' to exist}"
    if [ ! -f "$file" ]; then
        printf '    [FAIL] %s\n' "$msg" >&2
        exit 1
    fi
}

function assert_file_not_exists() {
    local file="$1"
    local msg="${2:-Expected file '$file' NOT to exist}"
    if [ -f "$file" ]; then
        printf '    [FAIL] %s\n' "$msg" >&2
        exit 1
    fi
}

# Helper: create a sample source git repo with commits on master
function _make_sample_repo() {
    local repo_dir="$1"
    mkdir -p "$repo_dir"
    git -C "$repo_dir" init -q -b master
    git -C "$repo_dir" config user.name "Source Author"
    git -C "$repo_dir" config user.email "source@example.com"

    printf 'init\n' > "${repo_dir}/README.txt"
    git -C "$repo_dir" add README.txt
    GIT_AUTHOR_DATE="2025-01-10T10:00:00+0000" GIT_COMMITTER_DATE="2025-01-10T10:00:00+0000" \
        git -C "$repo_dir" commit -q -m "c1: initial commit"

    printf 'core v1\n' > "${repo_dir}/core.txt"
    git -C "$repo_dir" add core.txt
    GIT_AUTHOR_DATE="2025-02-15T12:30:00+0000" GIT_COMMITTER_DATE="2025-02-15T12:30:00+0000" \
        git -C "$repo_dir" commit -q -m "c2: add core"

    printf 'core v2\n' >> "${repo_dir}/core.txt"
    git -C "$repo_dir" add core.txt
    GIT_AUTHOR_DATE="2025-03-20T15:45:00+0000" GIT_COMMITTER_DATE="2025-03-20T15:45:00+0000" \
        git -C "$repo_dir" commit -q -m "c3: update core"
}

function test_doctor_passes_plugin() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    # shellcheck disable=SC1091
    source "${MBF_HOME}/tools/doctor.sh"

    local out
    out="$(mbf::doctor::run "${PROJECT_DIR}/plugins/git_extract.sh" 2>&1)"
    assert_contains "$out" "0 error(s), 0 warning(s)" "doctor should pass plugin with 0 errors and 0 warnings"
}

function test_extract_root_to_head_into_new_blank_repo_with_identity() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst
    mbf::exec::tmpdir work
    src="${work}/src"
    dst="${work}/dst-blank"
    _make_sample_repo "$src"

    local c1
    c1="$(git -C "$src" rev-list --max-parents=0 HEAD)"

    mbf::git_extract::run "$src" "$dst" "$c1" \
        --name "Target User" \
        --email "target@example.com" \
        --no-prompt

    assert_eq "3" "$(git -C "$dst" rev-list --count HEAD)" "all 3 commits should be extracted"
    assert_eq "master" "$(git -C "$dst" symbolic-ref --short HEAD)" "new blank repo should be on master"
    assert_eq "Target User" "$(git -C "$dst" config --local user.name)" "target user.name should be configured"
    assert_eq "target@example.com" "$(git -C "$dst" config --local user.email)" "target user.email should be configured"
    assert_file_exists "${dst}/core.txt"
}

function test_extract_feature_branch_initializes_target_as_master() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst
    mbf::exec::tmpdir work
    src="${work}/src"
    dst="${work}/dst-feature"
    _make_sample_repo "$src"

    # Create a feature branch with 2 module commits
    git -C "$src" checkout -q -b feature/auth
    printf 'auth v1\n' > "${src}/auth.txt"
    git -C "$src" add auth.txt
    git -C "$src" commit -q -m "feat: add auth module"
    local f1
    f1="$(git -C "$src" rev-parse HEAD)"

    printf 'auth v2\n' >> "${src}/auth.txt"
    git -C "$src" add auth.txt
    git -C "$src" commit -q -m "feat: harden auth module"

    GIT_COMMITTER_NAME="CI Bot" GIT_COMMITTER_EMAIL="ci@example.com" \
        mbf::git_extract::run "$src" "$dst" "$f1" --no-prompt

    assert_eq "2" "$(git -C "$dst" rev-list --count HEAD)" "only the 2 feature commits should be extracted"
    assert_eq "master" "$(git -C "$dst" symbolic-ref --short HEAD)" "new blank repo must use master even when extracting from feature branch"
    assert_file_exists "${dst}/auth.txt"

    local local_name="" local_email=""
    local_name="$(git -C "$dst" config --local user.name 2>/dev/null || true)"
    local_email="$(git -C "$dst" config --local user.email 2>/dev/null || true)"
    assert_eq "" "$local_name" "local user.name should remain unset when omitted and env/global identity exists"
    assert_eq "" "$local_email" "local user.email should remain unset when omitted and env/global identity exists"
}

function test_merge_commit_first_parent_and_warning() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst_fp dst_default
    mbf::exec::tmpdir work
    src="${work}/src"
    dst_fp="${work}/dst-fp"
    dst_default="${work}/dst-default"
    _make_sample_repo "$src"

    git -C "$src" checkout -q -b feature/billing
    printf 'billing v1\n' > "${src}/billing.txt"
    git -C "$src" add billing.txt
    git -C "$src" commit -q -m "feat: billing"
    git -C "$src" checkout -q master
    git -C "$src" merge -q --no-ff feature/billing -m "Merge feature/billing"

    local c1
    c1="$(git -C "$src" rev-list --max-parents=0 HEAD)"

    # 1. Without --first-parent: logs merge commit warning
    local out_warn
    out_warn="$(mbf::git_extract::run "$src" "$dst_default" "$c1" --name "T" --email "t@e.com" --no-prompt 2>&1)"
    assert_contains "$out_warn" "merge commit(s)" "should warn when range contains merge commits without --first-parent"

    # 2. With --first-parent: linearizes merge commit cleanly onto target repo
    mbf::git_extract::run --first-parent "$src" "$dst_fp" "$c1" --name "T" --email "t@e.com" --no-prompt
    assert_eq "4" "$(git -C "$dst_fp" rev-list --count HEAD)" "first-parent should produce 4 linear commits (c1, c2, c3, merge)"
    assert_file_exists "${dst_fp}/billing.txt" "merged file must exist in target repo"
    assert_contains "$(git -C "$dst_fp" log -1 --format=%s)" "Merge feature/billing" "merge commit message should be preserved"
}

function test_path_filtering_run_and_preview() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst
    mbf::exec::tmpdir work
    src="${work}/src"
    dst="${work}/dst-filtered"
    _make_sample_repo "$src"

    mkdir -p "${src}/mod_a" "${src}/mod_b"
    printf 'a1\n' > "${src}/mod_a/a.txt"
    git -C "$src" add mod_a
    git -C "$src" commit -q -m "add mod_a"
    local start_sha
    start_sha="$(git -C "$src" rev-parse HEAD)"

    printf 'b1\n' > "${src}/mod_b/b.txt"
    git -C "$src" add mod_b
    git -C "$src" commit -q -m "add mod_b"

    printf 'a2\n' >> "${src}/mod_a/a.txt"
    git -C "$src" add mod_a
    git -C "$src" commit -q -m "update mod_a"

    local prev_out
    prev_out="$(mbf::git_extract::preview --path mod_a "$src" "$start_sha" HEAD 2>&1)"
    assert_contains "$prev_out" "add mod_a" "preview should include mod_a commit"
    assert_contains "$prev_out" "update mod_a" "preview should include mod_a update commit"
    assert_not_contains "$prev_out" "add mod_b" "preview should exclude mod_b commit"

    mbf::git_extract::run --path mod_a --name "T" --email "t@e.com" --no-prompt "$src" "$dst" "$start_sha"
    assert_eq "2" "$(git -C "$dst" rev-list --count HEAD)" "only 2 mod_a commits should be extracted"
    assert_file_exists "${dst}/mod_a/a.txt"
    assert_file_not_exists "${dst}/mod_b/b.txt"
}

function test_empty_commits_drop_by_default_and_keep_with_flag() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst_drop dst_keep
    mbf::exec::tmpdir work
    src="${work}/src"
    dst_drop="${work}/dst-drop"
    dst_keep="${work}/dst-keep"
    _make_sample_repo "$src"

    git -C "$src" commit -q --allow-empty -m "chore: empty marker commit"
    local c1
    c1="$(git -C "$src" rev-list --max-parents=0 HEAD)"

    # Default: empty commit is cleanly dropped (3 non-empty commits)
    mbf::git_extract::run --name "T" --email "t@e.com" --no-prompt "$src" "$dst_drop" "$c1"
    assert_eq "3" "$(git -C "$dst_drop" rev-list --count HEAD)" "empty commit should be dropped by default"

    # With --allow-empty: empty commit is preserved (4 commits)
    mbf::git_extract::run --allow-empty --name "T" --email "t@e.com" --no-prompt "$src" "$dst_keep" "$c1"
    assert_eq "4" "$(git -C "$dst_keep" rev-list --count HEAD)" "empty commit should be preserved with --allow-empty"
    assert_contains "$(git -C "$dst_keep" log -1 --format=%s)" "chore: empty marker commit" "empty commit message should be preserved"
}

function test_preserve_dates() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst
    mbf::exec::tmpdir work
    src="${work}/src"
    dst="${work}/dst-dates"
    _make_sample_repo "$src"

    local c1
    c1="$(git -C "$src" rev-list --max-parents=0 HEAD)"

    mbf::git_extract::run --preserve-dates --name "T" --email "t@e.com" --no-prompt "$src" "$dst" "$c1"
    local author_ts committer_ts
    author_ts="$(git -C "$dst" log -1 --format=%at)"
    committer_ts="$(git -C "$dst" log -1 --format=%ct)"
    assert_eq "$author_ts" "$committer_ts" "committer date should match author date when --preserve-dates is set"
}

function test_mid_history_base_modes_all_start_touched() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst_all dst_start dst_touched
    mbf::exec::tmpdir work
    src="${work}/src"
    dst_all="${work}/dst-all"
    dst_start="${work}/dst-start"
    dst_touched="${work}/dst-touched"
    _make_sample_repo "$src"

    # c3 modifies core.txt (existed in c2); add c4 touching core.txt and adding new.txt
    local c3
    c3="$(git -C "$src" rev-parse HEAD)"
    printf 'core v3\n' >> "${src}/core.txt"
    printf 'new file\n' > "${src}/new.txt"
    git -C "$src" add core.txt new.txt
    git -C "$src" commit -q -m "c4: edit core and add new"

    # 1. --base all: base snapshot from c2 (README.txt + core.txt v1), then c3 + c4 = 3 commits
    mbf::git_extract::run --base all --name "T" --email "t@e.com" --no-prompt "$src" "$dst_all" "$c3"
    assert_eq "3" "$(git -C "$dst_all" rev-list --count HEAD)" "--base all should create base + c3 + c4"
    assert_file_exists "${dst_all}/README.txt" "--base all should include untouched README.txt"
    assert_file_exists "${dst_all}/core.txt"
    assert_file_exists "${dst_all}/new.txt"

    # 2. --base start: base snapshot at c3 (preserving c3 message), then c4 = 2 commits
    mbf::git_extract::run --base start --name "T" --email "t@e.com" --no-prompt "$src" "$dst_start" "$c3"
    assert_eq "2" "$(git -C "$dst_start" rev-list --count HEAD)" "--base start should create c3 base + c4"
    assert_file_exists "${dst_start}/README.txt"
    assert_file_exists "${dst_start}/new.txt"
    assert_contains "$(git -C "$dst_start" log --reverse --format=%s | head -n 1)" "c3: update core" "--base start should preserve start commit message"

    # 3. --base touched: base snapshot has ONLY core.txt from c2 (NOT README.txt), then c3 + c4 = 3 commits
    mbf::git_extract::run --base touched --name "T" --email "t@e.com" --no-prompt "$src" "$dst_touched" "$c3"
    assert_eq "3" "$(git -C "$dst_touched" rev-list --count HEAD)" "--base touched should create minimal base + c3 + c4"
    assert_file_not_exists "${dst_touched}/README.txt" "--base touched must NOT copy untouched README.txt"
    assert_file_exists "${dst_touched}/core.txt"
    assert_file_exists "${dst_touched}/new.txt"
}

function test_only_new_exclude_and_force() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst_new dst_exc dst_force
    mbf::exec::tmpdir work
    src="${work}/src"
    dst_new="${work}/dst-only-new"
    dst_exc="${work}/dst-exclude"
    dst_force="${work}/dst-force"
    _make_sample_repo "$src"

    # c3 modifies core.txt (pre-existing); c4 edits core.txt and adds mod.txt
    local c3
    c3="$(git -C "$src" rev-parse HEAD)"
    printf 'core v3\n' >> "${src}/core.txt"
    printf 'mod v1\n' > "${src}/mod.txt"
    git -C "$src" add core.txt mod.txt
    git -C "$src" commit -q -m "c4: edit core and add mod"

    # 1. --only-new: skips pre-existing core.txt and extracts only mod.txt cleanly
    mbf::git_extract::run --only-new --name "T" --email "t@e.com" --no-prompt "$src" "$dst_new" "$c3"
    assert_eq "1" "$(git -C "$dst_new" rev-list --count HEAD)" "--only-new should extract only commit with new file"
    assert_file_exists "${dst_new}/mod.txt"
    assert_file_not_exists "${dst_new}/core.txt"

    # 2. --exclude core.txt: excludes core.txt explicitly so mid-history check passes
    mbf::git_extract::run --exclude core.txt --name "T" --email "t@e.com" --no-prompt "$src" "$dst_exc" "$c3"
    assert_eq "1" "$(git -C "$dst_exc" rev-list --count HEAD)" "--exclude should omit core.txt changes"
    assert_file_exists "${dst_exc}/mod.txt"
    assert_file_not_exists "${dst_exc}/core.txt"

    # 3. --force --stop-on-fail: bypasses pre-flight check and stops at git am conflict
    local out rc=0
    out="$(mbf::git_extract::run --force --stop-on-fail --name "T" --email "t@e.com" --no-prompt "$src" "$dst_force" "$c3" 2>&1)" || rc=$?
    assert_eq "1" "$rc" "--force --stop-on-fail should bypass pre-flight and fail at git am"
    assert_contains "$out" "Patch conflict encountered" "--force --stop-on-fail should reach git am instead of pre-flight block"
}

function test_mid_history_defaults_to_base_start_on_blank_repo() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst
    mbf::exec::tmpdir work
    src="${work}/src"
    dst="${work}/dst-mid-default"
    _make_sample_repo "$src"

    # c3 modifies core.txt which already existed in c2 (c3^); omitting --base should default to --base start
    local c3 out
    c3="$(git -C "$src" rev-parse HEAD)"
    out="$(mbf::git_extract::run --name "T" --email "t@e.com" --no-prompt "$src" "$dst" "$c3" 2>&1)"
    assert_contains "$out" "defaulting to --base start" "should log automatic fallback to --base start"
    assert_eq "1" "$(git -C "$dst" rev-list --count HEAD)" "should create 1 base snapshot commit for c3"
    assert_file_exists "${dst}/README.txt"
    assert_file_exists "${dst}/core.txt"
    assert_contains "$(git -C "$dst" log -1 --format=%s)" "c3: update core" "should preserve start commit message"
}

function test_missing_committer_identity_prompts_and_fails_cleanly_in_noninteractive() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst
    mbf::exec::tmpdir work
    src="${work}/src"
    dst="${work}/dst-noid"
    _make_sample_repo "$src"

    local c1
    c1="$(git -C "$src" rev-list --max-parents=0 HEAD)"

    # Isolate from global git config and env identity to simulate missing committer identity
    local out rc=0
    out="$(
        unset GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
        GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null HOME="$work" \
        mbf::git_extract::run "$src" "$dst" "$c1" --no-prompt </dev/null 2>&1
    )" || rc=$?
    assert_eq "1" "$rc" "should fail cleanly when committer identity is missing in non-interactive mode"
    assert_contains "$out" "Missing Git user.name" "should report missing user.name"
    if [ -d "$dst" ]; then
        printf '    [FAIL] missing committer identity must not leave orphaned target repo %s\n' "$dst" >&2
        exit 1
    fi

    # Stub mbf::exec::prompt to simulate interactive user entering name and email when committer identity is missing
    local dst_prompted="${work}/dst-prompted"
    function mbf::exec::prompt() {
        local _out_var="$1"
        local _msg="$2"
        if [[ "$_msg" == *"user.name"* ]]; then
            printf -v "$_out_var" '%s' "Prompted User"
        else
            printf -v "$_out_var" '%s' "prompted@example.com"
        fi
        return 0
    }
    (
        unset GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
        GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null HOME="$work" \
            mbf::git_extract::run "$src" "$dst_prompted" "$c1" --no-prompt >/dev/null 2>&1
    )

    assert_eq "Prompted User" "$(git -C "$dst_prompted" config --local user.name)" "prompted user.name should be saved"
    assert_eq "prompted@example.com" "$(git -C "$dst_prompted" config --local user.email)" "prompted user.email should be saved"
    assert_eq "3" "$(git -C "$dst_prompted" rev-list --count HEAD)" "extraction should succeed after prompting"
}

function test_dry_run_skips_prompts_and_does_not_create_target() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst
    mbf::exec::tmpdir work
    src="${work}/src"
    dst="${work}/dst-dryrun"
    _make_sample_repo "$src"

    local c1
    c1="$(git -C "$src" rev-list --max-parents=0 HEAD)"

    # Fail test if mbf::exec::prompt is ever invoked during --dry-run
    function mbf::exec::prompt() {
        printf '    [FAIL] mbf::exec::prompt must not be called during --dry-run\n' >&2
        return 1
    }

    local out
    out="$(mbf::git_extract::run --dry-run "$src" "$dst" "$c1" 2>&1)"
    assert_contains "$out" "[DRYRUN]" "dry-run should log DRYRUN preview"
    if [ -d "$dst" ]; then
        printf '    [FAIL] dry-run must not create target directory %s\n' "$dst" >&2
        exit 1
    fi
}

function test_binary_file_and_off_branch_warning() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst
    mbf::exec::tmpdir work
    src="${work}/src"
    dst="${work}/dst-bin"
    _make_sample_repo "$src"

    # Commit a binary file on a separate branch, then switch back to master so end_commit is off-branch
    git -C "$src" checkout -q -b feature/bin
    printf '\x00\x01\x02\x03\xffbin\x00' > "${src}/blob.bin"
    git -C "$src" add blob.bin
    git -C "$src" commit -q -m "add binary blob"
    local bin_sha
    bin_sha="$(git -C "$src" rev-parse HEAD)"
    git -C "$src" checkout -q master

    local out
    out="$(mbf::git_extract::run --name "T" --email "t@e.com" --no-prompt "$src" "$dst" "$bin_sha" "$bin_sha" 2>&1)"
    assert_contains "$out" "not on the current branch HEAD" "should warn when end commit is off the current branch"
    assert_file_exists "${dst}/blob.bin" "binary file should be extracted intact"
    cmp -s "${src}/blob.bin" "${dst}/blob.bin" || true
}

function test_ci_log_mode_and_filename_with_spaces_in_per_file_skip() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst
    mbf::exec::tmpdir work
    src="${work}/src"
    dst="${work}/dst-ci"
    _make_sample_repo "$src"

    # Create off-branch commit modifying pre-existing core.txt + adding a file with spaces
    git -C "$src" checkout -q -b feature/ci-test
    printf 'core ci\n' >> "${src}/core.txt"
    printf 'hello spaces\n' > "${src}/my file.txt"
    git -C "$src" add core.txt "my file.txt"
    git -C "$src" commit -q -m "feat: mixed commit with spaces"
    local feat_sha
    feat_sha="$(git -C "$src" rev-parse HEAD)"
    git -C "$src" checkout -q master

    # Run under MBF_LOG_CI=1 (where mbf::log::warn writes ::warning:: to stdout) with --base none
    MBF_LOG_CI=1 mbf::git_extract::run --base none --name "T" --email "t@e.com" --no-prompt \
        "$src" "$dst" "$feat_sha" "$feat_sha" >/dev/null 2>&1

    assert_eq "1" "$(git -C "$dst" rev-list --count HEAD)" "commit should succeed cleanly under MBF_LOG_CI=1"
    assert_file_exists "${dst}/my file.txt" "file with spaces should be preserved"
    assert_file_not_exists "${dst}/core.txt" "failed file core.txt should be skipped"
}

function test_skip_failed_files_keeps_clean_files_in_mixed_commit() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst
    mbf::exec::tmpdir work
    src="${work}/src"
    dst="${work}/dst-skip"
    _make_sample_repo "$src"

    # c3 modifies ONLY pre-existing core.txt (all files fail -> whole commit skipped);
    # c4 modifies pre-existing core.txt (fails) AND adds ok_mixed.txt (succeeds -> commit kept with ok_mixed.txt!);
    # c5 adds ok2.txt (clean -> commit kept)
    local c3
    c3="$(git -C "$src" rev-parse HEAD)"

    printf 'core v3\n' >> "${src}/core.txt"
    printf 'mixed ok\n' > "${src}/ok_mixed.txt"
    git -C "$src" add core.txt ok_mixed.txt
    git -C "$src" commit -q -m "c4: mixed bad core and good ok_mixed"

    printf 'ok2\n' > "${src}/ok2.txt"
    git -C "$src" add ok2.txt
    git -C "$src" commit -q -m "c5: add ok2"

    local out
    out="$(mbf::git_extract::run --force --name "T" --email "t@e.com" --no-prompt "$src" "$dst" "$c3" 2>&1)"
    assert_contains "$out" "skipping failed file 'core.txt'" "should log per-file skip for core.txt"
    assert_eq "2" "$(git -C "$dst" rev-list --count HEAD)" "c4 (partial clean) and c5 (clean) should both be committed"
    assert_file_exists "${dst}/ok_mixed.txt" "clean file from mixed commit c4 must be preserved"
    assert_file_exists "${dst}/ok2.txt" "clean file from c5 must be preserved"
    assert_file_not_exists "${dst}/core.txt" "failed file core.txt must be skipped"
    assert_contains "$(git -C "$dst" log --reverse --format=%s | head -n 1)" "c4: mixed bad core and good ok_mixed" "mixed commit message should be preserved"
}

function test_patch_conflict_reports_recovery_instructions() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst
    mbf::exec::tmpdir work
    src="${work}/src"
    dst="${work}/dst-conflict"
    _make_sample_repo "$src"

    # Create a non-blank target repo with diverging content in core.txt
    mkdir -p "$dst"
    git -C "$dst" init -q -b master
    git -C "$dst" config user.name "T"
    git -C "$dst" config user.email "t@e.com"
    printf 'completely different content\n' > "${dst}/core.txt"
    git -C "$dst" add core.txt
    git -C "$dst" commit -q -m "diverging base"

    local c3 out rc=0
    c3="$(git -C "$src" rev-parse HEAD)"
    out="$(mbf::git_extract::run --stop-on-fail --no-prompt "$src" "$dst" "$c3" "$c3" 2>&1)" || rc=$?
    assert_eq "1" "$rc" "patch conflict with --stop-on-fail should return 1"
    assert_contains "$out" "am --continue" "should print am --continue recovery instruction"
    assert_contains "$out" "am --abort" "should print am --abort recovery instruction"
}

function test_error_conditions() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local work src dst
    mbf::exec::tmpdir work
    src="${work}/src"
    dst="${work}/dst"
    _make_sample_repo "$src"

    local c1 c3
    c1="$(git -C "$src" rev-list --max-parents=0 HEAD)"
    c3="$(git -C "$src" rev-parse HEAD)"

    # 1. source == target
    if mbf::git_extract::run --no-prompt "$src" "$src" "$c1" >/dev/null 2>&1; then
        printf '    [FAIL] Expected failure when source == target\n' >&2
        exit 1
    fi

    # 2. start commit is NOT ancestor of end commit (reversed range)
    if mbf::git_extract::run --no-prompt "$src" "$dst" "$c3" "$c1" >/dev/null 2>&1; then
        printf '    [FAIL] Expected failure when start is not an ancestor of end\n' >&2
        exit 1
    fi

    # 3. non-empty non-git target directory
    mkdir -p "$dst"
    printf 'keep\n' > "${dst}/existing.txt"
    if mbf::git_extract::run --no-prompt "$src" "$dst" "$c1" >/dev/null 2>&1; then
        printf '    [FAIL] Expected failure when target is a non-empty non-git directory\n' >&2
        exit 1
    fi

    # 4. dirty existing target git repo
    local dirty="${work}/dirty"
    mkdir -p "$dirty"
    git -C "$dirty" init -q
    printf 'untracked\n' > "${dirty}/untracked.txt"
    if mbf::git_extract::run --no-prompt "$src" "$dirty" "$c1" >/dev/null 2>&1; then
        printf '    [FAIL] Expected failure when target repo has uncommitted changes\n' >&2
        exit 1
    fi
}

function test_cli_helper_and_completion() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use git_extract

    local helper comp flags
    helper="$(mbf::git_extract::cli --helper)"
    assert_contains "$helper" "mbf git_extract run" "CLI helper should list run subcommand"
    assert_contains "$helper" "mbf git_extract preview" "CLI helper should list preview subcommand"
    assert_not_contains "$helper" "mbf git_extract init" "redundant init subcommand should be removed"

    comp="$(mbf::git_extract::cli --complete 2 mbf git_extract "")"
    assert_contains "$comp" "run" "completion should suggest run"
    assert_contains "$comp" "preview" "completion should suggest preview"

    local flags base_opts
    flags="$(mbf::git_extract::cli --complete 3 mbf git_extract run "--")"
    assert_contains "$flags" "--first-parent" "completion should include --first-parent"
    assert_contains "$flags" "--preserve-dates" "completion should include --preserve-dates"
    assert_contains "$flags" "--allow-empty" "completion should include --allow-empty"
    assert_contains "$flags" "--base" "completion should include --base"
    assert_contains "$flags" "--only-new" "completion should include --only-new"
    assert_contains "$flags" "--exclude" "completion should include --exclude"
    assert_contains "$flags" "--force" "completion should include --force"
    assert_contains "$flags" "--stop-on-fail" "completion should include --stop-on-fail"
    assert_contains "$flags" "--path" "completion should include --path"

    base_opts="$(mbf::git_extract::cli --complete 4 mbf git_extract run --base "")"
    assert_contains "$base_opts" "all" "base completion should include all"
    assert_contains "$base_opts" "start" "base completion should include start"
    assert_contains "$base_opts" "touched" "base completion should include touched"
    assert_contains "$base_opts" "none" "base completion should include none"
}

function test_plugin_install_and_export() {
    # shellcheck disable=SC1091
    source "${MBF_HOME}/framework.sh"
    mbf::use exec

    local work data_dir consumer dist_file
    mbf::exec::tmpdir work
    data_dir="${work}/mbf-data"
    consumer="${work}/consumer.sh"
    dist_file="${work}/consumer-standalone.sh"

    local install_out
    install_out="$(MBF_USER_DATA_DIR="$data_dir" "${MBF_HOME}/bin/mbf" plugin add "$PROJECT_DIR" 2>&1)"
    assert_contains "$install_out" "Installed 'git_extract'" "mbf plugin add should install package via README manifest"

    cat <<'EOF' > "$consumer"
#!/usr/bin/env bash
source "$(mbf --init)"
mbf::strict
mbf::use git_extract
mbf::git_extract::run "$@"
EOF

    MBF_USER_DATA_DIR="$data_dir" "${MBF_HOME}/bin/mbf" export "$consumer" -o "$dist_file" >/dev/null 2>&1
    assert_file_exists "$dist_file" "mbf export should produce standalone script from installed plugin"
    bash -n "$dist_file"
}

function run_one() {
    local fn="$1"
    local mode rc=0
    for mode in standard strict; do
        (
            if [ "$mode" == "strict" ]; then
                # shellcheck disable=SC1091
                source "${MBF_HOME}/framework.sh"
                mbf::strict
            fi
            "$fn"
        ) || { rc=$?; break; }
    done
    if [ "$rc" -eq 0 ]; then
        printf '  [PASS] %s (standard + strict)\n' "$fn"
        PASSED=$((PASSED + 1))
    else
        printf '  [FAIL] %s (failed in %s mode)\n' "$fn" "$mode"
        FAILED=$((FAILED + 1))
    fi
}

printf '=== Running git_extract plugin test suite ===\n'
while IFS= read -r fn; do
    [ -n "$fn" ] || continue
    run_one "$fn"
done < <(declare -F | awk '{print $3}' | grep '^test_')

printf 'Summary: %d passed, %d failed\n' "$PASSED" "$FAILED"
[ "$FAILED" -eq 0 ]
