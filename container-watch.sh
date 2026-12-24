#!/usr/bin/env bash
# container-watch.sh

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
NC='\033[0m'

TARGET_DIR="$(pwd)"
COMPOSE_SEARCH_DEPTH=1
SCRIPT_VERSION="1.2.1"
HEALTH_TIMEOUT_SECONDS=60
HEALTH_POLL_INTERVAL_SECONDS=2

COMMIT_STEP=0
FORCE_ALL=false
FORCE_RUN=false
FORCE_RESET=false
CHECK_IMAGES=false
PRUNE_IMAGES=false
QUIET=false
CHECK_ALL_IMAGE_IDS=false
DRY_RUN=false
COMPOSE_WRAPPERS=false
SELF_UPDATE=false
SELF_UPDATE_REPO="${CONTAINER_WATCH_REPO:-https://github.com/steffaine/container-watch.git}"
SELF_UPDATE_REF=""
ORIGINAL_ARGS=("$@")


IGNORE_IMAGES=()
IGNORE_PROJECTS=()
INCLUDE_PROJECTS=()
IGNORED_PROJECT_PATHS=()
COMPOSE_FILES=()
PENDING_CHECKPOINTS=()
SKIPPED_STOPPED_PROJECTS=()
declare -A COMPOSE_INLINE_WRAPPERS=()

show_help() {
  cat <<EOF
Usage:
  ./container-watch.sh [options]

Options:
  -q, --quiet : Disable container-watch prompts and Git terminal credential prompts; auto-redeploy image mismatches (logs remain enabled)
  -f, --force-run : Forces the script to run even if another instance is detected (bypasses locking)
  -a, --force-all : Recreates running services in all non-ignored projects, regardless of changes
  -n, --dry-run : Preview actions without changing Git, Docker, or deployment state
  --enable-compose-wrappers : Allow per-project Compose-file and .container-watch-compose wrappers
  -c, --commit-step N : Pull and deploy N upstream commits at a time, oldest first, instead of jumping to the latest (default: 0 = all at once)
  -d, --depth N : Search project directories up to N levels below target (0-2147483646; default: 1)
  --health-timeout N : Maximum seconds to wait for selected replicas to become ready (default: 60)
  --health-interval N : Seconds between readiness checks (default: 2)
  -i, --check-images : Checks all running containers against their expected images and redeploys if mismatches are found
  --check-all-image-ids : While checking images, pull and compare image IDs for all tags (not only latest)
  -p, --prune-images : Prune dangling images across the Docker daemon after successful update and image checks
  -t, --target DIR : Specifies the target directory to operate in (defaults to current directory)
  -v, --version : Shows script version and exits
  --self-update : Replace this script with the upstream copy when its content differs (default: report only)
  --self-update-repo URL : Git repository to update from (default: $SELF_UPDATE_REPO; or set CONTAINER_WATCH_REPO)
  --self-update-ref REF : Branch or tag to update from (default: the repository's default branch)
  --force-reset : Reset a clean checkout to its upstream when branches have diverged (discards local commits)
  --ignore-images IMG... : Specifies images to ignore during consistency checks (can be repeated)
  --ignore-project PROJ... : Ignore target-relative project paths or unique directory names (can be repeated)
  --include-project PROJ... : Only process target-relative project paths or unique directory names (can be repeated)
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
  local deps=("git" "docker" "flock" "jq")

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

    -n|--dry-run)
      DRY_RUN=true
      shift
      ;;

    --enable-compose-wrappers)
      COMPOSE_WRAPPERS=true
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
      while [[ ${#COMPOSE_SEARCH_DEPTH} -gt 1 && "$COMPOSE_SEARCH_DEPTH" == 0* ]]; do
        COMPOSE_SEARCH_DEPTH="${COMPOSE_SEARCH_DEPTH#0}"
      done
      if [[ ${#COMPOSE_SEARCH_DEPTH} -gt 10 ]] ||
        { [[ ${#COMPOSE_SEARCH_DEPTH} -eq 10 ]] && [[ "$COMPOSE_SEARCH_DEPTH" -gt 2147483646 ]]; }; then
        log_error "Depth must not exceed 2147483646"
        exit 1
      fi
      shift
      ;;

    -c|--commit-step)
      shift
      if [[ $# -eq 0 || ! "$1" =~ ^[0-9]{1,6}$ ]]; then
        log_error "Commit step must be a non-negative integer (at most 6 digits)"
        exit 1
      fi
      COMMIT_STEP=$((10#$1))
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

    --include-project)
      shift
      if [[ $# -eq 0 || "$1" =~ ^- || -z "$1" ]]; then
        log_error "Missing project for --include-project"
        exit 1
      fi
      while [[ $# -gt 0 && ! "$1" =~ ^- ]]; do
        INCLUDE_PROJECTS+=("$1")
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

    --self-update)
      SELF_UPDATE=true
      shift
      ;;

    --self-update-repo)
      shift
      if [[ $# -eq 0 || -z "$1" || "$1" =~ ^- ]]; then
        log_error "Missing repository for --self-update-repo"
        exit 1
      fi
      SELF_UPDATE_REPO="$1"
      shift
      ;;

    --self-update-ref)
      shift
      if [[ $# -eq 0 || -z "$1" || "$1" =~ ^- ]]; then
        log_error "Missing ref for --self-update-ref"
        exit 1
      fi
      SELF_UPDATE_REF="$1"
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
  if [[ "$FORCE_RUN" == true ]]; then
    log_warn "Bypassing lock"
    return
  fi

  if ! exec 200<"$TARGET_DIR"; then
    log_error "Cannot open target directory for locking"
    return 1
  fi

  if ! flock -n 200; then
    log_error "Another instance is already running"
    exit 1
  fi
}

# Compares the git blob hash of this script with upstream's; replaces and re-execs on difference.
self_update() {
  local script_path tmp_dir upstream_file local_hash upstream_hash new_file prompt
  local -a clone_args=(--quiet --depth 1)

  if [[ "${CW_SELF_UPDATED:-}" == 1 ]]; then
    return 0
  fi
  script_path="$(readlink -f "${BASH_SOURCE[0]}")"
  if [[ "$DRY_RUN" == true ]]; then
    if [[ "$SELF_UPDATE" == true ]]; then
      log_info "Dry run: would check $SELF_UPDATE_REPO for a newer $(basename "$script_path")"
    fi
    return 0
  fi
  [[ -n "$SELF_UPDATE_REF" ]] && clone_args+=(--branch "$SELF_UPDATE_REF")
  prompt="${GIT_TERMINAL_PROMPT:-1}"
  [[ "$QUIET" == true || "$SELF_UPDATE" != true ]] && prompt=0
  tmp_dir="$(mktemp -d)" || { log_warn "Self-update skipped: cannot create temp directory"; return 0; }

  if ! GIT_TERMINAL_PROMPT="$prompt" git clone "${clone_args[@]}" -- "$SELF_UPDATE_REPO" "$tmp_dir" 2>/dev/null; then
    log_warn "Self-update skipped: cannot clone $SELF_UPDATE_REPO"
    rm -rf "$tmp_dir"
    return 0
  fi
  upstream_file="$tmp_dir/container-watch.sh"
  if [[ ! -f "$upstream_file" ]] || ! bash -n "$upstream_file" 2>/dev/null; then
    log_warn "Self-update skipped: upstream container-watch.sh is missing or invalid"
    rm -rf "$tmp_dir"
    return 0
  fi
  local_hash="$(git hash-object -- "$script_path")"
  upstream_hash="$(git hash-object -- "$upstream_file")"
  if [[ "$local_hash" == "$upstream_hash" ]]; then
    [[ "$SELF_UPDATE" == true ]] && log_info "Script is up to date (${local_hash:0:12})"
    rm -rf "$tmp_dir"
    return 0
  fi

  if [[ "$SELF_UPDATE" != true ]]; then
    log_info "A script update is available; run with --self-update to install it"
    rm -rf "$tmp_dir"
    return 0
  fi
  log_info "Updating script ${local_hash:0:12} -> ${upstream_hash:0:12}"
  if ! new_file="$(mktemp "$(dirname "$script_path")/.container-watch.XXXXXX")" ||
    ! cp -- "$upstream_file" "$new_file" ||
    ! chmod --reference="$script_path" "$new_file" ||
    ! mv -f -- "$new_file" "$script_path"; then
    log_warn "Self-update failed: cannot write $script_path"
    [[ -n "${new_file:-}" ]] && rm -f "$new_file"
    rm -rf "$tmp_dir"
    return 0
  fi
  rm -rf "$tmp_dir"
  export CW_SELF_UPDATED=1
  exec bash "$script_path" "${ORIGINAL_ARGS[@]}"
}

protect_running_script() {
  local target_commit="$1" repo_root script_path script_relative status
  [[ "$SELF_UPDATE" == true ]] && return 0
  repo_root="$(git rev-parse --show-toplevel)" || return 1
  repo_root="$(readlink -f "$repo_root")" || return 1
  script_path="$(readlink -f "${BASH_SOURCE[0]}")" || return 1
  case "$script_path" in
    "$repo_root"/*) script_relative="${script_path#"$repo_root"/}" ;;
    *) return 0 ;;
  esac
  if git diff --quiet --no-ext-diff HEAD "$target_commit" -- "$script_relative"; then
    return 0
  else
    status=$?
  fi
  if [[ "$status" -ne 1 ]]; then
    log_error "Cannot determine whether Git synchronization would update the running script"
  else
    log_error "Git synchronization would update the running script; use --self-update or run a copy outside the target checkout"
  fi
  return 1
}

sync_git() {
  local branch remote upstream head_commit upstream_commit status local_commits index_entries yn
  local GIT_TERMINAL_PROMPT="${GIT_TERMINAL_PROMPT:-1}"
  if [[ "$QUIET" == true ]]; then
    GIT_TERMINAL_PROMPT=0
  fi
  export GIT_TERMINAL_PROMPT
  branch="$(git symbolic-ref --quiet --short HEAD)" || {
    log_error "Cannot synchronize a detached HEAD; check out a branch with an upstream"
    return 1
  }
  remote="$(git config --get "branch.$branch.remote" || true)"
  if [[ -z "$remote" ]] || ! git config --get "branch.$branch.merge" >/dev/null; then
    log_error "No upstream tracking branch for $branch; configure one with git branch --set-upstream-to"
    return 1
  fi
  if ! git fetch "$remote"; then
    log_error "Failed to fetch upstream remote $remote; no reset was attempted"
    return 1
  fi
  upstream="$(git rev-parse --abbrev-ref --symbolic-full-name "@{u}" 2>/dev/null || true)"
  if [[ -z "$upstream" ]]; then
    log_error "Cannot resolve upstream tracking branch for $branch after fetching $remote"
    return 1
  fi
  head_commit="$(git rev-parse --verify 'HEAD^{commit}')" || return 1
  upstream_commit="$(git rev-parse --verify "${upstream}^{commit}")" || {
    log_error "Cannot resolve upstream commit $upstream"
    return 1
  }
  if git merge-base --is-ancestor "$head_commit" "$upstream_commit"; then
    status=0
  else
    status=$?
  fi
  if [[ "$status" -gt 1 ]]; then
    log_error "Cannot compare HEAD with $upstream; no reset was attempted"
    return 1
  fi
  if [[ "$status" -eq 1 ]]; then
    if git merge-base --is-ancestor "$upstream_commit" "$head_commit"; then
      status=0
    else
      status=$?
    fi
    if [[ "$status" -gt 1 ]]; then
      log_error "Cannot compare $upstream with HEAD; no reset was attempted"
      return 1
    fi
    if [[ "$status" -eq 1 ]]; then
      if ! git merge-base "$head_commit" "$upstream_commit" >/dev/null; then
        log_error "HEAD and $upstream have no common ancestor; no reset was attempted"
        return 1
      fi
      local_commits="$(git rev-list --count "$upstream_commit..$head_commit")" || return 1
      log_warn "HEAD and $upstream have diverged; resetting to $upstream_commit discards $local_commits local commit(s) from this branch"
      if [[ "$FORCE_RESET" != true ]]; then
        if [[ "$QUIET" == true ]]; then
          log_error "Diverged checkout requires --force-reset or an interactive confirmation"
          return 1
        fi
        if ! read -rp "Reset hard to $upstream_commit? [y/N] " yn; then
          log_error "No confirmation received; no reset was attempted"
          return 1
        fi
        case "$yn" in
          [Yy]*) ;;
          *) log_error "Reset declined; no reset was attempted"; return 1 ;;
        esac
      fi
      if ! status="$(git status --porcelain --untracked-files=all --ignored=matching --ignore-submodules=none)"; then
        log_error "Cannot inspect worktree; no reset was attempted"
        return 1
      fi
      if [[ -n "$status" ]]; then
        log_error "Worktree contains tracked, untracked, or ignored changes; preserve or remove them before resetting"
        return 1
      fi
      if ! index_entries="$(git ls-files -v)"; then
        log_error "Cannot inspect index flags; no reset was attempted"
        return 1
      fi
      if grep -q '^[a-zS] ' <<< "$index_entries"; then
        log_error "Index contains assume-unchanged or skip-worktree entries; inspect them before resetting"
        return 1
      fi
      protect_running_script "$upstream_commit" || return 1
      if ! git reset --no-recurse-submodules --hard "$upstream_commit"; then
        log_error "Reset to $upstream_commit failed; inspect the worktree and Git state"
        return 1
      fi
      return 0
    fi
  fi
  local pull_target="$upstream_commit" pending_commits
  if [[ "$COMMIT_STEP" -gt 0 ]]; then
    if ! pending_commits="$(git rev-list --first-parent --reverse "$head_commit..$upstream_commit")"; then
      log_error "Cannot list commits between HEAD and $upstream"
      return 1
    fi
    pull_target="$(sed -n "${COMMIT_STEP}p" <<< "$pending_commits")"
    [[ -n "$pull_target" ]] || pull_target="$upstream_commit"
  fi
  protect_running_script "$pull_target" || return 1
  if ! git pull --ff-only . "$pull_target"; then
    log_error "Failed to pull $upstream; no reset was attempted. Resolve the Git error and retry"
    return 1
  fi
}

preview_git() {
  local branch upstream head_commit upstream_commit local_commits
  branch="$(git symbolic-ref --quiet --short HEAD)" || {
    log_error "Cannot synchronize a detached HEAD; check out a branch with an upstream"
    return 1
  }
  if [[ -z "$(git config --get "branch.$branch.remote" || true)" ]] || ! git config --get "branch.$branch.merge" >/dev/null; then
    log_error "No upstream tracking branch for $branch; configure one with git branch --set-upstream-to"
    return 1
  fi
  log_info "Dry run: would fetch the configured remote and synchronize $branch; no network access or Git changes performed"
  upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null || true)"
  if [[ -z "$upstream" ]]; then
    log_warn "Dry run: upstream is not available locally; synchronization cannot be predicted"
    return 0
  fi
  head_commit="$(git rev-parse --verify 'HEAD^{commit}')" || return 1
  upstream_commit="$(git rev-parse --verify "${upstream}^{commit}")" || return 1
  if [[ "$head_commit" == "$upstream_commit" ]]; then
    log_info "Dry run: cached upstream $upstream matches HEAD; it may be stale"
  elif git merge-base --is-ancestor "$head_commit" "$upstream_commit"; then
    log_warn "Dry run: would fast-forward to cached $upstream ($upstream_commit), subject to fetch and worktree checks"
  elif git merge-base --is-ancestor "$upstream_commit" "$head_commit"; then
    log_info "Dry run: HEAD is ahead of cached $upstream; local commits would be retained"
  elif git merge-base "$head_commit" "$upstream_commit" >/dev/null; then
    local_commits="$(git rev-list --count "$upstream_commit..$head_commit")" || return 1
    log_warn "Dry run: cached $upstream has diverged; a reset to $upstream_commit would discard $local_commits local commit(s) and requires authorization and a clean worktree"
  else
    log_warn "Dry run: HEAD and cached $upstream have no common ancestor; synchronization would fail unless fetching changes this"
  fi
  if [[ "$head_commit" != "$upstream_commit" ]]; then
    log_warn "Dry run: project actions use the current checkout, not the upstream tree; cached upstream may be stale"
  fi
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

  run_compose "$compose_file" config --format json 2>/dev/null |
    jq -r --arg service "$service_name" '.services[$service].image // ""'
}

# Logs, per running container of each service, the image it runs vs. what the compose file specifies.
log_service_images() {
  local stage="$1" project="$2" compose_file="$3"
  shift 3
  local service expected container_id running_ref running_id

  for service in "$@"; do
    expected="$(get_expected_service_image "$compose_file" "$service" || true)"
    while IFS= read -r container_id; do
      [[ -n "$container_id" ]] || continue
      running_ref="$(docker inspect --format '{{.Config.Image}}' "$container_id" 2>/dev/null || true)"
      running_id="$(docker inspect --format '{{.Image}}' "$container_id" 2>/dev/null || true)"
      log_info "[$stage] $project/$service ($container_id): container image is ${running_ref:-unknown} (${running_id:-unknown}); compose file specifies ${expected:-<no image>}"
    done < <(run_compose "$compose_file" ps --status running -q "$service" 2>/dev/null || true)
  done
}

# Logs the local image ID of each service's compose-specified image after a pull.
log_pulled_images() {
  local project="$1" compose_file="$2"
  shift 2
  local service expected pulled_id

  for service in "$@"; do
    expected="$(get_expected_service_image "$compose_file" "$service" || true)"
    [[ -n "$expected" ]] || continue
    pulled_id="$(docker inspect --format '{{.Id}}' "$expected" 2>/dev/null || true)"
    log_info "[pulled] $project/$service: pulled image $expected (${pulled_id:-unknown})"
  done
}

parse_compose_options() {
  local value="$1"
  local character quote='' token='' started=false
  local index closing=-1
  PARSED_OPTIONS=()

  if [[ "$value" == \"* || "$value" == \'* ]]; then
    quote="${value:0:1}"
    for (( index=1; index<${#value}; index++ )); do
      character="${value:index:1}"
      if [[ "$character" == \\ && "$quote" == '"' ]]; then
        index=$((index + 1))
      elif [[ "$character" == "$quote" ]]; then
        closing="$index"
        break
      fi
    done
    if (( closing == ${#value} - 1 )); then
      value="${value:1:${#value}-2}"
    fi
  fi

  quote=''
  for (( index=0; index<${#value}; index++ )); do
    character="${value:index:1}"
    if [[ "$character" == $'\r' ]]; then
      return 1
    elif [[ "$quote" == "'" ]]; then
      if [[ "$character" == "'" ]]; then quote=''; else token+="$character"; fi
    elif [[ "$character" == \\ ]]; then
      index=$((index + 1))
      if (( index >= ${#value} )); then return 1; fi
      token+="${value:index:1}"
      started=true
    elif [[ -n "$quote" ]]; then
      if [[ "$character" == "$quote" ]]; then quote=''; else token+="$character"; fi
    elif [[ "$character" == "'" || "$character" == '"' ]]; then
      quote="$character"
      started=true
    elif [[ "$character" == ' ' || "$character" == $'\t' ]]; then
      if [[ "$started" == true ]]; then
        [[ -n "$token" ]] || return 1
        PARSED_OPTIONS+=("$token")
        token=''
        started=false
      fi
    else
      token+="$character"
      started=true
    fi
  done
  [[ -z "$quote" ]] || return 1
  if [[ "$started" == true ]]; then
    [[ -n "$token" ]] || return 1
    PARSED_OPTIONS+=("$token")
  fi
}

load_project_env_options() {
  local compose_dir="$1"

  COMPOSE_DOWN_OPTIONS=()
  COMPOSE_UP_OPTIONS=()

  local env_file="$compose_dir/.env"

  if [[ ! -f "$env_file" ]]; then
    return
  fi

  local line name value
  local up_seen=false down_seen=false
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      CW_COMPOSE_UP_OPTIONS=*)
        name=CW_COMPOSE_UP_OPTIONS
        if [[ "$up_seen" == true ]]; then
          log_error "Duplicate $name in $env_file"
          return 1
        fi
        up_seen=true
        ;;
      CW_COMPOSE_DOWN_OPTIONS=*)
        name=CW_COMPOSE_DOWN_OPTIONS
        if [[ "$down_seen" == true ]]; then
          log_error "Duplicate $name in $env_file"
          return 1
        fi
        down_seen=true
        ;;
      *) continue ;;
    esac
    value="${line#*=}"
    if ! parse_compose_options "$value"; then
      log_error "Invalid $name in $env_file"
      return 1
    fi
    if [[ "$name" == CW_COMPOSE_UP_OPTIONS ]]; then
      COMPOSE_UP_OPTIONS=("${PARSED_OPTIONS[@]}")
    else
      COMPOSE_DOWN_OPTIONS=("${PARSED_OPTIONS[@]}")
    fi
  done < "$env_file"
}

discover_projects() {
  local max_file_depth
  local projects
  local compose_file
  local compose_dir
  local compose_name
  local expected_override
  local candidate
  local project_dir
  local override_file
  local -a primary_order=()
  local -A primary_by_dir=()
  local -A primary_count_by_dir=()
  local -A override_by_dir=()
  local -A override_count_by_dir=()
  max_file_depth=$((COMPOSE_SEARCH_DEPTH + 1))

  if ! projects="$(find . -maxdepth "$max_file_depth" -type f \( \
    -name "docker-compose.yml" -o \
    -name "docker-compose.yaml" -o \
    -name "compose.yml" -o \
    -name "compose.yaml" -o \
    -name "docker-compose.override.yml" -o \
    -name "docker-compose.override.yaml" -o \
    -name "compose.override.yml" -o \
    -name "compose.override.yaml" \
  \))"; then
    log_error "Project discovery failed under $TARGET_DIR" >&2
    return 1
  fi

  while IFS= read -r candidate; do
    [[ -z "$candidate" ]] && continue
    compose_dir="${candidate%/*}"
    compose_name="${candidate##*/}"
    case "$compose_name" in
      compose.yml|compose.yaml|docker-compose.yml|docker-compose.yaml)
        primary_order+=("$candidate")
        primary_by_dir["$compose_dir"]="$candidate"
        primary_count_by_dir["$compose_dir"]=$(( ${primary_count_by_dir[$compose_dir]:-0} + 1 ))
        ;;
      compose.override.yml|compose.override.yaml|docker-compose.override.yml|docker-compose.override.yaml)
        override_by_dir["$compose_dir"]="$candidate"
        override_count_by_dir["$compose_dir"]=$(( ${override_count_by_dir[$compose_dir]:-0} + 1 ))
        ;;
    esac
  done <<< "$projects"

  for compose_file in "${primary_order[@]}"; do
    compose_dir="${compose_file%/*}"
    if (( primary_count_by_dir[$compose_dir] > 1 )); then
      log_error "Multiple primary Compose files found in $compose_dir; keep one primary and use its matching .override file for shared configuration" >&2
      return 1
    fi
    if (( ${override_count_by_dir[$compose_dir]:-0} > 1 )); then
      log_error "Multiple Compose override files found in $compose_dir; keep only the matching .override file" >&2
      return 1
    fi

    compose_name="${compose_file##*/}"
    case "$compose_name" in
      compose.yml) expected_override="$compose_dir/compose.override.yml" ;;
      compose.yaml) expected_override="$compose_dir/compose.override.yaml" ;;
      docker-compose.yml) expected_override="$compose_dir/docker-compose.override.yml" ;;
      docker-compose.yaml) expected_override="$compose_dir/docker-compose.override.yaml" ;;
    esac
    override_file="${override_by_dir[$compose_dir]:-}"
    if [[ -n "$override_file" && "$override_file" != "$expected_override" ]]; then
      log_error "Compose override $override_file does not match primary $compose_file; use $expected_override" >&2
      return 1
    fi
    printf '%s\n' "$compose_file"
  done

  for project_dir in "${!override_by_dir[@]}"; do
    if [[ -z "${primary_by_dir[$project_dir]:-}" ]]; then
      log_error "Compose override has no primary file in $project_dir: ${override_by_dir[$project_dir]}" >&2
      return 1
    fi
  done
}

load_compose_wrapper() {
  local compose_file="$1" absolute_dir config wrapper
  absolute_dir="$(cd "${compose_file%/*}" && pwd -P)" || return 1
  if ! config="$(cd "$absolute_dir" && docker compose -f "$absolute_dir/${compose_file##*/}" config --no-interpolate --no-env-resolution --format json)"; then
    log_error "Unable to read Compose wrapper configuration for $compose_file without the wrapper" >&2
    return 1
  fi
  if ! wrapper="$(jq -er '
    if has("x-container-watch") | not then ""
    elif (.["x-container-watch"] | type) != "object" then error("x-container-watch must be a mapping")
    elif (.["x-container-watch"] | has("wrapper") | not) then ""
    elif (.["x-container-watch"].wrapper | type) != "string" or
         (.["x-container-watch"].wrapper | test("^\\s*$")) then
      error("x-container-watch.wrapper must be a nonempty string")
    else .["x-container-watch"].wrapper end
  ' <<< "$config")"; then
    log_error "Invalid Compose wrapper configuration in $compose_file" >&2
    return 1
  fi
  COMPOSE_INLINE_WRAPPERS["$absolute_dir"]="$wrapper"
}

run_compose() {
  local compose_file="$1"
  shift
  local compose_dir="${compose_file%/*}"
  local compose_name="${compose_file##*/}"
  local override_file=""
  local -a compose_args=(-f "$compose_file")

  case "$compose_name" in
    compose.yml) override_file="$compose_dir/compose.override.yml" ;;
    compose.yaml) override_file="$compose_dir/compose.override.yaml" ;;
    docker-compose.yml) override_file="$compose_dir/docker-compose.override.yml" ;;
    docker-compose.yaml) override_file="$compose_dir/docker-compose.override.yaml" ;;
  esac
  if [[ -f "$override_file" ]]; then
    compose_args+=(-f "$override_file")
  fi

  if [[ "$COMPOSE_WRAPPERS" == true ]]; then
    local absolute_dir
    absolute_dir="$(cd "$compose_dir" && pwd -P)" || return 1
    if [[ -n "${COMPOSE_INLINE_WRAPPERS[$absolute_dir]:-}" ]] ||
      [[ -e "$absolute_dir/.container-watch-compose" || -L "$absolute_dir/.container-watch-compose" ]]; then
      compose_args=(-f "$absolute_dir/$compose_name")
      if [[ -f "$override_file" ]]; then
        compose_args+=(-f "$absolute_dir/${override_file##*/}")
      fi
      if [[ -n "${COMPOSE_INLINE_WRAPPERS[$absolute_dir]:-}" ]]; then
        (cd "$absolute_dir" && bash -c "${COMPOSE_INLINE_WRAPPERS[$absolute_dir]}" container-watch-compose "${compose_args[@]}" "$@")
      else
        if [[ ! -f "$absolute_dir/.container-watch-compose" || ! -x "$absolute_dir/.container-watch-compose" ]]; then
          log_error "Compose wrapper is not an executable file: $absolute_dir/.container-watch-compose" >&2
          return 1
        fi
        (cd "$absolute_dir" && "$absolute_dir/.container-watch-compose" "${compose_args[@]}" "$@")
      fi
      return $?
    fi
  fi

  docker compose "${compose_args[@]}" "$@"
}

project_identity() {
  local directory="${1%/*}"
  printf '%s\n' "${directory#./}"
}

resolve_project_exclusions() {
  local filter_kind filter compose_file identity basename_match
  local -a matches=() filters=() included_paths=()
  for filter_kind in inclusion exclusion; do
    if [[ "$filter_kind" == inclusion ]]; then
      filters=("${INCLUDE_PROJECTS[@]}")
    else
      filters=("${IGNORE_PROJECTS[@]}")
    fi
    for filter in "${filters[@]}"; do
      matches=()
      for compose_file in "${COMPOSE_FILES[@]}"; do
        identity="$(project_identity "$compose_file")"
        if [[ "$filter" == ./* || "$filter" == */* || "$filter" == . ]]; then
          [[ "${filter#./}" == "$identity" ]] && matches+=("$identity")
        else
          basename_match="${identity##*/}"
          [[ "$filter" == "$basename_match" ]] && matches+=("$identity")
        fi
      done
      if (( ${#matches[@]} > 1 )); then
        log_error "Ambiguous project $filter_kind '$filter'; use a target-relative path:" >&2
        printf '  ./%q\n' "${matches[@]}" >&2
        return 1
      fi
      if (( ${#matches[@]} == 1 )); then
        if [[ "$filter_kind" == inclusion ]]; then
          included_paths+=("${matches[0]}")
        else
          IGNORED_PROJECT_PATHS+=("${matches[0]}")
        fi
      fi
    done
  done
  if (( ${#INCLUDE_PROJECTS[@]} > 0 )); then
    for compose_file in "${COMPOSE_FILES[@]}"; do
      identity="$(project_identity "$compose_file")"
      if ! array_contains "$identity" "${included_paths[@]}"; then
        IGNORED_PROJECT_PATHS+=("$identity")
      fi
    done
  fi
}

project_has_running_labels() {
  local compose_file="$1" labels="$2"
  local label_line label_dir label_files label_file project_dir compose_path
  local -a label_file_list=()
  project_dir="$(cd "${compose_file%/*}" && pwd -P)" || return 2
  compose_path="$project_dir/${compose_file##*/}"
  while IFS= read -r label_line; do
    [[ -z "$label_line" ]] && continue
    label_dir="${label_line%%$'\t'*}"
    label_files="${label_line#*$'\t'}"
    if [[ "$label_dir" == "$project_dir" || "$label_dir" -ef "$project_dir" ]]; then return 0; fi
    IFS=',' read -r -a label_file_list <<< "$label_files"
    for label_file in "${label_file_list[@]}"; do
      if [[ "$label_file" == "$compose_path" || "$label_file" -ef "$compose_path" ]]; then return 0; fi
    done
  done <<< "$labels"
  return 1
}

validate_compose_project_names() {
  local compose_file identity compose_name deployment_name compose_path running_status labels label_line
  local -A identities_by_name=()
  if (( ${#COMPOSE_FILES[@]} > 0 )); then
    if ! labels="$(docker ps --filter label=com.docker.compose.project --format $'{{.Label "com.docker.compose.project.working_dir"}}\t{{.Label "com.docker.compose.project.config_files"}}')"; then
      log_error "Unable to determine running containers from Docker labels" >&2
      return 1
    fi
    while IFS= read -r label_line; do
      [[ -z "$label_line" ]] && continue
      if [[ "$label_line" != *$'\t'* || "$label_line" == $'\t' ]]; then
        log_error "Unable to identify a running Compose container from its Docker labels" >&2
        return 1
      fi
    done <<< "$labels"
  fi
  for compose_file in "${COMPOSE_FILES[@]}"; do
    identity="$(project_identity "$compose_file")"
    if [[ "$COMPOSE_WRAPPERS" == true ]] && array_contains "$identity" "${IGNORED_PROJECT_PATHS[@]}"; then
      log_warn "Cannot check Compose name collisions involving excluded project $identity without running its wrapper" >&2
      continue
    fi
    if project_has_running_labels "$compose_file" "$labels"; then
      :
    else
      running_status=$?
      [[ "$running_status" -eq 1 ]] || return "$running_status"
      log_warn "Skipping project $identity (no running containers; Compose name collisions cannot be checked)" >&2
      SKIPPED_STOPPED_PROJECTS+=("$compose_file")
      continue
    fi
    if [[ "$COMPOSE_WRAPPERS" == true ]]; then
      load_compose_wrapper "$compose_file" || return 1
    fi
    compose_path="$TARGET_DIR/${compose_file#./}"
    if ! compose_name="$(run_compose "$compose_file" config --format json 2>/dev/null | jq -er '.name | select(type == "string" and length > 0)' 2>/dev/null)"; then
      if [[ "$COMPOSE_WRAPPERS" == true ]] && { [[ -e "${compose_file%/*}/.container-watch-compose" ]] || [[ -L "${compose_file%/*}/.container-watch-compose" ]]; }; then
        run_compose "$compose_file" config --format json >/dev/null || true
        log_error "Unable to resolve Docker Compose project name using wrapper for $identity" >&2
        return 1
      fi
      run_compose "$compose_file" config --format json >/dev/null || true
      log_error "Unable to resolve Docker Compose project name for $identity" >&2
      return 1
    fi
    if ! deployment_name="$(cd "${compose_file%/*}" && run_compose "$compose_path" config --format json 2>/dev/null | jq -er '.name | select(type == "string" and length > 0)' 2>/dev/null)"; then
      if [[ "$COMPOSE_WRAPPERS" == true ]] && { [[ -e "${compose_file%/*}/.container-watch-compose" ]] || [[ -L "${compose_file%/*}/.container-watch-compose" ]]; }; then
        (cd "${compose_file%/*}" && run_compose "$compose_path" config --format json >/dev/null) || true
        log_error "Unable to resolve deployment Compose project name using wrapper for $identity" >&2
        return 1
      fi
      (cd "${compose_file%/*}" && run_compose "$compose_path" config --format json >/dev/null) || true
      log_error "Unable to resolve deployment Compose project name for $identity" >&2
      return 1
    fi
    if [[ "$compose_name" != "$deployment_name" ]]; then
      log_error "Docker Compose project name for $identity differs between inspection ($compose_name) and deployment ($deployment_name)" >&2
      return 1
    fi
    if [[ -n "${identities_by_name[$compose_name]:-}" ]]; then
      log_error "Docker Compose project name '$compose_name' collides for ${identities_by_name[$compose_name]} and $identity; assign unique Compose names" >&2
      return 1
    fi
    identities_by_name["$compose_name"]="$identity"
  done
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
  if [[ "$DRY_RUN" == true ]]; then
    return
  fi
  mkdir -p "$STATE_DIR/projects"

  if [[ ! -f "$STATE_DIR/baseline" ]]; then
    write_checkpoint "$STATE_DIR/baseline" "$(git rev-parse --verify HEAD)"
  fi
}

register_project_path() {
  local compose_file="$1"
  local registry="$STATE_DIR/projects/registry"

  [[ "$DRY_RUN" == true ]] && return 0

  if ! grep -Fxq "$compose_file" "$registry" 2>/dev/null; then
    printf '%s\n' "$compose_file" >> "$registry"
  fi
}

report_removed_projects() {
  local registry="$STATE_DIR/projects/registry"
  local known_project
  local -a current_projects=()

  if [[ -n "$1" ]]; then
    mapfile -t current_projects <<< "$1"
  fi

  [[ -f "$registry" ]] || return 0
  while IFS= read -r known_project; do
    [[ -z "$known_project" ]] && continue
    if ! array_contains "$known_project" "${current_projects[@]}"; then
      log_warn "Compose project is no longer discovered; leaving its containers, volumes, and pending retry state untouched: $known_project"
    fi
  done < "$registry"
}

project_running() {
  local compose_file="$1"
  local containers

  if ! containers="$(run_compose "$compose_file" ps -q --status running)"; then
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

      if ! container_ids="$(run_compose "$compose_file" ps --status running -q "$service")"; then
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
  local force_recreate="$FORCE_ALL"

  local compose_dir
  compose_dir="$(dirname "$compose_file")"

  local compose_path="$TARGET_DIR/${compose_file#./}"
  local services
  local running_services=()
  local service
  local service_ids
  local service_count
  local configured_services
  local pending_entry
  local service_index
  local -a service_id_array=()
  local -a selected_running_services=()
  local -a replica_scales=()
  local -a service_expectations=()
  local -a configured_service_list=()

  if ! configured_services="$(run_compose "$compose_path" config --services)"; then
    log_error "Unable to inspect configured services for project $project_name"
    return 1
  fi
  if [[ -n "$configured_services" ]]; then
    mapfile -t configured_service_list <<< "$configured_services"
  fi

  if [[ -n "$pending_file" && -f "$pending_file" ]]; then
    while IFS= read -r pending_entry; do
      [[ -z "$pending_entry" ]] && continue
      if [[ "$pending_entry" == '!force-recreate' ]]; then
        force_recreate=true
        continue
      fi
      if [[ "$pending_entry" == *=* ]]; then
        service="${pending_entry%%=*}"
        service_count="${pending_entry#*=}"
      else
        service="$pending_entry"
        service_ids="$(run_compose "$compose_path" ps --status running -q "$service")"
        service_count=1
        if [[ -n "$service_ids" ]]; then
          service_id_array=()
          mapfile -t service_id_array <<< "$service_ids"
          service_count="${#service_id_array[@]}"
        fi
      fi
      if ! array_contains "$service" "${configured_service_list[@]}"; then
        log_warn "Skipping removed service $service in pending retry for $project_name; its containers are left untouched"
        continue
      fi
      running_services+=("$service")
      replica_scales+=("--scale" "$service=$service_count")
      service_expectations+=("$service" "$service_count")
    done < "$pending_file"
    if [[ "$DRY_RUN" != true ]]; then
      local temporary
      temporary="$(mktemp "$STATE_DIR/.pending.XXXXXX")"
      {
      if [[ "$force_recreate" == true ]]; then
        printf '%s\n' '!force-recreate'
      fi
      for (( service_index=0; service_index<${#running_services[@]}; service_index++ )); do
        printf '%s=%s\n' "${running_services[$service_index]}" "${service_expectations[$((service_index * 2 + 1))]}"
      done
      } > "$temporary"
      mv "$temporary" "$pending_file"
    fi
  else
    services="$(run_compose "$compose_path" ps --services --status running)"
    if [[ -z "$services" ]]; then
      log_info "No running services for project: $project_name"
      return 0
    fi
    mapfile -t running_services <<< "$services"

    for service in "${running_services[@]}"; do
      if ! array_contains "$service" "${configured_service_list[@]}"; then
        continue
      fi
      selected_running_services+=("$service")
      service_ids="$(run_compose "$compose_path" ps --status running -q "$service")"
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
    running_services=("${selected_running_services[@]}")

    if [[ "$DRY_RUN" != true && -n "$pending_file" && ${#running_services[@]} -gt 0 ]]; then
      local temporary
      temporary="$(mktemp "$STATE_DIR/.pending.XXXXXX")"
      {
        if [[ "$force_recreate" == true ]]; then
          printf '%s\n' '!force-recreate'
        fi
        for (( service_index=0; service_index<${#running_services[@]}; service_index++ )); do
          printf '%s=%s\n' "${running_services[$service_index]}" "${service_expectations[$((service_index * 2 + 1))]}"
        done
      } > "$temporary"
      mv "$temporary" "$pending_file"
    fi
  fi

  if [[ ${#running_services[@]} -eq 0 ]]; then
    if [[ -n "$pending_file" && -f "$pending_file" ]]; then
      log_info "No pending services remain configured for $project_name; no containers or volumes were removed"
      return 0
    fi
    log_info "No configured running services remain for $project_name; leaving existing containers untouched"
    return 0
  fi

  load_project_env_options "$compose_dir" || return 1

  local -a recreation_options=()
  if [[ "$force_recreate" == true ]]; then
    local option
    for option in "${COMPOSE_UP_OPTIONS[@]}"; do
      if [[ "$option" == --no-recreate || "$option" == --no-recreate=* ]]; then
        log_error "Cannot combine --force-all with --no-recreate for project $project_name"
        return 1
      fi
    done
    recreation_options+=(--force-recreate)
  fi

  if [[ "$DRY_RUN" == true ]]; then
    log_info "Dry run: planning update for project: $project_name"
    printf '[DRY RUN] %s: compose pull' "$project_name"
    printf ' %q' "${running_services[@]}"
    printf '\n'
    if [[ ${#COMPOSE_DOWN_OPTIONS[@]} -gt 0 ]]; then
      printf '[DRY RUN] %s: compose down' "$project_name"
      printf ' %q' "${COMPOSE_DOWN_OPTIONS[@]}"
      printf '\n'
    fi
    printf '[DRY RUN] %s: compose up -d --no-deps' "$project_name"
    printf ' %q' "${COMPOSE_UP_OPTIONS[@]}" "${recreation_options[@]}" "${replica_scales[@]}" "${running_services[@]}"
    printf '\n[DRY RUN] %s: verify replica health\n' "$project_name"
    return 0
  fi

  log_info "Updating project: $project_name"

  (
    cd "$compose_dir"

    log_service_images before "$project_name" "$compose_path" "${running_services[@]}"

    if ! run_compose "$compose_path" pull "${running_services[@]}"; then
      log_error "Image pull failed"
      exit 1
    fi

    log_pulled_images "$project_name" "$compose_path" "${running_services[@]}"

    if [[ ${#COMPOSE_DOWN_OPTIONS[@]} -gt 0 ]]; then
      run_compose "$compose_path" down "${COMPOSE_DOWN_OPTIONS[@]}"
    fi

    run_compose "$compose_path" up -d --no-deps \
      "${COMPOSE_UP_OPTIONS[@]}" "${recreation_options[@]}" "${replica_scales[@]}" "${running_services[@]}"

    if ! verify_health "$compose_path" "${service_expectations[@]}"; then
      log_error "Health verification failed"
      exit 1
    fi

    log_service_images verified "$project_name" "$compose_path" "${running_services[@]}"
  )

  log_success "Updated $project_name"
}

redeploy_for_image_issue() {
  local compose_file="$1"
  local project_name="$2"
  local yn=""

  if [[ "$DRY_RUN" == true ]]; then
    log_info "Dry run: image mismatch would trigger a redeployment in quiet mode or a confirmation prompt otherwise"
    redeploy_project "$compose_file" "$project_name"
    return
  fi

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

  local compose_file
  for compose_file in "${COMPOSE_FILES[@]}"; do
    [[ -z "$compose_file" ]] && continue
    if array_contains "$compose_file" "${SKIPPED_STOPPED_PROJECTS[@]}"; then continue; fi
    local project_name
    project_name="$(project_identity "$compose_file")"

    log_info "Inspecting compose file: $compose_file (project: $project_name)"

    if array_contains "$project_name" "${IGNORED_PROJECT_PATHS[@]}"; then
      log_info "Skipping project $project_name (ignored)"
      continue
    fi

    if project_running "$compose_file"; then
      :
    else
      local running_status=$?
      if [[ "$running_status" -eq 1 ]]; then
        log_info "Skipping project $project_name (no running containers)"
        continue
      fi
      return "$running_status"
    fi

    log_info "Project $project_name is running; checking services"

    local services
    if ! services="$(run_compose "$compose_file" config --services)"; then
      log_error "Unable to inspect services for project $project_name"
      return 1
    fi

    local -a service_list=()
    mapfile -t service_list <<< "$services"

    local svc
    for svc in "${service_list[@]}"; do
      [[ -z "$svc" ]] && continue

      log_info "Checking service: $project_name/$svc"

      local container_ids
      if ! container_ids="$(run_compose "$compose_file" ps --status running -q "$svc")"; then
        log_error "Unable to inspect running containers for $project_name/$svc"
        return 1
      fi

      if [[ -z "$container_ids" ]]; then
        log_info "Skipping service $project_name/$svc (not running)"
        continue
      fi

      local -a service_container_ids=()
      mapfile -t service_container_ids <<< "$container_ids"

      local expected
      if ! expected="$(get_expected_service_image "$compose_file" "$svc")"; then
        log_error "Unable to inspect configured image for $project_name/$svc"
        return 1
      fi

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
        if ! actual="$(docker inspect --format '{{.Config.Image}}' "$container_id")"; then
          log_error "Unable to inspect image for container $container_id ($project_name/$svc)"
          return 1
        fi
        log_info "Image compare for $project_name/$svc replica $container_id"
        log_info "Expected image: $expected"
        log_info "Running image:  $actual"
        if [[ "$expected" != "$actual" ]]; then
          mismatched_ids+=("$container_id:$actual")
        fi
      done

      if [[ ${#mismatched_ids[@]} -gt 0 ]]; then
        echo -e "${RED}[MISMATCH]${NC} $project_name/$svc"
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

        if [[ "$DRY_RUN" == true ]]; then
          log_warn "Dry run: would pull $expected to check image ID drift; remote drift cannot be determined without pulling"
          continue
        fi

        if ! docker pull "$expected" >/dev/null 2>&1; then
          log_error "Image pull failed for $expected; image check failed"
          return 1
        fi
        local latest_image_id
        if ! latest_image_id="$(docker inspect --format '{{.Id}}' "$expected")"; then
          log_error "Unable to inspect pulled image $expected"
          return 1
        fi
        local -a drifted_ids=()
        local current_image_id
        for container_id in "${service_container_ids[@]}"; do
          if ! current_image_id="$(docker inspect --format '{{.Image}}' "$container_id")"; then
            log_error "Unable to inspect image ID for container $container_id ($project_name/$svc)"
            return 1
          fi
          log_info "Current image ID for $container_id: $current_image_id"
          if [[ -n "$current_image_id" && "$current_image_id" != "$latest_image_id" ]]; then
            drifted_ids+=("$container_id:$current_image_id")
          fi
        done
        log_info "Pulled image ID:  $latest_image_id"

        if [[ ${#drifted_ids[@]} -gt 0 ]]; then
          echo -e "${YELLOW}[LATEST]${NC} $project_name/$svc is not using the latest image digest"
          for actual in "${drifted_ids[@]}"; do
            echo "replica:    ${actual%%:*}"
            echo "current id: ${actual#*:}"
          done
          echo "latest id:  $latest_image_id"

          redeploy_for_image_issue "$compose_file" "$project_name"

          break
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
  local repo_prefix
  current_commit="$(git rev-parse --verify HEAD)"
  repo_prefix="$(git rev-parse --show-prefix)"

  local compose_file
  for compose_file in "${COMPOSE_FILES[@]}"; do
    [[ -z "$compose_file" ]] && continue
    if array_contains "$compose_file" "${SKIPPED_STOPPED_PROJECTS[@]}"; then continue; fi
    register_project_path "$compose_file"
    local dir
    dir="$(dirname "$compose_file")"

    local project_name
    project_name="$(project_identity "$compose_file")"

    if array_contains "$project_name" "${IGNORED_PROJECT_PATHS[@]}"; then
      log_info "Skipping project $project_name (ignored)"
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

    if [[ -f "$checkpoint" ]]; then
      baseline="$(<"$checkpoint")"
    elif [[ -f "$STATE_DIR/baseline" ]]; then
      baseline="$(<"$STATE_DIR/baseline")"
    else
      baseline="$current_commit"
    fi

    if [[ "$FORCE_ALL" == true || -f "$pending_file" ]]; then
      should_update=true
    else
      local diff_status
      local declaration="${repo_prefix}${dir#./}/.container-watch-paths"
      local declared_paths
      local declared_path
      local -a diff_paths=("$dir")
      if [[ "$dir" == . ]]; then
        declaration="${repo_prefix}.container-watch-paths"
      fi
      if git cat-file -e "$current_commit:$declaration" 2>/dev/null; then
        if ! declared_paths="$(git show "$current_commit:$declaration")"; then
          log_error "Unable to read shared paths for $project_name"
          return 1
        fi
        while IFS= read -r declared_path || [[ -n "$declared_path" ]]; do
          [[ -z "$declared_path" || "$declared_path" == \#* ]] && continue
          if [[ "$declared_path" == /* || "$declared_path" == . || "$declared_path" == .. || "/$declared_path/" == *'//'* || "/$declared_path/" == *'/./'* || "/$declared_path/" == *'/../'* ]]; then
            log_error "Invalid shared path in $declaration: $declared_path"
            return 1
          fi
          diff_paths+=(":(top,literal)$declared_path")
        done <<< "$declared_paths"
      fi
      if git diff --quiet "$baseline" "$current_commit" -- "${diff_paths[@]}"; then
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
      if [[ "$DRY_RUN" == true ]]; then
        if [[ -f "$pending_file" ]]; then
          log_info "Dry run: $project_name has a pending retry"
        elif [[ "$FORCE_ALL" == true ]]; then
          log_info "Dry run: $project_name selected by --force-all"
        else
          log_info "Dry run: tracked changes selected $project_name"
          git diff --name-only "$baseline" "$current_commit" -- "${diff_paths[@]}"
        fi
      fi
      redeploy_project "$compose_file" "$project_name" "$pending_file"
      updated_any=true
    fi

    if [[ "$DRY_RUN" != true ]]; then
      PENDING_CHECKPOINTS+=("$checkpoint" "$current_commit")
      rm -f "$pending_file"
    fi
  done

  if [[ "$updated_any" == false ]]; then
    log_info "No services updated"
  fi
}

commit_checkpoints() {
  local index
  for (( index=0; index<${#PENDING_CHECKPOINTS[@]}; index+=2 )); do
    write_checkpoint "${PENDING_CHECKPOINTS[$index]}" "${PENDING_CHECKPOINTS[$((index + 1))]}"
  done
}

prune_images() {
  if [[ "$DRY_RUN" == true ]]; then
    log_info "Dry run: would prune dangling images across the Docker daemon"
    return
  fi
  log_info "Pruning dangling images"
  if ! docker image prune -f; then
    log_error "Failed to prune dangling images"
    return 1
  fi
}

if [[ ! -d "$TARGET_DIR" ]]; then
  log_error "Target directory does not exist: $TARGET_DIR"
  exit 1
fi

cd "$TARGET_DIR"
TARGET_DIR="$(pwd)"

check_dependencies
self_update
if [[ "$DRY_RUN" == true ]]; then
  log_warn "Dry run: no lock acquired; concurrent changes can make this preview inaccurate"
else
  acquire_lock
fi
log_info "container-watch.sh v$SCRIPT_VERSION"
setup_deployment_state

run_update_cycle() {
  local project_list
  COMPOSE_FILES=()
  IGNORED_PROJECT_PATHS=()
  SKIPPED_STOPPED_PROJECTS=()
  PENDING_CHECKPOINTS=()
  COMPOSE_INLINE_WRAPPERS=()
  project_list="$(discover_projects)"
  if [[ -n "$project_list" ]]; then
    mapfile -t COMPOSE_FILES <<< "$project_list"
  fi
  resolve_project_exclusions
  validate_compose_project_names
  report_removed_projects "$project_list"

  trap 'commit_checkpoints' EXIT
  main_update_flow
  trap - EXIT
}

if [[ "$DRY_RUN" == true ]]; then
  preview_git
  if [[ "$COMMIT_STEP" -gt 0 ]]; then
    log_info "Dry run: would pull and deploy $COMMIT_STEP commit(s) at a time"
  fi
  run_update_cycle
else
  while true; do
    sync_git
    run_update_cycle
    [[ "$COMMIT_STEP" -gt 0 ]] || break
    if [[ -z "$(git rev-list -n 1 'HEAD..@{u}')" ]]; then break; fi
    commit_checkpoints
    log_info "Upstream has more commits; continuing at $(git rev-parse --short HEAD)"
  done
fi

if [[ "$CHECK_IMAGES" == true ]]; then
  check_images
fi

if [[ "$PRUNE_IMAGES" == true ]]; then
  prune_images
fi

commit_checkpoints
if [[ "$DRY_RUN" == true ]]; then
  log_success "Dry run completed; no changes made"
else
  log_success "Completed successfully"
fi
exit 0