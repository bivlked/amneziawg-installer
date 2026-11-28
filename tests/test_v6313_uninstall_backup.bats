#!/usr/bin/env bats
# --uninstall and its backup (v6.3.13).
#
# Before v6.3.13 a failed backup printed one yellow line in the middle of the
# log, and the uninstall went on: the service stopped, packages purged and the
# working directory with every key removed, with nothing saved and nobody asked.
#
# Contract pinned here, for both installers:
#   - a backup that tar could not write, or an archive tar cannot read back,
#     stops the uninstall BEFORE the service is stopped; with --yes it exits 1,
#     interactively it asks, and anything but "yes" cancels;
#   - the reason tar gave is shown, and no half-written archive is left behind;
#   - a good backup lets the uninstall go on, and the archive is born with
#     mode 600 (umask), it is not widened in between.
#
# The real step_uninstall is lifted out of the shipped installer. Every command
# it touches is a shell function here except tar, which runs for real inside
# the test directory; rm only acts inside $TMPD.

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
# from fd 9 instead. TAR_MODE: ok | fail (tar exits 2 with a reason, after
# leaving a partial file) | junk (tar exits 0 but writes a file that is no
# archive). Calls land in $TMPD/calls.
_uninstall() {
    local f="$1" yes="$2"; shift 2
    if [ "$(id -u)" -eq 0 ] && [ -e /usr/local/sbin/amneziawg-ipopts-guard ]; then
        skip "a real amneziawg-ipopts-guard is installed and this runs as root"
    fi
    rm -rf "$TMPD/awg" "$TMPD/calls" "$TMPD"/awg_uninstall_backup_*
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
        rm() {
            local a
            for a in "$@"; do
                case "$a" in -*) ;; "$T"/*) ;; *) return 0 ;; esac
            done
            command rm "$@"
        }
        tar() {
            echo "tar $*" >> "$T/calls"
            if [ "$1" = -czf ]; then
                case "${TAR_MODE:-ok}" in
                    fail) printf "partial" > "$2"
                          echo "tar: $2: Cannot write: No space left on device" >&2; return 2 ;;
                    junk) printf "not an archive" > "$2"; return 0 ;;
                esac
                # the test directory stands in for /: only the working directory goes in
                command tar -czf "$2" -C "$T" awg 2>/dev/null
                return
            fi
            command tar "$@"
        }
        for c in systemctl modprobe ufw fail2ban-client apt-mark apt-get dpkg dkms \
                 find depmod sysctl ip sed cp iptables ip6tables; do
            eval "$c() { echo \"$c \$*\" >> \"\$T/calls\"; [ $c != iptables ] && [ $c != ip6tables ]; }"
        done
        _awg_installed_kmod_pkgs() { return 0; }
        _apt_noretry_enable() { :; }; _apt_noretry_disable() { :; }
        step_uninstall
    ' 9< "$TMPD/answers"
}

_stopped() { grep -q '^systemctl stop' "$TMPD/calls" 2>/dev/null; }
_archives() { find "$TMPD" -maxdepth 1 -name 'awg_uninstall_backup_*' | wc -l; }

@test "uninstall --yes: a backup tar could not write stops it before the service is touched" {
    for f in "$(RU_INSTALL)" "$(EN_INSTALL)"; do
        TAR_MODE=fail _uninstall "$f" 1
        [ "$status" -eq 1 ] || { echo "$f: rc $status: $output"; return 1; }
        [[ "$output" == *"died:"* ]]
        if _stopped; then echo "$f: the service was stopped"; return 1; fi
        [ -f "$TMPD/awg/client.conf" ]
        # the reason tar gave is on screen
        [[ "$output" == *"No space left on device"* ]] || { echo "$f: no reason: $output"; return 1; }
        # the partial file is gone
        [ "$(_archives)" = "0" ] || { echo "$f: a partial archive is left"; return 1; }
    done
}

@test "uninstall --yes: an archive tar cannot read back stops it too" {
    for f in "$(RU_INSTALL)" "$(EN_INSTALL)"; do
        TAR_MODE=junk _uninstall "$f" 1
        [ "$status" -eq 1 ] || { echo "$f: rc $status: $output"; return 1; }
        if _stopped; then echo "$f: the service was stopped"; return 1; fi
        [ "$(_archives)" = "0" ] || { echo "$f: a broken archive is left"; return 1; }
    done
}

@test "uninstall --yes: a good backup lets it go on, the archive is mode 600 and readable" {
    for f in "$(RU_INSTALL)" "$(EN_INSTALL)"; do
        TAR_MODE=ok _uninstall "$f" 1
        [ "$status" -eq 0 ] || { echo "$f: rc $status: $output"; return 1; }
        _stopped || { echo "$f: the uninstall did not go on"; return 1; }
        local a; a=$(find "$TMPD" -maxdepth 1 -name 'awg_uninstall_backup_*')
        [ -n "$a" ]
        [ "$(stat -c %a "$a")" = "600" ] || { echo "$f: mode $(stat -c %a "$a")"; return 1; }
        tar -tzf "$a" | grep -qx 'awg/client.conf'
    done
}

@test "uninstall interactive: after a failed backup only 'yes' goes on without it" {
    for f in "$(RU_INSTALL)" "$(EN_INSTALL)"; do
        # confirm the uninstall, ask for a backup, refuse to go on without it
        TAR_MODE=fail _uninstall "$f" 0 yes Y n
        [ "$status" -eq 1 ] || { echo "$f: rc $status: $output"; return 1; }
        if _stopped; then echo "$f: went on after 'n'"; return 1; fi
        # an empty answer cancels as well
        TAR_MODE=fail _uninstall "$f" 0 yes Y ""
        [ "$status" -eq 1 ]
        if _stopped; then echo "$f: went on after an empty answer"; return 1; fi
        # an explicit yes goes on
        TAR_MODE=fail _uninstall "$f" 0 yes Y yes
        _stopped || { echo "$f: did not go on after 'yes': $output"; return 1; }
    done
}

@test "uninstall interactive: declining the backup still goes on as before" {
    for f in "$(RU_INSTALL)" "$(EN_INSTALL)"; do
        _uninstall "$f" 0 yes n
        _stopped || { echo "$f: $output"; return 1; }
        [ "$(_archives)" = "0" ]
        run grep -c '^tar -czf' "$TMPD/calls"
        [ "$output" = "0" ]
    done
}
