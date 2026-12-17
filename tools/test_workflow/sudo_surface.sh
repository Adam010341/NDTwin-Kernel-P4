#!/usr/bin/env bash
#
# sudo_surface.sh -- the root privileges `ndt` needs, declared once, in a form that is READ.
#
# [Co-developed with claude code -- Adam]
#
# Why this file exists
#
# `ndt` calls `sudo -n` from many places. Every call goes through /usr/local/sbin/ndtwin-lab,
# which the manual teaches the reader to grant, except the one for ovs-vsctl:
#
#   ovs_bridge_count   sudo -n ovs-vsctl list-br
#
# The forwarding check (dataplane_ok) and `ndt ping` use the helper's host-ping verb, which pings
# from inside a Mininet host with no grant of its own: `ndt` makes no `sudo mnexec` call, and the
# table below has no row for it.
#
# The website's User Manual -> NDTwin Kernel -> Operate an Emulated (Software) Network ->
# "Native-Linux Excution Environment" teaches exactly one sudoers line, for ndtwin-lab. No
# page of the Installation or User Manual mentions ovs-vsctl, ifconfig or tc.
# doc/2026-11-05_user-guide.md section 3.2 teaches the two grants `ndt` needs; the website's
# manual does not, and a new reader who only walks the manual never meets that section.
#
# So a reader who followed the manual exactly ended up with the one permission set that armed the
# defect: ndtwin-lab granted, so `topo-stop` and `topo-start` worked and the fabric really did
# get torn down -- and ovs-vsctl refused, so the guard that was supposed to stop that teardown
# read zero bridges and did not fire. Neither half is dangerous alone. (Now it says "cannot tell".)
#
# What a refusal used to look like
#
#   ovs_bridge_count() { sudo -n ovs-vsctl list-br 2>/dev/null | grep -c . || true; }
#
# Three separate erasures of the same evidence: `2>/dev/null` drops sudo's message, the pipe
# replaces sudo's exit status with grep's, and `|| true` drops what is left. The function
# returns 0 -- the same answer as a machine with no OVS bridges -- so `ndt up p4`'s "refuse to
# run over a live OVS fabric" guard never fires and the fabric is torn down silently. The
# other call site turned the same kind of refusal into a specific, false assertion:
# `h1 cannot reach 10.0.0.2 -- fabric is up but not forwarding`. (It no longer needs a grant of its
# own; its verdict comes from what ping printed, and an exit status alone never decides it, see dataplane_ok.)
#
# 🔴 How NOT to ask the question: `sudo -n -l -- <cmd>`
#
# The obvious probe is to ask sudo whether it would allow the command. It does not answer that
# question. Measured on this machine 2026-09-03, sudo 1.9.15p5:
#
#   $ sudo -n -l -- ovs-ofctl dump-flows s1   -> rc 0, prints /usr/bin/ovs-ofctl dump-flows s1
#   $ sudo -n    ovs-ofctl --version          -> rc 1, "sudo: a password is required"
#
# `-l` answers "may this user run it", and an account that also carries a blanket
# `(ALL : ALL) ALL` beside the narrow NOPASSWD rules gets yes to everything -- including the commands
# that in fact need a password this script cannot supply. A probe built on it would have had
# exactly zero discriminating power on the machine it was written for, which is the same defect
# it was meant to detect, one level up.
#
# What actually discriminates -- and the one place the wording decides
#
#   rc says whether the answer came back; the wording says why it did not.
#
# `sudo -n` exits non-zero when it refuses, and the wrapped command's exit status when it runs.
# So a caller that keeps the exit status can always tell "I got an answer" from "I did not",
# without parsing anything. That half is locale-proof and sudo-version-proof, and the callers that
# need only that half -- ovs_bridge_count, sflow_query/sflow_why in ndt, and
# guard_no_live_ovs's message -- take their verdict from the exit status and use the stderr
# classifier below (ndt_sudo_refused) only to word the message ("add this sudoers line" versus
# "the command itself failed"). For them a wrong guess makes the message wrong, never the verdict.
#
# 🔴 ndt_sudo_probe is NOT one of them. [Co-developed with claude code -- Adam] (corrected
# 2026-09-27: this paragraph used to say the classifier decides nothing, anywhere.) A probe that
# exits non-zero is ambiguous -- sudo refused it, or sudo ran it and it failed (ovs-vsctl with no
# ovsdb to talk to) -- and ndt_sudo_probe resolves that BY THE WORDING: a wording
# ndt_sudo_refused knows means refused (1); a "sudo:" line it does not know, and that is not one
# of sudo's known non-fatal warnings, means could not tell (2, ndt_sudo_unread); no "sudo:" line
# at all means the program's own failure, granted (0). Its answer is
# ndt_sudo_report's row and return code, i.e. the "sudo grants" line of `ndt status` and whether
# `ndt status --check` lists a missing grant as a problem (ndt cmd_status). So there the wording IS
# the verdict. Until 2026-09-27 a refusal worded some other way --
# another sudo's, a PAM or requiretty refusal, a test harness's shim -- was reported as a live
# grant; it was seen: the nolab shim of the 09-27 gates ("sudo: refused by the nolab shim (a lab
# command)") made `ndt status` print "all 3 granted" (tests/shell/lib_probe_stub.sh, "WHAT THE
# STUB FIXES"). Now only a refusal that prints no "sudo:" line at all still reads as granted.
#
# Not covered here: tools/test_workflow/faults.sh keeps its own privileged surface in
# FAULTS_TC / FAULTS_KILL (bare `tc` and bare `kill`), documented in its header. It is a
# second surface with the same shape; it is not wired
# to this table.
#
# Defines functions and data only -- no side effects, so sourcing it from a test is safe.

# --- the table ---------------------------------------------------------------------
#
#   key|probe|target|taught_by|consequence|amounts_to
#
# key          what a caller names when it wants a rule or an explanation.
# probe        a HARMLESS command with the real shape, for reporting whether the grant is
#              live. Real shape and not `--version`, because a sudoers rule may pin arguments:
#              a probe that does not look like the call it stands for can pass while the call
#              is refused.
# target       the absolute path a sudoers rule has to name. `command -v` on this machine is
#              what these were resolved from; a machine that installs the binary elsewhere
#              needs the rule to name its own path, which is why this is a column.
# taught_by    where the reader is told to grant it -- or NOWHERE, which is the finding.
# consequence  what the CALLER answers when the grant is missing. This is the column the code
#              did not have: every one of these refusals used to arrive as a plausible value.
# amounts_to   optional: what the grant gives the account on a machine set up from the user guide,
#              printed after "granted" on the row's line of the report. [Co-developed with claude code -- Adam]
NDT_SUDO_TABLE="$(cat <<'TABLE'
lab|/usr/local/sbin/ndtwin-lab status|/usr/local/sbin/ndtwin-lab|NDTwin User Manual > NDTwin Kernel > Operate an Emulated (Software) Network > Native-Linux Excution Environment, step 3, and doc/2026-11-05_user-guide.md section 3.2|lab_session() answers 2, "cannot tell", when `ndtwin-lab status` fails, so `ndt up p4` stops before it touches the fabric (rc 5), `ndt status` prints the topo session as unknown and lists it under --check, `ndt clean` and the rollback say they cannot tell and end non-zero, and `ndt down` still calls topo-stop and cleanup (the missing grant refuses those too, so it says they did not run), counts the unchecked session as part of what it tears down, ends non-zero and keeps the 'ndt up' record, and the forwarding check at the end of `ndt up` and `ndt ping` say they could not run|root-equivalent: its verbs run the topology scripts and the two apps as root (user guide 3.2)
ovs-vsctl|ovs-vsctl list-br|/usr/bin/ovs-vsctl|NOWHERE in the website's Installation or User Manual -- doc/2026-11-05_user-guide.md section 3.2 teaches it|with a topo session present and Open vSwitch running, ovs_bridge_count() answers 2, "cannot tell" (it used to answer 0, which is also the answer for "there is no OVS here"), so `ndt up p4` stops with "cannot tell whether an OVS fabric is running under the topo session" (rc 5) before it touches the fabric, unless the session is a running P4 fabric of the size asked for, which it reuses without asking; with Open vSwitch running and no bmv2 switch up, `ndt status` cannot tell the data plane
TABLE
)"

# ndt_sudo_rows [key] -- table rows, or the one row named by key.
ndt_sudo_rows() {
    local want="${1:-}" key rest
    while IFS='|' read -r key rest; do
        [[ -z "$key" ]] && continue
        [[ -n "$want" && "$want" != all && "$want" != "$key" ]] && continue
        printf '%s|%s\n' "$key" "$rest"
    done <<<"$NDT_SUDO_TABLE"
}

# ndt_sudo_field <key> <column-number> -- one field, empty if the key is unknown.
ndt_sudo_field() {
    local row; row="$(ndt_sudo_rows "$1")"
    [[ -z "$row" ]] && return 1
    cut -d'|' -f"$2" <<<"$row"
}

# ndt_sudo_rule <key> -- the sudoers line to add, ready to paste, with the real user in it.
ndt_sudo_rule() {
    local target; target="$(ndt_sudo_field "$1" 3)" || return 1
    printf '%s ALL=(root) NOPASSWD: %s\n' "$(id -un)" "$target"
}

# --- asking the question -------------------------------------------------------------

# Stderr of the last ndt_sudo_capture. Callers word their error messages with it; ndt_sudo_probe
# also takes its granted / refused / could-not-tell verdict from it -- see "What actually
# discriminates" above.
NDT_SUDO_STDERR=""

# ndt_sudo_capture <binary> [args...] -- run it under `sudo -n`, keeping BOTH halves of the
# evidence: the command's stdout on stdout, sudo's stderr in NDT_SUDO_STDERR, and sudo's exit
# status as the return value. That exit status is the whole point -- the old call sites piped
# it into `grep -c` or `|| true` and then could not tell a refusal from an answer.
#
# LC_ALL/LANGUAGE are pinned so the classifier below sees one wording, not the operator's.
ndt_sudo_capture() {
    local errfile rc
    NDT_SUDO_STDERR=""
    errfile="$(mktemp "${TMPDIR:-/tmp}/ndt-sudo-err-XXXXXX")" || return 125
    LC_ALL=C LANGUAGE=C sudo -n "$@" 2>"$errfile"
    rc=$?
    NDT_SUDO_STDERR="$(cat "$errfile" 2>/dev/null)"
    rm -f "$errfile"
    return "$rc"
}

# ndt_sudo_refused -- did the last ndt_sudo_capture fail because sudo refused, rather than
# because the command ran and failed? For most callers it only picks the WORDING of a message:
# they took their verdict from the exit status already. ndt_sudo_probe is the exception -- it
# takes its VERDICT from this answer: for that caller a refusal worded in a way missing here is
# "could not tell" when sudo says it on a "sudo:" line (ndt_sudo_unread), and a live grant only when
# it prints no such line (see "What actually discriminates" above).
#
# The first pattern is measured on this machine (sudo 1.9.15p5, 2026-09-03, `sudo -n
# ovs-ofctl --version` with no matching NOPASSWD rule -> rc 1, "sudo: a password is required").
# The rest are sudo's other refusal wordings, held here so a machine that produces one of them
# gets the same message rather than a shrug.
ndt_sudo_refused() {
    case "$NDT_SUDO_STDERR" in
        *"a password is required"*)                       return 0 ;;
        *"a terminal is required to read the password"*)  return 0 ;;
        *"no tty present and no askpass program"*)        return 0 ;;
        *"is not allowed to execute"*)                    return 0 ;;
        *"sudo: command not found"*)                      return 0 ;;
        *"you must have a tty"*)                          return 0 ;;   # requiretty (09-27)
        *) return 1 ;;
    esac
}

# [Co-developed with claude code -- Adam] (2026-09-27)
# sudo's own NON-FATAL warnings. sudo prints these on stderr and then RUNS the command, so a
# "sudo:" line that is one of them says nothing about whether the grant is live. An explicit list,
# not a pattern: a pattern broad enough to catch the next warning
# is broad enough to swallow the next refusal.
#   unable to resolve host   the machine's own hostname is missing from /etc/hosts
#   setrlimit(RLIMIT_CORE)   containers, and hosts whose core-dump rlimit sudo may not raise
NDT_SUDO_WARNINGS=("unable to resolve host" "setrlimit(RLIMIT_CORE)")
NDT_SUDO_UNREAD=""

# ndt_sudo_unread -- did the last ndt_sudo_capture's sudo say something ON ITS OWN ACCOUNT -- a
# stderr line that starts with "sudo:" and is not one of NDT_SUDO_WARNINGS -- that
# ndt_sudo_refused does not know? Sets NDT_SUDO_UNREAD to the first such line. Examples:
# "sudo: PAM account management error: ...", "sudo: ovs-vsctl: command not found" (secure_path),
# and the gates' own nolab shim, "sudo: refused by the nolab shim (a lab command)". A command
# that ran and failed speaks in its own name ("ovs-vsctl: ... database connection failed"), not
# in sudo's, so it is not caught here.
ndt_sudo_unread() {
    local line w warn
    NDT_SUDO_UNREAD=""
    while IFS= read -r line; do
        [[ "$line" == "sudo:"* ]] || continue
        warn=0
        # anchored at "sudo: " and matched on the whole entry, so an entry cannot swallow a
        # fatal line that merely shares its words ("sudo: unable to execute ...")
        for w in "${NDT_SUDO_WARNINGS[@]}"; do
            [[ "$line" == "sudo: $w"* ]] && { warn=1; break; }
        done
        (( warn )) && continue
        NDT_SUDO_UNREAD="$line"
        return 0
    done <<<"$NDT_SUDO_STDERR"
    return 1
}

# ndt_sudo_explain <key> -- the two lines an error message owes the reader when a grant is
# missing: what it costs, and the exact line that fixes it. Printed by the caller that could
# not get its answer, next to the refusal itself.
ndt_sudo_explain() {
    local key="$1" taught consequence
    taught="$(ndt_sudo_field "$key" 4)" || { printf '   (no sudo_surface.sh row for %s)\n' "$key"; return 1; }
    consequence="$(ndt_sudo_field "$key" 5)"
    printf '   without it: %s\n' "$consequence"
    printf '   grant it:   %s\n' "$(ndt_sudo_rule "$key")"
    printf '   taught in:  %s\n' "$taught"
}

# ndt_sudo_probe <key> -- run this row's harmless probe.
#   0 the grant is live
#   1 sudo refused it
#   2 could not tell: no sudo, the program is not installed on this machine, or sudo said
#     something on its own account that ndt_sudo_refused cannot read (NDT_SUDO_UNREAD holds it)
# [Co-developed with claude code -- Adam] (2026-09-27) A probe that
# exits non-zero is ambiguous -- sudo refused, or sudo ran it and it failed (ovs-vsctl with no ovsdb
# to talk to) -- and until this date every wording ndt_sudo_refused did not know was read as the
# second, i.e. as GRANTED: requiretty, PAM, secure_path's "command not found", and the gates'
# nolab shim all made `ndt status` print a live grant. Now a "sudo:" line that is neither a
# known refusal nor a known warning is "could not tell" (2). What is still read as granted: a
# non-zero exit with no "sudo:" line at all -- the program's own failure, and equally a refusal
# that prints nothing (a silent shim); from stderr the two cannot be told apart.
ndt_sudo_probe() {
    local key="$1" probe bin
    NDT_SUDO_UNREAD=""
    probe="$(ndt_sudo_field "$key" 2)" || return 2
    bin="${probe%% *}"
    command -v sudo >/dev/null 2>&1 || return 2
    command -v "$bin" >/dev/null 2>&1 || return 2
    # shellcheck disable=SC2086
    ndt_sudo_capture $probe >/dev/null && return 0
    ndt_sudo_refused && return 1
    ndt_sudo_unread && return 2
    # The command ran and failed on its own account -- the grant is live. (Or sudo refused and said
    # so on no "sudo:" line at all -- a silent refusal: from here the two cannot be told apart.)
    return 0
}

# [Co-developed with claude code -- Adam]
# ndt_sudo_unlimited <program> -- does sudo's own list of this account's rules (`sudo -n -l`) hold a
# rule that runs <program> as root, without a password, with no arguments named (sudoers then allows
# any)? Prints the program's path as the rule names it.
#   0 such a rule is listed   1 none is listed   2 the list could not be read
# This reads what the list SAYS; it runs nothing through the rule. The listing is not the probe the
# header warns about (`sudo -n -l -- <cmd>`): that one answers "may run" whatever the password, and
# here only a rule tagged NOPASSWD counts. A rule a later line overrides is not worked out.
# sudo indents each rule by 4 spaces and, when it wraps a long one, the rest by more: those lines
# are joined back before the rule is read.
ndt_sudo_unlimited() {
    local prog="$1" out line rules="" rule item runas ru nopw insec=0
    out="$(ndt_sudo_capture -l)" || return 2
    while IFS= read -r line; do
        if [[ "$line" == *"may run the following commands"* ]]; then insec=1; continue; fi
        (( insec )) || continue
        if [[ "$line" =~ ^\ {4}\( ]]; then
            rules+=$'\n'"${line#    }"
        elif [[ "$line" =~ ^\ {5,}[^\ ] && -n "$rules" ]]; then
            rules+=" ${line#"${line%%[! ]*}"}"
        else
            insec=0
        fi
    done <<<"$out"
    while IFS= read -r rule; do
        [[ -z "$rule" ]] && continue
        runas=""; nopw=0
        while IFS= read -r item; do
            item="${item//$'\x01'/,}"
            item="${item#"${item%%[! ]*}"}"
            # a "(runas)" in front, then tags (NOPASSWD: ...) and options (CWD=...), each kept for the
            # commands that follow it in the same rule, as sudoers keeps them
            if [[ "$item" =~ ^\(([^\)]*)\)\ *(.*)$ ]]; then runas="${BASH_REMATCH[1]}"; item="${BASH_REMATCH[2]}"; fi
            while [[ "$item" =~ ^([A-Z_]+)(:|=[^\ ]*)\ +(.*)$ ]]; do
                case "${BASH_REMATCH[1]}${BASH_REMATCH[2]:0:1}" in
                    NOPASSWD:) nopw=1 ;;
                    PASSWD:)   nopw=0 ;;
                esac
                item="${BASH_REMATCH[3]}"
            done
            ru="${runas%%:*}"; ru=",${ru// /},"
            # a runas list that excludes someone, (ALL, !root), is not read as root
            [[ "$ru" == *"!"* ]] && continue
            [[ "$ru" == *",root,"* || "$ru" == *",ALL,"* ]] || continue
            (( nopw )) || continue
            # the program's path and nothing after it: inside [[ ]] a * also matches spaces, so a rule whose
            # last word is that path (another program's argument) must not pass
            [[ "$item" == /*"/$prog" && "$item" != *[[:space:]]* ]] || continue
            printf '%s\n' "$item"
            return 0
        # split on the commas between commands, not on those inside a "(runas)" list such as (root, operator)
        done < <(sed -E ':a; s/(\([^)]*),([^)]*\))/\1\x01\2/; ta' <<<"$rule" | tr ',' '\n')
    done <<<"$rules"
    return 1
}

# ndt_sudo_report -- one line per row, and the explanation for every refusal.
# Returns 0 when every grant is live, 1 when any is refused, 2 when any could not be tested.
# "Could not be tested" is a third state on purpose: it is what the caller must not fold into
# "fine", for the same reason ovs_bridge_count must not fold a refusal into 0.
# [Co-developed with claude code -- Adam] A granted row says what it amounts to (the table's last
# column). After the rows, a NOPASSWD rule for mnexec with no arguments named, if sudo's list shows
# one, gets a line of its own in yellow: ndt makes no mnexec call and the guide's file has no such
# rule, so the line says what it amounts to and where the guide says what to do. It does not change
# the return code. The list is asked for only when sudo granted one of the rows above without a
# password, the case in which `sudo -n -l` answers on a machine set up from the guide.
ndt_sudo_report() {
    local key rest rc=0 blind=0 live=0 amounts wide
    while IFS='|' read -r key rest; do
        [[ -z "$key" ]] && continue
        ndt_sudo_probe "$key"
        case $? in
            0) live=1
               amounts="$(ndt_sudo_field "$key" 6)"
               printf 'sudo: %-10s granted%s\n' "$key" "${amounts:+ -- $amounts}" ;;
            1) rc=1
               printf 'sudo: %-10s REFUSED -- %s\n' "$key" "$(ndt_sudo_field "$key" 2)"
               ndt_sudo_explain "$key" ;;
            *) blind=1
               if [[ -n "$NDT_SUDO_UNREAD" ]]; then
                   printf 'sudo: %-10s could NOT be tested: sudo answered "%s", which ndt cannot read as granted or refused -- not a pass\n' \
                          "$key" "$NDT_SUDO_UNREAD"
               else
                   printf 'sudo: %-10s could NOT be tested on this machine (no sudo, or %s is not installed) -- not a pass\n' \
                          "$key" "$(ndt_sudo_field "$key" 3)"
               fi ;;
        esac
    done < <(ndt_sudo_rows all)
    if (( live )) && wide="$(ndt_sudo_unlimited mnexec)"; then
        printf 'sudo: %-10s %s%s%s\n' mnexec "${Y:-}" \
               "granted with no limit on its arguments: root-equivalent, and ndt does not need it -- unless you run the maintainers' tools that need it, remove the rule that names $wide (user guide 3.2)" \
               "${N:-}"
    fi
    (( rc == 1 )) && return 1
    (( blind == 1 )) && return 2
    return 0
}
