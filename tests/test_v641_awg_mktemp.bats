#!/usr/bin/env bats
# awg_mktemp_client <dir>, awg_mktemp <dir> and awg_copy_inherit (#437). Both
# temp helpers use mktemp: the file is created atomically with mode 0600, so the
# other class never has access, not even for an instant. For client files,
# awg_mktemp_client gives the ACL mask back (rw) when the directory has a
# default ACL, so the named entries apply; without an ACL the file stays 600.
# awg_mktemp (server config and key temps) leaves the mask empty: a named user
# must not read a key while it is being written.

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

_acl_ok() {
    command -v setfacl > /dev/null && command -v getfacl > /dev/null || return 1
    : > "$T/acl-probe" && setfacl -m u:65534:r "$T/acl-probe" 2> /dev/null
}

_t_mode() {
    _lib "$1"
    umask 022
    run --separate-stderr "${2:-awg_mktemp_client}" "$D"
    [ "$status" -eq 0 ]
    [ -f "$output" ]
    [[ "$output" == "$D"/* ]]
    [ "$(_mode "$output")" = 600 ]
}

# a default ACL that lets the named user AND others read: the named entry is
# in force on the new file, others get nothing
_t_acl() {
    local acl
    _lib "$1"
    umask 022
    chmod 755 "$D"
    setfacl -d -m u:65534:rx,o::r "$D"
    run --separate-stderr awg_mktemp_client "$D"
    [ "$status" -eq 0 ]
    acl=$(getfacl -n "$output" 2> /dev/null)
    [[ "$acl" == *"user:65534:r-x"* ]] || { echo "$acl"; return 1; }
    [[ "$acl" != *"#effective:---"* ]] || { echo "masked: $acl"; return 1; }
    # the default mask of the directory is r-x: the file gets r--, as inheritance would give
    [[ "$acl" == *"mask::r--"* ]] || { echo "mask: $acl"; return 1; }
    [[ "$acl" == *"other::---"* ]] || { echo "others: $acl"; return 1; }
}

# the default ACL masks a read-write entry down to read: the file keeps the
# narrow mask; a default mask with w gives w; without getfacl the mask stays
# empty (fail closed)
_t_acl_mask() {
    local acl
    _lib "$1"
    chmod 700 "$D"
    mkdir -p "$D/ro" "$D/rw" "$D/nogf"
    setfacl -d -m u:65534:rw,m::r "$D/ro"
    setfacl -d -m u:65534:rw "$D/rw"
    setfacl -d -m u:65534:rw "$D/nogf"
    run --separate-stderr awg_mktemp_client "$D/ro"
    [ "$status" -eq 0 ]
    acl=$(getfacl -n "$output" 2> /dev/null)
    [[ "$acl" == *"user:65534:rw-"*"#effective:r--"* && "$acl" == *"mask::r--"* ]] || { echo "ro: $acl"; return 1; }
    run --separate-stderr awg_mktemp_client "$D/rw"
    [ "$status" -eq 0 ]
    acl=$(getfacl -n "$output" 2> /dev/null)
    [[ "$acl" == *"mask::rw-"* ]] || { echo "rw: $acl"; return 1; }
    getfacl() { return 127; }
    run --separate-stderr awg_mktemp_client "$D/nogf"
    unset -f getfacl
    [ "$status" -eq 0 ]
    acl=$(getfacl -n "$output" 2> /dev/null)
    [[ "$acl" == *"mask::---"* ]] || { echo "nogf: $acl"; return 1; }
}

# the plain helper, used for the server config and keys, keeps the mask empty
_t_acl_plain() {
    local acl
    _lib "$1"
    chmod 755 "$D"
    setfacl -d -m u:65534:rx,o::r "$D"
    run --separate-stderr awg_mktemp "$D"
    [ "$status" -eq 0 ]
    acl=$(getfacl -n "$output" 2> /dev/null)
    [[ "$acl" == *"user:65534:r-x"*"#effective:---"* ]] || { echo "not closed: $acl"; return 1; }
    [[ "$acl" == *"other::---"* ]] || { echo "others: $acl"; return 1; }
}

_t_unwritable() {
    [ "$(id -u)" -ne 0 ] || skip "root writes anywhere"
    _lib "$1"
    chmod 500 "$D"
    run --separate-stderr awg_mktemp_client "$D"
    [ "$status" -eq 1 ]
    [[ "$stderr" == *ermission* ]] || { echo "stderr: $stderr"; return 1; }
    [ -z "$(ls -A "$D")" ]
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

@test "awg_common.sh: awg_mktemp_client makes a 600 file even under umask 022" { _t_mode awg_common.sh; }
@test "awg_common_en.sh: awg_mktemp_client makes a 600 file even under umask 022" { _t_mode awg_common_en.sh; }
@test "awg_common.sh: awg_mktemp makes a 600 file even under umask 022" { _t_mode awg_common.sh awg_mktemp; }
@test "awg_common_en.sh: awg_mktemp makes a 600 file even under umask 022" { _t_mode awg_common_en.sh awg_mktemp; }
@test "awg_common.sh: awg_mktemp_client keeps a default ACL in force for named users and closed for others" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _t_acl awg_common.sh
}
@test "awg_common_en.sh: awg_mktemp_client keeps a default ACL in force for named users and closed for others" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _t_acl awg_common_en.sh
}
@test "awg_common.sh: awg_mktemp_client fails on a directory it cannot write and names the cause" { _t_unwritable awg_common.sh; }
@test "awg_common_en.sh: awg_mktemp_client fails on a directory it cannot write and names the cause" { _t_unwritable awg_common_en.sh; }
@test "awg_common.sh: awg_copy_inherit copies bytes and time, makes 600, keeps the temp dir clean" { _t_copy awg_common.sh; }
@test "awg_common_en.sh: awg_copy_inherit copies bytes and time, makes 600, keeps the temp dir clean" { _t_copy awg_common_en.sh; }
@test "awg_common.sh: awg_copy_inherit fails on a missing source and leaves no temp file" { _t_copy_missing awg_common.sh; }
@test "awg_common_en.sh: awg_copy_inherit fails on a missing source and leaves no temp file" { _t_copy_missing awg_common_en.sh; }
@test "awg_common.sh: awg_mktemp keeps the ACL mask empty for server and key temp files" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _t_acl_plain awg_common.sh
}
@test "awg_common_en.sh: awg_mktemp keeps the ACL mask empty for server and key temp files" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _t_acl_plain awg_common_en.sh
}
@test "awg_common.sh: awg_mktemp_client takes the mask from the default ACL, none without getfacl" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _t_acl_mask awg_common.sh
}
@test "awg_common_en.sh: awg_mktemp_client takes the mask from the default ACL, none without getfacl" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _t_acl_mask awg_common_en.sh
}
