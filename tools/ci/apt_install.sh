#!/usr/bin/env bash
# [Co-developed with claude code -- Adam]
#
# Install apt packages for CI, retrying `apt-get update` and `apt-get install` as one unit.
#
# An `update` that exits 0 can still leave an incomplete package index (some sources could
# not be fetched), and the `install` after it then fails with "Unable to locate package".
# Retrying the download inside apt does not help in that case, so this script runs the pair again
# from the `update`. The options and what they mean: Acquire::Retries=3 is written out so it does
# not depend on the image's default; Acquire::http::Timeout=30 is apt's connect/idle timeout
# (https downloads inherit it), not a limit on one file or on the whole install; -q (not -qq)
# keeps the Hit/Get/Setting up lines that show which step a stalled run was waiting on.
#
# Usage:
#   apt_install.sh PACKAGE...
#
# One attempt is `sudo apt-get update` followed by `sudo apt-get install -y PACKAGE...`; it
# succeeds only when both exit 0. With the default waits there are three attempts. After a failed
# attempt (other than the last) one line on stderr says which attempt failed, at which command and
# with what exit status, and the script waits before the next one; after the last failed attempt
# one "giving up" line says the same. The waits, in seconds, come from APT_INSTALL_WAITS; the
# default "10 30" applies only when the variable is unset, and a variable that is set but empty
# means no waits, so one attempt. The number of attempts is the number of waits plus one.
#
# Exit status: 0 when an attempt succeeded; the exit status of the command that failed last when
# every attempt failed; 2 for a usage error (no package named, or a wait that is not a whole
# number), in which case nothing is called.

set -u

if [ $# -eq 0 ]; then
  echo "usage: apt_install.sh PACKAGE..." >&2
  exit 2
fi

read -r -a waits <<<"${APT_INSTALL_WAITS-10 30}"
for w in ${waits[@]+"${waits[@]}"}; do
  case "$w" in
    ''|*[!0-9]*) echo "apt_install: APT_INSTALL_WAITS must be whole seconds, got '$w'" >&2; exit 2 ;;
  esac
done
attempts=$(( ${#waits[@]} + 1 ))

opts=(-o Acquire::Retries=3 -o Acquire::http::Timeout=30)
attempt=1
while :; do
  failed_at=""
  sudo apt-get "${opts[@]}" update -q
  rc=$?
  if [ "$rc" -eq 0 ]; then
    sudo apt-get "${opts[@]}" install -y -q "$@"
    rc=$?
    [ "$rc" -eq 0 ] || failed_at="install"
  else
    failed_at="update"
  fi

  if [ -z "$failed_at" ]; then
    exit 0
  fi

  if [ "$attempt" -ge "$attempts" ]; then
    echo "apt_install: attempt $attempt of $attempts failed at $failed_at with exit status $rc; giving up" >&2
    exit "$rc"
  fi
  wait_s="${waits[$((attempt - 1))]}"
  echo "apt_install: attempt $attempt of $attempts failed at $failed_at with exit status $rc; retrying in $wait_s s" >&2
  sleep "$wait_s"
  attempt=$((attempt + 1))
done
