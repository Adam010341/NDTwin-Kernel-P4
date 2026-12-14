#!/usr/bin/env bash
#
# Mutation gate for the p4.tmp step of p4_proxy/regen_p4runtime_pb2.py (p4_proxy/tests/test_regen_p4config.py):
# the schema written out in code, the sha256 it must have, the module compiled and checked, what is
# left alone and what is refused, the protobuf 3 path, the refusal of a p4 package outside the prefix.
#
# [Co-developed with claude code -- Adam]
# Built on tests/shell/mutate_p4_register_thrift.sh's machinery: every way of NOT proving a mutation
# is caught -- a non-unique anchor, a mutation that will not apply, the wrong test going red -- is
# counted as a SURVIVOR.
#
# Short: one test file of about 5 s, run once for the baseline and once per mutation; 23 rows, about two minutes.
#
# 🔴 Guards its own baseline: snapshot before the first mutation, EXIT trap restores on any exit,
# byte-identity asserted at the end. The baseline is the WORKING TREE, not HEAD -- run it in a
# clone or a worktree nobody else is using. The tests write only into scratch directories, never into
# the interpreter's own p4 package.
#
# Usage:
#   tests/shell/mutate_p4_regen_p4config.sh            the gate
#   tests/shell/mutate_p4_regen_p4config.sh --dry-run  anchors only, NOT a gate result
#   PROXY_PY=/path/to/python tests/shell/mutate_p4_regen_p4config.sh
#
# Exit: 0 every mutation caught, 1 a mutation survived, 2 refused (harness fault, or the baseline
#       skipped a test).
set -uo pipefail

REGEN=p4_proxy/regen_p4runtime_pb2.py
FILES=("$REGEN")

MODE=full
case "${1:-}" in
    --dry-run) MODE=dryrun ;;
    "")        ;;
    *) echo "REFUSE: unknown argument '$1'. Use --dry-run." >&2; exit 2 ;;
esac

for f in "${FILES[@]}"; do
    [[ -f "$f" ]] || { echo "REFUSE: $f not found -- run from the repo root." >&2; exit 2; }
done
# The interpreter, found the way tests/shell/mutate_telemetry_by_name.sh finds it: a git worktree
# has no venv of its own (p4_proxy/venv/ is ignored and lives in the main checkout), so the main
# worktree is consulted before giving up. Override with PROXY_PY= .
MAIN_WT="$(git worktree list --porcelain 2>/dev/null | awk '/^worktree /{print $2; exit}')"
FOUND_PY=""
for c in "${PROXY_PY:-}" "p4_proxy/venv/bin/python" "p4_proxy/venv/bin/python3" \
         "${MAIN_WT:-/nonexistent}/p4_proxy/venv/bin/python"; do
    [[ -n "$c" && -x "$c" ]] || continue
    "$c" -c 'import grpc_tools, p4.v1.p4runtime_pb2' >/dev/null 2>&1 || continue
    FOUND_PY="$(cd "$(dirname "$c")" && pwd)/$(basename "$c")"; break
done
if [[ -z "$FOUND_PY" ]]; then
    if [[ "$MODE" != dryrun ]]; then
        echo "REFUSE: found no interpreter with grpc_tools and the P4Runtime protobufs. Set PROXY_PY=<path>. A gate that" >&2
        echo "        cannot run its tests has not checked anything." >&2
        exit 2
    fi
    FOUND_PY="$(command -v python3)"
fi
PROXY_PY="$FOUND_PY"
echo "interpreter: $PROXY_PY"

BK=$(mktemp -d)
snap() { echo "$BK/$(basename "$1")"; }
for f in "${FILES[@]}"; do cp -p "$f" "$(snap "$f")"; done

# A .pyc whose source is edited back to the same length within the same second keeps its
# mtime+size validation stamp, so the interpreter serves the MUTANT's bytecode from a
# pristine-looking file. PYTHONDONTWRITEBYTECODE=1 is set on every run below as well; both,
# because either alone has a hole.
clear_pyc() {
    find p4_proxy -name __pycache__ -type d -exec rm -rf {} + 2>/dev/null
    return 0
}

restore() {
    local f
    for f in "${FILES[@]}"; do cp -p "$(snap "$f")" "$f"; touch "$f"; done
    clear_pyc
}
trap 'restore; rm -rf "$BK"' EXIT

MUTATIONS=0
SURVIVORS=0

anchor_count() {
    ANCHOR="$2" "$PROXY_PY" - "$1" <<'PY'
import os, pathlib, sys
print(pathlib.Path(sys.argv[1]).read_text().count(os.environ["ANCHOR"]))
PY
}

# Prints the space-separated identities of the tests that failed, empty if green. rc is taken
# from the process directly, never through a pipe, so a crash cannot be read as a pass.
red_proxy() {
    local out all="" rc t
    clear_pyc
    for t in test_regen_p4config.py; do
        out=$(cd p4_proxy/tests && PYTHONDONTWRITEBYTECODE=1 PYTHONPATH=.. \
                  "$PROXY_PY" "$t" -v 2>&1); rc=$?
        # The baseline's transcript, for its skip check below (the file exists only for that run).
        [[ -f "$BK/proxy_runs.out" ]] && printf '%s\n' "$out" >> "$BK/proxy_runs.out"
        [[ $rc -eq 0 ]] && continue
        all+=" $(sed -n 's/^\(FAIL\|ERROR\): \([A-Za-z_0-9]*\) .*/\2/p' <<<"$out" | sort -u | tr '\n' ' ')"
        # a file that failed without naming a test (an import error, a crash) still went red
        grep -qE '^(FAIL|ERROR):' <<<"$out" || all+=" CRASH:$t"
    done
    sed 's/^ *//; s/ *$//' <<<"$all"
}

# mutate <label> <file> <anchor> <replacement> <expected-test>
mutate() {
    local label="$1" file="$2" anchor="$3" repl="$4" expected="$5"

    local n; n=$(anchor_count "$file" "$anchor")
    printf '\n=== %s ===\n' "$label"
    printf '  anchor occurrences: %s in %s\n' "$n" "$file"
    MUTATIONS=$((MUTATIONS + 1))
    if [[ "$n" -ne 1 ]]; then
        echo "  🔴 ANCHOR IS NOT UNIQUE ($n matches) -- this mutation proves nothing, so it is"
        echo "     counted as a survivor rather than skipped. Fix the anchor."
        SURVIVORS=$((SURVIVORS + 1)); restore; return
    fi

    ANCHOR="$anchor" REPL="$repl" "$PROXY_PY" - "$file" <<'PY'
import os, pathlib, sys
p = pathlib.Path(sys.argv[1]); s = p.read_text()
a, r = os.environ["ANCHOR"], os.environ["REPL"]
assert s.count(a) == 1, "anchor is not unique at write time"
p.write_text(s.replace(a, r, 1))
PY
    if [[ $? -ne 0 ]]; then
        echo "  🔴 mutation could not be applied. NOT a pass."
        SURVIVORS=$((SURVIVORS + 1)); restore; return
    fi
    clear_pyc

    local failed; failed=$(red_proxy)
    if [[ -z "$failed" ]]; then
        echo "  🔴 NOTHING WENT RED -- the mutation survived. That behaviour is untested."
        SURVIVORS=$((SURVIVORS + 1))
    elif grep -q -- "$expected" <<<"$failed"; then
        printf '  ✅ caught by %s\n     all red: %s\n' "$expected" "$failed"
    else
        printf '  🔴 WRONG TEST WENT RED: got [%s], expected [%s]\n' "$failed" "$expected"
        echo "     The gate fires, but not for the reason this mutation claims."
        SURVIVORS=$((SURVIVORS + 1))
    fi
    restore
}

DRY_BAD=0
dry_one() {
    local label="$1" file="$2" anchor="$3"
    local n; n=$(anchor_count "$file" "$anchor")
    if [[ "$n" -eq 1 ]]; then printf '  ✅ 1x  %s\n' "$label"
    else printf '  🔴 %sx  %s\n            %s\n' "$n" "$label" "$file"; DRY_BAD=$((DRY_BAD + 1)); fi
}

# --- the mutation table -------------------------------------------------------------------
# Callback signature: <label> <file> <anchor> <replacement> <expected-test>
each_mutation() {
    local m="$1"

    # ---- the schema written out in code: each of these changes the descriptor's bytes --------

    "$m" "1. a field number is wrong" "$REGEN" \
        '    field(cfg, "device_data", 3, F.TYPE_BYTES)' \
        '    field(cfg, "device_data", 4, F.TYPE_BYTES)' \
        'test_the_descriptor_written_in_code_has_the_recorded_sha256'

    "$m" "2. the map entry's value has the wrong number" "$REGEN" \
        '    field(entry, "value", 2, F.TYPE_STRING)' \
        '    field(entry, "value", 3, F.TYPE_STRING)' \
        'test_the_descriptor_written_in_code_has_the_recorded_sha256'

    "$m" "3. the map-entry option is missing" "$REGEN" \
        '    entry.options.map_entry = True' \
        '    pass' \
        'test_the_descriptor_written_in_code_has_the_recorded_sha256'

    "$m" "4. a field has the wrong type" "$REGEN" \
        '    field(cfg, "reassign", 1, F.TYPE_BOOL)' \
        '    field(cfg, "reassign", 1, F.TYPE_INT32)' \
        'test_the_descriptor_written_in_code_has_the_recorded_sha256'

    "$m" "5. the map is no longer repeated" "$REGEN" \
        '    field(extras, "kv", 1, F.TYPE_MESSAGE, F.LABEL_REPEATED, ' \
        '    field(extras, "kv", 1, F.TYPE_MESSAGE, F.LABEL_OPTIONAL, ' \
        'test_the_descriptor_written_in_code_has_the_recorded_sha256'

    # ---- the recorded sha256 is what stands between a wrong schema and the venv ---------------

    "$m" "6. a schema with another sha256 is written anyway" "$REGEN" \
        '    if got != P4CONFIG_SHA256:
        print(f"refusing: the p4.tmp descriptor built here has sha256 {got}, not the recorded "
              f"{P4CONFIG_SHA256}; p4.tmp was not written."' \
        '    if False:
        print(f"refusing: the p4.tmp descriptor built here has sha256 {got}, not the recorded "
              f"{P4CONFIG_SHA256}; p4.tmp was not written."' \
        'test_a_schema_that_is_not_the_recorded_one_is_refused_and_nothing_is_written'

    # ---- the protobuf 3 path: it reports and never writes ------------------------------------

    "$m" "7. the protobuf 3 path falls through to the write path" "$REGEN" \
        '            return report_p4config(site_p4, work)' \
        '            return install_p4config(site_p4, work)' \
        'test_on_protobuf_3_with_no_p4_tmp_nothing_is_written_and_the_rebuild_is_pointed_to'

    "$m" "15. on protobuf 3 the pointer tells the user to install the requirements into the old venv" "$REGEN" \
        "                 'p4_proxy/requirements.txt (\"UPGRADING AN EXISTING VENV\").')" \
        "                 'p4_proxy/requirements.txt: Install p4_proxy/requirements.txt.')" \
        'test_on_protobuf_3_with_no_p4_tmp_nothing_is_written_and_the_rebuild_is_pointed_to'

    "$m" "16. on protobuf 3 the report exits 1" "$REGEN" \
        '    return 0  # report only: nothing was written, and a report is not a failure' \
        '    return 1  # report only: nothing was written, and a report is not a failure' \
        'test_on_protobuf_3_with_no_p4_tmp_nothing_is_written_and_the_rebuild_is_pointed_to'

    "$m" "17. on protobuf 3 a valid p4.tmp is reported as not importing" "$REGEN" \
        '    0: "present with the recorded schema",' \
        '    0: "present and does not import",' \
        'test_on_protobuf_3_a_valid_p4_tmp_is_reported_present_and_not_rewritten'

    "$m" "18. on protobuf 3 another schema is reported as not importing" "$REGEN" \
        '    3: "present with another schema",' \
        '    3: "present and does not import",' \
        'test_on_protobuf_3_a_p4_tmp_with_another_schema_is_reported_and_left_alone'

    # ---- writing it, and what is already there -------------------------------------------------

    "$m" "8. the module is compiled and checked but never written" "$REGEN" \
        '    shutil.copyfile(os.path.join(gen, "p4", "tmp", "p4config_pb2.py"), dst)' \
        '    pass' \
        'test_the_first_run_writes_p4_tmp_and_a_message_round_trips_on_the_default_backend'

    "$m" "9. no __init__.py beside it" "$REGEN" \
        '        open(init_dst, "wb").close()' \
        '        pass' \
        'test_the_first_run_leaves_the_p4_modules_it_did_not_need_to_change_alone'

    "$m" "10. an installed module with the recorded schema is written over again" "$REGEN" \
        '        if rc == 0:
            print("already current: p4/tmp/p4config_pb2.py' \
        '        if False:
            print("already current: p4/tmp/p4config_pb2.py' \
        'test_the_second_run_says_p4_tmp_is_already_current_and_writes_nothing'

    "$m" "11. an installed module with another schema is written over" "$REGEN" \
        '        if rc == 3:' \
        '        if False:' \
        'test_an_installed_p4_tmp_with_another_schema_is_left_alone'

    "$m" "12. an installed module that does not import stops the script instead of being replaced" "$REGEN" \
        '        if rc == 3:' \
        '        if rc != 0:' \
        'test_an_installed_p4_tmp_that_does_not_import_is_replaced'

    # ---- the real path ----------------------------------------------------------------------

    "$m" "13. the final check no longer looks in the directory it was asked about" "$REGEN" \
        '        rc = subprocess.run([sys.executable, "-c", _VERIFY, old_path, site_p4],
                            env=default_backend_env(os.path.dirname(site_p4)), cwd=work).returncode' \
        '        rc = subprocess.run([sys.executable, "-c", _VERIFY, old_path, site_p4],
                            env=default_backend_env(), cwd=work).returncode' \
        'test_the_first_run_writes_p4_tmp_and_a_message_round_trips_on_the_default_backend'

    "$m" "14. a p4 package outside the interpreter's prefix is worked on" "$REGEN" \
        '        if not site_p4.startswith(os.path.realpath(sys.prefix) + os.sep):' \
        '        if False:' \
        'test_running_the_script_refuses_a_p4_package_outside_its_prefix'

    # ---- nothing is written through a link, or over a module imported from elsewhere ----------

    "$m" "19. a symbolic link where p4.tmp goes is written through" "$REGEN" \
        '    if refusal:
        print(f"refusing: {refusal}", file=sys.stderr)
        return 1' \
        '    if False:
        print(f"refusing: {refusal}", file=sys.stderr)
        return 1' \
        'test_a_dangling_symlink_where_the_module_goes_creates_nothing_at_its_target'

    "$m" "20. a module that imports from elsewhere is replaced" "$REGEN" \
        '        if rc == 5:' \
        '        if False:' \
        'test_a_p4_tmp_that_imports_from_elsewhere_is_refused_and_left_alone'

    # ---- the generated module is checked before anything is copied ---------------------------

    "$m" "21. a generated module that fails its check is copied anyway" "$REGEN" \
        '    if rc != 0:
        print("refusing: the generated p4.tmp module' \
        '    if False:
        print("refusing: the generated p4.tmp module' \
        'test_a_generated_module_that_fails_the_check_leaves_the_installed_tree_unchanged'

    # ---- what the protobuf 3 report calls each state ------------------------------------------

    "$m" "22. on protobuf 3 a module imported from elsewhere is reported as not importing" "$REGEN" \
        '    5: "present but imports from elsewhere",' \
        '    5: "present and does not import",' \
        'test_on_protobuf_3_a_module_that_imports_from_elsewhere_or_does_not_round_trip_is_named_so'

    "$m" "23. on protobuf 3 a module that does not round-trip is reported as not importing" "$REGEN" \
        '    6: "present but does not round-trip",' \
        '    6: "present and does not import",' \
        'test_on_protobuf_3_a_module_that_imports_from_elsewhere_or_does_not_round_trip_is_named_so'
}

# --- run ------------------------------------------------------------------------------------

if [[ "$MODE" == dryrun ]]; then
    echo "DRY RUN -- anchors only. This is NOT a gate result."
    each_mutation dry_one
    echo
    if [[ "$DRY_BAD" -ne 0 ]]; then echo "🔴 $DRY_BAD anchor(s) not unique."; exit 1; fi
    echo "✅ all anchors unique."; exit 0
fi

# A red baseline makes every later result meaningless: a test already failing "catches"
# everything. Refuse rather than report.
echo "=== baseline (must be green before any mutation) ==="
: > "$BK/proxy_runs.out"
BASE=$(red_proxy)
if [[ -n "$BASE" ]]; then
    echo "REFUSE: baseline is red -- [$BASE]. Nothing this gate reports would mean anything." >&2
    exit 2
fi
echo "  ✅ green"
# [Co-developed with claude code -- Adam] A test the baseline skipped did not run, so a mutation only it
# catches would be scored SURVIVED: refuse instead (lib_gate_skips.sh). The file runs with
# verbosity 2, so the transcript names every test.
source "$(dirname "${BASH_SOURCE[0]}")/lib_gate_skips.sh"
gate_baseline_skips < "$BK/proxy_runs.out" || exit 2
rm -f "$BK/proxy_runs.out"

each_mutation mutate

echo
echo "=== baseline restored? ==="
for f in "${FILES[@]}"; do
    if cmp -s "$f" "$(snap "$f")"; then echo "  ✅ $f byte-identical"
    else echo "  🔴 $f WAS LEFT MUTATED"; SURVIVORS=$((SURVIVORS + 1)); fi
done

echo
echo "$MUTATIONS mutations, $SURVIVORS survived"
[[ "$SURVIVORS" -eq 0 ]] || exit 1
