# container-watch.sh

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
NC='\033[0m'

TARGET_DIR="$(pwd)"
REPO_ROOT=""
LOCK_FILE="/tmp/container-watch.lock"
COMPOSE_SEARCH_DEPTH=1
SCRIPT_VERSION="1.2.1"
HEALTH_TIMEOUT_SECONDS=60
HEALTH_POLL_INTERVAL_SECONDS=2

FORCE_ALL=false
FORCE_RUN=false
FORCE_RESET=false
CHECK_IMAGES=false
PRUNE_IMAGES=false
QUIET=false
CHECK_ALL_IMAGE_IDS=false


IGNORE_IMAGES=()
IGNORE_PROJECTS=()

show_help() {
  cat <<EOF
Usage:
  ./container-watch.sh [options]

Options:
  -q, --quiet : Shuts up and runs the script
  -f, --force-run : Forces the script to run even if another instance is detected (bypasses locking)
  -a, --force-all : Forces redeployment of all running projects regardless of changes
  -d, --depth N : Sets how many directory levels deep to search for compose files (default: 1)
  --health-timeout N : Maximum seconds to wait for selected replicas to become ready (default: 60)
  --health-interval N : Seconds between readiness checks (default: 2)
  -i, --check-images : Checks all running containers against their expected images and redeploys if mismatches are found
  --check-all-image-ids : While checking images, pull and compare image IDs for all tags (not only latest)
  -p, --prune-images : Prunes dangling images after updates
  -t, --target DIR : Specifies the target directory to operate in (defaults to current directory)
  -v, --version : Shows script version and exits
  --force-reset : Automatically run git reset --hard if git pull fails and fast-forward isn't possible
  --ignore-images IMG... : Specifies images to ignore during consistency checks (can be repeated)
  --ignore-project PROJ... : Specifies project names to ignore during consistency checks (can be repeated)
  -h, --help : Shows this help message
EOF
}

log_info() {
  echo -e "${BLUE}[INFO]${NC} $*"
}

log_warn() {
  echo -e "${YELLOW}[WARN]${NC} $*"
}

log_error() {
  echo -e "${RED}[ERROR]${NC} $*"
}

log_success() {
  echo -e "${GREEN}[DONE]${NC} $*"
}

check_dependencies() {
  local deps=("git" "docker" "flock")

  for dep in "${deps[@]}"; do
    if ! command -v "$dep" >/dev/null 2>&1; then
      log_error "Missing dependency: $dep"
      exit 1
    fi
  done

  if ! docker compose version >/dev/null 2>&1; then
    log_error "Docker Compose plugin not available"
    exit 1
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -q|--quiet)
      QUIET=true
      shift
      ;;

    -f|--force-run)
      FORCE_RUN=true
      shift
      ;;

    -a|--force-all)
      FORCE_ALL=true
      shift
      ;;

    -d|--depth)
      shift
      if [[ $# -eq 0 || "$1" =~ ^- ]]; then
        log_error "Missing depth value for --depth"
        exit 1
      fi

      if ! [[ "$1" =~ ^[0-9]+$ ]]; then
        log_error "Depth must be a non-negative integer"
        exit 1
      fi

      COMPOSE_SEARCH_DEPTH="$1"
      shift
      ;;

    --health-timeout)
      shift
      if [[ $# -eq 0 || ! "$1" =~ ^[0-9]+$ ]]; then
        log_error "Health timeout must be a non-negative integer"
        exit 1
      fi
      HEALTH_TIMEOUT_SECONDS="$1"
      shift
      ;;

    --health-interval)
      shift
      if [[ $# -eq 0 || ! "$1" =~ ^[0-9]+$ || "$1" -eq 0 ]]; then
        log_error "Health interval must be a positive integer"
        exit 1
      fi
      HEALTH_POLL_INTERVAL_SECONDS="$1"
      shift
      ;;

    --force-reset)
      FORCE_RESET=true
      shift
      ;;

    -i|--check-images)
      CHECK_IMAGES=true
      shift
      ;;

    --check-all-image-ids)
      CHECK_ALL_IMAGE_IDS=true
      shift
      ;;

    -p|--prune-images)
      PRUNE_IMAGES=true
      shift
      ;;

    --ignore-images)
      shift
      while [[ $# -gt 0 && ! "$1" =~ ^- ]]; do
        IGNORE_IMAGES+=("$1")
        shift
      done
      ;;

    --ignore-project)
      shift
      while [[ $# -gt 0 && ! "$1" =~ ^- ]]; do
        IGNORE_PROJECTS+=("$1")
        shift
      done
      ;;

    -t|--target)
      shift
      if [[ $# -eq 0 || "$1" =~ ^- ]]; then
        log_error "Missing target directory for --target"
        exit 1
      fi
      TARGET_DIR="$1"
      shift
      ;;

    -h|--help)
      show_help
      exit 0
      ;;

    -v|--version)
      echo "container-watch.sh v$SCRIPT_VERSION"
      exit 0
      ;;

    *)
      log_error "Unknown argument: $1"
      exit 1
      ;;
  esac
done

acquire_lock() {
  exec 200>"$LOCK_FILE"

  if [[ "$FORCE_RUN" == true ]]; then
    log_warn "Bypassing lock"
    return
  fi

  if ! flock -n 200; then
    log_error "Another instance is already running"
    exit 1
  fi
}

sync_git() {
  git fetch origin

  local upstream
  upstream="$(git rev-parse --abbrev-ref --symbolic-full-name "@{u}" 2>/dev/null || true)"

  if [[ -z "$upstream" ]]; then
    log_error "No upstream tracking branch"
    exit 1
  fi

  if git pull --ff-only; then
    return
  fi

  if [[ "$FORCE_RESET" == true ]]; then
    git reset --hard "$upstream"
    return
  fi

  if [[ "$QUIET" == true ]]; then
    log_error "git pull failed and cannot fast-forward in quiet mode"
    exit 1
  fi

  read -rp "git pull failed. Reset hard to $upstream? This will discard local changes. You should be careful doing this, you could lose data. [y/N] " yn
  case "$yn" in
    [Yy]*)
      git reset --hard "$upstream"
      ;;
    *)
      log_error "Aborting because git pull failed"
      exit 1
      ;;
  esac
}

array_contains() {
  local seeking="$1"
  shift

  local item

  for item in "$@"; do
    [[ "$item" == "$seeking" ]] && return 0
  done

  return 1
}

is_latest_image() {
  local image="$1"

  if [[ "$image" == *@sha256:* ]]; then
    return 1
  fi

  image="${image%%@*}"
  local name="${image##*/}"

  if [[ "$name" == *:* ]]; then
    local tag="${name##*:}"
    [[ "$tag" == "latest" ]]
  else
    return 0
  fi
}

get_expected_service_image() {
  local compose_file="$1"
  local service_name="$2"

  docker compose -f "$compose_file" config 2>/dev/null | awk -v svc="$service_name" '
    /^services:[[:space:]]*$/ {
      in_services=1
      in_target=0
      next
    }

    in_services && /^[^[:space:]]/ {
      in_services=0
      in_target=0
    }

    !in_services {
      next
    }

    $0 ~ ("^  " svc ":[[:space:]]*$") {
      in_target=1
      next
    }

    in_target && $0 ~ /^  [^[:space:]][^:]*:[[:space:]]*$/ {
      in_target=0
    }

    in_target && $0 ~ /^    image:[[:space:]]*/ {
      sub(/^    image:[[:space:]]*/, "", $0)
      print $0
      exit
    }
  '
}

load_project_env_options() {
  local compose_dir="$1"

  COMPOSE_DOWN_OPTIONS=()
  COMPOSE_UP_OPTIONS=()

  local env_file="$compose_dir/.env"

  if [[ ! -f "$env_file" ]]; then
    return
  fi

  local down_opts
  local up_opts

  down_opts="$(grep '^CW_COMPOSE_DOWN_OPTIONS=' "$env_file" | cut -d '=' -f2- || true)"
  up_opts="$(grep '^CW_COMPOSE_UP_OPTIONS=' "$env_file" | cut -d '=' -f2- || true)"

  if [[ -n "$down_opts" ]]; then
    read -r -a COMPOSE_DOWN_OPTIONS <<< "$down_opts"
  fi

  if [[ -n "$up_opts" ]]; then
    read -r -a COMPOSE_UP_OPTIONS <<< "$up_opts"
  fi
}

discover_projects() {
  local max_file_depth
  max_file_depth=$((COMPOSE_SEARCH_DEPTH + 1))

  find . -maxdepth "$max_file_depth" -type f \( \
    -name "docker-compose.yml" -o \
    -name "docker-compose.yaml" -o \
    -name "compose.yml" -o \
    -name "compose.yaml" \
  \)
}

write_checkpoint() {
  local destination="$1"
  local commit="$2"
  local temporary

  temporary="$(mktemp "$STATE_DIR/.checkpoint.XXXXXX")"
  printf '%s\n' "$commit" > "$temporary"
  mv "$temporary" "$destination"
}

setup_deployment_state() {
  local git_dir
  local target_key

  git_dir="$(git rev-parse --absolute-git-dir)"
  target_key="$(printf '%s' "$TARGET_DIR" | git hash-object --stdin)"
  STATE_DIR="$git_dir/container-watch/$target_key"
  mkdir -p "$STATE_DIR/projects"

  if [[ ! -f "$STATE_DIR/baseline" ]]; then
    write_checkpoint "$STATE_DIR/baseline" "$(git rev-parse --verify HEAD)"
  fi
}

project_running() {
  local compose_file="$1"
  local containers

  if ! containers="$(docker compose -f "$compose_file" ps -q --status running)"; then
    log_error "Unable to determine running containers for $compose_file"
    return 2
  fi

  [[ -n "$containers" ]]
}

verify_health() {
  local compose_file="$1"
  shift

  local -a services=()
  local -a expected_counts=()
  local service
  local container_ids
  local container_id
  local state
  local expected_count
  local start_time="$SECONDS"
  local service_index
  local ready
  local reason=""
  local -a service_container_ids=()

  while [[ $# -gt 0 ]]; do
    services+=("$1")
    expected_counts+=("$2")
    shift 2
  done

  while true; do
    ready=true
    reason=""

    for (( service_index=0; service_index<${#services[@]}; service_index++ )); do
      service="${services[$service_index]}"
      expected_count="${expected_counts[$service_index]}"

      if ! container_ids="$(docker compose -f "$compose_file" ps --all -q "$service")"; then
        ready=false
        reason="Unable to list containers for service $service"
        continue
      fi

      service_container_ids=()
      if [[ -n "$container_ids" ]]; then
        mapfile -t service_container_ids <<< "$container_ids"
      fi

      if [[ ${#service_container_ids[@]} -ne "$expected_count" ]]; then
        ready=false
        reason="Service $service has ${#service_container_ids[@]} containers; expected $expected_count"
      fi

      for container_id in "${service_container_ids[@]}"; do
        if ! state="$(docker inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container_id")"; then
          ready=false
          reason="Unable to inspect container $container_id for service $service"
          continue
        fi

        if [[ "$state" != 'running healthy' && "$state" != 'running none' ]]; then
          ready=false
          reason="Container $container_id for service $service is not ready: $state"
        fi
      done
    done

    if [[ "$ready" == true ]]; then
      return 0
    fi

    if (( SECONDS - start_time >= HEALTH_TIMEOUT_SECONDS )); then
      log_error "Readiness timeout after ${HEALTH_TIMEOUT_SECONDS}s: $reason"
      return 1
    fi

    sleep "$HEALTH_POLL_INTERVAL_SECONDS"
  done
}

redeploy_project() {
  local compose_file="$1"
  local project_name="$2"
  local pending_file="${3:-}"

  local compose_dir
  compose_dir="$(dirname "$compose_file")"

  local compose_path="$TARGET_DIR/${compose_file#./}"
  local services
  local running_services=()
  local service
  local service_ids
  local service_count
  local pending_entry
  local service_index
  local -a service_id_array=()
  local -a replica_scales=()
  local -a service_expectations=()
  if [[ -n "$pending_file" && -f "$pending_file" ]]; then
    while IFS= read -r pending_entry; do
      [[ -z "$pending_entry" ]] && continue
      if [[ "$pending_entry" == *=* ]]; then
        service="${pending_entry%%=*}"
        service_count="${pending_entry#*=}"
      else
        service="$pending_entry"
        service_ids="$(docker compose -f "$compose_path" ps --status running -q "$service")"
        service_count=1
        if [[ -n "$service_ids" ]]; then
          service_id_array=()
          mapfile -t service_id_array <<< "$service_ids"
          service_count="${#service_id_array[@]}"
        fi
      fi
      running_services+=("$service")
      replica_scales+=("--scale" "$service=$service_count")
      service_expectations+=("$service" "$service_count")
    done < "$pending_file"
  else
    services="$(docker compose -f "$compose_path" ps --services --status running)"
    if [[ -z "$services" ]]; then
      log_error "No running services for project: $project_name"
      return 1
    fi
    mapfile -t running_services <<< "$services"

    for service in "${running_services[@]}"; do
      service_ids="$(docker compose -f "$compose_path" ps --status running -q "$service")"
      if [[ -z "$service_ids" ]]; then
        log_error "Unable to count running replicas for service: $service"
        return 1
      fi
      service_id_array=()
      mapfile -t service_id_array <<< "$service_ids"
      service_count="${#service_id_array[@]}"
      replica_scales+=("--scale" "$service=$service_count")
      service_expectations+=("$service" "$service_count")
    done

    if [[ -n "$pending_file" ]]; then
      local temporary
      temporary="$(mktemp "$STATE_DIR/.pending.XXXXXX")"
      for (( service_index=0; service_index<${#running_services[@]}; service_index++ )); do
        printf '%s=%s\n' "${running_services[$service_index]}" "${service_expectations[$((service_index * 2 + 1))]}"
      done > "$temporary"
      mv "$temporary" "$pending_file"
    fi
  fi

  if [[ ${#running_services[@]} -eq 0 ]]; then
    log_error "No services recorded for project: $project_name"
    return 1
  fi

  load_project_env_options "$compose_dir"

  log_info "Updating project: $project_name"

  (
    cd "$compose_dir"

    if ! docker compose -f "$compose_path" pull "${running_services[@]}"; then
      log_error "Image pull failed"
      exit 1
    fi

    if [[ ${#COMPOSE_DOWN_OPTIONS[@]} -gt 0 ]]; then
      docker compose -f "$compose_path" down "${COMPOSE_DOWN_OPTIONS[@]}"
    fi

    docker compose -f "$compose_path" up -d --no-deps \
      "${COMPOSE_UP_OPTIONS[@]}" "${replica_scales[@]}" "${running_services[@]}"

    if ! verify_health "$compose_path" "${service_expectations[@]}"; then
      log_error "Health verification failed"
      exit 1
    fi
  )

  log_success "Updated $project_name"
}

redeploy_for_image_issue() {
  local compose_file="$1"
  local project_name="$2"
  local yn=""

  if [[ "$QUIET" == true ]]; then
    redeploy_project "$compose_file" "$project_name"
    return
  fi

  if ! read -r -p "Redeploy project $project_name? [y/N] " yn; then
    yn=""
  fi

  case "$yn" in
    [Yy]*) redeploy_project "$compose_file" "$project_name" ;;
  esac
}

check_images() {
  log_info "Checking image consistency --check-images enabled"

  if [[ "$CHECK_ALL_IMAGE_IDS" == true ]]; then
    log_info "Image ID drift checks enabled for all image tags"
  fi

  local -a compose_files=()
  mapfile -t compose_files < <(discover_projects)

  local compose_file
  for compose_file in "${compose_files[@]}"; do
    local dir
    dir="$(dirname "$compose_file")"

    local project_name
    project_name="$(basename "$dir")"

    log_info "Inspecting compose file: $compose_file (project: $project_name)"

    if array_contains "$project_name" "${IGNORE_PROJECTS[@]}"; then
      log_info "Skipping project $project_name (ignored)"
      continue
    fi

    if ! project_running "$compose_file"; then
      log_info "Skipping project $project_name (no running containers)"
      continue
    fi

    log_info "Project $project_name is running; checking services"

    local services
    services="$(docker compose -f "$compose_file" config --services)"

    local -a service_list=()
    mapfile -t service_list <<< "$services"

    local svc
    for svc in "${service_list[@]}"; do
      [[ -z "$svc" ]] && continue

      log_info "Checking service: $project_name/$svc"

      local container_ids
      container_ids="$(docker compose -f "$compose_file" ps --status running -q "$svc")"

      if [[ -z "$container_ids" ]]; then
        log_info "Skipping service $project_name/$svc (not running)"
        continue
      fi

      local -a service_container_ids=()
      mapfile -t service_container_ids <<< "$container_ids"

      local expected
      expected="$(get_expected_service_image "$compose_file" "$svc")"

      if [[ -z "$expected" ]]; then
        log_warn "No expected image found for $project_name/$svc"
        continue
      fi

      if array_contains "$expected" "${IGNORE_IMAGES[@]}"; then
        log_info "Skipping image check for $project_name/$svc (ignored image: $expected)"
        continue
      fi

      local -a mismatched_ids=()
      local container_id
      local actual
      for container_id in "${service_container_ids[@]}"; do
        actual="$(docker inspect --format '{{.Config.Image}}' "$container_id")"
        log_info "Image compare for $project_name/$svc replica $container_id"
        log_info "Expected image: $expected"
        log_info "Running image:  $actual"
        if [[ "$expected" != "$actual" ]]; then
          mismatched_ids+=("$container_id:$actual")
        fi
      done

      if [[ ${#mismatched_ids[@]} -gt 0 ]]; then
        echo -e "${RED}[MISMATCH]${NC} $svc"
        echo "expected: $expected"
        for actual in "${mismatched_ids[@]}"; do
          echo "replica:  ${actual%%:*}"
          echo "actual:   ${actual#*:}"
        done

        redeploy_for_image_issue "$compose_file" "$project_name"

        break
      fi

      if [[ "$CHECK_ALL_IMAGE_IDS" == true ]] || is_latest_image "$expected"; then
        log_info "Checking pulled image ID drift for $project_name/$svc ($expected)"

        if docker pull "$expected" >/dev/null 2>&1; then
          local latest_image_id
          latest_image_id="$(docker inspect --format '{{.Id}}' "$expected" 2>/dev/null || true)"
          local -a drifted_ids=()
          local current_image_id
          for container_id in "${service_container_ids[@]}"; do
            current_image_id="$(docker inspect --format '{{.Image}}' "$container_id" 2>/dev/null || true)"
            log_info "Current image ID for $container_id: $current_image_id"
            if [[ -n "$current_image_id" && -n "$latest_image_id" && "$current_image_id" != "$latest_image_id" ]]; then
              drifted_ids+=("$container_id:$current_image_id")
            fi
          done
          log_info "Pulled image ID:  $latest_image_id"

          if [[ ${#drifted_ids[@]} -gt 0 ]]; then
            echo -e "${YELLOW}[LATEST]${NC} $svc is not using the latest image digest"
            for actual in "${drifted_ids[@]}"; do
              echo "replica:    ${actual%%:*}"
              echo "current id: ${actual#*:}"
            done
            echo "latest id:  $latest_image_id"

            redeploy_for_image_issue "$compose_file" "$project_name"

            break
          fi
        else
          log_warn "Unable to check latest image for $expected"
        fi
      else
        log_info "Skipping image ID drift check for $project_name/$svc (pinned tag and --check-all-image-ids not set)"
      fi
    done

    log_info "Finished checking project: $project_name"
  done
}

main_update_flow() {
  local updated_any=false
  local current_commit
  current_commit="$(git rev-parse --verify HEAD)"

  while read -r compose_file; do
    local dir
    dir="$(dirname "$compose_file")"

    local project_name
    project_name="$(basename "$dir")"

    if array_contains "$project_name" "${IGNORE_PROJECTS[@]}"; then
      continue
    fi

    local should_update=false
    local project_key
    local checkpoint
    local pending_file
    local baseline

    project_key="$(printf '%s' "$compose_file" | git hash-object --stdin)"
    checkpoint="$STATE_DIR/projects/$project_key"
    pending_file="$STATE_DIR/projects/$project_key.pending"

    if [[ ! -f "$pending_file" ]]; then
      local running_status
      if project_running "$compose_file"; then
        :
      else
        running_status=$?
        if [[ "$running_status" -eq 1 ]]; then
          continue
        fi
        return "$running_status"
      fi
    fi

    if [[ -f "$checkpoint" ]]; then
      baseline="$(<"$checkpoint")"
    else
      baseline="$(<"$STATE_DIR/baseline")"
    fi

    if [[ "$FORCE_ALL" == true || -f "$pending_file" ]]; then
      should_update=true
    else
      local diff_status
      if git diff --quiet "$baseline" "$current_commit" -- "$dir"; then
        should_update=false
      else
        diff_status=$?
        if [[ "$diff_status" -ne 1 ]]; then
          log_error "Unable to compare changes for $project_name"
          return "$diff_status"
        fi
        should_update=true
      fi
    fi

    if [[ "$should_update" == true ]]; then
      redeploy_project "$compose_file" "$project_name" "$pending_file"
      updated_any=true
    fi

    write_checkpoint "$checkpoint" "$current_commit"
    rm -f "$pending_file"
  done < <(discover_projects)

  if [[ "$updated_any" == false ]]; then
    log_info "No services updated"
  fi
}

prune_images() {
  log_info "Pruning dangling images"
  docker image prune -f
}

if [[ ! -d "$TARGET_DIR" ]]; then
  log_error "Target directory does not exist: $TARGET_DIR"
  exit 1
fi

cd "$TARGET_DIR"
TARGET_DIR="$(pwd)"
REPO_ROOT="$TARGET_DIR"

check_dependencies
acquire_lock
log_info "container-watch.sh v$SCRIPT_VERSION"
setup_deployment_state
sync_git

main_update_flow

if [[ "$CHECK_IMAGES" == true ]]; then
  check_images
fi

if [[ "$PRUNE_IMAGES" == true ]]; then
  prune_images
fi

log_success "Completed successfully"
exit 0