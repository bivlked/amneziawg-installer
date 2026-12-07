#!/usr/bin/env bats
# manage block-ru: VPN clients cannot reach Russian IPv4 addresses (D#418).
#
# manage writes a small helper (awg-block-ru.sh) and a systemd unit tied to
# awg-quick@awg0. The helper loads a list of Russian networks into the ipset
# awg_block_ru and puts one REJECT rule at the top of FORWARD for traffic that
# comes in from awg0. The unit never calls manage: exit-ip and port hold the
# config lock while they start awg-quick, and a start of awg-quick pulls this
# unit in. Starting the unit uses the cached list and goes to the network only
# when there is none; a reload (weekly cron, manage block-ru update) downloads.
#
# The stubs keep state in files, so the unit lines manage writes are executed:
# systemctl start/restart runs ExecStart of the written unit, stop runs
# ExecStop, reload runs ExecReload.
# shellcheck disable=SC2154  # $stderr is set by bats `run --separate-stderr`

load test_helper

bats_require_minimum_version 1.5.0

SET=awg_block_ru
RULE='FORWARD -i awg0 -m set --match-set awg_block_ru dst -j REJECT --reject-with icmp-admin-prohibited'

# make_list <file> <count>: <count> distinct IPv4 networks, one per line.
make_list() {
    local i
    for (( i = 0; i < $2; i++ )); do printf '10.%d.%d.0/24\n' $(( i / 256 )) $(( i % 256 )); done > "$1"
}

setup_block_env() {
    # each_manage runs both scripts in one test: no stub switch carries over.
    unset STUB_IPT_C_RC STUB_IPT_S_RC STUB_IPT_S_RC_CHAIN STUB_IPT_NFT_RC0 STUB_IPSET_LIST_FAIL STUB_APT_TIMEOUT STUB_APT_TIMEOUT_ON_UPDATE STUB_APT_TIMEOUT_AFTER_UNPACK STUB_START_FAIL STUB_IPT_I_FAIL STUB_IPSET_RESTORE_FAIL STUB_IPSET_HAS STUB_APT_FAIL STUB_IPSET_REAL STUB_AWG_DOWN STUB_FLOCK_FAIL STUB_APT_NEEDS_UPDATE STUB_CURL_SNAP STUB_SED_FAIL
    MGMT_DIR=$(mktemp -d)
    mkdir -p "$MGMT_DIR/bin" "$MGMT_DIR/awg/keys" "$MGMT_DIR/systemd" "$MGMT_DIR/cron" "$MGMT_DIR/web"
    export CALLS="$MGMT_DIR/calls"; : > "$CALLS"
    export AWG_SYSTEMD_DIR="$MGMT_DIR/systemd" AWG_CRON_DIR="$MGMT_DIR/cron"
    export STUB_WEB="$MGMT_DIR/web"
    cat > "$MGMT_DIR/bin/awg" << 'STUB'
#!/bin/bash
exit 0
STUB
    # systemctl: the state of awg-block-ru lives in files; start/restart/stop/reload
    # run the matching Exec line of the unit manage wrote.
    cat > "$MGMT_DIR/bin/systemctl" << 'STUB'
#!/bin/bash
echo "systemctl $*" >> "$CALLS"
unit="$AWG_SYSTEMD_DIR/awg-block-ru.service"
run_exec() {
    local line
    line=$(sed -n "s/^$1=//p" "$unit" | head -1)
    [[ -n "$line" ]] || return 1
    timeout 10 bash -c "$line"
}
case "$1" in
    is-enabled) [[ -e "$CALLS.enabled" ]] && { echo enabled; exit 0; }; echo disabled; exit 1 ;;
    is-active)  if [[ "$*" == *awg-quick* ]]; then [[ -z "${STUB_AWG_DOWN:-}" ]]; exit; fi
                [[ "$*" == *awg-block-ru* ]] || exit 0
                q=0; [[ " $* " == *" --quiet "* ]] && q=1
                if [[ -e "$CALLS.active" ]]; then (( q )) || echo active; exit 0; fi
                (( q )) || echo inactive; exit 3 ;;
    daemon-reload) exit 0 ;;
    enable)  [[ -e "$unit" ]] || exit 1; : > "$CALLS.enabled" ;;
    disable) rm -f "$CALLS.enabled"
             if [[ " $* " == *" --now "* && -e "$CALLS.active" ]]; then
                 rm -f "$CALLS.active"
                 run_exec ExecStop || exit 1
             fi ;;
    start|restart)
        [[ "$*" == *awg-block-ru* ]] || exit 0
        [[ -n "${STUB_START_FAIL:-}" ]] && exit 1
        if [[ "$1" == restart && -e "$CALLS.active" ]]; then run_exec ExecStop; fi
        run_exec ExecStart || { rm -f "$CALLS.active"; exit 1; }
        : > "$CALLS.active" ;;
    stop)   [[ -e "$CALLS.active" ]] && run_exec ExecStop; rm -f "$CALLS.active" ;;
    reload) [[ -e "$CALLS.active" ]] || exit 1; run_exec ExecReload ;;
esac
exit 0
STUB
    # iptables: rules of FORWARD in a file, newest -I on top.
    cat > "$MGMT_DIR/bin/iptables" << 'STUB'
#!/bin/bash
echo "iptables $*" >> "$CALLS.ipt"
F="$CALLS.fw"; touch "$F"
[[ "$1" == -w ]] && shift
[[ "$1" =~ ^[0-9]+$ ]] && shift
op="$1"; shift
case "$op" in
    -C) [[ -n "${STUB_IPT_C_RC:-}" ]] && exit "$STUB_IPT_C_RC"
        grep -qxF -- "$*" "$F" ;;
    -I) [[ -n "${STUB_IPT_I_FAIL:-}" ]] && exit 1
        { echo "$*"; cat "$F"; } > "$F.n"; mv "$F.n" "$F" ;;
    -A) echo "$*" >> "$F" ;;
    -D) if [[ $# -eq 2 && "$2" =~ ^[0-9]+$ ]]; then sed -i "${2}d" "$F"; exit; fi
        n=$(grep -nxF -- "$*" "$F" | head -1 | cut -d: -f1)
        [[ -n "$n" ]] || exit 1
        sed -i "${n}d" "$F" ;;
    -S) # STUB_IPT_S_RC: iptables -S fails with that code (4 = the xtables lock)
        [[ -n "${STUB_IPT_S_RC:-}" ]] && exit "$STUB_IPT_S_RC"
        # STUB_IPT_S_RC_CHAIN=<name>: only -S of that chain fails with code 4
        [[ -n "${STUB_IPT_S_RC_CHAIN:-}" && "${1:-}" == "$STUB_IPT_S_RC_CHAIN" ]] && exit 4
        # another chain: its rules in $CALLS.chain.<name>, no file = no chain
        # (exit 1; with STUB_IPT_NFT_RC0, exit 0 and no output, as iptables-nft
        # 1.8.10 answers under WSL2)
        if [[ -n "${1:-}" && "$1" != FORWARD ]]; then
            if [[ ! -e "$CALLS.chain.$1" ]]; then
                echo "iptables: No chain/target/match by that name." >&2
                [[ -n "${STUB_IPT_NFT_RC0:-}" ]] && exit 0
                exit 1
            fi
            echo "-N $1"; sed "s/^/-A $1 /" "$CALLS.chain.$1"; exit 0
        fi
        echo "-P FORWARD DROP"; sed 's/^/-A /' "$F" ;;
esac
STUB
    # ipset: every set is a file of entries.
    cat > "$MGMT_DIR/bin/ipset" << 'STUB'
#!/bin/bash
echo "ipset $*" >> "$CALLS.ipset"
S="$CALLS.sets"; mkdir -p "$S"
case "$1" in
    create)  if [[ -e "$S/$2" ]]; then [[ " $* " == *" -exist "* ]] && exit 0; echo "set $2 exists" >&2; exit 1; fi
             : > "$S/$2" ;;
    destroy) [[ -e "$S/$2" ]] || { echo "no set $2" >&2; exit 1; }; rm -f "$S/$2" ;;
    swap)    [[ -e "$S/$2" && -e "$S/$3" ]] || exit 1
             mv "$S/$2" "$S/.t"; mv "$S/$3" "$S/$2"; mv "$S/.t" "$S/$3" ;;
    restore) if [[ -n "${STUB_IPSET_RESTORE_FAIL:-}" ]]; then cat > /dev/null; exit 1; fi
             if [[ -e "$CALLS.restore_fail_once" ]]; then rm -f "$CALLS.restore_fail_once"; cat > /dev/null; exit 1; fi
             while read -r a n v; do
                 [[ "$a" == add && -e "$S/$n" ]] || { echo "restore: bad line '$a $n $v'" >&2; exit 1; }
                 echo "$v" >> "$S/$n"
             done ;;
    add)     [[ -e "$S/$2" ]] || exit 1
             # a prefix over 32 is refused, as ipset itself does
             [[ "$3" == */* && "${3##*/}" -gt 32 ]] && { echo "ipset v7: Syntax error: '$3' is out of range" >&2; exit 1; }
             echo "$3" >> "$S/$2" ;;
    list)    # STUB_IPSET_LIST_FAIL=all: every list fails; =one: only the named set
             [[ "${STUB_IPSET_LIST_FAIL:-}" == all ]] && { echo "ipset v7: Kernel error received" >&2; exit 1; }
             if [[ "$2" == -n ]]; then ls "$S"; exit 0; fi
             [[ "${STUB_IPSET_LIST_FAIL:-}" == one ]] && { echo "ipset v7: Kernel error received" >&2; exit 1; }
             [[ -e "$S/$2" ]] || { echo "The set with the given name does not exist" >&2; exit 1; }
             echo "Name: $2"; echo "Number of entries: $(grep -c . "$S/$2")" ;;
    test)    [[ -e "$S/$2" ]] || exit 1
             [[ " ${STUB_IPSET_HAS:-} " == *" $3 "* ]] ;;
esac
STUB
    # sed: the real one, except that with STUB_SED_FAIL the insertion of the source
    # line fails, as it would on a full disk.
    _real_sed=$(PATH=/usr/bin:/bin command -v sed)
    cat > "$MGMT_DIR/bin/sed" << STUB
#!/bin/bash
if [[ -n "\${STUB_SED_FAIL:-}" ]]; then
    for a in "\$@"; do [[ "\$a" == "1i # source:"* ]] && exit 4; done
fi
exec "$_real_sed" "\$@"
STUB
    chmod +x "$MGMT_DIR/bin/sed"
    # curl: the file for a URL is $STUB_WEB/<last path element>; no file = failure.
    cat > "$MGMT_DIR/bin/curl" << 'STUB'
#!/bin/bash
echo "curl $*" >> "$CALLS.curl"
# the FORWARD rules as they stand at the moment of the download
[[ -n "${STUB_CURL_SNAP:-}" ]] && cat "$CALLS.fw" > "$CALLS.fw_at_curl" 2>/dev/null
out="" url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        --max-time) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done
src="$STUB_WEB/${url##*/}"
[[ -f "$src" ]] || exit 22
cp "$src" "$out"
STUB
    cat > "$MGMT_DIR/bin/apt-get" << 'STUB'
#!/bin/bash
echo "apt-get $*" >> "$CALLS.apt"
# what apt-get reads as stdin: a terminal there made apt hang under timeout
readlink /proc/self/fd/0 >> "$CALLS.apt_stdin"
[[ -n "${STUB_APT_FAIL:-}" ]] && exit 100
[[ -n "${STUB_APT_TIMEOUT:-}" ]] && exit 124
[[ -n "${STUB_APT_TIMEOUT_ON_UPDATE:-}" && "$1" == update ]] && exit 124
if [[ -n "${STUB_APT_TIMEOUT_AFTER_UNPACK:-}" && " $* " == *" install "* ]]; then cp "$STUB_IPSET_REAL" "$(dirname "$0")/ipset"; exit 124; fi
[[ "$1" == update ]] && : > "$CALLS.apt_updated"
[[ -n "${STUB_APT_NEEDS_UPDATE:-}" && " $* " == *" install "* && ! -e "$CALLS.apt_updated" ]] && exit 100
[[ " $* " == *" install "* ]] && cp "$STUB_IPSET_REAL" "$(dirname "$0")/ipset"
exit 0
STUB
    # flock: the real one, or a timeout when STUB_FLOCK_FAIL is set
    printf '#!/bin/bash\n[[ -n "${STUB_FLOCK_FAIL:-}" ]] && exit 1\nexec %s "$@"\n' "$(command -v flock)" > "$MGMT_DIR/bin/flock"
    chmod +x "$MGMT_DIR/bin/"*
    export PATH="$MGMT_DIR/bin:$PATH"
    cat > "$MGMT_DIR/awg/awgsetup_cfg.init" << 'CONF'
export AWG_PORT=39743
export AWG_TUNNEL_SUBNET='10.9.9.1/24'
export DISABLE_IPV6=1
export ALLOW_IPV6_TUNNEL=0
export ALLOWED_IPS_MODE=1
export ALLOWED_IPS='0.0.0.0/0'
CONF
    cat > "$MGMT_DIR/awg/awg0.conf" << 'CONF'
[Interface]
PrivateKey = TESTKEY
Address = 10.9.9.1/24
ListenPort = 39743
PostUp = iptables -I FORWARD -i %i -j ACCEPT; iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE
PostDown = iptables -D FORWARD -i %i -j ACCEPT; iptables -t nat -D POSTROUTING -o eth0 -j MASQUERADE
CONF
    make_list "$STUB_WEB/ru-aggregated.zone" 1200
    export AWG_SKIP_APPLY=1
}

teardown() {
    rm -rf "$TEST_DIR" "${MGMT_DIR:-}"
    unset AWG_SKIP_APPLY CALLS STUB_WEB AWG_SYSTEMD_DIR AWG_CRON_DIR STUB_START_FAIL STUB_IPT_I_FAIL \
        STUB_APT_TIMEOUT STUB_APT_TIMEOUT_ON_UPDATE STUB_APT_TIMEOUT_AFTER_UNPACK STUB_IPSET_RESTORE_FAIL STUB_IPSET_HAS STUB_APT_FAIL STUB_IPSET_REAL STUB_AWG_DOWN STUB_FLOCK_FAIL STUB_APT_NEEDS_UPDATE STUB_SED_FAIL
}

manage() {
    local script="$1"; shift
    local lib="awg_common.sh"
    [[ "$script" == *_en.sh ]] && lib="awg_common_en.sh"
    cp "$BATS_TEST_DIRNAME/../$lib" "$MGMT_DIR/awg/awg_common.sh"
    run --separate-stderr bash "$BATS_TEST_DIRNAME/../$script" "$@" --yes \
        --conf-dir="$MGMT_DIR/awg" --server-conf="$MGMT_DIR/awg/awg0.conf"
}

helper() { run --separate-stderr "$MGMT_DIR/awg/awg-block-ru.sh" "$@"; }
fw() { cat "$CALLS.fw" 2>/dev/null; }
set_size() { grep -c . "$CALLS.sets/$1" 2>/dev/null || echo none; }
unit() { cat "$AWG_SYSTEMD_DIR/awg-block-ru.service"; }

each_manage() {
    local seen=0 s
    for s in manage_amneziawg.sh manage_amneziawg_en.sh; do
        setup_block_env
        "$1" "$s" || return 1
        rm -rf "$MGMT_DIR"
        seen=$((seen + 1))
    done
    [ "$seen" -eq 2 ]
}

# ---------- on ----------

_on_writes_and_applies() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || { echo "$1: on failed: $stderr"; return 1; }
    [ -x "$MGMT_DIR/awg/awg-block-ru.sh" ] || { echo "$1: no executable helper"; return 1; }
    unit | grep -qxF "ExecStart=$MGMT_DIR/awg/awg-block-ru.sh apply" || { echo "$1: ExecStart: $(unit)"; return 1; }
    unit | grep -qxF "ExecReload=$MGMT_DIR/awg/awg-block-ru.sh update" || { echo "$1: ExecReload"; return 1; }
    unit | grep -qxF "ExecStop=$MGMT_DIR/awg/awg-block-ru.sh stop" || { echo "$1: ExecStop"; return 1; }
    unit | grep -qxF "PartOf=awg-quick@awg0.service" || { echo "$1: PartOf"; return 1; }
    unit | grep -qxF "Requisite=awg-quick@awg0.service" || { echo "$1: Requisite"; return 1; }
    unit | grep -qxF "WantedBy=awg-quick@awg0.service" || { echo "$1: WantedBy"; return 1; }
    unit | grep -qxF "After=awg-quick@awg0.service network-online.target" || { echo "$1: After"; return 1; }
    grep -qE '^[0-9]{1,2} 4 \* \* 1 root systemctl is-active --quiet awg-quick@awg0 && systemctl reload-or-restart awg-block-ru\.service$' "$AWG_CRON_DIR/awg-block-ru" \
        || { echo "$1: cron: $(cat "$AWG_CRON_DIR/awg-block-ru" 2>&1)"; return 1; }
    grep -qxF "systemctl enable awg-block-ru.service" "$CALLS" || { echo "$1: not enabled: $(cat "$CALLS")"; return 1; }
    # The rule is on top of FORWARD, once, and the set holds the whole list.
    [ "$(fw | head -1)" = "$RULE" ] || { echo "$1: top rule '$(fw | head -1)'"; return 1; }
    [ "$(fw | grep -cxF "$RULE")" = "1" ] || { echo "$1: rule count"; return 1; }
    [ "$(set_size $SET)" = "1200" ] || { echo "$1: set size $(set_size $SET)"; return 1; }
    [ ! -e "$CALLS.sets/${SET}_new" ] || { echo "$1: temporary set left"; return 1; }
    [ "$(grep -c '^[0-9]' "$MGMT_DIR/awg/block-ru.zone")" = "1200" ] || { echo "$1: no cached list"; return 1; }
}
@test "block-ru on: helper, unit and cron are written, the rule is on top, the set is full" {
    each_manage _on_writes_and_applies
}

_on_json() {
    manage "$1" block-ru on --json
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    [ "$(jq -r '.command' <<< "$output")" = "block-ru" ] || { echo "$1: json '$output'"; return 1; }
    [ "$(jq -r '.ok' <<< "$output")" = "true" ] || return 1
    [ "$(jq -r '.enabled' <<< "$output")" = "true" ] || return 1
    [ "$(jq -r '.rule' <<< "$output")" = "true" ] || return 1
    [ "$(jq -r '.networks' <<< "$output")" = "1200" ] || { echo "$1: networks '$output'"; return 1; }
}
@test "block-ru on --json: one document with enabled, rule and networks" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _on_json
}

_on_twice() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || { echo "$1: second on failed: $stderr"; return 1; }
    [ "$(fw | grep -cxF "$RULE")" = "1" ] || { echo "$1: rule doubled: $(fw)"; return 1; }
    [ "$(fw | head -1)" = "$RULE" ] || return 1
}
@test "block-ru on twice: still one rule on top" {
    each_manage _on_twice
}

_on_no_list() {
    rm -f "$STUB_WEB"/*
    manage "$1" block-ru on
    [ "$status" -ne 0 ] || { echo "$1: on without any list succeeded"; return 1; }
    [ ! -e "$AWG_SYSTEMD_DIR/awg-block-ru.service" ] || { echo "$1: unit left after a failed first on"; return 1; }
    [ ! -e "$AWG_CRON_DIR/awg-block-ru" ] || { echo "$1: cron left"; return 1; }
    [ ! -e "$CALLS.enabled" ] || { echo "$1: left enabled"; return 1; }
    [ "$(fw | grep -cF awg_block_ru)" = "0" ] || { echo "$1: rule present without a list"; return 1; }
}
@test "block-ru on: no list anywhere - fails loudly, nothing stays behind" {
    each_manage _on_no_list
}

_on_installs_ipset() {
    mv "$MGMT_DIR/bin/ipset" "$MGMT_DIR/ipset.real"
    export STUB_IPSET_REAL="$MGMT_DIR/ipset.real"
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    grep -qE '^apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y ipset$' "$CALLS.apt" || { echo "$1: no apt-get install: $(cat "$CALLS.apt" 2>&1)"; return 1; }
    [ "$(fw | head -1)" = "$RULE" ] || return 1
}
@test "block-ru on: ipset is missing - it is installed with apt-get" {
    each_manage _on_installs_ipset
}

_on_ipset_install_fails() {
    mv "$MGMT_DIR/bin/ipset" "$MGMT_DIR/ipset.real"
    export STUB_IPSET_REAL="$MGMT_DIR/ipset.real" STUB_APT_FAIL=1
    manage "$1" block-ru on
    [ "$status" -ne 0 ] || { echo "$1: succeeded without ipset"; return 1; }
    [[ "$stderr" == *"apt update && apt install -y ipset"* ]] || { echo "$1: no manual command: $stderr"; return 1; }
    [ ! -e "$AWG_SYSTEMD_DIR/awg-block-ru.service" ] || return 1
    [ ! -e "$MGMT_DIR/awg/awg-block-ru.sh" ] || return 1
}
@test "block-ru on: ipset cannot be installed - refused with the manual command, nothing written" {
    each_manage _on_ipset_install_fails
}

_on_start_fails_was_off() {
    export STUB_START_FAIL=1
    manage "$1" block-ru on
    [ "$status" -ne 0 ] || return 1
    [ ! -e "$AWG_SYSTEMD_DIR/awg-block-ru.service" ] || { echo "$1: unit left"; return 1; }
    [ ! -e "$CALLS.enabled" ] || { echo "$1: left enabled"; return 1; }
    [[ "$stderr" == *"journalctl -u awg-block-ru"* ]] || { echo "$1: no hint: $stderr"; return 1; }
}
@test "block-ru on: the unit does not start on a server where it was off - rolled back" {
    each_manage _on_start_fails_was_off
}

_on_warns_ipv6() {
    sed -i 's/^export ALLOW_IPV6_TUNNEL=0/export ALLOW_IPV6_TUNNEL=1/' "$MGMT_DIR/awg/awgsetup_cfg.init"
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    [[ "$stderr$output" == *"IPv6"* ]] || { echo "$1: no IPv6 warning"; return 1; }
}
@test "block-ru on: with the IPv6 tunnel for clients it warns that IPv6 stays open" {
    each_manage _on_warns_ipv6
}

_on_warns_dns() {
    echo "export CLIENT_DNS='77.88.8.8, 1.1.1.1'" >> "$MGMT_DIR/awg/awgsetup_cfg.init"
    export STUB_IPSET_HAS="77.88.8.8"
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    [[ "$stderr$output" == *"77.88.8.8"* ]] || { echo "$1: no DNS warning: $stderr"; return 1; }
    [[ "$stderr$output" != *"1.1.1.1 "* ]] || { echo "$1: warned about a foreign DNS too"; return 1; }
}
@test "block-ru on: a client DNS server inside the list is named in a warning" {
    each_manage _on_warns_dns
}

_on_warns_cascade() {
    mkdir -p "$CALLS.sets"; : > "$CALLS.sets/ru"
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    [[ "$stderr$output" == *"CASCADE"* ]] || { echo "$1: no cascade warning: $stderr"; return 1; }
}
@test "block-ru on: the cascade set 'ru' exists - warns about the conflict" {
    each_manage _on_warns_cascade
}

# ---------- off, status, update ----------

_off_removes() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    echo "203.0.113.0/24" > "$MGMT_DIR/awg/block-ru.extra"
    manage "$1" block-ru off
    [ "$status" -eq 0 ] || { echo "$1: off failed: $stderr"; return 1; }
    grep -qF "systemctl disable --now awg-block-ru.service" "$CALLS" || { echo "$1: no disable --now"; return 1; }
    # ExecStop ran and succeeded: manage took the helper lock only after it.
    [[ "$stderr" != *"disable --now awg-block-ru.service"* ]] || { echo "$1: ExecStop failed: $stderr"; return 1; }
    [ "$(fw | grep -cF awg_block_ru)" = "0" ] || { echo "$1: rule left: $(fw)"; return 1; }
    [ ! -e "$CALLS.sets/$SET" ] || { echo "$1: set left"; return 1; }
    local f
    for f in "$AWG_SYSTEMD_DIR/awg-block-ru.service" "$AWG_CRON_DIR/awg-block-ru" \
             "$MGMT_DIR/awg/awg-block-ru.sh" "$MGMT_DIR/awg/block-ru.zone"; do
        [ ! -e "$f" ] || { echo "$1: $f left"; return 1; }
    done
    # The list of the owner's own networks stays: it is the user's data.
    [ -s "$MGMT_DIR/awg/block-ru.extra" ] || { echo "$1: extra removed"; return 1; }
}
@test "block-ru off: unit, cron, helper, list, rule and set are removed; the own list stays" {
    each_manage _off_removes
}

_off_when_off() {
    manage "$1" block-ru off
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    run grep -c "disable" "$CALLS"
    [ "$output" = "0" ] || { echo "$1: disable called on an off server"; return 1; }
}
@test "block-ru off on a server where it is off: success, nothing to do" {
    each_manage _off_when_off
}

_status() {
    manage "$1" block-ru --json
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    [ "$(jq -r '.enabled' <<< "$output")" = "false" ] || { echo "$1: '$output'"; return 1; }
    manage "$1" block-ru on
    manage "$1" block-ru status --json
    [ "$status" -eq 0 ] || return 1
    [ "$(jq -r '.enabled' <<< "$output")" = "true" ] || { echo "$1: '$output'"; return 1; }
    [ "$(jq -r '.active' <<< "$output")" = "true" ] || return 1
    [ "$(jq -r '.rule' <<< "$output")" = "true" ] || return 1
    [ "$(jq -r '.networks' <<< "$output")" = "1200" ] || return 1
    [ "$(jq -r '.in_force' <<< "$output")" = "true" ] || { echo "$1: '$output'"; return 1; }
}
@test "block-ru status: off and then on, as JSON" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _status
}

_update_off() {
    manage "$1" block-ru update
    [ "$status" -ne 0 ] || { echo "$1: update on an off server succeeded"; return 1; }
}
@test "block-ru update on a server where it is off: refused" {
    each_manage _update_off
}

_update_downloads() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    make_list "$STUB_WEB/ru-aggregated.zone" 1300
    manage "$1" block-ru update
    [ "$status" -eq 0 ] || { echo "$1: update failed: $stderr"; return 1; }
    [ "$(set_size $SET)" = "1300" ] || { echo "$1: set size $(set_size $SET)"; return 1; }
    [ "$(fw | grep -cxF "$RULE")" = "1" ] || return 1
}
@test "block-ru update: a fresh list replaces the set" {
    each_manage _update_downloads
}

_bad_sub() {
    manage "$1" block-ru maybe
    [ "$status" -ne 0 ] || return 1
}
@test "block-ru with an unknown argument: refused" {
    each_manage _bad_sub
}

_usage_lists() {
    run bash "$BATS_TEST_DIRNAME/../$1" help
    [[ "$output" == *"block-ru"* ]] || { echo "$1: help has no block-ru"; return 1; }
}
@test "help lists block-ru in both scripts" {
    _usage_lists manage_amneziawg.sh && _usage_lists manage_amneziawg_en.sh
}

# ---------- the helper on its own ----------

# on_then <script>: turn on, then clear the stub state so a test starts from a
# written helper and an empty firewall.
on_then() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || { echo "$1: on failed: $stderr"; return 1; }
    rm -rf "$CALLS.sets" "$CALLS.fw" "$CALLS.ipset" "$CALLS.curl" "$MGMT_DIR/awg/block-ru.zone"
}

_helper_fallback_url() {
    on_then "$1" || return 1
    printf '<html>not a list</html>\n' > "$STUB_WEB/ru-aggregated.zone"
    make_list "$STUB_WEB/ru.zone" 1100
    helper apply
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    [ "$(set_size $SET)" = "1100" ] || { echo "$1: set $(set_size $SET)"; return 1; }
    grep -qE "raw\.githubusercontent\.com/bivlked/amneziawg-installer/v[0-9]+\.[0-9]+\.[0-9]+/cascade/ru\.zone" "$CALLS.curl" \
        || { echo "$1: fallback url: $(cat "$CALLS.curl")"; return 1; }
}
@test "helper: the first source gives HTML - the snapshot from the release tag is used" {
    each_manage _helper_fallback_url
}

# I#221: ipverse (RIR data, on GitHub) is the second source, before the snapshot
# from the release tag. Its file starts with # comment lines.
_helper_ipverse_second() {
    on_then "$1" || return 1
    printf '<html>not a list</html>\n' > "$STUB_WEB/ru-aggregated.zone"
    make_list "$MGMT_DIR/nets" 1150
    { printf '# Country: Russia (RU)\n# Address family: IPv4\n#\n'; cat "$MGMT_DIR/nets"; } > "$STUB_WEB/ipv4-aggregated.txt"
    make_list "$STUB_WEB/ru.zone" 1100
    helper apply
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    [ "$(set_size $SET)" = "1150" ] || { echo "$1: set $(set_size $SET)"; return 1; }
    [ "$(grep -oE 'https://[^ ]+' "$CALLS.curl" | paste -sd' ' -)" = "https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone https://raw.githubusercontent.com/ipverse/country-ip-blocks/master/country/ru/ipv4-aggregated.txt" ] \
        || { echo "$1: urls: $(cat "$CALLS.curl")"; return 1; }
    grep -qF "ipv4-aggregated.txt" <<< "$output" || { echo "$1: source not named: $output"; return 1; }
}
@test "helper: ipdeny gives HTML - the ipverse list is the second source, before the snapshot" {
    each_manage _helper_ipverse_second
}

# ipverse answers, but not with a usable list (a captcha page, a short list): the
# snapshot from the release tag is the third source, tried after both.
_helper_snapshot_third() {
    on_then "$1" || return 1
    printf '<html>not a list</html>\n' > "$STUB_WEB/ru-aggregated.zone"
    make_list "$STUB_WEB/ipv4-aggregated.txt" 999
    make_list "$STUB_WEB/ru.zone" 1100
    helper apply
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    [ "$(set_size $SET)" = "1100" ] || { echo "$1: set $(set_size $SET)"; return 1; }
    [ "$(grep -oE 'https://[^ ]+' "$CALLS.curl" | sed -E 's|/v[0-9]+[.][0-9]+[.][0-9]+/|/vX/|' | paste -sd' ' -)" = "https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone https://raw.githubusercontent.com/ipverse/country-ip-blocks/master/country/ru/ipv4-aggregated.txt https://raw.githubusercontent.com/bivlked/amneziawg-installer/vX/cascade/ru.zone" ] \
        || { echo "$1: urls: $(cat "$CALLS.curl")"; return 1; }
    [ "$(grep -c "ipv4-aggregated.txt" <<< "$stderr")" -ge 1 ] || { echo "$1: the refused ipverse answer is not named: $stderr"; return 1; }
}
@test "helper: ipdeny and ipverse give no usable list - the release snapshot is the third source" {
    each_manage _helper_snapshot_third
}

_helper_rejects_mixed() {
    on_then "$1" || return 1
    make_list "$STUB_WEB/ru-aggregated.zone" 1200
    echo "<b>oops</b>" >> "$STUB_WEB/ru-aggregated.zone"
    rm -f "$STUB_WEB/ru.zone"
    helper apply
    [ "$status" -ne 0 ] || { echo "$1: a list with a foreign line was accepted"; return 1; }
    [ "$(fw | grep -cF awg_block_ru)" = "0" ] || return 1
}
@test "helper: a list with a single non-network line is refused" {
    each_manage _helper_rejects_mixed
}

_helper_short_list() {
    on_then "$1" || return 1
    make_list "$STUB_WEB/ru-aggregated.zone" 999
    rm -f "$STUB_WEB/ru.zone"
    helper apply
    [ "$status" -ne 0 ] || { echo "$1: 999 networks accepted"; return 1; }
}
@test "helper: fewer than 1000 networks is refused" {
    each_manage _helper_short_list
}

_helper_crlf() {
    on_then "$1" || return 1
    sed -i 's/$/\r/' "$STUB_WEB/ru-aggregated.zone"
    helper apply
    [ "$status" -eq 0 ] || { echo "$1: CRLF list refused: $stderr"; return 1; }
    [ "$(set_size $SET)" = "1200" ] || return 1
    run grep -c $'\r' "$CALLS.sets/$SET"
    [ "$output" = "0" ] || { echo "$1: CR went into the set"; return 1; }
}
@test "helper: a list with CRLF line ends is accepted without the CR" {
    each_manage _helper_crlf
}

_helper_apply_uses_cache() {
    on_then "$1" || return 1
    make_list "$MGMT_DIR/awg/block-ru.zone" 1050
    : > "$CALLS.curl"
    helper apply
    [ "$status" -eq 0 ] || return 1
    [ ! -s "$CALLS.curl" ] || { echo "$1: apply went to the network with a cached list"; return 1; }
    [ "$(set_size $SET)" = "1050" ] || return 1
}
@test "helper apply: a cached list is used without the network" {
    each_manage _helper_apply_uses_cache
}

_helper_update_keeps_old() {
    on_then "$1" || return 1
    make_list "$MGMT_DIR/awg/block-ru.zone" 1050
    rm -f "$STUB_WEB"/*
    helper update
    [ "$status" -eq 3 ] || { echo "$1: rc $status, want 3"; return 1; }
    [ "$(set_size $SET)" = "1050" ] || return 1
    [ "$(fw | head -1)" = "$RULE" ] || return 1
}
@test "helper update: download fails - the cached list stays in force, rc 3" {
    each_manage _helper_update_keeps_old
}

# ipdeny and ipverse are down and only the snapshot from the release tag answers:
# the snapshot is older than a cache taken from a live source, so update keeps
# the cache (set and file) and says the fresh list did not come (rc 3).
_helper_update_snapshot_keeps_cache() {
    on_then "$1" || return 1
    make_list "$MGMT_DIR/awg/block-ru.zone" 1050
    cp "$MGMT_DIR/awg/block-ru.zone" "$MGMT_DIR/cache.before"
    rm -f "$STUB_WEB"/*
    make_list "$STUB_WEB/ru.zone" 1100
    helper update
    [ "$status" -eq 3 ] || { echo "$1: rc $status, want 3: $stderr"; return 1; }
    [ "$(set_size $SET)" = "1050" ] || { echo "$1: set $(set_size $SET), want the cached 1050"; return 1; }
    cmp -s "$MGMT_DIR/cache.before" "$MGMT_DIR/awg/block-ru.zone" || { echo "$1: the cache was overwritten by the snapshot"; return 1; }
    grep -qF "/cascade/ru.zone" "$CALLS.curl" || { echo "$1: the snapshot was not tried: $(cat "$CALLS.curl")"; return 1; }
    [ "$(fw | head -1)" = "$RULE" ] || { echo "$1: rule: $(fw)"; return 1; }
    [ -z "$(find "$MGMT_DIR/awg" -name '.block-ru.??????')" ] || { echo "$1: a temporary list stays behind"; return 1; }
    local want="С ipdeny.com и ipverse свежего списка не получено, а снимок из релиза старее прежнего списка: действует прежний."
    [ "$1" = manage_amneziawg_en.sh ] && want="No fresh list came from ipdeny.com or ipverse, and the release snapshot is older than the previous list: the previous one stays in force."
    grep -qxF "$want" <<< "$stderr" || { echo "$1: no snapshot message: $stderr"; return 1; }
}
@test "helper update: only the release snapshot answers - the cache stays, rc 3" {
    each_manage _helper_update_snapshot_keeps_cache
}

# Without a usable cache the snapshot is still better than nothing: it loads,
# and the run says the live sources gave nothing (rc 3).
_helper_update_snapshot_no_cache() {
    on_then "$1" || return 1
    rm -f "$STUB_WEB"/*
    make_list "$STUB_WEB/ru.zone" 1100
    helper update
    [ "$status" -eq 3 ] || { echo "$1: rc $status, want 3: $stderr"; return 1; }
    local want="С ipdeny.com и ipverse свежего списка не получено, взят снимок из релиза."
    [ "$1" = manage_amneziawg_en.sh ] && want="No fresh list came from ipdeny.com or ipverse, the release snapshot is used."
    grep -qxF "$want" <<< "$stderr" || { echo "$1: no snapshot message: $stderr"; return 1; }
    [ "$(set_size $SET)" = "1100" ] || { echo "$1: set $(set_size $SET)"; return 1; }
    [ "$(grep -c '^[0-9]' "$MGMT_DIR/awg/block-ru.zone")" = "1100" ] || { echo "$1: the snapshot is not cached"; return 1; }
}
@test "helper update: no cache and only the release snapshot answers - the snapshot loads, rc 3" {
    each_manage _helper_update_snapshot_no_cache
}

# A broken cache does not stand in the way of the snapshot either.
_helper_update_snapshot_bad_cache() {
    on_then "$1" || return 1
    make_list "$MGMT_DIR/awg/block-ru.zone" 999
    rm -f "$STUB_WEB"/*
    make_list "$STUB_WEB/ru.zone" 1100
    helper update
    [ "$status" -eq 3 ] || { echo "$1: rc $status, want 3: $stderr"; return 1; }
    local want="С ipdeny.com и ipverse свежего списка не получено, взят снимок из релиза."
    [ "$1" = manage_amneziawg_en.sh ] && want="No fresh list came from ipdeny.com or ipverse, the release snapshot is used."
    grep -qxF "$want" <<< "$stderr" || { echo "$1: no snapshot message: $stderr"; return 1; }
    [ "$(set_size $SET)" = "1100" ] || { echo "$1: set $(set_size $SET)"; return 1; }
}
@test "helper update: a broken cache and only the release snapshot answers - the snapshot loads, rc 3" {
    each_manage _helper_update_snapshot_bad_cache
}

# A cache that itself came from the snapshot of an older release gives way to the
# snapshot of this one: otherwise it would stay for as long as ipdeny and ipverse
# are down.
_helper_update_snapshot_over_snapshot() {
    on_then "$1" || return 1
    make_list "$MGMT_DIR/nets" 1050
    { echo "# source: https://raw.githubusercontent.com/bivlked/amneziawg-installer/v6.3.0/cascade/ru.zone"; cat "$MGMT_DIR/nets"; } > "$MGMT_DIR/awg/block-ru.zone"
    rm -f "$STUB_WEB"/*
    make_list "$STUB_WEB/ru.zone" 1100
    helper update
    [ "$status" -eq 3 ] || { echo "$1: rc $status, want 3: $stderr"; return 1; }
    local want="С ipdeny.com и ipverse свежего списка не получено, взят снимок из релиза."
    [ "$1" = manage_amneziawg_en.sh ] && want="No fresh list came from ipdeny.com or ipverse, the release snapshot is used."
    grep -qxF "$want" <<< "$stderr" || { echo "$1: no snapshot message: $stderr"; return 1; }
    [ "$(set_size $SET)" = "1100" ] || { echo "$1: set $(set_size $SET)"; return 1; }
    head -n 1 "$MGMT_DIR/awg/block-ru.zone" | grep -qxE "# source: https://raw\.githubusercontent\.com/bivlked/amneziawg-installer/v[0-9]+\.[0-9]+\.[0-9]+/cascade/ru\.zone" \
        || { echo "$1: source line: $(head -n 1 "$MGMT_DIR/awg/block-ru.zone")"; return 1; }
    ! head -n 1 "$MGMT_DIR/awg/block-ru.zone" | grep -qF "/v6.3.0/" || { echo "$1: the old snapshot stays"; return 1; }
}
@test "helper update: a cache from an older release snapshot gives way to the current snapshot, rc 3" {
    each_manage _helper_update_snapshot_over_snapshot
}

# With a usable cache, ipdeny down and ipverse up, update takes ipverse: only the
# snapshot is held back, not every source after the first.
_helper_update_ipverse_over_cache() {
    on_then "$1" || return 1
    make_list "$MGMT_DIR/awg/block-ru.zone" 1050
    printf '<html>not a list</html>\n' > "$STUB_WEB/ru-aggregated.zone"
    make_list "$MGMT_DIR/nets" 1150
    { printf '# Country: Russia (RU)\n'; cat "$MGMT_DIR/nets"; } > "$STUB_WEB/ipv4-aggregated.txt"
    make_list "$STUB_WEB/ru.zone" 1100
    helper update
    [ "$status" -eq 0 ] || { echo "$1: rc $status, want 0: $stderr"; return 1; }
    [ "$(set_size $SET)" = "1150" ] || { echo "$1: set $(set_size $SET)"; return 1; }
    [ "$(head -n 1 "$MGMT_DIR/awg/block-ru.zone")" = "# source: https://raw.githubusercontent.com/ipverse/country-ip-blocks/master/country/ru/ipv4-aggregated.txt" ] \
        || { echo "$1: source line: $(head -n 1 "$MGMT_DIR/awg/block-ru.zone")"; return 1; }
}
@test "helper update: ipdeny down, ipverse up, a usable cache - ipverse replaces the cache" {
    each_manage _helper_update_ipverse_over_cache
}

# The source line cannot be written (a full disk): the answer counts as a failed
# source, the cache stays and the run ends with 3, so a snapshot can never become
# a cache that looks live.
_helper_source_line_fails() {
    on_then "$1" || return 1
    make_list "$MGMT_DIR/awg/block-ru.zone" 1050
    cp "$MGMT_DIR/awg/block-ru.zone" "$MGMT_DIR/cache.before"
    make_list "$STUB_WEB/ru-aggregated.zone" 1300
    make_list "$STUB_WEB/ru.zone" 1100
    export STUB_SED_FAIL=1
    helper update
    unset STUB_SED_FAIL
    [ "$status" -eq 3 ] || { echo "$1: rc $status, want 3: $stderr"; return 1; }
    cmp -s "$MGMT_DIR/cache.before" "$MGMT_DIR/awg/block-ru.zone" || { echo "$1: the cache was replaced"; return 1; }
    [ "$(set_size $SET)" = "1050" ] || { echo "$1: set $(set_size $SET)"; return 1; }
    local want="Список с https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone не записался на диск, пропускаю."
    [ "$1" = manage_amneziawg_en.sh ] && want="The list from https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone could not be written to disk, skipping."
    grep -qxF "$want" <<< "$stderr" || { echo "$1: no message: $stderr"; return 1; }
    [ -z "$(find "$MGMT_DIR/awg" -name '.block-ru.??????')" ] || { echo "$1: a temporary list stays behind"; return 1; }
}
@test "helper update: the source line cannot be written - the source counts as failed, the cache stays, rc 3" {
    each_manage _helper_source_line_fails
}

# ipset refuses the usable cache and only the snapshot answers again: the snapshot
# loads (nothing better is there), but the run says the fresh list did not come.
_helper_update_snapshot_after_failed_load() {
    on_then "$1" || return 1
    make_list "$MGMT_DIR/awg/block-ru.zone" 1050
    rm -f "$STUB_WEB"/*
    make_list "$STUB_WEB/ru.zone" 1100
    : > "$CALLS.restore_fail_once"
    helper update
    [ "$status" -eq 3 ] || { echo "$1: rc $status, want 3: $stderr"; return 1; }
    [ "$(set_size $SET)" = "1100" ] || { echo "$1: set $(set_size $SET)"; return 1; }
    [ "$(fw | head -1)" = "$RULE" ] || { echo "$1: rule: $(fw)"; return 1; }
    local want="Прежний список ipset не принял, взят снимок из релиза: свежий список не скачался."
    [ "$1" = manage_amneziawg_en.sh ] && want="ipset did not take the previous list, the release snapshot is used: a fresh list could not be downloaded."
    grep -qxF "$want" <<< "$stderr" || { echo "$1: no message: $stderr"; return 1; }
}
@test "helper update: the cache does not load and only the snapshot answers - snapshot loads, rc 3" {
    each_manage _helper_update_snapshot_after_failed_load
}

# manage reads 3 from the snapshot path as success with nothing changed.
_update_snapshot_json() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    rm -f "$STUB_WEB"/*
    make_list "$STUB_WEB/ru.zone" 1100
    manage "$1" block-ru update --json
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    [ "$(jq -r '.changed' <<< "$output")" = "false" ] || { echo "$1: '$output'"; return 1; }
    [ "$(jq -r '.in_force' <<< "$output")" = "true" ] || return 1
    [ "$(set_size $SET)" = "1200" ] || { echo "$1: set $(set_size $SET)"; return 1; }
}
@test "block-ru update --json: only the snapshot answers - changed false, the previous list in force" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _update_snapshot_json
}

_helper_extra() {
    on_then "$1" || return 1
    printf '203.0.113.0/24\n# comment\n\n198.51.100.7\nnot-a-net\n' > "$MGMT_DIR/awg/block-ru.extra"
    helper apply
    [ "$status" -eq 0 ] || return 1
    grep -qxF "203.0.113.0/24" "$CALLS.sets/$SET" || return 1
    grep -qxF "198.51.100.7" "$CALLS.sets/$SET" || return 1
    [ "$(set_size $SET)" = "1202" ] || { echo "$1: set $(set_size $SET)"; return 1; }
    [[ "$stderr" == *"not-a-net"* ]] || { echo "$1: the bad line is not named"; return 1; }
}
@test "helper: block-ru.extra adds own networks, skips and names a bad line" {
    each_manage _helper_extra
}

_helper_restore_fails() {
    on_then "$1" || return 1
    mkdir -p "$CALLS.sets"; echo "192.0.2.0/24" > "$CALLS.sets/$SET"
    export STUB_IPSET_RESTORE_FAIL=1
    helper apply
    [ "$status" -ne 0 ] || return 1
    [ "$(cat "$CALLS.sets/$SET")" = "192.0.2.0/24" ] || { echo "$1: the old set was replaced"; return 1; }
    [ ! -e "$CALLS.sets/${SET}_new" ] || { echo "$1: temporary set left"; return 1; }
    run grep -c "ipset swap" "$CALLS.ipset"
    [ "$output" = "0" ] || return 1
}
@test "helper: ipset restore fails - no swap, the old set stays, the temporary one is gone" {
    each_manage _helper_restore_fails
}

_helper_stop() {
    on_then "$1" || return 1
    printf '%s\n%s\nFORWARD -i awg0 -j ACCEPT\n' "$RULE" "$RULE" > "$CALLS.fw"
    helper stop
    [ "$status" -eq 0 ] || return 1
    [ "$(fw)" = "FORWARD -i awg0 -j ACCEPT" ] || { echo "$1: left '$(fw)'"; return 1; }
}
@test "helper stop: every copy of the rule is removed, other rules stay" {
    each_manage _helper_stop
}

_helper_reorders() {
    on_then "$1" || return 1
    # awg-quick restarted under the unit: its ACCEPT is now above our rule.
    printf 'FORWARD -i awg0 -j ACCEPT\n%s\n' "$RULE" > "$CALLS.fw"
    helper apply
    [ "$status" -eq 0 ] || return 1
    [ "$(fw | head -1)" = "$RULE" ] || { echo "$1: not on top: $(fw)"; return 1; }
    [ "$(fw | grep -cxF "$RULE")" = "1" ] || return 1
}
@test "helper apply: a rule pushed down by another rule is moved back to the top" {
    each_manage _helper_reorders
}

_helpers_same_code() {
    local a b
    setup_block_env; manage manage_amneziawg.sh block-ru on
    a=$(grep -vE '^[[:space:]]*#|echo|printf|^DIR=' "$MGMT_DIR/awg/awg-block-ru.sh" | sed -E 's/fail "[^"]*"/fail MSG/')
    rm -rf "$MGMT_DIR"
    setup_block_env; manage manage_amneziawg_en.sh block-ru on
    b=$(grep -vE '^[[:space:]]*#|echo|printf|^DIR=' "$MGMT_DIR/awg/awg-block-ru.sh" | sed -E 's/fail "[^"]*"/fail MSG/')
    [ -n "$a" ] && [ "$a" = "$b" ] || { diff <(echo "$a") <(echo "$b"); return 1; }
}
@test "the RU and EN helpers differ only in messages" {
    _helpers_same_code
}

# ---------- the installer: uninstall ----------

_uninstall_block_ru() {
    local inst="$1" d
    d=$(mktemp -d)
    mkdir -p "$d/systemd" "$d/cron" "$d/bin"
    : > "$d/systemd/awg-block-ru.service"; : > "$d/cron/awg-block-ru"
    printf '#!/bin/bash\necho "$(basename "$0") $*" >> "%s/calls"\n' "$d" > "$d/bin/systemctl"
    cp "$d/bin/systemctl" "$d/bin/ipset"
    # No rule is left in FORWARD: -C answers "absent".
    printf '#!/bin/bash\necho "iptables $*" >> "%s/calls"\nexit 1\n' "$d" > "$d/bin/iptables"
    chmod +x "$d/bin/"*
    run env PATH="$d/bin:$PATH" AWG_SYSTEMD_DIR="$d/systemd" AWG_CRON_DIR="$d/cron" bash -c '
        log() { :; }; log_warn() { :; }
        eval "$(awk "/^_uninstall_block_ru\\(\\) \\{/,/^\\}/" "$1")"
        _uninstall_block_ru' _ "$BATS_TEST_DIRNAME/../$inst"
    [ "$status" -eq 0 ] || { echo "$inst: $output"; rm -rf "$d"; return 1; }
    [ ! -e "$d/systemd/awg-block-ru.service" ] && [ ! -e "$d/cron/awg-block-ru" ] || { echo "$inst: files left"; rm -rf "$d"; return 1; }
    grep -qxF "systemctl disable --now awg-block-ru.service" "$d/calls" || { echo "$inst: $(cat "$d/calls")"; rm -rf "$d"; return 1; }
    grep -qxF "ipset destroy awg_block_ru" "$d/calls" || { echo "$inst: set not destroyed"; rm -rf "$d"; return 1; }
    rm -rf "$d"
}
@test "uninstall removes the block-ru unit, cron and set in both installers" {
    _uninstall_block_ru install_amneziawg.sh && _uninstall_block_ru install_amneziawg_en.sh
}

# ---------- review round: start order, failed reload, off against update ----------

_on_awg_down() {
    local json
    export STUB_AWG_DOWN=1
    manage "$1" block-ru on --json
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    json=$output
    [ -e "$CALLS.enabled" ] || { echo "$1: not enabled"; return 1; }
    run grep -c "systemctl restart awg-block-ru" "$CALLS"
    [ "$output" = "0" ] || { echo "$1: started while awg0 is down"; return 1; }
    [ "$(fw | grep -cF awg_block_ru)" = "0" ] || return 1
    [[ "$stderr" == *"awg0"* ]] || { echo "$1: no word on awg0: $stderr"; return 1; }
    [ "$(grep -c '^[0-9]' "$MGMT_DIR/awg/block-ru.zone")" = "1200" ] || { echo "$1: the list was not downloaded now"; return 1; }
    [ "$(jq -r '.in_force' <<< "$json")" = "false" ] || { echo "$1: in force with awg0 down: $json"; return 1; }
    manage "$1" block-ru --json
    [ "$(jq -r '.in_force' <<< "$output")" = "false" ] || return 1
    [[ "$stderr" == *"awg-quick@awg0"* ]] || { echo "$1: status names no reason: $stderr"; return 1; }
}
@test "block-ru on while awg0 is stopped: enabled, not started, the block comes with awg0" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _on_awg_down
}

_status_not_first() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    printf 'FORWARD -i awg0 -j ACCEPT\n%s\n' "$RULE" > "$CALLS.fw"
    manage "$1" block-ru --json
    [ "$status" -eq 0 ] || return 1
    [ "$(jq -r '.rule' <<< "$output")" = "true" ] || return 1
    [ "$(jq -r '.rule_first' <<< "$output")" = "false" ] || { echo "$1: '$output'"; return 1; }
    [[ "$stderr" == *"systemctl restart awg-block-ru"* ]] || { echo "$1: no warning: $stderr"; return 1; }
}
@test "block-ru status: a rule pushed down is reported, the block does not look fine" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _status_not_first
}

# "Could not check" is not "not there" (v6.8.0): iptables -C exits 1 when the
# rule is absent and 2 when its set is missing; any other code, a failed
# iptables -S or a failed ipset list mean there is no answer. The status then
# says what was not checked, in_force is null and nothing is called missing.
_unverified() {
    local s="$1" what="$2" field="$3" want_rule="$4"
    manage "$s" block-ru on
    [ "$status" -eq 0 ] || return 1
    case "$what" in
        c4)  export STUB_IPT_C_RC=4 ;;
        s4)  export STUB_IPT_S_RC=4 ;;
        set) export STUB_IPSET_LIST_FAIL=one ;;
        all) export STUB_IPSET_LIST_FAIL=all ;;
    esac
    manage "$s" block-ru --json
    unset STUB_IPT_C_RC STUB_IPT_S_RC STUB_IPSET_LIST_FAIL
    [ "$status" -eq 0 ] || { echo "$s $what: status $status: $stderr"; return 1; }
    [ "$(jq -r '.in_force' <<< "$output")" = "null" ] || { echo "$s $what: '$output'"; return 1; }
    [ "$(jq -r ".$field" <<< "$output")" = "null" ] || { echo "$s $what: $field: '$output'"; return 1; }
    [ "$(jq -r '.rule' <<< "$output")" = "$want_rule" ] || { echo "$s $what: rule: '$output'"; return 1; }
    [ "$(jq -r '.unverified | type' <<< "$output")" = "string" ] || { echo "$s $what: '$output'"; return 1; }
    # the reason says it could not check, and never that the rule or set is missing
    [[ "$stderr" == *"block-ru"* ]] || { echo "$s $what: no rerun hint: $stderr"; return 1; }
    [[ "$stderr" != *"правила в FORWARD нет"* && "$stderr" != *"there is no rule in FORWARD"* ]] || { echo "$s $what: called missing: $stderr"; return 1; }
    [[ "$stderr" != *"не первым"* && "$stderr" != *"not first in FORWARD"* ]] || { echo "$s $what: called not first: $stderr"; return 1; }
    [[ "$stderr" != *"пуст"* && "$stderr" != *"set is empty"* ]] || { echo "$s $what: called empty: $stderr"; return 1; }
    if [[ "$s" == *_en.sh ]]; then [[ "$stderr" == *"could not check"* ]]; else [[ "$stderr" == *"проверить не удалось"* ]]; fi \
        || { echo "$s $what: $stderr"; return 1; }
}
_unverified_all() {
    _unverified "$1" c4 rule null || return 1
    setup_block_env; _unverified "$1" s4 rule_first true || return 1
    setup_block_env; _unverified "$1" set networks true || return 1
    setup_block_env; _unverified "$1" all networks true
}
@test "block-ru status: a probe that did not answer is unverified (null), not missing" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _unverified_all
}

# The same answers when nothing is wrong: rc 1 means absent, rc 2 with the set
# gone means absent too, and the verdict stays a plain false.
_absent_is_false() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    : > "$CALLS.fw"
    manage "$1" block-ru --json
    [ "$(jq -c '[.rule, .in_force, .unverified]' <<< "$output")" = '[false,false,null]' ] || { echo "$1: '$output'"; return 1; }
    rm -f "$CALLS.sets/$SET"
    STUB_IPT_C_RC=2 manage "$1" block-ru --json
    [ "$(jq -c '[.rule, .in_force, .networks, .unverified]' <<< "$output")" = '[false,false,0,null]' ] || { echo "$1 rc2: '$output'"; return 1; }
}
@test "block-ru status: a rule that is not there (rc 1, or rc 2 with no set) stays false, nothing unverified" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _absent_is_false
}

# iptables-nft 1.8.10 under WSL2 answers -S of a missing chain with code 0
# and no output. ACCEPT above the rule must still count as letting clients
# through, not as an empty, harmless chain.
_nft_rc0_accept() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    printf 'FORWARD -i awg0 -j ACCEPT\n%s\n' "$RULE" > "$CALLS.fw"
    STUB_IPT_NFT_RC0=1 manage "$1" block-ru --json
    [ "$(jq -c '[.rule_first, .in_force, .unverified]' <<< "$output")" = '[false,false,null]' ] || { echo "$1: '$output'"; return 1; }
}
@test "block-ru status: ACCEPT above the rule is caught when iptables-nft says rc 0 for a missing chain" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _nft_rc0_accept
}

# block-ru off on a server where the rule could not be checked must not say
# "already off" and must not say "removed" either: iptables and ipset did not
# answer, so nothing is known to be gone. It fails and asks to run it again.
_off_unverified() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    rm -f "$MGMT_DIR/systemd/awg-block-ru.service" "$MGMT_DIR/cron/awg-block-ru" "$MGMT_DIR/awg/awg-block-ru.sh"
    [ ! -e "$MGMT_DIR/systemd/awg-block-ru.service" ] && [ ! -e "$MGMT_DIR/awg/awg-block-ru.sh" ] || { echo "$1: files left"; return 1; }
    STUB_IPT_C_RC=4 STUB_IPSET_LIST_FAIL=all manage "$1" block-ru off --yes
    [[ "$stderr$output" != *"и так выключен"* && "$stderr$output" != *"already off"* ]] || { echo "$1: claimed off: $stderr"; return 1; }
    [ "$status" -ne 0 ] || { echo "$1: rc 0 for an unchecked removal: $stderr"; return 1; }
    [[ "$stderr$output" != *"Запрет снят"* && "$stderr$output" != *"Block removed"* ]] || { echo "$1: claimed removed: $stderr"; return 1; }
    [[ "$stderr" == *"manage block-ru off"* ]] || { echo "$1: no rerun hint: $stderr"; return 1; }
    # it did try: the removal went through iptables -C of the rule
    grep -q -- "-C $RULE" "$CALLS.ipt" || { echo "$1: no -C call"; return 1; }
    # once iptables and ipset answer again, the same command removes it and says so
    manage "$1" block-ru off --yes
    [ "$status" -eq 0 ] || { echo "$1: second off: $stderr"; return 1; }
    [[ "$stderr$output" == *"Запрет снят"* || "$stderr$output" == *"Block removed"* ]] || { echo "$1: $stderr"; return 1; }
    run grep -cxF -- "$RULE" "$CALLS.fw"
    [ "$output" = "0" ] || { echo "$1: rule left"; return 1; }
    [ ! -e "$CALLS.sets/$SET" ] || { echo "$1: set left"; return 1; }
}
@test "block-ru off: an unverified rule is neither already off nor reported removed" {
    each_manage _off_unverified
}

# The unit is gone, and the one probe that could show a leftover did not answer
# (iptables -C with no set; ipset list with no rule): leftover is unknown (null),
# check counts a warning and nobody calls the ban off. With the set or the rule
# known to be there, leftover is plainly true (_leftover_named).
_left_unverified() {
    local what
    for what in c4 all; do
        manage "$1" block-ru on
        [ "$status" -eq 0 ] || return 1
        rm -f "$MGMT_DIR/systemd/awg-block-ru.service" "$MGMT_DIR/cron/awg-block-ru" "$MGMT_DIR/awg/awg-block-ru.sh"
        case "$what" in
            c4)  rm -f "$CALLS.sets/$SET"; export STUB_IPT_C_RC=4 ;;
            all) : > "$CALLS.fw"; export STUB_IPSET_LIST_FAIL=all ;;
        esac
        manage "$1" block-ru --json
        [ "$(jq -c '[.enabled, .leftover, (.unverified | type)]' <<< "$output")" = '[false,null,"string"]' ] || { echo "$1 $what: '$output'"; return 1; }
        manage "$1" check --json
        [ "$(jq -c '[.block_ru.enabled, .block_ru.leftover, (.block_ru.unverified | type)]' <<< "$output")" = '[false,null,"string"]' ] || { echo "$1 $what check: '$output'"; return 1; }
        manage "$1" block-ru
        [[ "$output$stderr" != *"выключен (включить"* && "$output$stderr" != *"not blocked (to block"* ]] || { echo "$1 $what status: $output $stderr"; return 1; }
        manage "$1" diagnose
        [[ "$output$stderr" != *"block-ru выключен: российские адреса клиентам открыты"* && "$output$stderr" != *"block-ru is off: Russian addresses are open"* ]] \
            || { echo "$1 $what: diagnose calls it off: $output"; return 1; }
        if [[ "$1" == *_en.sh ]]; then [[ "$output$stderr" == *"could not check"* ]]; else [[ "$output$stderr" == *"проверить не удалось"* ]]; fi \
            || { echo "$1 $what diagnose: $output $stderr"; return 1; }
        unset STUB_IPT_C_RC STUB_IPSET_LIST_FAIL
        setup_block_env
    done
}
@test "block-ru: a leftover rule that cannot be checked is null in status, check and diagnose, not off" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _left_unverified
}

# FORWARD answers, but -S of the chain above our rule fails (the xtables lock):
# rule_first is unknown, not "not first".
_chain_s_fails() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    printf 'FORWARD -j DOCKER-USER\n%s\n' "$RULE" > "$CALLS.fw"
    printf '%s\n' '-j RETURN' > "$CALLS.chain.DOCKER-USER"
    # control: the chain answers and is harmless, so the rule counts as first
    manage "$1" block-ru --json
    [ "$(jq -c '[.rule_first, .in_force]' <<< "$output")" = '[true,true]' ] || { echo "$1 control: '$output'"; return 1; }
    STUB_IPT_S_RC_CHAIN=DOCKER-USER manage "$1" block-ru --json
    [ "$(jq -c '[.rule, .rule_first, .in_force, (.unverified | type)]' <<< "$output")" = '[true,null,null,"string"]' ] || { echo "$1: '$output'"; return 1; }
    [[ "$stderr" != *"не первым"* && "$stderr" != *"not first in FORWARD"* ]] || { echo "$1: called not first: $stderr"; return 1; }
}
@test "block-ru status: a chain above the rule that cannot be read leaves rule_first unknown" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _chain_s_fails
}

# Docker on the server (v6.3.13): dockerd starts after awg-block-ru and puts its
# own jumps on top of FORWARD. Status judges every rule above ours by what it
# holds, never by the chain name: a non-negated docker0/br-* match, DROP,
# REJECT, RETURN inside a subchain and a jump into a chain made only of such
# rules cannot let a client through to a Russian address. Anything else must
# still warn: ACCEPT, a rule of the user in any chain, a negated bridge match, a
# missing chain, RETURN in FORWARD itself, a bridge name hidden in a comment.

# _status_with <manage> <rules file content> : on, then FORWARD as given, then status
_status_with() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    printf '%s' "$2" > "$CALLS.fw"
    manage "$1" block-ru --json
    [ "$status" -eq 0 ] || return 1
    json="$output"
}

# _docker29_chains : the chains Docker 29.1 creates (measured on a stand 28 nov)
_docker29_chains() {
    : > "$CALLS.chain.DOCKER-USER"
    printf -- '%s\n' '-j DOCKER-CT' '-j DOCKER-INTERNAL' '-j DOCKER-BRIDGE' '-i docker0 -j ACCEPT' \
        > "$CALLS.chain.DOCKER-FORWARD"
    printf -- '%s\n' '-o docker0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT' > "$CALLS.chain.DOCKER-CT"
    : > "$CALLS.chain.DOCKER-INTERNAL"
    printf -- '%s\n' '-o docker0 -j DOCKER' > "$CALLS.chain.DOCKER-BRIDGE"
}

# _in_force <manage> <what> : the rule counts as first and the block as in force
_in_force() {
    [ "$(jq -r '.rule_first' <<< "$json")" = "true" ] || { echo "$1 ($2): '$json'"; return 1; }
    [ "$(jq -r '.in_force' <<< "$json")" = "true" ] || { echo "$1 ($2): '$json'"; return 1; }
    [[ "$stderr" != *"restart awg-block-ru"* ]] || { echo "$1 ($2): false alarm: $stderr"; return 1; }
}

_docker29_above() {
    _docker29_chains
    _status_with "$1" "$(printf 'FORWARD -j DOCKER-USER\nFORWARD -j DOCKER-FORWARD\n%s\nFORWARD -i awg0 -o awg0 -j DROP\nFORWARD -i awg0 -j ACCEPT\n' "$RULE")
" || return 1
    _in_force "$1" "docker 29" || return 1
    # DOCKER-USER with the RETURN older dockerd writes is the same
    printf -- '-j RETURN\n' > "$CALLS.chain.DOCKER-USER"
    manage "$1" block-ru --json
    [ "$status" -eq 0 ] || return 1
    json="$output"
    _in_force "$1" "DOCKER-USER with RETURN" || return 1
    # client isolation (DROP) above the rule lets nothing through either
    _status_with "$1" "$(printf 'FORWARD -j DOCKER-USER\nFORWARD -i awg0 -o awg0 -j DROP\n%s\n' "$RULE")
" || return 1
    _in_force "$1" "DROP above"
}
@test "block-ru status: Docker 29 rules above the rule are no reason for alarm" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _docker29_above
}

_docker_old_above() {
    printf -- '-j RETURN\n' > "$CALLS.chain.DOCKER-USER"
    printf -- '%s\n' '-i docker0 ! -o docker0 -j DOCKER-ISOLATION-STAGE-2' '-j RETURN' \
        > "$CALLS.chain.DOCKER-ISOLATION-STAGE-1"
    _status_with "$1" "$(printf '%s\n' \
        'FORWARD -j DOCKER-USER' \
        'FORWARD -j DOCKER-ISOLATION-STAGE-1' \
        'FORWARD -o docker0 -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT' \
        'FORWARD -o docker0 -j DOCKER' \
        'FORWARD -i docker0 ! -o docker0 -j ACCEPT' \
        'FORWARD -i docker0 -o docker0 -j ACCEPT' \
        'FORWARD -o br-1a2b3c4d5e6f -j DOCKER' \
        "$RULE" \
        'FORWARD -i awg0 -j ACCEPT')
" || return 1
    _in_force "$1" "older docker"
}
@test "block-ru status: the older Docker layout above the rule is no reason for alarm" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _docker_old_above
}

# _still_warns <manage> <what> : the rule is not counted first, status warns
_still_warns() {
    [ "$(jq -r '.rule_first' <<< "$json")" = "false" ] || { echo "$1 ($2): '$json'"; return 1; }
    [ "$(jq -r '.in_force' <<< "$json")" = "false" ] || { echo "$1 ($2): '$json'"; return 1; }
    [[ "$stderr" == *"systemctl restart awg-block-ru"* ]] || { echo "$1 ($2): no warning: $stderr"; return 1; }
}

_passing_rules_warn() {
    _docker29_chains
    # the real order after awg0 restarts under Docker: harmless jumps, then the
    # ACCEPT from PostUp, then the rule
    _status_with "$1" "$(printf 'FORWARD -j DOCKER-USER\nFORWARD -j DOCKER-FORWARD\nFORWARD -i awg0 -j ACCEPT\n%s\n' "$RULE")
" || return 1
    _still_warns "$1" "ACCEPT below the docker jumps" || return 1
    _status_with "$1" "$(printf 'FORWARD -j DOCKER-USER\nFORWARD -i awg0 -j ACCEPT\nFORWARD -j DOCKER-FORWARD\n%s\n' "$RULE")
" || return 1
    _still_warns "$1" "ACCEPT between the docker jumps" || return 1
    # a rule of the user in DOCKER-USER
    printf -- '-i awg0 -j ACCEPT\n-j RETURN\n' > "$CALLS.chain.DOCKER-USER"
    _status_with "$1" "$(printf 'FORWARD -j DOCKER-USER\n%s\n' "$RULE")
" || return 1
    _still_warns "$1" "DOCKER-USER rule" || return 1
    # someone else's ACCEPT inside DOCKER-FORWARD: the chain name proves nothing
    _docker29_chains
    printf -- '-i awg0 -j ACCEPT\n' >> "$CALLS.chain.DOCKER-FORWARD"
    _status_with "$1" "$(printf 'FORWARD -j DOCKER-FORWARD\n%s\n' "$RULE")
" || return 1
    _still_warns "$1" "ACCEPT inside DOCKER-FORWARD" || return 1
    # the same one level deeper
    _docker29_chains
    printf -- '-i awg0 -j ACCEPT\n' >> "$CALLS.chain.DOCKER-INTERNAL"
    _status_with "$1" "$(printf 'FORWARD -j DOCKER-FORWARD\n%s\n' "$RULE")
" || return 1
    _still_warns "$1" "ACCEPT in a nested chain" || return 1
    # the jump is there but the chain is not
    rm -f "$CALLS.chain.DOCKER-USER"
    _status_with "$1" "$(printf 'FORWARD -j DOCKER-USER\n%s\n' "$RULE")
" || return 1
    _still_warns "$1" "no DOCKER-USER chain" || return 1
    # a negated bridge match takes everything that is not docker0
    _status_with "$1" "$(printf 'FORWARD ! -o docker0 -j ACCEPT\n%s\n' "$RULE")
" || return 1
    _still_warns "$1" "negated match" || return 1
    # a bridge name inside a comment is no bridge match
    _status_with "$1" "$(printf 'FORWARD -i awg0 -m comment --comment "allow -o docker0 traffic" -j ACCEPT\n%s\n' "$RULE")
" || return 1
    _still_warns "$1" "bridge name in a comment" || return 1
    # RETURN in FORWARD itself hands the packet to the chain policy
    _status_with "$1" "$(printf 'FORWARD -i awg0 -j RETURN\n%s\n' "$RULE")
" || return 1
    _still_warns "$1" "RETURN in FORWARD" || return 1
    # goto from FORWARD itself never comes back to the rule below it, even
    # when the chain it goes to holds only RETURN
    printf -- '-j RETURN
' > "$CALLS.chain.MY-GOTO"
    _status_with "$1" "$(printf 'FORWARD -i awg0 -g MY-GOTO
%s
' "$RULE")
" || return 1
    _still_warns "$1" "goto from FORWARD" || return 1
    # a goto inside a subchain reached by -j returns to FORWARD: harmless
    printf -- '-g MY-GOTO
' > "$CALLS.chain.MY-JUMP"
    _status_with "$1" "$(printf 'FORWARD -j MY-JUMP
%s
' "$RULE")
" || return 1
    _in_force "$1" "goto inside a subchain" || return 1
    # a chain whose name iptables prints in quotes is still judged, not lost
    printf -- '-j ACCEPT
' > "$CALLS.chain.\"PASS\""
    _status_with "$1" "$(printf 'FORWARD -i awg0 -j "PASS"
%s
' "$RULE")
" || return 1
    _still_warns "$1" "quoted chain name" || return 1
    # a bridge name in a quoted value other than a comment proves nothing either
    _status_with "$1" "$(printf 'FORWARD -i awg0 -m string --string " -o docker0 " --algo bm -j ACCEPT
%s
' "$RULE")
" || return 1
    _still_warns "$1" "bridge name in a quoted value" || return 1
    # a target word inside a quoted value is not the target of the rule
    _status_with "$1" "$(printf 'FORWARD -i awg0 -m string --string " -j DROP " --algo bm -j ACCEPT\n%s\n' "$RULE")
" || return 1
    _still_warns "$1" "target word in a quoted value" || return 1
    # a built-in target that is not DROP or REJECT
    _status_with "$1" "$(printf 'FORWARD -i awg0 -j LOG\n%s\n' "$RULE")
" || return 1
    _still_warns "$1" "LOG target"
}
@test "block-ru status: rules above that can pass clients still warn, with Docker too" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _passing_rules_warn
}

_extra_out_of_range() {
    on_then "$1" || return 1
    printf '203.0.113.0/24\n203.0.113.7/99\n' > "$MGMT_DIR/awg/block-ru.extra"
    helper apply
    [ "$status" -eq 0 ] || { echo "$1: one bad extra line broke the load: $stderr"; return 1; }
    [ "$(set_size $SET)" = "1201" ] || { echo "$1: set $(set_size $SET)"; return 1; }
    [[ "$stderr" == *"203.0.113.7/99"* ]] || return 1
    [ "$(fw | head -1)" = "$RULE" ] || return 1
}
@test "helper: an extra line ipset refuses is skipped, the rest loads" {
    each_manage _extra_out_of_range
}

_failed_load_keeps_block() {
    on_then "$1" || return 1
    mkdir -p "$CALLS.sets"; echo "192.0.2.0/24" > "$CALLS.sets/$SET"
    printf 'FORWARD -i awg0 -j ACCEPT\n' > "$CALLS.fw"
    export STUB_IPSET_RESTORE_FAIL=1
    helper apply
    [ "$status" -ne 0 ] || return 1
    [ "$(fw | head -1)" = "$RULE" ] || { echo "$1: the old set is not enforced: $(fw)"; return 1; }
}
@test "helper: the load fails - the rule goes back on the previous set and the run still fails" {
    each_manage _failed_load_keeps_block
}

_helper_after_off() {
    on_then "$1" || return 1
    cp "$MGMT_DIR/awg/awg-block-ru.sh" "$MGMT_DIR/copy.sh"
    rm -f "$MGMT_DIR/awg/awg-block-ru.sh"
    run --separate-stderr "$MGMT_DIR/copy.sh" update
    [ "$status" -eq 4 ] || { echo "$1: rc $status, want 4"; return 1; }
    [ "$(fw | grep -cF awg_block_ru)" = "0" ] || { echo "$1: a run after off put the rule back"; return 1; }
    [ ! -e "$CALLS.sets/$SET" ] || { echo "$1: a run after off created the set"; return 1; }
}
@test "helper: a run that gets the lock after off (helper removed) changes nothing" {
    each_manage _helper_after_off
}

# ---------- review round 2: early exits keep the block, off without the lock ----------

_no_list_keeps_block() {
    on_then "$1" || return 1
    mkdir -p "$CALLS.sets"; make_list "$CALLS.sets/$SET" 1100
    printf 'FORWARD -i awg0 -j ACCEPT\n' > "$CALLS.fw"
    rm -f "$STUB_WEB"/*
    helper apply
    [ "$status" -ne 0 ] || return 1
    [ "$(fw | head -1)" = "$RULE" ] || { echo "$1: the set in memory is not enforced: $(fw)"; return 1; }
    rm -f "$CALLS.fw"; printf 'FORWARD -i awg0 -j ACCEPT\n' > "$CALLS.fw"
    helper update
    [ "$status" -ne 0 ] || return 1
    [ "$(fw | head -1)" = "$RULE" ] || { echo "$1: update: not enforced: $(fw)"; return 1; }
}
@test "helper: no list on disk and none downloaded - the set in memory keeps the block, the run fails" {
    each_manage _no_list_keeps_block
}

_off_without_lock() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    export STUB_FLOCK_FAIL=1
    manage "$1" block-ru off
    [ "$status" -ne 0 ] || { echo "$1: off succeeded without the lock"; return 1; }
    [ -e "$MGMT_DIR/awg/awg-block-ru.sh" ] || { echo "$1: files removed without the lock"; return 1; }
    [ -e "$AWG_SYSTEMD_DIR/awg-block-ru.service" ] || { echo "$1: unit removed without the lock"; return 1; }
    # the weekly cron job would restart the disabled unit and bring the block back
    [ ! -e "$AWG_CRON_DIR/awg-block-ru" ] || { echo "$1: cron job left after a failed off"; return 1; }
    [[ "$stderr" == *"block-ru off"* ]] || { echo "$1: no hint to repeat: $stderr"; return 1; }
}
@test "block-ru off cannot take the helper lock: only the cron job goes, the rest stays and it says to repeat" {
    each_manage _off_without_lock
}

# ---------- review round 3 ----------

# A list that passes the shape check but has a network ipset refuses would go
# to the cache and never load after a reboot: it is refused at download.
_strict_list() {
    local bad
    for bad in '300.1.2.0/24' '10.0.0.0/0' '10.0.0.0/33' '1.2.3.256/24' '0.0.0.0/1' '10.0.0.0/7'; do
        make_list "$STUB_WEB/ru-aggregated.zone" 1200
        on_then "$1" || return 1
        make_list "$STUB_WEB/ru-aggregated.zone" 1200
        echo "$bad" >> "$STUB_WEB/ru-aggregated.zone"
        rm -f "$STUB_WEB/ru.zone"
        helper apply
        [ "$status" -ne 0 ] || { echo "$1: '$bad' accepted"; return 1; }
        [ ! -e "$MGMT_DIR/awg/block-ru.zone" ] || { echo "$1: '$bad' went to the cache"; return 1; }
    done
}
@test "helper: a list with an octet over 255 or a prefix under 8 or over 32 is refused and not cached" {
    each_manage _strict_list
}

# The shortest prefix in the real lists is /13 (ipdeny and ipverse, 26 nov 2026). A source
# that adds 0.0.0.0/1 next to 1000 good lines would otherwise close the internet to
# every client; /8 is still accepted.
_prefix_8_accepted() {
    on_then "$1" || return 1
    make_list "$STUB_WEB/ru-aggregated.zone" 1200
    echo "11.0.0.0/8" >> "$STUB_WEB/ru-aggregated.zone"
    helper apply
    [ "$status" -eq 0 ] || { echo "$1: a /8 refused: $stderr"; return 1; }
    [ "$(set_size $SET)" = "1201" ] || { echo "$1: set $(set_size $SET)"; return 1; }
}
@test "helper: a /8 network in the list is accepted" {
    each_manage _prefix_8_accepted
}

_strict_extra() {
    on_then "$1" || return 1
    printf '203.0.113.0/24\n300.1.1.1\n10.0.0.0/0\n10.1.0.0/33\n' > "$MGMT_DIR/awg/block-ru.extra"
    helper apply
    [ "$status" -eq 0 ] || return 1
    [ "$(set_size $SET)" = "1201" ] || { echo "$1: set $(set_size $SET)"; return 1; }
    local l
    for l in 300.1.1.1 10.0.0.0/0 10.1.0.0/33; do
        [[ "$stderr" == *"$l"* ]] || { echo "$1: '$l' not named"; return 1; }
    done
}
@test "helper: own networks with a bad octet or prefix are skipped and named" {
    each_manage _strict_extra
}

# A network wider than /8 in the own list is skipped too, and the message says
# why: "not an IPv4 address or network" would be wrong for 10.0.0.0/7.
_extra_wider_than_8() {
    on_then "$1" || return 1
    printf '203.0.113.0/24\n10.0.0.0/7\n' > "$MGMT_DIR/awg/block-ru.extra"
    helper apply
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    [ "$(set_size $SET)" = "1201" ] || { echo "$1: set $(set_size $SET)"; return 1; }
    grep -F "10.0.0.0/7" <<< "$stderr" | grep -qF "/8" || { echo "$1: the /8 floor is not named: $stderr"; return 1; }
}
@test "helper: an own network wider than /8 is skipped with the /8 floor named" {
    each_manage _extra_wider_than_8
}

# ---------- the helper follows manage updates ----------

# block-ru was turned on by an older manage: the helper on disk is the old text
# (here: without ipverse). Any manage command afterwards rewrites it to the text
# of this version, since cron and the unit run the helper directly.
_helper_refreshed() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || { echo "$1: on failed: $stderr"; return 1; }
    sed -i 's| https://raw.githubusercontent.com/ipverse/country-ip-blocks/master/country/ru/ipv4-aggregated.txt||' "$MGMT_DIR/awg/awg-block-ru.sh"
    ! grep -qF "ipverse/country-ip-blocks" "$MGMT_DIR/awg/awg-block-ru.sh" || { echo "$1: the old helper was not prepared"; return 1; }
    manage "$1" list
    [ "$status" -eq 0 ] || { echo "$1: list failed: $stderr"; return 1; }
    grep -qF "ipverse/country-ip-blocks" "$MGMT_DIR/awg/awg-block-ru.sh" || { echo "$1: the helper was not rewritten"; return 1; }
    [ -x "$MGMT_DIR/awg/awg-block-ru.sh" ] || { echo "$1: the rewritten helper is not executable"; return 1; }
    grep -qF "awg-block-ru" <<< "$output$stderr" || { echo "$1: the rewrite is not reported"; return 1; }
    # the same text again: nothing to report the second time
    manage "$1" list
    ! grep -qF "awg-block-ru" <<< "$output$stderr" || { echo "$1: an unchanged helper was reported again"; return 1; }
}
@test "an older block-ru helper is rewritten by the next manage command" {
    each_manage _helper_refreshed
}

# The render breaks half way (a full disk): the cut file must not replace the
# helper that cron and the unit run, and no temporary file stays behind.
_helper_cut_render_kept() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || { echo "$1: on failed: $stderr"; return 1; }
    sed -i 's| https://raw.githubusercontent.com/ipverse/country-ip-blocks/master/country/ru/ipv4-aggregated.txt||' "$MGMT_DIR/awg/awg-block-ru.sh"
    cp "$MGMT_DIR/awg/awg-block-ru.sh" "$MGMT_DIR/helper.before"
    # sed that writes the first 200 bytes and fails, only for the helper render
    printf '#!/bin/bash\nif [[ "$*" == *@@DIR@@* ]]; then %s "$@" | head -c 200; exit 4; fi\nexec %s "$@"\n' \
        "$(PATH=/usr/bin:/bin command -v sed)" "$(PATH=/usr/bin:/bin command -v sed)" > "$MGMT_DIR/bin/sed"
    chmod +x "$MGMT_DIR/bin/sed"
    manage "$1" list
    rm -f "$MGMT_DIR/bin/sed"
    [ "$status" -eq 0 ] || { echo "$1: list failed: $stderr"; return 1; }
    cmp -s "$MGMT_DIR/awg/awg-block-ru.sh" "$MGMT_DIR/helper.before" || { echo "$1: the helper was replaced by a cut render"; return 1; }
    grep -qF "awg-block-ru.sh" <<< "$stderr" || { echo "$1: no warning: $stderr"; return 1; }
    [ -z "$(find "$MGMT_DIR/awg" -name '.awg-block-ru.*')" ] || { echo "$1: a temporary file stayed"; return 1; }
}
@test "a helper render that breaks half way does not replace the helper" {
    each_manage _helper_cut_render_kept
}

_helper_not_created() {
    manage "$1" list
    [ "$status" -eq 0 ] || { echo "$1: list failed: $stderr"; return 1; }
    [ ! -e "$MGMT_DIR/awg/awg-block-ru.sh" ] || { echo "$1: a helper appeared on a server without block-ru"; return 1; }
}
@test "manage on a server without block-ru does not create the helper" {
    each_manage _helper_not_created
}

_refetch_after_failed_load() {
    on_then "$1" || return 1
    make_list "$MGMT_DIR/awg/block-ru.zone" 1050
    : > "$CALLS.restore_fail_once"
    : > "$CALLS.curl"
    helper apply
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    [ -s "$CALLS.curl" ] || { echo "$1: no fresh download after a failed load"; return 1; }
    [ "$(set_size $SET)" = "1200" ] || return 1
    [ "$(fw | head -1)" = "$RULE" ] || return 1
    # the list that loaded replaces the cache ipset refused
    cmp -s <(sed 1d "$MGMT_DIR/awg/block-ru.zone") "$STUB_WEB/ru-aggregated.zone" || { echo "$1: the refused cache was kept"; return 1; }
    run bash -c "ls -A '$MGMT_DIR/awg' | grep -E '^\.block-ru\.[A-Za-z0-9]{6}$'"
    [ -z "$output" ] || { echo "$1: temporary file left: $output"; return 1; }
}
@test "helper apply: the cached list does not load - a fresh one is downloaded once and loaded" {
    each_manage _refetch_after_failed_load
}

_on_awg_down_no_list() {
    export STUB_AWG_DOWN=1
    rm -f "$STUB_WEB"/*
    manage "$1" block-ru on
    [ "$status" -ne 0 ] || { echo "$1: on succeeded with no list"; return 1; }
    [ ! -e "$AWG_SYSTEMD_DIR/awg-block-ru.service" ] || { echo "$1: unit left"; return 1; }
    [ ! -e "$CALLS.enabled" ] || return 1
}
@test "block-ru on while awg0 is stopped and no list can be downloaded: refused, nothing left" {
    each_manage _on_awg_down_no_list
}

_update_inactive() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    rm -f "$CALLS.active"
    : > "$CALLS.curl"
    manage "$1" block-ru update
    [ "$status" -ne 0 ] || return 1
    [ ! -s "$CALLS.curl" ] || { echo "$1: downloaded with the unit inactive"; return 1; }
    [[ "$stderr" == *"systemctl restart awg-block-ru"* ]] || { echo "$1: no way out: $stderr"; return 1; }
}
@test "block-ru update with the unit not running: refused with the way to bring it up" {
    each_manage _update_inactive
}

_update_kept_old() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    rm -f "$STUB_WEB"/*
    manage "$1" block-ru update --json
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    [ "$(jq -r '.changed' <<< "$output")" = "false" ] || { echo "$1: '$output'"; return 1; }
    [ "$(jq -r '.in_force' <<< "$output")" = "true" ] || return 1
    [ "$(set_size $SET)" = "1200" ] || return 1
}
@test "block-ru update: nothing downloaded - success with changed false, the previous list in force" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _update_kept_old
}

_reon_fails_keeps_block() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || return 1
    rm -f "$STUB_WEB"/* "$MGMT_DIR/awg/block-ru.zone"
    manage "$1" block-ru on
    [ "$status" -ne 0 ] || { echo "$1: second on succeeded with no list"; return 1; }
    local f
    for f in "$AWG_SYSTEMD_DIR/awg-block-ru.service" "$AWG_CRON_DIR/awg-block-ru" "$MGMT_DIR/awg/awg-block-ru.sh"; do
        [ -e "$f" ] || { echo "$1: $f removed by a failed second on"; return 1; }
    done
    [ -e "$CALLS.enabled" ] || return 1
    [ "$(fw | head -1)" = "$RULE" ] || { echo "$1: the block was lifted: $(fw)"; return 1; }
    [ "$(set_size $SET)" = "1200" ] || return 1
}
@test "block-ru on again on a server where it is on: a failed start keeps the block and the files" {
    each_manage _reon_fails_keeps_block
}

_off_drains_leftover() {
    printf '%s\n%s\n' "$RULE" "$RULE" > "$CALLS.fw"
    mkdir -p "$CALLS.sets"; echo "192.0.2.0/24" > "$CALLS.sets/$SET"
    manage "$1" block-ru off --json
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    [ "$(fw | grep -cF awg_block_ru)" = "0" ] || { echo "$1: rule left: $(fw)"; return 1; }
    [ ! -e "$CALLS.sets/$SET" ] || return 1
    [ "$(jq -r '.changed' <<< "$output")" = "true" ] || return 1
}
@test "block-ru off with no files but a leftover rule and set: both are removed" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _off_drains_leftover
}

_apt_retry() {
    mv "$MGMT_DIR/bin/ipset" "$MGMT_DIR/ipset.real"
    export STUB_IPSET_REAL="$MGMT_DIR/ipset.real" STUB_APT_NEEDS_UPDATE=1
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    [ "$(awk '{print ($2 == "update") ? "update" : "install"}' "$CALLS.apt" | paste -sd' ' -)" = "install update install" ] \
        || { echo "$1: apt calls: $(cat "$CALLS.apt")"; return 1; }
    [ "$(fw | head -1)" = "$RULE" ] || return 1
}
@test "block-ru on: ipset install fails on stale lists - apt-get update, then the install goes through" {
    each_manage _apt_retry
}

# apt-get under timeout with a terminal on stdin: timeout puts itself and apt in a
# new process group, a background one for the terminal; apt puts the terminal in raw mode for dpkg and then hangs on
# giving it back until timeout kills it (5 minutes, the terminal left raw; D#418).
# Every apt-get call gets /dev/null as stdin, whatever manage itself reads from.
_apt_stdin_null() {
    mv "$MGMT_DIR/bin/ipset" "$MGMT_DIR/ipset.real"
    export STUB_IPSET_REAL="$MGMT_DIR/ipset.real" STUB_APT_NEEDS_UPDATE=1
    printf 'y\n' > "$MGMT_DIR/stdin.txt"
    manage "$1" block-ru on < "$MGMT_DIR/stdin.txt"
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    [ "$(grep -c . "$CALLS.apt_stdin")" = "3" ] || { echo "$1: apt calls: $(cat "$CALLS.apt_stdin" 2>&1)"; return 1; }
    [ "$(grep -cvxF /dev/null "$CALLS.apt_stdin")" = "0" ] || { echo "$1: apt stdin: $(cat "$CALLS.apt_stdin")"; return 1; }
}
@test "block-ru on: every apt-get call reads /dev/null, not the caller's stdin" {
    each_manage _apt_stdin_null
}

# The install ran into the 300 s limit (rc 124 from timeout): no second round of
# update and install (another ten minutes), and the message points at dpkg, which
# a kill in the middle can leave half configured.
_apt_timeout_no_retry() {
    mv "$MGMT_DIR/bin/ipset" "$MGMT_DIR/ipset.real"
    export STUB_IPSET_REAL="$MGMT_DIR/ipset.real" STUB_APT_TIMEOUT=1
    manage "$1" block-ru on
    [ "$status" -ne 0 ] || { echo "$1: succeeded without ipset"; return 1; }
    [ "$(grep -c . "$CALLS.apt")" = "1" ] || { echo "$1: apt calls: $(cat "$CALLS.apt")"; return 1; }
    [[ "$stderr" == *"dpkg --configure -a"* ]] || { echo "$1: no dpkg hint: $stderr"; return 1; }
    [ ! -e "$AWG_SYSTEMD_DIR/awg-block-ru.service" ] || return 1
}
@test "block-ru on: the ipset install times out - no retry, the message points at dpkg" {
    each_manage _apt_timeout_no_retry
}

# apt was killed by the timeout after ipset was already unpacked (in the
# triggers): the binary is there, so block-ru goes on, with a warning to finish
# the interrupted dpkg run.
_apt_timeout_ipset_there() {
    mv "$MGMT_DIR/bin/ipset" "$MGMT_DIR/ipset.real"
    export STUB_IPSET_REAL="$MGMT_DIR/ipset.real" STUB_APT_TIMEOUT_AFTER_UNPACK=1
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || { echo "$1: failed with ipset in place: $stderr"; return 1; }
    [[ "$stderr" == *"dpkg --configure -a"* ]] || { echo "$1: no dpkg warning: $stderr"; return 1; }
    [ "$(fw | head -1)" = "$RULE" ] || { echo "$1: the block is not on"; return 1; }
}
@test "block-ru on: the ipset install times out after unpacking - the block goes on with a dpkg warning" {
    each_manage _apt_timeout_ipset_there
}

# The first install fails for another reason and the retry runs into the
# timeout: the message points at dpkg too.
_apt_retry_timeout() {
    mv "$MGMT_DIR/bin/ipset" "$MGMT_DIR/ipset.real"
    export STUB_IPSET_REAL="$MGMT_DIR/ipset.real" STUB_APT_NEEDS_UPDATE=1 STUB_APT_TIMEOUT_ON_UPDATE=1
    manage "$1" block-ru on
    [ "$status" -ne 0 ] || { echo "$1: succeeded without ipset"; return 1; }
    [[ "$stderr" == *"dpkg --configure -a"* ]] || { echo "$1: no dpkg hint: $stderr"; return 1; }
}
@test "block-ru on: the retry runs into the timeout - the message points at dpkg" {
    each_manage _apt_retry_timeout
}

_extra_args() {
    manage "$1" block-ru on off
    [ "$status" -ne 0 ] || return 1
    [ ! -e "$CALLS.enabled" ] || { echo "$1: 'on off' turned it on"; return 1; }
}
@test "block-ru with two arguments: refused, nothing done" {
    each_manage _extra_args
}

@test "the uninstall rule in both installers is the rule manage puts in" {
    local f r
    for f in install_amneziawg.sh install_amneziawg_en.sh; do
        r=$(sed -n 's/^    local rule="\(.*\)"$/\1/p' "$BATS_TEST_DIRNAME/../$f")
        [ "$r" = "$RULE" ] || { echo "$f: '$r'"; return 1; }
    done
}

# ---------- review round 5 ----------

# A fresh list that ipset refuses must not overwrite the usable cache: otherwise
# after a reboot the block would not come up and the good list would be lost.
_update_bad_keeps_cache() {
    on_then "$1" || return 1
    make_list "$MGMT_DIR/awg/block-ru.zone" 1100
    helper apply
    [ "$status" -eq 0 ] || { echo "$1: apply: $stderr"; return 1; }
    cp "$MGMT_DIR/awg/block-ru.zone" "$MGMT_DIR/good.zone"
    make_list "$STUB_WEB/ru-aggregated.zone" 1300
    export STUB_IPSET_RESTORE_FAIL=1
    helper update
    [ "$status" -ne 0 ] || { echo "$1: update succeeded with a set that did not load"; return 1; }
    cmp -s "$MGMT_DIR/awg/block-ru.zone" "$MGMT_DIR/good.zone" || { echo "$1: the cache was overwritten by a list ipset refused"; return 1; }
    [ "$(set_size $SET)" = "1100" ] || { echo "$1: set $(set_size $SET)"; return 1; }
    [ "$(fw | head -1)" = "$RULE" ] || { echo "$1: rule: $(fw)"; return 1; }
    run bash -c "ls -A '$MGMT_DIR/awg' | grep -E '^\.block-ru\.[A-Za-z0-9]{6}$'"
    [ -z "$output" ] || { echo "$1: temporary file left: $output"; return 1; }
}
@test "helper update: a fresh list ipset refuses leaves the cache, the set and the rule as they were" {
    each_manage _update_bad_keeps_cache
}

# The list that loaded becomes the cache.
_update_good_saves() {
    on_then "$1" || return 1
    make_list "$MGMT_DIR/awg/block-ru.zone" 1100
    make_list "$STUB_WEB/ru-aggregated.zone" 1300
    helper update
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    cmp -s <(sed 1d "$MGMT_DIR/awg/block-ru.zone") "$STUB_WEB/ru-aggregated.zone" || { echo "$1: the loaded list is not the cache"; return 1; }
    [ "$(head -n 1 "$MGMT_DIR/awg/block-ru.zone")" = "# source: https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone" ] \
        || { echo "$1: no source line: $(head -n 1 "$MGMT_DIR/awg/block-ru.zone")"; return 1; }
    [ "$(set_size $SET)" = "1300" ] || return 1
}
@test "helper update: the fresh list that loaded becomes the cache" {
    each_manage _update_good_saves
}

# With the set still in memory (an awg0 restart) the rule goes up before the
# helper goes to the network.
_apply_rule_before_fetch() {
    on_then "$1" || return 1
    mkdir -p "$CALLS.sets"
    make_list "$CALLS.sets/$SET" 1200
    : > "$CALLS.fw"
    make_list "$STUB_WEB/ru-aggregated.zone" 1250
    export STUB_CURL_SNAP=1
    helper apply
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    [ -e "$CALLS.fw_at_curl" ] || { echo "$1: no download"; return 1; }
    [ "$(head -1 "$CALLS.fw_at_curl")" = "$RULE" ] || { echo "$1: no rule while downloading: $(cat "$CALLS.fw_at_curl")"; return 1; }
    [ "$(set_size $SET)" = "1250" ] || return 1
}
@test "helper apply: the set is in memory - the rule is up before the download" {
    each_manage _apply_rule_before_fetch
}

# An empty set in memory gets no rule before the list loads.
_apply_empty_no_early_rule() {
    on_then "$1" || return 1
    : > "$CALLS.fw"
    make_list "$STUB_WEB/ru-aggregated.zone" 1250
    export STUB_CURL_SNAP=1
    helper apply
    [ "$status" -eq 0 ] || { echo "$1: $stderr"; return 1; }
    [ -e "$CALLS.fw_at_curl" ] || { echo "$1: no download"; return 1; }
    [ ! -s "$CALLS.fw_at_curl" ] || { echo "$1: rule before the set loaded: $(cat "$CALLS.fw_at_curl")"; return 1; }
    [ "$(fw | head -1)" = "$RULE" ] || return 1
}
@test "helper apply: no set in memory - no rule until the list loads" {
    each_manage _apply_empty_no_early_rule
}

# ---------- check and diagnose show the state (6.7.0) ----------

_check_shows() {
    manage "$1" check --json
    [ "$(jq -r '.command' <<< "$output")" = "check" ] || { echo "$1: no check json: '$output' $stderr"; return 1; }
    [ "$(jq -c '.block_ru' <<< "$output")" = '{"enabled":false,"in_force":false,"networks":0,"leftover":false,"unverified":null}' ] || { echo "$1: off: '$output'"; return 1; }
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || { echo "$1: on: $stderr"; return 1; }
    manage "$1" check --json
    [ "$(jq -c '.block_ru' <<< "$output")" = '{"enabled":true,"in_force":true,"networks":1200,"leftover":false,"unverified":null}' ] || { echo "$1: on: '$output'"; return 1; }
    manage "$1" check
    [[ "$output$stderr" == *block-ru*1200* ]] || { echo "$1: check text: $output $stderr"; return 1; }
    manage "$1" diagnose
    [[ "$output$stderr" == *block-ru*1200* ]] || { echo "$1: diagnose text: $output $stderr"; return 1; }
}
@test "check and diagnose show block-ru: off, then on with the number of networks, also in check --json" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _check_shows
}

_check_names_broken() {
    manage "$1" block-ru on
    [ "$status" -eq 0 ] || { echo "$1: on: $stderr"; return 1; }
    manage "$1" check --json
    local ok_on st_on=$status
    ok_on="$(jq -r '.ok' <<< "$output")"
    [ "$ok_on" = true ] || [ "$ok_on" = false ] || { echo "$1: no ok: '$output'"; return 1; }
    # the rule is gone from FORWARD: the ban is on but does not work
    printf 'FORWARD -i awg0 -j ACCEPT
' > "$CALLS.fw"
    manage "$1" check --json
    [ "$(jq -c '.block_ru' <<< "$output")" = '{"enabled":true,"in_force":false,"networks":1200,"leftover":false,"unverified":null}' ] || { echo "$1: '$output'"; return 1; }
    # a broken ban is a warning only: check's verdict and exit code stay as they were
    [ "$(jq -r '.ok' <<< "$output")" = "$ok_on" ] && [ "$status" -eq "$st_on" ] || { echo "$1: verdict moved: ok_on=$ok_on st_on=$st_on now '$output' $status"; return 1; }
    manage "$1" check
    [[ "$stderr" == *block-ru*"restart awg-block-ru"* ]] || { echo "$1: check text: $output $stderr"; return 1; }
}
@test "check names a block-ru that is on but not in force, with the command to bring it back" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _check_names_broken
}

_leftover_named() {
    # the unit and helper are gone, the rule still rejects clients (a failed drain, or
    # a hand-disabled unit): neither check nor diagnose may call the ban off
    printf '%s\n' "$RULE" > "$CALLS.fw"
    manage "$1" check --json
    [ "$(jq -c '.block_ru' <<< "$output")" = '{"enabled":false,"in_force":false,"networks":0,"leftover":true,"unverified":null}' ] || { echo "$1: '$output'"; return 1; }
    manage "$1" check
    [[ "$stderr" == *block-ru*"block-ru off"* ]] || { echo "$1: check text: $output $stderr"; return 1; }
    manage "$1" diagnose
    [[ "$output$stderr" == *block-ru*"block-ru off"* ]] || { echo "$1: diagnose: $output $stderr"; return 1; }
    [[ "$output$stderr" != *"block-ru выключен: российские адреса клиентам открыты"* && "$output$stderr" != *"block-ru is off: Russian addresses are open"* ]] \
        || { echo "$1: diagnose calls a live rule off: $output"; return 1; }
}
@test "a block-ru rule left without its unit: check and diagnose name it with block-ru off, not as off" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _leftover_named
}

_diagnose_off_line() {
    manage "$1" diagnose
    [[ "$output$stderr" == *"block-ru выключен: российские адреса клиентам открыты"* || "$output$stderr" == *"block-ru is off: Russian addresses are open to clients"* ]] \
        || { echo "$1: no off line: $output $stderr"; return 1; }
    manage "$1" check --json
    [ "$(jq -c '.block_ru' <<< "$output")" = '{"enabled":false,"in_force":false,"networks":0,"leftover":false,"unverified":null}' ] || { echo "$1: '$output'"; return 1; }
}
@test "diagnose says block-ru is off on a server without it, check --json has leftover false" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _diagnose_off_line
}

_leftover_empty_set() {
    # only an empty set is left (ipset flush, then a failed destroy): still a leftover
    mkdir -p "$CALLS.sets"; : > "$CALLS.sets/awg_block_ru"
    manage "$1" check --json
    [ "$(jq -c '.block_ru' <<< "$output")" = '{"enabled":false,"in_force":false,"networks":0,"leftover":true,"unverified":null}' ] || { echo "$1: '$output'"; return 1; }
    manage "$1" diagnose
    [[ "$output$stderr" == *block-ru*"block-ru off"* ]] || { echo "$1: diagnose: $output $stderr"; return 1; }
}
@test "an empty block-ru set left behind is a leftover too, not an off ban" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _leftover_empty_set
}

_status_names_leftover() {
    # block-ru status on leftovers points at block-ru off, not at block-ru on
    printf '%s\n' "$RULE" > "$CALLS.fw"
    manage "$1" block-ru status --json
    [ "$(jq -r '.leftover' <<< "$output")" = true ] || { echo "$1: '$output'"; return 1; }
    [ "$(jq -r '.enabled' <<< "$output")" = false ] || { echo "$1: '$output'"; return 1; }
    manage "$1" block-ru status
    [[ "$stderr" == *"block-ru off"* ]] || { echo "$1: status text: $output $stderr"; return 1; }
    [[ "$output$stderr" != *"block-ru on"* ]] || { echo "$1: status sends to block-ru on: $output $stderr"; return 1; }
    rm -f "$CALLS.fw"
    manage "$1" block-ru status --json
    [ "$(jq -r '.leftover' <<< "$output")" = false ] || { echo "$1: clean: '$output'"; return 1; }
}
@test "block-ru status names a rule left behind with block-ru off and leftover true in --json" {
    command -v jq >/dev/null || skip "jq not available"
    each_manage _status_names_leftover
}
