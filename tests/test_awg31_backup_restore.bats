#!/usr/bin/env bats
# backup and restore across protocol generations (slice C1 of phase F4).
#
# A 3.1 installation has a third file that belongs to the server identity: the
# header protection key, server_hpk.key, a copy of HeaderProtectionKey from
# awg0.conf. Without it a 3.1 backup cannot be restored into a working server.
#
# Contract pinned here:
#   - backup on 3.1 carries server_hpk.key (mode 600, same bytes) and refuses,
#     with a named reason, when the key file and awg0.conf disagree; a key file
#     lost next to a key in awg0.conf is restored from the config first;
#   - restore checks the CANDIDATE (marker from the archive init, key in the
#     archive awg0.conf, archive key file; a 3.1 archive without the key file
#     gets it from its own config) and validates the candidate config BEFORE the
#     snapshot and the stop; such a refusal leaves the service running, every
#     live file untouched and no snapshot behind; so does a live key path that
#     is a link or a directory;
#   - an archive without an init keeps the live marker (old backups);
#   - a failed stop, or awg0 still present after stop, is fatal before any
#     file is replaced; with awg0 left the service is started again;
#   - restore of 2.0 over 3.1 moves the live key into archive/<time>-3.1/
#     (directories 700);
#   - the pre-restore snapshot takes the live key file as it is (a damaged key
#     must not block restore as a repair), and rollback returns the key file,
#     the marker and the client files to exactly the pre-restore set;
#   - both layouts: awg0.conf inside the working directory (the sandbox
#     default) and outside it, as on a real server (/etc/amnezia/amneziawg);
#   - a refused restore answers --json with ok=false and rolled_back=false;
#   - neither restore nor rollback calls syncconf: a generation change needs
#     the interface recreated (pinned on the source; restore has no apply step).
#
# Harness: the real manage scripts end-to-end in a sandbox, stubbed awg,
# awg-quick, systemctl, ip, curl and wget. backup reads and restore writes
# /etc/cron.d/awg-expiry by a literal path, so the file skips when the host has
# one, and teardown checks the host /etc/cron.d is unchanged.

# shellcheck disable=SC2154  # $stderr is set by `run --separate-stderr`

bats_require_minimum_version 1.5.0

K1='BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBA='
K2='CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCE='

_crond_state() {
    local f
    for f in /etc/cron.d/* /etc/cron.d/.[!.]*; do
        [[ -e "$f" ]] || continue
        printf '%s %s\n' "$f" "$(cksum < "$f")"
    done
}

setup_file() {
    _crond_state > "$BATS_FILE_TMPDIR/crond.before"
}

setup() {
    [[ -e /etc/cron.d/awg-expiry ]] && skip "host has /etc/cron.d/awg-expiry"
    command -v jq &>/dev/null || { [[ -z "${CI:-}" ]] || return 1; skip "jq not available"; }
    TEST_DIR=$(mktemp -d)
    A="$TEST_DIR/awg"
    mkdir -p "$TEST_DIR/bin" "$A/keys"

    # awg: the third-line capability the environment check reads (decision Р6).
    # `awg set` with fewer than three arguments prints the usage (tools_old drops
    # the third-line names); `awg set <if> ... header-protection-key <file>`
    # keeps the key; `awg showconf` returns it (module_line2 returns nothing).
    cat > "$TEST_DIR/bin/awg" << STUB
#!/bin/bash
echo "awg \$*" >> "$TEST_DIR/awg.log"
case "\$1" in
    genkey|genpsk) head -c32 /dev/urandom | base64 ;;
    pubkey) cat >/dev/null; head -c32 /dev/urandom | base64 ;;
    set)
        if [[ \$# -lt 3 ]]; then
            if [[ -e "$TEST_DIR/tools_old" ]]; then
                echo "Usage: awg set <interface> [listen-port <port>] [private-key <file path>]"
            else
                echo "Usage: awg set <interface> [listen-port <port>] [header-protection-key <file path>] [content-padding-addition <min-max>]"
            fi
            exit 1
        fi
        prev=""
        for a in "\$@"; do
            [[ "\$prev" == header-protection-key ]] && cat "\$a" > "$TEST_DIR/probe_hpk"
            prev="\$a"
        done
        exit 0 ;;
    showconf)
        echo "[Interface]"
        if [[ ! -e "$TEST_DIR/module_line2" && -s "$TEST_DIR/probe_hpk" ]]; then
            echo "HeaderProtectionKey = \$(cat "$TEST_DIR/probe_hpk")"
            echo "ContentPaddingAddition = 32-128"
        fi
        exit 0 ;;
    *) exit 0 ;;
esac
STUB
    # uname -r and dpkg --print-architecture: a 6.8 kernel on amd64 unless a
    # flag file says otherwise; everything else goes to the real commands.
    local real_uname real_dpkg
    real_uname=$(PATH=/usr/bin:/bin command -v uname)
    real_dpkg=$(PATH=/usr/bin:/bin:/usr/sbin:/sbin command -v dpkg || echo false)
    cat > "$TEST_DIR/bin/uname" << STUB
#!/bin/bash
if [[ "\$1" == -r ]]; then cat "$TEST_DIR/kver" 2>/dev/null || echo 6.8.0-45-generic; exit 0; fi
exec "$real_uname" "\$@"
STUB
    cat > "$TEST_DIR/bin/dpkg" << STUB
#!/bin/bash
if [[ "\$1" == --print-architecture ]]; then cat "$TEST_DIR/arch" 2>/dev/null || echo amd64; exit 0; fi
exec "$real_dpkg" "\$@"
STUB
    cat > "$TEST_DIR/bin/awg-quick" << STUB
#!/bin/bash
echo "awg-quick \$*" >> "$TEST_DIR/awg.log"
exit 0
STUB
    # systemctl: a flag file makes one action fail.
    cat > "$TEST_DIR/bin/systemctl" << STUB
#!/bin/bash
echo "systemctl \$*" >> "$TEST_DIR/systemctl.log"
[[ "\$1" == "start" && -e "$TEST_DIR/fail_start" ]] && exit 1
[[ "\$1" == "stop" && -e "$TEST_DIR/fail_stop" ]] && exit 1
exit 0
STUB
    # ip: awg0 exists only while the flag file is there; the probe's temporary
    # interfaces (awgp<pid>x<n>) live as files, so a leftover is visible.
    cat > "$TEST_DIR/bin/ip" << STUB
#!/bin/bash
echo "ip \$*" >> "$TEST_DIR/ip.log"
if [[ "\$1 \$2" == "link add" ]]; then : > "$TEST_DIR/if_\$3"; exit 0; fi
if [[ "\$1 \$2" == "link del" ]]; then [[ -e "$TEST_DIR/fail_del" ]] && exit 1; exec /bin/rm -f "$TEST_DIR/if_\$3"; fi
if [[ "\$1 \$2" == "link show" && "\$3" == awgp* ]]; then [[ -e "$TEST_DIR/if_\$3" ]]; exit; fi
if [[ "\$*" == *"link show"*"awg0"* ]]; then
    [[ -e "$TEST_DIR/awg0_left" ]] && { echo "5: awg0: <POINTOPOINT,UP> mtu 1280"; exit 0; }
    exit 1
fi
exit 0
STUB
    # qrencode: a 3.1 client set needs both QR codes, add refuses without it.
    cat > "$TEST_DIR/bin/qrencode" << 'STUB'
#!/bin/bash
out=""
while [ $# -gt 0 ]; do
    if [ "$1" = "-o" ]; then out="$2"; shift; fi
    shift
done
cat >/dev/null
[ -n "$out" ] && printf 'PNG' > "$out"
exit 0
STUB
    for c in curl wget; do
        printf '#!/bin/bash\necho "%s $*" >> "%s/net.log"\nexit 1\n' "$c" "$TEST_DIR" > "$TEST_DIR/bin/$c"
    done
    chmod +x "$TEST_DIR/bin/"*
    export PATH="$TEST_DIR/bin:$PATH"

    cat > "$A/awgsetup_cfg.init" << 'CONF'
export AWG_PORT=39743
export AWG_TUNNEL_SUBNET='10.9.9.1/24'
export DISABLE_IPV6=1
export ALLOWED_IPS_MODE=1
export ALLOWED_IPS='0.0.0.0/0'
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
export AWG_ENDPOINT='203.0.113.5'
CONF
    SC="$A/awg0.conf"
    _write_conf ""
    MOCK_ARGS=(--conf-dir="$A" --server-conf="$SC")
    export AWG_SKIP_APPLY=1
}

# _etc_layout : move the server config out of the working directory, as on a
# real server. In the default layout awg0.conf also matches $AWG_DIR/*.conf and
# rides in clients/ of every archive, which would mask the server/ copy.
_etc_layout() {
    mkdir -p "$TEST_DIR/etc"
    mv "$SC" "$TEST_DIR/etc/awg0.conf"
    SC="$TEST_DIR/etc/awg0.conf"
    MOCK_ARGS=(--conf-dir="$A" --server-conf="$SC")
}

teardown() {
    unset AWG_SKIP_APPLY
    [[ -n "${TEST_DIR:-}" ]] && rm -rf "$TEST_DIR"
    _crond_state > "$BATS_TEST_TMPDIR/crond.after"
    cmp -s "$BATS_FILE_TMPDIR/crond.before" "$BATS_TEST_TMPDIR/crond.after" || {
        echo "host /etc/cron.d changed" >&2
        return 1
    }
}

# _write_conf <key or empty> [S1] : server config, with HeaderProtectionKey when a key is given
_write_conf() {
    local key="$1" s1="${2:-72}"
    {
        printf '[Interface]\nPrivateKey = TESTKEY\n'
        [[ -n "$key" ]] && printf 'HeaderProtectionKey = %s\nContentPaddingAddition = 32-128\n' "$key"
        printf 'Address = 10.9.9.1/24\nMTU = 1280\nListenPort = 39743\n'
        printf 'Jc = 6\nJmin = 55\nJmax = 380\nS1 = %s\nS2 = 56\nS3 = 32\nS4 = 16\n' "$s1"
        printf 'H1 = 100000-800000\nH2 = 1000000-8000000\nH3 = 10000000-80000000\nH4 = 100000000-800000000\n'
    } > "$SC"
    chmod 600 "$SC"
}

# _make_31 <key> : turn the sandbox into a consistent 3.1 installation
_make_31() {
    sed -i '/AWG_PROTOCOL/d' "$A/awgsetup_cfg.init"
    printf "export AWG_PROTOCOL='3.1'\n" >> "$A/awgsetup_cfg.init"
    _write_conf "$1"
    ( umask 077; printf '%s\n' "$1" > "$A/server_hpk.key" )
}

_make_20() {
    sed -i '/AWG_PROTOCOL/d' "$A/awgsetup_cfg.init"
    printf "export AWG_PROTOCOL='2.0'\n" >> "$A/awgsetup_cfg.init"
    _write_conf ""
    rm -f "$A/server_hpk.key"
}

_lib_for() {
    case "$1" in
        *_en.sh) cp "$BATS_TEST_DIRNAME/../awg_common_en.sh" "$A/awg_common.sh" ;;
        *)       cp "$BATS_TEST_DIRNAME/../awg_common.sh" "$A/awg_common.sh" ;;
    esac
}

_m() {
    local s="$1"; shift
    _lib_for "$s"
    run --separate-stderr timeout 60 bash "$s" "$@" --yes "${MOCK_ARGS[@]}"
}

# _backup <script> : make a backup, print its path
_backup() {
    local s="$1" out path
    _lib_for "$s"
    out=$(timeout 60 bash "$s" backup --json "${MOCK_ARGS[@]}" 2>/dev/null) || return 1
    path=$(printf '%s' "$out" | jq -re '.path') || return 1
    if tar -tzf "$path" | grep -qxE '(\./)?awg-expiry'; then
        echo "archive carries awg-expiry: $path" >&2
        return 1
    fi
    printf '%s\n' "$path"
}

# _retar <archive> <out> <command> : unpack, run a command in the tree, pack again
_retar() {
    local src="$1" out="$2" cmd="$3" d
    d=$(mktemp -d "$TEST_DIR/retar-XXXXXX")
    tar -xzf "$src" -C "$d"
    ( cd "$d" && eval "$cmd" )
    tar -czf "$out" -C "$d" .
    rm -rf "$d"
}

# _state : fingerprint of every live file restore may touch
_state() {
    ( cd "$A" && find . -path ./backups -prune -o -path ./archive -prune -o -type f ! -name '*.log' -print \
        | LC_ALL=C sort | while IFS= read -r f; do printf '%s %s\n' "$f" "$(cksum < "$f")"; done )
    # the server config in either layout
    printf 'SC %s\n' "$(cksum < "$SC")"
}

_nbackups() { find "$A/backups" -name 'awg_backup_*' 2>/dev/null | wc -l; }

_mode() { stat -c %a "$1"; }

# 🔴 The case function is called as a plain command, never under `||` or `if`:
# there bash turns off set -e for the whole body, every failed assertion inside
# is ignored and only the last command decides. For the same reason a negated
# check is written with _nope, not `! cmd` (set -e ignores `!`).
_both() {
    local s
    for s in "$BATS_TEST_DIRNAME/../manage_amneziawg.sh" "$BATS_TEST_DIRNAME/../manage_amneziawg_en.sh"; do
        echo "# twin: ${s##*/}" >&3
        "$1" "$s"
        # fresh sandbox for the twin
        teardown; setup
    done
}

# _ok / _fail : status of the last `run`, with its output shown on a surprise
_ok() {
    [ "$status" -eq 0 ] && return 0
    printf 'expected rc 0, got %s\n--- stdout\n%s\n--- stderr\n%s\n' "$status" "$output" "$stderr" >&2
    return 1
}
_fail() {
    [ "$status" -ne 0 ] && return 0
    printf 'expected a failure, got rc 0\n--- stdout\n%s\n--- stderr\n%s\n' "$output" "$stderr" >&2
    return 1
}

# _nope <command string> : fail when the command succeeds
_nope() {
    if eval "$1"; then echo "must not hold: $1" >&2; return 1; fi
    return 0
}

_ru() { [[ "$1" != *_en.sh ]]; }

# ------------------------------------------------------------------ backup

_b_31_carries_key() {
    local s="$1" b
    _make_31 "$K1"
    # a hand chmod on the live key must not widen the copy in the archive
    chmod 644 "$A/server_hpk.key"
    b=$(_backup "$s")
    [ -n "$b" ]
    local d; d=$(mktemp -d "$TEST_DIR/x-XXXXXX")
    tar -xzf "$b" -C "$d"
    [ -f "$d/server_hpk.key" ]
    [ "$(cat "$d/server_hpk.key")" = "$K1" ]
    [ "$(_mode "$d/server_hpk.key")" = 600 ]
}
@test "backup on 3.1 carries server_hpk.key, mode 600, same bytes" { _both _b_31_carries_key; }

_b_31_mismatch_refused() {
    local s="$1" before
    _make_31 "$K1"
    printf '%s\n' "$K2" > "$A/server_hpk.key"
    before=$(find "$A/backups" -name 'awg_backup_*' 2>/dev/null | wc -l)
    _m "$s" backup
    _fail
    [[ "$output$stderr" == *"server_hpk.key"* ]]
    [ "$(find "$A/backups" -name 'awg_backup_*' 2>/dev/null | wc -l)" -eq "$before" ]
}
@test "backup on 3.1 refuses when the key file and awg0.conf disagree" { _both _b_31_mismatch_refused; }

_b_31_lost_file_restored() {
    local s="$1" b d
    _make_31 "$K1"
    rm -f "$A/server_hpk.key"
    b=$(_backup "$s")
    [ -n "$b" ]
    d=$(mktemp -d "$TEST_DIR/x-XXXXXX")
    tar -xzf "$b" -C "$d"
    [ "$(cat "$d/server_hpk.key")" = "$K1" ]
    [ "$(cat "$A/server_hpk.key")" = "$K1" ]
}
@test "backup on 3.1 with a lost key file restores it from awg0.conf and carries it" { _both _b_31_lost_file_restored; }

_b_20_no_key() {
    local s="$1" b
    _make_20
    b=$(_backup "$s")
    [ -n "$b" ]
    _nope 'tar -tzf "$b" | grep -qE "(^|/)server_hpk\.key$"'
}
@test "backup on 2.0 carries no server_hpk.key" { _both _b_20_no_key; }

# ------------------------------------------------- backup permissions (#256)
# Modes are set when a thing is created, never by a chmod afterwards: a chmod
# on a file or directory with a POSIX ACL recomputes the mask from the group
# bits and silently turns the named entries off. So backups/ gets 700 only when
# backup creates it, an existing backups/ keeps the mode and the ACL its owner
# gave it, and the archive is born under umask 077 (600 without an ACL; with a
# default ACL on backups/ the ACL decides, by POSIX). A path that is already
# taken is refused: tar would reuse the old file and keep its old mode.

_b_new_dir_modes() {
    local s="$1" b
    _make_20
    rm -rf "$A/backups"
    b=$(umask 022; _backup "$s")
    [ -n "$b" ]
    [ "$(_mode "$A/backups")" = 700 ] || { echo "backups/ $(_mode "$A/backups")" >&2; return 1; }
    [ "$(_mode "$b")" = 600 ] || { echo "archive $(_mode "$b")" >&2; return 1; }
}
@test "backup into a new working directory: backups/ 700, archive 600" { _both _b_new_dir_modes; }

_b_existing_dir_kept() {
    local s="$1" b
    _make_20
    mkdir -p "$A/backups"
    chmod 750 "$A/backups"
    b=$(umask 022; _backup "$s")
    [ -n "$b" ]
    [ "$(_mode "$A/backups")" = 750 ] || { echo "backups/ became $(_mode "$A/backups")" >&2; return 1; }
    [ "$(_mode "$b")" = 600 ] || { echo "archive $(_mode "$b")" >&2; return 1; }
}
@test "backup keeps the mode of an existing backups/" { _both _b_existing_dir_kept; }

# _acl_ok : setfacl works on the sandbox file system
_acl_ok() {
    command -v setfacl > /dev/null && command -v getfacl > /dev/null || return 1
    : > "$TEST_DIR/acl-probe" && setfacl -m u:65534:r "$TEST_DIR/acl-probe" 2> /dev/null
}

_b_default_acl_kept() {
    local s="$1" b acl
    _make_20
    mkdir -p "$A/backups"
    chmod 700 "$A/backups"
    setfacl -m u:65534:rx "$A/backups"
    setfacl -d -m u:65534:r "$A/backups"
    b=$(umask 022; _backup "$s")
    [ -n "$b" ]
    # the directory entry is still in force: its mask was not reset
    acl=$(getfacl -n "$A/backups" 2> /dev/null)
    [[ "$acl" == *"user:65534:r-x"* ]] || { echo "$acl" >&2; return 1; }
    _nope '[[ "$acl" == *"#effective:"* ]]'
    # the archive inherited the entry, and it is in force too
    acl=$(getfacl -n "$b" 2> /dev/null)
    [[ "$acl" == *"user:65534:r--"* ]] || { echo "$acl" >&2; return 1; }
    _nope '[[ "$acl" == *"#effective:"* ]]'
    # no access for others in any case
    [[ "$acl" == *"other::---"* ]] || { echo "$acl" >&2; return 1; }
}
@test "backup keeps a default ACL on backups/ in force, for the directory and the archive" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _both _b_default_acl_kept
}

_b_path_taken() {
    local s="$1" real_date taken
    _make_20
    mkdir -p "$A/backups"
    real_date=$(PATH=/usr/bin:/bin command -v date)
    # the archive name is built from date +%F_%H-%M-%S.%3N: freeze it
    cat > "$TEST_DIR/bin/date" << STUB
#!/bin/bash
[[ "\$1" == "+%F_%H-%M-%S.%3N" ]] && { echo 2026-11-28_12-00-00.000; exit 0; }
exec "$real_date" "\$@"
STUB
    chmod +x "$TEST_DIR/bin/date"
    taken="$A/backups/awg_backup_2026-11-28_12-00-00.000.tar.gz"
    printf 'old\n' > "$taken"
    chmod 644 "$taken"
    _m "$s" backup
    _fail
    [[ "$output$stderr" == *"$taken"* ]] || { echo "no path named" >&2; return 1; }
    [ "$(cat "$taken")" = old ]
    [ "$(_mode "$taken")" = 644 ]
    # a dangling link counts as taken too: tar would write through it
    rm -f "$taken"; ln -s "$TEST_DIR/target" "$taken"
    _m "$s" backup
    _fail
    [ ! -e "$TEST_DIR/target" ] || { echo "wrote through the link" >&2; return 1; }
}
@test "backup refuses an archive path that is already taken and leaves the file alone" { _both _b_path_taken; }

_b_tar_fail_cleans() {
    local s="$1" real_tar
    _make_20
    real_tar=$(PATH=/usr/bin:/bin command -v tar)
    # tar that leaves half an archive and fails, as on a full disk
    cat > "$TEST_DIR/bin/tar" << STUB
#!/bin/bash
if [[ "\$1" == -czf ]]; then printf partial > "\$2"; echo "tar: write error" >&2; exit 2; fi
exec "$real_tar" "\$@"
STUB
    chmod +x "$TEST_DIR/bin/tar"
    _m "$s" backup
    _fail
    [ "$(_nbackups)" -eq 0 ] || { echo "a partial archive is left in backups/" >&2; return 1; }
}
@test "backup that tar fails to write leaves no partial archive in backups/" { _both _b_tar_fail_cleans; }

# ------------------------------------------------------------------ restore

_r_31_roundtrip() {
    local s="$1" b
    _make_31 "$K1"
    b=$(_backup "$s")
    _make_31 "$K2"
    _m "$s" restore "$b"
    _ok
    grep -qxF "HeaderProtectionKey = $K1" "$SC"
    [ "$(cat "$A/server_hpk.key")" = "$K1" ]
    [ "$(_mode "$A/server_hpk.key")" = 600 ]
    [ ! -L "$A/server_hpk.key" ]
}
@test "restore 3.1 over 3.1 brings back the archived key in the config and the file" { _both _r_31_roundtrip; }

_r_31_over_20() {
    local s="$1" b
    _make_31 "$K1"
    b=$(_backup "$s")
    _make_20
    _m "$s" restore "$b"
    _ok
    grep -q "AWG_PROTOCOL='3.1'" "$A/awgsetup_cfg.init"
    [ "$(cat "$A/server_hpk.key")" = "$K1" ]
    [ "$(_mode "$A/server_hpk.key")" = 600 ]
}
@test "restore 3.1 over 2.0 places the key file with mode 600" { _both _r_31_over_20; }

_r_20_over_31_archives_key() {
    local s="$1" b arch
    _make_20
    b=$(_backup "$s")
    _make_31 "$K1"
    _m "$s" restore "$b"
    _ok
    grep -q "AWG_PROTOCOL='2.0'" "$A/awgsetup_cfg.init"
    [ ! -e "$A/server_hpk.key" ]
    arch=$(find "$A/archive" -path '*-3.1/server_hpk.key' 2>/dev/null)
    [ "$(printf '%s\n' "$arch" | grep -c .)" -eq 1 ]
    [ "$(cat "$arch")" = "$K1" ]
    [ "$(_mode "$arch")" = 600 ]
    [ "$(_mode "$A/archive")" = 700 ]
    [ "$(_mode "${arch%/*}")" = 700 ]
}
@test "restore 2.0 over 3.1 moves the live key into archive/<time>-3.1/, directories 700" { _both _r_20_over_31_archives_key; }

_r_candidate_mismatch() {
    local s="$1" b bad before nb
    _make_31 "$K1"
    b=$(_backup "$s")
    bad="$TEST_DIR/bad.tar.gz"
    _retar "$b" "$bad" "printf '%s\n' '$K2' > server_hpk.key"
    before=$(_state)
    nb=$(_nbackups)
    : > "$TEST_DIR/systemctl.log"
    _m "$s" restore "$bad"
    _fail
    [[ "$output$stderr" == *"server_hpk.key"* ]]
    _nope 'grep -q "^systemctl stop" "$TEST_DIR/systemctl.log"'
    [ "$(_state)" = "$before" ]
    # the check runs before the snapshot: a refused restore leaves no archive behind
    [ "$(_nbackups)" -eq "$nb" ]
}
@test "restore refuses a candidate whose key file disagrees with its config, before stop" { _both _r_candidate_mismatch; }

_r_candidate_invalid_visible() {
    local s="$1" b bad before
    _make_31 "$K1"
    b=$(_backup "$s")
    bad="$TEST_DIR/bad.tar.gz"
    _retar "$b" "$bad" "sed -i 's/^S1 = .*/S1 = 5/' server/awg0.conf"
    before=$(_state)
    : > "$TEST_DIR/systemctl.log"
    _m "$s" restore "$bad"
    _fail
    # the reason is shown, not swallowed
    [[ "$output$stderr" == *"S1=5"* ]]
    _nope 'grep -q "^systemctl stop" "$TEST_DIR/systemctl.log"'
    [ "$(_state)" = "$before" ]
}
@test "restore validates the candidate config before stop and shows the reason" { _both _r_candidate_invalid_visible; }

_r_no_init_keeps_live_marker_31() {
    local s="$1" b bad before
    _make_20
    b=$(_backup "$s")
    bad="$TEST_DIR/noinit.tar.gz"
    _retar "$b" "$bad" "rm -f clients/awgsetup_cfg.init"
    _make_31 "$K1"
    before=$(_state)
    : > "$TEST_DIR/systemctl.log"
    _m "$s" restore "$bad"
    # live marker stays 3.1, the archived config has no key: refused before stop
    _fail
    [[ "$output$stderr" == *HeaderProtectionKey* ]]
    _nope 'grep -q "^systemctl stop" "$TEST_DIR/systemctl.log"'
    [ "$(_state)" = "$before" ]
}
@test "archive without init keeps the live 3.1 marker and a keyless config is refused" { _both _r_no_init_keeps_live_marker_31; }

_r_no_init_keeps_live_marker_20() {
    local s="$1" b bad
    _make_20
    b=$(_backup "$s")
    bad="$TEST_DIR/noinit.tar.gz"
    _retar "$b" "$bad" "rm -f clients/awgsetup_cfg.init"
    sed -i 's/^export AWG_Jc=6/export AWG_Jc=7/' "$A/awgsetup_cfg.init"
    _m "$s" restore "$bad"
    _ok
    grep -q '^export AWG_Jc=7' "$A/awgsetup_cfg.init"
    grep -q "AWG_PROTOCOL='2.0'" "$A/awgsetup_cfg.init"
}
@test "archive without init restores on 2.0 and leaves the live init in place" { _both _r_no_init_keeps_live_marker_20; }

_r_stop_fails() {
    local s="$1" b before
    _make_31 "$K1"
    b=$(_backup "$s")
    _make_31 "$K2"
    before=$(_state)
    touch "$TEST_DIR/fail_stop"
    _m "$s" restore "$b"
    _fail
    [ "$(_state)" = "$before" ]
    _nope 'grep -q "^systemctl start" "$TEST_DIR/systemctl.log"'
}
@test "a failed stop is fatal before any file is replaced" { _both _r_stop_fails; }

_r_awg0_left() {
    local s="$1" b before
    _make_31 "$K1"
    b=$(_backup "$s")
    _make_31 "$K2"
    before=$(_state)
    touch "$TEST_DIR/awg0_left"
    _m "$s" restore "$b"
    _fail
    [[ "$output$stderr" == *awg0* ]]
    [ "$(_state)" = "$before" ]
    # the service was stopped, so it is started again on the previous files
    grep -q '^systemctl stop' "$TEST_DIR/systemctl.log"
    grep -q '^systemctl start' "$TEST_DIR/systemctl.log"
}
@test "awg0 still present after stop is fatal before any file is replaced, the service is started again" { _both _r_awg0_left; }

_r_damaged_live_key_repairable() {
    local s="$1" b
    _make_31 "$K1"
    b=$(_backup "$s")
    printf 'garbage\n' > "$A/server_hpk.key"
    _m "$s" restore "$b"
    _ok
    [ "$(cat "$A/server_hpk.key")" = "$K1" ]
}
@test "restore repairs a damaged live key file: the snapshot does not refuse" { _both _r_damaged_live_key_repairable; }

# ------------------------------------------------------------------ rollback

_rb_31_over_20() {
    local s="$1" b before
    _make_31 "$K1"
    _m "$s" add alice
    _ok
    b=$(_backup "$s")
    _make_20
    rm -f "$A"/alice.* "$A/keys"/alice*
    before=$(_state)
    touch "$TEST_DIR/fail_start"
    _m "$s" restore "$b"
    _fail
    [ ! -e "$A/server_hpk.key" ]
    [ ! -e "$A/alice.conf" ]
    [ "$(_state)" = "$before" ]
}
@test "rollback of 3.1 over 2.0 removes the key file and the archived clients: exact pre-restore set" { _both _rb_31_over_20; }

_rb_20_over_31() {
    local s="$1" b before
    _make_20
    b=$(_backup "$s")
    _make_31 "$K1"
    before=$(_state)
    touch "$TEST_DIR/fail_start"
    _m "$s" restore "$b"
    _fail
    [ "$(cat "$A/server_hpk.key")" = "$K1" ]
    [ "$(_mode "$A/server_hpk.key")" = 600 ]
    [ "$(_state)" = "$before" ]
    [ -z "$(find "$A/archive" -type f 2>/dev/null)" ]
}
@test "rollback of 2.0 over 3.1 returns the key file, the marker and the config" { _both _rb_20_over_31; }

_rb_31_over_31() {
    local s="$1" b before
    _make_31 "$K1"
    b=$(_backup "$s")
    _make_31 "$K2"
    before=$(_state)
    touch "$TEST_DIR/fail_start"
    _m "$s" restore "$b"
    _fail
    [ "$(cat "$A/server_hpk.key")" = "$K2" ]
    [ "$(_state)" = "$before" ]
}
@test "rollback of 3.1 over 3.1 returns the previous key" { _both _rb_31_over_31; }

# ------------------------------------------------------------------ more restore cases

_r_31_archive_without_keyfile() {
    local s="$1" b bad
    _make_31 "$K1"
    b=$(_backup "$s")
    bad="$TEST_DIR/nokey.tar.gz"
    _retar "$b" "$bad" "rm -f server_hpk.key"
    _make_31 "$K2"
    _m "$s" restore "$bad"
    _ok
    [ "$(cat "$A/server_hpk.key")" = "$K1" ]
    [ "$(_mode "$A/server_hpk.key")" = 600 ]
}
@test "a 3.1 archive without the key file gets it from its own config" { _both _r_31_archive_without_keyfile; }

_r_json_refusal() {
    local s="$1" b bad
    _make_31 "$K1"
    b=$(_backup "$s")
    bad="$TEST_DIR/bad.tar.gz"
    _retar "$b" "$bad" "printf '%s\n' '$K2' > server_hpk.key"
    _m "$s" restore "$bad" --json
    _fail
    printf '%s' "$output" | jq -e '.command == "restore" and .ok == false and .applied == false and .rolled_back == false' >/dev/null
}
@test "a refused restore answers --json with ok=false, applied=false, rolled_back=false" { _both _r_json_refusal; }

_r_live_key_link_refused() {
    local s="$1" b nb
    _make_31 "$K1"
    b=$(_backup "$s")
    printf 'bait\n' > "$TEST_DIR/bait"
    rm -f "$A/server_hpk.key"
    ln -s "$TEST_DIR/bait" "$A/server_hpk.key"
    nb=$(_nbackups)
    : > "$TEST_DIR/systemctl.log"
    _m "$s" restore "$b"
    _fail
    [[ "$output$stderr" == *server_hpk.key* ]]
    # nothing written through the link, the link itself kept, nothing stopped
    [ "$(cat "$TEST_DIR/bait")" = bait ]
    [ -L "$A/server_hpk.key" ]
    _nope 'grep -q "^systemctl stop" "$TEST_DIR/systemctl.log"'
    [ "$(_nbackups)" -eq "$nb" ]
}
@test "a live key path that is a link is refused before the snapshot and the stop" { _both _r_live_key_link_refused; }

_r_live_key_dir_refused() {
    local s="$1" b
    _make_31 "$K1"
    b=$(_backup "$s")
    rm -f "$A/server_hpk.key"
    mkdir "$A/server_hpk.key"
    : > "$TEST_DIR/systemctl.log"
    _m "$s" restore "$b"
    _fail
    [ -d "$A/server_hpk.key" ]
    [ -z "$(ls -A "$A/server_hpk.key")" ]
    _nope 'grep -q "^systemctl stop" "$TEST_DIR/systemctl.log"'
}
@test "a live key path that is a directory is refused before the stop" { _both _r_live_key_dir_refused; }

# ------------------------------------------------------------------ config outside AWG_DIR

_etc_roundtrip() {
    local s="$1" b
    _etc_layout
    _make_31 "$K1"
    b=$(_backup "$s")
    # the server config rides only in server/, nothing masks that copy
    _nope 'tar -tzf "$b" | grep -qE "(^|/)clients/awg0\.conf$"'
    _make_31 "$K2"
    _m "$s" restore "$b"
    _ok
    grep -qxF "HeaderProtectionKey = $K1" "$SC"
    [ "$(cat "$A/server_hpk.key")" = "$K1" ]
    [ ! -e "$A/awg0.conf" ]
}
@test "config outside the working directory: 3.1 roundtrip restores the server config from server/" { _both _etc_roundtrip; }

_etc_rollback() {
    local s="$1" b before
    _etc_layout
    _make_31 "$K1"
    _m "$s" add alice
    _ok
    b=$(_backup "$s")
    _make_20
    rm -f "$A"/alice.* "$A/keys"/alice*
    before=$(_state)
    touch "$TEST_DIR/fail_start"
    _m "$s" restore "$b"
    _fail
    [ ! -e "$A/server_hpk.key" ]
    [ ! -e "$A/alice.conf" ]
    [ ! -e "$A/awg0.conf" ]
    [ "$(_state)" = "$before" ]
}
@test "config outside the working directory: rollback of 3.1 over 2.0 is exact" { _both _etc_rollback; }

# ------------------------------------------------------------------ loud where it used to be quiet

_b_refused_key_without_31() {
    local s="$1" marker="$2" nb
    _make_31 "$K1"
    sed -i '/AWG_PROTOCOL/d' "$A/awgsetup_cfg.init"
    printf "export AWG_PROTOCOL='%s'\n" "$marker" >> "$A/awgsetup_cfg.init"
    nb=$(_nbackups)
    _m "$s" backup
    _fail
    [[ "$output$stderr" == *HeaderProtectionKey* || "$output$stderr" == *AWG_PROTOCOL* ]]
    [ "$(_nbackups)" -eq "$nb" ]
}
_b_refused_broken_marker() { _b_refused_key_without_31 "$1" 9.9; }
_b_refused_marker_20() { _b_refused_key_without_31 "$1" 2.0; }
@test "backup refuses a key in awg0.conf under a broken marker: the archive would not restore" { _both _b_refused_broken_marker; }
@test "backup refuses a key in awg0.conf under marker 2.0: the archive would not restore" { _both _b_refused_marker_20; }

_rb_json_complete() {
    local s="$1" b
    _make_20
    b=$(_backup "$s")
    _make_31 "$K1"
    touch "$TEST_DIR/fail_start"
    _m "$s" restore "$b" --json
    _fail
    printf '%s' "$output" | jq -e '.rolled_back == true and .rollback_complete == true' >/dev/null
}
@test "a full rollback answers --json with rolled_back=true and rollback_complete=true" { _both _rb_json_complete; }

# cp into the client key directory fails: restore goes to rollback, and the
# rollback cannot put the client keys back either.
_rb_json_partial() {
    local s="$1" target="${2:-$A/keys/}" src="${3:-}" b real_cp
    _make_31 "$K1"
    _m "$s" add alice
    _ok
    b=$(_backup "$s")
    real_cp=$(PATH=/usr/bin:/bin command -v cp)
    cat > "$TEST_DIR/bin/cp" << STUB
#!/bin/bash
if [[ -e "$TEST_DIR/fail_cp_keys" ]]; then
    # fails only the copy into the target, and with a source filter only when a source matches it
    hit=0; tgt=0
    for a in "\$@"; do
        [[ "\$a" == "$target" ]] && tgt=1
        [[ -z "$src" || "\$a" == *"$src"* ]] && hit=1
    done
    (( tgt && hit )) && exit 1
fi
exec "$real_cp" "\$@"
STUB
    chmod +x "$TEST_DIR/bin/cp"
    # restore copies client files with awg_copy_inherit (cat into a temp file
    # born with the right mode, #437), rollback with cp: fail both on that source
    if [[ -n "$src" ]]; then
        local real_cat
        real_cat=$(PATH=/usr/bin:/bin command -v cat)
        cat > "$TEST_DIR/bin/cat" << STUB
#!/bin/bash
if [[ -e "$TEST_DIR/fail_cp_keys" ]]; then
    for a in "\$@"; do [[ "\$a" == *"$src"* ]] && exit 1; done
fi
exec "$real_cat" "\$@"
STUB
        chmod +x "$TEST_DIR/bin/cat"
    fi
    touch "$TEST_DIR/fail_cp_keys"
    _m "$s" restore "$b" --json
    _fail
    printf '%s' "$output" | jq -e '.rolled_back == true and .rollback_complete == false' >/dev/null \
        || { printf 'envelope: %s\nstderr: %s\n' "$output" "$stderr" >&2; return 1; }
    [[ "$stderr" == *"${target%/}"* ]]
}
@test "a partial rollback answers --json with rollback_complete=false and names the snapshot" { _both _rb_json_partial; }
_rb_json_partial_clients() { _rb_json_partial "$1" "$A/" /clients/; }
@test "a partial rollback of the client files answers --json with rollback_complete=false" { _both _rb_json_partial_clients; }

# rm of the client files fails during rollback: the archived client stays, so
# the rollback is not complete. (The cron file copy is counted the same way; it
# is not exercised here because the sandbox never touches the host /etc/cron.d.)
_rb_json_partial_prune() {
    local s="$1" b real_rm
    _make_31 "$K1"
    _m "$s" add alice
    _ok
    b=$(_backup "$s")
    _make_20
    rm -f "$A"/alice.* "$A/keys"/alice*
    real_rm=$(PATH=/usr/bin:/bin command -v rm)
    cat > "$TEST_DIR/bin/rm" << STUB
#!/bin/bash
if [[ -e "$TEST_DIR/fail_rm_clients" ]]; then
    for a in "\$@"; do [[ "\$a" == "$A/alice.conf" ]] && exit 1; done
fi
exec "$real_rm" "\$@"
STUB
    chmod +x "$TEST_DIR/bin/rm"
    # arm the failing rm only once restore is past its own prune: the start fails,
    # rollback runs its prune with the flag set
    cat > "$TEST_DIR/bin/systemctl" << STUB
#!/bin/bash
echo "systemctl \$*" >> "$TEST_DIR/systemctl.log"
if [[ "\$1" == "start" ]]; then touch "$TEST_DIR/fail_rm_clients"; exit 1; fi
exit 0
STUB
    chmod +x "$TEST_DIR/bin/systemctl"
    _m "$s" restore "$b" --json
    _fail
    printf '%s' "$output" | jq -e '.rolled_back == true and .rollback_complete == false' >/dev/null \
        || { printf 'envelope: %s\nstderr: %s\n' "$output" "$stderr" >&2; return 1; }
}
@test "a rollback that cannot remove an archived client answers --json with rollback_complete=false" { _both _rb_json_partial_prune; }

# ------------------------------------------------------------------ environment check (Р6)

# _r_env_refused <script> <flag file> <flag content> <text the reason must name>
_r_env_refused() {
    local s="$1" flag="$2" content="$3" want="$4" b before nb
    _make_31 "$K1"
    b=$(_backup "$s")
    _make_31 "$K2"
    printf '%s\n' "$content" > "$TEST_DIR/$flag"
    before=$(_state)
    nb=$(_nbackups)
    : > "$TEST_DIR/systemctl.log"
    _m "$s" restore "$b"
    _fail
    [[ "$output$stderr" == *"$want"* ]] \
        || { printf 'reason does not name %s:\n%s\n%s\n' "$want" "$output" "$stderr" >&2; return 1; }
    _nope 'grep -q "^systemctl stop" "$TEST_DIR/systemctl.log"'
    [ "$(_state)" = "$before" ]
    [ "$(_nbackups)" -eq "$nb" ]
    [ -z "$(find "$TEST_DIR" -maxdepth 1 -name 'if_*')" ]
}
_r_env_tools_old()    { _r_env_refused "$1" tools_old    x amneziawg-tools; }
_r_env_module_line2() { _r_env_refused "$1" module_line2 x amneziawg-dkms; }
_r_env_kernel()       { _r_env_refused "$1" kver 6.1.0-25-amd64 6.7; }
_r_env_arm()          { _r_env_refused "$1" arch armhf ARM; }
# v6.2.0: 64-bit ARM passes the environment check like x86_64, so a 3.1 backup
# comes back there. The same roundtrip as _r_31_roundtrip, on an arm64 host.
_r_env_arm64_ok() {
    local s="$1" b
    _make_31 "$K1"
    b=$(_backup "$s")
    _make_31 "$K2"
    printf 'arm64\n' > "$TEST_DIR/arch"
    _m "$s" restore "$b"
    _ok
    grep -qxF "HeaderProtectionKey = $K1" "$SC"
}
@test "restore of a 3.1 backup is refused before stop when the tools do not know the third line" { _both _r_env_tools_old; }
@test "restore of a 3.1 backup is refused before stop on a second-line module" { _both _r_env_module_line2; }
@test "restore of a 3.1 backup is refused before stop on a kernel older than 6.7" { _both _r_env_kernel; }
@test "restore of a 3.1 backup is refused before stop on 32-bit ARM" { _both _r_env_arm; }
@test "restore of a 3.1 backup goes through on 64-bit ARM (v6.2.0)" { _both _r_env_arm64_ok; }

_r_env_probe_clean() {
    local s="$1" b
    _make_31 "$K1"
    b=$(_backup "$s")
    _make_31 "$K2"
    _m "$s" restore "$b"
    _ok
    # the probe really ran and left no temporary interface behind
    grep -q '^ip link add awgp' "$TEST_DIR/ip.log"
    [ -z "$(find "$TEST_DIR" -maxdepth 1 -name 'if_*')" ]
}
@test "restore of a 3.1 backup probes the module and leaves no temporary interface" { _both _r_env_probe_clean; }

# manage prints DEBUG lines to stdout under --verbose; the probe hands its
# verdict back on stdout, so its own diagnostics must not land there, or a
# healthy third-line module reads as "could not check".
_r_env_verbose() {
    local s="$1" b
    _make_31 "$K1"
    b=$(_backup "$s")
    _make_31 "$K2"
    _m "$s" restore "$b" --verbose
    _ok
    [ "$(cat "$A/server_hpk.key")" = "$K1" ]
    # the probe really spoke under --verbose (so the case is not vacuous)
    [[ "$output$stderr" == *"вердикт: третья линия"* || "$output$stderr" == *"verdict: third line"* ]] \
        || { printf 'probe diagnostics not seen:\n%s\n%s\n' "$output" "$stderr" >&2; return 1; }
}
@test "restore of a 3.1 backup works under --verbose: probe diagnostics do not corrupt the verdict" { _both _r_env_verbose; }

# A new manage with an older library of the same MAJOR.MINOR: the check is
# missing, and missing must mean "no", not a silent pass.
_r_env_old_library() {
    local s="$1" b before
    _make_31 "$K1"
    b=$(_backup "$s")
    _make_31 "$K2"
    : > "$TEST_DIR/systemctl.log"
    _lib_for "$s"
    sed -i '/^awg31_restore_blocker() {$/,/^}$/d' "$A/awg_common.sh"
    grep -q '^awg31_restore_blocker() {' "$A/awg_common.sh" && return 1
    # the library copy is itself a file in the sandbox: fingerprint after editing it
    before=$(_state)
    run --separate-stderr timeout 60 bash "$s" restore "$b" --yes "${MOCK_ARGS[@]}"
    _fail
    [[ "$output$stderr" == *awg_common.sh* ]]
    _nope 'grep -q "^systemctl stop" "$TEST_DIR/systemctl.log"'
    [ "$(_state)" = "$before" ]
}
@test "restore of a 3.1 backup is refused when the library lacks the environment check" { _both _r_env_old_library; }

# The probe could not remove its temporary interface: manage says so on exit.
_r_env_probe_leftover_warned() {
    local s="$1" b
    _make_31 "$K1"
    b=$(_backup "$s")
    _make_31 "$K2"
    : > "$TEST_DIR/fail_del"
    _m "$s" restore "$b"
    [[ "$output$stderr" == *"ip link show type amneziawg | grep awgp"* ]] \
        || { printf 'no leftover warning:\n%s\n%s\nTMPDIR=%s\n' "$output" "$stderr" "${TMPDIR:-}" >&2; ls -la "${TMPDIR:-/tmp}"/awg31probe* >&2 2>&1; cat "$TEST_DIR/ip.log" >&2; return 1; }
    /bin/rm -f "$TEST_DIR/fail_del" "$TEST_DIR"/if_* "${TMPDIR:-/tmp}"/awg31probe.*.iface 2>/dev/null || :
}
@test "a probe interface that could not be removed is reported when manage exits" { _both _r_env_probe_leftover_warned; }

_r_env_not_for_20() {
    local s="$1" b
    _make_20
    b=$(_backup "$s")
    _make_31 "$K1"
    : > "$TEST_DIR/tools_old"
    : > "$TEST_DIR/awg.log"
    _m "$s" restore "$b"
    _ok
    # a 2.0 candidate needs nothing from the third line: no probe at all
    _nope 'grep -qx "awg set" "$TEST_DIR/awg.log"'
    _nope 'grep -q "^ip link add awgp" "$TEST_DIR/ip.log" 2>/dev/null'
}
@test "restore of a 2.0 backup does not run the third-line environment check" { _both _r_env_not_for_20; }

# A dynamic "no syncconf" case cannot fail here: restore has no apply step at
# all and the sandbox sets AWG_SKIP_APPLY, so the source check below is the pin.

# ------------------------------------------------------------------ no syncconf

# `exec {fd}>&- 2>/dev/null` without a command applies BOTH redirections to the
# shell for good: after restore every later stderr line of manage went to
# /dev/null. The dynamic side of this is the probe-leftover case above (its
# warning is printed on exit, after the restore cleanup).
@test "no bare exec with a stderr redirection in any script (it would mute the shell)" {
    local s hits
    for s in "$BATS_TEST_DIRNAME"/../*.sh; do
        hits=$(grep -nE '(^|[;&|[:space:]])exec( +[0-9{][^ ;]*)+ +2>' "$s" | grep -vE '^\s*[0-9]+:\s*#' || true)
        [ -z "$hits" ] || { echo "$s: $hits"; return 1; }
    done
}

@test "neither restore nor its rollback calls syncconf (source, both twins)" {
    local s f body
    for s in "$BATS_TEST_DIRNAME/../manage_amneziawg.sh" "$BATS_TEST_DIRNAME/../manage_amneziawg_en.sh"; do
        for f in restore_backup _restore_do_rollback; do
            body=$(sed -n "/^${f}() {\$/,/^}\$/p" "$s")
            [ -n "$body" ]
            if grep -vE '^[[:space:]]*#' <<< "$body" | grep -qE 'syncconf|apply_config'; then echo "$f in $s calls syncconf/apply_config" >&2; return 1; fi
        done
    done
}

# ------------------------------------------- client files and ACL (#437)
# Same rule as #256, for the files of a client: add, regen, modify, expiry
# and restore create them with the right mode at birth, never chmod them
# afterwards. Without an ACL that is 600 whatever the caller's umask; with a
# default ACL on the working directory the ACL decides, so a separate user
# given read access (a bot) keeps it after every command.

# _acl_in_force <file> : the entry for uid 65534 is there and not masked off,
# and others get nothing
_acl_in_force() {
    local acl
    acl=$(getfacl -n "$1" 2> /dev/null)
    [[ "$acl" == *"user:65534:r"* ]] || { echo "$1: $acl" >&2; return 1; }
    [[ "$acl" != *"#effective:---"* ]] || { echo "$1 masked: $acl" >&2; return 1; }
    [[ "$acl" == *"other::---"* ]] || { echo "$1 others: $acl" >&2; return 1; }
}

# _client_files <name> : all five client files, one per line. A missing one
# is printed as MISSING:<path>, which fails every check made on it, so no file
# escapes the check by not being there.
_client_files() {
    local f
    for f in "$A/$1.conf" "$A/$1.png" "$A/$1.vpnuri" "$A/$1.vpnuri.png" "$A/expiry/$1"; do
        if [[ -f "$f" ]]; then printf '%s\n' "$f"; else printf 'MISSING:%s\n' "$f"; fi
    done
}

# _no_temp_left : no tmp.* in the working directory or in expiry/
_no_temp_left() {
    local left
    left=$(find "$A" -maxdepth 2 -name 'tmp.*' 2> /dev/null)
    [ -z "$left" ] || { echo "temp files left: $left" >&2; return 1; }
}

# _acl_grant : the working directory as the installer leaves it (700), with an
# entry and a default entry for uid 65534 on it and everything inside, with
# the same setfacl -R calls the issue gives
_acl_grant() {
    chmod 700 "$A"
    setfacl -R -m u:65534:rx "$A"
    setfacl -R -d -m u:65534:rx "$A"
}

_c_acl_add_regen() {
    local s="$1" f n
    umask 022
    export EXPIRY_CRON="$TEST_DIR/cron.d/awg-expiry"
    mkdir -p "$TEST_DIR/cron.d"
    _make_20
    _acl_grant
    _m "$s" add c1 --expires=7d; _ok
    n=0
    while IFS= read -r f; do _acl_in_force "$f"; n=$((n + 1)); done < <(_client_files c1)
    [ "$n" -eq 5 ] || { echo "only $n client files" >&2; return 1; }
    [ -e "$A/expiry/c1" ] || { echo "no expiry stamp" >&2; return 1; }
    _m "$s" regen c1; _ok
    n=0
    while IFS= read -r f; do _acl_in_force "$f"; n=$((n + 1)); done < <(_client_files c1)
    [ "$n" -eq 5 ]
    _m "$s" modify c1 DNS 9.9.9.9; _ok
    _m "$s" expiry c1 extend 1d; _ok
    n=0
    while IFS= read -r f; do _acl_in_force "$f"; n=$((n + 1)); done < <(_client_files c1)
    [ "$n" -eq 5 ]
    # the working directory itself keeps its entry, and no temp file is left
    _acl_in_force "$A"
    _no_temp_left
}
@test "add, regen, modify and expiry keep a default ACL on the working directory in force for every client file" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _both _c_acl_add_regen
}

_c_no_acl_modes() {
    local s="$1" f n=0
    umask 022
    export EXPIRY_CRON="$TEST_DIR/cron.d/awg-expiry"
    mkdir -p "$TEST_DIR/cron.d"
    _make_20
    _m "$s" add c1 --expires=7d; _ok
    _m "$s" regen c1; _ok
    _m "$s" modify c1 DNS 9.9.9.9; _ok
    _m "$s" expiry c1 extend 1d; _ok
    _no_temp_left
    while IFS= read -r f; do
        [ "$(_mode "$f")" = 600 ] || { echo "$f $(_mode "$f")" >&2; return 1; }
        n=$((n + 1))
    done < <(_client_files c1)
    [ "$n" -eq 5 ]
}
@test "without an ACL every client file is 600 even under umask 022" { _both _c_no_acl_modes; }

_c_acl_restore() {
    local s="$1" b f n=0
    umask 022
    export EXPIRY_CRON="$TEST_DIR/cron.d/awg-expiry"
    mkdir -p "$TEST_DIR/cron.d"
    _make_20
    _m "$s" add c1 --expires=7d; _ok
    b=$(_backup "$s")
    [ -n "$b" ]
    _acl_grant
    # restore has to create the files, not find them already carrying the ACL
    rm -f "$A"/c1.* "$A/expiry/c1"
    _m "$s" restore "$b"; _ok
    while IFS= read -r f; do _acl_in_force "$f"; n=$((n + 1)); done < <(_client_files c1)
    [ "$n" -eq 5 ]
}
@test "restore gives client files and expiry stamps the default ACL of the working directory" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _both _c_acl_restore
}

# a failed restore rolls back from a snapshot taken without ACLs: the client
# files and expiry stamps it puts back get the default ACL of the working
# directory too, so the separate user keeps access after the rollback. Under
# root's umask 077 the snapshot is unpacked without group bits, and cp -a
# would turn that into an empty mask.
_c_acl_rollback() {
    local s="$1" b f n=0 real_cp
    umask 022
    export EXPIRY_CRON="$TEST_DIR/cron.d/awg-expiry"
    mkdir -p "$TEST_DIR/cron.d"
    _make_20
    _m "$s" add c1 --expires=7d; _ok
    b=$(_backup "$s")
    [ -n "$b" ]
    _acl_grant
    # restore fails on the copy into the client key directory and rolls back
    real_cp=$(PATH=/usr/bin:/bin command -v cp)
    cat > "$TEST_DIR/bin/cp" << STUB
#!/bin/bash
for a in "\$@"; do [[ "\$a" == "$A/keys/" ]] && exit 1; done
exec "$real_cp" "\$@"
STUB
    chmod +x "$TEST_DIR/bin/cp"
    umask 077
    _m "$s" restore "$b" --json
    umask 022
    _fail
    printf '%s' "$output" | jq -e '.rolled_back == true' > /dev/null \
        || { printf 'envelope: %s\nstderr: %s\n' "$output" "$stderr" >&2; return 1; }
    rm -f "$TEST_DIR/bin/cp"
    while IFS= read -r f; do _acl_in_force "$f"; n=$((n + 1)); done < <(_client_files c1)
    [ "$n" -eq 5 ]
    _no_temp_left
}
@test "the rollback of a failed restore gives client files and expiry stamps the default ACL of the working directory" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _both _c_acl_rollback
}

# the same rollback without an ACL leaves every client file at 600
_c_rollback_no_acl_modes() {
    local s="$1" b f n=0 real_cp
    umask 022
    export EXPIRY_CRON="$TEST_DIR/cron.d/awg-expiry"
    mkdir -p "$TEST_DIR/cron.d"
    _make_20
    _m "$s" add c1 --expires=7d; _ok
    b=$(_backup "$s")
    [ -n "$b" ]
    real_cp=$(PATH=/usr/bin:/bin command -v cp)
    cat > "$TEST_DIR/bin/cp" << STUB
#!/bin/bash
for a in "\$@"; do [[ "\$a" == "$A/keys/" ]] && exit 1; done
exec "$real_cp" "\$@"
STUB
    chmod +x "$TEST_DIR/bin/cp"
    _m "$s" restore "$b" --json
    _fail
    printf '%s' "$output" | jq -e '.rolled_back == true' > /dev/null \
        || { printf 'envelope: %s\nstderr: %s\n' "$output" "$stderr" >&2; return 1; }
    rm -f "$TEST_DIR/bin/cp"
    while IFS= read -r f; do
        [ "$(_mode "$f")" = 600 ] || { echo "$f $(_mode "$f")" >&2; return 1; }
        n=$((n + 1))
    done < <(_client_files c1)
    [ "$n" -eq 5 ]
    _no_temp_left
}
@test "the rollback of a failed restore without an ACL leaves client files and expiry stamps at 600" { _both _c_rollback_no_acl_modes; }

_c_restore_no_acl_modes() {
    local s="$1" b f n=0
    umask 022
    export EXPIRY_CRON="$TEST_DIR/cron.d/awg-expiry"
    mkdir -p "$TEST_DIR/cron.d"
    _make_20
    _m "$s" add c1 --expires=7d; _ok
    b=$(_backup "$s")
    [ -n "$b" ]
    chmod 644 "$A/c1.conf"
    _m "$s" restore "$b"; _ok
    while IFS= read -r f; do
        [ "$(_mode "$f")" = 600 ] || { echo "$f $(_mode "$f")" >&2; return 1; }
        n=$((n + 1))
    done < <(_client_files c1)
    [ "$n" -eq 5 ]
}
@test "restore without an ACL leaves client files and expiry stamps at 600" { _both _c_restore_no_acl_modes; }

_c_acl_other_closed() {
    local s="$1" f n=0
    umask 022
    export EXPIRY_CRON="$TEST_DIR/cron.d/awg-expiry"
    mkdir -p "$TEST_DIR/cron.d"
    _make_20
    # a default ACL taken from a 755 directory lets others read
    chmod 755 "$A"
    setfacl -R -d -m u:65534:rx "$A"
    _m "$s" add c1 --expires=7d; _ok
    while IFS= read -r f; do _acl_in_force "$f"; n=$((n + 1)); done < <(_client_files c1)
    [ "$n" -eq 5 ]
}
@test "client files give others nothing even when the default ACL of the directory lets them read" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _both _c_acl_other_closed
}

# restore refuses before any change when the library is older than manage and
# has no awg_copy_inherit (a half-updated server)
_c_restore_old_lib() {
    local s="$1" b before
    umask 022
    export EXPIRY_CRON="$TEST_DIR/cron.d/awg-expiry"
    mkdir -p "$TEST_DIR/cron.d"
    _make_20
    _m "$s" add c1; _ok
    b=$(_backup "$s")
    [ -n "$b" ]
    _lib_for "$s"
    # the library without the function, as in 6.4.0
    sed -i '/^awg_copy_inherit() {/,/^}/d' "$A/awg_common.sh"
    _nope 'grep -q "^awg_copy_inherit()" "$A/awg_common.sh"'
    before=$(_state)
    : > "$TEST_DIR/systemctl.log"
    run --separate-stderr timeout 60 bash "$s" restore "$b" --yes "${MOCK_ARGS[@]}"
    _fail
    [[ "$stderr$output" == *awg_copy_inherit* ]] || { echo "no reason named: $stderr" >&2; return 1; }
    [ "$(_state)" = "$before" ] || { echo "files changed" >&2; return 1; }
    _nope 'grep -q "stop" "$TEST_DIR/systemctl.log"'
}
@test "restore on a library without awg_copy_inherit refuses before stopping or touching anything" { _both _c_restore_old_lib; }

# The cron line of client expiry names the work directory of the server where
# the backup was taken. restore writes it anew for this server's directory
# instead of copying it (--conf-dir, #268): a backup from /root/awg restored on
# a server in another directory would otherwise run the expiry check against a
# directory that does not exist.
_c_restore_cron_names_this_dir() {
    local s="$1" b
    export EXPIRY_CRON="$TEST_DIR/cron.d/awg-expiry"
    mkdir -p "$TEST_DIR/cron.d"
    _make_20
    _m "$s" add c1 --expires=7d; _ok
    b=$(_backup "$s")
    [ -n "$b" ]
    _retar "$b" "$b" "printf '%s\n' 'AWG_DIR=\"/srv/elsewhere\"' '*/5 * * * * root /bin/bash -c \"source /srv/elsewhere/awg_common.sh\"' > awg-expiry"
    tar -tzf "$b" | grep -qxE '(\./)?awg-expiry'
    rm -f "$EXPIRY_CRON"
    _m "$s" restore "$b"; _ok
    grep -qxF "AWG_DIR=\"$A\"" "$EXPIRY_CRON"
    run grep -c 'elsewhere' "$EXPIRY_CRON"
    [ "$output" = "0" ]
}
@test "restore writes the expiry cron for this server's work directory, not the one in the backup" { _both _c_restore_cron_names_this_dir; }

# A cron that cannot be written rolls the restore back: clients with a term in
# the backup would otherwise never be removed.
_c_restore_cron_fail_rolls_back() {
    local s="$1" b before
    export EXPIRY_CRON="$TEST_DIR/cron.d/awg-expiry"
    mkdir -p "$TEST_DIR/cron.d"
    _make_20
    _m "$s" add c1 --expires=7d; _ok
    b=$(_backup "$s")
    [ -n "$b" ]
    _retar "$b" "$b" "printf '%s\n' 'AWG_DIR=\"/srv/elsewhere\"' > awg-expiry"
    _m "$s" add c2; _ok
    rm -f "$EXPIRY_CRON"
    before=$(_state)
    chmod 555 "$TEST_DIR/cron.d"
    _m "$s" restore "$b"
    chmod 755 "$TEST_DIR/cron.d"
    _fail
    if _ru "$s"; then [[ "$stderr" == *"cron срока действия клиентов - запуск отката"* ]]; else [[ "$stderr" == *"expiry cron - rolling back"* ]]; fi
    [ "$(_state)" = "$before" ]
    [ ! -e "$EXPIRY_CRON" ]
}
@test "restore rolls back when the expiry cron cannot be written" {
    [ "$(id -u)" -ne 0 ] || skip "root writes into a read-only directory"
    _both _c_restore_cron_fail_rolls_back
}
