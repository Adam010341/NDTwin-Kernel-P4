#!/usr/bin/env bash
#
# Mutation gate for tests/shell/test_manual_rc_table.sh.
#
# [Co-developed with claude code -- Adam]
#
# What is being protected. doc/2026-11-05_user-guide.md glosses the exit codes of `ndt up`,
# `ndt down` and `ndt clean`, and `ndt help` is the only place those codes are defined. If the two
# drift apart the guide goes on telling readers that a restored lab answers `ndt clean` with rc 0
# when that state answers 3 (FIXED-ISSUES G-53). Nothing fails. A document is not compiled, so the
# only way a stale gloss becomes loud is a gate like this one.
#
# M1-M6, M8-M9 and M11-M17 put a piece of the OLD guide back, one at a time, and name the case that has
# to notice. M7 is the other direction and is the one worth reading: it takes `ndt help` away
# from the TEST. A test that only asks "is every sentence the guide quotes also in the help
# text" is perfect on an empty help text -- the authority that says nothing contradicts nothing
# -- so if case 1 stayed green under M7 the whole file would be a decoration. M9 mutates the
# sentence case 14 (the control) reads, which is how this gate shows the control is load-bearing
# rather than a case that is green because it asks nothing.
#
# 🔴 M10 IS THE HELP SIDE, AND IT IS THE HALF THIS GATE WAS MISSING.
# Cases 2-4 assert that `ndt help` still announces the contract per verb -- the direction that
# stops an empty authority from certifying any guide at all -- and until M10 those four cases
# had no mutation behind them: M7 removes the whole help text, which is not the same as the help
# text quietly losing one sentence. M10 takes exactly one sentence out of a COPY of `ndt`, the one
# the guide's rc 3 row quotes, and requires BOTH halves to notice: case 2 (the tool still says
# it) and case 7a (the guide is not quoting a sentence the tool does not print). One of the two
# going red would mean the other is decorative.
#
# C1 at the end is the opposite: an HTML-comment reword, which must leave every case green. A
# gate with no surviving control cannot tell "the suite is sensitive" from "the suite is stuck
# red".
#
# 🔴 ONE MUTATION, ONE ANCHOR. Two mutations sharing an anchor string make
# check_gate_anchors.py's ok(N) count anchor CELLS rather than mutations, and the difference is
# printed nowhere (FIXED-ISSUES G-56). Every anchor below is distinct.
#
# 🔴 NOTHING IN THE WORKTREE IS WRITTEN. Both files under test are copied into a temp dir and
# the copies are mutated; the test takes MANUAL= and NDT= (and is itself run from a copy for
# M7), so this gate is safe to run while another session is editing this shared tree. Byte
# identity of both originals is asserted at the end anyway.
#
# Nothing is built, no lab is touched: the test reads a markdown file and runs `ndt help`.
#
# Exit: 0  every mutation caught by the case it names, the control survived, originals intact
#       1  a mutation SURVIVED, or the control went red, or an original changed
#       2  the baseline was already red, or a mutation could not be applied
#
# Usage:  bash tests/shell/mutate_manual_rc_table.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
MANUAL="$REPO/doc/2026-11-05_user-guide.md"
TEST="$REPO/tests/shell/test_manual_rc_table.sh"
NDT="$REPO/tools/test_workflow/ndt"
PY="${PY:-/usr/bin/python3}"

BK=$(mktemp -d /tmp/manual-rc-mutate-XXXXXX)
trap 'rm -rf "$BK"' EXIT
MANUAL_SHA=$(sha256sum "$MANUAL" | cut -d' ' -f1)
TEST_SHA=$(sha256sum "$TEST" | cut -d' ' -f1)
NDT_SHA=$(sha256sum "$NDT" | cut -d' ' -f1)

MUTATIONS=0
SURVIVORS=0
UNAPPLIED=0
CONTROLS=0
CONTROLS_RED=0

apply_exact() {   # apply_exact <file to edit in place> <anchor \x1f replacement>
    "$PY" - "$1" "$2" <<'PY'
import sys
p, spec = sys.argv[1], sys.argv[2]
old, new = spec.split("\x1f")
s = open(p, encoding="utf-8").read()
n = s.count(old)
assert n == 1, "anchor is not unique (%d matches): %r" % (n, old[:70])
open(p, "w", encoding="utf-8").write(s.replace(old, new))
PY
}

# A mutated copy of the guide; prints its path, or an empty string if the anchor missed.
manual_mutant() {   # manual_mutant <tag> <anchor \x1f replacement>
    local out="$BK/manual.$1.md"; cp "$MANUAL" "$out"
    apply_exact "$out" "$2" >&2 || { echo ""; return; }
    echo "$out"
}

# An UNMUTATED copy of the guide, for the mutations that are applied to the test instead.
# It is a copy and not "$MANUAL" itself because check_gate_anchors.py reads a declared repo path
# followed by a quoted literal as "anchor in that file", and the case name passed alongside it
# would be reported as a missing anchor in the guide (100/101, and the cell that is wrong is
# this gate's own).
manual_copy() {
    local out="$BK/manual.pristine.md"; cp "$MANUAL" "$out"; echo "$out"
}

# A mutated copy of the test itself, run against the REAL guide.
test_mutant() {   # test_mutant <tag> <anchor \x1f replacement>
    local out="$BK/test.$1.sh"; cp "$TEST" "$out"
    apply_exact "$out" "$2" >&2 || { echo ""; return; }
    echo "$out"
}

# A mutated copy of `ndt` that still RUNS. `ndt` sources ports.sh and sudo_surface.sh out of its
# own directory, so a bare copy in a temp dir dies on line 64 and prints nothing at all -- and a
# mutant that breaks the whole tool turns every help assertion red at once, which says nothing
# about the one sentence it removed. The copy therefore sits in a MIRROR of tools/test_workflow/
# whose other entries are symlinks to the originals, so the only difference between this `ndt`
# and the repo's is the anchor below. (Measured 2026-09-12: `ndt help` out of the mirror is
# byte-identical to the repo's except its trailing `repo:` line, which nothing here reads.)
ndt_mutant() {   # ndt_mutant <tag> <anchor \x1f replacement>
    local dir="$BK/$1/tools/test_workflow" out f
    mkdir -p "$dir"
    for f in "$(dirname "$NDT")"/*; do ln -sfn "$f" "$dir/$(basename "$f")"; done
    out="$dir/ndt"; rm -f "$out"; cp "$NDT" "$out"
    apply_exact "$out" "$2" >&2 || { echo ""; return; }
    echo "$out"
}

run_pair() {   # run_pair <test file> <guide file> [ndt file]
    MANUAL="$2" NDT="${3:-$NDT}" bash "$1" 2>&1
}

report() {   # report <label> <test file> <guide file> <case that must go red>
    local out rc
    MUTATIONS=$((MUTATIONS + 1))
    if [[ -z "$2" || -z "$3" ]]; then
        printf '  DID-NOT-APPLY %-54s (anchor missed; nothing was tested)\n' "$1"
        UNAPPLIED=$((UNAPPLIED + 1))
        return
    fi
    out=$(run_pair "$2" "$3"); rc=$?
    if ! grep -qE '^  (ok|FAILED) ' <<<"$out"; then
        printf '  TEST-DID-NOT-RUN %-51s (mutant broke the file; harness error)\n' "$1"
        sed -n '1,4p' <<<"$out" | sed 's/^/                /'
        UNAPPLIED=$((UNAPPLIED + 1))
        return
    fi
    if [[ "$rc" -ne 0 ]] && grep -q "FAILED   $4" <<<"$out"; then
        printf '  caught        %-54s (%s went red)\n' "$1" "$4"
    else
        SURVIVORS=$((SURVIVORS + 1))
        printf '  SURVIVED      %-54s (%s stayed green -- that case proves nothing)\n' "$1" "$4"
        grep -E '^  (ok|FAILED) ' <<<"$out" | sed 's/^/                /'
    fi
}

# report_ndt <label> <test> <guide> <ndt> <case> -- report() for a mutated `ndt` (its help is the authority).
# [Co-developed with claude code -- Adam]
report_ndt() {
    local out rc
    MUTATIONS=$((MUTATIONS + 1))
    if [[ -z "$2" || -z "$3" || -z "$4" ]]; then
        printf '  DID-NOT-APPLY %-54s (anchor missed; nothing was tested)\n' "$1"
        UNAPPLIED=$((UNAPPLIED + 1))
        return
    fi
    out=$(run_pair "$2" "$3" "$4"); rc=$?
    if [[ "$rc" -ne 0 ]] && grep -q "FAILED   $5" <<<"$out"; then
        printf '  caught        %-54s (%s went red)\n' "$1" "$5"
    else
        SURVIVORS=$((SURVIVORS + 1))
        printf '  SURVIVED      %-54s (%s stayed green -- that case proves nothing)\n' "$1" "$5"
    fi
}

# M10 needs BOTH sides to notice one missing sentence, so it gets its own reporter rather than
# naming one case and hoping the other one would have been red too. The witness is the third
# argument's purpose: a mutant `ndt` that cannot run at all makes every help case red, which
# would "catch" this mutation while proving nothing about the sentence it removed.
report_two() {   # report_two <label> <test> <guide> <ndt> <case A> <case B> <witness that stays green>
    local out rc
    MUTATIONS=$((MUTATIONS + 1))
    if [[ -z "$2" || -z "$3" || -z "$4" ]]; then
        printf '  DID-NOT-APPLY %-54s (anchor missed; nothing was tested)\n' "$1"
        UNAPPLIED=$((UNAPPLIED + 1))
        return
    fi
    out=$(run_pair "$2" "$3" "$4"); rc=$?
    if ! grep -qE '^  (ok|FAILED) ' <<<"$out"; then
        printf '  TEST-DID-NOT-RUN %-51s (mutant broke the file; harness error)\n' "$1"
        sed -n '1,4p' <<<"$out" | sed 's/^/                /'
        UNAPPLIED=$((UNAPPLIED + 1))
        return
    fi
    if [[ "$rc" -ne 0 ]] && grep -q "FAILED   $5" <<<"$out" && grep -q "FAILED   $6" <<<"$out" \
       && grep -q "ok       $7" <<<"$out"; then
        printf '  caught        %-54s (both went red; the witness stayed green)\n' "$1"
    else
        SURVIVORS=$((SURVIVORS + 1))
        printf '  SURVIVED      %-54s (one stayed green, or the mutant was not surgical)\n' "$1"
        grep -E '^  (ok|FAILED) ' <<<"$out" | sed 's/^/                /'
    fi
}

control() {   # control <label> <test file> <guide file>
    local out rc
    CONTROLS=$((CONTROLS + 1))
    out=$(run_pair "$2" "$3"); rc=$?
    if [[ "$rc" -eq 0 ]]; then
        printf '  SURVIVED      %-54s (control, as required)\n' "$1"
    else
        CONTROLS_RED=$((CONTROLS_RED + 1))
        printf '  🔴 CONTROL WENT RED %-47s\n' "$1" >&2
        grep -E '^  FAILED ' <<<"$out" | sed 's/^/                /' >&2
    fi
}

echo "baseline (unmutated) must be green:"
if run_pair "$TEST" "$MANUAL" | tail -1 | grep -q ' 0 failed'; then
    echo "  ok            baseline green"
else
    echo "  REFUSE: baseline is not green; mutation results would be meaningless"
    run_pair "$TEST" "$MANUAL" | sed 's/^/    /'
    exit 2
fi
echo
echo "mutations:"

# --- M1: the rc 3 row goes back to being an rc 0 row -- the defect itself -------------------
M=$(manual_mutant m1 '| 3 | **nothing to measure**: an idle machine, a lab that was already down | `THERE WAS NOTHING TO JUDGE` |'$'\x1f''| 0 | clean | `the teardown finished and the machine verified clean` |')
report "M1: the rc 3 row is written back as an rc 0 row" "$TEST" "$M" "case 6  the rc table has a row for rc 3"

# --- M2: the refusal row disappears, so 5 goes back to being indistinguishable from 1 -------
M=$(manual_mutant m2 '| 5 | **a guard refused and the machine was not touched** | `A GUARD REFUSED and nothing was torn down` |
'$'\x1f''')
report "M2: the rc 5 row is deleted" "$TEST" "$M" "case 6  the rc table has a row for rc 5"

# --- M3: the restore criterion asks for rc 0 again ------------------------------------------
# This is the one that scored a restored lab as not restored. It must not be quietly re-enterable.
M=$(manual_mutant m3 '1. **`ndt clean` returns 0 or 3.**'$'\x1f''1. **`ndt clean` returns rc 0.**')
report "M3: the restore criterion demands rc 0 again" "$TEST" "$M" "case 12a the restore criterion accepts rc 3 from 'ndt clean' as restored"

# --- M4: a second rc table appears ----------------------------------------------------------
# Two copies of the codes is the shape of the original defect: one of them goes stale alone.
M=$(manual_mutant m4 '<!-- NDT-RC-TABLE:END -->'$'\x1f''<!-- NDT-RC-TABLE:END -->

<!-- NDT-RC-TABLE:BEGIN second copy -->

| rc | Meaning | `ndt help` says |
|---|---|---|
| 0 | clean | `the teardown finished and the machine verified clean` |

<!-- NDT-RC-TABLE:END -->')
report "M4: a second rc table is added" "$TEST" "$M" "case 5  the guide carries exactly one rc table (BEGIN/END)"

# --- M5: the table quotes a sentence `ndt help` does not print -------------------------------
M=$(manual_mutant m5 '`THERE WAS NOTHING TO JUDGE`'$'\x1f''`NOTHING TO JUDGE, SO IT IS CLEAN`')
report "M5: the table attributes an invented sentence to ndt help" "$TEST" "$M" "case 7a every quote in the rc table is verbatim from 'ndt help'"

# --- M6: the criterion reads the orphans rc instead of the verdict ---------------------------
# `ndt apps orphans` answers 5 for "processes clean, residue could not be checked" -- a different
# 5 from this table's. Reading its rc is exactly the confusion the criterion has to avoid.
M=$(manual_mutant m6 '**`orphans_verdict.sh` prints `VERDICT: CLEAN`.**'$'\x1f''**`ndt apps orphans` returns rc 0.**')
report "M6: the criterion reads the orphans rc, not its VERDICT" "$TEST" "$M" "case 13 the restore criterion reads orphans_verdict.sh's VERDICT, not a rc"

# --- M7: the TEST loses its authority --------------------------------------------------------
# 🔴 The direction that matters. With no help text every "the guide agrees with help" case is
# vacuously green; case 1 is the only thing standing between this file and a certificate that
# means nothing.
T=$(test_mutant m7 'HELP="$(bash "$NDT" help 2>&1)"'$'\x1f''HELP=""')
M=$(manual_copy)
report "M7: the test stops reading 'ndt help'" "$T" "$M" "case 1  'ndt help' still prints a block for 'up' (>= 5 lines)"

# --- M8: a command comment gets its own rc gloss back ----------------------------------------
M=$(manual_mutant m8 'ndt clean         # the assertion only; it stops nothing'$'\x1f''ndt clean         # proves it is clean; exit 1 = no')
report "M8: a code-block comment glosses an rc on its own again" "$TEST" "$M" "case 10 no 'ndt up/down/clean' command comment carries its own rc gloss"

# --- M9: the sentence the CONTROL reads is taken away -----------------------------------------
# Without this, case 14 could be green because it asks nothing. It has to be able to go red.
M=$(manual_mutant m9 'Over a live fabric a plain `ndt clean` returns rc 1'$'\x1f''Over a live fabric a plain `ndt clean` complains')
report "M9: the control's sentence is removed" "$TEST" "$M" "case 14 CONTROL"

# --- M10: `ndt help` quietly loses ONE sentence ------------------------------------------------
# 🔴 The half cases 2-4 did not have. M7 takes the whole help text away; a real drift is one line
# of usage text being reworded, which leaves every other help assertion green. The guide's rc 3
# row quotes this exact sentence, so case 7a has to see it go missing as well.
N=$(ndt_mutant m10 '3 THERE WAS NOTHING TO JUDGE: no fabric, nothing in'$'\x1f''3 nothing was found to judge: no fabric, nothing in')
M=$(manual_copy)
report_two "M10: 'ndt help' loses the sentence the rc 3 row quotes" "$TEST" "$M" "$N" \
           "case 2  help's 'clean' block still announces 3 as nothing to judge" \
           "case 7a every quote in the rc table is verbatim from 'ndt help'" \
           "case 3  help's 'down' block still announces 3 as nothing to tear down"

# --- M11: the guide's own gloss of rc 5 is reworded -----------------------------------------------
# The right-hand column quotes `ndt help` in capitals, so the case that reads the GLOSS must not be
# satisfiable by the quote: it is case-sensitive, and this is the mutation that shows it.
M=$(manual_mutant m11 '**a guard refused and the machine was not touched**'$'\x1f''**it stopped early**')
report "M11: the rc 5 gloss is reworded and no longer says a guard refused" "$TEST" "$M" "case 9  the rc 5 row says a guard refused and nothing was done"

# --- M12: the same for the rc 3 gloss --------------------------------------------------------------
M=$(manual_mutant m12 '**nothing to measure**: an idle machine'$'\x1f''**all fine**: an idle machine')
report "M12: the rc 3 gloss is reworded and no longer says nothing was measured" "$TEST" "$M" "case 8  the rc 3 row says nothing was measured, not that it was clean"

# --- M13: a typed port-table size comes back into the guide -----------------------------------------
M=$(manual_mutant m13 'every port in the table of `tools/test_workflow/ports.sh`; `ndt help` prints'$'\x1f''every port in the table of `tools/test_workflow/ports.sh` (9 rules, 27 ports); `ndt help` prints')
report "M13: the guide types the port table's size again" "$TEST" "$M" "case 15 the guide does not type the port table's size or its port list"

# --- M13b: the same size typed in the help's own form -----------------------------------------------
M=$(manual_mutant m13b 'every port in the table of `tools/test_workflow/ports.sh`; `ndt help` prints'$'\x1f''every port in the table of `tools/test_workflow/ports.sh` (9 rule(s), 27 port(s)); `ndt help` prints')
report "M13b: the guide types the port table's size in the help's own form" "$TEST" "$M" "case 15 the guide does not type the port table's size or its port list"

# --- M14: a bare ifconfig grant comes back ------------------------------------------------------------
M=$(manual_mutant m14 'NOPASSWD: /usr/sbin/ifconfig s[0-9]*-eth[0-9]* up, '$'\x1f''NOPASSWD: /usr/sbin/ifconfig, /usr/sbin/ifconfig s[0-9]*-eth[0-9]* up, ')
report "M14: the guide grants a bare ifconfig again" "$TEST" "$M" "case 16 no sudoers entry in the guide grants sed, exportfs, a bare tc or a bare ifconfig"

# --- M15: a bare tc grant comes back --------------------------------------------------------------------
M=$(manual_mutant m15 'NOPASSWD: /usr/sbin/tc qdisc show dev s[0-9]*-eth[0-9]*, '$'\x1f''NOPASSWD: /usr/sbin/tc, /usr/sbin/tc qdisc show dev s[0-9]*-eth[0-9]*, ')
report "M15: the guide grants a bare tc again" "$TEST" "$M" "case 16 no sudoers entry in the guide grants sed, exportfs, a bare tc or a bare ifconfig"

# --- M16: sed and exportfs are offered again -----------------------------------------------------------------
M=$(manual_mutant m16 '# P4 power control only
$USER ALL=(root) NOPASSWD: /usr/local/sbin/ndtwin-p4-power'$'\x1f''# P4 power control only
$USER ALL=(root) NOPASSWD: /usr/local/sbin/ndtwin-p4-power, /usr/sbin/exportfs, /usr/bin/sed')
report "M16: the guide grants exportfs and sed again" "$TEST" "$M" "case 16 no sudoers entry in the guide grants sed, exportfs, a bare tc or a bare ifconfig"

# --- M17: the scan stops seeing the guide's sudoers lines ------------------------------------------------------
# Without 16b a scan that reads nothing says "no violation" about nothing.
T=$(test_mutant m17 "sed -n 's/.*NOPASSWD:[[:space:]]*//p'"$'\x1f'"sed -n 's/.*NOPASSWDX:[[:space:]]*//p'")
M=$(manual_copy)
report "M17: the grant scan reads no entries at all" "$T" "$M" "case 16b the grant scan sees the guide's sudoers entries (>= 8)"

# --- [Co-developed with claude code -- Adam] M18-M21: what 'ndt up' refuses with 5 (case 17), 2026-11-06 ---------------
M=$(manual_mutant m18 '
  names a mode NTG does not know or a hosts file that does not exist (4.7), and when'$'\x1f''
  is not usable (4.7), and when')
report "M18: the guide's up-5 bullet drops NTG's config again" "$TEST" "$M" "case 17b and the guide's 'ndt up' exits 5 bullet names it"
M=$(manual_mutant m19 ', and when `ndt up p4` cannot
  tell whether a topology session, or an OVS fabric under one, is running because a sudo call failed
  (3.2). It never exits 3.'$'\x1f''. It never exits 3.')
report "M19: the guide's up-5 bullet drops 'cannot tell' again" "$TEST" "$M" "case 17d and the guide's bullet names it"
M=$(manual_mutant m20 'running under the topo session` (rc 5, nothing built)'$'\x1f''running under the topo session` (rc 1, nothing built)')
report "M20: 3.2's ovs-vsctl row says rc 1 again" "$TEST" "$M" "case 17e 3.2's ovs-vsctl row gives that refusal rc 5"
M=$(manual_mutant m22 'stops before it touches the fabric (rc 5),'$'\x1f''stops before it touches the fabric,')
report "M22: 3.2's lab row drops the refusal's rc 5" "$TEST" "$M" "case 17g 3.2's lab row gives that refusal rc 5"
M=$(manual_mutant m23 'unless `verify clean` still finds the fabric itself:'$'\x1f''unless `verify clean` finds anything:')
report "M23: guide 4.9 states a wider rule than the code applies" "$TEST" "$M" "case 18c guide 4.9 says the same rule"
M=$(manual_mutant m24 'remove it yourself (`rm .test_run/up.target`).'$'\x1f''remove it yourself.')
report "M24: guide 4.9 names no way out once the fabric is gone" "$TEST" "$M" "case 18d and the same way out"
N=$(ndt_mutant m25 "still finds the fabric itself -- bmv2 switches,"$'\x1f'"fails -- bmv2 switches,")
M=$(manual_copy)
report_ndt "M25: help's down block states a wider rule than the code" "$TEST" "$M" "$N" "case 18a help's 'down' block says the record is kept only over the fabric itself"
N=$(ndt_mutant m26 "remove it (rm .test_run/up.target). All four"$'\x1f'"remove it. All four")
report_ndt "M26: help's down block names no way out" "$TEST" "$M" "$N" "case 18b and names the way out once the fabric is gone"
# [Co-developed with claude code -- Adam] 4.5's rc 3 row
M=$(manual_mutant m27 'no baseline (`ndt down` clears it unless `verify clean` still finds the fabric; see 4.9)'$'\x1f''no baseline (every `ndt down` clears it)')
report "M27: 4.5's rc 3 row says every down clears it again" "$TEST" "$M" "case 18e 4.5's rc 3 row points at the same rule"
M=$(manual_mutant m21 '| `refusing to build: NTG does not know mode'$'\x1f''| `NTG does not know mode')
report "M21: section 5 loses its row for the NTG refusal" "$TEST" "$M" "case 17f section 5 has a row for the NTG refusal"

# --- [Co-developed with claude code -- Adam] M28-M33: NDT_TOPO and the network the P4 fabric is built from (case 19) -------
N=$(ndt_mutant m28 "from the model in setting/ with the asked-for host count, whatever NDT_TOPO"$'\x1f'"from the model in setting/ with the asked-for host count, whatever it")
M=$(manual_copy)
report_ndt "M28: help's up block drops that setting/'s model builds the fabric" "$TEST" "$M" "$N" "case 19a help's 'up' block says the fabric is built from setting/'s model whatever NDT_TOPO says"
N=$(ndt_mutant m29 "different network (another host count; on P4 also another wiring, switch"$'\x1f'"different network (another host count; on P4 also another, switch")
report_ndt "M29: help's up block names no different wiring under 5" "$TEST" "$M" "$N" "case 19b help's 'up' block names a different wiring under 5"
M=$(manual_mutant m30 'but only one that describes the same network as the'$'\x1f''but any one that describes a network like the')
report "M30: guide 4.4 lets NDT_TOPO name any network again" "$TEST" "$M" "case 19c guide 4.4 says NDT_TOPO may only name the same network"
M=$(manual_mutant m31 'its arguments are printed by the `no P4 topology model in setting/ has <n> hosts` refusal):'$'\x1f''its arguments are printed by the `no P4 topology model in setting/ has <n> hosts` refusal), or name one with `NDT_TOPO`:')
report "M31: guide 4.4 sends readers to NDT_TOPO for another size again" "$TEST" "$M" "case 19d and no longer sends readers to NDT_TOPO for another size"
M=$(manual_mutant m32 'or on P4 another wiring, switch names or hosts than the model the fabric is built from'$'\x1f''or on P4 another size')
report "M32: the guide's 5 bullet says a host count only" "$TEST" "$M" "case 19e the guide's 5 bullet names a different wiring"
M=$(manual_mutant m33 'make the file describe the network of the `setting/` model the refusal names'$'\x1f''set the host count')
report "M33: section 5's row names only the host count again" "$TEST" "$M" "case 19f section 5's row for the refusal says to make the file describe the network"
# M34 puts the earlier, wrong --app claim back in the help (NDT_TOPO may name a copy of the package's model); M35 does the
# same in the guide (with --app nothing is compared).
N=$(ndt_mutant m34 "package's model, and NDT_TOPO must be unset or name that same file"$'\x1f'"package's model, so NDT_TOPO may only name a copy of that network")
M=$(manual_copy)
report_ndt "M34: help says --app takes a copy of the package's model" "$TEST" "$M" "$N" "case 19g help's 'up' block says --app takes NDT_TOPO only when it names the package's own file"
M=$(manual_mutant m35 'so there is nothing to compare: `NDT_TOPO` must be unset or name that same file, and any'$'\x1f''so nothing is compared and any')
report "M35: guide 4.4 says nothing is compared with --app" "$TEST" "$M" "case 19h guide 4.4 says the same for --app"

# --- C1 (control): a comment is reworded; nothing about the contract changes -------------------
echo
M=$(manual_mutant c1 'The only place this guide says how to decide that a lab was restored.'$'\x1f''This is the one place this guide says how to decide that a lab was restored.')
if [[ -z "$M" ]]; then
    echo "  DID-NOT-APPLY C1 (control): the comment it rewords is not there" >&2
    UNAPPLIED=$((UNAPPLIED + 1))
else
    control "C1 (control): an HTML comment is reworded" "$TEST" "$M"
fi

echo
ok=0
if [[ "$(sha256sum "$MANUAL" | cut -d' ' -f1)" == "$MANUAL_SHA" ]]; then
    echo "baseline byte-identical: yes  doc/2026-11-05_user-guide.md"
else
    echo "🔴 THE GUIDE CHANGED WHILE THIS GATE RAN -- a mutant may be on disk"; ok=1
fi
if [[ "$(sha256sum "$TEST" | cut -d' ' -f1)" == "$TEST_SHA" ]]; then
    echo "baseline byte-identical: yes  tests/shell/test_manual_rc_table.sh"
else
    echo "🔴 THE TEST CHANGED WHILE THIS GATE RAN -- a mutant may be on disk"; ok=1
fi
if [[ "$(sha256sum "$NDT" | cut -d' ' -f1)" == "$NDT_SHA" ]]; then
    echo "baseline byte-identical: yes  tools/test_workflow/ndt"
else
    echo "🔴 ndt CHANGED WHILE THIS GATE RAN -- a mutant may be on disk"; ok=1
fi
echo "GATE-SUMMARY mutations=$MUTATIONS survived=$SURVIVORS unapplied=$UNAPPLIED controls=$CONTROLS red=$CONTROLS_RED"
echo "mutation gate: $MUTATIONS mutations, $SURVIVORS survived; $CONTROLS control(s), $CONTROLS_RED went red"
[[ "$SURVIVORS" -eq 0 && "$UNAPPLIED" -eq 0 && "$CONTROLS_RED" -eq 0 && "$ok" -eq 0 ]]
