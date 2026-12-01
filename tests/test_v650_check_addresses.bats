#!/usr/bin/env bats
# #439 - `check --json` reports the entry address (endpoint) and the exit
# address (exit_ip), so a GUI on top of the installer does not dig them out of
# the configs.
# endpoint comes ONLY from AWG_ENDPOINT in awgsetup_cfg.init: when it is empty
# the installer asks external services for the public IP (up to 5 s each), and a
# GUI polls check regularly, so check must not go to the network. Not set = null.
# exit_ip is the SNAT --to-source address of the PostUp rule (manage exit-ip),
# null without a separate exit address. Both fields are there with ok:false too.
#
# check runs end to end in a sandbox without systemd, awg0 or the module, so it
# ends with ok:false: exactly the case where the addresses must still be there.

load test_helper

require_jq() { command -v jq &>/dev/null || skip "jq not available"; }

setup_check_env() {
    MGMT_DIR=$(mktemp -d)
    mkdir -p "$MGMT_DIR/awg" "$MGMT_DIR/bin"
    printf '#!/bin/bash\nexit 0\n' > "$MGMT_DIR/bin/awg"
    # curl and wget record the call: check must not go to the network
    printf '#!/bin/bash\necho "$0 $*" >> "%s/net.calls"\nexit 7\n' "$MGMT_DIR" > "$MGMT_DIR/bin/curl"
    cp "$MGMT_DIR/bin/curl" "$MGMT_DIR/bin/wget"
    chmod +x "$MGMT_DIR/bin/"*
    export PATH="$MGMT_DIR/bin:$PATH"
    cat > "$MGMT_DIR/awg/awgsetup_cfg.init" << 'CONF'
export AWG_PORT=39743
export AWG_TUNNEL_SUBNET='10.9.9.1/24'
export DISABLE_IPV6=1
export ALLOWED_IPS_MODE=1
export ALLOWED_IPS='0.0.0.0/0'
export AWG_PROTOCOL='2.0'
CONF
    cat > "$MGMT_DIR/awg/awg0.conf" << 'CONF'
[Interface]
PrivateKey = TESTKEY
Address = 10.9.9.1/24
ListenPort = 39743
CONF
}

FWD='iptables -I FORWARD -i %i -j ACCEPT'
MASQ='iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE'
FOREIGN='iptables -t nat -I POSTROUTING -s 192.168.50.0/24 -o eth1 -j SNAT --to-source 192.0.2.9'
managed_snat() { printf 'iptables -t nat -I POSTROUTING -s 10.9.9.1/24 -o eth0 -j SNAT --to-source %s' "$1"; }

teardown() {
    rm -rf "$TEST_DIR" "${MGMT_DIR:-}"
}

manage() {
    local script="$1"; shift
    local lib="awg_common.sh"
    [[ "$script" == *_en.sh ]] && lib="awg_common_en.sh"
    cp "$BATS_TEST_DIRNAME/../$lib" "$MGMT_DIR/awg/awg_common.sh"
    run --separate-stderr bash "$BATS_TEST_DIRNAME/../$script" "$@" \
        --conf-dir="$MGMT_DIR/awg" --server-conf="$MGMT_DIR/awg/awg0.conf"
}

each_manage() {
    local seen=0 s
    for s in manage_amneziawg.sh manage_amneziawg_en.sh; do
        setup_check_env
        "$1" "$s" || return 1
        rm -rf "$MGMT_DIR"
        seen=$((seen + 1))
    done
    [ "$seen" -eq 2 ]
}

# _addresses <script> <expected endpoint as jq -c prints it> <expected exit_ip>
_addresses() {
    manage "$1" check --json
    echo "$output" | jq -e . > /dev/null || { echo "$1: not JSON: $output"; return 1; }
    [ "$(echo "$output" | jq -r .command)" = check ] || { echo "$1: $output"; return 1; }
    # null must be a value, not a missing key: jq prints null for both
    [ "$(echo "$output" | jq 'has("endpoint") and has("exit_ip")')" = true ] || { echo "$1: keys missing: $output"; return 1; }
    [ "$(echo "$output" | jq -c .endpoint)" = "$2" ] || { echo "$1: endpoint $(echo "$output" | jq -c .endpoint), want $2"; return 1; }
    [ "$(echo "$output" | jq -c .exit_ip)" = "$3" ] || { echo "$1: exit_ip $(echo "$output" | jq -c .exit_ip), want $3"; return 1; }
    [ ! -e "$MGMT_DIR/net.calls" ] || { echo "$1: check went to the network: $(cat "$MGMT_DIR/net.calls")"; return 1; }
}

_both_set() {
    echo "export AWG_ENDPOINT='203.0.113.1'" >> "$MGMT_DIR/awg/awgsetup_cfg.init"
    # the PostUp line as render_server_config and manage exit-ip write it
    echo "PostUp = $FWD; $MASQ; $(managed_snat 198.51.100.7)" >> "$MGMT_DIR/awg/awg0.conf"
    _addresses "$1" '"203.0.113.1"' '"198.51.100.7"' || return 1
    [ "$(echo "$output" | jq -r .ok)" = false ] || { echo "$1: the sandbox check was expected to fail"; return 1; }
}
@test "check --json: endpoint from AWG_ENDPOINT and exit_ip from the SNAT rule, also with ok:false (RU+EN)" {
    require_jq; each_manage _both_set
}

# Someone else's SNAT rule (another subnet or interface) is not the exit address
# of manage exit-ip, even when it comes first: the same match change_exit_ip uses.
_foreign_snat() {
    echo "PostUp = $FWD; $MASQ; $FOREIGN; $(managed_snat 198.51.100.7)" >> "$MGMT_DIR/awg/awg0.conf"
    _addresses "$1" null '"198.51.100.7"' || return 1
    setup_check_env
    echo "PostUp = $FWD; $MASQ; $FOREIGN" >> "$MGMT_DIR/awg/awg0.conf"
    _addresses "$1" null null
}
@test "check --json: exit_ip ignores a foreign SNAT rule before the managed one, and alone (RU+EN)" {
    require_jq; each_manage _foreign_snat
}

_none_set() {
    _addresses "$1" null null
}
@test "check --json: no AWG_ENDPOINT and no exit rule give null, without a network request (RU+EN)" {
    require_jq; each_manage _none_set
}

_empty_endpoint() {
    echo "export AWG_ENDPOINT=''" >> "$MGMT_DIR/awg/awgsetup_cfg.init"
    _addresses "$1" null null
}
@test "check --json: an empty AWG_ENDPOINT gives null (RU+EN)" {
    require_jq; each_manage _empty_endpoint
}

_env_not_leaked() {
    AWG_ENDPOINT=192.0.2.66 _addresses "$1" null null
}
@test "check --json: AWG_ENDPOINT from the environment is not taken for the saved one (RU+EN)" {
    require_jq; each_manage _env_not_leaked
}

_name_and_v6() {
    echo "export AWG_ENDPOINT='vpn.example.com'" >> "$MGMT_DIR/awg/awgsetup_cfg.init"
    _addresses "$1" '"vpn.example.com"' null || return 1
    setup_check_env
    echo "export AWG_ENDPOINT='[2001:db8::1]'" >> "$MGMT_DIR/awg/awgsetup_cfg.init"
    _addresses "$1" '"[2001:db8::1]"' null
}
@test "check --json: a host name and an [IPv6] endpoint are returned as saved (RU+EN)" {
    require_jq; each_manage _name_and_v6
}
