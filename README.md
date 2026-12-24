# container-watch

Automatically update running Docker Compose projects when their Git-tracked files change. Each project lives in a directory with one primary Compose file.

## Requirements

- Bash, Git, `jq`, and `flock`
- Docker with the Compose plugin
- A Git worktree with a configured upstream

## Installation

Download the latest script from the `main` branch and make it executable:

```bash
curl -fL -o container-watch.sh https://raw.githubusercontent.com/steffaine/container-watch/main/container-watch.sh && chmod +x container-watch.sh
```

This overwrites any existing `container-watch.sh` in the current directory.

## Usage

Run from the target directory, with permission to access Docker and the Git repository:

```bash
./container-watch.sh
./container-watch.sh --dry-run
./container-watch.sh --check-images
```

By default, projects are discovered one directory below the target:

```text
.
├── project1
│   ├── compose.yaml
│   └── compose.override.yaml
└── project2
    └── docker-compose.yml
```

The primary file must be exactly one of `compose.yaml`, `compose.yml`, `docker-compose.yaml`, or `docker-compose.yml`. An optional override must match its name and extension, for example `compose.override.yaml`. Conflicting, mismatched, or orphaned files cause discovery to fail; arbitrary additional Compose files are not supported.

## Options

| Option | Description |
| --- | --- |
| `--target DIR`, `-t` | Target directory (default: current directory). Relative paths resolve from the invocation directory. |
| `--depth N`, `-d` | Search up to N levels below the target (default: 1; 0 searches the target itself; maximum: 2147483646). |
| `--dry-run`, `-n` | Preview actions without changing Git, Docker, or deployment state. |
| `--enable-compose-wrappers` | Allow per-project Compose-file and `.container-watch-compose` wrappers. |
| `--force-all`, `-a` | Recreate running services in all non-ignored projects, even if unchanged. May cause downtime. |
| `--force-run`, `-f` | Bypass the lock; concurrent runs can conflict. |
| `--force-reset` | Reset a clean checkout to its upstream when histories diverge, discarding local commits. |
| `--quiet`, `-q` | Disable prompts and Git terminal credential prompts; automatically redeploy image mismatches. Output remains enabled. |
| `--check-images`, `-i` | Check running replicas for image mismatches and offer to redeploy. |
| `--check-all-image-ids` | With `--check-images`, pull and compare image IDs for all tags, not just `latest`. |
| `--ignore-images IMG...` | Exclude image references from image checks. |
| `--ignore-project PROJ...` | Exclude target-relative project paths or unique directory names from updates and checks. |
| `--include-project PROJ...` | Include only target-relative project paths or unique directory names in updates and checks. |
| `--prune-images`, `-p` | Prune dangling images across the Docker daemon after successful updates and checks, including on no-change runs. |
| `--health-timeout N` | Seconds to wait for selected replicas to be ready (default: 60; 0 checks once). |
| `--health-interval N` | Seconds between readiness checks (default: 2; must be positive). |
| `--self-update` | Replace the script with the upstream copy when its content differs, then rerun with the same arguments. Local edits are overwritten; failures only warn. |
| `--self-update-repo URL` | Self-update repository (default: `https://github.com/steffaine/container-watch.git`, or `CONTAINER_WATCH_REPO`). |
| `--self-update-ref REF` | Self-update branch or tag (default: repository's default branch). |
| `--version`, `-v` | Print the script version. |
| `--help`, `-h` | Show available options. |

Quote paths containing spaces. Use `./` for a relative target path beginning with `-`.

Normal runs check the configured self-update repository and report when its script differs; they do not replace the script unless `--self-update` is passed. This check uses the network, but dry runs do not. If the running script is tracked in the target checkout, synchronization stops before a pull or reset that would change it. Run a copy outside that checkout or pass `--self-update` to allow the change.

## Updates and Recovery

On the first run, the checkout's commit before the pull is the baseline. Later runs compare each project with its last successful checkpoint. Only services already running are selected; stopped services and dependencies are not started automatically. Failed updates remain pending and retain their selected services, replica counts, and forced-recreation setting for the next run. If a project has no running containers, its retry remains pending until it is started again. If a project update fails, checkpoints for projects already processed are retained, so successful deployments are not repeated. Otherwise, checkpoints advance after requested image checks and pruning succeed.

Removed services are skipped on retry, and removed projects are reported. Neither their containers nor volumes are automatically cleaned up. A project deleted before it was recorded in the project registry cannot be identified from older state alone.

After deployment, all selected replicas must be running and, if they have health checks, healthy. A timeout fails the update without rolling it back. This checks container readiness, not application-level readiness.

Image checks compare every running replica against the configured image; build-only services without a resolved image are skipped. Image-ID checks pull `latest` tags by default. In interactive mode, answer `y` to redeploy a mismatched project; `--quiet` redeploys automatically. Inspection and requested image-pull failures fail the run.

### Compose Options

Each project's `.env` can set Compose arguments for deployment:

```dotenv
CW_COMPOSE_UP_OPTIONS="--timeout '30' --pull always"
CW_COMPOSE_DOWN_OPTIONS="--timeout 30"
```

Set each variable at most once, at the beginning of a line with no spaces around `=`. Values are single-line argument lists, not shell commands: quotes group arguments, and backslashes escape characters outside single quotes. There is no variable expansion, command substitution, or comment syntax. Invalid quoting, empty individual arguments, and duplicate assignments are rejected. Compose also reads `.env`, so use syntax it accepts.

A nonempty `CW_COMPOSE_DOWN_OPTIONS` opts in to `docker compose down`, which removes containers and networks; options such as `--volumes` also remove volumes. `--force-all` cannot be combined with `--no-recreate` in `CW_COMPOSE_UP_OPTIONS`.

### Per-Project Compose Wrappers

For project-specific secret injection or global Compose options, set `x-container-watch.wrapper` in the primary Compose file and run with `--enable-compose-wrappers`:

```yaml
x-container-watch:
  wrapper: 'exec infisical run -- docker compose "$@"'
```

The value is a nonempty Bash command executed from the project directory. Always forward `"$@"` to preserve arguments and the Compose exit status. Alternatively, create an executable named `.container-watch-compose` beside the primary Compose file. If both are present, the Compose-file wrapper takes precedence. Wrapper settings in override files are not used. Projects without a wrapper use `docker compose` as usual.

Wrapper execution is opt-in because it runs arbitrary code from the project. Excluded and stopped projects' wrappers are not run; only enable wrappers for trusted repositories and wrappers. A Git update can change a tracked wrapper before it is executed.

To find an inline wrapper, container-watch first runs unwrapped `docker compose config --no-interpolate --no-env-resolution --format json` on the primary file. Compose must be able to parse that file without the wrapper's injected environment; for example, an `include` path that depends on a secret may prevent bootstrapping. This requires a Compose version supporting those config options. An unresolvable bootstrap fails the run rather than silently skipping the wrapper.

Container-watch runs the wrapper from the project directory and passes the complete Compose argument list, starting with absolute `-f` paths for the primary and optional override files. The wrapper must execute Compose with all of `"$@"`, preserve its exit status, and leave standard output for Compose output. It runs for inspection as well as pull, down, and up, but is not run for stopped projects. A wrapper that cannot execute, or whose configuration cannot be resolved, fails the run for a running project. Plain `docker` commands, such as image inspection and image-ID pulls, do not use the wrapper.

For example, an Infisical wrapper:

```bash
#!/usr/bin/env bash
exec infisical run -- docker compose "$@"
```

A SOPS wrapper using a project-relative encrypted file and disabling Compose's default environment file:

```bash
#!/usr/bin/env bash
set -euo pipefail
command='exec docker compose --env-file /dev/null'
for argument in "$@"; do
    quoted="${argument//\'/\'\"\'\"\'}"
    command+=" '$quoted'"
done
exec sops exec-env secrets/production.yml "$command"
```

Make the wrapper executable (`chmod +x project/.container-watch-compose`) and configure the secret tool's authentication for unattended runs. SOPS receives a shell command, so the example quotes each argument; do not concatenate unquoted arguments or secrets into it. Compose interpolation uses the injected environment, but container-watch still reads its own `CW_COMPOSE_*_OPTIONS` from the project's `.env` independently.

Dry runs execute wrappers for read-only inspection. Wrappers and secret tools may authenticate, contact external services, or have other side effects even in a dry run. Avoid printing secrets or resolved Compose configuration to logs.

## Project Identity

Projects are identified by their target-relative paths, such as `team/project`; the target itself is `.`. Paths are relative to the invocation directory by default, or to `--target` when specified. A bare directory name is accepted for `--include-project` and `--ignore-project` only when unique. Use `./project` to distinguish a project directly under the target from another with the same name. Both options accept multiple paths and can be repeated; exclusions take precedence over inclusions. Unmatched inclusions select no projects. Paths containing newlines are unsupported.

```bash
./container-watch.sh --depth 2 --include-project ./project team/other
./container-watch.sh --depth 2 --ignore-project team/other
```

Compose project names are separate from these paths. Before Docker actions, container-watch uses running containers' Compose labels to match each project by working directory or configuration file. Projects without matching running containers are skipped without resolving their configurations or running wrappers; their pending retries and checkpoints remain untouched. Docker lookup failures and running containers missing both identifying labels fail the run. Name validation checks running projects and fails on duplicate or inconsistent Compose names. When wrappers are enabled, excluded projects are not resolved because they may have a wrapper. A warning identifies each stopped or excluded project whose name collisions cannot be checked. Assign unique names across the Docker daemon; projects outside the target and skipped configurations are not checked.

## Shared Git Paths

To watch files outside a project directory, commit `.container-watch-paths` next to its primary Compose file:

```text
# Repository-root-relative paths
shared/config
common files/app.env
```

List one literal, case-sensitive file or directory path per line. Directories include tracked files recursively. Blank lines and lines beginning with `#` are ignored; spaces are preserved. Paths must be relative to the Git worktree root, without `./`, trailing slashes, empty components, `.` or `..`. Globs, paths beginning with `#`, and paths containing newlines are not supported.

The declaration is read from the current commit. Only tracked changes between the project's checkpoint and current commit are considered, including additions and deletions. Uncommitted changes are ignored. Paths are matched as stored by Git, without resolving symlinks or following submodule contents.

Shared changes select a project for its normal update; they do not explicitly build images or guarantee a restart. Build inputs and bind-mounted configuration may require a separate build, image publication, or application restart.

## Dry Run and Locking

`--dry-run` previews updates, image-name mismatches, and requested pruning using the current checkout and locally cached upstream reference. It does not fetch, pull images, prompt, acquire the lock, or perform health checks. It cannot detect newer remote commits or image-ID drift, and a successful preview does not guarantee a successful run.

Normal runs take a nonblocking exclusive lock on the target directory itself, so no lock file is created or left behind. Runs with the same target cannot overlap; different targets have separate locks. Do not rename or replace the target directory during a run. The lock is advisory and does not protect against external Git or Docker changes. `--force-run` bypasses the lock and should be used only when operations are independently coordinated.

## Git Synchronization

The script fetches the configured upstream and normally fast-forwards to it. Local-only commits are retained; fetch failures, pull failures, and unrelated histories stop the run without a reset.

When local and upstream histories diverge, the script reports the local commits that would be removed and asks before resetting. `--force-reset` skips the prompt; `--quiet` alone fails instead. A reset requires a clean worktree, including untracked and ignored files; assume-unchanged or skip-worktree entries also block reset. Back up local work first: no backup or `git clean` is performed, and submodule worktrees are not recursively reset.

Avoid concurrent Git changes. Quiet mode disables Git terminal credential prompts; configure SSH and credential helpers separately for unattended runs.

## Tests

Run the syntax, ShellCheck, CLI, Git, Docker test-double, and real Compose checks:

```bash
bash check.sh
```

This requires Bash, ShellCheck, Git, `jq`, a Docker daemon, and the Docker Compose plugin. The real Compose integration is included automatically and skips if `busybox:latest` is not already available locally. To run the real Compose integration separately:

```bash
bash tests/test-compose-integration.sh
```

The integration test requires a working Docker daemon and Compose plugin; it skips if `busybox:latest` is not already available locally.

For manual testing, `tests/fixtures/compose/docker-compose.yml` provides two services, image interpolation, a health check, and an inline wrapper. Inspect it without starting containers:

```bash
docker compose -f tests/fixtures/compose/docker-compose.yml config
```

To try it with container-watch, start only `app` (leaving `worker` stopped), then inspect the project with wrappers enabled:

```bash
docker compose -f tests/fixtures/compose/docker-compose.yml up -d app
./container-watch.sh --target tests/fixtures/compose --depth 0 --enable-compose-wrappers --dry-run
docker compose -f tests/fixtures/compose/docker-compose.yml down
```

Set `CW_FIXTURE_PROJECT_NAME` to avoid a Compose project-name collision, or `CW_FIXTURE_APP_IMAGE` to test another image reference. Use the same values for each command.

## Contributing

Contributions are welcome via issues and pull requests.

## License

GNU General Public License v3.0. See [LICENSE](LICENSE).
