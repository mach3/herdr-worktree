#!/usr/bin/env bash

set -u
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P)
PROJECT_DIR=$(cd "$SCRIPT_DIR/.." && pwd -P)
WORKTREE_COMMAND=$PROJECT_DIR/bin/worktree
FIXTURE_BIN=$SCRIPT_DIR/fixtures
ORIGINAL_PATH=$PATH
TEST_PARENT=$(cd "${TMPDIR:-/tmp}" && pwd -P)
TEST_ROOT=$(mktemp -d "$TEST_PARENT/worktree-test.XXXXXX")

passed=0
failed=0

cleanup() {
  case "$TEST_ROOT" in
    "$TEST_PARENT"/worktree-test.*)
      rm -rf -- "$TEST_ROOT"
      ;;
  esac
}
trap cleanup EXIT

pass() {
  passed=$((passed + 1))
  printf 'ok %d - %s\n' "$((passed + failed))" "$1"
}

fail() {
  failed=$((failed + 1))
  printf 'not ok %d - %s\n' "$((passed + failed))" "$1"
  if [[ -n ${2:-} ]]; then
    printf '  %s\n' "$2"
  fi
}

assert_file_contains() {
  local file=$1
  local expected=$2
  grep -F -- "$expected" "$file" >/dev/null 2>&1
}

configure_identity() {
  git -C "$1" config user.name "Worktree Test"
  git -C "$1" config user.email "worktree-test@example.invalid"
}

new_repo() {
  local name=$1
  local repo=$TEST_ROOT/$name/repo

  mkdir -p "$repo"
  git init -q "$repo"
  configure_identity "$repo"
  git -C "$repo" commit -q --allow-empty -m initial
  printf '%s\n' "$repo"
}

# Prints a new empty commit on top of PARENT without moving any ref.
side_commit() {
  local repo=$1
  local parent=$2
  local message=$3

  git -C "$repo" commit-tree -p "$parent" -m "$message" "$(git -C "$repo" rev-parse "$parent^{tree}")"
}

# Runs the command from REPO with the fake Herdr. Prefix the call with
# FAKE_HERDR_FAIL=1 to make tab creation fail.
run_worktree() {
  local repo=$1
  local stdout=$2
  local stderr=$3
  shift 3

  (
    cd "$repo" || exit
    PATH="$FIXTURE_BIN:$ORIGINAL_PATH" \
      HERDR_ENV=1 \
      HERDR_WORKSPACE_ID=w-test \
      "$WORKTREE_COMMAND" "$@" >"$stdout" 2>"$stderr"
  )
}

run_test() {
  local description=$1
  shift

  if "$@"; then
    pass "$description"
  else
    fail "$description"
  fi
}

test_help() {
  local output=$TEST_ROOT/help.out
  "$WORKTREE_COMMAND" --help >"$output"
  assert_file_contains "$output" "worktree [OPTIONS] NAME"
}

test_short_base_creates_new_branch_and_tab() {
  local repo
  local base
  local log
  local output

  repo=$(new_repo short-base)
  base=$TEST_ROOT/short-base/trees
  log=$TEST_ROOT/short-base/herdr.log
  output=$TEST_ROOT/short-base/output

  (
    cd "$repo" || exit
    PATH="$FIXTURE_BIN:$ORIGINAL_PATH" \
      HERDR_ENV=1 \
      HERDR_WORKSPACE_ID=w-test \
      FAKE_HERDR_LOG="$log" \
      "$WORKTREE_COMMAND" -b "$base" feature/login >"$output"
  )

  [[ -d "$base/feature/login" ]] || return 1
  git -C "$repo" show-ref --verify --quiet refs/heads/feature/login || return 1
  assert_file_contains "$log" "tab create --workspace w-test --cwd $base/feature/login --label feature/login --focus" || return 1
  assert_file_contains "$output" "Created branch: feature/login from $(git -C "$repo" rev-parse --short HEAD)" || return 1
  assert_file_contains "$output" "Opened Herdr tab for: $base/feature/login"
}

test_environment_base() {
  local repo
  local base
  local log

  repo=$(new_repo environment-base)
  base=$TEST_ROOT/environment-base/trees
  log=$TEST_ROOT/environment-base/herdr.log

  (
    cd "$repo" || exit
    PATH="$FIXTURE_BIN:$ORIGINAL_PATH" \
      HERDR_ENV=1 \
      HERDR_WORKSPACE_ID=w-test \
      PROJECT_WORKTREE_DIR="$base" \
      FAKE_HERDR_LOG="$log" \
      "$WORKTREE_COMMAND" topic >/dev/null
  )

  [[ -d "$base/topic" ]]
}

test_option_base_overrides_environment() {
  local repo
  local option_base
  local env_base

  repo=$(new_repo base-precedence)
  option_base=$TEST_ROOT/base-precedence/option
  env_base=$TEST_ROOT/base-precedence/environment

  (
    cd "$repo" || exit
    PATH="$FIXTURE_BIN:$ORIGINAL_PATH" \
      HERDR_ENV=1 \
      HERDR_WORKSPACE_ID=w-test \
      PROJECT_WORKTREE_DIR="$env_base" \
      "$WORKTREE_COMMAND" --base="$option_base" topic >/dev/null
  )

  [[ -d "$option_base/topic" && ! -e "$env_base/topic" ]]
}

test_existing_branch_is_used() {
  local repo
  local base
  local output

  repo=$(new_repo existing-branch)
  base=$TEST_ROOT/existing-branch/trees
  output=$TEST_ROOT/existing-branch/output
  git -C "$repo" branch existing

  run_worktree "$repo" "$output" /dev/null --base "$base" existing || return 1

  [[ $(git -C "$base/existing" branch --show-current) == existing ]] || return 1
  assert_file_contains "$output" "Using existing branch: existing at $(git -C "$repo" rev-parse --short HEAD)"
}

test_stale_existing_branch_is_fast_forwarded() {
  local repo
  local base
  local output
  local old_tip
  local head

  repo=$(new_repo stale-branch)
  base=$TEST_ROOT/stale-branch/trees
  output=$TEST_ROOT/stale-branch/output
  git -C "$repo" branch stale
  old_tip=$(git -C "$repo" rev-parse --short stale)
  git -C "$repo" commit -q --allow-empty -m "advance main"
  head=$(git -C "$repo" rev-parse HEAD)

  run_worktree "$repo" "$output" /dev/null --base "$base" stale || return 1

  [[ $(git -C "$repo" rev-parse refs/heads/stale) == "$head" ]] || return 1
  [[ $(git -C "$base/stale" rev-parse HEAD) == "$head" ]] || return 1
  assert_file_contains "$output" "Fast-forwarded existing branch: stale ($old_tip -> $(git -C "$repo" rev-parse --short HEAD))"
}

test_diverged_existing_branch_is_kept_with_warning() {
  local repo
  local base
  local error_file
  local own_tip

  repo=$(new_repo diverged-branch)
  base=$TEST_ROOT/diverged-branch/trees
  error_file=$TEST_ROOT/diverged-branch/error
  own_tip=$(side_commit "$repo" HEAD "own work")
  git -C "$repo" branch diverged "$own_tip"
  git -C "$repo" commit -q --allow-empty -m "advance main"
  git -C "$repo" commit -q --allow-empty -m "advance main again"

  run_worktree "$repo" /dev/null "$error_file" --base "$base" diverged || return 1

  [[ $(git -C "$repo" rev-parse refs/heads/diverged) == "$own_tip" ]] || return 1
  assert_file_contains "$error_file" "warning: Existing branch diverged is 2 commit(s) behind HEAD and was not fast-forwarded because it has its own commits"
}

test_stacked_branch_is_not_fast_forwarded() {
  local repo
  local base
  local error_file
  local parent_tip
  local child_tip
  local default_branch

  repo=$(new_repo stacked-branch)
  base=$TEST_ROOT/stacked-branch/trees
  error_file=$TEST_ROOT/stacked-branch/error
  default_branch=$(git -C "$repo" branch --show-current)
  parent_tip=$(side_commit "$repo" HEAD "parent work")
  child_tip=$(side_commit "$repo" "$parent_tip" "child work")
  git -C "$repo" branch parent "$parent_tip"
  git -C "$repo" branch child "$child_tip"
  git -C "$repo" switch -q child

  run_worktree "$repo" /dev/null "$error_file" --base "$base" parent || return 1

  [[ $(git -C "$repo" rev-parse refs/heads/parent) == "$parent_tip" ]] || return 1
  assert_file_contains "$error_file" "was not fast-forwarded because it has commits that are not in $default_branch"
}

test_tracking_branch_is_not_fast_forwarded() {
  local repo
  local base
  local error_file
  local old_tip
  local default_branch

  repo=$(new_repo tracking-branch)
  base=$TEST_ROOT/tracking-branch/trees
  error_file=$TEST_ROOT/tracking-branch/error
  default_branch=$(git -C "$repo" branch --show-current)
  git -C "$repo" branch tracked
  git -C "$repo" branch -q --set-upstream-to="$default_branch" tracked
  old_tip=$(git -C "$repo" rev-parse tracked)
  git -C "$repo" commit -q --allow-empty -m "advance main"

  run_worktree "$repo" /dev/null "$error_file" --base "$base" tracked || return 1

  [[ $(git -C "$repo" rev-parse refs/heads/tracked) == "$old_tip" ]] || return 1
  assert_file_contains "$error_file" "was not fast-forwarded because it tracks $default_branch"
}

test_branch_is_not_fast_forwarded_without_default_branch() {
  local repo
  local base
  local error_file
  local old_tip

  repo=$(new_repo no-default-branch)
  base=$TEST_ROOT/no-default-branch/trees
  error_file=$TEST_ROOT/no-default-branch/error
  git -C "$repo" branch -m trunk
  git -C "$repo" branch stale
  old_tip=$(git -C "$repo" rev-parse stale)
  git -C "$repo" commit -q --allow-empty -m "advance trunk"

  run_worktree "$repo" /dev/null "$error_file" --base "$base" stale || return 1

  [[ $(git -C "$repo" rev-parse refs/heads/stale) == "$old_tip" ]] || return 1
  assert_file_contains "$error_file" "was not fast-forwarded because no default branch was found"
}

test_origin_head_is_used_as_default_branch() {
  local upstream
  local repo
  local base
  local head

  upstream=$(new_repo origin-head-upstream)
  repo=$TEST_ROOT/origin-head/clone
  base=$TEST_ROOT/origin-head/trees
  git clone -q "$upstream" "$repo"
  configure_identity "$repo"
  git -C "$repo" switch -q -c trunk
  git -C "$repo" branch -D -q "$(git -C "$upstream" branch --show-current)"
  git -C "$repo" branch stale
  git -C "$repo" commit -q --allow-empty -m "advance trunk"
  head=$(git -C "$repo" rev-parse HEAD)

  run_worktree "$repo" /dev/null /dev/null --base "$base" stale || return 1

  [[ $(git -C "$repo" rev-parse refs/heads/stale) == "$head" ]]
}

test_stale_branch_in_other_worktree_is_not_moved() {
  local repo
  local base
  local old_tip

  repo=$(new_repo stale-occupied)
  base=$TEST_ROOT/stale-occupied/trees
  git -C "$repo" branch occupied
  git -C "$repo" worktree add -q "$TEST_ROOT/stale-occupied/occupied" occupied
  old_tip=$(git -C "$repo" rev-parse occupied)
  git -C "$repo" commit -q --allow-empty -m "advance main"

  if run_worktree "$repo" /dev/null /dev/null --base "$base" occupied; then
    return 1
  fi

  [[ ! -e "$base/occupied" ]] || return 1
  [[ $(git -C "$repo" rev-parse refs/heads/occupied) == "$old_tip" ]]
}

test_ahead_existing_branch_has_no_warning() {
  local repo
  local base
  local error_file
  local own_tip

  repo=$(new_repo ahead-branch)
  base=$TEST_ROOT/ahead-branch/trees
  error_file=$TEST_ROOT/ahead-branch/error
  own_tip=$(side_commit "$repo" HEAD "own work")
  git -C "$repo" branch ahead "$own_tip"

  run_worktree "$repo" /dev/null "$error_file" --base "$base" ahead || return 1

  [[ $(git -C "$repo" rev-parse refs/heads/ahead) == "$own_tip" ]] || return 1
  ! assert_file_contains "$error_file" "behind HEAD"
}

test_local_configs_are_copied() {
  local repo
  local base
  local output

  repo=$(new_repo local-configs)
  base=$TEST_ROOT/local-configs/trees
  output=$TEST_ROOT/local-configs/output
  mkdir -p "$repo/.claude" "$repo/.codex" "$repo/.zed"
  printf '{"permissions":{"allow":[]}}\n' >"$repo/.claude/settings.local.json"
  printf 'model = "test-model"\n' >"$repo/.codex/config.toml"
  printf '{"tab_size":2}\n' >"$repo/.zed/settings.json"

  (
    cd "$repo" || exit
    PATH="$FIXTURE_BIN:$ORIGINAL_PATH" \
      HERDR_ENV=1 \
      HERDR_WORKSPACE_ID=w-test \
      "$WORKTREE_COMMAND" --base "$base" topic >"$output" 2>/dev/null
  )

  cmp "$repo/.claude/settings.local.json" "$base/topic/.claude/settings.local.json" || return 1
  cmp "$repo/.codex/config.toml" "$base/topic/.codex/config.toml" || return 1
  cmp "$repo/.zed/settings.json" "$base/topic/.zed/settings.json" || return 1
  assert_file_contains "$output" "Copied local config: .claude/settings.local.json" || return 1
  assert_file_contains "$output" "Copied local config: .codex/config.toml" || return 1
  assert_file_contains "$output" "Copied local config: .zed/settings.json"
}

test_tracked_local_config_is_not_overwritten() {
  local repo
  local base

  repo=$(new_repo tracked-local-config)
  base=$TEST_ROOT/tracked-local-config/trees
  mkdir -p "$repo/.codex"
  printf 'model = "shared-model"\n' >"$repo/.codex/config.toml"
  git -C "$repo" add -- .codex/config.toml
  git -C "$repo" commit -q -m add-shared-config
  printf 'model = "local-override"\n' >"$repo/.codex/config.toml"

  (
    cd "$repo" || exit
    PATH="$FIXTURE_BIN:$ORIGINAL_PATH" \
      HERDR_ENV=1 \
      HERDR_WORKSPACE_ID=w-test \
      "$WORKTREE_COMMAND" --base "$base" topic >/dev/null
  )

  assert_file_contains "$base/topic/.codex/config.toml" 'model = "shared-model"' || return 1
  [[ -z $(git -C "$base/topic" status --short) ]]
}

# Creates a repository that ignores env files and the docker directory, with a
# tracked .env.example and a tracked file in apps/web like a real monorepo.
new_env_repo() {
  local repo

  repo=$(new_repo "$1")
  mkdir -p "$repo/apps/web"
  printf '.env*\n!.env.example\ndocker/\n' >"$repo/.gitignore"
  printf 'EXAMPLE=committed\n' >"$repo/.env.example"
  printf '{}\n' >"$repo/apps/web/package.json"
  git -C "$repo" add -- .gitignore .env.example apps/web/package.json
  git -C "$repo" commit -q -m add-env-layout
  printf '%s\n' "$repo"
}

# Commits the named files, creating each with placeholder content.
commit_files() {
  local repo=$1
  local file
  shift

  for file in "$@"; do
    printf 'placeholder\n' >"$repo/$file"
  done
  git -C "$repo" add -- "$@"
  git -C "$repo" commit -q -m add-files
}

test_env_files_are_copied() {
  local repo
  local base
  local output

  repo=$(new_env_repo env-copy)
  base=$TEST_ROOT/env-copy/trees
  output=$TEST_ROOT/env-copy/output
  mkdir -p "$repo/docker"
  printf 'ROOT=1\n' >"$repo/.env"
  printf 'LOCAL=1\n' >"$repo/.env.local"
  printf 'WEB=1\n' >"$repo/apps/web/.env.local"
  printf 'DOCKER=1\n' >"$repo/docker/.env"
  printf 'EXAMPLE=changed\n' >"$repo/.env.example"

  run_worktree "$repo" "$output" /dev/null --base "$base" topic || return 1

  [[ -f "$base/topic/.env" && ! -L "$base/topic/.env" ]] || return 1
  cmp "$repo/.env" "$base/topic/.env" || return 1
  cmp "$repo/.env.local" "$base/topic/.env.local" || return 1
  cmp "$repo/apps/web/.env.local" "$base/topic/apps/web/.env.local" || return 1
  assert_file_contains "$base/topic/.env.example" "EXAMPLE=committed" || return 1
  [[ ! -e "$base/topic/docker" ]] || return 1
  assert_file_contains "$output" "Copied local env: .env" || return 1
  assert_file_contains "$output" "Copied local env: apps/web/.env.local"
}

test_env_symlink_is_linked_again() {
  local repo
  local base
  local shared
  local error_file
  local link

  repo=$(new_env_repo env-symlink)
  base=$TEST_ROOT/env-symlink/trees
  shared=$TEST_ROOT/env-symlink/shared
  error_file=$TEST_ROOT/env-symlink/error
  mkdir -p "$shared" "$repo/docker"
  printf 'SHARED=1\n' >"$shared/app.env"
  printf 'DOCKER=1\n' >"$repo/docker/app.env"
  ln -s ../shared/app.env "$repo/.env"
  ln -s ../../.env "$repo/apps/web/.env"
  # Targets that the new worktree will not have: a file in the ignored docker/
  # directory, and the caller's own directory reached from outside it.
  ln -s docker/app.env "$repo/.env.docker"
  ln -s ../../../repo/.env.docker "$repo/apps/web/.env.reentry"
  ln -s missing.env "$repo/.env.broken"

  run_worktree "$repo" /dev/null "$error_file" --base "$base" topic || return 1

  # A link inside the repository keeps pointing at the new worktree's file.
  [[ $(readlink "$base/topic/apps/web/.env") == "../../.env" ]] || return 1
  # Every other link must still reach the same file as in the caller.
  for link in .env apps/web/.env .env.docker apps/web/.env.reentry; do
    [[ -L "$base/topic/$link" ]] || return 1
    cmp "$repo/$link" "$base/topic/$link" || return 1
  done
  [[ ! -e "$base/topic/.env.broken" && ! -L "$base/topic/.env.broken" ]] || return 1
  assert_file_contains "$error_file" ".env.broken"
}

test_env_not_ignored_in_new_worktree_is_skipped() {
  local repo
  local base
  local error_file

  repo=$(new_repo env-not-ignored)
  base=$TEST_ROOT/env-not-ignored/trees
  error_file=$TEST_ROOT/env-not-ignored/error
  printf '.env\n' >"$repo/.gitignore"
  git -C "$repo" add -- .gitignore
  git -C "$repo" commit -q -m ignore-env
  printf '.env.secret\n' >>"$repo/.gitignore"
  printf 'SECRET=1\n' >"$repo/.env.secret"

  run_worktree "$repo" /dev/null "$error_file" --base "$base" topic || return 1

  [[ ! -e "$base/topic/.env.secret" ]] || return 1
  assert_file_contains "$error_file" "warning:" || return 1
  assert_file_contains "$error_file" ".env.secret"
}

test_env_under_symlinked_directory_is_skipped() {
  local repo
  local base
  local outside
  local error_file
  local index
  local link_blob
  local tree
  local commit

  repo=$(new_env_repo env-linked-dir)
  base=$TEST_ROOT/env-linked-dir/trees
  outside=$TEST_ROOT/env-linked-dir/outside
  error_file=$TEST_ROOT/env-linked-dir/error
  index=$TEST_ROOT/env-linked-dir/index
  mkdir -p "$outside"
  printf 'WEB=1\n' >"$repo/apps/web/.env.local"

  # Branch "linked" tracks apps/web as a symbolic link to a directory outside
  # the worktree, while the calling worktree has a real apps/web directory.
  link_blob=$(printf '%s' "$outside" | git -C "$repo" hash-object -w --stdin)
  GIT_INDEX_FILE=$index git -C "$repo" read-tree HEAD
  GIT_INDEX_FILE=$index git -C "$repo" update-index --force-remove apps/web/package.json
  GIT_INDEX_FILE=$index git -C "$repo" update-index --add --cacheinfo "120000,$link_blob,apps/web"
  tree=$(GIT_INDEX_FILE=$index git -C "$repo" write-tree)
  commit=$(git -C "$repo" commit-tree -p HEAD -m link-web "$tree")
  git -C "$repo" branch linked "$commit"

  run_worktree "$repo" /dev/null "$error_file" --base "$base" linked || return 1

  [[ -L "$base/linked/apps/web" ]] || return 1
  [[ ! -e "$outside/.env.local" ]] || return 1
  assert_file_contains "$error_file" "warning:" || return 1
  assert_file_contains "$error_file" "apps/web/.env.local" || return 1
  # Git's check-ignore also rejects a path beyond a symbolic link, so only the
  # reason tells that the parent check, not the ignore check, skipped it.
  assert_file_contains "$error_file" "apps/web is a symbolic link"
}

test_lockfiles_choose_frozen_install_commands() {
  local name
  local repo
  local log
  local lockfiles
  local expected

  while IFS='|' read -r name lockfiles expected; do
    repo=$(new_repo "$name")
    log=$TEST_ROOT/$name/herdr.log
    # shellcheck disable=SC2086 # lockfiles is a space-separated list.
    commit_files "$repo" $lockfiles
    FAKE_HERDR_LOG=$log run_worktree "$repo" /dev/null /dev/null --base "$TEST_ROOT/$name/trees" topic || return 1
    assert_file_contains "$log" "pane run test:p1 $expected" || return 1
  done <<'EOF'
lock-pnpm|pnpm-lock.yaml|pnpm install --frozen-lockfile
lock-yarn-berry|yarn.lock .yarnrc.yml|yarn install --immutable
lock-yarn-classic|yarn.lock|yarn install --frozen-lockfile
lock-npm|package-lock.json|npm ci
lock-bun|bun.lock bun.lockb|bun install --frozen-lockfile
EOF
}

test_multiple_package_managers_skip_install() {
  local repo
  local log
  local error_file

  repo=$(new_repo lock-multiple)
  log=$TEST_ROOT/lock-multiple/herdr.log
  error_file=$TEST_ROOT/lock-multiple/error
  commit_files "$repo" pnpm-lock.yaml package-lock.json

  FAKE_HERDR_LOG=$log run_worktree "$repo" /dev/null "$error_file" --base "$TEST_ROOT/lock-multiple/trees" topic || return 1

  ! assert_file_contains "$log" "pane run" || return 1
  assert_file_contains "$error_file" "warning:" || return 1
  assert_file_contains "$error_file" "pnpm-lock.yaml package-lock.json"
}

test_install_is_not_started_without_lockfile_or_with_no_install() {
  local repo
  local log
  local output

  repo=$(new_repo lock-none)
  log=$TEST_ROOT/lock-none/herdr.log
  output=$TEST_ROOT/lock-none/output
  FAKE_HERDR_LOG=$log run_worktree "$repo" "$output" /dev/null --base "$TEST_ROOT/lock-none/trees" topic || return 1
  assert_file_contains "$output" "No lockfile found" || return 1

  repo=$(new_repo lock-no-install)
  commit_files "$repo" pnpm-lock.yaml
  FAKE_HERDR_LOG=$log run_worktree "$repo" /dev/null /dev/null --no-install --base "$TEST_ROOT/lock-no-install/trees" topic || return 1

  ! assert_file_contains "$log" "pane run"
}

test_root_pane_is_found_when_path_has_brace() {
  local repo
  local log

  repo=$(new_repo lock-brace)
  log=$TEST_ROOT/lock-brace/herdr.log
  commit_files "$repo" pnpm-lock.yaml

  FAKE_HERDR_LOG=$log run_worktree "$repo" /dev/null /dev/null --base "$TEST_ROOT/lock-brace/tr}ees" topic || return 1

  assert_file_contains "$log" "pane run test:p1 pnpm install --frozen-lockfile"
}

test_pane_run_failure_keeps_worktree() {
  local repo
  local base
  local error_file

  repo=$(new_repo pane-run-failure)
  base=$TEST_ROOT/pane-run-failure/trees
  error_file=$TEST_ROOT/pane-run-failure/error
  commit_files "$repo" pnpm-lock.yaml

  FAKE_HERDR_PANE_RUN_FAIL=1 run_worktree "$repo" /dev/null "$error_file" --base "$base" topic || return 1

  [[ -d "$base/topic" ]] || return 1
  git -C "$repo" show-ref --verify --quiet refs/heads/topic || return 1
  assert_file_contains "$error_file" "warning:" || return 1
  assert_file_contains "$error_file" "pnpm install --frozen-lockfile"
}

test_missing_base_fails_before_creation() {
  local repo
  local error_file

  repo=$(new_repo missing-base)
  error_file=$TEST_ROOT/missing-base/error

  if (
    cd "$repo" || exit
    env -u PROJECT_WORKTREE_DIR \
      PATH="$FIXTURE_BIN:$ORIGINAL_PATH" \
      HERDR_ENV=1 \
      HERDR_WORKSPACE_ID=w-test \
      "$WORKTREE_COMMAND" topic >/dev/null 2>"$error_file"
  ); then
    return 1
  fi

  assert_file_contains "$error_file" "No worktree base directory specified"
}

test_creation_outside_herdr_fails() {
  local repo
  local base
  local error_file

  repo=$(new_repo outside-herdr)
  base=$TEST_ROOT/outside-herdr/trees
  error_file=$TEST_ROOT/outside-herdr/error

  if (
    cd "$repo" || exit
    env -u HERDR_ENV -u HERDR_WORKSPACE_ID \
      PATH="$FIXTURE_BIN:$ORIGINAL_PATH" \
      "$WORKTREE_COMMAND" --base "$base" topic >/dev/null 2>"$error_file"
  ); then
    return 1
  fi

  [[ ! -e "$base/topic" ]] || return 1
  assert_file_contains "$error_file" "Creation must be run inside a Herdr-managed pane"
}

test_herdr_failure_rolls_back_new_branch() {
  local repo
  local base
  local error_file

  repo=$(new_repo herdr-failure-new)
  base=$TEST_ROOT/herdr-failure-new/trees
  error_file=$TEST_ROOT/herdr-failure-new/error
  mkdir -p "$repo/.claude"
  printf '{"test":true}\n' >"$repo/.claude/settings.local.json"

  if (
    cd "$repo" || exit
    PATH="$FIXTURE_BIN:$ORIGINAL_PATH" \
      HERDR_ENV=1 \
      HERDR_WORKSPACE_ID=w-test \
      FAKE_HERDR_FAIL=1 \
      "$WORKTREE_COMMAND" --base "$base" topic >/dev/null 2>"$error_file"
  ); then
    return 1
  fi

  [[ ! -e "$base/topic" ]] || return 1
  if git -C "$repo" show-ref --verify --quiet refs/heads/topic; then
    return 1
  fi
  assert_file_contains "$error_file" "rolling back the worktree"
}

test_herdr_failure_keeps_existing_branch() {
  local repo
  local base

  repo=$(new_repo herdr-failure-existing)
  base=$TEST_ROOT/herdr-failure-existing/trees
  git -C "$repo" branch existing

  if (
    cd "$repo" || exit
    PATH="$FIXTURE_BIN:$ORIGINAL_PATH" \
      HERDR_ENV=1 \
      HERDR_WORKSPACE_ID=w-test \
      FAKE_HERDR_FAIL=1 \
      "$WORKTREE_COMMAND" --base "$base" existing >/dev/null 2>/dev/null
  ); then
    return 1
  fi

  [[ ! -e "$base/existing" ]] || return 1
  git -C "$repo" show-ref --verify --quiet refs/heads/existing
}

test_herdr_failure_restores_fast_forwarded_branch() {
  local repo
  local base
  local old_tip

  repo=$(new_repo herdr-failure-stale)
  base=$TEST_ROOT/herdr-failure-stale/trees
  git -C "$repo" branch stale
  old_tip=$(git -C "$repo" rev-parse stale)
  git -C "$repo" commit -q --allow-empty -m "advance main"

  if FAKE_HERDR_FAIL=1 run_worktree "$repo" /dev/null /dev/null --base "$base" stale; then
    return 1
  fi

  [[ ! -e "$base/stale" ]] || return 1
  [[ $(git -C "$repo" rev-parse refs/heads/stale) == "$old_tip" ]]
}

test_worktree_add_failure_rolls_back_side_effects() {
  local repo
  local base
  local target

  repo=$(new_repo worktree-add-failure)
  base=$TEST_ROOT/worktree-add-failure/trees
  target=$base/topic
  mkdir -p "$repo/.git/hooks"
  printf '#!/bin/sh\nexit 1\n' >"$repo/.git/hooks/post-checkout"
  chmod +x "$repo/.git/hooks/post-checkout"

  if (
    cd "$repo" || exit
    PATH="$FIXTURE_BIN:$ORIGINAL_PATH" \
      HERDR_ENV=1 \
      HERDR_WORKSPACE_ID=w-test \
      "$WORKTREE_COMMAND" --base "$base" topic >/dev/null 2>/dev/null
  ); then
    return 1
  fi

  [[ ! -e "$target" ]] || return 1
  if git -C "$repo" show-ref --verify --quiet refs/heads/topic; then
    return 1
  fi
  if git -C "$repo" worktree list --porcelain | grep -F "worktree $target" >/dev/null; then
    return 1
  fi
}

test_invalid_invocations() {
  local repo
  local base

  repo=$(new_repo invalid-invocations)
  base=$TEST_ROOT/invalid-invocations/trees

  (
    cd "$repo" || exit
    if env -u PROJECT_WORKTREE_DIR "$WORKTREE_COMMAND" >/dev/null 2>&1; then return 1; fi
    if "$WORKTREE_COMMAND" --release topic >/dev/null 2>&1; then return 1; fi
    if "$WORKTREE_COMMAND" --release --base "$base" >/dev/null 2>&1; then return 1; fi
    if "$WORKTREE_COMMAND" --force topic >/dev/null 2>&1; then return 1; fi
    "$WORKTREE_COMMAND" --release --no-install >/dev/null 2>&1
    [[ $? == 2 ]] || return 1
    if "$WORKTREE_COMMAND" --unknown >/dev/null 2>&1; then return 1; fi
    if "$WORKTREE_COMMAND" -b >/dev/null 2>&1; then return 1; fi
    if "$WORKTREE_COMMAND" one two >/dev/null 2>&1; then return 1; fi
  )
}

test_invalid_name_and_existing_target_fail() {
  local repo
  local base

  repo=$(new_repo invalid-target)
  base=$TEST_ROOT/invalid-target/trees
  mkdir -p "$base/existing"

  (
    cd "$repo" || exit
    if PATH="$FIXTURE_BIN:$ORIGINAL_PATH" HERDR_ENV=1 HERDR_WORKSPACE_ID=w-test \
      "$WORKTREE_COMMAND" --base "$base" '../escape' >/dev/null 2>&1; then return 1; fi
    if PATH="$FIXTURE_BIN:$ORIGINAL_PATH" HERDR_ENV=1 HERDR_WORKSPACE_ID=w-test \
      "$WORKTREE_COMMAND" --base "$base" existing >/dev/null 2>&1; then return 1; fi
  )
}

test_branch_in_other_worktree_fails() {
  local repo
  local base

  repo=$(new_repo duplicate-branch)
  base=$TEST_ROOT/duplicate-branch/trees
  git -C "$repo" branch occupied
  git -C "$repo" worktree add -q "$TEST_ROOT/duplicate-branch/occupied" occupied

  if (
    cd "$repo" || exit
    PATH="$FIXTURE_BIN:$ORIGINAL_PATH" HERDR_ENV=1 HERDR_WORKSPACE_ID=w-test \
      "$WORKTREE_COMMAND" --base "$base" occupied >/dev/null 2>&1
  ); then
    return 1
  fi

  [[ ! -e "$base/occupied" ]]
}

test_release_from_subdirectory_keeps_branch() {
  local repo
  local target
  local output

  repo=$(new_repo release-subdirectory)
  target=$TEST_ROOT/release-subdirectory/topic
  output=$TEST_ROOT/release-subdirectory/output
  git -C "$repo" worktree add -q -b topic "$target"
  mkdir -p "$target/sub/directory"

  (
    cd "$target/sub/directory" || exit
    env -u HERDR_ENV -u HERDR_WORKSPACE_ID "$WORKTREE_COMMAND" -r >"$output"
  )

  [[ ! -e "$target" ]] || return 1
  git -C "$repo" show-ref --verify --quiet refs/heads/topic || return 1
  assert_file_contains "$output" "Removed worktree: $target" || return 1
  assert_file_contains "$output" "Press Control-D to close this tab" || return 1
  assert_file_contains "$output" "cd $repo"
}

test_release_long_option() {
  local repo
  local target

  repo=$(new_repo release-long)
  target=$TEST_ROOT/release-long/topic
  git -C "$repo" worktree add -q -b topic "$target"

  (
    cd "$target" || exit
    "$WORKTREE_COMMAND" --release >/dev/null
  )

  [[ ! -e "$target" ]]
}

test_release_refuses_main_worktree() {
  local repo
  local error_file

  repo=$(new_repo release-main)
  error_file=$TEST_ROOT/release-main/error

  if (
    cd "$repo" || exit
    "$WORKTREE_COMMAND" -r >/dev/null 2>"$error_file"
  ); then
    return 1
  fi

  [[ -d "$repo" ]] || return 1
  assert_file_contains "$error_file" "Refusing to remove the main Git worktree"
}

test_release_force_refuses_main_worktree() {
  local repo

  repo=$(new_repo release-force-main)

  if (
    cd "$repo" || exit
    "$WORKTREE_COMMAND" --release --force >/dev/null 2>/dev/null
  ); then
    return 1
  fi

  [[ -d "$repo" ]]
}

test_release_refuses_dirty_worktree() {
  local repo
  local target
  local error_file

  repo=$(new_repo release-dirty)
  target=$TEST_ROOT/release-dirty/topic
  error_file=$TEST_ROOT/release-dirty/error
  git -C "$repo" worktree add -q -b topic "$target"
  printf 'untracked\n' >"$target/untracked.txt"

  if (
    cd "$target" || exit
    "$WORKTREE_COMMAND" -r >/dev/null 2>"$error_file"
  ); then
    return 1
  fi

  [[ -d "$target" ]] || return 1
  assert_file_contains "$error_file" "Could not remove worktree"
}

test_release_force_removes_dirty_worktree() {
  local repo
  local target

  repo=$(new_repo release-force-dirty)
  target=$TEST_ROOT/release-force-dirty/topic
  printf 'original\n' >"$repo/tracked.txt"
  git -C "$repo" add tracked.txt
  git -C "$repo" commit -q -m add-tracked-file
  git -C "$repo" worktree add -q -b topic "$target"
  printf 'modified\n' >"$target/tracked.txt"
  printf 'untracked\n' >"$target/untracked.txt"

  (
    cd "$target" || exit
    "$WORKTREE_COMMAND" --release --force >/dev/null
  )

  [[ ! -e "$target" ]] || return 1
  git -C "$repo" show-ref --verify --quiet refs/heads/topic
}

test_release_short_force_removes_dirty_worktree() {
  local repo
  local target

  repo=$(new_repo release-short-force-dirty)
  target=$TEST_ROOT/release-short-force-dirty/topic
  git -C "$repo" worktree add -q -b topic "$target"
  printf 'untracked\n' >"$target/untracked.txt"

  (
    cd "$target" || exit
    "$WORKTREE_COMMAND" -r -f >/dev/null
  )

  [[ ! -e "$target" ]]
}

test_release_removes_ignored_files() {
  local repo
  local target

  repo=$(new_repo release-ignored)
  target=$TEST_ROOT/release-ignored/topic
  printf '.env.local\n' >"$repo/.gitignore"
  git -C "$repo" add .gitignore
  git -C "$repo" commit -q -m ignore-local-env
  git -C "$repo" worktree add -q -b topic "$target"
  printf 'ignored local data\n' >"$target/.env.local"

  (
    cd "$target" || exit
    "$WORKTREE_COMMAND" -r >/dev/null
  )

  [[ ! -e "$target" ]]
}

test_release_refuses_unreferenced_detached_head() {
  local repo
  local target
  local error_file

  repo=$(new_repo release-unreferenced-detached)
  target=$TEST_ROOT/release-unreferenced-detached/topic
  error_file=$TEST_ROOT/release-unreferenced-detached/error
  git -C "$repo" worktree add -q --detach "$target"
  git -C "$target" commit -q --allow-empty -m detached-only

  if (
    cd "$target" || exit
    "$WORKTREE_COMMAND" -r >/dev/null 2>"$error_file"
  ); then
    return 1
  fi

  [[ -d "$target" ]] || return 1
  assert_file_contains "$error_file" "detached HEAD is not reachable from any ref"
}

test_release_force_refuses_unreferenced_detached_head() {
  local repo
  local target

  repo=$(new_repo release-force-unreferenced-detached)
  target=$TEST_ROOT/release-force-unreferenced-detached/topic
  git -C "$repo" worktree add -q --detach "$target"
  git -C "$target" commit -q --allow-empty -m detached-only

  if (
    cd "$target" || exit
    "$WORKTREE_COMMAND" --release --force >/dev/null 2>/dev/null
  ); then
    return 1
  fi

  [[ -d "$target" ]]
}

test_release_allows_referenced_detached_head() {
  local repo
  local target

  repo=$(new_repo release-referenced-detached)
  target=$TEST_ROOT/release-referenced-detached/topic
  git -C "$repo" worktree add -q --detach "$target" HEAD

  (
    cd "$target" || exit
    "$WORKTREE_COMMAND" -r >/dev/null
  )

  [[ ! -e "$target" ]]
}

test_release_outside_git_fails() {
  local directory=$TEST_ROOT/not-a-repo
  local error_file=$TEST_ROOT/not-a-repo.error

  mkdir -p "$directory"
  if (
    cd "$directory" || exit
    "$WORKTREE_COMMAND" -r >/dev/null 2>"$error_file"
  ); then
    return 1
  fi

  assert_file_contains "$error_file" "Not inside a Git worktree"
}

printf '1..45\n'
run_test "help describes the command" test_help
run_test "-b creates a nested branch worktree and focused Herdr tab" test_short_base_creates_new_branch_and_tab
run_test "PROJECT_WORKTREE_DIR supplies the base directory" test_environment_base
run_test "--base overrides PROJECT_WORKTREE_DIR" test_option_base_overrides_environment
run_test "an existing local branch is reused" test_existing_branch_is_used
run_test "an existing branch without its own commits is fast-forwarded to HEAD" test_stale_existing_branch_is_fast_forwarded
run_test "an existing branch with its own commits is kept and warned about" test_diverged_existing_branch_is_kept_with_warning
run_test "an existing branch ahead of HEAD is kept without a warning" test_ahead_existing_branch_has_no_warning
run_test "a stacked branch with commits outside the default branch is not fast-forwarded" test_stacked_branch_is_not_fast_forwarded
run_test "a branch with an upstream is not fast-forwarded" test_tracking_branch_is_not_fast_forwarded
run_test "a branch is not fast-forwarded when no default branch exists" test_branch_is_not_fast_forwarded_without_default_branch
run_test "origin/HEAD is used as the default branch" test_origin_head_is_used_as_default_branch
run_test "local Claude, Codex, and Zed project settings are copied" test_local_configs_are_copied
run_test "tracked local configuration is not overwritten" test_tracked_local_config_is_not_overwritten
run_test "ignored env files are copied, including the root .env and subdirectories" test_env_files_are_copied
run_test "a symbolic-link env file is linked again to the same target" test_env_symlink_is_linked_again
run_test "an env file the new worktree does not ignore is skipped" test_env_not_ignored_in_new_worktree_is_skipped
run_test "an env file under a symbolic-link directory is not written outside" test_env_under_symlinked_directory_is_skipped
run_test "each lockfile sends its frozen install command to the root pane" test_lockfiles_choose_frozen_install_commands
run_test "lockfiles of several package managers skip the install" test_multiple_package_managers_skip_install
run_test "no install is sent without a lockfile or with --no-install" test_install_is_not_started_without_lockfile_or_with_no_install
run_test "the root pane is found when the path contains a brace" test_root_pane_is_found_when_path_has_brace
run_test "a failed pane run keeps the worktree and warns" test_pane_run_failure_keeps_worktree
run_test "creation fails when no base directory is configured" test_missing_base_fails_before_creation
run_test "creation fails outside Herdr before changing Git" test_creation_outside_herdr_fails
run_test "Herdr failure rolls back a new branch and worktree" test_herdr_failure_rolls_back_new_branch
run_test "Herdr failure preserves an existing branch" test_herdr_failure_keeps_existing_branch
run_test "Herdr failure restores a fast-forwarded branch" test_herdr_failure_restores_fast_forwarded_branch
run_test "worktree add failure rolls back partial Git side effects" test_worktree_add_failure_rolls_back_side_effects
run_test "invalid command-line combinations are rejected" test_invalid_invocations
run_test "invalid names and existing targets are rejected" test_invalid_name_and_existing_target_fail
run_test "a branch already used by another worktree is rejected" test_branch_in_other_worktree_fails
run_test "a stale branch used by another worktree is rejected without moving it" test_stale_branch_in_other_worktree_is_not_moved
run_test "release works from a subdirectory and keeps the branch" test_release_from_subdirectory_keeps_branch
run_test "--release removes a clean linked worktree" test_release_long_option
run_test "release refuses the main worktree" test_release_refuses_main_worktree
run_test "--force still refuses the main worktree" test_release_force_refuses_main_worktree
run_test "release refuses a dirty worktree" test_release_refuses_dirty_worktree
run_test "--force removes a dirty worktree and keeps its branch" test_release_force_removes_dirty_worktree
run_test "-f removes a dirty worktree in short release mode" test_release_short_force_removes_dirty_worktree
run_test "release removes ignored files with the worktree" test_release_removes_ignored_files
run_test "release refuses an unreferenced detached HEAD" test_release_refuses_unreferenced_detached_head
run_test "--force still refuses an unreferenced detached HEAD" test_release_force_refuses_unreferenced_detached_head
run_test "release allows a detached HEAD reachable from a ref" test_release_allows_referenced_detached_head
run_test "release fails outside a Git worktree" test_release_outside_git_fails

if ((failed > 0)); then
  printf '%d test(s) failed; %d passed.\n' "$failed" "$passed" >&2
  exit 1
fi

printf 'All %d tests passed.\n' "$passed"
