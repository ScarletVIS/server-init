#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
scripts=(setup-server.sh lib/*.sh modules/*.sh tests/*.sh)
for script in "${scripts[@]}"; do bash -n "$script"; done
shellcheck -x -P SCRIPTDIR "${scripts[@]}"
python3 -B -m unittest discover -s tests -v
