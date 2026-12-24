#!/usr/bin/env bash
set -euo pipefail

test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
script="$test_dir/../container-watch.sh"
cd "$work"
export HOME="$work/home"
export GIT_CONFIG_NOSYSTEM=1
export GIT_CONFIG_GLOBAL=/dev/null
export CONTAINER_WATCH_REPO="$work/missing-self-update.git"
export CW_TEST_DOCKER_LOG="$work/docker.log"
CW_REAL_GIT="$(command -v git)"
CW_TEST_REAL_FIND="$(command -v find)"
export CW_REAL_GIT CW_TEST_REAL_FIND
mkdir -p "$HOME" "$work/bin"
cat > "$work/bin/git" <<'EOF'
#!/usr/bin/env bash
if [[ "${CW_TEST_EXPECT_NO_PROMPT:-}" == 1 && ( "${1:-}" == fetch || "${1:-}" == pull ) && "${GIT_TERMINAL_PROMPT:-}" != 0 ]]; then
  printf 'Git terminal prompts were not disabled\n' >&2
  exit 43
fi
if [[ "${CW_TEST_FAIL_GIT_COMMAND:-}" == "${1:-}" ]]; then
  printf 'Injected git %s failure\n' "$1" >&2
  exit 42
fi
if [[ "${1:-}" == clone && -n "${CW_TEST_GIT_CLONE_LOG:-}" ]]; then
  printf 'git clone %s\n' "$*" >> "$CW_TEST_GIT_CLONE_LOG"
fi
if [[ "${1:-}" == pull && -n "${CW_TEST_ADVANCE_REMOTE:-}" ]]; then
  "$CW_REAL_GIT" -C "$CW_TEST_ADVANCE_REMOTE" push --quiet || exit 1
fi
exec "$CW_REAL_GIT" "$@"
EOF
chmod +x "$work/bin/git"
export PATH="$work/bin:$test_dir/bin:$PATH"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  if [[ -f "$work/output.log" ]]; then
    cat "$work/output.log" >&2
  fi
  exit 1
}

new_fixture() {
  fixture="$work/$1"
  mkdir "$fixture"
  git init --quiet --bare "$fixture/remote.git"
  git clone --quiet "$fixture/remote.git" "$fixture/author" 2>/dev/null
  git -C "$fixture/author" config user.name 'Container Watch Test'
  git -C "$fixture/author" config user.email test@example.invalid
  printf 'initial\n' > "$fixture/author/tracked"
  printf 'ignored\n' > "$fixture/author/.gitignore"
  git -C "$fixture/author" add .
  git -C "$fixture/author" commit --quiet -m initial
  git -C "$fixture/author" push --quiet -u origin HEAD
  git clone --quiet "$fixture/remote.git" "$fixture/target"
  git -C "$fixture/target" config user.name 'Container Watch Test'
  git -C "$fixture/target" config user.email test@example.invalid
}

remote_change() {
  printf 'remote\n' > "$fixture/author/remote-file"
  git -C "$fixture/author" add remote-file
  git -C "$fixture/author" commit --quiet -m remote
  git -C "$fixture/author" push --quiet
}

local_change() {
  printf 'local\n' > "$fixture/target/local-file"
  git -C "$fixture/target" add local-file
  git -C "$fixture/target" commit --quiet -m local
}

run_watch() {
  bash "$script" --force-run --target "$fixture/target" "$@" > "$work/output.log" 2>&1
}

head_commit() {
  git -C "$fixture/target" rev-parse HEAD
}

new_fixture default-no-self-update
cp "$script" "$fixture/author/container-watch.sh"
git -C "$fixture/author" add container-watch.sh
git -C "$fixture/author" commit --quiet -m 'add upstream script'
git -C "$fixture/author" push --quiet
export CW_TEST_GIT_CLONE_LOG="$work/self-update-clones.log"
script_before="$(git hash-object "$script")"
run_watch --quiet --self-update-repo "$fixture/remote.git" || fail 'default run failed'
grep -q 'git clone' "$CW_TEST_GIT_CLONE_LOG" || fail 'default run did not check for script updates'
if grep -q 'A script update is available' "$work/output.log"; then fail 'unchanged script reported an update'; fi
printf '\n# upstream update\n' >> "$fixture/author/container-watch.sh"
git -C "$fixture/author" commit --quiet -am 'update upstream script'
git -C "$fixture/author" push --quiet
run_watch --quiet --self-update-repo "$fixture/remote.git" || fail 'update check failed'
grep -q 'A script update is available; run with --self-update' "$work/output.log" || fail 'available update was not reported'
[[ "$(git hash-object "$script")" == "$script_before" ]] || fail 'update check changed the script'
: > "$CW_TEST_GIT_CLONE_LOG"
run_watch --quiet --dry-run --self-update-repo "$fixture/remote.git" || fail 'dry run update check failed'
[[ ! -s "$CW_TEST_GIT_CLONE_LOG" ]] || fail 'dry run attempted to check for script updates'
cp "$script" "$work/self-update-copy.sh"
bash "$work/self-update-copy.sh" --quiet --force-run --target "$fixture/target" --self-update --self-update-repo "$fixture/remote.git" > "$work/output.log" 2>&1 || fail 'explicit self-update failed'
[[ "$(git hash-object "$work/self-update-copy.sh")" == "$(git hash-object "$fixture/author/container-watch.sh")" ]] || fail 'explicit self-update did not replace the script'
unset CW_TEST_GIT_CLONE_LOG
printf 'PASS: update availability is reported without replacing the script\n'

new_fixture script-in-target
cp "$script" "$fixture/author/container-watch.sh"
git -C "$fixture/author" add container-watch.sh
git -C "$fixture/author" commit --quiet -m 'add script'
git -C "$fixture/author" push --quiet
git -C "$fixture/target" pull --quiet
remote_change
bash "$fixture/target/container-watch.sh" --quiet --force-run --target "$fixture/target" > "$work/output.log" 2>&1 || fail 'unchanged script blocked synchronization'
[[ "$(head_commit)" == "$(git -C "$fixture/author" rev-parse HEAD)" ]] || fail 'unchanged script prevented fast-forward'
printf '\n# upstream change\n' >> "$fixture/author/container-watch.sh"
git -C "$fixture/author" commit --quiet -am 'update script'
git -C "$fixture/author" push --quiet
before="$(head_commit)"
script_before="$(git -C "$fixture/target" hash-object container-watch.sh)"
if bash "$fixture/target/container-watch.sh" --quiet --force-run --target "$fixture/target" > "$work/output.log" 2>&1; then
  fail 'synchronization updated the running script without authorization'
fi
[[ "$(head_commit)" == "$before" ]] || fail 'script protection changed HEAD'
[[ "$(git -C "$fixture/target" hash-object container-watch.sh)" == "$script_before" ]] || fail 'script protection changed the running script'
grep -q 'Git synchronization would update the running script' "$work/output.log" || fail 'script protection was not explained'
local_change
before="$(head_commit)"
if bash "$fixture/target/container-watch.sh" --quiet --force-run --force-reset --target "$fixture/target" > "$work/output.log" 2>&1; then
  fail 'reset updated the running script without authorization'
fi
[[ "$(head_commit)" == "$before" ]] || fail 'script protection allowed reset to change HEAD'
[[ "$(git -C "$fixture/target" hash-object container-watch.sh)" == "$script_before" ]] || fail 'reset changed the running script'
grep -q 'Git synchronization would update the running script' "$work/output.log" || fail 'reset script protection was not explained'
bash "$fixture/target/container-watch.sh" --quiet --force-run --force-reset --self-update --self-update-repo "$fixture/missing.git" --target "$fixture/target" > "$work/output.log" 2>&1 || fail 'explicit self-update did not allow reset'
[[ "$(head_commit)" == "$(git -C "$fixture/author" rev-parse HEAD)" ]] || fail 'explicit self-update did not synchronize HEAD'
[[ "$(git -C "$fixture/target" hash-object container-watch.sh)" != "$script_before" ]] || fail 'explicit self-update did not allow script change'
printf 'PASS: target synchronization preserves the running script by default\n'

new_fixture dry-run-divergence
local_change
remote_change
git -C "$fixture/target" fetch --quiet origin
before="$(head_commit)"
upstream_before="$(git -C "$fixture/target" rev-parse '@{u}')"
status_before="$(git -C "$fixture/target" status --porcelain)"
run_watch --dry-run --force-reset </dev/null || fail 'divergent dry run failed'
[[ "$(head_commit)" == "$before" ]] || fail 'divergent dry run reset HEAD'
[[ "$(git -C "$fixture/target" rev-parse '@{u}')" == "$upstream_before" ]] || fail 'divergent dry run changed upstream'
[[ "$(git -C "$fixture/target" status --porcelain)" == "$status_before" ]] || fail 'divergent dry run changed worktree'
[[ ! -e "$fixture/target/.git/container-watch" ]] || fail 'divergent dry run created state'
grep -q 'would discard 1 local commit' "$work/output.log" || fail 'dry run did not report divergent commit loss'
grep -q 'project actions use the current checkout' "$work/output.log" || fail 'dry run did not explain current checkout limitation'
printf 'PASS: dry run reports divergence without reset or prompting\n'

new_fixture non-origin
git -C "$fixture/target" remote rename origin upstream
git -C "$fixture/target" remote add origin "$fixture/missing.git"
remote_change
branch="$(git -C "$fixture/target" symbolic-ref --short HEAD)"
git -C "$fixture/target" update-ref -d "refs/remotes/upstream/$branch"
export CW_TEST_EXPECT_NO_PROMPT=1
run_watch --quiet || fail 'non-origin upstream did not fast-forward'
unset CW_TEST_EXPECT_NO_PROMPT
[[ "$(head_commit)" == "$(git -C "$fixture/author" rev-parse HEAD)" ]] || fail 'non-origin upstream did not update HEAD'
printf 'PASS: configured non-origin upstream\n'

new_fixture no-upstream
git -C "$fixture/target" branch --unset-upstream
before="$(head_commit)"
if run_watch --quiet --force-reset; then fail 'missing upstream succeeded'; fi
[[ "$(head_commit)" == "$before" ]] || fail 'missing upstream changed HEAD'
grep -q 'No upstream tracking branch' "$work/output.log" || fail 'missing upstream was not explained'
git -C "$fixture/target" checkout --quiet --detach
if run_watch --quiet --force-reset; then fail 'detached HEAD succeeded'; fi
[[ "$(head_commit)" == "$before" ]] || fail 'detached HEAD changed HEAD'
grep -q 'detached HEAD' "$work/output.log" || fail 'detached HEAD was not explained'
printf 'PASS: missing upstream and detached HEAD fail safely\n'

new_fixture ahead
local_change
before="$(head_commit)"
run_watch --quiet --force-reset || fail 'local-only commits should not prevent a normal pull'
[[ "$(head_commit)" == "$before" ]] || fail 'local-only commits were discarded'
printf 'PASS: local-only commits are retained\n'

new_fixture divergence
local_change
remote_change
before="$(head_commit)"
if run_watch --quiet; then fail 'quiet divergence without authorization succeeded'; fi
[[ "$(head_commit)" == "$before" ]] || fail 'quiet divergence changed HEAD'
grep -q 'discards 1 local commit' "$work/output.log" || fail 'divergence did not explain local commit loss'
if printf 'n\n' | run_watch; then fail 'declined reset succeeded'; fi
[[ "$(head_commit)" == "$before" ]] || fail 'declined reset changed HEAD'
if run_watch </dev/null; then fail 'reset without input succeeded'; fi
[[ "$(head_commit)" == "$before" ]] || fail 'missing confirmation changed HEAD'
run_watch --quiet --force-reset || fail 'authorized divergence reset failed'
[[ "$(head_commit)" == "$(git -C "$fixture/author" rev-parse HEAD)" ]] || fail 'reset did not select upstream commit'
[[ ! -e "$fixture/target/local-file" ]] || fail 'reset did not remove local committed file'
printf 'PASS: divergence authorization and reset\n'

new_fixture directory-lock
local_change
remote_change
(cd "$fixture/target" && bash "$script" --quiet --force-reset) > "$work/output.log" 2>&1 || fail 'reset under directory lock failed'
[[ ! -e "$fixture/target/.container-watch.lock" ]] || fail 'directory lock created a lock file'
[[ "$(head_commit)" == "$(git -C "$fixture/author" rev-parse HEAD)" ]] || fail 'checkout lock reset did not select upstream commit'
printf 'PASS: directory lock leaves no file behind\n'

new_fixture hidden-lock-name-is-data
local_change
remote_change
printf 'existing data\n' > "$fixture/target/.container-watch.lock"
before="$(head_commit)"
if run_watch --quiet --force-reset; then fail 'reset with an untracked hidden file succeeded'; fi
[[ "$(head_commit)" == "$before" ]] || fail 'untracked hidden file reset changed HEAD'
[[ "$(<"$fixture/target/.container-watch.lock")" == 'existing data' ]] || fail 'lock-like file data changed'
grep -q 'Worktree contains' "$work/output.log" || fail 'nonempty lock was not reported'

new_fixture nested-lock
mkdir "$fixture/author/project"
printf 'project\n' > "$fixture/author/project/tracked"
git -C "$fixture/author" add project/tracked
git -C "$fixture/author" commit --quiet -m 'add project'
git -C "$fixture/author" push --quiet
git -C "$fixture/target" pull --quiet
local_change
remote_change
printf 'other work\n' > "$fixture/target/other-work"
before="$(head_commit)"
if bash "$script" --quiet --force-reset --target "$fixture/target/project" > "$work/output.log" 2>&1; then
  fail 'nested target reset ignored work outside the target'
fi
[[ "$(head_commit)" == "$before" ]] || fail 'nested target reset changed HEAD with other work present'
grep -q 'Worktree contains' "$work/output.log" || fail 'nested target did not report other work'
rm "$fixture/target/other-work"
bash "$script" --quiet --force-reset --target "$fixture/target/project" > "$work/output.log" 2>&1 || fail 'nested target reset under directory lock failed'
[[ ! -e "$fixture/target/project/.container-watch.lock" ]] || fail 'nested directory lock created a lock file'
[[ "$(head_commit)" == "$(git -C "$fixture/author" rev-parse HEAD)" ]] || fail 'nested target reset did not select upstream commit'
printf 'PASS: nested target lock preserves full worktree checks\n'

new_fixture hidden-lock-name-symlink
local_change
remote_change
printf 'existing data\n' > "$fixture/lock-target"
ln -s "$fixture/lock-target" "$fixture/target/.container-watch.lock"
before="$(head_commit)"
if run_watch --quiet --force-reset; then fail 'reset with a symlink lock succeeded'; fi
[[ "$(head_commit)" == "$before" ]] || fail 'symlink lock reset changed HEAD'
[[ -L "$fixture/target/.container-watch.lock" && "$(<"$fixture/lock-target")" == 'existing data' ]] || fail 'symlink lock changed'
grep -q 'Worktree contains' "$work/output.log" || fail 'symlink lock was not reported'
printf 'PASS: symlink lock prevents reset\n'

new_fixture interactive
local_change
remote_change
printf 'y\n' | run_watch || fail 'confirmed interactive reset failed'
[[ "$(head_commit)" == "$(git -C "$fixture/author" rev-parse HEAD)" ]] || fail 'interactive reset did not select upstream commit'
printf 'PASS: interactive reset confirmation\n'

for dirty in staged unstaged untracked ignored; do
  new_fixture "dirty-$dirty"
  local_change
  remote_change
  case "$dirty" in
    staged) printf 'staged\n' > "$fixture/target/tracked"; git -C "$fixture/target" add tracked ;;
    unstaged) printf 'unstaged\n' > "$fixture/target/tracked" ;;
    untracked) printf 'untracked\n' > "$fixture/target/untracked" ;;
    ignored) printf 'ignored\n' > "$fixture/target/ignored" ;;
  esac
  before="$(head_commit)"
  before_index="$(git -C "$fixture/target" write-tree)"
  touch "$fixture/target/.container-watch.lock"
  before_status="$(git -C "$fixture/target" status --porcelain --untracked-files=all --ignored=matching)"
  if run_watch --quiet --force-reset; then fail "$dirty worktree reset succeeded"; fi
  [[ "$(head_commit)" == "$before" ]] || fail "$dirty worktree changed HEAD"
  [[ "$(git -C "$fixture/target" write-tree)" == "$before_index" ]] || fail "$dirty worktree index changed"
  [[ "$(git -C "$fixture/target" status --porcelain --untracked-files=all --ignored=matching)" == "$before_status" ]] || fail "$dirty worktree status changed"
  grep -q 'Worktree contains' "$work/output.log" || fail "$dirty worktree error was not actionable"
  case "$dirty" in
    staged|unstaged) [[ "$(<"$fixture/target/tracked")" == "$dirty" ]] || fail "$dirty content changed" ;;
    *) [[ "$(<"$fixture/target/$dirty")" == "$dirty" ]] || fail "$dirty content changed" ;;
  esac
done
printf 'PASS: staged, unstaged, untracked, and ignored work are preserved\n'

for flag in assume-unchanged skip-worktree; do
  new_fixture "index-$flag"
  local_change
  remote_change
  git -C "$fixture/target" update-index "--$flag" tracked
  printf 'hidden local change\n' > "$fixture/target/tracked"
  before="$(head_commit)"
  if run_watch --quiet --force-reset; then fail "$flag index entry was reset"; fi
  [[ "$(head_commit)" == "$before" ]] || fail "$flag index entry changed HEAD"
  [[ "$(<"$fixture/target/tracked")" == 'hidden local change' ]] || fail "$flag content changed"
  grep -q 'Index contains assume-unchanged or skip-worktree' "$work/output.log" || fail "$flag error was not actionable"
done
printf 'PASS: hidden index changes are preserved\n'

new_fixture dirty-pull
printf 'remote edit\n' > "$fixture/author/tracked"
git -C "$fixture/author" add tracked
git -C "$fixture/author" commit --quiet -m 'remote edit'
git -C "$fixture/author" push --quiet
printf 'local edit\n' > "$fixture/target/tracked"
before="$(head_commit)"
if run_watch --quiet --force-reset; then fail 'conflicting dirty pull succeeded'; fi
[[ "$(head_commit)" == "$before" ]] || fail 'conflicting dirty pull changed HEAD'
[[ "$(<"$fixture/target/tracked")" == 'local edit' ]] || fail 'conflicting dirty pull discarded local content'
grep -q 'Failed to pull.*no reset was attempted' "$work/output.log" || fail 'conflicting dirty pull was not reported'
printf 'PASS: real dirty-worktree pull failure preserves changes\n'

new_fixture pull-failure
remote_change
before="$(head_commit)"
export CW_TEST_FAIL_GIT_COMMAND=pull
if run_watch --quiet --force-reset; then fail 'injected pull failure succeeded'; fi
unset CW_TEST_FAIL_GIT_COMMAND
[[ "$(head_commit)" == "$before" ]] || fail 'pull failure changed HEAD'
grep -q 'Failed to pull.*no reset was attempted' "$work/output.log" || fail 'pull failure did not report no reset'
printf 'PASS: pull failures never trigger reset\n'

new_fixture fetch-failure
local_change
remote_change
before="$(head_commit)"
export CW_TEST_FAIL_GIT_COMMAND=fetch
if run_watch --quiet --force-reset; then fail 'injected fetch failure succeeded'; fi
unset CW_TEST_FAIL_GIT_COMMAND
[[ "$(head_commit)" == "$before" ]] || fail 'fetch failure changed HEAD'
grep -q 'Failed to fetch.*no reset was attempted' "$work/output.log" || fail 'fetch failure did not report no reset'
printf 'PASS: fetch failures never trigger reset\n'

new_fixture reset-failure
local_change
remote_change
before="$(head_commit)"
export CW_TEST_FAIL_GIT_COMMAND=reset
if run_watch --quiet --force-reset; then fail 'injected reset failure succeeded'; fi
unset CW_TEST_FAIL_GIT_COMMAND
[[ "$(head_commit)" == "$before" ]] || fail 'injected reset failure changed HEAD'
grep -q 'Reset to .* failed' "$work/output.log" || fail 'reset failure was not reported'
printf 'PASS: reset failures are reported\n'

new_fixture unrelated
git -C "$fixture/author" checkout --quiet --orphan unrelated
git -C "$fixture/author" rm --quiet -rf .
printf 'unrelated\n' > "$fixture/author/unrelated"
git -C "$fixture/author" add unrelated
git -C "$fixture/author" commit --quiet -m unrelated
branch="$(git -C "$fixture/target" symbolic-ref --short HEAD)"
git -C "$fixture/author" push --quiet --force origin "HEAD:refs/heads/$branch"
before="$(head_commit)"
if run_watch --quiet --force-reset; then fail 'unrelated histories were reset'; fi
[[ "$(head_commit)" == "$before" ]] || fail 'unrelated histories changed HEAD'
grep -q 'no common ancestor' "$work/output.log" || fail 'unrelated histories were not explained'
printf 'PASS: unrelated histories never trigger reset\n'

new_fixture commit-step
printf 'one\n' > "$fixture/author/one"
git -C "$fixture/author" add one
git -C "$fixture/author" commit --quiet -m one
git -C "$fixture/author" push --quiet
printf 'two\n' > "$fixture/author/two"
git -C "$fixture/author" add two
git -C "$fixture/author" commit --quiet -m two
git -C "$fixture/author" push --quiet
initial="$(git -C "$fixture/target" rev-parse HEAD)"
middle_commit="$(git -C "$fixture/author" rev-parse HEAD~1)"
remote_commit="$(git -C "$fixture/author" rev-parse HEAD)"
export CW_TEST_ADVANCE_REMOTE="$fixture/author"
run_watch --quiet --commit-step 1 || fail 'commit-step run failed'
unset CW_TEST_ADVANCE_REMOTE
[[ "$(head_commit)" == "$remote_commit" ]] || fail 'commit-step did not reach the upstream commit'
[[ "$(head_commit)" != "$initial" ]] || fail 'commit-step did not advance the checkout'
if git -C "$fixture/target" merge-base --is-ancestor "$middle_commit" HEAD; then
  :
else
  fail 'commit-step did not include both commits'
fi
printf 'PASS: commit-step advances upstream commits incrementally\n'