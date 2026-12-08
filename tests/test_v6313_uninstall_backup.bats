#!/usr/bin/env bats
# --uninstall and its backup (v6.3.13).
#
# Before v6.3.13 a failed backup printed one yellow line in the middle of the
# log, and the uninstall went on: the service stopped, packages purged and the
# working directory with every key removed, with nothing saved and nobody asked.
#
# Contract pinned here, for both installers:
#   - a backup that tar could not write, an archive tar cannot read back, or an
#     archive path that is already taken stops the uninstall BEFORE anything is
#     changed; with --yes it exits 1, interactively it asks, and anything but
#     "yes" cancels; after "yes" the whole removal runs;
#   - the reason tar gave is shown (its first lines, without the "Removing
#     leading /" notice), and no half-written archive is left behind; a file
#     that was already at the path is left alone;
#   - tar exit code 1 (a file changed while it was read, e.g. expiry.log from
#     cron) with an archive that reads back is a good backup;
#   - a good backup lets the uninstall go on, warnings tar gave on the way are
#     shown, and the archive is born with mode 600 (umask), it is not widened
#     in between.
#
# The real step_uninstall is lifted out of the shipped installer. Every command
# it touches is a shell function here except tar, which runs for real with the
# installer's own arguments, the test directory standing in for /; rm only acts
# inside $TMPD.

RU_INSTALL() { echo "$BATS_TEST_DIRNAME/../install_amneziawg.sh"; }
EN_INSTALL() { echo "$BATS_TEST_DIRNAME/../install_amneziawg_en.sh"; }

setup() {
    TMPD="$(mktemp -d)"
}

teardown() {
    chmod -R u+w "$TMPD" 2>/dev/null || true
    rm -rf "$TMPD"
}

# _uninstall <installer> <auto_yes 0|1> [answers...]
# The prompts read from /dev/tty; here they read the answers, one per line,
# from fd 9 instead. TAR_MODE: ok | changed (a real archive, exit 1) | fail
# (tar exits 2 with the lines real GNU tar prints, after leaving a partial
# file) | junk (tar exits 0 but writes a file that is no archive). FROZEN fixes
# the date in the archive name. Calls land in $TMPD/calls.
_uninstall() {
    local f="$1" yes="$2"; shift 2
    if [ "$(id -u)" -eq 0 ] && [ -e /usr/local/sbin/amneziawg-ipopts-guard ]; then
        skip "a real amneziawg-ipopts-guard is installed and this runs as root"
    fi
    rm -rf "$TMPD/awg" "$TMPD/calls"
    mkdir -p "$TMPD/awg"
    printf 'secret\n' > "$TMPD/awg/client.conf"
    printf '%s\n' "$@" > "$TMPD/answers"
    run bash -c '
        T="'"$TMPD"'"; HOME="$T"; TMPDIR="$T"
        umask 022
        log() { printf "LOG %s\n" "$*"; }
        log_warn() { printf "WARN %s\n" "$*"; }
        log_error() { printf "ERR %s\n" "$*"; }
        log_debug() { :; }
        die() { echo "died: $*"; exit 1; }
        AWG_DIR="$T/awg"; CONFIG_FILE="$T/awg/none"; LOG_FILE="$T/awg/log"
        AUTO_YES='"$yes"'
        APT_NORETRY_CONF="$T/noretry"
        _apt_noretry_set=0; _install_cleaned=0; _install_temp_files=()
        eval "$(awk '\''$0 ~ "^step_uninstall\\(\\) \\{" {p=1} p {print} p && /^\}$/ {exit}'\'' "'"$f"'" \
            | sed "s#< /dev/tty#<\\&9#g")"
        # the work directory goes through the real _awg_dir_remove (#268)
        eval "$(awk '\''$0 ~ "^_awg_dir_remove\\(\\) \\{" {p=1} p {print} p && /^\}$/ {exit}'\'' "'"$f"'")"
        if [ -n "${DIR_REMOVE_FAIL:-}" ]; then _awg_dir_remove() { echo "ERR remove refused"; return 1; }; fi
        rm() {
            local a
            for a in "$@"; do
                case "$a" in -*) ;; "$T"/*) ;; *) echo "rm $*" >> "$T/calls"; return 0 ;; esac
            done
            command rm "$@"
        }
        date() {
            if [ "$1" = "+%F_%H-%M-%S" ] && [ -n "${FROZEN:-}" ]; then echo "$FROZEN"; return 0; fi
            command date "$@"
        }
        tar() {
            echo "tar $*" >> "$T/calls"
            if [ "$1" = -czf ]; then
                local a prev="" args=()
                for a in "$@"; do
                    if [ "$prev" = -C ] && [ "$a" = / ]; then a="$T"; fi
                    args+=("$a"); prev="$a"
                done
                case "${TAR_MODE:-ok}" in
                    fail) printf "partial" > "$2"
                          printf "%s\n" "tar (child): $2: Cannot open: No space left on device" \
                              "tar (child): Error is not recoverable: exiting now" \
                              "tar: Removing leading \`/'"'"' from member names" \
                              "tar: $2: Cannot write: Broken pipe" \
                              "tar: Child returned status 2" >&2
                          return 2 ;;
                    junk) printf "not an archive" > "$2"; return 0 ;;
                    changed) command tar "${args[@]}"; return 1 ;;
                esac
                command tar "${args[@]}"
                return
            fi
            command tar "$@"
        }
        for c in systemctl modprobe ufw fail2ban-client apt-mark apt-get dpkg dkms \
                 find depmod sysctl ip sed cp iptables ip6tables; do
            eval "$c() { echo \"$c \$*\" >> \"\$T/calls\"; [ $c != iptables ] && [ $c != ip6tables ]; }"
        done
        _awg_installed_kmod_pkgs() { return 0; }
        _awg_uninstall_ports() { :; }; _uninstall_block_ru() { :; }
        _apt_noretry_enable() { :; }; _apt_noretry_disable() { :; }
        step_uninstall
    ' 9< "$TMPD/answers"
}

_stopped() { grep -q '^systemctl stop' "$TMPD/calls" 2>/dev/null; }
_purged() { grep -q '^apt-get .*purge' "$TMPD/calls" 2>/dev/null; }
_archives() { find "$TMPD" -maxdepth 1 -name 'awg_uninstall_backup_*' | wc -l; }

# _untouched <installer> : nothing but tar ran, the working directory is intact
_untouched() {
    local other
    other=$(grep -v '^tar ' "$TMPD/calls" 2>/dev/null || true)
    [ -z "$other" ] || { echo "$1: ran after a failed backup: $other"; return 1; }
    [ -f "$TMPD/awg/client.conf" ] || { echo "$1: the working directory is gone"; return 1; }
}

@test "uninstall --yes: a backup tar could not write stops it before anything changes" {
    for f in "$(RU_INSTALL)" "$(EN_INSTALL)"; do
        TAR_MODE=fail _uninstall "$f" 1
        [ "$status" -eq 1 ] || { echo "$f: rc $status: $output"; return 1; }
        [[ "$output" == *"died:"* ]]
        _untouched "$f"
        # the first line of the reason is on screen, the /-notice is not
        [[ "$output" == *"Cannot open: No space left on device"* ]] || { echo "$f: no reason: $output"; return 1; }
        [[ "$output" != *"Removing leading"* ]] || { echo "$f: notice shown: $output"; return 1; }
        # the partial file is gone
        [ "$(_archives)" = "0" ] || { echo "$f: a partial archive is left"; return 1; }
    done
}

@test "uninstall --yes: an archive tar cannot read back stops it too" {
    for f in "$(RU_INSTALL)" "$(EN_INSTALL)"; do
        TAR_MODE=junk _uninstall "$f" 1
        [ "$status" -eq 1 ] || { echo "$f: rc $status: $output"; return 1; }
        [[ "$output" == *"died:"* ]]
        _untouched "$f"
        [ "$(_archives)" = "0" ] || { echo "$f: a broken archive is left"; return 1; }
        # the read-back gave the reason, it is on screen
        [[ "$output" == *"not in gzip format"* ]] || { echo "$f: no read-back reason: $output"; return 1; }
    done
}

@test "uninstall --yes: an archive path already taken stops it and the file stays" {
    for f in "$(RU_INSTALL)" "$(EN_INSTALL)"; do
        local taken="$TMPD/awg_uninstall_backup_2026-11-28_12-00-00.tar.gz"
        printf 'old\n' > "$taken"; chmod 644 "$taken"
        FROZEN=2026-11-28_12-00-00 _uninstall "$f" 1
        [ "$status" -eq 1 ] || { echo "$f: rc $status: $output"; return 1; }
        _untouched "$f"
        [[ "$output" == *"$taken"* ]] || { echo "$f: path not named: $output"; return 1; }
        [ "$(cat "$taken")" = old ]
        [ "$(stat -c %a "$taken")" = 644 ]
        # a dangling link counts as taken as well, and its target is not created
        rm -f "$taken"; ln -s "$TMPD/target" "$taken"
        FROZEN=2026-11-28_12-00-00 _uninstall "$f" 1
        [ "$status" -eq 1 ] || { echo "$f: link: rc $status"; return 1; }
        [ ! -e "$TMPD/target" ] || { echo "$f: wrote through the link"; return 1; }
        rm -f "$taken"
    done
}

@test "uninstall --yes: a good backup lets it go on, the archive is mode 600 and readable" {
    for f in "$(RU_INSTALL)" "$(EN_INSTALL)"; do
        TAR_MODE=ok _uninstall "$f" 1
        [ "$status" -eq 0 ] || { echo "$f: rc $status: $output"; return 1; }
        _stopped && _purged || { echo "$f: the uninstall did not go on"; return 1; }
        local a; a=$(find "$TMPD" -maxdepth 1 -name 'awg_uninstall_backup_*')
        [ -n "$a" ]
        [ "$(stat -c %a "$a")" = "600" ] || { echo "$f: mode $(stat -c %a "$a")"; return 1; }
        # the installer's own arguments reached tar: the working directory is in
        tar -tzf "$a" | grep -q 'awg/client\.conf$'
        grep -qF -- "--ignore-failed-read" "$TMPD/calls"
        # the sandbox has no etc/amnezia: tar says so, and the warning is shown
        [[ "$output" == *"WARN"*"etc/amnezia"*"Cannot stat"* ]] || { echo "$f: tar warning dropped: $output"; return 1; }
        rm -f "$a"
    done
}

@test "uninstall --yes: tar exit code 1 with an archive that reads back is a good backup" {
    for f in "$(RU_INSTALL)" "$(EN_INSTALL)"; do
        TAR_MODE=changed _uninstall "$f" 1
        [ "$status" -eq 0 ] || { echo "$f: rc $status: $output"; return 1; }
        _stopped || { echo "$f: refused a good archive: $output"; return 1; }
        [ "$(_archives)" = "1" ]
        rm -f "$TMPD"/awg_uninstall_backup_*
    done
}

@test "uninstall interactive: after a failed backup only 'yes' goes on without it" {
    for f in "$(RU_INSTALL)" "$(EN_INSTALL)"; do
        # confirm the uninstall, ask for a backup, refuse to go on without it
        TAR_MODE=fail _uninstall "$f" 0 yes Y n
        [ "$status" -eq 1 ] || { echo "$f: rc $status: $output"; return 1; }
        _untouched "$f"
        # an empty answer cancels as well
        TAR_MODE=fail _uninstall "$f" 0 yes Y ""
        [ "$status" -eq 1 ]
        _untouched "$f"
        # an explicit yes runs the whole removal
        TAR_MODE=fail _uninstall "$f" 0 yes Y yes
        [ "$status" -eq 0 ] || { echo "$f: rc $status after 'yes': $output"; return 1; }
        _stopped && _purged || { echo "$f: did not go on after 'yes': $output"; return 1; }
        [ "$(grep -c '^WARN' <<< "$output")" -ge 2 ]
    done
}

@test "uninstall interactive: declining the backup still goes on as before" {
    for f in "$(RU_INSTALL)" "$(EN_INSTALL)"; do
        _uninstall "$f" 0 yes n
        [ "$status" -eq 0 ] || { echo "$f: rc $status: $output"; return 1; }
        _stopped || { echo "$f: $output"; return 1; }
        [ "$(_archives)" = "0" ]
        run grep -c '^tar -czf' "$TMPD/calls"
        [ "$output" = "0" ]
    done
}

@test "uninstall: the completion line comes only after the work directory is gone" {
    local f done_line
    for f in "$(RU_INSTALL)" "$(EN_INSTALL)"; do
        case "$f" in *_en.sh) done_line="=== UNINSTALL COMPLETED ===" ;; *) done_line="=== ДЕИНСТАЛЛЯЦИЯ ЗАВЕРШЕНА ===" ;; esac
        rm -f "$TMPD/awg_uninstall.log" "$TMPD"/awg_uninstall_backup_*
        FROZEN=2026-01-01_00-00-01 _uninstall "$f" 1
        [ "$status" -eq 0 ] || { echo "$f: rc $status: $output"; return 1; }
        [ ! -e "$TMPD/awg" ] || { echo "$f: the work directory is still there"; return 1; }
        [ "$(printf '%s\n' "$output" | tail -1 | grep -cF "$done_line")" = "1" ] || { echo "$f: last line: $output"; return 1; }
        grep -qF "$done_line" "$TMPD/awg_uninstall.log" || { echo "$f: not in the log copy"; return 1; }
        # a refused removal exits 1 and never claims completion
        FROZEN=2026-01-01_00-00-02 DIR_REMOVE_FAIL=1 _uninstall "$f" 1
        [ "$status" -eq 1 ] || { echo "$f: rc $status: $output"; return 1; }
        [[ "$output" == *"ERR remove refused"* ]] || { echo "$f: out: $output"; return 1; }
        [[ "$output" != *"$done_line"* ]] || { echo "$f: completion claimed: $output"; return 1; }
    done
}
