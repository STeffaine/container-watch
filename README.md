# container-watch

A utility script for automatically updating and managing multiple Docker Compose projects in a monorepo. Each project resides in its own subdirectory with one supported primary Compose file.

## Features

- ✅ Auto-update running projects when files under their directories change.
- ✅ Opt in to updates when explicitly declared shared Git paths change.
- ✅ Only selects services that are already running for updates.
- ✅ `--force-all` option to recreate running services in all non-ignored projects.
- ✅ `--dry-run` option to preview planned actions without changing deployment state.
- ✅ `--check-images` option to inspect every running replica for image mismatches and redeploy a project when requested.
- ✅ Git-integrated diff checking with per-project deployment checkpoints.
- ✅ Color-coded logs for easy readability.

## Project Structure

The monorepo in which you want to run `container-watch` should have the following structure:

```
.
├── project1
│   ├── compose.yaml
│   └── compose.override.yaml
├── project2
│   └── docker-compose.yml
└── project3
    └── compose.yml
```

## Usage

To run `container-watch` in a project, run the following command from the project's root directory with the correct permissions for `docker` and the git repository:

```bash
./container-watch.sh
```

To force a full redeploy of all docker-compose projects that are currently running, run the following command:

```bash
bash ./container-watch.sh --force-all
```

To check for image mismatches between running containers and `docker-compose.yml`, run the following command:

```bash
bash ./container-watch.sh --check-images
```

Image checks compare each running replica, so mixed image names or image IDs in
a scaled service are detected. In interactive mode, `y` redeploys the project;
any other answer leaves it unchanged. `--quiet` keeps the existing
noninteractive behavior and redeploys on a detected mismatch. Image-ID checks
pull only moving `latest` tags by default; `--check-all-image-ids` opts other
tags in. `--ignore-images` and `--ignore-project` exclude matching images or
projects from these checks. Project exclusions also apply to updates.

## Options

- `--force-all`: Recreate running services in all non-ignored Compose projects, even if unchanged. This may cause downtime.
- `--dry-run`, `-n`: Preview actions without fetching, pulling, deploying, pruning, or changing deployment checkpoints. See Dry Run below.
- `--force-reset`: Automatically reset a clean checkout to its upstream only when their histories have diverged; local commits are removed from the branch. See Git Synchronization below.
- `--quiet`: Avoid container-watch prompts, automatically redeploy on an image mismatch, and disable Git terminal credential prompts; logs and command output are still printed.
- `--force-run`: Bypass the container-watch lock.
- `--target DIR`: Operate in the specified directory (default: current directory).
- `--check-images`: Check for image mismatches between running containers and `docker-compose.yml`.
- `--ignore-images IMG...`: Skip checks for the listed image references.
- `--ignore-project PROJ...`: Skip updates and checks for target-relative project paths or unambiguous directory names.
- `--check-all-image-ids`: With `--check-images`, pull and compare image IDs for all tags (not only moving tags like `latest`).
- `--prune-images`: After successful updates and requested image checks, run `docker image prune -f` to remove dangling images across the Docker daemon, including on no-change runs. This is not limited to `--target`.
- `--health-timeout N`: Maximum seconds to wait for selected replicas to become ready (default: `60`; `0` checks once).
- `--health-interval N`: Seconds between readiness checks (default: `2`; must be positive).
- `--depth N`: Search project directories up to `N` levels below the target (default: `1`); `0` searches only the target itself. Accepts decimal integers from `0` through `2147483646`, including leading zeroes.
- `--self-update`: Disabled by default. Shallow-clones the upstream repository, compares the Git blob hash of its `container-watch.sh` with the running script, and if they differ replaces the script and re-runs it with the same arguments. No version number is needed; local edits to the script are overwritten. Failures only warn. Dry runs only report.
- `--self-update-repo URL`: Repository to update from (default: `https://github.com/steffaine/container-watch.git`, or `CONTAINER_WATCH_REPO`).
- `--self-update-ref REF`: Branch or tag to update from (default: the repository's default branch).
- `--version`: Print the current script version and exit.
- `--help`: Print the available options and exit.

The target must be an existing directory inside a Git worktree with a configured
upstream. Relative target paths resolve from the invocation directory. Quote
paths containing spaces; use `./` for a relative path beginning with `-`.

## Dry Run

Use `./container-watch.sh --dry-run` to preview project updates and selected
services, replica counts, Compose options, image-name mismatches, and requested
pruning. It reads existing checkpoints and pending retries but does not create
or change deployment state, Git references or worktree files, or Docker images
and containers. It does not prompt, acquire the lock, or perform health checks.
An image mismatch shows the potential redeployment; a normal interactive run
would still ask for confirmation, while `--quiet` would redeploy automatically.

The preview uses the current checkout and locally cached upstream reference.
It does not fetch, so it cannot detect newer remote commits or predict project
changes, Compose configuration, or failures after synchronization. On a first
run without a saved baseline, the current commit is the baseline. Image-ID
drift requires a pull and therefore cannot be determined in dry-run mode.
Compose configuration and running containers are still inspected, and their
inspection errors are reported. External changes can make the preview stale,
especially because it does not take the normal lock. A successful dry run is
not a guarantee that the subsequent real run will succeed.

## Locking

Normal runs take a nonblocking exclusive `flock` on `container-watch.lock` in
the target directory, before synchronizing Git or changing deployment state.
The target defaults to the invocation directory. Runs targeting the same
directory share the lock regardless of where they were invoked; different
target directories have separate locks, even inside the same repository. A
concurrent normal run using the same lock fails rather than waiting. The lock
is released when the run and any processes inheriting its lock descriptor exit,
including after an error. The file remains in place and must not be deleted or
replaced while a run is active: a replacement can be locked independently,
allowing overlap.

`--force-run` opens the same file but does not acquire a lock, even when no
other run is active. It can overlap both normal and other forced runs, causing
conflicting Git operations, deployments, or checkpoint writes. Use it only when
those operations are independently coordinated. The lock is advisory: other
tools, other filesystem namespaces, and processes not using this same lock are
not protected. In particular it cannot prevent external changes to Git or
Docker. The target directory must be writable and protected from untrusted
replacement; ownership or permissions can prevent other users from opening it,
and the script does not authenticate the lock file or its symlink target.

## Requirements

- Docker
- Git
- Bash
- `jq` and `flock`

## Project Identity

Logs and exclusions identify a project by its directory relative to `--target`,
such as `team/project` or `team space/project`. The target directory itself is
`.`. Quote paths containing spaces. A leading `./` is optional for paths:

```bash
./container-watch.sh --depth 2 --ignore-project 'team space/project' ./project
```

For compatibility, a bare directory name such as `project` selects a project
only when that basename is unique among discovered projects. An ambiguous bare
name fails the run and lists the matching paths; use `./project` to select a
project directly under the target when its name is duplicated. Unmatched
exclusions have no effect. Discovery depth determines which projects are
considered, and paths containing newlines are not supported.

These path identities are separate from Docker Compose project names, which
Compose derives from `name:`, environment, and directory names. Before any
container inspection, deployment, image pull, or pruning, container-watch asks
Compose to resolve every discovered configuration, including ignored projects.
It fails if two resolve to the same Compose name, if the name differs between
inspection and deployment working directories, or if resolution fails. Assign
distinct Compose names and avoid a shared `COMPOSE_PROJECT_NAME` when managing
multiple projects. This validation runs after Git synchronization and may fail
on an invalid ignored project. It does not discover projects outside the target
or detect other containers already using the same Compose name; operators must
ensure Compose names are unique across the Docker daemon. Container-watch does
not rename projects or migrate existing containers. Avoid concurrent changes to
Compose configuration or environment while it runs.

## Compose File Selection

Each directory is one Compose project. The primary file may be exactly one of
`compose.yaml`, `compose.yml`, `docker-compose.yaml`, or `docker-compose.yml`.
An optional override must use the matching name and extension:
`compose.override.yaml`, `compose.override.yml`,
`docker-compose.override.yaml`, or `docker-compose.override.yml`.
Container-watch passes the primary and matching override together with repeated
`-f` options to every Compose operation, including service/image inspection,
pull, deployment, and readiness checks. A project with a primary and override
is discovered and processed once.

Discovery fails before Compose actions if a directory has multiple primary
files, multiple overrides, an override that does not match the primary's name
and extension, or an override without a primary. Choose one primary and move
shared configuration into its matching override; container-watch does not
guess which competing file is intended. Arbitrary extra Compose files and
cross-directory `-f` layers are not discovered or merged.

## Shared Git Paths

To watch shared files or directories, commit a `.container-watch-paths` file
next to the project's primary Compose file. List one repository-root-relative
path per line, for example:

```text
# Shared configuration and build inputs
shared/config
common files/app.env
```

Paths are literal, case-sensitive Git paths, not glob patterns. A directory
includes tracked files recursively. Spaces are preserved, including leading and
trailing spaces. Use LF-separated lines; blank lines and lines beginning with
`#` are ignored, so paths beginning with `#` or containing newlines cannot be
declared. Absolute paths, empty path components, trailing slashes, `.` and `..`
components are rejected. Do not use shell quoting, environment variables, or
`./`; for example, write `shared/config`, not `../shared/config` or
`shared/config/`. Paths may name files or directories that do not yet exist.

Paths are relative to the Git worktree root even when `--target` is a
subdirectory. Only Git-tracked changes between the project's checkpoint and
the current commit count: additions, modifications, and deletions are included,
but uncommitted or untracked changes are not. The declaration is read from the
current commit, not the working tree or index; committing an added, modified,
or removed declaration itself changes the project directory and triggers its
normal update. Changes that cancel out between the two commits are not detected.
Git paths are matched as stored, without resolving symlinks or following
submodule contents; a submodule's tracked gitlink can itself be declared.
Projects without a declaration retain their existing behavior. Failed updates
remain pending and are retried using the same per-project checkpoints and
service selection as other changes.

These declarations only select projects for the existing update operation;
they do not add Compose files, infer build contexts, explicitly rebuild images,
restart applications, or force container recreation. Compose `up` can leave unchanged
containers running. In particular, changes to build inputs or bind-mounted
configuration may require a separate build, image publication, or application
restart chosen by the operator. Existing explicit Compose options still apply.

## Update Behavior

The first run uses the target checkout's commit before the pull as its baseline.
It does not deploy changes that were already checked out before that first run.
Subsequent runs compare each project with its last successful checkpoint. The
checkpoint and any pending service selection, including its replica count, are
stored under the Git directory for the target checkout. Failed deployments are
retried on the next run, even if the update left no containers running.
Removing this state resets the baseline on the next run.

Only services running when the deployment begins are selected; dependencies
and stopped or newly added services are not started automatically. `--force-all`
passes `--force-recreate` to Compose for the selected services, even when their
configuration has not changed. This can cause downtime. It cannot be combined
with the per-project `CW_COMPOSE_UP_OPTIONS` option `--no-recreate`. The selected
services' pre-update replica counts and any forced recreation request are
preserved when a failed deployment is retried, even without `--force-all` on
the retry.

If a selected service is removed while an update is pending, the retry checks
the current Compose service list, skips the removed service, and continues
retrying services that still exist with their saved replica counts. Skipping a
removed service does not stop or delete its existing container; it may remain
as an orphan until an operator handles it. If all pending services were
removed, the pending update is acknowledged without running Compose `up` or
`down`.

Previously discovered Compose projects that disappear are reported but not
automatically stopped or cleaned up. Their containers, volumes, checkpoint,
and pending retry state are left untouched. If the project is later restored,
any saved pending services are checked against its then-current configuration.
This behavior is intentionally non-destructive; remove orphaned resources
manually only after reviewing their data and ownership. Projects are recorded
in the Git directory's container-watch state as they are discovered. A project
deleted before it has been recorded by this version cannot be identified from
older state alone.

Per-project `CW_COMPOSE_DOWN_OPTIONS` in `.env` remains an explicit opt-in to
run `docker compose down` during a deployment. `down` removes project
containers and networks; options such as `-v`/`--volumes` can also remove
volumes. Do not configure those options unless that cleanup is intended.
Without this setting, removed services and projects are never cleaned up by
container-watch. Compose file selection errors do not trigger cleanup or
deployment.

Each selected project's `.env` may contain one assignment each for
`CW_COMPOSE_UP_OPTIONS` and `CW_COMPOSE_DOWN_OPTIONS`, starting at the
beginning of a line with no spaces around `=`. Their values are lists of
Compose arguments, not shell commands. For example:

```dotenv
CW_COMPOSE_UP_OPTIONS="--timeout '30' --pull always"
CW_COMPOSE_DOWN_OPTIONS="--timeout 30"
```

Spaces and tabs separate arguments. Single and double quotes group text within
an argument; adjacent quoted and unquoted text is joined. Backslash escapes the
next character outside single quotes. A matching pair of quotes enclosing the
entire value is first removed as an `.env` wrapper, so quote individual
arguments inside that wrapper when they contain spaces. An empty or whitespace-only
value, including `""` or `''`, supplies no options and does not opt in to
`down`. Empty individual arguments, unmatched quotes, trailing backslashes,
carriage returns, and duplicate assignments are rejected before that project's
deployment pull, down, or up; a failed deployment remains eligible for retry.
Values must fit on one line. There is no variable expansion, command substitution,
shell execution, or comment syntax in these values: `$`, backticks, `#`, and
other shell metacharacters are literal. Compose still reads `.env` for its own
configuration, so use syntax it accepts as well. These options are passed to
Compose without validating whether Compose supports them; avoid options that
conflict with container-watch's service selection or scale settings.

After updating, the script polls the running Compose containers for each selected
service until the expected replica count is present and every replica is ready.
Containers without health checks are
ready when running; containers with health checks must report healthy. Starting,
unhealthy, exited, missing, or uninspectable replicas keep the deployment
pending and eventually fail after `--health-timeout`. Polling uses
`--health-interval`; both values are whole seconds. A timeout of `0` performs
one readiness check without waiting. This is container health readiness, not an
application-level end-to-end check, and failure does not roll back containers.

Project discovery and Docker running-state, container, or image inspection
failures return a nonzero status; they are not treated as an empty project set
or as no running containers. Image-ID drift checks pull moving `latest` tags by
default, or other tags when `--check-all-image-ids` is set. A requested image
pull failure fails the invocation with a nonzero status rather than reporting
that no drift was found. Name mismatches do not trigger image pulls.

Per-project deployment checkpoints are written only after all requested update,
image-check, and pruning work succeeds. If any of those operations fails, the
checkpoint remains at its prior commit, so changed projects remain eligible for
retry on the next invocation.

## Git Synchronization

The target must be on a branch with a configured upstream. The script fetches
that branch's configured remote, then normally fast-forwards to the fetched
upstream commit using `git pull --ff-only` from the local repository. Changes
published after the fetch are picked up on a subsequent run.
Local-only commits are retained. Fetch failures and pull failures stop the run
without resetting, even with `--force-reset`; resolve the reported Git error and
retry. Unrelated histories also stop without a reset.

A hard reset is considered only when the fetched upstream and local branch both
have commits the other lacks and share a common ancestor. The script reports the
target commit and number of local commits that will be removed from the branch.
It asks for confirmation unless `--force-reset` is supplied; `--quiet` without
`--force-reset` fails without prompting. Before resetting, the script requires
Git to report no staged, unstaged, untracked, or ignored files anywhere in the
worktree, except for an empty regular lock file, and rejects assume-unchanged or
skip-worktree index entries. This is deliberately conservative: even an unrelated
ignored `.env`, a nonempty lock file, or a lock symlink blocks a reset. The lock
path must not be tracked in the index, HEAD, or fetched upstream; a conflict
stops synchronization so Git cannot replace the lock file.
Back up or otherwise preserve local work before clearing it. The reset does not
run `git clean` and does not recursively reset submodule worktrees. Local commits
may be recoverable from the reflog, but should be backed up before authorizing a
reset; no backup is created automatically.

Quiet mode sets `GIT_TERMINAL_PROMPT=0` for Git. Configure SSH and any external
credential helpers for noninteractive operation separately. Fetching can update
remote-tracking refs even if synchronization later fails. The script's lock does
not prevent other Git processes from changing the checkout, and `--force-run`
bypasses it; avoid concurrent modifications during synchronization. Shallow
history can prevent Git from finding a common ancestor and block reset. Submodule
contents, concurrent changes, and external Git hooks are not fully protected by
the worktree checks.

## Tests

Run the local syntax, ShellCheck, direct-execution, and isolated Git/Docker
test-double checks with:

```bash
bash check.sh
```

This check requires Bash, ShellCheck, Git, and `jq`. It uses Docker test doubles,
does not require Docker, and does not pull or prune real images. The option tests
cover depth boundaries and invalid values, target selection, quiet output and
redeployment, and pruning success, failure, ordering, and checkpoint retry.

To also exercise an isolated real Compose project with two replicas, run:

```bash
bash tests/test-compose-integration.sh
```

The integration test requires a working Docker daemon, the Compose plugin, and
`busybox:latest` already available locally. It skips if the image is missing,
intercepts image pulls, checks two running replicas, and removes its uniquely
named test project afterward. The isolated test-double suite also verifies
mixed replica image names, image-ID drift, interactive answers, quiet mode,
and image/project exclusions. Removal cases verify that removed services are
not selected for ordinary updates or pending retries, remaining services retain
their saved replica count, and removed projects retain pending state without
Compose cleanup. It also injects discovery, running-state, container-inspection,
and image-pull failures and verifies that changed projects remain eligible for
retry. Shared-path test doubles cover additions, modifications, deletions,
literal names, subdirectory targets, invalid declarations, and independent
project retries. Identity tests cover nested paths, duplicate names, spaces,
ambiguous exclusions, root projects, and Compose name collisions. The local
check passed syntax validation, ShellCheck, direct execution, and the lock,
update, and Git suites after the depth, target, quiet, and prune tests were
added. The real Compose integration
also passed shared-file detection, scaled-replica image checks, stopped-service
preservation, unhealthy detection, and recovery using the already-local
`busybox:latest` image; no image was pulled or pruned. Actual daemon pruning
and registry pulls remain untested.

## Limitations

- By default, only looks one directory deep for compose files. Use `--depth` to customize discovery depth.
- Supports one primary from `compose.yaml`, `compose.yml`,
  `docker-compose.yaml`, or `docker-compose.yml`, plus only its same-name,
  same-extension `.override` file. Competing or orphaned files cause discovery
    to fail; arbitrary multi-file stacks are unsupported.
- Readiness only checks container running/health status; it cannot establish
    application-level readiness, and it does not automatically roll back an
    unsuccessful deployment.
- Image mismatch checks compare configured `image:` references and skip
    build-only services without a resolved image. Image-ID drift checks pull
    moving tags by default, or all tags when `--check-all-image-ids` is set.
- Changes to shared files outside a project directory trigger updates only when
    explicitly declared as described above; detection does not guarantee a build
    or restart. Removed services and projects are intentionally left in
    place rather than automatically cleaned up; operators must review and remove
    orphaned containers or volumes themselves. Deleted projects from before the
    path registry was introduced cannot be identified from older state alone.
- Git safety checks are conservative and do not provide isolation from other
    processes or automatically synchronize submodule worktrees.

## Contributing

Contributions are welcome! Please open an issue or submit a pull request.

## License

This project is licensed under the GNU General Public License v3.0 - see the [LICENSE](LICENSE) file for details.
