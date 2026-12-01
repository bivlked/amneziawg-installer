#!/usr/bin/env bats
# secure_files (#437): the installer step that tightens modes on a re-run or a
# resumed install. Without an ACL it still sets 700 on the working directory
# and 600 on client files and keys. With a POSIX ACL on the working directory
# or a client file it takes away the rights of others only and leaves the
# group bits alone: on a file with an ACL those bits are the mask, and a chmod
# to 700 or 600 would silently switch off every named entry (a bot user given
# read access). Keys stay 600 in any case: a private key is not shared.

load test_helper

bats_require_minimum_version 1.5.0

setup() {
    T=$(mktemp -d)
    A="$T/awg"
    mkdir -p "$A/keys" "$T/etc/amnezia/amneziawg"
}

teardown() {
    rm -rf "$T"
}

_acl_ok() {
    command -v setfacl > /dev/null && command -v getfacl > /dev/null || return 1
    : > "$T/acl-probe" && setfacl -m u:65534:r "$T/acl-probe" 2> /dev/null
}

# run_secure <installer> : secure_files of that installer on the sandbox; the
# literal /etc/amnezia paths are pointed into the sandbox
run_secure() {
    local f="$BATS_TEST_DIRNAME/../$1"
    sed -n '/^secure_files() {/,/^}/p' "$f" | sed "s#/etc/amnezia#$T/etc/amnezia#g" > "$T/fn.sh"
    [ -s "$T/fn.sh" ] || { echo "secure_files not found in $1"; return 1; }
    {
        printf 'AWG_DIR=%q; KEYS_DIR=%q; CONFIG_FILE=%q\n' "$A" "$A/keys" "$A/awgsetup_cfg.init"
        printf 'log() { :; }; log_warn() { :; }; log_debug() { :; }\n'
        printf 'source %q\nsecure_files\n' "$T/fn.sh"
    } > "$T/run.sh"
    run timeout 30 bash "$T/run.sh"
}

_files() {
    local f
    for f in c1.conf c1.png c1.vpnuri c1.vpnuri.png keys/c1.private awgsetup_cfg.init; do
        printf 'x\n' > "$A/$f"
    done
}

_mode() { stat -c %a "$1"; }

_acl_in_force() {
    local acl
    acl=$(getfacl -n "$1" 2> /dev/null)
    [[ "$acl" == *"user:65534:r"* ]] || { echo "$1: $acl" >&2; return 1; }
    [[ "$acl" != *"#effective:---"* ]] || { echo "$1 masked: $acl" >&2; return 1; }
    [[ "$acl" == *"other::---"* ]] || { echo "$1 others: $acl" >&2; return 1; }
}

_no_acl_case() {
    local f
    umask 022
    chmod 755 "$A"
    _files
    chmod 644 "$A"/c1.* "$A/keys/c1.private"
    run_secure "$1"
    [ "$status" -eq 0 ]
    [ "$(_mode "$A")" = 700 ]
    [ "$(_mode "$A/keys")" = 700 ]
    for f in c1.conf c1.png c1.vpnuri c1.vpnuri.png keys/c1.private awgsetup_cfg.init; do
        [ "$(_mode "$A/$f")" = 600 ] || { echo "$f $(_mode "$A/$f")" >&2; return 1; }
    done
}

_acl_case() {
    local f
    umask 022
    setfacl -m u:65534:rx "$A"
    setfacl -d -m u:65534:rx "$A"
    _files
    chmod o+r "$A/c1.conf"
    run_secure "$1"
    [ "$status" -eq 0 ]
    _acl_in_force "$A"
    for f in c1.conf c1.png c1.vpnuri c1.vpnuri.png; do
        _acl_in_force "$A/$f"
    done
    # the owner keeps read and write
    [[ "$(_mode "$A/c1.conf")" == 6?0 ]] || { echo "c1.conf $(_mode "$A/c1.conf")" >&2; return 1; }
    # a private key stays closed to the named user
    [ "$(_mode "$A/keys/c1.private")" = 600 ]
}

# the directory has an ACL, one client file does not: that file gets 600; a key
# that inherited the entry keeps it written down but switched off
_acl_mixed_case() {
    local acl
    umask 022
    setfacl -m u:65534:rx "$A" "$A/keys"
    setfacl -d -m u:65534:rx "$A" "$A/keys"
    _files
    setfacl -b "$A/c1.png"
    chmod 644 "$A/c1.png"
    run_secure "$1"
    [ "$status" -eq 0 ]
    _acl_in_force "$A"
    _acl_in_force "$A/c1.conf"
    [ "$(_mode "$A/c1.png")" = 600 ]
    acl=$(getfacl -n "$A/keys/c1.private" 2> /dev/null)
    [[ "$acl" == *"user:65534:r-x"*"#effective:---"* ]] || { echo "key: $acl" >&2; return 1; }
    [ "$(_mode "$A/keys/c1.private")" = 600 ]
}

@test "install_amneziawg.sh: secure_files without an ACL sets 700 and 600" {
    _no_acl_case install_amneziawg.sh
}

@test "install_amneziawg_en.sh: secure_files without an ACL sets 700 and 600" {
    _no_acl_case install_amneziawg_en.sh
}

@test "install_amneziawg.sh: secure_files keeps an ACL on the working directory and client files in force" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _acl_case install_amneziawg.sh
}

@test "install_amneziawg_en.sh: secure_files keeps an ACL on the working directory and client files in force" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _acl_case install_amneziawg_en.sh
}

@test "install_amneziawg.sh: secure_files gives 600 to a file without an ACL next to ones with it, and keeps keys closed" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _acl_mixed_case install_amneziawg.sh
}

@test "install_amneziawg_en.sh: secure_files gives 600 to a file without an ACL next to ones with it, and keeps keys closed" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _acl_mixed_case install_amneziawg_en.sh
}
