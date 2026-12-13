#!/usr/bin/env bash
# verify_signon_lockout.sh
#
# Static regression check for the three-strike sign-on lockout feature.
#
# Per the lane rules this harness compile-checks COBOL, it does not run
# the CICS programs (there is no CICS/VSAM runtime here to drive a real
# sign-on transaction through COSGN00C). So instead of exercising the
# program this script inspects the actual shipped source of every file
# in the lockout change and asserts, line by line, that the specific
# behaviour the plan called for is really there: the record layout
# carved out of the filler, the read-for-update + locked-check-first +
# rewrite flow in COSGN00C, the admin unlock paths in COUSR01C/02C, and
# the reshaped DUSRSECJ.jcl seed records. Each assertion is reported as
# an individual PASS/FAIL "test" (happy path and several edge cases),
# counted, and a non-zero exit status is returned if any fail.
#
# Usage: scripts/verify_signon_lockout.sh

set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 1

CPY="app/cpy/CSUSR01Y.cpy"
SGN="app/cbl/COSGN00C.cbl"
ADD="app/cbl/COUSR01C.cbl"
UPD="app/cbl/COUSR02C.cbl"
JCL="app/jcl/DUSRSECJ.jcl"

PASS_COUNT=0
FAIL_COUNT=0
FAILURES=()

# check NAME CONDITION
# CONDITION is a shell command/string; it is eval'd and treated as
# pass when it exits 0.
check() {
    local name="$1"
    local condition="$2"
    if eval "$condition" >/dev/null 2>&1; then
        echo "PASS  $name"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        echo "FAIL  $name"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        FAILURES+=("$name")
    fi
}

# first_line_no FILE PATTERN(ERE) -> line number of first match, or
# empty (and non-zero exit) if there is no match.
first_line_no() {
    grep -nE "$2" "$1" | head -1 | cut -d: -f1
}

for f in "$CPY" "$SGN" "$ADD" "$UPD" "$JCL"; do
    if [ ! -f "$f" ]; then
        echo "verify_signon_lockout.sh: missing expected file $f" >&2
        exit 2
    fi
done

echo "== Part 1: CSUSR01Y.cpy record layout =="

check "CSUSR01Y defines SEC-USR-FAIL-CNT as a 1-digit numeric field" \
    "grep -qE '10 +SEC-USR-FAIL-CNT +PIC +9\(01\)' '$CPY'"

check "CSUSR01Y defines SEC-USR-LOCK-FLG as a 1-byte alpha field" \
    "grep -qE '10 +SEC-USR-LOCK-FLG +PIC +X\(01\)' '$CPY'"

check "CSUSR01Y declares 88 SEC-USR-ACCT-LOCKED VALUE 'Y'" \
    "grep -qE \"88 +SEC-USR-ACCT-LOCKED +VALUE +'Y'\" '$CPY'"

check "CSUSR01Y declares 88 SEC-USR-ACCT-UNLOCKED VALUE 'N'" \
    "grep -qE \"88 +SEC-USR-ACCT-UNLOCKED +VALUE +'N'\" '$CPY'"

# SEC-USER-DATA must still be exactly 80 bytes (the VSAM KSDS is
# RECORDSIZE(80,80) in DUSRSECJ.jcl): ID(8)+FNAME(20)+LNAME(20)+
# PWD(8)+TYPE(1)+FAIL-CNT(1)+LOCK-FLG(1)+FILLER(21) = 80.
record_len=$(awk '
    /^ *05 SEC-USR-ID/      {n+=8}
    /^ *05 SEC-USR-FNAME/   {n+=20}
    /^ *05 SEC-USR-LNAME/   {n+=20}
    /^ *05 SEC-USR-PWD/     {n+=8}
    /^ *05 SEC-USR-TYPE/    {n+=1}
    /^ *10 SEC-USR-FAIL-CNT/{n+=1}
    /^ *10 SEC-USR-LOCK-FLG/{n+=1}
    /^ *10 FILLER/          {n+=21}
    END {print n}
' "$CPY")
check "SEC-USER-DATA is still exactly 80 bytes (got ${record_len:-0})" \
    "[ '$record_len' = 80 ]"

echo
echo "== Part 2: COSGN00C.cbl sign-on enforcement =="

check "WS-MAX-FAIL-CNT is 3 (three strikes)" \
    "grep -qE 'WS-MAX-FAIL-CNT +PIC +9\(01\) +VALUE +3' '$SGN'"

check "WS-ACCT-LOCKED-MSG wording mentions the account being locked" \
    "grep -A1 'WS-ACCT-LOCKED-MSG' '$SGN' | grep -qi 'locked'"

check "READ-USER-SEC-FILE reads USRSEC with UPDATE (read-for-rewrite)" \
    "awk '/READ-USER-SEC-FILE\\./,/END-EXEC/' '$SGN' | grep -qE '^ *UPDATE *\$'"

normalize_line=$(first_line_no "$SGN" 'PERFORM NORMALIZE-LOCKOUT-FIELDS')
locked_if_line=$(first_line_no "$SGN" 'IF SEC-USR-ACCT-LOCKED')
pwd_cmp_line=$(first_line_no "$SGN" 'SEC-USR-PWD = WS-USER-PWD')
check "legacy/blank lockout fields are normalized before the locked check" \
    "[ -n '$normalize_line' ] && [ -n '$locked_if_line' ] && [ '$normalize_line' -lt '$locked_if_line' ]"

check "a locked account is refused before the password is ever compared" \
    "[ -n '$locked_if_line' ] && [ -n '$pwd_cmp_line' ] && [ '$locked_if_line' -lt '$pwd_cmp_line' ]"

check "the locked path puts the locked message into WS-MESSAGE" \
    "awk '/IF SEC-USR-ACCT-LOCKED/,/END-IF/' '$SGN' | head -8 | grep -q 'MOVE WS-ACCT-LOCKED-MSG TO WS-MESSAGE'"

check "SEND-SIGNON-SCREEN surfaces WS-MESSAGE on the ERRMSG line of COSGN0A" \
    "awk '/^ *SEND-SIGNON-SCREEN\\./,/END-EXEC/' '$SGN' | grep -qE 'MOVE WS-MESSAGE TO ERRMSGO OF COSGN0AO'"

check "PROCESS-FAILED-SIGNON increments the consecutive-failure counter by 1" \
    "awk '/^ *PROCESS-FAILED-SIGNON\\./,/^ *REWRITE-USER-SEC-FILE\\./' '$SGN' | grep -qE 'ADD 1 TO SEC-USR-FAIL-CNT'"

check "PROCESS-FAILED-SIGNON locks the account on the 3rd consecutive failure" \
    "awk '/^ *PROCESS-FAILED-SIGNON\\./,/^ *REWRITE-USER-SEC-FILE\\./' '$SGN' | grep -qE 'SEC-USR-FAIL-CNT *>= *WS-MAX-FAIL-CNT' && \
     awk '/SEC-USR-FAIL-CNT *>= *WS-MAX-FAIL-CNT/,/END-IF/' '$SGN' | head -3 | grep -q 'SET SEC-USR-ACCT-LOCKED TO TRUE'"

check "a failed sign-on attempt persists the updated counter/lock flag (REWRITE)" \
    "awk '/^ *PROCESS-FAILED-SIGNON\\./,/^ *REWRITE-USER-SEC-FILE\\./' '$SGN' | grep -qE 'PERFORM REWRITE-USER-SEC-FILE'"

check "a successful sign-on resets the failure counter to 0" \
    "awk '/^ *PROCESS-SUCCESSFUL-SIGNON\\./,/^ *PROCESS-FAILED-SIGNON\\./' '$SGN' | grep -qE 'MOVE 0 TO SEC-USR-FAIL-CNT'"

check "a successful sign-on explicitly unlocks the account" \
    "awk '/^ *PROCESS-SUCCESSFUL-SIGNON\\./,/^ *PROCESS-FAILED-SIGNON\\./' '$SGN' | grep -qE 'SET SEC-USR-ACCT-UNLOCKED TO TRUE'"

reset_line=$(first_line_no "$SGN" 'MOVE 0 TO SEC-USR-FAIL-CNT')
xctl_line=$(first_line_no "$SGN" "PROGRAM \('COADM01C'\)")
check "the counter is reset/rewritten before XCTL hands off to the next screen" \
    "[ -n '$reset_line' ] && [ -n '$xctl_line' ] && [ '$reset_line' -lt '$xctl_line' ]"

check "REWRITE-USER-SEC-FILE rewrites USRSEC (pairs with the earlier READ UPDATE)" \
    "awk '/^ *REWRITE-USER-SEC-FILE\\./,0' '$SGN' | grep -qE 'EXEC CICS REWRITE'"

echo
echo "== Part 3: admin unlock paths =="

check "COUSR01C initialises a new user's failure counter to 0" \
    "grep -B3 'PERFORM WRITE-USER-SEC-FILE' '$ADD' | grep -qE 'MOVE 0 +TO SEC-USR-FAIL-CNT'"

check "COUSR01C initialises a new user as unlocked" \
    "grep -B3 'PERFORM WRITE-USER-SEC-FILE' '$ADD' | grep -q 'SET SEC-USR-ACCT-UNLOCKED TO TRUE'"

read_line=$(first_line_no "$UPD" 'PERFORM READ-USER-SEC-FILE')
clear_line=$(first_line_no "$UPD" 'SET SEC-USR-ACCT-UNLOCKED TO TRUE')
fname_check_line=$(first_line_no "$UPD" 'FNAMEI +OF +COUSR2AI +NOT += +SEC-USR-FNAME')
check "COUSR02C clears the lock unconditionally on update, before any field-changed checks" \
    "[ -n '$read_line' ] && [ -n '$clear_line' ] && [ -n '$fname_check_line' ] && \
     [ '$read_line' -lt '$clear_line' ] && [ '$clear_line' -lt '$fname_check_line' ]"

check "COUSR02C zeroes the failure counter on update (any admin save unlocks)" \
    "grep -qE 'MOVE 0 TO SEC-USR-FAIL-CNT' '$UPD'"

echo
echo "== Part 4: DUSRSECJ.jcl seed data =="

seed_lines=$(sed -n '/SYSUT1   DD \*/,/^\/\*/p' "$JCL" | grep -E '^(ADMIN[0-9]{3}|USER[0-9]{4})')
seed_count=$(printf '%s\n' "$seed_lines" | grep -c .)
check "DUSRSECJ.jcl still seeds 10 USRSEC records" \
    "[ '$seed_count' -eq 10 ]"

bad_len=$(printf '%s\n' "$seed_lines" | awk '{print length($0)}' | grep -vc '^59$')
check "every seed record is 59 chars (57 original + 2 new lockout bytes)" \
    "[ '${bad_len:-1}' -eq 0 ]"

bad_cnt=$(printf '%s\n' "$seed_lines" | cut -c58 | grep -vc '^[0-9]$')
check "byte 58 of every seed record (SEC-USR-FAIL-CNT position) is a digit" \
    "[ '${bad_cnt:-1}' -eq 0 ]"

bad_flg=$(printf '%s\n' "$seed_lines" | cut -c59 | grep -vc '^[YN]$')
check "byte 59 of every seed record (SEC-USR-LOCK-FLG position) is Y or N" \
    "[ '${bad_flg:-1}' -eq 0 ]"

not_zero=$(printf '%s\n' "$seed_lines" | cut -c58 | grep -vc '^0$')
not_unlocked=$(printf '%s\n' "$seed_lines" | cut -c59 | grep -vc '^N$')
check "every seeded account ships with 0 failures and unlocked ('0N')" \
    "[ '${not_zero:-1}' -eq 0 ] && [ '${not_unlocked:-1}' -eq 0 ]"

echo
echo "== Part 5: compile sanity for the changed programs =="
if "$REPO_ROOT/scripts/local_compile.sh" "$SGN" "$ADD" "$UPD"; then
    echo "PASS  local_compile.sh reports no new compile errors"
    PASS_COUNT=$((PASS_COUNT + 1))
else
    echo "FAIL  local_compile.sh reports new compile errors"
    FAIL_COUNT=$((FAIL_COUNT + 1))
    FAILURES+=("local_compile.sh (new compile errors)")
fi

echo
echo "============================================================"
echo "verify_signon_lockout.sh: $PASS_COUNT passed, $FAIL_COUNT failed"
if [ "$FAIL_COUNT" -ne 0 ]; then
    echo "Failed checks:"
    for f in "${FAILURES[@]}"; do
        echo "  - $f"
    done
    exit 1
fi
exit 0
