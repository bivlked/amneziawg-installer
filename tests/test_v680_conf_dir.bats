#!/usr/bin/env bats
# Issue #268 - the installer takes --conf-dir=PATH, like manage.
#
# The chosen directory is written to a pointer file (/etc/amneziawg-installer.dir)
# when it is not /root/awg. The installer (resume after a reboot, --uninstall,
# --repair-module, --ipopts-guard, --diagnostic), manage and a standalone
# awg_common.sh read it when no directory is given, so a server installed into
# another directory does not need the flag again.
#
# Functions are taken out of the scripts with awk and run here. File system
# checks of the new-directory validator go through _AWG_FS_ROOT (a prefix the
# tests point at a sandbox); ownership is compared with the effective uid, which
# is root on a real server and the test user here.

# shellcheck disable=SC2154  # $stderr is set by `run --separate-stderr`

bats_require_minimum_version 1.5.0

FUNCS="_awg_dir_syntax_ok _awg_dir_read_pointer _awg_dir_has_install _awg_dir_owned _awg_dir_check_new _awg_dir_resolve _awg_dir_paths _awg_dir_claim _awg_dir_remove"

setup() {
    T=$(mktemp -d)
    mkdir -p "$T/bin" "$T/fs"
    # findmnt: mount options from $T/mnt_opts, the mount table from $T/mnt_table
    cat > "$T/bin/findmnt" << STUB
#!/bin/bash
[[ -e "$T/findmnt_fail" ]] && { echo "findmnt: cannot read the mount table" >&2; exit 1; }
case " \$* " in
    *" -T "*) [[ -f "$T/mnt_opts" ]] && cat "$T/mnt_opts" || echo "rw,relatime" ;;
    *) [[ -f "$T/mnt_table" ]] && cat "$T/mnt_table" ;;
esac
exit 0
STUB
    chmod +x "$T/bin/findmnt"
    export PATH="$T/bin:$PATH"
}

teardown() {
    chmod -R u+w "$T" 2>/dev/null || true
    rm -rf "$T"
}

# _src <script>: a shell snippet that defines the dir functions of <script> and
# a die/log that do not need a log file.
_src() {
    local f out=""
    for f in $FUNCS; do
        out+=$(awk -v n="$f" 'index($0, n"() {") == 1 {p=1} p {print} p && /^\}/ {exit}' "$1")
        out+=$'\n'
    done
    printf '%s\n' "$out"
}

# _run_inst <script> <snippet>: run <snippet> with the installer's dir functions.
_run_inst() {
    local script="$1" snippet="$2"
    run --separate-stderr bash -c "
        die() { echo \"DIE: \$1\" >&2; exit 1; }
        log() { echo \"LOG: \$1\" >&2; }
        log_warn() { echo \"WARN: \$1\" >&2; }
        log_error() { echo \"ERR: \$1\" >&2; }
        $(_src "$script")
        for f in $FUNCS; do declare -F \"\$f\" >/dev/null || { echo \"NOFUNC \$f\"; exit 3; }; done
        _AWG_DEFAULT_DIR='$T/fs/root/awg'
        AWG_DIR_POINTER='$T/ptr'
        AWG_GLOBAL_LOCK='$T/global.lock'
        _AWG_FS_ROOT='$T/fs'
        UNINSTALL=\${UNINSTALL:-0}; CLI_CONF_DIR_SET=\${CLI_CONF_DIR_SET:-0}; CLI_CONF_DIR=\${CLI_CONF_DIR:-}
        $snippet
    "
}

each_installer() { printf '%s\n' install_amneziawg.sh install_amneziawg_en.sh; }

# ---------------------------------------------------------------- syntax

@test "conf-dir syntax: absolute plain paths pass, everything else is refused" {
    for s in $(each_installer); do
        _run_inst "$s" '
            for p in /opt/awg /srv/vpn/awg /opt/my-awg_2.d; do _awg_dir_syntax_ok "$p" || echo "REFUSED $p"; done
            for p in "" / opt/awg ./awg /opt//awg /opt/./awg /opt/../etc /opt/awg/.. "/opt/a b" "/opt/a|b" "/opt/a&b" "/opt/\$x" /opt/awg/ "/opt/a\"b"; do
                _awg_dir_syntax_ok "$p" && echo "ACCEPTED [$p]"
            done
            echo done'
        [ "$status" -eq 0 ]
        [ "$output" = "done" ]
    done
}

# ---------------------------------------------------------------- pointer reader

_ptr() { printf '%s' "$1" > "$T/ptr"; chmod 644 "$T/ptr"; }

@test "pointer reader: no pointer gives an empty answer and success" {
    for s in $(each_installer); do
        _run_inst "$s" 'p=$(_awg_dir_read_pointer); echo "RC=$? [$p]"'
        [ "$output" = "RC=0 []" ]
    done
}

@test "pointer reader: a valid pointer gives its directory, with or without a final newline" {
    mkdir -p "$T/fs/opt/awg"
    for s in $(each_installer); do
        _ptr "$T/fs/opt/awg"$'\n'
        _run_inst "$s" 'p=$(_awg_dir_read_pointer); echo "RC=$? [$p]"'
        [ "$output" = "RC=0 [$T/fs/opt/awg]" ]
        _ptr "$T/fs/opt/awg"
        _run_inst "$s" 'p=$(_awg_dir_read_pointer); echo "RC=$? [$p]"'
        [ "$output" = "RC=0 [$T/fs/opt/awg]" ]
    done
}

@test "pointer reader: a broken pointer is an error, never a silent /root/awg" {
    mkdir -p "$T/fs/opt/awg" "$T/fs/other"
    for s in $(each_installer); do
        # two lines
        _ptr "$T/fs/opt/awg"$'\n'"$T/fs/other"$'\n'
        _run_inst "$s" 'p=$(_awg_dir_read_pointer); echo "RC=$?"'
        [ "$output" = "RC=1" ]
        # empty file
        _ptr ""
        _run_inst "$s" 'p=$(_awg_dir_read_pointer); echo "RC=$?"'
        [ "$output" = "RC=1" ]
        # relative path, spaces
        _ptr "opt/awg"
        _run_inst "$s" 'p=$(_awg_dir_read_pointer); echo "RC=$?"'
        [ "$output" = "RC=1" ]
        _ptr "/opt/a b"
        _run_inst "$s" 'p=$(_awg_dir_read_pointer); echo "RC=$?"'
        [ "$output" = "RC=1" ]
        # the directory it names is gone
        _ptr "$T/fs/opt/gone"
        _run_inst "$s" 'p=$(_awg_dir_read_pointer); echo "RC=$?"'
        [ "$output" = "RC=1" ]
        # writable by the group
        _ptr "$T/fs/opt/awg"; chmod 664 "$T/ptr"
        _run_inst "$s" 'p=$(_awg_dir_read_pointer); echo "RC=$?"'
        [ "$output" = "RC=1" ]
        # a symlink to a good pointer
        _ptr "$T/fs/opt/awg"; mv "$T/ptr" "$T/ptr.real"; ln -s "$T/ptr.real" "$T/ptr"
        _run_inst "$s" 'p=$(_awg_dir_read_pointer); echo "RC=$?"'
        [ "$output" = "RC=1" ]
        rm -f "$T/ptr" "$T/ptr.real"
        # a directory in its place
        mkdir "$T/ptr"
        _run_inst "$s" 'p=$(_awg_dir_read_pointer); echo "RC=$?"'
        [ "$output" = "RC=1" ]
        rmdir "$T/ptr"
    done
}

@test "pointer reader: a pointer to a symlinked directory is refused" {
    mkdir -p "$T/fs/opt/real"
    ln -s "$T/fs/opt/real" "$T/fs/opt/awg"
    for s in $(each_installer); do
        _ptr "$T/fs/opt/awg"
        _run_inst "$s" 'p=$(_awg_dir_read_pointer); echo "RC=$?"'
        [ "$output" = "RC=1" ]
    done
}

# ---------------------------------------------------------------- new directory

@test "new dir: a path under trusted directories passes, existing or not" {
    mkdir -p "$T/fs/opt" "$T/fs/srv/vpn"
    chmod 755 "$T/fs" "$T/fs/opt" "$T/fs/srv" "$T/fs/srv/vpn"
    for s in $(each_installer); do
        _run_inst "$s" '
            _awg_dir_check_new /opt/awg || echo "FAIL1"
            _awg_dir_check_new /srv/vpn/awg || echo "FAIL2"
            mkdir -p "$_AWG_FS_ROOT/srv/vpn/awg"
            _awg_dir_check_new /srv/vpn/awg || echo "FAIL3"
            mkdir -p "$_AWG_FS_ROOT/opt/a/b"
            _awg_dir_check_new /opt/a/b/awg || echo "FAIL4"
            echo end'
        [ "$status" -eq 0 ]
        [ "$output" = "end" ]
    done
}

@test "new dir: system and temporary places are refused, and so is a top-level directory" {
    for s in $(each_installer); do
        for p in /opt /awg /tmp/awg /var/tmp/awg /proc/awg /sys/awg /dev/shm/awg /run/awg /boot/awg /etc/amnezia/awg; do
            _run_inst "$s" "r=\$(_awg_dir_check_new $p); echo \"RC=\$? \$r\""
            [[ "$output" == "RC=1 "?* ]] || { echo "accepted: $p ($s): $output"; return 1; }
        done
    done
}

@test "new dir: a symlink anywhere on the path is refused" {
    mkdir -p "$T/fs/data/opt"
    ln -s "$T/fs/data/opt" "$T/fs/opt"
    for s in $(each_installer); do
        _run_inst "$s" 'r=$(_awg_dir_check_new /opt/awg); echo "RC=$? $r"'
        [[ "$output" == "RC=1 "* ]]
        [[ "$output" == *"/opt"* ]]
    done
}

@test "new dir: the directory itself being a symbolic link is refused" {
    mkdir -p "$T/fs/opt" "$T/fs/data/awg"
    ln -s "$T/fs/data/awg" "$T/fs/opt/awg"
    for s in $(each_installer); do
        _run_inst "$s" 'r=$(_awg_dir_check_new /opt/awg); echo "RC=$? $r"'
        [[ "$output" == "RC=1 "*"/opt/awg"* ]]
    done
}

@test "new dir: a parent writable by the group or others is refused and named" {
    mkdir -p "$T/fs/srv/shared"
    chmod 775 "$T/fs/srv/shared"
    for s in $(each_installer); do
        _run_inst "$s" 'r=$(_awg_dir_check_new /srv/shared/awg); echo "RC=$? $r"'
        [[ "$output" == "RC=1 "*"/srv/shared"* ]]
    done
    chmod 755 "$T/fs/srv/shared"; chmod 1777 "$T/fs/srv"
    for s in $(each_installer); do
        _run_inst "$s" 'r=$(_awg_dir_check_new /srv/shared/awg); echo "RC=$? $r"'
        [[ "$output" == "RC=1 "*"/srv"* ]]
    done
}

@test "new dir: an existing file, or a non-empty directory of someone else's, is refused" {
    mkdir -p "$T/fs/opt/data"
    : > "$T/fs/opt/data/photo.jpg"
    : > "$T/fs/opt/file"
    for s in $(each_installer); do
        _run_inst "$s" 'r=$(_awg_dir_check_new /opt/data); echo "RC=$? $r"'
        [[ "$output" == "RC=1 "* ]]
        _run_inst "$s" 'r=$(_awg_dir_check_new /opt/file); echo "RC=$? $r"'
        [[ "$output" == "RC=1 "* ]]
    done
}

@test "new dir: a directory an earlier run of the installer started is accepted again" {
    mkdir -p "$T/fs/opt/awg"
    : > "$T/fs/opt/awg/.awg-installer"
    : > "$T/fs/opt/awg/install_amneziawg.log"
    for s in $(each_installer); do
        _run_inst "$s" 'r=$(_awg_dir_check_new /opt/awg); echo "RC=$? $r"'
        [ "$output" = "RC=0 " ]
    done
}

@test "new dir: a noexec mount is refused (systemd runs the block-ru helper from it)" {
    mkdir -p "$T/fs/opt"
    echo "rw,nosuid,nodev,noexec,relatime" > "$T/mnt_opts"
    for s in $(each_installer); do
        _run_inst "$s" 'r=$(_awg_dir_check_new /opt/awg); echo "RC=$? $r"'
        [[ "$output" == "RC=1 "*noexec* ]]
    done
}

@test "new dir: findmnt that fails refuses the directory instead of skipping the noexec check" {
    mkdir -p "$T/fs/opt"
    : > "$T/findmnt_fail"
    for s in $(each_installer); do
        _run_inst "$s" 'r=$(_awg_dir_check_new /opt/awg); echo "RC=$? $r"'
        [[ "$output" == "RC=1 "*"/opt/awg"*noexec* ]]
    done
    rm -f "$T/findmnt_fail"
    for s in $(each_installer); do
        _run_inst "$s" 'r=$(_awg_dir_check_new /opt/awg); echo "RC=$? $r"'
        [ "$output" = "RC=0 " ]
    done
}

@test "new dir: the target itself writable by the group or others is refused" {
    # an empty root directory made with mkdir -m 777: until step 6 closes it,
    # another user could plant links in it
    for m in 777 775 757; do
        rm -rf "$T/fs/opt/awg"; mkdir -p "$T/fs/opt/awg"; chmod "$m" "$T/fs/opt/awg"
        for s in $(each_installer); do
            _run_inst "$s" 'r=$(_awg_dir_check_new /opt/awg); echo "RC=$? $r"'
            [[ "$output" == "RC=1 "*"/opt/awg "* ]] || { echo "$m $s: $output"; return 1; }
        done
    done
    chmod 755 "$T/fs/opt/awg"
    for s in $(each_installer); do
        _run_inst "$s" 'r=$(_awg_dir_check_new /opt/awg); echo "RC=$? $r"'
        [ "$output" = "RC=0 " ]
    done
}

@test "new dir: a parent owned by another user is refused (checked without root)" {
    [ "$EUID" -ne 0 ] || skip "runs as root: every system directory is ours"
    [ "$(stat -c %u /usr)" = 0 ] || skip "/usr is not owned by root here"
    for s in $(each_installer); do
        _run_inst "$s" '_AWG_FS_ROOT=""; r=$(_awg_dir_check_new /usr/awg-test-nonexistent); echo "RC=$? $r"'
        [[ "$output" == "RC=1 "*"/usr "* ]] || { echo "$s: $output"; return 1; }
    done
}

@test "pointer: a pointer file not owned by this user is refused (checked without root)" {
    [ "$EUID" -ne 0 ] || skip "runs as root"
    [ -f /etc/hostname ] && [ "$(stat -c %u /etc/hostname)" = 0 ] || skip "no root-owned /etc/hostname"
    for s in $(each_installer); do
        _run_inst "$s" 'AWG_DIR_POINTER=/etc/hostname; p=$(_awg_dir_read_pointer); echo "RC=$? [$p]"'
        [ "$output" = "RC=1 [owner is not uid $EUID]" ] || { echo "$s: $output"; return 1; }
    done
}

# ---------------------------------------------------------------- resolve

@test "resolve: no flag and no pointer - /root/awg, not custom" {
    for s in $(each_installer); do
        _run_inst "$s" '_awg_dir_resolve; echo "RC=$? D=$AWG_DIR C=$_AWG_DIR_CUSTOM"'
        [ "$output" = "RC=0 D=$T/fs/root/awg C=0" ]
    done
}

@test "resolve: the pointer is used when no flag is given" {
    mkdir -p "$T/fs/opt/awg"; _ptr "$T/fs/opt/awg"
    for s in $(each_installer); do
        _run_inst "$s" '_awg_dir_resolve; echo "RC=$? D=$AWG_DIR C=$_AWG_DIR_CUSTOM"'
        [ "$output" = "RC=0 D=$T/fs/opt/awg C=1" ]
    done
}

@test "resolve: a broken pointer stops the run with the pointer path in the message" {
    _ptr "relative/path"
    for s in $(each_installer); do
        _run_inst "$s" '_awg_dir_resolve; echo "RC=$? D=$AWG_DIR"'
        [ "$output" = "RC=1 D=" ]
        [[ "$stderr" == *"$T/ptr"* ]]
    done
}

@test "resolve: the flag equal to the pointer is fine, a different one is refused" {
    mkdir -p "$T/fs/opt/awg"; _ptr "$T/fs/opt/awg"
    for s in $(each_installer); do
        CLI_CONF_DIR_SET=1 CLI_CONF_DIR="$T/fs/opt/awg/" _run_inst "$s" '_awg_dir_resolve; echo "RC=$? D=$AWG_DIR"'
        [ "$output" = "RC=0 D=$T/fs/opt/awg" ]
        CLI_CONF_DIR_SET=1 CLI_CONF_DIR="$T/fs/srv/awg" _run_inst "$s" '_awg_dir_resolve; echo "RC=$? D=$AWG_DIR"'
        [ "$output" = "RC=1 D=" ]
        [[ "$stderr" == *"$T/fs/opt/awg"* ]]
    done
}

@test "resolve: a new directory is refused while /root/awg holds an installation" {
    mkdir -p "$T/fs/root/awg"; : > "$T/fs/root/awg/setup_state"
    for s in $(each_installer); do
        CLI_CONF_DIR_SET=1 CLI_CONF_DIR=/opt/awg _run_inst "$s" '_awg_dir_resolve; echo "RC=$? D=$AWG_DIR"'
        [ "$output" = "RC=1 D=" ]
        [[ "$stderr" == *"$T/fs/root/awg"* ]]
    done
}

@test "resolve: the flag naming /root/awg itself is the default, no pointer, not custom" {
    for s in $(each_installer); do
        CLI_CONF_DIR_SET=1 CLI_CONF_DIR="$T/fs/root/awg" _run_inst "$s" '_awg_dir_resolve; echo "RC=$? D=$AWG_DIR C=$_AWG_DIR_CUSTOM"'
        [ "$output" = "RC=0 D=$T/fs/root/awg C=0" ]
    done
}

@test "resolve: a bad flag value is refused before anything else" {
    for s in $(each_installer); do
        CLI_CONF_DIR_SET=1 CLI_CONF_DIR="opt/awg" _run_inst "$s" '_awg_dir_resolve; echo "RC=$?"'
        [ "$output" = "RC=1" ]
        [[ "$stderr" == *"--conf-dir"* ]]
        CLI_CONF_DIR_SET=1 CLI_CONF_DIR="" _run_inst "$s" '_awg_dir_resolve; echo "RC=$?"'
        [ "$output" = "RC=1" ]
    done
}

@test "resolve: --uninstall --conf-dir of a directory with no installation is refused" {
    mkdir -p "$T/fs/opt/data"
    for s in $(each_installer); do
        UNINSTALL=1 CLI_CONF_DIR_SET=1 CLI_CONF_DIR="$T/fs/opt/data" _run_inst "$s" '_awg_dir_resolve; echo "RC=$?"'
        [ "$output" = "RC=1" ]
        : > "$T/fs/opt/data/.awg-installer"
        UNINSTALL=1 CLI_CONF_DIR_SET=1 CLI_CONF_DIR="$T/fs/opt/data" _run_inst "$s" '_awg_dir_resolve; echo "RC=$? D=$AWG_DIR C=$_AWG_DIR_CUSTOM"'
        [ "$output" = "RC=0 D=$T/fs/opt/data C=1" ]
        rm -f "$T/fs/opt/data/.awg-installer"
    done
}

@test "resolve: a new --conf-dir goes through the new-directory check" {
    for s in $(each_installer); do
        CLI_CONF_DIR_SET=1 CLI_CONF_DIR=/tmp/awg _run_inst "$s" '_awg_dir_resolve; echo "RC=$?"'
        [ "$output" = "RC=1" ]
        [[ "$stderr" == *"/tmp/awg"* ]]
    done
}

@test "paths: every path derived from AWG_DIR follows it" {
    for s in $(each_installer); do
        _run_inst "$s" 'AWG_DIR=/opt/awg; _awg_dir_paths; echo "$CONFIG_FILE|$STATE_FILE|$BOOT_CRITICAL_SNAPSHOT_FILE|$LOG_FILE|$KEYS_DIR|$COMMON_SCRIPT_PATH|$MANAGE_SCRIPT_PATH"'
        [ "$output" = "/opt/awg/awgsetup_cfg.init|/opt/awg/setup_state|/opt/awg/boot-critical.pkgs|/opt/awg/install_amneziawg.log|/opt/awg/keys|/opt/awg/awg_common.sh|/opt/awg/manage_amneziawg.sh" ]
    done
}

@test "paths: the top-level assignments and _awg_dir_paths list the same variables" {
    for s in $(each_installer); do
        top=$(awk '/^AWG_DIR="\/root\/awg"$/,/^MANAGE_SCRIPT_PATH=/' "$s" | grep -oE '^[A-Z_]+="\$AWG_DIR[^"]*"' | sort)
        fn=$(awk '/^_awg_dir_paths\(\) \{/,/^\}/' "$s" | grep -oE '[A-Z_]+="\$AWG_DIR[^"]*"' | sort)
        [ -n "$top" ]
        [ "$top" = "$fn" ]
    done
}

# ---------------------------------------------------------------- claim

@test "claim: a custom directory gets the marker and the pointer" {
    for s in $(each_installer); do
        rm -rf "$T/fs/opt/awg" "$T/ptr"; mkdir -p "$T/fs/opt/awg"
        _run_inst "$s" "AWG_DIR='$T/fs/opt/awg'; _AWG_DIR_CUSTOM=1; _awg_dir_claim; echo RC=\$?"
        [ "$output" = "RC=0" ]
        [ -f "$T/fs/opt/awg/.awg-installer" ]
        [ "$(cat "$T/ptr")" = "$T/fs/opt/awg" ]
        [ "$(stat -c %a "$T/ptr")" = "644" ]
        # the pointer it wrote reads back as the same directory
        _run_inst "$s" 'p=$(_awg_dir_read_pointer); echo "RC=$? [$p]"'
        [ "$output" = "RC=0 [$T/fs/opt/awg]" ]
    done
}

@test "claim: /root/awg gets neither a marker nor a pointer" {
    for s in $(each_installer); do
        mkdir -p "$T/fs/root/awg"
        _run_inst "$s" "AWG_DIR='$T/fs/root/awg'; _AWG_DIR_CUSTOM=0; _awg_dir_claim; echo RC=\$?"
        [ "$output" = "RC=0" ]
        [ ! -e "$T/ptr" ]
        [ ! -e "$T/fs/root/awg/.awg-installer" ]
    done
}

@test "claim: under the lock it notices a pointer another run wrote meanwhile" {
    mkdir -p "$T/fs/opt/awg" "$T/fs/srv/awg"
    for s in $(each_installer); do
        _ptr "$T/fs/srv/awg"
        _run_inst "$s" "AWG_DIR='$T/fs/opt/awg'; _AWG_DIR_CUSTOM=1; _awg_dir_claim; echo RC=\$?"
        [ "$status" -eq 1 ]
        [[ "$stderr" == *"DIE: "*"$T/fs/srv/awg"* ]]
        [ "$(cat "$T/ptr")" = "$T/fs/srv/awg" ]
    done
}

@test "claim: under the lock it notices an installation that appeared in /root/awg" {
    mkdir -p "$T/fs/opt/awg" "$T/fs/root/awg"
    : > "$T/fs/root/awg/awgsetup_cfg.init"
    for s in $(each_installer); do
        rm -f "$T/ptr"
        _run_inst "$s" "AWG_DIR='$T/fs/opt/awg'; _AWG_DIR_CUSTOM=1; _awg_dir_claim; echo RC=\$?"
        [ "$status" -eq 1 ]
        [ ! -e "$T/ptr" ]
    done
}

@test "claim: a second run waits for nobody - a held global lock stops it" {
    command -v flock >/dev/null || skip "no flock"
    mkdir -p "$T/fs/opt/awg"
    for s in $(each_installer); do
        rm -f "$T/ptr"
        flock "$T/global.lock" sleep 3 &
        local holder=$!
        sleep 0.3
        _run_inst "$s" "AWG_DIR='$T/fs/opt/awg'; _AWG_DIR_CUSTOM=1; _awg_dir_claim; echo RC=\$?"
        wait "$holder"
        [ "$status" -eq 1 ]
        [ ! -e "$T/ptr" ]
    done
}

@test "claim: an install into /root/awg also takes the global lock" {
    command -v flock >/dev/null || skip "no flock"
    mkdir -p "$T/fs/root/awg"
    for s in $(each_installer); do
        flock "$T/global.lock" sleep 3 &
        local holder=$!
        sleep 0.3
        _run_inst "$s" "AWG_DIR='$T/fs/root/awg'; _AWG_DIR_CUSTOM=0; _awg_dir_claim; echo RC=\$?"
        wait "$holder"
        [ "$status" -eq 1 ]
        [[ "$stderr" == *"DIE: "*"$T/global.lock"* ]]
    done
}

@test "claim: an install into /root/awg stops when a pointer appeared meanwhile" {
    mkdir -p "$T/fs/root/awg" "$T/fs/opt/awg"
    for s in $(each_installer); do
        _ptr "$T/fs/opt/awg"
        _run_inst "$s" "AWG_DIR='$T/fs/root/awg'; _AWG_DIR_CUSTOM=0; _awg_dir_claim; echo RC=\$?"
        [ "$status" -eq 1 ]
        [[ "$stderr" == *"DIE: "*"$T/fs/opt/awg"* ]]
        [ "$(cat "$T/ptr")" = "$T/fs/opt/awg" ]
    done
}

# ---------------------------------------------------------------- remove

@test "remove: the directory goes, then the pointer" {
    for s in $(each_installer); do
        mkdir -p "$T/fs/opt/awg/keys"; : > "$T/fs/opt/awg/keys/a.key"; _ptr "$T/fs/opt/awg"
        _run_inst "$s" "AWG_DIR='$T/fs/opt/awg'; _AWG_DIR_CUSTOM=1; _awg_dir_remove; echo RC=\$?"
        [ "$output" = "RC=0" ]
        [ ! -e "$T/fs/opt/awg" ]
        [ ! -e "$T/ptr" ]
    done
}

@test "remove: a mount inside the directory stops the removal, the pointer stays" {
    for s in $(each_installer); do
        mkdir -p "$T/fs/opt/awg/data"; : > "$T/fs/opt/awg/data/precious"; _ptr "$T/fs/opt/awg"
        printf '%s\n' / "$T/fs/opt/awg/data" > "$T/mnt_table"
        _run_inst "$s" "AWG_DIR='$T/fs/opt/awg'; _AWG_DIR_CUSTOM=1; _awg_dir_remove; echo RC=\$?"
        [ "$output" = "RC=1" ]
        [ -f "$T/fs/opt/awg/data/precious" ]
        [ "$(cat "$T/ptr")" = "$T/fs/opt/awg" ]
        [[ "$stderr" == *"$T/fs/opt/awg/data"* ]]
        rm -f "$T/mnt_table"
    done
}

@test "remove: a mount list that cannot be read stops the removal, nothing is deleted" {
    for s in $(each_installer); do
        mkdir -p "$T/fs/opt/awg/data"; : > "$T/fs/opt/awg/data/precious"; _ptr "$T/fs/opt/awg"
        : > "$T/findmnt_fail"
        _run_inst "$s" "AWG_DIR='$T/fs/opt/awg'; _AWG_DIR_CUSTOM=1; _awg_dir_remove; echo RC=\$?"
        rm -f "$T/findmnt_fail"
        [ "$output" = "RC=1" ]
        [ -f "$T/fs/opt/awg/data/precious" ]
        [ "$(cat "$T/ptr")" = "$T/fs/opt/awg" ]
        [[ "$stderr" == *findmnt* ]]
    done
}

@test "remove: a work directory that is itself a mount point is emptied, kept, and the pointer goes" {
    cat > "$T/bin/mountpoint" << STUB
#!/bin/bash
[[ "\${@: -1}" == "$T/fs/opt/awg" ]]
STUB
    chmod +x "$T/bin/mountpoint"
    for s in $(each_installer); do
        mkdir -p "$T/fs/opt/awg/keys"; : > "$T/fs/opt/awg/keys/a.key"; : > "$T/fs/opt/awg/.install.lock"
        _ptr "$T/fs/opt/awg"
        _run_inst "$s" "AWG_DIR='$T/fs/opt/awg'; _AWG_DIR_CUSTOM=1; _awg_dir_remove; echo RC=\$?"
        [ "$output" = "RC=0" ]
        [ -d "$T/fs/opt/awg" ]
        [ -z "$(ls -A "$T/fs/opt/awg")" ]
        [ ! -e "$T/ptr" ]
    done
    rm -f "$T/bin/mountpoint"
}

@test "remove: a mount next to the directory with the same prefix is not inside it" {
    for s in $(each_installer); do
        mkdir -p "$T/fs/opt/awg"; _ptr "$T/fs/opt/awg"
        printf '%s\n' / "$T/fs/opt/awg-data" > "$T/mnt_table"
        _run_inst "$s" "AWG_DIR='$T/fs/opt/awg'; _AWG_DIR_CUSTOM=1; _awg_dir_remove; echo RC=\$?"
        [ "$output" = "RC=0" ]
        [ ! -e "$T/fs/opt/awg" ]
        rm -f "$T/mnt_table"
    done
}

@test "remove: a directory that could not be removed keeps the pointer for the next --uninstall" {
    [[ "$(id -u)" -eq 0 ]] && skip "root removes read-only entries"
    for s in $(each_installer); do
        mkdir -p "$T/fs/opt/awg/sub"; : > "$T/fs/opt/awg/sub/f"; chmod 555 "$T/fs/opt/awg/sub"; _ptr "$T/fs/opt/awg"
        _run_inst "$s" "AWG_DIR='$T/fs/opt/awg'; _AWG_DIR_CUSTOM=1; _awg_dir_remove; echo RC=\$?"
        [ "$output" = "RC=1" ]
        [ "$(cat "$T/ptr")" = "$T/fs/opt/awg" ]
        chmod 755 "$T/fs/opt/awg/sub"; rm -rf "$T/fs/opt/awg"
    done
}

@test "remove: /root/awg never touches a pointer" {
    for s in $(each_installer); do
        mkdir -p "$T/fs/root/awg"; mkdir -p "$T/fs/opt/x"; _ptr "$T/fs/opt/x"
        _run_inst "$s" "AWG_DIR='$T/fs/root/awg'; _AWG_DIR_CUSTOM=0; _awg_dir_remove; echo RC=\$?"
        [ "$output" = "RC=0" ]
        [ ! -e "$T/fs/root/awg" ]
        [ -f "$T/ptr" ]
    done
}

# ---------------------------------------------------------------- wiring

@test "wiring: the installer resolves the directory right after the argument checks" {
    for s in $(each_installer); do
        # the call sits at top level after the --ipopts-guard check and before any dispatch
        n_guard=$(grep -n '^if \[\[ "\$IPOPTS_GUARD" -eq 1 \]\]; then$' "$s" | head -1 | cut -d: -f1)
        n_call=$(grep -n '_awg_dir_resolve || exit 1' "$s" | head -1 | cut -d: -f1)
        n_help=$(grep -n '^if \[\[ "\$HELP" -eq 1 \]\]; then show_help; fi$' "$s" | cut -d: -f1)
        [ -n "$n_guard" ]
        [ -n "$n_call" ]
        [ -n "$n_help" ]
        (( n_guard < n_call && n_call < n_help ))
        # initialize_setup claims the directory, step_uninstall removes it through _awg_dir_remove
        awk '/^initialize_setup\(\) \{/,/^\}/' "$s" | grep -q '^[[:space:]]*_awg_dir_claim$'
        # the directory is closed right after mkdir, before the claim writes into it
        body=$(awk '/^initialize_setup\(\) \{/,/^\}/' "$s")
        n_mode=$(grep -n '^    chmod 700 "\$AWG_DIR" || die ' <<< "$body" | head -1 | cut -d: -f1)
        n_claim=$(grep -n '^[[:space:]]*_awg_dir_claim$' <<< "$body" | head -1 | cut -d: -f1)
        # separate lines: under set -e a failed [ ] inside an && chain does not fail the test
        [ -n "$n_mode" ]
        [ -n "$n_claim" ]
        (( n_mode < n_claim ))
        awk '/^step_uninstall\(\) \{/,/^\}/' "$s" | grep -q '_awg_dir_remove'
        # the work directory is removed only inside _awg_dir_remove
        all=$(grep -cE 'rm -rf (--one-file-system )?"\$AWG_DIR"' "$s")
        inside=$(awk '/^_awg_dir_remove\(\) \{/,/^\}/' "$s" | grep -c 'rm -rf --one-file-system "\$AWG_DIR"')
        [ "$inside" -ge 1 ]
        [ "$all" = "$inside" ]
    done
}

@test "wiring: --repair-module and --ipopts-guard accept --conf-dir" {
    for s in $(each_installer); do
        for m in --repair-module --ipopts-guard; do
            # an unknown neighbour is refused with exit 2 before anything runs
            run bash "$s" "$m" --port=1
            [ "$status" -eq 2 ]
            # --conf-dir is not refused by that check (it fails later, on root)
            run bash "$s" "$m" --conf-dir=/opt/awg
            [ "$status" -ne 2 ]
        done
    done
}

@test "the reader functions are the same text in all six scripts" {
    for f in _awg_dir_syntax_ok _awg_dir_read_pointer; do
        ref=$(awk -v n="$f" 'index($0, n"() {") == 1 {p=1} p {print} p && /^\}/ {exit}' install_amneziawg.sh)
        [ -n "$ref" ]
        for s in install_amneziawg_en.sh manage_amneziawg.sh manage_amneziawg_en.sh awg_common.sh awg_common_en.sh; do
            got=$(awk -v n="$f" 'index($0, n"() {") == 1 {p=1} p {print} p && /^\}/ {exit}' "$s")
            [ "$got" = "$ref" ] || { echo "$f differs in $s"; return 1; }
        done
    done
}

# ---------------------------------------------------------------- manage and awg_common

@test "manage reads the pointer when no --conf-dir is given" {
    for s in manage_amneziawg.sh manage_amneziawg_en.sh; do
        mkdir -p "$T/fs/opt/awg"; _ptr "$T/fs/opt/awg"
        # the library is looked up in the directory the pointer names
        AWG_DIR_POINTER="$T/ptr" run --separate-stderr bash "$s" list
        [ "$status" -ne 0 ]
        [[ "$stderr" == *"$T/fs/opt/awg/awg_common.sh"* ]]
    done
}

@test "manage: --conf-dir still wins over the pointer" {
    for s in manage_amneziawg.sh manage_amneziawg_en.sh; do
        mkdir -p "$T/fs/opt/awg" "$T/fs/srv/awg"; _ptr "$T/fs/opt/awg"
        AWG_DIR_POINTER="$T/ptr" run --separate-stderr bash "$s" list --conf-dir="$T/fs/srv/awg"
        [[ "$stderr" == *"$T/fs/srv/awg/awg_common.sh"* ]]
        [[ "$stderr" != *"$T/fs/opt/awg"* ]]
    done
}

@test "manage: a broken pointer stops it, --json gets the error envelope" {
    for s in manage_amneziawg.sh manage_amneziawg_en.sh; do
        _ptr "not/absolute"
        AWG_DIR_POINTER="$T/ptr" run --separate-stderr bash "$s" list --json
        [ "$status" -eq 1 ]
        [[ "$output" == '{"command":"list","ok":false,"error":'*'"rc":1}' ]]
        [[ "$stderr" == *"$T/ptr"* ]]
    done
}

@test "manage help works even with a broken pointer" {
    for s in manage_amneziawg.sh manage_amneziawg_en.sh; do
        _ptr "not/absolute"
        AWG_DIR_POINTER="$T/ptr" run bash "$s" help
        [ "$status" -eq 0 ]
    done
}

@test "awg_common sourced alone takes the pointer, an explicit AWG_DIR wins, a broken pointer fails the source" {
    for s in awg_common.sh awg_common_en.sh; do
        mkdir -p "$T/fs/opt/awg"; _ptr "$T/fs/opt/awg"
        run bash -c "unset AWG_DIR CONFIG_FILE KEYS_DIR; AWG_DIR_POINTER='$T/ptr'; source ./$s >/dev/null 2>&1 || { echo SRCFAIL; exit; }; echo \"\$AWG_DIR|\$CONFIG_FILE|\$KEYS_DIR\""
        [ "$output" = "$T/fs/opt/awg|$T/fs/opt/awg/awgsetup_cfg.init|$T/fs/opt/awg/keys" ]
        run bash -c "AWG_DIR=/srv/x; AWG_DIR_POINTER='$T/ptr'; source ./$s >/dev/null 2>&1; echo \"\$AWG_DIR\""
        [ "$output" = "/srv/x" ]
        run bash -c "unset AWG_DIR; AWG_DIR_POINTER='$T/nope'; source ./$s >/dev/null 2>&1; echo \"\$AWG_DIR\""
        [ "$output" = "/root/awg" ]
        _ptr "bad path"
        run bash -c "unset AWG_DIR; AWG_DIR_POINTER='$T/ptr'; source ./$s >/dev/null 2>&1 || echo SRCFAIL"
        [ "$output" = "SRCFAIL" ]
    done
}

@test "awg_common hints name the installed manage: the pointer's directory, not a temporary AWG_DIR" {
    for s in awg_common.sh awg_common_en.sh; do
        mkdir -p "$T/fs/opt/awg"; _ptr "$T/fs/opt/awg"
        run bash -c "AWG_DIR='$T/unpacked'; AWG_DIR_POINTER='$T/ptr'; source ./$s >/dev/null 2>&1; _awg_home_dir"
        [ "$output" = "$T/fs/opt/awg" ]
        rm -f "$T/ptr"
        run bash -c "AWG_DIR='$T/unpacked'; AWG_DIR_POINTER='$T/ptr'; source ./$s >/dev/null 2>&1; _awg_home_dir"
        [ "$output" = "/root/awg" ]
    done
}
