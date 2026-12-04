#!/usr/bin/env bats
# D#436 - client files in $AWG_DIR/clients (installer flag --clients-subdir, 6.6.0).
# The install writes CLIENTS_SUBDIR=1 to awgsetup_cfg.init; new clients get their
# .conf/.png/.vpnuri/.vpnuri.png in $AWG_DIR/clients, an existing client stays
# where its files are, and files of one client in both folders are refused
# rather than guessed. Backup keeps the flat clients/ section of the archive;
# restore puts the clients into the layout of the server it runs on.
#
# Harness: the sandbox of test_awg31_backup_restore.bats (the real manage
# scripts end to end, stubbed awg, awg-quick, systemctl, ip, qrencode, curl and
# wget), always with the server config outside the working directory, as on a
# real server. restore writes /etc/cron.d/awg-expiry by a literal path, so the
# file skips when the host has one, and teardown checks the host /etc/cron.d.

# shellcheck disable=SC2154  # $stderr is set by `run --separate-stderr`

bats_require_minimum_version 1.5.0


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

# ------------------------------------------------------------------ layout helpers

# _sub : the install was made with --clients-subdir
_sub() { printf 'export CLIENTS_SUBDIR=1\n' >> "$A/awgsetup_cfg.init"; }

# _conf_of <json> : the first "conf" path in a manage --json answer
_conf_of() { printf '%s' "$1" | jq -r '[.. | objects | select(has("conf")) | .conf] | .[0]'; }

# _only_in <dir> <name> : the client's config is in <dir> and nowhere else
_only_in() {
    local other="$A/clients"
    [[ "$1" == "$A/clients" ]] && other="$A"
    [ -f "$1/$2.conf" ] || { echo "$2.conf not in $1" >&2; ls -la "$A" "$A/clients" >&2 2>/dev/null; return 1; }
    [ ! -e "$other/$2.conf" ] || { echo "$2.conf also in $other" >&2; return 1; }
}

# ------------------------------------------------------------------ new clients

_t_add_subdir() {
    local s="$1"
    _etc_layout; _sub
    _m "$s" add bob --json
    _ok
    _only_in "$A/clients" bob
    [ "$(_conf_of "$output")" = "$A/clients/bob.conf" ]
    [ -f "$A/clients/bob.png" ] && [ -f "$A/clients/bob.vpnuri" ]
    [ "$(_mode "$A/clients")" = 700 ]
    # keys and the expiry stamps do not move with the layout
    [ -f "$A/keys/bob.private" ] && [ -f "$A/keys/bob.public" ]
    _m "$s" regen bob --json
    _ok
    _only_in "$A/clients" bob
    [ "$(_conf_of "$output")" = "$A/clients/bob.conf" ]
    _m "$s" modify bob DNS 9.9.9.9
    _ok
    grep -qx 'DNS = 9.9.9.9' "$A/clients/bob.conf"
    _m "$s" list --json
    _ok
    [ "$(printf '%s' "$output" | jq -r '[.[].name] | join(",")')" = bob ]
    # list reads the address from the config in clients/
    [[ "$(printf '%s' "$output" | jq -r '.[0].ip')" =~ ^10\.9\.9\.[0-9]+$ ]] || { echo "list ip: $output" >&2; return 1; }
    _m "$s" remove bob
    _ok
    _nope 'compgen -G "$A/clients/bob*" >/dev/null'
    [ ! -e "$A/keys/bob.private" ]
}
@test "--clients-subdir install: add, regen, modify, list, remove work in \$AWG_DIR/clients" { _both _t_add_subdir; }

_t_add_flat() {
    local s="$1"
    _etc_layout
    # a key in the environment of root is not the install's layout
    CLIENTS_SUBDIR=1 _m "$s" add bob --json
    _ok
    _only_in "$A" bob
    [ "$(_conf_of "$output")" = "$A/bob.conf" ]
    [ ! -e "$A/clients" ]
}
@test "without the key the files stay in \$AWG_DIR, the key from the environment is ignored" { _both _t_add_flat; }

_t_bad_value() {
    local s="$1"
    _etc_layout
    printf "export CLIENTS_SUBDIR='yes'\n" >> "$A/awgsetup_cfg.init"
    _m "$s" add bob
    _fail
    _nope 'compgen -G "$A/bob.*" >/dev/null || compgen -G "$A/clients/bob.*" >/dev/null'
    [[ "$stderr" == *CLIENTS_SUBDIR*"$A/awgsetup_cfg.init"* ]]
}
@test "a CLIENTS_SUBDIR value other than 0/1 stops add with the key named, no files are made" { _both _t_bad_value; }

# ------------------------------------------------------------------ mixed and conflicting

_t_flat_client_stays() {
    local s="$1"
    _etc_layout
    _m "$s" add alice
    _ok
    _sub
    # the existing client is found and edited where it is, new ones go to clients/
    _m "$s" regen alice --json
    _ok
    _only_in "$A" alice
    [ "$(_conf_of "$output")" = "$A/alice.conf" ]
    _m "$s" modify alice DNS 9.9.9.9
    _ok
    grep -qx 'DNS = 9.9.9.9' "$A/alice.conf"
    _m "$s" add carol
    _ok
    _only_in "$A/clients" carol
    _m "$s" list --json
    _ok
    [ "$(printf '%s' "$output" | jq -r '[.[].name] | sort | join(",")')" = alice,carol ]
    _m "$s" rename alice alfred --json
    _ok
    _only_in "$A" alfred
}
@test "an existing client in \$AWG_DIR stays there on a server with the key; new ones go to clients/" { _both _t_flat_client_stays; }

_t_both_refused() {
    local s="$1" b
    _etc_layout; _sub
    _m "$s" add alice
    _ok
    cp -a "$A/clients/alice.conf" "$A/alice.conf"
    _m "$s" regen alice
    _fail
    [[ "$stderr" == *"$A/clients"* ]]
    _m "$s" modify alice DNS 9.9.9.9
    _fail
    _nope 'grep -q "DNS = 9.9.9.9" "$A/alice.conf" "$A/clients/alice.conf"'
    _m "$s" rename alice bob --json
    _fail
    [ "$(printf '%s' "$output" | jq -r .error)" = "client files are in both folders" ]
    [ -f "$A/clients/alice.conf" ] && [ -f "$A/alice.conf" ]
    _m "$s" backup
    _fail
    [[ "$stderr" == *alice*"$A/clients"* ]]
    [ "$(_nbackups)" -eq 0 ]
    # remove clears both copies: a leftover in the other folder would bring the client back
    _m "$s" remove alice
    _ok
    [ ! -e "$A/alice.conf" ] && [ ! -e "$A/clients/alice.conf" ]
    _nope 'compgen -G "$A/clients/alice*" >/dev/null || compgen -G "$A/alice.*" >/dev/null'
}
@test "files of one client in both folders: regen, modify, rename, backup refuse; remove clears both" { _both _t_both_refused; }

_t_rename_subdir() {
    local s="$1"
    _etc_layout; _sub
    _m "$s" add bob
    _ok
    printf 'old\n' > "$A/clients/bob.conf.bak-2026-12-01_10-00-00"
    _m "$s" rename bob dave --json
    _ok
    _only_in "$A/clients" dave
    [ -f "$A/clients/dave.png" ] && [ -f "$A/clients/dave.conf.bak-2026-12-01_10-00-00" ]
    [ "$(printf '%s' "$output" | jq -r .conf)" = "$A/clients/dave.conf" ]
    # a file of the new name in the other folder is foreign: refuse, change nothing
    printf 'x' > "$A/erin.png"
    _m "$s" rename dave erin --json
    _fail
    [[ "$(printf '%s' "$output" | jq -r .error)" == *"$A/erin.png"* ]]
    _only_in "$A/clients" dave
}
@test "rename inside clients/: files and .conf.bak move there; a new-name file in \$AWG_DIR refuses" { _both _t_rename_subdir; }

# ------------------------------------------------------------------ backup and restore

_t_backup_subdir() {
    local s="$1" b d
    _etc_layout; _sub
    _m "$s" add bob
    _ok
    _only_in "$A/clients" bob
    b=$(_backup "$s")
    [ -n "$b" ]
    d=$(mktemp -d "$TEST_DIR/x-XXXXXX")
    tar -xzf "$b" -C "$d"
    # the archive keeps the flat clients/ section of earlier releases
    [ -f "$d/clients/bob.conf" ] && [ -f "$d/clients/awgsetup_cfg.init" ]
    [ ! -e "$d/clients/clients" ]
}
@test "backup of a clients/ server: the archive keeps the flat clients/ section" { _both _t_backup_subdir; }

_t_restore_into_layout() {
    local s="$1" b
    _etc_layout
    _m "$s" add alice
    _ok
    b=$(_backup "$s")
    [ -n "$b" ]
    # the same server reinstalled with --clients-subdir, then the old backup restored
    rm -f "$A"/alice.* "$A/keys/"*
    sed -i '/#_Name = alice/,$d' "$SC"
    _sub
    _m "$s" restore "$b"
    _ok
    _only_in "$A/clients" alice
    [ -f "$A/clients/alice.png" ]
    grep -qx 'export CLIENTS_SUBDIR=1' "$A/awgsetup_cfg.init"
    [ ! -e "$A/awgsetup_cfg.init.new" ] && [ -f "$A/awgsetup_cfg.init" ] && [ ! -e "$A/clients/awgsetup_cfg.init" ]
    _m "$s" regen alice
    _ok
    _only_in "$A/clients" alice
}
@test "restore of a flat backup onto a --clients-subdir server puts the clients into clients/ and keeps the key" { _both _t_restore_into_layout; }

_t_restore_onto_flat() {
    local s="$1" b
    _etc_layout; _sub
    _m "$s" add alice
    _ok
    b=$(_backup "$s")
    [ -n "$b" ]
    sed -i '/CLIENTS_SUBDIR/d' "$A/awgsetup_cfg.init"
    _m "$s" restore "$b"
    _ok
    _only_in "$A" alice
    grep -qx 'export CLIENTS_SUBDIR=0' "$A/awgsetup_cfg.init"
    _nope 'compgen -G "$A/clients/*" >/dev/null'
}
@test "restore of a clients/ backup onto a server without the folder puts the clients into \$AWG_DIR" { _both _t_restore_onto_flat; }

_t_restore_rollback_layout() {
    local s="$1" b before
    _etc_layout; _sub
    _m "$s" add alice
    _ok
    b=$(_backup "$s")
    [ -n "$b" ]
    _m "$s" add carol
    _ok
    _only_in "$A/clients" carol
    before=$(_state)
    # the service does not come back: restore rolls back to the state before it
    : > "$TEST_DIR/fail_start"
    _m "$s" restore "$b"
    _fail
    rm -f "$TEST_DIR/fail_start"
    [ "$(_state)" = "$before" ] || { diff <(printf '%s\n' "$before") <(_state) >&2; return 1; }
}
@test "a failed restore on a clients/ server rolls the client files back into clients/" { _both _t_restore_rollback_layout; }

# ------------------------------------------------------------------ the folder and ACL

_acl_ok() {
    command -v setfacl > /dev/null && command -v getfacl > /dev/null || return 1
    : > "$TEST_DIR/acl-probe" && setfacl -m u:65534:r "$TEST_DIR/acl-probe" 2> /dev/null
}

_t_acl_folder() {
    local s="$1"
    _etc_layout; _sub
    setfacl -d -m u:65534:rx "$A"
    _m "$s" add bob
    _ok
    # the folder's mask keeps x: the ACL user can enter it and read the files
    getfacl -cp "$A/clients" 2>/dev/null | grep -qx 'mask::r-x' || { getfacl -cp "$A/clients" >&2; return 1; }
    getfacl -cp "$A/clients/bob.conf" 2>/dev/null | grep -qx 'mask::r--' || { getfacl -cp "$A/clients/bob.conf" >&2; return 1; }
    getfacl -cp "$A/clients" 2>/dev/null | grep -q '^other::---'
}
@test "with a default ACL on \$AWG_DIR the new clients/ folder keeps an ACL mask with x" {
    _acl_ok || skip "setfacl is not available or the file system has no ACL"
    _both _t_acl_folder
}

_t_link_refused() {
    local s="$1" b nb
    _etc_layout; _sub
    mkdir "$TEST_DIR/elsewhere"
    ln -s "$TEST_DIR/elsewhere" "$A/clients"
    _m "$s" add bob
    _fail
    _nope 'compgen -G "$TEST_DIR/elsewhere/*" >/dev/null'
    # restore and its rollback do not delete through the link either
    rm "$A/clients"
    _m "$s" add carol
    _ok
    b=$(_backup "$s")
    [ -n "$b" ]
    mv "$A/clients" "$TEST_DIR/real"
    printf 'keep' > "$TEST_DIR/elsewhere/dave.conf"
    printf 'mine' > "$TEST_DIR/elsewhere/carol.conf"
    chmod 644 "$TEST_DIR/elsewhere/dave.conf" "$TEST_DIR/elsewhere/carol.conf"
    ln -s "$TEST_DIR/elsewhere" "$A/clients"
    nb=$(_nbackups)
    _m "$s" restore "$b"
    _fail
    # refused before the snapshot and the service stop: no rollback writes through the link
    [ "$(_nbackups)" -eq "$nb" ]
    [ "$(cat "$TEST_DIR/elsewhere/dave.conf")" = keep ]
    [ "$(cat "$TEST_DIR/elsewhere/carol.conf")" = mine ]
    [ "$(_mode "$TEST_DIR/elsewhere/carol.conf")" = 644 ]
}
@test "clients/ as a symlink is refused, nothing is written through it" { _both _t_link_refused; }

# ------------------------------------------------------------------ installer

INSTALLERS=(install_amneziawg.sh install_amneziawg_en.sh)

# _inst <installer> <snippet>: configure_clients_subdir with an exiting die
_inst() {
    local f="$BATS_TEST_DIRNAME/../$1"
    timeout 30 bash -c '
        die() { echo "DIE: $*"; exit 1; }
        log() { :; }; log_warn() { echo "WARN: $*"; }; log_error() { echo "ERR: $*"; }
        eval "$(awk "/^configure_clients_subdir\\(\\) \\{/,/^\\}/" "$1")"
        declare -F configure_clients_subdir >/dev/null || { echo "NOFUNC"; exit 3; }
        AWG_DIR=$2; CONFIG_FILE=$AWG_DIR/awgsetup_cfg.init; MANAGE_SCRIPT_PATH=$AWG_DIR/manage_amneziawg.sh
        eval "$3"
        configure_clients_subdir; echo "RC=$? V=${CLIENTS_SUBDIR:-unset}"
    ' _ "$f" "$A" "$2" 2>&1 || true
}

@test "installer: the flag sets the key on a new install, a saved key holds, a bad value stops, both twins" {
    local s out
    _etc_layout
    for s in "${INSTALLERS[@]}"; do
        out=$(_inst "$s" 'CLI_CLIENTS_SUBDIR=1')
        [[ "$out" == *"RC=0 V=1"* ]] || { echo "$s flag: $out"; return 1; }
        out=$(_inst "$s" 'CLIENTS_SUBDIR=1')
        [[ "$out" == *"RC=0 V=1"* ]] || { echo "$s saved key: $out"; return 1; }
        out=$(_inst "$s" '')
        [[ "$out" == *"RC=0 V=0"* ]] || { echo "$s default: $out"; return 1; }
        out=$(_inst "$s" 'CLIENTS_SUBDIR=yes; CLI_CLIENTS_SUBDIR=1')
        [[ "$out" == *"DIE:"*"CLIENTS_SUBDIR"* && "$out" != *"RC=0"* ]] || { echo "$s bad value hidden by the flag: $out"; return 1; }
    done
}

@test "installer: the flag on a server that already has client files stops before any change, both twins" {
    local s out
    _etc_layout
    printf '[Interface]\n' > "$A/alice.conf"
    for s in "${INSTALLERS[@]}"; do
        out=$(_inst "$s" 'CLI_CLIENTS_SUBDIR=1')
        [[ "$out" == *"DIE:"*"--clients-subdir"*"backup"* && "$out" != *"RC=0"* ]] || { echo "$s: $out"; return 1; }
        # the same server that already has the key: nothing to refuse
        out=$(_inst "$s" 'CLIENTS_SUBDIR=1; CLI_CLIENTS_SUBDIR=1')
        [[ "$out" == *"RC=0 V=1"* ]] || { echo "$s with the key: $out"; return 1; }
    done
}

@test "installer: flag parsed, in help, key read, written to the init and checked at step 0, both twins" {
    local s f body
    for s in "${INSTALLERS[@]}"; do
        f="$BATS_TEST_DIRNAME/../$s"
        grep -qF -- '--clients-subdir) CLI_CLIENTS_SUBDIR=1 ;;' "$f" || { echo "$s: flag not parsed"; return 1; }
        sed -n '/^show_help() {/,/^}/p' "$f" | grep -qF -- '--clients-subdir' || { echo "$s: not in help"; return 1; }
        sed -n '/^safe_load_config() {$/,/^}$/p' "$f" | grep -q 'CLIENTS_SUBDIR' || { echo "$s: not read from init"; return 1; }
        sed -n '/^_awg_save_init() {/,/^}/p' "$f" | grep -qF 'export CLIENTS_SUBDIR=${CLIENTS_SUBDIR:-0}' || { echo "$s: not written to init"; return 1; }
        body=$(sed -n '/^initialize_setup() {/,/^}/p' "$f")
        grep -q '^[[:space:]]*configure_clients_subdir$' <<< "$body" || { echo "$s: not called in initialize_setup"; return 1; }
    done
}

@test "installer: a --clients-subdir install stops on a library without the client folder, both twins" {
    local s out
    for s in "${INSTALLERS[@]}"; do
        out=$(timeout 30 bash -c '
            die() { echo "DIE: $*"; exit 1; }; log_warn() { :; }
            eval "$(awk "/^_check_loaded_library\\(\\) \\{/,/^\\}/" "$1")"
            SCRIPT_VERSION=6.6.0; AWG_COMMON_VERSION=6.5.0; CLIENTS_SUBDIR=1
            _check_loaded_library; echo "RC=$?"
        ' _ "$BATS_TEST_DIRNAME/../$s" 2>&1 || true)
        [[ "$out" == *"DIE:"*"--clients-subdir"* ]] || { echo "$s old library accepted: $out"; return 1; }
        out=$(timeout 30 bash -c '
            die() { echo "DIE: $*"; exit 1; }; log_warn() { :; }; awg_client_dir() { :; }
            eval "$(awk "/^_check_loaded_library\\(\\) \\{/,/^\\}/" "$1")"
            SCRIPT_VERSION=6.6.0; AWG_COMMON_VERSION=6.6.0; CLIENTS_SUBDIR=1
            _check_loaded_library; echo "RC=$?"
        ' _ "$BATS_TEST_DIRNAME/../$s" 2>&1 || true)
        [[ "$out" == *"RC=0"* ]] || { echo "$s new library refused: $out"; return 1; }
    done
}

@test "loaders: CLIENTS_SUBDIR is read by all four, the libraries take only 0 or 1 and drop the environment" {
    local src
    for src in awg_common.sh awg_common_en.sh; do
        (
            eval "$(sed -n '/^safe_load_config() {$/,/^}$/p' "$BATS_TEST_DIRNAME/../$src")"
            log_warn() { printf 'WARN:%s\n' "$1" >&2; }
            AWG_DIR=/x
            printf 'export AWG_PORT=39743\nexport CLIENTS_SUBDIR=1\n' > "$BATS_TEST_TMPDIR/init"
            CLIENTS_SUBDIR=0; safe_load_config "$BATS_TEST_TMPDIR/init"
            [ "${CLIENTS_SUBDIR:-}" = 1 ] || { echo "$src: key not read"; exit 1; }
            printf 'export AWG_PORT=39743\n' > "$BATS_TEST_TMPDIR/init"
            CLIENTS_SUBDIR=1; safe_load_config "$BATS_TEST_TMPDIR/init"
            [ -z "${CLIENTS_SUBDIR:-}" ] || { echo "$src: environment value survived"; exit 1; }
            printf "export AWG_PORT=39743\nexport CLIENTS_SUBDIR='../x'\n" > "$BATS_TEST_TMPDIR/init"
            safe_load_config "$BATS_TEST_TMPDIR/init" 2> "$BATS_TEST_TMPDIR/err"
            [ -z "${CLIENTS_SUBDIR:-}" ] || { echo "$src: bad value taken"; exit 1; }
            grep -q 'WARN:.*CLIENTS_SUBDIR' "$BATS_TEST_TMPDIR/err" || { echo "$src: bad value not named"; exit 1; }
        )
    done
}

@test "library: the client folder resolver goes by the .conf, clients/ before \$AWG_DIR, then by the key" {
    local src
    for src in awg_common.sh awg_common_en.sh; do
        (
            eval "$(awk '/^_awg_client_files_in\(\) \{/,/^\}/; /^awg_client_dir\(\) \{/,/^\}/; /^awg_client_in_both\(\) \{/,/^\}/' "$BATS_TEST_DIRNAME/../$src")"
            AWG_DIR="$TEST_DIR/r-$src"; mkdir -p "$AWG_DIR/clients"
            unset CLIENTS_SUBDIR
            [ "$(awg_client_dir n)" = "$AWG_DIR" ] || { echo "$src: no files, no key"; exit 1; }
            CLIENTS_SUBDIR=1
            [ "$(awg_client_dir n)" = "$AWG_DIR/clients" ] || { echo "$src: no files, key"; exit 1; }
            : > "$AWG_DIR/n.png"
            [ "$(awg_client_dir n)" = "$AWG_DIR/clients" ] || { echo "$src: a leftover in \$AWG_DIR decided the place"; exit 1; }
            : > "$AWG_DIR/clients/n.conf"
            [ "$(awg_client_dir n)" = "$AWG_DIR/clients" ] || { echo "$src: .conf wins over a leftover"; exit 1; }
            awg_client_in_both n || { echo "$src: both not seen"; exit 1; }
            : > "$AWG_DIR/n.conf"
            [ "$(awg_client_dir n)" = "$AWG_DIR/clients" ] || { echo "$src: .conf in both, clients/ is not first"; exit 1; }
            rm -f "$AWG_DIR/n.conf"
            rm -f "$AWG_DIR/n.png"
            ln -s /nonexistent "$AWG_DIR/n.vpnuri"
            awg_client_in_both n || { echo "$src: a dangling link not seen"; exit 1; }
            rm -f "$AWG_DIR/n.vpnuri"
            awg_client_in_both n && { echo "$src: both without a file"; exit 1; }
            CLIENTS_SUBDIR=0; : > "$AWG_DIR/m.conf"; : > "$AWG_DIR/clients/m.png"
            [ "$(awg_client_dir m)" = "$AWG_DIR" ] || { echo "$src: .conf in \$AWG_DIR before a leftover in clients/"; exit 1; }
            CLIENTS_SUBDIR=0; rm -f "$AWG_DIR/m.conf"
            [ "$(awg_client_dir m)" = "$AWG_DIR" ] || { echo "$src: a leftover in clients/ decided the place"; exit 1; }
            exit 0
        )
    done
}

_t_check_names_both() {
    local s="$1"
    _etc_layout; _sub
    _m "$s" add alice
    _ok
    _m "$s" add bob
    _ok
    _m "$s" check --json
    [ "$(printf '%s' "$output" | jq -c .clients.in_both_folders)" = '[]' ] || { echo "clean: $output" >&2; return 1; }
    cp -a "$A/clients/alice.png" "$A/alice.png"
    _m "$s" check --json
    [ "$(printf '%s' "$output" | jq -c .clients.in_both_folders)" = '["alice"]' ] || { echo "both: $output" >&2; return 1; }
    [[ "$stderr" == *"alice"*"$A/clients"* || "$stderr" == *"$A/clients"*"alice"* ]]
}
@test "check names the clients whose files are in both folders, also in --json" { _both _t_check_names_both; }

_t_show_subdir() {
    local s="$1"
    _etc_layout; _sub
    _m "$s" add bob
    _ok
    _m "$s" qr bob
    _ok
    _m "$s" qr bob --vpn
    _ok
}
@test "qr finds the config and the vpn:// link of a client in clients/" { _both _t_show_subdir; }

_t_regen_recovery_leftover() {
    local s="$1" f
    _etc_layout; _sub
    _m "$s" add alice
    _ok
    # the config is gone, a stale QR of it is left in $AWG_DIR: regen rebuilds the
    # set where the key says, and every rebuilt file is in that one folder
    rm -f "$A/clients/alice.conf" "$A/clients/alice.png" "$A/clients/alice.vpnuri" "$A/clients/alice.vpnuri.png"
    printf 'stale' > "$A/alice.png"
    _m "$s" regen alice
    _ok
    for f in alice.conf alice.png alice.vpnuri; do
        [ -f "$A/clients/$f" ] || { echo "$f not rebuilt in clients/" >&2; return 1; }
    done
    [ ! -e "$A/alice.conf" ]
    grep -q '^PrivateKey' "$A/clients/alice.conf"
    # the stale file is left for the user and named by check
    _m "$s" check --json
    [ "$(printf '%s' "$output" | jq -c .clients.in_both_folders)" = '["alice"]' ]
}
@test "regen without a .conf on a clients/ server rebuilds the whole set in clients/, a stale file elsewhere is named" { _both _t_regen_recovery_leftover; }

_t_add_over_leftover() {
    local s="$1"
    _etc_layout; _sub
    printf 'stale' > "$A/bob.png"
    _m "$s" add bob --json
    _ok
    _only_in "$A/clients" bob
    [ "$(_conf_of "$output")" = "$A/clients/bob.conf" ]
}
@test "add on a clients/ server goes to clients/ even when a stale file of the name is left in \$AWG_DIR" { _both _t_add_over_leftover; }

_t_add_rollback_subdir() {
    local s="$1"
    _etc_layout; _sub
    # the peer cannot be written: add rolls back the config it rendered in clients/
    _lib_for "$s"
    printf 'add_peer_to_server() { return 1; }\n' >> "$A/awg_common.sh"
    run --separate-stderr timeout 60 bash "$s" add bob --yes "${MOCK_ARGS[@]}"
    _fail
    [ ! -e "$A/clients/bob.conf" ] || { echo "config left after rollback" >&2; return 1; }
    [ ! -e "$A/keys/bob.private" ]
    _m "$s" add bob
    _ok
    _only_in "$A/clients" bob
}
@test "a failed add on a clients/ server removes the config it rendered there, and add works again" { _both _t_add_rollback_subdir; }

_t_backup_split_client() {
    local s="$1"
    _etc_layout; _sub
    _m "$s" add alice
    _ok
    # one client, different files in the two folders: not a name clash, still a refusal
    mv "$A/clients/alice.vpnuri" "$A/alice.vpnuri"
    _m "$s" backup
    _fail
    [[ "$stderr" == *alice* ]]
    [ "$(_nbackups)" -eq 0 ]
}
@test "backup refuses a client whose files are split between the two folders" { _both _t_backup_split_client; }

_t_rename_no_conf() {
    local s="$1" f
    _etc_layout; _sub
    _m "$s" add alice
    _ok
    # the .conf is lost, the rest of the set is in $AWG_DIR: rename takes those files along
    rm -f "$A/clients/alice.conf"
    for f in alice.png alice.vpnuri alice.vpnuri.png; do mv "$A/clients/$f" "$A/$f"; done
    _m "$s" rename alice bob
    _ok
    for f in bob.png bob.vpnuri bob.vpnuri.png; do
        [ -f "$A/$f" ] || { echo "$f missing" >&2; return 1; }
    done
    _nope 'compgen -G "$A/alice.*" >/dev/null || compgen -G "$A/clients/alice.*" >/dev/null'
    # qr finds the surviving link where it is
    _m "$s" qr bob --vpn
    _ok
    # with no files left the key decides, also for a command that does not load the init itself
    rm -f "$A"/bob.*
    _m "$s" qr bob
    _fail
    [[ "$stderr" == *"$A/clients/bob.conf"* ]]
}
@test "rename and qr of a client without its .conf work on the files where they are; without files the key decides" { _both _t_rename_no_conf; }

# ------------------------------------------------------------------ review round 6.6.0

# _field <json> <key> : the first value of <key> in a manage --json answer
_field() { printf '%s' "$1" | jq -r --arg k "$2" '[.. | objects | select(has($k)) | .[$k]] | .[0]'; }

_t_json_paths() {
    local s="$1" cmd
    _etc_layout; _sub
    _m "$s" add bob --json
    _ok
    [ "$(_field "$output" qr)" = "$A/clients/bob.png" ] || { echo "add qr: $output" >&2; return 1; }
    [ "$(_field "$output" vpnuri)" = "$A/clients/bob.vpnuri" ] || { echo "add vpnuri: $output" >&2; return 1; }
    for cmd in "regen bob" "modify bob DNS 9.9.9.9" "rename bob carol"; do
        # shellcheck disable=SC2086  # the command splits into words on purpose
        _m "$s" $cmd --json
        _ok
        local n=bob; [[ "$cmd" == rename* ]] && n=carol
        [ "$(_field "$output" qr)" = "$A/clients/$n.png" ] || { echo "$cmd qr: $output" >&2; return 1; }
        [ "$(_field "$output" vpnuri)" = "$A/clients/$n.vpnuri" ] || { echo "$cmd vpnuri: $output" >&2; return 1; }
    done
}
@test "add, regen, modify and rename --json give the qr and vpnuri paths inside clients/" { _both _t_json_paths; }

_t_server_conf_in_dir() {
    local s="$1" b
    # no _etc_layout: the server config sits in $AWG_DIR next to the clients
    _sub
    _m "$s" add alice
    _ok
    _only_in "$A/clients" alice
    b=$(_backup "$s")
    [ -n "$b" ]
    _m "$s" restore "$b"
    _ok
    [ -f "$A/awg0.conf" ] || { echo "server config not back in \$AWG_DIR" >&2; return 1; }
    [ ! -e "$A/clients/awg0.conf" ] || { echo "server config landed in clients/" >&2; return 1; }
    _only_in "$A/clients" alice
    b=$(_backup "$s")
    [ -n "$b" ] || { echo "a second backup refused after restore" >&2; return 1; }
}
@test "with the server config inside \$AWG_DIR restore puts it back there, not into clients/" { _both _t_server_conf_in_dir; }

_t_bad_key() {
    local s="$1" b
    _etc_layout; _sub
    _m "$s" add alice
    _ok
    b=$(_backup "$s")
    [ -n "$b" ]
    # a trailing space after a hand edit: the value is neither 0 nor 1
    sed -i 's/^export CLIENTS_SUBDIR=1$/export CLIENTS_SUBDIR=1 /' "$A/awgsetup_cfg.init"
    grep -qx 'export CLIENTS_SUBDIR=1 ' "$A/awgsetup_cfg.init"
    _m "$s" add bob
    _fail
    [[ "$stderr" == *CLIENTS_SUBDIR*"$A/awgsetup_cfg.init"* ]] || { echo "add: $stderr" >&2; return 1; }
    _nope 'compgen -G "$A/bob.*" >/dev/null || compgen -G "$A/clients/bob.*" >/dev/null'
    _m "$s" restore "$b"
    _fail
    [[ "$stderr" == *CLIENTS_SUBDIR* ]]
    grep -qx 'export CLIENTS_SUBDIR=1 ' "$A/awgsetup_cfg.init" || { echo "restore rewrote the key" >&2; return 1; }
    _only_in "$A/clients" alice
    # check names it and still runs
    _m "$s" check
    [[ "$stderr" == *WARN*CLIENTS_SUBDIR*"$A/awgsetup_cfg.init"* ]] || { echo "check warn: $stderr" >&2; return 1; }
    # the line after the key block: check went on to dispatch
    [[ "$output$stderr" == *"'check'..."* ]] || { echo "check stopped at the key: $output $stderr" >&2; return 1; }
}
@test "a broken CLIENTS_SUBDIR value is a refusal for add and restore, check names it and goes on" { _both _t_bad_key; }

@test "installer: the flag survives the round trip init write and read by the installer and the library, both twins" {
    local s lib out
    for s in "${INSTALLERS[@]}"; do
        lib=awg_common.sh; [[ "$s" == *_en.sh ]] && lib=awg_common_en.sh
        rm -f "$A/awgsetup_cfg.init" "$A"/*.conf
        out=$(timeout 30 bash -c '
            die() { echo "DIE: $*"; exit 1; }; log() { :; }; log_warn() { echo "WARN: $*"; }; log_error() { :; }; log_debug() { :; }
            eval "$(awk "/^configure_clients_subdir\\(\\) \\{/,/^\\}/" "$1")"
            eval "$(awk "/^_awg_save_init\\(\\) \\{/,/^\\}/" "$1")"
            eval "$(awk "/^safe_load_config\\(\\) \\{\$/,/^\\}\$/" "$1")"
            AWG_DIR=$2; CONFIG_FILE=$2/awgsetup_cfg.init; MANAGE_SCRIPT_PATH=$2/manage_amneziawg.sh; _install_temp_files=()
            CLI_CLIENTS_SUBDIR=1; unset CLIENTS_SUBDIR
            configure_clients_subdir; _awg_save_init
            unset CLIENTS_SUBDIR; safe_load_config "$CONFIG_FILE" >/dev/null 2>&1
            echo "INST=${CLIENTS_SUBDIR:-unset}"
            ( unset CLIENTS_SUBDIR; . "$3" >/dev/null 2>&1; safe_load_config "$CONFIG_FILE" >/dev/null 2>&1; echo "LIB=${CLIENTS_SUBDIR:-unset}" )
        ' _ "$BATS_TEST_DIRNAME/../$s" "$A" "$BATS_TEST_DIRNAME/../$lib" 2>&1 || true)
        [[ "$out" == *"INST=1"* && "$out" == *"LIB=1"* ]] || { echo "$s: $out"; return 1; }
    done
}

# ------------------------------------------------------------------ list --json dir (D#436, 6.7.0)

_t_list_dir() {
    local s="$1"
    _etc_layout
    _m "$s" add alice
    _ok
    _sub
    _m "$s" add carol
    _ok
    _only_in "$A" alice
    _only_in "$A/clients" carol
    _m "$s" list --json
    _ok
    [ "$(printf '%s' "$output" | jq -r '.[] | select(.name == "alice") | .dir')" = "$A" ] || { echo "alice: $output" >&2; return 1; }
    [ "$(printf '%s' "$output" | jq -r '.[] | select(.name == "carol") | .dir')" = "$A/clients" ] || { echo "carol: $output" >&2; return 1; }
    # every entry carries the field, as a string
    [ "$(printf '%s' "$output" | jq '[.[] | .dir | strings] | length')" = 2 ]
}
@test "list --json gives each client the folder of its files: \$AWG_DIR or clients/" { _both _t_list_dir; }

_t_list_dir_files_only() {
    local s="$1"
    _etc_layout
    _m "$s" add alice
    _ok
    _sub
    # only the QR codes and the link are left in $AWG_DIR, no .conf anywhere
    rm -f "$A/alice.conf"
    _m "$s" list --json
    _ok
    [ "$(printf '%s' "$output" | jq -r '.[] | select(.name == "alice") | .dir')" = "$A" ] || { echo "alice: $output" >&2; return 1; }
}
@test "list --json dir follows the files that are there, as qr and rename do, not the key, when the .conf is missing" { _both _t_list_dir_files_only; }
