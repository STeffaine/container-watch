#!/usr/bin/env bash
set -euo pipefail

test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
script="$test_dir/../container-watch.sh"
cd "$work"
CW_TEST_REAL_FIND="$(command -v find)"
export CW_TEST_REAL_FIND
export PATH="$test_dir/bin:$PATH"
export CW_TEST_DOCKER_LOG="$work/docker.log"
export CW_TEST_FAIL_UP_FILE="$work/fail-up"
export CW_TEST_FAIL_HEALTH_FILE="$work/fail-health"
export CW_TEST_NO_RUNNING_FILE="$work/no-running"
export CW_TEST_STOP_ON_FAILURE_FILE="$work/stop-on-failure"
export CW_TEST_FAIL_FIND_FILE="$work/fail-find"
export CW_TEST_FAIL_PS_FILE="$work/fail-ps"
export CW_TEST_FAIL_PS_COUNT_FILE="$work/fail-ps-count"
export CW_TEST_FAIL_IMAGE_INSPECT_FILE="$work/fail-image-inspect"
export CW_TEST_FAIL_PULL_FILE="$work/fail-pull"
export CW_TEST_FAIL_PRUNE_FILE="$work/fail-prune"
export CW_TEST_REPLICAS=1
export CW_TEST_STARTING_ONCE_FILE="$work/starting-once"
export GIT_CONFIG_NOSYSTEM=1
export HOME="$work/home"
export CONTAINER_WATCH_REPO="$work/missing-self-update.git"
mkdir "$HOME"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

new_fixture() {
  local name="$1"
  local fixture="$work/$name"
  mkdir "$fixture"
  git init --quiet --bare "$fixture/origin.git"
  git clone --quiet "$fixture/origin.git" "$fixture/author" 2>/dev/null
  git -C "$fixture/author" config user.name 'Container Watch Test'
  git -C "$fixture/author" config user.email test@example.invalid
  mkdir "$fixture/author/project" "$fixture/author/other"
  printf 'services:\n  app:\n    image: example:one\n  stopped:\n    image: example:one\n' > "$fixture/author/project/compose.yml"
  printf 'services:\n  app:\n    image: example:one\n' > "$fixture/author/other/compose.yml"
  git -C "$fixture/author" add .
  git -C "$fixture/author" commit --quiet -m initial
  git -C "$fixture/author" push --quiet -u origin HEAD
  git clone --quiet "$fixture/origin.git" "$fixture/target"
}

push_change() {
  local fixture="$1"
  printf 'services:\n  app:\n    image: example:two\n  stopped:\n    image: example:one\n' > "$fixture/author/project/compose.yml"
  git -C "$fixture/author" add .
  git -C "$fixture/author" commit --quiet -m update
  git -C "$fixture/author" push --quiet
}

run_watch() {
  local target="${2:-$1/target}"
  local health_timeout="${CW_TEST_HEALTH_TIMEOUT:-0}"
  bash "$script" --quiet --force-run --health-timeout "$health_timeout" --health-interval 1 --target "$target" > "$1/output.log" 2>&1
}

run_image_check() {
  local fixture="$1"
  local answer="$2"
  shift 2
  printf '%s\n' "$answer" | bash "$script" --force-run --target "$fixture/target" --check-images --ignore-project other "$@" > "$fixture/image-check.log" 2>&1
}

up_count() {
  grep -Ec $'\tcompose (.* )?up (-d|--no-deps)' "$CW_TEST_DOCKER_LOG" || true
}

new_fixture "wrapper ' tests"
wrapper_fixture="$work/wrapper ' tests"
export CW_TEST_WRAPPER_LOG="$wrapper_fixture/wrappers.log"
export CW_TEST_ENV_LOG="$wrapper_fixture/environment.log"
for wrapper_project in project other; do
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'set -euo pipefail' \
    "export CW_TEST_INJECTED=\"\${PWD##*/}-secret\"" \
    "printf '%s\t%s\t' \"\$PWD\" \"\$CW_TEST_INJECTED\" >> \"\$CW_TEST_WRAPPER_LOG\"" \
    "printf '%q ' \"\$@\" >> \"\$CW_TEST_WRAPPER_LOG\"" \
    "printf '\n' >> \"\$CW_TEST_WRAPPER_LOG\"" \
    "if [[ \"\${CW_TEST_FAIL_WRAPPER:-}\" == \"\$CW_TEST_INJECTED\" ]]; then printf 'injected wrapper failure\n' >&2; exit 1; fi" \
    "if [[ \"\$CW_TEST_INJECTED\" == project-secret && \" \$* \" == *\" \${CW_TEST_FAIL_WRAPPER_OPERATION:-never-match} \"* ]]; then exit 1; fi" \
    'exec docker compose "$@"' > "$wrapper_fixture/target/$wrapper_project/.container-watch-compose"
  chmod +x "$wrapper_fixture/target/$wrapper_project/.container-watch-compose"
done
printf 'services:\n  app:\n    environment:\n      TEST: value\n' > "$wrapper_fixture/target/project/compose.override.yml"
printf '%s\n' 'CW_COMPOSE_DOWN_OPTIONS="--timeout 3"' 'CW_COMPOSE_UP_OPTIONS="--timeout '\''30 seconds'\''"' > "$wrapper_fixture/target/project/.env"
run_watch "$wrapper_fixture" || fail 'default execution with wrappers present failed'
[[ ! -e "$CW_TEST_WRAPPER_LOG" ]] || fail 'wrapper executed without opt-in'
: > "$CW_TEST_ENV_LOG"
bash "$script" --enable-compose-wrappers --quiet --force-run --force-all --health-timeout 0 --target "$wrapper_fixture/target" > "$wrapper_fixture/output.log" 2>&1 || fail 'wrapper deployment failed'
grep -Fq "$wrapper_fixture/target/project"$'\tproject-secret\t' "$CW_TEST_WRAPPER_LOG" || fail 'project wrapper did not run in its project directory'
grep -Fq "$wrapper_fixture/target/other"$'\tother-secret\t' "$CW_TEST_WRAPPER_LOG" || fail 'other project wrapper did not run independently'
grep -Fq "$wrapper_fixture/target/project"$'\tproject-secret' "$CW_TEST_ENV_LOG" || fail 'project wrapper did not inject its environment into Docker'
grep -Fq "$wrapper_fixture/target/other"$'\tother-secret' "$CW_TEST_ENV_LOG" || fail 'other wrapper did not inject its environment into Docker'
for wrapper_command in config ps pull down up; do
  grep -E "project-secret.* $wrapper_command( |$)" "$CW_TEST_WRAPPER_LOG" >/dev/null || fail "$wrapper_command did not use the project wrapper"
done
grep -Fq 'compose.override.yml' "$CW_TEST_WRAPPER_LOG" || fail 'wrapper did not receive the override file'
grep -Fq '30\ seconds' "$CW_TEST_WRAPPER_LOG" || fail 'wrapper did not preserve an argument containing spaces'
for wrapper_operation in pull down up; do
  export CW_TEST_FAIL_WRAPPER_OPERATION="$wrapper_operation"
  if bash "$script" --enable-compose-wrappers --quiet --force-run --force-all --health-timeout 0 --target "$wrapper_fixture/target" > "$wrapper_fixture/output.log" 2>&1; then fail "failed wrapper $wrapper_operation returned success"; fi
done
unset CW_TEST_FAIL_WRAPPER_OPERATION
export CW_TEST_FAIL_WRAPPER=project-secret
if bash "$script" --enable-compose-wrappers --dry-run --target "$wrapper_fixture/target" > "$wrapper_fixture/output.log" 2>&1; then fail 'failing wrapper returned success'; fi
grep -q 'injected wrapper failure' "$wrapper_fixture/output.log" || fail 'wrapper failure was not reported'
export CW_TEST_STOPPED_PROJECT=project
: > "$CW_TEST_WRAPPER_LOG"
bash "$script" --enable-compose-wrappers --quiet --force-run --force-all --check-images --health-timeout 0 --target "$wrapper_fixture/target" > "$wrapper_fixture/output.log" 2>&1 || fail 'stopped project wrapper blocked deployment'
if grep -Fq 'project-secret' "$CW_TEST_WRAPPER_LOG"; then fail 'stopped project wrapper was executed'; fi
grep -Fq 'other-secret' "$CW_TEST_WRAPPER_LOG" || fail 'running project wrapper was not executed'
grep -Fq 'Skipping project project (no running containers' "$wrapper_fixture/output.log" || fail 'stopped project was not reported'
: > "$CW_TEST_WRAPPER_LOG"
bash "$script" --enable-compose-wrappers --dry-run --force-all --check-images --target "$wrapper_fixture/target" > "$wrapper_fixture/output.log" 2>&1 || fail 'stopped wrapper blocked dry run'
if grep -Fq 'project-secret' "$CW_TEST_WRAPPER_LOG"; then fail 'dry run executed the stopped wrapper'; fi
: > "$CW_TEST_DOCKER_LOG"
bash "$script" --dry-run --force-all --check-images --target "$wrapper_fixture/target" > "$wrapper_fixture/output.log" 2>&1 || fail 'stopped unwrapped project blocked dry run'
if grep -Fq '/project/compose' "$CW_TEST_DOCKER_LOG"; then fail 'stopped unwrapped project was inspected through Compose'; fi
export CW_TEST_FAIL_DOCKER_PS=true
if bash "$script" --enable-compose-wrappers --dry-run --target "$wrapper_fixture/target" > "$wrapper_fixture/output.log" 2>&1; then fail 'Docker lookup failure skipped stopped project'; fi
unset CW_TEST_FAIL_DOCKER_PS
export CW_TEST_MISSING_LABELS=true
if bash "$script" --enable-compose-wrappers --dry-run --target "$wrapper_fixture/target" > "$wrapper_fixture/output.log" 2>&1; then fail 'missing running-container labels returned success'; fi
grep -q 'Unable to identify a running Compose container' "$wrapper_fixture/output.log" || fail 'missing running-container labels were not reported'
export CW_TEST_MISSING_LABELS=after
if bash "$script" --enable-compose-wrappers --dry-run --target "$wrapper_fixture/target" > "$wrapper_fixture/output.log" 2>&1; then fail 'missing labels after valid containers returned success'; fi
unset CW_TEST_MISSING_LABELS
unset CW_TEST_STOPPED_PROJECT
for wrapper_filter in --include-project --ignore-project; do
  if [[ "$wrapper_filter" == --include-project ]]; then wrapper_filter_project=other; else wrapper_filter_project=project; fi
  : > "$CW_TEST_WRAPPER_LOG"
  bash "$script" --enable-compose-wrappers --quiet --force-run --force-all --check-images --health-timeout 0 --target "$wrapper_fixture/target" "$wrapper_filter" "$wrapper_filter_project" > "$wrapper_fixture/output.log" 2>&1 || fail "$wrapper_filter ran the excluded failing wrapper"
  if grep -Fq 'project-secret' "$CW_TEST_WRAPPER_LOG"; then fail "$wrapper_filter executed the excluded wrapper"; fi
  grep -Fq 'other-secret' "$CW_TEST_WRAPPER_LOG" || fail "$wrapper_filter did not execute the included wrapper"
  grep -Fq 'Cannot check Compose name collisions involving excluded project project' "$wrapper_fixture/output.log" || fail 'excluded wrapper collision warning was not reported'
done
: > "$CW_TEST_WRAPPER_LOG"
bash "$script" --enable-compose-wrappers --dry-run --target "$wrapper_fixture/target" --include-project other > "$wrapper_fixture/output.log" 2>&1 || fail 'dry run executed the excluded failing wrapper'
if grep -Fq 'project-secret' "$CW_TEST_WRAPPER_LOG"; then fail 'dry run executed the excluded wrapper'; fi
unset CW_TEST_FAIL_WRAPPER
chmod -x "$wrapper_fixture/target/project/.container-watch-compose"
if bash "$script" --enable-compose-wrappers --dry-run --target "$wrapper_fixture/target" > "$wrapper_fixture/output.log" 2>&1; then fail 'non-executable wrapper returned success'; fi
grep -q 'Compose wrapper is not an executable file' "$wrapper_fixture/output.log" || fail 'non-executable wrapper was not reported'
bash "$script" --enable-compose-wrappers --dry-run --target "$wrapper_fixture/target" --ignore-project project > "$wrapper_fixture/output.log" 2>&1 || fail 'excluded non-executable wrapper blocked dry run'
rm "$wrapper_fixture/target/other/.container-watch-compose"
mkdir "$wrapper_fixture/bin"
printf '%s\n' '#!/usr/bin/env bash' 'export CW_TEST_INJECTED=sops-secret' "exec sh -c \"\$3\"" > "$wrapper_fixture/bin/sops"
chmod +x "$wrapper_fixture/bin/sops"
printf '%s\n' \
  '#!/usr/bin/env bash' \
  'set -euo pipefail' \
  "$(awk '/^A SOPS wrapper using/{capture=1; next} capture && /^\x60\x60\x60bash$/{in_code=1; next} in_code && /^\x60\x60\x60$/{exit} in_code && NR {print}' "$test_dir/../README.md" | tail -n +3)" > "$wrapper_fixture/target/project/.container-watch-compose"
chmod +x "$wrapper_fixture/target/project/.container-watch-compose"
printf '%s\n' "CW_COMPOSE_UP_OPTIONS=\"--timeout '30 seconds;\$(false)'\"" > "$wrapper_fixture/target/project/.env"
: > "$CW_TEST_ENV_LOG"
export CW_TEST_DOCKER_ARGS_LOG="$wrapper_fixture/docker-args.log"
PATH="$wrapper_fixture/bin:$PATH" bash "$script" --enable-compose-wrappers --quiet --force-run --force-all --health-timeout 0 --target "$wrapper_fixture/target" > "$wrapper_fixture/output.log" 2>&1 || fail 'SOPS example wrapper failed to preserve arguments'
grep -Fq "$(printf '%q' "30 seconds;\$(false)")" "$CW_TEST_DOCKER_ARGS_LOG" || fail 'SOPS example changed or executed an argument'
grep -Fq "$wrapper_fixture/target/project"$'\tsops-secret' "$CW_TEST_ENV_LOG" || fail 'SOPS example did not inject the environment'
grep -Fq "$wrapper_fixture/target/other"$'\t' "$CW_TEST_ENV_LOG" || fail 'project without a wrapper did not use Docker directly'
unset CW_TEST_WRAPPER_LOG CW_TEST_ENV_LOG CW_TEST_DOCKER_ARGS_LOG
printf 'PASS: per-project Compose wrappers require opt-in and preserve environment, arguments, and failures\n'

new_fixture "inline ' wrapper"
inline_fixture="$work/inline ' wrapper"
export CW_TEST_ENV_LOG="$inline_fixture/environment.log"
export CW_TEST_DOCKER_ARGS_LOG="$inline_fixture/arguments.log"
inline_command='export CW_TEST_INJECTED=inline-secret; exec docker compose "$@"'
printf '\nx-container-watch:\n  wrapper: '\''%s'\''\n' "$inline_command" >> "$inline_fixture/target/project/compose.yml"
jq -n --arg wrapper "$inline_command" '{"x-container-watch": {wrapper: $wrapper}}' > "$inline_fixture/target/project/.cw-test-bootstrap.json"
printf 'services:\n  app:\n    environment:\n      TEST: value\n' > "$inline_fixture/target/project/compose.override.yml"
printf '%s\n' "CW_COMPOSE_UP_OPTIONS=\"--timeout '30 seconds'\"" > "$inline_fixture/target/project/.env"
printf '#!/usr/bin/env bash\nexit 42\n' > "$inline_fixture/target/project/.container-watch-compose"
chmod +x "$inline_fixture/target/project/.container-watch-compose"
run_watch "$inline_fixture" || fail 'inline wrapper ran without opt-in'
if grep -Fq 'inline-secret' "$CW_TEST_ENV_LOG"; then fail 'inline wrapper ran without opt-in'; fi
: > "$CW_TEST_ENV_LOG"
: > "$CW_TEST_DOCKER_ARGS_LOG"
bash "$script" --enable-compose-wrappers --quiet --force-run --force-all --health-timeout 0 --target "$inline_fixture/target" > "$inline_fixture/output.log" 2>&1 || fail 'inline wrapper deployment failed'
grep -Fq "$inline_fixture/target/project"$'\tinline-secret' "$CW_TEST_ENV_LOG" || fail 'inline wrapper did not inject its environment in the project directory'
grep -Fq "$inline_fixture/target/other"$'\t' "$CW_TEST_ENV_LOG" || fail 'inline wrapper affected another project'
for inline_operation in config ps pull up; do
  grep -E " $inline_operation( |$)" "$CW_TEST_DOCKER_ARGS_LOG" >/dev/null || fail "inline wrapper did not run $inline_operation"
done
grep -Fq 'compose.override.yml' "$CW_TEST_DOCKER_ARGS_LOG" || fail 'inline wrapper did not receive the override'
grep -Fq '30\ seconds' "$CW_TEST_DOCKER_ARGS_LOG" || fail 'inline wrapper did not preserve arguments'
export CW_TEST_STOPPED_PROJECT=project
: > "$CW_TEST_ENV_LOG"
bash "$script" --enable-compose-wrappers --dry-run --target "$inline_fixture/target" > "$inline_fixture/output.log" 2>&1 || fail 'stopped inline wrapper blocked dry run'
if grep -Fq 'inline-secret' "$CW_TEST_ENV_LOG"; then fail 'stopped inline wrapper was executed'; fi
unset CW_TEST_STOPPED_PROJECT
bash "$script" --enable-compose-wrappers --dry-run --target "$inline_fixture/target" --ignore-project project > "$inline_fixture/output.log" 2>&1 || fail 'excluded inline wrapper blocked dry run'
for invalid_settings in '{"x-container-watch":[]}' '{"x-container-watch":{"wrapper":null}}' '{"x-container-watch":{"wrapper":"  "}}'; do
  printf '%s\n' "$invalid_settings" > "$inline_fixture/target/project/.cw-test-bootstrap.json"
  if bash "$script" --enable-compose-wrappers --dry-run --target "$inline_fixture/target" > "$inline_fixture/output.log" 2>&1; then fail 'invalid inline wrapper returned success'; fi
  grep -q 'Invalid Compose wrapper configuration' "$inline_fixture/output.log" || fail 'invalid inline wrapper was not reported'
done
jq -n '{"x-container-watch":{"wrapper":"exit 42"}}' > "$inline_fixture/target/project/.cw-test-bootstrap.json"
if bash "$script" --enable-compose-wrappers --dry-run --target "$inline_fixture/target" > "$inline_fixture/output.log" 2>&1; then fail 'failed inline wrapper returned success'; fi
export CW_TEST_FAIL_BOOTSTRAP_FILE="$inline_fixture/fail-bootstrap"
touch "$CW_TEST_FAIL_BOOTSTRAP_FILE"
if bash "$script" --enable-compose-wrappers --dry-run --target "$inline_fixture/target" > "$inline_fixture/output.log" 2>&1; then fail 'failed wrapper bootstrap returned success'; fi
grep -q 'Unable to read Compose wrapper configuration' "$inline_fixture/output.log" || fail 'wrapper bootstrap failure was not reported'
unset CW_TEST_ENV_LOG CW_TEST_DOCKER_ARGS_LOG CW_TEST_FAIL_BOOTSTRAP_FILE
printf 'PASS: inline Compose wrappers require opt-in and preserve arguments and failures\n'

new_fixture invalid-stopped-project
export CW_TEST_INVALID_PROJECT=project
bash "$script" --dry-run --force-all --check-images --target "$work/invalid-stopped-project/target" > "$work/invalid-stopped-project/output.log" 2>&1 || fail 'invalid stopped project blocked dry run'
grep -q 'Skipping project project (no running containers' "$work/invalid-stopped-project/output.log" || fail 'invalid stopped project was not reported'
grep -q 'other selected by --force-all' "$work/invalid-stopped-project/output.log" || fail 'valid running project was not processed'
export CW_TEST_LABEL_RUNNING=true
if bash "$script" --dry-run --target "$work/invalid-stopped-project/target" > "$work/invalid-stopped-project/output.log" 2>&1; then
  fail 'invalid running project returned success'
fi
grep -q 'injected invalid Compose configuration' "$work/invalid-stopped-project/output.log" || fail 'running project configuration error was hidden'
export CW_TEST_LABEL_DIR=/different/project
if bash "$script" --dry-run --target "$work/invalid-stopped-project/target" > "$work/invalid-stopped-project/output.log" 2>&1; then
  fail 'running project with a different working directory returned success'
fi
unset CW_TEST_LABEL_DIR
unset CW_TEST_LABEL_RUNNING
export CW_TEST_FAIL_DOCKER_PS=true
if bash "$script" --dry-run --target "$work/invalid-stopped-project/target" > "$work/invalid-stopped-project/output.log" 2>&1; then
  fail 'Docker container lookup failure returned success'
fi
grep -q 'Unable to determine running containers from Docker labels' "$work/invalid-stopped-project/output.log" || fail 'Docker container lookup failure was not reported'
unset CW_TEST_FAIL_DOCKER_PS CW_TEST_INVALID_PROJECT
export CW_TEST_INVALID_DEPLOYMENT=true
bash "$script" --dry-run --target "$work/invalid-stopped-project/target" > "$work/invalid-stopped-project/output.log" 2>&1 || fail 'invalid stopped deployment configuration blocked dry run'
grep -q 'Skipping project project (no running containers' "$work/invalid-stopped-project/output.log" || fail 'invalid stopped deployment was not reported'
export CW_TEST_LABEL_RUNNING=true
if bash "$script" --dry-run --target "$work/invalid-stopped-project/target" > "$work/invalid-stopped-project/output.log" 2>&1; then
  fail 'invalid running deployment configuration returned success'
fi
grep -q 'injected invalid deployment configuration' "$work/invalid-stopped-project/output.log" || fail 'running deployment error was hidden'
unset CW_TEST_INVALID_DEPLOYMENT CW_TEST_LABEL_RUNNING
printf 'PASS: invalid stopped projects are skipped, running projects and Docker errors fail\n'

new_fixture dry-run-first
push_change "$work/dry-run-first"
dry_head="$(git -C "$work/dry-run-first/target" rev-parse HEAD)"
dry_upstream="$(git -C "$work/dry-run-first/target" rev-parse '@{u}')"
: > "$CW_TEST_DOCKER_LOG"
bash "$script" -n --force-all --prune-images --target "$work/dry-run-first/target" > "$work/dry-run-first/output.log" 2>&1 || fail 'first dry run failed'
[[ ! -e "$work/dry-run-first/target/.git/container-watch" ]] || fail 'dry run created deployment state'
[[ ! -e "$work/dry-run-first/target/.container-watch.lock" ]] || fail 'dry run created a lock file'
[[ "$(git -C "$work/dry-run-first/target" rev-parse HEAD)" == "$dry_head" ]] || fail 'dry run changed HEAD'
[[ "$(git -C "$work/dry-run-first/target" rev-parse '@{u}')" == "$dry_upstream" ]] || fail 'dry run fetched upstream'
grep -q 'cached upstream .* may be stale\|cached upstream .* matches HEAD; it may be stale' "$work/dry-run-first/output.log" || fail 'dry run did not explain stale upstream'
grep -q 'compose up -d --no-deps --force-recreate --scale app=1 app' "$work/dry-run-first/output.log" || fail 'dry run did not preview forced deployment'
grep -q 'would prune dangling images' "$work/dry-run-first/output.log" || fail 'dry run did not preview pruning'
if grep -Eq $'\t(compose .* (pull|down|up)( |$)|pull |image prune)' "$CW_TEST_DOCKER_LOG"; then fail 'dry run changed Docker state'; fi
printf 'PASS: first dry run does not fetch, lock, deploy, prune, or create state\n'

new_fixture dry-run-changes
run_watch "$work/dry-run-changes" || fail 'dry-run change baseline failed'
push_change "$work/dry-run-changes"
git -C "$work/dry-run-changes/target" pull --quiet --ff-only
cp -a "$work/dry-run-changes/target/.git/container-watch" "$work/dry-run-changes-state"
: > "$CW_TEST_DOCKER_LOG"
bash "$script" --dry-run --target "$work/dry-run-changes/target" > "$work/dry-run-changes/output.log" 2>&1 || fail 'changed-project dry run failed'
grep -q 'tracked changes selected project' "$work/dry-run-changes/output.log" || fail 'dry run did not identify changed project'
grep -q '^project/compose.yml$' "$work/dry-run-changes/output.log" || fail 'dry run did not list changed file'
diff -r "$work/dry-run-changes-state" "$work/dry-run-changes/target/.git/container-watch" >/dev/null || fail 'changed-project dry run advanced state'
run_watch "$work/dry-run-changes" || fail 'update after changed-project dry run failed'
[[ "$(up_count)" == 1 ]] || fail 'dry run consumed the tracked update'
printf 'PASS: dry run reports tracked changes without consuming the update\n'

new_fixture dry-run-retry
run_watch "$work/dry-run-retry" || fail 'dry-run retry baseline failed'
push_change "$work/dry-run-retry"
touch "$CW_TEST_FAIL_UP_FILE"
if run_watch "$work/dry-run-retry"; then fail 'dry-run retry setup unexpectedly succeeded'; fi
rm "$CW_TEST_FAIL_UP_FILE"
printf '%s\n' 'CW_COMPOSE_DOWN_OPTIONS="--timeout 3 --remove-orphans"' 'CW_COMPOSE_UP_OPTIONS="--timeout 10"' > "$work/dry-run-retry/target/project/.env"
cp -a "$work/dry-run-retry/target/.git/container-watch" "$work/dry-run-state"
: > "$CW_TEST_DOCKER_LOG"
export CW_TEST_REPLICAS=2
bash "$script" --dry-run --target "$work/dry-run-retry/target" </dev/null > "$work/dry-run-retry/output.log" 2>&1 || fail 'pending dry run failed'
unset CW_TEST_REPLICAS
diff -r "$work/dry-run-state" "$work/dry-run-retry/target/.git/container-watch" >/dev/null || fail 'dry run changed pending state or checkpoints'
grep -q 'project has a pending retry' "$work/dry-run-retry/output.log" || fail 'dry run did not identify pending retry'
grep -q 'compose down --timeout 3 --remove-orphans' "$work/dry-run-retry/output.log" || fail 'dry run did not preview down options'
grep -q 'compose up -d --no-deps --timeout 10 --scale app=1 app' "$work/dry-run-retry/output.log" || fail 'dry run did not preserve pending scale and options'
if grep -Eq $'\t(compose .* (pull|down|up)( |$)|pull |image prune)' "$CW_TEST_DOCKER_LOG"; then fail 'pending dry run changed Docker state'; fi
run_watch "$work/dry-run-retry" || fail 'retry after dry run failed'
[[ "$(up_count)" == 1 ]] || fail 'dry run consumed the pending retry'
printf 'PASS: dry run preserves pending retries and previews options\n'

new_fixture dry-run-images
export CW_TEST_IMAGE_MISMATCH_ID=container-id-1
: > "$CW_TEST_DOCKER_LOG"
bash "$script" --dry-run --check-images --ignore-project other --target "$work/dry-run-images/target" </dev/null > "$work/dry-run-images/output.log" 2>&1 || fail 'image mismatch dry run failed'
grep -q 'image mismatch would trigger a redeployment in quiet mode or a confirmation prompt otherwise' "$work/dry-run-images/output.log" || fail 'dry run did not explain image mismatch behavior'
grep -q 'compose up -d --no-deps --scale app=1 app' "$work/dry-run-images/output.log" || fail 'dry run did not preview image mismatch redeployment'
unset CW_TEST_IMAGE_MISMATCH_ID
export CW_TEST_EXPECTED_IMAGE=example:latest
bash "$script" --dry-run --check-images --ignore-project other --target "$work/dry-run-images/target" </dev/null > "$work/dry-run-images/output.log" 2>&1 || fail 'image drift dry run failed'
grep -q 'remote drift cannot be determined without pulling' "$work/dry-run-images/output.log" || fail 'dry run did not explain unknown image drift'
if grep -Eq $'\t(compose .* (pull|down|up)( |$)|pull |image prune)' "$CW_TEST_DOCKER_LOG"; then fail 'image dry run changed Docker state'; fi
unset CW_TEST_EXPECTED_IMAGE
printf 'PASS: dry run previews image mismatches without pulling or prompting\n'

new_fixture depth
mkdir -p "$work/depth/author/nested/deep"
printf 'name: rootproject\nservices:\n  app:\n    image: example:one\n' > "$work/depth/author/compose.yml"
printf 'services:\n  app:\n    image: example:one\n' > "$work/depth/author/nested/deep/compose.yml"
git -C "$work/depth/author" add .
git -C "$work/depth/author" commit --quiet -m 'add depth fixtures'
git -C "$work/depth/author" push --quiet
for depth_case in 0:1 1:3 2:4 08:4 000:1 2147483646:4; do
  depth_value="${depth_case%:*}"
  expected_count="${depth_case#*:}"
  : > "$CW_TEST_DOCKER_LOG"
  bash "$script" --quiet --force-run --force-all --health-timeout 0 --depth "$depth_value" --target "$work/depth/target" > "$work/depth/output.log" 2>&1 || fail "depth $depth_value failed"
  [[ "$(up_count)" == "$expected_count" ]] || fail "depth $depth_value selected the wrong projects"
done
for depth_value in '' abc 1.5 -1 2147483647 999999999999999999999999999999; do
  : > "$CW_TEST_DOCKER_LOG"
  if bash "$script" --depth "$depth_value" --target "$work/depth/target" > "$work/depth/output.log" 2>&1; then
    fail "invalid depth '$depth_value' succeeded"
  fi
  grep -q 'depth\|Depth' "$work/depth/output.log" || fail "invalid depth '$depth_value' was not reported"
  [[ ! -s "$CW_TEST_DOCKER_LOG" ]] || fail "invalid depth '$depth_value' invoked Docker"
done
if bash "$script" --depth > "$work/depth/output.log" 2>&1; then fail 'missing depth succeeded'; fi
if bash "$script" --depth --quiet > "$work/depth/output.log" 2>&1; then fail 'depth consumed another option'; fi
printf 'PASS: depth boundaries and decimal input\n'
: > "$CW_TEST_DOCKER_LOG"

new_fixture 'target space'
(
  cd "$work"
  bash "$script" --quiet --force-run --force-all --health-timeout 0 --target 'target space/target/project' > 'target space/output.log' 2>&1
) || fail 'relative target containing spaces failed'
[[ "$(up_count)" == 1 ]] || fail 'relative subdirectory target selected the wrong projects'
grep -q 'Updating project: \.' "$work/target space/output.log" || fail 'target-root project identity was not logged'
for invalid_target in '' "$work/missing-target" "$work/target space/target/project/compose.yml"; do
  : > "$CW_TEST_DOCKER_LOG"
  if bash "$script" --target "$invalid_target" > "$work/target space/output.log" 2>&1; then
    fail "invalid target '$invalid_target' succeeded"
  fi
  grep -q 'Target directory does not exist' "$work/target space/output.log" || fail 'invalid target was not reported'
  [[ ! -s "$CW_TEST_DOCKER_LOG" ]] || fail 'invalid target invoked Docker'
done
if bash "$script" --target > "$work/target space/output.log" 2>&1; then fail 'missing target succeeded'; fi
if bash "$script" --target --quiet > "$work/target space/output.log" 2>&1; then fail 'target consumed another option'; fi
printf 'PASS: relative target and invalid targets\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture prune-blocked
push_change "$work/prune-blocked"
touch "$CW_TEST_FAIL_UP_FILE"
if bash "$script" --quiet --force-run --health-timeout 0 --prune-images --target "$work/prune-blocked/target" > "$work/prune-blocked/output.log" 2>&1; then
  fail 'failed deployment with pruning returned success'
fi
rm "$CW_TEST_FAIL_UP_FILE"
if grep -q $'\timage prune' "$CW_TEST_DOCKER_LOG"; then fail 'pruning ran after a deployment failure'; fi
grep -q 'Updating project' "$work/prune-blocked/output.log" || fail 'quiet mode suppressed update logs'
printf 'PASS: failed deployment blocks pruning\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture prune
run_watch "$work/prune" || fail 'initial prune fixture run failed'
if grep -q $'\timage prune' "$CW_TEST_DOCKER_LOG"; then fail 'pruning ran without the option'; fi
push_change "$work/prune"
: > "$CW_TEST_DOCKER_LOG"
touch "$CW_TEST_FAIL_PRUNE_FILE"
if bash "$script" --quiet --force-run --health-timeout 0 --prune-images --target "$work/prune/target" > "$work/prune/output.log" 2>&1; then
  fail 'failed image prune returned success'
fi
grep -q 'Failed to prune dangling images' "$work/prune/output.log" || fail 'prune failure was not reported'
[[ "$(up_count)" == 1 ]] || fail 'prune failure fixture did not deploy before pruning'
[[ "$(grep -c $'\timage prune -f$' "$CW_TEST_DOCKER_LOG")" == 1 ]] || fail 'prune did not invoke the expected Docker command'
awk '/\tcompose .* up / { deployed = 1 } /\timage prune -f$/ { if (!deployed) exit 1; found = 1 } END { if (!found) exit 1 }' "$CW_TEST_DOCKER_LOG" || fail 'pruning ran before deployment'
rm "$CW_TEST_FAIL_PRUNE_FILE"
run_watch "$work/prune" || fail 'prune failure retry failed'
[[ "$(up_count)" == 2 ]] || fail 'prune failure advanced the deployment checkpoint'
: > "$CW_TEST_DOCKER_LOG"
bash "$script" --quiet --force-run --health-timeout 0 -p --target "$work/prune/target" > "$work/prune/output.log" 2>&1 || fail 'prune on an unchanged run failed'
[[ "$(up_count)" == 0 ]] || fail 'unchanged prune run deployed a project'
[[ "$(grep -c $'\timage prune -f$' "$CW_TEST_DOCKER_LOG")" == 1 ]] || fail 'unchanged run did not prune exactly once'
grep -q 'Pruning dangling images' "$work/prune/output.log" || fail 'quiet mode suppressed informational output'
grep -q 'Completed successfully' "$work/prune/output.log" || fail 'quiet mode suppressed success output'
printf 'PASS: opt-in pruning and failure retry through Docker double\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture normal
push_change "$work/normal"
run_watch "$work/normal" || fail 'normal update returned an error'
[[ "$(up_count)" == 1 ]] || fail 'pushed project change did not deploy exactly once'
grep -Eq $'\tcompose (.* )?up .* app($| )' "$CW_TEST_DOCKER_LOG" || fail 'update did not select the previously running service'
if grep -Eq $'\tcompose (.* )?up .* --force-recreate($| )' "$CW_TEST_DOCKER_LOG"; then
  fail 'normal update unexpectedly forced recreation'
fi
if grep -Eq $'\tcompose (.* )?up .* stopped($| )' "$CW_TEST_DOCKER_LOG"; then
  fail 'update selected a stopped service'
fi
run_watch "$work/normal" || fail 'unchanged rerun returned an error'
[[ "$(up_count)" == 1 ]] || fail 'unchanged rerun redeployed the project'
printf 'PASS: pushed change and unchanged rerun\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture new-service
run_watch "$work/new-service" || fail 'initial new-service fixture run failed'
printf 'services:\n  app:\n    image: example:two\n    depends_on:\n      - added\n  stopped:\n    image: example:one\n  added:\n    image: example:one\n' > "$work/new-service/author/project/compose.yml"
git -C "$work/new-service/author" add .
git -C "$work/new-service/author" commit --quiet -m 'add service dependency'
git -C "$work/new-service/author" push --quiet
export CW_TEST_CONFIG_SERVICES=$'app\nstopped\nadded'
: > "$CW_TEST_DOCKER_LOG"
run_watch "$work/new-service" || fail 'update with a new service failed'
[[ "$(up_count)" == 1 ]] || fail 'new service update did not deploy exactly once'
grep -Eq $'/project\tcompose (.* )?up -d --no-deps .*--scale app=1 app$' "$CW_TEST_DOCKER_LOG" || fail 'new service update did not select only the running service without dependencies'
grep -Eq $'/project\tcompose (.* )?pull app$' "$CW_TEST_DOCKER_LOG" || fail 'new service update did not limit the pull to the running service'
if grep -Eq $'\tcompose (.* )?down( |$)|\timage prune' "$CW_TEST_DOCKER_LOG"; then
  fail 'new service update performed unintended cleanup'
fi
run_watch "$work/new-service" || fail 'unchanged new-service rerun failed'
[[ "$(up_count)" == 1 ]] || fail 'unchanged new-service rerun deployed again'
unset CW_TEST_CONFIG_SERVICES
printf 'PASS: new and stopped services remain stopped, including dependencies\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture multiple-commits
run_watch "$work/multiple-commits" || fail 'initial multiple-commits fixture run failed'
printf 'first change\n' > "$work/multiple-commits/author/project/first.conf"
git -C "$work/multiple-commits/author" add .
git -C "$work/multiple-commits/author" commit --quiet -m 'change first project'
printf 'second change\n' > "$work/multiple-commits/author/other/second.conf"
git -C "$work/multiple-commits/author" add .
git -C "$work/multiple-commits/author" commit --quiet -m 'change second project'
printf 'unrelated change\n' > "$work/multiple-commits/author/unrelated.txt"
git -C "$work/multiple-commits/author" add .
git -C "$work/multiple-commits/author" commit --quiet -m 'change unrelated file'
git -C "$work/multiple-commits/author" push --quiet
: > "$CW_TEST_DOCKER_LOG"
run_watch "$work/multiple-commits" || fail 'multiple-commit update failed'
[[ "$(grep -Ec $'/project\tcompose (.* )?up ' "$CW_TEST_DOCKER_LOG" || true)" == 1 ]] || fail 'first commit project did not deploy exactly once'
[[ "$(grep -Ec $'/other\tcompose (.* )?up ' "$CW_TEST_DOCKER_LOG" || true)" == 1 ]] || fail 'second commit project did not deploy exactly once'
[[ "$(up_count)" == 2 ]] || fail 'multiple commits selected unexpected projects'
run_watch "$work/multiple-commits" || fail 'unchanged multiple-commit rerun failed'
[[ "$(up_count)" == 2 ]] || fail 'unchanged multiple-commit rerun deployed again'
printf 'PASS: all affected projects across multiple upstream commits\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture force-recreate
export CW_TEST_REPLICAS=2
bash "$script" --quiet --force-run --force-all --health-timeout 0 --target "$work/force-recreate/target/project" > "$work/force-recreate/output.log" 2>&1 || fail 'force-all returned an error'
grep -Eq $'\tcompose (.* )?up .* --force-recreate .*--scale app=2 app($| )' "$CW_TEST_DOCKER_LOG" || fail 'force-all did not force recreation of the selected replicas'
if grep -Eq $'\tcompose (.* )?up .* stopped($| )' "$CW_TEST_DOCKER_LOG"; then
  fail 'force-all selected a stopped service'
fi
: > "$CW_TEST_DOCKER_LOG"
printf 'CW_COMPOSE_UP_OPTIONS=--no-recreate\n' > "$work/force-recreate/target/project/.env"
if bash "$script" --quiet --force-run --force-all --health-timeout 0 --target "$work/force-recreate/target/project" > "$work/force-recreate/output.log" 2>&1; then
  fail 'force-all accepted conflicting no-recreate option'
fi
grep -q 'Cannot combine --force-all with --no-recreate' "$work/force-recreate/output.log" || fail 'conflicting option was not reported'
if grep -Eq $'\tcompose (.* )?(pull|up|down) ' "$CW_TEST_DOCKER_LOG"; then
  fail 'conflicting force-all option triggered a deployment operation'
fi
export CW_TEST_REPLICAS=1
printf 'PASS: force-all recreates only running replicas\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture force-retry
touch "$CW_TEST_FAIL_UP_FILE"
if bash "$script" --quiet --force-run --force-all --health-timeout 0 --target "$work/force-retry/target/project" > "$work/force-retry/output.log" 2>&1; then
  fail 'failed force-all deployment returned success'
fi
rm "$CW_TEST_FAIL_UP_FILE"
: > "$CW_TEST_DOCKER_LOG"
run_watch "$work/force-retry" "$work/force-retry/target/project" || fail 'force-all retry returned an error'
grep -Eq $'\tcompose (.* )?up .* --force-recreate ' "$CW_TEST_DOCKER_LOG" || fail 'force-all retry did not retain recreation intent'
printf 'PASS: force-all retry retains recreation intent\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture removed-service
run_watch "$work/removed-service" || fail 'initial removed-service fixture run returned an error'
printf 'services:\n  stopped:\n    image: example:one\n' > "$work/removed-service/author/project/compose.yml"
git -C "$work/removed-service/author" add .
git -C "$work/removed-service/author" commit --quiet -m 'remove running service'
git -C "$work/removed-service/author" push --quiet
export CW_TEST_CONFIG_SERVICES=stopped
export CW_TEST_RUNNING_SERVICES=app
: > "$CW_TEST_DOCKER_LOG"
if ! run_watch "$work/removed-service"; then
  cat "$work/removed-service/output.log" >&2
  fail 'update after service removal returned an error'
fi
if grep -Eq $'\tcompose (.* )?(up|down) ' "$CW_TEST_DOCKER_LOG"; then
  fail 'ordinary service removal triggered Compose up/down'
fi
grep -q 'No configured running services remain' "$work/removed-service/output.log" || fail 'ordinary service removal was not reported as a no-op'
unset CW_TEST_CONFIG_SERVICES CW_TEST_RUNNING_SERVICES
printf 'PASS: removed service during ordinary update\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture discovery-failure
run_watch "$work/discovery-failure" || fail 'initial discovery-failure fixture run returned an error'
push_change "$work/discovery-failure"
touch "$CW_TEST_FAIL_FIND_FILE"
if run_watch "$work/discovery-failure"; then
  fail 'project discovery failure returned success'
fi
rm "$CW_TEST_FAIL_FIND_FILE"
run_watch "$work/discovery-failure" || fail 'discovery retry returned an error'
[[ "$(up_count)" == 1 ]] || fail 'failed discovery advanced the deployment checkpoint'
printf 'PASS: project discovery failure and checkpoint retry\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture running-inspection-failure
run_watch "$work/running-inspection-failure" || fail 'initial running-inspection fixture run returned an error'
push_change "$work/running-inspection-failure"
export CW_TEST_EXPECTED_IMAGE=example:two
export CW_TEST_FAIL_PS_ON_CALL=2
: > "$CW_TEST_FAIL_PS_COUNT_FILE"
touch "$CW_TEST_FAIL_PS_FILE"
if run_image_check "$work/running-inspection-failure" '' --quiet; then
  fail 'image-check running-state inspection failure returned success'
fi
grep -q 'Unable to determine running containers' "$work/running-inspection-failure/image-check.log" || fail 'image-check running-state inspection failure was not reported'
rm "$CW_TEST_FAIL_PS_FILE"
unset CW_TEST_FAIL_PS_ON_CALL CW_TEST_EXPECTED_IMAGE
run_watch "$work/running-inspection-failure" || fail 'running-state inspection retry returned an error'
[[ "$(up_count)" == 2 ]] || fail 'failed image-check inspection advanced the deployment checkpoint'
printf 'PASS: image-check running-state failure and checkpoint retry\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture retry
push_change "$work/retry"
export CW_TEST_REPLICAS=2
touch "$CW_TEST_FAIL_UP_FILE"
touch "$CW_TEST_STOP_ON_FAILURE_FILE"
if run_watch "$work/retry"; then
  fail 'failed deployment returned success'
fi
rm "$CW_TEST_FAIL_UP_FILE"
rm "$CW_TEST_STOP_ON_FAILURE_FILE"
run_watch "$work/retry" || fail 'stopped pending retry returned an error'
[[ "$(up_count)" == 1 ]] || fail 'stopped pending project was retried'
pending_count="$(find "$work/retry/target/.git/container-watch" -name '*.pending' | wc -l)"
[[ "$pending_count" == 1 ]] || fail 'stopped project lost its pending retry'
export CW_TEST_LABEL_OVERRIDE_RUNNING=true
run_watch "$work/retry" || fail 'project stopping after label lookup returned an error'
[[ "$(up_count)" == 1 ]] || fail 'pending retry deployed after project stopped'
pending_count="$(find "$work/retry/target/.git/container-watch" -name '*.pending' | wc -l)"
[[ "$pending_count" == 1 ]] || fail 'project stopping after label lookup lost its pending retry'
unset CW_TEST_LABEL_OVERRIDE_RUNNING
rm "$CW_TEST_NO_RUNNING_FILE"
run_watch "$work/retry" || fail 'retry after project restart returned an error'
[[ "$(up_count)" == 2 ]] || fail 'failed deployment was not retried'
[[ "$(grep -c -- '--scale app=2' "$CW_TEST_DOCKER_LOG")" == 2 ]] || fail 'replica count was not preserved across failed deployment retry'
run_watch "$work/retry" || fail 'post-retry rerun returned an error'
[[ "$(up_count)" == 2 ]] || fail 'successful retry was deployed again'
export CW_TEST_REPLICAS=1
printf 'PASS: failed deployment retry\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture removed-service-retry
printf 'services:\n  app:\n    image: example:two\n  retired:\n    image: example:one\n  stopped:\n    image: example:one\n' > "$work/removed-service-retry/author/project/compose.yml"
git -C "$work/removed-service-retry/author" add .
git -C "$work/removed-service-retry/author" commit --quiet -m 'add service for pending update'
git -C "$work/removed-service-retry/author" push --quiet
export CW_TEST_RUNNING_SERVICES=$'app\nretired'
export CW_TEST_CONFIG_SERVICES=$'app\nretired\nstopped'
export CW_TEST_REPLICAS=2
touch "$CW_TEST_FAIL_UP_FILE"
touch "$CW_TEST_STOP_ON_FAILURE_FILE"
if run_watch "$work/removed-service-retry"; then
  fail 'failed deployment before service removal returned success'
fi
rm "$CW_TEST_FAIL_UP_FILE" "$CW_TEST_STOP_ON_FAILURE_FILE" "$CW_TEST_NO_RUNNING_FILE"
printf 'services:\n  app:\n    image: example:two\n  stopped:\n    image: example:one\n' > "$work/removed-service-retry/author/project/compose.yml"
git -C "$work/removed-service-retry/author" add .
git -C "$work/removed-service-retry/author" commit --quiet -m 'remove pending service'
git -C "$work/removed-service-retry/author" push --quiet
: > "$CW_TEST_DOCKER_LOG"
export CW_TEST_CONFIG_SERVICES=$'app\nstopped'
run_watch "$work/removed-service-retry" || fail 'retry after service removal returned an error'
if grep -Eq $'\tcompose (.* )?down ' "$CW_TEST_DOCKER_LOG"; then
  fail 'removed pending service triggered Compose down'
fi
grep -q 'Skipping removed service retired' "$work/removed-service-retry/output.log" || fail 'removed pending service was not reported'
if grep -Eq $'\tcompose (.* )?up .* retired($| )' "$CW_TEST_DOCKER_LOG"; then
  fail 'removed service remained selected in the retry'
fi
grep -Eq $'\tcompose (.* )?up .*--scale app=2.* app($| )' "$CW_TEST_DOCKER_LOG" || fail 'remaining service did not retain its saved replica count'
: > "$CW_TEST_DOCKER_LOG"
run_watch "$work/removed-service-retry" || fail 'post-removal rerun returned an error'
if grep -Eq $'\tcompose (.* )?(up|down) ' "$CW_TEST_DOCKER_LOG"; then
  fail 'removed service was retried after its removal was acknowledged'
fi
unset CW_TEST_CONFIG_SERVICES CW_TEST_RUNNING_SERVICES
export CW_TEST_REPLICAS=1
printf 'PASS: removed service during pending retry\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture removed-project-retry
push_change "$work/removed-project-retry"
touch "$CW_TEST_FAIL_UP_FILE"
touch "$CW_TEST_STOP_ON_FAILURE_FILE"
if run_watch "$work/removed-project-retry"; then
  fail 'failed deployment before project removal returned success'
fi
rm "$CW_TEST_FAIL_UP_FILE" "$CW_TEST_STOP_ON_FAILURE_FILE" "$CW_TEST_NO_RUNNING_FILE"
git -C "$work/removed-project-retry/author" rm --quiet project/compose.yml
git -C "$work/removed-project-retry/author" commit --quiet -m 'remove compose project'
git -C "$work/removed-project-retry/author" push --quiet
: > "$CW_TEST_DOCKER_LOG"
run_watch "$work/removed-project-retry" || fail 'run after project removal returned an error'
if grep -Eq $'\tcompose (.* )?(up|down) ' "$CW_TEST_DOCKER_LOG"; then
  fail 'removed project triggered Compose up/down'
fi
grep -q 'leaving its containers, volumes, and pending retry state untouched' "$work/removed-project-retry/output.log" || fail 'removed project non-destructive policy was not reported'
pending_count="$(find "$work/removed-project-retry/target/.git/container-watch" -name '*.pending' | wc -l)"
[[ "$pending_count" == 1 ]] || fail 'pending state for the removed project was not retained'
printf 'PASS: removed project during pending retry\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture health
push_change "$work/health"
touch "$CW_TEST_FAIL_HEALTH_FILE"
if run_watch "$work/health"; then
  fail 'failed health inspection returned success'
fi
rm "$CW_TEST_FAIL_HEALTH_FILE"
run_watch "$work/health" || fail 'health inspection retry returned an error'
[[ "$(up_count)" == 2 ]] || fail 'failed health inspection did not leave the update pending'
printf 'PASS: failed health inspection retry\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture replicas
push_change "$work/replicas"
export CW_TEST_REPLICAS=2
export CW_TEST_BAD_CONTAINER_ID=container-id-2
export CW_TEST_BAD_CONTAINER_STATE='running unhealthy'
if run_watch "$work/replicas"; then
  fail 'unhealthy second replica returned success'
fi
grep -q $'inspect.*container-id-1' "$CW_TEST_DOCKER_LOG" || fail 'first replica was not inspected'
grep -q $'inspect.*container-id-2' "$CW_TEST_DOCKER_LOG" || fail 'second replica was not inspected'
grep -q -- '--scale app=2' "$CW_TEST_DOCKER_LOG" || fail 'scaled update did not preserve two replicas'
unset CW_TEST_BAD_CONTAINER_ID CW_TEST_BAD_CONTAINER_STATE

for state in 'exited none' 'running starting'; do
  export CW_TEST_INSPECT_STATE="$state"
  if run_watch "$work/replicas"; then
    fail "container state '$state' returned success"
  fi
done

export CW_TEST_INSPECT_STATE='running healthy'
export CW_TEST_FAIL_INSPECT_ID=container-id-2
if run_watch "$work/replicas"; then
  fail 'uninspectable second replica returned success'
fi
unset CW_TEST_FAIL_INSPECT_ID

export CW_TEST_RUNNING_REPLICAS=1
if run_watch "$work/replicas"; then
  fail 'missing expected replica returned success'
fi
unset CW_TEST_RUNNING_REPLICAS
run_watch "$work/replicas" || fail 'healthy scaled replica retry returned an error'
export CW_TEST_REPLICAS=1
printf 'PASS: all scaled replicas and readiness states\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture polling
push_change "$work/polling"
touch "$CW_TEST_STARTING_ONCE_FILE"
export CW_TEST_HEALTH_TIMEOUT=5
run_watch "$work/polling" || fail 'service did not recover from starting during readiness polling'
[[ "$(grep -c -- 'ps --status running -q app' "$CW_TEST_DOCKER_LOG")" -ge 2 ]] || fail 'readiness verification did not poll again after starting'
unset CW_TEST_HEALTH_TIMEOUT
printf 'PASS: readiness polling before timeout\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture multiple
mkdir "$work/multiple/author/project/config"
printf 'updated\n' > "$work/multiple/author/project/config/app.conf"
printf 'services:\n  app:\n    image: example:two\n' > "$work/multiple/author/other/compose.yml"
git -C "$work/multiple/author" add .
git -C "$work/multiple/author" commit --quiet -m 'update both projects'
git -C "$work/multiple/author" push --quiet
printf 'other\n' > "$CW_TEST_FAIL_UP_FILE"
export CW_TEST_REVERSE_FIND=true
if run_watch "$work/multiple"; then
  fail 'partial project failure returned success'
fi
[[ "$(grep -Ec $'/project\tcompose (.* )?up ' "$CW_TEST_DOCKER_LOG" || true)" == 1 ]] || fail 'nested project did not succeed before the other project failed'
rm "$CW_TEST_FAIL_UP_FILE"
run_watch "$work/multiple" || fail 'partial project retry returned an error'
unset CW_TEST_REVERSE_FIND
project_up_count="$(grep -Ec $'/project\tcompose (.* )?up ' "$CW_TEST_DOCKER_LOG" || true)"
other_up_count="$(grep -Ec $'/other\tcompose (.* )?up ' "$CW_TEST_DOCKER_LOG" || true)"
[[ "$project_up_count" == 1 ]] || fail 'successful nested change was not deployed exactly once'
[[ "$other_up_count" == 2 ]] || fail 'failed project was not retried independently'
printf 'PASS: nested changes and independent project retries\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture identities
mkdir -p "$work/identities/author/team space/project" "$work/identities/author/nested/project"
printf 'name: rootproject\nservices:\n  app:\n    image: example:one\n' > "$work/identities/author/project/compose.yml"
printf 'name: spaceproject\nservices:\n  app:\n    image: example:one\n' > "$work/identities/author/team space/project/compose.yml"
printf 'name: nestedproject\nservices:\n  app:\n    image: example:one\n' > "$work/identities/author/nested/project/compose.yml"
git -C "$work/identities/author" add .
git -C "$work/identities/author" commit --quiet -m 'add nested projects'
git -C "$work/identities/author" push --quiet
identity_watch() {
  bash "$script" --quiet --force-run --force-all --depth 2 --health-timeout 0 --target "$work/identities/target" "$@" > "$work/identities/output.log" 2>&1
}
if identity_watch --ignore-project project; then
  fail 'ambiguous basename exclusion returned success'
fi
grep -q "Ambiguous project exclusion 'project'" "$work/identities/output.log" || fail 'ambiguous basename was not explained'
grep -Fq './team\ space/project' "$work/identities/output.log" || fail 'ambiguous space-containing path was not identified'
if grep -Eq $'\tcompose .* (ps|pull|up|down) ' "$CW_TEST_DOCKER_LOG"; then
  fail 'ambiguous exclusion performed a container operation'
fi
: > "$CW_TEST_DOCKER_LOG"
identity_watch --check-images --ignore-project ./project 'team space/project' other || fail 'explicit or unique exclusions failed'
grep -Fq 'Skipping project project (ignored)' "$work/identities/output.log" || fail 'explicit root-level exclusion was not applied'
grep -Fq 'Skipping project team space/project (ignored)' "$work/identities/output.log" || fail 'space-containing exclusion was not applied'
grep -Fq 'Skipping project other (ignored)' "$work/identities/output.log" || fail 'unique legacy exclusion was not applied'
grep -Fq 'Updating project: nested/project' "$work/identities/output.log" || fail 'unexcluded nested project was not updated'
grep -Fq 'Checking service: nested/project/app' "$work/identities/output.log" || fail 'image check did not use the nested identity'
[[ "$(up_count)" == 1 ]] || fail 'exclusions did not isolate the selected project'
: > "$CW_TEST_DOCKER_LOG"
identity_watch --ignore-project nested/project ./other || fail 'nested path exclusion failed'
grep -Fq 'Updating project: project' "$work/identities/output.log" || fail 'root-level project was not updated'
grep -Fq 'Updating project: team space/project' "$work/identities/output.log" || fail 'space-containing project was not updated'
[[ "$(up_count)" == 2 ]] || fail 'nested path exclusion did not isolate projects'
printf 'PASS: unique identities and explicit or ambiguous exclusions\n'

: > "$CW_TEST_DOCKER_LOG"
if identity_watch --include-project project; then
  fail 'ambiguous basename inclusion returned success'
fi
grep -q "Ambiguous project inclusion 'project'" "$work/identities/output.log" || fail 'ambiguous inclusion was not explained'
if grep -Eq $'\tcompose .* (ps|pull|up|down) ' "$CW_TEST_DOCKER_LOG"; then
  fail 'ambiguous inclusion performed a container operation'
fi
identity_watch --check-images --include-project ./project 'team space/project' --include-project other --ignore-project ./project || fail 'project inclusion failed'
grep -Fq 'Updating project: team space/project' "$work/identities/output.log" || fail 'space-containing included project was not updated'
grep -Fq 'Checking service: team space/project/app' "$work/identities/output.log" || fail 'included project was not checked'
grep -Fq 'Skipping project project (ignored)' "$work/identities/output.log" || fail 'exclusion did not override inclusion'
grep -Fq 'Skipping project nested/project (ignored)' "$work/identities/output.log" || fail 'unlisted project was not skipped'
[[ "$(up_count)" == 2 ]] || fail 'inclusions and exclusions did not isolate projects'
: > "$CW_TEST_DOCKER_LOG"
identity_watch --include-project missing || fail 'unmatched inclusion failed'
[[ "$(up_count)" == 0 ]] || fail 'unmatched inclusion updated projects'
if bash "$script" --include-project --dry-run > "$work/identities/output.log" 2>&1; then
  fail 'missing inclusion returned success'
fi
grep -q 'Missing project for --include-project' "$work/identities/output.log" || fail 'missing inclusion was not explained'
printf 'PASS: project inclusions, exclusions, and ambiguous paths\n'

new_fixture filtered-checkpoint
run_watch "$work/filtered-checkpoint" || fail 'filtered checkpoint baseline failed'
push_change "$work/filtered-checkpoint"
: > "$CW_TEST_DOCKER_LOG"
(cd "$work/filtered-checkpoint/target" && bash "$script" --quiet --force-run --health-timeout 0 --include-project other) > "$work/filtered-checkpoint/output.log" 2>&1 || fail 'filtered update failed'
[[ "$(up_count)" == 0 ]] || fail 'filtered project was updated'
run_watch "$work/filtered-checkpoint" || fail 'update after filtering failed'
[[ "$(up_count)" == 1 ]] || fail 'filtering consumed the excluded project changes'
printf 'PASS: filtering preserves excluded project changes for a later run\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture compose-name-collision
mkdir -p "$work/compose-name-collision/author/nested/project"
cp "$work/compose-name-collision/author/project/compose.yml" "$work/compose-name-collision/author/nested/project/compose.yml"
git -C "$work/compose-name-collision/author" add .
git -C "$work/compose-name-collision/author" commit --quiet -m 'add colliding Compose project'
git -C "$work/compose-name-collision/author" push --quiet
if bash "$script" --quiet --force-run --force-all --depth 2 --target "$work/compose-name-collision/target" --ignore-project ./project > "$work/compose-name-collision/output.log" 2>&1; then
  fail 'colliding Compose names returned success'
fi
grep -q "Docker Compose project name 'project' collides" "$work/compose-name-collision/output.log" || fail 'Compose collision was not explained'
grep -q 'nested/project' "$work/compose-name-collision/output.log" || fail 'Compose collision did not identify both paths'
if grep -Eq $'\tcompose .* (ps|pull|up|down) |\tpull ' "$CW_TEST_DOCKER_LOG"; then
  fail 'Compose name collision performed a container operation or pull'
fi
printf 'PASS: Compose project name collision fails before container operations\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture context-name-collision
export CW_TEST_CONTEXT_COMPOSE_NAME=different
if run_watch "$work/context-name-collision"; then
  fail 'context-dependent Compose name returned success'
fi
unset CW_TEST_CONTEXT_COMPOSE_NAME
grep -q 'differs between inspection' "$work/context-name-collision/output.log" || fail 'context-dependent Compose name was not explained'
if grep -Eq $'\tcompose .* (ps|pull|up|down) |\tpull ' "$CW_TEST_DOCKER_LOG"; then
  fail 'context-dependent Compose name performed a container operation or pull'
fi
printf 'PASS: context-dependent Compose names fail before container operations\n'


: > "$CW_TEST_DOCKER_LOG"
new_fixture target-root
printf 'name: targetroot\nservices:\n  app:\n    image: example:one\n' > "$work/target-root/author/compose.yml"
git -C "$work/target-root/author" add .
git -C "$work/target-root/author" commit --quiet -m 'add target root project'
git -C "$work/target-root/author" push --quiet
if ! bash "$script" --quiet --force-run --force-all --health-timeout 0 --target "$work/target-root/target" --ignore-project . other > "$work/target-root/output.log" 2>&1; then
  fail 'target-root project exclusion failed'
fi
grep -Fq 'Skipping project . (ignored)' "$work/target-root/output.log" || fail 'target-root project was not excluded by dot'
[[ "$(up_count)" == 1 ]] || fail 'target-root exclusion did not isolate the remaining project'
printf 'PASS: target-root project identity and exclusion\n'

: > "$CW_TEST_DOCKER_LOG"
for compose_name in compose.yml compose.yaml docker-compose.yml docker-compose.yaml; do
  fixture_name="filename-${compose_name//./-}"
  new_fixture "$fixture_name"
  if [[ "$compose_name" == compose.yml ]]; then
    push_change "$work/$fixture_name"
  else
    git -C "$work/$fixture_name/author" mv project/compose.yml "project/$compose_name"
    git -C "$work/$fixture_name/author" commit --quiet -m "use $compose_name"
    git -C "$work/$fixture_name/author" push --quiet
  fi
  run_watch "$work/$fixture_name" || fail "supported primary filename $compose_name was not deployed"
  [[ "$(up_count)" == 1 ]] || fail "$compose_name was not treated as one project"
  grep -q -- "-f .*project/$compose_name" "$CW_TEST_DOCKER_LOG" || fail "$compose_name was not passed to Compose"
  : > "$CW_TEST_DOCKER_LOG"
done
printf 'PASS: supported primary Compose filenames\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture ambiguous-bases
printf 'services:\n  app:\n    image: example:one\n' > "$work/ambiguous-bases/author/project/docker-compose.yaml"
git -C "$work/ambiguous-bases/author" add .
git -C "$work/ambiguous-bases/author" commit --quiet -m 'add competing compose base'
git -C "$work/ambiguous-bases/author" push --quiet
if run_watch "$work/ambiguous-bases"; then
  fail 'multiple primary files in one directory were silently selected'
fi
if ! grep -q 'Multiple primary Compose files found' "$work/ambiguous-bases/output.log"; then
  cat "$work/ambiguous-bases/output.log" >&2
  fail 'ambiguous primary files were not explained'
fi
if grep -Eq $'\tcompose .* (pull|up) ' "$CW_TEST_DOCKER_LOG"; then
  fail 'ambiguous directory performed a Compose deployment'
fi
printf 'PASS: multiple primary files fail without deployment\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture compose-override
printf 'services:\n  app:\n    labels:\n      test.override: enabled\n' > "$work/compose-override/author/project/compose.override.yml"
git -C "$work/compose-override/author" add .
git -C "$work/compose-override/author" commit --quiet -m 'add compose override'
git -C "$work/compose-override/author" push --quiet
run_watch "$work/compose-override" || fail 'matching Compose override was not deployed'
[[ "$(up_count)" == 1 ]] || fail 'primary and override were processed as multiple projects'
for operation in config ps pull up; do
  grep -Eq $'\tcompose -f .*project/compose.yml -f .*project/compose.override.yml .*'"$operation" "$CW_TEST_DOCKER_LOG" || fail "$operation did not use both the primary and override files"
done
printf 'PASS: Compose override is consistent across operations\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture compose-options
push_change "$work/compose-options"
export CW_TEST_DOCKER_ARGS_LOG="$work/compose-options/args.log"
printf '%s\n' "CW_COMPOSE_UP_OPTIONS=\"--timeout 10 --label 'key=hello world' --label literal=\$(touch\\ marker)\"" 'CW_COMPOSE_DOWN_OPTIONS="--timeout 3 --remove-orphans"' > "$work/compose-options/target/project/.env"
run_watch "$work/compose-options" || fail 'quoted Compose options failed'
grep -Fq -- '--timeout 10 --label key=hello\ world --label literal=\$\(touch\ marker\)' "$CW_TEST_DOCKER_ARGS_LOG" || fail 'quoted, escaped, or literal up arguments were not preserved'
grep -Fq -- 'down --timeout 3 --remove-orphans ' "$CW_TEST_DOCKER_ARGS_LOG" || fail 'explicit down options were not passed as arguments'
[[ ! -e "$work/compose-options/target/project/marker" ]] || fail '.env content was executed'
printf 'PASS: quoted Compose options and explicit down\n'

: > "$CW_TEST_DOCKER_ARGS_LOG"
printf '%s\n' 'CW_COMPOSE_UP_OPTIONS=--label="hello world" --label mixed" quoted" --label escaped\ space' "CW_COMPOSE_DOWN_OPTIONS='--timeout \"3\"'" > "$work/compose-options/target/project/.env"
bash "$script" --quiet --force-run --force-all --health-timeout 0 --target "$work/compose-options/target/project" > "$work/compose-options/output.log" 2>&1 || fail 'mixed option quoting failed'
grep -Fq -- '--label=hello\ world --label mixed\ quoted --label escaped\ space ' "$CW_TEST_DOCKER_ARGS_LOG" || fail 'mixed quoted and escaped arguments were not preserved'
grep -Fq -- 'down --timeout 3 ' "$CW_TEST_DOCKER_ARGS_LOG" || fail 'single-quoted down wrapper was not parsed'
printf 'PASS: mixed token quotes and escapes\n'

for empty in '' '""' "''" '   '; do
  : > "$CW_TEST_DOCKER_LOG"
  : > "$CW_TEST_DOCKER_ARGS_LOG"
  printf 'CW_COMPOSE_DOWN_OPTIONS=%s\nCW_COMPOSE_UP_OPTIONS=--timeout 10\n' "$empty" > "$work/compose-options/target/project/.env"
  bash "$script" --quiet --force-run --force-all --health-timeout 0 --target "$work/compose-options/target/project" > "$work/compose-options/output.log" 2>&1 || fail 'empty down options failed'
  if grep -Eq $'\tcompose (.* )?down( |$)' "$CW_TEST_DOCKER_LOG"; then fail 'empty down options triggered cleanup'; fi
  grep -Fq -- 'up -d --no-deps --timeout 10 ' "$CW_TEST_DOCKER_ARGS_LOG" || fail 'unquoted options were not preserved'
done
printf 'PASS: empty down options never trigger cleanup\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture invalid-compose-options
push_change "$work/invalid-compose-options"
for invalid in 'CW_COMPOSE_UP_OPTIONS=--timeout "unterminated' "CW_COMPOSE_DOWN_OPTIONS=--timeout 'unterminated" "CW_COMPOSE_UP_OPTIONS=--timeout 10\\" 'CW_COMPOSE_DOWN_OPTIONS=--timeout ""'; do
  printf '%s\n' "$invalid" > "$work/invalid-compose-options/target/project/.env"
  : > "$CW_TEST_DOCKER_LOG"
  if run_watch "$work/invalid-compose-options"; then fail 'malformed options returned success'; fi
  grep -q 'Invalid CW_COMPOSE_' "$work/invalid-compose-options/output.log" || fail 'malformed options were not explained'
  if grep -Eq $'\tcompose (.* )?(pull|down|up)( |$)' "$CW_TEST_DOCKER_LOG"; then fail 'malformed options triggered deployment'; fi
done
printf '%s\n' 'CW_COMPOSE_DOWN_OPTIONS=--timeout 1' 'CW_COMPOSE_DOWN_OPTIONS=--timeout 2' > "$work/invalid-compose-options/target/project/.env"
: > "$CW_TEST_DOCKER_LOG"
if run_watch "$work/invalid-compose-options"; then fail 'duplicate down options returned success'; fi
grep -q 'Duplicate CW_COMPOSE_DOWN_OPTIONS' "$work/invalid-compose-options/output.log" || fail 'duplicate options were not explained'
if grep -Eq $'\tcompose (.* )?(pull|down|up)( |$)' "$CW_TEST_DOCKER_LOG"; then fail 'duplicate options triggered deployment'; fi
printf '%s\n' 'CW_COMPOSE_UP_OPTIONS=--timeout 10' > "$work/invalid-compose-options/target/project/.env"
run_watch "$work/invalid-compose-options" || fail 'corrected options did not retry'
[[ "$(up_count)" == 1 ]] || fail 'invalid options advanced the deployment checkpoint'
unset CW_TEST_DOCKER_ARGS_LOG
printf 'PASS: malformed and duplicate options fail before deployment and retry\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture image-options-invalid
printf '%s\n' 'CW_COMPOSE_DOWN_OPTIONS="unterminated' > "$work/image-options-invalid/target/project/.env"
export CW_TEST_IMAGE_MISMATCH_ID=container-id-1
if run_image_check "$work/image-options-invalid" '' --quiet; then fail 'invalid image-redeploy options returned success'; fi
grep -q 'Invalid CW_COMPOSE_DOWN_OPTIONS' "$work/image-options-invalid/image-check.log" || fail 'invalid image-redeploy options were not reported'
if grep -Eq $'\tcompose (.* )?(pull|down|up)( |$)' "$CW_TEST_DOCKER_LOG"; then fail 'invalid image-redeploy options triggered deployment'; fi
unset CW_TEST_IMAGE_MISMATCH_ID
printf 'PASS: image-mismatch redeployment rejects invalid options\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture shared-paths
mkdir "$work/shared-paths/author/shared files"
printf 'initial\n' > "$work/shared-paths/author/shared files/existing.conf"
printf 'initial\n' > "$work/shared-paths/author/shared[1].txt"
printf '# repository-root paths\nshared files\nshared[1].txt\nnew shared.txt\n' > "$work/shared-paths/author/project/.container-watch-paths"
git -C "$work/shared-paths/author" add .
git -C "$work/shared-paths/author" commit --quiet -m 'declare shared paths'
git -C "$work/shared-paths/author" push --quiet
run_watch "$work/shared-paths" || fail 'shared path declaration update failed'
: > "$CW_TEST_DOCKER_LOG"
for change in add modify delete literal add-file delete-file; do
  case "$change" in
    add) printf 'added\n' > "$work/shared-paths/author/shared files/new file.conf" ;;
    modify) printf 'modified\n' > "$work/shared-paths/author/shared files/existing.conf" ;;
    delete) git -C "$work/shared-paths/author" rm --quiet 'shared files/existing.conf' ;;
    literal) printf 'modified\n' > "$work/shared-paths/author/shared[1].txt" ;;
    add-file) printf 'added\n' > "$work/shared-paths/author/new shared.txt" ;;
    delete-file) git -C "$work/shared-paths/author" rm --quiet 'new shared.txt' ;;
  esac
  git -C "$work/shared-paths/author" add .
  git -C "$work/shared-paths/author" commit --quiet -m "$change shared path"
  git -C "$work/shared-paths/author" push --quiet
  : > "$CW_TEST_DOCKER_LOG"
  run_watch "$work/shared-paths" || fail "$change shared path update failed"
  [[ "$(up_count)" == 1 ]] || fail "$change shared path did not update exactly one project"
  grep -Eq $'/project\tcompose (.* )?up ' "$CW_TEST_DOCKER_LOG" || fail "$change shared path did not update its declaring project"
  : > "$CW_TEST_DOCKER_LOG"
  run_watch "$work/shared-paths" || fail "unchanged rerun after $change failed"
  [[ "$(up_count)" == 0 ]] || fail "unchanged rerun after $change redeployed"
done
printf 'unrelated\n' > "$work/shared-paths/author/shared1.txt"
git -C "$work/shared-paths/author" add .
git -C "$work/shared-paths/author" commit --quiet -m 'unrelated literal mismatch'
git -C "$work/shared-paths/author" push --quiet
run_watch "$work/shared-paths" || fail 'unrelated path update failed'
[[ "$(up_count)" == 0 ]] || fail 'literal declaration matched an unrelated path'
printf 'PASS: shared additions, modifications, deletions, spaces, and literal matching\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture shared-retry
printf 'shared.conf\n' > "$work/shared-retry/author/project/.container-watch-paths"
printf 'shared.conf\n' > "$work/shared-retry/author/other/.container-watch-paths"
printf 'initial\n' > "$work/shared-retry/author/shared.conf"
git -C "$work/shared-retry/author" add .
git -C "$work/shared-retry/author" commit --quiet -m 'declare shared file'
git -C "$work/shared-retry/author" push --quiet
run_watch "$work/shared-retry" || fail 'initial shared declarations failed'
printf 'changed\n' > "$work/shared-retry/author/shared.conf"
git -C "$work/shared-retry/author" add .
git -C "$work/shared-retry/author" commit --quiet -m 'change shared file'
git -C "$work/shared-retry/author" push --quiet
: > "$CW_TEST_DOCKER_LOG"
printf 'other\n' > "$CW_TEST_FAIL_UP_FILE"
if run_watch "$work/shared-retry"; then fail 'shared deployment failure returned success'; fi
rm "$CW_TEST_FAIL_UP_FILE"
run_watch "$work/shared-retry" || fail 'shared deployment retry failed'
[[ "$(grep -Ec $'/project\tcompose (.* )?up ' "$CW_TEST_DOCKER_LOG" || true)" == 1 ]] || fail 'successful shared project was redeployed on retry'
[[ "$(grep -Ec $'/other\tcompose (.* )?up ' "$CW_TEST_DOCKER_LOG" || true)" == 2 ]] || fail 'failed shared project was not retried independently'
printf 'PASS: shared path deployment retries independently\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture shared-subdirectory
printf 'shared file\n' > "$work/shared-subdirectory/author/project/.container-watch-paths"
printf 'initial\n' > "$work/shared-subdirectory/author/shared file"
git -C "$work/shared-subdirectory/author" add .
git -C "$work/shared-subdirectory/author" commit --quiet -m 'declare root file'
git -C "$work/shared-subdirectory/author" push --quiet
run_watch "$work/shared-subdirectory" "$work/shared-subdirectory/target/project" || fail 'subdirectory declaration update failed'
printf 'ignored-local-path\n' > "$work/shared-subdirectory/target/project/.container-watch-paths"
printf 'changed\n' > "$work/shared-subdirectory/author/shared file"
git -C "$work/shared-subdirectory/author" add .
git -C "$work/shared-subdirectory/author" commit --quiet -m 'change root file'
git -C "$work/shared-subdirectory/author" push --quiet
: > "$CW_TEST_DOCKER_LOG"
run_watch "$work/shared-subdirectory" "$work/shared-subdirectory/target/project" || fail 'subdirectory shared update failed'
[[ "$(up_count)" == 1 ]] || fail 'subdirectory target did not use committed root-relative declaration'
printf 'PASS: subdirectory target and committed shared declarations\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture shared-invalid
printf '../outside\n' > "$work/shared-invalid/author/project/.container-watch-paths"
git -C "$work/shared-invalid/author" add .
git -C "$work/shared-invalid/author" commit --quiet -m 'invalid shared path'
git -C "$work/shared-invalid/author" push --quiet
if run_watch "$work/shared-invalid"; then fail 'invalid shared path returned success'; fi
grep -q 'Invalid shared path' "$work/shared-invalid/output.log" || fail 'invalid shared path was not reported'
[[ "$(up_count)" == 0 ]] || fail 'invalid shared path triggered deployment'
printf 'shared.conf\n' > "$work/shared-invalid/author/project/.container-watch-paths"
git -C "$work/shared-invalid/author" add .
git -C "$work/shared-invalid/author" commit --quiet -m 'fix shared path'
git -C "$work/shared-invalid/author" push --quiet
run_watch "$work/shared-invalid" || fail 'fixed shared declaration did not retry'
[[ "$(up_count)" == 1 ]] || fail 'invalid shared declaration advanced the checkpoint'
printf 'PASS: invalid shared declarations fail and retain checkpoint\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture subdirectory
run_watch "$work/subdirectory" "$work/subdirectory/target/project" || fail 'initial subdirectory run returned an error'
[[ "$(up_count)" == 0 ]] || fail 'initial unchanged checkout deployed a project'
push_change "$work/subdirectory"
run_watch "$work/subdirectory" "$work/subdirectory/target/project" || fail 'subdirectory update returned an error'
[[ "$(up_count)" == 1 ]] || fail 'subdirectory target did not deploy its changed project'
printf 'PASS: first run and repository subdirectory target\n'

: > "$CW_TEST_DOCKER_LOG"
export CW_TEST_REPLICAS=2
export CW_TEST_IMAGE_MISMATCH_ID=container-id-2
export CW_TEST_IMAGE_ACTUAL=example:old
new_fixture image-no
run_image_check "$work/image-no" n || fail 'negative image mismatch prompt returned an error'
[[ "$(up_count)" == 0 ]] || fail 'negative image mismatch answer redeployed the project'
grep -q 'inspect --format {{.Config.Image}} container-id-1' "$CW_TEST_DOCKER_LOG" || fail 'first running replica image was not inspected'
grep -q 'inspect --format {{.Config.Image}} container-id-2' "$CW_TEST_DOCKER_LOG" || fail 'second running replica image was not inspected'
if grep -q $'\tpull example:one' "$CW_TEST_DOCKER_LOG"; then
  fail 'a name mismatch triggered an unnecessary image pull'
fi
printf 'PASS: mixed replica mismatch and negative prompt answer\n'

: > "$CW_TEST_DOCKER_LOG"
new_fixture image-yes
run_image_check "$work/image-yes" y || fail 'positive image mismatch prompt returned an error'
[[ "$(up_count)" == 1 ]] || fail 'positive image mismatch answer did not redeploy exactly once'
grep -q 'inspect --format {{.Config.Image}} container-id-1' "$CW_TEST_DOCKER_LOG" || fail 'first replica was skipped before mismatch handling'
grep -q 'inspect --format {{.Config.Image}} container-id-2' "$CW_TEST_DOCKER_LOG" || fail 'mixed second replica was not inspected'
printf 'PASS: positive mismatch prompt answer\n'

: > "$CW_TEST_DOCKER_LOG"
unset CW_TEST_IMAGE_MISMATCH_ID CW_TEST_IMAGE_ACTUAL
export CW_TEST_CONFIG_SERVICES=$'api-v1\napi.v1'
export CW_TEST_RUNNING_SERVICES='api.v1'
export CW_TEST_CONFIG_SERVICES_JSON='{"api-v1":{"image":"example:wrong"},"api.v1":{"image":"example:one"}}'
export CW_TEST_EXPECTED_IMAGE=example:one
new_fixture dotted-service
if ! run_image_check "$work/dotted-service" n; then
  cat "$work/dotted-service/image-check.log" >&2
  fail 'dotted service image check returned an error'
fi
if grep -q '\[MISMATCH\]' "$work/dotted-service/image-check.log"; then
  cat "$work/dotted-service/image-check.log" >&2
  fail 'dotted service name matched a different Compose service image'
fi
grep -q 'Expected image: example:one' "$work/dotted-service/image-check.log" || fail 'dotted service image was not selected exactly'
unset CW_TEST_CONFIG_SERVICES CW_TEST_RUNNING_SERVICES CW_TEST_CONFIG_SERVICES_JSON
printf 'PASS: Compose service names are matched literally during image checks\n'

: > "$CW_TEST_DOCKER_LOG"
unset CW_TEST_IMAGE_MISMATCH_ID CW_TEST_IMAGE_ACTUAL
export CW_TEST_EXPECTED_IMAGE=example:latest
export CW_TEST_DRIFT_CONTAINER_ID=container-id-2
export CW_TEST_DRIFT_CURRENT_ID=image-old
new_fixture image-drift
run_image_check "$work/image-drift" '' --quiet || fail 'quiet image-ID drift check returned an error'
[[ "$(up_count)" == 1 ]] || fail 'quiet image-ID drift did not redeploy exactly once'
if grep -q 'Redeploy project .*\[y/N\]' "$work/image-drift/image-check.log"; then fail 'quiet mode displayed a redeployment prompt'; fi
image_pull_count="$(grep -c $'\tpull example:latest' "$CW_TEST_DOCKER_LOG" || true)"
[[ "$image_pull_count" == 1 ]] || fail 'image-ID drift did not perform exactly one allowed tag pull'
grep -q 'inspect --format {{.Image}} container-id-1' "$CW_TEST_DOCKER_LOG" || fail 'first replica image ID was not inspected'
grep -q 'inspect --format {{.Image}} container-id-2' "$CW_TEST_DOCKER_LOG" || fail 'second replica image ID drift was not inspected'
printf 'PASS: scaled image-ID drift and quiet redeployment\n'

: > "$CW_TEST_DOCKER_LOG"
export CW_TEST_EXPECTED_IMAGE=example:two
new_fixture image-inspection-failure
run_watch "$work/image-inspection-failure" || fail 'initial image-inspection fixture run returned an error'
push_change "$work/image-inspection-failure"
touch "$CW_TEST_FAIL_IMAGE_INSPECT_FILE"
if run_image_check "$work/image-inspection-failure" '' --quiet; then
  fail 'container image inspection failure returned success'
fi
grep -q 'Unable to inspect image for container' "$work/image-inspection-failure/image-check.log" || fail 'container image inspection failure was not reported'
rm "$CW_TEST_FAIL_IMAGE_INSPECT_FILE"
run_watch "$work/image-inspection-failure" || fail 'image-inspection retry returned an error'
[[ "$(up_count)" == 2 ]] || fail 'failed image inspection advanced the deployment checkpoint'
printf 'PASS: image inspection failure and checkpoint retry\n'

: > "$CW_TEST_DOCKER_LOG"
export CW_TEST_EXPECTED_IMAGE=example:latest
new_fixture image-pull-failure
run_watch "$work/image-pull-failure" || fail 'initial image-pull fixture run returned an error'
printf 'services:\n  app:\n    image: example:latest\n  stopped:\n    image: example:one\n' > "$work/image-pull-failure/author/project/compose.yml"
git -C "$work/image-pull-failure/author" add .
git -C "$work/image-pull-failure/author" commit --quiet -m latest
git -C "$work/image-pull-failure/author" push --quiet
touch "$CW_TEST_FAIL_PULL_FILE"
if run_image_check "$work/image-pull-failure" '' --quiet; then
  fail 'image pull failure returned success'
fi
grep -q 'Image pull failed for example:latest' "$work/image-pull-failure/image-check.log" || fail 'image pull failure was not reported'
rm "$CW_TEST_FAIL_PULL_FILE"
run_watch "$work/image-pull-failure" || fail 'image-pull retry returned an error'
[[ "$(up_count)" == 2 ]] || fail 'failed image pull advanced the deployment checkpoint'
printf 'PASS: image pull failure and checkpoint retry\n'

: > "$CW_TEST_DOCKER_LOG"
export CW_TEST_EXPECTED_IMAGE=example:one
new_fixture ignored-project
run_image_check "$work/ignored-project" '' --ignore-project project || fail 'ignored project image check returned an error'
if grep -q 'inspect --format' "$CW_TEST_DOCKER_LOG"; then
  fail 'ignored project performed replica image inspection'
fi
new_fixture ignored-image
run_image_check "$work/ignored-image" '' --ignore-images example:one || fail 'ignored image check returned an error'
if grep -q 'inspect --format' "$CW_TEST_DOCKER_LOG"; then
  fail 'ignored image performed replica image inspection'
fi
[[ "$(up_count)" == 0 ]] || fail 'an excluded image or project was redeployed'
printf 'PASS: image and project exclusions\n'
unset CW_TEST_IMAGE_MISMATCH_ID CW_TEST_IMAGE_ACTUAL CW_TEST_EXPECTED_IMAGE CW_TEST_DRIFT_CONTAINER_ID CW_TEST_DRIFT_CURRENT_ID
export CW_TEST_REPLICAS=1

: > "$CW_TEST_DOCKER_LOG"
export CW_TEST_EXPECTED_IMAGE=example:v1
export CW_TEST_DRIFT_CONTAINER_ID=container-id-1
export CW_TEST_DRIFT_CURRENT_ID=image-pinned-old
new_fixture check-all-image-ids
run_image_check "$work/check-all-image-ids" '' --quiet --check-all-image-ids || fail 'pinned image ID check returned an error'
grep -q $'\tpull example:v1' "$CW_TEST_DOCKER_LOG" || fail '--check-all-image-ids did not pull a pinned tag'
[[ "$(up_count)" == 1 ]] || fail '--check-all-image-ids did not redeploy a drifted pinned image'
unset CW_TEST_EXPECTED_IMAGE CW_TEST_DRIFT_CONTAINER_ID CW_TEST_DRIFT_CURRENT_ID
printf 'PASS: --check-all-image-ids pulls pinned tags and redeploys drift\n'