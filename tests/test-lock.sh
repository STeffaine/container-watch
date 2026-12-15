#!/usr/bin/env bash
set -euo pipefail

test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d /tmp/container-watch-lock-test.XXXXXXXX)"
holder_pid=''
cleanup() {
  if [[ -n "$holder_pid" ]]; then
    kill "$holder_pid" 2>/dev/null || true
    wait "$holder_pid" 2>/dev/null || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

script="$test_dir/../container-watch.sh"
mkdir "$work/bin" "$work/home" "$work/other"
export HOME="$work/home" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export CONTAINER_WATCH_REPO="$work/missing-self-update.git"
export CW_TEST_DOCKER_LOG="$work/docker.log"
CW_REAL_GIT="$(command -v git)"
CW_TEST_REAL_FIND="$(command -v find)"
export CW_REAL_GIT CW_TEST_REAL_FIND
cat > "$work/bin/git" <<'EOF'
#!/usr/bin/env bash
if [[ "${1:-}" == symbolic-ref && "${CW_TEST_HOLD_LOCK:-}" == 1 ]]; then
  printf 'ready\n' >&8
  read -r -t 30 <&9 || exit 1
fi
if [[ "${1:-}" == symbolic-ref && "${CW_TEST_FAIL_GIT:-}" == 1 ]]; then
  exit 1
fi
exec "$CW_REAL_GIT" "$@"
EOF
chmod +x "$work/bin/git"
export PATH="$work/bin:$test_dir/bin:$PATH"

git init --quiet --bare "$work/origin.git"
git clone --quiet "$work/origin.git" "$work/author" 2>/dev/null
git -C "$work/author" config user.name 'Container Watch Test'
git -C "$work/author" config user.email test@example.invalid
printf 'initial\n' > "$work/author/tracked"
git -C "$work/author" add tracked
git -C "$work/author" commit --quiet -m initial
git -C "$work/author" push --quiet -u origin HEAD
git clone --quiet "$work/origin.git" "$work/target-one"
git clone --quiet "$work/origin.git" "$work/target-two"

cd "$work"
mkfifo "$work/started" "$work/release"
exec 8<>"$work/started" 9<>"$work/release"
CW_TEST_HOLD_LOCK=1 bash "$script" --quiet --target "$work/target-one" > "$work/holder.log" 2>&1 &
holder_pid=$!
read -r -t 15 <&8 || fail 'first run did not reach Git while holding the lock'
[[ ! -e "$work/target-one/.container-watch.lock" ]] || fail 'lock file was created in the target directory'
[[ ! -e "$work/container-watch.lock" ]] || fail 'lock file was created in the invocation directory'
if (cd "$work/other" && bash "$script" --quiet --target "$work/target-one") > "$work/blocked.log" 2>&1; then
  fail 'a concurrent run on the same target acquired the lock'
fi
grep -q 'Another instance is already running' "$work/blocked.log" || fail 'concurrent run did not report the lock'
if (cd "$work/target-one" && bash "$script" --quiet) > "$work/default-blocked.log" 2>&1; then
  fail 'a run using the default target acquired the held lock'
fi
grep -q 'Another instance is already running' "$work/default-blocked.log" || fail 'default target did not use the same lock'
bash "$script" --quiet --target "$work/target-two" > "$work/other.log" 2>&1 || fail 'a different target could not acquire its own lock'
[[ ! -e "$work/target-two/.container-watch.lock" ]] || fail 'lock file was created in the other target directory'
CW_TEST_HOLD_LOCK=0 bash "$script" --quiet --force-run --target "$work/target-one" > "$work/force.log" 2>&1 || fail 'force-run did not bypass the held lock'
grep -q 'Bypassing lock' "$work/force.log" || fail 'force-run did not report the bypass'
[[ ! -e "$work/target-one/.container-watch.lock" ]] || fail 'force-run created a lock file'
if bash "$script" --quiet --target "$work/target-one" > "$work/still-blocked.log" 2>&1; then
  fail 'force-run released the first run lock'
fi
grep -q 'Another instance is already running' "$work/still-blocked.log" || fail 'lock was not retained after force-run'
printf 'release\n' >&9
wait "$holder_pid" || fail 'first run failed after releasing the test barrier'
holder_pid=''
bash "$script" --quiet --target "$work/target-one" > "$work/after.log" 2>&1 || fail 'lock was not released after success'
[[ ! -e "$work/target-one/.container-watch.lock" ]] || fail 'lock file remained after success'
printf 'PASS: concurrent targets, force-run, and release after success\n'

if CW_TEST_FAIL_GIT=1 bash "$script" --quiet --target "$work/target-one" > "$work/failure.log" 2>&1; then
  fail 'injected Git failure succeeded'
fi
grep -q 'detached HEAD' "$work/failure.log" || fail 'injected failure did not occur after locking'
bash "$script" --quiet --target "$work/target-one" > "$work/retry.log" 2>&1 || fail 'lock was not released after failure'
[[ ! -e "$work/target-one/.container-watch.lock" ]] || fail 'lock file remained after failure'
printf 'PASS: lock release after failure\n'

printf 'preserve this file\n' > "$work/lock-target"
ln -s "$work/lock-target" "$work/target-one/.container-watch.lock"
bash "$script" --quiet --target "$work/target-one" > "$work/symlink.log" 2>&1 || fail 'run with existing lock symlink failed'
[[ "$(<"$work/lock-target")" == 'preserve this file' ]] || fail 'run changed the existing symlink target'
bash "$script" --quiet --force-run --target "$work/target-one" > "$work/symlink-force.log" 2>&1 || fail 'force-run with existing lock symlink failed'
[[ "$(<"$work/lock-target")" == 'preserve this file' ]] || fail 'force-run truncated the existing symlink target'
[[ -L "$work/target-one/.container-watch.lock" ]] || fail 'pre-existing hidden lock-like file was removed'
printf 'PASS: pre-existing lock-like files are left untouched\n'