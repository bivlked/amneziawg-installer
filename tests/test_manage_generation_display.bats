#!/usr/bin/env bats
# manage shows the protocol generation of the installation, read from the marker.
#
# The generation comes from AWG_PROTOCOL in awgsetup_cfg.init and never from the
# module version: a third-line module happily runs a second-line configuration,
# and a header saying "AmneziaWG 2.0" next to a module version 3.1 already
# confused people. So check, show and diagnose print the generation on a line of
# its own, the command headers stop naming a generation, and check --json carries
# it in the "protocol" field.
#
# An unreadable marker is an error, never a quiet "2.0": check turns ok=false with
# rc 1, show prints the dump and exits 1, diagnose counts a FAIL.
#
# Harness: the whole awg_common.sh is sourced (the real safe_load_config and the
# real marker reader, so the init file is what decides), the manage functions are
# lifted out of the script, and every service and network command is a stub in
# front of PATH.
# Each case runs both twins.

bats_require_minimum_version 1.5.0

# CI installs jq; a missing jq there is a broken runner, not a reason to skip.
require_jq() {
    command -v jq &>/dev/null && return 0
    [[ -z "${CI:-}" ]] || { echo "jq is missing in CI"; return 1; }
    skip "jq not available"
}

_make_stubs() {
    local bin="$1" jmin="${2:-40}" jmax="${3:-70}"
    mkdir -p "$bin"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/systemctl"
    printf '#!/usr/bin/env bash\necho "5: awg0: <POINTOPOINT,UP> mtu 1280 state UNKNOWN"\necho "    inet 10.9.9.1/24 scope global awg0"\n' > "$bin/ip"
    printf '#!/usr/bin/env bash\necho "UNCONN 0 0 0.0.0.0:39743 0.0.0.0:*"\n' > "$bin/ss"
    printf '#!/usr/bin/env bash\necho 1\n' > "$bin/sysctl"
    printf '#!/usr/bin/env bash\necho "amneziawg 155648 0"\n' > "$bin/lsmod"
    printf '#!/usr/bin/env bash\necho "Status: active"\necho "39743/udp ALLOW Anywhere"\n' > "$bin/ufw"
    # "-" leaves the line out, the way awg show omits a zero value.
    local jmin_line="echo \"  jmin: ${jmin}\"" jmax_line="echo \"  jmax: ${jmax}\""
    [[ "$jmin" == "-" ]] && jmin_line=":"
    [[ "$jmax" == "-" ]] && jmax_line=":"
    cat > "$bin/awg" <<EOF
#!/usr/bin/env bash
echo "interface: awg0"
echo "  public key: PUBLICKEYKEEPAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
echo "  jc: 4"
${jmin_line}
${jmax_line}
exit 0
EOF
    chmod +x "$bin"/*
}

# _write_init <marker line or empty>
_write_init() {
    local dir="$BATS_TEST_TMPDIR/awg"
    mkdir -p "$dir"
    printf 'export AWG_PORT=39743\n' > "$dir/awgsetup_cfg.init"
    [[ -n "$1" ]] && printf '%s\n' "$1" >> "$dir/awgsetup_cfg.init"
    printf '[Interface]\nListenPort = 39743\n' > "$dir/awg0.conf"
}

# _run <manage script> <function> <json 0|1> [jmin jmax]
# Logs go to stdout for human runs and to stderr for --json runs, the way the
# script routes them, so $output is exactly the JSON document there.
_run() {
    local src="$1" fn="$2" json="$3" common bin dir
    common="${src/manage_amneziawg/awg_common}"
    bin="$BATS_TEST_TMPDIR/bin"
    dir="$BATS_TEST_TMPDIR/awg"
    _make_stubs "$bin" "${4:-40}" "${5:-70}"
    # The user namespace warning reads /proc, /sys and /lib/modules; without a root
    # of its own a runner with the module installed would add a WARN to every case.
    PATH="$bin:$PATH" AWG_DIR="$dir" CONFIG_FILE="$dir/awgsetup_cfg.init" SERVER_CONF_FILE="$dir/awg0.conf" \
    AWG_USERNS_ROOT="${AWG_USERNS_ROOT:-$BATS_TEST_TMPDIR/no-userns-root}" \
    _JSON="$json" timeout 60 bash -c '
        set -o pipefail
        if [[ "$_JSON" == 1 ]]; then
            log()       { echo "INFO: $*" >&2; }
            log_warn()  { echo "WARN: $*" >&2; }
            log_error() { echo "ERR: $*" >&2; }
        else
            log()       { echo "INFO: $*"; }
            log_warn()  { echo "WARN: $*"; }
            log_error() { echo "ERR: $*"; }
        fi
        log_debug() { :; }
        source "$1" >/dev/null 2>&1 || true
        JSON_OUTPUT="$_JSON"
        _JSON_EMITTED=0
        NO_COLOR=1
        CLI_CARRIER=""
        _br_paths() { :; }; _br_state() { _br_en=false; _br_force=false; _br_set=false; _br_left=false; _br_rule=false; _br_n=0; _br_why=""; }  # block-ru: own tests in test_v6310_block_ru.bats
        for f in _json_utf8_sanitize json_escape json_out _port_read_listen _port_init_raw _server_port_resolve _port_is_random _port_shown _server_port_drift_text check_server show_awg_status \
                 _diagnose_carrier_known _diagnose_carrier_list _diag_line _diag_cps_guard diagnose_server; do
            eval "$(awk "/^${f}\\(\\) \\{/,/^\\}/" "$2")"
        done
        "$3"
    ' _ "$common" "$src" "$fn"
}

both() {
    local seen=0 src
    for src in "$BATS_TEST_DIRNAME/../manage_amneziawg.sh" "$BATS_TEST_DIRNAME/../manage_amneziawg_en.sh"; do
        "$1" "$src" || return 1
        seen=$((seen + 1))
    done
    [ "$seen" -eq 2 ]
}

ru() { [[ "$1" != *_en.sh ]]; }

# gen_line <src> : the text of the generation line, in the language of the script
gen_line() {
    if ru "$1"; then echo "Поколение протокола установки"; else echo "Installation protocol generation"; fi
}
unreadable_text() {
    if ru "$1"; then echo "не читается"; else echo "cannot be read"; fi
}

# ------------------------------------------------------------------ check

c_text_31() {
    _write_init "export AWG_PROTOCOL='3.1'"
    run _run "$1" check_server 0
    [ "$status" -eq 0 ] || { echo "check failed on a healthy 3.1 stub ($1): $output"; return 1; }
    [[ "$output" == *"$(gen_line "$1"): 3.1"* ]] || { echo "no 3.1 generation line ($1): $output"; return 1; }
}
@test "check: prints the generation from the marker (3.1), both twins" {
    both c_text_31
}

c_text_absent() {
    _write_init ""
    run _run "$1" check_server 0
    [ "$status" -eq 0 ] || { echo "check failed on a healthy stub ($1): $output"; return 1; }
    [[ "$output" == *"$(gen_line "$1"): 2.0"* ]] || { echo "absent marker is not 2.0 ($1): $output"; return 1; }
}
@test "check: an installation without the marker is 2.0, both twins" {
    both c_text_absent
}

c_text_broken() {
    _write_init "export AWG_PROTOCOL='9.9'"
    run _run "$1" check_server 0
    [ "$status" -eq 1 ] || { echo "an unreadable marker did not fail check ($1): status $status"; return 1; }
    [[ "$output" == *"ERR: "*"AWG_PROTOCOL"*"$(unreadable_text "$1")"* ]] || { echo "no unreadable-marker error ($1): $output"; return 1; }
    [[ "$output" != *"$(gen_line "$1"): 2.0"* ]] || { echo "a broken marker was shown as 2.0 ($1): $output"; return 1; }
}
@test "check: an unreadable marker fails check and is never shown as 2.0, both twins" {
    both c_text_broken
}

# shellcheck disable=SC2154  # $stderr is provided by bats `run --separate-stderr`
c_json_31() {
    _write_init "export AWG_PROTOCOL='3.1'"
    run --separate-stderr _run "$1" check_server 1
    [ "$status" -eq 0 ] || { echo "rc $status ($1): $output / $stderr"; return 1; }
    printf '%s' "$output" | jq -e '.ok == true and .protocol == "3.1" and .protocol_error == null' >/dev/null \
        || { echo "bad envelope ($1): $output"; return 1; }
}
@test "check --json: protocol is the marker value and protocol_error is null, both twins" {
    require_jq
    both c_json_31
}

# shellcheck disable=SC2154  # $stderr is provided by bats `run --separate-stderr`
c_json_absent() {
    _write_init ""
    run --separate-stderr _run "$1" check_server 1
    [ "$status" -eq 0 ] || { echo "rc $status ($1): $output / $stderr"; return 1; }
    printf '%s' "$output" | jq -e '.ok == true and .protocol == "2.0" and .protocol_error == null' >/dev/null \
        || { echo "bad envelope ($1): $output"; return 1; }
}
@test "check --json: an installation without the marker reports protocol 2.0, both twins" {
    require_jq
    both c_json_absent
}

# shellcheck disable=SC2154  # $stderr is provided by bats `run --separate-stderr`
c_json_broken() {
    _write_init "export AWG_PROTOCOL='9.9'"
    run --separate-stderr _run "$1" check_server 1
    [ "$status" -eq 1 ] || { echo "rc $status ($1): $output"; return 1; }
    printf '%s' "$output" | jq -e '.ok == false and .protocol == null and .protocol_error == "unreadable"' >/dev/null \
        || { echo "bad envelope ($1): $output"; return 1; }
    [[ "$stderr" == *"AWG_PROTOCOL"* ]] || { echo "the reason did not reach stderr ($1): $stderr"; return 1; }
}
@test "check --json: an unreadable marker gives protocol null, protocol_error unreadable, ok false, both twins" {
    require_jq
    both c_json_broken
}

# ------------------------------------------------------------------ show

s_31() {
    _write_init "export AWG_PROTOCOL='3.1'"
    run _run "$1" show_awg_status 0
    [ "$status" -eq 0 ] || { echo "show failed ($1): $output"; return 1; }
    [[ "$output" == *"$(gen_line "$1"): 3.1"* ]] || { echo "no generation line in show ($1): $output"; return 1; }
    [[ "$output" == *"jc: 4"* ]] || { echo "awg show output missing ($1): $output"; return 1; }
    local head="${output%%jc: 4*}"
    [[ "$head" == *"$(gen_line "$1"): 3.1"* ]] || { echo "the generation came after the dump ($1): $output"; return 1; }
}
@test "show: prints the generation before the interface dump, both twins" {
    both s_31
}

s_broken() {
    _write_init "export AWG_PROTOCOL='9.9'"
    run _run "$1" show_awg_status 0
    [ "$status" -eq 1 ] || { echo "show succeeded with an unreadable marker ($1): status $status"; return 1; }
    [[ "$output" == *"jc: 4"* ]] || { echo "the dump was hidden by the marker error ($1): $output"; return 1; }
    [[ "$output" == *"ERR: "*"AWG_PROTOCOL"*"$(unreadable_text "$1")"* ]] || { echo "no unreadable-marker error in show ($1): $output"; return 1; }
    [[ "$output" != *"$(gen_line "$1"): 2.0"* ]] || { echo "a broken marker was shown as 2.0 ($1): $output"; return 1; }
}
@test "show: an unreadable marker is reported, fails the command, never shown as 2.0, both twins" {
    both s_broken
}

# ------------------------------------------------------------------ diagnose

d_31() {
    _write_init "export AWG_PROTOCOL='3.1'"
    run _run "$1" diagnose_server 0
    local want
    if ru "$1"; then want="Поколение конфигурации: 3.1"; else want="Configuration generation: 3.1"; fi
    [ "$status" -eq 0 ] || { echo "diagnose failed on a healthy stub ($1): $output"; return 1; }
    [[ "$output" == *"FAIL=0"* ]] || { echo "a FAIL counted on a healthy stub ($1): $output"; return 1; }
    [[ "$output" == *"[INFO] $want"* ]] || { echo "no generation line in diagnose ($1): $output"; return 1; }
}
@test "diagnose: prints the configuration generation as INFO, both twins" {
    both d_31
}

d_broken() {
    _write_init "export AWG_PROTOCOL='9.9'"
    run _run "$1" diagnose_server 0
    [[ "$output" == *"[FAIL] "*"AWG_PROTOCOL"*"$(unreadable_text "$1")"* ]] || { echo "no FAIL for the unreadable marker ($1): $output"; return 1; }
    [ "$status" -eq 1 ] || { echo "diagnose passed with an unreadable marker ($1)"; return 1; }
    [[ "$output" == *"FAIL=1"* ]] || { echo "the FAIL was not counted ($1): $output"; return 1; }
}
@test "diagnose: an unreadable marker is a FAIL line, both twins" {
    both d_broken
}

d_jmin_gt_jmax() {
    _write_init ""
    run _run "$1" diagnose_server 0 90 50
    [[ "$output" == *"[FAIL] "*"Jmin"*"90"*"Jmax"*"50"* ]] || { echo "Jmin > Jmax not reported ($1): $output"; return 1; }
    [[ "$output" == *"#225"* ]] || { echo "the upstream reference is missing ($1): $output"; return 1; }
    [ "$status" -eq 1 ] || { echo "diagnose passed with Jmin > Jmax ($1)"; return 1; }
    [[ "$output" == *"FAIL=1"* ]] || { echo "the FAIL was not counted ($1): $output"; return 1; }
}
@test "diagnose: live Jmin greater than Jmax is a FAIL line, both twins" {
    both d_jmin_gt_jmax
}

# The same harness runs the size-collision warning (data packet as long as a
# handshake message, Г2.14; the helper itself is in test_size_collision.bats):
# check keeps its verdict, diagnose adds a WARN line with the fix and counts it.
# _sizes_conf <S1 S2 S3 S4> : S and H lines in the stub awg0.conf, H2 8.6% of 2^32
_sizes_conf() {
    printf 'Jc = 4\nJmin = 40\nJmax = 70\nS1 = %s\nS2 = %s\nS3 = %s\nS4 = %s\n' "$@" >> "$BATS_TEST_TMPDIR/awg/awg0.conf"
    printf 'H1 = 158796025-276895233\nH2 = 351164001-721039105\nH3 = 848364242-1111224741\nH4 = 1254688896-2141645164\n' >> "$BATS_TEST_TMPDIR/awg/awg0.conf"
}
d_size_collision() {
    local base
    _write_init "export AWG_PROTOCOL='2.0'"; _sizes_conf 94 62 21 14
    run _run "$1" diagnose_server 0
    [[ "$output" =~ WARN=([0-9]+) ]] || { echo "no summary ($1): $output"; return 1; }
    base="${BASH_REMATCH[1]}"
    [[ "$output" != *"81-96"* ]] || { echo "a warning without a match ($1): $output"; return 1; }
    _write_init "export AWG_PROTOCOL='2.0'"; _sizes_conf 94 62 21 26
    run _run "$1" diagnose_server 0
    [ "$status" -eq 0 ] || { echo "diagnose failed on a match ($1): $output"; return 1; }
    [[ "$output" == *"[WARN] "*"81-96"*"8.61%"* ]] || { echo "no WARN line for the match ($1): $output"; return 1; }
    [[ "$output" == *"Fix: "*"--force --preset=default"*"regen"* ]] || { echo "no fix line ($1): $output"; return 1; }
    [[ "$output" == *"WARN=$((base + 1)) "* ]] || { echo "the WARN was not counted, base $base ($1): $output"; return 1; }
    [[ "$output" == *"FAIL=0"* ]] || { echo "the match was counted as a FAIL ($1): $output"; return 1; }
}
@test "diagnose: a data/handshake length match is one counted WARN with the fix, both twins" {
    both d_size_collision
}
c_size_collision() {
    _write_init "export AWG_PROTOCOL='2.0'"; _sizes_conf 94 62 21 26
    run _run "$1" check_server 0
    [ "$status" -eq 0 ] || { echo "check failed on a match ($1): $output"; return 1; }
    [[ "$output" == *"WARN: "*"81-96"*"8.61%"* ]] || { echo "no warning in check ($1): $output"; return 1; }
}
@test "check: a data/handshake length match warns and keeps the verdict, both twins" {
    both c_size_collision
}
c_size_collision_json() {
    _write_init "export AWG_PROTOCOL='2.0'"; _sizes_conf 94 62 21 26
    run --separate-stderr _run "$1" check_server 1
    [ "$status" -eq 0 ] || { echo "check --json failed on a match ($1): $output $stderr"; return 1; }
    jq -s -e 'length == 1 and .[0].ok == true' <<< "$output" >/dev/null || { echo "stdout is not one JSON verdict ($1): $output"; return 1; }
    [[ "$stderr" == *"81-96"* ]] || { echo "the warning did not go to stderr ($1): $stderr"; return 1; }
}
@test "check --json: a length match keeps stdout to the JSON document, both twins" {
    require_jq
    both c_size_collision_json
}

# The same harness runs the user namespace warning (the vendor module reachable
# without root, amneziawg-linux-kernel-module#233; the helper itself is in
# test_userns_module_warning.bats): check keeps its verdict and its JSON,
# diagnose adds a WARN line with the fix and counts it.
# _userns_root <open|closed> : a fake /proc and /sys with the module loaded and
# the stock Debian knobs, or the same with unprivileged_userns_clone = 0.
_userns_root() {
    local r="$BATS_TEST_TMPDIR/userns-root"
    rm -rf "$r"
    mkdir -p "$r/sys/module/amneziawg" "$r/proc/sys/kernel" "$r/proc/sys/user"
    if [[ "$1" == open ]]; then echo 1 > "$r/proc/sys/kernel/unprivileged_userns_clone"; else echo 0 > "$r/proc/sys/kernel/unprivileged_userns_clone"; fi
    echo 15329 > "$r/proc/sys/user/max_user_namespaces"
    echo 15329 > "$r/proc/sys/user/max_net_namespaces"
    printf '%s' "$r"
}
d_userns() {
    local base
    _write_init "export AWG_PROTOCOL='3.1'"
    AWG_USERNS_ROOT=$(_userns_root closed) run _run "$1" diagnose_server 0
    [[ "$output" =~ WARN=([0-9]+) ]] || { echo "no summary ($1): $output"; return 1; }
    base="${BASH_REMATCH[1]}"
    [[ "$output" != *"#233"* ]] || { echo "a warning on a closed host ($1): $output"; return 1; }
    AWG_USERNS_ROOT=$(_userns_root open) run _run "$1" diagnose_server 0
    [ "$status" -eq 0 ] || { echo "diagnose failed on an open host ($1): $output"; return 1; }
    [[ "$output" == *"[WARN] "*"#233"* ]] || { echo "no WARN line ($1): $output"; return 1; }
    [[ "$output" == *"Fix: "*"sysctl -w kernel.unprivileged_userns_clone=0"* ]] || { echo "no fix line ($1): $output"; return 1; }
    [[ "$output" == *"WARN=$((base + 1)) "* ]] || { echo "the WARN was not counted, base $base ($1): $output"; return 1; }
    [[ "$output" == *"FAIL=0"* ]] || { echo "the warning was counted as a FAIL ($1): $output"; return 1; }
}
@test "diagnose: the module reachable through user namespaces is one counted WARN with the fix, both twins" {
    both d_userns
}
c_userns() {
    _write_init "export AWG_PROTOCOL='3.1'"
    AWG_USERNS_ROOT=$(_userns_root open) run _run "$1" check_server 0
    [ "$status" -eq 0 ] || { echo "check failed on an open host ($1): $output"; return 1; }
    [[ "$output" == *"WARN: "*"#233"* ]] || { echo "no warning in check ($1): $output"; return 1; }
    [[ "$output" == *"WARN: "*"kernel.unprivileged_userns_clone=0"* ]] || { echo "no fix in check ($1): $output"; return 1; }
}
@test "check: the module reachable through user namespaces warns and keeps the verdict, both twins" {
    both c_userns
}
c_userns_json() {
    _write_init "export AWG_PROTOCOL='3.1'"
    AWG_USERNS_ROOT=$(_userns_root open) run --separate-stderr _run "$1" check_server 1
    [ "$status" -eq 0 ] || { echo "check --json failed on an open host ($1): $output $stderr"; return 1; }
    jq -s -e 'length == 1 and .[0].ok == true' <<< "$output" >/dev/null || { echo "stdout is not one JSON verdict ($1): $output"; return 1; }
    [[ "$stderr" == *"#233"* ]] || { echo "the warning did not go to stderr ($1): $stderr"; return 1; }
}
@test "check --json: the user namespace warning keeps stdout to the JSON document, both twins" {
    require_jq
    both c_userns_json
}

# An older awg_common of the same MAJOR.MINOR has no userns functions: check and
# diagnose say the check was skipped (diagnose counts it), not "command not
# found" and not silence. _old_pair <manage> : copies of manage and its library
# without the two functions, the library path derived the way _run derives it.
_old_pair() {
    local src="$1" d="$BATS_TEST_TMPDIR/oldlib" base common
    mkdir -p "$d"
    base=$(basename "$src"); common="${src/manage_amneziawg/awg_common}"
    cp "$src" "$d/$base"
    awk '/^awg_userns_module_(lines|warn)\(\) \{/{skip=1} skip&&/^\}/{skip=0; next} !skip' "$common" > "$d/$(basename "$common")"
    ! grep -qE '^awg_userns_module_(lines|warn)\(\)' "$d/$(basename "$common")" || return 1
    printf '%s' "$d/$base"
}
d_userns_oldlib() {
    local m base
    _write_init "export AWG_PROTOCOL='3.1'"
    m=$(_old_pair "$1") || { echo "could not strip the library ($1)"; return 1; }
    AWG_USERNS_ROOT=$(_userns_root closed) run _run "$m" diagnose_server 0
    [[ "$output" =~ WARN=([0-9]+) ]] || { echo "no summary ($1): $output"; return 1; }
    if ru "$1"; then
        [[ "$output" == *"[WARN] "*"пропущена"* ]] || { echo "no skipped WARN ($1): $output"; return 1; }
    else
        [[ "$output" == *"[WARN] "*"was skipped"* ]] || { echo "no skipped WARN ($1): $output"; return 1; }
    fi
    [[ "$output" != *"awg_userns_module_"*"command not found"* ]] || { echo "command not found leaked ($1): $output"; return 1; }
    AWG_USERNS_ROOT=$(_userns_root closed) run _run "$1" diagnose_server 0
    [[ "$output" =~ WARN=([0-9]+) ]] || { echo "no summary, new library ($1): $output"; return 1; }
    base="${BASH_REMATCH[1]}"
    AWG_USERNS_ROOT=$(_userns_root closed) run _run "$m" diagnose_server 0
    [[ "$output" == *"WARN=$((base + 1)) "* ]] || { echo "the skipped check was not counted, base $base ($1): $output"; return 1; }
}
@test "diagnose: an older library without the userns check is one counted WARN, both twins" {
    shopt -s extglob
    both d_userns_oldlib
}
c_userns_oldlib() {
    local m
    _write_init "export AWG_PROTOCOL='3.1'"
    m=$(_old_pair "$1") || { echo "could not strip the library ($1)"; return 1; }
    AWG_USERNS_ROOT=$(_userns_root open) run _run "$m" check_server 0
    [ "$status" -eq 0 ] || { echo "check failed with an older library ($1): $output"; return 1; }
    if ru "$1"; then
        [[ "$output" == *"WARN: "*"пропущена"* ]] || { echo "no skipped warning in check ($1): $output"; return 1; }
    else
        [[ "$output" == *"WARN: "*"was skipped"* ]] || { echo "no skipped warning in check ($1): $output"; return 1; }
    fi
    [[ "$output" != *"awg_userns_module_"*"command not found"* ]] || { echo "command not found leaked ($1): $output"; return 1; }
    # and with --json the notice goes to stderr, stdout stays one JSON verdict
    AWG_USERNS_ROOT=$(_userns_root open) run --separate-stderr _run "$m" check_server 1
    [ "$status" -eq 0 ] || { echo "check --json failed with an older library ($1): $output $stderr"; return 1; }
    jq -s -e 'length == 1 and .[0].ok == true' <<< "$output" >/dev/null || { echo "stdout is not one JSON verdict ($1): $output"; return 1; }
    [[ "$stderr" == *@(пропущена|was skipped)* ]] || { echo "the notice did not go to stderr ($1): $stderr"; return 1; }
    [[ "$stderr" != *"awg_userns_module_"*"command not found"* ]] || { echo "command not found leaked to stderr ($1): $stderr"; return 1; }
}
@test "check: an older library without the userns check says it was skipped, both twins" {
    require_jq
    shopt -s extglob
    both c_userns_oldlib
}

d_jmin_le_jmax() {
    _write_init ""
    run _run "$1" diagnose_server 0 50 50
    [[ "$output" != *"#225"* ]] || { echo "equal Jmin and Jmax reported as a defect ($1): $output"; return 1; }
    [[ "$output" == *"Jmin=50 Jmax=50"* ]] || { echo "interface was not read ($1): $output"; return 1; }
    [ "$status" -eq 0 ] || { echo "diagnose failed on Jmin = Jmax ($1): $output"; return 1; }
}
@test "diagnose: Jmin equal to Jmax is not reported, both twins" {
    both d_jmin_le_jmax
}

d_jmax_missing() {
    # awg show omits a zero jmax. Jmin without Jmax is the same invalid pair,
    # and the likeliest result of a hand edit.
    _write_init ""
    run _run "$1" diagnose_server 0 90 -
    [[ "$output" == *"[FAIL] "*"Jmin"*"90"*"Jmax"*"0"*"#225"* ]] || { echo "Jmin without Jmax not reported ($1): $output"; return 1; }
    [ "$status" -eq 1 ] || { echo "diagnose passed with Jmin and no Jmax ($1)"; return 1; }
}
@test "diagnose: Jmin without a Jmax line is the same FAIL, both twins" {
    both d_jmax_missing
}

d_both_missing() {
    _write_init ""
    run _run "$1" diagnose_server 0 - -
    [[ "$output" != *"#225"* ]] || { echo "no junk sizes reported as a defect ($1): $output"; return 1; }
    [ "$status" -eq 0 ] || { echo "diagnose failed without junk sizes ($1): $output"; return 1; }
}
@test "diagnose: no Jmin and no Jmax lines is not a defect, both twins" {
    both d_both_missing
}

d_jmin_nonnumeric() {
    _write_init ""
    run _run "$1" diagnose_server 0 12x 50
    [[ "$output" != *"#225"* ]] || { echo "a non-numeric Jmin produced a verdict ($1): $output"; return 1; }
    [[ "$output" != *"syntax error"* && "$output" != *"value too great"* ]] || { echo "arithmetic on a non-number ($1): $output"; return 1; }
    [ "$status" -eq 0 ] || { echo "diagnose failed on a non-numeric Jmin ($1): $output"; return 1; }
}
@test "diagnose: a non-numeric Jmin is neither compared nor an error, both twins" {
    both d_jmin_nonnumeric
}

# ------------------------------------------------------------------ headers

@test "headers: check, show, diagnose and help no longer name a generation" {
    local f fn body
    for f in manage_amneziawg.sh manage_amneziawg_en.sh; do
        for fn in check_server show_awg_status diagnose_server usage; do
            body=$(awk "/^${fn}\\(\\) \\{/,/^\\}/" "$BATS_TEST_DIRNAME/../$f")
            [ -n "$body" ] || { echo "$fn not found in $f"; return 1; }
            if grep -vE '^[[:space:]]*#' <<< "$body" | grep -nE '(AmneziaWG|AWG) 2\.0'; then
                echo "generation literal left in $fn ($f)"
                return 1
            fi
        done
    done
}

@test "render: no source line writes RandomTrailers or DisableCookies" {
    # Either one in a config cuts off 3.0 clients, even with the value off; the
    # rendered configs are checked in test_awg31_vpn_uri.bats.
    local f
    for f in awg_common.sh awg_common_en.sh install_amneziawg.sh install_amneziawg_en.sh; do
        # Any form: a bare heredoc line, echo "...", printf '...'. Comment lines aside.
        run grep -nE '^[^#]*(RandomTrailers|DisableCookies)[[:space:]]*=' "$BATS_TEST_DIRNAME/../$f"
        [ "$status" -eq 1 ] || { echo "RandomTrailers or DisableCookies written by $f: $output"; return 1; }
    done
}
