#!/usr/bin/env bash
#
# tap-producer.sh -- a minimal, Test::Simple-style TAP producer for bash.
#
# Source this file from a bash test script:
#
#     source tap-producer.sh
#     tap_plan 2
#     ok 1 "first test"
#     ok 0 "second test"
#     tap_finish
#
# Only `ok()` is needed to emit test points; `tap_plan` and `tap_finish`
# manage the TAP plan and the exit status.  Everything else is internal.
#
# Protocol: https://testanything.org/tap-version-14-specification.html
# Model:    https://metacpan.org/pod/Test::Simple
#
# SPDX-License-Identifier: Artistic-2.0

# ---------------------------------------------------------------------------
# Re-source guard: sourcing twice must not reset the counters or the trap.
# ---------------------------------------------------------------------------
if [[ -n ${TAP_PRODUCER_LOADED-} ]]; then
    return 0 2>/dev/null || exit 0
fi
TAP_PRODUCER_LOADED=1

# ---------------------------------------------------------------------------
# State (all globals are TAP_* / _tap_* so they do not clash with test code)
# ---------------------------------------------------------------------------
TAP_VERSION=${TAP_VERSION-14}   # "" disables the "TAP version" line
TAP_DIAG=${TAP_DIAG-1}          # 0 disables "# ..." diagnostics on stderr

TAP_N=0                         # number of test points emitted
TAP_FAILED=0                    # number of failing test points
TAP_PLAN=                       # declared plan, if any
TAP_PLAN_REASON=                # plan comment
TAP_PLAN_DECLARED=0
TAP_PLAN_PRINTED=0
TAP_PLAN_MISMATCH=0
TAP_HEADER_PRINTED=0
TAP_FINISHED=0
TAP_EXIT_STATUS=0

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

# Escape a description for TAP: a literal "\" becomes "\\", a literal "#"
# becomes "\#", and newlines are folded into spaces so one test point stays
# on one line.
_tap_escape() {
    local s=${1-}
    s=${s//\\/\\\\}
    s=${s//#/\\#}
    s=${s//$'\n'/ }
    printf '%s' "$s"
}

# Print a TAP diagnostic / comment line on stderr.
_tap_diag() {
    [[ ${TAP_DIAG:-1} == 0 ]] && return 0
    printf '# %s\n' "$*" >&2
    return 0
}

# Perl-ish truthiness, with the common shell spellings understood.
_tap_is_true() {
    case ${1-} in
        ''|0|false|no|off) return 1 ;;
    esac
    case ${1,,} in
        false|no|off) return 1 ;;
    esac
    return 0
}

_tap_print_plan() {
    [[ ${TAP_PLAN_PRINTED:-0} == 1 ]] && return 0
    TAP_PLAN_PRINTED=1
    if [[ -n ${TAP_PLAN_REASON-} ]]; then
        printf '1..%d # %s\n' "$TAP_PLAN" "$(_tap_escape "$TAP_PLAN_REASON")"
    else
        printf '1..%d\n' "$TAP_PLAN"
    fi
    return 0
}

# Emit the version line and, if already declared, the plan.  Called lazily so
# that the version line really is the first line of the TAP stream.
_tap_header() {
    [[ ${TAP_HEADER_PRINTED:-0} == 1 ]] && return 0
    TAP_HEADER_PRINTED=1
    if [[ -n ${TAP_VERSION-} ]]; then
        printf 'TAP version %s\n' "$TAP_VERSION"
    fi
    if [[ ${TAP_PLAN_DECLARED:-0} == 1 && ${TAP_N:-0} -eq 0 ]]; then
        _tap_print_plan
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

# ok RESULT [DESCRIPTION]
#
# Emit one test point.  RESULT is true unless it is empty, "0", "false",
# "no" or "off" (case-insensitive).  Always returns 0, so `set -e` callers
# are not aborted by a failing test -- let tap_finish / the exit trap decide
# the script's exit status.
ok() {
    local result=${1-}
    local desc=${2-}

    _tap_header
    TAP_N=$(( TAP_N + 1 ))

    if _tap_is_true "$result"; then
        if [[ -n $desc ]]; then
            printf 'ok %d - %s\n' "$TAP_N" "$(_tap_escape "$desc")"
        else
            printf 'ok %d\n' "$TAP_N"
        fi
    else
        TAP_FAILED=$(( TAP_FAILED + 1 ))
        if [[ -n $desc ]]; then
            printf 'not ok %d - %s\n' "$TAP_N" "$(_tap_escape "$desc")"
            _tap_diag "Failed test '$desc'"
        else
            printf 'not ok %d\n' "$TAP_N"
            _tap_diag "Failed test $TAP_N"
        fi
    fi
    return 0
}

# tap_plan COUNT [REASON]
#
# Declare how many tests will be run (Test::Simple's `tests => COUNT`).  The
# plan is printed together with the version line before the first test point,
# or at the end when it is declared too late.
tap_plan() {
    local count=${1-}
    local reason=${2-}

    if [[ ! $count =~ ^[0-9]+$ ]]; then
        _tap_diag "tap_plan: expected a non-negative integer, got '$count'"
        return 1
    fi
    if [[ ${TAP_PLAN_DECLARED:-0} == 1 ]]; then
        _tap_diag "tap_plan: plan already declared, replacing it"
    fi

    TAP_PLAN=$(( 10#$count ))
    TAP_PLAN_REASON=$reason
    TAP_PLAN_DECLARED=1
    return 0
}

# tap_finish
#
# Print the plan if it has not been printed yet, check the plan against the
# number of test points actually run, and return the intended exit status:
# 0 on success, otherwise the number of failed tests (capped at 255).
# Safe to call more than once; it does not exit the shell itself.
tap_finish() {
    if [[ ${TAP_FINISHED:-0} == 1 ]]; then
        return "${TAP_EXIT_STATUS:-0}"
    fi
    TAP_FINISHED=1

    _tap_header

    if [[ ${TAP_PLAN_PRINTED:-0} != 1 ]]; then
        if [[ ${TAP_PLAN_DECLARED:-0} == 1 ]]; then
            _tap_print_plan
        elif (( TAP_N == 0 )); then
            printf '1..0 # No tests run!\n'
            TAP_PLAN_PRINTED=1
            _tap_diag "No tests run!"
        else
            printf '1..%d\n' "$TAP_N"
            TAP_PLAN_PRINTED=1
        fi
    fi

    if [[ ${TAP_PLAN_DECLARED:-0} == 1 ]] && (( TAP_PLAN != TAP_N )); then
        TAP_PLAN_MISMATCH=1
        _tap_diag "Planned $TAP_PLAN tests but ran $TAP_N."
    fi

    if (( TAP_FAILED > 0 )); then
        if (( TAP_FAILED > 255 )); then
            TAP_EXIT_STATUS=255
        else
            TAP_EXIT_STATUS=$TAP_FAILED
        fi
        _tap_diag "Looks like you failed $TAP_FAILED test of $TAP_N."
    elif (( TAP_PLAN_MISMATCH )); then
        TAP_EXIT_STATUS=1
    else
        TAP_EXIT_STATUS=0
    fi

    return "$TAP_EXIT_STATUS"
}

# ---------------------------------------------------------------------------
# Automatic finish at script exit (the moral equivalent of Test::Simple's
# END block).  An EXIT trap that existed before sourcing is preserved.
# Set TAP_PRODUCER_NO_EXIT_TRAP=1 before sourcing to switch this off.
# ---------------------------------------------------------------------------
_tap_prev_exit_trap=$(trap -p EXIT 2>/dev/null || true)

_tap_atexit() {
    local saved_status=$?
    local rc=0

    tap_finish || rc=$?

    if [[ -n ${_tap_prev_exit_trap-} ]]; then
        # `trap -p EXIT` prints:  trap -- 'COMMAND' EXIT
        # Re-parsing it with `set --` strips the outer quoting and leaves the
        # original command in $3, which can then be evaluated unchanged.
        eval "set -- ${_tap_prev_exit_trap}"
        if [[ -n ${3-} ]]; then
            eval "$3"
        fi
    fi

    if (( saved_status != 0 )); then
        exit "$saved_status"
    elif (( rc != 0 )); then
        exit "$rc"
    fi
}

if [[ ${TAP_PRODUCER_NO_EXIT_TRAP:-0} != 1 ]]; then
    trap _tap_atexit EXIT
fi

# ---------------------------------------------------------------------------
# Executed directly instead of sourced: run a small self-test / demo.
# ---------------------------------------------------------------------------
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    tap_plan 3
    ok 1 "a true value passes"
    ok 0 "a false value fails"
    ok "$(( 1 + 1 == 2 ))" "arithmetic expansion works"
    tap_finish
    exit $?
fi
