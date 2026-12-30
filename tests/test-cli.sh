#!/usr/bin/env bash
set -euo pipefail

test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
script="$test_dir/../container-watch.sh"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

expect_failure() {
  set +e
  OUTPUT="$("$@" 2>&1)"
  STATUS=$?
  set -e
  [[ "$STATUS" -ne 0 ]]
}

"$script" --help >/dev/null 2>&1 || fail '--help returned an error'
"$script" --version | grep -q 'container-watch.sh v' || fail '--version did not report the version'

if "$script" --definitely-invalid >/dev/null 2>&1; then fail 'unknown argument succeeded'; fi
expect_failure "$script" --definitely-invalid
grep -q 'Unknown argument' <<< "$OUTPUT" || fail 'unknown argument was not reported'

expect_usage_error() {
  local status=0
  "$script" "$@" >"$work/stdout" 2>"$work/stderr" || status=$?
  [[ "$status" -eq 2 ]] || fail "expected usage status 2 for $*: got $status"
  [[ ! -s "$work/stdout" ]] || fail "usage error wrote to stdout for $*"
  grep -q 'Try --help for usage' "$work/stderr" || fail "missing help hint for $*"
}

expect_usage_error --definitely-invalid
grep -q 'Unknown argument: --definitely-invalid' "$work/stderr" || fail 'unknown argument was not written to stderr'

for option in --depth --commit-step --health-timeout --health-interval --target --self-update-repo --self-update-ref --exclude-dir --ignore-images --ignore-project --include-project; do
  expect_failure "$script" "$option"
  expect_usage_error "$option"
  case "$option" in
    --include-project) grep -q 'Missing project' <<< "$OUTPUT" || fail "missing value was not reported for $option" ;;
    --ignore-project) grep -q 'Missing project' <<< "$OUTPUT" || fail "missing value was not reported for $option" ;;
    --ignore-images) grep -q 'Missing image' <<< "$OUTPUT" || fail "missing value was not reported for $option" ;;
    --exclude-dir) grep -q 'Expected a directory name pattern' <<< "$OUTPUT" || fail "missing value was not reported for $option" ;;
    --target) grep -q 'Missing target directory' <<< "$OUTPUT" || fail "missing value was not reported for $option" ;;
    --self-update-repo) grep -q 'Missing repository' <<< "$OUTPUT" || fail "missing value was not reported for $option" ;;
    --self-update-ref) grep -q 'Missing ref' <<< "$OUTPUT" || fail "missing value was not reported for $option" ;;
    --commit-step) grep -q 'Commit step' <<< "$OUTPUT" || fail "missing value was not reported for $option" ;;
    --health-timeout) grep -q 'Health timeout' <<< "$OUTPUT" || fail "missing value was not reported for $option" ;;
    --health-interval) grep -q 'Health interval' <<< "$OUTPUT" || fail "missing value was not reported for $option" ;;
    *) grep -q 'Missing depth' <<< "$OUTPUT" || fail "missing value was not reported for $option" ;;
  esac
done

for option in --ignore-images --ignore-project --include-project; do
  expect_usage_error "$option" ''
  expect_usage_error "$option" --dry-run
  expect_usage_error "$option" first second
  grep -q 'Unknown argument: second' "$work/stderr" || fail "extra value was not rejected for $option"
done

for value in -1 abc 1.5; do
  expect_failure "$script" --depth "$value"
  expect_usage_error --depth "$value"
  if [[ "$value" == -1 ]]; then
    grep -q 'Missing depth' <<< "$OUTPUT" || fail "invalid depth was not reported: $value"
  else
    grep -q 'Depth must' <<< "$OUTPUT" || fail "invalid depth was not reported: $value"
  fi
  expect_failure "$script" --health-timeout "$value"
  expect_usage_error --health-timeout "$value"
  grep -q 'Health timeout' <<< "$OUTPUT" || fail "invalid health timeout was not reported: $value"
done

for value in 0 -1 abc 1.5; do
  expect_failure "$script" --health-interval "$value"
  expect_usage_error --health-interval "$value"
  grep -q 'Health interval' <<< "$OUTPUT" || fail "invalid health interval was not reported: $value"
done

for value in -1 abc 1234567; do
  expect_failure "$script" --commit-step "$value"
  expect_usage_error --commit-step "$value"
  grep -q 'Commit step' <<< "$OUTPUT" || fail "invalid commit step was not reported: $value"
done

mkdir "$work/bin"
cat > "$work/bin/docker" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$work/bin/docker"

for dependency in git docker flock jq; do
  mkdir -p "$work/${dependency}-missing"
  case "$dependency" in
    git) ln -s "$(command -v docker)" "$work/${dependency}-missing/docker"; ln -s "$(command -v flock)" "$work/${dependency}-missing/flock"; ln -s "$(command -v jq)" "$work/${dependency}-missing/jq" ;;
    docker) ln -s "$(command -v git)" "$work/${dependency}-missing/git"; ln -s "$(command -v flock)" "$work/${dependency}-missing/flock"; ln -s "$(command -v jq)" "$work/${dependency}-missing/jq" ;;
    flock) ln -s "$(command -v git)" "$work/${dependency}-missing/git"; ln -s "$(command -v docker)" "$work/${dependency}-missing/docker"; ln -s "$(command -v jq)" "$work/${dependency}-missing/jq" ;;
    jq) ln -s "$(command -v git)" "$work/${dependency}-missing/git"; ln -s "$(command -v docker)" "$work/${dependency}-missing/docker"; ln -s "$(command -v flock)" "$work/${dependency}-missing/flock" ;;
  esac
  expect_failure env PATH="$work/${dependency}-missing" /bin/bash "$script" --target "$work"
  grep -q "Missing dependency: $dependency" <<< "$OUTPUT" || fail "missing dependency was not reported: $dependency"
done

mkdir "$work/compose-missing" "$work/compose-missing/bin"
cat > "$work/compose-missing/bin/docker" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
for command_name in git flock jq; do
  ln -s "$(command -v "$command_name")" "$work/compose-missing/bin/$command_name"
done
chmod +x "$work/compose-missing/bin/docker"
expect_failure env PATH="$work/compose-missing/bin" /bin/bash "$script" --target "$work"
grep -q 'Docker Compose plugin not available' <<< "$OUTPUT" || fail 'missing Docker Compose plugin was not reported'

printf 'PASS: CLI validation and dependency preflight\n'
