#!/bin/sh
# Upgrades the ca-certificates package so the system CA bundle drops the compromised eMudhra roots
# (eMudhra intermediate CA compromise, https://emudhra.we-have-a-problem.com/#linux).
# Only upgrades ca-certificates (never installs it or other packages). Safe to run more than once.
# Supports apt-based distributions; other package managers exit non-zero so the policy keeps failing visibly.
#
# Fleet kills scripts after 300 seconds with no output beyond "signal: terminated". Every apt step
# here is bounded (lock wait, network timeouts, and an overall `timeout`) so the script finishes on
# its own well inside that limit and reports which step got stuck.

if ! command -v apt-get >/dev/null 2>&1; then
  echo "apt-get not found. Update ca-certificates with this host's package manager." >&2
  exit 1
fi

if ! dpkg -s ca-certificates >/dev/null 2>&1; then
  echo "ca-certificates isn't installed on this host, nothing to upgrade." >&2
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive
# Keep needrestart (if installed) from prompting.
export NEEDRESTART_MODE=a
export NEEDRESTART_SUSPEND=1

# Wait up to 60s for another apt/dpkg (e.g. unattended-upgrades) to release the lock instead of
# blocking indefinitely; cap each network fetch so an unreachable mirror fails instead of hanging.
APT_OPTS="-o DPkg::Lock::Timeout=60 -o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20 -o Acquire::Retries=1"

# Run a command with a hard time limit when coreutils `timeout` is available.
run_limited() {
  limit=$1
  shift
  if command -v timeout >/dev/null 2>&1; then
    timeout --kill-after=10 "$limit" "$@"
  else
    "$@"
  fi
}

holders() {
  ps -eo pid,etimes,args 2>/dev/null | grep -E 'apt|dpkg|unattended' | grep -v grep
}

before=$(dpkg-query -W -f='${Version}' ca-certificates)
echo "ca-certificates installed version: $before"

echo "Step 1/2: apt-get update"
# shellcheck disable=SC2086
run_limited 100 apt-get update -qq $APT_OPTS
rc=$?
if [ "$rc" -ne 0 ]; then
  echo "apt-get update failed or timed out (exit $rc). apt/dpkg processes running now:" >&2
  holders >&2
  exit 1
fi

echo "Step 2/2: apt-get install --only-upgrade ca-certificates"
# shellcheck disable=SC2086
run_limited 150 apt-get install -y -qq --only-upgrade $APT_OPTS \
  -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
  ca-certificates
rc=$?
if [ "$rc" -ne 0 ]; then
  echo "apt-get install failed or timed out (exit $rc). apt/dpkg processes running now:" >&2
  holders >&2
  exit 1
fi

after=$(dpkg-query -W -f='${Version}' ca-certificates)

if [ "$before" = "$after" ]; then
  echo "ca-certificates is already the newest available version ($after). If the policy still fails, the distribution hasn't shipped the fix; see https://emudhra.we-have-a-problem.com/#linux."
else
  echo "Upgraded ca-certificates $before -> $after."
fi
