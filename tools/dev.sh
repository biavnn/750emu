#!/usr/bin/env bash
# Run a command inside the g3core development container (tools/docker/Dockerfile),
# with this repository mounted at /work/g3core. Builds the image on first use.
#
#   tools/dev.sh make test
#   tools/dev.sh make randtest N=20
#   tools/dev.sh                 # interactive shell
#   tools/dev.sh tools/synth.sh  # synthesis (needs the tools volume, see tools/synth.sh)
#
# If the Docker volume "g3core-tools" exists it is mounted at /opt/tools; it holds
# the OSS CAD Suite used for synthesis, kept out of the image and the repo.
set -euo pipefail
cd "$(dirname "$0")/.."
IMG=g3core-dev
if ! docker image inspect $IMG >/dev/null 2>&1; then
    docker build -t $IMG tools/docker
fi
TTY=-i; [ -t 0 ] && [ -t 1 ] && TTY=-it
VOL=(); docker volume inspect g3core-tools >/dev/null 2>&1 && VOL=(-v g3core-tools:/opt/tools)
[ $# -eq 0 ] && set -- bash
exec docker run --rm $TTY -v "$PWD":/work/g3core ${VOL[@]+"${VOL[@]}"} $IMG "$@"
