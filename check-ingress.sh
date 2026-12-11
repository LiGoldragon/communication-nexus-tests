#!/usr/bin/env bash
# Run only the independent recording children, from immutable producer source.
# Execute on the builder. No Matrix fixture, package activation, or Flow CLI.
set -euo pipefail

producer=${1:?absolute communication-nexus checkout}
scratch=${2:?absolute existing scratch directory}
revision=${3:-HEAD}
[[ $# -le 3 && $producer = /* && $scratch = /* ]]
producer=$(realpath -e -- "$producer")
scratch=$(realpath -e -- "$scratch")
[[ -d $scratch && $scratch/ != "$producer/"* ]]
oracle=$(dirname -- "$(realpath -e -- "$0")")/ingress-routing.rs

revision=$(git -C "$producer" rev-parse --verify --end-of-options "$revision^{commit}")
work=$(mktemp -d "$scratch/communication-ingress.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir -- "$work/source" "$work/processes"
git -C "$producer" archive "$revision" | tar -x -C "$work/source"
cp -- "$oracle" "$work/source/crates/communication-emission/tests/independent_ingress_routing.rs"
printf 'Recording-child qualification of Communication %s\n' "$revision"

export TMPDIR=$work/processes
CARGO_TARGET_DIR=$(realpath -m -- "${CARGO_TARGET_DIR:-$work/target}")
[[ $CARGO_TARGET_DIR = "$scratch/"* ]]
COMMUNICATION_RECORDING_ENV=$(command -v env)
COMMUNICATION_RECORDING_SHELL=$(command -v bash)
export CARGO_TARGET_DIR COMMUNICATION_RECORDING_ENV COMMUNICATION_RECORDING_SHELL
cd -- "$work/source"
nix develop --offline --no-write-lock-file "path:$PWD" -c \
  nice -n 10 cargo test --offline --locked -j 2 -p communication-emission --features emitting \
    --test independent_ingress_routing
