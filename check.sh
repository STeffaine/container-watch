#!/usr/bin/env bash
set -euo pipefail

bash -n container-watch.sh check.sh tests/*.sh
./container-watch.sh --help >/dev/null
shellcheck container-watch.sh check.sh tests/*.sh
bash tests/test-lock.sh
bash tests/test-update.sh
bash tests/test-git.sh
bash tests/test-cli.sh
bash tests/test-compose-integration.sh