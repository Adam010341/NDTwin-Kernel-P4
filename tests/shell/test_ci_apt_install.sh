#!/usr/bin/env bash
#
# tools/ci/apt_install.sh retries `apt-get update` + `apt-get install` as one unit, says which
# attempt failed at which command, and exits with the status of the command that failed last.
#
# [Co-developed with claude code -- Adam]
#
# A stub `sudo` (runs its arguments) and a stub `apt-get` (logs its argv and exits as a per-call
# plan says) go first on PATH; the waits between attempts are set to 0. No apt, no root, no network.
#
# Run:  bash tests/shell/test_ci_apt_install.sh
# Env:  APT_INSTALL_UNDER_TEST=<path>   (point it at a changed copy of the script)
# Exit: 0 every check passed, 1 some check failed, 2 the harness could not start
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${APT_INSTALL_UNDER_TEST:-$HERE/../../tools/ci/apt_install.sh}"
[[ -r "$SCRIPT" ]] || { echo "no apt_install.sh at $SCRIPT"; exit 2; }

PASS=0; FAIL=0
check() {
    if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf '  ok       %s\n' "$1"
    else FAIL=$((FAIL+1)); printf '  FAILED   %s\n             expected: %s\n             actual:   %s\n' "$1" "$2" "$3"; fi
}

T="$(mktemp -d "${TMPDIR:-/tmp}/ci-apt-install-XXXXXX")" && [[ -d "$T" ]] \
    || { echo "mktemp -d failed (TMPDIR unwritable?)"; exit 2; }
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"

# The stub sudo runs a command only if it is a fake in this directory: a bare name is looked up
# here and nowhere else, and a name with a slash in it is refused. An `exec "$@"` handed an
# absolute path would reach the real binary.
cat >"$T/bin/sudo" <<'STUB'
#!/usr/bin/env bash
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cmd="${1:-}"
if [[ -z "$cmd" || "$cmd" == */* || ! -x "$here/$cmd" ]]; then
  echo "sudo: a password is required" >&2
  exit 1
fi
shift
exec "$here/$cmd" "$@"
STUB
# apt-get stub: appends "<subcommand> <argv...>" to $APT_LOG; the exit status of the n-th call of a
# subcommand is the n-th word of $APT_PLAN_<SUBCOMMAND> (the last word repeats; no plan means 0).
cat >"$T/bin/apt-get" <<'STUB'
#!/usr/bin/env bash
args=("$@"); sub=""
i=0
while [ "$i" -lt "${#args[@]}" ]; do
  case "${args[$i]}" in
    -o) i=$((i + 2)); continue ;;
    -*) i=$((i + 1)); continue ;;
    *) sub="${args[$i]}"; break ;;
  esac
done
printf '%s\n' "$sub|$*" >>"$APT_LOG"
n=$(grep -c "^$sub|" "$APT_LOG")
var="APT_PLAN_$(printf '%s' "$sub" | tr a-z A-Z)"
read -r -a plan <<<"${!var:-0}"
idx=$((n - 1)); [ "$idx" -lt "${#plan[@]}" ] || idx=$((${#plan[@]} - 1))
exit "${plan[$idx]}"
STUB
chmod +x "$T/bin/sudo" "$T/bin/apt-get"

# run_case <update plan> <install plan> [args...] -- sets rc, err (stderr), nup, nin, log
run_case() {
    local up="$1" in="$2"; shift 2
    export APT_LOG="$T/apt.log"; : >"$APT_LOG"
    rc=0
    err="$(PATH="$T/bin:$PATH" APT_INSTALL_WAITS="0 0" APT_PLAN_UPDATE="$up" APT_PLAN_INSTALL="$in" \
           bash "$SCRIPT" "$@" 2>&1 >/dev/null)" || rc=$?
    nup=$(grep -c '^update|' "$APT_LOG"); nin=$(grep -c '^install|' "$APT_LOG")
    log="$(cat "$APT_LOG")"
}
nerr() { if [[ -z "$err" ]]; then echo 0; else printf '%s\n' "$err" | wc -l; fi; }

echo "the stub sudo reaches only the fakes beside it"
rc=0; "$T/bin/sudo" /bin/true >/dev/null 2>&1 || rc=$?
check "an absolute path is refused"                1 "$rc"
rc=0; "$T/bin/sudo" true >/dev/null 2>&1 || rc=$?
check "a name with no fake beside it is refused"   1 "$rc"

echo "both commands green on the first attempt"
run_case "0" "0" cmake ninja-build libssh-dev
check "green -> rc 0"                              0 "$rc"
check "  one update"                               1 "$nup"
check "  one install"                             1 "$nin"
check "  install got every package"               yes "$(grep -q '^install|.*-y.* cmake ninja-build libssh-dev$' <<<"$log" && echo yes || echo no)"
check "  update carries Acquire::Retries=3"       yes "$(grep -q '^update|.*Acquire::Retries=3.*Acquire::http::Timeout=30' <<<"$log" && echo yes || echo no)"
check "  install carries Acquire::Retries=3"      yes "$(grep -q '^install|.*Acquire::Retries=3.*Acquire::http::Timeout=30' <<<"$log" && echo yes || echo no)"
check "  nothing on stderr"                       0 "$(nerr)"

echo "update green, install 100 on attempt 1, green on attempt 2"
run_case "0" "100 0" cmake clang
check "retry -> rc 0"                              0 "$rc"
check "  two updates"                              2 "$nup"
check "  two installs"                             2 "$nin"
check "  one stderr line"                          1 "$(nerr)"
check "  it names attempt 1"                       yes "$(grep -q 'attempt 1 ' <<<"$err" && echo yes || echo no)"
check "  it names install"                         yes "$(grep -q 'at install' <<<"$err" && echo yes || echo no)"
check "  it names 100"                             yes "$(grep -q 'status 100' <<<"$err" && echo yes || echo no)"

echo "update fails at attempt 1, then green"
run_case "7 0" "0" cmake
check "update retry -> rc 0"                       0 "$rc"
check "  two updates"                              2 "$nup"
check "  one install (none after the failed update)" 1 "$nin"
check "  stderr names update and 7"                yes "$(grep -q 'at update with exit status 7' <<<"$err" && echo yes || echo no)"

echo "update fails on every attempt"
run_case "100" "0" cmake
check "update always fails -> rc 100"              100 "$rc"
check "  three updates"                            3 "$nup"
check "  no install"                               0 "$nin"
check "  two retry lines and one giving-up line"   3 "$(nerr)"
run_case "9" "0" cmake
check "its status is the failed command's (9)"    9 "$rc"

echo "install fails on every attempt"
run_case "0" "100" cmake
check "install always fails -> rc 100"            100 "$rc"
check "  three updates"                            3 "$nup"
check "  three installs"                           3 "$nin"
check "  last line says giving up"                 yes "$(tail -1 <<<"$err" | grep -q 'attempt 3 of 3 failed at install with exit status 100; giving up' && echo yes || echo no)"
run_case "0" "100 100 5" cmake
check "rc is the LAST failure's status (5)"        5 "$rc"

echo "no arguments, and a bad wait"
run_case "0" "0"
check "no package -> rc 2"                         2 "$rc"
check "  no call logged"                           "" "$log"
check "  a usage line on stderr"                   yes "$(grep -q '^usage:' <<<"$err" && echo yes || echo no)"
export APT_LOG="$T/apt.log"; : >"$APT_LOG"
rc=0; PATH="$T/bin:$PATH" APT_INSTALL_WAITS="1 x" bash "$SCRIPT" cmake >/dev/null 2>&1 || rc=$?
check "a wait that is not a number -> rc 2"        2 "$rc"
check "  and nothing was called"                   "" "$(cat "$APT_LOG")"

echo "an empty APT_INSTALL_WAITS means one attempt"
: >"$APT_LOG"; rc=0
PATH="$T/bin:$PATH" APT_INSTALL_WAITS="" APT_PLAN_UPDATE="0" APT_PLAN_INSTALL="100" bash "$SCRIPT" cmake >/dev/null 2>&1 || rc=$?
check "one attempt -> rc 100"                      100 "$rc"
check "  one update, one install"                  "1 1" "$(grep -c '^update|' "$APT_LOG") $(grep -c '^install|' "$APT_LOG")"

echo
if (( FAIL > 0 )); then
    echo "Ran $((PASS + FAIL)) checks, $FAIL failed"
    exit 1
fi
echo "Ran $((PASS + FAIL)) checks, all passed"
