#!/usr/bin/env bash
# local_compile.sh
#
# Compile-checks CardDemo CICS COBOL programs with GnuCOBOL (cobc).
#
# GnuCOBOL has no CICS translator: it does not know EXEC CICS / EXEC SQL
# syntax, the implicit EIB fields (EIBAID, EIBCALEN, EIBRESP, ...), the
# DFHRESP() condition macro, or the system copybooks DFHAID/DFHBMSCA/
# DFHATTR that a real CICS translate step would supply automatically.
# A naive `cobc -fsyntax-only` therefore aborts parsing a program on the
# very first EXEC CICS statement and silently skips everything after it,
# which hides real mistakes in the rest of the program (including any
# new business logic added past that point).
#
# To make the check actually exercise the COBOL logic we rewrite each
# source into a temporary, CICS-free equivalent before handing it to
# cobc:
#   - every EXEC CICS / EXEC SQL ... END-EXEC block becomes CONTINUE
#     (a no-op statement, so surrounding IF/ELSE/PERFORM structure stays
#     syntactically valid)
#   - DFHRESP(xxx) is replaced by the numeric RESP value it stands for
#   - stub copies of DFHAID / DFHBMSCA / DFHATTR are supplied, and the
#     EIBAID/EIBCALEN/EIBRESP/EIBRESP2 fields plus the small set of
#     DFH* attribute-colour constants this codebase references are
#     declared in WORKING-STORAGE
#
# This is a syntax/data-name sanity check, not a CICS translate+compile;
# it is only as good as the stub list below. Because real CICS noise
# (unknown DFHRESP() condition names, etc.) can still slip through for
# programs we did not special-case, every file is compiled twice: once
# at HEAD and once as it was at the `baseline` tag, and only error
# messages that are new at HEAD are reported as failures. This is the
# "judge only the errors your change adds" rule from the lane brief,
# applied automatically instead of by eyeballing.
#
# Usage:
#   scripts/local_compile.sh                  # auto-discover changed programs
#   scripts/local_compile.sh app/cbl/FOO.cbl ...
#
# Exit status: 0 if every checked program has no new compile errors
# versus baseline, 1 otherwise.

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1

CPY_DIR="$REPO_ROOT/app/cpy"
CPYBMS_DIR="$REPO_ROOT/app/cpy-bms"
CBL_DIR="$REPO_ROOT/app/cbl"
BASELINE_REF="baseline"

# A couple of optional-feature sub-apps (e.g. app-transaction-type-db2)
# keep their own .cbl/.cpy folders but still COPY the shared app/cpy
# copybooks (CSUSR01Y in particular). Search them too so a copybook
# change is checked against every program that uses it, not just the
# ones under app/cbl.
EXTRA_CBL_DIRS=(
    "$REPO_ROOT/app/app-transaction-type-db2/cbl"
)
EXTRA_CPY_DIRS=(
    "$REPO_ROOT/app/app-transaction-type-db2/cpy"
    "$REPO_ROOT/app/app-transaction-type-db2/cpy-bms"
)

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

STUB_DIR="$WORKDIR/stubs"
mkdir -p "$STUB_DIR"

# ---------------------------------------------------------------------
# Stand-ins for the system copybooks a real CICS translate step would
# make available. Only the symbols this codebase actually references
# are defined; values are arbitrary (correctness of the business logic
# does not depend on the real EBCDIC AID/attribute byte values).
# ---------------------------------------------------------------------
cat > "$STUB_DIR/DFHAID.cpy" <<'EOF'
       01  DFHAID.
           02  DFHNULL    PIC X(1) VALUE X'00'.
           02  DFHENTER   PIC X(1) VALUE X'7D'.
           02  DFHCLEAR   PIC X(1) VALUE X'6D'.
           02  DFHPEN     PIC X(1) VALUE X'3C'.
           02  DFHOPID    PIC X(1) VALUE X'3D'.
           02  DFHMSRE    PIC X(1) VALUE X'3B'.
           02  DFHPA1     PIC X(1) VALUE X'3A'.
           02  DFHPA2     PIC X(1) VALUE X'3E'.
           02  DFHPA3     PIC X(1) VALUE X'B1'.
           02  DFHPF1     PIC X(1) VALUE X'F1'.
           02  DFHPF2     PIC X(1) VALUE X'F2'.
           02  DFHPF3     PIC X(1) VALUE X'F3'.
           02  DFHPF4     PIC X(1) VALUE X'F4'.
           02  DFHPF5     PIC X(1) VALUE X'F5'.
           02  DFHPF6     PIC X(1) VALUE X'F6'.
           02  DFHPF7     PIC X(1) VALUE X'F7'.
           02  DFHPF8     PIC X(1) VALUE X'F8'.
           02  DFHPF9     PIC X(1) VALUE X'F9'.
           02  DFHPF10    PIC X(1) VALUE X'7A'.
           02  DFHPF11    PIC X(1) VALUE X'7B'.
           02  DFHPF12    PIC X(1) VALUE X'7C'.
           02  DFHPF13    PIC X(1) VALUE X'C1'.
           02  DFHPF14    PIC X(1) VALUE X'C2'.
           02  DFHPF15    PIC X(1) VALUE X'C3'.
           02  DFHPF16    PIC X(1) VALUE X'C4'.
           02  DFHPF17    PIC X(1) VALUE X'C5'.
           02  DFHPF18    PIC X(1) VALUE X'C6'.
           02  DFHPF19    PIC X(1) VALUE X'C7'.
           02  DFHPF20    PIC X(1) VALUE X'C8'.
           02  DFHPF21    PIC X(1) VALUE X'C9'.
           02  DFHPF22    PIC X(1) VALUE X'4A'.
           02  DFHPF23    PIC X(1) VALUE X'4B'.
           02  DFHPF24    PIC X(1) VALUE X'4C'.
EOF

cat > "$STUB_DIR/DFHBMSCA.cpy" <<'EOF'
       01  DFHBMSCA.
           02  DFHBMUNP   PIC X(1) VALUE X'40'.
           02  DFHBMUNN   PIC X(1) VALUE X'C0'.
           02  DFHBMPRO   PIC X(1) VALUE X'60'.
           02  DFHBMPRF   PIC X(1) VALUE X'E0'.
           02  DFHBMASK   PIC X(1) VALUE X'50'.
           02  DFHBMASF   PIC X(1) VALUE X'D0'.
           02  DFHBMASB   PIC X(1) VALUE X'F0'.
           02  DFHBMBRY   PIC X(1) VALUE X'08'.
           02  DFHBMDAR   PIC X(1) VALUE X'0C'.
           02  DFHBMFSE   PIC X(1) VALUE X'01'.
EOF

# Note: this codebase always keeps its `COPY DFHATTR.` line commented
# out (the colour constants below are still referenced directly), so
# unlike DFHAID/DFHBMSCA there is no copybook name to stub via -I; the
# constants are declared straight into WORKING-STORAGE below instead,
# the same way the implicit EIB fields are.

# EIB fields this codebase reads directly (outside EXEC CICS blocks,
# where the real translator would have generated them into DFHEIBLK),
# plus the handful of DFHATTR colour constants referenced with no
# matching COPY statement.
EIB_STUB='       01  DFHEIBLK-STUB.
           05  EIBAID        PIC X(1).
           05  EIBCALEN      PIC S9(4) COMP.
           05  EIBRESP       PIC S9(8) COMP.
           05  EIBRESP2      PIC S9(8) COMP.
       01  DFHATTR-STUB.
           05  DFHGREEN      PIC X(1) VALUE X'"'"'32'"'"'.
           05  DFHRED        PIC X(1) VALUE X'"'"'31'"'"'.
           05  DFHBLUE       PIC X(1) VALUE X'"'"'33'"'"'.
           05  DFHYELLOW     PIC X(1) VALUE X'"'"'34'"'"'.
           05  DFHPINK       PIC X(1) VALUE X'"'"'35'"'"'.
           05  DFHTURQUOISE  PIC X(1) VALUE X'"'"'36'"'"'.
           05  DFHWHITE      PIC X(1) VALUE X'"'"'37'"'"'.
           05  DFHNEUTR      PIC X(1) VALUE X'"'"'40'"'"'.
           05  DFHDEFLT      PIC X(1) VALUE X'"'"'00'"'"'.
'

# DFHRESP(xxx) condition names actually used in this codebase, mapped
# to the real CICS RESP numeric values they stand for.
declare -A DFHRESP_VALUES=(
    [NORMAL]=0
    [NOTFND]=13
    [DUPKEY]=14
    [DUPREC]=15
    [ENDFILE]=20
)

# ---------------------------------------------------------------------
# Rewrite one COBOL source (on stdin) into a CICS-free equivalent
# suitable for cobc -fsyntax-only, and write it to stdout.
# ---------------------------------------------------------------------
strip_cics() {
    local tmp
    tmp="$1"
    # 1) EXEC CICS / EXEC SQL ... END-EXEC -> CONTINUE
    perl -0777 -pe 's/EXEC\s+(CICS|SQL)\b.*?END-EXEC/CONTINUE/gis' "$tmp" > "$tmp.1"
    # 2) DFHRESP(xxx) -> numeric literal
    local out="$tmp.1"
    for name in "${!DFHRESP_VALUES[@]}"; do
        sed -i "s/DFHRESP(${name})/${DFHRESP_VALUES[$name]}/g" "$out"
    done
    # 3) inject stub EIB fields right after WORKING-STORAGE SECTION.
    perl -0777 -pe "s/(WORKING-STORAGE SECTION\\.\\n)/\$1${EIB_STUB//$'\n'/\\n}/" "$out" > "$tmp.2"
    cat "$tmp.2"
}

# ---------------------------------------------------------------------
# Compile one revision of a program (given as source text on stdin),
# return the sorted, de-duplicated-by-nothing list of `error:` message
# texts (filename:line: prefix stripped so line-number churn between
# revisions does not count as a "new" error).
# ---------------------------------------------------------------------
compile_errors() {
    local src_text="$1"
    local work="$WORKDIR/$$_$RANDOM.cbl"
    printf '%s' "$src_text" > "$work"
    local stripped="$WORKDIR/$$_$RANDOM.stripped.cbl"
    strip_cics "$work" > "$stripped"
    local inc=(-I "$CPY_DIR" -I "$CPYBMS_DIR" -I "$STUB_DIR")
    local d
    for d in "${EXTRA_CPY_DIRS[@]}"; do
        [ -d "$d" ] && inc+=(-I "$d")
    done
    cobc -fsyntax-only -std=ibm \
        "${inc[@]}" \
        "$stripped" 2>&1 \
        | grep -E 'error:' \
        | sed -E 's/^[^:]+:[0-9]+: //' \
        | sort
}

# ---------------------------------------------------------------------
# Figure out which .cbl files to check if none were given explicitly:
# any changed .cbl under app/cbl (or the db2 extension's cbl folder),
# plus every .cbl anywhere that COPYs a copybook that changed since
# baseline (a copybook field-size mistake breaks programs that never
# touch the new fields, e.g. COTRTLIC/COTRTUPC also COPY CSUSR01Y).
# ---------------------------------------------------------------------
discover_files() {
    local changed_cbl changed_cpy affected all_cbl_dirs
    all_cbl_dirs=("$CBL_DIR" "${EXTRA_CBL_DIRS[@]}")

    changed_cbl=$(git diff --name-only "$BASELINE_REF" -- 'app/cbl/*.cbl' 'app/app-transaction-type-db2/cbl/*.cbl' 2>/dev/null)
    changed_cpy=$(git diff --name-only "$BASELINE_REF" -- 'app/cpy/*.cpy' 'app/cpy-bms/*' 2>/dev/null)

    affected="$changed_cbl"
    for cpy in $changed_cpy; do
        local base
        base="$(basename "$cpy")"
        base="${base%.*}"
        local dir hits
        for dir in "${all_cbl_dirs[@]}"; do
            [ -d "$dir" ] || continue
            hits=$(grep -lE "COPY[[:space:]]+${base}\." "$dir"/*.cbl 2>/dev/null | sed "s#^$REPO_ROOT/##")
            affected="$affected
$hits"
        done
    done

    echo "$affected" | sed '/^$/d' | sort -u
}

FILES=("$@")
if [ ${#FILES[@]} -eq 0 ]; then
    mapfile -t FILES < <(discover_files)
fi

if [ ${#FILES[@]} -eq 0 ]; then
    echo "local_compile.sh: no changed COBOL programs found (vs $BASELINE_REF), nothing to do."
    exit 0
fi

OVERALL_RC=0
for f in "${FILES[@]}"; do
    if [ ! -f "$f" ]; then
        echo "local_compile.sh: SKIP $f (not found)"
        continue
    fi

    cur_errs_file="$WORKDIR/cur_$(basename "$f").errs"
    base_errs_file="$WORKDIR/base_$(basename "$f").errs"

    compile_errors "$(cat "$f")" > "$cur_errs_file"

    base_text=$(git show "${BASELINE_REF}:$f" 2>/dev/null)
    if [ -z "$base_text" ]; then
        # file is new since baseline: nothing to diff against
        > "$base_errs_file"
    else
        compile_errors "$base_text" > "$base_errs_file"
    fi

    new_errs=$(comm -23 "$cur_errs_file" "$base_errs_file")
    cur_count=$(wc -l < "$cur_errs_file" | tr -d ' ')
    base_count=$(wc -l < "$base_errs_file" | tr -d ' ')

    if [ -n "$new_errs" ]; then
        echo "FAIL  $f  (errors: $cur_count, baseline: $base_count, NEW errors introduced)"
        echo "$new_errs" | sed 's/^/        new: /'
        OVERALL_RC=1
    else
        echo "PASS  $f  (errors: $cur_count, baseline: $base_count, no new errors)"
    fi
done

exit $OVERALL_RC
