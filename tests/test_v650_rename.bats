#!/usr/bin/env bats
# D#247 - `manage rename <old> <new> [--json]` renames a client without new keys.
# The name lives only on the server: in the "#_Name" marker of awg0.conf and in
# the file names of the client's artifacts. The client config, both QR codes and
# the vpn:// link do not carry it, so they move as they are and the tunnel is
# not touched.
#
# Every case runs the real manage script (RU and EN) end to end in a sandbox,
# like test_v640_expiry_cmd.bats: the command is locking, file moves and a
# rollback, and only a whole run shows the envelope and the exit code a bot sees.

# shellcheck disable=SC2154  # $stderr is set by bats `run --separate-stderr`

load test_helper

require_jq() { command -v jq &>/dev/null || skip "jq not available"; }

setup_rename_env() {
    MGMT_DIR=$(mktemp -d)
    mkdir -p "$MGMT_DIR/awg/keys" "$MGMT_DIR/awg/expiry" "$MGMT_DIR/bin"
    # awg: records its calls; rename must not apply anything to the interface
    cat > "$MGMT_DIR/bin/awg" << STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$MGMT_DIR/awg.calls"
case "\$1" in
    genkey|genpsk) echo "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" ;;
    pubkey) cat >/dev/null; echo "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=" ;;
    *) exit 0 ;;
esac
STUB
    printf '#!/bin/bash\nexit 7\n' > "$MGMT_DIR/bin/curl"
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

[Peer]
#_Name = carol
PublicKey = PK_carol
AllowedIPs = 10.9.9.3/32
CONF
    A="$MGMT_DIR/awg"
    E="$A/expiry"
    K="$A/keys"
}

# The full set of alice's artifacts, each with distinct content.
make_alice_full() {
    printf '[Interface]\nPrivateKey = CLIENT_PRIV\nAddress = 10.9.9.2/32\n' > "$A/alice.conf"
    printf 'png-alice' > "$A/alice.png"
    printf 'vpn://alice-link\n' > "$A/alice.vpnuri"
    printf 'png-vpnuri-alice' > "$A/alice.vpnuri.png"
    printf 'old copy\n' > "$A/alice.conf.bak-2026-11-30_10-00-00"
    printf 'CLIENT_PRIV\n' > "$K/alice.private"
    printf 'PK_alice\n' > "$K/alice.public"
    printf '%s\n' "$(( $(date +%s) + 86400 ))" > "$E/alice"
    printf '#!/bin/sh\n' > "$EXPIRY_CRON"
}

teardown() {
    rm -rf "$TEST_DIR" "${MGMT_DIR:-}"
    unset EXPIRY_CRON AWG_SKIP_APPLY STUB_FLOCK_FAIL LIB_APPEND
}

# LIB_APPEND is bash appended to the library copy (a hook into the run).
manage() {
    local script="$1"; shift
    local lib="awg_common.sh"
    [[ "$script" == *_en.sh ]] && lib="awg_common_en.sh"
    cp "$BATS_TEST_DIRNAME/../$lib" "$MGMT_DIR/awg/awg_common.sh"
    [[ -n "${LIB_APPEND:-}" ]] && printf '%s\n' "$LIB_APPEND" >> "$MGMT_DIR/awg/awg_common.sh"
    run --separate-stderr bash "$BATS_TEST_DIRNAME/../$script" "$@" \
        --conf-dir="$MGMT_DIR/awg" --server-conf="$MGMT_DIR/awg/awg0.conf"
}

# Fingerprint of everything rename may touch: names, contents and the marker
# file. Equal before and after = nothing changed.
state() {
    # the log and the lock file change on every run, whatever the command does
    (cd "$MGMT_DIR" && find awg \( -path awg/awg_common.sh -o -name '*.log' -o -name .awg_config.lock \) -prune \
        -o -type f -print0 | sort -z | xargs -0 sha256sum)
}

each_manage() {
    local seen=0 s
    for s in manage_amneziawg.sh manage_amneziawg_en.sh; do
        setup_rename_env
        "$1" "$s" || return 1
        rm -rf "$MGMT_DIR"
        seen=$((seen + 1))
    done
    [ "$seen" -eq 2 ]
}

# ---------- success ----------

_full_rename() {
    make_alice_full
    local before_conf before_stamp
    before_conf=$(sha256sum < "$A/alice.conf")
    before_stamp=$(cat "$E/alice")
    manage "$1" rename alice bob --json
    [ "$status" -eq 0 ] || { echo "$1: rc $status: $stderr"; return 1; }
    local f
    for f in bob.conf bob.png bob.vpnuri bob.vpnuri.png bob.conf.bak-2026-11-30_10-00-00 keys/bob.private keys/bob.public expiry/bob; do
        [ -f "$A/$f" ] || { echo "$1: $f missing"; return 1; }
    done
    for f in alice.conf alice.png alice.vpnuri alice.vpnuri.png alice.conf.bak-2026-11-30_10-00-00 keys/alice.private keys/alice.public expiry/alice; do
        [ ! -e "$A/$f" ] || { echo "$1: $f left behind"; return 1; }
    done
    [ "$(sha256sum < "$A/bob.conf")" = "$before_conf" ] || { echo "$1: client config changed"; return 1; }
    [ "$(cat "$E/bob")" = "$before_stamp" ] || { echo "$1: stamp changed"; return 1; }
    [ "$(grep -cxF '#_Name = bob' "$A/awg0.conf")" = 1 ] || { echo "$1: marker"; cat "$A/awg0.conf"; return 1; }
    [ "$(grep -c '#_Name = alice' "$A/awg0.conf")" = 0 ] || { echo "$1: old name left in awg0.conf"; return 1; }
    # the peer block is the same, only the marker line differs
    awk '/^#_Name = bob$/ { getline; print; exit }' "$A/awg0.conf" | grep -qxF 'PublicKey = PK_alice' \
        || { echo "$1: the marker moved away from its peer"; cat "$A/awg0.conf"; return 1; }
    grep -qxF '#_Name = carol' "$A/awg0.conf" || { echo "$1: another peer lost"; return 1; }
    [ "$(stat -c %a "$A/awg0.conf")" = 600 ] || { echo "$1: awg0.conf mode $(stat -c %a "$A/awg0.conf")"; return 1; }
    [ -s "$EXPIRY_CRON" ] || { echo "$1: cron removed"; return 1; }
    ! grep -qE '^(syncconf|setconf|set) ' "$MGMT_DIR/awg.calls" 2>/dev/null || { echo "$1: interface touched: $(cat "$MGMT_DIR/awg.calls")"; return 1; }
    [ "$(echo "$output" | jq -r '.command, .ok, .old, .new' | tr '\n' ' ')" = "rename true alice bob " ] \
        || { echo "$1: json $output"; return 1; }
    [ "$(echo "$output" | jq -r .conf)" = "$A/bob.conf" ] || { echo "$1: conf $output"; return 1; }
    [ "$(echo "$output" | jq -r .qr)" = "$A/bob.png" ] || { echo "$1: qr $output"; return 1; }
    [ "$(echo "$output" | jq -r .vpnuri)" = "$A/bob.vpnuri" ] || { echo "$1: vpnuri $output"; return 1; }
    [ "$(echo "$output" | jq -r .expires_at)" = "$before_stamp" ] || { echo "$1: expires_at $output"; return 1; }
    # the renamed client is a whole client: list sees it, regen finds its keys
    manage "$1" list --json
    [ "$(echo "$output" | jq -r '[.[].name] | sort | join(",")')" = "bob,carol" ] || { echo "$1: list $output"; return 1; }
    manage "$1" regen bob --json
    [ "$status" -eq 0 ] || { echo "$1: regen rc $status: $stderr"; return 1; }
    grep -q 'CLIENT_PRIV' "$A/bob.conf" || { echo "$1: regen did not reuse the key"; return 1; }
}
@test "rename: every artifact moves, contents and expiry kept, marker renamed, interface untouched (RU+EN)" {
    require_jq; each_manage _full_rename
}

_minimal_rename() {
    printf '[Interface]\nPrivateKey = CLIENT_PRIV\n' > "$A/alice.conf"
    printf 'CLIENT_PRIV\n' > "$K/alice.private"
    printf 'PK_alice\n' > "$K/alice.public"
    manage "$1" rename alice bob --json
    [ "$status" -eq 0 ] || { echo "$1: rc $status: $stderr"; return 1; }
    [ -f "$A/bob.conf" ] && [ -f "$K/bob.private" ] && [ -f "$K/bob.public" ] || { echo "$1: files"; return 1; }
    [ "$(echo "$output" | jq -r '.qr, .vpnuri, .expires_at' | tr '\n' ' ')" = "null null null " ] \
        || { echo "$1: json $output"; return 1; }
    [ ! -e "$EXPIRY_CRON" ] || { echo "$1: cron appeared"; return 1; }
}
@test "rename: a client without QR, link and expiry renames, the envelope says null (RU+EN)" {
    require_jq; each_manage _minimal_rename
}

_plain_output() {
    make_alice_full
    manage "$1" rename alice bob
    [ "$status" -eq 0 ] || { echo "$1: rc $status: $stderr"; return 1; }
    [[ "$output$stderr" == *alice* && "$output$stderr" == *bob* ]] || { echo "$1: no message: $output $stderr"; return 1; }
}
@test "rename without --json: rc 0 and a message naming both names (RU+EN)" {
    each_manage _plain_output
}

# ---------- refusals: nothing changes ----------

_refuse() {
    # _refuse <script> <expected error substring or -> <args...>
    local s="$1" want="$2"; shift 2
    local before; before=$(state)
    manage "$s" rename "$@" --json
    [ "$status" -eq 1 ] || { echo "$s rename $*: rc $status"; return 1; }
    [ "$(state)" = "$before" ] || { echo "$s rename $*: state changed"; return 1; }
    [ "$(echo "$output" | jq -r '.command, .ok' | tr '\n' ' ')" = "rename false " ] || { echo "$s rename $*: json $output"; return 1; }
    if [[ "$want" != - ]]; then
        [[ "$(echo "$output" | jq -r .error)" == *"$want"* ]] || { echo "$s rename $*: error $(echo "$output" | jq -r .error)"; return 1; }
    fi
}

_refusals() {
    make_alice_full
    _refuse "$1" "already exists" alice carol || return 1
    _refuse "$1" "not found" dave bob || return 1
    _refuse "$1" "same name" alice alice || return 1
    _refuse "$1" "invalid" alice 'b ob' || return 1
    _refuse "$1" "invalid" alice "$(printf 'x%.0s' {1..64})" || return 1
    _refuse "$1" "invalid" '../alice' bob || return 1
    _refuse "$1" "two names" alice || return 1
    _refuse "$1" "two names" alice bob extra || return 1
    _refuse "$1" "two names" || return 1
}
@test "rename refuses an existing target, a missing source, the same name, bad names and a wrong argument count, nothing changes (RU+EN)" {
    require_jq; each_manage _refusals
}

_stray_target() {
    local f
    for f in bob.conf bob.png bob.vpnuri bob.vpnuri.png keys/bob.private keys/bob.public expiry/bob; do
        setup_rename_env
        make_alice_full
        printf 'stray\n' > "$A/$f"
        _refuse "$1" "$f" alice bob || { echo "stray $f"; return 1; }
        [ "$(cat "$A/$f")" = stray ] || { echo "$1: stray $f overwritten"; return 1; }
        rm -rf "$MGMT_DIR"
    done
    setup_rename_env
}
@test "rename refuses when any artifact of the new name is already on disk and names it, nothing changes (RU+EN)" {
    require_jq; each_manage _stray_target
}

_lock_busy() {
    make_alice_full
    STUB_FLOCK_FAIL=1 _refuse "$1" "lock" alice bob
}
@test "rename: the config lock is busy, nothing changes (RU+EN)" {
    require_jq; each_manage _lock_busy
}

# ---------- rollback ----------

# The marker is written last; when that write fails every moved file returns.
_rollback_marker() {
    make_alice_full
    local before; before=$(state)
    LIB_APPEND='mv() { if [[ "${*: -1}" == */awg0.conf ]]; then return 1; fi; command mv "$@"; }' \
        manage "$1" rename alice bob --json
    [ "$status" -eq 1 ] || { echo "$1: rc $status"; return 1; }
    [ "$(state)" = "$before" ] || { echo "$1: not rolled back"; ls -R "$A"; return 1; }
    [ "$(echo "$output" | jq -r .ok)" = false ] || { echo "$1: json $output"; return 1; }
}
@test "rename: a failed write of awg0.conf moves every file back (RU+EN)" {
    require_jq; each_manage _rollback_marker
}

# A file move fails half way; the files already moved return.
_rollback_move() {
    make_alice_full
    local before; before=$(state)
    LIB_APPEND='mv() { if [[ "${*: -1}" == */bob.vpnuri ]]; then return 1; fi; command mv "$@"; }' \
        manage "$1" rename alice bob --json
    [ "$status" -eq 1 ] || { echo "$1: rc $status"; return 1; }
    [ "$(state)" = "$before" ] || { echo "$1: not rolled back"; ls -R "$A"; return 1; }
}
@test "rename: a failed file move half way moves the earlier files back (RU+EN)" {
    require_jq; each_manage _rollback_move
}

# ---------- name length on Android ----------

_long_name_warns() {
    make_alice_full
    manage "$1" rename alice abcdefghijklmnop --json
    [ "$status" -eq 0 ] || { echo "$1: rc $status: $stderr"; return 1; }
    [[ "$stderr" == *Android* && "$stderr" == *15* ]] || { echo "$1: no warning: $stderr"; return 1; }
    manage "$1" rename abcdefghijklmnop abcdefghijklmno --json
    [ "$status" -eq 0 ] || { echo "$1: rc $status: $stderr"; return 1; }
    [[ "$stderr" != *Android* ]] || { echo "$1: warning for 15 chars: $stderr"; return 1; }
}
@test "rename to a name longer than 15 characters works and warns about Android, 15 does not warn (RU+EN)" {
    require_jq; each_manage _long_name_warns
}

_add_long_name_warns() {
    manage "$1" add abcdefghijklmnop --json
    [ "$status" -eq 0 ] || { echo "$1: rc $status: $stderr"; return 1; }
    [[ "$stderr" == *Android* ]] || { echo "$1: no warning: $stderr"; return 1; }
    manage "$1" add short --json
    [[ "$stderr" != *Android* ]] || { echo "$1: warning for a short name: $stderr"; return 1; }
}
@test "add of a name longer than 15 characters warns about Android, a short name does not (RU+EN)" {
    require_jq; each_manage _add_long_name_warns
}

# ---------- help ----------

@test "help lists rename (RU+EN)" {
    setup_rename_env
    local s
    for s in manage_amneziawg.sh manage_amneziawg_en.sh; do
        manage "$s" help
        [ "$status" -eq 0 ]
        echo "$output" | grep -qE '^  rename <'
    done
}
