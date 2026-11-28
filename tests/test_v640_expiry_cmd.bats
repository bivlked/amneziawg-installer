#!/usr/bin/env bats
# issue #250 - `manage expiry <name> [set <dur>|extend <dur>|clear]` changes the
# expiry of an EXISTING client without new keys. Before it the only way to renew
# a subscription was remove + add, which issued a new key pair.
#
# Every case runs the real manage script (RU and EN) end to end in a sandbox:
# the command is mostly argument handling, locking and file state, and a
# function-level stub could not show the envelope or the exit code a bot sees.
# Also covered: the cron path keeps a client whose expiry changed after the cron
# job read it (remove_peer_from_server returns 3 under the config lock), and
# `check --json` carries script_version and common_version.

# shellcheck disable=SC2154  # $stderr is set by bats `run --separate-stderr`

load test_helper

require_jq() { command -v jq &>/dev/null || skip "jq not available"; }

setup_expiry_env() {
    MGMT_DIR=$(mktemp -d)
    mkdir -p "$MGMT_DIR/awg" "$MGMT_DIR/bin"
    printf '#!/bin/bash\nexit 0\n' > "$MGMT_DIR/bin/awg"
    chmod +x "$MGMT_DIR/bin/awg"
    export PATH="$MGMT_DIR/bin:$PATH"
    export EXPIRY_CRON="$MGMT_DIR/awg-expiry.cron"
    cat > "$MGMT_DIR/awg/awgsetup_cfg.init" << 'CONF'
export AWG_PORT=39743
export AWG_TUNNEL_SUBNET='10.9.9.1/24'
export DISABLE_IPV6=1
export ALLOWED_IPS_MODE=1
export ALLOWED_IPS='0.0.0.0/0'
CONF
    cat > "$MGMT_DIR/awg/awg0.conf" << 'CONF'
[Interface]
PrivateKey = TESTKEY
Address = 10.9.9.1/24
ListenPort = 39743

[Peer]
#_Name = alice
PublicKey = PK_alice
AllowedIPs = 10.9.9.2/32
CONF
    E="$MGMT_DIR/awg/expiry"
}

teardown() {
    rm -rf "$TEST_DIR" "${MGMT_DIR:-}"
    unset EXPIRY_CRON
}

manage() {
    local script="$1"; shift
    local lib="awg_common.sh"
    [[ "$script" == *_en.sh ]] && lib="awg_common_en.sh"
    cp "$BATS_TEST_DIRNAME/../$lib" "$MGMT_DIR/awg/awg_common.sh"
    run --separate-stderr bash "$BATS_TEST_DIRNAME/../$script" "$@" \
        --conf-dir="$MGMT_DIR/awg" --server-conf="$MGMT_DIR/awg/awg0.conf"
}

stamp() { cat "$E/alice" 2>/dev/null || echo none; }
put_stamp() { mkdir -p "$E"; printf '%s\n' "$1" > "$E/alice"; }
near() { local d=$(( $1 - $2 )); (( d >= -5 && d <= 5 )); }

each_manage() {
    local seen=0 s
    for s in manage_amneziawg.sh manage_amneziawg_en.sh; do
        setup_expiry_env
        "$1" "$s" || return 1
        rm -rf "$MGMT_DIR"
        seen=$((seen + 1))
    done
    [ "$seen" -eq 2 ]
}

# ---------- set ----------

_set_on_permanent() {
    local now; now=$(date +%s)
    manage "$1" expiry alice set 30d --json
    [ "$status" -eq 0 ] || { echo "$1: rc $status: $stderr"; return 1; }
    near "$(stamp)" $((now + 30 * 86400)) || { echo "$1: stamp $(stamp)"; return 1; }
    [ "$(echo "$output" | jq -r '.command, .ok, .action, .previous, .changed' | tr '\n' ' ')" = "expiry true set null true " ] \
        || { echo "$1: json $output"; return 1; }
    [ "$(echo "$output" | jq -r .expires_at)" = "$(stamp)" ] || { echo "$1: expires_at"; return 1; }
    grep -q check_expired_clients "$EXPIRY_CRON" || { echo "$1: cron not installed"; return 1; }
    [ "$(stat -c %a "$E/alice")" = 600 ] || { echo "$1: mode $(stat -c %a "$E/alice")"; return 1; }
}
@test "expiry set: a permanent client gets an expiry from now, cron installed, mode 600 (RU+EN)" {
    require_jq; each_manage _set_on_permanent
}

_set_over_unreadable() {
    put_stamp 01750000000
    manage "$1" expiry alice set 1d --json
    [ "$status" -eq 0 ] || { echo "$1: rc $status: $stderr"; return 1; }
    [[ "$(stamp)" =~ ^[1-9][0-9]{9}$ ]] || { echo "$1: stamp $(stamp)"; return 1; }
    [ "$(echo "$output" | jq -r .previous)" = null ] || { echo "$1: previous $output"; return 1; }
}
@test "expiry set: replaces an unreadable stamp (RU+EN)" {
    require_jq; each_manage _set_over_unreadable
}

# ---------- extend ----------

_extend_active() {
    local base=$(( $(date +%s) + 86400 ))
    put_stamp "$base"
    manage "$1" expiry alice extend 7d --json
    [ "$status" -eq 0 ] || { echo "$1: rc $status: $stderr"; return 1; }
    [ "$(stamp)" = $((base + 7 * 86400)) ] || { echo "$1: stamp $(stamp) want $((base + 7 * 86400))"; return 1; }
    [ "$(echo "$output" | jq -r .previous)" = "$base" ] || { echo "$1: previous $output"; return 1; }
}
@test "expiry extend: adds to the current expiry, previous in the envelope (RU+EN)" {
    require_jq; each_manage _extend_active
}

_extend_expired() {
    local now; now=$(date +%s)
    put_stamp $((now - 3600))
    manage "$1" expiry alice extend 7d
    [ "$status" -eq 0 ] || { echo "$1: rc $status: $stderr"; return 1; }
    near "$(stamp)" $((now + 7 * 86400)) || { echo "$1: stamp $(stamp)"; return 1; }
}
@test "expiry extend: an expired client not yet removed is extended from now (RU+EN)" {
    each_manage _extend_expired
}

_extend_refused() {
    manage "$1" expiry alice extend 7d --json
    [ "$status" -eq 1 ] || { echo "$1: permanent rc $status"; return 1; }
    [ "$(stamp)" = none ] || { echo "$1: stamp created $(stamp)"; return 1; }
    [ "$(echo "$output" | jq -r .ok)" = false ] || { echo "$1: envelope $output"; return 1; }
    [[ "$(echo "$output" | jq -r .error)" == *"use set"* ]] || { echo "$1: error $output"; return 1; }
    put_stamp 01750000000
    manage "$1" expiry alice extend 7d
    [ "$status" -eq 1 ] || { echo "$1: unreadable rc $status"; return 1; }
    [ "$(stamp)" = 01750000000 ] || { echo "$1: unreadable stamp changed to $(stamp)"; return 1; }
}
@test "expiry extend: refused for a permanent client and for an unreadable stamp (RU+EN)" {
    require_jq; each_manage _extend_refused
}

_extend_overflow() {
    put_stamp $(( $(date +%s) + 60 ))
    manage "$1" expiry alice extend 999999999999w --json
    [ "$status" -eq 1 ] || { echo "$1: rc $status"; return 1; }
    [ "$(echo "$output" | jq -r .error)" = "duration too long" ] || { echo "$1: $output"; return 1; }
    [[ "$(stamp)" =~ ^[1-9][0-9]{9}$ ]] || { echo "$1: stamp $(stamp)"; return 1; }
}
@test "expiry extend: a stamp longer than 15 digits is refused (RU+EN)" {
    require_jq; each_manage _extend_overflow
}

# ---------- clear ----------

_clear() {
    put_stamp $(( $(date +%s) + 600 ))
    manage "$1" expiry alice set 1d
    [ -f "$EXPIRY_CRON" ] || { echo "$1: no cron after set"; return 1; }
    manage "$1" expiry alice clear --json
    [ "$status" -eq 0 ] || { echo "$1: rc $status: $stderr"; return 1; }
    [ "$(stamp)" = none ] || { echo "$1: stamp left $(stamp)"; return 1; }
    [ ! -e "$EXPIRY_CRON" ] || { echo "$1: cron left with no stamps"; return 1; }
    [ "$(echo "$output" | jq -r '.expires_at, .changed' | tr '\n' ' ')" = "null true " ] || { echo "$1: $output"; return 1; }
    manage "$1" expiry alice clear --json
    [ "$status" -eq 0 ] || { echo "$1: second clear rc $status"; return 1; }
    [ "$(echo "$output" | jq -r .changed)" = false ] || { echo "$1: second clear $output"; return 1; }
}
@test "expiry clear: removes the stamp and the last cron job, a repeat is a no-op (RU+EN)" {
    require_jq; each_manage _clear
}

# ---------- show ----------

_show() {
    manage "$1" expiry alice --json
    [ "$status" -eq 0 ] || { echo "$1: rc $status"; return 1; }
    [ "$(echo "$output" | jq -r '.action, .expires_at, .expires_at_error, .changed' | tr '\n' ' ')" = "show null null false " ] \
        || { echo "$1: permanent $output"; return 1; }
    put_stamp 1900000000
    manage "$1" expiry alice --json
    [ "$(echo "$output" | jq -r .expires_at)" = 1900000000 ] || { echo "$1: $output"; return 1; }
    put_stamp 01750000000
    manage "$1" expiry alice --json
    [ "$status" -eq 0 ] || { echo "$1: unreadable rc $status"; return 1; }
    [ "$(echo "$output" | jq -r '.expires_at, .expires_at_error' | tr '\n' ' ')" = "null unreadable " ] \
        || { echo "$1: unreadable $output"; return 1; }
    [ "$(stamp)" = 01750000000 ] || { echo "$1: show changed the stamp"; return 1; }
}
@test "expiry show: permanent, set and unreadable, nothing changes (RU+EN)" {
    require_jq; each_manage _show
}

# ---------- refusals ----------

_refusals() {
    local c a want
    # each refusal names its own reason: a bare rc 1 is also what an unknown
    # command gives, so it would not tell the branch apart
    for c in "bob set 1d|client not found" "alice set 30x|invalid duration" "alice set|duration required"         "alice bump 1d|unknown expiry action" "alice clear 1d|unexpected argument"         "alice set 1d extra|too many expiry arguments" "|client name required"; do
        a="${c%%|*}" want="${c#*|}"
        # shellcheck disable=SC2086  # the case list is split on purpose
        manage "$1" expiry $a --json
        [ "$status" -eq 1 ] || { echo "$1: '$a' rc $status"; return 1; }
        [ "$(echo "$output" | jq -r .ok)" = false ] || { echo "$1: '$a' envelope $output"; return 1; }
        [ "$(echo "$output" | jq -r .error)" = "$want" ] || { echo "$1: '$a' error $output, want $want"; return 1; }
        [ "$(stamp)" = none ] || { echo "$1: '$a' left stamp $(stamp)"; return 1; }
        [ ! -e "$E/bob" ] || { echo "$1: '$a' stamp for an unknown client"; return 1; }
    done
    manage "$1" expiry alice --expires=30d --json
    [ "$status" -eq 1 ] || { echo "$1: --expires rc $status"; return 1; }
    [ "$(echo "$output" | jq -r .error)" = "--expires works only with add" ] || { echo "$1: --expires $output"; return 1; }
}
@test "expiry: unknown client, bad or missing duration, unknown action, extra args, --expires refused (RU+EN)" {
    require_jq; each_manage _refusals
}

# ---------- the cron path ----------

_alice_peer() {
    create_server_config
    printf '
[Peer]
#_Name = alice
PublicKey = PK_alice
AllowedIPs = 10.9.9.2/32
' >> "$SERVER_CONF_FILE"
}

# run a library case against the RU and the EN library in turn
each_lib() {
    local seen=0 lib
    for lib in awg_common.sh awg_common_en.sh; do
        rm -rf "$EXPIRY_DIR" "$TEST_DIR/apply"; mkdir -p "$EXPIRY_DIR"
        # shellcheck source=/dev/null
        source "$BATS_TEST_DIRNAME/../$lib"
        apply_config() { echo applied >> "$TEST_DIR/apply"; }
        "$1" "$lib" || return 1
        seen=$((seen + 1))
    done
    [ "$seen" -eq 2 ]
}

_stamp_guard() {
    _alice_peer
    printf '%s
' 2000000000 > "$EXPIRY_DIR/alice"
    local rc=0
    remove_peer_from_server alice "" 1700000000 || rc=$?
    [ "$rc" -eq 3 ] || { echo "$1: changed stamp rc $rc"; return 1; }
    grep -qxF "#_Name = alice" "$SERVER_CONF_FILE" || { echo "$1: peer removed"; return 1; }
    remove_peer_from_server alice "" 2000000000 || { echo "$1: same stamp refused"; return 1; }
    ! grep -qxF "#_Name = alice" "$SERVER_CONF_FILE" || { echo "$1: peer kept"; return 1; }
}
@test "remove_peer_from_server: a changed expiry stamp keeps the peer, code 3 (RU+EN)" {
    each_lib _stamp_guard
}

_extended_meanwhile() {
    _alice_peer
    printf '%s
' $(( $(date +%s) - 60 )) > "$EXPIRY_DIR/alice"
    # the extension lands between the cron read and the removal under the lock
    eval "_orig_$(declare -f remove_peer_from_server)"
    remove_peer_from_server() { printf '%s
' 2000000000 > "$EXPIRY_DIR/alice"; _orig_remove_peer_from_server "$@"; }
    check_expired_clients || { echo "$1: rc $?"; return 1; }
    grep -qxF "#_Name = alice" "$SERVER_CONF_FILE" || { echo "$1: client removed"; return 1; }
    [ "$(cat "$EXPIRY_DIR/alice")" = 2000000000 ] || { echo "$1: stamp lost"; return 1; }
    [ ! -e "$TEST_DIR/apply" ] || { echo "$1: applied"; return 1; }
}
@test "check_expired_clients: a stamp extended after the read keeps the client (RU+EN)" {
    each_lib _extended_meanwhile
}

_unchanged_removed() {
    _alice_peer
    printf '%s
' $(( $(date +%s) - 60 )) > "$EXPIRY_DIR/alice"
    check_expired_clients || { echo "$1: rc $?"; return 1; }
    ! grep -qxF "#_Name = alice" "$SERVER_CONF_FILE" || { echo "$1: client kept"; return 1; }
    [ ! -e "$EXPIRY_DIR/alice" ] || { echo "$1: stamp kept"; return 1; }
    [ -e "$TEST_DIR/apply" ] || { echo "$1: not applied"; return 1; }
}
@test "check_expired_clients: an unchanged expired stamp still removes the client (RU+EN)" {
    each_lib _unchanged_removed
}

# ---------- check --json versions ----------

_check_versions() {
    manage "$1" check --json
    local want; want=$(sed -n 's/^SCRIPT_VERSION="\(.*\)"$/\1/p' "$BATS_TEST_DIRNAME/../$1")
    [ -n "$want" ] || { echo "$1: no SCRIPT_VERSION"; return 1; }
    [ "$(echo "$output" | jq -r .script_version)" = "$want" ] || { echo "$1: script_version in $output"; return 1; }
    [ "$(echo "$output" | jq -r .common_version)" = "$want" ] || { echo "$1: common_version in $output"; return 1; }
}
@test "check --json: script_version and common_version (RU+EN)" {
    require_jq; each_manage _check_versions
}
