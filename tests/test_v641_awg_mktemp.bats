#!/usr/bin/env bats
# awg_mktemp <dir> and awg_copy_inherit (#437). The file is opened by the shell
# with mode 0666 under umask 077, so without an ACL it is 600 (as with mktemp)
# and with a default ACL on the directory the ACL decides. A taken name is
# retried with another one; any other failure stops at once and shows its
# cause, as mktemp did. Others never get anything.

# shellcheck disable=SC2154  # $stderr is set by `run --separate-stderr`

load test_helper

bats_require_minimum_version 1.5.0

setup() {
    T=$(mktemp -d)
    D="$T/d"
    mkdir -p "$D"
    unset _AWG_TEMP_REGISTRY
}

teardown() {
    chmod -R u+rwx "$T" 2> /dev/null
    rm -rf "$T"
}

_lib() {
    # shellcheck source=/dev/null
    source "$BATS_TEST_DIRNAME/../$1"
}

_mode() { stat -c %a "$1"; }

# mktemp -u answers from a list of names, one per call; real mktemp otherwise
_names() {
    printf '%s\n' "$@" > "$T/names"
    mktemp() {
        if [[ "$1" == -u ]]; then
            local n
            n=$(head -n 1 "$T/names")
            [[ $(wc -l < "$T/names") -gt 1 ]] && sed -i 1d "$T/names"
            echo "$n"
            return 0
        fi
        command mktemp "$@"
    }
}

_t_mode() {
    _lib "$1"
    umask 022
    run --separate-stderr awg_mktemp "$D"
    [ "$status" -eq 0 ]
    [ -f "$output" ]
    [[ "$output" == "$D"/* ]]
    [ "$(_mode "$output")" = 600 ]
}

_t_taken_then_free() {
    _lib "$1"
    printf 'mine\n' > "$D/taken"
    chmod 644 "$D/taken"
    _names "$D/taken" "$D/fresh"
    run --separate-stderr awg_mktemp "$D"
    [ "$status" -eq 0 ]
    [ "$output" = "$D/fresh" ]
    [ "$(cat "$D/taken")" = mine ]
    [ "$(_mode "$D/taken")" = 644 ]
}

_t_taken_always() {
    _lib "$1"
    printf 'mine\n' > "$D/taken"
    _names "$D/taken"
    run --separate-stderr awg_mktemp "$D"
    [ "$status" -eq 1 ]
    [ "$(cat "$D/taken")" = mine ]
}

_t_fifo() {
    mkfifo "$D/pipe"
    # an existing FIFO is skipped as a taken name before any open; in a child
    # with a time limit, since an open of the FIFO would block forever
    run --separate-stderr env L="$BATS_TEST_DIRNAME/../$1" P="$D/pipe" DD="$D" timeout 10 bash -c         'source "$L"; mktemp() { [[ "$1" == -u ]] && { echo "$P"; return 0; }; command mktemp "$@"; }; awg_mktemp "$DD"'
    [ "$status" -eq 1 ]
    [ -p "$D/pipe" ]
}

_t_unwritable() {
    [ "$(id -u)" -ne 0 ] || skip "root writes anywhere"
    _lib "$1"
    chmod 500 "$D"
    # count the names asked for: one attempt, not ten
    mktemp() { [[ "$1" == -u ]] && echo x >> "$T/calls"; command mktemp "$@"; }
    run --separate-stderr awg_mktemp "$D"
    [ "$status" -eq 1 ]
    [[ "$stderr" == *ermission* ]] || { echo "stderr: $stderr"; return 1; }
    [ "$(wc -l < "$T/calls")" -eq 1 ] || { echo "attempts: $(wc -l < "$T/calls")"; return 1; }
}

_t_copy() {
    _lib "$1"
    umask 022
    printf 'data\n' > "$T/src"
    chmod 644 "$T/src"
    touch -d '2020-01-02 03:04:05' "$T/src"
    mkdir -p "$D/sub" "$D/tmp"
    run --separate-stderr awg_copy_inherit "$T/src" "$D/sub/dst" "$D/tmp"
    [ "$status" -eq 0 ]
    [ "$(cat "$D/sub/dst")" = data ]
    [ "$(_mode "$D/sub/dst")" = 600 ]
    [ "$(stat -c %Y "$D/sub/dst")" = "$(stat -c %Y "$T/src")" ]
    [ -z "$(ls -A "$D/tmp")" ]
    [ "$(ls -A "$D/sub")" = dst ]
}

_t_copy_missing() {
    _lib "$1"
    run --separate-stderr awg_copy_inherit "$T/nope" "$D/dst"
    [ "$status" -eq 1 ]
    [ ! -e "$D/dst" ]
    [ -z "$(ls -A "$D")" ]
}

@test "awg_common.sh: awg_mktemp makes a 600 file even under umask 022" { _t_mode awg_common.sh; }
@test "awg_common_en.sh: awg_mktemp makes a 600 file even under umask 022" { _t_mode awg_common_en.sh; }
@test "awg_common.sh: awg_mktemp takes another name when the first is taken and leaves it alone" { _t_taken_then_free awg_common.sh; }
@test "awg_common_en.sh: awg_mktemp takes another name when the first is taken and leaves it alone" { _t_taken_then_free awg_common_en.sh; }
@test "awg_common.sh: awg_mktemp gives up when every name is taken" { _t_taken_always awg_common.sh; }
@test "awg_common_en.sh: awg_mktemp gives up when every name is taken" { _t_taken_always awg_common_en.sh; }
@test "awg_common.sh: awg_mktemp treats an existing FIFO as a taken name and does not open it" { _t_fifo awg_common.sh; }
@test "awg_common_en.sh: awg_mktemp treats an existing FIFO as a taken name and does not open it" { _t_fifo awg_common_en.sh; }
@test "awg_common.sh: awg_mktemp stops at once on a directory it cannot write and names the cause" { _t_unwritable awg_common.sh; }
@test "awg_common_en.sh: awg_mktemp stops at once on a directory it cannot write and names the cause" { _t_unwritable awg_common_en.sh; }
@test "awg_common.sh: awg_copy_inherit copies bytes and time, makes 600, keeps the temp dir clean" { _t_copy awg_common.sh; }
@test "awg_common_en.sh: awg_copy_inherit copies bytes and time, makes 600, keeps the temp dir clean" { _t_copy awg_common_en.sh; }
@test "awg_common.sh: awg_copy_inherit fails on a missing source and leaves no temp file" { _t_copy_missing awg_common.sh; }
@test "awg_common_en.sh: awg_copy_inherit fails on a missing source and leaves no temp file" { _t_copy_missing awg_common_en.sh; }
