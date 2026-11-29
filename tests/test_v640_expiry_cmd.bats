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
    # awg: keys for add, success for everything else
    cat > "$MGMT_DIR/bin/awg" << 'STUB'
#!/bin/bash
case "$1" in
    genkey|genpsk) echo "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" ;;
    pubkey) cat >/dev/null; echo "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=" ;;
    *) exit 0 ;;
esac
STUB
    # curl: no network
    printf '#!/bin/bash\nexit 7\n' > "$MGMT_DIR/bin/curl"
    # flock: the real one, or a timeout when STUB_FLOCK_FAIL is set
    printf '#!/bin/bash\n[[ -n "${STUB_FLOCK_FAIL:-}" ]] && exit 1\nexec %s "$@"\n' "$(command -v flock)" > "$MGMT_DIR/bin/flock"
    chmod +x "$MGMT_DIR/bin/"*
    export PATH="$MGMT_DIR/bin:$PATH"
    export EXPIRY_CRON="$MGMT_DIR/awg-expiry.cron"
    export AWG_SKIP_APPLY=1
    cat > "$MGMT_DIR/awg/awgsetup_cfg.init" << 'CONF'
export AWG_PORT=39743
export AWG_TUNNEL_SUBNET='10.9.9.1/24'
export DISABLE_IPV6=1
export ALLOWED_IPS_MODE=1
export ALLOWED_IPS='0.0.0.0/0'
export AWG_ENDPOINT='203.0.113.1'
export AWG_Jc=6
export AWG_Jmin=55
export AWG_Jmax=380
export AWG_S1=72
export AWG_S2=56
export AWG_S3=32
export AWG_S4=16
export AWG_H1='100000-800000'
export AWG_H2='1000000-8000000'
export AWG_H3='10000000-80000000'
export AWG_H4='100000000-800000000'
export AWG_APPLY_MODE='syncconf'
CONF
    cat > "$MGMT_DIR/awg/awg0.conf" << 'CONF'
[Interface]
PrivateKey = TESTKEY
Address = 10.9.9.1/24
MTU = 1280
ListenPort = 39743
Jc = 6
Jmin = 55
Jmax = 380
S1 = 72
S2 = 56
S3 = 32
S4 = 16
H1 = 100000-800000
H2 = 1000000-8000000
H3 = 10000000-80000000
H4 = 100000000-800000000

[Peer]
#_Name = alice
PublicKey = PK_alice
AllowedIPs = 10.9.9.2/32
CONF
    E="$MGMT_DIR/awg/expiry"
}

teardown() {
    rm -rf "$TEST_DIR" "${MGMT_DIR:-}"
    unset EXPIRY_CRON AWG_SKIP_APPLY STUB_FLOCK_FAIL LIB_COMMON_VER LIB_APPEND
}

# LIB_COMMON_VER replaces AWG_COMMON_VERSION in the library copy; LIB_APPEND is
# bash appended to it (a hook into a library function).
manage() {
    local script="$1"; shift
    local lib="awg_common.sh"
    [[ "$script" == *_en.sh ]] && lib="awg_common_en.sh"
    cp "$BATS_TEST_DIRNAME/../$lib" "$MGMT_DIR/awg/awg_common.sh"
    if [[ -n "${LIB_COMMON_VER:-}" ]]; then
        sed -i "s/^AWG_COMMON_VERSION=\".*\"/AWG_COMMON_VERSION=\"$LIB_COMMON_VER\"/" "$MGMT_DIR/awg/awg_common.sh"
    fi
    [[ -n "${LIB_APPEND:-}" ]] && printf '%s\n' "$LIB_APPEND" >> "$MGMT_DIR/awg/awg_common.sh"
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
    # record where temp files are made: never in expiry/, which the cron job walks
    LIB_APPEND='eval "_orig_$(declare -f awg_mktemp)"
awg_mktemp() { printf "%s\n" "${1:-}" >> "$AWG_DIR/.mktemp_dirs"; _orig_awg_mktemp "$@"; }' \
        manage "$1" expiry alice set 30d --json
    [ "$status" -eq 0 ] || { echo "$1: rc $status: $stderr"; return 1; }
    grep -qxF "$MGMT_DIR/awg" "$MGMT_DIR/awg/.mktemp_dirs" || { echo "$1: temp dirs $(cat "$MGMT_DIR/awg/.mktemp_dirs")"; return 1; }
    ! grep -qxF "$E" "$MGMT_DIR/awg/.mktemp_dirs" || { echo "$1: a temp file in expiry/"; return 1; }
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

_bad_numbers() {
    local base=$(( $(date +%s) + 60 )) d
    put_stamp "$base"
    # 010d was read as octal (8 days), 213503982334602d wrapped to about 17
    # hours, 5124095576030431h to a time in the past; 0d expired at once
    for d in 010d 0d 1000000d 213503982334602d 5124095576030431h 999999999999w; do
        manage "$1" expiry alice extend "$d" --json
        [ "$status" -eq 1 ] || { echo "$1: $d rc $status"; return 1; }
        [ "$(echo "$output" | jq -r .error)" = "invalid duration" ] || { echo "$1: $d $output"; return 1; }
        [ "$(stamp)" = "$base" ] || { echo "$1: $d changed the stamp to $(stamp)"; return 1; }
    done
    manage "$1" expiry alice extend 999999h --json
    [ "$status" -eq 0 ] || { echo "$1: 999999h rc $status"; return 1; }
    [ "$(stamp)" = $((base + 999999 * 3600)) ] || { echo "$1: 999999h stamp $(stamp)"; return 1; }
    # extend from the longest stamp readers accept would give 16 digits
    put_stamp 999999999999999
    manage "$1" expiry alice extend 1h --json
    [ "$status" -eq 1 ] || { echo "$1: 16 digits rc $status"; return 1; }
    [ "$(echo "$output" | jq -r .error)" = "expiry too long" ] || { echo "$1: 16 digits $output"; return 1; }
    [ "$(stamp)" = 999999999999999 ] || { echo "$1: 16 digits changed the stamp to $(stamp)"; return 1; }
}
@test "expiry: a leading zero, zero, more than six digits are refused, 999999h is exact (RU+EN)" {
    require_jq; each_manage _bad_numbers
}

_stamp_is_dir() {
    mkdir -p "$E/alice"
    manage "$1" expiry alice set 30d --json
    [ "$status" -eq 1 ] || { echo "$1: set rc $status"; return 1; }
    [ "$(echo "$output" | jq -r .error)" = "expiry stamp is a directory" ] || { echo "$1: set $output"; return 1; }
    [ -z "$(ls -A "$E/alice")" ] || { echo "$1: a file went into the directory: $(ls -A "$E/alice")"; return 1; }
    ! ls "$MGMT_DIR/awg"/tmp.* >/dev/null 2>&1 || { echo "$1: temp file left"; return 1; }
    manage "$1" expiry alice clear --json
    [ "$status" -eq 1 ] || { echo "$1: clear rc $status"; return 1; }
    [ "$(echo "$output" | jq -r .error)" = "cannot remove expiry" ] || { echo "$1: clear $output"; return 1; }
}
@test "expiry: a directory in place of the stamp is refused loudly by set and clear (RU+EN)" {
    require_jq; each_manage _stamp_is_dir
}

_write_failures() {
    # expiry/ is a regular file: the stamp cannot be written
    printf 'x\n' > "$E"
    manage "$1" expiry alice set 1d --json
    [ "$status" -eq 1 ] || { echo "$1: write rc $status"; return 1; }
    [ "$(echo "$output" | jq -r .error)" = "cannot write expiry" ] || { echo "$1: write $output"; return 1; }
    rm -f "$E"
    # the cron directory is a regular file: the stamp is written, the cron job is not
    printf 'x\n' > "$MGMT_DIR/notadir"
    EXPIRY_CRON="$MGMT_DIR/notadir/awg-expiry" manage "$1" expiry alice set 1d --json
    [ "$status" -eq 1 ] || { echo "$1: cron rc $status"; return 1; }
    [ "$(echo "$output" | jq -r .error)" = "expiry written, cron not installed" ] || { echo "$1: cron $output"; return 1; }
    [[ "$(stamp)" =~ ^[1-9][0-9]{9}$ ]] || { echo "$1: no stamp after the cron failure"; return 1; }
    [[ "$stderr" == *EXPIRY_CRON* || "$stderr" == *notadir* ]] || { echo "$1: the message does not name the cron path: $stderr"; return 1; }
}
@test "expiry: a failed stamp write and a failed cron install are reported as such (RU+EN)" {
    require_jq; each_manage _write_failures
}

_lock_and_conf() {
    STUB_FLOCK_FAIL=1 manage "$1" expiry alice set 1d --json
    [ "$status" -eq 1 ] || { echo "$1: lock rc $status"; return 1; }
    [ "$(echo "$output" | jq -r .error)" = "config lock timeout" ] || { echo "$1: lock $output"; return 1; }
    [ "$(stamp)" = none ] || { echo "$1: stamp written without the lock"; return 1; }
    if (( EUID != 0 )); then
        chmod 000 "$MGMT_DIR/awg/awg0.conf"
        manage "$1" expiry alice set 1d --json
        chmod 600 "$MGMT_DIR/awg/awg0.conf"
        [ "$status" -eq 1 ] || { echo "$1: conf rc $status"; return 1; }
        [ "$(echo "$output" | jq -r .error)" = "server config unreadable" ] || { echo "$1: conf $output"; return 1; }
    fi
}
@test "expiry: a lock timeout and an unreadable server config are named (RU+EN)" {
    require_jq; each_manage _lock_and_conf
}

_add_keeps_concurrent_expiry() {
    # expiry set lands between generate_client and the stamp write of add
    LIB_APPEND='eval "_orig_$(declare -f generate_client)"
generate_client() { _orig_generate_client "$@" || return; mkdir -p "$EXPIRY_DIR"; printf "%s\n" 1900000000 > "$EXPIRY_DIR/$1"; }' \
        manage "$1" add bob --expires=1h --json --yes
    [ "$status" -eq 0 ] || { echo "$1: add rc $status: $stderr"; return 1; }
    [ "$(cat "$E/bob")" = 1900000000 ] || { echo "$1: add overwrote the expiry: $(cat "$E/bob")"; return 1; }
    [ "$(echo "$output" | jq -r '.results[0].expires_at')" = 1900000000 ] || { echo "$1: $output"; return 1; }
    manage "$1" add carol --expires=1h --json --yes
    [ "$status" -eq 0 ] || { echo "$1: plain add rc $status"; return 1; }
    near "$(cat "$E/carol")" $(( $(date +%s) + 3600 )) || { echo "$1: plain add stamp $(cat "$E/carol")"; return 1; }
    [ -s "$EXPIRY_CRON" ] || { echo "$1: no cron after add"; return 1; }
}
@test "add --expires: keeps an expiry set by another command meanwhile, works as before otherwise (RU+EN)" {
    require_jq; each_manage _add_keeps_concurrent_expiry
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
        # the messages are part of the contract here: rc 3 is logged as info,
        # a failure as a warning
        rm -f "$TEST_DIR/log" "$TEST_DIR/warn"
        log() { printf '%s\n' "$*" >> "$TEST_DIR/log"; }
        log_warn() { printf '%s\n' "$*" >> "$TEST_DIR/warn"; }
        log_error() { printf '%s\n' "$*" >> "$TEST_DIR/warn"; }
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
    # a stamp that exists but cannot be read is a failure, not "changed"
    rm -f "$EXPIRY_DIR/alice"; mkdir "$EXPIRY_DIR/alice"
    rc=0; remove_peer_from_server alice "" 2000000000 || rc=$?
    [ "$rc" -eq 1 ] || { echo "$1: unreadable stamp rc $rc"; return 1; }
    grep -qxF "#_Name = alice" "$SERVER_CONF_FILE" || { echo "$1: peer removed on an unreadable stamp"; return 1; }
    rmdir "$EXPIRY_DIR/alice"
    # a cleared stamp is "changed"
    rc=0; remove_peer_from_server alice "" 2000000000 || rc=$?
    [ "$rc" -eq 3 ] || { echo "$1: cleared stamp rc $rc"; return 1; }
    printf '%s\n' 2000000000 > "$EXPIRY_DIR/alice"
    remove_peer_from_server alice "" 2000000000 || { echo "$1: same stamp refused"; return 1; }
    ! grep -qxF "#_Name = alice" "$SERVER_CONF_FILE" || { echo "$1: peer kept"; return 1; }
}
@test "remove_peer_from_server: a changed or cleared stamp keeps the peer (3), an unreadable one fails (1) (RU+EN)" {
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
    grep -qE "изменён после проверки|changed after the check" "$TEST_DIR/log" || { echo "$1: no info line: $(cat "$TEST_DIR/log")"; return 1; }
    [ ! -s "$TEST_DIR/warn" ] || { echo "$1: warned: $(cat "$TEST_DIR/warn")"; return 1; }
}
@test "check_expired_clients: a stamp extended after the read keeps the client (RU+EN)" {
    each_lib _extended_meanwhile
}

_restored_meanwhile() {
    _alice_peer
    printf 'conf\n' > "$AWG_DIR/alice.conf"
    printf '%s\n' $(( $(date +%s) - 60 )) > "$EXPIRY_DIR/alice"
    # the peer goes, then restore brings the client back and expiry extends it,
    # all before the cron job cleans up
    eval "_orig_$(declare -f remove_peer_from_server)"
    remove_peer_from_server() {
        _orig_remove_peer_from_server "$@" || return
        printf '\n[Peer]\n#_Name = alice\nPublicKey = PK_alice\nAllowedIPs = 10.9.9.2/32\n' >> "$SERVER_CONF_FILE"
        printf 'restored\n' > "$AWG_DIR/alice.conf"
        printf '%s\n' 2000000000 > "$EXPIRY_DIR/alice"
    }
    check_expired_clients || { echo "$1: rc $?"; return 1; }
    [ "$(cat "$AWG_DIR/alice.conf" 2>/dev/null)" = restored ] || { echo "$1: restored conf wiped"; return 1; }
    [ "$(cat "$EXPIRY_DIR/alice" 2>/dev/null)" = 2000000000 ] || { echo "$1: restored expiry wiped"; return 1; }
}
@test "check_expired_clients: a client restored before the cleanup keeps its files and expiry (RU+EN)" {
    each_lib _restored_meanwhile
}

_conf_unreadable_at_cleanup() {
    _alice_peer
    printf 'conf\n' > "$AWG_DIR/alice.conf"
    printf '%s\n' $(( $(date +%s) - 60 )) > "$EXPIRY_DIR/alice"
    # the peer goes, then the second read of the config fails (grep status 2)
    eval "_orig_$(declare -f remove_peer_from_server)"
    remove_peer_from_server() { _orig_remove_peer_from_server "$@" || return; grep() { return 2; }; }
    check_expired_clients; local rc=$?
    unset -f grep
    [ "$rc" -eq 0 ] || { echo "$1: rc $rc"; return 1; }
    [ -e "$AWG_DIR/alice.conf" ] || { echo "$1: files wiped on a read error"; return 1; }
    [ -e "$EXPIRY_DIR/alice" ] || { echo "$1: stamp wiped on a read error"; return 1; }
    [ -s "$TEST_DIR/warn" ] || { echo "$1: no warning"; return 1; }
}
@test "check_expired_clients: a config read error at the cleanup keeps files and expiry (RU+EN)" {
    each_lib _conf_unreadable_at_cleanup
}

_rce_lock_busy() {
    printf '%s\n' 1900000000 > "$EXPIRY_DIR/alice"
    printf 'cron\n' > "$EXPIRY_CRON"
    # the lock is busy: the stamp goes, the cron job stays
    flock() { return 1; }
    remove_client_expiry alice || { echo "$1: rc $?"; return 1; }
    unset -f flock
    [ ! -e "$EXPIRY_DIR/alice" ] || { echo "$1: stamp kept"; return 1; }
    [ -e "$EXPIRY_CRON" ] || { echo "$1: cron removed without the lock"; return 1; }
    [ -s "$TEST_DIR/warn" ] || { echo "$1: no warning"; return 1; }
    # the lock file cannot be opened: the same, the cron job stays
    rm -f "$TEST_DIR/warn"
    printf '%s\n' 1900000000 > "$EXPIRY_DIR/alice"
    rm -f "$AWG_DIR/.awg_config.lock"; mkdir "$AWG_DIR/.awg_config.lock"
    remove_client_expiry alice 2>/dev/null || { echo "$1: open failure rc $?"; return 1; }
    rmdir "$AWG_DIR/.awg_config.lock"
    [ ! -e "$EXPIRY_DIR/alice" ] || { echo "$1: open failure kept the stamp"; return 1; }
    [ -e "$EXPIRY_CRON" ] || { echo "$1: cron removed when the lock file could not be opened"; return 1; }
    [ -s "$TEST_DIR/warn" ] || { echo "$1: no warning on open failure"; return 1; }
    # with the lock the last stamp takes the cron job with it
    printf '%s\n' 1900000000 > "$EXPIRY_DIR/alice"
    remove_client_expiry alice || { echo "$1: rc $?"; return 1; }
    [ ! -e "$EXPIRY_CRON" ] || { echo "$1: cron kept with no stamps"; return 1; }
}
@test "remove_client_expiry: drops the cron job only under the config lock (RU+EN)" {
    each_lib _rce_lock_busy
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
    local want; want=$(sed -n 's/^SCRIPT_VERSION="\(.*\)"$/\1/p' "$BATS_TEST_DIRNAME/../$1")
    [ -n "$want" ] || { echo "$1: no SCRIPT_VERSION"; return 1; }
    # the library reports its own version: same X.Y series, another patch
    LIB_COMMON_VER="${want%.*}.99" manage "$1" check --json
    [ "$(echo "$output" | jq -r .script_version)" = "$want" ] || { echo "$1: script_version in $output"; return 1; }
    [ "$(echo "$output" | jq -r .common_version)" = "${want%.*}.99" ] || { echo "$1: common_version in $output"; return 1; }
}
@test "check --json: script_version and common_version (RU+EN)" {
    require_jq; each_manage _check_versions
}
