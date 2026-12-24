#!/usr/bin/env bash
set -euo pipefail

test_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CW_TEST_REAL_DOCKER="$(command -v docker)"
export CW_TEST_REAL_DOCKER

if ! "$CW_TEST_REAL_DOCKER" image inspect busybox:latest >/dev/null 2>&1; then
  printf 'SKIP: busybox:latest is not available locally\n'
  exit 0
fi

work="$(mktemp -d)"
script="$test_dir/../container-watch.sh"
cd "$work"
unset COMPOSE_PROJECT_NAME
export CONTAINER_WATCH_REPO="$work/missing-self-update.git"
export CW_TEST_PROJECT_NAME="containerwatchtest${BASHPID}${RANDOM}"
test_image="containerwatchtest${BASHPID}${RANDOM}:latest"
drift_image="${test_image%:*}:drift"
export PATH="$test_dir/integration-bin:$PATH"
compose_file="$work/target/project/compose.yml"
override_file="$work/target/project/compose.override.yml"
removed_compose_file="$work/target/removed/project/compose.yml"
removed_container_id=''
drift_container_id=''
real_compose() {
  "$CW_TEST_REAL_DOCKER" compose -f "$compose_file" -f "$override_file" "$@"
}
cleanup() {
  if [[ -f "$compose_file" ]]; then
    real_compose down --remove-orphans >/dev/null 2>&1 || true
  fi
  if [[ -n "$removed_container_id" ]]; then
    "$CW_TEST_REAL_DOCKER" rm -f "$removed_container_id" >/dev/null 2>&1 || true
  fi
  if [[ -n "$drift_container_id" ]]; then
    "$CW_TEST_REAL_DOCKER" rm -f "$drift_container_id" >/dev/null 2>&1 || true
  fi
  "$CW_TEST_REAL_DOCKER" image rm "$test_image" >/dev/null 2>&1 || true
  "$CW_TEST_REAL_DOCKER" image rm "$drift_image" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  if [[ -f "$work/output.log" ]]; then
    cat "$work/output.log" >&2
  fi
  exit 1
}

write_compose() {
  local revision="$1"
  local health="$2"
  local image="${3:-}"
  local pull_policy="${4:-}"
  if [[ -z "$image" ]]; then image="\${CW_TEST_IMAGE:-busybox:latest}"; fi
  {
    printf '%s\n' "name: \${CW_TEST_PROJECT_NAME}" 'services:' '  app:' "    image: $image"
    if [[ -n "$pull_policy" ]]; then printf '    pull_policy: %s\n' "$pull_policy"; fi
    printf '%s\n' '    command: sleep 3600' '    labels:' "      test.revision: $revision"
    if [[ "$health" == unhealthy ]]; then
      printf '%s\n' '    healthcheck:' '      test: ["CMD", "false"]' '      interval: 1s' '      timeout: 1s' '      retries: 1'
    fi
    printf '%s\n' '  stopped:' '    image: busybox:latest' '    command: sleep 3600'
  } > "$work/author/project/compose.yml"
}

commit_change() {
  git -C "$work/author" add .
  git -C "$work/author" commit --quiet -m "$1"
  git -C "$work/author" push --quiet
}

run_watch() {
  bash "$script" --quiet --force-run --health-timeout 8 --health-interval 1 --target "$work/target" > "$work/output.log" 2>&1
}

run_image_check() {
  bash "$script" --quiet --force-run --check-images --health-timeout 8 --health-interval 1 --target "$work/target" > "$work/output.log" 2>&1
}

run_image_id_check() {
  bash "$script" --quiet --force-run --check-images --check-all-image-ids --health-timeout 8 --health-interval 1 --target "$work/target" > "$work/output.log" 2>&1
}

run_interactive_image_check() {
  printf 'n\n' | bash "$script" --force-run --check-images --target "$work/target" > "$work/output.log" 2>&1
}

run_prune_check() {
  bash "$script" --quiet --force-run --prune-images --health-timeout 8 --health-interval 1 --target "$work/target" > "$work/output.log" 2>&1
}

git init --quiet --bare "$work/origin.git"
git clone --quiet "$work/origin.git" "$work/author" 2>/dev/null
git -C "$work/author" config user.name 'Container Watch Test'
git -C "$work/author" config user.email test@example.invalid
mkdir "$work/author/project"
"$CW_TEST_REAL_DOCKER" image tag busybox:latest "$test_image"
write_compose initial healthy
printf 'shared settings\n' > "$work/author/project/.container-watch-paths"
printf 'initial\n' > "$work/author/shared settings"
git -C "$work/author" add .
printf 'services:\n  app:\n    labels:\n      test.override: applied\n' > "$work/author/project/compose.override.yml"
git -C "$work/author" add .
git -C "$work/author" commit --quiet -m initial
git -C "$work/author" push --quiet -u origin HEAD
git clone --quiet "$work/origin.git" "$work/target"
real_compose up -d --pull never --scale app=2 app
cp "$compose_file" "$work/original-compose.yml"
export CW_TEST_INLINE_LOG="$work/inline-wrapper.log"
printf '%s\n' 'x-container-watch:' '  wrapper: |' "    printf \"inline\\n\" >> \"\$CW_TEST_INLINE_LOG\"" "    exec docker compose \"\$@\"" >> "$compose_file"
bash "$script" --enable-compose-wrappers --dry-run --target "$work/target" > "$work/output.log" 2>&1 || fail 'real Compose inline wrapper inspection failed'
grep -qx 'inline' "$CW_TEST_INLINE_LOG" || fail 'real Compose inline wrapper was not executed'
cp "$work/original-compose.yml" "$compose_file"
unset CW_TEST_INLINE_LOG
printf 'PASS: real Compose inline wrapper parsing and execution\n'
run_image_check || fail 'scaled running replicas failed image consistency check'
printf 'CW_TEST_IMAGE=docker.io/library/busybox:latest\n' > "$work/target/.env"
printf 'CW_TEST_IMAGE=busybox:latest\n' > "$work/target/project/.env"
run_interactive_image_check || fail 'image check with distinct target and project environments failed'
if grep -q '\[MISMATCH\]' "$work/output.log"; then
  fail 'image inspection used a different .env context from the project deployment'
fi
rm "$work/target/.env" "$work/target/project/.env"
printf 'PASS: image inspection uses the project .env context\n'
printf 'CW_TEST_IMAGE=%s\n' "$test_image" > "$work/target/project/.env"
run_image_check || fail 'image mismatch redeployment failed'
mapfile -t container_ids < <(real_compose ps -q app)
[[ ${#container_ids[@]} -eq 2 ]] || fail 'image mismatch redeployment did not preserve two replicas'
for container_id in "${container_ids[@]}"; do
  [[ "$("$CW_TEST_REAL_DOCKER" inspect --format '{{.Config.Image}}' "$container_id")" == "$test_image" ]] || fail 'image mismatch did not redeploy with the configured image'
done
drift_container_id="$("$CW_TEST_REAL_DOCKER" create busybox:latest /bin/true)"
"$CW_TEST_REAL_DOCKER" commit "$drift_container_id" "$drift_image" >/dev/null
"$CW_TEST_REAL_DOCKER" rm "$drift_container_id" >/dev/null
drift_container_id=''
before_drift_ids="$(real_compose ps -q app | sort)"
"$CW_TEST_REAL_DOCKER" image tag "$drift_image" "$test_image"
run_image_id_check || fail 'image ID drift redeployment failed'
mapfile -t container_ids < <(real_compose ps -q app)
[[ ${#container_ids[@]} -eq 2 ]] || fail 'image ID drift redeployment did not preserve two replicas'
[[ "$(printf '%s\n' "${container_ids[@]}" | sort)" != "$before_drift_ids" ]] || fail 'image ID drift did not recreate the running replicas'
expected_image_id="$("$CW_TEST_REAL_DOCKER" image inspect --format '{{.Id}}' "$test_image")"
for container_id in "${container_ids[@]}"; do
  [[ "$("$CW_TEST_REAL_DOCKER" inspect --format '{{.Image}}' "$container_id")" == "$expected_image_id" ]] || fail 'image ID drift did not deploy the updated image'
done
printf 'PASS: real image ID drift redeploys all running replicas\n'
rm "$work/target/project/.env"
printf 'PASS: real image mismatch redeploys all running replicas\n'
mapfile -t container_ids < <(real_compose ps -q app)
for container_id in "${container_ids[@]}"; do
  [[ "$("$CW_TEST_REAL_DOCKER" inspect --format '{{index .Config.Labels "test.override"}}' "$container_id")" == applied ]] || fail 'real Compose did not merge the selected override file'
done
printf 'PASS: real Compose scaled replica image check\n'

original_container_ids="$(real_compose ps -q app | sort)"
bash "$script" --quiet --force-run --force-all --health-timeout 8 --health-interval 1 --target "$work/target" > "$work/output.log" 2>&1 || fail 'force-all failed'
mapfile -t forced_container_ids < <(real_compose ps -q app)
[[ ${#forced_container_ids[@]} -eq 2 ]] || fail 'force-all did not preserve two replicas'
for container_id in "${forced_container_ids[@]}"; do
  if grep -Fxq "$container_id" <<< "$original_container_ids"; then
    fail 'force-all left an original replica running'
  fi
done
[[ "$(real_compose ps --status running --services)" == app ]] || fail 'force-all started a stopped service'
printf 'PASS: real Compose force-all recreates running replicas\n'

printf 'changed\n' > "$work/author/shared settings"
commit_change 'update shared settings'
run_watch || fail 'shared file update failed'
grep -q 'Updating project: project' "$work/output.log" || fail 'shared file did not trigger a project update'
mapfile -t shared_container_ids < <(real_compose ps -q app)
[[ ${#shared_container_ids[@]} -eq 2 ]] || fail 'shared update did not preserve two replicas'
[[ "$(real_compose ps --status running --services)" == app ]] || fail 'shared update started a stopped service'
run_watch || fail 'unchanged shared update rerun failed'
if grep -q 'Updating project: project' "$work/output.log"; then
  fail 'unchanged shared update was repeated'
fi
printf 'PASS: real Compose shared file update\n'

write_compose updated healthy
commit_change update
run_watch || fail 'normal update failed'
mapfile -t container_ids < <(real_compose ps -q app)
[[ ${#container_ids[@]} -eq 2 ]] || fail 'normal update did not preserve two app replicas'
for container_id in "${container_ids[@]}"; do
  revision="$("$CW_TEST_REAL_DOCKER" inspect --format '{{index .Config.Labels "test.revision"}}' "$container_id")"
  [[ "$revision" == updated ]] || fail 'running replica did not receive the update'
done
running_services="$(real_compose ps --status running --services)"
[[ "$running_services" == app ]] || fail 'a previously stopped service was started'
updated_container_ids="${container_ids[*]}"
run_watch || fail 'unchanged rerun failed'
[[ "$(real_compose ps -q app | xargs)" == "$updated_container_ids" ]] || fail 'unchanged rerun recreated the replicas'
printf 'PASS: real Compose scaled update and stopped-service preservation\n'

write_compose unhealthy unhealthy
commit_change unhealthy
if run_watch; then
  fail 'unhealthy deployment returned success'
fi
mapfile -t container_ids < <(real_compose ps -q app)
[[ ${#container_ids[@]} -eq 2 ]] || fail 'unhealthy deployment did not retain two replicas'
for container_id in "${container_ids[@]}"; do
  [[ "$("$CW_TEST_REAL_DOCKER" inspect --format '{{.State.Health.Status}}' "$container_id")" == unhealthy ]] || fail 'test replica did not become unhealthy'
done
write_compose recovered healthy
commit_change recover
run_watch || fail 'recovery after unhealthy deployment failed'
mapfile -t container_ids < <(real_compose ps -q app)
[[ ${#container_ids[@]} -eq 2 ]] || fail 'recovery did not preserve two replicas'
for container_id in "${container_ids[@]}"; do
  [[ "$("$CW_TEST_REAL_DOCKER" inspect --format '{{index .Config.Labels "test.revision"}}' "$container_id")" == recovered ]] || fail 'pending deployment did not recover all replicas'
done
printf 'PASS: real Compose unhealthy deployment and recovery\n'

failed_image="containerwatchmissing${BASHPID}${RANDOM}:latest"
before_failed_deployment="$(real_compose ps -q app | sort)"
write_compose deployment-failure healthy "$failed_image" never
commit_change 'unavailable image'
if run_watch; then
  fail 'deployment with an unavailable image returned success'
fi
[[ "$(real_compose ps -q app | sort)" == "$before_failed_deployment" ]] || fail 'failed deployment replaced the running replicas'
write_compose recovered healthy
commit_change 'recover failed deployment'
run_watch || fail 'recovery after failed deployment failed'
printf 'PASS: real Compose deployment failure preserves replicas and retries successfully\n'

printf '%s\n' 'x-container-watch:' '  up-options: ["--timeout", "3"]' '  down-options: ["--timeout", "3"]' '  wrapper: '\''exec docker compose "$@"'\''' >> "$work/author/project/compose.yml"
printf '%s\n' 'x-container-watch:' '  down-options: ["--volumes"]' >> "$work/author/project/compose.override.yml"
commit_change 'configure compose options'
export CW_TEST_DOCKER_ARGS_LOG="$work/compose-options-args.log"
run_watch || fail 'inline up and down options failed with real Compose'
grep -Fq 'down --timeout 3 ' "$CW_TEST_DOCKER_ARGS_LOG" || fail 'real Compose did not receive primary down options'
grep -Fq 'up -d --no-deps --timeout 3 ' "$CW_TEST_DOCKER_ARGS_LOG" || fail 'real Compose did not receive primary up options'
if grep -Fq -- '--volumes' "$CW_TEST_DOCKER_ARGS_LOG"; then fail 'override settings affected real Compose options'; fi
unset CW_TEST_DOCKER_ARGS_LOG
mapfile -t container_ids < <(real_compose ps -q app)
[[ ${#container_ids[@]} -eq 2 ]] || fail 'explicit down and up did not restore both replicas'
[[ "$(real_compose ps --status running --services)" == app ]] || fail 'explicit down and up started a stopped service'
printf 'PASS: real Compose inline up and down options\n'

mkdir -p "$work/target/collision/project"
printf 'name: %s\nservices:\n  app:\n    image: busybox:latest\n    command: sleep 3600\n' "$CW_TEST_PROJECT_NAME" > "$work/target/collision/project/compose.yml"
before_collision="$(real_compose ps -q app | xargs)"
bash "$script" --quiet --force-run --force-all --depth 2 --target "$work/target" --ignore-project ./project > "$work/output.log" 2>&1 || fail 'stopped project blocked real Compose run'
grep -q 'Skipping project collision/project (no running containers' "$work/output.log" || fail 'stopped project was not reported'
[[ "$(real_compose ps -q app | xargs)" == "$before_collision" ]] || fail 'stopped project modified the existing replicas'
printf 'PASS: stopped project leaves running Compose replicas untouched\n'

mkdir -p "${removed_compose_file%/*}"
printf 'name: %s-removed\nservices:\n  app:\n    image: busybox:latest\n    command: sleep 3600\n' "$CW_TEST_PROJECT_NAME" > "$removed_compose_file"
"$CW_TEST_REAL_DOCKER" compose -f "$removed_compose_file" up -d --pull never app >/dev/null
removed_container_id="$("$CW_TEST_REAL_DOCKER" compose -f "$removed_compose_file" ps -q app)"
printf 'name: %s-removed\nservices:\n  remaining:\n    image: busybox:latest\n    command: sleep 3600\n' "$CW_TEST_PROJECT_NAME" > "$removed_compose_file"
run_watch || fail 'removed-service project blocked real Compose run'
[[ "$("$CW_TEST_REAL_DOCKER" inspect --format '{{.State.Running}}' "$removed_container_id")" == true ]] || fail 'removed service container was stopped or deleted'
printf 'PASS: removed Compose services leave existing containers untouched\n'

prune_container="$("$CW_TEST_REAL_DOCKER" create busybox:latest /bin/true)"
prune_image="$("$CW_TEST_REAL_DOCKER" commit "$prune_container")"
"$CW_TEST_REAL_DOCKER" rm "$prune_container" >/dev/null
"$CW_TEST_REAL_DOCKER" image inspect "$prune_image" >/dev/null 2>&1 || fail 'real dangling image fixture was not created'
run_prune_check || fail 'real Docker prune check failed'
if "$CW_TEST_REAL_DOCKER" image inspect "$prune_image" >/dev/null 2>&1; then
  fail 'real Docker prune did not remove the dangling image'
fi
printf 'PASS: real Docker daemon pruning removes a dangling image\n'