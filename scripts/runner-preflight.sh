#!/bin/sh
# Runner preflight — one named list, per job, of the host tools that job invokes (#112).
#
# Arguments are `tool:package` pairs (a bare `tool` means the package has the same name);
# with no arguments the list is read from PREFLIGHT_TOOLS, which is how these exact bytes
# run inline as a workflow step.
#
# Everything present: exit 0 without touching apt or the network, printing the wall time.
# Something missing: ONE `sudo -n apt-get install` for all of it, the apt lists refreshed
# only when they are absent or older than 24 h, then a re-check. Still missing, or sudo
# refused: exit 1 with an ::error:: naming the tools, so a runner that cannot carry a job
# says so at step one instead of failing three steps later.
#
# `--check` never installs: for a job on a runner without sudo, and for the fixture harness.
set -eu

install=1
if [ "${1:-}" = "--check" ]; then
  install=0
  shift
fi
if [ $# -eq 0 ]; then
  # shellcheck disable=SC2086  # a space-separated list in one variable, by design
  set -- ${PREFLIGHT_TOOLS:-}
fi
if [ $# -eq 0 ]; then
  echo "::error::preflight: no tool list (arguments, or PREFLIGHT_TOOLS)"
  exit 2
fi

started=$(date +%s%N)
missing=""
packages=""
for pair in "$@"; do
  tool=${pair%%:*}
  if ! command -v "$tool" >/dev/null 2>&1; then
    missing="$missing $tool"
    packages="$packages ${pair#*:}"
  fi
done

if [ -n "$missing" ]; then
  if [ "$install" -eq 0 ]; then
    echo "::error::preflight --check: not installed:$missing"
    exit 1
  fi
  # A provisioned runner must not pay an apt round trip on every job: refresh the lists
  # only when they are absent or older than 24 h.
  if [ -z "$(find /var/lib/apt/lists -maxdepth 1 -name '*Packages*' -mmin -1440 2>/dev/null | head -n 1)" ]; then
    sudo -n apt-get update -qq || { echo "::error::preflight: apt-get update failed, cannot install:$missing"; exit 1; }
  fi
  # shellcheck disable=SC2086  # ONE apt transaction for every missing package: splitting is the point
  if ! sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $packages; then
    echo "::error::preflight: could not install:$missing (sudo -n refused, or apt failed)"
    exit 1
  fi
  for tool in $missing; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "::error::preflight: still missing after install: $tool"
      exit 1
    fi
  done
fi

ended=$(date +%s%N)
echo "preflight: started=$started ended=$ended elapsed=$(( (ended - started) / 1000000 ))ms"
