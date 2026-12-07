#!/bin/bash

# Minimum Bash version check
if [[ "${BASH_VERSINFO[0]}" -lt 4 ]]; then
    echo "ERROR: Bash >= 4.0 required (current: ${BASH_VERSION})" >&2; exit 1
fi

# ==============================================================================
# AmneziaWG 3.x (3.1 by default; 2.0 by flag and on kernels older than 6.7 and on 32-bit ARM) installation and configuration script for Ubuntu/Debian servers
# Author: @bivlked
# Version: 6.8.0
# Date: 2026-12-07
# Repository: https://github.com/bivlked/amneziawg-installer
# ==============================================================================

# --- Safe mode and Constants ---
set -o pipefail
# awg show colours its labels when WG_COLOR_MODE=always is in the environment,
# even into a pipe. The secrets filter then does not recognise "header
# protection key" and lets the key into the diagnostic report, and the step 7
# service check finds no "interface: awg0" and fails falsely (and warns falsely
# on "jc:"). Nothing here needs colour from the tools, so it is off for the whole
# script.
export WG_COLOR_MODE=never
# On Debian su without "-", like a run from cron, leaves PATH without the sbin
# directories. Then dpkg refuses to install packages (it cannot find ldconfig and
# start-stop-daemon), and reboot, dkms, sysctl, ufw and modprobe, which the script
# calls by name, are not found: the install stalled already in step 1. The
# missing directories are appended, so the order the user chose is not
# overridden.
_awg_ensure_sbin_path() {
    local d
    for d in /usr/local/sbin /usr/sbin /sbin; do
        case ":${PATH}:" in
            *":${d}:"*) ;;
            *) PATH="${PATH:+${PATH}:}${d}" ;;
        esac
    done
    export PATH
}
_awg_ensure_sbin_path

SCRIPT_VERSION="6.8.0"

AWG_DIR="/root/awg"
CONFIG_FILE="$AWG_DIR/awgsetup_cfg.init"
STATE_FILE="$AWG_DIR/setup_state"
BOOT_CRITICAL_SNAPSHOT_FILE="$AWG_DIR/boot-critical.pkgs"
# Temporary ban on apt download retries while the installer runs
# (CVE-2026-109518, see _apt_noretry_enable). 99zz: last within apt.conf.d.
APT_NORETRY_CONF="/etc/apt/apt.conf.d/99zz-amneziawg-installer-noretries"
_apt_noretry_set=0
LOG_FILE="$AWG_DIR/install_amneziawg.log"
KEYS_DIR="$AWG_DIR/keys"
SERVER_CONF_FILE="/etc/amnezia/amneziawg/awg0.conf"
# Kernel network devices: a visible awg0 here adds a trace in _awg_install_state; its absence proves nothing.
SYS_NET_DIR="/sys/class/net"
# DKMS registrations and sources (for --repair-module; tests override them).
DKMS_STATE_DIR="/var/lib/dkms"
DKMS_SRC_PREFIX="/usr/src"
# The process table and the dpkg directory (for _awg_dpkg_busy; tests override them).
AWG_PROC_DIR="/proc"
AWG_DPKG_DIR="/var/lib/dpkg"
AWG_BRANCH="${AWG_BRANCH:-v${SCRIPT_VERSION}}"
COMMON_SCRIPT_URL="https://raw.githubusercontent.com/bivlked/amneziawg-installer/${AWG_BRANCH}/awg_common_en.sh"
COMMON_SCRIPT_PATH="$AWG_DIR/awg_common.sh"
MANAGE_SCRIPT_URL="https://raw.githubusercontent.com/bivlked/amneziawg-installer/${AWG_BRANCH}/manage_amneziawg_en.sh"
MANAGE_SCRIPT_PATH="$AWG_DIR/manage_amneziawg.sh"
# The default work directory, the pointer to a non-default one (--conf-dir) and
# the global installer lock (#268). _AWG_FS_ROOT is empty; tests use a sandbox.
_AWG_DEFAULT_DIR="$AWG_DIR"
AWG_DIR_POINTER="${AWG_DIR_POINTER:-/etc/amneziawg-installer.dir}"
AWG_GLOBAL_LOCK="/run/amneziawg-installer.lock"
_AWG_FS_ROOT=""
_AWG_DIR_CUSTOM=0
CLI_CONF_DIR=""; CLI_CONF_DIR_SET=0

# SHA256 checksums of downloaded scripts. Updated at each release.
# Verified in step5_download_scripts() after curl.
# Verification is skipped when AWG_BRANCH is overridden (test branch).
# Format: sha256sum output (hex, 64 chars).
COMMON_SCRIPT_SHA256="79d0369481b26b1b1706a275b35e6a4ad40ffb623c481b5965535489fd64e3fc"
MANAGE_SCRIPT_SHA256="21546ed3ecb415bb94638d293f256886fd18d63a1e89f6dfba5b8ad9b5703191"

# Module pin for kernels older than 6.7 with no prebuilt (H0, 31 jul 2026). The
# PPA module is not used there (see _kernel_supports_awg3); the module is built
# from this vendor tag, and the profile on such a server is 2.0. Until 19 nov
# 2026 the pin was the 2.0 tag v1.0.20260725 (commit ae0924c), which has no fix
# for amneziawg-linux-kernel-module#233; the vendor fixed it only in 3.1, so the
# pin moved to v3.1.20261113-02, the same tag as the ARM prebuilts. A 3.x module
# runs a 2.0 config, and this tag builds on Debian 12 (6.1). AWG2_PIN_COMMIT is
# checked after clone (integrity: more robust than a fragile tarball SHA - a tag
# can be moved, an immutable commit cannot).
AWG2_PIN_TAG="v3.1.20261113-02"
AWG2_PIN_COMMIT="63ed35de3d3f135b17e8eae0b84949e7700303be"

# CLI flags
UNINSTALL=0; HELP=0; HELP_EXIT_RC=0; NO_REBOOT=0; DIAGNOSTIC=0; VERBOSE=0; NO_COLOR=0; AUTO_YES=0; NO_TWEAKS=0; NO_CPS=0; NO_PSK=0; NO_PREBUILT=0; CLIENT_IPV6_DIRECT=0; KEEP_PACKAGES=""; CLIENTS_SUBDIR=0
FORCE_REINSTALL=0
REPAIR_MODULE=0
IPOPTS_GUARD=0
_AWG_KMOD_T1=0
# The kernel module helper; tests point it elsewhere.
AWG_ENSURE_HELPER=/usr/local/sbin/amneziawg-ensure-module
_APT_UPDATED=0
CLI_PORT=""; CLI_SUBNET=""; CLI_DISABLE_IPV6="default"; CLI_SSH_PORT=""; CLI_SSH_PORT_SET=0
CLI_ROUTING_MODE="default"; CLI_CUSTOM_ROUTES=""; CLI_ENDPOINT=""; CLI_NO_TWEAKS=0; CLI_NO_CPS=0; CLI_NO_PSK=0; CLI_EXIT_IP=""; CLI_EXIT_IP_SET=0; CLI_NO_PREBUILT=0; CLI_CLIENT_IPV6_DIRECT=0; CLI_KEEP_PACKAGES=0; CLI_CLIENTS_SUBDIR=0
CLI_ALLOW_IPV6_TUNNEL=0
CLI_I1=""; CLI_I1_SET=0
# A pinned I1 comes only from the init file, not from the calling shell.
AWG_I1_PIN=""
CLI_ISOLATION="default"
CLI_SERVER_NAME=""
CLI_MOBILE=0
# Protocol generation requested by the flag. Empty = not given; then the marker
# of an existing install applies, and on a new one PROTOCOL_DEFAULT below.
CLI_PROTOCOL=""
# 🔴 A separate "was supplied" flag, because an empty value and a missing
# flag are DIFFERENT cases. A check like [[ -n "$CLI_PROTOCOL" ]] cannot
# tell them apart, and then --protocol= quietly falls through to the
# default instead of a clear refusal. Found by external review 9 sep 2026;
# our own test missed it because it passed a space, not an empty string.
CLI_PROTOCOL_SET=0
# Generation of a NEW install without the flag. Since v6.0.0 it is 3.1; on a
# machine where the installer does not set up 3.1, it installs 2.0 and says
# so out loud (automatic fallback, see _awg31_resolve_protocol and
# step3_check_module). The rule for reading the marker of an existing install
# is separate and unchanged: no marker = 2.0.
PROTOCOL_DEFAULT="3.1"
# Bookkeeping of the current process, NOT read from the environment and not
# written to the init: the install state at step 0 (0/1/2, see
# _awg_install_state) - a veto on the fallback for an existing install - and
# the "post gate passed in this process" flag without which step 6 does not
# hand out 3.1 profiles. AWG_AUTO_FALLBACK - the step 0 fallback of an
# unfinished install (regenerate with the saved J, go back to step 3).
AWG_INSTALL_STATE_AT_START=""
AWG31_POST_OK=0
AWG_AUTO_FALLBACK=0

# --- Auto-cleanup of temporary files ---
_install_temp_files=()
_install_cleaned=0
# A warning from a trap that can fire BEFORE the logger is defined: on a signal
# during argument parsing log_warn does not exist yet, and the error message
# itself would die with "command not found".
_probe_warn() {
    if type log_warn >/dev/null 2>&1; then
        log_warn "$1"
    else
        printf '%s\n' "$1" >&2
    fi
}
_install_cleanup() {
    # Idempotent: on INT/TERM it is called from the signal handler, then again on
    # EXIT - the second call must be a no-op.
    [[ "$_install_cleaned" -eq 1 ]] && return 0
    _install_cleaned=1
    local f _probe_rec="" _probe_if="" _probe_safe="" _probe_f="" _probe_rc=0 _probe_head_rc=0 _probe_keep=0
    for f in "${_install_temp_files[@]}"; do [[ -f "$f" ]] && rm -f "$f"; done
    # Leftovers of the module probe. The trap inside the probe itself cleans up
    # on an ordinary exit, but on a signal the subshell may not get there, so the
    # cleanup is repeated here, where the exit is guaranteed.
    # 🔴 What marks a probe as having happened is a FILE on disk, not a
    # variable. The probe is called through $( ), so nothing it assigns reaches
    # this far: a flag in a variable made this cleanup dead code on every real
    # run.
    # 🔴 This block runs on EVERY exit of the installer, --help included, and it
    # runs as root - so it trusts not one byte of what it reads. The path is
    # predictable (/tmp plus our pid, and the pid is visible in /proc) and the
    # directory is world writable. Hence three checks in a row:
    #   - a regular file and not a symlink: a FIFO can be planted at that path.
    #     ⚠️ This used to read "would block the read forever". Since the read
    #     went under a bound that is UNTRUE, and leaving it there is dangerous:
    #     a reader concludes the check cannot be removed because of a hang,
    #     while in fact without it the read merely sits out the bound and comes
    #     back empty. The real cost is different - a genuine leftover then goes
    #     unremoved, because we never learn the name of the interface;
    #   - the name has to be one the probe of THIS run could have created, or a
    #     planted string like eth0 would take the machine off the network;
    #   - the delete is bounded, because a wedged netlink is exactly the state
    #     the probe refuses over.
    # When no probe happened, not one external command runs at all: compgen is
    # a builtin.
    if compgen -G "${TMPDIR:-/tmp}/awg31probe.$$.*" >/dev/null 2>&1; then
        _probe_rec="${TMPDIR:-/tmp}/awg31probe.$$.iface"
        if [[ -f "$_probe_rec" && ! -L "$_probe_rec" ]]; then
            # 🔴 The read is bounded by a SEPARATE process, not by `read -t`.
            # The regular-file test and the open are two operations, and between
            # them the file can be swapped for a FIFO. Measured: `read -t` never
            # reaches the open and hangs for good, while a bound around the
            # process does fire.
            # The cost of this form is stated plainly: it brings in a
            # dependency on head. With no head or no timeout the output is empty,
            # the cleanup takes the "empty or unreadable" branch, the record is
            # kept and the warning is heard, but a real leftover is not removed.
            # That is still better than an installer that hangs for good.
            # 🔴 A bound in TIME is not a bound in SIZE, and the comment above
            # promises that this block trusts no byte it read. `head -n 1` on a
            # file with no newline in it pulls the WHOLE file: measured, a 20 MB
            # file fitted inside the five second bound and produced a twenty
            # million character variable, which then goes into a warning, that
            # is into the log under /root and onto the console. The directory is
            # world writable, the pid is readable from /proc, and this cleanup
            # runs on EVERY exit of the installer, `--help` included, where no
            # probe ever ran. A legal record is `awgp<pid>x<n>` plus a newline,
            # under twenty bytes; sixty four is generous.
            _probe_if=$(timeout -k 1 5 head -c 64 "$_probe_rec" 2>/dev/null)
            _probe_head_rc=$?
            _probe_if="${_probe_if%%$'\n'*}"
            _probe_if="${_probe_if%$'\r'}"
            # The contents of a file in a world writable directory must not be
            # able to draw on a root console: only printable characters go out.
            _probe_safe="${_probe_if//[^[:print:]]/?}"
            if [[ "$_probe_if" =~ ^awgp$$x[1-5]$ ]]; then
                if ! timeout -k 1 5 ip link del "$_probe_if" >/dev/null 2>&1; then
                    timeout -k 1 5 ip link show "$_probe_if" >/dev/null 2>&1
                    _probe_rc=$?
                    # 🔴 Quiet ONLY on code 1, that is "no such device". On
                    # Ctrl-C the probe subshell can remove the interface first,
                    # and warning then would send a person looking for nothing.
                    # But a timeout and a missing binary are "do not know", not
                    # "taken away": the interface may still be there, and being
                    # quiet about that is not allowed.
                    if (( _probe_rc != 1 )); then
                        _probe_keep=1
                        _probe_warn "A leftover of the module probe could not be removed: $_probe_safe (checking the device returned $_probe_rc). Take it away by hand: ip link del $_probe_safe."
                    fi
                fi
            elif [[ -n "$_probe_if" && $_probe_head_rc -ne 0 ]]; then
                # 🔴 The read was CUT SHORT, but something had already arrived:
                # `timeout` killing `head` does not take back what it printed.
                # So what we hold is a FRAGMENT, not the contents of the record,
                # and it must not be spoken of as the contents - which is exactly
                # what the previous form did, because it looked at emptiness
                # before it looked at the exit status. The cost: a person was
                # told confidently about a name that is not theirs, was not told
                # the read had failed, and was left with a real leftover and no
                # way to find it.
                _probe_keep=1
                _probe_warn "The module probe record was read only in part (code $_probe_head_rc), it begins: $_probe_safe. It cannot be judged from; look for a leftover with: ip link show type amneziawg | grep awgp$$. The record itself is kept in the temporary directory."
            elif [[ -n "$_probe_if" ]]; then
                # 🔴 Staying quiet here is not allowed. "There is a record and I
                # did not understand it" is not the same as "there was no probe",
                # and the difference only shows if it is said out loud. The
                # interface is left alone: the name is not one this run could
                # have made.
                _probe_keep=1
                _probe_warn "The module probe record carries a name the probe of this run could not have created: $_probe_safe. The interface is left alone and the record itself is kept in the temporary directory."
            elif (( _probe_head_rc == 0 )); then
                # Empty AND read successfully: the record was created but never
                # filled. The ordinary way here is death between creating the
                # file and writing the name into it, and `ip link add` comes
                # AFTER that, so most likely no interface exists. ⚠️ "Most
                # likely" on purpose: this block is built on not trusting what
                # the directory holds, and three lines above a record naming
                # eth0 is treated as planted. An empty record can be planted too,
                # or truncated after the interface already existed. So the way to
                # find a leftover is offered here as well - it costs one clause
                # and does not lie if the assumption is wrong.
                _probe_keep=1
                _probe_warn "The module probe record is empty: the name was never written, so most likely no interface was created. If in doubt, look: ip link show type amneziawg | grep awgp$$. The record itself is kept in the temporary directory."
            else
                # 🔴 The read FAILED, which is a different thing entirely. The
                # ways here are the bound firing (a planted FIFO, a hung mount)
                # and head or timeout being absent. In all three an interface
                # very likely DOES exist and we do not know its name. The old
                # wording told such a person the record was "empty or
                # unreadable" and gave neither a name nor a command, while both
                # changelogs promise the opposite. There is no name to give, but
                # there is a way to FIND it, and that is the only action
                # available here at all.
                _probe_keep=1
                _probe_warn "The module probe record cannot be read (code $_probe_head_rc). A leftover may exist; find it with: ip link show type amneziawg | grep awgp$$. The record itself is kept in the temporary directory."
            fi
        elif [[ -e "$_probe_rec" || -L "$_probe_rec" ]]; then
            _probe_keep=1
            _probe_warn "The module probe record is not a regular file, so it is neither read nor removed. Please look at the temporary directory."
        fi
        # 🔴 No record at all means there is nothing to say. This branch used to
        # fire on a missing record too: the operator was told it "cannot be read"
        # while the sweep behind it removed the one file that was there, because
        # the guard protected a path that did not exist. The same "says it out
        # loud, then destroys the evidence" class, inside the branch written to
        # close it.
        # 🔴 The evidence we have just spoken about is not destroyed along with
        # the rest: "go and look at the record" has to stay a usable instruction.
        for _probe_f in "${TMPDIR:-/tmp}/awg31probe.$$."*; do
            [[ "$_probe_keep" -eq 1 && "$_probe_f" == "$_probe_rec" ]] && continue
            rm -f "$_probe_f" 2>/dev/null
        done
    fi
    # Clean up temporary files from awg_common.sh (if already sourced)
    type _awg_cleanup &>/dev/null && _awg_cleanup
    # The apt retry ban lives only while the installer runs.
    declare -F _apt_noretry_disable >/dev/null && _apt_noretry_disable
    # A service that step 6 stopped for an exit address change is not left down.
    declare -F _awg_start_if_stopped_for_exit >/dev/null && _awg_start_if_stopped_for_exit
    return 0
}
# On INT/TERM the cleanup used to run but the script did NOT exit - execution
# continued past the interrupted command (dangerous mid apt/dpkg/config edits)
# and cleanup ran again on EXIT. A signal now means cleanup + explicit 130/143.
_install_on_signal() {
    _install_cleanup
    exit "$1"
}
trap _install_cleanup EXIT
trap '_install_on_signal 130' INT
trap '_install_on_signal 143' TERM

# --- Argument processing ---
# A copy of the arguments: --repair-module checks its neighbours after parsing.
_AWG_ARGV=("$@")
while [[ $# -gt 0 ]]; do
    case $1 in
        --uninstall)     UNINSTALL=1 ;;
        --help|-h)       HELP=1 ;;
        --diagnostic)    DIAGNOSTIC=1 ;;
        --verbose|-v)    VERBOSE=1 ;;
        --no-color)      NO_COLOR=1 ;;
        --port=*)        CLI_PORT="${1#*=}" ;;
        --ssh-port=*)    CLI_SSH_PORT="${1#*=}"; CLI_SSH_PORT_SET=1 ;;
        --subnet=*)      CLI_SUBNET="${1#*=}" ;;
        --allow-ipv6)        CLI_DISABLE_IPV6=0 ;;
        --disallow-ipv6)     CLI_DISABLE_IPV6=1 ;;
        --allow-ipv6-tunnel) CLI_ALLOW_IPV6_TUNNEL=1 ;;
        --route-all)     CLI_ROUTING_MODE=1 ;;
        --route-amnezia) CLI_ROUTING_MODE=2 ;;
        --route-custom=*) CLI_ROUTING_MODE=3; CLI_CUSTOM_ROUTES="${1#*=}" ;;
        --isolation=*)   CLI_ISOLATION="${1#*=}" ;;
        --endpoint=*)    CLI_ENDPOINT="${1#*=}" ;;
        --exit-ip=*)     CLI_EXIT_IP="${1#*=}"; CLI_EXIT_IP_SET=1 ;;
        --server-name=*) CLI_SERVER_NAME="${1#*=}" ;;
        --mobile)        CLI_MOBILE=1 ;;
        --protocol=*)    CLI_PROTOCOL="${1#*=}"; CLI_PROTOCOL_SET=1 ;;
        # The space form is accepted on purpose, even though every other
        # valued flag here takes "=" only. This one gets typed right after a
        # refusal, from what the refusal printed, and the spec and docs write
        # the way out as "--protocol 2.0". Being picky about the equals sign
        # at that moment costs more than uniformity buys. A missing value
        # yields an empty string and fails the check below.
        # The next argument is taken as the value ONLY if it looks like
        # one. An unconditional shift would eat the neighbouring flag:
        # "--protocol --yes" would take "--yes" as the value and lose the
        # auto-confirmation.
        # 🔴 The value is cleared BEFORE the next argument is inspected.
        # Without the reset a repeated valueless flag ("--protocol=2.0
        # --protocol --yes") would quietly keep the earlier value and the
        # installation would carry on, although the second time no value
        # was given at all.
        --protocol)      CLI_PROTOCOL_SET=1; CLI_PROTOCOL=""
                         if [[ -n "${2-}" && "${2-}" != -* ]]; then
                             CLI_PROTOCOL="$2"; shift
                         fi ;;
        --yes|-y)        AUTO_YES=1 ;;
        --no-reboot)     NO_REBOOT=1 ;;
        --no-tweaks)     NO_TWEAKS=1; CLI_NO_TWEAKS=1 ;;
        --no-cps)        NO_CPS=1; CLI_NO_CPS=1 ;;
        --no-psk)        NO_PSK=1; CLI_NO_PSK=1 ;;
        --no-prebuilt)   NO_PREBUILT=1; CLI_NO_PREBUILT=1 ;;
        --client-ipv6-direct) CLI_CLIENT_IPV6_DIRECT=1 ;;
        --clients-subdir) CLI_CLIENTS_SUBDIR=1 ;;
        --conf-dir=*)    CLI_CONF_DIR="${1#*=}"; CLI_CONF_DIR_SET=1 ;;
        --keep-packages) KEEP_PACKAGES=1; CLI_KEEP_PACKAGES=1 ;;
        --force|-f)      FORCE_REINSTALL=1 ;;
        --repair-module) REPAIR_MODULE=1 ;;
        --ipopts-guard)  IPOPTS_GUARD=1 ;;
        --preset=*)      CLI_PRESET="${1#*=}" ;;
        --jc=*)          CLI_JC="${1#*=}" ;;
        --jmin=*)        CLI_JMIN="${1#*=}" ;;
        --jmax=*)        CLI_JMAX="${1#*=}" ;;
        --i1=*)          CLI_I1="${1#*=}"; CLI_I1_SET=1 ;;
        *) echo "Unknown argument: $1" >&2; HELP=1; HELP_EXIT_RC=1 ;;
    esac
    shift
done

# --repair-module runs on its own: it does not act on any other flag (except
# --verbose and --no-color), so such a combination is refused rather than
# leaving the impression that those flags took effect. Checked before any
# dispatch.
if [[ "$REPAIR_MODULE" -eq 1 ]]; then
    for _a in "${_AWG_ARGV[@]}"; do
        case "$_a" in
            --repair-module|--verbose|-v|--no-color|--conf-dir=*) ;;
            *) printf '%s\n' "--repair-module does not combine with $_a: run it on its own (only --verbose, --no-color and --conf-dir are allowed)." >&2
               exit 2 ;;
        esac
    done
    unset _a
fi
# --ipopts-guard also runs on its own, for the same reason.
if [[ "$IPOPTS_GUARD" -eq 1 ]]; then
    for _a in "${_AWG_ARGV[@]}"; do
        case "$_a" in
            --ipopts-guard|--verbose|-v|--no-color|--conf-dir=*) ;;
            *) printf '%s\n' "--ipopts-guard does not combine with $_a: run it on its own (only --verbose, --no-color and --conf-dir are allowed)." >&2
               exit 2 ;;
        esac
    done
    unset _a
fi

# --- Work directory: --conf-dir and the pointer (issue #268) ---
# The default is /root/awg. --conf-dir sets another one; the installer writes
# its path to the pointer AWG_DIR_POINTER, so a re-run after a reboot,
# --uninstall, manage and awg_common.sh find the directory without the flag.

# The path fits a cron line, sed s|...| and a systemd unit: absolute, only Latin
# letters, digits and . _ - /, no // and no . or .. components; the caller strips
# a final /. The function is the same text in all six scripts.
_awg_dir_syntax_ok() {
    local p="${1-}"
    [[ "$p" =~ ^/[A-Za-z0-9._/-]+$ ]] || return 1
    [[ "$p" != *//* && "$p" != */ ]] || return 1
    [[ "/$p/" != */./* && "/$p/" != */../* ]] || return 1
    return 0
}

# The pointer to the work directory of a non-default installation: a regular
# file owned by the running user, not writable by the group or others, exactly
# one line with the path to an existing directory (not a symbolic link). The
# value is never executed. No file - empty stdout and code 0; broken - code 1
# and the reason on stdout. The function is the same text in all six scripts.
_awg_dir_read_pointer() {
    local f="${AWG_DIR_POINTER:-/etc/amneziawg-installer.dir}" own="" mode="" line=""
    local -a lines=()
    [[ -e "$f" || -L "$f" ]] || return 0
    if [[ -L "$f" || ! -f "$f" ]]; then printf 'not a regular file'; return 1; fi
    read -r own mode < <(stat -c '%u %a' -- "$f" 2>/dev/null) || true
    if [[ "$own" != "$EUID" ]]; then printf 'owner is not uid %s' "$EUID"; return 1; fi
    if [[ ! "$mode" =~ ^[0-7]+$ ]] || (( 8#$mode & 8#022 )); then printf 'writable by group or others'; return 1; fi
    if ! mapfile -t lines < "$f"; then printf 'unreadable'; return 1; fi
    if (( ${#lines[@]} != 1 )); then printf 'not exactly one line'; return 1; fi
    line="${lines[0]}"
    [[ "$line" == / ]] || line="${line%/}"
    if ! _awg_dir_syntax_ok "$line"; then printf 'bad path'; return 1; fi
    if [[ -L "$line" || ! -d "$line" ]]; then printf 'no directory %s' "$line"; return 1; fi
    printf '%s\n' "$line"
}

# The directory holds an installation (settings or an install step).
_awg_dir_has_install() {
    [[ -e "$1/awgsetup_cfg.init" || -e "$1/setup_state" ]]
}

# This installer started the directory: it holds an installation or its marker.
_awg_dir_owned() {
    _awg_dir_has_install "$1" || [[ -e "$1/.awg-installer" ]]
}

# Whether a new directory suits --conf-dir. 0 - yes; 1 - no, the reason on stdout.
# The file system is looked at through the prefix _AWG_FS_ROOT (empty; tests
# point it at a sandbox), the owner is compared with EUID (root on a server).
_awg_dir_check_new() {
    local p="$1" q="" c real own mode last="" opts=""
    local -a parts=()
    if ! _awg_dir_syntax_ok "$p"; then
        printf 'an absolute path of Latin letters, digits and . _ - / is required'
        return 1
    fi
    if [[ "${p#/}" != */* ]]; then
        printf 'a top-level directory like %s will not do, use a nested one such as /opt/awg' "$p"
        return 1
    fi
    case "$p/" in
        /proc/*|/sys/*|/dev/*|/run/*|/tmp/*|/var/tmp/*|/boot/*|/etc/amnezia/*)
            printf '%s is a system or temporary directory' "$p"
            return 1 ;;
    esac
    IFS=/ read -ra parts <<< "${p#/}"
    for c in "${parts[@]}"; do
        q+="/$c"
        real="${_AWG_FS_ROOT}$q"
        if [[ -L "$real" ]]; then
            printf '%s is a symbolic link, give the real path' "$q"
            return 1
        fi
        [[ -e "$real" ]] || break
        if [[ ! -d "$real" ]]; then
            printf '%s is not a directory' "$q"
            return 1
        fi
        last="$real"
        own=""; mode=""
        read -r own mode < <(stat -c '%u %a' -- "$real" 2>/dev/null) || true
        if [[ "$own" != "$EUID" ]]; then
            printf '%s is not owned by root' "$q"
            return 1
        fi
        if [[ ! "$mode" =~ ^[0-7]+$ ]] || (( 8#$mode & 8#022 )); then
            printf '%s is writable by the group or other users, so the directory with the keys inside could be swapped' "$q"
            return 1
        fi
    done
    if [[ -d "${_AWG_FS_ROOT}$p" && -n "$(ls -A "${_AWG_FS_ROOT}$p" 2>/dev/null)" ]] \
        && ! _awg_dir_owned "${_AWG_FS_ROOT}$p"; then
        printf '%s already holds other files, an empty or new directory is required' "$p"
        return 1
    fi
    if ! opts=$(findmnt -n -o OPTIONS -T "${last:-${_AWG_FS_ROOT}/}" 2>/dev/null); then
        printf 'could not read the mount options of %s (findmnt), noexec is not checked' "$p"
        return 1
    fi
    if [[ ",$opts," == *,noexec,* ]]; then
        printf '%s is on a noexec mount, and systemd runs the block-ru helper from it' "$p"
        return 1
    fi
    return 0
}

# Chooses the work directory: --conf-dir, else the pointer, else /root/awg.
# Sets AWG_DIR and _AWG_DIR_CUSTOM (1 - not the default). An error is code 1
# and a message on stderr; the log is not open yet, its directory is not chosen.
_awg_dir_resolve() {
    local ptr="" d why f="${AWG_DIR_POINTER:-/etc/amneziawg-installer.dir}"
    _AWG_DIR_CUSTOM=0
    if ! ptr=$(_awg_dir_read_pointer); then
        printf '%s, the file that records the work directory of the installation, is broken (%s). Fix it (one line with the path to the directory) or delete it if there is no installation there.\n' "$f" "$ptr" >&2
        return 1
    fi
    if [[ "${CLI_CONF_DIR_SET:-0}" -eq 1 ]]; then
        d="${CLI_CONF_DIR-}"
        [[ "$d" == / ]] || d="${d%/}"
        if ! _awg_dir_syntax_ok "$d"; then
            printf -- '--conf-dir=%s: an absolute path of Latin letters, digits and . _ - / is required, for example --conf-dir=/opt/awg\n' "${CLI_CONF_DIR-}" >&2
            return 1
        fi
        if [[ -n "$ptr" && "$d" != "$ptr" ]]; then
            printf 'The installation on this server is already in %s (recorded in %s). Run without --conf-dir.\n' "$ptr" "$f" >&2
            return 1
        fi
        if [[ -z "$ptr" && "$d" != "$_AWG_DEFAULT_DIR" ]]; then
            if _awg_dir_has_install "$_AWG_DEFAULT_DIR"; then
                printf 'This server already has an installation in %s. Another directory is possible only after removing it (sudo bash %s --uninstall).\n' "$_AWG_DEFAULT_DIR" "$0" >&2
                return 1
            fi
            if [[ "${UNINSTALL:-0}" -eq 1 ]]; then
                if ! _awg_dir_owned "$d"; then
                    printf '%s holds no AmneziaWG installation, nothing to remove.\n' "$d" >&2
                    return 1
                fi
            elif ! why=$(_awg_dir_check_new "$d"); then
                printf -- '--conf-dir=%s will not do: %s.\n' "$d" "$why" >&2
                return 1
            fi
        fi
        AWG_DIR="$d"
    else
        AWG_DIR="${ptr:-$_AWG_DEFAULT_DIR}"
    fi
    [[ "$AWG_DIR" == "$_AWG_DEFAULT_DIR" ]] || _AWG_DIR_CUSTOM=1
    return 0
}

# Paths inside the work directory (the same list as the assignments at the top).
_awg_dir_paths() {
    CONFIG_FILE="$AWG_DIR/awgsetup_cfg.init"
    STATE_FILE="$AWG_DIR/setup_state"
    BOOT_CRITICAL_SNAPSHOT_FILE="$AWG_DIR/boot-critical.pkgs"
    LOG_FILE="$AWG_DIR/install_amneziawg.log"
    KEYS_DIR="$AWG_DIR/keys"
    COMMON_SCRIPT_PATH="$AWG_DIR/awg_common.sh"
    MANAGE_SCRIPT_PATH="$AWG_DIR/manage_amneziawg.sh"
}

# A global lock for the whole run, for any directory: two installs on one
# server (into /root/awg and into a custom directory) do not run at once. Under
# it the pointer is checked again; for a custom directory also a marker in it,
# a check of /root/awg and the pointer write.
_awg_dir_claim() {
    local f="${AWG_DIR_POINTER:-/etc/amneziawg-installer.dir}" ptr="" tmp=""
    exec 8>"$AWG_GLOBAL_LOCK" || die "Cannot open $AWG_GLOBAL_LOCK"
    flock -n 8 || die "Another instance of the installer is running (lock $AWG_GLOBAL_LOCK). Wait for it to finish."
    ptr=$(_awg_dir_read_pointer) || die "$f is broken ($ptr)."
    if [[ "${_AWG_DIR_CUSTOM:-0}" -ne 1 ]]; then
        [[ -z "$ptr" ]] || die "The installation on this server is already in $ptr (recorded in $f), a second one in $AWG_DIR is not installed."
        return 0
    fi
    : >> "$AWG_DIR/.awg-installer" || die "Could not write the marker $AWG_DIR/.awg-installer"
    if [[ -n "$ptr" ]]; then
        [[ "$ptr" == "$AWG_DIR" ]] || die "The installation on this server is already in $ptr (recorded in $f), a second one in $AWG_DIR is not installed."
        return 0
    fi
    if _awg_dir_has_install "$_AWG_DEFAULT_DIR"; then
        die "This server already has an installation in $_AWG_DEFAULT_DIR, a second one in $AWG_DIR is not installed."
    fi
    tmp=$(mktemp "${f}.XXXXXX") || die "Could not create a temporary file next to $f"
    if ! { printf '%s\n' "$AWG_DIR" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$f"; }; then
        rm -f "$tmp"
        die "Could not write $f: without it a re-run after a reboot and manage will not find $AWG_DIR."
    fi
    log "Work directory $AWG_DIR recorded in $f."
}

# Removes the work directory on --uninstall. Something mounted inside, or a
# mount list that could not be read, stops it (rm -rf would wipe what is
# mounted). If the directory itself is a mount point, its contents are cleared.
# The pointer goes only once the directory is gone or empty. No log after the
# removal: log_msg would create the log directory again.
_awg_dir_remove() {
    local f="${AWG_DIR_POINTER:-/etc/amneziawg-installer.dir}" inner="" gone=0 mt=""
    if ! mt=$(findmnt -rn -o TARGET 2>/dev/null); then
        log_error "Could not read the list of mount points (findmnt). $AWG_DIR is not removed: something may be mounted inside. Check findmnt and run again: sudo bash $0 --uninstall"
        return 1
    fi
    inner=$(awk -v d="$AWG_DIR/" 'index($0, d) == 1' <<< "$mt")
    if [[ -n "$inner" ]]; then
        log_error "Mounted inside $AWG_DIR: ${inner//$'\n'/, }. The directory is not removed, so as not to wipe what is mounted. Unmount it and run again: sudo bash $0 --uninstall"
        return 1
    fi
    if mountpoint -q "$AWG_DIR" 2>/dev/null; then
        find "$AWG_DIR" -mindepth 1 -maxdepth 1 -exec rm -rf --one-file-system {} + 2>/dev/null
        [[ -z "$(ls -A "$AWG_DIR" 2>/dev/null)" ]] && gone=1
    else
        rm -rf --one-file-system "$AWG_DIR" 2>/dev/null
        [[ -e "$AWG_DIR" || -L "$AWG_DIR" ]] || gone=1
    fi
    if (( ! gone )); then
        log_error "$AWG_DIR was not removed completely. Fix the cause and run again: sudo bash $0 --uninstall (or remove the rest yourself: rm -rf $AWG_DIR)"
        return 1
    fi
    if [[ "${_AWG_DIR_CUSTOM:-0}" -eq 1 ]] && ! rm -f "$f"; then
        printf '%s\n' "Could not remove $f: remove it yourself (rm -f $f)." >&2
        return 1
    fi
    return 0
}

# Work directory (#268): --conf-dir, else the pointer of a non-default install,
# else /root/awg. Before any dispatch: the log, state and settings live in it.
if [[ "$HELP" -ne 1 ]]; then
    _awg_dir_resolve || exit 1
    _awg_dir_paths
fi

# _awg_i1_cli_check <value> : whether a --i1 value is acceptable (issue #196).
# 0 - yes; 1 - no, the reason on stdout.
# Only the tags BOTH implementations parse get through: <b 0xHEX>, <r N>,
# <rc N>, <rd N>, <t>. <c> is understood by the kernel module only, and
# amneziawg-go - the engine of Android, iOS, macOS and Windows - fails on it with
# "failed to parse I1": such an I1 would reach every client profile and not load
# on a phone. <d>, <ds>, <dz> are the other way round, the module rejects them.
# The ceiling of 1000 for <r>, <rc>, <rd> comes from the vendor docs. Tags go
# back to back, without spaces: a strict form is simpler than checking how each
# implementation would read a looser one, and there is no reason to write it
# otherwise. The patterns sit in variables: in a [[ =~ ]] regex \< would mean a
# word boundary, not an angle bracket.
_awg_i1_cli_check() {
    local v="${1-}" rest tag n total=0
    local re_b='^<b 0x([0-9a-fA-F]*)>(.*)$'
    local re_r='^<(r|rc|rd) ([0-9]+)>(.*)$'
    local re_t='^<t>(.*)$'
    local re_bad='^<(c|d|ds|dz)[ >]'
    if [[ -z "$v" ]]; then
        printf 'empty value (to drop I1 altogether use --no-cps)'
        return 1
    fi
    rest="$v"
    while [[ -n "$rest" ]]; do
        if [[ "$rest" =~ $re_b ]]; then
            n="${BASH_REMATCH[1]}"; rest="${BASH_REMATCH[2]}"
            if [[ -z "$n" ]] || (( ${#n} % 2 != 0 )); then
                printf 'the tag <b 0x%s> needs an even number of hex digits, at least two' "$n"
                return 1
            fi
            total=$(( total + ${#n} / 2 ))
        elif [[ "$rest" =~ $re_r ]]; then
            tag="${BASH_REMATCH[1]}"; n="${BASH_REMATCH[2]}"; rest="${BASH_REMATCH[3]}"
            if ! [[ "$n" =~ ^[1-9][0-9]{0,3}$ ]] || (( n > 1000 )); then
                printf 'the length in <%s %s> must be 1 to 1000, without leading zeros' "$tag" "$n"
                return 1
            fi
            total=$(( total + n ))
        elif [[ "$rest" =~ $re_t ]]; then
            rest="${BASH_REMATCH[1]}"
            total=$(( total + 4 ))
        elif [[ "$rest" =~ $re_bad ]]; then
            tag="${BASH_REMATCH[1]}"
            if [[ "$tag" == c ]]; then
                printf 'the <c> tag is kernel module only: amneziawg-go (Android, iOS, macOS, Windows) fails on it with "failed to parse I1", and the profile will not load on a phone'
            else
                printf 'the kernel module does not accept the <%s> tag (Invalid argument)' "$tag"
            fi
            return 1
        else
            printf 'cannot parse from "%s" on: only <b 0xHEX>, <r N>, <rc N>, <rd N> and <t> are allowed, back to back' "$rest"
            return 1
        fi
    done
    # The same ceiling as the CPS check in manage diagnose: oversized I1-I5 hang
    # reading the interface (upstream #228), and our generator emits at most 128
    # bytes, so a kilobyte is already clearly too much.
    if (( total > 1024 )); then
        printf 'the packet comes to %s bytes, and more than 1024 is not allowed: an oversized I1 hangs reading the interface state, and on a router that brings the device down' "$total"
        return 1
    fi
    return 0
}

# --i1 is checked right away, before any work: otherwise a bad value would only
# surface at step 6, after the system update and the reboots. With --help there is
# nothing to check: help ends the run anyway, and a bad value must not hide it.
if [[ "$CLI_I1_SET" -eq 1 && "$HELP" -ne 1 ]]; then
    if [[ "$CLI_NO_CPS" -eq 1 ]]; then
        printf '%s\n' "--i1 and --no-cps contradict each other: --i1 sets I1 and --no-cps removes it. Keep one of them." >&2
        exit 2
    fi
    if ! _i1_why=$(_awg_i1_cli_check "$CLI_I1"); then
        printf '%s\n' "Invalid --i1='$CLI_I1': ${_i1_why}." >&2
        exit 2
    fi
    unset _i1_why
fi

# ==============================================================================
# Logging functions
# ==============================================================================

log_msg() {
    local type="$1" msg="$2"
    local ts
    ts=$(date +'%F %T')
    local entry="[$ts] $type: $msg"
    local color_start="" color_end=""

    if [[ "$NO_COLOR" -eq 0 ]]; then
        color_end="\033[0m"
        case "$type" in
            INFO)  color_start="\033[0;32m" ;;
            WARN)  color_start="\033[0;33m" ;;
            ERROR) color_start="\033[1;31m" ;;
            DEBUG) color_start="\033[0;36m" ;;
            *)     color_start=""; color_end="" ;;
        esac
    fi

    if ! mkdir -p "$(dirname "$LOG_FILE")" || ! echo "$entry" >> "$LOG_FILE"; then
        echo "[$ts] ERROR: Log write error $LOG_FILE" >&2
    fi

    if [[ "$type" == "ERROR" || "$type" == "WARN" ]]; then
        printf "${color_start}%s${color_end}\n" "$entry" >&2
    elif [[ "$type" == "DEBUG" && "$VERBOSE" -eq 1 ]]; then
        printf "${color_start}%s${color_end}\n" "$entry" >&2
    elif [[ "$type" == "INFO" ]]; then
        printf "${color_start}%s${color_end}\n" "$entry"
    elif [[ "$type" != "DEBUG" ]]; then
        printf "${color_start}%s${color_end}\n" "$entry"
    fi
}

log()       { log_msg "INFO" "$1"; }
log_warn()  { log_msg "WARN" "$1"; if [[ "${_AWG_TODO:-0}" == 1 ]]; then _awg_todo_add "$1"; fi; }
log_error() { log_msg "ERROR" "$1"; }
log_debug() { if [[ "$VERBOSE" -eq 1 ]]; then log_msg "DEBUG" "$1"; fi; }
die()       { log_error "CRITICAL ERROR: $1"; log_error "Installation aborted. Log: $LOG_FILE"; exit 1; }
# An action left for the user (D#224): such a warning is called as
# `_AWG_TODO=1 log_warn "..."` and, besides the output, goes into the "Left to
# do by hand" block at the end of the install. The list lives in a file because
# the install runs in three processes across two reboots. Only the main install
# path (initialize_setup) sets the file; --uninstall, --repair-module and
# --ipopts-guard leave it alone, and manage simply does not read the mark.
# For a reissue the mark is `_AWG_TODO=${_AWG_HAS_CLIENTS:-0}`: it is needed only
# when clients are already out, and when a new install resumes after a reboot
# the settings file exists but there are no clients yet.
_awg_todo_add() {
    [[ -n "${AWG_TODO_FILE:-}" ]] || return 0
    printf '%s\n' "$1" >> "$AWG_TODO_FILE" 2>/dev/null || true
}
# Prints the collected list as one block, without repeats (step 0 runs in every
# install process and repeats its warnings).
_awg_todo_report() {
    [[ -n "${AWG_TODO_FILE:-}" && -s "$AWG_TODO_FILE" ]] || return 0
    local n=0 line
    log_warn "LEFT TO DO BY HAND (details in the warnings above and in $LOG_FILE):"
    while IFS= read -r line; do
        n=$((n + 1))
        log_warn "  $n. $line"
    done < <(awk 'NF && !seen[$0]++' "$AWG_TODO_FILE")
    log " "
}

# CVE-2026-109518 (apt, 4 nov 2026): an attacker on the HTTP path between apt
# and the mirror can get an unsigned package installed as root, but only when
# apt RETRIES a package download (Acquire::Retries above 0, 3 by default).
# A fixed apt is out, yet provider images keep the old one for a long time, and
# that is the apt that downloads the packages: cleanup_system, the step 1
# upgrade and, on a run resumed after a reboot, steps 2-7 (module, UFW,
# fail2ban). So for the length of EVERY run retries are switched off by a file
# in apt.conf.d, and the file is removed on exit (_install_cleanup). The price:
# apt will not retry a download by itself on a network glitch: the installer
# retries the step 1 upgrade, a required package stops the install, and running
# it again resumes at the same step. If a run is killed (SIGKILL, a power loss),
# the file stays until the next run that reaches the steps, or --uninstall, and
# does nothing but forbid retries; a run stopped by the "already installed"
# guard warns about it.
# --soft (for --uninstall): when the file cannot be written, warn and return 1
# instead of die, and skip the apt-config check: removing packages downloads
# nothing, and cutting the uninstall short halfway is worse than removing
# without the ban.
_apt_noretry_enable() {
    local tmp="${APT_NORETRY_CONF}.tmp.$$" eff="" err="" rc=0 soft=0
    [[ "${1:-}" == "--soft" ]] && soft=1
    # A killed run's temporary file: apt would complain about it on every
    # command. A second installer instance never gets here - the flock in
    # initialize_setup stops it.
    rm -f "$APT_NORETRY_CONF".tmp.* 2>/dev/null || true
    # The flag goes before mv: a signal between mv and the flag would otherwise
    # leave the file behind for good.
    _apt_noretry_set=1
    if ! err=$( { printf '%s\n' \
            '// amneziawg-installer: temporary, for the length of the install (CVE-2026-109518).' \
            '// The installer removes this file on exit.' \
            'Acquire::Retries "0";' > "$tmp" \
            && mv -f "$tmp" "$APT_NORETRY_CONF"; } 2>&1 ); then
        rm -f "$tmp" 2>/dev/null
        if [[ "$soft" -eq 1 ]]; then
            log_warn "Could not write $APT_NORETRY_CONF (the apt retry ban against CVE-2026-109518): ${err:-no reason given}. The uninstall goes on without it."
            return 1
        fi
        die "Could not write $APT_NORETRY_CONF (the apt retry ban against CVE-2026-109518): ${err:-no reason given}"
    fi
    [[ "$soft" -eq 1 ]] && return 0
    # Retries can come back from /etc/apt/apt.conf (apt reads it after
    # apt.conf.d), a file named after this one, or APT_CONFIG with its own
    # parts directory. Say so, but do not stop.
    if command -v apt-config >/dev/null 2>&1; then
        # stderr apart: apt notices (N: Ignoring file ...) must not land in the value.
        eff=$(apt-config shell R Acquire::Retries 2>/dev/null) || rc=$?
        if [[ "$rc" -ne 0 ]]; then
            err=$(apt-config shell R Acquire::Retries 2>&1 >/dev/null | tail -n 3)
            log_warn "Could not read the apt configuration (apt-config, code $rc): ${err:-no output}. Whether the retry ban (CVE-2026-109518) is in effect is unknown."
        elif [[ "$eff" != "R='0'" ]]; then
            log_warn "apt still retries downloads (Acquire::Retries: ${eff:-not set}): another apt setting overrides $APT_NORETRY_CONF. The CVE-2026-109518 protection is not in effect; remove that setting or first upgrade apt without retries: apt-get -o Acquire::Retries=0 update && apt-get -o Acquire::Retries=0 install --only-upgrade apt"
        fi
    else
        log_warn "apt-config not found: cannot confirm that the apt retry ban (CVE-2026-109518) is in effect."
    fi
}

_apt_noretry_disable() {
    [[ "$_apt_noretry_set" -eq 1 ]] || return 0
    rm -f "$APT_NORETRY_CONF" 2>/dev/null || true
    if [[ -e "$APT_NORETRY_CONF" ]]; then
        log_warn "Could not delete $APT_NORETRY_CONF: apt stays without download retries. Delete it by hand: rm -f $APT_NORETRY_CONF"
        return 0
    fi
    _apt_noretry_set=0
}

# ==============================================================================
# apt-get update wrapper that tolerates 404s only for source packages (deb-src).
# INLINE: needed in steps 1-2 before awg_common.sh is downloaded (Step 5).
# Some mirrors (Hetzner, AWS) do not serve source packages, but the default
# ubuntu.sources contains 'Types: deb deb-src'. We do not need source packages
# (kernel module is built via DKMS using binary headers), so such 404s are safe
# to ignore. Returns 0 if update succeeded OR if all errors are on source markers.
# Any other error (GPG, binary-package network, silent crash / OOM / SIGKILL) → non-zero.
# ==============================================================================
apt_update_tolerant() {
    # --ppa-amnezia-tolerant: also ignore errors from the Amnezia PPA. Used
    # in step 2 — apt_wait_for_ppa_package below already retries for the
    # ppa.launchpadcontent.net outage scenario (issue #68). Without this
    # flag we must fail fast on any non-source error, otherwise the script
    # would continue installing on a stale apt-cache (PR #69 review finding).
    local ppa_tolerant=0
    if [[ "${1:-}" == "--ppa-amnezia-tolerant" ]]; then
        ppa_tolerant=1
        shift
    fi

    local err_output rc non_src_errors raw_had_non_src_errors=0
    err_output=$(LANG=C LC_ALL=C apt-get update -y 2>&1)
    rc=$?
    echo "$err_output"

    if [[ $rc -eq 0 ]]; then
        return 0
    fi

    # Filter error lines. Ignore:
    #   1. Lines about source packages (deb-src / /source/ / Sources)
    #   2. Generic 'Some index files failed to download' — symptom, not cause
    # Additionally exclude known informational W: lines that are never the
    # CAUSE of rc!=0 but used to survive the filters and turn a tolerable
    # failure (e.g. deb-src 404 with duplicated sources) into a false fatal:
    #   - "Target ... is configured multiple times" (duplicate sources entries)
    #   - "... stored in legacy trusted.gpg keyring" (old key format)
    non_src_errors=$(printf '%s\n' "$err_output" \
        | grep -E '^(E:|Err:|W:)' \
        | grep -vE '(deb-src|/source/|Sources([^[:alpha:]]|$))' \
        | grep -vE 'Some index files failed to download' \
        | grep -vE '^W: (Target .* is configured multiple times|.* stored in legacy trusted\.gpg)' || true)

    # Remember pre-PPA-filter state — we need to distinguish "real APT errors,
    # but all on Amnezia PPA" (tolerant OK) from "no classifiable errors at all"
    # (OOM / silent crash — NOT tolerant even if the output happens to mention
    # a PPA URL elsewhere).
    [[ -n "$non_src_errors" ]] && raw_had_non_src_errors=1

    # Optional (step 2): drop errors that are only on the Amnezia PPA — they
    # will be re-checked via apt_wait_for_ppa_package against apt-cache (issue #68).
    if [[ $ppa_tolerant -eq 1 && -n "$non_src_errors" ]]; then
        non_src_errors=$(printf '%s\n' "$non_src_errors" \
            | grep -vE 'ppa\.launchpadcontent\.net.*amnezia' || true)
    fi

    if [[ -z "$non_src_errors" ]]; then
        # Edge case: rc != 0 but no classifiable E:/Err:/W: lines found
        # (OOM-killer SIGKILL, silent crash, unknown apt output format).
        # Ignore ONLY if the output actually contains source-markers, or if
        # ppa-tolerant + there were real APT lines and all of them were on the
        # Amnezia PPA.
        if printf '%s\n' "$err_output" | grep -qE '(deb-src|/source/|Sources([^[:alpha:]]|$))'; then
            log_warn "apt update: source packages unavailable in mirror (expected, ignored)"
            return 0
        fi
        if [[ $ppa_tolerant -eq 1 && $raw_had_non_src_errors -eq 1 ]] \
            && printf '%s\n' "$err_output" | grep -qE 'ppa\.launchpadcontent\.net.*amnezia'; then
            log_warn "apt update: errors only on Amnezia PPA (issue #68), continuing with retry."
            return 0
        fi
        log_error "apt update exited with rc=$rc without any classifiable APT lines — possible silent crash / OOM / SIGKILL"
        return "$rc"
    fi

    log_error "apt update failed with non-source errors:"
    printf '%s\n' "$non_src_errors" | while IFS= read -r line; do
        log_error "  $line"
    done
    return "$rc"
}

# ==============================================================================
# apt_wait_for_ppa_package <package> [max_attempts] [initial_delay_seconds]
#   Waits until the given package becomes visible in apt-cache, with
#   exponential backoff between attempts. Needed in step 2 after the
#   Amnezia PPA is added: ppa.launchpadcontent.net sometimes briefly
#   goes down (issue #68), and without retries the first cold install
#   fails even though the PPA is back a minute later.
#
#   IMPORTANT: this checks apt-cache show, not the rc of apt-get update.
#   apt-get update returns 0 tolerantly even when an InRelease file did
#   not download — so a plain rc-based retry does not catch a PPA outage.
#   Package visibility in apt-cache is the only reliable signal that
#   the PPA actually got indexed.
#
#   With the defaults (3 attempts × initial=30s) the timeline is:
#   attempt 1 → sleep 30s → apt update + attempt 2 → sleep 60s →
#   apt update + attempt 3 (last). After the third fail we return 1.
#   Total wait between attempts is about 1.5 minutes.
#
#   The 1800s delay cap guards against arithmetic overflow if the helper
#   is ever called with a very large max.
# ==============================================================================
apt_wait_for_ppa_package() {
    local pkg="$1" max="${2:-3}" delay="${3:-30}" attempt
    for ((attempt = 1; attempt <= max; attempt++)); do
        if apt-cache show "$pkg" >/dev/null 2>&1; then
            return 0
        fi
        if (( attempt == max )); then
            return 1
        fi
        log_warn "Package '${pkg}' did not appear in apt-cache (attempt ${attempt}/${max}, PPA still unavailable), retrying in ${delay}s..."
        sleep "$delay"
        apt_update_tolerant >/dev/null 2>&1 || true
        delay=$(( delay * 2 > 1800 ? 1800 : delay * 2 ))
    done
    return 1
}

# _ppa_dns_verdict : why the PPA package is not visible. Before blaming
# Launchpad, check whether the server resolves names at all: with broken DNS apt
# reaches no source, not just the PPA (I#299). Prints "dns-all <mirror>" (neither
# the PPA name nor the main mirror resolves), "dns-ppa <mirror>" (only the PPA
# name fails) or nothing: names resolve or the answer would be unreliable (an
# apt proxy, a slow DNS, a failed check), and a Launchpad outage remains the guess.
_ppa_dns_verdict() {
    local mirror=archive.ubuntu.com dump
    [[ "${OS_ID:-ubuntu}" == debian ]] && mirror=deb.debian.org
    # Through a proxy apt does without the server's own DNS, so a DNS verdict
    # would explain nothing. DIRECT and false set no proxy. The apt-config
    # output goes through one awk, not a grep pipeline: under pipefail an early
    # grep -q exit could flip the result via SIGPIPE.
    [[ -n "${http_proxy:-}${https_proxy:-}${HTTP_PROXY:-}${HTTPS_PROXY:-}" ]] && return 0
    dump="$(apt-config dump 2>/dev/null)"
    awk '{ l = tolower($0) }
         l ~ /^acquire::https?::proxy(-?auto-?detect)?(::[^ ]+)? "/ && l !~ / "(direct|false)?";$/ { f = 1 }
         END { exit !f }' <<<"$dump" && return 0
    # A verdict only on exit 2 (name not found, also when no DNS server
    # answers). 124 means DNS gave no answer even in 60 s; other codes mean
    # the check itself failed. In those cases the old explanation stays. Both
    # names are asked at once, so the check takes a minute at most. ahosts, not
    # hosts: hosts asks IPv6 and IPv4 in turn and waits twice as long. No
    # trailing dot on the name: with it /etc/hosts is not read, while apt reads it.
    # Measured with ahosts on Ubuntu 24.04 (22 oct 2026), silent servers in
    # resolv.conf: 1 - 10 s, 2 - 20 s, 3 - 28 s; a search line doubles that
    # (3 + search - 56 s); a silent upstream behind systemd-resolved - 20 s;
    # connection refused - milliseconds.
    local p_pid m_pid p_rc m_rc
    timeout 60 getent ahosts ppa.launchpadcontent.net >/dev/null 2>&1 & p_pid=$!
    timeout 60 getent ahosts "$mirror" >/dev/null 2>&1 & m_pid=$!
    wait "$p_pid"; p_rc=$?
    wait "$m_pid"; m_rc=$?
    [[ "$p_rc" -eq 2 ]] || return 0
    case "$m_rc" in
        0) echo "dns-ppa $mirror" ;;
        2) echo "dns-all $mirror" ;;
    esac
    return 0
}

# ==============================================================================
# Help
# ==============================================================================

show_help() {
    cat << 'EOF'
Usage: sudo bash install_amneziawg_en.sh [OPTIONS]
Script for installation and configuration of AmneziaWG (generation 3.1 by default; 2.0 by flag or automatically where the installer does not set up 3.1) on Ubuntu (24.04 / 26.04) and Debian (12 / 13).

Options:
  -h, --help            Show this help and exit
  --uninstall           Uninstall AmneziaWG and all its configurations
  --diagnostic          Generate diagnostic report and exit
  --repair-module       Repair the kernel module on an installed server (kernel
                        7.0.0-38 and later, packages left unconfigured by apt);
                        combines only with --verbose, --no-color and --conf-dir
  --ipopts-guard        Protection against CVE-2026-98432 on an installed server:
                        a rule that drops TCP packets with IP options and a unit
                        that sets it at boot. Leaves the VPN alone;
                        combines only with --verbose, --no-color and --conf-dir
  -v, --verbose         Verbose output for debugging (including DEBUG)
  --no-color            Disable colored terminal output
  --port=NUMBER         Set UDP port (1-65535) non-interactively
  --ssh-port=PORT       SSH port for the UFW rule (auto-detected by default;
                        comma-separated list). Use if SSH runs on a non-standard
                        port and auto-detection is unavailable
  --subnet=SUBNET       Tunnel subnet, CIDR /16-/30 (e.g. 10.9.0.0/16) non-interactively
  --allow-ipv6          Keep IPv6 enabled non-interactively
  --disallow-ipv6       Disable IPv6 non-interactively (except Debian with IPv6 in ifupdown)
  --allow-ipv6-tunnel   Enable dual-stack IPv6 inside the tunnel (ULA, opt-in)
  --route-all           'All traffic' mode (0.0.0.0/0) - chosen by default
  --route-amnezia       'Amnezia' mode - public IPv4 into the tunnel, private networks outside
  --client-ipv6-direct  With --route-amnezia: the device's IPv6 goes directly, around
                        the VPN (IPv4 through the tunnel, the LAN stays reachable)
  --route-custom=NETS   'Custom' mode: only the listed networks go into the tunnel
  --isolation=on|off    Isolate VPN clients from each other (default on).
                        off: the tunnel subnet is added to client AllowedIPs
  --endpoint=ADDR       External server endpoint: FQDN, IPv4 or [IPv6] (NAT)
  --exit-ip=IPv4        A second server address that client traffic leaves to the
                        internet from (clients still connect to --endpoint);
                        the address has to be on an interface, off removes it
  --server-name=NAME    Server name shown in the Amnezia app on vpn:// import
                        (default 'AWG Server'; no quotes or control characters)
  --clients-subdir      Client files (.conf, .png, .vpnuri) go to /root/awg/clients
                        instead of /root/awg itself. New installs only
  --conf-dir=PATH       Work directory instead of /root/awg (for example /opt/awg):
                        settings, keys, clients, scripts and logs. New installs only.
                        The path is recorded in /etc/amneziawg-installer.dir, so a
                        re-run, --uninstall and manage find the directory on their own
  --mobile              Mobile setup in one flag: --preset=mobile + port 443/udp
                        (mobile carriers often kill non-standard UDP ports).
                        An explicit --port=N wins over port 443
  --protocol=2.0|3.1    Protocol generation for a new install or for one that
                        started but has not reached step 6 (default 3.1).
                        Without the flag, where the installer does not set up 3.1
                        (kernel older than 6.7, an architecture other than x86_64
                        and arm64, 32-bit ARM included, a second-line kernel module
                        or a failed module check), 2.0 is installed with an explanation; if the
                        module does not accept the 2.0 set either, the install
                        stops. If the awg tools are older than a third-line
                        module, the install stops and asks to upgrade them.
                        --protocol=2.0 is needed if the clients are routers on
                        stock firmware, stable Hiddify or apps that are not updated.
                        An explicit --protocol=3.1 on an unsuitable machine ends
                        the install and names the reason. On an already
                        configured server a flag naming a DIFFERENT generation
                        ends the install: the generation of a running install
                        changes only by reinstalling and reissuing every client
                        profile.
                        The spaced form is accepted too: --protocol 2.0
  -y, --yes             Auto-confirm (reboots, UFW, etc.)
  --no-reboot           Do not reboot the server by itself: save the step and
                        exit with code 75 (usually together with --yes). Ansible
                        or Puppet reboots, then runs the installer again with
                        the same parameters
  -f, --force           Force reinstall on top of an already-running AmneziaWG
                        (by default a run on a configured server aborts;
                        ENV: AWG_FORCE_REINSTALL=1 is equivalent to the flag)
  --no-tweaks           Skip the system cleanup, the optimization and the hardening
                        (UFW, Fail2Ban); the minimal forwarding sysctl is always applied
  --keep-packages       Do not remove system packages (snapd and others), but keep
                        the firewall, Fail2Ban and the optimization. Removing snapd
                        takes installed snaps and their data in /var/snap with it
  --preset=TYPE         Obfuscation parameter preset: default, mobile
                        mobile: Jc=3, narrow Jmax — for mobile carriers (Tele2, Yota, Megafon)
  --jc=N               Set Jc manually (0-122, overrides preset; 0 turns junk packets off)
  --jmin=N             Set Jmin manually (0-1280, overrides preset)
  --jmax=N             Set Jmax manually (0-1280, overrides preset, must be >= Jmin)
  --no-cps              Disable CPS (the I1 parameter) - needed if the desktop
                        AmneziaVPN on macOS hangs on connect (issue #159)
  --i1='<b 0x...>'      Set I1 (the concealment packet) to your own value. Tags:
                        <b 0xHEX>, <r N>, <rc N>, <rd N>, <t> (N from 1 to 1000,
                        the whole packet at most 1024 bytes).
                        The value is pinned: a reinstall keeps it, --no-cps or an
                        explicit --preset/--mobile/--jc/--jmin/--jmax drops it
  --no-psk              Create clients without a PresharedKey: both the installer's
                        clients and new manage add clients (by default each one gets
                        its own PSK; manage add --psk brings it back for one client)
  --no-prebuilt        On ARM, do not install the prebuilt module package from
                        the arm-packages release; build the module with DKMS

Examples:
  sudo bash install_amneziawg_en.sh                             # Interactive installation
  sudo bash install_amneziawg_en.sh --port=51820 --route-all    # Non-interactive
  sudo bash install_amneziawg_en.sh --yes                       # Fully automated
  sudo bash install_amneziawg_en.sh --preset=mobile --yes       # Optimized for mobile networks
  sudo bash install_amneziawg_en.sh --uninstall                 # Uninstall
  sudo bash install_amneziawg_en.sh --diagnostic                # Diagnostics

Repository: https://github.com/bivlked/amneziawg-installer
EOF
    # Explicit --help exits 0; an unknown argument exits 1 (false success in CI).
    exit "${HELP_EXIT_RC:-0}"
}

# ==============================================================================
# Utilities and validation
# ==============================================================================

update_state() {
    local next_step=$1
    mkdir -p "$(dirname "$STATE_FILE")"
    # Atomic write: tmp-file + flock + mv. Protects against a truncated
    # state file if the process is killed / power-lost between write and close.
    (
        flock -x 200
        local tmp="${STATE_FILE}.tmp.$BASHPID"
        if printf '%s\n' "$next_step" > "$tmp" && mv -f "$tmp" "$STATE_FILE"; then
            exit 0
        fi
        rm -f "$tmp" 2>/dev/null
        exit 1
    ) 200>"${STATE_FILE}.lock" || die "Failed to write state"
    log "State: next step - $next_step"
}

request_reboot() {
    local next_step=$1
    update_state "$next_step"

    # Capture boot_id before the 1→2 reboot gate. On step 2 entry we
    # compare it with the current boot_id — if they match, the user did
    # not reboot, which means the step 1 upgrade may have staged a kernel on
    # disk but the running kernel is still the old one. DKMS would build
    # the module against the old kernel and modprobe would fail after
    # the next reboot. Fail fast instead.
    if [[ "$next_step" == "2" ]] && [[ -r /proc/sys/kernel/random/boot_id ]]; then
        if cat /proc/sys/kernel/random/boot_id 2>/dev/null > "$AWG_DIR/.boot_id_before_step2"; then
            log_debug "boot_id captured before reboot"
        else
            rm -f "$AWG_DIR/.boot_id_before_step2" 2>/dev/null
            log_warn "Could not save boot_id to $AWG_DIR/.boot_id_before_step2: at step 2 the installer cannot check that the server was rebooted."
        fi
    fi

    echo "" >> "$LOG_FILE"
    log_warn "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    log_warn "!!! SYSTEM REBOOT REQUIRED                                !!!"
    log_warn "!!! After reboot, run the script again:                   !!!"
    log_warn "!!! sudo bash $0 [with the same parameters, if any]      !!!"
    log_warn "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "" >> "$LOG_FILE"
    # --no-reboot (#427): the automation system reboots. Code 75 (EX_TEMPFAIL)
    # tells "reboot and run again" from the end of the install (0) and from a failure
    # (any other code: 1, or 2 for bad parameters).
    if [[ "${NO_REBOOT:-0}" -eq 1 ]]; then
        log "Reboot skipped (--no-reboot). Reboot the server and run the script again with the same parameters, the install continues from step ${next_step}. Exit code 75."
        exit 75
    fi
    local confirm="y"
    if [[ "$AUTO_YES" -eq 0 ]]; then
        read -rp "Reboot now? [y/N]: " confirm < /dev/tty
    else
        log "Auto-confirming reboot (--yes)."
    fi
    if [[ "$confirm" =~ ^[[:space:]]*[Yy]([Ee][Ss])?[[:space:]]*$ ]]; then
        log "Reboot initiated..."
        sleep 5
        if ! reboot; then die "Reboot command failed."; fi
        exit 1
    else
        log "Reboot cancelled. Reboot manually and run the script again."
        exit 1
    fi
}

# Early container detection (LXC/OpenVZ/Docker/WSL) - 4pda case: on a
# container VDS the install used to reach step 3 and die with a raw
# 'modprobe: FATAL: Module amneziawg not found' with no explanation. AmneziaWG
# installs a kernel module via DKMS, and containers share the host kernel and
# cannot load their own modules - it is more honest to stop right away.
# systemd-detect-virt exists on all supported Ubuntu/Debian; if it is somehow
# missing, the check is skipped (soft degradation, the install is not blocked).
check_container() {
    command -v systemd-detect-virt &>/dev/null || return 0
    local virt
    virt=$(systemd-detect-virt --container 2>/dev/null) || true
    [[ -z "$virt" || "$virt" == "none" ]] && return 0
    log_error "Container detected: ${virt}."
    log_error "AmneziaWG requires loading a kernel module (DKMS), and containers (LXC/OpenVZ/Docker/WSL) share the host kernel and cannot load their own modules."
    die "Use a full VPS (KVM/QEMU) or bare-metal. The container option is userspace amneziawg-go: ADVANCED.en.md, section 'LXC / Docker via amneziawg-go'."
}

check_os_version() {
    log "Checking OS..."

    # Detection via /etc/os-release (universal for Ubuntu and Debian)
    OS_ID=""
    OS_VERSION=""
    OS_CODENAME=""
    if [[ -f /etc/os-release ]]; then
        # shellcheck source=/dev/null
        source /etc/os-release
        OS_ID="$ID"
        OS_VERSION="$VERSION_ID"
        OS_CODENAME="$VERSION_CODENAME"
    elif command -v lsb_release &>/dev/null; then
        OS_ID=$(lsb_release -si | tr '[:upper:]' '[:lower:]')
        OS_VERSION=$(lsb_release -sr)
        OS_CODENAME=$(lsb_release -sc)
    else
        log_warn "Cannot detect OS (/etc/os-release and lsb_release not found)."
        return 0
    fi
    export OS_ID OS_VERSION OS_CODENAME

    # Supported OS
    local supported=0
    case "$OS_ID" in
        ubuntu)
            if [[ "$OS_VERSION" == "24.04" || "$OS_VERSION" == "26.04" ]]; then
                supported=1
            fi
            ;;
        debian)
            if [[ "$OS_VERSION" == "12" || "$OS_VERSION" == "13" ]]; then
                supported=1
            fi
            ;;
    esac

    if [[ "$supported" -eq 1 ]]; then
        log "OS: ${OS_ID^} $OS_VERSION ($OS_CODENAME) — supported"
    else
        log_warn "Detected $OS_ID $OS_VERSION ($OS_CODENAME). Script tested on Ubuntu 24.04/26.04 and Debian 12/13."
        log_warn "For a server, pick a supported release: Ubuntu 24.04 LTS, 26.04 LTS or Debian 13."
        if [[ "$AUTO_YES" -eq 0 ]]; then
            read -rp "Continue? [y/N]: " confirm < /dev/tty
            if ! [[ "$confirm" =~ ^[[:space:]]*[Yy]([Ee][Ss])?[[:space:]]*$ ]]; then die "Cancelled."; fi
        else
            log "Continuing on $OS_ID $OS_VERSION (--yes)."
        fi
    fi
}

check_kernel_version() {
    # The AmneziaWG module (of either generation) is built via DKMS against the host kernel. On
    # kernels older than 5.15 (Ubuntu < 22.04, e.g. 5.4 on 20.04) the build
    # usually fails at step 2 with an opaque package-failure. Warn EXPLICITLY and
    # early, before updates and reboots (issue #163). Not a die: on some older
    # kernels the module still builds (HWE and such), so WARN + confirm.
    local kver kmaj kmin
    kver=$(uname -r)
    if [[ "$kver" =~ ^([0-9]+)\.([0-9]+) ]]; then
        kmaj=${BASH_REMATCH[1]}; kmin=${BASH_REMATCH[2]}
    else
        log_warn "Could not parse the kernel version ('$kver') - skipping the minimum-version check."
        return 0
    fi
    if (( kmaj < 5 || (kmaj == 5 && kmin < 15) )); then
        log_warn "Kernel $kver is older than 5.15 - usually too old to build the AmneziaWG module."
        log_warn "The DKMS module build on such a kernel most often fails. Reinstall the VPS on Ubuntu 24.04 LTS or Debian 13. The script also runs on Ubuntu 26.04 and Debian 12, but Debian 12 is past regular support, so do not pick it for a new server."
        if [[ "$AUTO_YES" -eq 0 ]]; then
            read -rp "Continue anyway? [y/N]: " confirm < /dev/tty
            if ! [[ "$confirm" =~ ^[[:space:]]*[Yy]([Ee][Ss])?[[:space:]]*$ ]]; then die "Cancelled: kernel $kver is too old to build the AmneziaWG module."; fi
        else
            log "Continuing on kernel $kver (--yes)."
        fi
    else
        log "Kernel $kver (5.15 or newer, the minimum to build the AmneziaWG module)."
    fi
}

# shellcheck disable=SC2120  # called both with an argument (from awg31_environment_blocker) and without (uses uname -r); bats passes versions
_kernel_supports_awg3() {
    # Returns 0 if the kernel version is >= 6.7 - there we take the module from the
    # PPA as is. Returns 1 if the kernel is older than 6.7 - there the profile is 2.0
    # and the module is built from the pinned tag (_install_pinned_awg2_module).
    # ⚠️ The name is historical, do not read it literally. The 6.7 threshold comes
    # from 30-31 jul 2026: the 3.0 code called nla_put_uint, absent before mainline
    # v6.7, and on 6.1 (Debian 12) the build died with 'implicit declaration of
    # nla_put_uint'. Upstream fixed that on 31 jul (v3.0.20260731-04), and the
    # third-line module DOES build on 6.1 now. The threshold is kept deliberately:
    # the 3.x profile has had the least mileage on old kernels, and the PPA module
    # there would change with every vendor build, while the pinned tag (3.1 with the
    # #233 fix since v6.3.5, the 2.0 tag before it) is checked against an immutable
    # commit. Drop the threshold after validating the 3.1 profile on old kernels,
    # not because the build passes again.
    # Arg $1: kernel release (default uname -r). An unparseable version is treated
    # as "NOT supported" -> the pinned path with the 2.0 profile (the conservative
    # choice: it never breaks connectivity, it only withholds 3.1 features).
    # Pure function with no external deps (bats: extracted via sed-range + source).
    local kver="${1:-$(uname -r)}" kmaj kmin
    local min_maj=6 min_min=7
    if [[ "$kver" =~ ^([0-9]+)\.([0-9]+) ]]; then
        kmaj=${BASH_REMATCH[1]}; kmin=${BASH_REMATCH[2]}
    else
        return 1
    fi
    if (( kmaj > min_maj || (kmaj == min_maj && kmin >= min_min) )); then
        return 0
    fi
    return 1
}

# -- Environment gate for the AmneziaWG 3.1 profile ---------------------------
# The gate has TWO stages, and that is a requirement of the plan rather than an
# elaboration: the refusal has to be explained BEFORE the first package is
# installed, while what actually landed on the machine can only be established
# AFTER it.
#   pre  - step 0, before any change to the system: architecture and kernel;
#   post - step 3, after the module and the tools are installed: tools capability.
#
# Both stages live HERE and not in awg_common.sh, even though the specification
# files the function under the library. The reason is the same one that makes
# the installer carry its own safe_load_config(): awg_common.sh is downloaded at
# step 5, while the gate has to answer at steps 0 and 3, when it is not on the
# server yet.
#
# The reason code exists so that a refusal tells the operator what exactly is
# wrong on their machine. A single "3.1 is unavailable" would send the owner of
# a Debian 12 box and the owner of an ARM box into the same dead end, even
# though their ways out are different.

# _awg31_host_arch : package architecture, falling back to uname -m.
_awg31_host_arch() {
    local a=""
    a=$(dpkg --print-architecture 2>/dev/null) || a=""
    [[ -z "$a" ]] && a=$(uname -m 2>/dev/null)
    printf '%s' "$a"
}

# awg31_tools_support : do the INSTALLED awg tools understand 3.1 parameters?
# Returns 0 when they do, 1 when they do not, are missing, or answer implausibly.
#
# CAPABILITY is probed, not the version, and that is not pedantry. The PPA
# package amneziawg-tools carries the version string 1.0.20210914 plus a build
# suffix: that is wireguard-tools heritage, and 3.1 support is not visible in it
# at all. Measured 7 sep 2026: the PPA builds the tools from commit ee0f0a9,
# that is from tag v3.1.20260812 ("feat: add awg 3.1 params"), while the package
# version stays 1.0.20210914-0~202608130144. A version gate would have blocked
# an environment that is in fact ready, and a build-date gate even more so.
# The version must not come back as a FALLBACK signal either ("accept it also
# when --version advertises 3.1"): a version claim is not confirmed by the
# usage, and that kind of mistake errs in the dangerous direction - it would
# hand a 3.1 profile to tools that cannot parse it.
#
# The probe: `awg set` with fewer than three arguments prints the FULL usage
# with the list of supported parameters and returns 1 without opening a device
# (upstream src/set.c: the argc < 3 branch sits BEFORE config_read_cmd, and the
# dispatcher in wg.c calls function(argc - 1, argv + 1), so `awg set` arrives
# with argc = 1). The presence of `header-protection-key` in that output is what
# says the tools know the third line.
#
# The status must be EXACTLY 1; "any non-zero" will not do. The codes 124
# (timeout fired), 125 (timeout itself failed) and 137 (KILL) are non-zero too,
# so under an "rc != 0" check a wrapper that printed the usage with the key and
# then hung would be counted as supporting - precisely the case the timeout is
# there for. Measured by an external review on 7 sep 2026.
# Erring towards refusal is the safe direction here: the price of a false "not
# supported" is an installation that stays on 2.0, and 2.0 works everywhere.
awg31_tools_support() {
    local usage="" rc=0
    command -v awg >/dev/null 2>&1 || return 1
    # 🔴 -k IS REQUIRED, not decoration. Without it timeout sends TERM and
    # WAITS: a wrapper that ignores the signal is not bounded at all, and
    # step 3 hangs forever without printing a thing. The verdict would stay
    # correct (124 is not 1, so tools_old), but an unattended install would
    # stall. Found by review of this pull request.
    # </dev/null for the same reason every read in this project uses
    # /dev/tty: the probe must not eat the rest of a script fed through a
    # pipe.
    usage=$(timeout -k 1 5 awg set </dev/null 2>&1); rc=$?
    (( rc == 1 )) || return 1
    # 🔴 BOTH names, not one. The probe sends the header protection key and the
    # padding range in a single command. A tools build that knows only the first
    # would pass this gate and then run into the probe, whose text talks about
    # permissions and netlink - while the cure is a tools upgrade, for which
    # tools_old already carries the right advice. Measured 19 sep 2026: the
    # usage of real 3.1 tools (ee0f0a9, tag v3.1.20260812) prints both names
    # next to each other, so this does not turn away a healthy build.
    [[ "$usage" == *header-protection-key* && "$usage" == *content-padding-addition* ]]
}

# awg31_module_support : does the LOADED module understand the third-line
# parameters. Returns 0 - it does; 1 - second line; 2 - could not check.
#
# 🔴 The line cannot be derived from the module version string: a measurement on
# 30 aug 2026 saw the same 3.1.20260812 string on two different builds. So the
# CAPABILITY is probed, the way the tools are: a header protection key and a
# padding range are set on a temporary interface and read back. A match means a
# third-line module.
#
# 🔴 The key and the padding go in ONE command together with S1..S4: with a key
# set the module requires S1..S4 of at least 12, a fresh interface has zeros,
# and a probe carrying only the key would be refused by a healthy third-line
# module.
#
# 🔴 A refusal from `awg set` is not a verdict on its own: it looks the same for
# a second-line module and for an environment problem (permissions, netlink, a
# namespace). So a refusal is followed by TWO control steps, each taking one
# thing away. Step 1 is the same padding sizes without the third-line
# parameters: if it fails, they are not the reason and the module cannot be
# judged. Step 2 is the same plus the header protection key alone: a REAL
# refusal (code 1) there, WITH THE INTERFACE STILL PRESENT, is the second
# line - the device check is not decoration, an interface that went away
# returns the same one. If the key was taken, the refusal
# was about the padding and the line cannot be named from it; any other code (a
# timeout, a missing binary) is not a verdict either.
#
# The key is one-shot and lives only inside the probe; it never goes into argv
# (the module gets a file path), the file is created under umask 077 and is
# removed on every ordinary exit, a signal included.
awg31_module_support() {
    local verdict=""
    verdict=$(_awg31_module_probe)
    case "$verdict" in
        ok)    return 0 ;;
        line2) return 1 ;;
        *)     return 2 ;;
    esac
}

# awg20_candidate_support : whether the current 2.0 set (AWG_Jc..AWG_I1)
# applies to a temporary interface and reads back without differences. 0 - yes;
# 2 - not checked at all: a temporary interface of an earlier probe of this run
# is left (the module is not to blame); 1 - the module refused the set or
# returned something else.
awg20_candidate_support() {
    local verdict=""
    verdict=$(_awg31_module_probe candidate20)
    case "$verdict" in
        ok)    return 0 ;;
        stale) return 2 ;;
        *)     return 1 ;;
    esac
}

# _awg20_candidate_stale_die : the refusal when the 2.0 set was not checked
# because an earlier probe interface was left. A rerun is a new process with its
# own record, so the advice is simple.
_awg20_candidate_stale_die() {
    # 🔴 The record lives in the shared /tmp under a predictable name and may be
    # planted - it is read the way the cleanup reads it: with a time limit (a
    # FIFO would hang the installer otherwise), the first line only, and only a
    # name matching our probe mask goes out. A planted "eth0" in the
    # "ip link del" advice would take the machine off the network. Found by review.
    local _left=""
    _left=$(timeout -k 1 5 head -c 64 "${TMPDIR:-/tmp}/awg31probe.$$.iface" 2>/dev/null)
    _left="${_left%%$'\n'*}"
    [[ "$_left" =~ ^awgp$$x[1-5]$ ]] || _left=""
    die "The 2.0 parameter set was not checked (there is no verdict on it): a temporary interface of an earlier check of this run was not removed (${_left:-awgp$$x*}), and the installer did not probe on top of it. The removal may have failed because of a hung netlink or module: look at dmesg and ip link show type amneziawg. The cleanup on exit tries to remove the interface once more; if it stays, remove it yourself: timeout 5 ip link del <name>. Then run the installer again."
}

# _awg31_module_probe : prints ok | line2 | failed | stale (stale - a record of
# an earlier probe of this process is left, the probe did not start). The body is a subshell
# (round brackets instead of braces) on purpose: the cleanup trap then leaves
# the caller's traps alone, and the interface and the key file are removed on
# every exit, a signal included. The showconf output never reaches the log: it
# carries the header protection key in clear. There is no private key in it -
# the probe never sets one, and a fresh amneziawg interface does not carry one
# (measured on a stand, 19 sep 2026).
#
# Mode candidate20 (argument $1): instead of the third-line parameters, the
# CURRENT 2.0 set from the variables AWG_Jc .. AWG_I1 is applied in full to the
# same temporary interface and read back; prints ok | failed | stale. Step 3 uses it to
# check the candidate before a fallback to 2.0 (the control steps of the 3.1
# mode only send S1-S4 and the key and prove nothing about H ranges, J and I1).
# No header protection key is created or checked in this mode.
_awg31_module_probe() (
    case $- in *x*) set +x ;; esac
    umask 077
    local mode="${1:-line31}"
    # 🔴 The probe can refuse for a good many different reasons, and until this
    # was added a person learned none of them. There is deliberately NO number
    # here: it has already drifted from the code twice, and the second time it
    # was raised to the count of the PREVIOUS commit - the very commit that had
    # added another reason. The code can be asked (`grep -c '_probe_say "'` over
    # the function body), while a written number rots in silence. What matters
    # is not the count but the invariant: no refusal is silent on any path the
    # probe chooses ITSELF - the signal handler below is silent on purpose, and
    # that is the only exception.
    # Why none of them were learned before: the verdict goes to stdout and
    # everything else was thrown away. stdout is taken, but stderr is free and
    # is not captured. The key never reaches it: the module is handed a PATH to
    # a file, and the showconf output does not go into diagnostics at all.
    # Through log_debug when it exists, to respect --verbose and the log format.
    _probe_say() {
        if type log_debug >/dev/null 2>&1; then
            # >&2: in manage log_debug writes to stdout, and the probe's stdout is the verdict
            log_debug "module probe: $1" >&2
        else
            printf 'module probe: %s\n' "$1" >&2
        fi
    }
    case "$mode" in line31|candidate20) : ;; *) _probe_say "unknown probe mode '$mode'"; printf 'failed'; exit 0 ;; esac
    local ifn="" kf="" rec="" key="" out="" line="" ctl="" rc=0 arc=0 i=0 made=0 cleaned=0
    local klines=() kraw="" kbytes="" krc=0
    local seen=0 hpk=0 cpa=0 hpk_name=0 cpa_name=0
    command -v ip >/dev/null 2>&1  || { _probe_say "the ip command was not found"; printf 'failed'; exit 0; }
    command -v awg >/dev/null 2>&1 || { _probe_say "the awg command was not found"; printf 'failed'; exit 0; }

    kf=$(mktemp "${TMPDIR:-/tmp}/awg31probe.$$.XXXXXX" 2>/dev/null) || { _probe_say "a temporary file could not be created in ${TMPDIR:-/tmp}"; printf 'failed'; exit 0; }
    # 🔴 The name of the interface goes into a FILE, not into a variable. The
    # installer cleanup lives in the parent shell, the probe is called through
    # $( ), and anything assigned inside is lost with the subshell. A file
    # outlives both the subshell and a SIGKILL of the probe itself, which is also
    # what makes it the marker for "a probe happened here". ⚠️ If the whole
    # installer gets a SIGKILL, the record and the interface stay until a reboot:
    # the next run only looks for records of its own $$.
    rec="${TMPDIR:-/tmp}/awg31probe.$$.iface"
    # 🔴 A record of an earlier probe of THIS process means its interface was
    # not removed (the delete failed), and the installer cleanup finds it by
    # that record. With the fallback the probe runs twice per process (line31,
    # then candidate20), and the second would overwrite the first record: the
    # interface would be left with no trace.
    # A regular file only: anything else on this path (a directory, a link) is caught by the write refusal below.
    if [[ -f "$rec" && ! -L "$rec" ]]; then
        rm -f "$kf" 2>/dev/null
        _probe_say "a record of an earlier probe of this run is left ($rec): its interface was not removed, not starting a new probe"; printf 'stale'; exit 0
    fi
    # The cleanup has to survive both an ordinary exit and a signal: the machine
    # must not keep an interface of ours after the probe.
    _probe_cleanup() {
        # Idempotent, following _install_cleanup: on a signal the cleanup runs
        # from the handler and then once more on EXIT, and the second call has
        # to be a no-op. Otherwise Ctrl-C costs another `ip link del` against an
        # interface that is already gone - up to five more seconds of silence in
        # exactly the wedged-netlink state the probe exists to refuse over.
        [[ "$cleaned" -eq 1 ]] && return 0
        cleaned=1
        rm -f "$kf" 2>/dev/null
        if [[ "$made" -eq 1 ]]; then
            # The record is dropped ONLY after a delete that worked. If it
            # did not, the record stays, the installer cleanup picks the
            # interface up and says so out loud. Saying it from here is not
            # possible: stdout carries the verdict.
            if timeout -k 1 5 ip link del "$ifn" >/dev/null 2>&1; then
                rm -f "$rec" 2>/dev/null
            fi
        fi
    }
    # 🔴 A signal needs an EXPLICIT exit, not just the cleanup. Without it the
    # body carries on after the interrupted command - sending awg set and
    # showconf to an interface the trap has just removed - and the cleanup runs
    # a second time on EXIT. The same class that is already fixed for the
    # installer itself above.
    trap '_probe_cleanup' EXIT
    trap '_probe_cleanup; printf "failed"; exit 0' INT TERM HUP

    if [[ "$mode" == line31 ]]; then
    timeout -k 1 5 awg genkey </dev/null > "$kf" 2>/dev/null || { _probe_say "awg genkey did not produce a key"; printf 'failed'; exit 0; }
    # 🔴 But BOTH lines have to be read. `read` takes only the first, while the
    # module is handed the WHOLE file: a file with a correct first line and junk
    # behind it would pass the shape check, the tool would refuse it, and the
    # refusal at control step 2 would call a healthy module second line - exactly
    # the defect this probe exists to prevent. The old `tr` joined the whole file
    # and caught such a tail; the library (_awg_hpk_file_valid) also checks the
    # size of the file.
    # 🔴 The FILE itself is validated, not a cleaned copy of it. This is the
    # FOURTH visit to this one place, and the root was the same all four times:
    # I compared what I had READ and normalised, while the tool is handed the
    # file AS IT IS.
    # 🔴 This one was worse than the three before it. The checks CITED the rule
    # that the library demands exactly 45 bytes, and then never counted a byte:
    # the expected string was rebuilt out of data bash had already normalised
    # and compared with itself. Measured 20 sep 2026: a 46-byte file shaped
    # `<44 base64><NUL><LF>` passed ALL THREE checks, because `mapfile` and
    # `read -N` both drop a NUL. The tool then refused the file, the refusal at
    # control step 2 called a healthy module second line, and its owner went off
    # to rebuild a module that was fine - the exact defect this probe exists to
    # prevent.
    # 🔴 So the size is measured the way the library measures it
    # (_awg_hpk_file_valid): with `wc -c`. Builtins CANNOT do this - bash cannot
    # hold a NUL in a variable at all, so every reader loses it in silence. The
    # old promise that the key path runs no external command is withdrawn
    # DELIBERATELY: the key VALUE still never leaves the file - it is fed on
    # stdin, only a number comes back, and without counting the bytes that
    # promise was costing a verdict.
    # ⚠️ Exactly about the PATH, because the previous wording promised more than
    # it kept: the path DOES reach argv, both here in `timeout`/`sh` and below in
    # `awg set`, which is handed it on purpose. It is not a secret: it is a random
    # name from `mktemp` whose only job is to make a race hard, not to hide.
    # What each check catches (measured 20 sep 2026, one file per corrupt
    # genkey stub; again NO number here, for the same reason):
    #   not 45 bytes          -> a NUL, and any byte the readers cannot see;
    #   not one line          -> two lines and junk; it gives the better message;
    #   file is not line + \n -> no trailing newline;
    #   shape is wrong        -> a carriage return, junk inside the line.
    # 🔴 The checks overlap ON PURPOSE, and "one each" would be untrue: two
    # lines are caught by the first and by the second alike. Removing one of two
    # overlapping guards leaves the verdict where it was - measured by mutation,
    # not asserted.
    # 🔴 The TRIPLE first, and it answers WITHOUT OPENING the file. That is not
    # decoration: a `timeout` around `wc` does NOT bound the open, because the
    # redirection `< "$kf"` is performed by the CALLING shell before `timeout`
    # ever runs. Measured 21 sep 2026: `timeout -k 1 5 wc -c < FIFO` NEVER
    # returns, while the same command with the redirection INSIDE the bounded
    # process honestly gives 124 after five seconds. So a planted FIFO hung the
    # probe for good, and silently - the exact state it was written to avoid.
    # Both things are done here: the triple answers first and cheaply, and the
    # redirection moved inside the bound, which closes the race between the test
    # and the open. The same trap is described above for `read -t`, in `_install_cleanup`.
    [[ -f "$kf" && ! -L "$kf" && -r "$kf" ]] || { _probe_say "the key file is not a regular readable file"; printf 'failed'; exit 0; }
    kbytes=$(timeout -k 1 5 sh -c 'wc -c < "$0"' "$kf" 2>/dev/null)
    krc=$?
    # 🔴 Only BLANKS are stripped - spaces and tabs, `[[:blank:]]` - and the
    # exit status is read. Not `[[:space:]]`: a newline is whitespace too, so
    # `4\n5` would collapse into "45", the very joining this was moved away from. The first
    # form threw away every non-digit (`${kbytes//[^0-9]/}`) and ignored the
    # status: a `wc` that printed `4x5` and failed then collapsed into "45" and
    # opened a path to a WRONG verdict - the guard put there to catch an extra
    # byte let that byte through itself. Whitespace still has to go: not every
    # `wc` prints the number without padding.
    kbytes="${kbytes//[[:blank:]]/}"
    # The comparison is EXACT precisely because the right-hand side is a literal:
    # put a variable or a pattern there and the exactness disappears in silence,
    # with no test noticing.
    [[ $krc -eq 0 && "$kbytes" == 45 ]] || { _probe_say "the key file is not exactly 45 bytes (code $krc, bytes: ${kbytes:-unknown})"; printf 'failed'; exit 0; }
    mapfile -t klines 2>/dev/null < "$kf" || :
    (( ${#klines[@]} == 1 )) || { _probe_say "the key file is not exactly one line (lines: ${#klines[@]})"; printf 'failed'; exit 0; }
    key="${klines[0]}"
    IFS= read -r -N 46 kraw < "$kf" 2>/dev/null || :
    [[ "$kraw" == "$key"$'\n' ]] || { _probe_say "the key file is not exactly one line plus a newline"; printf 'failed'; exit 0; }
    # The key shape is judged by the same measure the library uses
    # (_awg_hpk_file_valid): 44 base64 characters. "Not empty" is not enough - a
    # genkey that exits zero and prints rubbish would pass it, control step 2
    # would then refuse over the KEY FILE, and we would call a healthy module
    # second line and send its owner to rebuild it for nothing.
    [[ "$key" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ ]] || { _probe_say "the key is not of the shape the library requires"; printf 'failed'; exit 0; }
    fi

    # A name shorter than 15 characters and never awg0: the probe has no
    # business touching the working interface. The protection here is the SHAPE
    # of the name (`awgp<pid>x<n>` cannot equal awg0), and a test pins it; there
    # is deliberately no separate awg0 check, which would be an unreachable line
    # reading like a live guard. A taken name means the next one, never a write
    # into someone else's device.
    for i in 1 2 3 4 5; do
        ifn="awgp$$x$i"
        # A hanging ip is "do not know", not "the name is free": going on and
        # creating an interface under an unread name would be writing blind.
        timeout -k 1 5 ip link show "$ifn" >/dev/null 2>&1
        rc=$?
        (( rc == 0 )) && continue
        if (( rc == 124 || rc == 125 || rc == 137 )); then _probe_say "checking the name $ifn did not answer within the bound (code $rc)"; printf 'failed'; exit 0; fi
        # 🔴 The record is laid down BEFORE anything is created, not after. A
        # signal fits between a successful `ip link add` and the write, and then
        # the interface is on the machine with nothing to find it by - exactly
        # the silent loss this record exists to prevent. If the write fails,
        # NOTHING is created: an honest refusal beats a trace nobody knows of.
        # 🔴 set -C (O_EXCL) is required: the path is predictable, the installer
        # runs as root, and a plain `>` would follow a symlink planted there and
        # overwrite somebody else's file.
        rm -f "$rec" 2>/dev/null
        ( set -C; printf '%s\n' "$ifn" > "$rec" ) 2>/dev/null || { _probe_say "the interface name could not be written to $rec"; printf 'failed'; exit 0; }
        timeout -k 1 5 ip link add "$ifn" type amneziawg >/dev/null 2>&1
        rc=$?
        if (( rc == 0 )); then made=1; break; fi
        # 🔴 The PRESENCE OF THE DEVICE decides, not the exit code. The command
        # may have been cut short after the kernel had already created the
        # interface: a timeout, a signal from outside, a delayed netlink
        # acknowledgement. The previous form caught only the three timeout codes
        # and, on any other, dropped the record and took the next name - measured
        # at five interfaces on the machine and not one record naming them. The
        # name is built from OUR pid, so it cannot be anyone else's: a device
        # found here is ours, and the record of it has to stay.
        timeout -k 1 5 ip link show "$ifn" >/dev/null 2>&1
        arc=$?
        if (( arc != 1 )); then
            _probe_say "creating the interface $ifn was not confirmed (code $rc), but the device is there or could not be checked (code $arc); the record is left for the cleanup"
            printf 'failed'; exit 0
        fi
        # No device: the creation really did fail, and the same reason will
        # repeat on the other names, so there is nothing to walk to.
        rm -f "$rec" 2>/dev/null
        _probe_say "the interface $ifn was not created (code $rc), and the reason will repeat on the other names"
        printf 'failed'; exit 0
    done
    [[ "$made" -eq 1 ]] || { _probe_say "all five temporary names are taken"; printf 'failed'; exit 0; }

    if [[ "$mode" == candidate20 ]]; then
        # The candidate set as a whole, exactly as it goes into awg0.conf. An
        # empty I1 (--no-cps) is not sent: that is how the config renders it.
        local -a cargs=(jc "${AWG_Jc-}" jmin "${AWG_Jmin-}" jmax "${AWG_Jmax-}"
                        s1 "${AWG_S1-}" s2 "${AWG_S2-}" s3 "${AWG_S3-}" s4 "${AWG_S4-}"
                        h1 "${AWG_H1-}" h2 "${AWG_H2-}" h3 "${AWG_H3-}" h4 "${AWG_H4-}")
        local -a want=("Jc = ${AWG_Jc-}" "Jmin = ${AWG_Jmin-}" "Jmax = ${AWG_Jmax-}"
                       "S1 = ${AWG_S1-}" "S2 = ${AWG_S2-}" "S3 = ${AWG_S3-}" "S4 = ${AWG_S4-}"
                       "H1 = ${AWG_H1-}" "H2 = ${AWG_H2-}" "H3 = ${AWG_H3-}" "H4 = ${AWG_H4-}")
        if [[ -n "${AWG_I1-}" ]]; then cargs+=(i1 "$AWG_I1"); want+=("I1 = $AWG_I1"); fi
        timeout -k 1 5 awg set "$ifn" "${cargs[@]}" </dev/null >/dev/null 2>&1
        rc=$?
        (( rc == 0 )) || { _probe_say "the 2.0 set was not applied (awg set, code $rc)"; printf 'failed'; exit 0; }
        out=$(timeout -k 1 5 awg showconf "$ifn" </dev/null 2>/dev/null) || { _probe_say "awg showconf refused on the 2.0 set"; printf 'failed'; exit 0; }
        local -A got=()
        while IFS= read -r line; do
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [[ -n "$line" ]] && got["$line"]=1
        done <<< "$out"
        local w miss=""
        for w in "${want[@]}"; do [[ -n "${got[$w]-}" ]] || miss+=" ${w%% =*}"; done
        # The comparison is EXACT: measured 4 oct 2026 (tools v3.1.20260812),
        # H ranges and I1 read back verbatim. A mismatch is "unknown", not "works".
        if [[ -n "$miss" ]]; then
            # What came back instead - every J, S, H and I line (they carry no secret): the comparison
            # is exact, and another module build may answer in another form.
            _probe_say "  lines in the answer: ${#got[@]}"
            for line in "${!got[@]}"; do
                [[ "${line,,}" =~ ^(jc|jmin|jmax|s[1-4]|h[1-4]|i[1-5])[[:space:]]*= ]] && _probe_say "  came back: $line"
            done
            _probe_say "the 2.0 set came back with different values:${miss}"
            printf 'failed'
        else
            _probe_say "the 2.0 set applied and read back without differences"
            printf 'ok'
        fi
        exit 0
    fi

    timeout -k 1 5 awg set "$ifn" s1 15 s2 15 s3 12 s4 12 \
        header-protection-key "$kf" content-padding-addition 32-128 </dev/null >/dev/null 2>&1
    rc=$?
    if (( rc != 0 )); then
        # A timeout is not a verdict about the module: no answer came back. 124
        # is timeout firing, 125 is timeout itself failing, 137 is the KILL that
        # -k sends. The control steps cannot help here: they say WHAT was
        # rejected, and after a hang nothing was rejected at all, so their answer
        # would describe another command rather than the one that never replied.
        if (( rc == 124 || rc == 125 || rc == 137 )); then _probe_say "the main awg set did not answer within the bound (code $rc)"; printf 'failed'; exit 0; fi
        # The control takes TWO steps, because the refused command carried two
        # different third-line parameters at once.
        # Step 1: the same padding sizes without the third-line parameters. A
        # refusal here means they are not the reason, and the module cannot be
        # judged.
        timeout -k 1 5 awg set "$ifn" s1 15 s2 15 s3 12 s4 12 </dev/null >/dev/null 2>&1
        ctl=$?
        if (( ctl != 0 )); then _probe_say "control step 1 refused (code $ctl): the third-line parameters are not the reason"; printf 'failed'; exit 0; fi
        # Step 2: the same plus the header protection key ALONE. A refusal here
        # is a module that does not understand the third line. If the key was
        # taken and the refusal was about the padding, the line cannot be named
        # from that refusal: "update the module" would be wrong advice, so saying
        # the check could not be made is the honest answer.
        # 🔴 Step 2 judges by exit code 1, and `awg set` returns one on ANY
        # error, a key file it cannot read included. If the file went away
        # between the shape check and this step, the refusal would be about the
        # FILE, and we would call a healthy module second line.
        # 🔴 The SAME thing is checked here as at validation: a regular file,
        # not a symlink, readable, and exactly 45 bytes. ⚠️ Only the SIZE half
        # is held behaviourally, by the case where the file grows between the
        # shape check and this step.
        # 🔴 But the -f/! -L/-r triple is NOT redundant, and the previous wording
        # of this comment lied by saying it had no case of its own. Its case is a
        # file whose size CANNOT be measured: a FIFO can be planted at that path,
        # and `wc -c` on one sits there rather than answering. ⚠️ The previous
        # wording credited the `timeout` with stopping that, and it was WRONG: a
        # bound does not cover the open when the redirection is performed by the
        # calling shell (the measurement and the reasoning are at the first size
        # check). What stops a FIFO here is the TRIPLE: `-f` on one is false and
        # answers without opening. It also sees a symlink to a perfectly good
        # file, which the size cannot see at all. ⚠️ The `! -L` half DOES have a test - the case that
        # swaps the key file for a symlink. What is left without one is `-f` and
        # `-r`: neither a FIFO at that path nor an unreadable file can be made on
        # the development host. The old `-s` form asked
        # only "not empty" and let through precisely the file it was put there
        # to stop - one replaced between the validation and this step.
        [[ -f "$kf" && ! -L "$kf" && -r "$kf" ]] || { _probe_say "the key file is not a regular readable file before control step 2"; printf 'failed'; exit 0; }
        kbytes=$(timeout -k 1 5 sh -c 'wc -c < "$0"' "$kf" 2>/dev/null)
        krc=$?
        kbytes="${kbytes//[[:blank:]]/}"
        [[ $krc -eq 0 && "$kbytes" == 45 ]] || { _probe_say "the key file is not exactly 45 bytes before control step 2 (code $krc, bytes: ${kbytes:-unknown})"; printf 'failed'; exit 0; }
        timeout -k 1 5 awg set "$ifn" s1 15 s2 15 s3 12 s4 12 \
            header-protection-key "$kf" </dev/null >/dev/null 2>&1
        ctl=$?
        # Only a REAL refusal from the tool (code 1) is a verdict about the
        # module. A timeout, a missing binary or any other code cannot be: a hung
        # command would otherwise declare a healthy module second line and send a
        # person to rebuild it for nothing - the same thing the timeout check on
        # the main command guards against.
        if (( ctl == 1 )); then
            # 🔴 A one from `awg set` means "any error", not "the module said
            # no". An interface that went away, or became unreachable, returns
            # the same one. What is checked is the device itself, not the text
            # of the error: the wording of a tool changes between versions, the
            # presence of a device does not.
            timeout -k 1 5 ip link show "$ifn" >/dev/null 2>&1 || { _probe_say "the refusal on step 2 came from a vanished interface, not from the module"; printf 'failed'; exit 0; }
            _probe_say "verdict: second line - the tool refused the key ALONE on step 2 and the interface is still there"
            printf 'line2'
        else
            _probe_say "step 2 returned code $ctl, and only 1 counts as a verdict about the module"
            printf 'failed'
        fi
        exit 0
    fi

    out=$(timeout -k 1 5 awg showconf "$ifn" </dev/null 2>/dev/null) || { _probe_say "awg showconf refused"; printf 'failed'; exit 0; }
    # 🔴 The parsing uses no external command, and that is not a matter of
    # style but of three reasons.
    # 1. The key must not reach the argv of ANY command: argv is visible to
    #    anyone through /proc/<pid>/cmdline. The previous version built a
    #    pattern out of the key and handed it to grep, which made the promise
    #    "it never appears in a command line" untrue, in the comment and in the
    #    changelog alike.
    # 2. A failure of grep or sed themselves (a missing binary, a pattern error)
    #    landed in the second-line branch, so a person was told to rebuild a
    #    healthy module because a utility was missing.
    # 3. The escaping disappears: a random base64 key carries '+' or '/' about
    #    three times in four, and that branch was never once tested with one.
    #    A whole-line comparison has nothing to escape.
    # Measured on a stand, 19 sep 2026: the key is read back VERBATIM (checked
    # with two different random keys) and the range exactly as it was set.
    while IFS= read -r line; do
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        case "$line" in
            "[Interface]")                     seen=1 ;;
            "HeaderProtectionKey = $key")      hpk=1; hpk_name=1 ;;
            "ContentPaddingAddition = 32-128") cpa=1; cpa_name=1 ;;
            "HeaderProtectionKey"*)            hpk_name=1 ;;
            "ContentPaddingAddition"*)         cpa_name=1 ;;
        esac
    done <<< "$out"
    # The answer has to be a config. `awg showconf` on an interface that exists
    # always prints at least the [Interface] line (same measurement), so a zero
    # exit with empty or unrecognisable output speaks about the environment and
    # not about the generation: a substituted binary, a truncated pipe, a device
    # that vanished.
    (( seen == 1 )) || { _probe_say "the awg showconf answer does not look like a config"; printf 'failed'; exit 0; }
    # 🔴 A verdict says what it rests on as well. Only the refusals used to
    # speak, and the three verdicts were silent - so a wrong "second line",
    # which costs its owner a module rebuild and a reboot, arrived WITH NO
    # EVIDENCE, `--verbose` included. The most expensive answer has to be the
    # most traceable one.
    if (( hpk == 1 && cpa == 1 )); then
        _probe_say "verdict: third line - both parameters came back with the values we set"
        printf 'ok'
    elif (( hpk_name == 0 && cpa_name == 0 )); then
        # 🔴 A silent acceptance is when the answer carries NOT EVEN THE NAMES of
        # the two parameters: an older module passes unknown netlink attributes
        # over without a word. What is compared here is the presence of the NAME,
        # not a matching value. Otherwise an answer where the module took
        # everything and gave everything back, only in another shape - an extra
        # space, a masked value, a differently written range - would land in
        # "second line" and its owner would be told to rebuild a healthy module.
        # The output shape rests on a single bench measurement, and a drift in it
        # has to lead to "could not check", never to a confident verdict.
        _probe_say "verdict: second line - the tool took everything in silence and the answer carries NEITHER NAME"
        printf 'line2'
    else
        # 🔴 Everything else lands here: one of the two came back, or the names
        # are there and the values are not ours. Neither is the second line.
        # Upstream shipped the third-line parameters at different times, so an
        # intermediate build knows the key but not the padding; and a value that
        # does not match means we simply did not understand the answer. The
        # second-line text would be false in both of its clauses, and its advice
        # to rebuild the module would be a guess.
        _probe_say "only part of the values came back (key: $hpk, padding: $cpa), the generation cannot be named"
        printf 'failed'
    fi
    exit 0
)

# awg31_environment_blocker : empty when the 3.1 profile is available on this
# environment, otherwise the reason CODE.
# Codes: arch_unknown | arch_unsupported | arm | kernel | tools_old |
#        module_line2 | module_probe_failed | internal_error.
# Arg $1: stage, REQUIRED: 'pre' or 'post'.
# Arg $2: architecture (for tests; defaults to _awg31_host_arch).
# Arg $3: kernel release (for tests; defaults to uname -r).
#
# THE post STAGE CONTAINS pre IN FULL, and that is not duplication. An empty
# answer means "install 3.1", so every stage has to be a self-contained final
# verdict. Had post checked the tools alone, calling post on ARM would return
# empty - that is, allow what pre forbade - and the whole protection would rest
# on the caller not forgetting to carry the pre answer across a reboot. There
# are two of those between steps 0 and 3.
#
# THE ORDER OF THE CHECKS IS PART OF THE CONTRACT: architecture and kernel come
# BEFORE the tools probe. Otherwise an ARM box with old tools would be told
# tools_old - a temporary reason instead of a permanent one - the operator would
# go and upgrade the tools, which cannot possibly help, and we would have run an
# external binary on a platform we deliberately do not ship on.
awg31_environment_blocker() {
    local stage="${1-}" arch="${2:-}" kver="${3:-}"

    case "$stage" in
        pre|post) : ;;
        *)
            # The stage has NO default on purpose. `${1:-pre}` looks convenient
            # but makes the WEAKEST stage the default: an empty string from an
            # unset variable would silently become pre, and the tools probe would
            # be skipped without a single message. The branch below catches a
            # misspelled stage name, but with a default it could not catch an
            # empty string at all. There are two reboots between steps 0 and 3
            # and the caller reads its state from disk, so losing a variable is
            # easy.
            #
            # And not die here: the typical call is
            # blocker=$(awg31_environment_blocker ...), and inside a substitution
            # die would kill the SUBSHELL, the installer would carry on, and
            # blocker would stay EMPTY - that is, "3.1 is available". So the
            # output itself carries the safety: a non-empty code blocks in any
            # case, a non-zero return is visible to callers that check the
            # status, and a human reads the reason on stderr.
            printf 'internal_error'
            echo "awg31_environment_blocker: stage must be pre or post, got '${stage}'" >&2
            return 2
            ;;
    esac

    [[ -z "$arch" ]] && arch=$(_awg31_host_arch)
    [[ -z "$kver" ]] && kver=$(uname -r)
    arch="${arch//[[:space:]]/}"

    # Not knowing the architecture is NOT the same as knowing it is suitable. An
    # empty answer here would read as permission, so the unknown blocks with an
    # explicit code.
    if [[ -z "$arch" ]]; then
        printf 'arch_unknown'
        return 0
    fi

    # An ALLOW list, not a deny list, and this is the only place in the installer
    # shaped that way. The reason is that an empty answer means "ship it": "not
    # ARM" is not the same as "amd64" here. The PPA builds the dkms package for
    # riscv64, ppc64el and s390x among others (checked against the Launchpad
    # index on 7 sep 2026), and with a deny list such a machine would be handed a
    # 3.1 profile on a platform nobody measured.
    #
    # 64-bit ARM (arm64, aarch64) is on the allow list since v6.2.0: at step 2,
    # for generation 3.1, it gets the module from the PPA through DKMS rather
    # than the ARM prebuilt. The module probe at step 3 stays as the
    # safety net: if a second-line module gets loaded, the post stage sees it.
    # The arm code now means all OTHER ARM: there is nothing to measure 32-bit
    # ARM (armhf, armel, armv7l) on, and the PPA does not build aarch64_be
    # (big-endian). The branch order matters: the exact 64-bit ARM names come
    # before the general arm*|aarch64* pattern, or the pattern would catch them.
    case "$arch" in
        amd64|x86_64|arm64|aarch64)
            :
            ;;
        arm*|aarch64*)
            printf 'arm'
            return 0
            ;;
        *)
            printf 'arch_unsupported'
            return 0
            ;;
    esac

    if ! _kernel_supports_awg3 "$kver"; then
        printf 'kernel'
        return 0
    fi

    if [[ "$stage" == "post" ]]; then
        awg31_tools_support || { printf 'tools_old'; return 0; }
        # The line of the LOADED module is checked AFTER the tools: the probe
        # runs through those same tools, and with an old awg its refusal would
        # be about them rather than about the module. A person would be told
        # "second-line module" where apt is all it takes.
        awg31_module_support
        case $? in
            0) : ;;
            1) printf 'module_line2'; return 0 ;;
            *) printf 'module_probe_failed'; return 0 ;;
        esac
    fi

    # 🔴 The explicit "environment fits" terminal: empty output, status 0.
    # Without this line the function's last command would be the stage check,
    # which is false on pre - the function would return 1 with empty output,
    # and a suitable machine would get the "gate could not answer" refusal.
    return 0
}

# _awg31_blocker_message : the human-readable refusal for a reason CODE.
# Arg $1: the code from awg31_environment_blocker.
#
# 🔴 Every code has its OWN way out, and that is the whole point of codes. One
# shared "the 3.1 profile is unavailable" would send a Debian 12 owner, an ARM
# owner and someone with old tools into the same dead end, while their exits
# differ: the first needs another system, the second cannot be helped until a
# separate measurement, the third only needs apt. A test asserts the texts are
# DIFFERENT and that each names its own exit - otherwise in a year they collapse
# back into one.
#
# ⚠️ The reasons split into permanent (kernel, arm, arch_*) and temporary
# (tools_old, module_line2). The temporary ones name the package whose upgrade
# fixes them, so that nobody abandons a machine that is almost ready.
_awg31_blocker_message() {
    local code="${1-}"
    case "$code" in
        kernel)
            printf '%s' "The AmneziaWG 3.1 profile will not run on this server: kernel $(uname -r) is older than 6.7. On such kernels the installer deliberately does not hand out the third-line profile: that is where it is tested least. Way out: install with --protocol=2.0, which is a working and supported path. If you need the third line on this very machine, it takes a system with kernel 6.7 or newer."
            ;;
        arm)
            # 🔴 The text makes NO claim about which module gets installed here,
            # and that is a correction of fact, not of style. The earlier wording
            # said "here the installer pins the second-line module" - untrue: on
            # 32-bit ARM with no matching prebuilt _try_install_prebuilt_arm returns 1,
            # the flow falls back to DKMS, and on kernel 6.7+ an UNPINNED module
            # arrives from the PPA. A refusal must explain the REASON FOR THE REFUSAL,
            # not describe someone else's machine from memory. 64-bit ARM (arm64)
            # does not land here since v6.2.0.
            printf '%s' "An AmneziaWG 3.1 profile is not issued on the '$(_awg31_host_arch)' architecture: of ARM, the third line has been checked only on arm64 (little-endian aarch64), this architecture has not been measured for it, and the decision is deliberate until a separate measurement. Upgrading packages changes nothing. Way out: --protocol=2.0."
            ;;
        arch_unsupported)
            printf '%s' "The AmneziaWG 3.1 profile requires x86_64 or arm64, and this machine is '$(_awg31_host_arch)'. I have not measured it and will not emit the third line there. Way out: --protocol=2.0."
            ;;
        arch_unknown)
            printf '%s' "The machine architecture could not be determined, and not knowing it is not the same as knowing it fits. Way out: --protocol=2.0. If you believe this is wrong, send the output of 'dpkg --print-architecture' and 'uname -m'."
            ;;
        tools_old)
            printf '%s' "The installed awg tools do not understand third-line parameters. This one is fixed by upgrading the tools: apt-get update && apt-get install --only-upgrade amneziawg-tools, then run the installer again. Or install with --protocol=2.0."
            ;;
        module_line2)
            printf '%s' "The loaded amneziawg kernel module does not understand the third-line parameters: it either refuses the header protection key or takes it without a word and does not give it back. A 3.1 profile would be written on such a module and the connection would never come up. This one is fixed by updating the module: apt-get update && apt-get install --only-upgrade amneziawg-dkms, then a reboot (the module is rebuilt for your kernel) and another run of the installer. Or install with --protocol=2.0."
            ;;
        module_probe_failed)
            printf '%s' "Whether the loaded module understands the third-line parameters could not be checked: the probe either could not create a temporary interface and get an answer, or got an answer that does not name the generation. The reasons differ - permissions, the state of netlink, the network namespace of a container. We do not know whether the module fits, and guessing is not an option here. Way out: install with --protocol=2.0. If you think this is wrong, send the output of six commands: 'ip link add awgprobe type amneziawg', 'awg set awgprobe s1 15 s2 15 s3 12 s4 12 header-protection-key <a file with a 32-byte key in base64> content-padding-addition 32-128' (the main command of the probe; the probe can stop here too), 'awg set awgprobe s1 15 s2 15 s3 12 s4 12', 'awg set awgprobe s1 15 s2 15 s3 12 s4 12 header-protection-key <the same file>', 'awg showconf awgprobe' (the read back; the probe can stop here too) and 'ip link del awgprobe' (the last one takes the temporary interface away again). The key file is made like this: 'umask 077; awg genkey > /tmp/probekey', and take it away afterwards: 'rm -f /tmp/probekey'. The probe also stops before any of these commands - if it cannot create a temporary file, or if 'awg genkey' does not give a key of the right shape - and on the third and fourth commands, that is on either control step. The first command is a stopping point too, and the most common one: if the module is not loaded, the amneziawg link type is not registered and the interface is not created, even though the awg tool itself is present. Quicker than running the commands by hand: start the installer with --verbose and the probe writes to the log where exactly it stopped."
            ;;
        internal_error)
            printf '%s' "Internal error in the environment gate: the gate itself got invalid input. This is our defect, not a problem with your machine. Install with --protocol=2.0 and report it with the installer output attached."
            ;;
        *)
            # An unknown code is NOT treated as permission: staying silent here
            # would mean a new reason code added later without a text quietly
            # becomes an empty refusal with no explanation.
            printf '%s' "The AmneziaWG 3.1 profile is unavailable, and reason code '${code}' is unknown to this installer version. Install with --protocol=2.0 and report the code to the developer."
            ;;
    esac
}

# Reason codes on which an UNchosen 3.1 default gives way to 2.0. Everything
# else (internal_error, an unknown code, a failure of the gate itself) is no
# evidence that 2.0 works here and leads to a refusal.
AWG31_FALLBACK_PRE_CODES="arm kernel arch_unsupported arch_unknown"
AWG31_FALLBACK_POST_CODES="tools_old module_line2 module_probe_failed"

# _awg31_code_in <code> <list> : whether the code is in the space-separated list.
_awg31_code_in() {
    local c="${1-}" w
    [[ -n "$c" ]] || return 1
    for w in ${2-}; do [[ "$w" == "$c" ]] && return 0; done
    return 1
}

# _awg31_fallback_reason <code> : a short reason for the fallback block. The
# refusal texts (_awg31_blocker_message) are written for someone who ASKED for
# 3.1 and advise a flag; here nobody asked, they need a reason, not instructions.
_awg31_fallback_reason() {
    case "${1-}" in
        kernel)              printf '%s' "kernel $(uname -r) is older than 6.7" ;;
        arm)                 printf '%s' "the '$(_awg31_host_arch)' architecture has not been measured for the third line (of ARM, it has been checked only on arm64, little-endian aarch64)" ;;
        arch_unsupported)    printf '%s' "architecture '$(_awg31_host_arch)' is neither x86_64 nor arm64" ;;
        arch_unknown)        printf '%s' "the machine architecture could not be determined" ;;
        tools_old)           printf '%s' "the installed awg tools do not understand third-line parameters" ;;
        module_line2)        printf '%s' "the loaded amneziawg kernel module is second line" ;;
        module_probe_failed) printf '%s' "the kernel module could not be checked for the third line" ;;
        *)                   printf '%s' "reason code '${1-}'" ;;
    esac
}

# _awg31_announce_fallback <code> : the loud fallback block. No question, the
# same interactively and under --yes: it reports something forced, not a choice.
_awg31_announce_fallback() {
    log_warn "=============================================================================="
    log_warn "A new install defaults to AmneziaWG 3.1, but the installer does not set up 3.1 on this machine:"
    log_warn "  $(_awg31_fallback_reason "${1-}") (reason code: ${1-})."
    log_warn "Installing AmneziaWG 2.0: second-line clients work with it, including routers whose firmware supports AmneziaWG 2.0."
    log_warn "To choose 2.0 deliberately and not see this message, run with --protocol=2.0."
    log_warn "=============================================================================="
}

# _awg_fallback_params : the full 2.0 parameter set on a fallback. Unlike a
# generation switch by flag (_awg_switch_params) it carries the SAVED
# Jc/Jmin/Jmax over: they hold the preset and the explicit --jc/--jmin/--jmax of
# the first run, and after a reboot this process has no flags any more; an
# explicit flag of the current run wins. J does not depend on the generation;
# S3/S4, H and CPA do, and the generator recomputes them with the whole set.
# The assignments are temporary: after the call CLI_* are back, and the
# --no-cps logic below does not mistake them for an explicit flag.
# 🔴 An explicit preset of THIS run (--preset, --mobile) sets J anew: the saved
# J would carry the previous preset and override the new one (Jc=6 instead of 3
# for mobile). Then only the explicit --jc/--jmin/--jmax of this run carry over.
# Found by review.
_awg_fallback_params() {
    if [[ -n "${CLI_PRESET:-}" ]]; then
        generate_awg_params
        return
    fi
    CLI_PRESET="${AWG_PRESET:-default}" \
    CLI_JC="${CLI_JC:-${AWG_Jc:-}}" \
    CLI_JMIN="${CLI_JMIN:-${AWG_Jmin:-}}" \
    CLI_JMAX="${CLI_JMAX:-${AWG_Jmax:-}}" \
        generate_awg_params
}

# _awg31_post_fallback_allowed <code> <rc> : whether step 3 may replace 3.1
# with 2.0. Every condition is required:
#  - the gate answered normally, and the code is from the known set (pre or post);
#  - 3.1 was not chosen (AWG_PROTOCOL_SOURCE=default);
#  - at step 0 of THIS process the install was new or unfinished (the veto
#    AWG_INSTALL_STATE_AT_START: step 0 and step 3 rewrite setup_state, and a
#    recount now could pass an existing install off as an unfinished one);
#  - and right now there is no trace of step 6 (_awg_install_state gives 2).
_awg31_post_fallback_allowed() {
    local code="${1-}" rc="${2-}" now=""
    [[ "$rc" == 0 ]] || return 1
    _awg31_code_in "$code" "$AWG31_FALLBACK_PRE_CODES $AWG31_FALLBACK_POST_CODES" || return 1
    [[ "${AWG_PROTOCOL_SOURCE:-}" == "default" ]] || return 1
    [[ "${AWG_INSTALL_STATE_AT_START:-}" == 0 || "${AWG_INSTALL_STATE_AT_START:-}" == 2 ]] || return 1
    now=$(_awg_install_state "$([[ -f "$CONFIG_FILE" ]] && echo 1 || echo 0)") || return 1
    [[ "$now" == 2 ]]
}

# _awg31_post_fallback <code> : the fallback to 2.0 at step 3. The order is
# mandatory: one complete candidate in memory (saved J and preset, --no-cps), a
# probe of EXACTLY that candidate on a temporary interface, and only after it
# succeeds the init is written. A failed probe dies with the disk untouched: the
# init keeps the 3.1 marker, and a retry with --protocol=2.0 is allowed (the
# install has not reached step 6).
_awg31_post_fallback() {
    local code="${1-}"
    if [[ "$code" == tools_old ]] && ! command -v awg >/dev/null 2>&1; then
        die "The AmneziaWG 3.1 profile cannot run here, and a fallback to 2.0 is impossible: there is no awg command at all, and no generation works without it. Check the amneziawg-tools package (apt-get install amneziawg-tools) and run the installer again."
    fi
    AWG_PROTOCOL="2.0"
    _awg_fallback_params
    if [[ "${NO_CPS:-0}" -eq 1 ]]; then AWG_I1=''; fi
    local _crc=0
    awg20_candidate_support || _crc=$?
    (( _crc == 2 )) && _awg20_candidate_stale_die
    if (( _crc != 0 )) && [[ "$code" == tools_old ]]; then
        # Measured 5 oct 2026: second-line tools with a third-line module cannot set
        # the H1-H4 ranges (Invalid argument), so they do not apply our 2.0 set either.
        # The cure is newer tools, not a module check.
        die "The AmneziaWG 3.1 profile cannot run here: the installed awg tools do not understand third-line parameters (reason code: tools_old), and the 2.0 parameter set did not apply through them either. Most often this means the tools are older than the kernel module: with a third-line module they cannot set the H1-H4 ranges. Upgrade the tools (apt-get update && apt-get install --only-upgrade amneziawg-tools) and run the installer again; the init is unchanged."
    fi
    if (( _crc != 0 )); then
        die "The AmneziaWG 3.1 profile cannot run here ($(_awg31_fallback_reason "$code"), reason code: ${code}), and the module refused the 2.0 parameter set or returned different values. The installer sees no working 2.0 on this machine and stops; the init is unchanged. Run with --verbose to see where the probe stopped, and check the module: modprobe amneziawg; dkms status."
    fi
    AWG_PROTOCOL_FALLBACK="$code"
    export AWG_PROTOCOL
    _awg_save_init
    _awg31_announce_fallback "$code"
    log "Fallback to 2.0 at step 3: parameters regenerated, init rewritten."
}

# _awg31_existing_refusal <code> : the refusal text for an EXISTING 3.1 install
# (profiles may be out) that no longer passes the gate. The reason and a repair
# that leaves the install alone come first; removal is only the last resort.
# Advising --protocol=2.0 here would be wrong: the resolver refuses it, and an
# internal installer error is no verdict on the machine and no reason to wipe it.
# Arg $2: the gate exit code. Non-zero means the gate failed, and its answer
# (even a known code) is no verdict: the same text as for an unknown code.
_awg31_existing_refusal() {
    local code="${1-}" rc="${2:-0}" fix=""
    if [[ "$rc" != 0 ]] || ! _awg31_code_in "$code" "$AWG31_FALLBACK_PRE_CODES $AWG31_FALLBACK_POST_CODES"; then
        printf '%s' "The 3.1 environment gate gave no answer that can be trusted (reason code '${code:-none}', exit code ${rc}): it is an internal installer error or a transient failure, not a finding about your machine. Do not remove the installation and do not change its generation; run the installer again with --verbose and, if it repeats, report the error with the output attached."
        return 0
    fi
    case "$code" in
        kernel)              fix="Boot kernel 6.7 or newer (it may have changed on a reboot: uname -r) and run the installer again." ;;
        tools_old)           fix="Upgrade the tools: apt-get update && apt-get install --only-upgrade amneziawg-tools, then run the installer again." ;;
        module_line2)        fix="Upgrade the module: apt-get update && apt-get install --only-upgrade amneziawg-dkms, reboot and run the installer again." ;;
        module_probe_failed) fix="The check may have failed for a passing reason: run the installer again with --verbose, the log will say where it stopped." ;;
        arch_unknown)        fix="Check what dpkg --print-architecture and uname -m answer and run the installer again." ;;
        *)                   fix="" ;;
    esac
    printf '%s' "The AmneziaWG 3.1 profile of this installation does not pass the environment check right now: $(_awg31_fallback_reason "$code") (reason code: ${code}).${fix:+ ${fix}} The generation of the installation does not change: it may already have handed out 3.1 profiles. If it cannot be repaired, the way to 2.0 is removal (sudo bash $0 --uninstall) and a new install with --protocol=2.0."
}

# _awg_install_state <config_exists> : which state the installation is in, for
# deciding whether a flag may change its generation. Prints:
#   0 - new: no init, no setup_state and no trace of an earlier installation;
#   1 - existing: the generation is locked;
#   2 - unfinished: init present, setup_state 1 to 6, no traces.
# A trace is anything that appears at step 6 or later or tells of a live install:
# the server config and its backups, the server keys and the header protection
# key (step 6 creates them first, before any profile), any entry in $KEYS_DIR,
# client files in $AWG_DIR, a live awg0. Files of steps 0-5 (for example the log,
# lock, init, setup_state, downloaded scripts, boot and firewall marks) are not
# traces: otherwise an unfinished install could never switch.
# 🔴 Any doubt means 1. A trace that could not be read, and a live awg0 that
# could not be ruled out, mean "profiles may exist", and a generation change
# under them would void other people's configs. No init but a trace is 1 as
# well, not 0: the init may have been lost with profiles alive. No init but a
# setup_state is 1 too: the install has started, and it cannot go on as a new
# one - the loop would resume from the saved step past the step 3 gate.
# Exit code 1 with no output - a bad argument.
_awg_install_state() {
    local config_exists="${1-}" f rc ip_err st="" trace=0
    case "$config_exists" in
        0|1) : ;;
        *) return 1 ;;
    esac
    for f in "$SERVER_CONF_FILE" "$SERVER_CONF_FILE".bak-* \
             "$AWG_DIR/server_private.key" "$AWG_DIR/server_public.key" "$AWG_DIR/server_hpk.key" \
             "$AWG_DIR"/*.conf "$AWG_DIR"/*.png "$AWG_DIR"/*.vpnuri \
             "$AWG_DIR"/clients/*.conf "$AWG_DIR"/clients/*.png "$AWG_DIR"/clients/*.vpnuri; do
        if [[ -e "$f" || -L "$f" ]]; then trace=1; break; fi
    done
    # An empty $KEYS_DIR is not a trace: step 6 creates it before any key.
    if (( ! trace )) && [[ -e "$KEYS_DIR" || -L "$KEYS_DIR" ]]; then
        if [[ -L "$KEYS_DIR" || ! -d "$KEYS_DIR" ]]; then
            trace=1
        elif ! f=$(find "$KEYS_DIR" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) || [[ -n "$f" ]]; then
            trace=1
        fi
    fi
    # A live awg0. ip decides: only it sees the network namespace of whoever ran
    # the installer, and "no interface" is only its own answer that the device
    # does not exist (it exits 1 on a netlink failure too, and 127 means "not in
    # PATH", not "no interface"). $SYS_NET_DIR can only ADD a trace: sysfs shows
    # the namespace of whoever mounted /sys and may be unreadable, so its "no"
    # proves nothing, while its "yes" is a trace.
    if (( ! trace )); then
        [[ -e "$SYS_NET_DIR/awg0" || -L "$SYS_NET_DIR/awg0" ]] && trace=1
        ip_err=$(ip link show awg0 2>&1 >/dev/null); rc=$?
        [[ "$rc" -eq 1 && "$ip_err" == *"does not exist"* ]] || trace=1
    fi
    if (( trace )); then echo 1; return 0; fi
    if (( config_exists == 0 )); then
        if [[ -e "$STATE_FILE" || -L "$STATE_FILE" ]]; then echo 1; else echo 0; fi
        return 0
    fi
    [[ -f "$STATE_FILE" ]] && st=$(cat "$STATE_FILE" 2>/dev/null)
    if [[ "$st" =~ ^[1-6]$ ]]; then echo 2; else echo 1; fi
}

# _awg_gen_switch_rewind : after the generation of an unfinished install was
# changed, bring it back to step 3 if it has gone further. Step 3 runs the post
# environment gate for 3.1, steps 4-6 run again with the new parameters; steps
# 1-2 (packages, module, sysctl) do not depend on the generation and are not
# repeated. At step 3 or earlier the step is left alone: 1 and 2 must still run.
# 🔴 Called BEFORE the init with the new marker is written. The other order
# would leave a window: a crash after the marker is written and before the
# rewind would carry on without the flag on the NEW generation from the saved
# step (4-6), and a switch to 3.1 would bypass the step 3 gate. A crash in this
# order is harmless: the marker is still the old one, and only steps 3-6 repeat.
# The same rules for the fallback of an unfinished install (AWG_AUTO_FALLBACK)
# and for an unfinished 3.1 install resumed after step 3: the tools or the
# module may have changed between runs, and 3.1 profiles are handed out only
# after the post gate in THIS process (step 6 checks AWG31_POST_OK), so step 3
# runs again and falls back to 2.0 before step 6 if needed.
_awg_gen_switch_rewind() {
    local why=""
    if [[ "${AWG_GEN_SWITCHED:-0}" -eq 1 ]]; then
        why="Generation change"
    elif [[ "${AWG_AUTO_FALLBACK:-0}" -eq 1 ]]; then
        why="Fallback to 2.0"
    elif [[ "${AWG_INSTALL_STATE_AT_START:-}" == 2 && "${AWG_PROTOCOL:-}" == "3.1" ]]; then
        why="Resuming a 3.1 install"
    elif [[ "${AWG_INSTALL_STATE_AT_START:-}" == 2 && -n "${AWG_PROTOCOL_FALLBACK:-}" ]]; then
        # The fallback 2.0 set is probed at step 3; a resume after it (other
        # tools or module, regeneration by configuration flags) would otherwise
        # reach the step 6 keys unchecked. Found by review.
        why="Resuming an install after the fallback to 2.0"
    else
        return 0
    fi
    local st=""
    [[ -f "$STATE_FILE" ]] && st=$(cat "$STATE_FILE" 2>/dev/null)
    if [[ "$st" =~ ^[0-9]+$ ]] && (( st > 3 )); then
        log "${why}: going back from step $st to step 3."
        update_state 3
    fi
}

# _awg_switch_params : the full obfuscation parameter set for the new generation
# when an unfinished install changes its generation. generate_awg_params takes
# the preset only from CLI_PRESET and falls back to default, so the preset saved
# in the init (mobile, say) is lent to the call by a TEMPORARY assignment. It must
# not be written into CLI_PRESET: the --no-cps logic in initialize_setup reads
# CLI_PRESET as "the operator set a preset" and would bring CPS back despite a
# saved NO_CPS=1. Saved Jc/Jmin/Jmax are not carried over: the set is generated
# anew from the preset, and explicit --jc/--jmin/--jmax of this run apply as usual.
_awg_switch_params() {
    CLI_PRESET="${CLI_PRESET:-${AWG_PRESET:-default}}" generate_awg_params
}

# _awg_resolve_i1_pin : decide which I1 is pinned (AWG_I1_PIN, issue #196).
# --i1 sets the pin. --no-cps and an explicit --preset/--jc/--jmin/--jmax without
# --i1 drop it: that is how they already treat NO_CPS, and what #196 was told
# (they regenerate the whole set, I1 included). Without those flags the pin read
# from init stays. Called before the set is generated, so that
# generate_awg_params sees the final value.
_awg_resolve_i1_pin() {
    if [[ "${CLI_I1_SET:-0}" -eq 1 ]]; then
        AWG_I1_PIN="${CLI_I1-}"
    elif [[ "${CLI_NO_CPS:-0}" -eq 1 || -n "${CLI_PRESET:-}" || -n "${CLI_JC:-}" \
            || -n "${CLI_JMIN:-}" || -n "${CLI_JMAX:-}" ]]; then
        if [[ -n "${AWG_I1_PIN:-}" ]]; then
            log_warn "The I1 pinned by --i1 (${AWG_I1_PIN}) is dropped: --no-cps, --preset, --mobile, --jc, --jmin and --jmax reset it. To keep it, add --i1 to this command."
        fi
        AWG_I1_PIN=''
    fi
}

# _awg31_resolve_protocol : settle the installation generation and, when the
# third line is requested, run the environment through the gate (stage pre).
# Arg $1: the installation state from _awg_install_state: 0 - new, 1 - existing
# (the generation is locked), 2 - unfinished (step 6 not passed, no profiles).
# Mutates the globals AWG_PROTOCOL and AWG_GEN_SWITCHED (1 - the generation of an
# unfinished install was changed by the flag). On a gate refusal or a bad flag
# value it ends the installation through die.
#
# 🔴 Split out into its own function for testability, not for looks: inside
# initialize_setup this logic would sit amid four hundred lines with no test at
# all, while it IS the protective contour this phase exists for. Here bats calls
# it directly.
# 🔴 The state is passed as an ARGUMENT even though bash would hand it over
# through the caller's dynamic scope. The implicit link would survive a rename
# in the caller silently, and the function would start treating every install as
# new - that is, allowing a generation change where profiles are already handed
# out.
_awg31_resolve_protocol() {
    local install_state="${1-}" _gen_from="${AWG_PROTOCOL:-}"
    # Only from here: the switch mark is never inherited from the environment.
    AWG_GEN_SWITCHED=0

    # 🔴 The argument is checked, not assumed. [[ "$x" -eq 1 ]] is equally
    # FALSE for an empty string and for an unknown word, i.e. "this install
    # is new", and the requested generation would overwrite the marker
    # where profiles are already handed out. A caller bug must not turn
    # into permission.
    case "$install_state" in
        0|1|2) : ;;
        *) die "_awg31_resolve_protocol: the installation state must be 0, 1 or 2, got '${install_state}'. This is an internal installer error, please report it." ;;
    esac

    if [[ "$CLI_PROTOCOL_SET" -eq 1 ]]; then
        case "$CLI_PROTOCOL" in
            2.0|3.1) : ;;
            *) die "--protocol='${CLI_PROTOCOL}': only 2.0 and 3.1 are allowed. An empty value usually means a missing argument: write --protocol=2.0 or --protocol 2.0." ;;
        esac
        if [[ "$install_state" -eq 2 ]]; then
            # The install has not reached step 6: there is no server config, no
            # keys and no profiles, nothing to hand out again. A generation change
            # here means regenerating the parameters and repeating the steps from
            # the third, not reissuing other people's configs. Loudly, but AFTER
            # the gate (at the end of the function): announcing a change the gate
            # then refuses would be wrong.
            if [[ "$CLI_PROTOCOL" != "$AWG_PROTOCOL" ]]; then
                AWG_PROTOCOL="$CLI_PROTOCOL"
                AWG_GEN_SWITCHED=1
            else
                log "The requested generation ${CLI_PROTOCOL} matches the generation of the installation under way."
            fi
            # An explicit choice: the generation is no longer "by default", and
            # the reason of an earlier fallback, if any, no longer applies.
            AWG_PROTOCOL_SOURCE="explicit"
            AWG_PROTOCOL_FALLBACK=""
        elif [[ "$install_state" -eq 1 ]]; then
            # 🔴 The flag does NOT change the generation of an existing install,
            # and staying silent about that is not an option. Changing the
            # generation in place means reissuing EVERY client profile and handing
            # them out again; doing it in passing from a flag would void other
            # people's distributed configs without asking. The marker of "existing"
            # is a trace of step 6 or of a live interface (see _awg_install_state),
            # not whether the service runs: --force on top of a working install
            # lands here too, and rightly so - profiles are already out there.
            # 🔴 A REFUSAL, NOT A WARNING. Carrying on with the previous
            # generation would hand the person something OTHER than what
            # they asked for, and the warning about it would drown in a long
            # installation log. That is exactly the silent substitution the
            # rest of this code exists to prevent.
            if [[ "$CLI_PROTOCOL" != "$AWG_PROTOCOL" ]]; then
                local _why _way _blk _blk_rc
                # Without the init, state 1 means "traces of an earlier install are
                # left", and 2.0 in AWG_PROTOCOL is then only how a missing file
                # reads: quoting a marker in it would describe a file that is not there.
                if [[ -f "$CONFIG_FILE" ]]; then
                    _why="the installation is marked as generation ${AWG_PROTOCOL} (the AWG_PROTOCOL marker in $CONFIG_FILE) and has already reached step 6 (server keys, a server config, profiles or a live awg0 exist), or that could not be ruled out. The generation of such an install does not change in place: if profiles are handed out, it means reissuing EVERY client profile and handing them out again"
                    _way="Drop the flag to continue on ${AWG_PROTOCOL}, or remove the installation (sudo bash $0 --uninstall) and install again with --protocol=${CLI_PROTOCOL}."
                else
                    _why="the settings file $CONFIG_FILE is missing, but traces of an earlier installation are left (the state file, a server config, keys, client files or a live awg0 interface) or their absence could not be confirmed, and the installer cannot tell which profiles were already handed out"
                    _way="Remove the installation (sudo bash $0 --uninstall) and install again with --protocol=${CLI_PROTOCOL}."
                fi
                # Advising to remove the installation for 3.1 is honest only if 3.1
                # is reachable here at all. Stage pre has no side effects
                # (architecture, kernel, whether the third-line path is open), so
                # asking it before the refusal is cheap; otherwise the person would
                # wipe a working server and the new install would be refused by
                # the same gate.
                if [[ "$CLI_PROTOCOL" == "3.1" ]]; then
                    _blk=$(awg31_environment_blocker pre); _blk_rc=$?
                    if [[ -n "$_blk" || "$_blk_rc" -ne 0 ]]; then
                        [[ -n "$_blk" ]] || _blk="internal_error"
                        log "3.1 environment gate (pre) on the existing-install refusal: reason code '${_blk}', exit code ${_blk_rc}."
                        _way="Do not remove the installation for 3.1: $(_awg31_blocker_message "$_blk")"
                    fi
                fi
                die "--protocol=${CLI_PROTOCOL} cannot be carried out on this server: ${_why}. ${_way}"
            else
                log "The requested generation ${CLI_PROTOCOL} matches the generation of this installation."
                # A matching flag is an explicit choice too: the report must not
                # call such a generation "default" or "fallback".
                AWG_PROTOCOL_SOURCE="explicit"
                AWG_PROTOCOL_FALLBACK=""
            fi
        else
            AWG_PROTOCOL="$CLI_PROTOCOL"
            AWG_PROTOCOL_SOURCE="explicit"
            AWG_PROTOCOL_FALLBACK=""
            log "Generation for the new installation set by flag: ${AWG_PROTOCOL}."
        fi
    elif [[ "$install_state" -eq 0 ]]; then
        # States 1 and 2 without the flag keep the generation read by
        # awg_installed_protocol: a resume after reboot does not repeat the flag,
        # and an unfinished 3.1 install would silently become the default
        # generation.
        # 🔴 The default of a NEW install and the rule for reading the marker are
        # DIFFERENT things and must not share a line. awg_installed_protocol has
        # to read a missing marker as 2.0 forever: that is how every install made
        # before the marker existed is marked, and changing it would declare them
        # third-line after the fact. The new-install default is 3.1 since v6.0.0.
        AWG_PROTOCOL="$PROTOCOL_DEFAULT"
        AWG_PROTOCOL_SOURCE="default"
        AWG_PROTOCOL_FALLBACK=""
    fi
    # States 1 and 2 without the flag keep the source and the fallback reason
    # from the init (checked by initialize_setup). An empty source with a 3.1
    # marker forbids the fallback: not knowing whether 3.1 was chosen, we must
    # not downgrade.

    # ── Environment gate, stage pre ──────────────────────────────────────────
    # Called ONLY when the third line is requested. On an ordinary 2.0 install
    # the gate is useless and harmful: it would run the tools probe and could
    # refuse someone who never wanted the third line.
    # Stage pre runs at step 0 - before packages are installed, sysctl is
    # touched and the machine reboots. (The working directory, the log and the
    # lock file already exist by then: those are our own files, not changes to
    # the system. Correction from external review 9 sep: the earlier wording,
    # "before the first change to the system", claimed more than was true.)
    if [[ "$AWG_PROTOCOL" == "3.1" ]]; then
        local _awg31_blocker _awg31_rc
        _awg31_blocker=$(awg31_environment_blocker pre); _awg31_rc=$?
        # ── Fallback to 2.0, stage pre ──
        # Only if 3.1 was NOT chosen (the default), the install is new or has not
        # reached step 6 (no profiles - nothing to downgrade) and the reason is
        # from the known set, with the gate answering normally. An explicit
        # --protocol=3.1, an existing install, an empty source, a gate failure -
        # the refusal below, as before. At step 0 the parameters are not
        # generated yet (new install) or will be regenerated from the saved J
        # (unfinished install, AWG_AUTO_FALLBACK).
        if (( _awg31_rc == 0 )) && [[ "${AWG_PROTOCOL_SOURCE:-}" == "default" ]] \
           && [[ "$install_state" -eq 0 || "$install_state" -eq 2 ]] \
           && _awg31_code_in "$_awg31_blocker" "$AWG31_FALLBACK_PRE_CODES"; then
            log "3.1 environment gate (pre): reason code '${_awg31_blocker}', the generation was not chosen - falling back to 2.0."
            _awg31_announce_fallback "$_awg31_blocker"
            AWG_PROTOCOL="2.0"
            AWG_PROTOCOL_FALLBACK="$_awg31_blocker"
            if [[ "$install_state" -eq 2 ]]; then AWG_AUTO_FALLBACK=1; fi
            return 0
        fi
        # An existing install (profiles may be out): the resolver refuses it the
        # --protocol=2.0 advice, so the refusal is built separately - reason,
        # repair, removal as the last resort, and a failure of the gate itself is
        # no reason to remove anything.
        if [[ "$install_state" -eq 1 ]] && [[ -n "$_awg31_blocker" || "$_awg31_rc" -ne 0 ]]; then
            log "3.1 environment gate (pre) for an existing install: reason code '${_awg31_blocker:-none}', exit code ${_awg31_rc}."
            die "$(_awg31_existing_refusal "$_awg31_blocker" "$_awg31_rc")"
        fi
        if [[ -n "$_awg31_blocker" ]]; then
            log "3.1 environment gate (pre): reason code '${_awg31_blocker}', exit code ${_awg31_rc}."
            die "$(_awg31_blocker_message "$_awg31_blocker")"
        fi
        # 🔴 A GATE THAT COULD NOT ANSWER IS NOT PERMISSION. Empty output means
        # "the third line is allowed", and looking at the output alone is not
        # enough: a call that failed prints nothing either, and its silence
        # would read as "yes". So the status is checked separately from the
        # output. Found by external review 9 sep 2026.
        if (( _awg31_rc != 0 )); then
            die "The environment gate could not determine whether this machine fits the AmneziaWG 3.1 profile (exit code ${_awg31_rc}, no reason given). Without an answer we do not ship the third line. Install with --protocol=2.0 and report this."
        fi
    fi

    # The default-generation notice - before the init is written and before
    # step 1, with no question and no pause (owner decision 27 sep): whoever has
    # a router or an old client can stop before the system is changed.
    if [[ "$install_state" -eq 0 && "$AWG_PROTOCOL" == "3.1" && "${AWG_PROTOCOL_SOURCE:-}" == "default" ]]; then
        log_warn "The default generation is AmneziaWG 3.1 (if the tools or the module turn out unable to run it, the installer installs 2.0 or stops and explains why). If your clients include a router without 3.1 support in its firmware (stock Keenetic, OpenWrt with an old amneziawg package), stable Hiddify or apps that are not updated - stop now (Ctrl+C) and run with --protocol=2.0."
    fi

    if (( AWG_GEN_SWITCHED )); then
        log_warn "The installation is not finished (step 6 has not produced anything yet: no server keys, no profiles): the generation changes ${_gen_from} -> ${AWG_PROTOCOL} by the --protocol flag. The obfuscation parameters will be generated anew, and the installation resumes from step 3 (or from an earlier step if it has not got that far)."
    fi
}

check_free_space() {
    log "Checking disk space..."
    local req=2048
    local avail
    avail=$(df -m / | awk 'NR==2 {print $4}')
    if [[ -z "$avail" ]]; then
        log_warn "Failed to determine free space."
        return 0
    fi
    if [ "$avail" -lt "$req" ]; then
        log_warn "Available $avail MB. Recommended >= $req MB."
        if [[ "$AUTO_YES" -eq 0 ]]; then
            read -rp "Continue? [y/N]: " confirm < /dev/tty
            if ! [[ "$confirm" =~ ^[[:space:]]*[Yy]([Ee][Ss])?[[:space:]]*$ ]]; then die "Cancelled."; fi
        else
            log "Continuing with $avail MB (--yes)."
        fi
    else
        log "Free: $avail MB (OK)"
    fi
}

check_port_availability() {
    local port=$1
    log "Checking port $port..."
    local proc
    proc=$(ss -lunp | grep ":${port} ")
    if [[ -n "$proc" ]]; then
        log_error "Port ${port}/udp already in use! Process: $proc"
        return 1
    else
        log "Port $port/udp is free."
        return 0
    fi
}

install_packages() {
    local packages=("$@")
    local to_install=()
    local pkg
    log "Checking packages: ${packages[*]}..."
    for pkg in "${packages[@]}"; do
        if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed"; then
            to_install+=("$pkg")
        fi
    done
    if [ ${#to_install[@]} -eq 0 ]; then
        log "All packages already installed."
        return 0
    fi
    log "Installing: ${to_install[*]}..."
    if [[ "${_APT_UPDATED:-0}" -eq 0 ]]; then
        # C4: a hard apt_update_tolerant failure (GPG / binary-repo network / OOM)
        # is NOT source noise but a real error; continuing on a stale cache is not
        # safe (contract line ~138, same as callers 1975/2108). die aborts the
        # install, so _APT_UPDATED=1 is set only on success - otherwise a later
        # install_packages call in this session would silently skip the update.
        apt_update_tolerant || die "apt update error."
        _APT_UPDATED=1
    fi
    # apt output is copied to a temp file: on failure its tail goes to the
    # install log, otherwise the log holds only "Package installation error"
    # and the cause (network, dependencies, dpkg) stays on screen (I#368). With
    # output not going to a terminal apt prints a WARNING about its unstable
    # CLI: Disable-Script-Warning drops it, otherwise every install shows it.
    local _aout _arc
    if _aout="$(mktemp 2>/dev/null)"; then
        _install_temp_files+=("$_aout")
    else
        _aout=/dev/null
    fi
    DEBIAN_FRONTEND=noninteractive apt -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -o Apt::Cmd::Disable-Script-Warning=true install -y "${to_install[@]}" 2>&1 | tee "$_aout"
    _arc=${PIPESTATUS[0]}
    if [[ "$_arc" -ne 0 ]]; then
        if [[ "$_aout" != /dev/null ]]; then
            { echo "--- apt install (exit $_arc), last 40 lines of output ---"; tail -n 40 "$_aout"; } >> "$LOG_FILE" 2>/dev/null || true
        else
            log_warn "Could not create a temp file: the apt output did not reach the log, it is only on screen above."
        fi
        # Fallback (only on the PPA/DKMS path of step 2, flag _AWG_KMOD_T1).
        # Enabled by FACT: the amneziawg-dkms package is in dpkg (unpacked or
        # half-configured), not "it was in the requested list" - configuring
        # can also fail while another package is installed. Typical causes:
        # kernel 7.0.0-38 and later (the PPA module source does not handle the
        # udp_tunnel backport; the helper applies fix #218), or 6.8 headers
        # built with gcc-13 left over after an in-place upgrade from 24.04
        # (v5.13.0). The helper fixes the source and builds the module
        # (--repair); exit 1 means the running kernel has its module but
        # another kernel has not (the v5.13.0 case), and the install goes on
        # with a warning. --finish configures the packages: it refuses to make
        # an unfinished kernel without the module bootable. Then every
        # requested package is checked to be really installed: a successful
        # configure does not prove that (apt may have failed before
        # downloading).
        if [[ "${_AWG_KMOD_T1:-0}" -eq 1 && -x "$AWG_ENSURE_HELPER" ]] \
                && _pkg_present amneziawg-dkms; then
            log_warn "apt install did not complete - repairing the AmneziaWG module (source and build)..."
            local _hout _hrc _frc=1 _bad _stuck _lost
            if _hout="$(mktemp)"; then
                _install_temp_files+=("$_hout")
            else
                log_warn "Could not create a temporary file: the exact reason of a module failure cannot be named."
                _hout=/dev/null
            fi
            "$AWG_ENSURE_HELPER" --repair 2>&1 | tee "$_hout"
            _hrc=${PIPESTATUS[0]}
            if [[ "$_hrc" -le 1 ]]; then
                "$AWG_ENSURE_HELPER" --finish 2>&1 | tee -a "$_hout"
                _frc=${PIPESTATUS[0]}
            fi
            # The helper's output goes to the install log too: on screen it scrolls away.
            if [[ "$_hout" != /dev/null ]]; then
                { echo "--- amneziawg-ensure-module ---"; cat "$_hout"; } >> "$LOG_FILE" 2>/dev/null || true
            fi
            _bad=$(sed -n 's/.*kernel \([^ :]*\): NOT built.*/\1/p' "$_hout" 2>/dev/null | sort -u | tr '\n' ' ')
            if [[ "$_hrc" -eq 1 ]]; then
                if [[ -n "$_bad" ]]; then
                    log_warn "The module is built for the running kernel but not for: ${_bad}- booting such a kernel leaves the server without the tunnel."
                elif [[ "$_hout" == /dev/null ]]; then
                    log_warn "The running kernel has its module, but the helper reported a failure, details above."
                else
                    log_warn "The running kernel has its module, but the helper reported a failure (the source fix or depmod), details above: a later kernel update may fail to build the module again."
                fi
            fi
            if [[ "$_hrc" -le 1 && "$_frc" -eq 0 ]] && _pkgs_installed_ok "${to_install[@]}"; then
                log "Module built for $(uname -r), packages configured."
                # What does not stop the configuration but matters before a reboot.
                grep -E 'already configured kernel\(s\) without|headers link .* is broken' "$_hout" 2>/dev/null \
                    | while IFS= read -r _line; do _line=${_line#\[*\] }; log_warn "Before a reboot: ${_line#\[*\] }"; done
                log "Packages installed."
                return 0
            fi
            # The known issue is the reason only when the running kernel got no
            # module (exit 2); otherwise something else stopped the install.
            _bad=$(sed -n 's/.*kernel \([^ :]*\): NOT built \[known-issue:kernel-70-udp-tunnel\].*/\1/p' "$_hout" 2>/dev/null | sort -u | tr '\n' ' ')
            _stuck=$(sed -n 's/.*unfinished kernel(s) without the AmneziaWG module: //p' "$_hout" 2>/dev/null | tail -n 1)
            if [[ "$_hrc" -le 1 && "$_frc" -ne 0 && -n "$_stuck" ]]; then
                die "Packages not configured: configuring would make a kernel without the AmneziaWG module bootable (${_stuck}). If that kernel has no headers, install them (linux-headers-<version>); if it has, the build error is above; then run: sudo bash $0 --repair-module, or remove that kernel."
            fi
            # Configuring went through but took the module away from other
            # kernels, and it did not come back, or the build pass after it
            # failed.
            _lost=$(sed -n 's/.*ERROR: packages are configured, but //p' "$_hout" 2>/dev/null | tail -n 1)
            if [[ "$_hrc" -le 1 && "$_frc" -ne 0 && -n "$_lost" ]]; then
                die "Packages are configured, but restoring the AmneziaWG module after configuring did not complete (${_lost%%;*}). The reason is above; run: sudo bash $0 --repair-module"
            fi
            if [[ "$_hrc" -eq 2 && -n "$_bad" ]]; then
                die "The AmneziaWG module did not build for kernel ${_bad% }: the kernel changed setup_udp_tunnel_sock and this module source does not handle it. The fix the helper applies did not apply to it; why is in the source lines above (the source differs from the tested one, the fix is disabled by --revert, or it failed to apply). Options: a kernel without this change (on Ubuntu 24.04, plain linux-generic instead of HWE) or a fixed module in the PPA. Details: ADVANCED.en.md, section kernel-70-backport-adv."
            fi
        fi
        die "Package installation error."
    fi
    log "Packages installed."
}

cleanup_apt() {
    log "Cleaning apt..."
    apt-get clean || log_warn "apt-get clean error"
    rm -rf /var/lib/apt/lists/* || log_warn "rm /var/lib/apt/lists/* error"
    log "apt cache cleared."
}

configure_ipv6() {
    if [[ "$CLI_DISABLE_IPV6" != "default" ]]; then
        DISABLE_IPV6=$CLI_DISABLE_IPV6
        log "IPv6 from CLI: $DISABLE_IPV6"
    elif [[ "$AUTO_YES" -eq 1 ]]; then
        DISABLE_IPV6=1
        log "IPv6 disabled (--yes, default)."
    else
        read -rp "Disable IPv6 (recommended)? [Y/n]: " dis_ipv6 < /dev/tty
        if [[ "$dis_ipv6" =~ ^[Nn]$ ]]; then
            DISABLE_IPV6=0
        else
            DISABLE_IPV6=1
        fi
    fi
    export DISABLE_IPV6
    log "IPv6 disable: $(if [ "$DISABLE_IPV6" -eq 1 ]; then echo 'Yes'; else echo 'No'; fi)"
}

# Debian with ifupdown: when /etc/network/interfaces, interfaces.d or a file
# pulled in by source or source-directory has an `iface ... inet6` stanza
# (cloud-init writes one when the hoster provides IPv6, Hetzner for one),
# disable_ipv6=1 breaks the network at boot: ifup fails with "IPv6 is disabled
# on this device", networking.service fails and stops dhcpcd, and the server
# drops off the network once the DHCP lease runs out (measured on Hetzner
# Debian 13). So host IPv6 stays on here even with --disallow-ipv6.
# Netplan and systemd-networkd are out of scope, the function does not read
# their files.
# Arguments (for tests): the network config directory, the sysctl.d directory and the sysctl.conf file.
guard_ifupdown_ipv6() {
    local netdir="${1:-/etc/network}" sysdir="${2:-/etc/sysctl.d}" sysconf="${3:-/etc/sysctl.conf}"
    local f hit="" kw arg rest sf cleaned="" i=0 n=0 rc joined
    local -a files=() words=()
    local -A seen=()
    [[ "${DISABLE_IPV6:-1}" -eq 1 ]] || return 0
    files=("$netdir/interfaces" "$netdir"/interfaces.d/*)
    # Walk the files, following source and source-directory, nested ones
    # included. A relative path is tried from the network config directory and
    # from the including file's directory: an extra file is harmless, a missed
    # one is not. Repeats are skipped; the cap of 256 files stops the queue
    # from growing without end.
    while (( i < ${#files[@]} && n < 256 )); do
        f="${files[i]}"
        i=$((i + 1))
        [[ -f "$f" ]] || continue
        [[ -z "${seen[$f]:-}" ]] || continue
        seen[$f]=1
        n=$((n + 1))
        rc=0
        # interfaces(5): a line that ends in a backslash goes on in the next
        # line. Join such lines before parsing, or IPv6 on the second physical
        # line (source, iface, address) would go unnoticed.
        # As in ifupdown (checked with ifquery on Debian 13): a comment does not
        # go on, and the join adds no space. $!N and ta instead of N and ba: the
        # last line has nothing to join, and with POSIXLY_CORRECT a bare N at the
        # end of the file would drop the line itself.
        joined=$(sed ':a;/^[[:space:]]*#/b;/\\$/{$!N;s/\\\n//;ta}' "$f" 2>/dev/null) || rc=2
        [[ "$rc" -ne 0 ]] || grep -qE '^[[:space:]]*(iface[[:space:]]+[^[:space:]]+[[:space:]]+inet6([[:space:]]|$)|(address|gateway)[[:space:]]+[0-9A-Fa-f]*:[0-9A-Fa-f:.]*(/[0-9]+)?([[:space:]]|$)|(pre-up|up|post-up)[[:space:]](.*[^[:alnum:]_.-])?ip[[:space:]]+([^[:space:]]+[[:space:]]+)*(-6|-f[a-z]*[[:space:]]+inet6|--family[[:space:]]+inet6)([[:space:]]|$)|(pre-up|up|post-up)[[:space:]].*(::|([0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}))' <<< "$joined" || rc=$?
        if [[ "$rc" -eq 0 ]]; then
            hit="$f"
            break
        elif [[ "$rc" -gt 1 ]]; then
            # Could not read it - assume IPv6 is there: an error in that direction is safe.
            hit="$f"
            log_warn "Could not read $f while looking for IPv6 settings, assuming IPv6 is configured there."
            break
        fi
        while read -r kw rest; do
            read -r -a words <<< "$rest"
            set --
            for arg in "${words[@]}"; do
                if [[ "$arg" == /* ]]; then
                    set -- "$@" "$arg"
                else
                    set -- "$@" "$netdir/$arg" "${f%/*}/$arg"
                fi
            done
            for arg in "$@"; do
                case "$kw" in
                    source) for sf in $arg; do files+=("$sf"); done ;;
                    source-directory) for sf in $arg; do files+=("$sf"/*); done ;;
                esac
            done
        done < <(grep -E '^[[:space:]]*(source|source-directory)[[:space:]]' <<< "$joined")
    done
    # Hit the cap before reading everything - assume IPv6 is configured: an
    # error in that direction is safe, the other way the server loses the network.
    if [[ -z "$hit" && "$n" -ge 256 && "$i" -lt "${#files[@]}" ]]; then
        hit="$netdir"
        log_warn "Too many network config files (over 256), not all were checked for IPv6, assuming IPv6 is configured."
    fi
    [[ -n "$hit" ]] || { log_debug "ifupdown: no IPv6 settings found, files checked: $n"; return 0; }
    DISABLE_IPV6=0
    export DISABLE_IPV6
    log_warn "$hit configures IPv6 (an iface ... inet6 stanza, an IPv6 address or an ip -6 command). With IPv6 disabled, networking.service fails at boot and the server loses the network, either at once or when the DHCP address lease runs out. So IPv6 stays enabled, as with --allow-ipv6. The installer's UFW closes inbound IPv6 except SSH and the VPN port; with --no-tweaks that is up to your own firewall. To disable IPv6 completely, remove IPv6 (inet6 stanzas, IPv6 addresses, ip -6 commands) from the network config and run the installer with --force --disallow-ipv6."
    # Step 1 of an earlier run may have written the IPv6 switch-off already
    # (old versions wrote it to /etc/sysctl.conf too). A resumed install does
    # not repeat step 1, so the lines go here.
    for sf in "$sysdir/99-amneziawg-security.conf" "$sysdir/99-amneziawg-forwarding.conf" "$sysconf"; do
        [[ -f "$sf" ]] || continue
        grep -qE '^net\.ipv6\.conf\.(all|default|lo)\.disable_ipv6[[:space:]]*=[[:space:]]*1[[:space:]]*$' "$sf" || continue
        if sed -i --follow-symlinks -E '/^net\.ipv6\.conf\.(all|default|lo)\.disable_ipv6[[:space:]]*=[[:space:]]*1[[:space:]]*$/d' "$sf"; then
            cleaned+="${cleaned:+, }$sf"
        else
            die "Could not remove the IPv6 switch-off from $sf: with it the server loses the network after a reboot. Delete the net.ipv6.conf.*.disable_ipv6 = 1 lines from the file and run the installer again."
        fi
    done
    [[ -z "$cleaned" ]] || log_warn "Removed the IPv6 switch-off left by an earlier run from: $cleaned. Reboot the server after the install: until then the network runs degraded and the DHCP client may be stopped."
}

# Detect whether the VPS has native IPv6.
# Native IPv6 = a globally routable address (NOT ULA fc00::/7, NOT link-local
# fe80::) AND a default IPv6 route. Either condition alone is insufficient:
#   - a global address without a default route -> no IPv6 internet egress (a client
#     with ::/0 would black-hole);
#   - a ULA (fddd::/...) has global scope to `ip` but is not internet-routable.
# Echo 1 only when both conditions hold, otherwise 0.
detect_native_ipv6() {
    local have_addr=0 have_route=0
    if ip -6 addr show scope global 2>/dev/null \
        | grep -oP 'inet6\s+\K[0-9a-fA-F:]+' \
        | grep -qviE '^(fc|fd)'; then
        have_addr=1
    fi
    if ip -6 route show default 2>/dev/null | grep -q .; then
        have_route=1
    fi
    if [[ "$have_addr" -eq 1 && "$have_route" -eq 1 ]]; then
        echo 1
    else
        echo 0
    fi
}

configure_ipv6_tunnel() {
    if [[ "$CLI_ALLOW_IPV6_TUNNEL" -eq 1 ]]; then
        ALLOW_IPV6_TUNNEL=1
    elif [[ -z "${ALLOW_IPV6_TUNNEL:-}" ]]; then
        ALLOW_IPV6_TUNNEL=0
    fi
    : "${IPV6_SUBNET:=fddd:2c4:2c4:2c4::/64}"
    # The routing mode 2 IPv6 sink prefix (AWG_V6_SINK_PREFIX in awg_common.sh;
    # the library is not there yet at step 0, a test checks the copies match). A
    # tunnel subnet inside it would make real client addresses indistinguishable
    # from sinks.
    local sink_prefix="fddd:2c4:2c4:ffff"
    if [[ "$ALLOW_IPV6_TUNNEL" -eq 1 ]]; then
        local _v6p="${IPV6_SUBNET%%::*}"
        _v6p="${_v6p,,}"
        if [[ "$_v6p" == "$sink_prefix" || "$_v6p" == "${sink_prefix}:"* ]]; then
            # A server that ALREADY sits in this prefix and has handed out
            # clients is not stopped: the subnet cannot change under live peers
            # (their IPv6 would stay in the old one), and unlike IPv4 there is no
            # IPv6 subnet change guard. A rerun makes nothing worse there, so a
            # warning. "Already sits" means exactly the server address (prefix
            # and length) this subnet would give: any other subnet, even inside
            # the sink, is a new change and is stopped as on a clean server.
            # Address is parsed without a pipeline: grep -m1 under pipefail could
            # cut its writer off and lose the address it found.
            local _cur_v6="" _want_v6 _addr_line _el
            local -a _addr_els=()
            if [[ -f "$SERVER_CONF_FILE" ]] && grep -q '^\[Peer\]' "$SERVER_CONF_FILE" 2>/dev/null; then
                _addr_line=$(sed -n 's/^[[:space:]]*Address[[:space:]]*=[[:space:]]*//p' "$SERVER_CONF_FILE" 2>/dev/null) || _addr_line=""
                IFS=',' read -ra _addr_els <<< "${_addr_line//$'\n'/,}"
                for _el in "${_addr_els[@]}"; do
                    _el="${_el//[[:space:]]/}"
                    if [[ "$_el" == *:* ]]; then _cur_v6="${_el,,}"; break; fi
                done
            fi
            _want_v6="${IPV6_SUBNET/::\//::1\/}"
            _want_v6="${_want_v6,,}"
            if [[ -n "$_cur_v6" && "$_cur_v6" == "$_want_v6" ]]; then
                log_warn "IPV6_SUBNET ($IPV6_SUBNET) overlaps the routing mode 2 prefix ${sink_prefix}::/64: real client IPv6 addresses look like sinks, regen and modify may drop them, and new clients with IPv6 will not be created. The subnet cannot change while clients exist; the clean path is --uninstall and an install with another ULA subnet."
            else
                die "IPV6_SUBNET ($IPV6_SUBNET) overlaps ${sink_prefix}::/64, which the installer keeps for routing mode 2. Set another ULA subnet in $CONFIG_FILE."
            fi
        fi
    fi
    # The IPv6 tunnel requires host IPv6 enabled. Override --disallow-ipv6 AND
    # actively re-enable IPv6 at runtime BEFORE detection/render: on an upgrade
    # from a default past install (IPv6 was runtime-disabled), the kernel hides
    # all IPv6 addresses, so detect_native_ipv6 would false-negative and a client
    # would be rendered with an IPv6 Address while the kernel has IPv6 off
    # (awg-quick restart can fail).
    if [[ "$ALLOW_IPV6_TUNNEL" -eq 1 ]]; then
        if [[ "$DISABLE_IPV6" -eq 1 ]]; then
            log_warn "--allow-ipv6-tunnel requires host IPv6 forwarding; overriding --disallow-ipv6 (DISABLE_IPV6=0)"
            DISABLE_IPV6=0
        fi
        sysctl -w net.ipv6.conf.all.disable_ipv6=0 >/dev/null 2>&1 || true
        sysctl -w net.ipv6.conf.default.disable_ipv6=0 >/dev/null 2>&1 || true
        sysctl -w net.ipv6.conf.lo.disable_ipv6=0 >/dev/null 2>&1 || true
    fi
    # Detect native IPv6 AFTER the runtime re-enable (cached in init for client render in Phase 4).
    SERVER_HAS_NATIVE_IPV6=$(detect_native_ipv6)
    if [[ "$ALLOW_IPV6_TUNNEL" -eq 1 && "$SERVER_HAS_NATIVE_IPV6" -eq 0 ]]; then
        log_warn "Native IPv6 not detected on VPS - the IPv6 tunnel will work peer-to-peer only, without IPv6 internet egress."
    fi
    export ALLOW_IPV6_TUNNEL IPV6_SUBNET SERVER_HAS_NATIVE_IPV6 DISABLE_IPV6
}

# Safe configuration loader (whitelist parser, no source/eval)
safe_load_config() {
    local config_file="${1:-$CONFIG_FILE}"
    if [[ ! -f "$config_file" ]]; then return 1; fi

    local line key value first_line=1
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$first_line" -eq 1 ]]; then
            line="${line#$'\xEF\xBB\xBF'}"
            first_line=0
        fi
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// /}" ]] && continue
        line="${line#export }"
        if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
            key="${BASH_REMATCH[1]}"
            value="${BASH_REMATCH[2]}"
            if [[ "$value" == \'*\' ]]; then
                value="${value#\'}"
                value="${value%\'}"
            elif [[ "$value" == \"*\" ]]; then
                value="${value#\"}"
                value="${value%\"}"
            fi
            case "$key" in
                OS_ID|OS_VERSION|OS_CODENAME|AWG_PORT|AWG_TUNNEL_SUBNET|\
                DISABLE_IPV6|ALLOWED_IPS_MODE|ALLOWED_IPS|AWG_ENDPOINT|AWG_MTU|\
                AWG_Jc|AWG_Jmin|AWG_Jmax|AWG_S1|AWG_S2|AWG_S3|AWG_S4|\
                AWG_H1|AWG_H2|AWG_H3|AWG_H4|AWG_I1|AWG_I1_PIN|AWG_I2|AWG_I3|AWG_I4|AWG_I5|AWG_PRESET|NO_TWEAKS|NO_CPS|NO_PSK|AWG_EXIT_IP|NO_PREBUILT|KEEP_PACKAGES|\
                AWG_APPLY_MODE|ALLOW_IPV6_TUNNEL|IPV6_SUBNET|SERVER_HAS_NATIVE_IPV6|PREV_AWG_PORT|CLIENT_ISOLATION|CLIENT_ISOLATION_NET|AWG_PROTOCOL|AWG_CPA|AWG_SERVER_NAME|CLIENT_DNS|CLIENT_IPV6_DIRECT|CLIENTS_SUBDIR|\
                AWG_PROTOCOL_SOURCE|AWG_PROTOCOL_FALLBACK)
                    export "$key=$value"
                    ;;
                *)
                    # A CLIENT_DNS line the parser did not recognise is named: otherwise
                    # new clients would silently get the default DNS.
                    if [[ "${key^^}" == CLIENT_DNS ]]; then log_warn "CLIENT_DNS line in $config_file not parsed: '$line'. Use the form export CLIENT_DNS='10.9.9.1' with no indent and no spaces around =. New clients will get the default DNS."; fi
                    # The same for CLIENT_IPV6_DIRECT: otherwise the line that switches the key
                    # off would silently not be read, and client IPv6 would keep going around the tunnel.
                    if [[ "${key^^}" == CLIENT_IPV6_DIRECT ]]; then log_warn "CLIENT_IPV6_DIRECT line in $config_file not parsed: '$line'. Use the form export CLIENT_IPV6_DIRECT=1 (or =0) with no indent and no spaces around =."; fi
                    ;;
            esac
        elif [[ "${line^^}" == *CLIENT_DNS* ]]; then
            log_warn "CLIENT_DNS line in $config_file not parsed: '$line'. Use the form export CLIENT_DNS='10.9.9.1' with no indent and no spaces around =. New clients will get the default DNS."
        elif [[ "${line^^}" == *CLIENT_IPV6_DIRECT* ]]; then
            log_warn "CLIENT_IPV6_DIRECT line in $config_file not parsed: '$line'. Use the form export CLIENT_IPV6_DIRECT=1 (or =0) with no indent and no spaces around =."
        fi
    done < "$config_file"
}

# Read a single key from config (for point queries)
safe_read_config_key() {
    local key="$1" config_file="${2:-$CONFIG_FILE}"
    local line first_line=1
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$first_line" -eq 1 ]]; then
            line="${line#$'\xEF\xBB\xBF'}"
            first_line=0
        fi
        line="${line%$'\r'}"
        line="${line#export }"
        if [[ "$line" =~ ^${key}=(.*)$ ]]; then
            local value="${BASH_REMATCH[1]}"
            if [[ "$value" == \'*\' ]]; then
                value="${value#\'}"
                value="${value%\'}"
            elif [[ "$value" == \"*\" ]]; then
                value="${value#\"}"
                value="${value%\"}"
            fi
            echo "$value"
            return 0
        fi
    done < "$config_file"
    return 1
}

# awg_installed_protocol : the INSTALLATION's generation, from the AWG_PROTOCOL
# marker in awgsetup_cfg.init (already loaded by safe_load_config). Prints '2.0'
# or '3.1'.
# 🔴 A missing field IS 2.0, not "unknown": that is what every install made
# before the marker existed looks like, and any other answer could silently
# change its generation. Any other value is a failure (code 1) with NO output
# and no quiet default: a corrupt marker on a third-line server would otherwise
# (once regen consults the marker) make regen hand out second-line profiles that
# silently fail to connect. The
# caller prints the error text: the function body is identical in all four
# copies (RU/EN, shared library/installer), and the parity test checks that.
# Optional argument: path to the init file. With it the file is checked
# fail-closed by one anchored grep without a pipeline (a pipeline under pipefail
# took SIGPIPE on a large file and switched the guard off): a line of the form
# "AWG_PROTOCOL =" in any case with an empty value (the field did not parse:
# indentation, spaces around '=', broken quotes; or it was written empty) is a
# corrupt marker, not a missing one; two or more such lines are corrupt too
# (which one is true cannot be guessed). Both fail, or a corrupt marker would
# quietly read as 2.0.
# 🔴 The pattern allows a leading BOM ON PURPOSE: safe_load_config parses such a
# line, so the guard has to see it too. Without that, a corrupt marker behind a
# BOM (a file that went through a Windows editor) did not match the pattern, the
# guard read the marker as absent and answered 2.0 - exactly the silent
# substitution it is written against. For the same reason a second marker line
# did not match when the first carried a BOM, so a duplicate passed as a single
# marker.
# 🔴 grep's exit codes are not interchangeable: 1 means no match (normal), 2 and
# above mean grep itself failed (a regular file that cannot be read). The
# former '|| n=0' form equated them and turned a failure into "no
# marker", that is, into a confident 2.0. A read error now refuses as well.
# 🔴 grep only ever gets a regular file (-f): on a FIFO it would wait for a
# writer forever, on /dev/zero it would read without end. A missing path and a
# non-regular file in place of the init never reach grep and read as "no
# marker", so the -f check must stay. In manage such an init never reaches the
# function: check_dependencies refuses it earlier. The installer treats it as
# absent at step 0 and calls the function with the same path; the -f check is
# what gives it 2.0 instead of a hang.
awg_installed_protocol() {
    local cfg="${1:-}" n=0 _rc=0 _bom=$'\xef\xbb\xbf'
    if [[ -n "$cfg" && -f "$cfg" ]]; then
        n=$(grep -ciE "^(${_bom})?[[:space:]]*(export[[:space:]]+)?AWG_PROTOCOL[[:space:]]*=" "$cfg")
        _rc=$?
        if [[ "$_rc" -ge 2 ]]; then
            return 1
        fi
        [[ "$_rc" -eq 0 ]] || n=0
        if [[ "$n" -gt 1 ]]; then
            return 1
        fi
    fi
    case "${AWG_PROTOCOL:-}" in
        "")
            if [[ "$n" -ge 1 ]]; then
                return 1
            fi
            echo "2.0" ;;
        2.0) echo "2.0" ;;
        3.1) echo "3.1" ;;
        *)   return 1 ;;
    esac
}

# 0 turns junk packets off: the kernel module (src/send.c) and amneziawg-go
# simply send none at Jc = 0. Leading zeros are refused: '08' is read as octal
# in arithmetic and crashes the check, and '01' used to go into the config as is.
# The ceiling is 122, not 128: amneziawg-go sends the junk packets, I1-I5 and the
# handshake packet in one batch of 128 packets and crashes on the first handshake
# when it overflows (amneziawg-go#111, details at awg_jc_go_overflow in
# awg_common.sh). 122 leaves room for all five I.
validate_jc_value() {
    local v="$1"
    [[ "$v" =~ ^(0|[1-9][0-9]{0,2})$ ]] && [[ "$v" -le 122 ]]
}

# _awg_saved_jc_guard : an unfinished first install whose init holds a Jc over
# 122 (saved by a version whose ceiling was 128). There are no profiles yet, so
# such a set is not carried through: stop and name the fix, because clients on
# amneziawg-go crash with it. Leaves alone a finished install (its source is the
# live awg0.conf, which the step 6 validator warns about), an explicit --jc or
# --preset of this run (the generator sets the values and validate_jc_value
# checks --jc), a generation switch (J are generated anew) and a non-number.
# --jmin/--jmax regenerate the set too, and Jc then comes from the preset, not the
# init; but on an automatic fallback _awg_fallback_params carries the saved Jc
# through CLI_JC, so there they do not exempt the run. State 1 (any step 6 trace,
# or doubt) is left out on purpose: profiles may already be out, and stopping to
# demand a new --jc would regenerate the whole set under them. There the step 6
# validator and the profile render still warn.
_awg_saved_jc_guard() {
    [[ "${AWG_INSTALL_STATE_AT_START:-}" == 2 ]] || return 0
    [[ -z "${CLI_JC:-}" && -z "${CLI_PRESET:-}" && "${AWG_GEN_SWITCHED:-0}" != 1 ]] || return 0
    if [[ -n "${CLI_JMIN:-}${CLI_JMAX:-}" && "${AWG_AUTO_FALLBACK:-0}" != 1 ]]; then return 0; fi
    # Spaces are stripped: an init line may carry a trailing space, the value
    # goes into the config with it, and the validator trims it there.
    local j="${AWG_Jc:-}"
    j="${j//[[:space:]]/}"
    [[ "$j" =~ ^[0-9]+$ ]] || return 0
    j="${j#"${j%%[!0]*}"}"
    validate_jc_value "${j:-0}" && return 0
    die "$CONFIG_FILE holds Jc=$AWG_Jc and the install is not finished yet. The Jc ceiling is now 122: together with I1-I5 a larger Jc can overflow the batch of 128 packets, and clients on amneziawg-go crash on the first handshake (amneziawg-go#111). Run the installer with a safe value, for example --jc=6, or with --preset=default: there are no profiles yet, so a new set disconnects nobody."
}

validate_junk_size() {
    local v="$1"
    [[ "$v" =~ ^[0-9]+$ ]] && [[ "$v" -ge 0 ]] && [[ "$v" -le 1280 ]]
}

validate_port() {
    local port="$1"
    # ^[1-9][0-9]{0,4}$ forbids leading zeros ('0080' would otherwise be parsed as
    # octal in arithmetic and slip past the range check) and bounds the length:
    # without a limit 64-bit (( )) arithmetic wraps, so 2^64+51820 would pass the
    # range check. Comparison uses plain decimal.
    if ! [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )); then
        die "Invalid port: '$port'. Allowed range: 1-65535."
    fi
}

validate_subnet() {
    local subnet="$1" o
    # Self-contained (step 0, BEFORE awg_common.sh is downloaded): does not use
    # _valid_ipv4/_cidr_bounds. Octets without leading zeros ('010...' would
    # otherwise be parsed as octal).
    if ! [[ "$subnet" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})/([0-9]{1,2})$ ]]; then
        die "Invalid subnet: '$subnet'. Expected CIDR /16-/30, e.g. 10.9.0.0/16."
    fi
    local a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}" c="${BASH_REMATCH[3]}" d="${BASH_REMATCH[4]}" prefix="${BASH_REMATCH[5]}"
    for o in "$a" "$b" "$c" "$d"; do
        (( 10#$o <= 255 )) || die "Invalid subnet: '$subnet'. Octet out of range 0-255."
    done
    (( 10#$prefix >= 16 && 10#$prefix <= 30 )) || die "Invalid subnet: '$subnet'. Only /16-/30 masks are supported."
    # Inline arithmetic: the address must be network or network+1.
    local ip=$(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))
    local mask=$(( (0xFFFFFFFF << (32 - 10#$prefix)) & 0xFFFFFFFF ))
    local network=$(( ip & mask ))
    local n1=$(( network + 1 ))
    local srv="$(( (n1 >> 24) & 255 )).$(( (n1 >> 16) & 255 )).$(( (n1 >> 8) & 255 )).$(( n1 & 255 ))"
    if (( ip != network && ip != n1 )); then
        die "Invalid subnet: '$subnet'. Server address must be ${srv} (network+1), or specify the network."
    fi
    # Normalize the global to <network+1>/<prefix> (server = network+1).
    AWG_TUNNEL_SUBNET="${srv}/${prefix}"
}

# Tunnel network from a CIDR string (<network+1>/<prefix> -> <network>/<prefix>).
# Needed for client isolation (issue #178): with isolation disabled, it is the
# network address itself that goes into client AllowedIPs. Self-contained
# (step 0, BEFORE awg_common.sh is loaded): does not use _cidr_bounds/_int_to_ipv4.
tunnel_network_cidr() {
    local subnet="${1:-$AWG_TUNNEL_SUBNET}"
    if ! [[ "$subnet" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})/([0-9]{1,2})$ ]]; then
        return 1
    fi
    local a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}" c="${BASH_REMATCH[3]}" d="${BASH_REMATCH[4]}" prefix="${BASH_REMATCH[5]}"
    (( 10#$prefix <= 32 )) || return 1
    local o
    for o in "$a" "$b" "$c" "$d"; do (( 10#$o <= 255 )) || return 1; done
    local ip=$(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))
    local mask
    if (( 10#$prefix == 0 )); then mask=0; else mask=$(( (0xFFFFFFFF << (32 - 10#$prefix)) & 0xFFFFFFFF )); fi
    local net=$(( ip & mask ))
    echo "$(( (net >> 24) & 255 )).$(( (net >> 16) & 255 )).$(( (net >> 8) & 255 )).$(( net & 255 ))/${prefix}"
}

# Explicit client isolation choice (issue #178). Priority:
# CLI flag > saved config > interactive question (first run only, no --yes) >
# 1 (isolated). An old config without the key = 1: before this feature,
# split modes were isolated de facto, so the behaviour is preserved.
configure_client_isolation() {
    case "$CLI_ISOLATION" in
        on)  CLIENT_ISOLATION=1; log "Client isolation from CLI: enabled." ;;
        off) CLIENT_ISOLATION=0; log "Client isolation from CLI: disabled." ;;
        default)
            if [[ -n "${CLIENT_ISOLATION:-}" ]]; then
                log "Client isolation (from config): $( [[ "$CLIENT_ISOLATION" -eq 1 ]] && echo enabled || echo disabled )."
            elif [[ "${config_exists:-0}" -eq 1 ]]; then
                CLIENT_ISOLATION=1
                log "Client isolation: enabled (pre-v5.20 config - previous behaviour)."
            elif [[ "$AUTO_YES" -eq 1 ]]; then
                CLIENT_ISOLATION=1
                log "Client isolation: enabled (--yes, default)."
            else
                local r_iso
                read -rp "Isolate VPN clients from each other? [Y/n]: " r_iso < /dev/tty
                case "$r_iso" in
                    [nN]*) CLIENT_ISOLATION=0; log "Client isolation disabled: clients will see each other inside the VPN." ;;
                    *)     CLIENT_ISOLATION=1; log "Client isolation enabled." ;;
                esac
            fi
            ;;
        *) die "Invalid --isolation='$CLI_ISOLATION'. Allowed: on|off." ;;
    esac
    export CLIENT_ISOLATION
}

# Brings ALLOWED_IPS in line with CLIENT_ISOLATION (idempotent, called on every
# run after the routing mode is determined). Isolation OFF: the tunnel subnet
# is appended to the list (modes 2/3; in mode 1, 0.0.0.0/0 already covers it).
# Isolation ON: our token is removed from mode 2 (off->on round-trip); mode 3
# is left untouched - the custom list belongs to the user, and isolation is
# enforced by the server-side DROP rule regardless.
# CLIENT_ISOLATION_NET tracks ownership of our token (empty if the token is
# user-owned or isolation is enabled) - needed to clean up the previous route
# when the tunnel subnet changes (issue #178, final audit).
_apply_isolation_to_allowed_ips() {
    local net
    net=$(tunnel_network_cidr "$AWG_TUNNEL_SUBNET") || return 0
    # Strip ALL whitespace, not just spaces: validate_cidr_list accepts tabs
    # as separators, and a tab-carrying token would otherwise slip past the
    # pattern match below - duplicating instead of a no-op (PR #179 review).
    local compact=",${ALLOWED_IPS//[[:space:]]/},"

    # Tunnel subnet changed: our previous token (persisted CLIENT_ISOLATION_NET)
    # differs from the current network - remove it in any mode and regardless
    # of the isolation state: by construction the token was added by us, not
    # the user.
    if [[ -n "${CLIENT_ISOLATION_NET:-}" && "$CLIENT_ISOLATION_NET" != "$net" ]]; then
        if [[ "$compact" == *",${CLIENT_ISOLATION_NET},"* ]]; then
            # A loop, not a single replace: a corrupted list may carry the
            # token more than once - purge every copy (PR #179 review).
            while [[ "$compact" == *",${CLIENT_ISOLATION_NET},"* ]]; do
                compact="${compact/,${CLIENT_ISOLATION_NET},/,}"
            done
            compact="${compact#,}"; compact="${compact%,}"
            ALLOWED_IPS="${compact//,/, }"
            log "Tunnel subnet changed: previous route ${CLIENT_ISOLATION_NET} removed from client AllowedIPs."
            compact=",${ALLOWED_IPS// /},"
        fi
        CLIENT_ISOLATION_NET=""
    fi

    if [[ "${CLIENT_ISOLATION:-1}" -eq 0 ]]; then
        if [[ "$ALLOWED_IPS_MODE" == "1" ]]; then
            CLIENT_ISOLATION_NET=""
        elif [[ "$compact" == *",${net},"* ]]; then
            # Already present: our previous token (CLIENT_ISOLATION_NET==net kept)
            # or a user-owned one (CLIENT_ISOLATION_NET empty) - ownership unchanged.
            :
        else
            ALLOWED_IPS="${ALLOWED_IPS}, ${net}"
            CLIENT_ISOLATION_NET="$net"
            log "Isolation disabled: tunnel subnet ${net} added to client AllowedIPs."
        fi
    else
        # Isolation ON: mode 2 - the token is always removed (the list is
        # generated by us); mode 3 - only if we added the token (ownership
        # tracked in CLIENT_ISOLATION_NET).
        if [[ "$compact" == *",${net},"* ]] \
           && { [[ "$ALLOWED_IPS_MODE" == "2" ]] || [[ "${CLIENT_ISOLATION_NET:-}" == "$net" ]]; }; then
            while [[ "$compact" == *",${net},"* ]]; do
                compact="${compact/,${net},/,}"
            done
            compact="${compact#,}"; compact="${compact%,}"
            ALLOWED_IPS="${compact//,/, }"
            log "Isolation enabled: tunnel subnet ${net} removed from client AllowedIPs."
        fi
        CLIENT_ISOLATION_NET=""
    fi
    export CLIENT_ISOLATION_NET
}

# Server-name validation for the vpn:// URI (D#180): the description field is
# shown in the Amnezia app after import. The constraints follow from storage
# in awgsetup_cfg.init (the '...' wrapper) and JSON embedding: no quotes or
# backslash, no control characters (the whole [[:cntrl:]] class: an ESC from
# arrow keys in interactive input would break the JSON - je() does not escape
# controls), no leading/trailing spaces (the client would show a visually
# empty name). Length - up to 128 BYTES in the C locale (LC_ALL=C gives a
# predictable count on any system locale; 128 bytes fit 64 two-byte UTF-8
# characters).
validate_server_name() {
    local n="$1"
    local LC_ALL=C
    [[ -n "$n" ]] || return 1
    (( ${#n} <= 128 )) || return 1
    [[ "$n" == *"'"* || "$n" == *'"'* || "$n" == *'\'* ]] && return 1
    [[ "$n" == *[[:cntrl:]]* ]] && return 1
    [[ "$n" == " "* || "$n" == *" " ]] && return 1
    return 0
}

# Trim surrounding whitespace (friendliness: an accidental trailing space in
# --server-name or interactive input must not fail the install).
_trim_ws() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# --mobile (D#38, field test 26 jun): mobile-setup shorthand =
# --preset=mobile + port 443/udp. The main mobile problem is the port: on MTS
# the default 39743/udp is dead while 443/udp (looks like QUIC/HTTP3) works.
# Expanded into CLI_PRESET/CLI_PORT BEFORE their consumers: an explicit
# user --port wins, a contradicting --preset is an error.
resolve_mobile_flag() {
    [[ "${CLI_MOBILE:-0}" -eq 1 ]] || return 0
    if [[ -n "${CLI_PRESET:-}" && "$CLI_PRESET" != "mobile" ]]; then
        die "--mobile is incompatible with --preset=${CLI_PRESET}: --mobile already implies preset mobile."
    fi
    CLI_PRESET="mobile"
    if [[ -z "$CLI_PORT" ]]; then
        CLI_PORT=443
        log "--mobile: port 443/udp (mobile carriers often kill non-standard UDP ports)."
    fi
}

# Server name in the Amnezia app (D#180). Priority: CLI flag > saved config >
# interactive question (first run only, no --yes) > 'AWG Server'. A config
# value is re-validated: the file can be hand-edited, and the name goes into
# the vpn:// URI JSON.
configure_server_name() {
    local _name
    if [[ -n "$CLI_SERVER_NAME" ]]; then
        _name=$(_trim_ws "$CLI_SERVER_NAME")
        validate_server_name "$_name" \
            || die "Invalid --server-name: no quotes, backslash or control characters, at most 128 bytes."
        AWG_SERVER_NAME="$_name"
        log "Server name from CLI: ${AWG_SERVER_NAME}"
    elif [[ -n "${AWG_SERVER_NAME:-}" ]]; then
        _name=$(_trim_ws "$AWG_SERVER_NAME")
        if validate_server_name "$_name"; then
            AWG_SERVER_NAME="$_name"
        else
            log_warn "AWG_SERVER_NAME from $CONFIG_FILE is invalid, using 'AWG Server'."
            AWG_SERVER_NAME="AWG Server"
        fi
    elif [[ "${config_exists:-0}" -eq 1 || "$AUTO_YES" -eq 1 ]]; then
        AWG_SERVER_NAME="AWG Server"
    else
        local input_name
        while true; do
            read -rp "Server name in the Amnezia app [AWG Server]: " input_name < /dev/tty
            input_name=$(_trim_ws "$input_name")
            if [[ -z "$input_name" ]]; then AWG_SERVER_NAME="AWG Server"; break; fi
            if validate_server_name "$input_name"; then AWG_SERVER_NAME="$input_name"; break; fi
            log_warn "No quotes, backslash or control characters, at most 128 bytes. Try again."
        done
    fi
    export AWG_SERVER_NAME
}

# Subnet-change guard: [Peer] blocks are carried over verbatim on reinstall
# (render_server_config), and their addresses were issued in the OLD subnet.
# Changing the subnet under live clients breaks them: old IPv4s can fall
# outside the new range, and IPv6 suffixes can collide (the decimal /24
# encoding vs hex for non-/24 masks yields two peers with the same ::x). So the
# install aborts when peers exist and the subnet differs (PR #167 review).
# Self-contained (step 0, BEFORE awg_common.sh is downloaded). The old
# subnet is the first Address value in the awg0.conf [Interface]: it is the
# normalized <network+1>/<prefix>, and the new AWG_TUNNEL_SUBNET has been
# normalized by validate_subnet by the time of the call - a plain string
# comparison is enough.
guard_subnet_change_with_peers() {
    [[ -f "$SERVER_CONF_FILE" ]] || return 0
    grep -q '^\[Peer\]' "$SERVER_CONF_FILE" 2>/dev/null || return 0
    local old_subnet
    # Address may be dual-stack ("IPv4/n, IPv6/n") in any order - pick the IPv4
    # element, not just the first comma field (an IPv6-first Address would
    # otherwise look like a subnet change). No IPv4 -> empty -> fail closed below.
    old_subnet=$(sed -n 's/^[[:space:]]*Address[[:space:]]*=[[:space:]]*//p' "$SERVER_CONF_FILE" 2>/dev/null \
        | tr ',' '\n' | sed 's/[[:space:]]//g' \
        | grep -m1 -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$')
    if [[ -z "$old_subnet" ]]; then
        # Peers exist but the old subnet cannot be determined - fail closed: a
        # silent continue would re-render the config in the new subnet and break
        # the clients.
        die "${SERVER_CONF_FILE} already contains peers, but the Address line in [Interface] is unreadable - the subnet-change check is impossible. Restore the Address line, or remove the clients (sudo bash $MANAGE_SCRIPT_PATH remove <name>), or run --uninstall and reinstall from scratch."
    fi
    if [[ "$old_subnet" != "$AWG_TUNNEL_SUBNET" ]]; then
        die "The tunnel subnet changed (${old_subnet} -> ${AWG_TUNNEL_SUBNET}), but ${SERVER_CONF_FILE} already contains peers: their addresses were issued in the old subnet, and changing it breaks the clients. Options: keep the previous subnet; remove all clients (sudo bash $MANAGE_SCRIPT_PATH remove <name>); or run --uninstall and reinstall from scratch."
    fi
    return 0
}

# Endpoint validation (FQDN / IPv4 / [IPv6]).
# Returns 0 if the endpoint is safe and matches one of the formats,
# otherwise 1 (the caller decides between die or log_warn + unset).
# Forbids newline/CR/quotes/backslash to prevent injection into
# awgsetup_cfg.init and client.conf via the --endpoint flag (audit).
validate_endpoint() {
    local ep="$1"
    [[ -n "$ep" ]] || return 1
    # Forbid characters that could break the config or inject content
    [[ "$ep" != *$'\n'* && "$ep" != *$'\r'* && \
       "$ep" != *"'"* && "$ep" != *'"'* && "$ep" != *'\\'* && \
       "$ep" != *' '* && "$ep" != *$'\t'* ]] || return 1
    # Bracketed [IPv6] form: structural check of the bracket contents. The previous
    # charset-only test let junk like [:::] / [1:2:3] through. Mirrors _valid_ipv6.
    if [[ "$ep" == \[*\] ]]; then
        local inner="${ep#\[}"; inner="${inner%\]}"
        [[ "$inner" =~ ^[0-9A-Fa-f:]+$ ]] || return 1
        case "$inner" in
            *:::*|*::*::*) return 1 ;;
        esac
        [[ "$inner" == :* && "$inner" != ::* ]] && return 1
        [[ "$inner" == *: && "$inner" != *:: ]] && return 1
        local has_dcolon=0; [[ "$inner" == *::* ]] && has_dcolon=1
        local IFS=':' parts=() p ngroups=0
        read -ra parts <<< "$inner"
        for p in "${parts[@]}"; do
            [[ -z "$p" ]] && continue
            [[ "$p" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
            ngroups=$((ngroups + 1))
        done
        if [[ $has_dcolon -eq 1 ]]; then
            (( ngroups <= 7 )) || return 1
        else
            (( ngroups == 8 )) || return 1
        fi
        return 0
    fi
    # Otherwise FQDN or IPv4
    [[ "$ep" =~ ^([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*|[0-9]{1,3}(\.[0-9]{1,3}){3})$ ]] || return 1
    # If IPv4 format - additionally validate octet range 0-255
    if [[ "$ep" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        [[ "${BASH_REMATCH[1]}" -le 255 && "${BASH_REMATCH[2]}" -le 255 && \
           "${BASH_REMATCH[3]}" -le 255 && "${BASH_REMATCH[4]}" -le 255 ]] || return 1
    fi
    return 0
}

# _client_dns_shape_ok <list>: a rough CLIENT_DNS check at step 0, before the
# library is available. No empty items, and every item is IPv4 with octets 0-255
# or looks like IPv6 (hex and colons). awg_client_dns does the full check at step
# 6; this catches what would otherwise surface only after steps 1-5.
_client_dns_shape_ok() {
    local v="${1// /}" tok o
    local -a toks
    case "$v" in ""|,*|*,|*,,*) return 1 ;; esac
    IFS=',' read -r -a toks <<< "$v"
    for tok in "${toks[@]}"; do
        if [[ "$tok" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
            for o in "${BASH_REMATCH[@]:1}"; do
                (( 10#$o <= 255 )) || return 1
            done
        elif [[ "$tok" == *:* && "$tok" =~ ^[0-9a-fA-F:]+$ ]]; then
            :
        else
            return 1
        fi
    done
    return 0
}

# _check_loaded_library: step 6 checks right after the library is sourced.
# The installer takes the library from tag v${SCRIPT_VERSION}, so an installer
# from main between releases gets the previous one; the same happens when step 6
# resumes after a failure on top of a library downloaded by an earlier run (step 5
# is not repeated). A version number mismatch (a library from an earlier
# release) is a warning: features newer than the library will not work. An
# installer from main before the release carries the same number as the previous
# library, so only the function check below catches it.
# CLIENT_DNS: the previous library has no awg_client_dns, and a direct call died
# with exit code 127 and a false "CLIENT_DNS is invalid". Such a library needs
# nothing for an empty CLIENT_DNS, but would silently ignore a set one, so that
# is a refusal. The refusal gives one piece of advice, the one that also works
# when step 6 resumes: remove the line.
_check_loaded_library() {
    if [[ "${AWG_COMMON_VERSION:-}" != "$SCRIPT_VERSION" ]]; then
        log_warn "The version of $COMMON_SCRIPT_PATH (${AWG_COMMON_VERSION:-unknown}) differs from the installer version ($SCRIPT_VERSION): features this library lacks will not work."
    fi
    if declare -F awg_client_dns >/dev/null; then
        awg_client_dns >/dev/null || die "CLIENT_DNS in $CONFIG_FILE is invalid ('${CLIENT_DNS:-}'). Fix the value (IPs separated by commas) or delete the line and run the installer again."
    elif [[ -n "${CLIENT_DNS:-}" ]]; then
        die "CLIENT_DNS is set in $CONFIG_FILE, but the loaded $COMMON_SCRIPT_PATH (version ${AWG_COMMON_VERSION:-unknown}) does not support it. Delete the CLIENT_DNS line and run the installer again; a client's DNS can be changed later with manage_amneziawg.sh modify <name> DNS ..."
    fi
    if [[ "${CLIENTS_SUBDIR:-0}" == 1 ]] && ! declare -F awg_client_dir >/dev/null; then
        die "Install with --clients-subdir, but the loaded $COMMON_SCRIPT_PATH (version ${AWG_COMMON_VERSION:-unknown}) does not support the client folder. Run the latest installer again."
    fi
}

validate_cidr_list() {
    local input="$1" cidr o nospace
    input="${input//$'\r'/}"
    input="${input//$'\t'/ }"
    # A newline means injection into awgsetup_cfg.init (read <<< only sees the
    # first line, the rest would pass unchecked). Same policy as validate_endpoint.
    [[ "$input" != *$'\n'* ]] || return 1
    # Structural comma check before split: bash IFS drops a trailing empty element,
    # so '10.0.0.0/24,' used to pass. Reject leading/trailing/double comma and empty
    # input (spaces are ignored for this check).
    nospace="${input// /}"
    case "$nospace" in
        ""|,*|*,|*,,*) return 1 ;;
    esac
    IFS=',' read -ra cidrs <<< "$input"
    for cidr in "${cidrs[@]}"; do
        cidr="${cidr// /}"
        # Octets without leading zeros; prefix 0-32 enforced in the regex (no octal).
        if ! [[ "$cidr" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})/([0-9]|[12][0-9]|3[0-2])$ ]]; then
            return 1
        fi
        for o in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"; do
            (( o <= 255 )) || return 1
        done
    done
}

configure_routing_mode() {
    local r_mode=""
    if [[ "$CLI_ROUTING_MODE" != "default" ]]; then
        ALLOWED_IPS_MODE=$CLI_ROUTING_MODE
        if [[ "$CLI_ROUTING_MODE" -eq 3 ]]; then
            ALLOWED_IPS=$CLI_CUSTOM_ROUTES
            if [ -z "$ALLOWED_IPS" ]; then die "No networks specified for --route-custom."; fi
        fi
        log "Routing mode from CLI: $ALLOWED_IPS_MODE"
    elif [[ "$ALLOWED_IPS_MODE" != "default" && -n "$ALLOWED_IPS_MODE" ]]; then
        # The mode is ALREADY known - read from the server config or inferred from
        # it further down this file, and we are
        # here only because the route list is empty. It must be REBUILT for the
        # saved mode rather than have the mode replaced by today's default:
        # otherwise changing the installer default silently changes the mode of a
        # working server. The --yes branch used to assign its default over the
        # saved value whatever it was, so the same defect predates this change.
        # Mode 3 has NOTHING to rebuild from: its list is written by a human.
        # Without it the branch below would go and ask through /dev/tty, and when
        # there is no terminal read fails instantly, validation rejects the empty
        # string, and the "try again" loop spins FOREVER printing nothing.
        # Measured: with and without --yes alike. So the refusal is unconditional,
        # loud and carries the next step - a silent hang costs more than a refusal.
        if [[ "$ALLOWED_IPS_MODE" == "3" && -z "$CLI_CUSTOM_ROUTES" && -z "$ALLOWED_IPS" ]]; then
            die "$CONFIG_FILE says routing mode 3, but the network list is empty. Pass --route-custom=NETS or put ALLOWED_IPS into the config."
        fi
        log_warn "Server routing mode: $ALLOWED_IPS_MODE, but the route list is empty - rebuilding it for that mode."
    elif [[ "$AUTO_YES" -eq 1 ]]; then
        ALLOWED_IPS_MODE=1
        log "Routing mode: all traffic (--yes, default)."
    else
        echo ""
        log "Select routing mode (client AllowedIPs):"
        echo "  1) All traffic (0.0.0.0/0) (default) - the full-tunnel form clients expect"
        echo "  2) Amnezia List+DNS - public IPv4 into the tunnel, private networks outside;"
        echo "     some clients treat such a list as split routing"
        echo "  3) Only specified networks (Split Tunneling)"
        # The exit status of read matters here too: with no terminal r_mode would
        # be taken FROM THE ENVIRONMENT, so a stray r_mode=2 would silently pick a
        # mode nobody asked about, and r_mode=3 would walk into the network prompt.
        if ! read -rp "Your choice [1]: " r_mode < /dev/tty; then
            r_mode=""
            log_warn "No terminal available, could not ask about the routing mode - using the default."
        fi
        ALLOWED_IPS_MODE=${r_mode:-1}
    fi
    case "$ALLOWED_IPS_MODE" in
        2) # iOS breaks the tunnel if the list starts with 0.0.0.0/5: that block covers
           # the reserved 0.0.0.0/8 which the iOS kernel chokes on, so it never reaches the
           # rest of the routes. 1.0.0.0/8 + 2.0.0.0/7 + 4.0.0.0/6 is the same range minus the
           # zero block (0.0.0.0/8 is non-routable anyway). Do not revert to 0.0.0.0/5 (Issue #42).
           ALLOWED_IPS="1.0.0.0/8, 2.0.0.0/7, 4.0.0.0/6, 8.0.0.0/7, 11.0.0.0/8, 12.0.0.0/6, 16.0.0.0/4, 32.0.0.0/3, 64.0.0.0/2, 128.0.0.0/3, 160.0.0.0/5, 168.0.0.0/6, 172.0.0.0/12, 172.32.0.0/11, 172.64.0.0/10, 172.128.0.0/9, 173.0.0.0/8, 174.0.0.0/7, 176.0.0.0/4, 192.0.0.0/9, 192.128.0.0/11, 192.160.0.0/13, 192.169.0.0/16, 192.170.0.0/15, 192.172.0.0/14, 192.176.0.0/12, 192.192.0.0/10, 193.0.0.0/8, 194.0.0.0/7, 196.0.0.0/6, 200.0.0.0/5, 208.0.0.0/4, 8.8.8.8/32, 1.1.1.1/32"
           log "Selected mode: Amnezia List+DNS." ;;
        3) if [[ -z "$CLI_CUSTOM_ROUTES" ]]; then
               # 🔴 The EXIT STATUS of read must be checked, not just its value.
               # With no terminal (a dropped ssh session, cron, a run without -t)
               # the /dev/tty redirect fails and read does not execute AT ALL,
               # leaving the previous value; on Ctrl-D it does execute and yields
               # an empty string. Either way the validator rejects the empty string
               # and an unbounded loop spins forever, flooding the log: measured at
               # over seventy thousand iterations in five seconds. The correct
               # pattern lives in this same file - the package removal question.
               local _aip_tries=0
               while :; do
                   if ! read -rp "Enter networks (a.b.c.d/xx,...): " ALLOWED_IPS < /dev/tty; then
                       die "Input ended or no terminal is available - nobody to ask for the network list. Pass --route-custom=NETS or pick another routing mode."
                   fi
                   validate_cidr_list "$ALLOWED_IPS" && break
                   if (( ++_aip_tries >= 5 )); then
                       die "Five invalid entries in a row. Pass --route-custom=NETS or pick another routing mode."
                   fi
                   log_warn "Invalid CIDR format: '$ALLOWED_IPS'. Expected: x.x.x.x/y[,x.x.x.x/y]"
               done
           else
               ALLOWED_IPS=$CLI_CUSTOM_ROUTES
               if ! validate_cidr_list "$ALLOWED_IPS"; then
                   die "Invalid CIDR format: '$ALLOWED_IPS'. Expected: x.x.x.x/y[,x.x.x.x/y]"
               fi
           fi
           log "Selected mode: Custom ($ALLOWED_IPS)" ;;
        *) # Anything unrecognised falls back to the default mode - the contract
           # is unchanged, only WHICH mode that is has moved. But it must not be
           # silent: someone who missed the "2" key would otherwise learn their
           # mode from the issued config. An empty answer is a deliberate choice
           # of the default and gets no warning.
           if [[ -n "$ALLOWED_IPS_MODE" && "$ALLOWED_IPS_MODE" != "1" ]]; then
               log_warn "Mode '$ALLOWED_IPS_MODE' not recognised - falling back to the default (all traffic)."
           fi
           ALLOWED_IPS_MODE=1
           ALLOWED_IPS="0.0.0.0/0"
           log "Selected mode: All traffic." ;;
    esac
    if [ -z "$ALLOWED_IPS" ]; then die "Failed to determine AllowedIPs."; fi
    export ALLOWED_IPS_MODE ALLOWED_IPS
}

# ==============================================================================
# AWG 2.0 parameter generation (inline — needed in step 0, before downloading awg_common.sh)
# ==============================================================================

# Random number [min, max] via /dev/urandom (uint32 support)
rand_range() {
    local min=$1 max=$2
    local range=$((max - min + 1))
    local random_val
    random_val=$(od -An -tu4 -N4 /dev/urandom 2>/dev/null | tr -d ' ')
    if [[ -z "$random_val" || ! "$random_val" =~ ^[0-9]+$ ]]; then
        # Fallback: three $RANDOM (15 bits each) with XOR overlap cover bits
        # 0-30, i.e. the full [0, 2^31-1]. The previous variant
        # (RANDOM<<15|RANDOM) gave only 30 bits - the upper half of the H
        # range could never come up.
        random_val=$(( (RANDOM << 16) ^ (RANDOM << 8) ^ RANDOM ))
    fi
    echo $(( (random_val % range) + min ))
}

# A random free UDP port for a new install: 10000-59999, except 51820 and 51821
# (the WireGuard defaults) and ports already in use. The same 39743 on every
# install was a trait they all shared (ntc t/22685 #35). None found - code 1.
_awg_pick_random_port() {
    local p i busy
    busy=$(ss -Hlun 2>/dev/null | awk '{n=split($4,a,":"); print a[n]}')
    for (( i = 0; i < 64; i++ )); do
        p=$(rand_range 10000 59999)
        [[ "$p" == 51820 || "$p" == 51821 ]] && continue
        grep -qxF -- "$p" <<< "$busy" && continue
        printf '%s\n' "$p"
        return 0
    done
    return 1
}

# The default port for step 0. A first install (no init yet) gets a random one;
# with an existing init the port comes from it, and 39743 stays the fallback
# for an init without AWG_PORT, as before.
_awg_default_port() {
    local p
    if [[ -f "$CONFIG_FILE" ]]; then
        printf '39743\n'
        return 0
    fi
    if p=$(_awg_pick_random_port); then
        printf '%s\n' "$p"
    else
        log_warn "Could not pick a random free port, using 39743."
        printf '39743\n'
    fi
}

# --exit-ip (I#384): the exit address has to be an IPv4 on an interface of this
# server and does not combine with the IPv6 tunnel for clients: SNAT changes
# IPv4 only, and client IPv6 would bypass the exit address. The reason goes to
# stdout, code 1.
_awg_exit_ip_check() {
    local ip="$1" o
    if ! [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        printf '%s\n' "exit address '$ip' does not look like IPv4"
        return 1
    fi
    for o in "${BASH_REMATCH[@]:1}"; do
        if (( 10#$o > 255 )); then printf '%s\n' "exit address '$ip' does not look like IPv4"; return 1; fi
    done
    if [[ "${ALLOW_IPV6_TUNNEL:-0}" == "1" ]]; then
        printf '%s\n' "an exit address does not combine with the IPv6 tunnel for clients (--allow-ipv6-tunnel): SNAT changes IPv4 only, client IPv6 would bypass the exit address"
        return 1
    fi
    if [[ -n "${AWG_ENDPOINT:-}" && "$AWG_ENDPOINT" == "$ip" ]]; then
        printf '%s\n' "$ip is the entry address (--endpoint) clients connect to; the exit address has to be a different one"
        return 1
    fi
    # --endpoint can be a name: then the addresses it resolves to are compared
    # (review of PR #389). A name that does not resolve is not a refusal (DNS may
    # be set up later), but not silent either: the check could not be made. The
    # warning goes to stderr: the caller takes this function's stdout as the reason.
    # 127.x does not count: getent reads /etc/hosts too, and cloud-init puts
    # 127.0.1.1 there for the server's own name.
    if [[ -n "${AWG_ENDPOINT:-}" && ! "$AWG_ENDPOINT" =~ ^[0-9.]+$ && "$AWG_ENDPOINT" != *:* ]]; then
        local rr
        if rr=$(timeout 10 getent ahostsv4 "$AWG_ENDPOINT" 2>/dev/null | awk '$1 !~ /^127\./ {print $1}' | sort -u) && [[ -n "$rr" ]]; then
            if grep -qxF -- "$ip" <<<"$rr"; then
                printf '%s\n' "$ip is an address the entry name $AWG_ENDPOINT (--endpoint) resolves to, and clients connect to it; the exit address has to be a different one"
                return 1
            fi
        else
            log_warn "The entry name $AWG_ENDPOINT does not resolve to an IPv4 address (127.x from /etc/hosts does not count): could not check that it does not point to the exit address $ip. The clients must connect to another address." >&2
        fi
    fi
    # Without --endpoint the entry address is found on its own: it is the address the
    # server leaves from by the default route (MASQUERADE uses it anyway). Local, no network.
    if [[ -z "${AWG_ENDPOINT:-}" ]]; then
        local src
        src=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}' | head -n 1)
        if [[ -n "$src" && "$src" == "$ip" ]]; then
            printf '%s\n' "$ip is the main address of the server: without --endpoint clients connect to it; the exit address has to be a different one (or set --endpoint to the entry address)"
            return 1
        fi
    fi
    if ! ip -4 -o addr show 2>/dev/null | awk '$2 !~ /^(awg|wg|lo)/ {for(i=1;i<NF;i++) if($i=="inet"){split($(i+1),a,"/"); print a[1]}}' | grep -qxF -- "$ip"; then
        printf '%s\n' "address $ip is not on an external interface of the server (tunnels and loopback do not count); configure it permanently (in netplan, for example) and try again"
        return 1
    fi
    return 0
}

# Step 0: --no-psk turns it on, a persisted NO_PSK=1 stays (the init loaded
# earlier would otherwise overwrite the flag). Any other value in the init is
# refused: silently reading it as 0 would issue a PSK against the saved choice.
# Clients already issued do not change.
_awg_resolve_no_psk() {
    [[ "${CLI_NO_PSK:-0}" -eq 1 ]] && NO_PSK=1
    case "${NO_PSK:-0}" in
        0|1) NO_PSK=${NO_PSK:-0} ;;
        *) die "NO_PSK in $CONFIG_FILE must be 0 or 1, it is '${NO_PSK}'. Fix or remove the line." ;;
    esac
    if [[ "$NO_PSK" -eq 1 ]]; then
        log "PresharedKey for new clients is off (--no-psk / persisted NO_PSK=1)."
    fi
    return 0
}

# Step 0: the client exit address (I#384). The flag sets it, a saved one stays
# and is checked again (the address may be gone), off removes it. An empty
# --exit-ip= is refused: that is what an unset variable looks like, and the exit
# would silently stay on the entry.
_awg_resolve_exit_ip() {
    local why
    if [[ "${CLI_EXIT_IP_SET:-0}" -eq 1 ]]; then
        [[ -n "$CLI_EXIT_IP" ]] || die "Empty --exit-ip=: give an IPv4 exit address or off."
        if [[ "$CLI_EXIT_IP" == off ]]; then AWG_EXIT_IP=""; else AWG_EXIT_IP="$CLI_EXIT_IP"; fi
    fi
    if [[ -n "${AWG_EXIT_IP:-}" ]]; then
        why=$(_awg_exit_ip_check "$AWG_EXIT_IP") || die "--exit-ip: ${why}."
        log "Client exit address: $AWG_EXIT_IP (clients still connect to the entry address)."
    fi
    return 0
}

# Step 6: a reinstall that changes the exit address. The restart in step 7 would
# remove rules by the PostDown of the NEW file, and the old SNAT rule would stay
# above the MASQUERADE. So the service stops before the render: the PostDown of
# the old file removes its rule, and step 7 starts the service again.
_awg_stop_if_exit_ip_changed() {
    local old
    [[ -f "$SERVER_CONF_FILE" ]] || return 0
    old=$(grep -E '^PostUp[[:space:]]*=' "$SERVER_CONF_FILE" | tr -d '\r' | grep -oE 'SNAT --to-source [0-9.]+' | head -1 | awk '{print $3}')
    [[ "$old" == "${AWG_EXIT_IP:-}" ]] && return 0
    systemctl is-active --quiet awg-quick@awg0 || return 0
    log "The exit address changes ('${old:-none}' -> '${AWG_EXIT_IP:-none}'): the service is stopped before the new config is written."
    # Mark before the stop: an interruption or a failed stop also bring the service up on exit.
    _AWG_STOPPED_FOR_EXIT=1
    if ! systemctl stop awg-quick@awg0; then
        die "The service did not stop: the exit address is unchanged and the config untouched. Check: systemctl status awg-quick@awg0"
    fi
}

# The install did not reach step 7 after such a stop (a step 6 failure, die, an
# interruption): the service comes up on the config on disk (the render is
# atomic, the 3.1 undo puts the previous one back) instead of staying down until
# a rerun. Called by the step 6 undo and _install_cleanup; step 7 clears the mark.
_awg_start_if_stopped_for_exit() {
    [[ "${_AWG_STOPPED_FOR_EXIT:-0}" -eq 1 ]] || return 0
    _AWG_STOPPED_FOR_EXIT=0
    if systemctl start awg-quick@awg0; then
        log "The service stopped for the exit address change is started again."
    else
        log_error "The service stopped for the exit address change did not start: systemctl status awg-quick@awg0"
    fi
}

# _awg_size_collisions <S1> <S2> <S3> <S4> : whether the receiver can take a DATA
# packet for a handshake message. Prints a "class P" line per such case (init,
# response, cookie; P is the padded payload of the data packet), nothing when
# there is none. The receiver (module src/receive.c awg_determine_type_and_padding;
# amneziawg-go DeterminePacketTypeAndPadding) tries init, response and cookie by
# EXACT length (148 + S1, 92 + S2, 64 + S3) and by the 4 bytes at offset S falling
# into H, and only then transport. A data packet of length 32 + P + S4 with such a
# length goes to the handshake handler and is lost when those 4 bytes land in H
# (measured in G2.14, 8 oct 2026). What sits at that offset depends on o = S - S4
# inside the data packet (P % 16 == 0 makes o = 12, 4, 0 modulo 16 for init,
# response, cookie, so no other field and no offset across a field boundary
# occurs): with o < 0 the random S4 padding, with o >= 16 the
# ciphertext, and the chance is the share of H; with o = 4 (response, P = 64) the
# receiver index, fixed for a session, so some sessions lose every such packet and
# the rest none; with o = 12 (init, P = 128) the high half of the counter, that is
# 0, which H1 does not hold (the generator gives H1 from 5, and 3.1 has H1 = 1);
# with o = 0 (cookie, P = 32) the data packet's own type
# from H4, and H4 does not overlap H3. The last two give no loss and are not named.
# P < 32 cannot happen: no IP packet is shorter than 20 bytes, and within the
# generator's ranges (S4 <= 27) a keepalive (P = 0) never reaches a handshake
# length. The model is the 2.0 transport: 3.1 adds ContentPaddingAddition to the
# length, and there the single H values, not the S4 choice, keep the loss away. The
# body is the same in the installers and in awg_common (RU and EN) - a test
# compares them.
_awg_size_collisions() {
    local p
    p=$(( $1 - $4 + 116 )); (( p >= 32 && p % 16 == 0 && p != 128 )) && echo "init $p"
    p=$(( $2 - $4 + 60 )); (( p >= 32 && p % 16 == 0 )) && echo "response $p"
    p=$(( $3 - $4 + 32 )); (( p >= 48 && p % 16 == 0 )) && echo "cookie $p"
    return 0
}

# Generate 4 non-overlapping ranges for AWG H1-H4.
# Algorithm: 8 random values → sort → 4 (low, high) pairs.
# Sorting gives low <= high; the strict checks below guarantee a gap between
# pairs (touching bounds = overlap at a single point) and a lower bound >= 5
# (values 1-4 are reserved for vanilla WireGuard message types).
# Minimum width per range = 1000 (for proper obfuscation).
# Prints 4 "low-high" lines to stdout. Returns 1 on failure.
# Mitigates Russian DPI fingerprinting of static H values (#38).
#
# Range: [0, 2^31-1] = [0, 2147483647]. The AmneziaWG spec allows the
# full uint32 (0-4294967295), but the standalone Windows client
# `amneziawg-windows-client` has a UI validator capped at 2^31-1 in
# `ui/syntax/highlighter.go:isValidHField()` (upstream bug
# amnezia-vpn/amneziawg-windows-client#85, not yet fixed). Values above
# 2^31-1 work on the server, but the client's config editor underlines
# them as invalid and blocks saving. For compatibility we generate in
# the safe half of the range (#40).
#
# Optimization: a single `od -N32 -tu4` call reads 32 bytes = 8 uint32
# values in one operation, instead of 8 separate subprocess calls via
# rand_range. Falls back to rand_range if /dev/urandom is unavailable.
generate_awg_h_ranges() {
    local attempt=0 max_attempts=20
    while (( attempt < max_attempts )); do
        local raw arr=() _v
        raw=$(od -An -N32 -tu4 /dev/urandom 2>/dev/null | tr -s ' \n' '\n' | sed '/^$/d')
        if [[ -n "$raw" ]]; then
            local count=0
            while IFS= read -r _v; do
                [[ "$_v" =~ ^[0-9]+$ ]] || continue
                # Mask 0x7FFFFFFF: clears the top bit, value in [0, 2^31-1]
                # with no bias (each lower bit stays independent).
                arr+=("$(( _v & 2147483647 ))")
                count=$((count + 1))
                (( count == 8 )) && break
            done <<< "$raw"
        fi
        if (( ${#arr[@]} != 8 )); then
            arr=()
            local _i
            for _i in 1 2 3 4 5 6 7 8; do
                arr+=("$(rand_range 0 2147483647)")
            done
        fi
        local sorted
        sorted=$(printf '%s\n' "${arr[@]}" | sort -n)
        arr=()
        while IFS= read -r _v; do arr+=("$_v"); done <<< "$sorted"
        if (( ${arr[0]} >= 5 )) && \
           (( ${arr[1]} - ${arr[0]} >= 1000 )) && \
           (( ${arr[3]} - ${arr[2]} >= 1000 )) && \
           (( ${arr[5]} - ${arr[4]} >= 1000 )) && \
           (( ${arr[7]} - ${arr[6]} >= 1000 )) && \
           (( ${arr[2]} > ${arr[1]} )) && \
           (( ${arr[4]} > ${arr[3]} )) && \
           (( ${arr[6]} > ${arr[5]} )); then
            printf '%s-%s\n' "${arr[0]}" "${arr[1]}"
            printf '%s-%s\n' "${arr[2]}" "${arr[3]}"
            printf '%s-%s\n' "${arr[4]}" "${arr[5]}"
            printf '%s-%s\n' "${arr[6]}" "${arr[7]}"
            return 0
        fi
        attempt=$((attempt + 1))
    done
    return 1
}

# Generate the CPS string for I1: a concealment packet shaped like a DNS reply.
#
# 🔴 Until 10 sep 2026 this emitted `<r 32..256>` - 32 to 256 bytes of pure
# randomness - and on Russian cellular that broke the handshake. A device-window
# measurement (MTS Moscow, route to Los Angeles) produced a decisive pair of
# profiles of the SAME 128-byte size: the random one never completed a handshake,
# the DNS-shaped one completed in 40 seconds. The packet's SHAPE decides, not its
# size, so the fix is not to lower the upper bound - the packet has to look like
# something. The vendor does exactly this: its stock first special packet is a
# forged DNS reply.
#
# ⚠️ The failure looks deceptively like a working link: the server shows the
# peer, the endpoint moves to the mobile address, the received counter grows -
# and the latest handshake never moves. Transport packets travel alone and get
# through; the handshake packet travels inside the opening burst together with
# I1 and is lost along with it.
#
# Portable tags only: `<b>`, `<r>` and `<rc>` are understood by both the kernel
# module and amneziawg-go. `<r 2>` (the transaction id) and `<rc N>` (the name
# label) are expanded afresh in EVERY packet, so this is a structure and not a
# static blob: two consecutive I1 packets do not match byte for byte.
#
# The upper bound is held at the measured 128 bytes: above that nothing was
# tested, and there is nothing to guess on the measurement's behalf. The lower 70
# does NOT follow from the measurement - it follows from the packet's shape, it
# never went on the wire, and it rests only on the vendor's ~44-byte packet
# living in the field across the whole fleet of the application.
generate_cps_i1() {
    local label answers hex qtail ttl o1 o2 o3 o4 i
    label=$(rand_range 20 62)          # name label; the DNS limit is 63 bytes
    answers=$(rand_range 1 2)

    # Header: flags 0x8580, one question, answers answer records, zero
    # authority and additional records. The last byte is the label length,
    # immediately followed by the label's letters.
    #
    # ⚠️ 0x8580 is QR+AA+RD+RA, that is "authoritative answer" and "recursion
    # available" at the same time - an odd combination for a real resolver, and
    # the urge to rewrite it as the usual 0x8180 comes naturally. DO NOT: 0x8580
    # is exactly what the vendor's stock special packet carries, so that is what
    # the whole fleet of the official application sends, and it is what our
    # measurement passed with. A "common sense" fix would move us out of the
    # measurement and out of a large foreign population into a small own one.
    hex=$(printf '85800001%04x00000000%02x' "$answers" "$label")

    # Question tail: cdns.icloud.com, type A, class IN.
    qtail='0463646e730669636c6f756403636f6d0000010001'

    # The TTL is drawn ONCE per packet: records of one set must carry the same
    # TTL, and that is how resolvers answer. Two records for one name with
    # different TTLs is precisely the small thing a forgery is spotted by.
    case $(rand_range 1 4) in
        1) ttl='0000003c' ;;           # 60 s
        2) ttl='0000012c' ;;           # 300 s
        3) ttl='00000384' ;;           # 900 s
        *) ttl='00000e10' ;;           # 3600 s
    esac

    for (( i = 0; i < answers; i++ )); do
        # Answer address. The first octet stays within 1-221, and the two
        # special values are remapped onto 222 and 223. That is a one-to-one
        # mapping, so 221 equally likely values without 10 and 127.
        #
        # 🔴 Why a remap and not a redraw loop, and not one constant for both. A
        # constant would occur twice as often as any other value and would
        # become a marker of its own. The `while` loop was written first and
        # struck out: `rand_range` is called through command substitution, that
        # is in a subshell, and any counter or state inside it is lost - on the
        # bench such a loop went infinite, and in the installer that would have
        # been a step wedged for good. A remap has neither a loop nor state and
        # therefore cannot hang.
        #
        # ⚠️ This is NOT the full list of special-purpose ranges: 172.16/12,
        # 192.168/16, 169.254/16 and 100.64/10 can still land here. The packet
        # is never routed and nobody resolves its contents, so more than this is
        # not needed.
        o1=$(rand_range 1 221)
        case "$o1" in
            10)  o1=222 ;;
            127) o1=223 ;;
        esac
        o2=$(rand_range 0 255)
        o3=$(rand_range 0 255)
        o4=$(rand_range 1 254)
        # Pointer 0xc00c to the question's name, type A, class IN, TTL, length 4.
        qtail="${qtail}$(printf 'c00c00010001%s0004%02x%02x%02x%02x' \
            "$ttl" "$o1" "$o2" "$o3" "$o4")"
    done

    local out
    out=$(printf '<r 2><b 0x%s><rc %s><b 0x%s>' "$hex" "$label" "$qtail")

    # 🔴 A self-check before handing the value out. Without it the function has
    # no failure signal at all: its exit status is that of the last printf, and
    # that succeeds whatever the content is. A degradation measurement
    # (rand_range returning an empty string) produced `<rc >` with an empty
    # count and ANCOUNT=0000 at exit status 0 - such a value travels into the
    # settings file, into the server config and into EVERY client profile, and
    # only fails at step 7 when the interface comes up. The check lives here
    # rather than at the call site because at this step the installer has not
    # fetched awg_common.sh yet and cannot use our own parser. Note also that
    # `%02x` is a MINIMUM WIDTH, not a truncation, so a value above 255 would
    # give an odd number of hex characters, and both implementations reject such
    # a tag. The label and answer bounds are checked separately: today they are
    # held only by the literal rand_range arguments, and that link is invisible.
    [[ "$out" =~ ^\<r\ 2\>\<b\ 0x[0-9a-f]{22}\>\<rc\ [0-9]{1,2}\>\<b\ 0x([0-9a-f]{2})+\>$ ]] || return 1
    [[ "$label" -ge 1 && "$label" -le 63 && "$answers" -ge 1 && "$answers" -le 9 ]] || return 1

    printf '%s\n' "$out"
}

# Generate all AWG 2.0 parameters
generate_awg_params() {
    local preset="${CLI_PRESET:-default}"
    log "Generating AWG ${AWG_PROTOCOL:-2.0} parameters (preset: $preset)..."

    case "$preset" in
        default)
            # Jc 3-6: balance between obfuscation and mobile compatibility (Discussion #38)
            AWG_Jc=$(rand_range 3 6)
            AWG_Jmin=$(rand_range 40 89)
            # Jmax = Jmin + 50..250 (~90-339 bytes, Issue #42)
            AWG_Jmax=$(( AWG_Jmin + $(rand_range 50 250) ))
            ;;
        mobile)
            # Jc=3 fixed: alkorrnd (Tele2) — Jc=3 >95%, Jc=4 ~30%, Jc=5 <5%
            # Narrow Jmax: markmokrenko (Yota) — Jmax=70 works, Jmax>300 blocked
            AWG_Jc=3
            AWG_Jmin=$(rand_range 30 50)
            AWG_Jmax=$(( AWG_Jmin + $(rand_range 20 80) ))
            log "  Preset 'mobile': Jc=3, narrow Jmax for mobile networks"
            ;;
        *)
            die "Unknown preset: '$preset'. Allowed: default, mobile"
            ;;
    esac

    # Individual CLI overrides (on top of preset)
    if [[ -n "${CLI_JC:-}" ]]; then
        validate_jc_value "$CLI_JC" || die "Invalid --jc=$CLI_JC (allowed: 0-122, 0 turns junk packets off)"
        AWG_Jc="$CLI_JC"
    fi
    if [[ -n "${CLI_JMIN:-}" ]]; then
        validate_junk_size "$CLI_JMIN" || die "Invalid --jmin=$CLI_JMIN (allowed: 0-1280)"
        AWG_Jmin="$CLI_JMIN"
    fi
    if [[ -n "${CLI_JMAX:-}" ]]; then
        validate_junk_size "$CLI_JMAX" || die "Invalid --jmax=$CLI_JMAX (allowed: 0-1280)"
        AWG_Jmax="$CLI_JMAX"
    fi

    # Sanity: Jmax >= Jmin
    if [[ "$AWG_Jmax" -lt "$AWG_Jmin" ]]; then
        die "Jmax ($AWG_Jmax) cannot be less than Jmin ($AWG_Jmin)"
    fi

    AWG_PRESET="$preset"
    # The third line (AWG_PROTOCOL=3.1) is meant for a header protection key (the
    # next part adds generating it and writing it into the config), and with the
    # key the first 12 bytes of the S padding serve as the nonce: the S3 and S4
    # lower bounds are raised to 12 (S1 and S2 already start at 15). The 2.0 branch
    # is not meant for a key, and without a key S below 12 is legal, so its ranges
    # stay as they were.
    local _s3_min=8 _s4_min=4
    if [[ "${AWG_PROTOCOL:-2.0}" == "3.1" ]]; then
        _s3_min=12
        _s4_min=12
    fi
    AWG_S1=$(rand_range 15 150)
    AWG_S2=$(rand_range 15 150)

    # Critical kernel constraint: S1+56 != S2
    # Prevents init and response messages from having the same size
    while [[ $((AWG_S1 + 56)) -eq $AWG_S2 ]]; do
        AWG_S2=$(rand_range 15 150)
    done

    # ⚠️ The 2.0 lower bounds (S3 from 8, S4 from 4) are incompatible with AmneziaWG 3.0 header
    # protection. There the ChaCha20 nonce is never transmitted: it is taken from
    # the first 12 bytes of the S padding of the message in question
    # (HEADER_PROTECTION_NONCE_SIZE = 12), so both implementations REJECT a config
    # where any of S1-S4 is below 12 while a header protection key is set. The
    # kernel module returns -EINVAL (src/netlink.c, has_protection && val16 <
    # HEADER_PROTECTION_NONCE_SIZE); amneziawg-go errors out in device/uapi.go
    # (present since v3.0.0). So the failure is LOUD - there is no silent crypto
    # weakening; verified against upstream sources on 2 aug 2026. That is why the
    # 3.1 branch raises both lower bounds to 12 (_s3_min and _s4_min above), while
    # the 2.0 branch is not meant for a key and keeps its ranges. The raise must apply to both
    # the first S3 draw and the collision retry below, otherwise the retry brings
    # S3 below 12 back.
    AWG_S3=$(rand_range "$_s3_min" 55)

    # Second size collision: response+S2 != cookie+S3, that is S3 != S2+28.
    # Message sizes (src/messages.h of the kernel module): init 148, response 92,
    # cookie reply 64. The first two were measured on the wire, the cookie one is
    # 4 (header) + 4 (receiver_index) + 24 (nonce) + 32 (cookie 16 + authtag 16).
    # That gives three ways for the final packet sizes to match:
    #   init/response   -> S2 = S1 + 56  (handled by the loop above)
    #   response/cookie -> S3 = S2 + 28  (handled here)
    #   init/cookie     -> S3 = S1 + 84  (unreachable: the minimum S1+84 is 99
    #                                     while S3 tops out at 55, no loop needed)
    # We regenerate S3 rather than S2, since S2 already passed the S1+56 check.
    while [[ $((AWG_S2 + 28)) -eq $AWG_S3 ]]; do
        AWG_S3=$(rand_range "$_s3_min" 55)
    done

    # Third collision - a DATA packet against the handshake messages (G2.14,
    # 8 oct 2026): see _awg_size_collisions. S4 is one draw of an index into the
    # list of values with no match, not a "draw until it fits" loop.
    # Each condition forbids at most one residue of S4 modulo 16, and the S4 range holds
    # at least 16 values, so free values always exist (the three conditions and the
    # excluded 16 below take at most four of sixteen). Without the helper the
    # generator stops: a silently skipped check would hand out a set that drops packets.
    # S4 = 16 is never picked: a data packet of S4 + 32 + 16k bytes is then a multiple
    # of 16 for any k, as with plain WireGuard, and that length trait stays visible.
    declare -F _awg_size_collisions >/dev/null \
        || die "Internal error: _awg_size_collisions is missing, obfuscation parameters were not generated."
    local _s4 _s4_free=()
    for ((_s4 = _s4_min; _s4 <= 27; _s4++)); do
        (( _s4 == 16 )) && continue
        [[ -z "$(_awg_size_collisions "$AWG_S1" "$AWG_S2" "$AWG_S3" "$_s4")" ]] && _s4_free+=("$_s4")
    done
    (( ${#_s4_free[@]} > 0 )) \
        || die "Internal error: no S4 without a length match (S1=$AWG_S1 S2=$AWG_S2 S3=$AWG_S3)."
    AWG_S4=${_s4_free[$(rand_range 0 $(( ${#_s4_free[@]} - 1 )))]}

    # H1-H4: 4 random non-overlapping uint32 ranges.
    # Per-install randomization protects against Russian DPI fingerprinting
    # of static H values (Discussion #38, elvaleto/Klavishnik).
    # Algorithm: 8 random uint32 → sort → 4 non-overlapping pairs.
    if [[ "${AWG_PROTOCOL:-2.0}" == "3.1" ]]; then
        # With a header protection key the wire is statistically indistinguishable for
        # any H, and random ranges no longer hide anything; H must still not overlap.
        AWG_H1=1
        AWG_H2=2
        AWG_H3=3
        AWG_H4=4
    else
        local _h_lines
        mapfile -t _h_lines < <(generate_awg_h_ranges) || true
        if [[ ${#_h_lines[@]} -ne 4 ]]; then
            die "Failed to generate H1-H4 ranges."
        fi
        AWG_H1="${_h_lines[0]}"
        AWG_H2="${_h_lines[1]}"
        AWG_H3="${_h_lines[2]}"
        AWG_H4="${_h_lines[3]}"
    fi

    # I1: CPS concealment. A value from --i1 (pinned in init as AWG_I1_PIN)
    # wins over the generator: otherwise the step 3 fallback, which calls this
    # function in another process, would silently swap it for a generated one.
    if [[ -n "${AWG_I1_PIN:-}" ]]; then
        AWG_I1="$AWG_I1_PIN"
    else
        AWG_I1=$(generate_cps_i1) || die "Could not build the I1 concealment packet - the generator returned an invalid value"
    fi

    # I2-I5 are NOT generated here (the admin sets them manually in awg0.conf, issue #71).
    # A fresh param set (first install or --preset/--jc/--jmin/--jmax) clears any stale
    # I2-I5 loaded from awgsetup_cfg.init so the new obfuscation set does not carry old
    # values (--preset regenerates the whole set).
    unset AWG_I2 AWG_I3 AWG_I4 AWG_I5

    # ContentPaddingAddition only in the 3.1 branch, value 32-128. A constant rather
    # than a draw: the generator runs before awg_common_en.sh is downloaded and does
    # not call awg_cpa_check_safe. That the value stays under the 65535 cap (above it
    # the tools silently wrap it modulo 65536) is checked by the test through that
    # predicate.
    if [[ "${AWG_PROTOCOL:-2.0}" == "3.1" ]]; then
        AWG_CPA='32-128'
        export AWG_CPA
    else
        unset AWG_CPA
    fi

    export AWG_Jc AWG_Jmin AWG_Jmax AWG_S1 AWG_S2 AWG_S3 AWG_S4 AWG_PRESET
    export AWG_H1 AWG_H2 AWG_H3 AWG_H4 AWG_I1

    log "  Jc=$AWG_Jc, Jmin=$AWG_Jmin, Jmax=$AWG_Jmax"
    if [[ "$AWG_Jc" == 0 ]]; then
        log "  Jc=0: junk packets before the handshake are off"
    fi
    log "  S1=$AWG_S1, S2=$AWG_S2, S3=$AWG_S3, S4=$AWG_S4"
    log "  H1=$AWG_H1"
    log "  H2=$AWG_H2"
    log "  H3=$AWG_H3"
    log "  H4=$AWG_H4"
    log "  I1=$AWG_I1"
    if [[ -n "${AWG_CPA:-}" ]]; then
        log "  ContentPaddingAddition=$AWG_CPA"
    fi
    log "AWG ${AWG_PROTOCOL:-2.0} parameters generated."
}

# ==============================================================================
# System optimization (new in v5.0)
# ==============================================================================

# Detect hardware characteristics
detect_hardware() {
    TOTAL_RAM_MB=$(awk '/MemTotal/ {printf "%.0f", $2/1024}' /proc/meminfo)
    CPU_CORES=$(nproc)
    MAIN_NIC=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}')
    log "Hardware: RAM=${TOTAL_RAM_MB}MB, CPU=${CPU_CORES} cores, NIC=${MAIN_NIC}"
}

# _cleanup_package_list : the packages cleanup_system removes on this OS.
# One source for both the cleanup and the step 0 question, otherwise they drift apart.
# ⚠️ OS_ID deliberately has NO default: an unknown OS must not get the destructive
# superset (snapd, lxd-agent-loader and wiping the snap directories). Empty = not Ubuntu.
_cleanup_package_list() {
    local list="modemmanager networkd-dispatcher unattended-upgrades packagekit udisks2"
    [[ "${OS_ID:-}" == "ubuntu" ]] && list="snapd $list lxd-agent-loader"
    printf '%s' "$list"
}

# _boot_critical_package_list : packages whose loss leaves the server unable to
# boot or unable to reach the network. The core of the list comes from Issue
# #223: there `apt full-upgrade` in step 1 removed packages including udev,
# initramfs-tools and netplan.io among them, and the server stopped booting.
# Without udev there is no /dev/disk/by-label, systemd never sees the partitions
# that fstab refers to by label, and it drops into emergency mode (after 90
# seconds of waiting by default, see DefaultDeviceTimeoutSec; both partitions
# were waited for in parallel, not one after the other). Some names were added
# on reasoning rather than from that incident: losing openssh-server,
# systemd-resolved or ifupdown cuts off access just as reliably.
#
# How it gets there. cleanup_system purges its own list, and the ubuntu-server
# meta-package turns out to be a reverse dependency of what is being removed, so
# it goes along. On images where it was the only manual root, everything hanging
# under it (ubuntu-standard, ubuntu-minimal and their dependencies) becomes "no
# longer required". That alone is not a removal: apt lists such packages and
# suggests `apt autoremove`. But while resolving dependencies for the upgrade
# the resolver may pick removal over upgrading, and for a package nobody needs
# any more that is the cheap choice. In Issue #223 it made exactly that choice.
# We never reproduced the resolver's decision: the outcome is known, the motive
# is not.
#
# ⚠️ The names ubuntu-server/ubuntu-minimal/ubuntu-standard exist only on
# Ubuntu. Debian has no such chain, and there the list acts as ordinary
# insurance: _installed_boot_critical simply will not find the absent ones.
#
# ⚠️ This list is NOT the hold list from cleanup_system: that one guards during
# the purge, this one during the upgrade. They overlap; their purpose differs.
_boot_critical_package_list() {
    printf '%s' "udev initramfs-tools openssh-server netplan.io netplan-generator systemd-resolved ifupdown ubuntu-minimal ubuntu-standard"
}

# _pkg_present : 0 if the package is present in any working shape. We look at
# the third Status field rather than at the "ok installed" substring: right
# after a purge or an interrupted upgrade a package can sit as half-configured
# or unpacked. For our purposes it is present and has to be protected.
_pkg_present() {
    local state
    state="$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null | awk '{print $3}')"
    case "$state" in
        ""|not-installed|config-files) return 1 ;;
        *) return 0 ;;
    esac
}

# _installed_boot_critical : the ones actually installed on this system.
# Prints one name per line; empty output is a reason to worry rather than a
# normal outcome, since udev is present on virtually every server.
_installed_boot_critical() {
    local critical_list
    critical_list="$(_boot_critical_package_list)"
    local pkg
    for pkg in $critical_list; do
        if _pkg_present "$pkg"; then
            printf '%s\n' "$pkg"
        fi
    done
}

# _awg_pkg_held <package> : 0 if the package is on hold, 1 otherwise.
# The first source is the package selection in dpkg, the first word of Status:
# apt takes the hold from there itself, and `hold ok not-installed` (the mark on
# a package not installed yet) is a hold too. The second is the
# `apt-mark showhold` list, read into a variable in full, as a fallback: it is
# built from the same selection, only through the apt cache.
# 🔴 The list is NOT piped into grep. Issue #285: on Debian 12 the check
# `apt-mark showhold | grep -qx` refused while the hold was in place. The cause
# on the reporter's host is not proven, but the mechanism reproduces with the
# real apt-mark on a long list of holds: it writes line by line, grep -q quits
# at the first match, and if more held packages sort after this one the next
# write gets SIGPIPE; under pipefail the pipeline then counts as failed
# although the line was found.
# A failing showhold does not count as a list even if it printed something:
# without the hold in dpkg that stays a refusal, not a guess in favour of a hold.
# An empty name is a refusal: otherwise the empty line that <<< adds would match
# it exactly. The name is passed literally (dpkg-query reads it as a pattern, so
# no * ? [) and assumes a single-architecture package: for a package in several
# architectures dpkg-query glues the statuses together without a separator.
_awg_pkg_held() {
    local pkg="${1:-}" status holds
    [[ -n "$pkg" ]] || return 1
    status=$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null) || status=""
    [[ "${status%% *}" == "hold" ]] && return 0
    holds=$(apt-mark showhold 2>/dev/null) || return 1
    grep -qxF -- "$pkg" <<< "$holds"
}

# _awg_apt_hold_honoured : 0 only when apt honours holds: the APT::Ignore-Hold
# setting was read and is enabled neither for every apt program nor for apt or
# apt-get alone. A program it is enabled for looks at no hold at all, and
# the step 2 guard against a second module (the hold on amneziawg-dkms) holds
# nothing, although the hold check passes. A setting that could not be read is
# a refusal too, not "off": apt-get can work without apt-config, and an enabled
# setting would then pass silently. The function logs the reason itself.
_awg_apt_hold_honoured() {
    local out err line key
    # The setting is asked three times: the general one and the ones in the
    # Binary::apt and Binary::apt-get sections. A section applies only to its
    # own program, and apt-config (itself the program apt-config) does not put
    # it in place of the general setting, and packages are installed with both
    # apt and apt-get.
    # Limit: apt-config applies the Binary::apt-config section to itself and
    # drops it from the answer. A general "true" together with
    # Binary::apt-config::APT::Ignore-Hold "false" reads as off, and apt-config
    # cannot show that. Such a setting has to be built on purpose; I did not
    # parse the apt.conf files by hand for it.
    local -a ask=(a APT::Ignore-Hold/b b Binary::apt::APT::Ignore-Hold/b c Binary::apt-get::APT::Ignore-Hold/b)
    # Only stdout is parsed: apt-config writes notices to stderr even with code
    # 0 (for example "N: Ignoring file ..." about a stray file in apt.conf.d),
    # and they must not turn the answer into nonsense. stderr is read by a
    # second run and serves only the refusal text.
    if ! out=$(apt-config shell "${ask[@]}" 2>/dev/null); then
        err=$(apt-config shell "${ask[@]}" 2>&1 >/dev/null || true)
        log_error "Could not read the apt settings (apt-config shell): cannot check whether apt honours holds (APT::Ignore-Hold). Answer: $(printf '%s' "$err" | tr '\n' ' ' | tail -c 300)"
        return 1
    fi
    # One line for each setting that is set: a='false' means set and off. An
    # empty answer means none is set. Anything else, 'true' or an answer that
    # makes no sense, is a refusal.
    while IFS= read -r line; do
        case "$line" in
            ""|"a='false'"|"b='false'"|"c='false'") continue ;;
            "a='true'") key="APT::Ignore-Hold" ;;
            "b='true'") key="Binary::apt::APT::Ignore-Hold" ;;
            "c='true'") key="Binary::apt-get::APT::Ignore-Hold" ;;
            *)
                log_error "An answer from apt-config about APT::Ignore-Hold that makes no sense: $(printf '%s' "$out" | tr '\n' ' ' | tail -c 300)"
                return 1
                ;;
        esac
        log_error "$key is enabled in the apt settings: apt ignores holds (check: apt-config dump | grep -i ignore-hold)."
        return 1
    done <<< "$out" || {
        # The loop did not run at all (the here-string did not open: out of
        # descriptors, or a long answer goes through a temp file and there is no
        # room for it). That is "not checked", not "off".
        log_error "Could not read back the apt-config answer about APT::Ignore-Hold: cannot check whether apt honours holds."
        return 1
    }
    return 0
}

# _awg_hold_refusal_log <apt-mark hold output> : before refusing, show what
# apt-mark and dpkg answered. Without it the reason (a lock, a package with no
# candidate, a damaged dpkg database) stayed in /dev/null, and the hint in the
# refusal text could point the wrong way. Both answers are folded into one line
# and cut from the start, like apt answers elsewhere: the log stamps only the
# first line, and apt usually puts the reason at the end.
_awg_hold_refusal_log() {
    local mark dpkg
    mark=$(printf '%s' "${1:-}" | tr '\n' ' ' | tail -c 300)
    dpkg=$(dpkg-query -W -f='${Status}' amneziawg-dkms 2>&1 | tr '\n' ' ' | tail -c 300)
    log_error "apt-mark hold said: ${mark:-<empty>}"
    log_error "amneziawg-dkms status in dpkg: ${dpkg:-<empty>}"
}

# _pkg_installed_ok : 0 only if the package is fully installed AND configured.
# The difference from _pkg_present is deliberate and the risk is asymmetric. For
# the SNAPSHOT, "unpacked but not configured" counts as present: the package is
# there and has to be protected. For the VERDICT before the reboot it does not:
# initramfs-tools left unpacked means postinst never ran and no initramfs was
# built for the new kernel. The server will not boot, though the package
# formally "exists".
_pkg_installed_ok() {
    # We look at the THIRD field only. A full Status line is "<want> <error>
    # <status>", and anchoring the whole "install ok installed" pins the want
    # flag as well: `apt-mark hold` sets "hold ok installed", so a perfectly
    # healthy package would read as lost. That is not theoretical here -
    # cleanup_system goes out of its way to preserve operator holds. The
    # installed state still rejects what this predicate exists for: unpacked,
    # half-configured, half-installed, config-files.
    [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null | awk '{print $3}')" == "installed" ]]
}

# _pkgs_installed_ok <package>... : 0 if EVERY one is fully installed and configured.
_pkgs_installed_ok() {
    local p
    for p in "$@"; do _pkg_installed_ok "$p" || return 1; done
    return 0
}

# _awg_pkg_state <package> : the third field of the package Status (installed,
# unpacked, half-configured, config-files...), whatever the hold selection; for
# a package dpkg does not know, not-installed. Code 2 when dpkg could not be
# asked: "could not check" must not read as "no such package".
_awg_pkg_state() {
    local q e
    [[ -n "${1:-}" ]] || return 2
    if ! q=$(LC_ALL=C dpkg-query -W -f='${Status}' "$1" 2>/dev/null); then
        e=$(LC_ALL=C dpkg-query -W -f='${Status}' "$1" 2>&1 >/dev/null || true)
        [[ "$e" == *"no packages found matching"* ]] || return 2
        q="unknown ok not-installed"
    fi
    q="${q##* }"
    [[ -n "$q" ]] || return 2
    printf '%s' "$q"
}

# _awg_kmod_prebuilt_present : 0 if a prebuilt ARM module package is
# installed; 1 if not; 2 if dpkg could not be asked (for --repair-module
# admission that is a refusal, not "no": "could not" must not read as "none").
_awg_kmod_prebuilt_present() {
    local q e
    if ! q=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'amneziawg-kmod-*' 2>/dev/null); then
        e=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'amneziawg-kmod-*' 2>&1 >/dev/null || true)
        [[ "$e" == *"no packages found matching"* ]] && return 1
        return 2
    fi
    awk '$NF != "not-installed" && $NF != "config-files" {f=1} END {exit !f}' <<<"$q"
}

# _awg_dpkg_busy : 0 if apt or dpkg is running OR that cannot be checked (no
# process table, some process's fd list unreadable); 1 if certainly idle. The
# holder of the dpkg lock files is looked up in /proc, not with fuser: psmisc
# may be missing, and fuser ... || true would then answer "idle" silently.
_awg_dpkg_busy() {
    local p
    p=$(find "$AWG_PROC_DIR" -mindepth 1 -maxdepth 1 -name '[0-9]*' -print -quit 2>/dev/null)
    [[ -n "$p" ]] || return 0
    p=$(find "$AWG_PROC_DIR"/[0-9]*/fd -maxdepth 0 -type d ! -readable -print -quit 2>/dev/null)
    [[ -z "$p" ]] || return 0
    p=$(find "$AWG_PROC_DIR"/[0-9]*/fd -mindepth 1 -maxdepth 1 \
            \( -lname "$AWG_DPKG_DIR/lock-frontend" -o -lname "$AWG_DPKG_DIR/lock" \) -print -quit 2>/dev/null)
    [[ -n "$p" ]]
}

# The snapshot SURVIVES installer restarts and can only grow.
#
# The installer itself asks the user to run it again after a failure, and by
# then a package may already be gone: apt can remove udev and then fail, in
# which case the check at the end of the step never runs at all. A snapshot
# taken afresh on the next run will not see the removed package, and the check
# will compare the system against an impoverished baseline - staying silent
# about exactly the state it was written for. So we merge with what was
# recorded earlier.
#
# ONLY known names are taken from the file: a corrupted or substituted file must
# not turn into a list of arbitrary packages to install.
_boot_critical_snapshot() {
    local now stored known union
    now="$(_installed_boot_critical)"
    stored=""
    if [[ -e "$BOOT_CRITICAL_SNAPSHOT_FILE" && ! -r "$BOOT_CRITICAL_SNAPSHOT_FILE" ]]; then
        # Otherwise an unreadable file is indistinguishable from a missing one:
        # the list would quietly shrink and the function would immediately
        # overwrite the history with it, while its contract is to only grow.
        log_warn "$BOOT_CRITICAL_SNAPSHOT_FILE exists but cannot be read. The list from previous runs will not be taken into account."
    elif [[ -r "$BOOT_CRITICAL_SNAPSHOT_FILE" ]]; then
        known="$(_boot_critical_package_list | tr ' ' '\n')"
        stored="$(grep -Fxf <(printf '%s\n' "$known") "$BOOT_CRITICAL_SNAPSHOT_FILE" 2>/dev/null || true)"
    fi
    union="$(printf '%s\n%s\n' "$now" "$stored" | grep -v '^$' | sort -u)"
    if [[ -n "$union" ]]; then
        mkdir -p "$AWG_DIR" 2>/dev/null || true
        printf '%s\n' "$union" > "$BOOT_CRITICAL_SNAPSHOT_FILE" 2>/dev/null \
            || log_warn "Could not save the protected package list to $BOOT_CRITICAL_SNAPSHOT_FILE. The check survives this run but not the next one."
    fi
    printf '%s' "$union"
}

# _verify_boot_critical : the last line of defence before the reboot. Takes the
# snapshot made BEFORE the upgrade and compares it against the state right now.
#
# The call sits right next to request_reboot and must not drift away from it.
# The whole point is that nothing capable of removing a package runs after it:
# step 1 still has install_packages between the upgrade and the reboot, and that
# calls apt install without --no-remove. A check placed before it would leave a
# window of exactly the class it is meant to close.
#
# Why this is needed at all: apt is allowed to remove packages in order to
# resolve dependencies, and in Issue #223 udev went that way - the server
# stopped booting, and the reboot is one we trigger ourselves. So the catch
# belongs here, while the server is still reachable: after the reboot the repair
# would need the hosting provider's console.
_verify_boot_critical() {
    local critical_before="$1"
    if [[ -z "$critical_before" ]]; then
        log_warn "The protected package list is empty, there is nothing to compare against. That is abnormal for Ubuntu and Debian: check dpkg-query -W udev, the server may fail to boot after the reboot."
        return 0
    fi
    local critical_lost=""
    local pkg
    for pkg in $critical_before; do
        _pkg_installed_ok "$pkg" || critical_lost+="$pkg "
    done
    [[ -n "$critical_lost" ]] || return 0
    critical_lost="${critical_lost% }"

    # Before blaming the upgrade: a broken dpkg produces exactly the same
    # picture, and a message saying "packages were removed" would send the
    # diagnosis the wrong way.
    _dpkg_usable || die "dpkg stopped answering, so there is no way to check the package state. Do NOT reboot the server. Run: dpkg --configure -a; apt-get check - then start the installer again."

    log_warn "Packages the server cannot boot without have disappeared: $critical_lost"
    log_warn "Restoring them..."
    local restore_out restore_rc

    # Stage 1: ONE transaction with every lost name at once.
    # What matters is WHAT becomes a resolver goal. One at a time, `apt-get
    # install udev` knows nothing about the other lost names: they are not
    # goals, and apt is free to leave them absent. In one command they all
    # become goals and apt looks for a version set that suits the group. In
    # Issue #223 the per-package pass produced five refusals and a single
    # transaction was never tried, which is the reason to start with it.
    # ⚠️ Not a guarantee, for two reasons.
    # First: if the old version is pinned by a package that is NOT in the lost
    # list (in Issue #223 that was systemd-resolved, with a Depends on exactly
    # 8.12 of both systemd and libsystemd-shared; the second link there is udev
    # declaring Breaks on a systemd older than 8.17, and together the two
    # conditions locked the group), it does not become a goal here either. apt
    # MAY touch it anyway and sometimes does, but that is its
    # choice, not an obligation: it prefers to leave non-goal packages alone.
    # Second: --no-remove aborts the transaction on ANY removal in the plan, not
    # only on removing something protected. A solution of the form "drop the
    # package in the way and install the group" is rejected outright.
    # Hence stage 2 below, and the final verdict from the full-set re-check. The
    # flag is still needed: restoring one package must not cost another.
    restore_out="$(DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y --no-remove $critical_lost 2>&1)"
    restore_rc=$?
    # The wording is cautious on purpose: a zero from apt means "there was
    # nothing to do" just as much as "done". Whether the packages are back is
    # decided by stage 2 below and the full-set re-check, not by this line.
    if [[ "$restore_rc" -eq 0 ]]; then
        log "The single transaction completed without errors."
    elif [[ -n "$restore_out" ]]; then
        log_warn "Single transaction did not work (code $restore_rc), trying one by one. apt said: $(printf '%s' "$restore_out" | tr '\n' ' ' | tail -c 300)"
    else
        log_warn "Single transaction did not work (code $restore_rc) and apt produced no output. Trying one by one."
    fi

    # Stage 2: one at a time, and only for those still missing.
    # A separate pass is needed because a single name with no installation
    # candidate aborts the whole transaction, and then nothing is restored,
    # including packages that install perfectly well. This lesson is already
    # paid for in this project: cleanup_system (defined BELOW in this file)
    # installs netplan.io and netplan-generator separately, because on Debian
    # 12 the latter does not exist and it kills the whole transaction.
    for pkg in $critical_lost; do
        _pkg_installed_ok "$pkg" && continue
        restore_out="$(DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y --no-remove "$pkg" 2>&1)"
        restore_rc=$?
        if [[ "$restore_rc" -eq 0 ]] && _pkg_installed_ok "$pkg"; then
            log "Restored: $pkg"
        elif [[ "$restore_rc" -eq 0 ]]; then
            # apt also returns zero when it decided there was nothing to do.
            # Without this branch the log would contradict itself: "Restored"
            # and three lines below "Boot-critical packages missing".
            log_warn "apt reported success, but $pkg is still not installed."
        elif [[ -n "$restore_out" ]]; then
            # Single line: log_msg timestamps only the first one, and a
            # multi-line answer breaks the log format exactly where it will
            # later be parsed.
            log_warn "Failed to install $pkg (code $restore_rc). apt said: $(printf '%s' "$restore_out" | tr '\n' ' ' | tail -c 300)"
        else
            log_warn "Failed to install $pkg (code $restore_rc) and apt produced no output: the command probably did not run at all."
        fi
    done

    # Re-check the WHOLE set, not just what went missing. The direct route to
    # losing a neighbour is closed by --no-remove above; this is the fallback for
    # the day that stops holding.
    local still_lost=""
    for pkg in $critical_before; do
        _pkg_installed_ok "$pkg" || still_lost+="$pkg "
    done
    if [[ -n "$still_lost" ]]; then
        still_lost="${still_lost% }"
        log_error "Do NOT reboot the server: in its current state it will not come back."
        log_error "Boot-critical packages missing: $still_lost"
        log_error "Try installing them in ONE command, every name at once: sudo apt-get install $still_lost"
        log_error "One command rather than one at a time: that way apt picks versions for the whole group at once."
        log_error "No -y on purpose: if apt then wants to REMOVE something, read the list before you confirm. Losing one more of the packages above only makes things worse."
        log_error "If apt answers that a package not in your command is in the way (of the form 'X : Breaks: Y' or 'X : Depends: Y'), add Y to the same command: in Issue #223 that turned out to be systemd, which is not in the list above."
        log_error "If apt refuses because of held packages, release the hold: sudo apt-mark unhold <name>"
        log_error "If a package is gone from the repositories (renamed by a release upgrade), drop its name from $BOOT_CRITICAL_SNAPSHOT_FILE"
        die "Stopping while the server is still reachable. Deal with the above, then run the installer again."
    fi
    log "Boot-critical packages restored."
}


# _die_upgrade_failed : name the cause of a failed upgrade and stop.
#
# Pulled out into its own function for a reason, not for tidiness. While this
# reasoning lived inline inside step1_update_and_optimize, tests could only
# check it by grepping the source, and an outside review showed that almost any
# mutation inside survived the whole suite green: deleting the second lock
# measurement, inverting the condition, dropping -s, dropping timeout. A test
# can load a function whole and assert WHICH verdict is printed for WHICH state.
#
# The rule of this block: name the cause by evidence, not by guess. The previous
# version blamed the dpkg lock unconditionally, including when fuser had found
# nothing, and sent the investigation the wrong way: in Issue #223 the real
# answer was a resolver refusal.
_die_upgrade_failed() {
    local lock_holder apt_why apt_why_rc
    # Measure AGAIN rather than reusing the sample taken before the retry:
    # dpkg --configure -a and a whole second apt run happened in between, and
    # the process found earlier may have exited while a new one appeared.
    lock_holder="$(fuser /var/lib/dpkg/lock-frontend 2>/dev/null | tr -s ' ' || true)"
    if [[ -n "$lock_holder" ]]; then
        die "System update failed and the dpkg lock is held by:${lock_holder}. Wait for those processes to finish or run: systemctl stop unattended-upgrades; dpkg --configure -a - then run the script again."
    fi
    if _pkg_present amneziawg-dkms; then
        log_warn "The AmneziaWG module is already installed on this server. If a kernel upgrade (7.0.0-38 and later) left packages unconfigured, the module is built and the unfinished packages are configured by: sudo bash $0 --repair-module"
    fi
    # The dry run (-s) asks apt whether a plan resolves. Its refusal usually
    # means dependencies, but not always: an unparsable sources.list, missing
    # package lists or a damaged dpkg state fail exactly the same way. So its
    # answer is QUOTED, not interpreted.
    # The timeout belongs here, on the fatal path: the real attempts above go
    # without one deliberately, while hanging here is not acceptable - that SSH
    # session may be all the user has left. timeout itself is always there,
    # coreutils is Essential.
    apt_why="$(timeout 120 env DEBIAN_FRONTEND=noninteractive apt-get upgrade -s --with-new-pkgs 2>&1)"
    apt_why_rc=$?
    if [[ "$apt_why_rc" -eq 0 ]]; then
        die "System update failed, but the dependencies resolve on a re-check, so they are not the cause. Look at the apt output on screen, it is not written to the log file: usually network or mirror, disk space on / or /boot, or the package's own script."
    fi
    if [[ -n "$apt_why" ]]; then
        die "System update failed. The dependency re-check answered: $(printf '%s' "$apt_why" | tr '\n' ' ' | tail -c 400)"
    fi
    # Third outcome: the check failed and said nothing. Claiming anything about
    # dependencies here is exactly how an unknown turns into a confident wrong
    # diagnosis.
    die "System update failed, and the dependency re-check did not answer either (code $apt_why_rc, no output; code 124 means it did not finish within 120 seconds). Look at the apt output on screen, it is not written to the log file."
}

# _warn_kept_back : say out loud that not everything was upgraded.
# apt-get upgrade leaves a package at its current version when upgrading it
# would require removing a neighbour, and returns ZERO while doing so. That is
# the deliberate trade (see the upgrade block in step 1), but staying silent
# about it is not acceptable: with full-upgrade this outcome was rare (it held
# back little beyond packages under hold and whatever Ubuntu itself phases),
# whereas with upgrade it is routine, and without a dedicated line it would pass
# entirely unnoticed. A warning, not a failure: the server boots either way, but
# this list is what decides a future investigation.
#
# ⚠️ apt gives no machine-readable list of what it held back, so this uses
# upgradable, which is a SUPERSET: packages under hold and packages stuck on an
# unresolvable chain land there too. Passing it off as something narrower is not
# acceptable, and the message below does not.
_warn_kept_back() {
    local raw rc kept list
    raw="$(apt list --upgradable 2>/dev/null)"
    rc=$?
    # Take the exit code from apt ITSELF, not from the pipeline: in a pipeline
    # it comes from awk unless pipefail is set, and then a failing apt reads as
    # "nothing to upgrade". The branch below decides between silence and a
    # warning, so it must not rest on a global shell option.
    if [[ "$rc" -ne 0 ]]; then
        # A failure of the check itself must not turn into contented silence:
        # this function exists for diagnosability, so its own failure has to be
        # audible.
        log_warn "Could not obtain the list of packages left behind (apt list returned $rc). Check by hand: apt list --upgradable"
        return 0
    fi
    kept="$(printf '%s\n' "$raw" | awk -F/ '/\//{printf "%s ", $1}')"
    [[ -n "${kept// /}" ]] || return 0
    list="${kept% }"
    # Truncation is EXPLICIT and marked: on a server with months of pending
    # updates this list runs into thousands of characters, and silent truncation
    # nearby has already been called out as a defect.
    if [[ "${#list}" -gt 400 ]]; then
        list="${list:0:400}... (truncated, full list: apt list --upgradable)"
    fi
    log "Not every package was upgraded, these stayed at their current versions: $list"
    log "Most often this means upgrading such a package would have to remove another one, which we deliberately do not do (Issue #223), or that the release is still being phased in. The list is not exhaustive though: packages under hold and packages stuck on unresolvable dependencies show up here too. If the list is not empty and it worries you, look at the reason: apt-get -s upgrade"
}

# _boot_critical_guard : take the snapshot and verify it. The wrapper exists for
# the places that have not taken a snapshot yet, which is step 2.
#
# ⚠️ The self-tests sit HERE, before the assignment, and not inside
# _boot_critical_snapshot, and that matters: a die inside a command
# substitution would only end the subshell, the script would carry on with an
# empty snapshot, and the fatal check would silently become optional.
_boot_critical_guard() {
    _dpkg_usable || die "dpkg does not answer, and without it there is no way to tell whether udev and initramfs-tools survive the reboot (Issue #223). Run: dpkg --configure -a; apt-get check - then start the installer again."
    _pkg_present dpkg || die "Could not determine package state (dpkg-query or awk do not behave as expected). Without it there is no way to be sure the server will boot (Issue #223)."
    local snapshot
    snapshot="$(_boot_critical_snapshot)"
    _verify_boot_critical "$snapshot"
}

# _dpkg_usable : 0 if dpkg answers can be trusted.
# Telling "package not installed" from "dpkg database is broken" by return code is NOT
# possible: measured on Ubuntu 24.04, both give rc=1. So ask about a package that is
# certainly installed: if even that one is missing, the mechanism is broken, not the
# packages. Without this an empty list would silently skip the question, and step 1
# would later run with a working dpkg and remove what was never asked about.
_dpkg_usable() {
    command -v dpkg-query >/dev/null 2>&1 || return 1
    dpkg-query -W -f='${Status}' dpkg 2>/dev/null | grep -q "ok installed"
}

# _cloud_init_removable : 0 if an installed cloud-init will actually be removed.
# cloud-init sits outside the list above: it is removed only when it does NOT manage the
# network. That answer is needed in two places, the cleanup itself and the step 0
# question, so it lives here. Otherwise consent would be asked about one set while a
# different one gets removed, which is exactly the complaint behind issue #213.
# 🔴 Any FAILED check means "manages the network, leave it alone". The costs are not
# symmetric: a cloud-init left in place costs tens of megabytes, one removed by mistake
# costs the network after the next reboot on a remote server. That is why ls by glob is
# gone from here: it returns rc=2 both when the directory is missing and when nothing matched.
_cloud_init_removable() {
    dpkg-query -W -f='${Status}' cloud-init 2>/dev/null | grep -q "ok installed" || return 1
    local f
    if [ -d /etc/netplan ]; then
        [ -r /etc/netplan ] || return 1
        for f in /etc/netplan/*cloud-init*; do
            [ -e "$f" ] && return 1
        done
        grep -rq "cloud-init" /etc/netplan/ 2>/dev/null
        case $? in
            0) return 1 ;;
            1) : ;;
            *) return 1 ;;
        esac
    fi
    if [ -f /etc/network/interfaces ] && grep -q "cloud-init" /etc/network/interfaces 2>/dev/null; then
        return 1
    fi
    # On Debian cloud-init writes here rather than into the main file.
    if [ -d /etc/network/interfaces.d ] \
       && grep -rq "cloud-init" /etc/network/interfaces.d/ 2>/dev/null; then
        return 1
    fi
    return 0
}

# _snaps_dir_readable : 0 if the snap directory exists and is readable.
# An empty answer from _user_snaps with an unreadable directory means "could not look",
# not "no snaps". Confusing the two is not allowed: the default of a destructive question
# depends on it.
_snaps_dir_readable() {
    [ -d /var/lib/snapd/snaps ] && [ -r /var/lib/snapd/snaps ]
}

# _user_snaps : names of snaps installed by the USER, one per line, WITHOUT duplicates.
# The directory holds one file per RETAINED REVISION, so without the dedup a snap that
# has ever been refreshed would appear in the warning several times in a row.
# Only snaps that carry no user data count as base ones: snapd, bare and core*.
# 🔴 lxd is NOT filtered: LXD from a snap keeps its containers and their data in
# /var/snap/lxd, and calling such a host "nothing to lose" means wiping them silently.
# ⚠️ Read the files rather than the output of 'snap list': the snap binary may already be
# gone from an earlier run, and the list would silently come back empty.
_user_snaps() {
    local f name
    for f in /var/lib/snapd/snaps/*.snap; do
        [ -e "$f" ] || continue
        name="${f##*/}"; name="${name%_*.snap}"
        case "$name" in
            snapd|bare|core|core[0-9]*) continue ;;
        esac
        printf '%s\n' "$name"
    done | sort -u
}

# configure_client_ipv6_direct : the CLIENT_IPV6_DIRECT key (flag --client-ipv6-direct,
# PR #260) - IPv4 through the tunnel, the device's IPv6 directly, the LAN reachable.
# Mode 2 only: in mode 1 iOS AmneziaVPN does not bring the tunnel up without ::/0,
# and in mode 3 there is no IPv6 route anyway. With --allow-ipv6-tunnel the key
# contradicts itself. The flag switches it on, a saved value survives runs; to
# switch it off write CLIENT_IPV6_DIRECT=0 in init. The value from the file is
# checked BEFORE the flag: otherwise the flag would overwrite a broken line with 1
# and hide it (as with NO_PREBUILT).
configure_client_ipv6_direct() {
    case "${CLIENT_IPV6_DIRECT:-0}" in
        0|1) ;;
        *) die "CLIENT_IPV6_DIRECT='$CLIENT_IPV6_DIRECT' in $CONFIG_FILE is not valid (use 0 or 1)." ;;
    esac
    [[ "${CLI_CLIENT_IPV6_DIRECT:-0}" -eq 1 ]] && CLIENT_IPV6_DIRECT=1
    if [[ "${CLIENT_IPV6_DIRECT:-0}" -ne 1 ]]; then
        CLIENT_IPV6_DIRECT=0
        return 0
    fi
    if [[ "${ALLOW_IPV6_TUNNEL:-0}" -eq 1 ]]; then
        die "--client-ipv6-direct does not go with --allow-ipv6-tunnel: the first sends the devices' IPv6 around the tunnel, the second carries it through the tunnel. Pick one; a saved key is switched off with CLIENT_IPV6_DIRECT=0 in $CONFIG_FILE."
    fi
    case "${ALLOWED_IPS_MODE:-}" in
        1) die "--client-ipv6-direct works in mode 2 (--route-amnezia). In mode 1 iOS AmneziaVPN needs the ::/0 route: without it the tunnel does not come up. Run with --route-amnezia or switch the key off with CLIENT_IPV6_DIRECT=0 in $CONFIG_FILE." ;;
        3) log_warn "--client-ipv6-direct changes nothing in mode 3: a custom list of networks gets no IPv6 route anyway." ;;
    esac
    log_warn "CLIENT_IPV6_DIRECT=1: the IPv6 of client devices will go around the VPN, directly through the provider. Sites opened over IPv6 will see the device's real address, and a resource blocked by the provider and reachable over IPv6 stays blocked."
    if [[ "${config_exists:-0}" -eq 1 ]]; then
        _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "Clients already issued lose the IPv6 route with a plain regen: sudo bash $MANAGE_SCRIPT_PATH regen, then import the profiles again."
    fi
}

# configure_clients_subdir : the CLIENTS_SUBDIR key (flag --clients-subdir, D#436) -
# client files in $AWG_DIR/clients instead of $AWG_DIR itself. The flag turns it
# on, the saved value holds between runs. The value from the file is checked
# BEFORE the flag, as with CLIENT_IPV6_DIRECT. New installs only: on a server that
# already has clients only new ones would get the folder, and there is
# deliberately no move - such a server is switched by a reinstall (backup,
# install with the flag, restore).
configure_clients_subdir() {
    case "${CLIENTS_SUBDIR:-0}" in
        0|1) ;;
        *) die "CLIENTS_SUBDIR='$CLIENTS_SUBDIR' in $CONFIG_FILE is not valid (allowed: 0 or 1)." ;;
    esac
    if [[ "${CLI_CLIENTS_SUBDIR:-0}" -eq 1 && "${CLIENTS_SUBDIR:-0}" -ne 1 ]]; then
        if compgen -G "$AWG_DIR/*.conf" > /dev/null; then
            die "--clients-subdir works on a new install only: $AWG_DIR already has client files (*.conf), and the installer does not move them. To switch this server to the folder: sudo bash $MANAGE_SCRIPT_PATH backup, a copy of the archive from $AWG_DIR/backups outside $AWG_DIR (removal deletes that folder), removal (--uninstall), install with --clients-subdir, then restore that archive."
        fi
        CLIENTS_SUBDIR=1
    fi
    [[ "${CLIENTS_SUBDIR:-0}" -eq 1 ]] || CLIENTS_SUBDIR=0
    return 0
}

# Consent for removing system packages (issue #213). Asked at STEP 0, where the other
# questions already live: everything after that should run without a human present.
# The answer is stored in awgsetup_cfg.init so a repeated or resumed run does not ask
# again and, more importantly, does not read silence as consent.
configure_package_cleanup() {
    [[ "$NO_TWEAKS" -eq 1 ]] && return 0
    # The decision already exists: a command line flag or a record from an earlier run.
    [[ -n "$KEEP_PACKAGES" ]] && return 0

    if ! _dpkg_usable; then
        KEEP_PACKAGES=1
        log_warn "Could not query dpkg, so I will leave the system packages alone."
        return 0
    fi

    local installed=() pkg
    for pkg in $(_cleanup_package_list); do
        if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed"; then
            installed+=("$pkg")
        fi
    done
    # cloud-init is removed by a separate branch of the cleanup and only when it does not
    # manage the network, so it joins the list under the same condition: the question has
    # to be about exactly what will actually be removed.
    if _cloud_init_removable; then
        installed+=("cloud-init")
    fi

    # The snap directories are wiped by a separate rm -rf that does NOT depend on snapd
    # making the list above: the package may sit in 'deinstall ok config-files' state.
    local snap_dirs=0
    if [[ "${OS_ID:-}" == "ubuntu" ]] && { [ -d /snap ] || [ -d /var/snap ]; }; then
        snap_dirs=1
    fi

    if [ ${#installed[@]} -eq 0 ] && [ "$snap_dirs" -eq 0 ]; then
        KEEP_PACKAGES=0
        return 0
    fi

    # Look for the user snaps only when something threatens them: on Debian snapd is not in the list.
    local snaps="" snaps_unknown=0
    if [ "$snap_dirs" -eq 1 ] || [[ " ${installed[*]} " == *" snapd "* ]]; then
        if _snaps_dir_readable; then
            snaps="$(_user_snaps | tr '\n' ' ')"; snaps="${snaps% }"
        else
            snaps_unknown=1
        fi
    fi

    log_warn "The server is being set up as single-purpose, so these packages will be removed:"
    [ ${#installed[@]} -gt 0 ] && log_warn "  ${installed[*]}"
    if [ "$snap_dirs" -eq 1 ]; then
        log_warn "  Plus the /snap, /var/snap and /var/lib/snapd directories with every snap and its data."
        if [ "$snaps_unknown" -eq 1 ]; then
            log_warn "  Could not check what you have installed: the snap directory is not accessible."
        elif [[ -n "$snaps" ]]; then
            log_warn "  Your snaps that would be lost: $snaps"
        fi
    fi
    if [[ " ${installed[*]} " == *" cloud-init "* ]]; then
        log_warn "  Removing cloud-init also wipes the /etc/cloud and /var/lib/cloud directories."
    fi

    if [[ "$AUTO_YES" -eq 1 ]]; then
        KEEP_PACKAGES=0
        log "Removal auto-confirmed (--yes). To keep the packages: --keep-packages."
        return 0
    fi

    # Something to lose means removing ONLY on an explicit yes (an allowlist, like every
    # other destructive question in the script). The earlier version tested the answer for
    # the letter n, so "no thanks", a stray key or any answer in another language meant REMOVE.
    local risky=0
    if [[ -n "$snaps" ]] || [ "$snaps_unknown" -eq 1 ]; then risky=1; fi

    local answer="" hint="[Y/n]"
    [ "$risky" -eq 1 ] && hint="[y/N]"
    if ! read -rp "Remove these packages? $hint: " answer < /dev/tty; then
        KEEP_PACKAGES=1
        log_warn "No terminal available, could not ask - keeping the packages."
        return 0
    fi
    # Trim spaces and CR: an answer from putty arrives with a trailing \r.
    answer="$(printf '%s' "$answer" | tr -d '[:space:]')"

    if [ "$risky" -eq 1 ]; then
        case "$answer" in
            [Yy]|[Yy][Ee][Ss]|да|Да|ДА|д|Д) KEEP_PACKAGES=0 ;;
            *)                              KEEP_PACKAGES=1 ;;
        esac
    else
        case "$answer" in
            [Nn]|[Nn][Oo]|нет|Нет|НЕТ|не|Не|н|Н) KEEP_PACKAGES=1 ;;
            *)                                    KEEP_PACKAGES=0 ;;
        esac
    fi

    if [[ "$KEEP_PACKAGES" -eq 1 ]]; then
        log "Keeping the packages. The firewall, Fail2Ban and the optimization stay in place."
    fi
    return 0
}

# Remove unnecessary packages and services
cleanup_system() {
    log "Cleaning system of unnecessary components..."

    # Snapshot default route BEFORE cleanup - detects when we break the network.
    # Issue #84: on clean Ubuntu 26.04 server (subiquity, no cloud-init netplan
    # markers) apt-get autoremove after purging cloud-init removed
    # netplan-generator as a transitive dep, and the server lost its IP on reboot.
    local pre_default_route
    pre_default_route="$(ip -4 route show default 2>/dev/null | head -1 || true)"
    log_debug "Pre-cleanup default route: ${pre_default_route:-<none>}"

    # apt-mark hold for critical network stack packages: defence against
    # accidental removal via transitive deps. Covers both netplan naming
    # variants (netplan.io on 24.04, netplan-generator on 25.10/26.04) plus
    # systemd-resolved and netcfg/ifupdown legacy. There is no standalone
    # systemd-networkd package - the binary lives inside systemd, nothing to hold.
    # Before holding, check whether the user holds the package already, so the
    # unhold below never releases a user's own hold.
    local _hold_pkgs="netplan.io netplan-generator systemd-resolved netcfg ifupdown"
    local _held_actual=()
    local _hpkg
    for _hpkg in $_hold_pkgs; do
        if dpkg-query -W -f='${Status}' "$_hpkg" 2>/dev/null | grep -q "ok installed"; then
            # Skip if user already held - that hold is not ours to release.
            # Ask the dpkg selection, not only showhold: a failing showhold must not
            # pass a user's hold for the one released at the end.
            if _awg_pkg_held "$_hpkg"; then
                continue
            fi
            apt-mark hold "$_hpkg" >/dev/null 2>&1 && _held_actual+=("$_hpkg")
        fi
    done
    [ ${#_held_actual[@]} -gt 0 ] && log_debug "Apt-mark hold: ${_held_actual[*]}"

    # Packages to remove (safe for VPS)
    # snapd and lxd-agent-loader — Ubuntu only, not present on Debian
    local packages_to_remove=()
    local pkg
    local cleanup_list
    cleanup_list="$(_cleanup_package_list)"
    for pkg in $cleanup_list; do
        if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed"; then
            packages_to_remove+=("$pkg")
        fi
    done

    if [ ${#packages_to_remove[@]} -gt 0 ]; then
        log "Removing: ${packages_to_remove[*]}"
        DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold purge -y "${packages_to_remove[@]}" || log_warn "Error removing some packages"
    fi

    # Cleaning snap artifacts (Ubuntu only)
    if [[ "${OS_ID:-}" == "ubuntu" && -d /snap ]]; then
        log "Cleaning snap artifacts..."
        rm -rf /snap /var/snap /var/lib/snapd 2>/dev/null || log_warn "snap cleanup error"
    fi

    # cloud-init: remove only if NOT managing network
    # Conservative approach: check cloud-init markers first, then renderer
    if dpkg-query -W -f='${Status}' cloud-init 2>/dev/null | grep -q "ok installed"; then
        if _cloud_init_removable; then
            log "Removing cloud-init (network doesn't depend on it)..."
            # The directories go only when the package is surely gone: apt
            # reported success AND dpkg no longer knows it. Otherwise a
            # half-removed cloud-init was left without its files, and the next
            # upgrade asked about cloud.cfg (Issue #409). The apt code alone
            # proves nothing: with APT::Get::Simulate, for example, it is 0 and
            # nothing is removed.
            local _ci_out _ci_rc=0 _ci_st
            _ci_out=$(DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold purge -y cloud-init 2>&1) || _ci_rc=$?
            _ci_st=$(LC_ALL=C dpkg-query -W -f='${Status}' cloud-init 2>&1) || true
            if [[ "$_ci_rc" -eq 0 && ( "$_ci_st" == *not-installed || "$_ci_st" == *"no packages found"* ) ]]; then
                rm -rf /etc/cloud /var/lib/cloud 2>/dev/null
            else
                log_warn "cloud-init was not removed (apt code $_ci_rc, dpkg status: ${_ci_st:-empty}): it stays and runs on the next boot, /etc/cloud and /var/lib/cloud left in place. apt said: $(printf '%s' "$_ci_out" | tail -n 3 | tr '\n' ' ')"
            fi
        else
            log_warn "cloud-init manages network — skipping removal."
        fi
    fi

    # apt-get autoremove dropped (was the source of Issue #84 on Ubuntu 26.04
    # ISO): autoremove zapped netplan-generator as a transitive dep of
    # cloud-init. Orphans left after purge take ~50-200 MB - acceptable trade
    # for stability. User can manually run apt-get autoremove --no-install-recommends.

    # Release apt-mark holds so packages do not stay frozen for the user.
    local _upkg
    for _upkg in "${_held_actual[@]}"; do
        apt-mark unhold "$_upkg" >/dev/null 2>&1 || true
    done

    # Verify default route is still present. If lost, attempt recovery.
    # We reinstall netplan.io unconditionally (present on every supported
    # distro). netplan-generator only ships from Ubuntu 25.10+ / Debian 13+ -
    # gate the install behind apt-cache show so Debian 12 does not abort the
    # transaction trying to fetch a non-existent package.
    local post_default_route
    post_default_route="$(ip -4 route show default 2>/dev/null | head -1 || true)"
    if [[ -n "$pre_default_route" && -z "$post_default_route" ]]; then
        log_error "Default route lost after cleanup. Attempting recovery..."
        DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y --no-install-recommends \
            netplan.io 2>/dev/null || true
        if apt-cache show netplan-generator &>/dev/null; then
            DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y --no-install-recommends \
                netplan-generator 2>/dev/null || true
        fi
        systemctl restart systemd-networkd 2>/dev/null || true
        netplan apply 2>/dev/null || true
        # Route-wait loop: up to ~26 seconds, polling every 1-5 seconds.
        # Fixed sleeps are unreliable - DHCP route appearance on slow VMs is
        # unpredictable.
        local _wait
        for _wait in 1 2 3 5 5 5 5; do
            post_default_route="$(ip -4 route show default 2>/dev/null | head -1 || true)"
            [[ -n "$post_default_route" ]] && break
            sleep "$_wait"
        done
        # Last-ditch: bring up the interface from pre_default_route. Try
        # networkctl renew first (for systemd-networkd-managed link); if the
        # route still does not come back, fall through to dhclient (ifupdown).
        if [[ -z "$post_default_route" ]]; then
            local _iface
            _iface="$(awk '{for (i=1; i<=NF; i++) if ($i == "dev") { print $(i+1); exit } }' <<<"$pre_default_route")"
            if [[ -n "$_iface" ]]; then
                log_warn "Last-ditch attempt to bring $_iface up..."
                ip link set "$_iface" up 2>/dev/null || true
                if command -v networkctl &>/dev/null; then
                    networkctl renew "$_iface" 2>/dev/null || true
                    sleep 3
                    post_default_route="$(ip -4 route show default 2>/dev/null | head -1 || true)"
                fi
                # If networkctl did not bring the route back (or is absent) - dhclient.
                if [[ -z "$post_default_route" ]] && command -v dhclient &>/dev/null; then
                    dhclient -4 "$_iface" 2>/dev/null || true
                    sleep 3
                    post_default_route="$(ip -4 route show default 2>/dev/null | head -1 || true)"
                fi
            fi
        fi
        if [[ -z "$post_default_route" ]]; then
            die "Network did not recover after cleanup_system. Restore it from the console (e.g. sudo dhclient -4 <iface>) and retry the installer with --no-tweaks flag."
        fi
        log_warn "Network recovered: $post_default_route"
    fi

    log "System cleanup completed."
}

# Swap configuration
optimize_swap() {
    log "Optimizing swap..."
    local target_swap_mb

    if [[ $TOTAL_RAM_MB -le 2048 ]]; then
        target_swap_mb=1024
    else
        target_swap_mb=512
    fi

    # Check current swap
    local current_swap_mb
    current_swap_mb=$(free -m | awk '/Swap:/ {print $2}')

    if [[ $current_swap_mb -ge $target_swap_mb ]]; then
        log "Swap is already sufficient: ${current_swap_mb}MB (target: ${target_swap_mb}MB)"
    else
        log "Creating swap file: ${target_swap_mb}MB"
        # Disable existing swap file if present
        if [[ -f /swapfile ]]; then
            swapoff /swapfile 2>/dev/null
            rm -f /swapfile
        fi
        dd if=/dev/zero of=/swapfile bs=1M count="$target_swap_mb" status=none 2>/dev/null || {
            log_warn "Error creating swap file"
            return 1
        }
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null 2>&1 || { log_warn "mkswap error"; return 1; }
        swapon /swapfile || { log_warn "swapon error"; return 1; }
        # Add to fstab if missing. Precise field match: ignore commented
        # lines and partial matches (e.g. `/swapfile.bak` or an old entry
        # left in a comment).
        if ! awk '!/^[[:space:]]*#/ && $1 == "/swapfile" && $3 == "swap" {found=1} END {exit !(found+0)}' \
             /etc/fstab; then
            # Make sure the file ends with a newline. Without it our entry
            # would be glued onto the last fstab line, turning it into a
            # single malformed record of 11 fields instead of six. Command
            # substitution strips trailing newlines, so a properly
            # terminated file yields an empty string and no extra newline
            # is added.
            if [[ -s /etc/fstab && -n "$(tail -c1 /etc/fstab)" ]]; then
                echo >> /etc/fstab
            fi
            echo '/swapfile none swap sw 0 0' >> /etc/fstab
        fi
        log "Swap file created: ${target_swap_mb}MB"
    fi

    # Setting swappiness
    sysctl -w vm.swappiness=10 >/dev/null 2>&1
}

# Full system optimization.
# The GRO/GSO/TSO step is gone: ethtool turned them off only until the reboot
# that follows step 1, so on a finished server the offloads were always on, and
# every speed measurement was taken that way. Making it stick without a
# measurement was rejected: it raises the CPU load.
optimize_system() {
    log "Optimizing system for VPN server..."
    detect_hardware
    optimize_swap
    log "System optimization completed."
}

# ==============================================================================
# Sysctl configuration (minimal, for --no-tweaks)
# ==============================================================================

setup_minimal_sysctl() {
    log "Configuring minimal sysctl (--no-tweaks)..."
    local f="/etc/sysctl.d/99-amneziawg-forwarding.conf"
    cat > "$f" << SYSEOF
# AmneziaWG — minimal settings (--no-tweaks)
net.ipv4.ip_forward = 1
SYSEOF
    if [[ "${DISABLE_IPV6:-1}" -eq 1 ]]; then
        cat >> "$f" << SYSEOF
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.lo.disable_ipv6 = 1
SYSEOF
    else
        cat >> "$f" << SYSEOF
net.ipv6.conf.all.forwarding = 1
SYSEOF
    fi
    sysctl -p "$f" >/dev/null 2>&1 || log_warn "sysctl -p error"
    log "Minimal sysctl configured."
}

# ==============================================================================
# Sysctl configuration (extended)
# ==============================================================================

setup_advanced_sysctl() {
    log "Configuring sysctl..."
    local f="/etc/sysctl.d/99-amneziawg-security.conf"

    # Adaptive buffers based on RAM
    local rmem_max wmem_max netdev_backlog
    if [[ ${TOTAL_RAM_MB:-1024} -ge 2048 ]]; then
        rmem_max=16777216    # 16MB
        wmem_max=16777216
        netdev_backlog=5000
    else
        rmem_max=4194304     # 4MB
        wmem_max=4194304
        netdev_backlog=2500
    fi

    cat > "$f" << EOF
# AmneziaWG 2.0 Security/Performance Settings - $(date)
# Auto-generated by install_amneziawg_en.sh v${SCRIPT_VERSION}

# --- IP Forwarding ---
net.ipv4.ip_forward = 1
$(if [[ "${DISABLE_IPV6:-1}" -eq 1 ]]; then
    echo "net.ipv6.conf.all.disable_ipv6 = 1"
    echo "net.ipv6.conf.default.disable_ipv6 = 1"
    echo "net.ipv6.conf.lo.disable_ipv6 = 1"
else
    echo "# IPv6 not disabled"
    echo "net.ipv6.conf.all.forwarding = 1"
fi)

# --- TCP/IP Hardening ---
# rp_filter = 2 (loose mode): validates source IP against ANY route in the
# table, not against the reverse path through the same interface. Strict mode
# (=1) breaks routing on cloud hosters (Hetzner and similar) where the gateway
# is in a different subnet than the VPS IP — reply packets fail the strict
# reverse path check. Loose mode is safe: spoofed source IPs are still dropped
# if no route exists for them at all. Discussion #41 (z036).
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_max_syn_backlog = 4096
net.ipv4.tcp_synack_retries = 2
net.ipv4.tcp_syn_retries = 5
net.ipv4.tcp_rfc1337 = 1

# --- Redirects ---
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.default.secure_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
$(if [[ "${DISABLE_IPV6:-1}" -ne 1 ]]; then
    echo "net.ipv6.conf.all.accept_redirects = 0"
    echo "net.ipv6.conf.default.accept_redirects = 0"
fi)

# --- BBR Congestion Control ---
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# --- Network Buffers (adaptive) ---
net.core.rmem_max = ${rmem_max}
net.core.wmem_max = ${wmem_max}
net.core.netdev_max_backlog = ${netdev_backlog}

# --- Conntrack ---
net.netfilter.nf_conntrack_max = 65536

# --- Security ---
vm.swappiness = 10
kernel.sysrq = 0

# Suppress kernel warning/notice messages in the hoster VNC console.
# Without this, fail2ban UFW blocks spam the VNC window with "[UFW BLOCK]"
# lines and make the console unusable.
# Format: console_loglevel default_msg_loglevel min_console_loglevel default_console_loglevel
# Value 3 = KERN_ERR — only errors and above reach the console.
# Discussion #41 (z036).
kernel.printk = 3 4 1 3
EOF

    log "Applying sysctl..."
    if ! sysctl -p "$f" >/dev/null 2>&1; then
        # nf_conntrack may be unavailable before module is loaded
        log_warn "Some sysctl parameters did not apply (nf_conntrack will be available later)."
        sysctl -p "$f" 2>/dev/null || true
    fi
}

# ==============================================================================
# Firewall and security
# ==============================================================================

# Detect the real SSH port(s) so the UFW rule does not lock you out.
# Without this, ufw limit 22/tcp + default deny incoming cuts server access
# after ufw enable when SSH runs on a non-standard port (Issue #91).
# Self-contained: called at step 4, BEFORE awg_common.sh is sourced
# (and at step 0 to check the --ssh-port value).
# Sources:
#   1. CLI_SSH_PORT (--ssh-port=, manual override, comma-separated list) - authoritative
#   otherwise UNION (not fallback - so we never miss the real port):
#   2. sshd -T   (effective config: `Port` AND `ListenAddress host:port`, honours drop-ins)
#   3. ss -tlnp  (real sshd listening sockets: ground truth for ListenAddress)
#   4. /etc/ssh/sshd_config + sshd_config.d/*.conf (parsing, only if 2-3 are empty)
#   5. 22 (default, if nothing is found)
# Prints unique valid ports (1-65535) space-separated to stdout.
# A --ssh-port value without a single valid port: empty output and status 1.
# IMPORTANT: only log_warn/log_error (stderr) inside; log() writes to stdout
# and would corrupt the $(detect_ssh_ports) capture.
detect_ssh_ports() {
    local ports="" p pp valid="" _override=0 _ok bad=""
    # awk: pulls the port from `port N` and `listenaddress host:port` lines
    # (IPv4 and [IPv6]); a bare address without a port is skipped.
    local awk_ports='tolower($1)=="port"&&$2~/^[0-9]+$/{print $2} tolower($1)=="listenaddress"{v=$2; if(v~/\]:[0-9]+$/){sub(/.*\]:/,"",v); print v} else if(v~/^[0-9.]+:[0-9]+$/){sub(/.*:/,"",v); print v}}'

    if [[ -n "$CLI_SSH_PORT" || "${CLI_SSH_PORT_SET:-0}" -eq 1 ]]; then
        _override=1
        # An empty element (22, or 22,,2222) is an error too: that is what an unset
        # variable looks like, and the port it should carry would vanish silently.
        [[ ",${CLI_SSH_PORT}," =~ ,[[:space:]]*, ]] && bad="(empty element)"
        # 1. Manual override - authoritative source
        ports="${CLI_SSH_PORT//,/ }"
    else
        # 2. sshd -T: effective configuration (Port + ListenAddress, drop-ins)
        if command -v sshd &>/dev/null; then
            ports+=" $(sshd -T 2>/dev/null | awk "$awk_ports" | tr '\n' ' ')"
        fi
        # 3. ss: real sshd listening sockets. Merged, not fallback - catches the
        #    ListenAddress port even when sshd -T prints the default port 22.
        if command -v ss &>/dev/null; then
            ports+=" $(ss -H -tlnp 2>/dev/null | awk '/"sshd"/{n=split($4,a,":"); print a[n]}' | tr '\n' ' ')"
        fi
        # 4. Parse config files - only if sshd -T and ss yielded nothing
        if [[ -z "${ports// }" ]]; then
            local cfgs=() d
            [[ -f /etc/ssh/sshd_config ]] && cfgs+=(/etc/ssh/sshd_config)
            for d in /etc/ssh/sshd_config.d/*.conf; do
                [[ -f "$d" ]] && cfgs+=("$d")
            done
            if [[ "${#cfgs[@]}" -gt 0 ]]; then
                ports+=" $(awk "$awk_ports" "${cfgs[@]}" 2>/dev/null | tr '\n' ' ')"
            fi
        fi
    fi

    # Validate (decimal 1-65535, 10# guards against octal) + dedup preserving order
    # Split without glob expansion: `for p in $ports` would turn
    # --ssh-port='*' into the file names of the current directory.
    local -a _plist=()
    IFS=$' \t\n' read -r -d '' -a _plist <<< "$ports" || true
    for p in "${_plist[@]}"; do
        _ok=0
        # At most five significant digits BEFORE any arithmetic: $((10#...)) wraps
        # modulo 2^64, and 18446744073709551638 became 22. Leading zeros are fine.
        if [[ "$p" =~ ^0*([0-9]{1,5})$ ]]; then
            pp=$((10#${BASH_REMATCH[1]}))
            if (( pp >= 1 && pp <= 65535 )); then
                _ok=1
                case " $valid " in
                    *" $pp "*) ;;
                    *) valid+="${valid:+ }$pp" ;;
                esac
            fi
        fi
        [[ "$_ok" -eq 1 ]] || bad+="${bad:+,}$p"
    done
    if [[ "$_override" -eq 1 && -n "$bad" ]]; then
        log_error "--ssh-port='${CLI_SSH_PORT}': not a port: ${bad}. An explicit list is taken only as a whole - otherwise UFW would open fewer ports than you need. Fix --ssh-port."
        return 1
    fi

    # 5. Default if detection produced nothing valid
    if [[ -z "$valid" ]]; then
        # A --ssh-port value without a single valid port is a refusal, not 22:
        # the flag exists precisely for a non-standard SSH port, and silently
        # using 22 while enabling UFW would lock the user out. Auto-detection
        # did not run here.
        if [[ "$_override" -eq 1 ]]; then
            log_error "--ssh-port='${CLI_SSH_PORT}' contains no valid port (1-65535). UFW will not be enabled with port 22 - fix --ssh-port."
            return 1
        fi
        valid="22"
    fi
    printf '%s' "$valid"
}

# Oracle Cloud Ubuntu images load their own iptables rules at boot
# (/etc/iptables/rules.v4 via netfilter-persistent), ending in
# `-j REJECT --reject-with icmp-host-prohibited` in INPUT and FORWARD.
# Installing ufw removes netfilter-persistent, but the loaded rules stay in the
# kernel until the next boot, and UFW appends its jumps below them: the VPN
# port and the replies to clients are rejected until one more reboot. Delete
# exactly that REJECT when it sits above the chain's first UFW jump AND the
# same line is in the image's saved rules file, that is, it was loaded at boot
# and would be gone after the next reboot anyway. A REJECT above UFW that is
# not in the file may be the administrator's own: it stays, with a warning.
# Any other rule, or the same REJECT below UFW, is left alone. Never fails
# the step. IMAGE_RULES_V4 overrides the file path (tests).
remove_image_reject_above_ufw() {
    command -v iptables >/dev/null 2>&1 || return 0
    local chain rules line pos ufw_pos reject_pos _pass
    local saved="${IMAGE_RULES_V4:-/etc/iptables/rules.v4}"
    for chain in INPUT FORWARD; do
        # One deletion per pass; the bound keeps a misbehaving iptables from
        # looping forever.
        for _pass in 1 2 3 4 5; do
            rules=$(iptables -w 5 -S "$chain" 2>/dev/null) || {
                log_warn "Could not list the iptables rules in $chain (code $?). If the image left a REJECT above UFW (Oracle Cloud), VPN traffic stays blocked until a reboot. Check: iptables -S $chain"
                break
            }
            pos=0; ufw_pos=0; reject_pos=0
            while IFS= read -r line; do
                [[ "$line" == "-A $chain "* ]] || continue
                pos=$((pos + 1))
                if [[ "$ufw_pos" -eq 0 && "$line" == "-A $chain -j ufw-"* ]]; then
                    ufw_pos=$pos
                fi
                if [[ "$reject_pos" -eq 0 \
                      && "$line" == "-A $chain -j REJECT --reject-with icmp-host-prohibited" ]]; then
                    reject_pos=$pos
                fi
            done <<< "$rules"
            [[ "$reject_pos" -gt 0 && "$reject_pos" -lt "$ufw_pos" ]] || break
            if ! grep -qE "^-A $chain -j REJECT --reject-with icmp-host-prohibited[[:space:]]*\$" "$saved" 2>/dev/null; then
                _AWG_TODO=1 log_warn "A REJECT above UFW in $chain blocks VPN traffic. It is not in $saved, so it may be your own rule and the installer leaves it alone. If you did not put it there, remove it: iptables -D $chain -j REJECT --reject-with icmp-host-prohibited"
                break
            fi
            if iptables -w 5 -D "$chain" -j REJECT --reject-with icmp-host-prohibited 2>/dev/null; then
                log "Removed the image's rule above UFW: -A $chain -j REJECT --reject-with icmp-host-prohibited (Oracle Cloud images ship it; it would block VPN traffic until the next reboot)."
            else
                _AWG_TODO=1 log_warn "Could not remove the image's rule above UFW in $chain. VPN traffic may be blocked until a reboot. Remove it by hand: iptables -D $chain -j REJECT --reject-with icmp-host-prohibited"
                break
            fi
        done
    done
    return 0
}

setup_improved_firewall() {
    log "Configuring UFW..."
    if ! command -v ufw &>/dev/null; then install_packages ufw; fi

    # Detect main network interface for route rule
    local main_nic
    main_nic=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}')
    if [[ -z "$main_nic" ]]; then
        log_warn "Could not detect network interface for UFW route."
    fi

    # Detect the real SSH port(s) so we do not lock out access on a non-standard port (Issue #91)
    local ssh_ports _sp
    # A --ssh-port parse failure stops here, before any ufw call (including
    # the old port rule removal below).
    ssh_ports=$(detect_ssh_ports) || die "Invalid --ssh-port: '${CLI_SSH_PORT}'. UFW setup stopped, no rules were changed."
    log "SSH port(s) for the UFW rule: ${ssh_ports}"

    # Port change on reinstall: delete the old port's rule before adding the
    # new one, otherwise the old UDP port stays open forever - the only other
    # ufw delete lives in uninstall and reads the already rewritten config
    # (Issue #175). SSH limit rules are deliberately left alone: auto-removing
    # an SSH rule on a misdetected port would cut off access to the server.
    if [[ -n "${PREV_AWG_PORT:-}" && "$PREV_AWG_PORT" =~ ^[0-9]+$ \
          && "$PREV_AWG_PORT" != "$AWG_PORT" ]]; then
        if ufw delete allow "${PREV_AWG_PORT}/udp" >/dev/null 2>&1; then
            log "UFW: old port rule ${PREV_AWG_PORT}/udp deleted (port changed to ${AWG_PORT})."
            # Success - remove the pending delete from awgsetup_cfg.init. On
            # failure the key stays: the next run retries instead of losing
            # it for good (PR #176).
            sed -i '/^export PREV_AWG_PORT=/d' "$CONFIG_FILE" 2>/dev/null \
                || log_warn "Failed to remove PREV_AWG_PORT from $CONFIG_FILE."
            PREV_AWG_PORT=""
        else
            log_warn "UFW: failed to delete the old port rule ${PREV_AWG_PORT}/udp (the rule may not exist). Will retry on the next installer run."
        fi
    fi

    local ufw_errors=0
    if ufw status 2>/dev/null | grep -q inactive; then
        log "UFW is inactive. Configuring..."
        ufw default deny incoming  || { log_warn "UFW: failed to set default deny incoming"; ufw_errors=1; }
        ufw default allow outgoing || { log_warn "UFW: failed to set default allow outgoing"; ufw_errors=1; }
        for _sp in $ssh_ports; do
            ufw limit "${_sp}/tcp" comment "SSH Rate Limit" || { log_warn "UFW: failed to limit SSH (port ${_sp})"; ufw_errors=1; }
        done
        ufw allow "${AWG_PORT}/udp" comment "AmneziaWG VPN" || { log_warn "UFW: failed to allow VPN port"; ufw_errors=1; }
        if [[ -n "$main_nic" ]]; then
            ufw route allow in on awg0 out on "$main_nic" comment "AmneziaWG Routing" \
                || { log_warn "UFW: failed to add route rule"; ufw_errors=1; }
            log "VPN routing rule added (awg0 → ${main_nic})."
        fi
        if [[ "$ufw_errors" -ne 0 ]]; then
            log_error "One or more UFW rules failed to apply. Check settings manually."
            return 1
        fi
        log "UFW rules added."
        log_warn "--- ENABLING UFW ---"
        log_warn "UFW will allow SSH ONLY on port(s): ${ssh_ports}. Make sure you connect over it."
        if [[ "$ssh_ports" != "22" ]]; then
            log_warn "NOTE: SSH on a non-standard port. If the port is detected wrong, you will lose server access."
            log_warn "Override if needed: --ssh-port=PORT"
        fi
        local confirm_ufw="y"
        if [[ "$AUTO_YES" -eq 0 ]]; then
            sleep 5
            read -rp "Enable UFW? [y/N]: " confirm_ufw < /dev/tty
        else
            log "Auto-enabling UFW (--yes)."
        fi
        if ! [[ "$confirm_ufw" =~ ^[[:space:]]*[Yy]([Ee][Ss])?[[:space:]]*$ ]]; then
            log_warn "UFW configured but not activated by your choice."
            _AWG_TODO=1 log_warn "The server is running WITHOUT a firewall. Enable later: sudo ufw enable"
            return 0
        fi
        if ! ufw --force enable; then die "UFW enable error."; fi
        log "UFW enabled."
        # Marker: UFW was enabled by our installer (not by the user beforehand).
        # Used in step_uninstall to decide whether disabling UFW is safe.
        # Protects against destructive uninstall on a VPS where UFW was used
        # for SSH/web hardening BEFORE our script was installed (audit).
        touch "$AWG_DIR/.ufw_enabled_by_installer" 2>/dev/null || \
            log_warn "Failed to create UFW marker — uninstall will not disable UFW automatically."
    else
        log "UFW is active. Updating rules..."
        for _sp in $ssh_ports; do
            ufw limit "${_sp}/tcp" comment "SSH Rate Limit" || { log_warn "UFW: failed to limit SSH (port ${_sp})"; ufw_errors=1; }
        done
        ufw allow "${AWG_PORT}/udp" comment "AmneziaWG VPN" || { log_warn "UFW: failed to allow VPN port"; ufw_errors=1; }
        if [[ -n "$main_nic" ]]; then
            ufw route allow in on awg0 out on "$main_nic" comment "AmneziaWG Routing" \
                || { log_warn "UFW: failed to add route rule"; ufw_errors=1; }
        fi
        if [[ "$ufw_errors" -ne 0 ]]; then
            log_error "One or more UFW rules failed to apply. Check settings manually."
            return 1
        fi
        ufw reload || log_warn "UFW reload error."
        log "Rules updated."
    fi
    remove_image_reject_above_ufw
    log "UFW configured."
    log "$(ufw status verbose 2>&1)"
    return 0
}

secure_files() {
    log "Setting secure file permissions..."
    # _sf_mode <700|600> <path>: without an ACL, chmod to the mode; with an ACL
    # (a + in ls -l) only take away the rights of others and leave the group
    # alone: on such a file the group bits are the ACL mask, chmod 700/600 would
    # zero it and rights given through the ACL (to a bot, say) would stop
    # working (issue #437).
    _sf_mode() {
        if [[ "$(ls -ld -- "$2" 2>/dev/null)" =~ ^.{10}\+ ]]; then
            if [[ "$1" == 700 ]]; then chmod u+rwx,o= -- "$2" 2>/dev/null; else chmod u+rw,o= -- "$2" 2>/dev/null; fi
        else
            chmod "$1" -- "$2" 2>/dev/null
        fi
        return 0
    }
    _sf_mode 700 "$AWG_DIR"
    [[ -d "$AWG_DIR/clients" && ! -L "$AWG_DIR/clients" ]] && _sf_mode 700 "$AWG_DIR/clients"
    chmod 700 /etc/amnezia 2>/dev/null
    chmod 700 /etc/amnezia/amneziawg 2>/dev/null
    chmod 600 /etc/amnezia/amneziawg/*.conf 2>/dev/null
    local _sf
    while IFS= read -r -d '' _sf; do
        _sf_mode 600 "$_sf"
    done < <(find "$AWG_DIR" -type f \( -name "*.conf" -o -name "*.png" -o -name "*.vpnuri" \) -print0 2>/dev/null)
    find "$AWG_DIR" -name "*.key" -type f -exec chmod 600 {} \; 2>/dev/null
    if [[ -d "$KEYS_DIR" ]]; then
        chmod 700 "$KEYS_DIR" 2>/dev/null
        chmod 600 "$KEYS_DIR"/* 2>/dev/null
    fi
    [[ -f "$CONFIG_FILE" ]] && chmod 600 "$CONFIG_FILE"
    [[ -f "$LOG_FILE" ]] && chmod 640 "$LOG_FILE"
    [[ -f "$MANAGE_SCRIPT_PATH" ]] && chmod 700 "$MANAGE_SCRIPT_PATH"
    [[ -f "$COMMON_SCRIPT_PATH" ]] && chmod 700 "$COMMON_SCRIPT_PATH"
    log "File permissions set."
}

setup_fail2ban() {
    log "Configuring Fail2Ban..."
    if ! command -v fail2ban-client &>/dev/null; then
        install_packages fail2ban
        # Marker: the fail2ban package was installed by our installer (rather
        # than being present before it). step_uninstall purges fail2ban only
        # when the marker exists, so it never wipes SSH protection the user
        # had set up beforehand (symmetric to .ufw_enabled_by_installer).
        if command -v fail2ban-client &>/dev/null; then
            touch "$AWG_DIR/.fail2ban_installed_by_installer" 2>/dev/null || \
                log_warn "Failed to create the fail2ban marker - uninstall will not remove the fail2ban package."
        fi
    fi
    if ! command -v fail2ban-client &>/dev/null; then
        log_warn "Fail2Ban not installed, skipping."
        return 1
    fi

    # banaction=ufw only takes effect with UFW active: if the user declined to
    # enable UFW at step 4, bans land in an inactive ruleset and effectively
    # do nothing (while fail2ban itself looks "green").
    if ufw status 2>/dev/null | grep -q inactive; then
        _AWG_TODO=1 log_warn "UFW is not active: fail2ban bans (banaction=ufw) have no effect while UFW is off. Enable with: sudo ufw enable"
    fi

    # Debian: journald instead of rsyslog, needs python3-systemd
    if [[ "${OS_ID:-}" == "debian" ]]; then
        install_packages python3-systemd
    fi

    mkdir -p /etc/fail2ban/jail.d 2>/dev/null

    # Backend: systemd for Debian and Ubuntu (no rsyslog)
    local f2b_backend="systemd"

    cat > /etc/fail2ban/jail.d/amneziawg.conf << JAILEOF || { log_warn "jail.d/amneziawg.conf write error"; return 1; }
# AmneziaWG — SSH protection (managed by amneziawg-installer)
[sshd]
enabled = true
backend = ${f2b_backend}
maxretry = 5
findtime = 10m
bantime  = 1h
banaction = ufw
JAILEOF

    systemctl restart fail2ban
    # Wait a second, service is restarting...
    sleep 1

    if systemctl is-active --quiet fail2ban; then
        log "Fail2Ban configured and restarted."
    else
        log_warn "fail2ban restart error"
    fi
    return 0
}

# ==============================================================================
# Service status check
# ==============================================================================

check_service_status() {
    log "Checking service status..."
    local ok=1

    if systemctl is-failed --quiet awg-quick@awg0; then
        log_error "Service FAILED!"
        ok=0
    fi

    if ! ip addr show awg0 &>/dev/null; then
        log_error "Interface awg0 not found!"
        ok=0
    fi

    # timeout: re-running the installer over a server with hand-inflated
    # I1-I5 would otherwise hang here forever (#228). The failure below is
    # already loud.
    # Read the awg show output (and ss below) from a variable, not through a
    # pipe: grep -q quits at the first match, the interface line is printed
    # first, and with hundreds of peers the next write of awg gets SIGPIPE -
    # under pipefail the check refused on a working interface.
    local _show_all _show_awg0 _ss_out
    _show_all=$(timeout 10 awg show 2>/dev/null) || _show_all=""
    if ! grep -qF -- "interface: awg0" <<< "$_show_all"; then
        log_error "awg show cannot see interface!"
        ok=0
    fi

    # Port check
    local port_check=${AWG_PORT:-0}
    if [[ "$port_check" -eq 0 ]] && [[ -f "$CONFIG_FILE" ]]; then
        # shellcheck source=/dev/null
        port_check=$(safe_read_config_key "AWG_PORT" "$CONFIG_FILE")
        port_check=${port_check:-0}
    fi
    if [[ "$port_check" -ne 0 ]]; then
        _ss_out=$(ss -lunp) || _ss_out=""
        if ! grep -qF -- ":${port_check} " <<< "$_ss_out"; then
            log_error "Port $port_check/udp is not listening!"
            ok=0
        fi
    fi

    # AWG 2.0 parameter check. awg show prints the jc line only for a non-zero
    # value (amneziawg-tools show.c). When it is absent but S or H lines are
    # there, the interface runs with Jc = 0, and that is checked against the Jc
    # that was set: a zero nobody asked for is a mismatch, not the norm.
    # Jmin/Jmax are no sign of active obfuscation: at Jc = 0 they have no effect.
    _show_awg0=$(timeout 10 awg show awg0 2>/dev/null) || _show_awg0=""
    if grep -qE '^[[:space:]]*jc:' <<< "$_show_awg0"; then
        log "AmneziaWG ${AWG_PROTOCOL:-2.0} obfuscation parameters active."
    elif grep -qE '^[[:space:]]*(s[1-4]|h[1-4]):' <<< "$_show_awg0"; then
        if [[ -z "${AWG_Jc:-}" || "${AWG_Jc}" =~ ^0+$ ]]; then
            log "AmneziaWG ${AWG_PROTOCOL:-2.0} obfuscation parameters active (Jc = 0: junk packets off)."
        else
            log_warn "The interface runs with Jc = 0 (awg show has no jc line), but Jc=${AWG_Jc} is set: no junk packets are sent."
        fi
    else
        log_warn "AmneziaWG ${AWG_PROTOCOL:-2.0} obfuscation parameters not detected in awg show."
    fi

    if [[ "$ok" -eq 1 ]]; then
        log "Service and interface status OK."
        return 0
    else
        return 1
    fi
}

# ==============================================================================
# Diagnostics
# ==============================================================================

# The report is meant to be pasted into a PUBLIC issue: our own bug template asks
# for its contents. Key values are stripped by one shared function rather than by
# separate masking inside each section: sections get added over time and masking
# done inside one of them drifts apart from the rest. That is exactly how
# PresharedKey ended up in the report in clear text while PrivateKey was masked on
# the line next to it.
# Applied at TWO points (one implementation, not two sources of truth): at the
# report boundary and separately to the server config.
# NOTE: the second point covers the server config ONLY. awg show output and the
# journal do not pass through it, so those are what would leak if the outer
# pipeline were ever detached.
# NOTE: the AWG_ENDPOINT masking further down this function is a deliberate
# exception to the "one function" rule: it hides an address rather than a key.
#
# The expressions are CONTEXT BOUND. An unanchored version stripped a value wherever
# a key name appeared and damaged unrelated fields: the server name is free text
# allowing spaces and equals signs, so an AWG_SERVER_NAME line containing the text
# "PrivateKey = Office" lost both the value and its closing quote. Client names are
# protected from that by the ^[a-zA-Z0-9_-]+$ validation (which lives in
# manage_amneziawg.sh and awg_common.sh, not here), but a hand-edited #_Name may
# contain anything.
#
# Four contexts:
#   1. a configuration line AT START OF LINE, with an optional comment marker. The
#      marker is needed NOT because awg would parse such a line: it discards it
#      entirely (config_read_line truncates at the first hash BEFORE parsing). It is
#      needed because the value physically sits in a file that gets pasted into a
#      public issue. Masked TO END OF LINE: parsing strips whitespace beforehand, so
#      a record like "PrivateKey = AA BB=" is valid and cutting at the first space
#      would have left the tail of the key in the report.
#   2. an awg show label at start of line. HeaderProtectionKey is mandatory here:
#      awg show prints it IN CLEAR TEXT (show.c: key() instead of masked_key()),
#      unlike the private and preshared keys which it hides itself. This also
#      settles WG_HIDE_KEYS=never.
#   3. "Line unrecognized: ..." - unanchored. awg prints the line to stderr ALREADY
#      CLEANED (truncated at the hash, whitespace removed) and wrapped in a backtick
#      and a quote. Hence the ".?" in the expression: it skips that backtick.
#      DO NOT REMOVE ".?": without it the real line does not match at all.
#      The error branch fires on ANY unrecognized line: a typo in a key name, a key
#      in the wrong section (PrivateKey inside [Peer] goes to stderr in full), a key
#      from another implementation. A hand-added third-line parameter is one case
#      among them, not the only one.
#      The name comes from the full list of parameters awg parses (key_match in
#      src/config.c), not only the three keys: the name of a parameter outside its
#      section (RandomTrailers in [Peer], ListenPort on old tools) is needed for
#      diagnosis, while the value is always hidden, because an unrecognized line
#      can hold anything.
#   3b. a "Line unrecognized: ..." line that rule 3 did not mask is hidden in full.
#      awg strips whitespace from the line, so ordinary hand-edit mistakes give a
#      line with no known name and equals sign before the value: a missing "="
#      (`PrivateKeyVALUE'), a typo in the name (`PrivatKey=...'), a colon instead of
#      "=", the tail of a key wrapped onto the next line by an editor. A "letters,
#      then =" heuristic for the name cannot be used here: a base64 key tail itself
#      ends with "=" and would pass for a name.
#   4. "Key is not the correct length or format: ..." - same place, but the message
#      carries NO key name at all, so it cannot be matched by one.
#   4b. "Unable to parse IP address: `...'" for a value with no dot and no colon,
#      that is, certainly not an address. This is how awg answers an AllowedIPs
#      that received a key: it prints the part BEFORE the first "/", and that part
#      can be shorter than 20 characters, so rule 5 does not reach it.
#   5. a value in a backtick and quote that looks like a key as a whole (base64
#      characters, at least 20 long). amneziawg-tools repeat the value this way in
#      about ten messages (`Unable to parse %s: `%s'', addresses, endpoint, fwmark),
#      and a key that landed in another field would otherwise go out in clear text.
#      Addresses, ports, endpoints and numbers contain dots or colons or are
#      shorter, so they stay visible and useful for diagnosis.
# NOTE: the anchors on 1 and 2 mean those forms are NOT caught in the Service Status
# section, where systemctl status adds its own timestamped prefix. The journal
# section does not suffer from this: journalctl is called there with --output=cat,
# that is, without a prefix.
# Case insensitivity (flag I) because config parsing is case insensitive too
# (strncasecmp).
#
# FIVE UPSTREAM STRING LITERALS carry the whole thing: "private key:",
# "header protection key:", "Line unrecognized:", "Key is not the correct length or
# format:", "Unable to parse IP address:", plus the `value' form of repeated
# values (rule 5) and the parameter name list of rule 3. Checked against
# amneziawg-tools ee0f0a9 (src/config.c, src/show.c) on 25 aug 2026, the value form
# against tag v3.1.20260812 on 17 sep 2026. If any of them is reworded upstream the filter silently stops
# matching, and the tests stay green because they hard-code the same strings.
# RE-CHECK when bumping amneziawg-tools.
_mask_report_secrets() {
    sed -E \
        -e 's/^([[:space:]]*#?[[:space:]]*(PrivateKey|PresharedKey|HeaderProtectionKey)[[:space:]]*=[[:space:]]*).*/\1[HIDDEN]/I' \
        -e 's/^([[:space:]]*(private key|preshared key|header protection key)[[:space:]]*:[[:space:]]*).*/\1(hidden)/I' \
        -e 's/(Line unrecognized:[[:space:]]*.?(PrivateKey|PresharedKey|HeaderProtectionKey|PublicKey|ListenPort|FwMark|Jc|Jmin|Jmax|S[1-4]|H[1-4]|I[1-5]|ContentPaddingAddition|RekeyAfterTime|RekeyTimeout|RejectAfterTime|KeepaliveTimeout|MaxHandshakeAttempts|RandomTrailers|DisableCookies|Endpoint|AllowedIPs|PersistentKeepalive|AdvancedSecurity)[[:space:]]*=[[:space:]]*).*/\1[HIDDEN]/I' \
        -e '/\[HIDDEN\]/!s/(Line unrecognized:[[:space:]]*).*/\1[HIDDEN]/I' \
        -e 's/(Key is not the correct length or format:[[:space:]]*).*/\1[HIDDEN]/I' \
        -e "s|(Unable to parse IP address:[[:space:]]*\`)[^.:']*'|\1[HIDDEN]'|I" \
        -e "s|\`[A-Za-z0-9+/]{20,}={0,2}'|\`[HIDDEN]'|g"
}

# _diag_sysattr <file>: a module attribute from /sys for --diagnostic.
# "No file", "no permission" and "empty" are different states; the report keeps them apart.
_diag_sysattr() {
    local x
    if [[ ! -e "$1" ]]; then echo "N/A (no file)"
    elif [[ ! -r "$1" ]]; then echo "N/A (no read permission)"
    elif ! x=$(cat "$1" 2>/dev/null); then echo "N/A (read error)"
    else echo "${x:-(empty)}"
    fi
}

# _diag_module_info <directory in /sys>: module details for --diagnostic.
# modinfo describes the module FILE on disk, while the LOADED module is what runs.
# Both are printed and labelled, and their srcversion compared. A mismatch has more
# than one cause: usually the module was updated and not reloaded, but modinfo can
# also find a different module file. The argument is the module directory in /sys;
# tests pass their own.
_diag_module_info() {
    local sysd="${1:-/sys/module/amneziawg}" loaded_src="" disk_src="" mi
    echo "Loaded module (${sysd}):"
    if [[ -d "$sysd" ]]; then
        echo "  version:    $(_diag_sysattr "$sysd/version")"
        echo "  srcversion: $(_diag_sysattr "$sysd/srcversion")"
        [[ -r "$sysd/initstate" ]] && echo "  initstate:  $(_diag_sysattr "$sysd/initstate")"
        [[ -r "$sysd/srcversion" ]] && loaded_src=$(cat "$sysd/srcversion" 2>/dev/null)
    else
        echo "  N/A (module not loaded)"
    fi
    echo "Module file on disk (modinfo):"
    if ! command -v modinfo >/dev/null 2>&1; then
        echo "  N/A (no modinfo command)"
    elif mi=$(modinfo amneziawg 2>/dev/null); then
        echo "$mi"
        disk_src=$(printf '%s\n' "$mi" | awk '/^srcversion:/{print $2; exit}')
    else
        echo "  N/A (modinfo did not find the module)"
    fi
    if [[ -n "$loaded_src" && -n "$disk_src" ]]; then
        if [[ "$loaded_src" == "$disk_src" ]]; then
            echo "srcversion: the loaded module matches the file on disk"
        else
            echo "srcversion: DIFFERENT - usually the module was updated and not reloaded (reboot the server); less often modinfo found another module file"
        fi
    fi
}

create_diagnostic_report() {
    # --diagnostic runs BEFORE initialize_setup (home of the main root check):
    # as a regular user every log_msg write into /root/awg fails, the report
    # is not created, and exit 0 would look like a false success.
    if [ "$(id -u)" -ne 0 ]; then die "Run the script as root (sudo bash $0 --diagnostic)."; fi
    log "Creating diagnostics..."
    local rf _diag_umask
    rf="$AWG_DIR/diag_$(date +%F_%T).txt"
    # The file is created by redirection BEFORE chmod, so its mode at creation
    # time comes from the umask. Same idiom as for keys in awg_common.sh: narrow
    # the permissions up front instead of repairing them afterwards. --diagnostic
    # runs BEFORE secure_files, so /root/awg may exist with default permissions
    # and the 0644 window is genuinely reachable.
    _diag_umask=$(umask); umask 077
    {
        echo "=== AMNEZIAWG DIAGNOSTIC REPORT ==="
        echo ""
        echo "!!! WARNING: PrivateKey, PresharedKey and HeaderProtectionKey values are"
        echo "!!! stripped wherever they are labelled by name or by an awg show label."
        echo "!!! What stays in the report: IP addresses, ports, routes, obfuscation"
        echo "!!! parameters, client names and public keys. The server endpoint is"
        echo "!!! additionally hidden. Review what of that you do not want to be"
        echo "!!! public before posting to a public issue."
        echo ""
        echo "Generated: $(date)"
        echo "Hostname: $(hostname)"
        echo "Installer: v${SCRIPT_VERSION}"
        echo ""
        echo "--- OS ---"
        lsb_release -ds 2>/dev/null || cat /etc/os-release
        uname -a
        echo ""
        echo "--- Hardware ---"
        echo "RAM: $(awk '/MemTotal/ {printf "%.0f MB", $2/1024}' /proc/meminfo)"
        echo "CPU: $(nproc) cores"
        echo "Swap: $(free -m | awk '/Swap:/ {print $2}') MB"
        echo ""
        echo "--- Configuration ($CONFIG_FILE) ---"
        if [[ -f "$CONFIG_FILE" ]]; then
            sed 's/AWG_ENDPOINT=.*/AWG_ENDPOINT=[HIDDEN]/' "$CONFIG_FILE"
        else
            echo "File not found"
        fi
        echo ""
        echo "--- Server Config ($SERVER_CONF_FILE) ---"
        # Second enforcement point, SAME function: one implementation, two places.
        # That is not a second source of truth, and if the outer filter is ever
        # detached from the block, the riskiest raw input stays covered.
        if [[ -f "$SERVER_CONF_FILE" ]]; then
            _mask_report_secrets < "$SERVER_CONF_FILE" || echo "ERROR: could not read or filter $SERVER_CONF_FILE"
        else
            echo "File not found"
        fi
        echo ""
        echo "--- Service Status ---"
        systemctl status awg-quick@awg0 --no-pager -l 2>/dev/null || echo "Service not found"
        echo ""
        echo "--- AWG Status ---"
        # 🔴 The timeout is mandatory: oversized I1-I5 make the interface dump
        # loop (amneziawg-linux-kernel-module#228), and this is precisely the
        # command the documentation asks people to attach to a report. Without
        # a bound, someone hitting the defect could not even collect a report
        # about it.
        timeout 10 awg show 2>/dev/null || echo "awg show failed or timed out"
        echo ""
        echo "--- AWG Version ---"
        awg --version 2>/dev/null || echo "awg --version failed"
        echo ""
        echo "--- Network Interfaces ---"
        ip a 2>/dev/null
        echo ""
        echo "--- Listening Ports ---"
        ss -lunp 2>/dev/null
        echo ""
        echo "--- Firewall Status ---"
        if command -v ufw &>/dev/null; then ufw status verbose; else echo "UFW N/A"; fi
        echo ""
        echo "--- Routing Table ---"
        ip route 2>/dev/null
        echo ""
        echo "--- Cascade / Split Routing ---"
        # The cascade (CASCADE.en.md) lives outside awg0.conf: its own table, mark, ipset and mangle
        # rules. Without this block the report cannot tell whether the split is applied (issue #212).
        if [ -f "$AWG_DIR/awg-routing.sh" ] || ip link show awg1 &>/dev/null; then
            # is-active prints "inactive" AND returns non-zero, so $(... || echo N/A) would emit
            # BOTH strings at once. Take the output as is; N/A only when it comes back empty.
            local _casc_active _casc_enabled _casc_out
            _casc_active=$(systemctl is-active awg-routing 2>/dev/null || true)
            _casc_enabled=$(systemctl is-enabled awg-routing 2>/dev/null || true)
            echo "unit awg-routing: active=${_casc_active:-N/A}, enabled=${_casc_enabled:-N/A}"
            # "not found" and "could not check" are kept apart on purpose: silencing stderr and
            # printing the same line would turn a failed command into a claim that the rules are
            # absent, sending triage the wrong way. grep -m10 instead of | head -10: it does not
            # break the pipe, so pipefail cannot return 141 and fire the || branch after output.
            if _casc_out=$(ip rule show 2>&1); then
                grep -w fwmark <<< "$_casc_out" || echo "ip rule: no rules by mark"
            else
                echo "ip rule: CHECK FAILED: $(head -1 <<< "$_casc_out")"
            fi
            echo "table 100: $(ip route show table 100 2>/dev/null | tr '\n' '; ')"
            echo "ipset sets: $(ipset list -n 2>/dev/null | tr '\n' ' ' || echo 'N/A')"
            if _casc_out=$(ipset list ru 2>&1); then
                grep "Number of entries" <<< "$_casc_out" || echo "ipset ru: entry counter not found"
            else
                echo "ipset ru: set not present ($(head -1 <<< "$_casc_out"))"
            fi
            echo "ru.zone: $(stat -c '%y, %s bytes' "$AWG_DIR/ru.zone" 2>/dev/null || echo 'no file')"
            if _casc_out=$(iptables -t mangle -S PREROUTING 2>&1); then
                grep -m10 -E "match-set|MARK" <<< "$_casc_out" || echo "mangle PREROUTING: no cascade rules"
            else
                echo "mangle PREROUTING: CHECK FAILED: $(head -1 <<< "$_casc_out")"
            fi
            # Grep for "-o awg1" rather than MASQUERADE: a plain MASQUERADE on the external
            # interface is added by the installer itself in PostUp, it exists on EVERY install, and
            # matching it would make the "no rules" branch unreachable while the report showed NAT
            # as present with the cascade rule missing. NAT must be checked: the script applies it
            # LAST, so a run cut short
            # leaves everything else in place but not that rule. The symptom is deceptive: Russian
            # sites work and nothing else does, while a report without this line would show a
            # perfectly healthy cascade.
            if _casc_out=$(iptables -t nat -S POSTROUTING 2>&1); then
                grep -m10 -- "-o awg1" <<< "$_casc_out" || echo "nat POSTROUTING: no cascade rule (-o awg1)"
            else
                echo "nat POSTROUTING: CHECK FAILED: $(head -1 <<< "$_casc_out")"
            fi
        else
            echo "not configured"
        fi
        echo ""
        echo "--- Block RU (manage block-ru) ---"
        if [ -f "${AWG_SYSTEMD_DIR:-/etc/systemd/system}/awg-block-ru.service" ]; then
            local _br_active _br_enabled _br_out _br_pos
            _br_active=$(systemctl is-active awg-block-ru 2>/dev/null || true)
            _br_enabled=$(systemctl is-enabled awg-block-ru 2>/dev/null || true)
            echo "unit awg-block-ru: active=${_br_active:-N/A}, enabled=${_br_enabled:-N/A}"
            if _br_out=$(iptables -w 10 -S FORWARD 2>&1); then
                _br_pos=$(awk '/^-A / {n++} /match-set awg_block_ru/ {print n; exit}' <<< "$_br_out")
                if [ -n "$_br_pos" ]; then echo "FORWARD rule: present, position ${_br_pos}"; else echo "FORWARD rule: absent"; fi
            else
                echo "FORWARD rule: COULD NOT CHECK: $(head -1 <<< "$_br_out")"
            fi
            if ! command -v ipset >/dev/null 2>&1; then
                echo "ipset: no such command (the ipset package is not installed)"
            elif _br_out=$(ipset list awg_block_ru 2>&1); then
                grep "Number of entries" <<< "$_br_out" || true
            else
                echo "ipset awg_block_ru: no such set"
            fi
            echo "block-ru.zone: $(stat -c '%y, %s bytes' "$AWG_DIR/block-ru.zone" 2>/dev/null || echo 'no file')"
        else
            echo "not enabled"
        fi
        echo ""
        echo "--- Kernel Params ---"
        sysctl net.ipv4.ip_forward net.ipv6.conf.all.disable_ipv6 2>/dev/null
        echo ""
        echo "--- AWG Journal (last 50) ---"
        journalctl -u awg-quick@awg0 -n 50 --no-pager --output=cat 2>/dev/null || echo "N/A"
        echo ""
        echo "--- Client List ---"
        grep "^#_Name = " "$SERVER_CONF_FILE" 2>/dev/null | sed 's/^#_Name = //' || echo "N/A"
        echo ""
        echo "--- DKMS Status ---"
        dkms status 2>/dev/null || echo "N/A"
        echo ""
        # The module per boot kernel, the source, the packages. An old helper
        # answers "unknown mode" - also an answer for support.
        echo "--- AmneziaWG module helper (--status) ---"
        if [[ -x "$AWG_ENSURE_HELPER" ]]; then
            timeout 60 "$AWG_ENSURE_HELPER" --status 2>&1 || echo "(exit code $?)"
        else
            echo "N/A"
        fi
        echo ""
        echo "--- Module Info ---"
        _diag_module_info /sys/module/amneziawg
        echo ""
        echo "=== END ==="
    } | _mask_report_secrets > "$rf" || die "Report write error: $rf"
    umask "$_diag_umask"
    chmod 600 "$rf" || log_warn "Report chmod error."
    log "Report: $rf"
}

# ==============================================================================
# Uninstall
# ==============================================================================

# Ports whose UFW rules --uninstall removes: AWG_PORT from the init, a deferred
# PREV_AWG_PORT and the ListenPort of the live awg0.conf (manage port changes it
# too). Only numbers 1-65535, no repeats; nothing to read - empty. Guessing 39743
# is no longer possible: with a random default port it would be someone else's rule.
_awg_uninstall_ports() {
    local p out="" init_port="" prev_port="" live_port=""
    if [[ -f "$CONFIG_FILE" ]]; then
        init_port=$(safe_read_config_key "AWG_PORT" "$CONFIG_FILE" 2>/dev/null)
        prev_port=$(safe_read_config_key "PREV_AWG_PORT" "$CONFIG_FILE" 2>/dev/null)
    fi
    # ListenPort the way awg applies it (like _port_read_listen in manage): the key
    # in any case, the last of the lines, without a comment after '#'.
    live_port=$(awk '{ l = $0; sub(/\r$/, "", l); k = l
                       if (!sub(/=.*/, "", k)) next
                       gsub(/[[:space:]]/, "", k)
                       if (tolower(k) != "listenport") next
                       v = l; sub(/^[^=]*=/, "", v); sub(/#.*/, "", v); gsub(/[[:space:]]/, "", v)
                       last = v; f = 1 }
                     END { if (f) print last }' "$SERVER_CONF_FILE" 2>/dev/null)
    for p in "$init_port" "$prev_port" "$live_port"; do
        [[ "$p" =~ ^[1-9][0-9]{0,4}$ ]] && (( p <= 65535 )) || continue
        [[ " $out " == *" $p "* ]] && continue
        out+="${out:+ }$p"
    done
    printf '%s\n' "$out"
}

# manage block-ru lives outside $AWG_DIR: a unit, a cron file and an ipset. ExecStop
# of the unit removes the FORWARD rule (the helper is still there, $AWG_DIR goes
# later); a leftover rule is removed here, or the set stays referenced.
_uninstall_block_ru() {
    local unit="${AWG_SYSTEMD_DIR:-/etc/systemd/system}/awg-block-ru.service" n=0
    local rule="FORWARD -i awg0 -m set --match-set awg_block_ru dst -j REJECT --reject-with icmp-admin-prohibited"
    if [[ -f "$unit" ]]; then
        systemctl disable --now awg-block-ru.service >/dev/null 2>&1 || log_warn "Could not stop awg-block-ru.service."
        rm -f "$unit"
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    rm -f "${AWG_CRON_DIR:-/etc/cron.d}/awg-block-ru"
    # shellcheck disable=SC2086  # the rule is split into words on purpose
    while (( n++ < 16 )) && iptables -w 10 -C $rule 2>/dev/null; do iptables -w 10 -D $rule 2>/dev/null || break; done
    if command -v ipset >/dev/null 2>&1; then
        ipset destroy awg_block_ru >/dev/null 2>&1 || true
        ipset destroy awg_block_ru_new >/dev/null 2>&1 || true
    fi
}

step_uninstall() {
    log "### AMNEZIAWG UNINSTALL ###"
    echo ""
    echo "WARNING! Complete removal of AmneziaWG and configurations."
    echo "This process is irreversible!"
    echo ""
    local confirm="" backup="Y"
    if [[ "$AUTO_YES" -eq 0 ]]; then
        read -rp "Are you sure? (type 'yes'): " confirm < /dev/tty
        if [[ "$confirm" != "yes" ]]; then log "Uninstall cancelled."; exit 1; fi
        read -rp "Create backup before removal? [Y/n]: " backup < /dev/tty
    else
        log "Auto-confirming uninstall (--yes)."
    fi
    if [[ -z "$backup" || "$backup" =~ ^[[:space:]]*[Yy]([Ee][Ss])?[[:space:]]*$ ]]; then
        local bf bk_err="" bk_rb="" bk_rc=0 bk_ok=0 go=""
        bf="$HOME/awg_uninstall_backup_$(date +%F_%H-%M-%S).tar.gz"
        log "Creating backup: $bf"
        # The archive is born with mode 600 (umask) instead of getting it from a
        # chmod afterwards, so a file already at this path is not overwritten: it
        # would keep its own mode. The tar exit code is checked and the archive is
        # read back: a failed backup used to be one yellow line, and the removal
        # went on together with the keys.
        if [[ -e "$bf" || -L "$bf" ]]; then
            bk_err="Backup path is already taken: $bf"
        else
            bk_err=$( (umask 077; tar -czf "$bf" -C / etc/amnezia "$AWG_DIR" --ignore-failed-read) 2>&1 ) || bk_rc=$?
            # GNU tar exit code 1: a file changed while it was read (expiry.log
            # from cron, for one). The archive is whole, reading it back decides.
            if (( bk_rc <= 1 )) && bk_rb=$(tar -tzf "$bf" 2>&1 > /dev/null); then
                bk_ok=1
            else
                rm -f "$bf"
                bk_err="$bk_rb"$'\n'"$bk_err"
            fi
            bk_err=$(printf '%s\n' "$bk_err" | grep -vF -e 'Removing leading' -e "\`/'" | grep . | head -n 3)
        fi
        if (( bk_ok )); then
            log "Backup created: $bf"
            [[ -n "$bk_err" ]] && log_warn "tar warned while creating the backup, check that the archive holds everything:"$'\n'"$bk_err"
        else
            [[ -n "$bk_err" ]] && log_warn "$bk_err"
            if [[ "$AUTO_YES" -eq 1 ]]; then
                die "Backup not created, uninstall stopped, nothing on the server was changed. Free some space or fix the reason above and run it again, or run without --yes and confirm the removal without a backup."
            fi
            read -rp "Backup not created. Remove everything without a backup? (type 'yes'): " go < /dev/tty
            if [[ "$go" != "yes" ]]; then log "Uninstall cancelled, nothing on the server was changed."; exit 1; fi
            log_warn "Going on without a backup, as confirmed."
        fi
    fi
    # Load --no-tweaks flag from saved configuration
    local saved_no_tweaks=0
    if [[ -f "$CONFIG_FILE" ]]; then
        # shellcheck source=/dev/null
        saved_no_tweaks=$(safe_read_config_key "NO_TWEAKS" "$CONFIG_FILE" 2>/dev/null) || saved_no_tweaks=0
        saved_no_tweaks=${saved_no_tweaks:-0}
    fi
    log "Stopping service..."
    systemctl stop awg-quick@awg0 2>/dev/null
    # Isolation DROP rules (issue #178): the on-disk config's PostDown may no
    # longer contain -D DROP (an on->off reinstall interrupted between steps
    # 6 and 7) - drain stale rules explicitly, same as step 7.
    while iptables -D FORWARD -i awg0 -o awg0 -j DROP 2>/dev/null; do :; done
    while ip6tables -D FORWARD -i awg0 -o awg0 -j DROP 2>/dev/null; do :; done
    systemctl disable awg-quick@awg0 2>/dev/null
    modprobe -r amneziawg 2>/dev/null || true
    # v5.12.0+: kernel module auto-repair on kernel upgrade.
    # Remove apt hook and systemd unit BEFORE apt purge so the hook does not
    # fire during amneziawg-dkms purge (the helper would try to rebuild DKMS,
    # but the package is already gone). Files may be absent on installs from
    # before v5.12.0 — all operations are idempotent.
    log "Removing kernel module auto-repair components (v5.12.0+)..."
    if systemctl is-enabled amneziawg-ensure-module.service &>/dev/null; then
        systemctl disable amneziawg-ensure-module.service 2>/dev/null || true
    fi
    rm -f /etc/systemd/system/amneziawg-ensure-module.service \
        /etc/apt/apt.conf.d/99-amneziawg-post-kernel \
        /etc/logrotate.d/amneziawg-ensure-module \
        /usr/local/sbin/amneziawg-ensure-module \
        2>/dev/null
    # Also clean up staging dotfiles that may be left over from an interrupted install (atomic deploy).
    rm -f /etc/systemd/system/.amneziawg-ensure-module.service.new \
        /etc/apt/apt.conf.d/.99-amneziawg-post-kernel.new \
        /etc/logrotate.d/.amneziawg-ensure-module.new \
        /usr/local/sbin/.amneziawg-ensure-module.new \
        2>/dev/null || true
    rm -f /var/log/amneziawg-ensure-module.log* 2>/dev/null || true
    rm -rf /var/lib/amneziawg /run/amneziawg 2>/dev/null || true
    # The apt retry ban (CVE-2026-109518) covers the apt-get purge calls below
    # too; the exit cleanup removes it. This also takes over a copy left by a
    # killed run, so it goes away on exit as well. --soft: if the file cannot
    # be written, the uninstall goes on with a warning instead of stopping.
    _apt_noretry_enable --soft || true
    # The CVE-2026-98432 guard: unit, rule and helper. stop runs apart from the
    # unit in case the unit is already off while the rule stayed.
    log "Removing the CVE-2026-98432 guard (amneziawg-ipopts-guard)..."
    systemctl disable --now amneziawg-ipopts-guard.service 2>/dev/null || true
    if [[ -x /usr/local/sbin/amneziawg-ipopts-guard ]]; then
        /usr/local/sbin/amneziawg-ipopts-guard stop 2>/dev/null || true
        # The helper goes next, and nothing would remember the rule then.
        local _gst=0
        /usr/local/sbin/amneziawg-ipopts-guard status || _gst=$?
        if [[ "$_gst" -eq 0 ]]; then
            log_warn "The CVE-2026-98432 rule could not be removed, it goes away at the next reboot. To remove it now: iptables -t raw -D PREROUTING -p tcp -m u32 --u32 \"0>>24&0xF=6:15\" -m comment --comment amneziawg-ipopts-guard -j DROP"
        elif [[ "$_gst" -ne 1 ]]; then
            log_warn "The removal of the CVE-2026-98432 rule is not confirmed (the rule check failed, code $_gst). Check: iptables -t raw -S PREROUTING; remove: iptables -t raw -D PREROUTING -p tcp -m u32 --u32 \"0>>24&0xF=6:15\" -m comment --comment amneziawg-ipopts-guard -j DROP"
        fi
    fi
    rm -f /etc/systemd/system/amneziawg-ipopts-guard.service \
        /etc/systemd/system/.amneziawg-ipopts-guard.service.new \
        /usr/local/sbin/amneziawg-ipopts-guard \
        /usr/local/sbin/.amneziawg-ipopts-guard.new 2>/dev/null || true
    systemctl daemon-reload 2>/dev/null || true
    if [[ "$saved_no_tweaks" -eq 0 ]]; then
        log "Cleaning up AmneziaWG UFW rules..."
        if command -v ufw &>/dev/null; then
            local _uport _uports
            # Removing our rules is ALWAYS performed (idempotent)
            _uports=$(_awg_uninstall_ports)
            [[ -n "$_uports" ]] || log_warn "The VPN port was not found in $CONFIG_FILE or $SERVER_CONF_FILE: check its UFW rule yourself (ufw status)."
            for _uport in $_uports; do
                ufw delete allow "${_uport}/udp" 2>/dev/null
            done
            # To delete a route rule we need an exact match with how it was created:
            # "ufw route allow in on awg0 out on <nic>". Without "out on", UFW will
            # not find the rule and it stays in ufw status. Discussion #41.
            local _nic
            _nic=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}')
            if [[ -n "$_nic" ]]; then
                ufw route delete allow in on awg0 out on "$_nic" 2>/dev/null
            fi
            # Fallback: try deleting without out on (for compatibility with older rules)
            ufw route delete allow in on awg0 2>/dev/null

            # ufw disable runs ONLY if UFW was enabled by our installer.
            # Protects against destructive uninstall on a VPS where UFW was used
            # for SSH/web hardening BEFORE our script was installed (audit).
            # Backwards compat: older installs without the marker keep UFW active.
            if [[ -f "$AWG_DIR/.ufw_enabled_by_installer" ]]; then
                log "Disabling UFW (was enabled by our installer)..."
                ufw --force disable 2>/dev/null
                rm -f "$AWG_DIR/.ufw_enabled_by_installer"
            else
                log "Leaving UFW active (was active before installation, or older installer version)."
            fi
        fi
        log "Removing Fail2Ban bans..."
        if command -v fail2ban-client &>/dev/null; then
            fail2ban-client unban --all 2>/dev/null || true
            systemctl stop fail2ban 2>/dev/null
        fi
    else
        log "Skipping UFW/Fail2Ban (installed with --no-tweaks)."
    fi
    log "Removing packages..."
    # Clear the hold on the PPA packages (set by the H0 pinned path) BEFORE the PPA
    # is removed: `apt-mark unhold` needs an installed or candidate version, and once
    # the PPA (below) is gone the candidate disappears and apt-mark fails with
    # 'Can't select ... version', leaving the hold in dpkg selections -> that blocks
    # a future reinstall. The dpkg fallback clears the selection directly if the PPA
    # was already removed by a prior run.
    local _hp
    for _hp in amneziawg amneziawg-dkms; do
        apt-mark unhold "$_hp" >/dev/null 2>&1 || true
        if dpkg --get-selections "$_hp" 2>/dev/null | grep -q '[[:space:]]hold$'; then
            echo "$_hp deinstall" | dpkg --set-selections >/dev/null 2>&1 || true
        fi
    done
    # Prebuilt module packages on ARM (they carry the module file in
    # /lib/modules) - listed before the purge, removed by a separate call below.
    local _kmods="" _kmods_rc=0
    _kmods=$(_awg_installed_kmod_pkgs) || _kmods_rc=$?
    if [[ "$saved_no_tweaks" -eq 0 ]]; then
        local _purge_pkgs=(amneziawg-dkms amneziawg-tools qrencode)
        # Purge fail2ban only if we installed it ourselves (marker from
        # setup_fail2ban) - otherwise SSH protection the user had before the
        # installer must not disappear together with the VPN. Our jail file
        # is removed below in any case. Backwards compat: old installs
        # without the marker keep fail2ban installed.
        if [[ -f "$AWG_DIR/.fail2ban_installed_by_installer" ]]; then
            _purge_pkgs+=(fail2ban)
        else
            log "fail2ban left installed (was present before the installer or an older installer version)."
        fi
        DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold purge -y "${_purge_pkgs[@]}" 2>/dev/null || log_warn "Purge error."
    else
        DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold purge -y amneziawg-dkms amneziawg-tools qrencode 2>/dev/null || log_warn "Purge error."
    fi
    # Separately, so a failure of these packages does not keep the others; a
    # hold set by hand would make apt-get purge -y refuse.
    if (( _kmods_rc != 0 )); then
        log_warn "Could not ask dpkg about prebuilt module packages (amneziawg-kmod-*). Check: dpkg -l 'amneziawg-kmod-*'; remove what it lists: sudo apt-get purge -y <name>."
    elif [[ -n "$_kmods" ]]; then
        local -a _kmod_pkgs=()
        local _kp _kout
        read -r -a _kmod_pkgs <<< "$_kmods"
        for _kp in "${_kmod_pkgs[@]}"; do
            apt-mark unhold "$_kp" >/dev/null 2>&1 || true
        done
        if ! _kout=$(DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold purge -y "${_kmod_pkgs[@]}" 2>&1); then
            log_warn "Could not remove the prebuilt module package: ${_kmods}. apt said: $(printf '%s' "$_kout" | tr '\n' ' ' | tail -c 300)"
            log_warn "Remove it by hand: sudo apt-mark unhold ${_kmods} && sudo apt-get purge -y ${_kmods}"
        fi
    fi
    # No apt-get autoremove here, same as in cleanup_system (Issue #84). It removes
    # everything apt considers unneeded across the whole system, not just what we left;
    # at install time in #84 it took netplan-generator that way and the server came
    # back without an IP. Installs after the #223 fix mark such packages manual, older
    # ones do not. Explicitly installed packages (dkms, compiler, kernel headers) were
    # never touched by autoremove; now the automatic deps of purged packages stay too.
    log "Dependency packages the installer added (dkms, build-essential, kernel headers and others) are left in place. If you do not need them, remove them with apt by hand."
    log "Removing PPA and files..."
    rm -f /etc/apt/sources.list.d/amnezia-ppa.sources \
        /etc/apt/sources.list.d/amnezia-ppa.list \
        /etc/apt/sources.list.d/amnezia-ubuntu-ppa-*.list \
        /etc/apt/sources.list.d/amnezia-ubuntu-ppa-*.sources \
        /etc/apt/keyrings/amnezia-ppa.gpg \
        /etc/apt/apt.conf.d/99-amneziawg-lock-timeout 2>/dev/null
    rm -rf /etc/amnezia \
        /etc/modules-load.d/amneziawg.conf \
        /etc/sysctl.d/99-amneziawg-security.conf \
        /etc/sysctl.d/99-amneziawg-forwarding.conf \
        /etc/logrotate.d/amneziawg* || log_warn "File removal error."
    if [[ "$saved_no_tweaks" -eq 0 ]]; then
        # Remove only our own jail file.
        # Previously there was a heuristic "if jail.local contains banaction = ufw,
        # remove the whole file" — too broad a filter, could wipe an unrelated
        # jail.local with custom jails. Heuristic removed (audit).
        # If a user still has a jail.local from very old installer versions,
        # leave it for them to deal with.
        rm -f /etc/fail2ban/jail.d/amneziawg.conf 2>/dev/null
        # If fail2ban was not purged (it predates us) - restart it without our
        # jail: it was stopped above (systemctl stop fail2ban).
        if command -v fail2ban-client &>/dev/null && [[ ! -f "$AWG_DIR/.fail2ban_installed_by_installer" ]]; then
            systemctl restart fail2ban 2>/dev/null || log_warn "Failed to restart fail2ban after removing our jail."
        fi
    fi
    log "Removing DKMS..."
    # Properly deregister the DKMS module (any amneziawg/* version) and remove the
    # source tree in /usr/src, not just the state in /var/lib/dkms. The hold on the
    # PPA packages was cleared above (before PPA removal). `dkms status`:
    # 'amneziawg/1.0.0, <kern>...'.
    if command -v dkms >/dev/null 2>&1; then
        local _dv
        while IFS= read -r _dv; do
            [[ -n "$_dv" ]] || continue
            if ! dkms remove -m amneziawg -v "$_dv" --all >/dev/null 2>&1; then
                log_warn "dkms remove amneziawg/$_dv failed - cleaning files manually."
            fi
        done < <(dkms status 2>/dev/null | awk -F'[,/ ]+' '/^amneziawg[,/]/{print $2}' | sort -u)
    fi
    rm -rf /var/lib/dkms/amneziawg* /usr/src/amneziawg-* || log_warn "DKMS removal error."
    # Clean up any leftover built .ko (if dkms remove did not run) + depmod.
    find /lib/modules -name 'amneziawg.ko*' -path '*/updates/dkms/*' -delete 2>/dev/null || true
    command -v depmod >/dev/null 2>&1 && depmod -a >/dev/null 2>&1 || true
    log "Restoring sysctl..."
    # Only the exact lines legacy versions of our installer wrote (=1 for
    # all/default/lo). Previously ANY line containing disable_ipv6 was removed -
    # including lines added by the user themselves (e.g. an =0 override).
    if grep -qE '^net\.ipv6\.conf\.(all|default|lo)\.disable_ipv6[[:space:]]*=[[:space:]]*1[[:space:]]*$' /etc/sysctl.conf 2>/dev/null; then
        sed -i -E '/^net\.ipv6\.conf\.(all|default|lo)\.disable_ipv6[[:space:]]*=[[:space:]]*1[[:space:]]*$/d' /etc/sysctl.conf || log_warn "sed sysctl.conf error"
    fi
    sysctl -p --system 2>/dev/null
    rm -f /etc/apt/sources.list.d/*.bak-* "$AWG_DIR"/ubuntu.sources.bak-* 2>/dev/null || true
    log "Removing cron and scripts..."
    _uninstall_block_ru
    rm -f /etc/cron.d/awg-expiry 2>/dev/null
    log "Removing the work directory $AWG_DIR..."
    # The copy of the log is taken before the directory goes; the last line after
    # the removal goes to the copy and the screen, not through log: log_msg would
    # create the log directory again.
    cp "$LOG_FILE" "$HOME/awg_uninstall.log" 2>/dev/null || true
    _awg_dir_remove || exit 1
    printf '%s\n' "[$(date +'%F %T')] INFO: === UNINSTALL COMPLETED ===" | tee -a "$HOME/awg_uninstall.log" 2>/dev/null || true
    exit 0
}

# Parses "amneziawg-ensure-module --status" (the contract is in the helper's
# mode_status). Only a whole report is accepted: every record with all its
# keys and allowed values, exactly one running-kernel record, one
# path/source/module/packages each, no kernel twice, a status line last and
# an exit code that matches complete. Otherwise the report is not accepted:
# "unknown" is not passed off as "all fine". Unknown records and extra keys
# at the end of a record are skipped (later helpers only add).
# Sets _KS_OK (1 = accepted), _KS_COMPLETE and the array _KS_KERNELS (the
# kernel records as they are).
_KS_OK=0 _KS_COMPLETE=0
_KS_KERNELS=()
# Arguments: output file, --status exit code
_awg_kmod_status_parse() {
    local f="$1" code="$2" line last="" n_run=0 n_path=0 n_src=0 n_mod=0 n_pkg=0 rel
    local -A seen=()
    local re_k='^kernel release=([A-Za-z0-9._+~-]+) running=(0|1) image=(0|1) module=(0|1|unknown) headers=(ok|missing|broken|unknown) package=(installed|unfinished|unowned|none|unknown)( .*)?$'
    _KS_OK=0; _KS_COMPLETE=0; _KS_KERNELS=()
    [[ -r "$f" ]] || return 0
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        last="$line"
        case "$line" in
            "path "*)
                [[ "$line" =~ ^path\ kind=(ppa|prebuilt|pinned|none|refused)\ reason=[a-z-]+(\ .*)?$ ]] || return 0
                n_path=$((n_path + 1)) ;;
            "source "*)
                [[ "$line" =~ ^source\ state=(base|patched|foreign|absent|unsafe|none|ambiguous|unknown)\ version=[A-Za-z0-9._+~-]+\ fix=(enabled|disabled|unknown)(\ .*)?$ ]] || return 0
                n_src=$((n_src + 1)) ;;
            "kernel "*)
                [[ "$line" =~ $re_k ]] || return 0
                rel="${BASH_REMATCH[1]}"
                [[ -z "${seen[$rel]:-}" ]] || return 0
                seen["$rel"]=1
                [[ "${BASH_REMATCH[2]}" == 1 ]] && n_run=$((n_run + 1))
                _KS_KERNELS+=("$line") ;;
            "module "*)
                [[ "$line" =~ ^module\ loaded=(0|1)(\ .*)?$ ]] || return 0
                n_mod=$((n_mod + 1)) ;;
            "packages "*)
                [[ "$line" =~ ^packages\ audit=(empty|unfinished|failed)(\ .*)?$ ]] || return 0
                n_pkg=$((n_pkg + 1)) ;;
        esac
    done < "$f"
    [[ "$last" =~ ^status\ complete=(0|1)\ time=[0-9]+(\ .*)?$ ]] || return 0
    _KS_COMPLETE="${BASH_REMATCH[1]}"
    [[ "$n_run" -eq 1 && "$n_path" -eq 1 && "$n_src" -eq 1 && "$n_mod" -eq 1 && "$n_pkg" -eq 1 ]] || return 0
    if [[ "$_KS_COMPLETE" -eq 1 ]]; then [[ "$code" -eq 0 ]] || return 0; else [[ "$code" -eq 1 ]] || return 0; fi
    _KS_OK=1
}

# Warnings before a reboot from the final --status. Warnings only: the
# stages (wiring, --repair, --finish) decide the exit code of --repair-module.
_awg_kmod_status_warn() {
    local sf scode=0 k rel run mod hdr pkg how
    if ! sf="$(mktemp)"; then log_warn "The final kernel state was not checked: could not create a temporary file."; return 0; fi
    _install_temp_files+=("$sf")
    timeout 60 "$AWG_ENSURE_HELPER" --status > "$sf" 2>> "$LOG_FILE" || scode=$?
    _awg_kmod_status_parse "$sf" "$scode"
    if [[ "$_KS_OK" -ne 1 ]]; then
        log_warn "The final kernel state could not be obtained (amneziawg-ensure-module --status): before a reboot check dkms status amneziawg and dpkg --audit yourself."
        return 0
    fi
    for k in "${_KS_KERNELS[@]}"; do
        [[ "$k" =~ release=([^ ]+)\ running=([01])\ image=[01]\ module=([^ ]+)\ headers=([^ ]+)\ package=([^ ]+) ]] || continue
        rel="${BASH_REMATCH[1]}" run="${BASH_REMATCH[2]}" mod="${BASH_REMATCH[3]}" hdr="${BASH_REMATCH[4]}" pkg="${BASH_REMATCH[5]}"
        # Headers installed: installing them again does not help, the reason is elsewhere.
        if [[ "$hdr" == ok ]]; then
            how="Headers are installed, but the module is missing (the reason is above): run --repair-module again"
        else
            how="Install linux-headers-$rel and run --repair-module again"
        fi
        if [[ "$mod" == 0 && "$pkg" == unfinished ]]; then
            log_warn "Before a reboot: unfinished kernel $rel has no AmneziaWG module - configuring it would make it bootable without the tunnel. $how, or remove that kernel."
        elif [[ "$run" -eq 1 && "$mod" == 0 ]]; then
            log_warn "Before a reboot: the running kernel $rel has no AmneziaWG module file on disk; after a reboot there is no tunnel."
        elif [[ "$run" -eq 0 && "$mod" == 0 ]]; then
            log_warn "Before a reboot: kernel $rel has no AmneziaWG module, do not boot into it. $how, or remove that kernel."
        fi
        if [[ "$mod" == unknown ]]; then
            log_warn "Before a reboot: the module of kernel $rel could not be checked (its module directory is not readable)."
        fi
        if [[ "$hdr" == broken ]]; then
            log_warn "Before a reboot: the headers link of kernel $rel is broken (/lib/modules/$rel/build); the module is not built for it."
        fi
    done
    if [[ "$_KS_COMPLETE" -ne 1 ]]; then
        log_warn "The kernel state was not determined in full (some checks failed); details in $LOG_FILE."
    fi
}

# --repair-module: repair the kernel module on an ALREADY installed server
# (track K, kernel 7.0.0-38 and later). It does not touch the state machine and
# runs no apt transaction: a plain installer re-run does not fit here, because
# step 1 starts with apt-get upgrade, which fails on such a server before the
# new helper is in place. Deploys the new helper and its wiring, then the
# helper fixes the source and builds the module for the kernels with headers
# that lack it (--repair), and only if that succeeded configures the packages
# (dpkg --configure -a through --finish, which refuses to make an unfinished
# kernel without the module bootable). Does not load the module, restart the
# tunnel or reboot.
# Admission is positive: amneziawg-dkms is installed, not on hold (the pinned
# 2.0 and the ARM prebuilt set hold), one DKMS registration that points at the
# package's source, apt not running. Every refusal comes before any change.
repair_module_cmd() {
    local rc=0 hrc=0 frc=0 ver owner src out
    local -a reg=()
    if [[ "$(id -u)" -ne 0 ]]; then log_error "Run as root: sudo bash $0 --repair-module"; exit 1; fi
    log "### AmneziaWG kernel module repair (--repair-module) ###"
    # Every admission query fails closed: "could not ask" is a refusal.
    local _q _e _prc=0
    _awg_kmod_prebuilt_present || _prc=$?
    if [[ "$_prc" -eq 0 ]]; then
        log_error "A prebuilt module package (ARM) is installed; this path does not repair it."
        # Measured 3 nov 2026: after a kernel change the module on such a server
        # comes back with a plain second run of the installer, keys and profiles kept.
        log_error "A module for the new kernel is installed by a plain run of the installer, without --repair-module: sudo bash $0"
        log_error "Run it after the reboot, when the VPN did not come up; the installer asks for a reboot twice, run the same command after each one. The keys and the client profiles are kept."
        exit 1
    elif [[ "$_prc" -ne 1 ]]; then
        log_error "Could not ask dpkg about prebuilt module packages. Nothing changed."; exit 1
    fi
    if ! _q=$(LC_ALL=C dpkg-query -W -f='${Status}' amneziawg-dkms 2>/dev/null); then
        _e=$(LC_ALL=C dpkg-query -W -f='${Status}' amneziawg-dkms 2>&1 >/dev/null || true)
        if [[ "$_e" != *"no packages found matching"* ]]; then
            log_error "Could not ask dpkg about the amneziawg-dkms package. Nothing changed."; exit 1
        fi
        _q="unknown ok not-installed"
    fi
    case "${_q##* }" in
        not-installed|config-files)
            log_error "The amneziawg-dkms package is not installed: nothing to repair this way (the module did not come from the PPA, or AmneziaWG is not installed)."; exit 1 ;;
    esac
    if [[ "${_q%% *}" == hold ]]; then
        log_error "amneziawg-dkms is on hold: that is how the installer sets up the module from the pinned source (kernels older than 6.7) and the ARM prebuilt; this path does not repair them."; exit 1
    fi
    if ! _e=$(apt-mark showhold 2>/dev/null); then
        log_error "Could not get the list of held packages (apt-mark showhold). Nothing changed."; exit 1
    fi
    if grep -qxF amneziawg-dkms <<<"$_e"; then
        log_error "amneziawg-dkms is on hold: that is how the installer sets up the module from the pinned source (kernels older than 6.7) and the ARM prebuilt; this path does not repair them."; exit 1
    fi
    if ! command -v dkms >/dev/null 2>&1; then log_error "dkms is not installed."; exit 1; fi
    shopt -s nullglob; reg=("$DKMS_STATE_DIR"/amneziawg/*/source); shopt -u nullglob
    if [[ ${#reg[@]} -eq 0 ]]; then
        log_error "amneziawg-dkms is installed, but the module is not registered in DKMS. Nothing changed; the manual path is in ADVANCED.en.md, section kernel-70-backport-adv."; exit 1
    fi
    if [[ ${#reg[@]} -gt 1 ]]; then
        log_error "amneziawg DKMS registrations: ${#reg[@]}, expected one. Nothing changed."; exit 1
    fi
    ver="${reg[0]%/source}"; ver="${ver##*/}"
    src=$(readlink -f -- "${reg[0]}" 2>/dev/null || true)
    if [[ -z "$src" || ! -d "$src" || "$src" != "${DKMS_SRC_PREFIX}/amneziawg-${ver}" ]]; then
        log_error "The DKMS registration amneziawg/${ver} points at ${src:-<unresolved path>}, not at the directory ${DKMS_SRC_PREFIX}/amneziawg-${ver}. Nothing changed."; exit 1
    fi
    if ! owner=$(LC_ALL=C dpkg -S "${src}/dkms.conf" 2>/dev/null); then
        log_error "dpkg knows no package that owns ${src}/dkms.conf. Nothing changed."; exit 1
    fi
    # Per line, as in the helper's --status: diversion records name no owner,
    # and every owner named must be amneziawg-dkms.
    local _l _p _recs=0 _bad=""
    while IFS= read -r _l; do
        case "$_l" in "diversion by "*|"local diversion "*|"") continue ;; esac
        [[ "$_l" == *": ${src}/dkms.conf" ]] || continue
        _recs=$((_recs + 1)); _l="${_l%": ${src}/dkms.conf"}"
        for _p in ${_l//,/ }; do [[ "${_p%%:*}" == amneziawg-dkms ]] || _bad="${_bad:+$_bad }${_p%%:*}"; done
    done <<<"$owner"
    if [[ "$_recs" -eq 0 || -n "$_bad" ]]; then
        log_error "The source ${src} is owned by ${_bad:-<none named>}, not by amneziawg-dkms. Nothing changed."; exit 1
    fi
    if _awg_dpkg_busy; then
        log_error "apt or dpkg is running (or that could not be checked). Wait for it to finish and run again."; exit 1
    fi
    _awg_deploy_ensure_helper
    if ! _awg_deploy_ensure_units; then rc=1; log_error "The helper wiring was not fully deployed, details above."; fi
    if ! out="$(mktemp)"; then out=/dev/null; else _install_temp_files+=("$out"); fi
    "$AWG_ENSURE_HELPER" --repair 2>&1 | tee -a "$LOG_FILE" "$out"
    hrc=${PIPESTATUS[0]}
    if [[ "$hrc" -eq 0 ]]; then
        "$AWG_ENSURE_HELPER" --finish 2>&1 | tee -a "$LOG_FILE" "$out"
        frc=${PIPESTATUS[0]}
    else
        frc=1
        log_warn "The helper's --repair exited with code $hrc, the reason is in the lines above: not running dpkg --configure -a."
    fi
    log "Checked at: $(date '+%Y-%m-%d %H:%M:%S'). apt changes after this moment are not in this report."
    # What does not stop the configuration but matters before a reboot, from
    # the final --status (it also names already configured kernels without
    # the module, which --finish does not list when the audit is empty).
    _awg_kmod_status_warn
    if [[ "$rc" -eq 0 && "$hrc" -eq 0 && "$frc" -eq 0 ]]; then
        log "Done: the module is on disk for every kernel with headers, no unfinished packages left (dpkg --audit is empty). The script does not reboot."
        if [[ ! -d "${AWG_SYS_MODULE_DIR:-/sys/module}/amneziawg" ]]; then
            log_warn "The module is not loaded now, so the tunnel is down. Reboot, or run: sudo modprobe amneziawg && sudo systemctl restart awg-quick@awg0"
        elif [[ -f "$SERVER_CONF_FILE" ]] && ! systemctl is-active --quiet awg-quick@awg0 2>/dev/null; then
            # The helper (--repair) tries to load the running kernel's module, so
            # a loaded module does not by itself mean a running tunnel.
            log_warn "The module is loaded, but the awg-quick@awg0 service is not running, so the tunnel is down. Run: sudo systemctl restart awg-quick@awg0"
        fi
        exit 0
    fi
    log_error "Repair not complete (wiring: $rc, build: $hrc, packages: $frc). Details above; the manual path is in ADVANCED.en.md, section kernel-70-backport-adv."
    exit 1
}

# ==============================================================================
# STEP 0: Initialization
# ==============================================================================

# _awg_save_init : write $CONFIG_FILE atomically from the current variables.
# A temp file in the init directory, a checked heredoc write, the PREV_AWG_PORT
# append, mv, chmod. Any failure dies and leaves the working init untouched.
# Moved out of initialize_setup so that the same writer serves step 3 (the
# fallback to 2.0): a second writer with its own key list would drift from
# this one silently.
_awg_save_init() {
    log "Saving settings to $CONFIG_FILE..."
    # temp in the target config's directory -> mv = atomic rename on the same
    # filesystem (not a cross-fs copy+unlink when /tmp is mounted as tmpfs).
    local temp_conf cfg_dir
    cfg_dir="$(dirname "$CONFIG_FILE")"
    mkdir -p "$cfg_dir" 2>/dev/null
    temp_conf=$(mktemp -p "$cfg_dir") || die "mktemp error."
    _install_temp_files+=("$temp_conf")
    # The write status is checked: on ENOSPC/EFBIG a truncated temp would otherwise
    # replace the working init, and the next run would regenerate the obfuscation set.
    cat > "$temp_conf" << EOF || { rm -f "$temp_conf"; die "Error writing settings to $temp_conf, $CONFIG_FILE left unchanged"; }
# AmneziaWG installation configuration (Auto-generated)
# Used by installation and management scripts
export OS_ID='${OS_ID:-ubuntu}'
export OS_VERSION='${OS_VERSION:-}'
export OS_CODENAME='${OS_CODENAME:-}'
export AWG_PORT=${AWG_PORT}
export AWG_TUNNEL_SUBNET='${AWG_TUNNEL_SUBNET}'
export DISABLE_IPV6=${DISABLE_IPV6}
export ALLOWED_IPS_MODE=${ALLOWED_IPS_MODE}
export ALLOWED_IPS='${ALLOWED_IPS}'
export CLIENT_ISOLATION=${CLIENT_ISOLATION:-1}
export CLIENT_ISOLATION_NET='${CLIENT_ISOLATION_NET:-}'
export AWG_ENDPOINT='${AWG_ENDPOINT}'
export AWG_SERVER_NAME='${AWG_SERVER_NAME:-AWG Server}'
export AWG_MTU=${AWG_MTU:-1280}
# Obfuscation parameters
export AWG_Jc=${AWG_Jc}
export AWG_Jmin=${AWG_Jmin}
export AWG_Jmax=${AWG_Jmax}
export AWG_S1=${AWG_S1}
export AWG_S2=${AWG_S2}
export AWG_S3=${AWG_S3}
export AWG_S4=${AWG_S4}
export AWG_H1='${AWG_H1}'
export AWG_H2='${AWG_H2}'
export AWG_H3='${AWG_H3}'
export AWG_H4='${AWG_H4}'
export AWG_I1='${AWG_I1}'
# I1 pinned by the --i1 flag. Empty - the installer picks I1.
export AWG_I1_PIN='${AWG_I1_PIN:-}'
export AWG_I2='${AWG_I2:-}'
export AWG_I3='${AWG_I3:-}'
export AWG_I4='${AWG_I4:-}'
export AWG_I5='${AWG_I5:-}'
export AWG_PRESET='${AWG_PRESET:-default}'
export NO_TWEAKS=${NO_TWEAKS}
export KEEP_PACKAGES=${KEEP_PACKAGES:-1}
export NO_CPS=${NO_CPS}
# 1 - new clients without a PresharedKey (--no-psk); manage add --psk turns it on for one client.
export NO_PSK=${NO_PSK:-0}
# Client exit address (--exit-ip). Empty - traffic leaves from the entry address.
export AWG_EXIT_IP='${AWG_EXIT_IP:-}'
export NO_PREBUILT=${NO_PREBUILT:-0}
# Client devices' IPv6 directly, around the tunnel (mode 2 only). 0 - through the tunnel.
export CLIENT_IPV6_DIRECT=${CLIENT_IPV6_DIRECT:-0}
# Client files in $AWG_DIR/clients (--clients-subdir). 0 - straight in $AWG_DIR.
export CLIENTS_SUBDIR=${CLIENTS_SUBDIR:-0}
# DNS for NEW clients (IPs separated by commas). Empty means 1.1.1.1, 1.0.0.1.
export CLIENT_DNS='${CLIENT_DNS:-}'
export AWG_APPLY_MODE='${AWG_APPLY_MODE:-syncconf}'
export ALLOW_IPV6_TUNNEL=${ALLOW_IPV6_TUNNEL:-0}
export IPV6_SUBNET='${IPV6_SUBNET}'
export SERVER_HAS_NATIVE_IPV6=${SERVER_HAS_NATIVE_IPV6:-0}
# How the generation was chosen (default - by default, explicit - by flag;
# empty - before v6.0.0) and the reason code if the 3.1 default gave way to 2.0.
# Used until the install finishes and in the final report.
export AWG_PROTOCOL_SOURCE='${AWG_PROTOCOL_SOURCE:-}'
export AWG_PROTOCOL_FALLBACK='${AWG_PROTOCOL_FALLBACK:-}'
export AWG_CPA='${AWG_CPA:-}'
# Protocol generation of this installation. Do not edit by hand: a different
# generation requires reissuing every client profile. A missing field reads as 2.0.
export AWG_PROTOCOL='${AWG_PROTOCOL}'
EOF
    # The pending delete of the old port's UFW rule must survive a reboot:
    # step 4 runs in a different process after 1-2 reboots, a process variable
    # does not live that long (PR #176). setup_improved_firewall removes the
    # key after a successful ufw delete.
    if [[ "$PREV_AWG_PORT" =~ ^[0-9]+$ ]]; then
        echo "export PREV_AWG_PORT=${PREV_AWG_PORT}" >> "$temp_conf" \
            || die "Error writing PREV_AWG_PORT to $temp_conf"
    fi
    if ! mv "$temp_conf" "$CONFIG_FILE"; then
        rm -f "$temp_conf"
        die "Error saving $CONFIG_FILE"
    fi
    chmod 600 "$CONFIG_FILE" || log_warn "chmod $CONFIG_FILE error"
    log "Settings saved."
}

initialize_setup() {
    if [ "$(id -u)" -ne 0 ]; then die "Run the script as root (sudo bash $0)."; fi

    mkdir -p "$AWG_DIR" || die "Error creating $AWG_DIR"
    chown root:root "$AWG_DIR"
    # Close the directory at once, before anything is written there: step 6
    # sets 700 later, and reboots come before it.
    chmod 700 "$AWG_DIR" || die "Could not close $AWG_DIR (chmod 700)"
    _awg_dir_claim

    # Process-wide lock: prevents two install_amneziawg.sh instances from
    # running concurrently. Without it two parallel runs could read the
    # same setup_state, race each other on apt-get/dkms/ufw and corrupt
    # package state (audit).
    # FD 9 is fixed and does not conflict with update_state (uses 200).
    # The lock is held open for the whole process lifetime — released
    # automatically on exit.
    INSTALL_LOCK_FILE="$AWG_DIR/.install.lock"
    exec 9>"$INSTALL_LOCK_FILE" || die "Cannot open $INSTALL_LOCK_FILE"
    if ! flock -n 9; then
        die "Another install_amneziawg_en.sh instance is already running. Wait for it to finish, or if the process is hung, remove $INSTALL_LOCK_FILE and try again."
    fi

    touch "$LOG_FILE" || die "Failed to create log file $LOG_FILE"
    chmod 640 "$LOG_FILE"
    log "--- STARTING AmneziaWG INSTALLATION (v${SCRIPT_VERSION}) ---"
    log "### STEP 0: Initialization and parameter check ###"
    cd "$AWG_DIR" || die "Error changing to $AWG_DIR"
    log "Working directory: $AWG_DIR"
    # The list of manual actions: a new run starts it afresh, a resume after a
    # reboot appends to it.
    AWG_TODO_FILE="$AWG_DIR/.pending-actions"
    [[ -f "$STATE_FILE" ]] || rm -f "$AWG_TODO_FILE"
    _AWG_HAS_CLIENTS=0
    if [[ -f "$SERVER_CONF_FILE" ]] && grep -q '^\[Peer\]' "$SERVER_CONF_FILE" 2>/dev/null; then
        _AWG_HAS_CLIENTS=1
    fi
    log "Log file: $LOG_FILE"

    check_os_version
    check_container
    check_kernel_version
    check_free_space

    local default_port
    default_port=$(_awg_default_port)
    local default_subnet="10.9.9.1/24"
    local config_exists=0

    # Variable initialization
    AWG_PORT=$default_port
    AWG_TUNNEL_SUBNET=$default_subnet
    DISABLE_IPV6="default"
    ALLOWED_IPS_MODE="default"
    ALLOWED_IPS=""
    AWG_ENDPOINT=""
    AWG_EXIT_IP=""
    CLIENT_ISOLATION=""
    # Hard reset (not ${VAR:-}): the internal ownership marker must not be
    # inherited from the environment - an externally exported variable would
    # otherwise reach the AllowedIPs route removal (PR #179 review).
    CLIENT_ISOLATION_NET=""

    # Hard reset before the config is loaded: the value must not come from env.
    AWG_SERVER_NAME=""
    # The generation marker is reset the same way: `AWG_PROTOCOL=3.1 bash install.sh`
    # must not mark an install as third-line behind the file's back.
    AWG_PROTOCOL=""
    # The generation source and the fallback reason - from the file only, too.
    AWG_PROTOCOL_SOURCE=""
    AWG_PROTOCOL_FALLBACK=""
    # The process bookkeeping is not inherited from the environment:
    # AWG31_POST_OK=1 from outside would skip the step 6 check.
    AWG31_POST_OK=0
    AWG_AUTO_FALLBACK=0
    AWG_INSTALL_STATE_AT_START=""
    # The preset too: a generation change takes it from the init, and a value
    # from the environment would stand in for the saved one where the init lacks
    # the line.
    AWG_PRESET=""
    # CLIENT_DNS comes only from the file too: CLIENT_DNS=... bash install.sh must not
    # land in init silently. It is set by a line in awgsetup_cfg.init.
    CLIENT_DNS=""

    # Load config
    if [[ -f "$CONFIG_FILE" ]]; then
        log "Configuration file found $CONFIG_FILE. Loading settings..."
        config_exists=1
        # shellcheck source=/dev/null
        safe_load_config "$CONFIG_FILE" || log_warn "Failed to fully load settings from $CONFIG_FILE."
        AWG_PORT=${AWG_PORT:-$default_port}
        AWG_TUNNEL_SUBNET=${AWG_TUNNEL_SUBNET:-$default_subnet}
        DISABLE_IPV6=${DISABLE_IPV6:-"default"}
        ALLOWED_IPS_MODE=${ALLOWED_IPS_MODE:-"default"}
        ALLOWED_IPS=${ALLOWED_IPS:-""}
        AWG_ENDPOINT=${AWG_ENDPOINT:-""}
        # CLIENT_ISOLATION from the config: strictly 0|1 (the whitelist parser
        # does not check values, and configs get edited by hand). Otherwise the
        # arithmetic context [[ "on" -eq 1 ]] dereferences the string as an
        # empty variable (=0) and silently INVERTS the security setting: wrote
        # on - got off (PR #179 review).
        case "${CLIENT_ISOLATION:-}" in
            ""|0|1) : ;;
            *)
                log_warn "CLIENT_ISOLATION='$CLIENT_ISOLATION' in $CONFIG_FILE is invalid (0|1 allowed) - enabling isolation (safe default)."
                CLIENT_ISOLATION=1
                ;;
        esac
        # ALLOWED_IPS_MODE from the config: strictly 1|2|3. It was the only routing
        # key with no validation, and a garbage value reached
        # _apply_isolation_to_allowed_ips, where the comparisons against "1" and "2"
        # give mode-3 semantics: with isolation off the tunnel subnet was appended
        # to 0.0.0.0/0 and the client profile stopped being the exact pair
        # 0.0.0.0/0, ::/0 - the very thing the default was moved for. The check
        # lives HERE and not inside configure_routing_mode: that one runs only when
        # the route list is empty, so a config with a garbage mode AND a non-empty
        # list never reaches it.
        case "${ALLOWED_IPS_MODE:-}" in
            ""|default|1|2|3) : ;;
            *)
                die "ALLOWED_IPS_MODE='$ALLOWED_IPS_MODE' in $CONFIG_FILE is invalid (1, 2 or 3 allowed). Fix the value or pass --route-all / --route-amnezia / --route-custom=NETS."
                ;;
        esac
        # CLIENT_ISOLATION_NET is an internal ownership marker: exactly one
        # canonical IPv4 CIDR (tunnel_network_cidr output). Comma-carrying
        # garbage would let the substring replace in
        # _apply_isolation_to_allowed_ips eat adjacent user routes in a single
        # substitution (PR #179 review).
        if [[ -n "${CLIENT_ISOLATION_NET:-}" ]] \
           && [[ "$(tunnel_network_cidr "$CLIENT_ISOLATION_NET" || true)" != "$CLIENT_ISOLATION_NET" ]]; then
            log_warn "CLIENT_ISOLATION_NET='$CLIENT_ISOLATION_NET' in $CONFIG_FILE is invalid (a single canonical CIDR expected) - resetting."
            CLIENT_ISOLATION_NET=""
        fi
        log "Settings loaded from file."
    else
        log "Configuration file $CONFIG_FILE not found."
    fi

    # The installation's generation: from the marker in the init, 2.0 when absent.
    # Read HERE once from the file; --force (with or without presets, --no-cps,
    # --jc*) and a run while the service is down take the value from the file
    # and write it back as is (tests/test_protocol_marker.bats). Any future CLI
    # override must come BELOW this line and pass the same awg_installed_protocol
    # check.
    local _proto_raw="${AWG_PROTOCOL:-}"
    AWG_PROTOCOL=$(awg_installed_protocol "$CONFIG_FILE") || die "The generation marker AWG_PROTOCOL in $CONFIG_FILE cannot be read (value '${_proto_raw}'; 2.0 and 3.1 are allowed, the line must look like export AWG_PROTOCOL='2.0'; found: $(grep -niE '^[[:space:]]*(export[[:space:]]+)?AWG_PROTOCOL' "$CONFIG_FILE" 2>/dev/null | head -3 | tr '\n' ' ')). Fix the file by hand, stating the generation the server actually runs."
    # A 3.1 marker is not a refusal here by itself: the environment gate in the
    # resolver decides. A refusal in this place would block switching an
    # unfinished 3.1 install to 2.0 and resuming it after a reboot.

    # The source and the fallback reason from the init: known values only.
    # Garbage becomes neither "default" (that would allow a downgrade) nor an
    # invented reason in the final report.
    case "$AWG_PROTOCOL_SOURCE" in
        ""|default|explicit) : ;;
        *) log_warn "AWG_PROTOCOL_SOURCE='${AWG_PROTOCOL_SOURCE}' in $CONFIG_FILE is not recognised (default or explicit are allowed) - treating the source as unknown, the fallback is forbidden."
           AWG_PROTOCOL_SOURCE="" ;;
    esac
    if [[ -n "$AWG_PROTOCOL_FALLBACK" ]] \
       && ! _awg31_code_in "$AWG_PROTOCOL_FALLBACK" "$AWG31_FALLBACK_PRE_CODES $AWG31_FALLBACK_POST_CODES"; then
        log_warn "AWG_PROTOCOL_FALLBACK='${AWG_PROTOCOL_FALLBACK}' in $CONFIG_FILE is not recognised - resetting it."
        AWG_PROTOCOL_FALLBACK=""
    fi
    # A fallback reason only makes sense with a 2.0 marker: with 3.1 it was left
    # by a hand edit, and the report would call a 3.1 server a "fallback".
    if [[ -n "$AWG_PROTOCOL_FALLBACK" && "$AWG_PROTOCOL" != "2.0" ]]; then
        log_warn "AWG_PROTOCOL_FALLBACK='${AWG_PROTOCOL_FALLBACK}' in $CONFIG_FILE is set with marker ${AWG_PROTOCOL} - resetting it."
        AWG_PROTOCOL_FALLBACK=""
    fi

    local install_state
    install_state=$(_awg_install_state "$config_exists") \
        || die "Internal error: could not determine the installation state."
    # The original state is kept BEFORE the resolver and before setup_state is
    # written: step 0 below repairs a missing setup_state, step 3 writes its own,
    # and a recount later could turn an existing install (1) into an unfinished
    # one (2) - that is, allow it a fallback. This is a veto for the whole process.
    AWG_INSTALL_STATE_AT_START="$install_state"
    # The installation generation and, when the third line is requested, the
    # environment gate. The body lives in _awg31_resolve_protocol - see there.
    _awg31_resolve_protocol "$install_state"
    _awg_gen_switch_rewind

    # The old port from awgsetup_cfg.init: step 4 needs it to delete the stale
    # UFW rule on a port change (Issue #175). Captured BEFORE the CLI override,
    # otherwise the old value is lost for good - uninstall reads the already
    # rewritten config and never learns the old port. PREV_AWG_PORT may already
    # be loaded from awgsetup_cfg.init via safe_load_config - that is a pending
    # delete from a previous run: step 1 ends in request_reboot, only a value
    # written to disk survives until step 4 (PR #176).
    PREV_AWG_PORT="${PREV_AWG_PORT:-}"
    _cfg_awg_port=""
    if [[ "$config_exists" -eq 1 ]]; then _cfg_awg_port="$AWG_PORT"; fi

    # Previous isolation value - for the change warning (issue #178).
    # A legacy config without the key = 1 (isolated): otherwise a legacy ->
    # --isolation=off transition would not warn about regen.
    _cfg_client_isolation=""
    if [[ "$config_exists" -eq 1 ]]; then _cfg_client_isolation="${CLIENT_ISOLATION:-1}"; fi

    # Previous routing mode - for the change warning when no flag was passed.
    # A flag is caught through CLI_ROUTING_MODE, but the mode also changes without
    # one: a key-less config has it inferred, and an unrecognised value normalised.
    # A legacy config with no key yields 'default', which never equals 1|2|3, so the
    # legacy -> current default transition does get the warning.
    _cfg_allowed_ips_mode=""
    if [[ "$config_exists" -eq 1 ]]; then _cfg_allowed_ips_mode="${ALLOWED_IPS_MODE:-default}"; fi

    # Previous server name - for the change warning (D#180).
    # A legacy config without the key = 'AWG Server' (the old hardcode).
    _cfg_server_name=""
    if [[ "$config_exists" -eq 1 ]]; then _cfg_server_name="${AWG_SERVER_NAME:-AWG Server}"; fi

    # --mobile expands into CLI_PRESET/CLI_PORT before their consumers.
    resolve_mobile_flag

    # CLI override
    AWG_PORT=${CLI_PORT:-$AWG_PORT}
    # The port changed in this run - the previous value becomes a pending
    # delete. If the port was changed back (matches the pending value), the
    # delete is cancelled: the rule is needed again.
    if [[ -n "$_cfg_awg_port" && "$_cfg_awg_port" != "$AWG_PORT" ]]; then
        PREV_AWG_PORT="$_cfg_awg_port"
    fi
    if [[ "$PREV_AWG_PORT" == "$AWG_PORT" ]]; then PREV_AWG_PORT=""; fi
    AWG_TUNNEL_SUBNET=${CLI_SUBNET:-$AWG_TUNNEL_SUBNET}
    if [[ "$CLI_DISABLE_IPV6" != "default" ]]; then DISABLE_IPV6=$CLI_DISABLE_IPV6; fi
    if [[ "$CLI_ROUTING_MODE" != "default" ]]; then
        ALLOWED_IPS_MODE=$CLI_ROUTING_MODE
        # An explicit CLI mode overrides the list too: previously --route-all/
        # --route-amnezia on reinstall changed only the mode while ALLOWED_IPS
        # kept the old value from awgsetup_cfg.init - the flag silently had no
        # effect (Issue #170). An empty list forces configure_routing_mode to
        # recompute it for the new mode.
        ALLOWED_IPS=""
        # Ownership dies with the list it described: otherwise a stale
        # CLIENT_ISOLATION_NET could claim a user's token from a fresh
        # --route-custom list (issue #178).
        CLIENT_ISOLATION_NET=""
        if [[ "$CLI_ROUTING_MODE" -eq 3 ]]; then ALLOWED_IPS=$CLI_CUSTOM_ROUTES; fi
    fi
    if [[ -n "$CLI_ENDPOINT" ]]; then
        if ! validate_endpoint "$CLI_ENDPOINT"; then
            die "Invalid --endpoint: '$CLI_ENDPOINT'. Allowed formats: FQDN (vpn.example.com), IPv4 (1.2.3.4), [IPv6] ([2001:db8::1]). Spaces, tabs, quotes, backslashes and newlines are forbidden."
        fi
        AWG_ENDPOINT=$CLI_ENDPOINT
    fi
    # --ssh-port is checked at step 0: otherwise a value without a single valid
    # port would only surface at step 4, after package upgrades and reboots. With the flag set, detect_ssh_ports probes
    # nothing and only parses the value.
    if [[ -n "$CLI_SSH_PORT" || "${CLI_SSH_PORT_SET:-0}" -eq 1 ]]; then
        detect_ssh_ports >/dev/null \
            || die "Invalid --ssh-port: '$CLI_SSH_PORT'. Give the SSH port as a number 1-65535, several separated by commas (--ssh-port=2222 or --ssh-port=22,2222)."
    fi
    if [[ "$CLI_NO_TWEAKS" -eq 1 ]]; then NO_TWEAKS=1; fi
    if [[ "$CLI_KEEP_PACKAGES" -eq 1 ]]; then KEEP_PACKAGES=1; fi

    # Validate after CLI override
    validate_port "$AWG_PORT"
    validate_subnet "$AWG_TUNNEL_SUBNET"
    # AWG_ENDPOINT may have come from CONFIG_FILE via safe_load_config (no CLI override).
    # If the value is present and invalid — log_warn + reset to "" so the installer
    # falls back to auto-detect via get_server_public_ip (audit).
    if [[ -n "$AWG_ENDPOINT" ]] && ! validate_endpoint "$AWG_ENDPOINT"; then
        log_warn "AWG_ENDPOINT='$AWG_ENDPOINT' from $CONFIG_FILE is invalid, falling back to auto-detect."
        AWG_ENDPOINT=""
    fi

    # Request settings from user only on first run
    if [[ "$config_exists" -eq 0 ]]; then
        log "Requesting settings from user (first run)."
        # Interactive input: a typo does not kill the install (the validator
        # runs in a subshell -> die prints the error but only terminates the
        # subshell, and the prompt repeats). The final validate_* calls
        # outside the loop stay authoritative for CLI/config values (die is
        # appropriate there).
        if [[ "$AUTO_YES" -eq 0 ]]; then
            while true; do
                read -rp "Enter AmneziaWG UDP port (1-65535) [${AWG_PORT}]: " input_port < /dev/tty
                [[ -z "$input_port" ]] && break
                if ( validate_port "$input_port" ); then AWG_PORT=$input_port; break; fi
                log_warn "Please re-enter the port."
            done
        fi
        validate_port "$AWG_PORT"
        if [[ "$AUTO_YES" -eq 0 ]]; then
            while true; do
                read -rp "Enter tunnel subnet [${AWG_TUNNEL_SUBNET}]: " input_subnet < /dev/tty
                [[ -z "$input_subnet" ]] && break
                if ( validate_subnet "$input_subnet" ); then AWG_TUNNEL_SUBNET=$input_subnet; break; fi
                log_warn "Please re-enter the subnet."
            done
        fi
        validate_subnet "$AWG_TUNNEL_SUBNET"
        if [[ "$DISABLE_IPV6" == "default" ]]; then configure_ipv6; fi
        if [[ "$ALLOWED_IPS_MODE" == "default" ]]; then configure_routing_mode; fi
    else
        log "Using settings from $CONFIG_FILE."
        if [[ "$ALLOWED_IPS_MODE" == "3" ]] && [[ -n "$ALLOWED_IPS" ]]; then
            if ! validate_cidr_list "$ALLOWED_IPS"; then
                die "Invalid ALLOWED_IPS in config: '$ALLOWED_IPS'. Delete $CONFIG_FILE and re-run the installer."
            fi
        fi
    fi

    # Consent for removing system packages is asked OUTSIDE the branching above.
    # The call used to sit in the "no config" branch only, so a --force reinstall on an
    # already configured server walked straight past the question: step99 deletes the
    # state file, so a repeated run starts at step 1 and reaches the cleanup again. Configs
    # written before 5.27.0 have no KEEP_PACKAGES entry at all, and its absence read as
    # consent, which reproduced issue #213 on the very version that fixes it.
    # The function itself returns immediately when the decision is already made.
    if [[ -n "$KEEP_PACKAGES" && "$KEEP_PACKAGES" != "0" && "$KEEP_PACKAGES" != "1" ]]; then
        log_warn "KEEP_PACKAGES in $CONFIG_FILE has an invalid value '$KEEP_PACKAGES' - assuming the packages must be kept."
        KEEP_PACKAGES=1
    fi
    configure_package_cleanup

    # Changing the subnet with live peers is forbidden - check before the
    # init file is saved and before any on-disk changes (AWG_TUNNEL_SUBNET
    # is final here).
    guard_subnet_change_with_peers

    # Default values
    if [[ "$DISABLE_IPV6" == "default" ]]; then DISABLE_IPV6=1; fi
    guard_ifupdown_ipv6 /etc/network /etc/sysctl.d /etc/sysctl.conf
    configure_ipv6_tunnel
    # A config WITHOUT the ALLOWED_IPS_MODE key but WITH a list is an install older
    # than the key itself. Whose list it is we do not know - it may well be a custom
    # one. But it must not be labelled mode 1, because the mode decides what happens
    # to the tunnel subnet: with isolation off, mode 1 does not append it (0.0.0.0/0
    # already covers it) while a list-based mode does - and the clients would stop
    # seeing each other. Hence a CONSERVATIVE inference: a non-empty list that is not
    # 0.0.0.0/0 counts as the list-based mode. That is exactly what such a config used
    # to get, back when every key-less config became mode 2.
    # ⚠️ The second branch does differ from the former behaviour, deliberately: a
    # key-less config whose list is EXACTLY 0.0.0.0/0 used to be labelled mode 2 as
    # well and is now labelled 1. Clients still get the same 0.0.0.0/0; what changes
    # is that with isolation off the tunnel subnet is no longer appended - the zero
    # route already covers it.
    if [[ "$ALLOWED_IPS_MODE" == "default" ]]; then
        if [[ -n "$ALLOWED_IPS" && "${ALLOWED_IPS//[[:space:]]/}" != "0.0.0.0/0" ]]; then
            ALLOWED_IPS_MODE=2
        else
            ALLOWED_IPS_MODE=1
        fi
    fi
    if [[ -z "$ALLOWED_IPS" ]]; then configure_routing_mode; fi

    # Client isolation (issue #178): choice + AllowedIPs alignment. Called
    # before validate_cidr_list below - an appended subnet goes through the
    # same mandatory validation as the rest of the list.
    configure_client_isolation
    _apply_isolation_to_allowed_ips

    # Single mandatory AllowedIPs validation before saving the config: CLI
    # --route-custom on a first run assigned ALLOWED_IPS without checking it
    # (configure_routing_mode was skipped because the mode was already 3).
    # Validate any non-empty list regardless of its source (CLI / config / mode).
    if [[ -n "$ALLOWED_IPS" ]] && ! validate_cidr_list "$ALLOWED_IPS"; then
        die "Invalid ALLOWED_IPS: '$ALLOWED_IPS'. Expected a list x.x.x.x/y[,x.x.x.x/y]."
    fi

    # Server name for the vpn:// URI (D#180): source selection + validation.
    configure_server_name

    # Port check (skip if AWG service is already listening on this port)
    if ! systemctl is-active --quiet awg-quick@awg0 2>/dev/null; then
        check_port_availability "$AWG_PORT" || die "Port $AWG_PORT/udp is occupied."
    else
        log "AWG service is active — skipping port check."
    fi

    _awg_saved_jc_guard
    _awg_resolve_i1_pin

    # AWG 2.0 parameter generation
    # Regenerate if: first run, a generation change of an unfinished install
    # (3.1 has its own S3/S4 lower bounds, H and ContentPaddingAddition) OR
    # explicit CLI override (--preset/--jc/--jmin/--jmax)
    if [[ -z "${AWG_Jc:-}" ]] || [[ "${AWG_GEN_SWITCHED:-0}" -eq 1 ]] || [[ "${AWG_AUTO_FALLBACK:-0}" -eq 1 ]] \
        || [[ -n "${CLI_PRESET:-}" ]] || [[ -n "${CLI_JC:-}" ]] \
        || [[ -n "${CLI_JMIN:-}" ]] || [[ -n "${CLI_JMAX:-}" ]]; then
        # generate_awg_params regenerates the WHOLE set (S1-S4, H1-H4, I1),
        # not just the requested parameter: on a reinstall over a live server
        # every issued client config still holds the old H1-H4 and will stop
        # connecting. Warn loudly. On a generation change there are no profiles
        # yet, and the change already has its own warning.
        if [[ "$config_exists" -eq 1 && -n "${AWG_Jc:-}" && "${AWG_GEN_SWITCHED:-0}" -ne 1 && "${AWG_AUTO_FALLBACK:-0}" -ne 1 ]]; then
            log_warn "WARNING: --preset/--jc/--jmin/--jmax on a reinstall regenerate ALL obfuscation parameters (including H1-H4/S1-S4/I1)."
            _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "All existing client configs will stop connecting - reissue them after the install: sudo bash $MANAGE_SCRIPT_PATH regen"
        fi
        if [[ "${AWG_GEN_SWITCHED:-0}" -eq 1 ]]; then
            _awg_switch_params
        elif [[ "${AWG_AUTO_FALLBACK:-0}" -eq 1 ]]; then
            _awg_fallback_params
        else
            generate_awg_params
        fi
    else
        log "Obfuscation parameters already set from config (generation ${AWG_PROTOCOL})."
        # Installations made before September 2026 carry an I1 of random bytes.
        # On some cellular networks such a packet is dropped together with the
        # handshake packet and the tunnel never comes up, even though the server
        # shows the peer. Regenerating it here silently is NOT an option: that
        # would change the parameters of a working installation without asking.
        # So it is simply said out loud, and only to those it concerns.
        if [[ -z "${AWG_I1_PIN:-}" && "${AWG_I1:-}" =~ ^\<r\ [0-9]+\>$ ]]; then
            log_warn "I1 here is random bytes (${AWG_I1}): that is what versions before September 2026 wrote."
            log_warn "If the tunnel does not come up on a cellular network, see ADVANCED.en.md, section \"The handshake never completes on cellular\"."
        fi
    fi

    # --i1 (issue #196): a pinned I1 is set even when the set was not
    # regenerated, i.e. on a reinstall with --i1 alone. The server config takes it
    # at step 6 (render_server_config); issued clients keep the old I1 and have to
    # be reissued.
    if [[ -n "${AWG_I1_PIN:-}" ]]; then
        if [[ "${CLI_I1_SET:-0}" -eq 1 && "$config_exists" -eq 1 && "${AWG_GEN_SWITCHED:-0}" -ne 1 && "${AWG_AUTO_FALLBACK:-0}" -ne 1 ]]; then
            _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "I1 will be replaced with the value from --i1. Existing clients keep the old I1 - reissue them after the install and re-import on the devices: sudo bash $MANAGE_SCRIPT_PATH regen"
        fi
        AWG_I1="$AWG_I1_PIN"
    fi

    # CPS (I1) toggle (issue #159): --no-cps drops the I1 parameter that makes the
    # desktop AmneziaVPN on macOS hang on connect (mobile and CLI clients handle
    # CPS fine). Only I1 is cleared, the rest of the obfuscation set (Jc/S1-S4/
    # H1-H4) is left intact. Explicit --preset/--jc/--jmin/--jmax without --no-cps
    # re-enable CPS (a fresh set includes I1). Otherwise keep the state from init.
    if [[ "${CLI_NO_CPS:-0}" -eq 1 ]]; then
        NO_CPS=1
    elif [[ "${CLI_I1_SET:-0}" -eq 1 || -n "${CLI_PRESET:-}" || -n "${CLI_JC:-}" || -n "${CLI_JMIN:-}" || -n "${CLI_JMAX:-}" ]]; then
        NO_CPS=0
    fi
    if [[ "${NO_CPS:-0}" -eq 1 ]]; then
        # On a generation change there are no clients yet, nobody to reissue.
        if [[ -n "${AWG_I1:-}" && "$config_exists" -eq 1 && "${AWG_GEN_SWITCHED:-0}" -ne 1 && "${AWG_AUTO_FALLBACK:-0}" -ne 1 ]]; then
            _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "WARNING: --no-cps drops the I1 (CPS) parameter. Existing client configs that still carry I1 will stop connecting - reissue them: sudo bash $MANAGE_SCRIPT_PATH regen"
        fi
        AWG_I1=''
        log "CPS (I1) disabled (--no-cps / persisted NO_CPS=1): the desktop AmneziaVPN on macOS does not support CPS."
    fi

    _awg_resolve_no_psk


    # --no-prebuilt: the flag turns it on, a persisted NO_PREBUILT=1 survives the
    # reboots (step 2 runs in another process). To undo, delete the line from init.
    # A safety flag: "true" or "yes" in the file would read as "no" under -eq 1, and
    # an unsigned package would go in silently. Only 0 or 1. The file's value is
    # checked BEFORE the flag: --no-prebuilt below would overwrite a broken line
    # with 1 and hide it.
    case "${NO_PREBUILT:-0}" in
        0|1) ;;
        *) die "NO_PREBUILT='$NO_PREBUILT' in $CONFIG_FILE is invalid (0 or 1 allowed)." ;;
    esac
    if [[ "${CLI_NO_PREBUILT:-0}" -eq 1 ]]; then
        NO_PREBUILT=1
    fi
    configure_client_ipv6_direct
    configure_clients_subdir
    # CLIENT_DNS is written to init in single quotes: a character outside the IP
    # address set would break the file. The shape is checked here too; awg_client_dns
    # does the full check at step 6.
    if [[ -n "${CLIENT_DNS:-}" ]]; then
        [[ "$CLIENT_DNS" =~ ^[0-9a-fA-F.:,\ ]+$ ]] \
            || die "CLIENT_DNS in $CONFIG_FILE contains characters that are not allowed ('$CLIENT_DNS'). Use IPs separated by commas or delete the line."
        _client_dns_shape_ok "$CLIENT_DNS" \
            || die "CLIENT_DNS in $CONFIG_FILE is invalid ('$CLIENT_DNS'): IP addresses separated by commas are needed, with no empty items."
    fi

    _awg_resolve_exit_ip


    # Save configuration
    _awg_save_init
    export AWG_PORT AWG_TUNNEL_SUBNET DISABLE_IPV6 ALLOWED_IPS_MODE ALLOWED_IPS AWG_ENDPOINT AWG_PROTOCOL
    log "Port: ${AWG_PORT}/udp"
    log "Subnet: ${AWG_TUNNEL_SUBNET}"
    log "IPv6 disable: $DISABLE_IPV6"
    log "AllowedIPs mode: $ALLOWED_IPS_MODE"
    log "Client isolation: $( [[ "${CLIENT_ISOLATION:-1}" -eq 1 ]] && echo enabled || echo disabled )"

    log "Server name: ${AWG_SERVER_NAME}"
    # Changing the routing mode is a client-config operation: new clients get
    # the new list, but for existing ones regen deliberately preserves
    # AllowedIPs (per-client modify customizations). Hint the explicit way to
    # apply the new mode to everyone (Issue #170).
    if [[ "$config_exists" -eq 1 ]] \
       && { [[ "$CLI_ROUTING_MODE" != "default" ]] \
            || [[ "$_cfg_allowed_ips_mode" != "$ALLOWED_IPS_MODE" ]]; }; then
        log_warn "Routing mode changed. Existing client configs keep their old AllowedIPs."
        _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "Apply the new mode to all clients: sudo bash $MANAGE_SCRIPT_PATH regen --reset-routes"
    fi
    # Isolation change - the same operation on client configs as a routing
    # mode change: new clients get the new list, existing ones only via
    # regen --reset-routes (issue #178).
    if [[ "$config_exists" -eq 1 \
          && "$_cfg_client_isolation" != "$CLIENT_ISOLATION" ]]; then
        log_warn "Client isolation mode changed. Existing client configs keep their old AllowedIPs."
        _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "Apply the new mode to all clients: sudo bash $MANAGE_SCRIPT_PATH regen --reset-routes"
    fi
    # Port change: step 6 skips clients that already exist, their Endpoint
    # keeps the old port and they silently stop connecting. Hint the explicit
    # reissue - mirrors the routing-mode change warning (#170).
    if [[ "$config_exists" -eq 1 && -n "$PREV_AWG_PORT" ]]; then
        log_warn "Port changed (${PREV_AWG_PORT} -> ${AWG_PORT}). Existing client configs keep the old port in Endpoint and will lose connectivity."
        _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "Reissue all clients: sudo bash $MANAGE_SCRIPT_PATH regen"
    fi
    # Server-name change (D#180): affects only the vpn:// URI; existing
    # .vpnuri files keep the old name until reissued.
    if [[ "$config_exists" -eq 1 && "$_cfg_server_name" != "$AWG_SERVER_NAME" ]]; then
        log_warn "Server name changed ('${_cfg_server_name}' -> '${AWG_SERVER_NAME}'). Existing vpn:// links keep the old name."
        _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "Reissue with the new name: sudo bash $MANAGE_SCRIPT_PATH regen"
    fi

    # Loading state
    if [[ -f "$STATE_FILE" ]]; then
        current_step=$(cat "$STATE_FILE")
        if ! [[ "$current_step" =~ ^[0-9]+$ ]]; then
            log_warn "$STATE_FILE corrupted."
            current_step=1
            update_state 1
        else
            log "Resuming from step $current_step."
        fi
    else
        current_step=1
        log "Starting from step 1."
        update_state 1
    fi

    # Stale state (an interrupted step 7 leaves setup_state=7/99) + CLI flags
    # affecting the firewall/configs: without the rollback the loop would skip
    # steps 4-6, the new values would live only in awgsetup_cfg.init while
    # awg0.conf, client configs and UFW rules silently kept the old ones
    # (Issue #175). Roll back to step 4: firewall (port) + config regen (step 6).
    if (( current_step > 4 )) && { [[ -n "$CLI_PORT" ]] || [[ -n "$CLI_SUBNET" ]] \
        || [[ -n "$CLI_SSH_PORT" ]] || [[ "$CLI_ROUTING_MODE" != "default" ]] \
        || [[ -n "$_cfg_allowed_ips_mode" && "$_cfg_allowed_ips_mode" != "$ALLOWED_IPS_MODE" ]] \
        || [[ -n "$CLI_ENDPOINT" ]] || [[ "${CLI_EXIT_IP_SET:-0}" -eq 1 ]] || [[ "$CLI_DISABLE_IPV6" != "default" ]] \
        || [[ "${CLI_ALLOW_IPV6_TUNNEL:-0}" -eq 1 ]] || [[ -n "${CLI_PRESET:-}" ]] \
        || [[ -n "${CLI_JC:-}" ]] || [[ -n "${CLI_JMIN:-}" ]] || [[ -n "${CLI_JMAX:-}" ]] \
        || [[ "${CLI_ISOLATION:-default}" != "default" ]] \
        || [[ "${CLI_NO_CPS:-0}" -eq 1 ]] || [[ "${CLI_I1_SET:-0}" -eq 1 ]] \
        || [[ "${CLI_CLIENT_IPV6_DIRECT:-0}" -eq 1 ]]; }; then
        log_warn "Unfinished install (step $current_step) + configuration CLI flags: rolling back to step 4 so the firewall and configs are regenerated with the new values."
        current_step=4
        update_state 4
    fi
    log "Step 0 completed."
}

# ==============================================================================
# STEP 1: System update, cleanup, and optimization
# ==============================================================================

step1_update_and_optimize() {
    update_state 1
    log "### STEP 1: System update, cleanup, and optimization ###"

    # First-boot dpkg-lock resilience: unattended-upgrades and apt-daily often
    # hold the lock for several minutes (issue #150 - apt full-upgrade used to
    # fail immediately). DPkg::Lock::Timeout makes apt wait for the lock to be
    # released instead of erroring out.
    mkdir -p /etc/apt/apt.conf.d
    printf 'DPkg::Lock::Timeout "300";\n' > /etc/apt/apt.conf.d/99-amneziawg-lock-timeout \
        || log_warn "Failed to write apt lock-timeout (issue #150 mitigation)."

    # Clean unnecessary components (BEFORE update to save bandwidth/time)
    if [[ "$NO_TWEAKS" -eq 1 ]]; then
        log "Skipping system cleanup (--no-tweaks)."
    elif [[ "$KEEP_PACKAGES" != "0" ]]; then
        # Not a strict zero means either an explicit refusal or an unknown decision (empty
        # or mangled value from a hand-edited config). Irreversible removal happens only on
        # recorded consent; everything else is treated as "leave it alone".
        log "Skipping the system cleanup: the packages are kept."
        [[ -z "$KEEP_PACKAGES" ]]             && log_warn "No consent for removing system packages is recorded - removing nothing."
    else
        cleanup_system
    fi


    log "Updating package lists..."
    apt_update_tolerant || die "apt update error."
    # Cache is fresh: install_packages below must not rerun apt update
    # (sources do not change in step 1).
    _APT_UPDATED=1

    log "Unlocking dpkg..."
    if ! apt-get check &>/dev/null; then
        log_warn "dpkg locked or corrupted, fixing..."
        DEBIAN_FRONTEND=noninteractive dpkg --configure -a --force-confdef --force-confold || log_warn "dpkg --configure -a."
    fi

    # The meta-packages that udev, initramfs-tools and the network stack hang
    # from may have been orphaned: the cleanup above does that, but they can
    # equally arrive orphaned with the image itself. So this block runs
    # UNCONDITIONALLY, --no-tweaks and --keep-packages included, when no cleanup
    # happened at all. Mark such packages manual again. The upgrade below can no
    # longer drop them (the command was changed over Issue #223: apt-get
    # upgrade has no such right), but the "no longer required" status stays a
    # trap for later: any subsequent apt operation is free to act on it. Ours
    # included - install_packages below calls apt install without --no-remove -
    # and so is any autoremove the user runs afterwards.
    # Manual rather than hold on purpose: a hold would block the upgrade, and
    # upgrading them is exactly what we want; manual only clears the status.
    # ⚠️ The marking guarantees nothing: apt may drop a manual package too while
    # resolving dependencies. The guarantee is the _verify_boot_critical check
    # before the reboot.
    #
    # This block sits AFTER the dpkg repair above, and that is not cosmetic: the
    # snapshot is built by asking dpkg. A locked database still answers fine, but
    # an unreachable or damaged one answers empty for everything at once, and the
    # protection would then switch itself off silently along with the
    # post-upgrade check, on exactly the machines where the defect bites. The
    # self-test below catches that case too.
    _dpkg_usable || die "dpkg does not answer, and without it there is no way to tell whether udev and initramfs-tools survive the upgrade (Issue #223). Run: dpkg --configure -a; apt-get check - then start the installer again."
    # Self-test of the predicate. _dpkg_usable only answers for dpkg, while the
    # predicate also leans on awk: a broken awk would return an empty status,
    # that is "absent" for everything at once, and the guard would switch itself
    # off in silence.
    _pkg_present dpkg || die "Could not determine package state (dpkg-query or awk do not behave as expected). Without it there is no way to make sure the upgrade will not take udev away (Issue #223)."
    local critical_before
    critical_before="$(_boot_critical_snapshot)"
    if [[ -n "$critical_before" ]]; then
        log "Protected from removal: $(printf '%s' "$critical_before" | tr '\n' ' ')"
        # udev is present on virtually every Ubuntu and Debian server. Its
        # absence means not "nothing to protect" but that the machine may
        # already be damaged, by an interrupted earlier run for instance.
        _pkg_installed_ok udev \
            || log_warn "udev is not installed or not configured. That is abnormal for Ubuntu and Debian: check dpkg-query -W udev, the server may fail to boot."
        # Unquoted on purpose: the list arrives as newline-separated names and
        # splitting it into arguments is exactly what is wanted here.
        apt-mark manual $critical_before >/dev/null 2>&1 \
            || log_warn "Failed to restore the manual mark on: $(printf '%s' "$critical_before" | tr '\n' ' ') - they stay flagged \"no longer required\", the check before the reboot will catch that."
    else
        log_warn "Not a single boot-critical package was found installed. That is unusual for Ubuntu and Debian; check: dpkg-query -W udev"
    fi
    log "Updating system..."
    # Deliberately upgrade --with-new-pkgs rather than full-upgrade. The
    # difference is not cosmetic: full-upgrade is by definition allowed to
    # REMOVE installed packages to resolve dependencies, and in Issue #223 it
    # used that right - it took udev away and the server stopped booting.
    # upgrade has no such right at all: a package that cannot be upgraded
    # without removing a neighbour is simply left at its current version.
    # --with-new-pkgs keeps the only reason full-upgrade was needed here: a new
    # kernel arrives as a package with a NEW name
    # (linux-image-6.8.0-NNN-generic), and a plain upgrade refuses to install
    # new names.
    # The trade is deliberate: a VPN server does not need systemd to be the
    # freshest, it needs the machine to boot. The pre-reboot verification below
    # stays as the second line of defence.
    # --force-confdef --force-confold (here, in dpkg --configure -a and in every
    # other apt call that installs or removes packages: a removal also makes
    # apt configure pending packages): DEBIAN_FRONTEND=noninteractive and -y do
    # not answer dpkg's question about a config file changed or deleted on the
    # server. With stdin open the upgrade waited for an answer forever, with
    # stdin closed dpkg failed and so did the retry (Issue #409). Now dpkg takes
    # the default answer, and without one keeps the current file, a deleted one
    # included.
    if ! DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade -y --with-new-pkgs; then
        local _lock_holder
        _lock_holder="$(fuser /var/lib/dpkg/lock-frontend 2>/dev/null | tr -s ' ' || true)"
        if [[ -n "$_lock_holder" ]]; then
            log_warn "dpkg-lock is held by:${_lock_holder} (usually first-boot unattended-upgrades)."
        fi
        log_warn "Update failed, fixing dpkg and retrying..."
        DEBIAN_FRONTEND=noninteractive dpkg --configure -a --force-confdef --force-confold || true
        DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade -y --with-new-pkgs || _die_upgrade_failed
    fi
    _warn_kept_back
    log "System updated."


    install_packages curl wget gpg sudo

    if [[ "$NO_TWEAKS" -eq 0 ]]; then
        # System optimization
        optimize_system
        # Sysctl configuration
        setup_advanced_sysctl
    else
        log "Skipping optimization and hardening (--no-tweaks)."
        setup_minimal_sysctl
    fi

    # Checked as the very last action of the step: nothing capable of
    # removing a package runs after this line.
    _verify_boot_critical "$critical_before"

    log "Step 1 completed successfully."
    request_reboot 2
}

# ==============================================================================
# ARM prebuilt support
# ==============================================================================

# _rpi_headers_pkg <uname -r>: the Raspberry Pi headers meta-package for the
# kernel flavour. The Raspberry Pi repository (bookworm; trixie has no v7l) carries only rpi-v6,
# rpi-v7 and rpi-v7l for armhf, and only rpi-v8 and rpi-2712 for arm64. The old
# choice "everything but a Pi 5 is v8" asked a 32-bit system for a package its
# repository does not have, so the flavour now comes from the kernel's own suffix.
# An unknown flavour keeps the old behaviour (2712 by substring, otherwise v8). A
# kernel not from the Raspberry Pi Foundation prints nothing.
_rpi_headers_pkg() {
    local kr="$1"
    [[ "$kr" == *+rpt* || "$kr" == *-rpi* ]] || return 0
    if [[ "$kr" =~ -rpi-(v6|v7|v7l|v8|2712)$ ]]; then
        echo "linux-headers-rpi-${BASH_REMATCH[1]}"
    elif [[ "$kr" == *2712* ]]; then
        echo "linux-headers-rpi-2712"
    else
        echo "linux-headers-rpi-v8"
    fi
}

# Prebuilt module packages (amneziawg-kmod-*) that carry a module for the
# RUNNING kernel, space-separated. A package left from an earlier kernel does
# not get in the way of a DKMS build for the new one and is not listed. A
# package whose file list cannot be read counts as in the way: "could not
# check" is not "does not conflict". Returns 2 when dpkg did not answer the
# question about the packages at all (no answer).
_awg_prebuilt_for_running_kernel() {
    local k p files out="" list
    k="$(uname -r)"
    list=$(_awg_installed_kmod_pkgs) || return 2
    for p in $list; do
        if ! files=$(dpkg -L "$p" 2>/dev/null) || grep -qF -- "/lib/modules/${k}/" <<<"$files"; then
            out+="${out:+ }$p"
        fi
    done
    printf '%s' "$out"
}

# Prebuilt module packages (amneziawg-kmod-*) for any kernel, except removed
# ones (unfinished ones count), space-separated. Returns 0 with the answer
# (empty when there are none); 2 when dpkg could not be asked: "could not" must
# not read as "found none" (same as _awg_kmod_prebuilt_present).
_awg_installed_kmod_pkgs() {
    local q e
    if ! q=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'amneziawg-kmod-*' 2>/dev/null); then
        e=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'amneziawg-kmod-*' 2>&1 >/dev/null || true)
        [[ "$e" == *"no packages found matching"* ]] && return 0
        return 2
    fi
    awk '$NF != "not-installed" && $NF != "config-files" {print $1}' <<<"$q" | paste -sd' ' - || return 2
}

# Before a step 2 stop on ARM with a prebuilt package already installed, put the
# hold back: on kernels 6.7+ step 2 removes it and sets it again only after the
# prebuilt package is installed. Without the hold, installing amneziawg packages
# by hand before the next run (amneziawg pulls amneziawg-dkms through Depends,
# amneziawg-tools through Recommends) could install amneziawg-dkms, and a second
# module would land next to the prebuilt one.
_awg_rehold_for_prebuilt() {
    local out
    out=$(apt-mark hold amneziawg-dkms amneziawg 2>&1) || true
    if ! _awg_pkg_held amneziawg-dkms; then
        _awg_hold_refusal_log "$out"
        _AWG_TODO=1 log_warn "Could not put amneziawg-dkms back on hold. Put it back by hand: sudo apt-mark hold amneziawg-dkms amneziawg. Until then, do not install amneziawg packages by hand: a second module could land next to the prebuilt one."
    fi
}

# _try_install_prebuilt_arm — download and install a prebuilt amneziawg .deb
# for the current ARM kernel from the arm-packages GitHub release.
#
# Returns 0 if a matching prebuilt was installed successfully.
# Returns 1 if no match was found or installation failed (caller falls back to DKMS).
#
# Prebuilt packages are built by .github/workflows/arm-build.yml and published
# to the arm-packages release tag. The filename encodes both the target ID and
# the exact kernel version: amneziawg-kmod-<target-id>_<kernel-version>_<arch>.deb
#
# Kernel version matching is exact — the module vermagic must match uname -r.
# DKMS is the preferred path for kernels that haven't been pre-built yet.
_try_install_prebuilt_arm() {
    local kernel arch target_id asset_name asset_url tmpfile tmpsha expected_sha actual_sha
    kernel="$(uname -r)"
    arch="$(dpkg --print-architecture)"

    # Map kernel string to a build target ID. Raspberry Pi OS is built per
    # release: trixie (13) has its own targets, anything else keeps bookworm.
    if [[ "$kernel" == *+rpt-rpi-2712* && "${OS_VERSION:-}" == "13" ]]; then
        target_id="rpi5-trixie-arm64"
    elif [[ "$kernel" == *+rpt-rpi-2712* ]]; then
        target_id="rpi5-bookworm-arm64"
    elif [[ "$kernel" == *+rpt* && "$arch" == "arm64" && "${OS_VERSION:-}" == "13" ]]; then
        target_id="rpi-trixie-arm64"
    elif [[ "$kernel" == *+rpt* && "$arch" == "arm64" ]]; then
        target_id="rpi-bookworm-arm64"
    elif [[ "$kernel" == *+rpt* && "$arch" == "armhf" && "${OS_VERSION:-}" == "13" ]]; then
        target_id="rpi-trixie-armhf"
    elif [[ "$kernel" == *+rpt* && "$arch" == "armhf" ]]; then
        target_id="rpi-bookworm-armhf"
    elif [[ "$kernel" == *-generic* && "${OS_VERSION:-}" == "24.04" ]]; then
        target_id="ubuntu-2404-arm64"
    elif [[ "$kernel" == *-arm64* && "${OS_ID:-}" == "debian" && "${OS_VERSION:-}" == "13" ]]; then
        target_id="debian-trixie-arm64"
    elif [[ "$kernel" == *-arm64* && "${OS_ID:-}" == "debian" ]]; then
        target_id="debian-bookworm-arm64"
    else
        log "No prebuilt target for kernel $kernel ($arch)"
        return 1
    fi

    # Asset filename encodes the exact kernel version
    asset_name="amneziawg-kmod-${target_id}_${kernel}_${arch}.deb"
    asset_url="https://github.com/bivlked/amneziawg-installer/releases/download/arm-packages/${asset_name}"

    log "Trying prebuilt: $asset_name"
    tmpfile="$(mktemp /tmp/amneziawg-prebuilt-XXXXXX.deb)"
    tmpsha="$(mktemp /tmp/amneziawg-prebuilt-XXXXXX.deb.sha256)"

    # Download SHA256 checksum first
    if ! curl -fsSL --retry 2 --connect-timeout 10 --max-time 60 \
            -o "$tmpsha" "${asset_url}.sha256" 2>/dev/null; then
        log "Prebuilt not available for $kernel — using DKMS"
        rm -f "$tmpfile" "$tmpsha"
        return 1
    fi

    if curl -fsSL --retry 2 --connect-timeout 10 --max-time 60 \
            -o "$tmpfile" "$asset_url" 2>/dev/null; then
        # Verify integrity before installing a kernel module
        expected_sha="$(cat "$tmpsha")"
        actual_sha="$(sha256sum "$tmpfile" | awk '{print $1}')"
        rm -f "$tmpsha"
        if [[ "$expected_sha" != "$actual_sha" ]]; then
            log_warn "Prebuilt SHA256 mismatch — discarding download"
            rm -f "$tmpfile"
            return 1
        fi

        log "Downloaded prebuilt (SHA256 OK), installing..."
        if dpkg -i "$tmpfile" 2>/dev/null; then
            rm -f "$tmpfile"
            log "Prebuilt installed: $asset_name"
            return 0
        else
            log_warn "Prebuilt install failed (vermagic mismatch or corrupt package)"
            rm -f "$tmpfile"
            return 1
        fi
    else
        log "Prebuilt not available for $kernel — using DKMS"
        rm -f "$tmpfile" "$tmpsha"
        return 1
    fi
}

# _awg_module_src_version <version.h> : prints the WIREGUARD_VERSION of a module
# source (vendor format X.Y.Z with an optional date and suffix); 1 with empty
# output when there is no file, no define or an odd value.
_awg_module_src_version() {
    local line v="" re='^[[:space:]]*#[[:space:]]*define[[:space:]]+WIREGUARD_VERSION[[:space:]]+"([^"]*)"'
    [[ -r "$1" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ $re ]]; then
            v="${BASH_REMATCH[1]}"; break
        fi
    done < "$1"
    [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-.+~][0-9A-Za-z.+~-]{0,32})?$ ]] || return 1
    printf '%s\n' "$v"
}

# _awg_pin_drop_stale <source dir> <wanted version> <dkms version> : every line of
# the vendor module lays out into the same /usr/src/amneziawg-1.0.0, so a server
# built from another tag (the 2.0 one before v6.3.5) would keep its module on a
# rerun: DKMS reports it as already built for this kernel. A source of another
# version (or one whose version cannot be read), and a DKMS registration left
# without its source, are therefore removed before the new source is laid out.
# Returns 0 when there was nothing to do, 2 when an old build was removed (its
# version is left in _AWG_PIN_DROPPED for the error text of the caller), 1 when
# the old build stays registered in DKMS or the source could not be removed.
_awg_pin_drop_stale() {
    local dir="$1" pin_ver="$2" dver="$3" src_ver="" tree="/var/lib/dkms/amneziawg/$3"
    if [[ -e "$dir" ]]; then
        src_ver=$(_awg_module_src_version "$dir/version.h") || src_ver=""
        [[ "$src_ver" == "$pin_ver" ]] && return 0
        log "The module source in $dir is version ${src_ver:-unknown}, the pinned one is $pin_ver: removing the old build first."
    else
        [[ -z "$(dkms status -m amneziawg -v "$dver" 2>/dev/null)" && ! -e "$tree" ]] && return 0
        log "An amneziawg $dver build is registered in DKMS without its source in $dir: removing it first."
    fi
    # dkms remove also fails when nothing is registered, so the outcome is judged
    # by dkms status. A build still registered stops here, before the source is
    # touched: with the new version.h in place the next run would skip this
    # cleanup, DKMS would report the old build as built, and the old module would
    # be installed again.
    _AWG_PIN_DROPPED="${src_ver:-unknown}"
    dkms remove -m amneziawg -v "$dver" --all >/dev/null 2>&1 || true
    # Without its source dkms can neither list nor remove a registration (it needs
    # dkms.conf, checked with dkms 3.0.10): the leftover tree of that version and
    # the links to it are removed directly.
    if [[ ! -e "$dir/dkms.conf" && -e "$tree" ]]; then
        rm -rf "$tree"
        find "${tree%/*}" -maxdepth 1 -xtype l -delete 2>/dev/null || true
    fi
    if [[ -n "$(dkms status -m amneziawg -v "$dver" 2>/dev/null)" || -e "$tree" ]]; then
        # A partial remove can take the build of the running kernel and keep
        # another one: the mark stays unless the module for this kernel is still there.
        modinfo -k "$(uname -r)" -F version amneziawg >/dev/null 2>&1 && _AWG_PIN_DROPPED=""
        log_error "dkms remove -m amneziawg -v $dver --all did not unregister the old build: dkms status or /var/lib/dkms still has it."
        log_error "Remove it by hand (dkms status amneziawg; dkms remove -m amneziawg -v $dver --all) and run the installer again."
        return 1
    fi
    if ! rm -rf "$dir" || [[ -e "$dir" ]]; then
        log_error "Could not remove the old module source $dir."
        return 1
    fi
    return 2
}

# _awg_pin_trial_build <source dir> <scratch dir> <kernel> : builds a copy of the
# pinned source against the headers of the kernel, before the installed module is
# touched. On a server that already runs an older build, _awg_pin_drop_stale
# removes it, so a source that does not build for this kernel would otherwise
# leave the server with no module after the next reboot. The copy keeps build
# products out of the source that dkms-install lays out. 0 builds, 1 does not.
_awg_pin_trial_build() {
    local log_file="/var/log/amneziawg-pin-trial-build.log"
    rm -rf "$2"
    if ! cp -a "$1" "$2"; then
        log_error "Could not copy the pinned source for a test build ($2)."
        return 1
    fi
    log "Test build of the pinned module for kernel $3 before anything installed is changed..."
    if ! make -C "$2" KERNELDIR="/lib/modules/$3/build" module >"$log_file" 2>&1; then
        log_error "The pinned module does not build for kernel $3; nothing installed was changed. Details: $log_file"
        rm -rf "$2"
        return 1
    fi
    rm -rf "$2"
    return 0
}

# _awg_pin_check_built <kernel> <wanted version> : the amneziawg module that
# modprobe will take for this kernel reports the pinned version. Catches a module
# left over from an earlier build that DKMS did not replace. 0 yes, 1 no (logged).
_awg_pin_check_built() {
    local built_ver
    built_ver=$(modinfo -k "$1" -F version amneziawg 2>/dev/null | head -n 1) || built_ver=""
    built_ver="${built_ver//[[:space:]]/}"
    [[ "$built_ver" == "$2" ]] && return 0
    log_error "The amneziawg module for kernel $1 reports version '${built_ver:-none}', expected $2 from the pinned source."
    log_error "Check: dkms status amneziawg; find /lib/modules/$1 -name 'amneziawg.ko*'"
    return 1
}

# H0 (31 jul 2026): on kernels < 6.7 the PPA module is not used (why exactly - see
# _kernel_supports_awg3). We build the module from the pinned vendor tag via DKMS
# (since 19 nov 2026 the 3.1 tag with the #233 fix; the profile stays 2.0):
#   1. git clone the pinned tag --depth=1;
#   2. VERIFY the commit against AWG2_PIN_COMMIT (integrity: an immutable commit is
#      more robust than the GitHub auto-tarball SHA, which changes on recompression);
#   3. a test build of a copy for the running kernel (_awg_pin_trial_build): nothing
#      installed is touched before the new source is known to build;
#   4. drop a source of another version left by an earlier build (_awg_pin_drop_stale);
#   5. the upstream `make dkms-install` mechanism (lays it into /usr/src/amneziawg-1.0.0);
#   6. dkms add/build/install for the current kernel, then check the version the
#      built module reports (_awg_pin_check_built);
#   7. a modprobe check (built != loadable: Secure Boot may block it), unless an
#      older module is still loaded: then the new one loads after the reboot.
# The source dkms.conf carries AUTOINSTALL=yes, so our amneziawg-ensure-module helper
# (apt hook + systemd) rebuilds the pinned module on a kernel upgrade by itself - no
# separate maintenance code is needed. Returns: 0 success, 1 failure (logged to ERROR).
_install_pinned_awg2_module() {
    local repo="https://github.com/amnezia-vpn/amneziawg-linux-kernel-module.git"
    local kver work got_commit want_ver
    # dkms_ver is the WIREGUARD_VERSION of the upstream Makefile, the same 1.0.0 on
    # every line: it names /usr/src/amneziawg-<ver> and the DKMS version. The module
    # version itself (want_ver) comes from src/version.h.
    local dkms_ver="1.0.0"
    kver="$(uname -r)"

    if ! command -v git >/dev/null 2>&1; then
        log_error "git is not installed - cannot fetch the pinned module source."
        return 1
    fi

    work="$(mktemp -d /tmp/awg2-pin-XXXXXX)" || { log_error "mktemp -d failed."; return 1; }

    log "Cloning the pinned AmneziaWG module source ($AWG2_PIN_TAG)..."
    # GIT_TERMINAL_PROMPT=0: a public repository needs no password, and a login
    # prompt on /dev/tty on a server nobody watches hangs the install (D#255).
    # GIT_ASKPASS=/bin/true closes an external prompt program too (GIT_ASKPASS,
    # core.askPass): any prompt gets an empty answer at once. The git output is
    # kept: git names the cause of the failure itself.
    local _gout _gl _grc=0
    _gout="$(GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/true git clone --depth=1 --branch "$AWG2_PIN_TAG" "$repo" "$work/src" 2>&1 </dev/null)" || _grc=$?
    if [[ "$_grc" -ne 0 ]]; then
        log_error "Failed to clone $repo (tag $AWG2_PIN_TAG), git exited with ${_grc}. git said:"
        [[ -n "${_gout//[[:space:]]/}" ]] || log_error "  git: no output"
        while IFS= read -r _gl; do
            [[ -n "$_gl" ]] && log_error "  git: $_gl"
        done < <(printf '%s\n' "$_gout" | tail -n 10)
        log_error "Check access to github.com."
        rm -rf "$work"; return 1
    fi

    got_commit="$(git -C "$work/src" rev-parse HEAD 2>/dev/null || echo "")"
    if [[ "$got_commit" != "$AWG2_PIN_COMMIT" ]]; then
        log_error "Pin check failed: tag $AWG2_PIN_TAG -> commit '${got_commit:-<empty>}',"
        log_error "expected $AWG2_PIN_COMMIT. Refusing (the tag may have been moved/tampered with)."
        rm -rf "$work"; return 1
    fi
    log "Pinned commit confirmed: $got_commit"

    if ! want_ver=$(_awg_module_src_version "$work/src/src/version.h"); then
        log_error "The pinned source has no readable WIREGUARD_VERSION in src/version.h."
        rm -rf "$work"; return 1
    fi
    if ! _awg_pin_trial_build "$work/src/src" "$work/trial" "$kver"; then
        rm -rf "$work"; return 1
    fi
    local _drop_rc=0
    _awg_pin_drop_stale "/usr/src/amneziawg-${dkms_ver}" "$want_ver" "$dkms_ver" || _drop_rc=$?
    if [[ "$_drop_rc" -eq 1 ]]; then
        rm -rf "$work"; return 1
    fi

    # Lay out the DKMS source via the upstream mechanism (the Makefile is in src/).
    # Save make output to a log: otherwise the real cause of a failure (environment /
    # coreutils) is invisible - unlike the dkms build path, no make.log is created here.
    local _mklog="/var/log/amneziawg-pin-dkms-install.log"
    if ! make -C "$work/src/src" dkms-install PREFIX=/usr >"$_mklog" 2>&1; then
        log_error "make dkms-install failed. Details: $_mklog"
        rm -rf "$work"; return 1
    fi
    rm -rf "$work"

    if [[ ! -f "/usr/src/amneziawg-${dkms_ver}/dkms.conf" ]]; then
        log_error "/usr/src/amneziawg-${dkms_ver}/dkms.conf did not appear after dkms-install."
        return 1
    fi

    # add on a re-run says "already added" and fails, so its result is judged by
    # dkms status: the source has to be registered after it, whatever add said.
    local _addout _al
    _addout=$(dkms add -m amneziawg -v "$dkms_ver" 2>&1) || true
    if [[ -z "$(dkms status -m amneziawg -v "$dkms_ver" 2>/dev/null)" ]]; then
        log_error "dkms add did not register the module source /usr/src/amneziawg-${dkms_ver}. dkms said:"
        while IFS= read -r _al; do
            [[ -n "$_al" ]] && log_error "  dkms: $_al"
        done < <(printf '%s\n' "$_addout" | tail -n 10)
        return 1
    fi
    # Idempotency (the installer is a resumable state machine): dkms build errors
    # with "already built" for a kernel already done -> build ONLY if there is no
    # build for this kernel yet. install --force below is idempotent by itself.
    if dkms status -m amneziawg -v "$dkms_ver" -k "$kver" 2>/dev/null | grep -qE ': (built|installed)'; then
        log "The pinned module $want_ver is already built for kernel $kver - skipping dkms build."
    else
        log "Building the pinned module $want_ver via DKMS (kernel $kver)..."
        if ! dkms build -m amneziawg -v "$dkms_ver" -k "$kver" >/dev/null 2>&1; then
            log_error "DKMS build of the pinned module failed. See /var/lib/dkms/amneziawg/${dkms_ver}/${kver}/*/log/make.log"
            return 1
        fi
    fi
    if ! dkms install -m amneziawg -v "$dkms_ver" -k "$kver" --force >/dev/null 2>&1; then
        log_error "DKMS install of the pinned module failed."
        return 1
    fi
    _awg_pin_check_built "$kver" "$want_ver" || return 1

    # A module that is already loaded is not replaced by modprobe: on a rerun over a
    # working server the old one stays in the kernel until the reboot that step 2
    # asks for, and step 3 checks the new one after it.
    local _loaded=""
    [[ -r /sys/module/amneziawg/version ]] && IFS= read -r _loaded < /sys/module/amneziawg/version
    _loaded="${_loaded//[[:space:]]/}"
    if [[ -n "$_loaded" && "$_loaded" != "$want_ver" ]]; then
        log "The pinned AmneziaWG module $want_ver is built and installed (DKMS $dkms_ver, kernel $kver, profile 2.0); the kernel runs $_loaded until the reboot."
        return 0
    fi

    # Built != loadable: with Secure Boot enabled an unsigned module will not load.
    if ! modprobe amneziawg 2>/dev/null; then
        log_error "The module was built but modprobe amneziawg did not load it."
        log_error "The likely cause is Secure Boot: an unsigned DKMS module is blocked."
        log_error "Disable Secure Boot in the VPS BIOS/UEFI or enroll a MOK key."
        return 1
    fi
    log "The pinned AmneziaWG module $want_ver is built and loaded (DKMS $dkms_ver, kernel $kver, profile 2.0)."
    return 0
}

# ==============================================================================
# Amnezia PPA key
# ==============================================================================

# The public key that signs the indexes of ppa.launchpadcontent.net/amnezia/ppa.
# Embedded in the installer: it used to be downloaded from keyserver.ubuntu.com,
# and a server that could not reach that host failed step 2 even with the PPA
# up (D#292). RSA 4096, no expiry. The fingerprint was checked against the
# signing_key_fingerprint field of the PPA page on Launchpad and against the
# signatures of the live PPA indexes. If Amnezia changes the key, a new
# installer release is needed (as it already was because of the pin).
_amnezia_ppa_key_armored() {
    cat <<'PPAKEY'
-----BEGIN PGP PUBLIC KEY BLOCK-----

xsFNBGV0UhsBEAC33rMndHSN/k+u7gcZbh9/FjgYfGltQAtVe2QDxzn7UV+k/ChX
OrYRw6Izw/DrhaapkNCThK2jwJE64e0NjboLH7UrrmSJLXMfOlDFbyGJVRA+1sTB
lo7kKHY0xiZ1CHDzjKNV3czbesu80A9nuTZYyWHEn9ax6wsqKG3N8SvzQkUrIOVD
2wZjh0p273CCEGkBnax1ghAV3MF8OrsPU6FRJ+ZakzKbu54g68xoV+2813YECme0
JKsWfUUe/1uEJOXCvuACURSxnYr0sihJd8QI/jHSGlfeq72e5MflFEOrnu5xaDSJ
r2W5lvUetG7EGSxtNKd7Jm/KhUV04g7arA0qydRjRToW3QqyzG7VB2nXKz3AOBYN
earWAuBcTkfPvRVchxbjiYonKZA5tIlVrpawMZsdxKvYwl6LVnpBcccFWPhpudfy
4TpCqCxRoAanOCvSirI3/y7TcZMBw643SaxXi1ifGeg6eyMzrLtP3CeonKBHGzrt
1eeKGtEw/PFN4RmwpBePxi+uj0CoTD6zjCQa3c8EeB4Qz7tt6PnpibxdtZE8sBdd
51wSA/fPGi2tFph8IVAsws7oxcQxZYl8CyncKDLcoR4dxVHYdFEDDf1GjRjoQ3Ai
nD7fxD5qYzExe50DBVpuUbWcAiGICNxfvzQtUSRRtMoSHDcvzsy03KC6VwARAQAB
zR5MYXVuY2hwYWQgUFBBIGZvciBJdXJpaSBFZ29yb3bCwY4EEwEKADgWIQR1yd1y
x5mHDjEFQuJBZvLCVykIKAUCZXRSGwIbAwULCQgHAgYVCgkICwIEFgIDAQIeAQIX
gAAKCRBBZvLCVykIKBu5D/9akmHCHlUqm2RTTBeTMbLNGc0l6YugpPaCM6vz0O9k
BFP5PfRaNSRzyF7wHFHNY3JUHcor28my1fD8AE4+C3PwXz8tVYLh57UUsp4wjqHY
+MTl/1ngDViPGD3PRjB8ZlO+19yerfplZv1Jaw7FZZv2BZOAXb+ddqUG4EmlzOnC
EhcSDdFrzEBB3RGthjIb3QkKWKGbELDiMfogmsO9BE139Raiw23blagDrbnWsG4j
ReZeu3atjG6AW8eL7m+i7bKKshD2CYVMznI5cYGLMKo9w7sb33uylPj1Vx9O7joP
2GFf2rTpCY8wgzk7i1RqsipJ80u1/DY91Xdizv3f2BBe6UY7qHKoK00O11J0y8yU
is2Asycy33Wy51pf6rCFUBLQu+c1fEypHF6jqANmQwaH7pPBliy4gGWvrVggzV4m
xv7SnRiMi4PFyVwjKWm8dmuMxi/B9s++VG/ed+5aYgJYL58MohG3MUI/L58eitSC
DDcQ1iAnBmawnGMKPqzMgRFB3OU3wDwfh7LNVvQqWpQ4q7pr4Cq1CvZvGoggXWDo
1/vylPsRmiiuNetfsoVYmrkgtj1om07m5Xp1v4SyXJH11c3dc/xfMmn/4RlMWIpq
86IsOjpr3avsw3FVUNCgD5Wf5+rHG+7gNmM6Cm/F8MDfAnnRmsw4h6hgvcJNQT5D
ig==
=OY2W
-----END PGP PUBLIC KEY BLOCK-----
PPAKEY
}

# Puts the PPA key into keyring $1. Atomic: a temp file next to the target,
# a fingerprint check, then mv - a half-written or foreign key never lands
# on the target path.
install_amnezia_ppa_keyring() {
    local keyring_file="$1" kf_tmp keys n_keys got_fpr gpg_err
    # Checked against the FULL 40-character fingerprint and for exactly one
    # key. The key is embedded, but the check stays: it catches a damaged,
    # swapped or appended block in an edit. apt would trust an extra key in
    # the keyring for the PPA, so a matching first fingerprint is not enough.
    local ppa_key_fpr="75C9DD72C799870E310542E24166F2C257290828"
    kf_tmp=$(mktemp -p "$(dirname "$keyring_file")" ".amnezia-ppa.gpg.tmp.XXXXXX") \
        || die "Failed to create temp file for GPG key."
    # --batch --no-tty --yes: gpg must not open /dev/tty (non-interactive
    # SSH, cloud-init, Ansible, etc.) and must not abort with "File exists"
    # when overwriting the mktemp-created tmp file. Without --yes gpg in
    # batch mode refuses to write into the pre-existing empty tmp file.
    if ! _amnezia_ppa_key_armored | gpg --batch --no-tty --yes --dearmor -o "$kf_tmp"; then
        rm -f "$kf_tmp" 2>/dev/null
        die "Amnezia PPA GPG key import error."
    fi
    # gpg's stderr is captured: on a fresh server gpg reports the keybox and
    # trustdb it creates, which a newcomer would take for an error. On a
    # refusal the gpg text goes into the die message, and so into the log.
    if ! gpg_err=$(gpg --batch --no-tty --show-keys --with-colons "$kf_tmp" 2>&1 >"${kf_tmp}.keys"); then
        rm -f "$kf_tmp" "${kf_tmp}.keys" 2>/dev/null
        die "gpg could not read the embedded Amnezia PPA key: ${gpg_err:0:500}. Check that the gpg package is installed and works."
    fi
    keys=$(<"${kf_tmp}.keys")
    rm -f "${kf_tmp}.keys" 2>/dev/null
    n_keys=$(grep -c '^pub:' <<< "$keys")
    got_fpr=$(awk -F: '/^fpr:/{print $10; exit}' <<< "$keys")
    if [[ "$n_keys" != 1 || "$got_fpr" != "$ppa_key_fpr" ]]; then
        rm -f "$kf_tmp" 2>/dev/null
        die "Amnezia PPA GPG key failed the fingerprint check: expected exactly one key ${ppa_key_fpr}, got ${n_keys:-0} key(s), first: '${got_fpr:-<none>}'. The installer file is damaged or modified: download it again from the release page and check its signature."
    fi
    chmod 644 "$kf_tmp" || { rm -f "$kf_tmp" 2>/dev/null; die "chmod GPG key error."; }
    mv -f "$kf_tmp" "$keyring_file" \
        || { rm -f "$kf_tmp" 2>/dev/null; die "Failed to move GPG key to target path."; }
}

# ==============================================================================
# STEP 2: Installing AmneziaWG and dependencies
# ==============================================================================

# PPA probe for Ubuntu outside noble, jammy and focal: which suite to use. The
# answer goes to _PPA_SUITE, not stdout, because log prints to stdout.
# 2xx - the PPA has a build for this release, the suite stays.
# 5xx - the PPA answered but is broken: a Launchpad outage, not missing
# packages (I#68, 23 Nov 2026: 503 on PPA requests). Switching to noble then
# would install a build for another Ubuntu release, so the suite stays, and an
# unreachable PPA shows up in the package list update below.
# 404 and anything else, including no answer (000) - noble is used: DKMS
# builds the module against the running kernel
# (amneziawg-linux-kernel-module#118). No answer also happens where apt goes
# through its own proxy and the probe does not; on a release the PPA does not
# publish, a kept suite would then fail the install with a false advice to wait.
_ppa_probe_suite() {
    local codename="$1" code
    _PPA_SUITE="$codename"
    log "Checking Amnezia PPA availability for Ubuntu '${codename}'..."
    code=$(curl -sI -o /dev/null -w '%{http_code}' --max-time 15 --retry 2 --retry-delay 5 \
        "https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu/dists/${codename}/Release" 2>/dev/null) || true
    case "$code" in
        2??)
            log "Amnezia PPA is available for '${codename}'."
            ;;
        5??)
            log_warn "Amnezia PPA answered the check for '${codename}' with code ${code}: a Launchpad outage, not missing packages. Keeping '${codename}'; if the PPA is down, the package list update below will show it."
            ;;
        *)
            if [[ "$code" == 404 ]]; then
                log_warn "Amnezia PPA does not publish packages for Ubuntu '${codename}' (HTTP 404)."
            else
                log_warn "Amnezia PPA did not answer the check for '${codename}' (code ${code:-none}), assuming there is no build for this release."
            fi
            log_warn "Falling back to 'noble': DKMS will build the module against the running kernel."
            log_warn "Context: https://github.com/amnezia-vpn/amneziawg-linux-kernel-module/issues/118"
            _PPA_SUITE="noble"
            ;;
    esac
}

step2_install_amnezia() {
    update_state 2

    # Guard: make sure the user actually rebooted before step 2.
    # If boot_id matches the one saved in request_reboot 2 — the reboot
    # did not happen (e.g. user re-ran the script by mistake). The step 1
    # upgrade may have staged a new kernel on disk, but the running
    # kernel is still the old one → DKMS would build the module against
    # the old kernel and modprobe would fail after the next reboot.
    local boot_id_file="$AWG_DIR/.boot_id_before_step2"
    if [[ -f "$boot_id_file" ]] && [[ -r /proc/sys/kernel/random/boot_id ]]; then
        local saved_boot_id current_boot_id
        saved_boot_id=$(< "$boot_id_file")
        current_boot_id=$(< /proc/sys/kernel/random/boot_id)
        if [[ -n "$saved_boot_id" ]] && [[ "$saved_boot_id" == "$current_boot_id" ]]; then
            die "Reboot expected before step 2 (kernel upgrade is only activated after reboot). Run: sudo reboot — then re-run the script."
        fi
        log "Reboot confirmed (boot_id changed) — continuing with step 2"
        rm -f "$boot_id_file" 2>/dev/null || true
    fi

    log "### STEP 2: Installing AmneziaWG and dependencies ###"
    _APT_UPDATED=0  # Reset: new sources will be added in this step

    # --ppa-amnezia-tolerant is REQUIRED already here: if a PPA file with a
    # broken suite is left on disk (404 Release; e.g. questing from an older
    # version or after an in-place upgrade), a strict update died BEFORE the
    # repair blocks below ever ran, so the repair never fired (live repro on
    # Debian 12, v5.16.0 cycle). Base repository errors remain fail-closed;
    # PPA errors are handled by the repair + post-PPA update +
    # apt_wait_for_ppa_package below.
    apt_update_tolerant --ppa-amnezia-tolerant || die "apt update error."

    # PPA Amnezia (without software-properties-common)
    log "Adding Amnezia PPA..."

    # Determine codename for PPA
    # On Debian, map to nearest Ubuntu codename since PPA is Launchpad (Ubuntu)
    # Debian 12 (bookworm) → focal, Debian 13 (trixie) → noble
    local codename ppa_codename
    codename="${OS_CODENAME:-$(lsb_release -sc 2>/dev/null || echo "noble")}"
    case "${OS_ID:-ubuntu}" in
        debian)
            case "$codename" in
                bookworm) ppa_codename="focal" ;;
                trixie)   ppa_codename="noble" ;;
                *)        ppa_codename="noble" ;;
            esac
            log "Debian ($codename) → PPA codename: $ppa_codename"
            ;;
        *)
            ppa_codename="$codename"
            # For Ubuntu non-LTS (questing/plucky/oracular/...) Amnezia PPA does
            # not publish packages — dists/<codename>/Release returns 404.
            # Pre-check via HEAD and fall back to noble (LTS): the noble build
            # gets DKMS-compiled against the running kernel.
            # Upstream: amnezia-vpn/amneziawg-linux-kernel-module#118
            case "$ppa_codename" in
                noble|jammy|focal)
                    # Known LTS — skip pre-check (PPA is reliably published)
                    ;;
                *)
                    _ppa_probe_suite "$ppa_codename"
                    ppa_codename="$_PPA_SUITE"
                    ;;
            esac
            ;;
    esac

    local keyring_dir="/etc/apt/keyrings"
    local keyring_file="${keyring_dir}/amnezia-ppa.gpg"
    local ppa_sources="/etc/apt/sources.list.d/amnezia-ppa.sources"
    local ppa_list="/etc/apt/sources.list.d/amnezia-ppa.list"
    # Check for legacy files (from add-apt-repository of previous versions)
    local legacy_list="/etc/apt/sources.list.d/amnezia-ubuntu-ppa-${codename}.list"
    local legacy_sources="/etc/apt/sources.list.d/amnezia-ubuntu-ppa-${codename}.sources"
    # Re-run on a server where a previous run (≤ v5.12.1) wrote a broken
    # .sources file with Suites=questing/plucky/etc.: if the existing suite
    # doesn't match the target ppa_codename, remove the file so it gets
    # recreated below with the correct suite. Same check for legacy
    # .sources (add-apt-repository format).
    # If the file exists but `Suites:` can't be parsed — treat as corrupt
    # and recreate, otherwise the broken file would slip through as
    # "PPA already added".
    local existing_suite=""
    if [[ -f "$ppa_sources" ]]; then
        existing_suite=$(awk '/^Suites:/{print $2; exit}' "$ppa_sources" 2>/dev/null)
    fi
    if [[ -f "$ppa_sources" && ( -z "$existing_suite" || "$existing_suite" != "$ppa_codename" ) ]]; then
        if [[ -z "$existing_suite" ]]; then
            log_warn "$ppa_sources exists but no Suites: line found — recreating."
        else
            log_warn "Existing PPA suite='${existing_suite}', target='${ppa_codename}' — recreating $ppa_sources."
        fi
        rm -f "$ppa_sources" "$ppa_list"
    fi
    local legacy_suite=""
    if [[ -f "$legacy_sources" ]]; then
        legacy_suite=$(awk '/^Suites:/{print $2; exit}' "$legacy_sources" 2>/dev/null)
    fi
    if [[ -f "$legacy_sources" && ( -z "$legacy_suite" || "$legacy_suite" != "$ppa_codename" ) ]]; then
        log_warn "Legacy PPA $legacy_sources (suite='${legacy_suite:-<empty>}') does not match target '${ppa_codename}' — removing."
        rm -f "$legacy_sources" "$legacy_list"
    fi
    # Same repair for the traditional .list (Debian 12): the suite is the token
    # after the URL in a 'deb [opts] URL <suite> main' line. Without this check
    # a file with an old/foreign suite (e.g. after an in-place upgrade
    # bookworm->trixie) would slip through below as "PPA already added" and apt
    # would keep pulling the wrong suite.
    local list_suite=""
    if [[ -f "$ppa_list" ]]; then
        list_suite=$(awk '/^deb([[:space:]]|$)/ {
            for (i = 2; i <= NF; i++) {
                if ($i ~ /^https?:/) { print $(i+1); exit }
            }
        }' "$ppa_list" 2>/dev/null)
        if [[ -z "$list_suite" || "$list_suite" != "$ppa_codename" ]]; then
            log_warn "Existing $ppa_list (suite='${list_suite:-<empty>}') does not match target '${ppa_codename}' - recreating."
            rm -f "$ppa_list"
        fi
    fi
    if [[ -f "$legacy_list" ]] || [[ -f "$legacy_sources" ]]; then
        log "PPA already added (legacy format)."
    elif [[ -f "$ppa_sources" ]] || [[ -f "$ppa_list" ]]; then
        log "PPA already added."
    else
        mkdir -p "$keyring_dir" || die "Failed to create directory $keyring_dir."
        log "Importing the Amnezia PPA GPG key (embedded in the installer)..."
        install_amnezia_ppa_keyring "$keyring_file"

        # Debian 12 uses traditional .list format, Debian 13+ and Ubuntu 24.04+ use DEB822 .sources
        if [[ "${OS_ID:-ubuntu}" == "debian" && "${OS_VERSION}" == "12" ]]; then
            log "Debian 12: using traditional .list format"
            echo "deb [signed-by=${keyring_file}] https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu ${ppa_codename} main" \
                > "$ppa_list" || die "Failed to create $ppa_list"
            chmod 644 "$ppa_list"
        else
            cat > "$ppa_sources" <<PPASRC || die "PPA sources creation error."
Types: deb
URIs: https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu
Suites: ${ppa_codename}
Components: main
Signed-By: ${keyring_file}
PPASRC
            chmod 644 "$ppa_sources"
        fi
        log "PPA added."
    fi
    # apt-get update + error classification:
    #   - Errors only on the Amnezia PPA → continue, apt_wait_for_ppa_package
    #     below will retry (issue #68: ppa.launchpadcontent.net briefly down).
    #   - Any other non-source error (DNS / GPG mismatch / dpkg lock on the
    #     base mirror) → fail fast. Continuing on a stale apt-cache is unsafe —
    #     the next apt-get install would fail with a less actionable error
    #     (PR #69 review finding).
    if ! apt_update_tolerant --ppa-amnezia-tolerant; then
        log_error "apt-get update failed with a hard error — not a PPA outage (issue #68)."
        log_error "Check: DNS, access to archive.ubuntu.com / deb.debian.org,"
        log_error "integrity of keys in /etc/apt/keyrings, dpkg lock contention."
        die "apt update returned an error (rc!=0, not the Amnezia PPA)."
    fi
    # PPA added, cache refreshed: sources do not change further in step 2, so
    # install_packages must not repeat apt update (on slow mirrors every run
    # is 10-60 seconds).
    _APT_UPDATED=1
    # apt-get update is tolerant to an unreachable InRelease (rc=0 even when
    # the PPA is down). So we check that amneziawg-dkms actually appears in
    # apt-cache, with three attempts and 30s/60s backoff (~1.5 min total).
    # A brief ppa.launchpadcontent.net outage (issue #68) must not break
    # the install.
    if ! apt_wait_for_ppa_package amneziawg-dkms 3 30; then
        log_error "Package amneziawg-dkms did not appear in apt-cache after 3 attempts."
        local _dns_v _dns_m
        log "Checking whether the server resolves names (up to a minute)..."
        read -r _dns_v _dns_m <<<"$(_ppa_dns_verdict)"
        case "$_dns_v" in
            dns-all)
                log_error "The server cannot resolve either ppa.launchpadcontent.net or ${_dns_m}: DNS on the server itself is broken, Launchpad is not the cause."
                log_error "Check: cat /etc/resolv.conf and getent hosts ${_dns_m}. Once names resolve, re-run the script with the same command."
                die "DNS on the server does not work."
                ;;
            dns-ppa)
                log_error "ppa.launchpadcontent.net does not resolve although ${_dns_m} does: the DNS server configured on this server does not return the PPA address."
                log_error "Check: getent hosts ppa.launchpadcontent.net and cat /etc/resolv.conf; another DNS server usually helps. Then re-run the script with the same command."
                die "The Amnezia PPA name does not resolve."
                ;;
        esac
        log_error "ppa.launchpadcontent.net appears to be down — this is a"
        log_error "Launchpad infrastructure outage, not a script bug."
        log_error "Wait 10–15 minutes and re-run the script with the same args."
        log_error "Details: https://github.com/bivlked/amneziawg-installer/issues/68"
        die "Amnezia PPA is temporarily unavailable."
    fi

    # AmneziaWG + qrencode packages (NO Python!)
    log "Installing AmneziaWG packages..."

    # H0 (AWG 3.0, 31 jul 2026): decide the pinned module path BEFORE installing
    # any package - the hold must be in place before even the ARM prebuilt path, where
    # install_packages installs amneziawg-tools whose Recommends would otherwise pull
    # in the 3.0 module behind the gate. On kernels < 6.7 the PPA module is AmneziaWG
    # 3.0; we do not install it here (deliberately, see _kernel_supports_awg3) and
    # build the module from the pinned source instead; only tools come from the PPA
    # (version-aware, they do work with 2.0 - verified).
    local use_pinned_awg2=0
    if ! _kernel_supports_awg3; then
        use_pinned_awg2=1
        log "Kernel $(uname -r) is older than 6.7 - the profile here is 2.0, and the module is built from the pinned source, not taken from the PPA."
        log "Activated the pinned module path from source ($AWG2_PIN_TAG)."
        # Re-entry: if a prior run / the stock installer already installed (or left
        # half-configured) the 3.0 package - remove it and its source, otherwise its
        # failing postinst and /usr/src/amneziawg-* ownership conflict with the build.
        # Entry by the package state, not by the dpkg -l column: a package on
        # hold (hi, hU, hF) is installed too and has to go as well.
        local _dkms_st="" _purge_out=""
        _dkms_st=$(_awg_pkg_state amneziawg-dkms) \
            || die "Could not ask dpkg about the amneziawg-dkms package: without an answer there is no telling whether an AmneziaWG 3.0 module would stay next to the pinned build. Check: dpkg -l amneziawg-dkms, then run the installer again."
        if [[ "$_dkms_st" != not-installed ]]; then
            log "Found a previously installed amneziawg-dkms (AmneziaWG 3.0) - removing it before the pinned build."
            # apt-get refuses a package on hold, dpkg --force-all takes it off.
            if ! _purge_out=$(DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold purge -y amneziawg-dkms amneziawg 2>&1); then
                _purge_out+=" | $(dpkg --purge --force-all amneziawg-dkms amneziawg 2>&1)" || true
            fi
            # A package that survives the purge would stay under the hold below:
            # the hold check would pass while the 3.0 module stayed next to the
            # pinned build.
            _dkms_st=$(_awg_pkg_state amneziawg-dkms) \
                || die "Could not ask dpkg about the amneziawg-dkms package after the removal: without an answer there is no telling whether the AmneziaWG 3.0 module is gone. Check: dpkg -l amneziawg-dkms, then run the installer again."
            if [[ "$_dkms_st" != not-installed && "$_dkms_st" != config-files ]]; then
                log_error "What apt and dpkg answered to the removal: $(printf '%s' "$_purge_out" | tr '\n' ' ' | tail -c 300)"
                die "Could not remove the previously installed amneziawg-dkms (AmneziaWG 3.0, state: $_dkms_st), and it would leave a second amneziawg module next to the pinned build. Remove it by hand: sudo dpkg --purge --force-all amneziawg-dkms amneziawg, check: dpkg -l amneziawg-dkms, then run the installer again."
            fi
            command -v dkms >/dev/null 2>&1 && dkms remove -m amneziawg -v 1.0.0 --all >/dev/null 2>&1 || true
            rm -rf /var/lib/dkms/amneziawg* /usr/src/amneziawg-* 2>/dev/null || true
        fi
        # ⚠️ Hold BEFORE any install: amneziawg-tools RECOMMENDS amneziawg-dkms, apt
        # installs recommends by default -> without a hold, installing tools (incl. on
        # the ARM path) would drag in the 3.0 dkms, leaving TWO DKMS trees under the
        # same module name amneziawg - the pinned one and the packaged one from the PPA.
        # This is a safety mechanism, so its failure is fatal (we verify the hold took
        # effect).
        if ! _awg_apt_hold_honoured; then
            die "Without holds being honoured, installing amneziawg-tools could pull a second amneziawg module from the PPA. Remove APT::Ignore-Hold (where it is set: grep -r Ignore-Hold /etc/apt/apt.conf /etc/apt/apt.conf.d/) or fix apt-config, then run the installer again."
        fi
        local _hold_out=""
        _hold_out=$(apt-mark hold amneziawg-dkms amneziawg 2>&1) || true
        # We verify amneziawg-dkms specifically - it is the load-bearing package: it
        # is what amneziawg-tools Recommends and what carries the 3.0 module. The
        # metapackage amneziawg need not be held (its Depends: amneziawg-dkms is held
        # anyway), so we do not verify it separately.
        if ! _awg_pkg_held amneziawg-dkms; then
            _awg_hold_refusal_log "$_hold_out"
            die "Failed to hold amneziawg-dkms. Without it, installing amneziawg-tools would pull the AmneziaWG 3.0 module from the PPA, bypassing the chosen path. Aborted (check for an apt/dpkg lock)."
        fi
    else
        # Kernel >= 6.7: the normal path installs amneziawg-dkms from the PPA. Clear a
        # possible hold left by an earlier pinned run (else apt install -y aborts on hold).
        apt-mark unhold amneziawg-dkms amneziawg >/dev/null 2>&1 || true
    fi

    # On ARM with generation 2.0 (32-bit ARM, ARM64 with --protocol=2.0 or a kernel
    # older than 6.7): try prebuilt .deb first (no build tools or headers required).
    # With generation 3.1 the prebuilt is not installed at all, see the AWG_PROTOCOL branch below.
    # Falls back to DKMS if no matching prebuilt is available or download fails.
    # Since 19 nov 2026 the prebuilts are built from the third-line tag
    # v3.1.20261113-02 (it carries the fix for amneziawg-linux-kernel-module#233,
    # which the second line lacks), not from the pinned 2.0 tag. A 3.x module runs a
    # 2.0 config as well, so the profile here stays 2.0 and only the module changes.
    # That holds on a kernel < 6.7 (use_pinned_awg2=1) too: the module from this tag
    # builds on 6.1, and the 6.7 threshold decides which PROFILE to hand out, not
    # which module to install. build-arm-deb.sh does not publish a package from a
    # source without the #233 fix. Packages installed earlier stay second line until
    # the installer is run again for a new kernel. On no match
    # _try_install_prebuilt_arm returns 1 and we fall through to the source build
    # below (on a kernel < 6.7 that is the source of the pinned tag AWG2_PIN_TAG). The hold
    # set above also applies here (keeps tools from pulling amneziawg-dkms via
    # Recommends).
    local arch
    arch="$(uname -m)"
    if [[ "$arch" == "aarch64" || "$arch" == "armv7l" ]]; then
        if [[ "${NO_PREBUILT:-0}" -eq 1 ]]; then
            # --no-prebuilt: the prebuilt .deb from the arm-packages release is checked
            # only against a sha256 from the same release and is not signed; whoever
            # cares about that builds it themselves.
            log "Prebuilt module package skipped (--no-prebuilt), the module will be built with DKMS."
            # A prebuilt package installed by an earlier run does not go away by itself:
            # a DKMS module would land next to it, leaving two amneziawg trees.
            local _kmod _kmod_rc=0
            _kmod=$(_awg_installed_kmod_pkgs) || _kmod_rc=$?
            if (( _kmod_rc != 0 )); then
                _awg_rehold_for_prebuilt
                die "Could not ask dpkg about prebuilt module packages (amneziawg-kmod-*), and without the answer there is no telling whether --no-prebuilt would build a second module next to a prebuilt one. Check: dpkg -l 'amneziawg-kmod-*', then run the installer again."
            elif [[ -n "$_kmod" ]]; then
                _awg_rehold_for_prebuilt
                die "A prebuilt module package is already installed: $_kmod. With --no-prebuilt a second module would be built next to it. Remove the prebuilt one: sudo apt-get purge -y $_kmod, then run the installer again."
            fi
        elif [[ "${AWG_PROTOCOL:-}" == "3.1" ]]; then
            # Since v6.2.0 the prebuilt is not taken for 3.1. Back then it was
            # second line; since 19 nov 2026 the packages are 3.1, but the reason
            # stays: for 3.1 the module comes from the PPA through DKMS, as on
            # x86_64, and with it the ensure-module helper and the apt hook get
            # installed: the module is rebuilt when the kernel changes, which
            # the prebuilt path does not do.
            log "Generation 3.1: not installing the prebuilt module package, the module will be built from the PPA through DKMS, together with the helper that rebuilds it on a kernel change."
            # A prebuilt package from an earlier run gets in the way for ANY
            # kernel, as with --no-prebuilt (hence _awg_installed_kmod_pkgs, not
            # a check of the running kernel only): for this kernel it would give a
            # second amneziawg module tree next to DKMS, and for another one it
            # would mislead repair and diagnostics (--repair-module, the helper's
            # --status, manage repair-module and diagnose take the server for a
            # prebuilt one by it). Found by the v6.2.0 branch review.
            local _kmod31 _kmod31_rc=0
            _kmod31=$(_awg_installed_kmod_pkgs) || _kmod31_rc=$?
            if (( _kmod31_rc != 0 )); then
                _awg_rehold_for_prebuilt
                die "Could not ask dpkg about prebuilt module packages (amneziawg-kmod-*), and without the answer there is no telling whether a DKMS build would land next to a prebuilt module. Check: dpkg -l 'amneziawg-kmod-*', then run the installer again."
            elif [[ -n "$_kmod31" ]]; then
                _awg_rehold_for_prebuilt
                die "A prebuilt module package is already installed: $_kmod31. For generation 3.1 the module is built through DKMS, and a prebuilt package next to it would give a second module or mislead repair and diagnostics. Remove the prebuilt one: sudo apt-get purge -y $_kmod31, then run the installer again."
            fi
        elif _try_install_prebuilt_arm; then
            log "Prebuilt kernel module installed. Installing userspace tools from PPA..."
            # 🔴 The hold is REQUIRED here too, REGARDLESS of the kernel version.
            # Above it is set only on the pinned path (kernel < 6.7), while the
            # >= 6.7 branch does apt-mark unhold - and this ARM block runs AFTER
            # that gate. The prebuilt package is named amneziawg-kmod-<KERNEL_ID>
            # and declares no "Provides: amneziawg-modules", so it does NOT
            # satisfy the alternative in amneziawg-tools' Recommends (live PPA
            # metadata: "amneziawg-modules (>= 0.0.20171001) | amneziawg-dkms
            # (>= ...)"), and amneziawg-modules itself is absent from the PPA.
            # install_packages installs via apt install -y WITH recommends, so
            # without the hold apt would pull amneziawg-dkms from the PPA, and a
            # second tree in updates/dkms/ would land next to the prebuilt module in
            # extra/. Two trees carrying a module of the SAME name is exactly what
            # the hold exists to prevent. Reachable: the ubuntu-2404-arm64 and
            # debian-trixie-arm64 prebuilt targets ship kernels 6.7+.
            if ! _awg_apt_hold_honoured; then
                _awg_rehold_for_prebuilt
                die "Without holds being honoured, installing amneziawg-tools could pull a second amneziawg module from the PPA next to the prebuilt one. The prebuilt package is already installed; do not install amneziawg packages by hand. Remove APT::Ignore-Hold (where it is set: grep -r Ignore-Hold /etc/apt/apt.conf /etc/apt/apt.conf.d/) or fix apt-config, then run the installer again: the step runs again."
            fi
            local _hold_out=""
            _hold_out=$(apt-mark hold amneziawg-dkms amneziawg 2>&1) || true
            if ! _awg_pkg_held amneziawg-dkms; then
                _awg_hold_refusal_log "$_hold_out"
                die "Failed to put amneziawg-dkms on hold before installing amneziawg-tools. Without it the PPA module would land next to the prebuilt one - two trees named amneziawg. Check the apt/dpkg lock and run the script again: the prebuilt package is already installed, this step will simply repeat."
            fi
            install_packages "amneziawg-tools" "wireguard-tools" "qrencode"
            # POSTCONDITION. The PRECONDITION (the hold is in place) is verified
            # above, but nobody checked the result - in between apt could have
            # installed the package for a reason we did not foresee, or dkms may
            # be left over from an earlier install on this very host. Check the
            # fact rather than the precondition: the fact is what catches a real
            # failure.
            # ⚠️ Deliberately NOT a die: "dkms left over from a previous run" is
            # already a broken state, but aborting the install over it is not
            # something to ship without a run on an ARM bench, and an abort with
            # no path to a fix leaves the person with nothing. Hence a loud
            # warning with the exact command. Tightening this to a die is a
            # separate task.
            # _pkg_present rather than "ok installed": a package left unpacked or
            # half-configured lies next to the prebuilt module too.
            if _pkg_present amneziawg-dkms; then
                log_warn "WARNING: the amneziawg-dkms package is installed next to the prebuilt module."
                log_warn "  How that ends was measured on a bench rather than guessed: as soon as kernel"
                log_warn "  headers are present, DKMS builds, DISPLACES the prebuilt file from extra/, and"
                log_warn "  after a reboot it is the one that loads - the server silently moves to the"
                log_warn "  other protocol line. The tunnel keeps working, and dpkg still believes the"
                log_warn "  prebuilt package is installed."
                log_warn "  Remove the extra one: sudo apt-mark unhold amneziawg-dkms && sudo apt-get purge -y amneziawg-dkms"
                log_warn "  then sudo apt-mark hold amneziawg-dkms, reinstall the module and reboot."
            fi
            log "Step 2 completed (prebuilt ARM)."
            _boot_critical_guard
            # request_reboot always terminates the process (exit), we never return here.
            request_reboot 3
        else
            log "No matching prebuilt - falling back to DKMS build."
            # A prebuilt package from an earlier run for THIS kernel (for
            # example on Ubuntu 25.10, whose packages are no longer built)
            # next to a DKMS build would leave a second amneziawg module tree.
            local _kmod_here _kmod_rc=0
            _kmod_here=$(_awg_prebuilt_for_running_kernel) || _kmod_rc=$?
            if (( _kmod_rc != 0 )); then
                _awg_rehold_for_prebuilt
                die "Could not ask dpkg about prebuilt module packages (amneziawg-kmod-*), and without the answer there is no telling whether a DKMS build would land as a second module next to a prebuilt one. Check: dpkg -l 'amneziawg-kmod-*', then run the installer again."
            elif [[ -n "$_kmod_here" ]]; then
                _awg_rehold_for_prebuilt
                die "A prebuilt module package for kernel $(uname -r) is already installed: $_kmod_here, and installing a prebuilt package failed this time. A DKMS build would put a second module next to it. If a temporary network failure is the cause, just run the installer again later. If there is no prebuilt package for this kernel any more (as on Ubuntu 25.10), remove the old one: sudo apt-get purge -y $_kmod_here, then run the installer again - the module will be built through DKMS."
            fi
        fi
    fi

    # Track K (kernel 7.0): deploy the helper BEFORE the package installs of
    # the PPA/DKMS path (and before gcc-13 below), because it is the helper
    # that fixes the module source and builds the module.
    _awg_deploy_ensure_helper
    if [[ "$use_pinned_awg2" -eq 0 ]]; then
        # The install_packages fallback (T1) is enabled only here, on the
        # PPA/DKMS path: not on the ARM prebuilt and not on the pinned path.
        _AWG_KMOD_T1=1
        # The module package was already unpacked by an earlier attempt: fix
        # the source BEFORE the first apt transaction (the gcc-13 install
        # below is one too).
        if _pkg_present amneziawg-dkms; then
            "$AWG_ENSURE_HELPER" --prepare \
                || log_warn "Preparing the module source failed, details above."
        fi
    fi

    # Packages: on the pinned path (kernel < 6.7) we do NOT install amneziawg-dkms
    # (it would be the 3.0 module); git is added instead to build the pinned
    # source. The gate, hold and cleanup of a previously installed 3.0 were done
    # above (before the ARM block).
    local packages
    if [[ "$use_pinned_awg2" -eq 1 ]]; then
        packages=("amneziawg-tools" "wireguard-tools" "dkms"
                  "build-essential" "dpkg-dev" "git" "qrencode")
    else
        packages=("amneziawg-dkms" "amneziawg-tools" "wireguard-tools" "dkms"
                  "build-essential" "dpkg-dev" "qrencode")
    fi

    # Linux headers: on Debian, exact linux-headers-$(uname -r) may not be available
    local current_headers
    current_headers="linux-headers-$(uname -r)"
    if dpkg -s "$current_headers" &>/dev/null || apt-cache show "$current_headers" &>/dev/null 2>&1; then
        packages+=("$current_headers")
    else
        log_warn "No headers for $(uname -r), installing generic package..."
        local kernel_release
        kernel_release="$(uname -r)"
        if [[ "$kernel_release" == *+rpt* || "$kernel_release" == *-rpi* ]]; then
            # Raspberry Pi Foundation kernel (+rpt suffix) - RPi meta-package for the
            # kernel flavour (v6/v7/v7l on armhf, v8/2712 on arm64), see _rpi_headers_pkg.
            local rpi_headers
            rpi_headers="$(_rpi_headers_pkg "$kernel_release")"
            log "Raspberry Pi kernel detected, using $rpi_headers"
            packages+=("$rpi_headers")
        elif [[ "${OS_ID:-ubuntu}" == "debian" ]]; then
            # On Debian: linux-headers-$(dpkg --print-architecture)
            local arch_pkg
            arch_pkg="linux-headers-$(dpkg --print-architecture 2>/dev/null || echo "amd64")"
            packages+=("$arch_pkg")
        else
            packages+=("linux-headers-generic")
        fi
    fi
    # v5.13.0: on 25.10/26.04 after an in-place upgrade from 24.04, the
    # system may still carry kernel headers from 24.04 (6.8.x) compiled with
    # gcc-13. 25.10 ships gcc-15 by default → dkms autoinstall in the
    # amneziawg-dkms postinst fails when building against stale kernels, and
    # dpkg leaves amneziawg* unconfigured. If we detect kernel headers other
    # than the running one, install gcc-13 ahead of time (available in
    # questing/universe and 26.04 archive) so autoinstall succeeds for every
    # kernel.
    local _running_kernel _has_stale=0 _hd _hd_kern
    _running_kernel="$(uname -r)"
    for _hd in /lib/modules/*/build; do
        [[ -e "$_hd" ]] || continue
        _hd_kern="${_hd#/lib/modules/}"
        _hd_kern="${_hd_kern%/build}"
        if [[ "$_hd_kern" != "$_running_kernel" ]]; then
            _has_stale=1
            break
        fi
    done
    if [[ "$_has_stale" -eq 1 ]] && ! command -v gcc-13 >/dev/null 2>&1; then
        if apt-cache madison gcc-13 2>/dev/null | grep -q .; then
            log "Stale kernel headers detected (other than $_running_kernel) — installing gcc-13 for DKMS autoinstall compatibility."
            DEBIAN_FRONTEND=noninteractive apt -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y gcc-13 \
                || log_warn "gcc-13 install failed — DKMS autoinstall may fail on stale kernels."
        else
            log_warn "Stale kernel headers detected, but gcc-13 is not in the repo — DKMS autoinstall may fail."
        fi
    fi
    install_packages "${packages[@]}"
    if [[ "$use_pinned_awg2" -eq 0 ]]; then
        # Proactive source fix (track K) for future kernels with the udp_tunnel
        # backport (7.0.0-38 and later). If the running kernel is already one,
        # the early --prepare or the install_packages fallback fixed the source
        # and this call changes nothing. It happens BEFORE the headers
        # meta-package below, which may bring a new kernel's headers and start
        # a build for them right away.
        "$AWG_ENSURE_HELPER" --prepare \
            || log_warn "Preparing the module source for future kernels failed, details above."
    fi
    _AWG_KMOD_T1=0

    # H0: pinned path - build the module from the pinned source INSTEAD of PPA amneziawg-dkms.
    # Headers for the current kernel are already installed above (in packages); the
    # hold was set earlier.
    if [[ "$use_pinned_awg2" -eq 1 ]]; then
        if ! _install_pinned_awg2_module; then
            log_error "Failed to install the AmneziaWG module from the pinned source."
            if [[ -n "${_AWG_PIN_DROPPED:-}" ]]; then
                log_error "The previous module (version ${_AWG_PIN_DROPPED}) was already removed: the VPN keeps running until the next reboot and will not come up after it. Fix the cause and run the installer again, it carries on from step 2."
            fi
            log_error "On kernels older than 6.7 (yours is $(uname -r)) the installer does not take"
            log_error "the module from the PPA but builds it from source, and that step did not go"
            log_error "through. The exact reason is in the lines above; usually it is missing kernel"
            log_error "headers, no free space, a dropped network, or a module that built but will"
            log_error "not load (Secure Boot). Fallback option: deploy the server on Ubuntu"
            log_error "24.04 LTS, Ubuntu 26.04 or Debian 13, where the module comes from the PPA."
            log_error "See README/INSTALL_VPS for details."
            die "The AmneziaWG module from the pinned source was not installed."
        fi
        log "The AmneziaWG module from the pinned source is installed; the PPA dkms is held."
    fi

    # v5.12.0: install a kernel-headers meta-package so apt automatically
    # pulls matching headers on every kernel upgrade. Without the meta only
    # linux-headers-$(uname -r) is installed, which does not track new
    # kernels and the DKMS module fails to rebuild on the next apt upgrade.
    #
    # Detect kernel flavor (Ubuntu cloud images: aws/azure/gcp/oracle/kvm/
    # lowlatency/raspi; Debian cloud-amd64) — a plain linux-headers-generic
    # on an Azure VM does not track the right kernel pipeline. Take the
    # uname -r suffix, try the flavor-specific meta first, fall back to
    # generic / arch.
    local arch_meta kernel_rel
    arch_meta="$(dpkg --print-architecture 2>/dev/null || echo '')"
    kernel_rel="$(uname -r)"
    local -a meta_candidates=()
    if [[ "$kernel_rel" == *+rpt* || "$kernel_rel" == *-rpi* ]]; then
        : # RPi: linux-headers-rpi-{2712,v8} meta is already in packages above.
    elif [[ "${OS_ID:-ubuntu}" == "ubuntu" ]]; then
        # Ubuntu uname -r format: 6.8.0-49-generic / 6.8.0-1009-aws / ...
        local flavor="${kernel_rel##*-}"
        if [[ -n "$flavor" && "$flavor" != "$kernel_rel" ]]; then
            meta_candidates+=("linux-headers-${flavor}")
        fi
        meta_candidates+=("linux-headers-generic")
    elif [[ "${OS_ID:-}" == "debian" && -n "$arch_meta" ]]; then
        # Debian: stock kernel 6.12.85+deb13-amd64, cloud — 6.12.85+deb13-cloud-amd64.
        [[ "$kernel_rel" == *-cloud-* ]] \
            && meta_candidates+=("linux-headers-cloud-${arch_meta}")
        meta_candidates+=("linux-headers-${arch_meta}")
    fi
    local meta meta_installed=0
    for meta in "${meta_candidates[@]}"; do
        if dpkg-query -W -f='${Status}' "$meta" 2>/dev/null \
                | grep -q 'install ok installed'; then
            log "$meta is already installed (auto-tracking kernel upgrades)."
            meta_installed=1
            break
        fi
        log "Installing meta-package $meta..."
        if DEBIAN_FRONTEND=noninteractive apt -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y "$meta" 2>/dev/null; then
            log "$meta installed."
            meta_installed=1
            break
        fi
        log_warn "Failed to install $meta — trying next candidate."
    done
    if [[ ${#meta_candidates[@]} -gt 0 && $meta_installed -eq 0 ]]; then
        _AWG_TODO=1 log_warn "No kernel-headers meta-package installed - auto-rebuild on kernel upgrade may not work. A common cause is a one-off network glitch (apt does not retry downloads during the install). After the install, add it by hand: apt-get install ${meta_candidates[0]}"
    fi

    _awg_deploy_ensure_units || true

    # DKMS status
    log "Checking DKMS status..."
    local dkms_stat
    dkms_stat=$(dkms status 2>&1)
    if ! echo "$dkms_stat" | grep -q 'amneziawg.*installed'; then
        log_warn "DKMS status not OK."
        log_msg "WARN" "$dkms_stat"
    else
        log "DKMS status OK."
    fi

    # Step 2 installs packages and reboots the machine as well, so it needs
    # the same line of defence.
    _boot_critical_guard

    log "Step 2 completed."
    request_reboot 3
}

# The amneziawg-ensure-module helper (v5.12.0+) and its wiring. Two functions
# because step 2 deploys the helper BEFORE installing packages (track K: it
# holds the only implementation of the module source fix for kernel 7.0 and of
# the build; the installer calls its --prepare, --repair and --finish modes),
# while the apt hook, logrotate and the unit stay where they were, after the
# packages. --repair-module calls both.
_awg_deploy_ensure_helper() {
    # v5.12.0: deploy the standalone helper /usr/local/sbin/amneziawg-ensure-module.
    # It is invoked from the apt hook (DPkg::Post-Invoke) and from the Phase 4
    # systemd unit. The helper is self-contained — it does NOT source
    # awg_common.sh — so it keeps working even if /root/awg/ is moved.
    #
    # Deploy uses a staging file in the SAME filesystem as the destination
    # plus a final `mv -f` — guaranteeing atomic replacement (a cross-FS
    # rename is copy+remove, NOT atomic). The staging file starts with a
    # dot so apt and logrotate skip dotfiles when scanning the directory.
    log "Deploying DKMS auto-repair helper..."
    mkdir -p /usr/local/sbin
    local _stage_helper=/usr/local/sbin/.amneziawg-ensure-module.new
    # The write is checked by its exit code and the file by a parse and its
    # last line: a short write (ENOSPC) would leave a cut helper that still
    # answers --version but fails every other mode.
    cat > "$_stage_helper" <<'AWG_ENSURE_HELPER_EOF' || { rm -f "$_stage_helper"; die "Could not write the amneziawg-ensure-module helper (is the disk full?). The installed helper is untouched."; }
#!/bin/bash
# amneziawg-ensure-module — rebuilds the AmneziaWG DKMS module after a
# kernel upgrade.
#
# Generated by install_amneziawg.sh (v5.12.0+). Do not edit; re-run the
# installer to refresh.
#
# Modes:
#   --hook     - from /etc/apt/apt.conf.d/99-amneziawg-post-kernel
#                (DPkg::Post-Invoke), inside the apt run. Never calls apt,
#                dpkg --configure, modprobe or systemctl: the parent apt
#                still holds the dpkg lock, and the running kernel may be
#                the old one. Fixes the module source if it is the known
#                base (kernel 7.0 udp_tunnel change), builds the module for
#                every kernel with headers that lacks it, and keeps a stamp
#                so routine apt runs stay quiet. If another helper job holds
#                the lock it does nothing (the next apt run or the boot
#                repeats); if the lock cannot be used at all it says so and
#                exits 1.
#   --systemd  - from amneziawg-ensure-module.service at boot, ordered
#                Before=awg-quick@awg0.service. The running kernel only:
#                loads the module; if the file is missing it builds it, if
#                the file is there but does not load it rebuilds it once.
#                Every step is bounded by what is left of 280 s (the unit
#                allows 300). Exit 1 if the module is not loaded, so systemd
#                marks the unit failed.
#   --repair   - outside apt (the installer: step 2 fallback and
#                --repair-module): fix the source, build for every kernel
#                with headers that lacks the module, refresh the module
#                index of each. Exit 0 all done, 1 the running kernel has
#                its module but something else failed, 2 the running kernel
#                has none or the job could not run.
#   --prepare  - outside apt: fix the source only, no build.
#   --finish   - outside apt; the caller runs it only after a successful
#                --repair: dpkg --configure -a, unless that would make a
#                kernel bootable that has no module.
#   --status   - read-only facts for manage and the installer (module per
#                boot kernel, source, packages); see mode_status.
#   --revert, --enable - support: undo the source fix and keep it off, or
#                allow it again.
#   --version  - prints "amneziawg-ensure-module 4" (3: --status added;
#                4: --repair and the boot path rebuild a module that is on
#                disk but does not load; manage sends the owner of an older
#                helper to the installer).
#
# Kernels: /lib/modules/<ver>/build (installed headers). uname -r alone is
# not enough in the apt hook: it returns the OLD running kernel while the
# new kernel's headers are already on disk.
#
# Output: stdout / stderr; --hook appends to
# /var/log/amneziawg-ensure-module.log (rotated weekly via
# /etc/logrotate.d/amneziawg-ensure-module). --systemd writes to journal
# (StandardOutput=journal, StandardError=journal in the unit file).

set -euo pipefail

# A later apt run does not pass through the installer's guard: apt runs this
# helper as a hook with the caller's environment, and an apt started from su
# without "-" (Debian) brings a PATH without sbin, where "command -v dkms"
# below would report dkms missing and exit 0. Append the missing sbin
# directories first.
for _d in /usr/local/sbin /usr/sbin /sbin; do
    case ":${PATH}:" in
        *":${_d}:"*) ;;
        *) PATH="${PATH:+${PATH}:}${_d}" ;;
    esac
done
unset _d
export PATH

MODE="${1:-}"
case "$MODE" in
    --hook|--systemd|--repair|--prepare|--prepare-locked|--finish|--status|--revert|--enable) ;;
    --version) echo "amneziawg-ensure-module 4"; exit 0 ;;
    --help|-h) echo "Usage: $0 --hook | --systemd | --repair | --prepare | --finish | --status | --revert | --enable | --version"; exit 0 ;;
    *) echo "amneziawg-ensure-module: missing or unknown mode (see --help)" >&2; exit 2 ;;
esac

ts() { date '+%Y-%m-%d %H:%M:%S'; }
log_line() { printf '[%s] [%s] %s\n' "$(ts)" "$MODE" "$*"; }

# awg_kmod_compat_fix: kernel 7.0 udp_tunnel backport fix for the module
# source (exact-hash check + upstream PR #218). Byte-identical copy of the
# function in awg_common.sh and awg_common_en.sh, where usage and the
# contract are documented.
awg_kmod_compat_fix() {
    local mode="${1:-}" src="${2:-}" diff="${3:-}"
    local base_sha=b14346040ce0188c47e2db2baad1a4f21aa784510f6c95bbb4aa58d5bbe691c9
    local fixed_sha=8d47a358b4df0b2187788ce6f88ad63128218de1be22c78b263ef3e5d770c26b
    local lock="${AWG_KMOD_LOCK:-/run/lock/amneziawg-kmod.lock}"
    local wait="${AWG_KMOD_LOCK_WAIT:-0}"
    local f="${src}/compat/compat.h" bak="${src}/compat/compat.h.awg-base"
    local cls="" sha="" out="" rc=1 fd="" stage=""
    case "$mode" in
        check|apply|revert) ;;
        *) printf '%s\n' 'error:usage'; return 1 ;;
    esac
    if [[ "$mode" != check && ! "$wait" =~ ^(0|[1-9][0-9]{0,4})$ ]]; then
        printf '%s\n' 'error:usage'; return 1
    fi
    while :; do
        if [[ -z "$src" ]]; then out='error:usage'; break; fi
        if [[ ! -d "$src" || -L "${src}/compat" ]] || [[ -e "${src}/compat" && ! -d "${src}/compat" ]]; then
            out='error:src'; break
        fi
        if [[ "$mode" != check && "${AWG_KMOD_LOCK_HELD:-0}" != 1 ]]; then
            if ! command -v flock >/dev/null 2>&1; then out='error:no-flock'; break; fi
            if [[ -L "$lock" ]] || [[ -e "$lock" && ! -f "$lock" ]]; then out='error:lock'; break; fi
            if ! { command exec {fd}>>"$lock"; } 2>/dev/null; then fd=""; out='error:lock'; break; fi
            if [[ "$wait" -eq 0 ]]; then
                if ! flock -n "$fd"; then out='error:busy'; break; fi
            elif ! flock -w "$wait" "$fd"; then
                out='error:busy'; break
            fi
        fi
        if [[ -L "$f" ]]; then
            cls=unsafe
        elif [[ ! -e "$f" ]]; then
            cls=absent
        elif [[ ! -f "$f" ]]; then
            cls=unsafe
        elif ! sha=$(sha256sum -- "$f" 2>/dev/null); then
            out='error:read'; break
        else
            sha="${sha%% *}"
            if [[ "$sha" == "$base_sha" ]]; then cls=base
            elif [[ "$sha" == "$fixed_sha" ]]; then cls=patched
            else cls=foreign
            fi
        fi
        if [[ "$mode" == check ]]; then out="$cls"; rc=0; break; fi
        if [[ "$cls" == unsafe ]]; then out='unsafe'; break; fi
        if [[ "$cls" == absent ]]; then out='absent'; rc=0; break; fi
        if [[ "$mode" == revert ]]; then
            if [[ "$cls" == base ]]; then out='already'; rc=0; break; fi
            if [[ "$cls" != patched ]]; then out='error:revert'; break; fi
            if [[ -L "$bak" ]] || [[ -e "$bak" && ! -f "$bak" ]]; then out='error:backup'; break; fi
            if [[ ! -f "$bak" ]]; then out='error:revert'; break; fi
            if ! sha=$(sha256sum -- "$bak" 2>/dev/null) || [[ "${sha%% *}" != "$base_sha" ]]; then
                out='error:revert'; break
            fi
            if ! stage=$(mktemp -d "${src}/compat/.awg-kmod.XXXXXX" 2>/dev/null); then
                stage=""; out='error:tmp'; break
            fi
            if [[ -L "$bak" ]] || [[ -e "$bak" && ! -f "$bak" ]]; then out='error:backup'; break; fi
            if ! cp -- "$bak" "${stage}/new" 2>/dev/null; then out='error:copy'; break; fi
            if ! sha=$(sha256sum -- "${stage}/new" 2>/dev/null) || [[ "${sha%% *}" != "$base_sha" ]]; then
                out='error:copy'; break
            fi
            if ! chown --reference="$f" -- "${stage}/new" 2>/dev/null \
                    || ! chmod --reference="$f" -- "${stage}/new" 2>/dev/null; then
                out='error:perm'; break
            fi
            if [[ -L "$f" || ! -f "$f" ]] || ! sha=$(sha256sum -- "$f" 2>/dev/null) \
                    || [[ "${sha%% *}" != "$fixed_sha" ]]; then
                out='error:changed'; break
            fi
            if ! mv -fT -- "${stage}/new" "$f" 2>/dev/null; then out='error:mv'; break; fi
            out='reverted'; rc=0; break
        fi
        if [[ "$cls" == patched ]]; then out='already'; rc=0; break; fi
        if [[ "$cls" == foreign ]]; then out='foreign'; rc=0; break; fi
        if [[ -z "$diff" || ! -f "$diff" || ! -r "$diff" ]]; then out='error:no-diff'; break; fi
        if ! command -v patch >/dev/null 2>&1; then out='error:no-patch'; break; fi
        if ! stage=$(mktemp -d "${src}/compat/.awg-kmod.XXXXXX" 2>/dev/null); then
            stage=""; out='error:tmp'; break
        fi
        if ! cp -- "$f" "${stage}/in" 2>/dev/null; then out='error:copy'; break; fi
        if ! sha=$(sha256sum -- "${stage}/in" 2>/dev/null) || [[ "${sha%% *}" != "$base_sha" ]]; then
            out='error:changed'; break
        fi
        if ! patch --forward --batch --fuzz=0 --no-backup-if-mismatch \
                --reject-file="${stage}/rej" -o "${stage}/new" "${stage}/in" <"$diff" >&2; then
            out='error:patch'; break
        fi
        if ! sha=$(sha256sum -- "${stage}/new" 2>/dev/null) || [[ "${sha%% *}" != "$fixed_sha" ]]; then
            out='error:result'; break
        fi
        if ! chown --reference="$f" -- "${stage}/new" 2>/dev/null \
                || ! chmod --reference="$f" -- "${stage}/new" 2>/dev/null; then
            out='error:perm'; break
        fi
        if [[ -L "$bak" ]] || [[ -e "$bak" && ! -f "$bak" ]]; then out='error:backup'; break; fi
        if ! sha=$(sha256sum -- "$bak" 2>/dev/null) || [[ "${sha%% *}" != "$base_sha" ]]; then
            if ! cp -- "${stage}/in" "${stage}/bak" 2>/dev/null \
                    || ! mv -fT -- "${stage}/bak" "$bak" 2>/dev/null; then
                out='error:backup'; break
            fi
        fi
        if [[ -L "$f" || ! -f "$f" ]] || ! sha=$(sha256sum -- "$f" 2>/dev/null) \
                || [[ "${sha%% *}" != "$base_sha" ]]; then
            out='error:changed'; break
        fi
        if ! mv -fT -- "${stage}/new" "$f" 2>/dev/null; then out='error:mv'; break; fi
        out='applied'; rc=0; break
    done
    if [[ -n "$stage" ]] && ! rm -rf -- "$stage" 2>/dev/null; then
        printf 'awg_kmod_compat_fix: cannot remove %s\n' "$stage" >&2 || :
    fi
    if [[ -n "$fd" ]]; then command exec {fd}>&- || :; fi
    printf '%s\n' "$out"
    return "$rc"
}

# Fix for the module source from amnezia-vpn/amneziawg-linux-kernel-module
# PR #218 (commit 62189503fa51), author VaisVaisov, GPL-2.0; embedded
# unchanged. Kernels with the udp_tunnel backport (Ubuntu 7.0.0-38 and later)
# do not build the module without it. awg_kmod_compat_fix applies it only to
# the exact known base and checks the result; the hash below is checked
# before every use, so a copy damaged by an editor is refused, not applied.
PR218_SHA=d6c8f0a901ccc90fa7902722aa6d00b207ed1065eafde6df441dd349efef137f
_awg_kmod_pr218_diff() {
    cat <<'AWG_KMOD_PR218_EOF'
diff --git a/src/compat/compat.h b/src/compat/compat.h
index 3b8606d7..e33230a4 100644
--- a/src/compat/compat.h
+++ b/src/compat/compat.h
@@ -1444,11 +1444,36 @@ static inline void __compat_chacha20_crypt(struct chacha_state *state,
 
 #endif
 
-#if LINUX_VERSION_CODE < KERNEL_VERSION(7, 1, 5)
+/*
+ * Some very recent kernel snapshots (not yet in an official release at the
+ * time of writing) changed udp_tunnel_sock_release()/setup_udp_tunnel_sock()
+ * to take a struct sock * instead of a struct socket *. LINUX_VERSION_CODE
+ * can't reliably gate this, since some distros (e.g. CachyOS) backport it
+ * early under an unchanged version number. Detect the real signature at
+ * compile time instead.
+ */
 #include <net/udp_tunnel.h>
-#define setup_udp_tunnel_sock(net, sk, sock_cfg) setup_udp_tunnel_sock(net, sk->sk_socket, sock_cfg)
-#define udp_tunnel_sock_release(sk) udp_tunnel_sock_release(sk->sk_socket)
-#endif
+
+static inline void __compat_udp_tunnel_sock_release(struct sock *sk)
+{
+	if (__builtin_types_compatible_p(typeof(&udp_tunnel_sock_release), void (*)(struct sock *)))
+		((void (*)(struct sock *))udp_tunnel_sock_release)(sk);
+	else
+		((void (*)(struct socket *))udp_tunnel_sock_release)(sk->sk_socket);
+}
+
+static inline void __compat_setup_udp_tunnel_sock(struct net *net, struct sock *sk,
+						    struct udp_tunnel_sock_cfg *cfg)
+{
+	if (__builtin_types_compatible_p(typeof(&setup_udp_tunnel_sock),
+					  void (*)(struct net *, struct sock *, struct udp_tunnel_sock_cfg *)))
+		((void (*)(struct net *, struct sock *, struct udp_tunnel_sock_cfg *))setup_udp_tunnel_sock)(net, sk, cfg);
+	else
+		((void (*)(struct net *, struct socket *, struct udp_tunnel_sock_cfg *))setup_udp_tunnel_sock)(net, sk->sk_socket, cfg);
+}
+
+#define udp_tunnel_sock_release(sk) __compat_udp_tunnel_sock_release(sk)
+#define setup_udp_tunnel_sock(net, sk, cfg) __compat_setup_udp_tunnel_sock(net, sk, cfg)
 
 #if LINUX_VERSION_CODE < KERNEL_VERSION(6, 18, 0)
 #define WQ_PERCPU 0
AWG_KMOD_PR218_EOF
}

# Paths. Tests run an extracted copy of this helper with these lines
# rewritten, so keep one assignment per line.
MODULES_DIR=/lib/modules
DKMS_DIR=/var/lib/dkms
SRC_PREFIX=/usr/src
STAMP_DIR=/var/lib/amneziawg
LOCK_DIR=/run/amneziawg
BOOT_DIR=/boot
PROC_DIR=/proc
DPKG_DIR=/var/lib/dpkg
SYS_MODULE_DIR=/sys/module
# The boot path's time budget, seconds (the unit allows 300).
BOOT_BUDGET=280
STAMP_FILE="${STAMP_DIR}/ensure-module.stamp"
DISABLED_MARK="${STAMP_DIR}/kmod-fix.disabled"
KNOWN_ISSUE="[known-issue:kernel-70-udp-tunnel]"

if [[ $(id -u) -ne 0 ]]; then
    log_line "ERROR: root privileges required" >&2
    exit 1
fi

# ---- helpers (all return codes are checked by the callers) ----

has_module() { # kernel -> 0 if a non-empty amneziawg.ko* file is on disk
    [[ -n "$(find "${MODULES_DIR}/$1" -name 'amneziawg.ko*' -type f -size +0c -print -quit 2>/dev/null)" ]]
}
# For --status, which must not take "could not look" for "not there": prints
# 1 (module on disk), 0 (no module, or no directory for that kernel) or
# unknown (the tree could not be walked). A full walk, no -quit: an
# unreadable subtree after a match would otherwise go unseen.
module_probe() { # kernel
    local d="${MODULES_DIR}/$1" out
    if [[ ! -e "$d" && ! -L "$d" ]]; then echo 0; return 0; fi
    if out=$(LC_ALL=C find "$d" -name 'amneziawg.ko*' -type f -size +0c -print 2>&1); then
        if [[ -n "$out" ]]; then echo 1; else echo 0; fi
    else
        echo unknown
    fi
}

# Serializes the helper's own modes (hook, boot, repair, prepare, revert,
# enable) around the module source, the builds and the stamp. dpkg and the
# kernel's own DKMS hooks do not take it. 0 locked, 1 busy (another holder,
# or the wait ran out), 2 the lock cannot be used at all (flock -E gives the
# conflict its own exit code, so any other flock failure lands here).
LOCK_FD=""
kmod_lock() { # seconds to wait (0 = do not wait)
    local f="${LOCK_DIR}/kmod.lock"
    command -v flock >/dev/null 2>&1 || return 2
    if [[ -L "$LOCK_DIR" ]] || { [[ -e "$LOCK_DIR" ]] && [[ ! -d "$LOCK_DIR" ]]; }; then return 2; fi
    if [[ ! -d "$LOCK_DIR" ]] && ! mkdir -m 0700 -- "$LOCK_DIR" 2>/dev/null && [[ ! -d "$LOCK_DIR" ]]; then
        return 2
    fi
    if [[ -L "$f" ]] || { [[ -e "$f" ]] && [[ ! -f "$f" ]]; }; then return 2; fi
    if ! { command exec {LOCK_FD}>>"$f"; } 2>/dev/null; then LOCK_FD=""; return 2; fi
    local rc=0
    if [[ "$1" -eq 0 ]]; then
        flock -E 75 -n "$LOCK_FD" || rc=$?
    else
        flock -E 75 -w "$1" "$LOCK_FD" || rc=$?
    fi
    case "$rc" in 0) return 0 ;; 75) return 1 ;; *) return 2 ;; esac
}
lock_unusable() {
    log_line "ERROR: cannot use ${LOCK_DIR}/kmod.lock (flock missing, or the path is a symlink or not a directory/regular file); nothing done" >&2
}

# Is a package manager running? Looks for any process holding the dpkg
# lock files open (no fuser: psmisc may be missing, and a missing tool
# must not read as "free"). 0 busy, 1 free, 2 cannot tell (no process
# table, or some process's fd list cannot be read).
dpkg_busy() {
    local p
    p=$(find "$PROC_DIR" -mindepth 1 -maxdepth 1 -name '[0-9]*' -print -quit 2>/dev/null || true)
    [[ -n "$p" ]] || return 2
    p=$(find "$PROC_DIR"/[0-9]*/fd -maxdepth 0 -type d ! -readable -print -quit 2>/dev/null || true)
    [[ -z "$p" ]] || return 2
    # Matches and errors together: a process that exits during the scan
    # ("No such file or directory") is fine; any other error (an fd that
    # cannot be read, find that cannot even start) means part of the table
    # was never looked at.
    p=$(LC_ALL=C find "$PROC_DIR"/[0-9]*/fd -mindepth 1 -maxdepth 1 \
            \( -lname "${DPKG_DIR}/lock-frontend" -o -lname "${DPKG_DIR}/lock" \) -print 2>&1 || true)
    if grep -q "^${PROC_DIR}/[0-9]*/fd/" <<<"$p"; then return 0; fi
    p=$(grep -v ': No such file or directory$' <<<"$p" || true)
    if [[ -n "$p" ]]; then return 2; fi
    return 1
}
require_dpkg_idle() {
    local rc=0
    dpkg_busy || rc=$?
    case "$rc" in
        1) return 0 ;;
        0) log_line "ERROR: apt or dpkg is running; wait for it to finish and run this again" >&2 ;;
        *) log_line "ERROR: cannot tell whether apt or dpkg is running (${PROC_DIR} not fully readable)" >&2 ;;
    esac
    return 1
}

# The one registered AmneziaWG DKMS source. Sets SRC_VER and SRC_DIR.
# 0 found, 1 none registered, 2 ambiguous (several versions, a broken link,
# a path outside ${SRC_PREFIX}/amneziawg-<version>): then the source is not
# touched, nothing is built and every registration is listed.
SRC_VER="" SRC_DIR=""
kmod_source() { # quiet (1 = list registrations only when something is wrong)
    local e ver dir n=0 bad=0 v="" d=""
    local -a lines=()
    SRC_VER=""; SRC_DIR=""
    for e in "${DKMS_DIR}"/amneziawg/*/source; do
        [[ -e "$e" || -L "$e" ]] || continue
        n=$((n + 1))
        ver="${e%/source}"; ver="${ver##*/}"
        dir=$(readlink -f -- "$e" 2>/dev/null || true)
        if [[ -z "$dir" || ! -d "$dir" || "$dir" != "${SRC_PREFIX}/amneziawg-${ver}" ]]; then
            bad=1
            lines+=("WARN: amneziawg/${ver}: source ${e} -> ${dir:-<unresolved>} is not the directory ${SRC_PREFIX}/amneziawg-${ver}")
        else
            lines+=("source: amneziawg/${ver} -> ${dir}")
        fi
        v="$ver"; d="$dir"
    done
    if [[ "$n" -eq 0 ]]; then return 1; fi
    if [[ "$n" -gt 1 || "$bad" -eq 1 ]]; then
        for e in "${lines[@]}"; do log_line "$e" >&2; done
        if [[ "$n" -gt 1 ]]; then
            log_line "WARN: ${n} AmneziaWG DKMS registrations: the source is left as is and nothing is built" >&2
        else
            log_line "WARN: the AmneziaWG DKMS registration is broken: the source is left as is and nothing is built" >&2
        fi
        return 2
    fi
    [[ "${1:-0}" == 1 ]] || log_line "${lines[0]}"
    SRC_VER="$v"; SRC_DIR="$d"
    return 0
}

src_sha() { # sha256 of compat.h of SRC_DIR, empty if unreadable
    local s
    s=$(sha256sum -- "${SRC_DIR}/compat/compat.h" 2>/dev/null || true)
    printf '%s' "${s%% *}"
}

# Fix the source if it is the known base (needs the lock). 0 done or
# nothing to do, 1 failed.
kmod_prepare() {
    local out="" rc=0 diff="" s=""
    if [[ -e "$DISABLED_MARK" ]]; then
        out=$(AWG_KMOD_LOCK_HELD=1 awg_kmod_compat_fix check "$SRC_DIR" 2>/dev/null || true)
        log_line "source fix disabled by --revert (source: ${out}); run --enable to allow it again"
        return 0
    fi
    if ! diff=$(mktemp "${LOCK_DIR}/.pr218.XXXXXX" 2>/dev/null); then
        log_line "ERROR: cannot create a temporary file for the source fix" >&2
        return 1
    fi
    if ! _awg_kmod_pr218_diff > "$diff" 2>/dev/null; then
        rc=1; log_line "ERROR: cannot write the source fix to ${diff}" >&2
    else
        s=$(sha256sum -- "$diff" 2>/dev/null || true)
        if [[ "${s%% *}" != "$PR218_SHA" ]]; then
            rc=1; log_line "ERROR: the embedded source fix is damaged (hash mismatch); reinstall the helper" >&2
        fi
    fi
    if [[ "$rc" -eq 0 ]]; then
        if out=$(AWG_KMOD_LOCK_HELD=1 awg_kmod_compat_fix apply "$SRC_DIR" "$diff"); then
            case "$out" in
                applied) log_line "source: kernel 7.0 udp_tunnel fix applied to ${SRC_DIR}" ;;
                already) : ;;
                foreign) log_line "source: ${SRC_DIR}/compat/compat.h differs from the known base; fix not applied (the source may already handle kernel 7.0)" ;;
                absent) log_line "WARN: source: ${SRC_DIR}/compat/compat.h not found; fix not applied" >&2 ;;
                *) rc=1 ;;
            esac
        else
            rc=1
        fi
        [[ "$rc" -eq 0 ]] || log_line "ERROR: source fix for ${SRC_DIR} failed: ${out:-no answer}" >&2
    fi
    if ! rm -f -- "$diff" 2>/dev/null; then log_line "WARN: cannot remove ${diff}" >&2; fi
    return "$rc"
}

# Kernels with headers. A build link that does not resolve is reported and
# skipped: a build on it always fails.
declare -a TARGETS=()
collect_targets() {
    local b k
    TARGETS=()
    for b in "${MODULES_DIR}"/*/build; do
        [[ -e "$b" || -L "$b" ]] || continue
        k="${b%/build}"; k="${k##*/}"
        if [[ -d "$b" ]]; then
            TARGETS+=("$k")
        else
            log_line "WARN: kernel ${k}: headers link ${b} is broken; kernel skipped" >&2
        fi
    done
}

# Fingerprints of every make.log under the module version: path, mtime,
# size, content hash. DKMS reuses one build directory for every kernel, so a
# log from the previous kernel's attempt sits in the same place.
log_prints() {
    local f
    while IFS= read -r -d '' f; do
        printf '%s\t%s\t%s\n' "$f" "$(stat -c '%y %s' -- "$f" 2>/dev/null || true)" \
            "$(sha256sum -- "$f" 2>/dev/null | cut -d' ' -f1 || true)"
    done < <(find "${DKMS_DIR}/amneziawg/${SRC_VER}" -name make.log -print0 2>/dev/null || true)
}

# Build the module for one kernel. 0 built and on disk, 1 not.
# A make.log counts as this attempt's only if it is new or changed (time,
# size or content) since just before the attempt: neither a log of an
# earlier attempt nor one of another kernel in this run is blamed.
build_kernel() { # kernel [timeout-seconds] [--force]
    local k="$1" limit="${2:-0}" force="${3:-}" before after log="" rc=0 line t0 left
    local -a cmd=(dkms install -m amneziawg -v "$SRC_VER" -k "$k")
    local -a bcmd=(dkms build -m amneziawg -v "$SRC_VER" -k "$k" --force)
    [[ -n "$force" ]] && cmd+=(--force)
    before=$(log_prints)
    t0=$SECONDS
    # A forced rebuild must build: "dkms install --force" puts back the build
    # DKMS cached for this kernel name (DKMS 3.0.11 and 3.2.2), and after a
    # same-named kernel with new headers (24.04 HWE 7.0.0-43 -> 26.04 7.0.0-43)
    # that build does not load. Only "dkms build --force" builds again. Both
    # steps share the time limit.
    if [[ -n "$force" ]]; then
        [[ "$limit" -gt 0 ]] && bcmd=(timeout -k 5 "$limit" "${bcmd[@]}")
        log_line "dkms build -m amneziawg -v ${SRC_VER} -k ${k} --force"
        if "${bcmd[@]}"; then rc=0; else rc=$?; fi
    fi
    if [[ "$rc" -eq 0 && "$limit" -gt 0 ]]; then
        left=$((limit - (SECONDS - t0)))
        if [[ "$left" -gt 0 ]]; then cmd=(timeout -k 5 "$left" "${cmd[@]}"); else rc=124; fi
    fi
    if [[ "$rc" -eq 0 ]]; then
        log_line "dkms install -m amneziawg -v ${SRC_VER} -k ${k}${force:+ --force}"
        if "${cmd[@]}"; then rc=0; else rc=$?; fi
    fi
    after=$(log_prints)
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        grep -qxF -- "$line" <<<"$before" && continue
        log="${line%%$'\t'*}"; break
    done <<<"$after"
    if [[ "$rc" -eq 0 ]] && has_module "$k"; then
        log_line "kernel ${k}: module built"
        return 0
    fi
    if [[ "$limit" -gt 0 && ( "$rc" -eq 124 || "$rc" -eq 137 ) ]]; then
        log_line "kernel ${k}: NOT built: the build did not finish within ${limit} s" >&2
    elif [[ -n "$log" ]] && grep -q "setup_udp_tunnel_sock.*incompatible pointer type" "$log" 2>/dev/null; then
        log_line "kernel ${k}: NOT built ${KNOWN_ISSUE}: kernel 7.0 changed setup_udp_tunnel_sock and this module source does not handle it (see ADVANCED.md, kernel-70-backport-adv); log: ${log}" >&2
    elif [[ -n "$log" ]]; then
        log_line "kernel ${k}: NOT built (dkms rc=${rc}); log: ${log}" >&2
    else
        log_line "kernel ${k}: NOT built (dkms rc=${rc}); no new or changed make.log found for this attempt" >&2
    fi
    if has_module "$k"; then
        log_line "kernel ${k}: a module from an earlier build is still on disk" >&2
    fi
    return 1
}

# Stamp: written only when the source is prepared, every target has the
# module on disk, depmod passed for each and no build failed in this run;
# otherwise the old one is removed so it cannot suppress the next attempt.
# Lock held by the caller.
stamp_state() {
    local k m s
    s="v2 src=${SRC_VER}:${SRC_DIR}:$(src_sha)"
    for k in "${TARGETS[@]}"; do
        m=$(stat -c '%Y' "${MODULES_DIR}/${k}/build" 2>/dev/null || true)
        s+=" ${k}:${m}"
    done
    printf '%s' "$s"
}
stamp_write() {
    local tmp=""
    if ! mkdir -p -- "$STAMP_DIR" 2>/dev/null || ! tmp=$(mktemp "${STAMP_DIR}/.stamp.XXXXXX" 2>/dev/null); then
        log_line "WARN: cannot write ${STAMP_FILE}" >&2; return 0
    fi
    if printf '%s\n' "$1" > "$tmp" 2>/dev/null && mv -f -- "$tmp" "$STAMP_FILE" 2>/dev/null; then return 0; fi
    rm -f -- "$tmp" 2>/dev/null || :
    log_line "WARN: cannot write ${STAMP_FILE}" >&2
}
stamp_clear() {
    if [[ -e "$STAMP_FILE" || -L "$STAMP_FILE" ]] && ! rm -f -- "$STAMP_FILE" 2>/dev/null; then
        log_line "WARN: cannot remove ${STAMP_FILE}" >&2
    fi
}

# Package and source snapshot: a change between two snapshots means apt or
# dpkg touched the module source while we worked.
snapshot() {
    printf '%s|%s' "$(src_sha)" \
        "$(dpkg-query -W -f='${Version} ${Status}' amneziawg-dkms 2>/dev/null || true)"
}

# Prepare the source (sets PREP_FAILED), then build every target that has
# no module and refresh the module index of every target that has one
# (sets BUILD_FAILED). Lock held by the caller.
BUILD_FAILED=0 PREP_FAILED=0
prepare_source() {
    local cfg
    PREP_FAILED=0
    # Strip the deprecated REMAKE_INITRD directive (noisy on modern DKMS).
    for cfg in "${DKMS_DIR}"/amneziawg/*/source/dkms.conf; do
        [[ -f "$cfg" ]] || continue
        sed -i '/^REMAKE_INITRD=/d' "$cfg" 2>/dev/null || log_line "WARN: cannot edit ${cfg} (REMAKE_INITRD left in place)" >&2
    done
    kmod_prepare || PREP_FAILED=1
}
build_targets() {
    local k
    BUILD_FAILED=0
    for k in "${TARGETS[@]}"; do
        if ! has_module "$k" && ! build_kernel "$k"; then BUILD_FAILED=1; continue; fi
        # Also for a module left from an earlier run: a depmod that failed
        # then must not turn into a cached success now.
        if ! depmod -a "$k"; then
            log_line "WARN: depmod -a ${k} failed" >&2; BUILD_FAILED=1
        fi
    done
}

all_targets_have_module() {
    local k
    for k in "${TARGETS[@]}"; do has_module "$k" || return 1; done
    return 0
}

# ---- modes ----

mode_hook() {
    local rc=0 lrc=0 state
    if ! command -v dkms >/dev/null 2>&1; then
        log_line "WARN: dkms is not installed - nothing to do"
        exit 0
    fi
    kmod_lock 0 || lrc=$?
    if [[ "$lrc" -eq 1 ]]; then
        # Busy: another job (a repair, the boot unit) is on it. Do nothing and
        # leave the stamp alone; the next apt run or the boot repeats.
        log_line "another AmneziaWG module job is running; skipped"
        exit 0
    fi
    if [[ "$lrc" -ne 0 ]]; then
        # Nobody can hold an unusable lock, so the stamp is ours to drop.
        lock_unusable; stamp_clear; exit 1
    fi
    kmod_source 1 || rc=$?
    if [[ "$rc" -eq 1 ]]; then exit 0; fi
    if [[ "$rc" -ne 0 ]]; then stamp_clear; exit 1; fi
    collect_targets
    if [[ ${#TARGETS[@]} -eq 0 ]]; then
        log_line "WARN: no ${MODULES_DIR}/*/build directories, kernel headers missing"
        exit 0
    fi
    state=$(stamp_state)
    if [[ ! -e "$DISABLED_MARK" ]] && [[ "$(awg_kmod_compat_fix check "$SRC_DIR" 2>/dev/null || true)" != base ]] \
            && [[ -f "$STAMP_FILE" && "$(cat "$STAMP_FILE" 2>/dev/null || true)" == "$state" ]] \
            && all_targets_have_module; then
        exit 0
    fi
    prepare_source
    build_targets
    if [[ "$PREP_FAILED" -eq 0 && "$BUILD_FAILED" -eq 0 ]] && all_targets_have_module; then
        stamp_write "$(stamp_state)"
    else
        stamp_clear; rc=1
    fi
    log_line "done (rc=${rc})"
    exit "$rc"
}

# Boot: the running kernel only. Every step is bounded by what is left of
# a 280 s budget, so the helper reports before systemd's 300 s limit stops
# it. Other kernels are built by the hook and --repair. Never writes the
# stamp.
mode_systemd() {
    local k deadline left lrc=0 built=0 before="" after=""
    PROBE_RAN=0
    k=$(uname -r)
    deadline=$((SECONDS + BOOT_BUDGET))
    # 0 loaded; 1 modprobe ran and the module is not loaded; 3 no time left.
    try_load() {
        left=$((deadline - SECONDS))
        if [[ "$left" -le 5 ]]; then
            log_line "ERROR: the boot time budget is used up; modprobe not attempted" >&2; return 3
        fi
        PROBE_RAN=1
        log_line "modprobe amneziawg"
        local prc=0
        timeout -k 5 "$left" modprobe amneziawg 2>&1 || prc=$?
        if [[ "$prc" -eq 0 && -d "${SYS_MODULE_DIR}/amneziawg" ]]; then return 0; fi
        if [[ "$prc" -eq 124 || "$prc" -eq 137 ]]; then
            PROBE_RAN=0; log_line "ERROR: modprobe did not finish within ${left} s" >&2
        fi
        return 1
    }
    finish_boot() { # the final verdict
        if [[ -d "${SYS_MODULE_DIR}/amneziawg" ]]; then log_line "amneziawg module loaded for ${k}"; exit 0; fi
        if [[ "$PROBE_RAN" -eq 1 ]] && has_module "$k"; then
            log_line "ERROR: modprobe amneziawg failed for ${k} although the module file is on disk (one possible cause: Secure Boot rejected its signature)" >&2
        elif ! has_module "$k"; then
            log_line "ERROR: no AmneziaWG module for the running kernel ${k}; see the lines above" >&2
        else
            log_line "ERROR: the module for ${k} was not loaded; see the lines above" >&2
        fi
        exit 1
    }
    if has_module "$k" && try_load; then finish_boot; fi
    if ! command -v dkms >/dev/null 2>&1; then
        log_line "ERROR: dkms is not installed; cannot build the module for ${k}" >&2; finish_boot
    fi
    left=$((deadline - SECONDS)); [[ "$left" -gt 20 ]] && left=20
    if [[ "$left" -le 0 ]]; then
        log_line "ERROR: the boot time budget is used up; not building for ${k}" >&2; finish_boot
    fi
    kmod_lock "$left" || lrc=$?
    if [[ "$lrc" -eq 1 ]]; then
        log_line "ERROR: another AmneziaWG module job held the lock for ${left} s; not building for ${k} now" >&2
        try_load || :; finish_boot
    elif [[ "$lrc" -ne 0 ]]; then
        lock_unusable; try_load || :; finish_boot
    fi
    if ! require_dpkg_idle; then try_load || :; finish_boot; fi
    lrc=0; kmod_source 1 || lrc=$?
    if [[ "$lrc" -eq 1 ]]; then
        log_line "ERROR: no AmneziaWG DKMS source is registered; cannot build for ${k}" >&2
        try_load || :; finish_boot
    elif [[ "$lrc" -ne 0 ]]; then
        try_load || :; finish_boot
    fi
    left=$((deadline - SECONDS))
    if [[ "$left" -ge 60 ]]; then
        # A child under timeout (it normally takes well under a second), so a
        # stalled step cannot eat the budget; it runs under this process's
        # lock and does not take it again.
        if ! AWG_KMOD_LOCK_FD="$LOCK_FD" timeout -k 5 20 "$0" --prepare-locked; then
            log_line "WARN: preparing the source failed or did not finish within 20 s" >&2
        fi
    else
        log_line "WARN: not enough of the boot time budget left to prepare the source" >&2
    fi
    if ! require_dpkg_idle; then try_load || :; finish_boot; fi
    before=$(snapshot)
    left=$((deadline - SECONDS - 15))
    if has_module "$k"; then
        # On disk but did not load: one forced rebuild if time allows.
        if [[ "$left" -ge 90 ]]; then
            build_kernel "$k" "$left" --force && built=1
        else
            log_line "WARN: not enough of the boot time budget left to rebuild the module for ${k}" >&2
        fi
    elif [[ "$left" -ge 30 ]]; then
        build_kernel "$k" "$left" && built=1
    else
        log_line "ERROR: not enough of the boot time budget left to build the module for ${k}" >&2
    fi
    after=$(snapshot)
    if [[ "$before" != "$after" ]]; then
        log_line "ERROR: the module source or the amneziawg-dkms package changed during the build; the result is not trusted" >&2
        try_load || :
        exit 1
    fi
    if [[ "$built" -eq 1 ]]; then
        left=$((deadline - SECONDS))
        if [[ "$left" -le 5 ]] || ! timeout -k 5 "$left" depmod -a "$k"; then
            log_line "WARN: depmod -a ${k} failed or ran out of time" >&2
        fi
    fi
    try_load || :
    finish_boot
}

# Outside apt: fix the source, build for every kernel with headers that
# lacks the module and refresh the module index of all of them. The running
# kernel's module, on disk but not loaded, is loaded; one that does not load
# is built again (--force) and loaded once more, and if it still does not
# load, that is a failure (exit 1): a rebuild does not fix that cause.
# 0 all done; 1 the running kernel has its module but something else failed
# (the source fix, another kernel, depmod); 2 the running kernel has none,
# or the job could not run.
mode_repair() {
    local before after cur k rc=0 lrc=0 mout="" mrc=0
    cur=$(uname -r)
    command -v dkms >/dev/null 2>&1 || { log_line "ERROR: dkms is not installed" >&2; exit 2; }
    require_dpkg_idle || exit 2
    kmod_lock 600 || lrc=$?
    if [[ "$lrc" -eq 1 ]]; then log_line "ERROR: another AmneziaWG module job held the lock for 600 s" >&2; exit 2; fi
    if [[ "$lrc" -ne 0 ]]; then lock_unusable; exit 2; fi
    # Checked again under the lock: apt may have started while we waited.
    require_dpkg_idle || exit 2
    kmod_source 0 || rc=$?
    if [[ "$rc" -eq 1 ]]; then log_line "ERROR: no AmneziaWG DKMS source is registered" >&2; exit 2; fi
    if [[ "$rc" -ne 0 ]]; then stamp_clear; exit 2; fi
    collect_targets
    prepare_source
    require_dpkg_idle || { stamp_clear; exit 2; }
    # Snapshot after our own change to compat.h and before the builds: any
    # difference afterwards is apt or dpkg working on the source meanwhile.
    before=$(snapshot)
    build_targets
    # The running kernel's module is on disk but does not load: DKMS kept a
    # build made against other headers of a kernel with the same name (24.04
    # HWE -> 26.04, both 7.0.0-43). The boot path rebuilds it; repair-module
    # must too, or it only reports the failure.
    # modprobe's own words (Exec format error, Key was rejected) are the reason:
    # they go to the log, one line.
    if has_module "$cur" && [[ ! -d "${SYS_MODULE_DIR}/amneziawg" ]]; then
        if mout=$(timeout -k 5 60 modprobe amneziawg 2>&1); then mrc=0; else mrc=$?; fi
        if [[ "$mrc" -ne 0 ]]; then
            log_line "kernel ${cur} (running): modprobe amneziawg failed (rc=${mrc})${mout:+: ${mout//$'\n'/ }}" >&2
            log_line "kernel ${cur} (running): module on disk does not load; building it again"
            if ! build_kernel "$cur" 0 --force; then
                BUILD_FAILED=1
            elif ! depmod -a "$cur"; then
                log_line "WARN: depmod -a ${cur} failed" >&2; BUILD_FAILED=1
            elif mout=$(timeout -k 5 60 modprobe amneziawg 2>&1); then
                log_line "kernel ${cur} (running): the rebuilt module loads"
            else
                mrc=$?
                log_line "kernel ${cur} (running): the rebuilt module does not load either (rc=${mrc})${mout:+: ${mout//$'\n'/ }}; a rebuild does not fix this (a Secure Boot signature, a blacklist): see journalctl -k" >&2
                BUILD_FAILED=1
            fi
        fi
    fi
    after=$(snapshot)
    if [[ "$before" != "$after" ]]; then
        log_line "ERROR: the module source or the amneziawg-dkms package changed while the module was built; result not counted, run again after apt finishes" >&2
        stamp_clear; exit 2
    fi
    if [[ "$PREP_FAILED" -eq 0 && "$BUILD_FAILED" -eq 0 && ${#TARGETS[@]} -gt 0 ]] && all_targets_have_module; then
        stamp_write "$(stamp_state)"
    else
        stamp_clear
    fi
    [[ ${#TARGETS[@]} -gt 0 ]] || log_line "WARN: no kernel has headers installed (${MODULES_DIR}/*/build); nothing was built" >&2
    for k in "${TARGETS[@]}"; do
        [[ "$k" == "$cur" ]] && continue
        if has_module "$k"; then log_line "kernel ${k}: module on disk"; else log_line "kernel ${k}: NO module on disk" >&2; fi
    done
    if ! has_module "$cur"; then log_line "kernel ${cur} (running): NO module on disk" >&2; exit 2; fi
    log_line "kernel ${cur} (running): module on disk"
    if [[ "$PREP_FAILED" -ne 0 || "$BUILD_FAILED" -ne 0 ]]; then exit 1; fi
    exit 0
}

# Internal (the boot path's child under timeout): fix the source under the
# lock the parent holds. Not for direct use.
mode_prepare_locked() {
    local n="${AWG_KMOD_LOCK_FD:-}"
    # Internal: --systemd runs it as a child and passes the descriptor of the
    # lock it holds. Proof that this is that lock: the descriptor is the lock
    # file, and flock on it succeeds at once (the lock is held through that
    # very open file; a fresh one would find it taken). This stops a manual
    # call that would bypass the lock and the dpkg check; it is not a guard
    # against root deliberately passing a descriptor of its own.
    if [[ ! "$n" =~ ^[0-9]+$ ]] || [[ ! "/dev/fd/$n" -ef "${LOCK_DIR}/kmod.lock" ]] \
            || ! flock -n "$n" 2>/dev/null; then
        log_line "ERROR: --prepare-locked is internal (run by --systemd under its lock); use --prepare" >&2
        exit 2
    fi
    kmod_source 1 || exit 1
    kmod_prepare || exit 1
    exit 0
}

# Outside apt: fix the source only, no build. 0 done or nothing to fix.
mode_prepare() {
    local rc=0 lrc=0
    require_dpkg_idle || exit 1
    kmod_lock 600 || lrc=$?
    if [[ "$lrc" -eq 1 ]]; then log_line "ERROR: another AmneziaWG module job held the lock for 600 s" >&2; exit 1; fi
    if [[ "$lrc" -ne 0 ]]; then lock_unusable; exit 1; fi
    require_dpkg_idle || exit 1
    kmod_source 0 || rc=$?
    if [[ "$rc" -eq 1 ]]; then log_line "no AmneziaWG DKMS source is registered; nothing to prepare"; exit 0; fi
    if [[ "$rc" -ne 0 ]]; then exit 1; fi
    prepare_source
    exit "$PREP_FAILED"
}

# dpkg's view of a kernel image file. Sets IMG_STATE:
#   installed - every package that owns it is configured
#   pending   - an owner is not configured, or its status query failed
#               (IMG_QFAIL=1 then: --finish counts it as unfinished, --status
#               as unknown)
#   unowned   - dpkg owns no such path ("no path found" is its own message)
#   noowner   - dpkg -S answered, but with no owner record (diversions only)
#   error     - dpkg -S failed
# IMG_MSG keeps dpkg -S output for the caller's message. dpkg -S exits 1
# both for "no owner" and for a failed lookup, hence the message test. One
# record per line: "pkg[:arch][, pkg[:arch]...]: <path>", plus diversion
# records that name no owner.
IMG_STATE="" IMG_MSG="" IMG_QFAIL=0
image_state() { # image file
    local f="$1" own line pkg s recs=0
    IMG_STATE=installed; IMG_MSG=""; IMG_QFAIL=0
    if ! own=$(LC_ALL=C dpkg -S "$f" 2>&1); then
        IMG_MSG="$own"
        if [[ "$own" == *"no path found matching pattern"* ]]; then IMG_STATE=unowned; else IMG_STATE=error; fi
        return 0
    fi
    IMG_MSG="$own"
    while IFS= read -r line; do
        case "$line" in "diversion by "*|"local diversion "*|"") continue ;; esac
        [[ "$line" == *": $f" ]] || continue
        recs=$((recs + 1))
        line="${line%": $f"}"
        for pkg in ${line//,/ }; do
            if ! s=$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null); then IMG_QFAIL=1; s=""; fi
            [[ "$s" == *" installed" ]] || IMG_STATE=pending
        done
    done <<<"$own"
    if [[ "$recs" -eq 0 ]]; then IMG_STATE=noowner; fi
    return 0
}

# Outside apt; the caller runs it only after a successful --repair. Finishes
# the unfinished packages (dpkg --configure -a), unless that would make a
# kernel bootable that has no AmneziaWG module: configuring a kernel image
# package builds its initramfs and adds it to the boot loader, usually as
# the default. Kernel images that dpkg has already configured are bootable
# anyway and are only reported. The owner of each /boot/vmlinuz-* is asked
# from dpkg; an image dpkg does not know is not touched by configuring.
mode_finish() {
    local audit f rel st pkg imgs err lst state k crc pending_n=0
    local -a missing=() idle=() had=() never=() nofix=() lost=() still=()
    local -A seen=()
    require_dpkg_idle || exit 1
    # dpkg --audit prints the problems and still exits 0; non-zero means the
    # audit itself did not run.
    if ! audit=$(dpkg --audit 2>/dev/null); then
        log_line "ERROR: dpkg --audit failed ($(LC_ALL=C dpkg --audit 2>&1 >/dev/null | tail -n 2 | tr '\n' ' ')); cannot tell which packages are unfinished" >&2
        exit 1
    fi
    if [[ -z "$audit" ]]; then log_line "packages: nothing left to configure (dpkg --audit is empty)"; exit 0; fi
    log_line "packages: dpkg --audit reports unfinished packages"
    if [[ ! -d "$BOOT_DIR" || ! -r "$BOOT_DIR" || ! -x "$BOOT_DIR" ]]; then
        log_line "ERROR: cannot list kernels in ${BOOT_DIR}; dpkg --configure -a not run" >&2; exit 1
    fi
    for f in "${BOOT_DIR}"/vmlinuz-*; do
        [[ -e "$f" ]] || continue
        rel="${f##*/vmlinuz-}"; seen["$rel"]=1
        image_state "$f"
        case "$IMG_STATE" in
            unowned)
                log_line "kernel ${rel}: image not owned by a package; configuring does not change it"
                continue ;;
            error)
                log_line "ERROR: cannot ask dpkg who owns ${f}: ${IMG_MSG}; dpkg --configure -a not run" >&2
                exit 1 ;;
            noowner)
                # An answer with no owner record is not "configured".
                log_line "ERROR: dpkg -S ${f} named no owning package (${IMG_MSG//$'\n'/; }); dpkg --configure -a not run" >&2
                exit 1 ;;
        esac
        # A failed status query counts as unfinished: configuring is what is
        # being decided here, and "unknown" must not let it through.
        st="$IMG_STATE"
        if [[ "$st" == pending ]]; then
            pending_n=$((pending_n + 1))
            if has_module "$rel"; then
                log_line "kernel ${rel} (to be configured): AmneziaWG module on disk (loading it in that kernel is not tested here)"
            else
                missing+=("$rel")
            fi
        elif ! has_module "$rel"; then
            idle+=("$rel")
        fi
    done
    # The same question from dpkg's side, so an unfinished image that the
    # directory does not show (say, a /boot mounted over the one the package
    # was unpacked to) is not missed: every linux-image-* package that is not
    # configured and ships a /boot/vmlinuz-* file. Metapackages ship none.
    # Only stdout is parsed: a warning on stderr is not a package line.
    if ! imgs=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'linux-image-*' 2>/dev/null); then
        err=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'linux-image-*' 2>&1 >/dev/null || true)
        if [[ "$err" == *"no packages found matching"* ]]; then
            imgs=""
        else
            log_line "ERROR: cannot list the kernel image packages: ${err:-the query failed without a message; run this again}; dpkg --configure -a not run" >&2
            exit 1
        fi
    fi
    while read -r pkg _ _ state; do
        [[ -n "$pkg" ]] || continue
        case "$state" in installed|not-installed|config-files) continue ;; esac
        if ! lst=$(dpkg -L "$pkg" 2>/dev/null); then
            log_line "ERROR: cannot list the files of ${pkg}; dpkg --configure -a not run" >&2
            exit 1
        fi
        f=$(grep -m1 '^/boot/vmlinuz-' <<<"$lst" || true)
        [[ -n "$f" ]] || continue
        rel="${f##*/vmlinuz-}"
        [[ -z "${seen[$rel]:-}" ]] || continue
        seen["$rel"]=1
        pending_n=$((pending_n + 1))
        if has_module "$rel"; then
            log_line "kernel ${rel} (to be configured, not seen in ${BOOT_DIR}): AmneziaWG module on disk"
        else
            missing+=("$rel")
        fi
    done <<<"$imgs"
    if [[ ${#idle[@]} -gt 0 ]]; then
        log_line "WARN: already configured kernel(s) without the AmneziaWG module: ${idle[*]}; booting one of them leaves the server without the tunnel" >&2
    fi
    if [[ ${#missing[@]} -gt 0 ]]; then
        log_line "unfinished kernel(s) without the AmneziaWG module: ${missing[*]}" >&2
        log_line "dpkg --configure -a NOT run: it would make such a kernel bootable, usually as the default, with no tunnel. Install its headers if they are missing and run the repair again (build errors, if any, are above), or remove that kernel." >&2
        exit 1
    fi
    # Quiet: a broken headers link was already reported by --repair.
    collect_targets 2>/dev/null
    for k in "${TARGETS[@]}"; do if has_module "$k"; then had+=("$k"); else never+=("$k"); fi; done
    log_line "dpkg --configure -a"
    if ! DEBIAN_FRONTEND=noninteractive dpkg --configure -a --force-confdef --force-confold; then
        log_line "ERROR: dpkg --configure -a failed; see the messages above" >&2; exit 1
    fi
    if ! audit=$(dpkg --audit 2>/dev/null); then
        log_line "ERROR: dpkg --audit failed after dpkg --configure -a ($(LC_ALL=C dpkg --audit 2>&1 >/dev/null | tail -n 2 | tr '\n' ' '))" >&2
        exit 1
    fi
    if [[ -n "$audit" ]]; then
        log_line "ERROR: packages are still unfinished after dpkg --configure -a:" >&2
        printf '%s\n' "$audit" >&2
        exit 1
    fi
    # Configuring can take a module away: when amneziawg-dkms itself was
    # unfinished, its postinst deletes the module from the DKMS tree for
    # every kernel and builds it back only for the running one. Our apt hook
    # does not run here (DPkg::Post-Invoke fires only when apt calls dpkg),
    # so the build pass runs once more, as a child that takes the lock itself.
    # Only a module that configuring took away counts: a kernel that had none
    # before (the installer's fallback runs --finish after a --repair that
    # exited 1) is not this step's failure.
    for k in "${had[@]}"; do has_module "$k" || lost+=("$k"); done
    if [[ ${#lost[@]} -gt 0 ]]; then
        log_line "dpkg --configure -a removed the module of: ${lost[*]}; building it again (--repair)"
        crc=0; "$0" --repair || crc=$?
        for k in "${lost[@]}"; do has_module "$k" || still+=("$k"); done
        if [[ ${#still[@]} -gt 0 ]]; then
            log_line "ERROR: packages are configured, but the module did not build again for: ${still[*]}; see the messages above and run the repair again" >&2
            exit 1
        fi
        # Exit 2 means the pass did not count its result (the source or the
        # package changed under it, the lock or dpkg was busy), and anything
        # above 2 is not its verdict at all: modules on disk prove nothing
        # then. Exit 1 also comes from a kernel that had no module before
        # configuring and still has none, which is not this step's failure;
        # with no such kernel it is a real one (the source fix or depmod).
        for k in "${never[@]}"; do has_module "$k" || nofix+=("$k"); done
        if [[ "$crc" -ge 2 || ( "$crc" -eq 1 && ${#nofix[@]} -eq 0 ) ]]; then
            log_line "ERROR: packages are configured, but the build pass after them failed (exit ${crc}); see the messages above and run the repair again" >&2
            exit 1
        fi
        # A kernel that still has no module excuses exit 1 only for itself: the
        # module index of every kernel that lost the module is refreshed here
        # (idempotent), so a depmod failure there is not hidden behind it.
        for k in "${lost[@]}"; do
            if ! depmod -a "$k"; then
                log_line "ERROR: packages are configured, but depmod -a ${k} failed after the rebuild; see the messages above and run the repair again" >&2
                exit 1
            fi
        done
        [[ "$crc" -eq 0 ]] || log_line "WARN: the build pass after configuring exited with code ${crc} (still no module: ${nofix[*]}); the kernels that lost the module have it again" >&2
    fi
    if [[ "$pending_n" -gt 0 ]]; then
        log_line "packages: configured; the configured kernel(s) are now in the boot loader. A working tunnel now does not prove the new kernel will load the module."
    else
        log_line "packages: configured"
    fi
    exit 0
}

# Read-only facts for manage and the installer: no lock, no dpkg check,
# nothing changed. Machine records on stdout, one per line, key=value;
# everything else on stderr. Not an atomic snapshot: apt running meanwhile
# can mix states, which is why the trailer carries the time. Exit 0 only
# with complete=1 (every probe worked); partial records are printed anyway.
# Later versions only add records and keys; readers skip unknown ones.
#   path kind=<ppa|prebuilt|pinned|none|refused> reason=<word>
#   source state=<base|patched|foreign|absent|unsafe|none|ambiguous|unknown> version=<v|-> fix=<enabled|disabled>
#   kernel release=<r> running=<0|1> image=<0|1> module=<1|0|unknown> headers=<ok|missing|broken> package=<installed|unfinished|unowned|none|unknown>
#   module loaded=<0|1>
#   packages audit=<empty|unfinished|failed>
#   status complete=<0|1> time=<epoch>
# kind repeats the installer's --repair-module admission: an installed
# prebuilt module package is prebuilt; no amneziawg-dkms is none; a held one
# is pinned (the pinned path and the ARM prebuilt hold it); no dkms,
# not exactly one canonical registration, or a dkms.conf another package
# owns is refused; any failed query is refused reason=query.
mode_status() {
    local complete=1 kind="" reason="-" q err s cur f rel lst pkg state pk im
    local -A seen=()
    local -a krecs=()
    ok_token() { [[ "$1" =~ ^[A-Za-z0-9._+~-]+$ ]]; }
    # path
    if q=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'amneziawg-kmod-*' 2>/dev/null); then
        if awk '$NF != "not-installed" && $NF != "config-files" {f=1} END {exit !f}' <<<"$q"; then kind=prebuilt; fi
    else
        err=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'amneziawg-kmod-*' 2>&1 >/dev/null || true)
        [[ "$err" == *"no packages found matching"* ]] || { kind=refused; reason=query; }
    fi
    if [[ -z "$kind" ]]; then
        if s=$(LC_ALL=C dpkg-query -W -f='${Status}' amneziawg-dkms 2>/dev/null); then
            case "${s##* }" in not-installed|config-files) kind=none ;; esac
            if [[ -z "$kind" && "${s%% *}" == hold ]]; then kind=pinned; fi
        else
            err=$(LC_ALL=C dpkg-query -W -f='${Status}' amneziawg-dkms 2>&1 >/dev/null || true)
            if [[ "$err" == *"no packages found matching"* ]]; then kind=none; else kind=refused; reason=query; fi
        fi
    fi
    if [[ -z "$kind" ]]; then
        if ! q=$(apt-mark showhold 2>/dev/null); then kind=refused; reason=query
        elif grep -qxF amneziawg-dkms <<<"$q"; then kind=pinned; fi
    fi
    if [[ -z "$kind" ]] && ! command -v dkms >/dev/null 2>&1; then kind=refused; reason=nodkms; fi
    # source (classified on every path: on the pinned one it is informative)
    local src_state=unknown src_ver=- src_rc=0 fix=enabled
    [[ -e "$DISABLED_MARK" ]] && fix=disabled
    # Root passes -r/-x tests on any directory, and a glob cannot tell an
    # empty directory from a failed readdir: ask find, which fails loudly.
    if [[ -e "${DKMS_DIR}/amneziawg" ]] && ! LC_ALL=C find -H "${DKMS_DIR}/amneziawg" -mindepth 1 -maxdepth 2 >/dev/null 2>&1; then
        complete=0
        if [[ -z "$kind" ]]; then kind=refused; reason=query; fi
    else
        kmod_source 1 >&2 || src_rc=$?
        case "$src_rc" in
            0)  src_ver="$SRC_VER"
                s=$(awg_kmod_compat_fix check "$SRC_DIR" 2>/dev/null || true)
                case "$s" in base|patched|foreign|absent|unsafe) src_state="$s" ;; *) complete=0 ;; esac ;;
            1)  src_state=none; if [[ -z "$kind" ]]; then kind=refused; reason=noreg; fi ;;
            # Several registrations or a broken one: which source is meant
            # is not known - an unknown, not a fact.
            *)  src_state=ambiguous; complete=0; if [[ -z "$kind" ]]; then kind=refused; reason=ambiguous; fi ;;
        esac
        ok_token "$src_ver" || { src_ver=-; complete=0; }
    fi
    if [[ -z "$kind" ]]; then
        # Every owner record of dkms.conf must name amneziawg-dkms.
        if ! q=$(LC_ALL=C dpkg -S "${SRC_DIR}/dkms.conf" 2>&1); then
            kind=refused
            if [[ "$q" == *"no path found matching pattern"* ]]; then reason=owner; else reason=query; fi
        else
            local recs=0 bad=0 line
            while IFS= read -r line; do
                case "$line" in "diversion by "*|"local diversion "*|"") continue ;; esac
                [[ "$line" == *": ${SRC_DIR}/dkms.conf" ]] || continue
                recs=$((recs + 1)); line="${line%": ${SRC_DIR}/dkms.conf"}"
                for pkg in ${line//,/ }; do [[ "${pkg%%:*}" == amneziawg-dkms ]] || bad=1; done
            done <<<"$q"
            if [[ "$recs" -eq 0 || "$bad" -eq 1 ]]; then kind=refused; reason=owner; else kind=ppa; fi
        fi
    fi
    [[ "$kind" == refused && "$reason" == query ]] && complete=0
    printf 'path kind=%s reason=%s\n' "$kind" "$reason"
    printf 'source state=%s version=%s fix=%s\n' "$src_state" "$src_ver" "$fix"
    # kernels: images in /boot, unfinished image packages from dpkg's side,
    # and the running kernel always
    kernel_rec() { # release image package
        local r="$1" h m b="${MODULES_DIR}/$1/build" run=0
        [[ "$r" == "$cur" ]] && run=1
        m=$(module_probe "$r"); [[ "$m" == unknown ]] && complete=0
        if [[ -d "$b" ]]; then h=ok; elif [[ -e "$b" || -L "$b" ]]; then h=broken; else h=missing; fi
        [[ "$3" == unknown ]] && complete=0
        krecs+=("kernel release=${r} running=${run} image=$2 module=${m} headers=${h} package=$3")
    }
    cur=$(uname -r)
    if ! ok_token "$cur"; then log_line "WARN: running kernel name has unexpected characters; not reported" >&2; complete=0; cur=""; fi
    # find, not a glob: a failed readdir must not read as "no kernels"; -H
    # walks a /boot that is a symlink (plain find would list nothing there).
    local bl=""
    if [[ ! -d "$BOOT_DIR" ]] || ! bl=$(LC_ALL=C find -H "$BOOT_DIR" -mindepth 1 -maxdepth 1 -name 'vmlinuz-*' -print 2>/dev/null); then
        log_line "WARN: cannot list kernels in ${BOOT_DIR}" >&2; complete=0
    else
        bl=$(LC_ALL=C sort <<<"$bl")
        while IFS= read -r f; do
            [[ -n "$f" && -e "$f" ]] || continue
            rel="${f##*/vmlinuz-}"
            if ! ok_token "$rel"; then log_line "WARN: kernel image name with unexpected characters skipped" >&2; complete=0; continue; fi
            [[ -z "${seen[$rel]:-}" ]] || continue
            seen["$rel"]=1
            image_state "$f"
            case "$IMG_STATE" in
                installed) pk=installed ;;
                pending)   pk=unfinished ;;
                unowned)   pk=unowned ;;
                *)         pk=unknown ;;
            esac
            [[ "$IMG_QFAIL" -eq 1 ]] && pk=unknown
            kernel_rec "$rel" 1 "$pk"
        done <<<"$bl"
    fi
    if ! q=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'linux-image-*' 2>/dev/null); then
        err=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'linux-image-*' 2>&1 >/dev/null || true)
        q=""; [[ "$err" == *"no packages found matching"* ]] || { log_line "WARN: cannot list the kernel image packages" >&2; complete=0; }
    fi
    while read -r pkg _ _ state; do
        [[ -n "$pkg" ]] || continue
        case "$state" in installed|not-installed|config-files) continue ;; esac
        if ! lst=$(dpkg -L "$pkg" 2>/dev/null); then log_line "WARN: cannot list the files of ${pkg}" >&2; complete=0; continue; fi
        f=$(grep -m1 '^/boot/vmlinuz-' <<<"$lst" || true)
        [[ -n "$f" ]] || continue
        rel="${f##*/vmlinuz-}"
        ok_token "$rel" || { complete=0; continue; }
        [[ -z "${seen[$rel]:-}" ]] || continue
        seen["$rel"]=1
        kernel_rec "$rel" 0 unfinished
    done <<<"$q"
    if [[ -n "$cur" && -z "${seen[$cur]:-}" ]]; then
        seen["$cur"]=1
        kernel_rec "$cur" 0 none
    fi
    [[ ${#krecs[@]} -eq 0 ]] || printf '%s\n' "${krecs[@]}"
    im=0; [[ -d "${SYS_MODULE_DIR}/amneziawg" ]] && im=1
    printf 'module loaded=%s\n' "$im"
    if ! q=$(dpkg --audit 2>/dev/null); then
        printf 'packages audit=failed\n'; complete=0
    elif [[ -z "$q" ]]; then
        printf 'packages audit=empty\n'
    else
        printf 'packages audit=unfinished\n'
    fi
    printf 'status complete=%s time=%s\n' "$complete" "$(date +%s)"
    [[ "$complete" -eq 1 ]] && exit 0
    exit 1
}

# Deliberate rollback of the source fix (support use). The marker keeps
# every later run from applying it again until --enable. Modules already
# built are not rebuilt here.
mode_revert() {
    local out="" rc=0 lrc=0
    kmod_lock 600 || lrc=$?
    if [[ "$lrc" -eq 1 ]]; then log_line "ERROR: another AmneziaWG module job held the lock for 600 s" >&2; exit 1; fi
    if [[ "$lrc" -ne 0 ]]; then lock_unusable; exit 1; fi
    require_dpkg_idle || exit 1
    kmod_source 0 || rc=$?
    if [[ "$rc" -eq 1 ]]; then log_line "ERROR: no AmneziaWG DKMS source is registered; nothing to revert" >&2; exit 1; fi
    [[ "$rc" -eq 0 ]] || exit 1
    if ! out=$(AWG_KMOD_LOCK_HELD=1 awg_kmod_compat_fix revert "$SRC_DIR"); then
        log_line "ERROR: revert of ${SRC_DIR} failed: ${out:-no answer}" >&2; exit 1
    fi
    case "$out" in reverted|already) ;; *) log_line "ERROR: revert of ${SRC_DIR}: ${out}" >&2; exit 1 ;; esac
    if ! mkdir -p -- "$STAMP_DIR" 2>/dev/null || ! : > "$DISABLED_MARK" 2>/dev/null || [[ ! -f "$DISABLED_MARK" ]]; then
        log_line "ERROR: source reverted (${out}) but ${DISABLED_MARK} could not be written; the next run will apply the fix again" >&2
        exit 1
    fi
    stamp_clear
    log_line "source fix reverted (${out}) and disabled; modules already built are unchanged, rebuild them separately"
    exit 0
}

mode_enable() {
    local lrc=0
    kmod_lock 600 || lrc=$?
    if [[ "$lrc" -eq 1 ]]; then log_line "ERROR: another AmneziaWG module job held the lock for 600 s" >&2; exit 1; fi
    if [[ "$lrc" -ne 0 ]]; then lock_unusable; exit 1; fi
    if [[ -e "$DISABLED_MARK" ]] && ! rm -f -- "$DISABLED_MARK" 2>/dev/null; then
        log_line "ERROR: cannot remove ${DISABLED_MARK}" >&2; exit 1
    fi
    stamp_clear
    log_line "source fix enabled; the next run applies it"
    exit 0
}

case "$MODE" in
    --hook) mode_hook ;;
    --systemd) mode_systemd ;;
    --repair) mode_repair ;;
    --prepare) mode_prepare ;;
    --prepare-locked) mode_prepare_locked ;;
    --finish) mode_finish ;;
    --status) mode_status ;;
    --revert) mode_revert ;;
    --enable) mode_enable ;;
esac
exit 2
AWG_ENSURE_HELPER_EOF
    if ! bash -n "$_stage_helper" 2>/dev/null || [[ "$(tail -n 1 "$_stage_helper" 2>/dev/null)" != "exit 2" ]]; then
        rm -f "$_stage_helper"; die "The written amneziawg-ensure-module helper is incomplete or damaged (is the disk full?). The installed helper is untouched."
    fi
    chown root:root "$_stage_helper" 2>/dev/null || true
    chmod 0755 "$_stage_helper" \
        || { rm -f "$_stage_helper"; die "Failed to chmod helper."; }
    mv -f "$_stage_helper" /usr/local/sbin/amneziawg-ensure-module \
        || { rm -f "$_stage_helper"; die "Failed to deploy amneziawg-ensure-module helper."; }
    log "Helper /usr/local/sbin/amneziawg-ensure-module deployed."
}

# The helper's apt hook, logrotate config and systemd unit. Returns 1 if the
# unit could not be reloaded or enabled (step 2 only warns about it,
# --repair-module counts it as a failed stage).
_awg_deploy_ensure_units() {
    local _rc=0
    # v5.12.0: apt hook DPkg::Post-Invoke calls the helper after a kernel upgrade.
    mkdir -p /etc/apt/apt.conf.d
    local _stage_hook=/etc/apt/apt.conf.d/.99-amneziawg-post-kernel.new
    cat > "$_stage_hook" <<'AWG_APT_HOOK_EOF'
// amneziawg-installer (v5.12.0+): rebuild DKMS module after kernel upgrades.
// Generated by install_amneziawg.sh — do not edit; re-run the installer to refresh.
DPkg::Post-Invoke {"if [ -x /usr/local/sbin/amneziawg-ensure-module ]; then /usr/local/sbin/amneziawg-ensure-module --hook >>/var/log/amneziawg-ensure-module.log 2>&1 || true; fi";};
AWG_APT_HOOK_EOF
    chown root:root "$_stage_hook" 2>/dev/null || true
    chmod 0644 "$_stage_hook" \
        || { rm -f "$_stage_hook"; die "Failed to chmod apt hook."; }
    mv -f "$_stage_hook" /etc/apt/apt.conf.d/99-amneziawg-post-kernel \
        || { rm -f "$_stage_hook"; die "Failed to deploy apt hook."; }
    log "Apt hook 99-amneziawg-post-kernel installed (auto-rebuild on apt kernel upgrade)."

    # v5.12.0: logrotate config for /var/log/amneziawg-ensure-module.log
    mkdir -p /etc/logrotate.d
    local _stage_logrotate=/etc/logrotate.d/.amneziawg-ensure-module.new
    cat > "$_stage_logrotate" <<'AWG_LOGROTATE_EOF'
/var/log/amneziawg-ensure-module.log {
    weekly
    rotate 4
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
AWG_LOGROTATE_EOF
    chown root:root "$_stage_logrotate" 2>/dev/null || true
    chmod 0644 "$_stage_logrotate" \
        || { rm -f "$_stage_logrotate"; die "Failed to chmod logrotate config."; }
    mv -f "$_stage_logrotate" /etc/logrotate.d/amneziawg-ensure-module \
        || { rm -f "$_stage_logrotate"; die "Failed to deploy logrotate config."; }
    log "Logrotate config /etc/logrotate.d/amneziawg-ensure-module installed (weekly, rotate 4)."

    # v5.12.0 Phase 4: systemd unit guarantees the kernel module is built
    # and loaded BEFORE awg-quick@awg0 starts on every boot. Type=oneshot +
    # RemainAfterExit=yes + Before=awg-quick@awg0.service — the standard
    # pre-load pattern (after a kernel upgrade DKMS may need to rebuild on
    # the very first boot of the new kernel).
    log "Deploying systemd unit amneziawg-ensure-module.service..."
    mkdir -p /etc/systemd/system
    local _stage_unit=/etc/systemd/system/.amneziawg-ensure-module.service.new
    cat > "$_stage_unit" <<'AWG_SYSTEMD_UNIT_EOF'
[Unit]
Description=Ensure amneziawg kernel module is built and loaded
Documentation=https://github.com/bivlked/amneziawg-installer
Before=awg-quick@awg0.service
After=systemd-modules-load.service local-fs.target
ConditionPathExists=/usr/local/sbin/amneziawg-ensure-module

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/amneziawg-ensure-module --systemd
TimeoutStartSec=300
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
AWG_SYSTEMD_UNIT_EOF
    chown root:root "$_stage_unit" 2>/dev/null || true
    chmod 0644 "$_stage_unit" \
        || { rm -f "$_stage_unit"; die "Failed to chmod systemd unit."; }
    mv -f "$_stage_unit" /etc/systemd/system/amneziawg-ensure-module.service \
        || { rm -f "$_stage_unit"; die "Failed to deploy systemd unit."; }
    if ! systemctl daemon-reload; then
        log_warn "systemctl daemon-reload failed — the unit may not activate until reboot."
        _rc=1
    fi
    if ! systemctl enable amneziawg-ensure-module.service; then
        log_warn "Failed to enable amneziawg-ensure-module.service — boot-time auto-rebuild will not run."
        _rc=1
    fi
    if [[ "$_rc" -eq 0 ]]; then
        log "Systemd unit amneziawg-ensure-module.service installed and enabled (Before=awg-quick@awg0)."
    fi
    return "$_rc"
}

# _awg_deploy_ipopts_guard : protection against CVE-2026-98432 (a kernel
# use-after-free when parsing a TCP SYN with IP options; sshd always listens on
# the server). A rule in the raw table drops incoming IPv4 TCP packets that
# carry IP options (header longer than 5 words) - the same rule the Amnezia app
# sets. Legitimate TCP with IP options practically does not occur on the
# internet. UFW never flushes the raw table (neither reload nor disable), so the
# rule lives apart from it, and the unit amneziawg-ipopts-guard.service puts it
# back after a reboot. Deployed by step 4 and by --ipopts-guard. 0 - the rule
# is in place and the unit enabled, 1 - not (the reason is in the warning).
_awg_deploy_ipopts_guard() {
    local _h=/usr/local/sbin/amneziawg-ipopts-guard
    local _u=/etc/systemd/system/amneziawg-ipopts-guard.service
    local _sh=/usr/local/sbin/.amneziawg-ipopts-guard.new
    local _su=/etc/systemd/system/.amneziawg-ipopts-guard.service.new
    if ! command -v iptables >/dev/null 2>&1; then
        log_warn "The CVE-2026-98432 guard is not set: iptables is missing. Install the iptables package and run the installer with --ipopts-guard."
        return 1
    fi
    if ! mkdir -p /usr/local/sbin /etc/systemd/system; then
        log_warn "The CVE-2026-98432 guard is not set: could not create the directories for amneziawg-ipopts-guard."
        return 1
    fi
    if ! cat > "$_sh" <<'AWG_IPOPTS_HELPER_EOF'
#!/bin/sh
# amneziawg-ipopts-guard: drop incoming IPv4 TCP packets that carry IP options
# (CVE-2026-98432, use-after-free in the kernel TCP SYN path). Legitimate TCP
# with IP options practically does not occur on the internet.
# Generated by install_amneziawg.sh - do not edit; refresh with --ipopts-guard.
rule() {
    iptables -w 10 -t raw "$1" PREROUTING -p tcp -m u32 --u32 '0>>24&0xF=6:15' \
        -m comment --comment amneziawg-ipopts-guard -j DROP
}
# 0 - the rule is in place, 1 - it is not, 3 - iptables could not tell (its
# message goes to stderr). iptables exits 1 both for "no such rule" and for
# other problems, so the two are told apart by its message.
present() {
    err=$(rule -C 2>&1) && return 0
    case "$err" in *"does a matching rule exist"*) return 1 ;; esac
    printf '%s\n' "$err" >&2
    return 3
}
case "${1:-}" in
    start)
        present; rc=$?
        [ "$rc" -eq 0 ] && exit 0
        [ "$rc" -eq 1 ] || exit 3
        rule -I ;;
    stop)
        n=0
        while [ "$n" -lt 100 ] && rule -D 2>/dev/null; do
            n=$((n + 1))
        done
        present; rc=$?
        [ "$rc" -eq 1 ] && exit 0
        [ "$rc" -eq 0 ] && echo "amneziawg-ipopts-guard: the rule is still in place" >&2 && exit 1
        exit 3 ;;
    status)
        present ;;
    --version)
        echo "amneziawg-ipopts-guard 1" ;;
    *)
        echo "usage: amneziawg-ipopts-guard start|stop|status" >&2
        exit 2 ;;
esac
AWG_IPOPTS_HELPER_EOF
    then
        rm -f "$_sh"; log_warn "The CVE-2026-98432 guard is not set: could not write $_h."; return 1
    fi
    if ! sh -n "$_sh" || ! chmod 0755 "$_sh" || ! mv -f "$_sh" "$_h"; then
        rm -f "$_sh"; log_warn "The CVE-2026-98432 guard is not set: could not deploy $_h."; return 1
    fi
    if ! cat > "$_su" <<'AWG_IPOPTS_UNIT_EOF'
[Unit]
Description=Drop TCP packets with IPv4 options (CVE-2026-98432)
Documentation=https://github.com/bivlked/amneziawg-installer/blob/main/ADVANCED.md#ipopts-guard-adv
DefaultDependencies=no
Wants=network-pre.target
Before=network-pre.target shutdown.target
After=systemd-modules-load.service local-fs.target nftables.service
Conflicts=shutdown.target
ConditionPathExists=/usr/local/sbin/amneziawg-ipopts-guard

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=60
ExecStart=/usr/local/sbin/amneziawg-ipopts-guard start
ExecStop=/usr/local/sbin/amneziawg-ipopts-guard stop

[Install]
WantedBy=multi-user.target
AWG_IPOPTS_UNIT_EOF
    then
        rm -f "$_su"; log_warn "The CVE-2026-98432 guard is not set: could not write $_u."; return 1
    fi
    if ! chmod 0644 "$_su" || ! mv -f "$_su" "$_u"; then
        rm -f "$_su"; log_warn "The CVE-2026-98432 guard is not set: could not deploy $_u."; return 1
    fi
    if ! systemctl daemon-reload || ! systemctl enable amneziawg-ipopts-guard.service; then
        log_warn "The CVE-2026-98432 guard is not set or not updated: systemd did not accept the unit amneziawg-ipopts-guard.service (daemon-reload or enable)."
        return 1
    fi
    # Not restart: it would remove the rule (ExecStop) before inserting it
    # again, and the server would go unprotected meanwhile. A running unit only
    # needs the fresh helper's start, which changes nothing if the rule is there.
    if systemctl is-active --quiet amneziawg-ipopts-guard.service; then
        "$_h" start || true
    else
        systemctl start amneziawg-ipopts-guard.service || true
    fi
    local _st=0
    "$_h" status || _st=$?
    if [[ "$_st" -eq 1 ]]; then
        # An enabled unit that cannot set the rule would fail at every boot and
        # keep the system in the degraded state.
        if systemctl disable amneziawg-ipopts-guard.service >/dev/null 2>&1; then
            systemctl reset-failed amneziawg-ipopts-guard.service >/dev/null 2>&1 || true
            log_warn "CVE-2026-98432 guard: the rule is not in place (amneziawg-ipopts-guard status), the unit is disabled. Reason: journalctl -u amneziawg-ipopts-guard.service"
        else
            _AWG_TODO=1 log_warn "CVE-2026-98432 guard: the rule is not in place, and the unit could not be disabled: sudo systemctl disable amneziawg-ipopts-guard.service. Reason: journalctl -u amneziawg-ipopts-guard.service"
        fi
        return 1
    elif [[ "$_st" -ne 0 ]]; then
        # "Unknown" is no reason to disable the unit: the rule may be in place,
        # and disabling would drop it after a reboot.
        log_warn "CVE-2026-98432 guard: the rule could not be checked (code $_st, the iptables message is above), the unit is left as it is. Run again: sudo bash $0 --ipopts-guard"
        return 1
    fi
    log "The CVE-2026-98432 guard is in place: TCP packets with IP options are dropped (unit amneziawg-ipopts-guard.service)."
    return 0
}

# --ipopts-guard: protection against CVE-2026-98432 on an installed server
# without a reinstall. Deploys the helper, the unit and the rule and exits: the
# state machine, apt, UFW and the tunnel are left alone. Works without an
# AmneziaWG install too.
ipopts_guard_cmd() {
    if [[ "$(id -u)" -ne 0 ]]; then log_error "Run as root: sudo bash $0 --ipopts-guard"; exit 1; fi
    log "### Protection against CVE-2026-98432 (--ipopts-guard) ###"
    if _awg_deploy_ipopts_guard; then
        log "Done. The VPN and the other server settings were not changed. Check: sudo bash $MANAGE_SCRIPT_PATH check (or sudo /usr/local/sbin/amneziawg-ipopts-guard status, code 0 - the rule is in place)"
        exit 0
    fi
    log_error "The guard could not be set, the reason is in the lines above."
    exit 1
}

# ==============================================================================
# STEP 3: Kernel module check
# ==============================================================================

# _awg31_step3_gate : the post gate for a 3.1 marker at step 3 (and at step 6
# if step 3 did not run in this process). Passed - AWG31_POST_OK=1 (assigned
# here, in the parent shell: inside $( ) it would be lost). A blocker with the
# unchosen default of an unfinished install - fallback to 2.0; otherwise die.
# Arg $1: "step6" forbids the fallback (there is never a downgrade at step 6).
_awg31_step3_gate() {
    local where="${1:-step3}" _awg31_blocker _awg31_rc
    _awg31_blocker=$(awg31_environment_blocker post); _awg31_rc=$?
    if [[ -z "$_awg31_blocker" && "$_awg31_rc" -eq 0 ]]; then
        AWG31_POST_OK=1
        log "3.1 environment gate (post) passed."
        return 0
    fi
    log "3.1 environment gate (post): reason code '${_awg31_blocker:-none}', exit code ${_awg31_rc}."
    if [[ "$where" == step3 ]] && _awg31_post_fallback_allowed "$_awg31_blocker" "$_awg31_rc"; then
        _awg31_post_fallback "$_awg31_blocker"
        return 0
    fi
    # Existing - if it was so at step 0 OR a step 6 trace is there now: for it
    # the resolver refuses --protocol=2.0, and the advice must lead to removal.
    local _tail="" _now=""
    _now=$(_awg_install_state "$([[ -f "$CONFIG_FILE" ]] && echo 1 || echo 0)" 2>/dev/null) || _now=1
    if [[ "${AWG_INSTALL_STATE_AT_START:-}" != 0 && "${AWG_INSTALL_STATE_AT_START:-}" != 2 ]] || [[ "$_now" != 2 ]]; then
        # Existing: reason and repair, removal as the last resort; a failure of
        # the gate itself (non-zero exit code, no reason) is no reason to remove.
        die "$(_awg31_existing_refusal "$_awg31_blocker" "$_awg31_rc")"
    fi
    _tail=" The server keys and profiles are not created yet, so you can switch to 2.0 without removing anything: sudo bash $0 --protocol=2.0"
    if [[ -n "$_awg31_blocker" ]]; then
        die "$(_awg31_blocker_message "$_awg31_blocker")${_tail}"
    fi
    # The same fail-closed rule as at step 0: the silence of a gate that
    # crashed is not permission.
    die "The environment gate could not check the tools and the module for the AmneziaWG 3.1 profile (exit code ${_awg31_rc}, no reason given). The installation stops: without an answer we do not ship the third line.${_tail}"
}

# A certificate serial number in one form: no colons, upper case, no leading
# zeros (modinfo prints bytes with colons, openssl prints a number).
_awg_serial_norm() { tr -d ':[:space:]' | tr 'a-f' 'A-F' | sed 's/^0*//'; }
# The certificate serial number from a file: DER (the form DKMS writes mok.pub
# in), otherwise PEM. Unreadable or empty - code 1.
_awg_cert_serial() {
    local s
    command -v openssl >/dev/null 2>&1 || return 1
    s=$(openssl x509 -inform DER -in "$1" -noout -serial 2>/dev/null) \
        || s=$(openssl x509 -inform PEM -in "$1" -noout -serial 2>/dev/null) || return 1
    s=$(printf '%s' "${s#serial=}" | _awg_serial_norm)
    [[ -n "$s" ]] || return 1
    printf '%s' "$s"
}

# A hint for a modprobe failure, keyed on modprobe's own words (#403). Under
# Secure Boot a kernel that enforces module signatures answers "Key was rejected
# by service" both for an unsigned module and for one signed with a key that is
# not enrolled, so the words cannot tell them apart: the signature is checked
# here (modinfo -F signer). Empty - the module is not signed and enrolling a key
# will not help; the check itself failed - both ways out are given. Whether there
# is a signature is decided by sig_id (any signature has one); signer is only for
# the text, kmod built without libcrypto does not show it. "Required key not
# available" came from kernels before 5.4, "Operation not permitted" comes from
# lockdown; the latter gets a hint only when mokutil confirms
# Secure Boot is on, since EPERM has other causes too. The DKMS key is
# /var/lib/dkms/mok.pub on Debian and /var/lib/shim-signed/mok/MOK.der on Ubuntu;
# a path is named only when the file exists. Other failures get no hint.
# AWG_SB_ROOT is overridden by tests (bats) only.
_awg_modprobe_hint() {
    local out="${1:-}" root="${AWG_SB_ROOT:-}" key="" signer="" sb=""
    local tail=" Then run the installer again with the same command: it resumes at step 3."
    case "$out" in
        *"Key was rejected"*|*"Required key not available"*) ;;
        *"Operation not permitted"*)
            sb=$(mokutil --sb-state 2>/dev/null) || return 0
            [[ "$sb" == *"SecureBoot enabled"* ]] || return 0
            ;;
        *) return 0 ;;
    esac
    local sigid=""
    if ! sigid=$(modinfo -F sig_id amneziawg 2>/dev/null); then
        printf '%s' " The kernel did not let the module in: this happens with Secure Boot on (check: mokutil --sb-state). Turn Secure Boot off in the UEFI settings or enroll in MOK the key the module is signed with (whether it is signed: modinfo -F signer amneziawg).$tail"
        return 0
    fi
    if [[ -z "$sigid" ]]; then
        printf '%s' " The module is not signed (modinfo -F signer amneziawg prints nothing), and with Secure Boot on the kernel lets in only signed modules (check: mokutil --sb-state). Enrolling a key will not help here: turn Secure Boot off in the UEFI settings or set up module signing in DKMS and rebuild the module.$tail"
        return 0
    fi
    signer=$(modinfo -F signer amneziawg 2>/dev/null) || signer=""
    signer="${signer:+ \"${signer}\"}"
    # The key file on disk is checked against the module signature by the
    # certificate serial number (sig_key in modinfo). A match - the exact command
    # for that file; all read and none matches - a separate "the key on disk is a
    # different one" message with no command, only the signature number to look
    # the right certificate up by; nothing to check with (no sig_key, openssl cannot read a
    # file) - the command with a caveat that names the unread file, not one that
    # already did not match; with no sig_key there is nothing to rule out, and then
    # the file that was read is taken.
    local cand want serial unread="" readable=""
    want=$(modinfo -F sig_key amneziawg 2>/dev/null | _awg_serial_norm) || want=""
    for cand in /var/lib/dkms/mok.pub /var/lib/shim-signed/mok/MOK.der; do
        [[ -e "$root$cand" ]] || continue
        if serial=$(_awg_cert_serial "$root$cand"); then
            [[ -n "$readable" ]] || readable="$cand"
            if [[ -n "$want" && "$serial" == "$want" ]]; then key="$cand"; break; fi
        else
            [[ -n "$unread" ]] || unread="$cand"
        fi
    done
    local how=" (it asks you to set a password), reboot, and on the blue MOK Manager screen choose Enroll MOK and enter that password. The screen shows only on the machine's monitor or the hoster's console, this step cannot be done over ssh."
    local head=" The module is signed with the key${signer}, but the kernel does not trust it: the key is not enrolled in MOK and Secure Boot is on (check: mokutil --sb-state)."
    local check="${unread:-$readable}"
    [[ -n "$want" ]] || check="${readable:-$unread}"
    if [[ -n "$key" ]]; then
        # mokutil --import takes DER only: a PEM key is converted first.
        local imp="$key" conv=""
        if ! openssl x509 -inform DER -in "$root$key" -noout >/dev/null 2>&1; then
            imp=/root/dkms-mok.der
            conv="sudo openssl x509 -in $key -outform DER -out $imp && "
        fi
        printf '%s' "$head Turn Secure Boot off in the UEFI settings or enroll the DKMS key: ${conv}sudo mokutil --import $imp${how}$tail"
    elif [[ -n "$want" && -n "$readable" && -z "$unread" ]]; then
        printf '%s' "$head The DKMS key on disk is a different one, not the key the module is signed with, so enrolling it will not help. Turn Secure Boot off in the UEFI settings or enroll in MOK the certificate of the key the module is signed with (its serial number: modinfo -F sig_key amneziawg).$tail"
    elif [[ -n "$check" ]]; then
        # The file format is known only when it was read (with no sig_key there is
        # nothing to compare): a PEM file is converted to DER as in the match branch.
        local imp="$check" conv="" inform="-inform DER " pemhint=" (for a PEM file - without -inform DER)"
        if [[ -n "$readable" && "$check" == "$readable" ]] && ! openssl x509 -inform DER -in "$root$check" -noout >/dev/null 2>&1; then
            imp=/root/dkms-mok.der
            conv="sudo openssl x509 -in $check -outform DER -out $imp && "
            inform="" pemhint=""
        fi
        printf '%s' "$head Turn Secure Boot off in the UEFI settings or enroll the DKMS key: ${conv}sudo mokutil --import $imp${how} This file could not be checked against the module signature, so before enrolling it make sure the number from openssl x509 ${inform}-in $check -noout -serial matches modinfo -F sig_key amneziawg${pemhint}: a foreign key widens what the kernel trusts, and the module still does not load.$tail"
    else
        printf '%s' "$head Turn Secure Boot off in the UEFI settings or enroll that key in MOK (mokutil --import).$tail"
    fi
}

step3_check_module() {
    update_state 3
    log "### STEP 3: Kernel module check ###"
    sleep 2

    if ! lsmod | grep -q -w amneziawg; then
        log "Module not loaded. Loading..."
        local mout=""
        if ! mout=$(LC_ALL=C modprobe amneziawg 2>&1); then
            die "modprobe amneziawg error${mout:+: ${mout//$'\n'/ }}.$(_awg_modprobe_hint "$mout")"
        fi
        [[ -n "$mout" ]] && log_warn "modprobe: ${mout//$'\n'/ }"
        log "Module loaded."
        local mf="/etc/modules-load.d/amneziawg.conf"
        mkdir -p "$(dirname "$mf")"
        if ! grep -qxF 'amneziawg' "$mf" 2>/dev/null; then
            echo "amneziawg" > "$mf" || log_warn "Write error $mf"
            log "Added to $mf."
        fi
    else
        log "amneziawg module loaded."
    fi

    log "Module information:"
    modinfo amneziawg | grep -E "filename|version|vermagic|srcversion" | while IFS= read -r line; do
        log "  $line"
    done

    local cv kr
    cv=$(modinfo amneziawg 2>/dev/null | awk '/^vermagic:/{print $2}')
    if [[ -z "$cv" ]]; then
        die "Failed to read amneziawg vermagic. Check: modprobe amneziawg && modinfo amneziawg"
    fi
    kr=$(uname -r)
    if [[ "$cv" != "$kr" ]]; then
        log_warn "VerMagic MISMATCH: Module($cv) != Kernel($kr)!"
    else
        log "VerMagic matches."
    fi

    # Check awg version
    if command -v awg &>/dev/null; then
        local awg_ver
        awg_ver=$(awg --version 2>/dev/null || echo "unknown")
        log "awg version: $awg_ver"
    else
        log_warn "awg command not found!"
    fi

    # ── Environment gate, stage post ─────────────────────────────────────────
    # This asks what step 0 could not know: whether the tools that ARRIVED
    # and the loaded module understand third-line parameters. There are two reboots between steps 0
    # and 3, so the generation comes from the marker read afresh from disk, not
    # from the memory of an earlier run.
    #
    # ⚠️ The 2.0 default here is the one place where absence reads as an
    # answer, and it is safe for two reasons at once: step 0
    # (initialize_setup, once per process, before the first step) either sets
    # the marker or dies, so an empty one never reaches here; and if it did,
    # the mistake would lead to 2.0, the generation that works everywhere. The
    # opposite default would be permission. Noted by review of the gate PR.
    if [[ "${AWG_PROTOCOL:-2.0}" == "3.1" ]]; then
        _awg31_step3_gate
    elif [[ -n "${AWG_PROTOCOL_FALLBACK:-}" ]]; then
        # A recorded fallback (from step 0, or from step 3 of an earlier run)
        # saved a 2.0 set, and the module and the tools may have changed. That same set (no regeneration) is checked on a
        # temporary interface BEFORE step 6: otherwise H ranges or an I1 the
        # module does not take would surface only at service start, when the
        # server keys have already locked the generation. An explicit
        # --protocol=2.0 clears the reason, and then there is no check - as for
        # any explicitly chosen 2.0. The state veto does
        # NOT apply here: it forbids a downgrade, not a check, and an install
        # that step 0 took for an existing one (say, after an ip failure) is
        # checked too.
        local _crc=0
        awg20_candidate_support || _crc=$?
        (( _crc == 2 )) && _awg20_candidate_stale_die
        if (( _crc != 0 )); then
            die "The installation fell back to AmneziaWG 2.0 automatically ($(_awg31_fallback_reason "$AWG_PROTOCOL_FALLBACK")), but the module refused the 2.0 parameter set or returned different values. The installation stops before step 4. Run with --verbose to see where the probe stopped, and check the module: modprobe amneziawg; dkms status."
        fi
        log "The 2.0 parameter set (fallback: ${AWG_PROTOCOL_FALLBACK}) checked on a temporary interface."
    fi

    log "Step 3 completed."
    update_state 4
}

# ==============================================================================
# STEP 4: Firewall configuration
# ==============================================================================

step4_setup_firewall() {
    update_state 4
    if [[ "$NO_TWEAKS" -eq 0 ]]; then
        log "### STEP 4: UFW firewall configuration ###"
        install_packages ufw
        setup_improved_firewall || die "UFW configuration error."
        # The CVE-2026-98432 guard does not stop the install: the VPN works
        # without it, and it can be added later on its own.
        _awg_deploy_ipopts_guard || _AWG_TODO=1 log_warn "The install goes on without the CVE-2026-98432 guard. Add it later: sudo bash $0 --ipopts-guard"
        log "Step 4 completed."
    else
        log "### STEP 4: Skipping UFW configuration (--no-tweaks) ###"
        _AWG_TODO=1 log_warn "With --no-tweaks the CVE-2026-98432 guard (a rule against TCP packets with IP options) is not set. Add it on its own: sudo bash $0 --ipopts-guard"
    fi
    update_state 5
}

# ==============================================================================
# STEP 5: Downloading scripts (NO Python!)
# ==============================================================================

verify_sha256() {
    local file="$1" expected="$2" label="$3"
    # Skip verification when:
    # - SHA is not set (RELEASE_PLACEHOLDER — release not yet published)
    # - AWG_BRANCH is overridden (test branch)
    if [[ "$expected" == "RELEASE_PLACEHOLDER" ]]; then
        log_debug "SHA256 for $label: skipped (placeholder, pre-release)."
        return 0
    fi
    if [[ "${AWG_BRANCH}" != "v${SCRIPT_VERSION}" ]]; then
        log_warn "SHA256 for $label: verification skipped (AWG_BRANCH=${AWG_BRANCH} != v${SCRIPT_VERSION}). File not verified."
        return 0
    fi
    local actual
    actual=$(sha256sum "$file" 2>/dev/null | awk '{print $1}')
    if [[ "$actual" != "$expected" ]]; then
        log_error "SHA256 mismatch for $label!"
        log_error "  Expected: $expected"
        log_error "  Got:      $actual"
        log_error "  File may have been tampered with. Re-download the installer from GitHub."
        return 1
    fi
    log_debug "SHA256 $label: OK ($actual)"
    return 0
}

# _secure_download <url> <target> <expected_sha256> <label>
# Atomic download:
#   1. curl → mktemp on the same FS as target;
#   2. verify_sha256 on the temp file (not on target, so a corrupt file
#      never lives on the target path even for a fraction of a second);
#   3. chmod 700 on temp;
#   4. mv -f temp → target (atomic rename).
# If any step fails, temp is removed and target is untouched.
_secure_download() {
    local url="$1" target="$2" expected_sha256="$3" label="$4"
    local tmp target_dir
    target_dir=$(dirname "$target")
    tmp=$(mktemp -p "$target_dir" ".${label//\//_}.tmp.XXXXXX") \
        || die "Failed to create temp file for $label"
    if ! curl -fLso "$tmp" --max-time 60 --retry 2 "$url"; then
        rm -f "$tmp" 2>/dev/null
        die "$label download error"
    fi
    if ! verify_sha256 "$tmp" "$expected_sha256" "$label"; then
        rm -f "$tmp" 2>/dev/null
        die "$label integrity check failed (SHA256 mismatch). Installation aborted."
    fi
    if ! chmod 700 "$tmp"; then
        rm -f "$tmp" 2>/dev/null
        die "chmod $label error"
    fi
    if ! mv -f "$tmp" "$target"; then
        rm -f "$tmp" 2>/dev/null
        die "Failed to move $label to target path"
    fi
    log "$label downloaded and verified."
}

step5_download_scripts() {
    update_state 5
    log "### STEP 5: Downloading management scripts ###"
    cd "$AWG_DIR" || die "Error changing to $AWG_DIR"

    log "Downloading $COMMON_SCRIPT_PATH..."
    _secure_download "$COMMON_SCRIPT_URL" "$COMMON_SCRIPT_PATH" \
        "$COMMON_SCRIPT_SHA256" "awg_common.sh"

    log "Downloading $MANAGE_SCRIPT_PATH..."
    _secure_download "$MANAGE_SCRIPT_URL" "$MANAGE_SCRIPT_PATH" \
        "$MANAGE_SCRIPT_SHA256" "manage_amneziawg.sh"

    log "Step 5 completed."
    update_state 6
}

# ==============================================================================
# STEP 6: Config generation (native, without awgcfg.py)
# ==============================================================================

# _step6_undo_31 <reason> <server config backup or empty> <client>...
# A refusal of step 6 on a 3.1 install AFTER the server config was rewritten. A
# 3.1 profile is only usable as a complete set, so nothing is left half done:
# the files of the clients made by THIS attempt are removed, the server config
# comes back from its backup, and on a first install (no backup) it is removed.
# What stays is the server keys and server_hpk.key (including ones this attempt
# created: a rerun of step 6 takes the same ones) and the backup file itself.
# The config comes back through a temporary file (awg_mktemp, a fresh name) and
# mv: a copy cut off halfway would otherwise leave a fragment in place of it.
# The final message says whether the undo worked: if any of its steps failed,
# the folder is inconsistent (for example, the config was not restored while the
# client files are already gone), and the install must not be rerun without a
# manual check.
_step6_undo_31() {
    local why="$1" bak="$2" name tmp failed=0
    shift 2
    for name in "$@"; do
        if ! _remove_client_files "$name"; then
            log_error "The files of client '$name' were not all removed: check $AWG_DIR and $KEYS_DIR"
            failed=1
        fi
    done
    if [[ -n "$bak" ]]; then
        if ! { tmp=$(awg_mktemp "$(dirname "$SERVER_CONF_FILE")") && cp -p "$bak" "$tmp" && mv -f "$tmp" "$SERVER_CONF_FILE"; }; then
            [[ -n "${tmp:-}" ]] && rm -f "$tmp"
            log_error "The server config was not restored from the backup $bak: restore it by hand"
            failed=1
        fi
    elif ! rm -f "$SERVER_CONF_FILE"; then
        log_error "The server config $SERVER_CONF_FILE was not removed: remove it by hand"
        failed=1
    fi
    if (( failed )); then
        die "${why}: the 3.1 install stopped, but the undo did NOT complete (errors above). Check $AWG_DIR and the server config by hand before running the install again."
    fi
    _awg_start_if_stopped_for_exit
    die "${why}: the 3.1 install was undone, the files of this attempt are removed, the server keys are kept for a rerun."
}

step6_generate_configs() {
    update_state 6
    log "### STEP 6: AmneziaWG ${AWG_PROTOCOL:-2.0} config generation ###"
    cd "$AWG_DIR" || die "cd $AWG_DIR error"

    # Load shared library
    if [[ ! -f "$COMMON_SCRIPT_PATH" ]]; then
        die "awg_common.sh not found. Step 5 not completed?"
    fi
    # shellcheck source=/dev/null
    source "$COMMON_SCRIPT_PATH"

    # CLIENT_DNS is checked before any client is created. Step 0 checked only the
    # character set, and on the 2.0 path a generate_client failure is just a warning:
    # a typo such as '10.9.9.1,' would leave the install without its default clients
    # almost silently.
    _check_loaded_library

    # 3.1 install: a profile is only usable as a complete set. The tools for the
    # set and client leftovers are checked BEFORE the first change, including
    # before the server keys are generated; the header protection key, the config
    # backup and the render itself are checked below, after that. Default clients
    # already in the server config are carried over and not recreated, so their
    # files are not leftovers; only the clients this attempt will create are
    # checked for leftovers. On 2.0 the step takes its old path, and so it does
    # with an unreadable marker (without a key; with one, it stops at the key check).
    local gen31=0 client_name new_clients=() created=()
    if [[ "$(_awg_generation_from_init "$CONFIG_FILE" 2>/dev/null)" == "3.1" ]]; then
        gen31=1
    fi
    for client_name in my_phone my_laptop; do
        grep -qxF "#_Name = ${client_name}" "$SERVER_CONF_FILE" 2>/dev/null || new_clients+=("$client_name")
    done
    if (( gen31 )); then
        # 3.1 profiles are handed out only after the post gate in THIS process.
        # Without step 3 an existing install (state 1) gets here after the
        # "configuration flags -> step 4" rewind; an unfinished one (2) is sent
        # back to step 3 by the rewind itself, and for it this is defence in
        # depth. The tools or the module may have changed between runs, and the
        # client-set check below does not probe the module. There is never a
        # downgrade here.
        if [[ "${AWG31_POST_OK:-0}" -ne 1 ]]; then
            log "The post gate did not run in this run - checking before handing out 3.1 profiles."
            _awg31_step3_gate step6
        fi
        _awg31_require_client_tools || die "The 3.1 install stopped before any change: tools for the client set are missing."
        _awg31_refuse_client_leftovers "${new_clients[@]}" || die "The 3.1 install stopped before any change: files of earlier clients are left."
    fi

    # Create key directory
    mkdir -p "$KEYS_DIR" || die "Error creating $KEYS_DIR"

    # Generate server keys (if not yet present)
    if [[ ! -f "$AWG_DIR/server_private.key" ]]; then
        log "Generating server keys..."
        generate_server_keys || die "Server key generation error."
    else
        log "Server keys already exist."
    fi

    # Header protection key: created on a first 3.1 install, restored from the config
    # when the file is lost, and on a mismatch the install stops BEFORE the server
    # config is rewritten. On 2.0 without a key the check does nothing.
    awg_hpk_ensure install || die "The header protection key is inconsistent, the server config was not rewritten."

    # Backup existing server config BEFORE overwriting
    if [[ -f "$SERVER_CONF_FILE" ]]; then
        local s_bak
        s_bak="${SERVER_CONF_FILE}.bak-$(date +%F_%H%M%S)"
        if ! cp "$SERVER_CONF_FILE" "$s_bak"; then
            # No backup, no rewrite, on either generation: the render carries the peers
            # over from this backup, so a rewrite would leave the live config without
            # clients, and on 3.1 the undo would have nothing to go back to.
            die "Backup error $s_bak: the server config is not rewritten without a backup, or the clients would lose access. Check disk space and permissions, then run the installer again."
        fi
        log "Server config backup: $s_bak"
    fi

    # Create the AWG 2.0 server config, carrying ALL existing [Peer] blocks
    # over from the backup in ONE atomic write (render_server_config appends
    # the peers into the temp BEFORE mv). Previously the append ran AFTER
    # render as a separate operation: a failure in the window between them
    # left the live config peer-less, and the next run of step 6 backed up
    # the already peer-less file - all clients were lost on --force reinstall
    # (recovery only by hand from a timestamped .bak).
    # C5 history (semantics worth keeping): ALL blocks are restored, including
    # the defaults my_phone/my_laptop - the idempotent loop below skips peers
    # that already exist, and the guard in generate_client refuses to recreate
    # one whose artifacts exist.
    log "Creating server config..."
    _awg_stop_if_exit_ip_changed
    render_server_config "${s_bak:-}" || { _awg_start_if_stopped_for_exit; die "Server config creation error."; }
    if [[ -n "${s_bak:-}" && -f "$s_bak" ]] && grep -q '^\[Peer\]' "$s_bak" 2>/dev/null; then
        log "Existing peers restored from backup."
    fi

    # Generate default clients
    log "Creating default clients..."
    for client_name in my_phone my_laptop; do
        if grep -qxF "#_Name = ${client_name}" "$SERVER_CONF_FILE" 2>/dev/null; then
            log "Client '$client_name' already exists."
        else
            log "Creating client '$client_name'..."
            # Each client gets its own PresharedKey: generate_client replaces "auto"
            # with the generated value, hence the reset on every pass.
            # NO_PSK=1 (--no-psk) means no PSK, even if CLIENT_PSK came from the environment.
            if [[ "${NO_PSK:-0}" == "1" ]]; then
                unset CLIENT_PSK
            else
                export CLIENT_PSK="auto"
            fi
            if (( gen31 )); then
                # The leftovers check proved absent files only for new_clients. A name
                # outside that list was in the old config but the render did not carry
                # it over: creating that client would later have the undo remove
                # files that existed before the attempt.
                if [[ " ${new_clients[*]} " != *" $client_name "* ]]; then
                    _step6_undo_31 "Client '$client_name' was in the old server config but was not carried into the new one" "${s_bak:-}" "${created[@]}"
                fi
                created+=("$client_name")
                generate_client "$client_name" || _step6_undo_31 "Client '$client_name' was not created" "${s_bak:-}" "${created[@]}"
            else
                generate_client "$client_name" || log_warn "Client creation error '$client_name'"
            fi
        fi
    done
    unset CLIENT_PSK

    # On 3.1 generate_client takes a NEW client with an incomplete set off by
    # itself, but it does not touch clients carried over from the previous config,
    # so the set is checked as a whole for EVERY default client in the
    # config, not only the ones created now: after a step 6 cut off by a signal or
    # a crash the config may carry a client without files, and a rerun would
    # accept it quietly.
    if (( gen31 )); then
        for client_name in my_phone my_laptop; do
            grep -qxF "#_Name = ${client_name}" "$SERVER_CONF_FILE" 2>/dev/null || continue
            awg_client_artifacts_check "$client_name" && continue
            # Step 6 does not recreate a carried-over client, so a rerun alone will not
            # fix it: the message names the way out.
            if [[ " ${created[*]} " == *" $client_name "* ]]; then
                _step6_undo_31 "The set of client '$client_name' is incomplete" "${s_bak:-}" "${created[@]}"
            fi
            _step6_undo_31 "The set of the existing client '$client_name' is incomplete, and a rerun will not fix it: regenerate the client (sudo bash $MANAGE_SCRIPT_PATH regen $client_name) or remove it (sudo bash $MANAGE_SCRIPT_PATH remove $client_name)" "${s_bak:-}" "${created[@]}"
        done
    fi

    # Config validation
    if (( gen31 )); then
        validate_awg_config || _step6_undo_31 "The config failed validation" "${s_bak:-}" "${created[@]}"
    else
        validate_awg_config || log_warn "Config validation found issues."
    fi

    # Set file permissions
    secure_files

    local _cl_dir="$AWG_DIR"
    [[ "${CLIENTS_SUBDIR:-0}" == 1 ]] && _cl_dir="$AWG_DIR/clients"
    log "Configuration files in $_cl_dir:"
    ls -la "$_cl_dir"/*.conf "$_cl_dir"/*.png 2>/dev/null | while IFS= read -r line; do
        log "  $line"
    done

    log "Step 6 completed."
    update_state 7
}

# ==============================================================================
# STEP 7: Service startup
# ==============================================================================

step7_start_service() {
    update_state 7
    log "### STEP 7: Service startup and security configuration ###"

    log "Enabling and starting awg-quick@awg0..."

    # Isolation switched on->off: the new config's PostDown no longer has the
    # DROP rule to remove, and the restart's down phase already runs against
    # the new on-disk config. Remove stale rules explicitly, in a loop - a
    # repeated interrupted run may have left more than one (issue #178,
    # same deferred-cleanup pattern as PREV_AWG_PORT in #175).
    if [[ "${CLIENT_ISOLATION:-1}" -eq 0 ]]; then
        while iptables -D FORWARD -i awg0 -o awg0 -j DROP 2>/dev/null; do :; done
        while ip6tables -D FORWARD -i awg0 -o awg0 -j DROP 2>/dev/null; do :; done
    fi

    if systemctl is-active --quiet awg-quick@awg0; then
        log "Service already active — restarting to apply configuration..."
        systemctl enable awg-quick@awg0 || _AWG_TODO=1 log_warn "Failed to enable awg-quick@awg0 - check autostart manually"
        systemctl restart awg-quick@awg0 || die "restart awg-quick@awg0 error."
    else
        systemctl enable --now awg-quick@awg0 || die "enable --now error."
    fi
    # Step 7 started the service: the mark of a stop for an exit address change is no longer needed.
    _AWG_STOPPED_FOR_EXIT=0
    # The interface has just come up, so record the device-parameter set: the
    # management script should know from the start what is on the live interface.
    # Without this the very first removal detection would have nothing to compare.
    awg_record_device_params
    log "Service enabled and started."

    log "Checking service status..."
    local _attempt
    for _attempt in 1 2 3 4 5; do
        sleep 1
        check_service_status 2>/dev/null && break
        [[ $_attempt -lt 5 ]] && log_debug "Waiting for service startup... (attempt $_attempt/5)"
    done
    check_service_status || die "Service status check failed."

    # Fail2Ban
    if [[ "$NO_TWEAKS" -eq 0 ]]; then
        setup_fail2ban
    else
        log "Skipping Fail2Ban (--no-tweaks)."
    fi

    log "Step 7 completed successfully."
    update_state 99
}

# ==============================================================================
# STEP 99: Completion
# ==============================================================================

# _awg_generation_summary : the generation line for the final report. Four
# cases: 3.1; 2.0 by flag; 2.0 by fallback (with the reason); 2.0 of an existing
# install without a source (made before v6.0.0, "chosen by flag" would be
# untrue).
_awg_generation_summary() {
    local p="${AWG_PROTOCOL:-2.0}" src="${AWG_PROTOCOL_SOURCE:-}" fb="${AWG_PROTOCOL_FALLBACK:-}"
    if [[ "$p" == "3.1" ]]; then
        case "$src" in
            explicit) printf '%s' "3.1 (chosen by flag)" ;;
            default)  printf '%s' "3.1 (default)" ;;
            *)        printf '%s' "3.1" ;;
        esac
    elif [[ -n "$fb" ]]; then
        printf '%s' "2.0 - fallback: $(_awg31_fallback_reason "$fb")"
    elif [[ "$src" == explicit ]]; then
        printf '%s' "2.0 (chosen by flag)"
    else
        printf '%s' "2.0 (existing installation)"
    fi
}

step99_finish() {
    log "### INSTALLATION COMPLETE ###"
    log "=============================================================================="
    log "AmneziaWG ${AWG_PROTOCOL:-2.0} installation and configuration COMPLETED SUCCESSFULLY!"
    log "Protocol generation: $(_awg_generation_summary)"
    log "VPN port: ${AWG_PORT}/udp (to change it: sudo bash $MANAGE_SCRIPT_PATH port <number>)"
    local _fin_cl_dir="$AWG_DIR"
    [[ "${CLIENTS_SUBDIR:-0}" == 1 ]] && _fin_cl_dir="$AWG_DIR/clients"
    log " "
    log "CLIENT FILES:"
    log "  Configs (.conf) and QR codes (.png) in: $_fin_cl_dir"
    log "  Copy them securely."
    log "  Example (on your PC):"
    log "    scp root@<SERVER_IP>:$_fin_cl_dir/*.conf ./"
    log " "
    log "USEFUL COMMANDS:"
    log "  sudo bash $MANAGE_SCRIPT_PATH help   # Client management"
    log "  systemctl status awg-quick@awg0      # VPN status"
    log "  awg show                              # AmneziaWG status"
    log "  ufw status verbose                    # Firewall status"
    log " "
    if [[ "${AWG_PROTOCOL:-2.0}" == "3.1" ]]; then
        log "IMPORTANT: third-line (3.1) profiles. You need a client with AmneziaWG 3.1 support"
        log "           (recent AmneziaVPN, AmneziaWG, WG Tunnel; see the section \"Which AmneziaWG generation"
        log "           a client speaks\": https://github.com/bivlked/amneziawg-installer/blob/main/ADVANCED.en.md#client-gen-adv)."
        log "           Routers without 3.1 support in their firmware and stable Hiddify need a 2.0 server."
        log "           Back to 2.0: sudo bash $0 --uninstall (removes the server and its 3.1 profiles, keeping a backup copy by default),"
        log "           then a new install with --protocol=2.0 and new profiles for every client."
    else
        log "IMPORTANT: Use Amnezia VPN client >= 4.8.12.7 to connect"
        log "           with AWG 2.0 protocol support"
    fi
    if [[ -n "${AWG_PROTOCOL_FALLBACK:-}" ]]; then
        log_warn "The server was set to 2.0 automatically: $(_awg31_fallback_reason "$AWG_PROTOCOL_FALLBACK")."
    fi
    log " "
    cleanup_apt
    log " "

    # Final checks
    if [[ -f "$CONFIG_FILE" ]]; then
        log "Settings file $CONFIG_FILE: OK"
    else
        log_error "Settings file $CONFIG_FILE MISSING!"
    fi

    # Remove state file
    log "Removing installation state file..."
    # The protected package snapshot goes too: it is needed between the steps,
    # but surviving the install it would only grow stale. A stale name (a
    # package renamed by a release upgrade) would stop the next install for no
    # reason the user can see.
    rm -f "$STATE_FILE" "${STATE_FILE}.lock" "$AWG_DIR/.boot_id_before_step2" \
          "$BOOT_CRITICAL_SNAPSHOT_FILE" || _AWG_TODO=1 log_warn "Failed to remove $STATE_FILE: while it is there, a rerun of the installer exits with code 1. Remove it by hand: rm -f $STATE_FILE"
    _awg_todo_report
    rm -f "$AWG_TODO_FILE" 2>/dev/null || true
    log "Installation fully completed. Log: $LOG_FILE"
    log "=============================================================================="
}

# ==============================================================================
# Main execution loop
# ==============================================================================

if [[ "$HELP" -eq 1 ]]; then show_help; fi
if [[ "$UNINSTALL" -eq 1 ]]; then step_uninstall; fi
if [[ "$DIAGNOSTIC" -eq 1 ]]; then create_diagnostic_report; exit 0; fi
if [[ "$VERBOSE" -eq 1 ]]; then set -x; fi
if [[ "$REPAIR_MODULE" -eq 1 ]]; then repair_module_cmd; fi
if [[ "$IPOPTS_GUARD" -eq 1 ]]; then ipopts_guard_cmd; fi

# v5.13.0: idempotency guard — if AmneziaWG is already installed and
# running, a re-run wastes ~20 minutes (Step 1 re-tunes sysctl/swap/BBR,
# `apt-get upgrade` can pull a new kernel and force another reboot, Step 7
# restarts awg-quick@awg0 — handshakes drop for a few seconds). Server
# keys, peers and obfuscation parameters survive a re-run, but without
# explicit opt-in this behaviour looks like a silent reinstall. Guarded by
# an explicit flag.
# AWG_FORCE_REINSTALL=1 in the environment is equivalent to --force.
if [[ "${AWG_FORCE_REINSTALL:-0}" == "1" ]]; then
    FORCE_REINSTALL=1
fi
# A resume after a reboot the installer asked for itself: --force runs step 1,
# which reboots (state 2, after step 2 it is 3), and after the reboot the service
# is up again. Without this exception a resume without the flag hit the guard,
# exited 0 and left steps 2-7 undone. Only 2 and 3: a stuck 7 or 99, an empty or
# damaged state file do not bypass the guard, or a live server would silently run
# again.
_resume_state=""
[[ -f "$STATE_FILE" ]] && _resume_state=$(cat "$STATE_FILE" 2>/dev/null)
if [[ "$FORCE_REINSTALL" -ne 1 ]] && [[ "$_resume_state" != 2 && "$_resume_state" != 3 ]] && [[ -f "$SERVER_CONF_FILE" ]] \
   && systemctl is-active --quiet awg-quick@awg0 2>/dev/null; then
    log_error "AmneziaWG is already installed and running."
    # What --force does depends on the state file: it is not reset, and
    # initialize_setup carries on from the saved step; above step 4, settings
    # (--port, --preset and others) roll it back to step 4. The general "a
    # reinstall reruns steps 1 and 7" holds only without a state file.
    if [[ "$_resume_state" =~ ^([1-7]|99)$ ]]; then
        log_error "The previous run did not finish: $STATE_FILE holds step $_resume_state."
        if [[ "$_resume_state" == 99 ]]; then
            log_error "With --force (or AWG_FORCE_REINSTALL=1) only the finishing step runs, and with settings (--port, --preset and others) steps 4 onwards."
        elif (( _resume_state > 4 )); then
            log_error "With --force (or AWG_FORCE_REINSTALL=1) the install carries on from step $_resume_state, and with settings (--port, --preset and others) from step 4."
        else
            log_error "With --force (or AWG_FORCE_REINSTALL=1) the install carries on from step $_resume_state."
        fi
    elif [[ -n "$_resume_state" ]]; then
        log_error "$STATE_FILE holds '${_resume_state:0:40}', a value the installer never writes: the file is damaged. Check it before running with --force."
    elif [[ -e "$STATE_FILE" || -L "$STATE_FILE" ]]; then
        log_error "$STATE_FILE is empty or unreadable: it is damaged or the previous run was cut off. Check it before running with --force."
    else
        log_error "To reinstall - pass --force (or AWG_FORCE_REINSTALL=1)."
        log_error "WARNING: a reinstall will rerun Step 1 (sysctl/swap/BBR) and Step 7 (service restart)."
    fi
    log_error "Obfuscation parameters (Jc/Jmin/Jmax/H1-H4/I1) survive UNLESS you pass"
    log_error "--preset/--jc/--jmin/--jmax (those flags regenerate the whole set - every"
    log_error "issued client config would have to be reissued via regen); --no-cps removes I1."
    log_error "To manage clients:  sudo bash $MANAGE_SCRIPT_PATH help"
    log_error "To fully uninstall: sudo bash $0 --uninstall"
    # An apt retry ban left by a cut-short run is never removed on this path.
    if [[ -e "$APT_NORETRY_CONF" ]]; then
        log_warn "$APT_NORETRY_CONF was left by a cut-short run: apt on this machine does not retry downloads. If the installer is not running now, delete it: rm -f $APT_NORETRY_CONF"
    fi
    # Code 0 only for a finished install: that is how automation reads it
    # (--no-reboot). A finished install removes its state file, so any file
    # left (an unfinished step, empty or broken) gives 1.
    [[ ! -e "$STATE_FILE" && ! -L "$STATE_FILE" ]] || exit 1
    exit 0
fi

initialize_setup
# Before the first package download of this run (cleanup_system in step 1 and,
# on a resumed run, steps 2-7): CVE-2026-109518.
_apt_noretry_enable

while (( current_step < 99 )); do
    log "Executing step $current_step..."
    case $current_step in
        1) step1_update_and_optimize ;;
        2) step2_install_amnezia ;;
        3) step3_check_module; current_step=4 ;;
        4) step4_setup_firewall; current_step=5 ;;
        5) step5_download_scripts; current_step=6 ;;
        6) step6_generate_configs; current_step=7 ;;
        7) step7_start_service; current_step=99 ;;
        *) die "Error: Unknown step $current_step." ;;
    esac
done

if (( current_step == 99 )); then step99_finish; fi
exit 0
