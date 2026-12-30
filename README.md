# container-watch

`container-watch.sh` automatically updates running Docker Compose projects when their Git-tracked files change.

## Requirements

- Bash
- Git
- Docker with the Compose plugin
- `jq`
- `flock`
- A Git worktree with a configured upstream

## Installation

Download the script and make it executable:

```bash
curl -fL -o container-watch.sh \
  https://raw.githubusercontent.com/steffaine/container-watch/main/container-watch.sh
chmod +x container-watch.sh
```

This replaces an existing `container-watch.sh` in the current directory.

## Quick start

```bash
# Watch and update projects
./container-watch.sh

# Preview without changing state
./container-watch.sh --dry-run

# Check running container images
./container-watch.sh --check-images
```

## Project discovery

By default, container-watch searches one directory below the target. The target itself is project `.`:

```text
target/
├── project1/
│   ├── compose.yaml
│   └── compose.override.yaml
└── project2/
    └── docker-compose.yml
```

Supported primary files are:

- `compose.yaml`
- `compose.yml`
- `docker-compose.yaml`
- `docker-compose.yml`

A directory may contain one primary file and its matching override:

- `compose.override.yaml` for `compose.yaml`
- `compose.override.yml` for `compose.yml`
- `docker-compose.override.yaml` for `docker-compose.yaml`
- `docker-compose.override.yml` for `docker-compose.yml`

Discovery fails for multiple primary files, mismatched or orphaned overrides, and conflicting override files.

To skip mounted data directories during discovery, exclude their directory name at any depth:

```bash
./container-watch.sh --depth 10 --exclude-dir deploy
```

Matching directories are not entered, so their contents do not need to be readable. The option can be repeated and accepts shell-style name patterns; quote patterns to prevent shell expansion. It applies below the target, not to the target itself. No directories are excluded by default.

Project IDs are target-relative paths, such as `team/project`. Use `./project` to distinguish a project directly below the target from a nested project with the same directory name.

## CLI reference

Use `./container-watch.sh [OPTION]...`.

| Option | Description | Default |
| --- | --- | --- |
| `-t, --target DIR` | Operate in `DIR` instead of the current directory. Relative paths resolve from the invocation directory. | Current directory |
| `-d, --depth N` | Search up to `N` directory levels below the target. `0` searches the target itself. | `1` |
| `--exclude-dir PATTERN` | Prune directories whose names match `PATTERN` at any depth. May be repeated. | None |
| `-c, --commit-step N` | Pull and deploy at most `N` upstream commits at a time, oldest first. `0` advances to the latest commit. | `0` |
| `-n, --dry-run` | Preview Git synchronization and project actions without changing state or contacting remotes and registries. | Disabled |
| `-q, --quiet` | Disable prompts and Git credential prompts. Image mismatches are redeployed automatically. Logs remain enabled. | Disabled |
| `-f, --force-run` | Bypass the target-directory lock. | Disabled |
| `-a, --force-all` | Recreate running services in every non-ignored project, even when unchanged. | Disabled |
| `--force-reset` | Reset a clean diverged checkout to upstream, discarding divergent local commits. | Disabled |
| `-i, --check-images` | Compare running replicas with the images configured in Compose and offer redeployment. | Disabled |
| `--check-all-image-ids` | With `--check-images`, pull and compare image IDs for pinned tags as well as `latest`. | Disabled |
| `--ignore-images IMG` | Skip a matching image reference during image checks. May be repeated. | None |
| `--ignore-project PROJ` | Skip a matching target-relative path or unique directory name. May be repeated. | None |
| `--include-project PROJ` | Process a matching target-relative path or unique directory name. May be repeated. | None |
| `-p, --prune-images` | Prune dangling Docker images after successful updates and checks. | Disabled |
| `--enable-compose-wrappers` | Allow trusted inline Compose wrappers (`x-container-watch.wrapper`). | Disabled |
| `--health-timeout N` | Wait up to `N` seconds for selected replicas to become ready. `0` performs one check. | `60` |
| `--health-interval N` | Wait `N` seconds between readiness checks. | `2` |
| `--self-update` | Replace the running script with the upstream copy and rerun using the same arguments. | Disabled |
| `--self-update-repo URL` | Set the self-update repository. | `https://github.com/steffaine/container-watch.git` or `CONTAINER_WATCH_REPO` |
| `--self-update-ref REF` | Set the self-update branch or tag. | Repository default branch |
| `-v, --version` | Print the script version. | - |
| `-h, --help` | Print command help. | - |

Argument rules:

- Quote paths or project names containing spaces.
- Use `./project` for a relative project path beginning with `-`.
- Exclusions take precedence over inclusions.
- A bare directory name works with project filters only when it is unique.
- `--health-interval` must be positive.
- `--depth` accepts `0` through `2147483646`.
- Invalid arguments are reported on stderr with exit status `2` and a help hint.

Each filter option takes exactly one value. Repeat the option for multiple values:

```bash
./container-watch.sh --depth 2 --ignore-project api --ignore-project 'team space/project'
```

This skips two projects: the uniquely named `api` directory and the `project` directory inside `team space`, relative to the target. `--depth 2` includes the nested project in the search. Other projects remain eligible for processing.

For a Bash array, put each project in its own array entry and construct the argument list by repeating the option:

```bash
projects=(api 'team space/project')
args=()
for project in "${projects[@]}"; do
  args+=(--ignore-project "$project")
done
./container-watch.sh --depth 2 "${args[@]}"
```

## Updates

The script synchronizes the checkout, discovers running projects, and updates only services that are already running. It does not automatically start stopped services or dependencies, and it does not remove new or stopped services.

Before the first successful deployment, each project's checkpoint starts at the checkout commit used for that run. Later updates compare the project checkpoint with `HEAD`. Shared-path declarations can extend this check.

### Update behavior

| Behavior | Result |
| --- | --- |
| Changed project | Pulls and redeploys only selected running services with preserved replica counts. |
| Failed update | Leaves a pending retry and preserves selected services, replica counts, and forced recreation. |
| Pending service removed | Skips that service and leaves its containers untouched. |
| Project removed | Reports it and leaves containers, volumes, and pending state untouched. |
| Project has no running containers | Skips it; pending state remains for a later run. |
| `--force-all` | Adds Compose `--force-recreate` to selected running services. |

Checkpoints advance after updates, image checks, and pruning succeed. If one project fails, checkpoints already committed for earlier successful projects remain valid.

After deployment, container-watch waits for each selected replica to be running. Containers with health checks must also report healthy. Readiness failure does not roll back the deployment.

## Compose options

Set literal Compose arguments in the project's primary Compose file:

```yaml
x-container-watch:
  up-options: ["--timeout", "30", "--pull", "always"]
  down-options: ["--timeout", "30"]
```

| Key | Meaning |
| --- | --- |
| `up-options` | Extra arguments passed to `docker compose up -d --no-deps`. |
| `down-options` | A nonempty list opts in to `docker compose down` before `up`; options such as `--volumes` may remove volumes. |

Rules:

- Each option must be a nonempty string in a YAML list. Each list item is one argument; no shell expansion is performed.
- Omitted or empty lists add no options. An empty `down-options` list does not run `down`.
- Only the primary file's `x-container-watch` settings are used, not those in override files.
- `--force-all` cannot be combined with `--no-recreate` in `up-options`.

Inline settings are read without interpolation and require Compose support for:

```bash
docker compose -f <primary-file> config \
  --no-interpolate --no-env-resolution --format json
```

## Compose wrappers

Wrappers are opt-in and execute project-controlled code. Enable them only for trusted repositories.

Define the wrapper in the primary Compose file:

```yaml
x-container-watch:
  wrapper: 'exec infisical run -- docker compose "$@"'
```

Add `--enable-compose-wrappers` to enable it. Wrappers in override files are ignored.

The wrapper:

- Runs from the project directory.
- Receives absolute `-f` paths for the primary and matching override files.
- Must forward the complete `"$@"` argument list and preserve Compose's exit status.
- Runs for pull, down, up, configuration, and image inspection.
- Does not run plain Docker image commands or for stopped projects.

Container-watch bootstraps the wrapper configuration without interpolating the project environment. A wrapper or secret tool failure fails the run. Git updates can change the tracked wrapper configuration before it executes.

Dry runs execute wrappers for read-only inspection, so secret tools may still authenticate or contact external services.

A SOPS wrapper using a project-relative encrypted file:

```yaml
x-container-watch:
  wrapper: |
    exec sops exec-env secrets/production.env "exec docker compose --env-file /dev/null$(printf ' %q' "$@")"
```

The `printf %q` form quotes forwarded Compose arguments for SOPS. Keep decryption keys outside the Compose file and configure SOPS authentication in the container-watch environment. Avoid logging secrets or resolved Compose configuration.

## Shared Git paths

To select a project when a change occurs outside its project directory, add `.container-watch-paths` beside the project's primary Compose file:

```text
# Repository-root-relative paths
shared/config
common files/app.env
```

The declaration uses one literal, case-sensitive path per line:

- Blank lines and lines beginning with `#` are ignored.
- Spaces are preserved.
- Directories include tracked files recursively.
- Paths must be relative to the Git worktree root, without `./`, trailing slashes, `.` components, or `..` components.
- Globs, paths beginning with `#`, and paths containing newlines are unsupported.

Declarations are read from `HEAD`. A shared change causes the normal project update but does not infer whether Compose should rebuild or restart an application. Tracked changes are compared at project checkpoints; uncommitted changes are ignored.

## Image checks

`--check-images` checks every running replica of each running project:

- Build-only services without a resolved image are skipped.
- `--ignore-images` skips matching configured image references.
- Name mismatches show the expected and running images.
- Image-ID drift checks `latest` tags by default.
- `--check-all-image-ids` also checks pinned tags.
- Interactive mode asks before redeployment.
- `--quiet` redeploys mismatches automatically.
- Inspection and required image-pull failures fail the run.

Plain Docker image inspection and pulls do not use Compose wrappers.

## Git synchronization

Normal runs fetch the configured upstream and fast-forward to it. Local-only commits are retained; divergent histories stop unless reset is explicitly authorized.

When histories diverge, container-watch reports divergent local commits and requires one of:

- Interactive confirmation
- `--force-reset`
- A clean checkout and a common Git ancestor

`--quiet` does not replace the reset confirmation; use `--force-reset` for unattended reset behavior.

A reset requires no tracked, untracked, or ignored changes and rejects assume-unchanged or skip-worktree entries. Container-watch does not back up local work or clean submodules. Submodule worktrees are not reset recursively.

Normal runs take a nonblocking lock on the target directory. Different targets may run concurrently. `--force-run` bypasses the lock and must be independently coordinated.

### Commit stepping

Use `--commit-step N` to deploy upstream commits incrementally:

```bash
./container-watch.sh --commit-step 1
```

Each cycle pulls and deploys up to `N` commits, oldest first, until `HEAD` reaches upstream.

### Dry runs

Dry runs:

- Use the current checkout and cached upstream reference.
- Do not fetch, pull images, acquire the lock, prompt, or perform health checks.
- Cannot predict remote commits or image-ID drift.
- Execute wrappers for read-only inspection.

## Self-update

Normal runs check the configured self-update repository and warn when the script differs. They do not replace the script unless `--self-update` is passed.

| Setting | Source |
| --- | --- |
| Repository | `--self-update-repo`, then `CONTAINER_WATCH_REPO`, then the default GitHub repository |
| Ref | `--self-update-ref`, then the repository default branch |

If the running script is tracked in the target checkout, synchronization stops before a pull or reset that would change it. Run a copy outside the checkout or use `--self-update`.

## Compose project names

Before Docker actions, container-watch matches running containers by Compose working-directory and configuration-file labels.

- Projects without running containers are skipped.
- Running containers must expose identifying Compose labels.
- Compose names must be unique across discovered running projects.
- Unique names are validated against the resolved Compose configuration.
- Stopped or excluded projects that cannot be collision-checked produce warnings.
- Projects outside the target are not part of this check.

## Testing

Run the complete syntax, ShellCheck, CLI, Git, Docker test-double, and real Compose suite:

```bash
bash check.sh
```

It requires Bash, ShellCheck, Git, `jq`, Docker, and the Docker Compose plugin. The real Compose integration skips if `busybox:latest` is unavailable locally.

```bash
# Compose integration only
bash tests/test-compose-integration.sh
```

## Contributing

Contributions are welcome via issues and pull requests.

## License

GNU General Public License v3.0. See [LICENSE](LICENSE).
