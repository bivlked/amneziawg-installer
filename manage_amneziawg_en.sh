#!/bin/bash

# Minimum Bash version check
if [[ "${BASH_VERSINFO[0]}" -lt 4 ]]; then
    echo "ERROR: Bash >= 4.0 required (current: ${BASH_VERSION})" >&2; exit 1
fi

# ==============================================================================
# AmneziaWG 3.x and 2.0 peer management script
# Author: @bivlked
# Version: 6.8.0
# Date: 2026-12-07
# Repository: https://github.com/bivlked/amneziawg-installer
# ==============================================================================

# --- Safe mode and Constants ---
# shellcheck disable=SC2034
SCRIPT_VERSION="6.8.0"
set -o pipefail
# awg show colours its labels when WG_COLOR_MODE=always is in the environment,
# even into a pipe. The secrets filter then does not recognise "header
# protection key" and lets the key through in show and check, check falsely
# reports "Obfuscation parameters not detected", and diagnose finds no
# jc/jmin/jmax lines, so the Jmin > Jmax check sees 0 and 0 and silently
# passes. Nothing here needs colour from the tools, so it is off for the whole
# script.
export WG_COLOR_MODE=never
# On Debian su without "-", like a run from cron, leaves PATH without the sbin
# directories. Then sysctl and ufw, which the script calls by name, are not found,
# and check falsely reports IP forwarding off and UFW not installed. The missing
# directories are appended, so the order the user chose is not overridden.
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
AWG_DIR="/root/awg"
SERVER_CONF_FILE="/etc/amnezia/amneziawg/awg0.conf"
CONFIG_FILE="$AWG_DIR/awgsetup_cfg.init"
KEYS_DIR="$AWG_DIR/keys"
COMMON_SCRIPT_PATH="$AWG_DIR/awg_common.sh"
LOG_FILE="$AWG_DIR/manage_amneziawg.log"
# The kernel module helper and the paths repair-module looks at (tests rewrite
# these three lines in a copy of the script; one assignment per line).
AWG_ENSURE_HELPER=/usr/local/sbin/amneziawg-ensure-module
KMOD_MODULES_DIR=/lib/modules
KMOD_SYS_DIR=/sys/module
# Helper of the CVE-2026-98432 guard (set by the installer); tests replace the path.
AWG_IPOPTS_HELPER=/usr/local/sbin/amneziawg-ipopts-guard
NO_COLOR=0
VERBOSE_LIST=0
JSON_OUTPUT=0
CLI_CARRIER=""
EXPIRES_DURATION=""
CLI_ADD_EXPIRES_SEEN=0

# --- Auto-cleanup of temporary files and directories ---
# _manage_temp_dirs holds mktemp -d paths for backup/restore.
# _awg_cleanup from awg_common.sh removes files (awg_mktemp), but not
# directories — so this is chained cleanup: first our directories, then
# the library one. Ensures that SIGINT during backup_configs/restore_backup
# does not leave orphan /tmp/tmp.XXXX (audit).
_manage_temp_dirs=()

# The path is written to a named variable (printf -v), NOT via command
# substitution: with td=$(manage_mktempdir) the append to _manage_temp_dirs
# happened in the subshell and was lost, so cleanup on INT/TERM/EXIT never
# removed those dirs. Call: manage_mktempdir_var td || die ...
manage_mktempdir_var() {
    local __rv="$1" __d
    __d=$(mktemp -d) || return 1
    _manage_temp_dirs+=("$__d")
    printf -v "$__rv" '%s' "$__d"
}

_manage_cleaned=0
_manage_cleanup() {
    # Idempotent: on INT/TERM it is called from the signal handler, then again on
    # EXIT - the repeat must be a no-op.
    [[ "$_manage_cleaned" -eq 1 ]] && return 0
    _manage_cleaned=1
    local d
    for d in "${_manage_temp_dirs[@]}"; do
        [[ -d "$d" ]] && rm -rf "$d"
    done
    type _awg_cleanup &>/dev/null && _awg_cleanup
    # The third-line module probe (restore into 3.1) cleans up after itself and
    # leaves a record only when the temporary interface could not be removed.
    # Parsing a record from the shared directory is not attempted here, but a
    # possible leftover on a working server must not go unmentioned either.
    if [[ -e "${TMPDIR:-/tmp}/awg31probe.$$.iface" ]]; then
        log_warn "The module probe may have left a temporary interface: find it with ip link show type amneziawg | grep awgp$$ and remove it with ip link del <name>. Probe record: ${TMPDIR:-/tmp}/awg31probe.$$.iface"
    fi
}
# On INT/TERM the cleanup used to run but the script did NOT exit - execution
# continued past the interrupted command and cleanup ran again on EXIT. A signal
# now means cleanup + explicit 130/143. restore_backup installs its OWN INT/TERM
# handler (with rollback) for its destructive phase and clears it in _restore_cleanup.
_manage_on_signal() {
    _manage_cleanup
    exit "$1"
}

# ==============================================================================
# JSON helpers (v5.21.0)
# ==============================================================================
# Defined BEFORE the EXIT trap is installed: _manage_on_exit calls
# _json_exit_guard, which calls json_escape. An early exit (option error)
# without these definitions would print "command not found" instead of the
# emergency JSON.

# Byte-wise replacement of invalid UTF-8 with U+FFFD. A replacement, not
# iconv -c: silently dropping bytes makes an error text meaningless exactly
# when it matters most. iconv prints the valid prefix up to the first bad
# byte: take the prefix, replace the byte, re-run the tail.
# Called only after validation already failed - zero cost on valid input.
_json_utf8_sanitize() {
    local s="$1" out="" prefix
    local LC_ALL=C   # ${#} and ${:offset} must count BYTES, not characters
    while [[ -n "$s" ]]; do
        if printf '%s' "$s" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; then
            out+="$s"
            break
        fi
        # Sentinel X preserves the prefix's trailing newlines ($() strips them).
        prefix=$(printf '%s' "$s" | iconv -f UTF-8 -t UTF-8 2>/dev/null; printf X)
        prefix="${prefix%X}"
        out+="${prefix}"$'\xEF\xBF\xBD'
        s="${s:$(( ${#prefix} + 1 ))}"
    done
    printf '%s' "$out"
}

# Escape a string for safe JSON inclusion. Beyond the basic \ " \n \r \t
# this escapes ALL C0 controls (0x01-0x1F) as \u00XX - jq rejects raw ESC/BEL
# (same class as the ESC-in-vpn:// bug in v5.20.0), and the emergency path
# feeds arbitrary error text and --conf-dir paths in here. Invalid UTF-8 ->
# U+FFFD. NUL is not handled: a bash variable cannot carry it.
json_escape() {
    local s="$1"
    # Fork-free fast-path via printf %q: clean strings (names, IPs, our
    # status literals) come back from %q unchanged - no iconv spawn needed
    # (matters for list/stats: hundreds of calls per run). Broken bytes and
    # C0 are ALWAYS quoted by %q ($'...') -> they take the iconv path.
    # A false positive (spaces/parens) costs one cheap validation.
    # NOT usable as a detector on its own: comparing char length == byte
    # length misses broken UTF-8 (each bad byte counts as a "character").
    local _q
    printf -v _q '%q' "$s"
    if [[ "$_q" != "$s" ]] && command -v iconv >/dev/null 2>&1; then
        if ! printf '%s' "$s" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; then
            s=$(_json_utf8_sanitize "$s"; printf X)
            s="${s%X}"
        fi
    fi
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    # Rare path: remaining C0 (after the replacements above, \n\r\t are gone).
    if [[ "$s" =~ [[:cntrl:]] ]]; then
        local _i _ch _u
        for _i in 1 2 3 4 5 6 7 8 11 12 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31; do
            printf -v _ch "\\$(printf '%03o' "$_i")"
            [[ "$s" == *"$_ch"* ]] || continue
            printf -v _u '\\u%04x' "$_i"
            s="${s//$_ch/$_u}"
        done
    fi
    printf '%s' "$s"
}

# The single point that prints JSON to stdout. Contract rule: with --json,
# stdout carries EXACTLY ONE JSON document, including any failure.
_JSON_EMITTED=0
_JSON_ERR=""
json_out() {
    [[ "${JSON_OUTPUT:-0}" -eq 1 ]] || return 0
    [[ "$_JSON_EMITTED" -eq 1 ]] && return 0    # double-emission protection
    _JSON_EMITTED=1
    printf '%s\n' "$1"
}

# Emergency emission on EXIT: any exit path with rc!=0 that has not printed
# its envelope (die, bare exit, strict-confirm refusal, signal, usage error)
# leaves the bot {"command","ok":false,"error","rc"} instead of empty stdout.
# rc arrives as an ARGUMENT: the guard is called from _manage_on_exit, and
# reading $? here would be too late. The error field is human-readable text
# (may be localized); bots must decide by ok/rc/status.
_json_exit_guard() {
    local rc="$1"
    [[ "${JSON_OUTPUT:-0}" -eq 1 && "$_JSON_EMITTED" -eq 0 && "$rc" -ne 0 ]] || return 0
    # show/diagnose are outside the JSON contract (--json documented as
    # unsupported): their human output already went to stdout, an emergency
    # object on top would produce a mixed stream instead of "exactly one".
    case "${COMMAND:-}" in show|diagnose) return 0 ;; esac
    json_out "{\"command\":\"$(json_escape "${COMMAND:-}")\",\"ok\":false,\"error\":\"$(json_escape "${_JSON_ERR:-command failed}")\",\"rc\":$rc}"
}

# The ONLY EXIT handler. The guard lives here, NOT inside the idempotent
# _manage_cleanup: the signal path calls cleanup directly (at that moment $?
# is not yet 130/143 - the guard would report a wrong rc), and the repeated
# cleanup call on EXIT hits _manage_cleaned=1 (a guard placed after that
# check would never run). Here rc is honest on all paths, including the
# exit 130/143 from the signal hooks.
_manage_on_exit() {
    local rc=$?
    _json_exit_guard "$rc"
    _manage_cleanup
}
trap _manage_on_exit EXIT
trap '_manage_on_signal 130' INT
trap '_manage_on_signal 143' TERM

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

# --- Argument handling ---
COMMAND=""
HELP_EXIT_RC=0   # C1: 0 = explicit help (exit 0); set to 1 for usage errors
ARGS=()
CLI_CONF_DIR_SET=0
while [[ $# -gt 0 ]]; do
    case $1 in
        -h|--help)         COMMAND="help"; HELP_EXIT_RC=0; break ;;
        -v|--verbose)      VERBOSE_LIST=1; shift ;;
        --no-color)        NO_COLOR=1; shift ;;
        --json)            JSON_OUTPUT=1; shift ;;
        --expires=*)       EXPIRES_DURATION="${1#*=}"; CLI_ADD_EXPIRES_SEEN=1; shift ;;
        --conf-dir=*)      AWG_DIR="${1#*=}"; CLI_CONF_DIR_SET=1; shift ;;
        --server-conf=*)   SERVER_CONF_FILE="${1#*=}"; shift ;;
        --apply-mode=*)
            # Stash only; validation happens AFTER the loop (see below):
            # inside the loop --json may not be parsed yet ('add x
            # --apply-mode=bad --json') and the emergency JSON guard
            # would stay silent on an error here.
            _CLI_APPLY_MODE="${1#*=}"
            shift ;;
        --psk)             CLI_ADD_PSK=1; shift ;;
        --no-psk)          CLI_ADD_NO_PSK=1; shift ;;
        --allowed-ips=*)   CLI_ADD_ALLOWED_IPS="${1#*=}"; CLI_ADD_ALLOWED_IPS_SEEN=1; shift ;;
        --reset-routes)    CLI_RESET_ROUTES=1; shift ;;
        --yes)             CLI_YES=1; shift ;;
        --carrier=*)       CLI_CARRIER="${1#*=}"; shift ;;
        --vpn)             CLI_QR_VPN=1; shift ;;
        --*)               echo "Unknown option: $1" >&2; for _rest in "$@"; do [[ "$_rest" == "--json" ]] && JSON_OUTPUT=1; done; COMMAND="help"; HELP_EXIT_RC=1; break ;;
        *)
            if [[ -z "$COMMAND" ]]; then
                COMMAND=$1
            else
                ARGS+=("$1")
            fi
            shift ;;
    esac
done
CLIENT_NAME="${ARGS[0]}"
PARAM="${ARGS[1]}"
VALUE="${ARGS[2]}"

# Alias canonicalization (contract 3.2): a bot must not have to parse how the
# command was typed. The dispatcher below matches both spellings, so this is
# safe for the human path too.
case "$COMMAND" in
    status) COMMAND="check" ;;
    repair) COMMAND="repair-module" ;;
esac

# --vpn is for qr only: with another command it would silently mean nothing.
if [[ "${CLI_QR_VPN:-0}" == "1" && "$COMMAND" != "qr" && "$COMMAND" != "help" ]]; then
    _JSON_ERR="--vpn works only with the qr command"
    echo "$_JSON_ERR" >&2
    exit 1
fi

# --psk and --no-psk are for add only: with another command (regen, list) they
# would silently mean nothing, and together they contradict each other.
if [[ "${CLI_ADD_PSK:-0}" == "1" || "${CLI_ADD_NO_PSK:-0}" == "1" ]] \
    && [[ "$COMMAND" != "add" && "$COMMAND" != "help" ]]; then
    _JSON_ERR="--psk and --no-psk work only with the add command"
    echo "$_JSON_ERR" >&2
    exit 1
fi
if [[ "${CLI_ADD_PSK:-0}" == "1" && "${CLI_ADD_NO_PSK:-0}" == "1" ]]; then
    _JSON_ERR="--psk and --no-psk contradict each other: keep one of them"
    echo "$_JSON_ERR" >&2
    exit 1
fi

# Validate --apply-mode after ALL options are parsed (--json is known now).
# A typo (--apply-mode=restrat) would silently act as syncconf - a user
# working around an issue with restart mode would never learn the mode
# did not apply.
if [[ -n "${_CLI_APPLY_MODE:-}" ]]; then
    case "$_CLI_APPLY_MODE" in
        syncconf|restart) export AWG_APPLY_MODE="$_CLI_APPLY_MODE" ;;
        *)
            _JSON_ERR="Invalid --apply-mode value: '$_CLI_APPLY_MODE' (expected: syncconf or restart)"
            echo "$_JSON_ERR" >&2
            exit 1 ;;
    esac
fi

# Without --conf-dir the work directory comes from the pointer of a non-default
# installation (installer with --conf-dir, #268), if there is one. help works
# with a broken pointer too; other commands stop rather than use /root/awg.
if [[ "$CLI_CONF_DIR_SET" -eq 0 ]]; then
    if ! _awg_ptr=$(_awg_dir_read_pointer); then
        if [[ "$COMMAND" != "help" ]]; then
            _JSON_ERR="broken work directory pointer"
            printf '%s\n' "${AWG_DIR_POINTER:-/etc/amneziawg-installer.dir}, the file that records the work directory of the installation, is broken (${_awg_ptr}). Fix it or give the directory explicitly: --conf-dir=DIR." >&2
            exit 1
        fi
        _awg_ptr=""
    fi
    [[ -n "$_awg_ptr" ]] && AWG_DIR="$_awg_ptr"
    unset _awg_ptr
fi

# Update paths after possible --conf-dir override
CONFIG_FILE="$AWG_DIR/awgsetup_cfg.init"
KEYS_DIR="$AWG_DIR/keys"
COMMON_SCRIPT_PATH="$AWG_DIR/awg_common.sh"
LOG_FILE="$AWG_DIR/manage_amneziawg.log"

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

    # WARN and ERROR go to stderr (symmetry with install_amneziawg.sh:110+,
    # important for CI/automation parsing: stdout = "data", stderr = "diagnostics").
    if [[ "$type" == "ERROR" || "$type" == "WARN" ]]; then
        printf "${color_start}%s${color_end}\n" "$entry" >&2
    elif [[ "${JSON_OUTPUT:-0}" -eq 1 ]]; then
        # In --json mode stdout must contain ONLY JSON (jq/automation).
        # Route INFO/DEBUG to stderr, otherwise list/show/stats --json print INFO
        # lines before the JSON and break parsing (confirmed on biHetzner).
        printf "${color_start}%s${color_end}\n" "$entry" >&2
    else
        printf "${color_start}%s${color_end}\n" "$entry"
    fi
}

log()       { log_msg "INFO" "$1"; }
log_warn()  { log_msg "WARN" "$1"; }
log_error() { log_msg "ERROR" "$1"; }
log_debug() { if [[ "$VERBOSE_LIST" -eq 1 ]]; then log_msg "DEBUG" "$1"; fi; }
# die mirrors the message into _JSON_ERR so the guard's emergency JSON
# carries meaningful text instead of the default "command failed".
die()       { _JSON_ERR="$1"; log_error "$1"; exit 1; }

# ==============================================================================
# Utilities
# ==============================================================================

is_interactive() { [[ -t 0 && -t 1 ]]; }

# Escape special characters for sed (prevents command injection)
escape_sed() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//&/\\&}"
    s="${s//#/\\#}"
    s="${s////\\/}"
    printf '%s' "$s"
}

confirm_action() {
    # CLI flag --yes or ENV AWG_YES=1 skip the confirm prompt — useful for
    # scripts, cron, Ansible and interactive calls that pre-confirmed.
    if [[ "${CLI_YES:-0}" == "1" || "${AWG_YES:-0}" == "1" ]]; then
        return 0
    fi
    if ! is_interactive; then
        # AWG_STRICT_CONFIRM=1 (opt-in, v5.21.0): a non-interactive run without
        # an explicit --yes/AWG_YES=1 is refused instead of silently approved -
        # protects destructive commands in pipelines where nobody watches the
        # screen. Default 0 keeps prior behavior; strictly the string "1".
        # The ENV applies per run and is NOT persisted to awgsetup_cfg.init.
        if [[ "${AWG_STRICT_CONFIRM:-0}" == "1" ]]; then
            _JSON_ERR="AWG_STRICT_CONFIRM=1: non-interactive run requires --yes"
            log_error "AWG_STRICT_CONFIRM=1: non-interactive run requires --yes (or AWG_YES=1). Action cancelled."
            return 1
        fi
        return 0
    fi
    local action="$1" subject="$2"
    read -rp "Are you sure you want to $action $subject? [y/N]: " confirm < /dev/tty
    # Accept y/yes (case-insensitive) plus stray whitespace/CR around it.
    if [[ "$confirm" =~ ^[[:space:]]*[Yy]([Ee][Ss])?[[:space:]]*$ ]]; then
        return 0
    else
        _JSON_ERR="confirmation denied"
        log "Action cancelled."
        return 1
    fi
}

validate_client_name() {
    local name="$1"
    if [[ -z "$name" ]]; then log_error "Name is empty."; return 1; fi
    if [[ ${#name} -gt 63 ]]; then log_error "Name exceeds 63 chars."; return 1; fi
    if ! [[ "$name" =~ ^[a-zA-Z0-9_-]+$ ]]; then log_error "Name contains invalid characters."; return 1; fi
    return 0
}

# JSON entry for a successful regen (v5.21.0). qr/vpnuri are paths if the
# file exists at response time. regenerate_client removes the old ones before
# it rewrites the .conf and rebuilds them best-effort: a file that was not
# built gives null, not a path to an old copy; the contract gives no freshness
# guarantee against a parallel operation.
_regen_json_entry() {
    local name="$1" _jqr="null" _juri="null" _cd
    _cd=$(awg_client_dir "$name")
    [[ -f "$_cd/${name}.png" ]] && _jqr="\"$(json_escape "$_cd/${name}.png")\""
    [[ -f "$_cd/${name}.vpnuri" ]] && _juri="\"$(json_escape "$_cd/${name}.vpnuri")\""
    printf '%s' "{\"name\":\"$(json_escape "$name")\",\"status\":\"regenerated\",\"conf\":\"$(json_escape "$_cd/${name}.conf")\",\"qr\":$_jqr,\"vpnuri\":$_juri}"
}

# ==============================================================================
# Dependency check
# ==============================================================================

# Compatibility check between awg_common.sh and this script. The files are
# updated as a pair; if only one is refreshed, the mismatch otherwise surfaces
# as a "command not found" somewhere random (issue #183). We compare MAJOR.MINOR:
# a patch difference is fine (no breaking library changes within a minor), but a
# different minor or a library with no version (older than this check) = stop.
_check_common_compat() {
    local have="${AWG_COMMON_VERSION:-}"
    local want="$SCRIPT_VERSION"
    # Compare MAJOR and MINOR separately as NUMBERS, not via ${v%.*} (which would
    # collapse "5.20" and "5.9" into "5"). An X.Y.* shape with numeric X.Y is
    # required: an empty/two-component/non-numeric library version fails the
    # match and leads to die. Anything after MINOR (patch, -rc1) is ignored.
    local re='^([0-9]+)\.([0-9]+)\.'
    if [[ "$have" =~ $re ]]; then
        local have_mj="${BASH_REMATCH[1]}" have_mn="${BASH_REMATCH[2]}"
        if [[ "$want" =~ $re ]]; then
            [[ "$have_mj" == "${BASH_REMATCH[1]}" && "$have_mn" == "${BASH_REMATCH[2]}" ]] && return 0
        fi
    fi
    die "awg_common.sh (${have:-no version}) is incompatible with manage_amneziawg.sh ($want). Update both halves to the same version:
  wget -O $AWG_DIR/manage_amneziawg.sh https://raw.githubusercontent.com/bivlked/amneziawg-installer/v$want/manage_amneziawg_en.sh
  wget -O $COMMON_SCRIPT_PATH https://raw.githubusercontent.com/bivlked/amneziawg-installer/v$want/awg_common_en.sh
  chmod 700 $AWG_DIR/manage_amneziawg.sh $COMMON_SCRIPT_PATH"
}

check_dependencies() {
    log "Checking dependencies..."
    local ok=1

    if [[ ! -f "$CONFIG_FILE" ]]; then
        log_error "Not found: $CONFIG_FILE"
        ok=0
    fi
    if [[ ! -f "$COMMON_SCRIPT_PATH" ]]; then
        log_error "Not found: $COMMON_SCRIPT_PATH"
        ok=0
    fi
    if [[ ! -f "$SERVER_CONF_FILE" ]]; then
        log_error "Not found: $SERVER_CONF_FILE"
        ok=0
    fi
    if [[ "$ok" -eq 0 ]]; then
        die "Installation files not found. Run install_amneziawg_en.sh."
    fi

    if ! command -v awg &>/dev/null; then die "'awg' not found."; fi
    if ! command -v qrencode &>/dev/null; then log_warn "qrencode not found (QR codes will not be created)."; fi

    # Load common library.
    # Reset before sourcing so the version comes ONLY from the library, not from
    # an inherited environment (otherwise an old library with no variable could
    # falsely pass the compatibility check).
    unset AWG_COMMON_VERSION
    # shellcheck source=/dev/null
    source "$COMMON_SCRIPT_PATH" || die "Failed to load $COMMON_SCRIPT_PATH"
    _check_common_compat
    # A same-minor library older than the xtrace self-guard: without a fallback,
    # every guarded manage function (list, stats, check, diagnose, modify, the
    # service status) would fail under bash -x with "command not found". The
    # fallback repeats the library one: without turning tracing off, the self-guard
    # line would call the function again and again.
    declare -F _awg_xtrace_guard >/dev/null || _awg_xtrace_guard() { local _xt=0 _rc=0; case $- in *x*) _xt=1; set +x ;; esac; "$@" || _rc=$?; if (( _xt )); then set -x; fi; return "$_rc"; }

    log "Dependencies OK."
}

# ==============================================================================
# Backup
# ==============================================================================

# _init_clients_subdir <init>: 1 when the init holds CLIENTS_SUBDIR=1, 0 when the
# key is absent or 0, and bad when the key line is there but its value is
# neither 0 nor 1. The file is read in a subshell by the same parser every
# command uses, and the key from the environment does not leak into the answer.
_init_clients_subdir() {
    (unset CLIENTS_SUBDIR; safe_load_config "$1" >/dev/null 2>&1
     if [[ "${CLIENTS_SUBDIR:-}" == 1 ]]; then echo 1
     elif [[ -z "${CLIENTS_SUBDIR:-}" ]] && grep -qE '^[[:space:]]*(export[[:space:]]+)?CLIENTS_SUBDIR=' "$1" 2>/dev/null; then echo bad
     else echo 0; fi)
}

# _restore_client_dest <file from the archive's clients/> <client folder>: where
# it goes back. Client files go to the client folder, the rest
# (awgsetup_cfg.init) to $AWG_DIR, as before 6.6.0.
_restore_client_dest() {
    # A server config next to the clients (--server-conf inside $AWG_DIR) goes back where it was.
    if [[ "$SERVER_CONF_FILE" == "$AWG_DIR/${1##*/}" ]]; then
        printf '%s\n' "$AWG_DIR/${1##*/}"
        return 0
    fi
    case "${1##*/}" in
        *.conf|*.png|*.vpnuri) printf '%s\n' "$2/${1##*/}" ;;
        *) printf '%s\n' "$AWG_DIR/${1##*/}" ;;
    esac
}

# Internal function: performs backup without acquiring a lock.
# Called only from a context where .awg_backup.lock is already held.
#
# Error handling contract (v5.11.0 A1.1):
#   - Critical artifacts (awg0.conf, CONFIG_FILE, server_*.key, client
#     *.conf, $KEYS_DIR/*) — on cp failure, return 1 (no silent skip).
#     A corrupted backup is more dangerous than a missing one.
#   - Optional (QR *.png, *.vpnuri, expiry/, cron) — cp failure → log_warn,
#     continue. They can be regenerated from config.
#   - Missing globs (no clients yet) is distinguished from cp-failure via
#     compgen -G pre-check.
# On success, sets LAST_BACKUP_PATH (used by restore_backup for rollback
# snapshot).
_backup_configs_nolock() {
    # --no-prune: do not delete old backups after creating one. Used by the
    # pre-restore snapshot: otherwise, with 10 backups already present, prune
    # would drop the oldest one, which may be exactly the backup selected for
    # restore (it lives in the same $AWG_DIR/backups directory).
    # --snapshot: the pre-restore snapshot. The header protection key file (a
    # regular file; restore refuses a link or a directory before the snapshot) is
    # taken as it is, without the consistency check: rollback must return exactly
    # what was there, and restore must stay a way to repair a damaged key.
    local no_prune=0 snapshot=0
    while [[ "${1:-}" == --* ]]; do
        case "$1" in
            --no-prune) no_prune=1 ;;
            --snapshot) snapshot=1 ;;
            *) break ;;
        esac
        shift
    done
    log "Creating backup..."
    local bd="$AWG_DIR/backups"
    # Mode 700 only when the directory is created: a chmod on an existing one
    # with an ACL recomputes the mask and turns the named entries off (issue #256).
    if [[ ! -d "$bd" ]]; then
        mkdir -m 700 "$bd" || die "mkdir error $bd"
    fi
    local ts bf td
    # Millisecond precision in the timestamp prevents collisions on rapid-fire
    # backups (e.g. regen → backup → modify → backup within the same second).
    ts=$(date +%F_%H-%M-%S.%3N)
    bf="$bd/awg_backup_${ts}.tar.gz"
    # tar would overwrite a file at this path and leave it its old mode.
    if [[ -e "$bf" || -L "$bf" ]]; then
        die "Backup path is already taken: $bf. Remove that file or try again later."
    fi
    manage_mktempdir_var td || die "Failed to create temp directory"

    mkdir -p "$td/server" "$td/clients" "$td/keys"

    # Server config (mandatory)
    if [[ -f "$SERVER_CONF_FILE" ]]; then
        if ! cp -a "$SERVER_CONF_FILE" "$td/server/"; then
            log_error "Failed to save $SERVER_CONF_FILE to backup."
            rm -rf "$td"
            return 1
        fi
    else
        log_warn "Server config missing ($SERVER_CONF_FILE) — will not be in backup."
    fi
    # Optional sidecar files next to awg0.conf (modify backups, etc.)
    if compgen -G "${SERVER_CONF_FILE}.*" > /dev/null; then
        cp -a "${SERVER_CONF_FILE}".* "$td/server/" 2>/dev/null || \
            log_warn "Failed to save ${SERVER_CONF_FILE}.* (non-critical)."
    fi

    # Client metadata (mandatory)
    if [[ -f "$CONFIG_FILE" ]]; then
        if ! cp -a "$CONFIG_FILE" "$td/clients/"; then
            log_error "Failed to save $CONFIG_FILE to backup."
            rm -rf "$td"
            return 1
        fi
    fi
    # Client files (*.conf required, *.png and *.vpnuri when possible, they are
    # regenerated from the configs) from $AWG_DIR and from $AWG_DIR/clients
    # (D#436) into one clients/ section of the archive, as before 6.6.0. Files of
    # one client in both folders are a refusal: the archive would merge them into
    # one set, and the second copy of a file name would silently overwrite the
    # first.
    local _bd _bf _bn _nm
    for _bd in "$AWG_DIR" "$AWG_DIR/clients"; do
        for _bf in "$_bd"/*.conf "$_bd"/*.png "$_bd"/*.vpnuri; do
            [[ -e "$_bf" || -L "$_bf" ]] || continue
            _bn="${_bf##*/}"
            _nm="${_bn%.vpnuri.png}"; _nm="${_nm%.png}"; _nm="${_nm%.vpnuri}"; _nm="${_nm%.conf}"
            if [[ "$_bd" != "$AWG_DIR" ]] && awg_client_in_both "$_nm"; then
                log_error "Files of client $_nm are both in $AWG_DIR and in $AWG_DIR/clients - backup not created. Keep one copy and try again."
                rm -rf "$td"
                return 1
            fi
            if [[ -e "$td/clients/$_bn" || -L "$td/clients/$_bn" ]]; then
                log_error "File $_bn is both in $AWG_DIR and in $AWG_DIR/clients - backup not created. Keep one copy and try again."
                rm -rf "$td"
                return 1
            fi
            if [[ "$_bn" == *.conf ]]; then
                if ! cp -a "$_bf" "$td/clients/"; then
                    log_error "Failed to save client *.conf files to backup."
                    rm -rf "$td"
                    return 1
                fi
            else
                cp -a "$_bf" "$td/clients/" 2>/dev/null || \
                    log_warn "Failed to save $_bf (non-critical)."
            fi
        done
    done

    # Client keys (critical when present)
    if compgen -G "$KEYS_DIR/*" > /dev/null; then
        if ! cp -a "$KEYS_DIR"/* "$td/keys/"; then
            log_error "Failed to save client keys ($KEYS_DIR) to backup."
            rm -rf "$td"
            return 1
        fi
    fi

    # Server keys (mandatory when present)
    if [[ -f "$AWG_DIR/server_private.key" ]]; then
        if ! cp -a "$AWG_DIR/server_private.key" "$td/"; then
            log_error "Failed to save server_private.key to backup."
            rm -rf "$td"
            return 1
        fi
    fi
    if [[ -f "$AWG_DIR/server_public.key" ]]; then
        if ! cp -a "$AWG_DIR/server_public.key" "$td/"; then
            log_error "Failed to save server_public.key to backup."
            rm -rf "$td"
            return 1
        fi
    fi

    # Header protection key (3.1). On a 3.1 installation it is mandatory: without
    # it the backup cannot be restored into a working server. awg_hpk_ensure checks
    # the file against awg0.conf and restores a lost file from the config; a
    # mismatch refuses the backup with the reason named. The pre-restore snapshot
    # takes the file as it is (see --snapshot).
    local _hpk _hpk_gen
    if ! _hpk=$(awg_hpk_path); then
        log_error "AWG_DIR is not set: the header protection key would be missing from the backup."
        rm -rf "$td"
        return 1
    fi
    if (( snapshot )); then
        if [[ -f "$_hpk" && ! -L "$_hpk" ]] && ! cp -a "$_hpk" "$td/"; then
            log_error "Failed to save $_hpk to the snapshot."
            rm -rf "$td"
            return 1
        fi
    else
        # Checked under any marker: a broken marker, or marker 2.0 with a key in
        # awg0.conf, would give an archive that restore then refuses. Without a key
        # awg_hpk_ensure only warns, and the backup goes on as before.
        if ! awg_hpk_ensure manage; then
            log_error "The header protection key does not match the installation (reason above) - backup not created: such an archive would not restore."
            rm -rf "$td"
            return 1
        fi
        _hpk_gen=$(_awg_generation_from_init "$CONFIG_FILE") || _hpk_gen=""
        if [[ "$_hpk_gen" == "3.1" ]]; then
            if ! cp -a "$_hpk" "$td/" || ! chmod 600 "$td/server_hpk.key"; then
                log_error "3.1 installation: the header protection key ($_hpk) was not saved - backup not created."
                rm -rf "$td"
                return 1
            fi
        fi
    fi

    # Expiry (critical — Unix epoch timestamps cannot be recovered from
    # other configs). Losing this data changes expiry-enforcement behavior
    # after restore.
    if [[ -d "${EXPIRY_DIR:-$AWG_DIR/expiry}" ]]; then
        if ! cp -a "${EXPIRY_DIR:-$AWG_DIR/expiry}" "$td/expiry"; then
            log_error "Failed to save expiry/ to backup."
            rm -rf "$td"
            return 1
        fi
    fi
    # Cron awg-expiry (critical — without it expiry-enforcement stops working).
    if [[ -f /etc/cron.d/awg-expiry ]]; then
        if ! cp -a /etc/cron.d/awg-expiry "$td/"; then
            log_error "Failed to save /etc/cron.d/awg-expiry to backup."
            rm -rf "$td"
            return 1
        fi
    fi

    # The archive is born under umask 077: 600 without an ACL, and with a default
    # ACL on backups/ the ACL sets the mode. A chmod after tar would reset its
    # mask (issue #256).
    ( umask 077; tar -czf "$bf" -C "$td" . ) || { rm -rf "$td"; rm -f "$bf"; die "tar error $bf"; }
    log_debug "tar: archive created $bf"
    rm -rf "$td"

    # Keep maximum 10 backups (unless --no-prune)
    if [[ "$no_prune" -eq 0 ]]; then
        find "$bd" -maxdepth 1 -name "awg_backup_*.tar.gz" -printf '%T@ %p\n' | \
            sort -nr | tail -n +11 | cut -d' ' -f2- | xargs -r rm -f || \
            log_warn "Error deleting old backups"
    fi

    LAST_BACKUP_PATH="$bf"
    log "Backup created: $bf"
}

backup_configs() {
    local backup_lockfile="${AWG_DIR}/.awg_backup.lock"
    local backup_lock_fd
    exec {backup_lock_fd}>"$backup_lockfile"
    if ! flock -x -w 30 "$backup_lock_fd"; then
        log_error "Backup lock timeout (30 sec). Another backup/restore operation is already running."
        exec {backup_lock_fd}>&-
        return 1
    fi
    # Additionally take the config lock: a concurrent `manage add/remove`
    # could modify awg0.conf/keys BETWEEN copying server/ and clients/ into
    # tmpdir - each file in the backup is intact (atomic mv) but the set is
    # desynchronized (peer mismatch on restore). restore_backup holds both
    # locks - backup must do the same. IMPORTANT: in restore
    # _backup_configs_nolock is called under an already-held config lock -
    # here the lock is taken only for the direct backup command (flock is
    # non-reentrant, see the contract in awg_common.sh).
    local config_lockfile="${AWG_DIR}/.awg_config.lock"
    local config_lock_fd
    exec {config_lock_fd}>"$config_lockfile"
    if ! flock -x -w 30 "$config_lock_fd"; then
        log_error "Config lock timeout (30 sec)."
        exec {config_lock_fd}>&-
        exec {backup_lock_fd}>&-
        return 1
    fi
    _backup_configs_nolock
    local _rc=$?
    exec {config_lock_fd}>&-
    exec {backup_lock_fd}>&-
    return "$_rc"
}

# Roll back to pre-restore snapshot (v5.11.0 A5.1).
# Called from restore_backup on any error after destructive ops start.
# Extracts the snapshot from $1 and copies files back to their original
# locations, then tries to start the service. Non-fatal if a particular
# cp fails: the goal is best-effort return to a working state so the
# user is not left without a VPN.
_restore_do_rollback() {
    local _snap="$1"
    if [[ -z "$_snap" || ! -f "$_snap" ]]; then
        log_error "Rollback snapshot unavailable ($_snap) — manual recovery required."
        return 1
    fi
    log_warn "Rolling back to pre-restore state ($(basename "$_snap"))..."
    local _rtd
    manage_mktempdir_var _rtd || {
        log_error "Failed to create rollback tmpdir. Manual: tar -xzf $_snap -C /"
        return 1
    }
    if ! tar -xzf "$_snap" --no-same-owner --no-same-permissions -C "$_rtd" 2>/dev/null; then
        rm -rf "$_rtd"
        log_error "Failed to unpack rollback snapshot ($_snap). Manual recovery: tar -xzf $_snap -C <target dir>"
        return 1
    fi
    local _scdir _inc=0
    _scdir=$(dirname "$SERVER_CONF_FILE")
    # Client files and keys are brought to exactly the snapshot, not laid over:
    # restore has already replaced them with the archived set, and a client from
    # the archive that did not exist before restore would otherwise stay next to
    # the previous ones (on a generation change - a profile of the other
    # generation).
    # The snapshot takes client configs and keys whole (a copy failure fails the
    # snapshot), QR codes and vpnuri files where it can, they are reissued from
    # the configs. A copy failure after the removal is said out loud: otherwise
    # rollback would silently leave an empty set with rolled_back=true.
    if [[ -d "$_rtd/clients" ]]; then
        rm -f "$AWG_DIR"/*.conf "$AWG_DIR"/*.png "$AWG_DIR"/*.vpnuri 2>/dev/null
        [[ -L "$AWG_DIR/clients" ]] \
            || rm -f "$AWG_DIR"/clients/*.conf "$AWG_DIR"/clients/*.png "$AWG_DIR"/clients/*.vpnuri 2>/dev/null
        if compgen -G "$AWG_DIR/*.conf" >/dev/null || compgen -G "$AWG_DIR/*.png" >/dev/null \
            || compgen -G "$AWG_DIR/*.vpnuri" >/dev/null || compgen -G "$AWG_DIR/clients/*.conf" >/dev/null \
            || compgen -G "$AWG_DIR/clients/*.png" >/dev/null || compgen -G "$AWG_DIR/clients/*.vpnuri" >/dev/null; then
            log_error "Rollback: could not remove the archived client files in $AWG_DIR - extra files stay next to the ones from the snapshot."
            _inc=1
        fi
    fi
    if [[ -d "$_rtd/keys" ]]; then
        rm -f "$KEYS_DIR"/* 2>/dev/null
        if compgen -G "$KEYS_DIR/*" >/dev/null; then
            log_error "Rollback: could not remove the archived client keys in $KEYS_DIR."
            _inc=1
        fi
    fi
    if compgen -G "$_rtd/server/*" >/dev/null && ! cp -a "$_rtd/server/"* "$_scdir/" 2>/dev/null; then
        log_error "Rollback: the server config was not returned to $_scdir. It is in the snapshot $_snap (directory server/)."
        _inc=1
    fi
    # Client files and expiry stamps go through awg_copy_inherit, as in restore
    # (issue #437): the snapshot is unpacked without ACLs, and under root's
    # umask 077 cp -a would give them an empty mask, taking away access granted
    # through an ACL.
    local _rf _dst _cf_bad=0 _cd_ok=1 _rcd="$AWG_DIR"
    if [[ -d "$_rtd/clients" ]]; then
        # The snapshot was taken from this server before the restore, so its
        # client file layout is the one this server had (D#436).
        [[ "$(_init_clients_subdir "$_rtd/clients/awgsetup_cfg.init")" == 1 ]] && _rcd="$AWG_DIR/clients"
        awg_client_dir_ensure "$_rcd" || { _cf_bad=1; _cd_ok=0; }
        for _rf in "$_rtd/clients/"*; do
            [[ -f "$_rf" ]] || continue
            _dst=$(_restore_client_dest "$_rf" "$_rcd")
            [[ $_cd_ok -eq 0 && "$_dst" == "$_rcd/"* && "$_rcd" != "$AWG_DIR" ]] && continue
            awg_copy_inherit "$_rf" "$_dst" 2>/dev/null || _cf_bad=1
        done
        chmod 600 "$CONFIG_FILE" 2>/dev/null
    fi
    if (( _cf_bad )); then
        log_error "Rollback: client files were not returned to $_rcd. They are in the snapshot $_snap (directory clients/)."
        _inc=1
    fi
    if compgen -G "$_rtd/keys/*" >/dev/null && ! cp -a "$_rtd/keys/"* "$KEYS_DIR/" 2>/dev/null; then
        log_error "Rollback: client keys were not returned to $KEYS_DIR. They are in the snapshot $_snap (directory keys/)."
        _inc=1
    fi
    local _kf
    for _kf in server_private.key server_public.key; do
        if [[ -f "$_rtd/$_kf" ]] && ! cp -a "$_rtd/$_kf" "$AWG_DIR/" 2>/dev/null; then
            log_error "Rollback: $_kf was not returned to $AWG_DIR. It is in the snapshot $_snap."
            _inc=1
        fi
    done
    # Header protection key file: as in the snapshot. restore does not start when
    # a link or a directory stands where the key belongs, so here it is either a
    # regular file or absent. Missing from the snapshot - restore put it in place,
    # so it goes; present - it comes back with mode 600, without following a link
    # at the destination.
    local _hpk
    if _hpk=$(awg_hpk_path 2>/dev/null); then
        if [[ -f "$_rtd/server_hpk.key" ]]; then
            if ! ( umask 077; cp --remove-destination "$_rtd/server_hpk.key" "$_hpk" ) 2>/dev/null \
                || ! chmod 600 "$_hpk" 2>/dev/null; then
                log_error "Rollback: the header protection key was not returned to $_hpk. It is in the snapshot $_snap."
                _inc=1
            fi
        elif [[ -f "$_hpk" && ! -L "$_hpk" ]]; then
            rm -f "$_hpk" 2>/dev/null || { log_error "Rollback: could not remove $_hpk placed by restore."; _inc=1; }
        fi
    fi
    # Expiry stamps are brought back to exactly the snapshot. restore may have
    # put stamps from the archive in place, and such a stamp on a client that
    # was permanent before restore would have cron delete it at the archived
    # deadline while the JSON says rolled_back=true. The snapshot copies the
    # whole directory, so a stamp missing from it came from the archive.
    local _edir="${EXPIRY_DIR:-$AWG_DIR/expiry}" _ef
    if [[ -d "$_edir" ]]; then
        for _ef in "$_edir"/*; do
            [[ -e "$_ef" || -L "$_ef" ]] || continue
            [[ -e "$_rtd/expiry/${_ef##*/}" ]] && continue
            rm -f "$_ef" 2>/dev/null
            if [[ -e "$_ef" || -L "$_ef" ]]; then
                log_error "Rollback: could not remove the archived expiry stamp $_ef - cron may delete client '${_ef##*/}' at the archived deadline. Remove the stamp by hand."
                _inc=1
            fi
        done
    fi
    if [[ -d "$_rtd/expiry" ]]; then
        mkdir -p "$_edir"
        local _ef_bad=0
        for _ef in "$_rtd/expiry"/*; do
            [[ -f "$_ef" ]] || continue
            awg_copy_inherit "$_ef" "$_edir/${_ef##*/}" "$AWG_DIR" 2>/dev/null || _ef_bad=1
        done
        if (( _ef_bad )); then
            log_error "Rollback: expiry stamps from the snapshot were not restored to $_edir - check client deadlines (manage list)."
            _inc=1
        fi
    fi
    if [[ -f "$_rtd/awg-expiry" ]] && ! cp -a "$_rtd/awg-expiry" /etc/cron.d/awg-expiry 2>/dev/null; then
        log_error "Rollback: /etc/cron.d/awg-expiry was not returned - without it expired clients are not removed. It is in the snapshot $_snap."
        _inc=1
    fi
    rm -rf "$_rtd"
    # Rollback files are in place - the JSON envelope reports rolled_back=true
    # even if the service below fails to start (FS state is already pre-restore).
    _RESTORE_ROLLED_BACK=1
    # A partial rollback is told apart in the JSON envelope: rollback_complete=false.
    _RESTORE_ROLLBACK_COMPLETE=1
    if (( _inc )); then
        _RESTORE_ROLLBACK_COMPLETE=0
        log_error "Rollback incomplete (reasons above): the missing files are in the snapshot $_snap."
    fi

    log "Rollback done — attempting to start service..."
    if systemctl start awg-quick@awg0; then
        log "Service started after rollback."
        return 0
    else
        log_error "Service did not start after rollback — check: systemctl status awg-quick@awg0"
        return 1
    fi
}

# Returns 0 when the path contains '..' as a COMPLETE component (parent
# traversal): exactly "..", a "../" prefix, "/../" in the middle or a trailing
# "/..". A ".." substring inside a name (my..backup.conf, v1..2) is legitimate -
# the old substring check falsely rejected such files when restoring
# foreign/modified archives.
_path_has_parent_component() {
    local p="$1"
    [[ "$p" == ".." || "$p" == "../"* || "$p" == *"/../"* || "$p" == *"/.." ]]
}

# _restore_check_candidate <unpacked backup> : check the restore candidate on ITS
# paths, in a subshell with CONFIG_FILE, SERVER_CONF_FILE and AWG_DIR overridden,
# not on the live ones. The key rules are those of awg_hpk_ensure: the marker from
# the backup init (no init in the backup - the marker stays live, as it does after
# restore), the key in its awg0.conf and the key file at the backup root agree; a
# lost file is restored from the config inside the unpacked directory. Then
# validate_awg_config on the candidate config; the checks print their own reasons.
_restore_check_candidate() {
    local td="$1" init
    init="$td/clients/awgsetup_cfg.init"
    [[ -f "$init" ]] || init="$CONFIG_FILE"
    (
        CONFIG_FILE="$init"
        SERVER_CONF_FILE="$td/server/$(basename "$SERVER_CONF_FILE")"
        AWG_DIR="$td"
        awg_hpk_ensure manage && validate_awg_config
    )
}

restore_backup() {
    local bf="$1"
    local bd="$AWG_DIR/backups"

    # 🔴 awg_copy_inherit appeared in the 6.4.1 library, and _check_common_compat
    # compares MAJOR.MINOR only. On a half-updated server (a new manage next to
    # an old library) restore would get as far as copying the clients and fail
    # after the service is already stopped. Check before any change.
    if ! declare -F awg_copy_inherit > /dev/null; then
        log_error "awg_common.sh is older than manage_amneziawg.sh (no awg_copy_inherit): update both scripts, restore not started."
        return 1
    fi

    if [[ -z "$bf" ]]; then
        if ! is_interactive; then
            die "Backup file path is required in non-interactive mode: restore <file>"
        fi
        if [[ ! -d "$bd" ]] || [[ -z "$(ls -A "$bd" 2>/dev/null)" ]]; then
            die "No backups found in $bd."
        fi
        local backups
        backups=$(find "$bd" -maxdepth 1 -name "awg_backup_*.tar.gz" | sort -r)
        if [[ -z "$backups" ]]; then die "No backups found."; fi

        echo "Available backups:"
        local i=1
        local bl=()
        while IFS= read -r f; do
            echo "  $i) $(basename "$f")"
            bl[$i]="$f"
            ((i++))
        done <<< "$backups"

        read -rp "Number to restore (0-cancel): " choice < /dev/tty
        if ! [[ "$choice" =~ ^[0-9]+$ ]] || [[ "$choice" -eq 0 ]] || [[ "$choice" -ge "$i" ]]; then
            log "Cancelled."
            return 1
        fi
        bf="${bl[$choice]}"
    fi

    if [[ ! -f "$bf" ]]; then die "Backup file '$bf' not found."; fi
    _RESTORE_SOURCE="$bf"   # for the restore JSON envelope (v5.21.0)
    log "Restoring from $bf"
    if ! confirm_action "restore" "configuration from '$bf'"; then return 1; fi

    # v5.11.0 A5.1: rollback infrastructure.
    # _rollback_snap is populated after _backup_configs_nolock — until that
    # point no destructive ops run, so no rollback is needed.
    # _destructive_ops_started=1 is set before the first destructive op
    # (after systemctl stop). We roll back only when the system has
    # actually been modified — otherwise copying the same bytes back is
    # needless overhead.
    # _restore_ok=1 is set only on final success.
    local _rollback_snap=""
    local _restore_ok=0
    local _destructive_ops_started=0
    local td=""

    # Acquire backup lock (outer) — prevents concurrent backup/restore operations
    local backup_lockfile="${AWG_DIR}/.awg_backup.lock"
    local backup_lock_fd
    exec {backup_lock_fd}>"$backup_lockfile"
    if ! flock -x -w 30 "$backup_lock_fd"; then
        log_error "Backup lock timeout (30 sec). Another backup/restore operation is already running."
        exec {backup_lock_fd}>&-
        return 1
    fi

    # Acquire config lock (inner) — prevents config changes during restore
    local config_lockfile="${AWG_DIR}/.awg_config.lock"
    local config_lock_fd
    exec {config_lock_fd}>"$config_lockfile"
    if ! flock -x -w 30 "$config_lock_fd"; then
        log_error "Config lock timeout (30 sec)."
        exec {config_lock_fd}>&-
        exec {backup_lock_fd}>&-
        return 1
    fi

    # Cleanup hook: fires on every return (via trap RETURN).
    # Rollback only when _restore_ok=0 AND _destructive_ops_started=1
    # AND _rollback_snap is captured. Always → remove temp dir and
    # release locks. First we clear the RETURN trap — bash's `trap ...
    # RETURN` has global lifetime, without this it would fire on any
    # subsequent return in this shell.
    _restore_cleanup() {
        # Order matters: capture $? (return code from restore_backup)
        # FIRST, then clear the RETURN trap. Swapping would break $?
        # capture because `trap - RETURN` is a builtin that clobbers
        # $? to 0. Reentrancy is impossible: `local` and `trap -` do
        # not invoke functions, and once `trap - RETURN` runs, our
        # trap is off.
        local _rc=$?
        # Clear RETURN and RESTORE the global INT/TERM (restore's local hooks are
        # set below). A plain `trap -` would reset them to default and the manager
        # would lose its B1 signal -> cleanup+exit behavior after a restore.
        trap - RETURN
        trap '_manage_on_signal 130' INT
        trap '_manage_on_signal 143' TERM
        if [[ $_restore_ok -eq 0 && $_destructive_ops_started -eq 1 && -n "$_rollback_snap" ]]; then
            _restore_do_rollback "$_rollback_snap" || true
        fi
        [[ -n "$td" && -d "$td" ]] && rm -rf "$td"
        [[ -n "${config_lock_fd:-}" ]] && { exec {config_lock_fd}>&-; } 2>/dev/null
        [[ -n "${backup_lock_fd:-}" ]] && { exec {backup_lock_fd}>&-; } 2>/dev/null
        return $_rc
    }
    trap _restore_cleanup RETURN
    # INT/TERM during restore: same rollback+cleanup as a normal return
    # (_restore_cleanup sees the local _restore_ok/_rollback_snap/td), then exit
    # with the signal code. Overrides the global _manage_on_signal so interrupting
    # the destructive phase does not leave the system without a rollback.
    # _restore_cleanup clears these hooks itself (trap - INT TERM above).
    trap '_restore_cleanup; exit 130' INT
    trap '_restore_cleanup; exit 143' TERM

    manage_mktempdir_var td || {
        log_error "Failed to create temp directory"
        return 1
    }

    # Pre-extraction validation: inspect tar contents before unpacking.
    # Defense-in-depth: our threat model (root-only local backups) makes
    # exploitation unlikely, but a crafted or substituted archive could use
    # path traversal (../), absolute paths, symlinks or device files to
    # overwrite arbitrary system files when extracted as root.

    # Type check via verbose listing: reject block/char/FIFO/symlink ('l')
    # and hardlink ('h') entries - both link classes are unsafe to extract.
    local _tar_verbose _vline _tc
    _tar_verbose=$(tar -tvzf "$bf" 2>/dev/null) || {
        log_error "Cannot read archive contents: $bf"
        return 1
    }
    while IFS= read -r _vline; do
        [[ -z "$_vline" ]] && continue
        _tc="${_vline:0:1}"
        case "$_tc" in
            b|c|p|h|l)
                log_error "Archive contains dangerous entry type ('${_tc}'): '${_vline}' — restore aborted."
                return 1
                ;;
        esac
    done <<< "$_tar_verbose"

    # Path check: absolute paths and path traversal
    local _tar_list _bad_entry
    _tar_list=$(tar -tzf "$bf" 2>/dev/null) || {
        log_error "Cannot read archive contents: $bf"
        return 1
    }
    while IFS= read -r _bad_entry; do
        [[ -z "$_bad_entry" ]] && continue
        # Absolute paths
        if [[ "$_bad_entry" == /* ]]; then
            log_error "Archive contains absolute path: '$_bad_entry' — restore aborted."
            return 1
        fi
        # Parent directory traversal ('..' as a complete path component only)
        if _path_has_parent_component "$_bad_entry"; then
            log_error "Archive contains path traversal (..): '$_bad_entry' — restore aborted."
            return 1
        fi
    done <<< "$_tar_list"
    log_debug "Pre-extraction check passed: $(echo "$_tar_list" | wc -l) files in archive."

    if ! tar -xzf "$bf" --no-same-owner --no-same-permissions -C "$td"; then
        log_error "tar error $bf"
        return 1
    fi

    # Post-extraction check: no symlinks in the unpacked tree
    local _symlinks
    _symlinks=$(find "$td" -type l 2>/dev/null)
    if [[ -n "$_symlinks" ]]; then
        log_error "Archive contains symlinks (possible symlink attack):"
        while IFS= read -r _sl; do log_error "  $_sl -> $(readlink "$_sl")"; done <<< "$_symlinks"
        return 1
    fi

    # Check backup completeness BEFORE stopping the service. A backup without a
    # server config is useless (a VPN cannot come up without it), and an empty
    # server/ used to crash `cp "$td/server/"*` AFTER the stop, forcing a rollback
    # of a working system. Checking before the destructive phase leaves the
    # service untouched and needs no rollback.
    local _srv_base
    _srv_base=$(basename "$SERVER_CONF_FILE")
    if [[ ! -f "$td/server/$_srv_base" ]]; then
        log_error "Incomplete backup: missing server config ($_srv_base) - restore aborted."
        return 1
    fi

    # The backup brings awgsetup_cfg.init back too, i.e. the generation marker.
    # A generation change on restore is not forbidden (explicit action, a
    # consistent set), but it must not be silent: the warning is printed HERE,
    # while the service is still running and the restore can still be aborted.
    # The compat gate compares MAJOR.MINOR only and this function is new: on a
    # server with an updated manage and an old library the call would fail
    # "command not found" silently (the issue #183 class). Warn about the library then.
    if command -v awg_restore_generation_notice >/dev/null 2>&1; then
        awg_restore_generation_notice "$td/clients/awgsetup_cfg.init" "$CONFIG_FILE"
    else
        log_warn "awg_common.sh is outdated: awg_restore_generation_notice is missing, the generation check on restore was skipped. Update the scripts (section 'How to Update Scripts' in ADVANCED.en.md)."
    fi

    # The whole candidate is checked BEFORE the snapshot and BEFORE the service
    # stops: the marker, the key in the config and the key file agree, the config
    # passes validation. A refusal here stops nothing, rewrites nothing and leaves
    # no snapshot behind.
    if ! _restore_check_candidate "$td"; then
        log_error "The backup failed the check (reason above) - restore cancelled, the service was not stopped, no files were changed."
        return 1
    fi
    local _cand_init="$td/clients/awgsetup_cfg.init" _cand_gen _hpk
    [[ -f "$_cand_init" ]] || _cand_init="$CONFIG_FILE"
    _cand_gen=$(_awg_generation_from_init "$_cand_init") || _cand_gen=""
    _hpk=$(awg_hpk_path) || { log_error "AWG_DIR is not set - restore cancelled."; return 1; }
    # A link or a directory where the key file belongs: the snapshot and rollback
    # cannot return it exactly, and a key write would miss. That is a manual edit,
    # a person sorts it out.
    if [[ -L "$_hpk" || ( -e "$_hpk" && ! -f "$_hpk" ) ]]; then
        log_error "$_hpk is not a regular file (a link or a directory): restore cancelled, the service was not stopped, no files were changed. Remove it by hand and run restore again."
        return 1
    fi
    # A 3.1 backup goes back only where the third line will come up: a
    # second-line module silently accepts the header protection key, the service
    # would start and clients could not connect. The check is the one the
    # installer runs at step 3 (decision Р6, 27 sep 2026).
    if [[ "$_cand_gen" == "3.1" ]]; then
        local _blk=""
        # A library without the check (a new manage with an older awg_common.sh of
        # the same MAJOR.MINOR) is a refusal, not a pass: not knowing means no here.
        if ! declare -F awg31_restore_blocker >/dev/null || ! declare -F _awg31_restore_blocker_reason >/dev/null; then
            log_error "awg_common.sh is outdated: it lacks the third-line environment check, and a 3.1 backup is not restored without it. Update the scripts (section 'How to Update Scripts' in ADVANCED.en.md). Restore cancelled, the service was not stopped, no files were changed."
            return 1
        fi
        _blk=$(awg31_restore_blocker) || :
        if [[ "$_blk" != pass ]]; then
            log_error "A 3.1 backup cannot be restored on this server: $(_awg31_restore_blocker_reason "$_blk"). The service would come up and clients could not connect. Restore cancelled, the service was not stopped, no files were changed."
            return 1
        fi
    fi

    if [[ -L "$AWG_DIR/clients" ]]; then
        log_error "$AWG_DIR/clients is a symbolic link, not a folder: restore cancelled, the service was not stopped, no files were changed."
        return 1
    fi
    log "Backing up current config..."
    # --no-prune: the backup selected for restore ($bf) lives in the same
    # backups dir; pruning after the pre-restore snapshot could delete it.
    if ! _backup_configs_nolock --no-prune --snapshot; then
        log_error "Failed to create backup of current configuration."
        return 1
    fi
    # Capture rollback snapshot (set by _backup_configs_nolock)
    _rollback_snap="${LAST_BACKUP_PATH:-}"

    log "Stopping service..."
    if ! systemctl stop awg-quick@awg0; then
        log_error "Service not stopped - restore cancelled, no files were changed (snapshot of the current state: ${_rollback_snap}). Check: systemctl status awg-quick@awg0"
        return 1
    fi
    # Device parameters, the header protection key among them, stick on a live
    # interface, so restore works only by recreating awg0. An interface left
    # after the stop is a refusal before any file is replaced. The service is
    # already stopped, so it is started again and the outcome is said plainly.
    if ip link show awg0 >/dev/null 2>&1; then
        log_error "Interface awg0 is still present after the service stopped - restore cancelled, no files were changed."
        if systemctl start awg-quick@awg0; then
            log_warn "The service is running again on the previous files. Take awg0 down (awg-quick down awg0) and run restore again."
        else
            log_error "The service did not start again: it is stopped and awg0 is still there. Take awg0 down (awg-quick down awg0), then systemctl start awg-quick@awg0 or run restore again."
            _log_service_status
        fi
        return 1
    fi

    # From here on destructive ops. All error paths → trap _restore_cleanup → rollback.
    _destructive_ops_started=1
    if [[ -d "$td/server" ]]; then
        log "Restoring server config..."
        local server_conf_dir
        server_conf_dir=$(dirname "$SERVER_CONF_FILE")
        mkdir -p "$server_conf_dir"
        if ! cp -a "$td/server/"* "$server_conf_dir/"; then
            log_error "Error copying server — restore aborted (triggering rollback)."
            return 1
        fi
        chmod 600 "$server_conf_dir"/*.conf 2>/dev/null
        chmod 700 "$server_conf_dir"
        log_debug "Server config restored to $server_conf_dir"
    fi

    if [[ -d "$td/clients" ]]; then
        log "Restoring client files..."
        # C11: clean replacement, not a merge. Remove stale client artifacts that
        # are absent from the backup (otherwise a client deleted since the backup
        # lingers as orphan .conf/.png/.vpnuri). Scope strictly to managed client
        # globs - never touch scripts, server keys, backups/, logs, .lock,
        # awgsetup_cfg.init.
        # The client file layout belongs to this server, not to the archive
        # (D#436): an archive of a server without the folder, restored onto an
        # install with --clients-subdir, puts the clients into $AWG_DIR/clients,
        # and the key in the init stays as it was.
        local _rsub _rcd="$AWG_DIR"
        _rsub=$(_init_clients_subdir "$CONFIG_FILE")
        [[ "$_rsub" == 1 ]] && _rcd="$AWG_DIR/clients"
        rm -f "$AWG_DIR"/*.conf "$AWG_DIR"/*.png "$AWG_DIR"/*.vpnuri \
            "$AWG_DIR"/clients/*.conf "$AWG_DIR"/clients/*.png "$AWG_DIR"/clients/*.vpnuri 2>/dev/null || true
        # An empty clients/ is a valid case (a server with no client configs):
        # the prune above already gives a clean replacement, so we just skip the
        # copy (without compgen the bare glob "$td/clients/"* would stay literal
        # and crash cp -> rollback).
        if compgen -G "$td/clients/*" > /dev/null; then
            # Copied with awg_copy_inherit, not cp -a with chmod 600 after: this
            # way the files get the default ACL of the directory, if any (issue #437).
            if ! awg_client_dir_ensure "$_rcd"; then
                log_error "Could not prepare folder $_rcd - restore aborted (triggering rollback)."
                return 1
            fi
            local _rf
            for _rf in "$td/clients/"*; do
                [[ -f "$_rf" ]] || continue
                if ! awg_copy_inherit "$_rf" "$(_restore_client_dest "$_rf" "$_rcd")"; then
                    log_error "Error copying ${_rf##*/} from clients - restore aborted (triggering rollback)."
                    return 1
                fi
            done
            if [[ "$_rsub" == 1 ]] || grep -qE '^(export[[:space:]]+)?CLIENTS_SUBDIR=' "$CONFIG_FILE" 2>/dev/null; then
                if ! _txn_set_init_key CLIENTS_SUBDIR "$_rsub"; then
                    log_error "Could not save CLIENTS_SUBDIR=$_rsub to $CONFIG_FILE - restore aborted (triggering rollback)."
                    return 1
                fi
            fi
            chmod 600 "$CONFIG_FILE" 2>/dev/null
            log_debug "Client files restored to $_rcd"
        else
            log_debug "Backup has no client files (clients/ empty) - skipping copy."
        fi
    fi

    if [[ -d "$td/keys" ]]; then
        log "Restoring keys..."
        mkdir -p "$KEYS_DIR"
        # C11: remove stale client keys absent from the backup (server keys live
        # in AWG_DIR, not KEYS_DIR, so they are not affected).
        rm -f "$KEYS_DIR"/* 2>/dev/null || true
        # C2: the backup's keys/ may be empty (server with no client keys).
        # Without a compgen guard the bare glob "$td/keys/*" would stay literal,
        # cp would fail and the whole restore would roll back. Empty keys/ is OK.
        if ! compgen -G "$td/keys/*" > /dev/null; then
            log_debug "Backup has no client keys (keys/ empty) - skipping, not an error."
        elif ! cp -a "$td/keys/"* "$KEYS_DIR/"; then
            log_error "Error copying keys — restore aborted (triggering rollback)."
            return 1
        else
            chmod 600 "$KEYS_DIR"/* 2>/dev/null
            log_debug "Keys restored to $KEYS_DIR"
        fi
    fi

    # Server keys: cp -a preserves the mode from the archive, so we force 600
    # regardless of the mode they had inside the backup (audit fix).
    if [[ -f "$td/server_private.key" ]]; then
        if ! cp -a "$td/server_private.key" "$AWG_DIR/"; then
            log_error "Error copying server_private.key — restore aborted (triggering rollback)."
            return 1
        fi
        chmod 600 "$AWG_DIR/server_private.key" 2>/dev/null || true
    fi
    if [[ -f "$td/server_public.key" ]]; then
        if ! cp -a "$td/server_public.key" "$AWG_DIR/"; then
            log_error "Error copying server_public.key — restore aborted (triggering rollback)."
            return 1
        fi
        chmod 600 "$AWG_DIR/server_public.key" 2>/dev/null || true
    fi
    # Header protection key: only for a 3.1 candidate, the file is already
    # checked against its awg0.conf. Mode 600 from creation, a link at the
    # destination is replaced rather than written through.
    if [[ "$_cand_gen" == "3.1" ]]; then
        if ! ( umask 077; cp --remove-destination "$td/server_hpk.key" "$_hpk" ) || ! chmod 600 "$_hpk"; then
            log_error "Error copying the header protection key to $_hpk - restore aborted (triggering rollback)."
            return 1
        fi
    fi

    if [[ -d "$td/expiry" ]]; then
        log "Restoring expiry data..."
        mkdir -p "${EXPIRY_DIR:-$AWG_DIR/expiry}"
        # C11: expiry is intentionally NOT pruned. Orphan stamps for nonexistent
        # clients are harmless: check_expired_clients detects on expiry that the
        # peer is absent from the config and cleans the stamp with the artifacts
        # itself. A prune here would be unsafe: both the rm and the following cp
        # are best-effort (|| true), so a copy failure after the prune would
        # silently leave expiry empty. The client artifacts themselves are
        # pruned above.
        local _ef
        for _ef in "$td/expiry/"*; do
            [[ -f "$_ef" ]] || continue
            awg_copy_inherit "$_ef" "${EXPIRY_DIR:-$AWG_DIR/expiry}/${_ef##*/}" "$AWG_DIR" || true
        done
    fi
    # An expiry stamp with no counterpart in the archive, for a client that IS
    # in the archive, is left over from the current state (a same-named client
    # created after the backup): without cleanup a client that is permanent in
    # the backup would inherit someone else's deadline and be deleted by cron.
    # Only stamps of names from the restored awg0.conf that are absent from the
    # archive's expiry/ (or when the archive has no expiry/ at all) are removed;
    # stamps of nonexistent clients are left alone (see C11 above), and so are
    # stamps from the archive.
    # Names come from sed, not from a loop over the lines: under bash -x such a
    # loop would print the server config PrivateKey line into the trace.
    local _exp_names _exp_name _exp_stamp
    _exp_names=$(sed -n 's/^#_Name = //p' "$td/server/$_srv_base")
    while IFS= read -r _exp_name; do
        [[ "$_exp_name" =~ ^[a-zA-Z0-9_-]+$ ]] || continue
        _exp_stamp="${EXPIRY_DIR:-$AWG_DIR/expiry}/$_exp_name"
        if [[ -e "$td/expiry/$_exp_name" ]]; then
            # The archive's stamp must actually land: the cp above is
            # best-effort, and if it failed the client would keep the current,
            # someone else's deadline.
            if ! cmp -s "$td/expiry/$_exp_name" "$_exp_stamp"; then
                log_error "The expiry stamp of client '$_exp_name' from the archive was not restored to $_exp_stamp - starting rollback."
                return 1
            fi
            continue
        fi
        if ! rm -f "$_exp_stamp" 2>/dev/null || [[ -e "$_exp_stamp" || -L "$_exp_stamp" ]]; then
            log_error "Could not remove the expiry stamp $_exp_stamp: client '$_exp_name', permanent in the backup, would inherit someone else's deadline - starting rollback."
            return 1
        fi
    done <<< "$_exp_names"
    # The expiry cron is not copied from the backup: it names the work directory
    # of the server where the backup was taken (not /root/awg on an install with
    # --conf-dir, #268). It is written anew for this server's directory; a
    # failure rolls back.
    if [[ -f "$td/awg-expiry" ]] && ! install_expiry_cron; then
        log_error "Could not write the client expiry cron - rolling back."
        return 1
    fi

    # Pre-flight: validate restored config BEFORE starting the service.
    # If the config is invalid awg-quick@awg0 will definitely fail — better
    # to roll back now and explain why than to start a broken service.
    if ! validate_awg_config >/dev/null 2>&1; then
        log_error "Restored server config failed validation — triggering rollback."
        return 1
    fi

    log "Starting service..."
    if ! systemctl start awg-quick@awg0; then
        log_error "Service start error — triggering rollback."
        _log_service_status
        return 1
    fi

    # Success — rollback not needed, trap only performs cleanup
    _restore_ok=1
    # The restored installation is not 3.1, and the key file of the previous 3.1
    # is still here: it is not deleted but moved to archive/<time>-3.1/, so the
    # way back to 3.1 stays open. The move is after a successful start, so
    # rollback never has to undo it.
    if [[ "$_cand_gen" != "3.1" ]] && [[ -e "$_hpk" || -L "$_hpk" ]]; then
        local _arch
        _arch="$AWG_DIR/archive/$(date +%F_%H-%M-%S.%3N)-3.1"
        if mkdir -p "$AWG_DIR/archive" && chmod 700 "$AWG_DIR/archive" && mkdir -m 700 "$_arch" \
            && mv -n "$_hpk" "$_arch/" && [[ ! -e "$_hpk" && ! -L "$_hpk" ]]; then
            log "The header protection key file moved to $_arch/: the restored ${_cand_gen:-2.0} installation does not use it."
        else
            log_warn "Could not move $_hpk to the archive: the ${_cand_gen:-2.0} installation does not use it, the file can be removed by hand."
        fi
    fi
    # The restore replaced awg0.conf and recreated the interface, so the
    # device-parameter snapshot has to be taken again: it must describe what is
    # on the live interface NOW, not what was there before the restore.
    awg_record_device_params
    log "Restore completed."
    return 0
}

# ==============================================================================
# Modify client parameter
# ==============================================================================

modify_client() {
    case $- in *x*) _awg_xtrace_guard modify_client "$@"; return ;; esac
    local name="$1" param="$2" value="$3"

    if [[ -z "$name" || -z "$param" || -z "$value" ]]; then
        log_error "Usage: modify <name> <param> <value>"
        return 1
    fi

    # Validation BEFORE taking the lock (early returns need no fd cleanup)
    local allowed_params="DNS|Endpoint|AllowedIPs|PersistentKeepalive"
    if ! [[ "$param" =~ ^($allowed_params)$ ]]; then
        log_error "Parameter '$param' cannot be changed via modify."
        log_error "Allowed parameters: ${allowed_params//|/, }"
        return 1
    fi

    case "$param" in
        DNS)
            # Structural validation of the DNS list: IPv4/IPv6 only, comma-separated,
            # no FQDN. Lives in the library's awg_validate_dns_list and is shared with
            # CLIENT_DNS from awgsetup_cfg.init: two inline copies drift, and the old
            # loop here expanded globs against the current directory.
            command -v awg_validate_dns_list >/dev/null 2>&1 || {
                log_error "awg_common.sh is outdated: awg_validate_dns_list is missing. Update both halves to the same version."
                return 1
            }
            awg_validate_dns_list "$value" || return 1
            ;;
        PersistentKeepalive)
            if ! [[ "$value" =~ ^[0-9]+$ ]] || [[ "$value" -gt 65535 ]]; then
                log_error "Invalid PersistentKeepalive: '$value' (expected: 0-65535)"
                return 1
            fi ;;
        Endpoint)
            # C5: beyond rejecting dangerous chars - positive host:port check.
            case "$value" in
                *$'\n'*|*$'\r'*|*\\*|*\"*|*\'*|*' '*|*$'\t'*|"")
                    log_error "Invalid Endpoint: '$value'"
                    return 1 ;;
            esac
            local _eh _ept
            if [[ "$value" == \[*\]:* ]]; then
                _eh="${value%]:*}"; _eh="${_eh#\[}"   # IPv6 without brackets
                _ept="${value##*]:}"
                _valid_ipv6 "$_eh" || { log_error "Invalid Endpoint '$value': malformed IPv6 host"; return 1; }
            else
                _eh="${value%:*}"; _ept="${value##*:}"
                _valid_host_or_ipv4 "$_eh" || { log_error "Invalid Endpoint '$value': expected host:port (FQDN / IPv4 / [IPv6])"; return 1; }
            fi
            { [[ "$_ept" =~ ^[0-9]+$ ]] && [[ "$_ept" -ge 1 && "$_ept" -le 65535 ]]; } || { log_error "Invalid Endpoint '$value': port must be 1-65535"; return 1; }
            ;;
        AllowedIPs)
            # C5: positive CIDR-list check. Since Issue #253 the check lives in
            # the library helper awg_validate_allowed_ips_list and is shared
            # with `add --allowed-ips`: two inline copies drift apart silently
            # (the forbidden-marker list once lived in two files and drifted -
            # it took a separate PR to fix).
            command -v awg_validate_allowed_ips_list >/dev/null 2>&1 || {
                log_error "awg_common.sh is outdated: awg_validate_allowed_ips_list is missing. Update both halves to the same version."
                return 1
            }
            awg_validate_allowed_ips_list "$value" || return 1
            ;;
    esac

    # Lock before state checks (TOCTOU protection against concurrent remove)
    local modify_lockfile="${AWG_DIR}/.awg_config.lock"
    local modify_lock_fd
    exec {modify_lock_fd}>"$modify_lockfile"
    if ! flock -x -w 10 "$modify_lock_fd"; then
        log_error "Could not acquire config lock (another operation in progress)"
        exec {modify_lock_fd}>&-
        return 1
    fi

    # Header protection key - before the first write: below, modify deletes the QR and
    # vpn:// and rewrites the .conf, and load_awg_params is reached only by
    # generate_vpn_uri at the end.
    command -v awg_hpk_ensure >/dev/null 2>&1 || {
        log_error "awg_common.sh is outdated: awg_hpk_ensure is missing. Update both halves to one version."
        _JSON_ERR="awg_common.sh is outdated: awg_hpk_ensure is missing"
        exec {modify_lock_fd}>&-
        return 1
    }
    if ! awg_hpk_ensure manage; then
        _JSON_ERR="header protection key is inconsistent"
        exec {modify_lock_fd}>&-
        return 1
    fi

    if ! grep -qxF "#_Name = ${name}" "$SERVER_CONF_FILE"; then
        exec {modify_lock_fd}>&-
        die "Client '$name' not found."
    fi

    # Client files in both folders (D#436): there is no telling which copy to edit.
    if ! awg_client_refuse_both "$name"; then
        exec {modify_lock_fd}>&-
        return 1
    fi
    local _cdir
    _cdir=$(awg_client_dir "$name")
    local cf="$_cdir/$name.conf"
    if [[ ! -f "$cf" ]]; then exec {modify_lock_fd}>&-; die "File $cf not found."; fi

    if ! grep -q -E "^${param}[[:space:]]*=" "$cf"; then
        log_error "Parameter '$param' not found in $cf."
        exec {modify_lock_fd}>&-
        return 1
    fi

    # The I1-I5 lines of the client config itself get the same check as the
    # server's: modify encodes the QR from this file as is (vpn:// takes I1-I5
    # from the server, which load_awg_params checks), and a dangerous value could
    # have reached it earlier, for example through a regen before the check
    # existed. Such a profile is not reissued, and neither the .conf nor the
    # files are touched.
    command -v awg_cps_check_safe >/dev/null 2>&1 || {
        log_error "awg_common.sh is outdated: awg_cps_check_safe is missing. Update both halves to one version."
        _JSON_ERR="awg_common.sh is outdated: awg_cps_check_safe is missing"
        exec {modify_lock_fd}>&-
        return 1
    }
    local _cl _ck _cw _cbad=0 _cfirst=""
    while IFS= read -r _cl || [[ -n "$_cl" ]]; do
        [[ "$_cl" =~ ^[[:space:]]*([Ii][1-5])[[:space:]]*=(.*)$ ]] || continue
        _ck="${BASH_REMATCH[1]}"
        if ! _cw=$(awg_cps_check_safe "${BASH_REMATCH[2]}"); then
            log_error "Parameter '$_ck' in $cf is unsafe: ${_cw} (upstream amneziawg-linux-kernel-module#233)"
            _cbad=1
            [[ -n "$_cfirst" ]] || _cfirst="$_ck: $_cw"
        fi
    done < "$cf"
    if [[ "$_cbad" -eq 1 ]]; then
        log_error "Not reissuing profile '$name' with such a value. Run regen '$name': it rewrites I1-I5 from the server, but it also resets Endpoint to the server's, so repeat a changed Endpoint with modify afterwards. If regen refuses too, the unsafe value is in $SERVER_CONF_FILE."
        _JSON_ERR="unsafe I1-I5 in the client config $cf ($_cfirst)"
        exec {modify_lock_fd}>&-
        return 1
    fi

    log "Changing '$param' to '$value' for '$name'..."
    local bak
    bak="${cf}.bak-$(date +%F_%H-%M-%S)"
    # v5.11.0 A5.2: backup is critical — without it a destructive sed can
    # corrupt the config with no way back. Abort if the backup cp fails.
    if ! cp "$cf" "$bak"; then
        log_error "Failed to create backup '$bak' — destructive sed aborted."
        exec {modify_lock_fd}>&-
        return 1
    fi
    log "Backup: $bak"

    # List-valued parameters are normalised to the canonical "a, b, c" form
    # (D#38): the installer writes them with a space after each comma, and
    # modify must not leave a second, collapsed variant of the same value in
    # the config.
    #
    # 🔴 Checking that the function exists is mandatory. _check_common_compat
    # compares MAJOR.MINOR only and deliberately tolerates a patch-level drift,
    # while awg_normalize_csv arrived in the 5.27.1 patch. On a half-updated
    # server (a fresh manage next to an old library) the call would return an
    # empty string, and that would silently replace the list of routes.
    case "$param" in
        AllowedIPs|DNS)
            command -v awg_normalize_csv >/dev/null 2>&1 || {
                log_error "awg_common.sh is out of date: awg_normalize_csv is missing. Update both halves to the same version."
                exec {modify_lock_fd}>&-
                return 1
            }
            local _norm
            _norm=$(awg_normalize_csv "$value")
            [[ -n "$_norm" ]] || {
                log_error "Normalising '$param' produced an empty value - the change was cancelled."
                exec {modify_lock_fd}>&-
                return 1
            }
            value="$_norm"
            log "Value normalised to: $value"
            # modify writes exactly what it was asked for - that is its contract,
            # and it is also how people drop the IPv6 route when they want
            # working IPv6. But if the given list is a full tunnel WITHOUT an IPv6
            # route (::/0 or 2000::/3), the client loses the route that add and
            # regen hand it, and its IPv6 goes around the tunnel again. Public recipes of the shape
            # `modify <name> AllowedIPs "$ALLOWED_IPS"` do precisely that.
            # The value is written as asked, but staying silent is not an option.
            # No need to check that _is_full_tunnel exists here:
            # check_dependencies calls _check_common_compat BEFORE the command
            # dispatch and dies on a MAJOR.MINOR mismatch, so "a fresh manage
            # next to an old library" never reaches this point.
            # With CLIENT_IPV6_DIRECT=1 a mode-2 list without IPv6 is the chosen setup,
            # nothing to warn about; 0.0.0.0/0 needs ::/0 even with the key (iOS).
            # The init file is not loaded before modify, so the key is read here, in a subshell.
            # The server address from the client's Endpoint: a list that already
            # has a hole at it stays a full tunnel and the server list for the
            # checks below.
            local _AWG_CARVE_EPS=""
            if [[ "$param" == "AllowedIPs" ]]; then
                _AWG_CARVE_EPS=$(_aip_endpoint_v4 "$(sed -n 's/^Endpoint[ \t]*=[ \t]*//p' "$cf" | head -n 1 | tr -d '\r')")
            fi
            local _v6d=""
            if [[ "$param" == "AllowedIPs" && "$value" != *:* ]] && ! _aip_has_token "$value" "0.0.0.0/0"; then
                _v6d=$(safe_load_config "$CONFIG_FILE" >/dev/null 2>&1; _aip_direct_applies "$value" && printf yes)
            fi
            if [[ "$param" == "AllowedIPs" && "$value" != *:* ]] \
               && _is_full_tunnel "$value" && [[ "$_v6d" != "yes" ]]; then
                log_warn "AllowedIPs of client '$name' is a full tunnel without an IPv6 route - the device's IPv6 will go around the tunnel with its real address. To restore the route: regen '$name'."
            fi
            # The list is written as asked, but if it routes the server's own
            # address into the tunnel, Linux awg-quick routes the packets to the
            # server into it too. regen keeps the list and cuts a hole at the address.
            if [[ "$param" == "AllowedIPs" && -n "$_AWG_CARVE_EPS" ]] \
               && [[ "$(_aip_v4_norm "$value")" != "$(_AWG_CARVE_EPS="" _aip_v4_norm "$value")" ]]; then
                log_warn "AllowedIPs of client '$name' routes the server's own address ($_AWG_CARVE_EPS) into the tunnel. The apps add a route to the server themselves, but Linux awg-quick routes the packets to the server into the tunnel too, and nothing gets through. To exclude the address from the list: regen '$name'."
            fi
            ;;
        Endpoint)
            # A new server address under the client's routes: the same loop with
            # Linux awg-quick. regen would bring Endpoint back to the server's,
            # so this only warns.
            local _ep4 _cur_aip
            _ep4=$(_aip_endpoint_v4 "$value")
            _cur_aip=$(sed -n '/^\[Peer\]/,$ s/^AllowedIPs[ \t]*=[ \t]*//p' "$cf" | paste -sd, - | tr -d '\r')
            if [[ -n "$_ep4" && -n "$_cur_aip" ]] \
               && [[ "$(_AWG_CARVE_EPS="$_ep4" _aip_v4_norm "$_cur_aip")" != "$(_AWG_CARVE_EPS="" _aip_v4_norm "$_cur_aip")" ]]; then
                log_warn "The new Endpoint of client '$name' ($_ep4) falls inside its AllowedIPs. The apps add a route to the server themselves, but Linux awg-quick routes the packets to the server into the tunnel. If the client runs Linux, give it AllowedIPs without this address (modify '$name' AllowedIPs)."
            fi
            ;;
    esac

    # QR and vpn:// files are removed BEFORE the .conf edit and rebuilt after
    # it. A previous copy carries the old values, and whatever hands these
    # files out would present it as current. Removing first gives two
    # properties: a failed or interrupted rebuild leaves a missing file rather
    # than a stale copy, and a failed removal returns an error with the .conf
    # untouched. The value checks run above, so a refused edit keeps the files.
    local _df
    for _df in "$_cdir/${name}.png" "$_cdir/${name}.vpnuri" "$_cdir/${name}.vpnuri.png"; do
        [[ -e "$_df" || -L "$_df" ]] || continue
        if ! rm -f "$_df" || [[ -e "$_df" || -L "$_df" ]]; then
            log_error "Failed to remove $_df before the edit - parameter '$param' was not changed."
            log_warn "Fix the cause and repeat this modify: it rebuilds the QR and vpn:// files removed before this one."
            _JSON_ERR="could not remove $_df, the .conf is unchanged; repeat modify once the cause is fixed"
            rm -f "$bak"
            exec {modify_lock_fd}>&-
            return 1
        fi
    done

    local escaped_value
    escaped_value=$(escape_sed "$value")
    if ! sed -i "s#^${param}[[:space:]]*=[[:space:]]*.*#${param} = ${escaped_value}#" "$cf"; then
        log_error "sed error. Restoring..."
        # After a successful rollback the .bak is identical to the config -
        # remove it so repeated failed modifies do not pile .bak files in $AWG_DIR.
        if cp "$bak" "$cf"; then
            rm -f "$bak"
            log_warn "QR and vpn:// files of client '$name' may have been removed before the edit - fix the cause and repeat modify, it rebuilds them."
            _JSON_ERR="edit rolled back, the .conf is restored; repeat modify to rebuild QR and vpn://"
        else
            log_error "Could not restore $cf from $bak - the backup is kept, put it back by hand."
            _JSON_ERR="edit failed and the .conf was not restored; backup: $bak"
        fi
        exec {modify_lock_fd}>&-
        return 1
    fi
    # An empty value is not accepted: the prefix-only check matched a line like
    # "AllowedIPs = ", so wiping a setting was reported as success while the
    # backup was deleted.
    if ! grep -q -E "^${param} = .+" "$cf"; then
        log_error "Replacement failed for '$param'. Restoring..."
        if cp "$bak" "$cf"; then
            rm -f "$bak"
            log_warn "QR and vpn:// files of client '$name' may have been removed before the edit - fix the cause and repeat modify, it rebuilds them."
            _JSON_ERR="edit rolled back, the .conf is restored; repeat modify to rebuild QR and vpn://"
        else
            log_error "Could not restore $cf from $bak - the backup is kept, put it back by hand."
            _JSON_ERR="edit failed and the .conf was not restored; backup: $bak"
        fi
        exec {modify_lock_fd}>&-
        return 1
    fi
    log_debug "sed: ${param} = ${value} in $cf"
    # Address follows the routes: the IPv6 sink address is needed exactly with
    # 2000::/3 and no ::/0 (see AWG_V6_SINK_PREFIX in the library).
    # _check_common_compat only compares MAJOR.MINOR, so a library one patch
    # behind gets this far. Without the function the edit is not rolled back:
    # such a library never writes 2000::/3 itself, and a rollback would present
    # it as a failure.
    if [[ "$param" == "AllowedIPs" ]] && ! declare -F _sync_v6_sink_address >/dev/null; then
        log_warn "The awg_common.sh library is older than this script: the Address of client '$name' was not aligned with the routes. Update awg_common.sh and run regen '$name'."
    elif [[ "$param" == "AllowedIPs" ]] && ! _sync_v6_sink_address "$cf"; then
        log_error "Could not bring the Address of client '$name' in line with the new routes. Restoring..."
        if cp "$bak" "$cf"; then
            rm -f "$bak"
            log_warn "QR and vpn:// files of client '$name' may have been removed before the edit - fix the cause and repeat modify, it rebuilds them."
            _JSON_ERR="edit rolled back, the .conf is restored; repeat modify to rebuild QR and vpn://"
        else
            log_error "Could not restore $cf from $bak - the backup is kept, put it back by hand."
            _JSON_ERR="edit failed and the .conf was not restored; backup: $bak"
        fi
        exec {modify_lock_fd}>&-
        return 1
    fi

    log "Parameter '$param' changed."
    rm -f "$bak"

    log "Regenerating QR code and vpn:// URI..."
    generate_qr "$name" || log_warn "Failed to update QR code - ${name}.png is now missing."
    if generate_vpn_uri "$name"; then
        generate_qr_vpnuri "$name" || log_warn "Failed to update vpn:// QR - ${name}.vpnuri.png is now missing."
    else
        log_warn "Failed to update vpn:// URI - ${name}.vpnuri and ${name}.vpnuri.png are now missing."
    fi

    exec {modify_lock_fd}>&-
    return 0
}

# ==============================================================================
# Server status check
# ==============================================================================

# _log_service_status : print `systemctl status awg-quick@awg0` through log_error.
# The status ends with the unit's journal lines, and those carry the stderr of
# `awg setconf`: with a malformed key in awg0.conf that is `Line unrecognized:
# `PrivateKey=<value>'` or `Key is not the correct length or format: `<value>'`,
# that is, an almost real key. So the text goes through the secrets filter (its
# unanchored rules are written for exactly this journal-prefixed form), and when the
# filter fails it is not printed at all. Under tracing (bash -x) the body runs with
# tracing off.
_log_service_status() {
    case $- in *x*) _awg_xtrace_guard _log_service_status; return ;; esac
    local status_out line
    status_out=$(systemctl status awg-quick@awg0 --no-pager 2>&1) || true
    if ! status_out=$(printf '%s\n' "$status_out" | _mask_report_secrets); then
        log_error "  The secrets filter failed: the service status is hidden. See: systemctl status awg-quick@awg0"
        return 0
    fi
    while IFS= read -r line; do log_error "  $line"; done <<< "$status_out"
}

# show_awg_status : the show command. The awg show output streams through the secrets
# filter (awg show prints the header protection key in clear text); stderr is merged
# into the same stream, or it would bypass the filter. The statuses come from
# PIPESTATUS right after the pipeline: 124 is a timeout and is named separately, and
# a failure of the filter itself is a failure too.
show_awg_status() {
    log "AmneziaWG status..."
    local -a _st
    # An unreadable marker does not hide the awg show output, but the command
    # fails: otherwise automation reading the exit code would see success for an
    # unknown generation, while check and diagnose fail in the same case.
    local _awg_err="" _gen="" _gen_rc=0
    if _gen=$(_awg_generation_from_init "$CONFIG_FILE"); then
        log "Installation protocol generation: $_gen (from the AWG_PROTOCOL marker)"
    else
        log_error "The AWG_PROTOCOL generation marker in $CONFIG_FILE cannot be read: the installation generation is unknown"
        _gen_rc=1
    fi
    timeout 10 awg show 2>&1 | _mask_report_secrets
    _st=("${PIPESTATUS[@]}")
    if [[ "${_st[0]}" -eq 124 ]]; then
        _awg_err="awg show did not answer within 10 seconds - looks like a looping interface dump, check the size of I1-I5."
    elif [[ "${_st[0]}" -ne 0 ]]; then
        _awg_err="awg show failed (code ${_st[0]})."
    fi
    # The filter first: when it dies first, awg show gets SIGPIPE (141), and a filter
    # failure would look like an awg show failure. Any other awg show status (a
    # timeout, say) is named on a second line.
    if [[ "${_st[1]:-1}" -ne 0 ]]; then
        log_error "The secrets filter failed: the awg show output was not shown in full."
        if [[ -n "$_awg_err" && "${_st[0]}" -ne 141 ]]; then
            log_error "$_awg_err"
        fi
        return 1
    fi
    if [[ -n "$_awg_err" ]]; then
        log_error "$_awg_err"
        return 1
    fi
    return "$_gen_rc"
}

# _conf_jc : Jc from [Interface] of the server config as amneziawg-tools would
# apply it (key case-insensitive, last value wins), leading zeros dropped;
# empty when the key is missing, the file is unreadable or the value is not a
# number. check and diagnose compare it with an interface on which awg show
# prints no jc line.
_conf_jc() {
    local pairs sec k v jc=""
    pairs=$(_awg_conf_pairs "$SERVER_CONF_FILE" 2>/dev/null) || return 0
    while IFS=$'\t' read -r sec k v; do
        if [[ "$sec" == interface && "$k" == jc ]]; then jc="$v"; fi
    done <<< "$pairs"
    [[ "$jc" =~ ^[0-9]+$ ]] || return 0
    _awg_dec_strip "$jc"
}

# The CVE-2026-98432 guard (a rule against TCP packets with IP options, set by
# the installer): a message only, the check verdict stays as it is - the tunnel
# works without it. A failed query is said as such, not passed off as "no rule".
_ipopts_guard_report() {
    local _rc=0 _how="run the latest installer with --ipopts-guard (ADVANCED, the CVE-2026-98432 section)"
    log "CVE-2026-98432 guard:"
    if [[ ! -x "$AWG_IPOPTS_HELPER" ]]; then
        log_warn " - The installer's guard is not set (no $AWG_IPOPTS_HELPER). To set it: $_how"
        return 0
    fi
    timeout 10 "$AWG_IPOPTS_HELPER" status >/dev/null 2>&1 || _rc=$?
    if [[ "$_rc" -eq 1 ]]; then
        log_warn " - The rule is missing although the helper is installed. To restore: sudo systemctl restart amneziawg-ipopts-guard.service, or $_how"
    elif [[ "$_rc" -ne 0 ]]; then
        log_warn " - Could not check the rule (amneziawg-ipopts-guard status, code $_rc). Reason: sudo $AWG_IPOPTS_HELPER status"
    elif ! systemctl is-enabled --quiet amneziawg-ipopts-guard.service 2>/dev/null; then
        log_warn " - The rule is in place, but the unit amneziawg-ipopts-guard.service is not enabled: the rule will be gone after a reboot. Enable: sudo systemctl enable amneziawg-ipopts-guard.service"
    else
        log " - Set: TCP packets with IP options are dropped (amneziawg-ipopts-guard.service)."
    fi
    return 0
}

check_server() {
    case $- in *x*) _awg_xtrace_guard check_server; return ;; esac
    log "Checking AmneziaWG server status..."
    local ok=1
    # The protocol generation of the installation comes from the AWG_PROTOCOL
    # marker, not from the module version: a third-line module runs a
    # second-line configuration just fine. An unreadable marker fails the check
    # instead of turning into a quiet "2.0": otherwise
    # check would confirm a generation nobody knows.
    local _c_proto="" _c_proto_json=null _c_proto_err=null
    if _c_proto=$(_awg_generation_from_init "$CONFIG_FILE"); then
        _c_proto_json="\"$_c_proto\""
        log " - Installation protocol generation: $_c_proto (from the AWG_PROTOCOL marker)"
    else
        _c_proto_err='"unreadable"'
        log_error " - The AWG_PROTOCOL generation marker in $CONFIG_FILE cannot be read: the installation generation is unknown"
        ok=0
    fi
    # Snapshot for the JSON envelope (v5.21.0): collected along the human
    # checks so the data and the verdict come from the same pass.
    local _c_svc_active=false _c_present=false _c_mtu=null _c_addrs=""
    local _c_listen=false _c_mod=false _c_ufw_active=false _c_allowed=false
    local _c_mod_ver=""

    log "Service status:"
    # The status text goes through the secrets filter: the unit's journal lines can
    # carry a key from a malformed awg0.conf (details at _log_service_status). The
    # systemctl exit code is taken by assignment, before the filter. Only stdout is
    # captured: the status and the journal lines go there, while systemctl's own
    # stderr carries no keys and stays on stderr, as before. With --json the text
    # goes to stderr: stdout is contract-only.
    local _svc_out _svc_rc=0
    _svc_out=$(systemctl status awg-quick@awg0 --no-pager) || _svc_rc=$?
    if ! _svc_out=$(printf '%s\n' "$_svc_out" | _mask_report_secrets); then
        _svc_out=""
        log_error " - The secrets filter failed: the systemctl status output is hidden"
        ok=0
    fi
    (( _svc_rc == 0 )) || ok=0
    if [[ -n "$_svc_out" ]]; then
        if [[ "${JSON_OUTPUT:-0}" -eq 1 ]]; then
            printf '%s\n' "$_svc_out" >&2
        else
            printf '%s\n' "$_svc_out"
        fi
    fi
    systemctl is-active --quiet awg-quick@awg0 2>/dev/null && _c_svc_active=true

    log "Interface awg0:"
    local _ip_out
    if ! _ip_out=$(ip addr show awg0 2>/dev/null); then
        log_error " - Interface not found!"
        ok=0
    else
        _c_present=true
        while IFS= read -r line; do log "  $line"; done <<< "$_ip_out"
        _c_mtu=$(sed -n 's/.*mtu \([0-9][0-9]*\).*/\1/p' <<< "$_ip_out" | head -n1)
        [[ "$_c_mtu" =~ ^[0-9]+$ ]] || _c_mtu=null
        local _a
        while IFS= read -r _a; do
            [[ -z "$_a" ]] && continue
            _c_addrs+="${_c_addrs:+,}\"$(json_escape "$_a")\""
        done < <(awk '/^[[:space:]]*inet6? /{print $2}' <<< "$_ip_out")
    fi

    log "Port listening:"
    safe_load_config "$CONFIG_FILE" 2>/dev/null
    # The port is ListenPort of the live awg0.conf, the init only without that
    # line (_server_port_resolve).
    local port _drift _c_port_src=null _c_port_mismatch=false
    _server_port_resolve
    port="$_SRV_PORT"
    # For monitoring in the JSON: where the port came from and whether the init agrees.
    if [[ "$_SRV_PORT_FILE" == "$SERVER_CONF_FILE" ]]; then
        _c_port_src='"listen_port"'
    elif (( port > 0 || _SRV_PORT_BAD )); then
        _c_port_src='"init"'
    fi
    (( _SRV_PORT_MISMATCH )) && _c_port_mismatch=true
    if [[ "$port" -eq 0 ]]; then
        if (( _SRV_PORT_BAD )); then
            # The config holds something that is not a port: the file is
            # corrupt, not "the setting is unset". Staying quiet is wrong - for
            # monitoring this is as broken as a dead service.
            log_error " - The port in $_SRV_PORT_FILE is invalid: '$(_port_shown "$_SRV_PORT_RAW")'."
            ok=0
        else
            log_warn " - Failed to determine port."
        fi
    else
        # Capture the whole ss output first: in a `ss | grep -q` pipeline under
        # pipefail grep exited on the first match, ss got SIGPIPE, and a port
        # that was found read as "not listening". A failure of ss itself still
        # means "not listening", as before.
        local _ss_out _ss_rc=0
        _ss_out=$(ss -lunp) || _ss_rc=$?
        if (( _ss_rc != 0 )) || ! grep -qF -- ":${port} " <<< "$_ss_out"; then
            log_error " - Port ${port}/udp is NOT listening!"
            ok=0
        else
            _c_listen=true
            log " - Port ${port}/udp is listening."
        fi
    fi
    _drift=$(_server_port_drift_text)
    [[ -z "$_drift" ]] || log_warn " - ${_drift}"

    log "Kernel settings:"
    local fwd
    fwd=$(sysctl -n net.ipv4.ip_forward)
    if [[ "$fwd" != "1" ]]; then
        log_error " - IP Forwarding is disabled ($fwd)!"
        ok=0
    else
        log " - IP Forwarding is enabled."
    fi

    # Exit address (I#384): a SNAT rule in PostUp but no such address on an interface -
    # client traffic does not get out, although the service is active and handshakes pass.
    local _exit_ip
    _exit_ip=$(_exit_ip_current)
    if [[ -n "$_exit_ip" ]]; then
        log "Exit address:"
        if _exit_ifaddrs | grep -qxF -- "$_exit_ip"; then
            log " - $_exit_ip is on a server interface."
        else
            log_error " - $_exit_ip is not on any server interface: client traffic still leaves with this address, but replies usually stop coming back. Bring the address back (in netplan, for example) or remove it: manage exit-ip off"
            ok=0
        fi
    fi

    log "Kernel module:"
    # Pattern from diagnose: exact module name in the first lsmod column.
    if lsmod 2>/dev/null | awk '$1 == "amneziawg" {f=1} END {exit !f}'; then
        _c_mod=true
        # Module version: the 3.0 line starts with 3., the 2.0 one with 1.
        # (upstream tag names have never tracked the protocol version, so we
        #  print the raw value instead of guessing the protocol from it).
        # awg_module_version asks the LOADED module and keeps modinfo (the file
        # on disk) as the second path - see the note at the function in awg_common.sh.
        _c_mod_ver=$(awg_module_version)
        if [[ -n "$_c_mod_ver" ]]; then
            log " - amneziawg module is loaded (version $_c_mod_ver)."
        else
            log " - amneziawg module is loaded."
        fi
    else
        # WARN, not ok=0: userspace installs (amneziawg-go, LXC) never have
        # the module, and a broken kernel path already fails service/interface.
        # An ARM prebuilt package with no module for the current kernel is not
        # userspace but a kernel change: "normal" would lead astray there
        # (measured 3 nov 2026).
        if awg_prebuilt_needs_rerun; then
            log_warn " - amneziawg module is not loaded."
            awg_prebuilt_rerun_hint log_warn
        elif [[ -n "$(find "${AWG_MODULES_DIR:-/lib/modules}/$(uname -r)" -name 'amneziawg.ko*' -type f -size +0c -print -quit 2>/dev/null)" ]]; then
            # A module file for this kernel is on disk, yet the module is not
            # loaded: not userspace. A build against other headers of a same-named
            # kernel does this (24.04 HWE -> 26.04, measured 10 nov 2026). A
            # version 4 helper rebuilds it; a version 3 helper skips such a
            # module, and then the way is the installer, which deploys the new
            # helper. With no helper, an old one (1-2), a held amneziawg-dkms or
            # an installed prebuilt the installer does not repair this path: the
            # line stays as before.
            log_warn " - amneziawg module is not loaded, although a module file for kernel $(uname -r) is on disk."
            log_warn "   Reason: journalctl -u amneziawg-ensure-module -b; dmesg | grep amneziawg"
            _kmod_helper_class
            if [[ "$_KH_CLASS" == current && "$_KH_VER" -lt 4 ]] && _kmod_installer_repair_admits; then
                log_warn "   Rebuild: the module helper on this server is version ${_KH_VER} and does not rebuild such a module; update it and rebuild the module: sudo bash install_amneziawg_en.sh --repair-module"
            else
                log_warn "   Rebuild: sudo bash $AWG_DIR/manage_amneziawg.sh repair-module"
            fi
        else
            log_warn " - amneziawg module is not loaded (normal for userspace mode)."
        fi
    fi

    log "UFW rules:"
    if command -v ufw &>/dev/null; then
        local _ufw_st
        _ufw_st=$(ufw status 2>/dev/null | head -1)
        [[ "$_ufw_st" == "Status: active" ]] && _c_ufw_active=true
        if [[ "$port" -eq 0 ]]; then
            # The port could not be determined above - grepping for "0/udp" would give a false warning.
            log_warn " - Port not determined, UFW rule check skipped."
        elif [[ "$_c_ufw_active" != true ]]; then
            # Inactive UFW used to masquerade as "rule not found": grepping the
            # inactive status output missed the port and blamed the wrong thing.
            log_warn " - UFW is not active (${_ufw_st:-no status})."
        elif ufw status 2>/dev/null | grep -qE "^${port}/udp[[:space:]]+ALLOW"; then
            # Strict pattern from diagnose: specifically ALLOW, not any mention
            # of the port (the old grep -qw did not tell ALLOW from DENY).
            _c_allowed=true
            log " - UFW rule for ${port}/udp is present."
        else
            log_warn " - UFW rule for ${port}/udp not found! Open it: sudo ufw allow ${port}/udp"
        fi
    else
        log_warn " - UFW is not installed."
    fi

    log "AmneziaWG status:"
    # Previously awg show was called via process substitution without an exit
    # code check, so check could report "Status OK" even when awg crashed.
    # Now we capture the output and check the exit code (audit).
    local _awg_out _check_rc=0 _filter_ok=1
    # timeout: without it oversized I1-I5 hang check outright
    # (amneziawg-linux-kernel-module#228). The failure here was already loud;
    # what was missing is a bound on time.
    # The exit status is taken by assignment: in the form `if ! out=$(...); then rc=$?`
    # $? is the status of the negation, always 0, and the timeout branch never fired.
    # The output goes through the secrets filter: awg show prints the header
    # protection key in clear text, and these lines reach the screen and the log.
    _awg_out=$(timeout 10 awg show awg0 2>&1) || _check_rc=$?
    if ! _awg_out=$(printf '%s\n' "$_awg_out" | _mask_report_secrets); then
        _awg_out=""
        _filter_ok=0
        log_error " - The secrets filter failed: the awg show output is hidden"
        ok=0
    fi
    if [[ "$_check_rc" -ne 0 ]]; then
        [[ "$_check_rc" -eq 124 ]] && _awg_out="awg show did not answer within 10 seconds - looks like a looping interface dump, check the size of I1-I5"
        if [[ -n "$_awg_out" ]]; then
            log_error " - awg show awg0 failed:"
            while IFS= read -r _l; do log_error "  $_l"; done <<< "$_awg_out"
        else
            log_error " - awg show awg0 failed (code $_check_rc)"
        fi
        ok=0
    # An output hidden by a failed filter is not judged: a warning about obfuscation
    # parameters would be false. In that case a failed awg show is already named above:
    # a timeout by its message, any other status by its code.
    elif (( _filter_ok )); then
        while IFS= read -r _l; do log "  $_l"; done <<< "$_awg_out"
        # awg show prints the jc line only for a non-zero value. When it is
        # absent but S or H lines are there, the interface runs with Jc = 0, and
        # that is checked against awg0.conf: a zero the file does not have is a
        # mismatch.
        local _cjc
        if grep -qE '^[[:space:]]*jc:' <<< "$_awg_out"; then
            log " - Obfuscation parameters: active"
        elif grep -qE '^[[:space:]]*(s[1-4]|h[1-4]):' <<< "$_awg_out"; then
            _cjc=$(_conf_jc)
            if [[ -z "$_cjc" || "$_cjc" == 0 ]]; then
                log " - Obfuscation parameters: active (Jc = 0: junk packets off)"
            else
                log_warn " - Obfuscation parameters: the interface runs with Jc = 0, but awg0.conf has Jc=${_cjc}. To apply the config: sudo systemctl restart awg-quick@awg0"
            fi
        else
            log_warn " - Obfuscation parameters not detected"
        fi
        # Jc over the amneziawg-go line, read from the interface, that is from
        # what is applied. The awg_jc_go_overflow rule from awg_common.sh is written
        # out here: manage checks only the library's MAJOR.MINOR, and the library of
        # an earlier patch, without that function, may sit next to it. A warning;
        # the check verdict stays. Length before arithmetic, as in diagnose.
        local _ijc _ini
        _ijc=$(awk '/^[[:space:]]*jc:/ {print $2; exit}' <<< "$_awg_out")
        _ini=$(grep -cE '^[[:space:]]*i[1-5]:' <<< "$_awg_out") || true
        if [[ "$_ijc" =~ ^[0-9]+$ ]] && (( ${#_ijc} > 3 || 10#$_ijc + _ini + 1 > 128 )); then
            log_warn " - Jc=$_ijc with $_ini of I1-I5: clients on amneziawg-go will crash on the first handshake (more than 128 packets in one batch, amneziawg-go#111). The server on the kernel module works, the clients crash."
            log_warn "   To fix without touching the other parameters: Jc 122 or less in $SERVER_CONF_FILE, then sudo systemctl restart awg-quick@awg0 and sudo bash $0 regen"
        fi
    fi
    # A data packet of the same length as a handshake message (G2.14): a warning only,
    # the check verdict does not change - the tunnel works, part of the small packets is lost.
    awg_size_collision_warn
    # The kernel module reachable by unprivileged processes through user namespaces
    # (vendor bug amneziawg-linux-kernel-module#233): a warning only, the check
    # verdict does not change - the server works. An older library of the same
    # MAJOR.MINOR lacks the function: say the check was skipped, do not stay quiet.
    if declare -F awg_userns_module_warn >/dev/null; then
        awg_userns_module_warn
    else
        log_warn " - The check for kernel module access without root was skipped: awg_common.sh is older than manage. Update both halves to the same version."
    fi
    _ipopts_guard_report

    # Clients whose files are both in $AWG_DIR and in $AWG_DIR/clients (D#436):
    # regen, modify, rename and backup refuse them, so check names them ahead.
    local _c_both=() _c_bn _c_jboth=""
    while IFS= read -r _c_bn; do
        [[ -n "$_c_bn" ]] && awg_client_in_both "$_c_bn" && _c_both+=("$_c_bn")
    done < <(sed -n 's/^#_Name = //p' "$SERVER_CONF_FILE" 2>/dev/null)
    if (( ${#_c_both[@]} )); then
        log_warn "Client files are both in $AWG_DIR and in $AWG_DIR/clients: ${_c_both[*]}. Keep one copy of each: while there are two, regen, modify, rename and backup refuse."
    fi

    # The block-ru ban (D#418): when someone says "a Russian site does not open",
    # it shows here, not only in manage block-ru. A ban that does not work is a
    # warning, the check verdict stays: the tunnel works.
    _br_paths; _br_state
    if [[ "$_br_force" == true ]]; then
        log " - block-ru: clients cannot reach Russian IPv4 addresses, networks in the set: ${_br_n}."
    elif [[ "$_br_en" == true ]]; then
        log_warn " - block-ru is on but not in force: ${_br_why}"
    elif [[ "$_br_left" == true ]]; then
        log_warn " - block-ru is off, but its rule or network set is still there, clients may be unable to reach Russian addresses. To remove it fully: sudo bash $0 block-ru off"
    elif [[ "$_br_left" == null ]]; then
        log_warn " - block-ru is off, but whether its rule or set is left, ${_br_why}"
    fi

    if [[ "${JSON_OUTPUT:-0}" -eq 1 ]]; then
        local _c_clients _jok=false _c_ep _c_jep=null _c_jexit=null
        _c_clients=$(grep -c '^\[Peer\]' "$SERVER_CONF_FILE" 2>/dev/null) || _c_clients=0
        [[ "$ok" -eq 1 ]] && _jok=true
        for _c_bn in "${_c_both[@]}"; do _c_jboth+="${_c_jboth:+,}\"$(json_escape "$_c_bn")\""; done
        # Entry and exit addresses for a GUI (#439). The entry is only the saved
        # AWG_ENDPOINT: without it add and regen ask external services for the
        # public IP (up to 5 s each), and check is polled regularly. A subshell
        # with an empty value keeps an environment variable from passing for the
        # saved one.
        _c_ep=$(AWG_ENDPOINT=""; safe_load_config "$CONFIG_FILE" >/dev/null 2>&1; printf '%s' "${AWG_ENDPOINT:-}")
        [[ -n "$_c_ep" ]] && _c_jep="\"$(json_escape "$_c_ep")\""
        [[ -n "$_exit_ip" ]] && _c_jexit="\"$(json_escape "$_exit_ip")\""
        json_out "{\"command\":\"check\",\"ok\":$_jok,\"service\":{\"unit\":\"awg-quick@awg0\",\"active\":$_c_svc_active},\"interface\":{\"name\":\"awg0\",\"present\":$_c_present,\"mtu\":$_c_mtu,\"addresses\":[$_c_addrs]},\"port\":{\"number\":$port,\"proto\":\"udp\",\"listening\":$_c_listen,\"source\":$_c_port_src,\"init_mismatch\":$_c_port_mismatch},\"module\":{\"loaded\":$_c_mod,\"version\":$([[ -n "$_c_mod_ver" ]] && printf '"%s"' "$(json_escape "$_c_mod_ver")" || printf 'null')},\"clients\":{\"total\":$_c_clients,\"in_both_folders\":[$_c_jboth]},\"firewall\":{\"ufw_active\":$_c_ufw_active,\"port_allowed\":$_c_allowed},\"protocol\":$_c_proto_json,\"protocol_error\":$_c_proto_err,\"script_version\":\"$(json_escape "${SCRIPT_VERSION:-}")\",\"common_version\":\"$(json_escape "${AWG_COMMON_VERSION:-}")\",\"endpoint\":$_c_jep,\"exit_ip\":$_c_jexit,\"block_ru\":{\"enabled\":$_br_en,\"in_force\":$_br_force,\"networks\":${_br_nj:-${_br_n:-0}},\"leftover\":$_br_left,\"unverified\":${_br_uj:-null}}}"
    fi

    if [[ "$ok" -eq 1 ]]; then
        log "Check completed: Status OK."
        return 0
    else
        log_error "Check completed: ISSUES FOUND!"
        return 1
    fi
}

# ==============================================================================
# Diagnose: self-troubleshooting with optional carrier comparison
# ==============================================================================

# Known carriers and recommended AWG params.
# Format: jc_min jc_max jmin_lo jmin_hi jmax_offset_lo jmax_offset_hi i1_mode
#   i1_mode: random (a random "<r N>" OR a shaped packet - see the random branch
#           below), absent (no I1), binary ("<r N><b 0xHEX>" form)
# Source: ADVANCED.en.md operator matrix (only confirmed ✅ rows).
# Megafon Moscow in the table is still 🔄 testing (Jc=3, Jmin=80, Jmax=268) -
# the range is wider than mobile preset; will add once the operator is
# confirmed and the range is fixed. T-Mobile MO US - Discussion #45 (o2me).
# ==============================================================================
# Kernel module: the path through the amneziawg-ensure-module helper (track K, kernel 7.0)
# ==============================================================================

# Which helper is installed. _KH_CLASS:
#   current  - version 3 or later: has --repair, --finish and --status
#              (version 3, v6.3.0 and older, does not rebuild a module that
#              is already on disk; the version number is in _KH_VER);
#   outdated - known to be old: version 1-2, or a helper from before v5.37.1,
#              which answers --version with exit 2, an empty stdout and
#              "missing or unknown mode" on stderr;
#   absent   - no file (servers before v5.12.0, the ARM prebuilt);
#   broken   - the file is there but does not run or answers oddly.
# 0 - install --repair-module admits this server by its packages:
# amneziawg-dkms is installed and not on hold, and no amneziawg-kmod-*
# package (the ARM prebuilt) is installed. 1 - otherwise, and when dpkg
# could not answer. A held package is the pinned module or the ARM
# prebuilt; the installer also refuses any installed prebuilt (the same
# parsing as _awg_kmod_prebuilt_present).
_kmod_installer_repair_admits() {
    local s q e
    s=$(LC_ALL=C dpkg-query -W -f='${Status}' amneziawg-dkms 2>/dev/null) || return 1
    [[ "$s" == *" installed" && "${s%% *}" != hold ]] || return 1
    if q=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'amneziawg-kmod-*' 2>/dev/null); then
        awk '$NF != "not-installed" && $NF != "config-files" {f=1} END {exit f}' <<<"$q"
    else
        e=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'amneziawg-kmod-*' 2>&1 >/dev/null || true)
        [[ "$e" == *"no packages found matching"* ]]
    fi
}

_KH_CLASS="" _KH_VER=0
_kmod_helper_class() {
    local out err rc=0
    _KH_CLASS=broken _KH_VER=0
    if [[ ! -e "$AWG_ENSURE_HELPER" && ! -L "$AWG_ENSURE_HELPER" ]]; then _KH_CLASS=absent; return 0; fi
    [[ -f "$AWG_ENSURE_HELPER" && -x "$AWG_ENSURE_HELPER" ]] || return 0
    out=$(timeout 10 "$AWG_ENSURE_HELPER" --version 2>/dev/null) || rc=$?
    if [[ "$rc" -eq 0 && "$out" =~ ^amneziawg-ensure-module\ ([0-9]+)$ ]]; then
        _KH_VER=$((10#${BASH_REMATCH[1]}))
        if [[ "$_KH_VER" -ge 3 ]]; then _KH_CLASS=current; else _KH_CLASS=outdated; fi
        return 0
    fi
    if [[ "$rc" -eq 2 && -z "$out" ]]; then
        err=$(timeout 10 "$AWG_ENSURE_HELPER" --version 2>&1 >/dev/null || true)
        [[ "$err" == *"amneziawg-ensure-module: missing or unknown mode"* ]] && _KH_CLASS=outdated
    fi
    return 0
}

# Without a new helper the server is classified here, and every query fails
# closed. _KL: legacy (the ARM prebuilt, or no amneziawg-dkms package - their
# usual path), dkms (the package is installed: the PPA path with an old
# helper), query (dpkg could not be asked - a refusal).
_KL=""
_kmod_legacy_class() {
    local q e
    _KL=query
    if q=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'amneziawg-kmod-*' 2>/dev/null); then
        if awk '$NF != "not-installed" && $NF != "config-files" {f=1} END {exit !f}' <<<"$q"; then _KL=legacy; return 0; fi
    else
        e=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'amneziawg-kmod-*' 2>&1 >/dev/null || true)
        [[ "$e" == *"no packages found matching"* ]] || return 0
    fi
    if ! q=$(LC_ALL=C dpkg-query -W -f='${Status}' amneziawg-dkms 2>/dev/null); then
        e=$(LC_ALL=C dpkg-query -W -f='${Status}' amneziawg-dkms 2>&1 >/dev/null || true)
        [[ "$e" == *"no packages found matching"* ]] && _KL=legacy
        return 0
    fi
    case "${q##* }" in not-installed|config-files) _KL=legacy ;; *) _KL=dkms ;; esac
    return 0
}

# Parses "helper --status" (the contract is in the helper's mode_status, the
# same check as in the installer). Only a whole report is accepted: every
# record with all its keys and allowed values, exactly one running-kernel
# record, one path/source/module/packages each, no kernel twice, a status line
# last, an exit code that matches complete. Unknown records and extra keys at
# the end of a record are skipped. Fills _KS_*.
_KS_OK=0 _KS_COMPLETE=0 _KS_KIND="" _KS_REASON="" _KS_SRC="" _KS_FIX="" _KS_LOADED="" _KS_AUDIT="" _KS_TIME=""
_KS_KERNELS=()
# Arguments: output file, --status exit code
_kmod_status_parse() {
    local f="$1" code="$2" line last="" n_run=0 n_path=0 n_src=0 n_mod=0 n_pkg=0 rel
    local -A seen=()
    local re_k='^kernel release=([A-Za-z0-9._+~-]+) running=(0|1) image=(0|1) module=(0|1|unknown) headers=(ok|missing|broken|unknown) package=(installed|unfinished|unowned|none|unknown)( .*)?$'
    _KS_OK=0; _KS_COMPLETE=0; _KS_KIND=""; _KS_REASON=""; _KS_SRC=""; _KS_FIX=""; _KS_LOADED=""; _KS_AUDIT=""; _KS_TIME=""
    _KS_KERNELS=()
    [[ -r "$f" ]] || return 0
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        last="$line"
        case "$line" in
            "path "*)
                [[ "$line" =~ ^path\ kind=(ppa|prebuilt|pinned|none|refused)\ reason=([a-z-]+)(\ .*)?$ ]] || return 0
                _KS_KIND="${BASH_REMATCH[1]}"; _KS_REASON="${BASH_REMATCH[2]}"; n_path=$((n_path + 1)) ;;
            "source "*)
                [[ "$line" =~ ^source\ state=(base|patched|foreign|absent|unsafe|none|ambiguous|unknown)\ version=[A-Za-z0-9._+~-]+\ fix=(enabled|disabled|unknown)(\ .*)?$ ]] || return 0
                _KS_SRC="${BASH_REMATCH[1]}"; _KS_FIX="${BASH_REMATCH[2]}"; n_src=$((n_src + 1)) ;;
            "kernel "*)
                [[ "$line" =~ $re_k ]] || return 0
                rel="${BASH_REMATCH[1]}"
                [[ -z "${seen[$rel]:-}" ]] || return 0
                seen["$rel"]=1
                [[ "${BASH_REMATCH[2]}" == 1 ]] && n_run=$((n_run + 1))
                _KS_KERNELS+=("$line") ;;
            "module "*)
                [[ "$line" =~ ^module\ loaded=(0|1)(\ .*)?$ ]] || return 0
                _KS_LOADED="${BASH_REMATCH[1]}"; n_mod=$((n_mod + 1)) ;;
            "packages "*)
                [[ "$line" =~ ^packages\ audit=(empty|unfinished|failed)(\ .*)?$ ]] || return 0
                _KS_AUDIT="${BASH_REMATCH[1]}"; n_pkg=$((n_pkg + 1)) ;;
        esac
    done < "$f"
    [[ "$last" =~ ^status\ complete=(0|1)\ time=([0-9]+)(\ .*)?$ ]] || return 0
    _KS_COMPLETE="${BASH_REMATCH[1]}"; _KS_TIME="${BASH_REMATCH[2]}"
    [[ "$n_run" -eq 1 && "$n_path" -eq 1 && "$n_src" -eq 1 && "$n_mod" -eq 1 && "$n_pkg" -eq 1 ]] || return 0
    if [[ "$_KS_COMPLETE" -eq 1 ]]; then [[ "$code" -eq 0 ]] || return 0; else [[ "$code" -eq 1 ]] || return 0; fi
    _KS_OK=1
}

# Runs --status into a temporary file and parses it; the helper's stderr goes
# to the log.
_kmod_status_run() {
    local sf code=0
    _KS_OK=0
    manage_mktempdir_var sf || return 0
    sf="$sf/status"
    timeout 60 "$AWG_ENSURE_HELPER" --status > "$sf" 2>> "$LOG_FILE" || code=$?
    _kmod_status_parse "$sf" "$code"
}

# Loads the module of the running kernel and starts the service. 0 - module
# loaded AND service active; 1 - module not loaded; 2 - module confirmed
# loaded, the service did not become active. A service success does not
# cover a load failure.
_kmod_load_and_start() {
    local cur
    cur=$(uname -r)
    if [[ ! -d "$KMOD_SYS_DIR/amneziawg" ]]; then
        if [[ -n "$(find "$KMOD_MODULES_DIR/$cur" -name 'amneziawg.ko*' -type f -size +0c -print -quit 2>/dev/null)" ]]; then
            # The helper refreshes the module index only for kernels with
            # headers, and a module without headers happens: a stale index
            # would keep modprobe from finding it.
            depmod -a "$cur" || log_warn "depmod -a $cur failed."
            modprobe amneziawg || log_warn "modprobe amneziawg failed."
        fi
    fi
    [[ -d "$KMOD_SYS_DIR/amneziawg" ]] || return 1
    _ensure_awg_quick_running awg0 || return 2
    return 0
}

# A JSON array of kernel names (the names are already checked by the parser).
_kmod_json_list() {
    local out="" k
    for k in "$@"; do out="${out:+$out,}\"$k\""; done
    printf '[%s]' "$out"
}

# repair-module through the helper. Exit: 0 - success; 1 - failure or
# refusal; 10 - the helper reported the prebuilt, the pinned path or "no
# package" path (their usual previous path; the caller decides).
_kmod_repair_via_helper() {
    local hrc=0 frc="" mrc=1 cur k rel run mod hdr pkg rmod="null" rhdr="null" ok=0 other=0 pend_mod=0
    local -a nomod=() unfin=() unk=()
    local -A khdr=()
    # What to do with a kernel that has no module: with its headers installed,
    # installing them again does not help; the reason is elsewhere (above).
    _kmod_fix_hint() {
        if [[ "${khdr[$1]:-}" == ok ]]; then
            printf 'Headers are installed, but the module is missing (the reason is above): run repair-module again'
        else
            printf 'Install linux-headers-%s and run repair-module again' "$1"
        fi
    }
    _kh() { if [[ "$JSON_OUTPUT" -eq 1 ]]; then "$AWG_ENSURE_HELPER" "$@" >&2; else "$AWG_ENSURE_HELPER" "$@"; fi; }
    cur=$(uname -r)
    _kmod_status_run
    if [[ "$_KS_OK" -ne 1 ]]; then
        _JSON_ERR="module state not obtained (amneziawg-ensure-module --status)"
        log_error "Could not get the module state from the helper ($AWG_ENSURE_HELPER --status). Nothing changed; details in $LOG_FILE."
        return 1
    fi
    case "$_KS_KIND" in
        prebuilt|pinned|none) return 10 ;;
        ppa)
            # An incomplete status is no authorisation to build: something
            # could not be checked, and for root that is not normal.
            if [[ "$_KS_COMPLETE" -ne 1 ]]; then
                _JSON_ERR="the module state was not determined in full"
                log_error "The module state was not determined in full (some helper checks failed, details in $LOG_FILE). Nothing changed: fix the cause and run repair-module again."
                return 1
            fi ;;
        refused)
            _JSON_ERR="repair-module: path not admitted ($_KS_REASON)"
            case "$_KS_REASON" in
                query)     log_error "Could not query dpkg or apt-mark. Nothing changed, try again later." ;;
                nodkms)    log_error "dkms is not installed: nothing to build the module with. Nothing changed." ;;
                noreg)     log_error "amneziawg-dkms is installed, but the module is not registered in DKMS. Nothing changed; the manual path is in ADVANCED.en.md, section kernel-70-backport-adv." ;;
                ambiguous) log_error "The module's DKMS registration is not one, or points elsewhere (details in $LOG_FILE). Nothing changed." ;;
                owner)     log_error "The module source is not owned by the amneziawg-dkms package. Nothing changed." ;;
                *)         log_error "The repair path is not admitted ($_KS_REASON). Nothing changed." ;;
            esac
            return 1 ;;
    esac
    # No module and no headers for the running kernel: apt is not called here
    # (it would set out to configure what --finish would not let through too).
    for k in "${_KS_KERNELS[@]}"; do
        [[ "$k" =~ release=([^ ]+)\ running=1\ image=[01]\ module=0\ headers=missing ]] || continue
        _JSON_ERR="the running kernel has no headers"
        log_error "The running kernel ${BASH_REMATCH[1]} has neither the AmneziaWG module nor headers. Install them: sudo apt install linux-headers-${BASH_REMATCH[1]} - then run repair-module again."
        return 1
    done
    log "Building the module with the helper (--repair)..."
    _kh --repair || hrc=$?
    mrc=0; _kmod_load_and_start || mrc=$?
    if [[ "$hrc" -eq 0 ]]; then
        _kh --finish && frc=0 || frc=$?
    else
        log_warn "The helper's --repair exited with code $hrc, the reason is above: not running dpkg --configure -a."
    fi
    _kmod_status_run
    log "Checked at: $(date '+%F %T'). Not a snapshot: apt changes during and after the check are not in this report."
    if [[ "$_KS_OK" -eq 1 ]]; then
        for k in "${_KS_KERNELS[@]}"; do
            [[ "$k" =~ release=([^ ]+)\ running=([01])\ image=[01]\ module=([^ ]+)\ headers=([^ ]+)\ package=([^ ]+) ]] || continue
            rel="${BASH_REMATCH[1]}" run="${BASH_REMATCH[2]}" mod="${BASH_REMATCH[3]}" hdr="${BASH_REMATCH[4]}" pkg="${BASH_REMATCH[5]}"
            if [[ "$run" -eq 1 ]]; then
                case "$mod" in 1) rmod=true ;; 0) rmod=false ;; *) rmod=null ;; esac
                rhdr="\"$hdr\""
            else
                [[ "$mod" == 1 ]] && other=1
            fi
            [[ "$mod" == unknown ]] && unk+=("$rel")
            khdr["$rel"]="$hdr"
            if [[ "$mod" == 0 && "$pkg" == unfinished ]]; then unfin+=("$rel")
            elif [[ "$run" -eq 0 && "$mod" == 0 ]]; then nomod+=("$rel"); fi
            [[ "$mod" == 1 && "$pkg" == unfinished ]] && pend_mod=1
        done
        for rel in "${nomod[@]}"; do
            log_warn "Kernel $rel has no AmneziaWG module, do not boot into it. $(_kmod_fix_hint "$rel"), or remove that kernel."
        done
        for rel in "${unfin[@]}"; do
            log_error "Unfinished kernel $rel has no AmneziaWG module: configuring it (dpkg --configure -a) would make it bootable without the tunnel. $(_kmod_fix_hint "$rel"), or remove that kernel."
        done
        for rel in "${unk[@]}"; do log_warn "The module of kernel $rel could not be checked (its module directory is not readable)."; done
        [[ "$_KS_FIX" == disabled ]] && log "The source fix is turned off by hand (--revert); to allow it again: sudo $AWG_ENSURE_HELPER --enable"
        if [[ "$mrc" -eq 0 && "$_KS_AUDIT" == unfinished ]]; then
            log_warn "A working tunnel does not mean apt is fixed: packages are left unfinished."
        fi
        if [[ "$pend_mod" -eq 1 ]]; then
            log_warn "A built module does not finish setting up the kernel: initramfs and the boot loader are updated by dpkg --configure -a."
        fi
        [[ "$other" -eq 1 ]] && log "Loading the module in another kernel is not tested: after booting into it, check lsmod | grep amneziawg."
        [[ "$_KS_COMPLETE" -eq 1 ]] || log_warn "The state was not determined in full (some checks failed); details in $LOG_FILE."
        if [[ "$hrc" -eq 0 && "$mrc" -eq 0 && "${frc:-1}" -eq 0 && "$_KS_COMPLETE" -eq 1 && "$_KS_AUDIT" == empty && ${#unfin[@]} -eq 0 ]]; then
            ok=1
        fi
    else
        log_warn "The final module state could not be obtained ($AWG_ENSURE_HELPER --status): before a reboot check dkms status amneziawg and dpkg --audit yourself."
    fi
    case "$mrc" in
        1) log_error "The amneziawg kernel module for $cur is not loaded."
           # A version 3 helper skips a kernel that already has a module
           # file, so a build against other headers of a same-named kernel stays.
           if [[ "$_KH_VER" -lt 4 && -n "$(find "$KMOD_MODULES_DIR/$cur" -name 'amneziawg.ko*' -type f -size +0c -print -quit 2>/dev/null)" ]]; then
               log_error "The module helper on this server is version ${_KH_VER}: it does not rebuild a module that is already on disk. Update the helper and rebuild the module: sudo bash install_amneziawg_en.sh --repair-module (how to download and verify the installer: ADVANCED.en.md, section kernel-70-backport-adv)."
           fi ;;
        2) log_error "The kernel module is fine, but the awg-quick@awg0 service did NOT start."
           log_error "Diagnostics: systemctl status awg-quick@awg0; journalctl -u awg-quick@awg0 -n 50" ;;
    esac
    if [[ "$ok" -eq 1 ]]; then
        log "The module and the service of the running kernel are restored; no unfinished packages. The command does not reboot."
    else
        _JSON_ERR="${_JSON_ERR:-repair not complete}"
        log_error "Repair not complete (build: $hrc, load and service: $mrc, packages: ${frc:-not run}). Details above."
    fi
    if [[ "$JSON_OUTPUT" -eq 1 ]]; then
        # A fact we do not have is null, not false or an empty list.
        local jok=false jmod=false jsvc=false jst=null jpk=null jsrc=null jfix=null jfrc="${frc:-null}" jnm=null jun=null junk=null
        [[ "$ok" -eq 1 ]] && jok=true
        [[ "$mrc" -ne 1 ]] && jmod=true
        [[ "$mrc" -eq 0 ]] && jsvc=true
        [[ "$mrc" -eq 1 ]] && jsvc=null
        if [[ "$_KS_OK" -eq 1 ]]; then
            if [[ "$_KS_COMPLETE" -eq 1 ]]; then jst=true; else jst=false; fi
            jpk="\"$_KS_AUDIT\""; jsrc="\"$_KS_SRC\""
            case "$_KS_FIX" in disabled) jfix=true ;; enabled) jfix=false ;; *) jfix=null ;; esac
            jnm=$(_kmod_json_list "${nomod[@]}"); jun=$(_kmod_json_list "${unfin[@]}"); junk=$(_kmod_json_list "${unk[@]}")
        else
            rmod=null; rhdr=null
        fi
        json_out "{\"command\":\"repair-module\",\"ok\":$jok,\"module_loaded\":$jmod,\"service_active\":$jsvc,\"rc\":$mrc,\"helper\":\"current\",\"path\":\"helper\",\"repair_rc\":$hrc,\"finish_rc\":$jfrc,\"status_complete\":$jst,\"packages\":$jpk,\"source\":$jsrc,\"fix_disabled\":$jfix,\"kernels_without_module\":$jnm,\"unfinished_without_module\":$jun,\"kernels_unknown\":$junk,\"running_module_on_disk\":$rmod,\"running_headers\":$rhdr}"
    fi
    [[ "$ok" -eq 1 ]] && return 0
    return 1
}

# diagnose: the module per boot kernel, the source and the packages, from the
# helper's --status. INFO/WARN only, no FAIL: an old image kernel without
# headers would otherwise keep the diagnosis red forever. Changes the
# caller's ok and warn counters.
_diag_kmod_facts() {
    local k rel run mod hdr pkg flagged=0
    _kmod_helper_class
    case "$_KH_CLASS" in
        current) ;;
        broken)
            _diag_line WARN "The module helper $AWG_ENSURE_HELPER does not run or answers oddly"
            echo "        Fix: sudo bash install_amneziawg_en.sh --repair-module (the installer checks admission itself)"
            warn=$((warn+1)); return 0 ;;
        *)
            _kmod_legacy_class
            if [[ "$_KL" == dkms ]]; then
                _diag_line WARN "The module helper is outdated or missing: it does not fix the source for kernel 7.0, the module per kernel is not checked"
                echo "        Fix: sudo bash install_amneziawg_en.sh --repair-module (if the installer admits this path)"
                warn=$((warn+1))
            elif [[ "$_KL" == query ]]; then
                _diag_line WARN "Could not query dpkg about the module packages: the module path is not determined"
                warn=$((warn+1))
            fi
            return 0 ;;
    esac
    if [[ "$(id -u)" -ne 0 ]]; then
        _diag_line INFO "Module per kernel: the check needs root (sudo bash $0 diagnose)"
        return 0
    fi
    _kmod_status_run
    if [[ "$_KS_OK" -ne 1 ]]; then
        _diag_line WARN "Could not get the module state per kernel ($AWG_ENSURE_HELPER --status), details in $LOG_FILE"
        warn=$((warn+1)); return 0
    fi
    case "$_KS_KIND" in
        ppa) ;;
        refused)
            _diag_line WARN "repair-module is not admitted on this server (reason: $_KS_REASON)"
            warn=$((warn+1)); return 0 ;;
        *)
            _diag_line INFO "The module did not come from the PPA (path: $_KS_KIND), no per-kernel check"
            return 0 ;;
    esac
    [[ "$_KS_SRC" == foreign ]] && _diag_line INFO "The module source differs from the tested one: the helper does not apply the kernel 7.0 fix to it"
    [[ "$_KS_FIX" == disabled ]] && _diag_line INFO "The source fix is turned off by hand (--revert); to allow it: sudo $AWG_ENSURE_HELPER --enable"
    for k in "${_KS_KERNELS[@]}"; do
        [[ "$k" =~ release=([^ ]+)\ running=([01])\ image=[01]\ module=([^ ]+)\ headers=([^ ]+)\ package=([^ ]+) ]] || continue
        rel="${BASH_REMATCH[1]}" run="${BASH_REMATCH[2]}" mod="${BASH_REMATCH[3]}" hdr="${BASH_REMATCH[4]}" pkg="${BASH_REMATCH[5]}"
        # Headers installed: installing them again does not help.
        local _dfix="sudo apt install linux-headers-$rel, then sudo bash $0 repair-module (or remove that kernel)"
        [[ "$hdr" == ok ]] && _dfix="sudo bash $0 repair-module (headers are installed; if the module is still missing, the reason will be in its output) or remove that kernel"
        if [[ "$mod" == 0 && "$pkg" == unfinished ]]; then
            _diag_line WARN "Unfinished kernel $rel has no AmneziaWG module: configuring it would make it bootable without the tunnel"
            echo "        Fix: $_dfix"
            warn=$((warn+1)); flagged=1
        elif [[ "$run" -eq 1 && "$mod" == 0 ]]; then
            # A loaded module outlives its file: the "module loaded" check
            # above does not see this, and a reboot leaves no tunnel.
            _diag_line WARN "The running kernel $rel has no AmneziaWG module file on disk: after a reboot there is no tunnel"
            echo "        Fix: sudo bash $0 repair-module"
            warn=$((warn+1)); flagged=1
        elif [[ "$run" -eq 0 && "$mod" == 0 ]]; then
            _diag_line WARN "Kernel $rel has no AmneziaWG module: do not boot into it"
            echo "        Fix: $_dfix"
            warn=$((warn+1)); flagged=1
        elif [[ "$mod" == unknown ]]; then
            _diag_line WARN "The module of kernel $rel could not be checked (its module directory is not readable)"
            warn=$((warn+1)); flagged=1
        fi
        if [[ "$hdr" == broken ]]; then
            _diag_line WARN "The headers link of kernel $rel is broken ($KMOD_MODULES_DIR/$rel/build): the module is not built for it"
            warn=$((warn+1)); flagged=1
        fi
    done
    case "$_KS_AUDIT" in
        unfinished)
            _diag_line WARN "Some packages are unfinished (dpkg --audit): a working tunnel does not mean apt is fixed"
            echo "        Fix: sudo bash $0 repair-module"
            warn=$((warn+1)); flagged=1 ;;
        failed)
            _diag_line WARN "dpkg --audit did not run: unfinished packages are not checked"
            warn=$((warn+1)); flagged=1 ;;
    esac
    if [[ "$_KS_COMPLETE" -ne 1 ]]; then
        _diag_line WARN "The module state per kernel was not determined in full, details in $LOG_FILE"
        warn=$((warn+1)); flagged=1
    fi
    if [[ "$flagged" -eq 0 ]]; then
        _diag_line OK "The module is on disk for every boot kernel, no unfinished packages"
        ok=$((ok+1))
    fi
    return 0
}

_diagnose_carrier_known() {
    case "$1" in
        beeline_msk)            echo "3 6 40 89 50 250 random" ;;
        yota_msk|tele2_msk|tattelecom) echo "3 3 30 50 20 80 random" ;;
        tele2_krasnoyarsk|megafon_regions) echo "3 3 30 50 20 80 absent" ;;
        tmobile_us)             echo "6 6 10 10 40 40 binary" ;;
        *)                       return 1 ;;
    esac
}

_diagnose_carrier_list() {
    echo "beeline_msk yota_msk tele2_msk tele2_krasnoyarsk tattelecom megafon_regions tmobile_us"
}

# Print one result line with color
_diag_line() {
    local status="$1" msg="$2"
    local color_start="" color_end=""
    if [[ "$NO_COLOR" -eq 0 ]]; then
        color_end="\033[0m"
        case "$status" in
            OK)   color_start="\033[0;32m" ;;
            WARN) color_start="\033[0;33m" ;;
            FAIL) color_start="\033[0;31m" ;;
            INFO) color_start="\033[0;36m" ;;
        esac
    fi
    printf "%b[%-4s]%b %s\n" "$color_start" "$status" "$color_end" "$msg"
}

# Main: runs health-checks + optional carrier comparison
# _diag_cps_guard : CPS size from the CONFIG, before any `awg show`
# IN DIAGNOSE. ⚠️ That claim is about diagnose, not about the whole script:
# check, stats, show and list have no size check of their own and are
# protected by a timeout alone.
#
# A function rather than a slab inside diagnose_server, for two reasons. First,
# it can then be exercised by a test: sourcing the script itself runs main and
# prints the usage text, whereas extracting a function by an awk range is the
# established approach here. Second, the block gets a name that says what it is.
#
# Writes two variables into the caller: `_cps_unsafe` (1 = do not read the
# interface further on) and `warn` (the diagnostic warning counter).
_diag_cps_guard() {
    # 0. CPS size - COMPUTED FROM THE FILE AND BEFORE ANY `awg show`.
    # The order here is not cosmetic. Further down I1 is read from `awg show`,
    # and that very call is what hangs when I1-I5 grow too large: the interface
    # dump stops advancing and repeats forever (upstream #228). A check placed
    # after it would never print - in exactly the case it exists for.
    local _cps_i _cps_total=0 _cps_vals=()
    local _cps_rc=0
    if [[ -r "$SERVER_CONF_FILE" ]]; then
        for _cps_i in I1 I2 I3 I4 I5; do
            _cps_vals+=("$(sed -n "s/^[[:space:]]*${_cps_i}[[:space:]]*=[[:space:]]*//p" "$SERVER_CONF_FILE" | head -n 1)")
        done
        _cps_total=$(awg_cps_decoded_size "${_cps_vals[@]}") || _cps_rc=$?
        # A threshold with room to spare. Upstream puts the dangerous zone at
        # roughly 3.5 KB, but the exact boundary depends on the interface name
        # length, on whether a header protection key is set, and on each peer's
        # address family, so we cannot compute it here. Our generator produces
        # at most 128 bytes (256 before September 2026) and the documented recipes the same, so a kilobyte
        # already means a hand edit, with a multiple of headroom left.
        if [[ "$_cps_total" =~ ^[0-9]+$ && "$_cps_total" -gt 1024 ]]; then
            _cps_unsafe=1
            _diag_line WARN "CPS (I1-I5) takes ${_cps_total} bytes - that is a lot"
            echo "        Oversized I1-I5 hang the interface read: the dump stops advancing and"
            echo "        repeats forever, which on a router is enough to take the box down."
            # The path comes from the variable rather than a literal: the
            # message must name the file we actually read.
            echo "        Fix: shorten I1-I5 in $SERVER_CONF_FILE, then"
            echo "        sudo systemctl restart awg-quick@awg0"
            warn=$((warn+1))
        elif [[ "$_cps_rc" -ne 0 || ! "$_cps_total" =~ ^[0-9]+$ ]]; then
            # Parsing failed. An under-count is indistinguishable from "the
            # size is small", so silence is not an option: treat the size as
            # unsafe and say so, rather than passing unchecked off as checked.
            _cps_unsafe=1
            _diag_line WARN "could not determine the CPS (I1-I5) size - unrecognised tags in the config"
            warn=$((warn+1))
        fi
    else
        # Same class: "could not read" has to be audible, or the next step
        # walks into the dangerous dump as if the check had passed.
        _cps_unsafe=1
        _diag_line WARN "could not read $SERVER_CONF_FILE - CPS size not checked"
        warn=$((warn+1))
    fi
}

diagnose_server() {
    case $- in *x*) _awg_xtrace_guard diagnose_server; return ;; esac
    local carrier="${CLI_CARRIER}"
    local ok=0 warn=0 fail=0

    log "AmneziaWG server diagnostics..."
    if [[ -n "$carrier" ]] && ! _diagnose_carrier_known "$carrier" >/dev/null; then
        log_error "Unknown carrier: '$carrier'"
        log_error "Supported: $(_diagnose_carrier_list)"
        return 1
    fi

    local _cps_unsafe=0
    _diag_cps_guard

    # 1. Kernel module
    if lsmod 2>/dev/null | awk '$1 == "amneziawg" {f=1} END {exit !f}'; then
        local _d_mod_ver _d_mod_build
        # 🔴 Do NOT derive the protocol generation from the version string. A
        # guess `== 3.*` -> the literal "AmneziaWG 3.0" used to live here, and it
        # lied: a bench measurement on 30 aug 2026 read `3.1.20260812` from both
        # the PPA build of 14 aug and the one of 28 aug, so a 3.1 module was
        # announced as 3.0. The same ban was already written down in check above
        # ("do not print the protocol from a guess"); this path ignored it.
        # srcversion and the package version are what tell builds apart, so we
        # print those: without them the report cannot say which build is loaded.
        _d_mod_ver=$(awg_module_version)
        _d_mod_build=$(awg_module_build_id)
        if [[ -n "$_d_mod_ver" && -n "$_d_mod_build" ]]; then
            _diag_line OK "Kernel module amneziawg loaded (version $_d_mod_ver; $_d_mod_build)"
        elif [[ -n "$_d_mod_ver" ]]; then
            _diag_line OK "Kernel module amneziawg loaded (version $_d_mod_ver)"
        elif [[ -n "$_d_mod_build" ]]; then
            _diag_line OK "Kernel module amneziawg loaded ($_d_mod_build)"
        else
            _diag_line OK "Kernel module amneziawg loaded"
        fi
        ok=$((ok+1))
    else
        _diag_line FAIL "Kernel module amneziawg NOT loaded"
        echo "        Fix: sudo bash $0 repair-module"
        fail=$((fail+1))
    fi

    # 1b. The module per boot kernel, the source, the packages (track K, kernel 7.0).
    _diag_kmod_facts

    # 1a. Configuration generation, from the installation marker. It sits next
    # to the module version on purpose: a third-line module with a second-line
    # configuration is a normal combination and easy to mistake for a mismatch.
    local _d_gen=""
    if _d_gen=$(_awg_generation_from_init "$CONFIG_FILE"); then
        _diag_line INFO "Configuration generation: $_d_gen (from the installation marker; the module version does not decide it)"
    else
        _diag_line FAIL "The AWG_PROTOCOL generation marker in $CONFIG_FILE cannot be read: the configuration generation is unknown"
        fail=$((fail+1))
    fi

    # 1c. A data packet of the same length as a handshake message (G2.14): part of
    # the small packets is silently lost. A warning, not a failure: the tunnel works.
    local _sc_msg _sc_fix
    while IFS=$'\t' read -r _sc_msg _sc_fix; do
        [[ -n "$_sc_msg" ]] || continue
        _diag_line WARN "$_sc_msg"
        echo "        Fix: $_sc_fix"
        warn=$((warn+1))
    done <<< "$(awg_size_collision_lines)"

    # 1d. The kernel module reachable by unprivileged processes through user namespaces
    # (amneziawg-linux-kernel-module#233). A warning, not a failure: the server works.
    local _un_msg _un_fix
    if declare -F awg_userns_module_lines >/dev/null; then
        while IFS=$'\t' read -r _un_msg _un_fix; do
            [[ -n "$_un_msg" ]] || continue
            _diag_line WARN "$_un_msg"
            echo "        Fix: $_un_fix"
            warn=$((warn+1))
        done <<< "$(awg_userns_module_lines)"
    else
        _diag_line WARN "The check for kernel module access without root was skipped: awg_common.sh is older than manage"
        echo "        Fix: update both halves (manage and awg_common.sh) to the same version"
        warn=$((warn+1))
    fi

    # 2. Service active
    if systemctl is-active --quiet awg-quick@awg0 2>/dev/null; then
        _diag_line OK "Service awg-quick@awg0 is active"; ok=$((ok+1))
    else
        _diag_line FAIL "Service awg-quick@awg0 is INACTIVE"
        echo "        Fix: sudo systemctl start awg-quick@awg0"
        fail=$((fail+1))
    fi

    # 2a. The block-ru ban (D#418): clients cannot open Russian sites on purpose.
    _br_paths; _br_state
    if [[ "$_br_force" == true ]]; then
        _diag_line INFO "block-ru: clients cannot reach Russian IPv4 addresses, networks in the set: ${_br_n} (to turn it off: sudo bash $0 block-ru off)"
    elif [[ "$_br_en" == true ]]; then
        _diag_line WARN "block-ru is on but not in force: ${_br_why}"
        warn=$((warn+1))
    elif [[ "$_br_left" == true ]]; then
        _diag_line WARN "block-ru is off, but its rule or network set is still there: clients may be unable to reach Russian addresses"
        echo "        Fix: sudo bash $0 block-ru off"
        warn=$((warn+1))
    elif [[ "$_br_left" == null ]]; then
        _diag_line WARN "block-ru is off, but whether its rule or set is left, ${_br_why}"
        warn=$((warn+1))
    else
        _diag_line INFO "block-ru is off: Russian addresses are open to clients"
    fi

    # 3. Interface awg0 UP
    if ip link show awg0 2>/dev/null | grep -qE "state (UP|UNKNOWN)"; then
        local awg_ip
        awg_ip=$(ip -4 -o addr show awg0 2>/dev/null | awk '{print $4; exit}')
        _diag_line OK "Interface awg0 UP (${awg_ip:-?})"; ok=$((ok+1))
    else
        _diag_line FAIL "Interface awg0 not UP (or missing)"
        fail=$((fail+1))
    fi

    # 4. sysctl ip_forward
    local fwd
    fwd=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo "?")
    if [[ "$fwd" == "1" ]]; then
        _diag_line OK "sysctl net.ipv4.ip_forward=1"; ok=$((ok+1))
    else
        _diag_line FAIL "sysctl net.ipv4.ip_forward=$fwd (1 required)"
        echo "        Fix: echo 'net.ipv4.ip_forward=1' | sudo tee -a /etc/sysctl.d/99-awg.conf && sudo sysctl --system"
        fail=$((fail+1))
    fi

    # 5. BBR congestion control (recommended, not required)
    local cc
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "?")
    if [[ "$cc" == "bbr" ]]; then
        _diag_line OK "sysctl tcp_congestion_control=bbr"; ok=$((ok+1))
    else
        _diag_line WARN "sysctl tcp_congestion_control=$cc (bbr recommended)"
        warn=$((warn+1))
    fi

    # 6. UFW state + AWG port
    safe_load_config "$CONFIG_FILE" 2>/dev/null
    # The port is taken without a default: substituting 39743 and reporting on
    # it would mean asserting a port the config does not hold. It also stops the
    # raw value reaching the regex below, where '.*' matched any rule. The source
    # is ListenPort of the live awg0.conf, the init only without that line
    # (_server_port_resolve).
    local awg_port _drift
    _server_port_resolve
    awg_port="$_SRV_PORT"
    if command -v ufw &>/dev/null; then
        local ufw_st
        ufw_st=$(ufw status 2>/dev/null | head -1)
        if [[ "$awg_port" -eq 0 ]]; then
            # The firewall state is named here too: it is a separate finding and
            # must not be lost because the port is broken.
            local _ufw_state_txt="UFW active"
            [[ "$ufw_st" == "Status: active" ]] || _ufw_state_txt="UFW not active ($ufw_st)"
            if (( _SRV_PORT_BAD )); then
                _diag_line FAIL "${_ufw_state_txt}; the port in $_SRV_PORT_FILE is invalid ('$(_port_shown "$_SRV_PORT_RAW")'), rule not checked"
                fail=$((fail+1))
            else
                _diag_line WARN "${_ufw_state_txt}; no port found in the config, rule not checked"
                warn=$((warn+1))
            fi
        elif [[ "$ufw_st" == "Status: active" ]]; then
            if ufw status 2>/dev/null | grep -qE "^${awg_port}/udp[[:space:]]+ALLOW"; then
                _diag_line OK "UFW active, ${awg_port}/udp ALLOW"; ok=$((ok+1))
            else
                _diag_line WARN "UFW active, but ${awg_port}/udp not explicitly ALLOW (traffic may not arrive)"
                echo "        Fix: sudo ufw allow ${awg_port}/udp"
                warn=$((warn+1))
            fi
        else
            _diag_line WARN "UFW not active ($ufw_st)"; warn=$((warn+1))
        fi
    else
        _diag_line WARN "ufw is not installed"; warn=$((warn+1))
        # Without ufw there is no rule check, but a broken port is a finding of its
        # own, and a missing ufw must not hide it.
        if (( _SRV_PORT_BAD )); then
            _diag_line FAIL "the port in $_SRV_PORT_FILE is invalid ('$(_port_shown "$_SRV_PORT_RAW")')"
            fail=$((fail+1))
        fi
    fi
    _drift=$(_server_port_drift_text)
    if [[ -n "$_drift" ]]; then
        _diag_line WARN "$_drift"; warn=$((warn+1))
    fi

    # 7. Peer count
    # 🔴 The interface dump is skipped when the CPS size is judged unsafe:
    # warning and then walking straight into the very call that loops protects
    # nobody. A timeout bounds time, not memory, and on a router it is the
    # growing reader that eats the memory.
    local peer_count _peers_out _show_rc=0
    if [[ "$_cps_unsafe" -eq 1 ]]; then
        _diag_line WARN "interface read skipped because of the CPS size (see above)"
        warn=$((warn+1))
    elif _peers_out=$(timeout 10 awg show awg0 peers 2>/dev/null); then
        peer_count=$(printf '%s\n' "$_peers_out" | grep -c . || true)
        _diag_line INFO "Peers configured: $peer_count"
    else
        # 🔴 This used to be a pipeline into `wc -l`, which swallowed the
        # exit code whole: on a timeout it printed "Peers configured: 0", so
        # "could not check" read as "checked, no peers". Code 124 is named
        # separately - it means exactly the looping dump this whole check
        # exists for.
        _show_rc=$?
        if [[ "$_show_rc" -eq 124 ]]; then
            _diag_line FAIL "awg show did not answer within 10 seconds - looks like a looping interface dump"
            fail=$((fail+1))
            # 🔴 The loop lives on the INTERFACE while the guard reads the
            # FILE, and the two states diverge: someone who followed our own
            # advice to shrink I1-I5 has a small file and an unchanged
            # interface. The call just hung, so step 8 must not go back into
            # it - that would double the very exposure this exists to prevent.
            _cps_unsafe=1
        else
            _diag_line WARN "awg show exited with code $_show_rc - peer count unknown"
            warn=$((warn+1))
        fi
    fi

    # 8. AWG params snapshot (one awg show call instead of four)
    # 🔴 The state is THREE-VALUED, not "the string is empty". An empty string
    # means both "the parameter is absent" and "we never reached the
    # interface", and those are opposite claims: the guard fires precisely
    # when I1 is huge, and the old ${i1:-absent} form printed "I1=absent" at
    # that exact moment. Lying about I1 in a report about an oversized I1 is
    # the worst thing this command could do.
    local _awg_show="" _awg_read=0 _show2_rc=0 jc jmin jmax i1
    if [[ "$_cps_unsafe" -ne 1 ]]; then
        # stderr is kept: the band ABOVE looping answers `Unable to access
        # interface: Message too long`, the only line that names the cause.
        # Replacing it with a bare exit code throws diagnostics away.
        if _awg_show=$(timeout 10 awg show awg0 2>&1); then
            _awg_read=1
        else
            _show2_rc=$?
            if [[ "$_show2_rc" -eq 124 ]]; then
                _diag_line FAIL "awg show did not answer within 10 seconds - interface parameters not read"
                fail=$((fail+1))
                _cps_unsafe=1
            else
                # The first error line goes into a report people paste into issues: filter it.
                _awg_show=$(printf '%s\n' "${_awg_show%%$'\n'*}" | _mask_report_secrets) || _awg_show="output hidden: the secrets filter failed"
                _diag_line WARN "awg show exited with code $_show2_rc - interface parameters not read${_awg_show:+: ${_awg_show}}"
                warn=$((warn+1))
            fi
            _awg_show=""
        fi
    fi
    if [[ "$_awg_read" -eq 1 ]]; then
        jc=$(awk '/^[[:space:]]*jc:/   {print $2; exit}' <<< "$_awg_show")
        jmin=$(awk '/^[[:space:]]*jmin:/ {print $2; exit}' <<< "$_awg_show")
        jmax=$(awk '/^[[:space:]]*jmax:/ {print $2; exit}' <<< "$_awg_show")
        i1=$(awk -F': ' '/^[[:space:]]*i1:/ {print $2; exit}' <<< "$_awg_show")
        # awg show prints the jc, jmin and jmax lines only when non-zero. When jc
        # is absent but S or H lines are there, the interface runs with Jc = 0
        # (and zero in any missing jmin/jmax), and that is checked against
        # awg0.conf. Without S and H lines a missing jc proves nothing: Jc stays
        # unknown, not zero. An unread interface takes the else branch below.
        local _jc_note="" _cjc
        if [[ -z "$jc" ]] && grep -qE '^[[:space:]]*(s[1-4]|h[1-4]):' <<< "$_awg_show"; then
            jc=0
            jmin="${jmin:-0}"
            jmax="${jmax:-0}"
            _jc_note=" (junk packets off)"
        fi
        _diag_line INFO "AWG params: Jc=${jc:-?}${_jc_note} Jmin=${jmin:-?} Jmax=${jmax:-?} I1=${i1:-absent}"
        if [[ -z "$jc" ]]; then
            _diag_line WARN "awg show prints no obfuscation parameters (no jc, S or H lines): values not checked"
            warn=$((warn+1))
        elif [[ -n "$_jc_note" ]]; then
            _cjc=$(_conf_jc)
            if [[ -n "$_cjc" && "$_cjc" != 0 ]]; then
                _diag_line WARN "the interface runs with Jc=0, but awg0.conf has Jc=${_cjc}: the config is not applied"
                echo "        Fix: sudo systemctl restart awg-quick@awg0"
                warn=$((warn+1))
            fi
        fi
        # Jc over the amneziawg-go line: the awg_jc_go_overflow rule from
        # awg_common.sh, written out here because the step 8 block also runs on its
        # own. The length is checked before arithmetic: bash wraps a huge number silently.
        local _dni
        _dni=$(grep -cE '^[[:space:]]*i[1-5]:' <<< "$_awg_show") || true
        if [[ "$jc" =~ ^[0-9]+$ ]] && (( ${#jc} > 3 || 10#$jc + _dni + 1 > 128 )); then
            _diag_line WARN "Jc=$jc with $_dni of I1-I5: clients on amneziawg-go will crash on the first handshake (more than 128 packets in one batch, amneziawg-go#111)"
            echo "        Fix: Jc 122 or less in awg0.conf, then sudo systemctl restart awg-quick@awg0 and sudo bash $0 regen"
            warn=$((warn+1))
        fi
        # The kernel module does not compare Jmin with Jmax, and with Jmin above
        # Jmax it writes a junk packet past the end of a buffer sized Jmax
        # (amneziawg-linux-kernel-module#225). Our generator never produces such
        # a pair; it only appears after a hand edit of awg0.conf.
        # awg show prints jmin and jmax only when non-zero, so a missing line
        # means 0: Jmin without Jmax (or Jmax = 0) is the same invalid pair.
        local _jmin_n="${jmin:-0}" _jmax_n="${jmax:-0}"
        if [[ "$_jmin_n" =~ ^[0-9]+$ && "$_jmax_n" =~ ^[0-9]+$ && "$_jmin_n" -gt "$_jmax_n" ]]; then
            _diag_line FAIL "Jmin ($_jmin_n) is greater than Jmax ($_jmax_n): the pair is invalid, and the kernel module writes past a buffer end with it (amneziawg-linux-kernel-module#225)"
            echo "        Fix: in awg0.conf make Jmax no less than Jmin, then sudo systemctl restart awg-quick@awg0"
            fail=$((fail+1))
        fi
    else
        _diag_line INFO "AWG params: interface not read, values not checked"
    fi

    # 9. Carrier comparison
    # 🔴 There is nothing to compare when nothing was read. For a profile with
    # i1_mode=absent the `[[ -z "$i1" ]]` test on an unread interface produced
    # a green OK "I1 absent" - a tick certifying the very condition that made
    # us refuse to look, and it fed the summary counter too.
    if [[ -n "$carrier" && "$_awg_read" -ne 1 ]]; then
        echo ""
        log "Comparing against carrier profile '$carrier'..."
        _diag_line WARN "skipped: interface parameters were not read, nothing to compare"
        warn=$((warn+1))
    elif [[ -n "$carrier" ]]; then
        echo ""
        log "Comparing against carrier profile '$carrier'..."
        local row
        row=$(_diagnose_carrier_known "$carrier")
        local rc_jc_min rc_jc_max rc_jmin_lo rc_jmin_hi rc_jmax_off_lo rc_jmax_off_hi rc_i1
        read -r rc_jc_min rc_jc_max rc_jmin_lo rc_jmin_hi rc_jmax_off_lo rc_jmax_off_hi rc_i1 <<<"$row"

        # Jc range check
        if [[ -n "$jc" && "$jc" =~ ^[0-9]+$ && "$jc" -ge "$rc_jc_min" && "$jc" -le "$rc_jc_max" ]]; then
            _diag_line OK "Jc=$jc within [$rc_jc_min..$rc_jc_max] for $carrier"; ok=$((ok+1))
        else
            _diag_line WARN "Jc=${jc:-?} outside recommended [$rc_jc_min..$rc_jc_max] for $carrier"
            warn=$((warn+1))
        fi

        # Jmin range check
        if [[ -n "$jmin" && "$jmin" =~ ^[0-9]+$ && "$jmin" -ge "$rc_jmin_lo" && "$jmin" -le "$rc_jmin_hi" ]]; then
            _diag_line OK "Jmin=$jmin within [$rc_jmin_lo..$rc_jmin_hi] for $carrier"; ok=$((ok+1))
        else
            _diag_line WARN "Jmin=${jmin:-?} outside recommended [$rc_jmin_lo..$rc_jmin_hi] for $carrier"
            warn=$((warn+1))
        fi

        # Jmax offset check
        if [[ -n "$jmax" && -n "$jmin" && "$jmax" =~ ^[0-9]+$ && "$jmin" =~ ^[0-9]+$ ]]; then
            local jmax_off=$((jmax - jmin))
            if [[ "$jmax_off" -ge "$rc_jmax_off_lo" && "$jmax_off" -le "$rc_jmax_off_hi" ]]; then
                _diag_line OK "Jmax-Jmin=$jmax_off within [$rc_jmax_off_lo..$rc_jmax_off_hi]"; ok=$((ok+1))
            else
                _diag_line WARN "Jmax-Jmin=$jmax_off outside [$rc_jmax_off_lo..$rc_jmax_off_hi] (lower Jmax often more stable for $carrier)"
                warn=$((warn+1))
            fi
        else
            _diag_line WARN "Jmax-Jmin could not be computed (Jmax=${jmax:-?}, Jmin=${jmin:-?})"
            warn=$((warn+1))
        fi

        # I1 mode check
        case "$rc_i1" in
            absent)
                if [[ -z "$i1" || "$i1" == "absent" ]]; then
                    _diag_line OK "I1 absent (required for $carrier)"; ok=$((ok+1))
                else
                    _diag_line WARN "I1=$i1 but $carrier requires I1=absent"
                    echo "        Fix: edit /etc/amnezia/amneziawg/awg0.conf, remove 'I1 = ...' line, sudo systemctl restart awg-quick@awg0"
                    warn=$((warn+1))
                fi
                ;;
            random)
                if [[ -n "$i1" && "$i1" =~ ^\<r\ [0-9]+\>$ ]]; then
                    _diag_line OK "I1 random ($i1) - suitable for $carrier"; ok=$((ok+1))
                elif awg_cps_is_shaped "$i1"; then
                    # 🔴 Do not scold our own default. Since September 2026 the
                    # installer writes a DNS-reply-shaped I1, and a carrier
                    # profile built on the `<r N>` form confirms that form
                    # without claiming the converse. The previous wording swept
                    # every structured packet into "unusual format" and pushed
                    # the user back towards random bytes - exactly what was
                    # measured as not working on MTS.
                    #
                    # What counts as structure is decided by awg_cps_is_shaped,
                    # and its boundaries are explained there. What matters here
                    # is why the check moved into the shared library: the first
                    # two versions of this condition were written inline and both
                    # turned out too wide (a `<b 0x...>` substring, then an
                    # anchor that still let `<r 99>` and the non-portable `<c>`
                    # through). One check in one place, and it can be exercised
                    # directly.
                    _diag_line OK "I1 structured ($i1)"; ok=$((ok+1))
                    echo "        The $carrier profile is confirmed on the <r N> form; a structured packet was not measured on it separately. On MTS (Moscow) a packet of this shape got through where a random one never did."
                elif [[ -z "$i1" ]]; then
                    _diag_line WARN "I1 missing, $carrier usually works with random I1 (<r N>)"
                    warn=$((warn+1))
                else
                    _diag_line WARN "I1=$i1 unusual format (for $carrier <r N> is typical)"
                    warn=$((warn+1))
                fi
                ;;
            binary)
                if [[ -n "$i1" && "$i1" =~ ^\<r\ [0-9]+\>\<b\ 0x[0-9A-Fa-f]+\> ]]; then
                    _diag_line OK "I1 binary ($i1) - suitable for $carrier"; ok=$((ok+1))
                else
                    _diag_line WARN "I1=${i1:-absent}, $carrier (T-Mobile MO) requires binary I1 (<r N><b 0xHEX>)"
                    warn=$((warn+1))
                fi
                ;;
        esac
    fi

    # Summary
    echo ""
    log "Summary: OK=$ok WARN=$warn FAIL=$fail"
    if [[ "$fail" -gt 0 ]]; then
        return 1
    fi
    return 0
}

# ==============================================================================
# Client list
# ==============================================================================

list_clients() {
    case $- in *x*) _awg_xtrace_guard list_clients; return ;; esac
    log "Getting client list..."
    local clients
    clients=$(grep '^#_Name = ' "$SERVER_CONF_FILE" | sed 's/^#_Name = //' | sort) || clients=""
    if [[ -z "$clients" ]]; then
        if [[ "$JSON_OUTPUT" -eq 1 ]]; then
            json_out "[]"
        else
            log "No clients found."
        fi
        return 0
    fi

    local verbose=$VERBOSE_LIST
    local act=0 tot=0

    # Single-pass server config parsing: name → pubkey
    local -A _name_to_pk
    local _cn=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" == "#_Name = "* ]]; then
            _cn="${line#\#_Name = }"
            _cn="${_cn## }"; _cn="${_cn%% }"
        elif [[ -n "$_cn" && "$line" == "PublicKey = "* ]]; then
            local _pk="${line#PublicKey = }"
            _pk="${_pk## }"; _pk="${_pk%% }"
            [[ -n "$_pk" ]] && _name_to_pk["$_cn"]="$_pk"
            _cn=""
        fi
    done < "$SERVER_CONF_FILE"

    # Single-pass awg show dump parsing: pubkey → handshake timestamp
    local -A _pk_to_hs
    # 🔴 An empty dump does NOT mean "nobody has a handshake". The timeout was
    # added in this same release, and without handling the failure it turned a
    # visible hang into a plausible, entirely wrong table: every client shown
    # as "No handshake", and the same under --json. The honest state already
    # exists in the code as the "No data"/no_data default; it just has to
    # survive.
    local awg_dump _dump_ok=0 _dump_rc=0
    if awg_dump=$(timeout 10 awg show awg0 dump 2>/dev/null); then
        _dump_ok=1
    else
        _dump_rc=$?
        awg_dump=""
        if [[ "$_dump_rc" -eq 124 ]]; then
            log_warn "awg show dump did not answer within 10 seconds - client state unknown (looks like a looping dump: check the size of I1-I5)"
        else
            log_warn "awg show dump exited with code $_dump_rc - client state unknown"
        fi
    fi
    if [[ -n "$awg_dump" ]]; then
        # shellcheck disable=SC2034
        while IFS=$'\t' read -r _dpk _dpsk _dep _daips _dhs _drx _dtx _dka; do
            _pk_to_hs["$_dpk"]="$_dhs"
        done < <(echo "$awg_dump" | tail -n +2)
    fi

    if [[ "$JSON_OUTPUT" -ne 1 ]]; then
        if [[ $verbose -eq 1 ]]; then
            printf "%-20s | %-7s | %-7s | %-36s | %-15s | %s\n" "Client name" "Conf" "QR" "IP address" "Key (start)" "Status"
            printf -- "-%.0s" {1..114}
            echo
        else
            printf "%-20s | %-7s | %-7s | %s\n" "Client name" "Conf" "QR" "Status"
            printf -- "-%.0s" {1..50}
            echo
        fi
    fi

    local now
    now=$(date +%s)

    local json_entries=()

    while IFS= read -r name; do
        name="${name#"${name%%[![:space:]]*}"}"; name="${name%"${name##*[![:space:]]}"}"
        if [[ -z "$name" ]]; then continue; fi
        ((tot++))

        local cf="?" png="?" pk="-" ip="-" ip6="-" st="No data" st_code="no_data"
        local color_start="" color_end=""
        if [[ "$NO_COLOR" -eq 0 ]]; then
            color_end="\033[0m"
            color_start="\033[0;37m"
        fi

        local _lcd
        _lcd=$(awg_client_dir "$name")
        [[ -f "$_lcd/${name}.conf" ]] && cf="+"
        [[ -f "$_lcd/${name}.png" ]] && png="+"

        if [[ "$cf" == "+" ]]; then
            # Extract IPv4 and optional IPv6 from Address line (dual-stack aware)
            local _addr_line
            _addr_line=$(awk '/^Address[ \t]*=/ { sub(/^Address[ \t]*=[ \t]*/, ""); print; exit }' "$_lcd/${name}.conf" 2>/dev/null)
            if [[ -n "$_addr_line" ]]; then
                local _a1 _a2
                _a1="${_addr_line%%,*}"
                _a1="${_a1// /}"
                _a1="${_a1%%/*}"
                ip="${_a1:-?}"
                if [[ "$_addr_line" == *,* ]]; then
                    _a2="${_addr_line#*,}"
                    _a2="${_a2// /}"
                    _a2="${_a2%%/*}"
                    ip6="${_a2:-?}"
                    # The IPv6 sink address (mode 2) is a service address, not
                    # the client's IPv6. declare -F: a library with the same
                    # MAJOR.MINOR but an older patch does not have the function.
                    declare -F _is_v6_sink_addr >/dev/null && _is_v6_sink_addr "$_a2" && ip6="-"
                else
                    ip6="-"
                fi
            else
                ip="?"
                ip6="-"
            fi

            local current_pk="${_name_to_pk[$name]:-}"

            if [[ -n "$current_pk" && "$_dump_ok" -ne 1 ]]; then
                # The key is known, the interface state is not. Keep the
                # "No data"/no_data default: that is what "not looked at"
                # means.
                pk="${current_pk:0:10}..."
            elif [[ -n "$current_pk" ]]; then
                pk="${current_pk:0:10}..."
                local handshake="${_pk_to_hs[$current_pk]:-0}"
                if [[ "$handshake" =~ ^[0-9]+$ && "$handshake" -gt 0 ]]; then
                    local diff=$((now - handshake))
                    if [[ $diff -lt 180 ]]; then
                        st="Active"; st_code="active"
                        [[ "$NO_COLOR" -eq 0 ]] && color_start="\033[0;32m"
                        ((act++))
                    elif [[ $diff -lt 86400 ]]; then
                        st="Recent"; st_code="recent"
                        [[ "$NO_COLOR" -eq 0 ]] && color_start="\033[0;33m"
                        ((act++))
                    else
                        st="No handshake"; st_code="no_handshake"
                        [[ "$NO_COLOR" -eq 0 ]] && color_start="\033[0;37m"
                    fi
                else
                    st="No handshake"; st_code="no_handshake"
                    [[ "$NO_COLOR" -eq 0 ]] && color_start="\033[0;37m"
                fi
            else
                pk="?"
                st="Key error"; st_code="key_error"
                [[ "$NO_COLOR" -eq 0 ]] && color_start="\033[0;31m"
            fi
        fi

        # Expiry. Read in BOTH output modes: the table needs the remaining
        # time, and JSON exposes expires_at (issue #250) - without it an
        # external consumer cannot tell a client with an expiry from a
        # permanent one without reading files on the server.
        #
        # There are three states and they are DIFFERENT. No marker: the client
        # is permanent, both keys null. Marker read and parsed: a number.
        # Marker EXISTS but no value could be obtained from it: expires_at
        # stays null and expires_at_error becomes "unreadable". The difference
        # between the first and the third matters: a bare null would mean
        # "permanent by design", while somebody did set an expiry. The reason
        # it failed goes to log_warn (stderr and the log file), because a JSON
        # consumer needs one question answered - can the value be trusted - and
        # it is the administrator who deals with the particular file.
        #
        # Only a canonical decimal of at most 15 digits counts as a number. A
        # leading zero is rejected for a reason, not out of pedantry: JSON
        # forbids such numbers and a strict parser on the consumer side
        # (Python, .NET, Go) would reject the WHOLE document because of one
        # client. The length is bounded for the same reason - a value beyond
        # int64 is rejected by Go and .NET, and bash silently wraps it in
        # arithmetic on top of that.
        # The bound is 15 rather than "whatever looks like a date": parse_duration
        # has no upper limit, and --expires=100000d yields a legitimate 11 digits.
        # A tighter bound would silently break such an expiry - the client would
        # live forever while the output called its marker unreadable. 15 digits
        # sit well inside int64 and inside JavaScript's exact integer range.
        #
        # Both keys are ALWAYS present and express "not applicable" as null. A
        # key that shows up only sometimes makes the shape of a record depend
        # on the data, which trips a strict consumer that checks the key set -
        # exactly how it trips our own contract test,
        # tests/test_v5210_freeze_list_stats.bats.
        local exp_str="" _jexp="null" _jexp_err="null"
        local exp_ts="" _exp_rc=0 _exp_file="$EXPIRY_DIR/$name"
        if [[ ! "$name" =~ ^[a-zA-Z0-9_-]+$ ]]; then
            # The name comes from #_Name in the server config and goes into a
            # path. check_expired_clients validates it before the same action
            # and for the same reason: the file is read as root, and a '../' in
            # the name would take the read outside the marker directory.
            log_warn "Client '$name': the name does not pass validation, not reading its expiry."
            _jexp_err='"unreadable"'
            [[ "$JSON_OUTPUT" -ne 1 ]] && exp_str=" [expiry unreadable]"
        elif [[ -e "$_exp_file" || -L "$_exp_file" ]]; then
            # Testing existence separately from reading is required: the helper
            # returns an empty string for a missing file, for an empty one and
            # for a directory in place of the file alike. Without this test a
            # broken marker would silently pass for "permanent client".
            exp_ts=$(get_client_expiry "$name" 2>/dev/null) || _exp_rc=$?
            if [[ "$_exp_rc" -ne 0 ]]; then
                # The file is there and could not be read: an I/O error, a
                # security module refusing the read, a truncated read. The exit
                # status is the only source of truth here - the output in that
                # case is empty and indistinguishable from an empty file.
                # A PERMISSION denial is not one of these: the script runs as
                # root and root bypasses permission checks (measured on a stand:
                # chmod 000 on a marker did not hide its value). The branch
                # exists for the remaining cases.
                log_warn "Client '$name': expiry marker not read (status $_exp_rc), file $_exp_file."
                _jexp_err='"unreadable"'
                [[ "$JSON_OUTPUT" -ne 1 ]] && exp_str=" [expiry unreadable]"
            elif [[ "$exp_ts" =~ ^(0|[1-9][0-9]*)$ && "${#exp_ts}" -le 15 ]]; then
                _jexp="$exp_ts"
                [[ "$JSON_OUTPUT" -ne 1 ]] && exp_str=" [$(format_remaining "$exp_ts")]"
            else
                log_warn "Client '$name': expiry marker did not parse, file $_exp_file."
                _jexp_err='"unreadable"'
                [[ "$JSON_OUTPUT" -ne 1 ]] && exp_str=" [expiry unreadable]"
            fi
        fi

        if [[ "$JSON_OUTPUT" -eq 1 ]]; then
            local _ip6_val="${ip6}"
            [[ "$_ip6_val" == "-" ]] && _ip6_val=""
            json_entries+=("{\"name\":\"$(json_escape "$name")\",\"ip\":\"$(json_escape "$ip")\",\"client_ipv6\":\"$(json_escape "$_ip6_val")\",\"status\":\"$(json_escape "$st")\",\"status_code\":\"${st_code}\",\"expires_at\":${_jexp},\"expires_at_error\":${_jexp_err},\"dir\":\"$(json_escape "$(awg_client_files_dir "$name")")\"}")
        elif [[ $verbose -eq 1 ]]; then
            local ip_display
            if [[ "$ip6" != "-" ]]; then
                ip_display="${ip} / ${ip6}"
            else
                ip_display="${ip} / -"
            fi
            printf "%-20s | %-7s | %-7s | %-36s | %-15s | ${color_start}%s${color_end}%s\n" "$name" "$cf" "$png" "$ip_display" "$pk" "$st" "$exp_str"
        else
            printf "%-20s | %-7s | %-7s | ${color_start}%s${color_end}%s\n" "$name" "$cf" "$png" "$st" "$exp_str"
        fi
    done <<< "$clients"

    if [[ "$JSON_OUTPUT" -eq 1 ]]; then
        _jarr=$(IFS=","; echo "[${json_entries[*]}]")
        json_out "$_jarr"
    else
        echo ""
        log "Total clients: $tot, Active/Recent: $act"
    fi
}

# ==============================================================================
# Traffic statistics
# ==============================================================================

# json_escape is defined in the JSON helpers block at the top of the file
# (moved in v5.21.0: the EXIT guard calls it on any early exit, so the
# definition must precede the trap installation).

# Format bytes to human-readable
format_bytes() {
    local bytes="${1:-0}"
    if [[ ! "$bytes" =~ ^[0-9]+$ ]]; then printf "0 B"; return; fi
    if [[ "$bytes" -ge 1073741824 ]]; then
        awk "BEGIN{printf \"%.2f GiB\", $bytes/1073741824}"
    elif [[ "$bytes" -ge 1048576 ]]; then
        awk "BEGIN{printf \"%.2f MiB\", $bytes/1048576}"
    elif [[ "$bytes" -ge 1024 ]]; then
        awk "BEGIN{printf \"%.1f KiB\", $bytes/1024}"
    else
        printf "%d B" "$bytes"
    fi
}

stats_clients() {
    case $- in *x*) _awg_xtrace_guard stats_clients; return ;; esac
    local clients
    clients=$(grep '^#_Name = ' "$SERVER_CONF_FILE" | sed 's/^#_Name = //' | sort) || clients=""
    if [[ -z "$clients" ]]; then
        if [[ "$JSON_OUTPUT" -eq 1 ]]; then
            json_out "[]"
        else
            log "No clients found."
        fi
        return 0
    fi

    # Get awg show data
    local awg_dump _stats_rc=0
    awg_dump=$(timeout 10 awg show awg0 dump 2>/dev/null) || {
        _stats_rc=$?
        if [[ "$_stats_rc" -eq 124 ]]; then
            log_error "awg show dump did not answer within 10 seconds - looks like a looping interface dump, check the size of I1-I5."
        else
            log_error "Failed to get awg show data."
        fi
        return 1
    }

    # Map: public key -> client name (single-pass)
    local -A pk_to_name
    local _current_name=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" == "#_Name = "* ]]; then
            _current_name="${line#\#_Name = }"
            _current_name="${_current_name## }"; _current_name="${_current_name%% }"
        elif [[ -n "$_current_name" && "$line" == "PublicKey = "* ]]; then
            local _pk="${line#PublicKey = }"
            _pk="${_pk## }"; _pk="${_pk%% }"
            [[ -n "$_pk" ]] && pk_to_name["$_pk"]="$_current_name"
            _current_name=""
        fi
    done < "$SERVER_CONF_FILE"

    local json_entries=()
    local table_rows=()
    local total_rx=0 total_tx=0
    # date +%s once before the loop (instead of a subprocess per peer);
    # one-second snapshot precision is enough for active/recent statuses.
    local _stats_now
    _stats_now=$(date +%s)

    # awg show dump: each peer line = pubkey psk endpoint allowed-ips latest-handshake rx tx keepalive
    # shellcheck disable=SC2034
    while IFS=$'\t' read -r pk psk ep aips handshake rx tx keepalive; do
        local cname="${pk_to_name[$pk]:-unknown}"
        if [[ "$cname" == "unknown" ]]; then continue; fi

        # awg show dump is kernel-utility output, but the values must reach JSON
        # and arithmetic as canonical decimal numbers. The regex demands exactly
        # that (0, or no leading zero): "08" would pass ^[0-9]+$ yet produce
        # invalid JSON ("rx":08) and an octal error in $((...)). Anything else
        # (non-numeric, a broken dump line like a[$(...)]) is zeroed too.
        [[ "$rx" =~ ^(0|[1-9][0-9]*)$ ]] || rx=0
        [[ "$tx" =~ ^(0|[1-9][0-9]*)$ ]] || tx=0
        [[ "$handshake" =~ ^(0|[1-9][0-9]*)$ ]] || handshake=0

        local ip="-"
        local _scd
        _scd=$(awg_client_dir "$cname")
        if [[ -f "$_scd/${cname}.conf" ]]; then
            ip=$(grep -oP 'Address = \K[0-9.]+' "$_scd/${cname}.conf" 2>/dev/null) || ip="?"
        fi

        local hs_str="never"
        local status="Inactive" status_code="inactive"
        if [[ "$handshake" =~ ^[0-9]+$ && "$handshake" -gt 0 ]]; then
            local diff=$((_stats_now - handshake))
            if [[ $diff -lt 180 ]]; then
                status="Active"; status_code="active"
            elif [[ $diff -lt 86400 ]]; then
                status="Recent"; status_code="recent"
            fi
            hs_str=$(date -d "@$handshake" '+%F %T' 2>/dev/null || echo "$handshake")
        fi

        total_rx=$((total_rx + rx))
        total_tx=$((total_tx + tx))

        if [[ "$JSON_OUTPUT" -eq 1 ]]; then
            json_entries+=("{\"name\":\"$(json_escape "$cname")\",\"ip\":\"$(json_escape "$ip")\",\"rx\":$rx,\"tx\":$tx,\"last_handshake\":$handshake,\"status\":\"$(json_escape "$status")\",\"status_code\":\"${status_code}\"}")
        else
            local rx_h tx_h
            rx_h=$(format_bytes "$rx")
            tx_h=$(format_bytes "$tx")
            table_rows+=("$(printf "%-15s | %-15s | %-12s | %-12s | %-19s | %s" "$cname" "$ip" "$rx_h" "$tx_h" "$hs_str" "$status")")
        fi
    done < <(echo "$awg_dump" | tail -n +2)

    if [[ "$JSON_OUTPUT" -eq 1 ]]; then
        _jarr=$(IFS=","; echo "[${json_entries[*]}]")
        json_out "$_jarr"
    else
        log "Client traffic statistics:"
        echo ""
        printf "%-15s | %-15s | %-12s | %-12s | %-19s | %s\n" "Name" "IP" "Received" "Sent" "Last handshake" "Status"
        printf -- "-%.0s" {1..95}
        echo
        for row in "${table_rows[@]}"; do
            echo "$row"
        done
        echo ""
        log "Total: Received $(format_bytes "$total_rx"), Sent $(format_bytes "$total_tx")"
    fi
}

# ==============================================================================
# Help
# ==============================================================================

# Terminal window size as "rows cols"; empty without a terminal (output to a
# file, cron). A function of its own so tests can supply the size.
_qr_term_size() {
    # Braces: a 2> to the right of < does not silence the failure to open /dev/tty.
    { stty size </dev/tty; } 2>/dev/null || true
}

# qr <name> [--vpn] (#375): the client's config QR code (or the vpn:// link)
# straight into the terminal, with no picture to copy off the server. The code
# itself is printed directly, not through the logger. Its width in characters
# equals the module count, its height is half that (ansiutf8 draws two module
# rows per terminal line); a code that does not fit in the window cannot be
# read by a phone, so the command warns about it but prints it anyway. qrencode flags as
# for the PNG: -8 only for vpn://.
show_client_qr() {
    # Under bash -x the trace would carry the whole QR, that is the client's private key.
    case $- in *x*) _awg_xtrace_guard show_client_qr "$@"; return ;; esac
    local name="$1" vpn="${2:-0}" file what qr ascii modules need_rows size rows cols
    local -a flags=()
    if [[ "${JSON_OUTPUT:-0}" -eq 1 ]]; then
        _JSON_ERR="qr prints the QR code to the terminal, --json is not supported"
        log_error "$_JSON_ERR."
        return 1
    fi
    if [[ -z "$name" ]]; then
        _JSON_ERR="no client name given"
        log_error "No client name given: sudo bash $0 qr <name> [--vpn]"
        return 1
    fi
    validate_client_name "$name" || { _JSON_ERR="invalid client name"; return 1; }
    if ! grep -qxF "#_Name = ${name}" "$SERVER_CONF_FILE"; then
        _JSON_ERR="client not found"
        log_error "Client '$name' not found."
        return 1
    fi
    if [[ "$vpn" -eq 1 ]]; then
        file="$(awg_client_files_dir "$name")/${name}.vpnuri"; flags=(-8); what="vpn:// link (Amnezia VPN app)"
    else
        file="$(awg_client_files_dir "$name")/${name}.conf"; what="config (AmneziaWG app)"
    fi
    if [[ ! -s "$file" ]]; then
        _JSON_ERR="client file missing"
        log_error "No file $file. Rebuild the client's files: sudo bash $0 regen $name"
        return 1
    fi
    if ! command -v qrencode >/dev/null 2>&1; then
        _JSON_ERR="qrencode is not installed"
        log_error "qrencode is not installed: sudo apt install qrencode"
        return 1
    fi
    # Build the whole code first: on a failure nothing half printed reaches the screen.
    if ! qr=$(qrencode -t ansiutf8 "${flags[@]}" -r "$file"); then
        _JSON_ERR="qrencode could not build the QR code"
        log_error "qrencode could not build the QR code from $file."
        return 1
    fi
    # The module count from the ASCII form (two characters per module, locale-independent).
    if ascii=$(qrencode -t ASCII "${flags[@]}" -r "$file" 2>/dev/null); then
        ascii="${ascii%%$'\n'*}"
        modules=$(( ${#ascii} / 2 ))
        need_rows=$(( (modules + 1) / 2 ))
        size=$(_qr_term_size)
        if [[ "$size" =~ ^([0-9]+)\ ([0-9]+)$ ]]; then
            rows="${BASH_REMATCH[1]}"; cols="${BASH_REMATCH[2]}"
            # Hosting consoles (VNC, serial) answer "0 0": the size is unknown.
            if (( rows > 0 && cols > 0 )) && (( modules > cols || need_rows > rows )); then
                log_warn "The QR code takes ${modules} characters in width and ${need_rows} lines, while the terminal window is ${cols} by ${rows}. Enlarge the window or make the font smaller: a phone cannot read a code it does not see whole."
            fi
        fi
    fi
    log_warn "The QR code holds the client's private key. Show it when nobody can see the screen, and clear the terminal with the clear command after scanning."
    log "QR code of the ${what} for client '${name}':"
    printf '%s\n' "$qr"
    return 0
}

# Shared by manage port and manage exit-ip: both change the live awg0.conf and
# the init in one transaction under .awg_config.lock (add, remove and regen take
# it too): backups, the edit and the rollback run under one lock, backups have
# unique names. The rollback checks each of its steps; a backup is removed only
# once its file is restored, otherwise its path is printed.
_txn_lock() {
    exec {_TXN_FD}>"${AWG_DIR}/.awg_config.lock" || { log_error "Cannot open ${AWG_DIR}/.awg_config.lock."; return 1; }
    if ! flock -w 10 "$_TXN_FD"; then
        exec {_TXN_FD}>&-
        _TXN_FD=""
        log_error "The config is busy with another command (.awg_config.lock), try again later. Nothing was changed."
        return 1
    fi
}
_txn_unlock() {
    [[ -n "${_TXN_FD:-}" ]] && exec {_TXN_FD}>&-
    _TXN_FD=""
}
# _txn_backup: backups of awg0.conf and the init (if any) in _TXN_BAK_CONF/_TXN_BAK_INIT.
_txn_backup() {
    _TXN_BAK_CONF=""; _TXN_BAK_INIT=""
    _TXN_BAK_CONF=$(mktemp "${SERVER_CONF_FILE}.bak.XXXXXX") && cp -p "$SERVER_CONF_FILE" "$_TXN_BAK_CONF" \
        || { rm -f "$_TXN_BAK_CONF"; _TXN_BAK_CONF=""; log_error "Could not back up $SERVER_CONF_FILE. Nothing was changed."; return 1; }
    if [[ -f "$CONFIG_FILE" ]]; then
        _TXN_BAK_INIT=$(mktemp "${CONFIG_FILE}.bak.XXXXXX") && cp -p "$CONFIG_FILE" "$_TXN_BAK_INIT" \
            || { rm -f "$_TXN_BAK_CONF" "$_TXN_BAK_INIT"; _TXN_BAK_CONF=""; _TXN_BAK_INIT=""; log_error "Could not back up $CONFIG_FILE. Nothing was changed."; return 1; }
    fi
}
_txn_drop_backups() { rm -f "${_TXN_BAK_CONF:-}" "${_TXN_BAK_INIT:-}"; _TXN_BAK_CONF=""; _TXN_BAK_INIT=""; }
# _txn_restore: the files from the backups. Code 0 - both files restored.
_txn_restore() {
    local ok=0
    if cp -p "$_TXN_BAK_CONF" "$SERVER_CONF_FILE"; then rm -f "$_TXN_BAK_CONF"
    else ok=1; log_error "$SERVER_CONF_FILE was not restored, the previous file: $_TXN_BAK_CONF"; fi
    if [[ -n "$_TXN_BAK_INIT" ]]; then
        if cp -p "$_TXN_BAK_INIT" "$CONFIG_FILE"; then rm -f "$_TXN_BAK_INIT"
        else ok=1; log_error "$CONFIG_FILE was not restored, the previous file: $_TXN_BAK_INIT"; fi
    fi
    return "$ok"
}
# _txn_write_file <file> <filter...>: the file through the filter into a temp next to it, chmod 600, mv.
_txn_write_file() {
    local f="$1" tmp; shift
    tmp=$(mktemp "${f}.new.XXXXXX") || return 1
    if "$@" < "$f" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$f"; then return 0; fi
    rm -f "$tmp"
    return 1
}
# _txn_set_init_key <KEY> <value>: export KEY=value in the init (replaced or appended).
_txn_set_init_key() {
    local key="$1" val="$2"
    [[ -f "$CONFIG_FILE" ]] || return 0
    _txn_write_file "$CONFIG_FILE" awk -v k="$key" -v v="$val" '
        { sub(/\r$/, "") }
        $0 ~ "^(export[ \t]+)?" k "=" { if (!done) print "export " k "=" v; done = 1; next }
        { print }
        END { if (!done) print "export " k "=" v }'
}

# manage port <N>: change the UDP port of a running server in one command.
# The new port goes into ListenPort of the live awg0.conf and AWG_PORT of the
# init (different commands read them: clients, vpn://, check and diagnose read
# awg0.conf, a reinstall reads the init, --uninstall reads both). If ufw is
# installed, the new port is opened BEFORE the restart and the old one closed
# AFTER it, even with UFW off: otherwise turning UFW on later would close the
# VPN. Then every client is regenerated: the port is part of the Endpoint in each
# config. A failed restart puts both files back, brings the server up on the old
# port and removes the new port's rule if this command added it.

# _port_read_listen: the ListenPort value of awg0.conf the way awg applies it: the
# key in any case, with several lines the last one, without spaces and without a
# comment after '#'. A non-zero status - no ListenPort line or no file; an empty
# value with status 0 - the line is there but empty. Everything after the first
# '=' stays in the value: '51820=x' is not a port.
_port_read_listen() {
    awk '{ l = $0; sub(/\r$/, "", l); k = l
           if (!sub(/=.*/, "", k)) next
           gsub(/[[:space:]]/, "", k)
           if (tolower(k) != "listenport") next
           v = l; sub(/^[^=]*=/, "", v); sub(/#.*/, "", v); gsub(/[[:space:]]/, "", v)
           last = v; f = 1 }
         END { if (f) print last; exit !f }' "$SERVER_CONF_FILE" 2>/dev/null
}
# _port_init_raw: AWG_PORT of the init as written, empty - no key or no file. The
# init is read afresh with AWG_PORT taken out of the environment: otherwise a
# value from root's environment would pass for the init port.
_port_init_raw() {
    (unset AWG_PORT; safe_load_config "$CONFIG_FILE" >/dev/null 2>&1; printf '%s' "${AWG_PORT:-}")
}
# _server_port_resolve: the server port for check and diagnose. The source is
# ListenPort of the live awg0.conf: the server listens on it and the clients get
# it. AWG_PORT from the init is used only when there is no ListenPort line (the
# config is not created yet or the line was removed). Both commands used to take
# the init, and after a port change made by editing awg0.conf check confirmed the
# UFW rule of the old port. A broken ListenPort is not replaced by the init port:
# the config itself is faulty, and that has to be shown.
# Sets:
#   _SRV_PORT          a number, or 0 when the port is not determined;
#   _SRV_PORT_RAW      the value as written (for the failure text);
#   _SRV_PORT_FILE     the file the port came from;
#   _SRV_PORT_BAD      1 - a value is written but it is not a port;
#   _SRV_PORT_NOLINE   1 - awg0.conf exists but has no ListenPort line;
#   _SRV_PORT_ZERO     1 - ListenPort = 0: awg takes a random port, as with no line;
#   _SRV_PORT_INIT     the init port (0 - none or invalid), _SRV_PORT_INIT_RAW - as written;
#   _SRV_PORT_MISMATCH 1 - the init exists and disagrees with ListenPort.
_server_port_resolve() {
    local _live=""
    _SRV_PORT_INIT_RAW=$(_port_init_raw)
    _SRV_PORT_INIT=$(_sanitize_port "$_SRV_PORT_INIT_RAW")
    _SRV_PORT_NOLINE=0 _SRV_PORT_ZERO=0
    if _live=$(_port_read_listen) && ! _port_is_random "$_live"; then
        _SRV_PORT_RAW="$_live"; _SRV_PORT_FILE="$SERVER_CONF_FILE"
    elif _port_is_random "$_live"; then
        # ListenPort = 0: there is no fixed port, nothing to check. The init port
        # does not fit here: the server listens on another one, and a check by the
        # init would lie.
        _SRV_PORT_ZERO=1; _SRV_PORT_RAW=""; _SRV_PORT_FILE=""
    elif [[ -e "$SERVER_CONF_FILE" && ! ( -f "$SERVER_CONF_FILE" && -r "$SERVER_CONF_FILE" ) ]]; then
        # awg0.conf is there but cannot be read: a fault, not a reason to take the init.
        _SRV_PORT_RAW=""; _SRV_PORT_FILE="$SERVER_CONF_FILE"
    else
        [[ -e "$SERVER_CONF_FILE" ]] && _SRV_PORT_NOLINE=1
        _SRV_PORT_RAW="$_SRV_PORT_INIT_RAW"; _SRV_PORT_FILE="$CONFIG_FILE"
    fi
    _SRV_PORT=$(_sanitize_port "$_SRV_PORT_RAW")
    _SRV_PORT_BAD=0
    # An empty ListenPort line is a fault too: awg setconf does not accept an empty
    # port, and the interface does not come up.
    if (( _SRV_PORT == 0 )) && [[ -n "$_SRV_PORT_RAW" || "$_SRV_PORT_FILE" == "$SERVER_CONF_FILE" ]]; then
        _SRV_PORT_BAD=1
    fi
    _SRV_PORT_MISMATCH=0
    if [[ "$_SRV_PORT_FILE" == "$SERVER_CONF_FILE" && -f "$CONFIG_FILE" ]] && (( _SRV_PORT > 0 && _SRV_PORT_INIT != _SRV_PORT )); then
        _SRV_PORT_MISMATCH=1
    fi
}
# _port_is_random <value>: 0 (and '00'...) in ListenPort is a valid setting, awg
# takes a random port, as with no line. Not a corrupt config.
_port_is_random() {
    [[ "$1" =~ ^0+$ ]]
}
# _port_shown <value>: cut to 32 characters, control characters replaced with
# '?': the string in a config is arbitrary and may carry a newline or an ESC.
_port_shown() {
    local v="${1:0:32}"
    printf '%s' "${v//[^[:print:]]/?}"
}
# _server_port_drift_text: empty when the port adds up; otherwise a warning line
# for check and diagnose. A reinstall (with --force or with the service stopped)
# takes the port from the init, so an init left behind would give the server its
# old port back.
_server_port_drift_text() {
    if (( _SRV_PORT_NOLINE || _SRV_PORT_ZERO )); then
        if (( _SRV_PORT_ZERO )); then
            printf '%s has ListenPort = 0: the server listens on a random port that changes on every start, the port and its UFW rule are not checked. Fix the port: sudo bash %s port <port>' "$SERVER_CONF_FILE" "$0"
            return 0
        else
            printf '%s has no ListenPort line: the server listens on a random port that changes on every start.' "$SERVER_CONF_FILE"
        fi
        (( _SRV_PORT > 0 )) && printf ' The check uses the port from %s.' "$CONFIG_FILE"
        return 0
    fi
    (( _SRV_PORT_MISMATCH )) || return 0
    if (( _SRV_PORT_INIT > 0 )); then
        printf 'The port in %s (%s) does not match ListenPort in %s (%s), the check uses %s. A reinstall without --port would bring port %s back. Write %s into the init: sudo bash %s port %s' \
            "$CONFIG_FILE" "$_SRV_PORT_INIT" "$SERVER_CONF_FILE" "$_SRV_PORT" "$_SRV_PORT" "$_SRV_PORT_INIT" "$_SRV_PORT" "$0" "$_SRV_PORT"
    elif [[ -n "$_SRV_PORT_INIT_RAW" ]]; then
        printf "The port in %s is invalid ('%s'), the check uses ListenPort %s. Write %s into the init: sudo bash %s port %s" \
            "$CONFIG_FILE" "$(_port_shown "$_SRV_PORT_INIT_RAW")" "$_SRV_PORT" "$_SRV_PORT" "$0" "$_SRV_PORT"
    else
        printf '%s has no AWG_PORT, the check uses ListenPort %s. A reinstall without --port would choose a port by itself. Write %s into the init: sudo bash %s port %s' \
            "$CONFIG_FILE" "$_SRV_PORT" "$_SRV_PORT" "$0" "$_SRV_PORT"
    fi
}
_port_listening() {
    # grep without -q reads the whole output: otherwise under pipefail the writer gets SIGPIPE and a match counts as none.
    ss -Hlun 2>/dev/null | awk '{n=split($4,a,":"); print a[n]}' | grep -xF -- "$1" >/dev/null
}
_port_ufw_has() {
    # ufw show added lists the rules also while UFW is off; status shows them only when on.
    LC_ALL=C ufw show added 2>/dev/null | grep -E "^ufw allow ${1}/udp([[:space:]]|$)" >/dev/null \
        || LC_ALL=C ufw status 2>/dev/null | grep -E "^${1}/udp[[:space:]]+ALLOW" >/dev/null
}
# _port_init_lags <port>: status 0 - the init exists and its AWG_PORT is
# different, invalid or missing.
_port_init_lags() {
    [[ -f "$CONFIG_FILE" ]] || return 1
    [[ "$(_sanitize_port "$(_port_init_raw)")" != "$1" ]]
}
# _port_sync_init <port>: ListenPort already equals the port, the init lags
# behind. Only AWG_PORT in the init is written, under the same lock: the server,
# UFW and the clients are not touched. The clients are not regenerated here:
# after a manual port change they may already have been handed out.
_port_sync_init() {
    local new="$1" cur
    _txn_lock || { _JSON_ERR="config locked"; return 1; }
    cur=$(_port_read_listen)
    if [[ "$(_sanitize_port "$cur")" != "$new" ]]; then
        _txn_unlock
        _JSON_ERR="ListenPort changed meanwhile"
        log_error "While the command waited for the lock, ListenPort in $SERVER_CONF_FILE changed to '$(_port_shown "$cur")'. Nothing changed, run the command again."
        return 1
    fi
    if ! _port_init_lags "$new"; then
        _txn_unlock
        log "The server already listens on ${new}/udp, nothing to change."
        json_out "{\"command\":\"port\",\"ok\":true,\"old\":$new,\"new\":$new,\"changed\":false}"
        return 0
    fi
    if ! _txn_set_init_key AWG_PORT "$new"; then
        _txn_unlock
        _JSON_ERR="init write failed"
        log_error "Could not write AWG_PORT=${new} into $CONFIG_FILE. Nothing changed."
        return 1
    fi
    _txn_unlock
    log "ListenPort in $SERVER_CONF_FILE is already ${new}, now AWG_PORT in $CONFIG_FILE is ${new} too. The server, UFW and the clients are not touched."
    log "If clients were given configs with the old port, regenerate them: sudo bash $0 regen"
    json_out "{\"command\":\"port\",\"ok\":true,\"old\":$new,\"new\":$new,\"changed\":false,\"init_synced\":true}"
    return 0
}
change_server_port() {
    local new="$1" old old_raw have_ufw=0 added_rule=0 cname ok=0 fail=0 rb
    if ! [[ "$new" =~ ^[1-9][0-9]{0,4}$ ]] || (( new > 65535 )); then
        _JSON_ERR="invalid port"
        log_error "Invalid port '${new}': a number from 1 to 65535 without leading zeros is needed."
        return 1
    fi
    # The value is brought to a number: '039743' is the same port 39743, and a
    # string comparison would send the command with the current port into a full
    # port change. ListenPort = 0 (a random port) gives old=0: moving from it to
    # a fixed port is allowed.
    old_raw=$(_port_read_listen); old=$(_sanitize_port "$old_raw")
    if (( old == 0 )) && ! _port_is_random "$old_raw"; then
        _JSON_ERR="no ListenPort in server config"
        log_error "No valid ListenPort in $SERVER_CONF_FILE."
        return 1
    fi
    if [[ "$new" == "$old" ]]; then
        # The port was changed by editing awg0.conf and the init kept the old one:
        # the command with the current port fixes exactly that (check and diagnose
        # name it).
        _port_init_lags "$new" && { _port_sync_init "$new"; return; }
        log "The server already listens on ${new}/udp, nothing to change."
        json_out "{\"command\":\"port\",\"ok\":true,\"old\":$old,\"new\":$new,\"changed\":false}"
        return 0
    fi
    if _port_listening "$new"; then
        _JSON_ERR="port busy"
        log_error "Port ${new}/udp is already used by another program."
        return 1
    fi
    log_warn "The server port changes from ${old} to ${new}: connected clients drop, every client gets a new config and QR (regenerated automatically), and they have to be handed out again. A port forward on a router and the host's firewall, if any, have to be changed by hand."
    confirm_action "change the port" "of the server from ${old} to ${new}" || return 1
    _txn_lock || { _JSON_ERR="config locked"; return 1; }
    # Another command may have changed the port while this one waited for the lock:
    # the old port is read again under it, or the rule of the wrong port would be closed.
    old_raw=$(_port_read_listen); old=$(_sanitize_port "$old_raw")
    if (( old == 0 )) && ! _port_is_random "$old_raw"; then
        _txn_unlock
        _JSON_ERR="no ListenPort in server config"
        log_error "No valid ListenPort in $SERVER_CONF_FILE."
        return 1
    fi
    if [[ "$new" == "$old" ]]; then
        _txn_unlock
        log "The server already listens on ${new}/udp, nothing to change."
        json_out "{\"command\":\"port\",\"ok\":true,\"old\":$old,\"new\":$new,\"changed\":false}"
        return 0
    fi
    _txn_backup || { _txn_unlock; _JSON_ERR="backup failed"; return 1; }
    _txn_trap_on _port_txn_on_signal
    if command -v ufw >/dev/null 2>&1; then
        have_ufw=1
        _port_ufw_has "$new" || added_rule=1
        if ! ufw allow "${new}/udp" comment "AmneziaWG VPN" >/dev/null; then
            _txn_trap_off
            _txn_drop_backups; _txn_unlock
            _JSON_ERR="ufw allow failed"
            log_error "UFW did not open ${new}/udp, the port is unchanged."
            return 1
        fi
    fi
    # The key in any case (I), the way awg and _port_read_listen read it. The port
    # is read back after the write: a line the reader sees but sed does not match
    # (say 'Listen Port = N') would otherwise stay on the old port silently.
    if ! _txn_write_file "$SERVER_CONF_FILE" sed -E "s/^([[:space:]]*ListenPort[[:space:]]*=[[:space:]]*)[0-9]+/\1${new}/I" \
        || [[ "$(_sanitize_port "$(_port_read_listen)")" != "$new" ]] \
        || ! _txn_set_init_key AWG_PORT "$new" || ! systemctl restart awg-quick@awg0; then
        log_error "Could not switch to ${new}/udp, putting ${old}/udp back."
        rb=0
        _txn_restore || rb=1
        systemctl restart awg-quick@awg0 || { rb=1; log_error "The server did not come up on the old port either: systemctl status awg-quick@awg0"; }
        if (( added_rule )); then
            ufw delete allow "${new}/udp" >/dev/null 2>&1 || { rb=1; log_warn "UFW did not remove the new port rule: sudo ufw delete allow ${new}/udp"; }
        fi
        _txn_unlock
        if (( rb == 0 )); then _JSON_ERR="restart on the new port failed, rolled back"
        else _JSON_ERR="restart on the new port failed, rollback incomplete"; fi
        _txn_trap_off
        return 1
    fi
    _txn_trap_off
    _txn_drop_backups; _txn_unlock
    awg_record_device_params
    # A random port (old=0) has no UFW rule, nothing to remove.
    if (( have_ufw && old > 0 )); then
        ufw delete allow "${old}/udp" >/dev/null 2>&1 || log_warn "UFW did not remove the old port rule: sudo ufw delete allow ${old}/udp"
    fi
    log "Server port changed: ${old} -> ${new}/udp. Regenerating clients..."
    while IFS= read -r cname; do
        [[ -z "$cname" ]] && continue
        if regenerate_client "$cname"; then ok=$((ok + 1)); else fail=$((fail + 1)); log_warn "Client '$cname' was not regenerated: sudo bash $0 regen $cname"; fi
    done < <(grep '^#_Name = ' "$SERVER_CONF_FILE" | sed 's/^#_Name = //; s/[[:space:]\r]*$//')
    log "Clients regenerated: $ok, failed: $fail. Hand the new configs or QR codes from $AWG_DIR to the clients."
    (( fail == 0 )) || _JSON_ERR="port changed, some clients were not regenerated"
    json_out "{\"command\":\"port\",\"ok\":$([[ $fail -eq 0 ]] && echo true || echo false),\"old\":$old,\"new\":$new,\"changed\":true,\"regenerated\":$ok,\"failed\":$fail}"
    (( fail == 0 ))
}

# _txn_restore_present: each transaction copy that still exists goes back on its
# own: the rollback may have put one of them back already. For the signal handlers.
_txn_restore_present() {
    if [[ -n "${_TXN_BAK_CONF:-}" && -f "$_TXN_BAK_CONF" ]]; then
        cp -p "$_TXN_BAK_CONF" "$SERVER_CONF_FILE" && rm -f "$_TXN_BAK_CONF"
    fi
    if [[ -n "${_TXN_BAK_INIT:-}" && -f "$_TXN_BAK_INIT" ]]; then
        cp -p "$_TXN_BAK_INIT" "$CONFIG_FILE" && rm -f "$_TXN_BAK_INIT"
    fi
}
# _txn_trap_on <handler>: an INT/TERM handler for the transaction; _txn_trap_off: the global one.
# SC2064: the handler name is expanded right away, on purpose.
# shellcheck disable=SC2064
_txn_trap_on()  { trap "$1 130" INT; trap "$1 143" TERM; }
_txn_trap_off() { trap '_manage_on_signal 130' INT; trap '_manage_on_signal 143' TERM; }

# A signal in the middle of a port change: the files come back from the copies, the
# service restarts on the old port, and the new port's UFW rule is removed only if
# this command added it. new and added_rule come from change_server_port.
_port_txn_on_signal() {
    # A second INT/TERM does not cut the restore short.
    trap '' INT TERM
    _txn_restore_present
    systemctl restart awg-quick@awg0 || log_error "The server did not come up on the old port either: systemctl status awg-quick@awg0"
    if (( ${added_rule:-0} )); then
        ufw delete allow "${new}/udp" >/dev/null 2>&1 || log_warn "UFW did not delete the new port's rule: sudo ufw delete allow ${new}/udp"
    fi
    _txn_unlock
    log_error "The port command was interrupted: the old port is back."
    _manage_on_signal "$1"
}
# A signal while exit-ip holds the service down: the files come back from the
# copies, the new address's SNAT rule is removed and the service comes up on the
# previous config, instead of leaving the VPN down. want, subnet and nic come
# from change_exit_ip.
_exit_txn_on_signal() {
    # A second INT/TERM does not cut the restore short between the stop and the start.
    trap '' INT TERM
    local _n=0
    # The signal may come when the service is already up, or still coming up
    # (activating), on the new config: stop it first, while the new file is on disk
    # (its PostDown removes its rule), then the files. A stop of a stopped service does nothing.
    systemctl stop awg-quick@awg0
    _txn_restore_present

    if [[ "${want:-off}" != off && -n "${subnet:-}" && -n "${nic:-}" ]]; then
        while (( ++_n <= 16 )) && iptables -t nat -C POSTROUTING -s "$subnet" -o "$nic" -j SNAT --to-source "$want" 2>/dev/null; do
            iptables -t nat -D POSTROUTING -s "$subnet" -o "$nic" -j SNAT --to-source "$want" 2>/dev/null || break
        done
    fi
    systemctl start awg-quick@awg0 || log_error "The service did not start: systemctl status awg-quick@awg0"
    _txn_unlock
    log_error "The exit-ip command was interrupted: the previous settings are back."
    _manage_on_signal "$1"
}

# manage exit-ip <IPv4|off>: the address client traffic leaves to the internet
# from (I#384). It changes the command's own SNAT rule (the client subnet and the external
# interface from awg0.conf) in PostUp/PostDown of the live awg0.conf and
# AWG_EXIT_IP in the init; clients are not touched: they still connect to the
# same entry address. Order: the service stops BEFORE the file is edited
# (PostDown removes the old rule), a leftover of the rule is removed explicitly,
# old client connections are flushed from conntrack, then the file is edited and
# the service starts. If it does not start, the new rule is removed, the files go
# back and the service starts on the previous ones.
_exit_ifaddrs() {
    # IPv4 addresses on interfaces, except awg*/wg* tunnels and loopback.
    ip -4 -o addr show 2>/dev/null | awk '$2 !~ /^(awg|wg|lo)/ {for(i=1;i<NF;i++) if($i=="inet"){split($(i+1),a,"/"); print a[1]}}'
}
_exit_rule() { printf 'iptables -t nat -%s POSTROUTING -s %s -o %s -j SNAT --to-source %s' "$1" "$2" "$3" "$4"; }
# The exit address of the manage exit-ip rule: SNAT for its own subnet and its
# own interface, the same match change_exit_ip uses. Other SNAT rules in PostUp
# do not count, even when they come first. No rule - an empty string.
_exit_ip_current() {
    local nic subnet
    nic=$(grep -E '^PostUp[[:space:]]*=' "$SERVER_CONF_FILE" 2>/dev/null | tr -d '\r' | grep -oE 'iptables -t nat -A POSTROUTING -o [A-Za-z0-9._-]+ -j MASQUERADE' | head -1 | awk '{print $7}')
    subnet=$(awk -F= '/^[[:space:]]*Address[[:space:]]*=/{gsub(/[[:space:]\r]/,"",$2); split($2,a,","); print a[1]; exit}' "$SERVER_CONF_FILE" 2>/dev/null)
    [[ -n "$nic" && "$subnet" =~ ^[0-9.]+/[0-9]+$ ]] || return 0
    grep -E '^PostUp[[:space:]]*=' "$SERVER_CONF_FILE" 2>/dev/null | tr -d '\r' | grep -oE -- "-s ${subnet//./[.]} -o ${nic//./[.]} -j SNAT --to-source [0-9.]+" | head -1 | awk '{print $NF}'
}
_exit_prefix_mask() {
    local p="$1" m=0 i
    for (( i = 0; i < 32; i++ )); do (( i < p )) && m=$(( m | (1 << (31 - i)) )); done
    printf '%d.%d.%d.%d' $(( (m >> 24) & 255 )) $(( (m >> 16) & 255 )) $(( (m >> 8) & 255 )) $(( m & 255 ))
}
change_exit_ip() {
    local want="$1" cur nic subnet v6 rb rc=0 snat_re
    if [[ "$want" != off ]]; then
        if ! _valid_ipv4 "$want"; then
            _JSON_ERR="invalid exit address"
            log_error "Invalid exit address '${want}': an IPv4 address or off is needed."
            return 1
        fi
        if ! _exit_ifaddrs | grep -qxF -- "$want"; then
            _JSON_ERR="exit address not on an interface"
            log_error "Address $want is not on an external interface of the server (tunnels and loopback do not count). Configure it permanently (in netplan, for example) and try again."
            return 1
        fi
        local endpoint
        endpoint=$(AWG_ENDPOINT=""; safe_load_config "$CONFIG_FILE" >/dev/null 2>&1; printf '%s' "${AWG_ENDPOINT:-}")
        if [[ -n "$endpoint" && "$endpoint" == "$want" ]]; then
            _JSON_ERR="exit address equals entry address"
            log_error "$want is the entry address (AWG_ENDPOINT) clients connect to. The exit address has to be a different one."
            return 1
        fi
        # AWG_ENDPOINT can be a name: the addresses it resolves to are compared
        # (review of PR #389). Does not resolve: not a refusal, but not silent. 127.x
        # does not count: getent reads /etc/hosts too, and cloud-init puts 127.0.1.1
        # there for the server's own name.
        if [[ -n "$endpoint" && ! "$endpoint" =~ ^[0-9.]+$ && "$endpoint" != *:* ]]; then
            local rr
            if rr=$(timeout 10 getent ahostsv4 "$endpoint" 2>/dev/null | awk '$1 !~ /^127\./ {print $1}' | sort -u) && [[ -n "$rr" ]]; then
                if grep -qxF -- "$want" <<<"$rr"; then
                    _JSON_ERR="exit address equals entry address"
                    log_error "$want is an address the entry name $endpoint (AWG_ENDPOINT) resolves to, and clients connect to it. The exit address has to be a different one."
                    return 1
                fi
            else
                log_warn "The entry name $endpoint does not resolve to an IPv4 address (127.x from /etc/hosts does not count): could not check that it does not point to the exit address $want. The clients must connect to another address."
            fi
        fi
        # Without AWG_ENDPOINT clients connect to the main address (the default route's source).
        if [[ -z "$endpoint" ]]; then
            local src
            src=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}' | head -n 1)
            if [[ -n "$src" && "$src" == "$want" ]]; then
                _JSON_ERR="exit address equals entry address"
                log_error "$want is the main address of the server: without AWG_ENDPOINT clients connect to it. The exit address has to be a different one."
                return 1
            fi
        fi
    fi
    v6=$(ALLOW_IPV6_TUNNEL=""; safe_load_config "$CONFIG_FILE" >/dev/null 2>&1; printf '%s' "${ALLOW_IPV6_TUNNEL:-0}")
    if grep -E '^[[:space:]]*Address[[:space:]]*=' "$SERVER_CONF_FILE" | grep -q ':'; then v6=1; fi
    if [[ "$want" != off && "$v6" == "1" ]]; then
        _JSON_ERR="exit address with IPv6 tunnel"
        log_error "An exit address does not combine with the IPv6 tunnel for clients: SNAT changes IPv4 only, client IPv6 would bypass the exit address."
        return 1
    fi
    nic=$(grep -E '^PostUp[[:space:]]*=' "$SERVER_CONF_FILE" | tr -d '\r' | grep -oE 'iptables -t nat -A POSTROUTING -o [A-Za-z0-9._-]+ -j MASQUERADE' | head -1 | awk '{print $7}')
    subnet=$(awk -F= '/^[[:space:]]*Address[[:space:]]*=/{gsub(/[[:space:]\r]/,"",$2); split($2,a,","); print a[1]; exit}' "$SERVER_CONF_FILE")
    if [[ -z "$nic" || ! "$subnet" =~ ^[0-9.]+/[0-9]+$ ]]; then
        _JSON_ERR="cannot read nic or subnet from server config"
        log_error "No MASQUERADE in PostUp or no IPv4 in Address found in $SERVER_CONF_FILE: nothing to attach the exit rule to."
        return 1
    fi
    # The command's rule is only the one for its subnet and interface: other SNAT rules in
    # PostUp (other subnets) are left alone.
    snat_re="; iptables -t nat -[ID] POSTROUTING -s ${subnet//./[.]} -o ${nic//./[.]} -j SNAT --to-source [0-9.]+"
    cur=$(grep -E '^PostUp[[:space:]]*=' "$SERVER_CONF_FILE" | tr -d '\r' | grep -oE -- "-s ${subnet//./[.]} -o ${nic//./[.]} -j SNAT --to-source [0-9.]+" | head -1 | awk '{print $NF}')
    if [[ "$want" == "${cur:-off}" ]]; then
        log "The exit address is already ${want}, nothing to change."
        json_out "{\"command\":\"exit-ip\",\"ok\":true,\"exit_ip\":\"${cur}\",\"changed\":false}"
        return 0
    fi
    log_warn "The service restarts, connected clients lose the connection for a few seconds. Client configs do not change."
    confirm_action "change the exit address" "to ${want}" || return 1
    _txn_lock || { _JSON_ERR="config locked"; return 1; }
    _txn_backup || { _txn_unlock; _JSON_ERR="backup failed"; return 1; }
    _txn_trap_on _exit_txn_on_signal
    if ! systemctl stop awg-quick@awg0; then
        # The stop may have failed half way through the teardown: the previous config
        # is started again (start does nothing on a running service).
        systemctl start awg-quick@awg0 || log_error "The service did not start: systemctl status awg-quick@awg0"
        _txn_trap_off
        _txn_drop_backups; _txn_unlock
        _JSON_ERR="service stop failed"
        log_error "The service did not stop: the exit address is unchanged. Check: systemctl status awg-quick@awg0"
        return 1
    fi
    # PostDown may have stopped before that rule: the old SNAT would then stay
    # above the MASQUERADE, and traffic would keep leaving from the old address.
    local _drain=0
    while [[ -n "$cur" ]] && iptables -t nat -C POSTROUTING -s "$subnet" -o "$nic" -j SNAT --to-source "$cur" 2>/dev/null; do
        # 16 passes cover any real leftover; a rule still there after them counts as not removed.
        if (( ++_drain > 16 )) || ! iptables -t nat -D POSTROUTING -s "$subnet" -o "$nic" -j SNAT --to-source "$cur"; then
            systemctl start awg-quick@awg0 || log_error "The service did not start: systemctl status awg-quick@awg0"
            _txn_trap_off
            _txn_drop_backups; _txn_unlock
            _JSON_ERR="old exit rule could not be removed"
            log_error "Could not remove the previous SNAT rule to ${cur}: the exit address is unchanged."
            return 1
        fi
    done
    # Client connections already open keep the old address rewrite in conntrack.
    if command -v conntrack >/dev/null 2>&1; then
        conntrack -D -s "${subnet%/*}" --mask-src "$(_exit_prefix_mask "${subnet#*/}")" >/dev/null 2>&1 || true
    else
        log_warn "No conntrack tool: client connections already open keep the previous address until they reconnect (apt update && apt install conntrack)."
    fi
    _txn_write_file "$SERVER_CONF_FILE" awk -v re="$snat_re" -v up="$( [[ "$want" == off ]] || _exit_rule I "$subnet" "$nic" "$want")" \
        -v down="$( [[ "$want" == off ]] || _exit_rule D "$subnet" "$nic" "$want")" '
        { sub(/\r$/, "") }
        /^PostUp[ \t]*=/   { gsub(re, ""); if (up != "")   $0 = $0 "; " up }
        /^PostDown[ \t]*=/ { gsub(re, ""); if (down != "") $0 = $0 "; " down }
        { print }' || rc=1
    if (( rc == 0 )); then
        _txn_set_init_key AWG_EXIT_IP "'$([[ "$want" == off ]] || printf '%s' "$want")'" || rc=1
    fi
    if (( rc != 0 )) || ! systemctl start awg-quick@awg0; then
        log_error "Could not apply the exit address ${want}, putting the previous settings back."
        rb=0
        if [[ "$want" != off ]]; then
            _drain=0
            while iptables -t nat -C POSTROUTING -s "$subnet" -o "$nic" -j SNAT --to-source "$want" 2>/dev/null; do
                if (( ++_drain > 16 )) || ! iptables -t nat -D POSTROUTING -s "$subnet" -o "$nic" -j SNAT --to-source "$want"; then
                    rb=1
                    log_error "The SNAT rule to ${want} is still in iptables, remove it: iptables -t nat -D POSTROUTING -s ${subnet} -o ${nic} -j SNAT --to-source ${want}"
                    break
                fi
            done
        fi
        _txn_restore || rb=1
        systemctl start awg-quick@awg0 || { rb=1; log_error "The server did not come up on the previous settings either: systemctl status awg-quick@awg0"; }
        _txn_unlock
        if (( rb == 0 )); then _JSON_ERR="start with the new exit address failed, rolled back"
        else _JSON_ERR="start with the new exit address failed, rollback incomplete"; fi
        _txn_trap_off
        return 1
    fi
    _txn_trap_off
    _txn_drop_backups; _txn_unlock
    awg_record_device_params
    if [[ "$want" == off ]]; then
        log "Exit address removed: client traffic leaves from the same address they connect to."
    else
        log "Exit address: ${want}. To check from a client: curl -s ifconfig.me should return ${want}."
    fi
    json_out "{\"command\":\"exit-ip\",\"ok\":true,\"exit_ip\":\"$([[ $want == off ]] || printf '%s' "$want")\",\"changed\":true}"
}

# manage block-ru [status|on|off|update]: VPN clients cannot reach Russian IPv4
# addresses (D#418). manage writes the helper awg-block-ru.sh and the unit
# awg-block-ru tied to awg-quick@awg0 (PartOf + Requisite + WantedBy): after every
# start of awg0 the helper puts a REJECT rule on top of FORWARD, above the ACCEPT
# from PostUp. The unit does NOT call manage: exit-ip and port hold the config
# lock while they start awg-quick, and a start of awg-quick pulls this unit in,
# so a manage call from the unit would wait for that same lock. A start of the
# unit uses the cached list and goes to the network only when there is none or
# it is unusable. A fresh list is downloaded by the helper's update: on a reload
# of the unit (weekly cron) and directly from manage block-ru update.
_BR_UNIT=awg-block-ru.service
_BR_SET=awg_block_ru
_br_paths() {
    _BR_HELPER="$AWG_DIR/awg-block-ru.sh"
    _BR_UNIT_FILE="${AWG_SYSTEMD_DIR:-/etc/systemd/system}/$_BR_UNIT"
    _BR_CRON="${AWG_CRON_DIR:-/etc/cron.d}/awg-block-ru"
}
_br_rule() { printf '%s' "FORWARD -i awg0 -m set --match-set $_BR_SET dst -j REJECT --reject-with icmp-admin-prohibited"; }

# The helper text. _br_write_files fills in @@DIR@@ and @@VER@@.
_br_helper_text() {
    cat << 'HELPER'
#!/bin/bash
# Written by manage block-ru (amneziawg-installer); edits are lost at the next
# manage block-ru on. Own networks and addresses go to block-ru.extra next to it, one per line.
# apply - the cached list (downloaded only when there is none or it is unusable)
# and the rule on top of FORWARD; update - download a fresh list and apply it;
# prefetch - only download the list when there is none or it is unusable; stop - remove the rule.
# Codes: 0 - done; 1 - error; 3 - no fresh list from ipdeny or ipverse, the previous
# list or the release snapshot is in force (the output says which); 4 - the block
# is off (manage block-ru off), nothing done.
set -u -o pipefail
IF=awg0
DIR='@@DIR@@'
LIST="$DIR/block-ru.zone"
EXTRA="$DIR/block-ru.extra"
URLS="https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone https://raw.githubusercontent.com/ipverse/country-ip-blocks/master/country/ru/ipv4-aggregated.txt https://raw.githubusercontent.com/bivlked/amneziawg-installer/v@@VER@@/cascade/ru.zone"
SET=awg_block_ru
RULE=(FORWARD -i "$IF" -m set --match-set "$SET" dst -j REJECT --reject-with icmp-admin-prohibited)
# -w: on iptables-legacy a busy xtables lock would otherwise read as "no rule".
IPT=(iptables -w 10)
NET='^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$'
ONE='^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$'

exec 9> "$DIR/.block-ru.lock" || exit 1
if ! flock -w 120 9; then
    echo "ERROR: another run of awg-block-ru did not finish within 120 s." >&2
    exit 1
fi

# After manage block-ru off the helper is gone: a run that got the lock only
# after off puts nothing back.
if [ "${1:-}" != stop ] && [ ! -e "$DIR/awg-block-ru.sh" ]; then
    echo "The block is off (manage block-ru off), nothing to do." >&2
    exit 4
fi

# Networks one per line on input, as strict as ipset takes them: octets 0-255,
# prefix 8-32 (/0 or /1 would close almost the whole internet to clients; the
# shortest prefix in the real lists is /13). Code 1 - a bad one.
strict() { awk -F'[./]' 'NF != 5 || $1 > 255 || $2 > 255 || $3 > 255 || $4 > 255 || $5 < 8 || $5 > 32 { bad = 1 } END { exit bad }'; }

# At least 1000 networks, every non-empty line without # is an IPv4 network,
# and every network is fit for ipset: otherwise such a list would go to the
# cache and would never load after a reboot.
list_ok() {
    local n bad
    n=$(grep -cE "$NET" "$1")
    bad=$(grep -vE "$NET" "$1" | grep -cvE '^[[:space:]]*(#.*)?$')
    [ "$n" -ge 1000 ] && [ "$bad" -eq 0 ] && grep -E "$NET" "$1" | strict
}
cache_ok() { [ -s "$LIST" ] && list_ok "$LIST"; }
cache_snap() { case "$(head -n 1 "$LIST" 2> /dev/null)" in "# source: https://raw.githubusercontent.com/bivlked/amneziawg-installer/"*/cascade/ru.zone) return 0 ;; esac; return 1; }

# The downloaded list stays aside ($NEW) and becomes the cache (keep) only once
# ipset has taken it: a bad list does not overwrite a usable cache. A run cut off
# (unit timeout) removes its own file.
NEW="" SNAP=0
trap '[ -z "$NEW" ] || rm -f "$NEW"' EXIT
trap 'exit 1' TERM INT
fetch() {
    local url
    SNAP=0
    NEW=$(mktemp "$DIR/.block-ru.XXXXXX") || { NEW=""; return 1; }
    for url in $URLS; do
        if curl -fsS --max-time 30 -o "$NEW" "$url"; then
            sed -i 's/\r$//' "$NEW"
            if list_ok "$NEW"; then
                # Without the source line a cache from the snapshot would count
                # as live and hold out against newer snapshots: treat it as a failure.
                if ! sed -i "1i # source: $url" "$NEW"; then
                    echo "The list from $url could not be written to disk, skipping." >&2
                    continue
                fi
                echo "List of Russian networks taken from: $url"
                [ "$url" = "${URLS##* }" ] && SNAP=1
                return 0
            fi
            echo "The answer from $url does not look like a list of networks, skipping." >&2
        else
            echo "Download failed: $url" >&2
        fi
    done
    rm -f "$NEW"
    NEW=""
    return 1
}
keep() {
    if chmod 600 "$NEW" && mv -f "$NEW" "$LIST"; then
        NEW=""
        return 0
    fi
    echo "The list was not saved to $LIST, the previous one is used after a reboot." >&2
    return 1
}

extra_lines() {
    local line net
    [ -r "$EXTRA" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%%#*}
        line=${line//[[:space:]]/}
        [ -n "$line" ] || continue
        net=$line
        [[ "$net" == */* ]] || net="$net/32"
        if [[ "$line" =~ $ONE ]] && printf '%s\n' "$net" | strict; then
            printf '%s\n' "$line"
        else
            echo "Skipped a line in $EXTRA, it is not an IPv4 address or a network with a prefix from /8 to /32: $line" >&2
        fi
    done < "$EXTRA"
}

# The new set is built next to the old one and replaces it whole: while it
# loads, the old one is in force, and a failed load leaves the old one alone.
load() {
    local src="$1" tmpset="${SET}_new"
    ipset create "$SET" hash:net maxelem 262144 -exist || return 1
    ipset destroy "$tmpset" 2> /dev/null
    ipset create "$tmpset" hash:net maxelem 262144 || return 1
    if ! grep -E "$NET" "$src" | sed "s/^/add $tmpset /" | ipset restore -exist; then
        ipset destroy "$tmpset" 2> /dev/null
        return 1
    fi
    # Own networks one at a time: a line ipset refuses is skipped instead of
    # failing the whole load.
    extra_lines | while IFS= read -r net; do
        ipset add "$tmpset" "$net" -exist 2> /dev/null || echo "ipset refused a line from $EXTRA, skipping: $net" >&2
    done
    ipset swap "$tmpset" "$SET" && ipset destroy "$tmpset"
}

rule_off() {
    local n=0
    while "${IPT[@]}" -C "${RULE[@]}" 2> /dev/null; do
        if (( ++n > 16 )) || ! "${IPT[@]}" -D "${RULE[@]}"; then
            echo "ERROR: the $SET rule cannot be removed from FORWARD." >&2
            return 1
        fi
    done
}

# The rule has to be first: at start awg-quick puts an ACCEPT for everything
# that comes from the tunnel on top, and a block below it does nothing.
rule_on() {
    [ "$("${IPT[@]}" -S FORWARD 2> /dev/null | sed -n 2p)" = "-A ${RULE[*]}" ] && return 0
    rule_off || return 1
    "${IPT[@]}" -I "${RULE[@]}"
}

count() { ipset list "$SET" 2> /dev/null | awk -F': ' '/^Number of entries/ {print $2; exit}'; }

# A failure does not lift the block. On a restart of the unit ExecStop has
# already removed the rule, on update it is in place; either way, with a
# non-empty set in memory the rule stands on it, and the run still fails.
fail() {
    if [ "$(count)" -gt 0 ] 2> /dev/null && rule_on; then
        echo "ERROR: $1, the block holds on the previous set." >&2
    else
        echo "ERROR: $1, the block is NOT in force." >&2
    fi
    exit 1
}

rc=0 fetched=0 src="$LIST"
case "${1:-}" in
    apply)
        # The set is still in memory (awg0 restart): the rule goes up at once, before the
        # list check, so that the window without the block after awg0 starts is as short as possible.
        if [ "$(count)" -gt 0 ] 2> /dev/null; then
            rule_on || true
        fi
        if ! cache_ok; then
            fetch || fail "there is no list of Russian networks and it could not be downloaded"
            fetched=1 src="$NEW"
        fi
        ;;
    update)
        # Only the snapshot from the release tag answered: it is older than a cache
        # taken from ipdeny or ipverse, so a usable cache stays and the run ends with 3.
        # A cache that itself came from a snapshot gives way: the new one is not older.
        # A cache without the source line (from a helper before it) counts as live.
        if fetch && { [ "$SNAP" -eq 0 ] || ! cache_ok || cache_snap; }; then
            fetched=1 src="$NEW"
            if [ "$SNAP" -eq 1 ]; then
                echo "No fresh list came from ipdeny.com or ipverse, the release snapshot is used." >&2
                rc=3
            fi
        else
            [ -z "$NEW" ] || rm -f "$NEW"
            NEW=""
            cache_ok || fail "a fresh list could not be downloaded and there is no previous one"
            if [ "$SNAP" -eq 1 ]; then
                echo "No fresh list came from ipdeny.com or ipverse, and the release snapshot is older than the previous list: the previous one stays in force." >&2
            else
                echo "A fresh list could not be downloaded, the previous one stays in force." >&2
            fi
            rc=3
        fi
        ;;
    prefetch)
        cache_ok && exit 0
        if ! fetch; then
            echo "ERROR: there is no list of Russian networks and it could not be downloaded." >&2
            exit 1
        fi
        keep || exit 1
        exit 0
        ;;
    stop)
        rule_off
        exit
        ;;
    *)
        echo "Usage: $0 apply|update|prefetch|stop" >&2
        exit 2
        ;;
esac
# The list passed the check but ipset did not take it: get a fresh one once.
if ! load "$src"; then
    if (( fetched == 0 )) && fetch; then
        rc=0 fetched=1
        if [ "${1:-}" = update ] && [ "$SNAP" -eq 1 ]; then
            echo "ipset did not take the previous list, the release snapshot is used: a fresh list could not be downloaded." >&2
            rc=3
        fi
        load "$NEW" || fail "the $SET set did not load"
    else
        fail "the $SET set did not load"
    fi
fi
(( fetched == 0 )) || keep || true
if ! rule_on; then
    echo "ERROR: the rule did not go into FORWARD, the block is NOT in force." >&2
    exit 1
fi
echo "Access to Russian addresses is blocked, networks in the set: $(count)"
exit "$rc"
HELPER
}

_br_unit_text() {
    cat << UNIT
[Unit]
Description=AmneziaWG: clients cannot reach Russian IPv4 (manage block-ru)
After=awg-quick@awg0.service network-online.target
Wants=network-online.target
PartOf=awg-quick@awg0.service
Requisite=awg-quick@awg0.service

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=300
TimeoutStopSec=150
ExecStart=$_BR_HELPER apply
ExecReload=$_BR_HELPER update
ExecStop=$_BR_HELPER stop

[Install]
WantedBy=awg-quick@awg0.service
UNIT
}

# Writes the helper, the unit and the cron file atomically (temp file + mv).
# cron uses reload-or-restart: a unit whose last start failed (no network) is
# brought up instead of refused, as a reload of an inactive unit would be.
_br_write_files() {
    local t min
    t=$(mktemp "$AWG_DIR/.awg-block-ru.XXXXXX") || return 1
    if ! { _br_helper_text | sed -e "s|@@DIR@@|$AWG_DIR|" -e "s|@@VER@@|$SCRIPT_VERSION|" > "$t" \
            && chmod 700 "$t" && mv -f "$t" "$_BR_HELPER"; }; then
        rm -f "$t"
        return 1
    fi
    t=$(mktemp "${_BR_UNIT_FILE%/*}/.awg-block-ru.XXXXXX") || return 1
    if ! { _br_unit_text > "$t" && chmod 644 "$t" && mv -f "$t" "$_BR_UNIT_FILE"; }; then
        rm -f "$t"
        return 1
    fi
    # A random minute: servers do not all go for the list in the same second.
    min=$(( RANDOM % 60 ))
    t=$(mktemp "${_BR_CRON%/*}/.awg-block-ru.XXXXXX") || return 1
    if ! { printf '# manage block-ru: a fresh list of Russian networks once a week\n%s 4 * * 1 root systemctl is-active --quiet awg-quick@awg0 && systemctl reload-or-restart %s\n' "$min" "$_BR_UNIT" > "$t" \
            && chmod 644 "$t" && mv -f "$t" "$_BR_CRON"; }; then
        rm -f "$t"
        return 1
    fi
}

# The helper on disk is compared with the text of this manage version: after a
# script update an enabled block would otherwise keep running the old helper (cron
# and the unit call it directly), without new sources and list checks. Only the
# helper is rewritten, atomically; a helper already running reads its own copy.
# The lock is taken (update or off is running): skipped, checked on the next run.
_br_refresh_helper() {
    local t fd
    _br_paths
    [[ -f "$_BR_HELPER" ]] || return 0
    exec {fd}>> "$AWG_DIR/.block-ru.lock" || return 1
    if ! flock -n "$fd"; then
        exec {fd}>&-
        return 0
    fi
    if ! t=$(mktemp "$AWG_DIR/.awg-block-ru.XXXXXX"); then
        exec {fd}>&-
        return 1
    fi
    # A failed render (a full disk) leaves a cut file in $t: it must not replace
    # the helper that cron and the unit run.
    if ! _br_helper_text | sed -e "s|@@DIR@@|$AWG_DIR|" -e "s|@@VER@@|$SCRIPT_VERSION|" > "$t"; then
        rm -f "$t"
        exec {fd}>&-
        log_warn "The block-ru helper (awg-block-ru.sh) was not updated: the block runs on the previous one. Repeat: manage block-ru on"
        return 1
    fi
    if cmp -s "$t" "$_BR_HELPER"; then
        rm -f "$t"
        exec {fd}>&-
        return 0
    fi
    if chmod 700 "$t" && mv -f "$t" "$_BR_HELPER"; then
        exec {fd}>&-
        log "The block-ru helper (awg-block-ru.sh) was updated to version $SCRIPT_VERSION."
        return 0
    fi
    rm -f "$t"
    exec {fd}>&-
    log_warn "The block-ru helper (awg-block-ru.sh) was not updated: the block runs on the previous one. Repeat: manage block-ru on"
    return 1
}

_br_remove_files() {
    if [[ -f "$_BR_UNIT_FILE" ]]; then
        systemctl disable --now "$_BR_UNIT" >&2 || log_warn "systemctl disable --now $_BR_UNIT returned an error."
    fi
    # The cron job goes at once: if the lock below is not taken, it must not bring
    # the disabled unit back up a week later.
    rm -f "$_BR_CRON"
    # The files are removed under the helper lock: a manage block-ru update
    # waiting for it finds no helper afterwards and puts nothing back. The lock
    # is taken only after disable --now: ExecStop waits for this same lock. No
    # lock - nothing is removed: the run holding it may have passed its check
    # already and would put the block back after off. The lock file stays:
    # otherwise the next run would lock a different file.
    local fd=""
    if ! exec {fd}>> "$AWG_DIR/.block-ru.lock" || ! flock -w 120 "$fd"; then
        [[ -n "$fd" ]] && exec {fd}>&-
        log_error "Could not take the awg-block-ru lock within 120 s, the block files are not removed. Run again: manage block-ru off"
        return 1
    fi
    rm -f "$_BR_UNIT_FILE" "$_BR_CRON" "$_BR_HELPER" "$AWG_DIR/block-ru.zone"
    systemctl daemon-reload >&2 || true
    [[ -n "$fd" ]] && exec {fd}>&-
}

# Removes the rule without the helper (left over after a failed ExecStop or a manual edit).
_br_rule_drain() {
    local n=0 r
    r=$(_br_rule)
    # shellcheck disable=SC2086  # the rule is split into words on purpose
    while iptables -w 10 -C $r 2> /dev/null; do
        # shellcheck disable=SC2086
        if (( ++n > 16 )) || ! iptables -w 10 -D $r; then
            log_error "The $_BR_SET rule cannot be removed from FORWARD: iptables -D $r"
            return 1
        fi
    done
}

_br_need_ipset() {
    command -v ipset > /dev/null 2>&1 && return 0
    log "Installing the ipset package..."
    # stdin from /dev/null: timeout puts itself and apt in a new process group, a
    # background one for the terminal, and apt with a terminal on stdin puts it in raw
    # mode for dpkg and then hangs giving it back until timeout kills it (5 minutes
    # and a broken terminal, D#418).
    local rc=0 to=0
    timeout 300 env DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y ipset < /dev/null >> "$LOG_FILE" 2>&1 || rc=$?
    # 124: timeout killed apt, maybe in the middle of dpkg. Another round of update
    # and install would take up to ten more minutes and run into the same thing.
    # The package may be unpacked already (apt killed in the triggers): whether
    # ipset is there decides, not the code.
    (( rc == 124 )) && to=1
    if (( rc != 0 && rc != 124 )); then
        timeout 300 env DEBIAN_FRONTEND=noninteractive apt-get update < /dev/null >> "$LOG_FILE" 2>&1 || { (( $? == 124 )) && to=1; }
        timeout 300 env DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y ipset < /dev/null >> "$LOG_FILE" 2>&1 || { (( $? == 124 )) && to=1; }
    fi
    hash -r
    if command -v ipset > /dev/null 2>&1; then
        (( to )) && log_warn "apt was stopped by the timeout, but ipset is in place. Finish the interrupted package install: dpkg --configure -a"
        return 0
    fi
    if (( to )); then
        _JSON_ERR="ipset install timed out"
        log_error "The ipset package did not install within 300 s (details in $LOG_FILE). Check that apt is not busy with another process and finish the interrupted install: dpkg --configure -a && apt update && apt install -y ipset, then repeat."
        return 1
    fi
    _JSON_ERR="ipset is not installed"
    log_error "The ipset package did not install (details in $LOG_FILE). Install it by hand and repeat: apt update && apt install -y ipset"
    return 1
}

# A rule above ours that cannot let a VPN client out. dockerd starts after
# awg-block-ru and puts its own jumps on top of FORWARD, so rules are judged by
# what they hold, not by the chain name:
# - a rule with a non-negated -i or -o of a Docker bridge (docker0, br-<12 hex>)
#   only touches container traffic;
# - DROP and REJECT let no client through, RETURN from a subchain goes back to
#   FORWARD;
# - a jump to a user chain is harmless when every rule in it is (depth up to 4).
# Anything else, ACCEPT, built-in targets and RETURN in FORWARD itself included,
# is taken as able to let clients through. Comments are cut before parsing.
_br_rule_inert() {
    local r="$1" depth="$2" kind="" t="" re_br='(^|[^!]) -[io] (docker0|br-[0-9a-f]{12})( |$)'
    # Quoted values (comments, --string, names) are replaced by an empty "":
    # neither a bridge nor a target is looked for inside them. The target is the
    # last -j or -g of the line, as iptables -S prints it; a quoted target stays ""
    # and, as an unknown chain, counts as unsafe.
    r=$(sed -E 's/"([^"\\]|\\.)*"/""/g; s/ --comment [^ ]+//g' <<< "$r")
    [[ "$r" =~ $re_br ]] && return 0
    read -r kind t <<< "$(sed -nE 's/.* -([jg]) ([^ ]+).*/\1 \2/p' <<< "$r")"
    [[ -n "$t" ]] || return 0
    # A goto from FORWARD itself never comes back: after the chain the packet gets the policy.
    [[ "$kind" == g ]] && (( depth == 0 )) && return 1
    case "$t" in
        DROP|REJECT) return 0 ;;
        RETURN) (( depth > 0 )); return ;;
    esac
    (( depth < 4 )) || return 1
    _br_chain_inert "$t" $((depth + 1))
}

_br_chain_inert() {
    local c="$1" depth="$2" out r rc=0
    out=$(iptables -w 10 -S "$c" 2> /dev/null) || rc=$?
    # No such chain: the target is a built-in one (ACCEPT, LOG, MASQUERADE) or
    # unknown, and it counts as able to let clients through. iptables answers
    # that with code 1, but code 0 with an empty output happens too (iptables-nft
    # 1.8.10 under WSL2, measured 7 dec 2026; Ubuntu 24.04 and Debian 12/13 give
    # 1), so a chain is recognised only by its -N line. Other codes
    # (4: no rights or the xtables lock is held) mean there is no answer.
    if (( rc == 1 )) || { (( rc == 0 )) && ! grep -qxF -- "-N $c" <<< "$out"; }; then return 1; fi
    (( rc == 0 )) || return 2
    while IFS= read -r r; do
        [[ "$r" == "-A $c "* ]] || continue
        _br_rule_inert "${r#"-A $c"}" "$depth" || return $?
    done <<< "$out"
    return 0
}

# The rule is first in substance: above it FORWARD holds nothing that can let
# clients through.
_br_rule_first() {
    local want r out
    want="-A $(_br_rule)"
    out=$(iptables -w 10 -S FORWARD 2> /dev/null) || return 2
    while IFS= read -r r; do
        [[ "$r" == "-A FORWARD "* ]] || continue
        [[ "$r" == "$want" ]] && return 0
        _br_rule_inert "${r#"-A FORWARD"}" 0 || return $?
    done <<< "$out"
    return 1
}

# Sets _br_en, _br_act, _br_rule, _br_first, _br_force, _br_set (the set exists),
# _br_left (the block is off but its rule or set is still there) (true, false or
# null when unchecked; _br_en and _br_act are only true/false), _br_n
# (networks in the set), _br_why (why an enabled block is not in force) and
# _br_unk (what could not be checked). The block is in force only when all hold
# at once: the unit is enabled and running, the rule is there and first, the set
# is not empty. "Could not check" is not "absent": iptables -C exits 1 when the
# rule is not there and 2 when the set is missing, while other codes (4: no
# rights or the xtables lock is held) and a failed iptables -S or ipset list
# mean there is no answer. Such probes give null in _br_rule, _br_first,
# _br_set and through them in _br_force and _br_left; for JSON _br_nj (the
# network count or null) and _br_uj (what was not checked, or null) are ready.
# The reason names what was not checked.
_br_state() {
    local _br_l _br_rc=0
    _br_en=false; _br_act=false; _br_rule=false; _br_first=false; _br_force=false; _br_set=false; _br_left=false; _br_n=0; _br_why=""; _br_unk=""; _br_nj=0; _br_uj=null
    if [[ -f "$_BR_UNIT_FILE" ]] && systemctl is-enabled "$_BR_UNIT" > /dev/null 2>&1; then _br_en=true; fi
    if systemctl is-active --quiet "$_BR_UNIT" 2> /dev/null; then _br_act=true; fi
    if command -v ipset > /dev/null 2>&1; then
        if _br_l=$(ipset list "$_BR_SET" 2> /dev/null); then
            _br_set=true
            _br_n=$(awk -F': ' '/^Number of entries/ {print $2; exit}' <<< "$_br_l")
        elif ! _br_l=$(ipset list -n 2> /dev/null) || grep -qxF -- "$_BR_SET" <<< "$_br_l"; then
            _br_set=null; _br_unk="${_br_unk:+$_br_unk; }the $_BR_SET set (ipset list did not answer)"
        fi
    fi
    [[ "$_br_n" =~ ^[0-9]+$ ]] || _br_n=0
    if command -v iptables > /dev/null 2>&1; then
        # shellcheck disable=SC2046  # the rule is split into words on purpose
        iptables -w 10 -C $(_br_rule) 2> /dev/null || _br_rc=$?
        if (( _br_rc == 0 )); then
            _br_rule=true
        elif (( _br_rc == 2 )) && [[ "$_br_set" == false ]]; then
            : # no set, so no rule on it either
        elif (( _br_rc != 1 )); then
            _br_rule=null; _br_unk="${_br_unk:+$_br_unk; }the rule in FORWARD (iptables -C, code $_br_rc)"
        fi
    fi
    # The rule is there but not first: the ACCEPT from PostUp above it lets clients through.
    # Harmless rules above it do no harm (_br_rule_inert).
    if [[ "$_br_rule" == true ]]; then
        _br_rc=0; _br_rule_first || _br_rc=$?
        case "$_br_rc" in
            0) _br_first=true ;;
            1) ;;
            *) _br_first=null; _br_unk="${_br_unk:+$_br_unk; }the rule order in FORWARD (iptables -S did not answer)" ;;
        esac
    fi
    # For JSON: the network count (null when the set could not be read) and what
    # could not be checked (null when everything was).
    _br_nj=$_br_n; [[ "$_br_set" == null ]] && _br_nj=null
    _br_uj=null; [[ -n "$_br_unk" ]] && _br_uj="\"$(json_escape "$_br_unk")\""
    if [[ "$_br_en" != true ]]; then
        if [[ "$_br_rule" == true ]] || [[ "$_br_set" == true ]]; then
            _br_left=true
        elif [[ -n "$_br_unk" ]]; then
            _br_left=null; _br_why="could not check: ${_br_unk}. This does not mean the block is gone: iptables or ipset did not answer just now (the xtables lock is held, no rights?). Run again: sudo bash $0 block-ru"
        fi
        return 0
    elif ! systemctl is-active --quiet awg-quick@awg0 2> /dev/null; then
        _br_why="the awg-quick@awg0 service is stopped, the block comes up with it (sudo systemctl start awg-quick@awg0)"
    elif [[ "$_br_act" != true && "$_br_rule" == true && "$_br_first" == true ]] && (( _br_n > 0 )); then
        _br_why="the last helper run failed (journalctl -u awg-block-ru -n 30), the rule still holds on the previous set, but the unit may not put it back after the next start of awg0. To bring it up: sudo systemctl restart awg-block-ru"
    elif [[ "$_br_act" != true ]]; then
        _br_why="the awg-block-ru unit is not running or its last run failed (journalctl -u awg-block-ru -n 30). To bring it up: sudo systemctl restart awg-block-ru"
    elif [[ -n "$_br_unk" ]]; then
        _br_force=null; _br_why="could not check: ${_br_unk}. This does not mean the block is gone: iptables or ipset did not answer just now (the xtables lock is held, no rights?). Run again: sudo bash $0 block-ru"
    elif [[ "$_br_rule" != true ]]; then
        _br_why="there is no rule in FORWARD. To put it back: sudo systemctl restart awg-block-ru"
    elif [[ "$_br_first" != true ]]; then
        _br_why="the rule is not first in FORWARD, and a rule above it lets clients through. To put it back on top: sudo systemctl restart awg-block-ru"
    elif (( _br_n == 0 )); then
        _br_why="the $_BR_SET set is empty. To load it: sudo systemctl restart awg-block-ru"
    else
        _br_force=true
    fi
}
_br_json() {
    json_out "{\"command\":\"block-ru\",\"ok\":true,\"enabled\":${_br_en},\"in_force\":${_br_force},\"active\":${_br_act},\"rule\":${_br_rule},\"rule_first\":${_br_first},\"networks\":${_br_nj:-${_br_n:-0}},\"leftover\":${_br_left},\"unverified\":${_br_uj:-null},\"changed\":$1}"
}

_block_ru_status() {
    _br_state
    if [[ "$_br_force" == true ]]; then
        log "Client access to Russian addresses: blocked and in force, networks in the set: ${_br_n}."
    elif [[ "$_br_en" == true ]]; then
        log_warn "The block of Russian addresses is on but NOT in force: ${_br_why}"
    elif [[ "$_br_left" == true ]]; then
        log_warn "The block of Russian addresses is off, but its rule or network set is still there: clients may be unable to reach Russian addresses. To remove it fully: sudo bash $0 block-ru off"
    elif [[ "$_br_left" == null ]]; then
        log_warn "The block of Russian addresses is off, but whether its rule or set is left, ${_br_why}"
    else
        log "Client access to Russian addresses: not blocked (to block: manage block-ru on)."
    fi
    _br_json false
}

# on on a server where the block was already on does not lift it when the start
# fails: the files stay, and the helper keeps the rule on the set in memory (fail).
_block_ru_on() {
    local was_on=0 v6 dns d
    [[ -f "$_BR_UNIT_FILE" ]] && was_on=1
    if [[ ! "$AWG_DIR" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
        _JSON_ERR="unsupported work directory path"
        log_error "The work directory path '$AWG_DIR' has spaces or special characters: it does not fit a systemd unit."
        return 1
    fi
    if ! command -v iptables > /dev/null 2>&1; then
        _JSON_ERR="iptables not found"
        log_error "There is no iptables: nothing to put the block rule in with."
        return 1
    fi
    confirm_action "turn on" "the block of Russian addresses for VPN clients" || return 1
    _br_need_ipset || return 1
    if ! _br_write_files; then
        _JSON_ERR="cannot write block-ru files"
        log_error "Could not write the block helper, unit or cron file."
        (( was_on == 0 )) && _br_remove_files
        return 1
    fi
    systemctl daemon-reload >&2 || true
    local started=1
    systemctl enable "$_BR_UNIT" >&2 || started=0
    # awg0 is stopped: the unit with Requisite=awg-quick@awg0 cannot start now, it
    # comes up together with awg0. The list is downloaded right away: when awg0
    # starts (often at server boot) the network may not be up yet, and the block
    # would not come up.
    if (( started )) && ! systemctl is-active --quiet awg-quick@awg0; then
        if ! "$_BR_HELPER" prefetch >&2; then
            _JSON_ERR="list of Russian networks not downloaded"
            if (( was_on == 1 )); then
                log_error "The list of Russian networks was not downloaded. The block stays on and comes up with awg0 if the list downloads by then; check that the server can reach ipdeny.com and raw.githubusercontent.com and try again."
            else
                log_error "The list of Russian networks was not downloaded, the block is not on. Check that the server can reach ipdeny.com and raw.githubusercontent.com and try again."
            fi
            (( was_on == 0 )) && _br_remove_files
            return 1
        fi
        log_warn "The awg-quick@awg0 service is stopped right now: the block is on and comes up with it (sudo systemctl start awg-quick@awg0)."
        _br_state
        _br_json "$([[ $was_on == 1 ]] && echo false || echo true)"
        return 0
    fi
    (( started )) && { systemctl restart "$_BR_UNIT" >&2 || started=0; }
    if (( ! started )); then
        _JSON_ERR="block-ru unit failed to start"
        log_error "The block did not turn on. Details: journalctl -u awg-block-ru -n 30"
        if (( was_on == 0 )); then
            _br_remove_files
            _br_rule_drain || true
            ipset destroy "$_BR_SET" 2> /dev/null || true
        fi
        return 1
    fi
    _br_state
    if [[ "$_br_force" != true ]]; then
        log_warn "The unit is running, but the block is NOT in force: ${_br_why}"
    fi
    v6=$(ALLOW_IPV6_TUNNEL=""; safe_load_config "$CONFIG_FILE" > /dev/null 2>&1; printf '%s' "${ALLOW_IPV6_TUNNEL:-0}")
    if grep -E '^[[:space:]]*Address[[:space:]]*=' "$SERVER_CONF_FILE" | grep -q ':'; then v6=1; fi
    if [[ "$v6" == "1" ]]; then
        log_warn "Clients have the IPv6 tunnel and the list is IPv4 only: Russian IPv6 addresses stay open."
    fi
    dns=$(CLIENT_DNS=""; safe_load_config "$CONFIG_FILE" > /dev/null 2>&1; printf '%s' "${CLIENT_DNS:-}")
    for d in ${dns//,/ }; do
        _valid_ipv4 "$d" || continue
        if ipset test "$_BR_SET" "$d" > /dev/null 2>&1; then
            log_warn "Client DNS $d is in the list of Russian networks: the block closes it too, and names stop resolving for clients. Change CLIENT_DNS and reissue the clients (manage regen)."
        fi
    done
    if ipset list -n 2> /dev/null | grep -qx ru; then
        log_warn "The server has the cascade set ru (CASCADE.md): if this server sends client traffic to Russia directly, the block now rejects it."
    fi
    log "Block is on: VPN clients cannot reach Russian IPv4 addresses, networks in the set: ${_br_n}. The list is refreshed weekly, by hand: manage block-ru update."
    log "Own addresses and networks (for example, sites behind a foreign CDN) go to $AWG_DIR/block-ru.extra one per line, then: systemctl restart awg-block-ru"
    _br_json "$([[ $was_on == 1 ]] && echo false || echo true)"
}

_block_ru_off() {
    # "Already off" only when the rule and the set are surely absent: what could
    # not be checked (null) is removed as if it were there.
    _br_state
    if [[ ! -f "$_BR_UNIT_FILE" && ! -f "$_BR_CRON" && ! -f "$_BR_HELPER" ]] \
        && [[ "$_br_rule" == false && "$_br_set" == false ]]; then
        log "The block of Russian addresses is already off."
        _br_json false
        return 0
    fi
    confirm_action "turn off" "the block of Russian addresses for VPN clients" || return 1
    local rc=0
    if ! _br_remove_files; then
        _JSON_ERR="block-ru lock busy"
        return 1
    fi
    _br_rule_drain || rc=1
    if ipset list "$_BR_SET" > /dev/null 2>&1 && ! ipset destroy "$_BR_SET"; then
        log_warn "The $_BR_SET set was not removed (a rule still refers to it?): ipset destroy $_BR_SET"
        rc=1
    fi
    # The temporary set is left over when the helper was stopped in the middle of a load.
    ipset destroy "${_BR_SET}_new" 2> /dev/null || true
    # Check the result again: a removal that iptables or ipset did not answer
    # does not see its own failure.
    _br_state
    if (( rc == 0 )) && [[ "$_br_rule" != false || "$_br_set" != false ]]; then
        log_error "After the removal the rule or the set $_BR_SET is still there${_br_unk:+ or unchecked (could not check: $_br_unk)}. Run again: manage block-ru off"
        rc=1
    fi
    if (( rc != 0 )); then
        _JSON_ERR="block-ru removed incompletely"
        return 1
    fi
    log "Block removed: clients can reach Russian addresses again."
    [[ -s "$AWG_DIR/block-ru.extra" ]] && log "The list of own addresses is kept: $AWG_DIR/block-ru.extra"
    _br_json true
}

# The helper runs directly, not through a reload: so its output shows here.
_block_ru_update() {
    local rc=0
    if [[ ! -f "$_BR_UNIT_FILE" || ! -x "$_BR_HELPER" ]]; then
        _JSON_ERR="block-ru is off"
        log_error "The block is off, nothing to update. To turn it on: manage block-ru on"
        return 1
    fi
    if ! systemctl is-active --quiet "$_BR_UNIT"; then
        _JSON_ERR="block-ru unit is not active"
        log_error "The awg-block-ru unit is not active: awg0 is stopped or the last helper run failed (journalctl -u awg-block-ru -n 30). To bring it up: sudo systemctl restart awg-block-ru"
        return 1
    fi
    "$_BR_HELPER" update >&2 || rc=$?
    case "$rc" in
        0) log "The list of Russian networks is updated." ;;
        3) log_warn "No fresh list came from ipdeny.com or ipverse (details above), the block stays in force." ;;
        4)
            _JSON_ERR="block-ru is off"
            log_error "The block was turned off while the update ran: nothing to update."
            return 1 ;;
        *)
            _JSON_ERR="block-ru update failed"
            log_error "Could not update the block (details above)."
            return 1 ;;
    esac
    _br_state; _br_json "$([[ $rc == 0 ]] && echo true || echo false)"
}

block_ru_cmd() {
    _br_paths
    if (( $# > 1 )); then
        _JSON_ERR="too many block-ru arguments"
        log_error "block-ru takes one argument (status, on, off or update), got: $*"
        return 1
    fi
    case "${1:-status}" in
        status) _block_ru_status ;;
        on)     _block_ru_on ;;
        off)    _block_ru_off ;;
        update) _block_ru_update ;;
        *)
            _JSON_ERR="unknown block-ru argument"
            log_error "Unknown block-ru argument: '$1' (expected: status, on, off or update)."
            return 1 ;;
    esac
}

# Expiry of an existing client (issue #250): show it, set it from now, extend it
# from the current expiry, clear it. Keys, the peer and the client config do not
# change, so no config apply is needed: the expiry is enforced by the cron job
# /etc/cron.d/awg-expiry.
# client_expiry_cmd <name> [show|set <duration>|extend <duration>|clear]
client_expiry_cmd() {
    local name="${1:-}" action="${2:-show}" dur="${3:-}"
    local secs=0 efile lock_fd cur="" cur_state new="" now changed=false tmp
    if (( $# > 3 )); then
        _JSON_ERR="too many expiry arguments"
        log_error "expiry takes a name, an action and a duration, got extra: $*"
        return 1
    fi
    if [[ "${CLI_ADD_EXPIRES_SEEN:-0}" == "1" ]]; then
        _JSON_ERR="--expires works only with add"
        log_error "--expires works only with add. For an existing client: expiry <name> set <duration>."
        return 1
    fi
    if [[ -z "$name" ]]; then
        _JSON_ERR="client name required"
        log_error "Client name not specified: expiry <name> [set <duration>|extend <duration>|clear]."
        return 1
    fi
    validate_client_name "$name" || { _JSON_ERR="invalid client name"; return 1; }
    case "$action" in
        show|clear)
            if [[ -n "$dur" ]]; then
                _JSON_ERR="unexpected argument"
                log_error "expiry $action takes no duration, got: '$dur'."
                return 1
            fi ;;
        set|extend)
            if [[ -z "$dur" ]]; then
                _JSON_ERR="duration required"
                log_error "Specify a duration: expiry $name $action 30d (formats 1h, 12h, 1d, 7d, 30d, 4w)."
                return 1
            fi
            secs=$(parse_duration "$dur") || { _JSON_ERR="invalid duration"; return 1; } ;;
        *)
            _JSON_ERR="unknown expiry action"
            log_error "Unknown expiry action: '$action' (expected: set, extend or clear; no action shows the expiry)."
            return 1 ;;
    esac

    efile="${EXPIRY_DIR:-$AWG_DIR/expiry}/$name"
    # The same lock under which remove_peer_from_server checks the stamp before
    # removing an expired client: an extension is not lost even if the cron job
    # has already decided to remove, and the client cannot vanish between the
    # check and the write.
    if ! exec {lock_fd}>"${AWG_DIR}/.awg_config.lock"; then
        _JSON_ERR="cannot open config lock"
        log_error "Cannot open the config lock."
        return 1
    fi
    if ! flock -x -w 30 "$lock_fd"; then
        exec {lock_fd}>&-
        _JSON_ERR="config lock timeout"
        log_error "Could not take the config lock within 30 s."
        return 1
    fi
    if [[ ! -r "$SERVER_CONF_FILE" ]]; then
        exec {lock_fd}>&-
        _JSON_ERR="server config unreadable"
        log_error "The server config $SERVER_CONF_FILE cannot be read."
        return 1
    fi
    if ! grep -qxF "#_Name = ${name}" "$SERVER_CONF_FILE"; then
        exec {lock_fd}>&-
        _JSON_ERR="client not found"
        log_error "Client '$name' not found."
        return 1
    fi
    # The value form is the one list_clients and check_expired_clients use:
    # canonical decimal, at most 15 digits.
    if [[ -e "$efile" || -L "$efile" ]]; then
        cur_state=bad
        if [[ -f "$efile" ]] && cur=$(cat "$efile" 2>/dev/null) \
            && [[ "$cur" =~ ^(0|[1-9][0-9]*)$ && ${#cur} -le 15 ]]; then
            cur_state=ok
        else
            cur=""
        fi
    else
        cur_state=none
    fi
    now=$(date +%s)
    case "$action" in
        show) new="$cur" ;;
        set) new=$((now + secs)) ;;
        extend)
            if [[ "$cur_state" == none ]]; then
                exec {lock_fd}>&-
                _JSON_ERR="client has no expiry, use set"
                log_error "Client '$name' has no expiry, there is nothing to extend: set one with expiry $name set $dur."
                return 1
            fi
            if [[ "$cur_state" == bad ]]; then
                exec {lock_fd}>&-
                _JSON_ERR="expiry unreadable, use set"
                log_error "The expiry stamp of client '$name' is unreadable: set the expiry again with expiry $name set $dur."
                return 1
            fi
            # An expired client the cron job has not removed yet is extended
            # from now, not from a date in the past.
            if (( cur > now )); then new=$((cur + secs)); else new=$((now + secs)); fi ;;
        clear) new="" ;;
    esac
    if [[ "$action" == set || "$action" == extend ]]; then
        # The result is at most 15 digits, as list_clients and the cron job
        # require: extend from an already long stamp would otherwise write a
        # value they reject.
        if (( ${#new} > 15 )); then
            exec {lock_fd}>&-
            _JSON_ERR="expiry too long"
            log_error "The expiry of client '$name' after $action exceeds 15 digits - neither list nor the cron job would accept such a stamp."
            return 1
        fi
        # mv would take a directory (or a link to one) in place of the stamp as
        # the target and put the file inside it, reporting success, while the
        # cron job skips directories.
        if [[ -d "$efile" ]]; then
            exec {lock_fd}>&-
            _JSON_ERR="expiry stamp is a directory"
            log_error "A directory $efile sits where the expiry stamp of '$name' belongs: remove it by hand and set the expiry again."
            return 1
        fi
        # The temp file goes to AWG_DIR, not expiry/: the cron job walks expiry/*.
        # awg_mktemp_client (6.4.1) keeps the directory ACL for the stamp (issue
        # #437); with an older library that lacks it, the old awg_mktemp.
        local _mk=awg_mktemp
        declare -F awg_mktemp_client > /dev/null && _mk=awg_mktemp_client
        if ! mkdir -p "${efile%/*}" || ! tmp=$("$_mk" "$AWG_DIR") \
            || ! printf '%s\n' "$new" > "$tmp" || ! mv -f "$tmp" "$efile"; then
            [[ -n "${tmp:-}" ]] && rm -f "$tmp"
            exec {lock_fd}>&-
            _JSON_ERR="cannot write expiry"
            log_error "Failed to write the expiry of client '$name'."
            return 1
        fi
        changed=true
        # The cron job is installed under the same lock under which
        # remove_client_expiry drops it once no stamps are left.
        if ! install_expiry_cron; then
            exec {lock_fd}>&-
            _JSON_ERR="expiry written, cron not installed"
            log_error "The expiry of client '$name' is written, but the auto-removal cron job is not installed: an expired client will not be removed by itself. Do not repeat the command, the expiry is already written: check $EXPIRY_CRON, the next expiry set or add --expires installs the cron job."
            return 1
        fi
    elif [[ "$action" == clear && "$cur_state" != none ]]; then
        remove_client_expiry "$name" locked
        if [[ -e "$efile" || -L "$efile" ]]; then
            exec {lock_fd}>&-
            _JSON_ERR="cannot remove expiry"
            log_error "Failed to clear the expiry of client '$name': the stamp is still there."
            return 1
        fi
        changed=true
    fi
    exec {lock_fd}>&-

    if [[ -n "$new" ]]; then
        log "Expiry of '$name': $(date -d "@$new" '+%F %T' 2>/dev/null || echo "$new") ($(format_remaining "$new"))."
    elif [[ "$action" == show && "$cur_state" == bad ]]; then
        log_warn "The expiry stamp of client '$name' is unreadable. Set the expiry again with expiry $name set <duration> or clear it with expiry $name clear."
    else
        log "Client '$name' has no expiry."
    fi
    local _jnew=null _jprev=null _jerr=null
    [[ -n "$new" ]] && _jnew="$new"
    [[ -n "$cur" ]] && _jprev="$cur"
    [[ "$action" == show && "$cur_state" == bad ]] && _jerr='"unreadable"'
    json_out "{\"command\":\"expiry\",\"ok\":true,\"name\":\"$(json_escape "$name")\",\"action\":\"$action\",\"expires_at\":$_jnew,\"expires_at_error\":$_jerr,\"previous\":$_jprev,\"changed\":$changed}"
    return 0
}

# The AmneziaWG and WireGuard apps for Android take the tunnel name from the
# .conf file name, and a tunnel name there is at most 15 characters: a file with
# a longer name does not import. The server accepts such a name, so only warn.
_warn_android_name_len() {
    (( ${#1} > 15 )) || return 0
    log_warn "Name '$1' is longer than 15 characters: the AmneziaWG app on Android does not import the file $1.conf (a tunnel name there is at most 15 characters). For Android pick a shorter name or rename the file before importing."
}

# Rename a client without new keys (D#247). The name lives only on the server:
# the "#_Name" marker in awg0.conf and the client's file names. The client
# config, both QR codes and the vpn:// link do not carry it (the link's
# description is the server name), so the files move as they are, with their
# modes and ACLs, and the interface is not touched: the marker is a comment,
# and awg-quick strip drops it before syncconf.
# Everything runs under one config lock. The marker in awg0.conf is written
# last: if anything fails before it, the moved files go back and the client
# stays whole under the old name; a file that cannot go back is named in the
# error.
# rename_client <old> <new>
rename_client() {
    if (( $# != 2 )); then
        _JSON_ERR="rename needs two names: rename <old> <new>"
        log_error "Usage: rename <old name> <new name>."
        return 1
    fi
    local old="$1" new="$2" lock_fd tmp="" src dst i j cnt grc rc=0 traps
    local edir="${EXPIRY_DIR:-$AWG_DIR/expiry}"
    local -a pre suf srcs=() dsts=() moved=() busy=() stuck=()
    validate_client_name "$old" || { _JSON_ERR="invalid client name: $old"; return 1; }
    validate_client_name "$new" || { _JSON_ERR="invalid client name: $new"; return 1; }
    if [[ "$old" == "$new" ]]; then
        _JSON_ERR="same name"
        log_error "The new name is the same as the old one: '$old'."
        return 1
    fi
    if ! exec {lock_fd}>"${AWG_DIR}/.awg_config.lock"; then
        _JSON_ERR="cannot open config lock"
        log_error "Could not open the config lock."
        return 1
    fi
    if ! flock -x -w 30 "$lock_fd"; then
        exec {lock_fd}>&-
        _JSON_ERR="config lock timeout"
        log_error "Could not get the config lock within 30 s. Nothing changed."
        return 1
    fi
    if [[ ! -r "$SERVER_CONF_FILE" ]]; then
        exec {lock_fd}>&-
        _JSON_ERR="server config unreadable"
        log_error "Server config $SERVER_CONF_FILE is not readable."
        return 1
    fi
    # grep exit code 2 is a read failure: not "not found" and not "marker repeated".
    cnt=$(grep -cxF "#_Name = ${old}" "$SERVER_CONF_FILE"); grc=$?
    if (( grc > 1 )); then
        exec {lock_fd}>&-
        _JSON_ERR="server config read failed"
        log_error "Server config $SERVER_CONF_FILE could not be read. Nothing changed."
        return 1
    fi
    if [[ "$cnt" != 1 ]]; then
        exec {lock_fd}>&-
        if [[ "$cnt" == 0 ]]; then
            _JSON_ERR="client not found"
            log_error "Client '$old' not found."
        else
            _JSON_ERR="client marker is not unique"
            log_error "The marker '#_Name = $old' occurs in $SERVER_CONF_FILE more than once, so the rename is ambiguous. Nothing changed."
        fi
        return 1
    fi
    grep -qxF "#_Name = ${new}" "$SERVER_CONF_FILE"; grc=$?
    if (( grc == 0 )); then
        exec {lock_fd}>&-
        _JSON_ERR="client already exists: $new"
        log_error "Client '$new' already exists."
        return 1
    elif (( grc > 1 )); then
        exec {lock_fd}>&-
        _JSON_ERR="server config read failed"
        log_error "Server config $SERVER_CONF_FILE could not be read. Nothing changed."
        return 1
    fi

    # Eight kinds of files: the config, two QR codes, the link, two keys, the
    # expiry stamp and the .conf.bak-* copies modify leaves when it cannot
    # restore the config.
    # The client's file folder (D#436): where its files are. Files in both folders - refusal.
    if awg_client_in_both "$old"; then
        exec {lock_fd}>&-
        _JSON_ERR="client files are in both folders"
        awg_client_refuse_both "$old"
        return 1
    fi
    local cdir d s
    cdir=$(awg_client_files_dir "$old")
    pre=("$cdir/" "$cdir/" "$cdir/" "$cdir/" "$KEYS_DIR/" "$KEYS_DIR/" "$edir/")
    suf=(.conf .png .vpnuri .vpnuri.png .private .public "")
    for i in "${!pre[@]}"; do
        src="${pre[i]}${old}${suf[i]}"
        dst="${pre[i]}${new}${suf[i]}"
        [[ -e "$dst" || -L "$dst" ]] && busy+=("$dst")
        if [[ -e "$src" || -L "$src" ]]; then srcs+=("$src"); dsts+=("$dst"); fi
    done
    for src in "$cdir/${old}.conf.bak-"*; do
        [[ -e "$src" || -L "$src" ]] || continue
        dst="$cdir/${new}${src#"$cdir/${old}"}"
        srcs+=("$src"); dsts+=("$dst")
    done
    # Any .conf.bak-* copy of the new name belongs to someone else, even with a
    # suffix the old client lacks: after the move it would sit next to its files.
    for dst in "$AWG_DIR/${new}.conf.bak-"* "$AWG_DIR/clients/${new}.conf.bak-"*; do
        [[ -e "$dst" || -L "$dst" ]] && busy+=("$dst")
    done
    # Files of the new name in the other folder are foreign too: after the move
    # the name would be in both folders.
    for d in "$AWG_DIR" "$AWG_DIR/clients"; do
        [[ "$d" == "$cdir" ]] && continue
        for s in .conf .png .vpnuri .vpnuri.png; do
            [[ -e "$d/${new}$s" || -L "$d/${new}$s" ]] && busy+=("$d/${new}$s")
        done
    done
    # A file of the new name without a client is a leftover of an earlier client
    # or someone else's file. Overwriting it silently is not allowed: it may hold
    # another key or another expiry.
    if (( ${#busy[@]} )); then
        exec {lock_fd}>&-
        _JSON_ERR="files of the new name already exist: ${busy[*]}"
        log_error "There is no client '$new', but its files are already on disk: ${busy[*]}. Remove them or pick another name. Nothing changed."
        return 1
    fi

    # A dropped SSH session or Ctrl+C in the middle of the move would leave the
    # client half renamed: signals are ignored during the move, then restored.
    traps=$(trap -p INT TERM HUP)
    trap '' INT TERM HUP
    for i in "${!srcs[@]}"; do
        if mv -T -- "${srcs[i]}" "${dsts[i]}"; then
            moved+=("$i")
        else
            rc=1
            log_error "Could not move ${srcs[i]} to ${dsts[i]}."
            break
        fi
    done
    if (( rc == 0 )); then
        # The new awg0.conf differs in one line; checked before mv so that an
        # empty or cut result (ENOSPC) never replaces the working config.
        # awk counts the lines: it adds a final newline the file may lack, and
        # wc -l does not count such a last line.
        if tmp=$(awg_mktemp "$(dirname "$SERVER_CONF_FILE")") \
            && awk -v o="#_Name = ${old}" -v n="#_Name = ${new}" '$0 == o { print n; next } { print }' \
                "$SERVER_CONF_FILE" > "$tmp" \
            && grep -q '^\[Interface\]' "$tmp" \
            && [[ "$(grep -cxF "#_Name = ${new}" "$tmp")" == 1 ]] \
            && ! grep -qxF "#_Name = ${old}" "$tmp" \
            && [[ "$(awk 'END { print NR }' "$tmp")" == "$(awk 'END { print NR }' "$SERVER_CONF_FILE")" ]] \
            && mv -f -- "$tmp" "$SERVER_CONF_FILE"; then
            chmod 600 "$SERVER_CONF_FILE"
        else
            rc=1
            [[ -n "$tmp" ]] && rm -f "$tmp"
            log_error "Could not write the new name to $SERVER_CONF_FILE."
        fi
    fi
    if (( rc != 0 )); then
        for (( j = ${#moved[@]} - 1; j >= 0; j-- )); do
            i=${moved[j]}
            mv -T -- "${dsts[i]}" "${srcs[i]}" || stuck+=("${dsts[i]}")
        done
    fi
    trap - INT TERM HUP
    eval "$traps"
    exec {lock_fd}>&-
    if (( rc != 0 )); then
        if (( ${#stuck[@]} )); then
            _JSON_ERR="rename failed, rollback incomplete: ${stuck[*]}"
            log_error "The rename failed and not every file went back to the name '$old': ${stuck[*]}. In $SERVER_CONF_FILE the client is still '$old': move these files back by hand (mv)."
        else
            _JSON_ERR="rename failed, nothing changed"
            log_error "The rename failed. The files are back, client '$old' is unchanged."
        fi
        return 1
    fi

    log "Client '$old' renamed to '$new' (files moved: ${#srcs[@]}). Keys, address and client config are the same, no need to apply the configuration."
    _warn_android_name_len "$new"
    local _jconf=null _jqr=null _juri=null _jexp=null _jexperr=null _jv=""
    [[ -f "$cdir/${new}.conf" ]] && _jconf="\"$(json_escape "$cdir/${new}.conf")\""
    [[ -f "$cdir/${new}.png" ]] && _jqr="\"$(json_escape "$cdir/${new}.png")\""
    [[ -f "$cdir/${new}.vpnuri" ]] && _juri="\"$(json_escape "$cdir/${new}.vpnuri")\""
    # The same canonical stamp form as list, expiry and the cron job use. A stamp
    # that exists but cannot be read is expires_at_error, as in list, not
    # "permanent".
    if [[ -e "$edir/$new" || -L "$edir/$new" ]]; then
        if [[ -f "$edir/$new" ]] && _jv=$(cat "$edir/$new" 2>/dev/null) \
            && [[ "$_jv" =~ ^(0|[1-9][0-9]*)$ && ${#_jv} -le 15 ]]; then
            _jexp="$_jv"
        else
            _jexperr='"unreadable"'
            log_warn "The expiry stamp of client '$new' was moved but cannot be read. Set the expiry again with expiry $new set <duration> or clear it with expiry $new clear."
        fi
    fi
    json_out "{\"command\":\"rename\",\"ok\":true,\"old\":\"$(json_escape "$old")\",\"new\":\"$(json_escape "$new")\",\"conf\":$_jconf,\"qr\":$_jqr,\"vpnuri\":$_juri,\"expires_at\":$_jexp,\"expires_at_error\":$_jexperr}"
    return 0
}

usage() {
    # C1: explicit help (rc=0) -> stdout + exit 0; usage error (rc!=0, default)
    # -> stderr + exit 1. Explicit-help callers pass 0, error callers omit the
    # argument (get 1).
    local _rc="${1:-1}"
    if [[ "$_rc" -ne 0 && "${JSON_OUTPUT:-0}" -eq 1 ]]; then
        # --json + usage error: the bot has no use for help text, and the
        # exec >&2 below would hijack stdout away from the emergency JSON
        # guard (exec moves the fd for the whole process, and the guard
        # fires LATER, on EXIT). The cause is already on stderr.
        _JSON_ERR="${_JSON_ERR:-invalid usage (unknown option or command)}"
        exit "$_rc"
    fi
    [[ "$_rc" -ne 0 ]] && exec >&2
    echo ""
    echo "AmneziaWG management script (v${SCRIPT_VERSION})"
    echo "=============================================="
    echo "Usage: $0 [OPTIONS] <COMMAND> [ARGUMENTS]"
    echo ""
    echo "Options:"
    echo "  -h, --help            Show this help"
    echo "  -v, --verbose         Verbose output (for list command)"
    echo "  --no-color            Disable colored output"
    echo "  --json                Machine-readable JSON output (most commands; details in ADVANCED.en.md)"
    echo "                        ENV AWG_STRICT_CONFIRM=1: non-TTY run without --yes is refused (rc 1)"
    echo "  --expires=DURATION    Expiry time for add (1h, 12h, 1d, 7d, 30d, 4w)"
    echo "  --conf-dir=PATH       Specify AWG directory (default: $AWG_DIR)"
    echo "  --server-conf=PATH    Specify server config file"
    echo "  --apply-mode=MODE     syncconf (default) or restart (bypass kernel panic)"
    echo "  --psk                 (add only) give the client a PresharedKey even if the"
    echo "                        server was installed with --no-psk (by default every new client has one)"
    echo "  --no-psk              (add only) create the client without a PresharedKey"
    echo "  --allowed-ips=LIST    (add only) per-client AllowedIPs - comma-separated CIDRs;"
    echo "                        without the flag the server-wide routing mode is used"
    echo "  --reset-routes        (regen only) reset client AllowedIPs to the current"
    echo "                        global routing mode (Issue #170)"
    echo "  --yes                 Skip confirm prompts (equivalent to ENV AWG_YES=1)"
    echo "  --carrier=NAME        (diagnose only) compare AWG params against carrier profile"
    echo "                        Available: beeline_msk yota_msk tele2_msk tele2_krasnoyarsk"
    echo "                                   tattelecom megafon_regions tmobile_us"
    echo "                        Exit code: 1 only on FAIL or unknown carrier (WARN -> 0)"
    echo ""
    echo "Commands:"
    echo "  add <name> [name2 ...]       Add client(s). --expires applies to all"
    echo "  remove <name> [name2 ...]    Remove client(s)"
    echo "  list [-v] [--json]    List clients (--json: machine-readable, includes client_ipv6)"
    echo "  stats [--json]        Client traffic statistics"
    echo "  regen [name ...] [--reset-routes]  Regenerate client file(s), multiple names allowed"
    echo "  port <number>               Change the server UDP port (UFW, init, all clients regenerated); with the current port - fix an init left behind"
    echo "  exit-ip <IPv4|off>          The address client traffic leaves to the internet from (clients unchanged)"
    echo "  block-ru [on|off|update]    Block client access to Russian IPv4 addresses; no argument - show the state"
    echo "  modify <name> <p> <v> Modify a client parameter"
    echo "  rename <old> <new>          Rename a client: keys, address and client config stay the same"
    echo "  expiry <name> [set|extend <dur>|clear]  Client expiry without new keys: show it, set it"
    echo "                        from now, extend it from the current expiry, clear it"
    echo "  backup                Create a backup"
    echo "  restore [file]        Restore from backup"
    echo "  check | status        Check server status"
    echo "  diagnose [--carrier=N] Self-troubleshooting: kernel/sysctl/UFW + carrier comparison"
    echo "  show                  Show \`awg show\` status"
    echo "  qr <name> [--vpn]     The client's config QR code right in the terminal (for AmneziaWG);"
    echo "                        with --vpn - the vpn:// link QR (for Amnezia VPN)"
    echo "  restart               Restart AmneziaWG service"
    echo "  repair-module         Repair the kernel module after a kernel upgrade (alias: repair)"
    echo "                        (dkms autoinstall + modprobe + start awg-quick)"
    echo "  help                  Show this help"
    echo ""
    exit "$_rc"
}

# ==============================================================================
# Main logic
# ==============================================================================

if [[ -z "$COMMAND" ]]; then
    usage 1
fi
if [[ "$COMMAND" == "help" ]]; then
    usage "$HELP_EXIT_RC"
fi

check_dependencies || { _JSON_ERR="missing dependencies (diagnostics in stderr)"; exit 1; }
cd "$AWG_DIR" || die "Failed to change to $AWG_DIR"

# The client file layout key (D#436) is read once for every command: otherwise
# commands that do not load the init themselves (rename, qr) would look for a
# client without a .conf as if the server had no folder. A broken value is a
# refusal, as in the installer: taking 0 would silently put files in the wrong
# place, and restore would also rewrite the choice to 0. check and diagnose
# name it and go on.
CLIENTS_SUBDIR=$(_init_clients_subdir "$CONFIG_FILE")
if [[ "$CLIENTS_SUBDIR" == bad ]]; then
    CLIENTS_SUBDIR=0
    _cs_msg="The CLIENTS_SUBDIR line in $CONFIG_FILE is not parsed: it is unclear which folder holds the client files. The form is export CLIENTS_SUBDIR=1 (folder $AWG_DIR/clients) or export CLIENTS_SUBDIR=0, with no indent and no spaces. Fix the line and try again."
    if [[ "$COMMAND" == check || "$COMMAND" == diagnose ]]; then
        log_warn "$_cs_msg"
    else
        die "$_cs_msg"
    fi
fi
log "Running command '$COMMAND'..."
_cmd_rc=0
_br_refresh_helper || true

case $COMMAND in
    add)
        [[ ${#ARGS[@]} -eq 0 ]] && die "Client name not specified."

        # Make sure the amneziawg kernel module is loaded and awg-quick@awg0 is up.
        # Without it apply_config (awg syncconf) fails. See also 'manage repair-module'.
        # AWG_SKIP_APPLY=1 (offline/batch edit without apply): skip the module check —
        # apply_config will no-op anyway, and the command must work on a dev machine.
        if [[ "${AWG_SKIP_APPLY:-0}" != "1" ]]; then
            # rc=2 (module OK, service did not start) does not block add: the
            # config gets written and apply_config reports the failure itself.
            ensure_amneziawg_kernel_module; _mod_rc=$?
            if [[ "$_mod_rc" -eq 1 ]]; then
                die "amneziawg kernel module unavailable. Run 'manage repair-module' and try again."
            elif [[ "$_mod_rc" -eq 2 ]]; then
                log_warn "awg-quick@awg0 service is not active - the config will be written but may not be applied."
            fi
        fi

        # PresharedKey by default (D#371): CLIENT_PSK="auto" -> generate_client
        # makes a PSK via `awg genpsk`, a distinct one for each client in the batch.
        # No PSK: --no-psk, or NO_PSK=1 in the init (installed with --no-psk); --psk
        # turns it on over NO_PSK=1. Clients already issued are not affected.
        _add_psk=1
        if [[ "${CLI_ADD_NO_PSK:-0}" == "1" ]]; then
            _add_psk=0
        elif [[ "${CLI_ADD_PSK:-0}" != "1" ]]; then
            _saved_no_psk=$(NO_PSK=""; safe_load_config "$CONFIG_FILE" >/dev/null 2>&1; printf '%s' "${NO_PSK:-0}")
            [[ "$_saved_no_psk" == "1" ]] && _add_psk=0
        fi
        if (( _add_psk )); then
            export CLIENT_PSK="auto"
            log "PresharedKey will be generated for each new client."
        else
            unset CLIENT_PSK
            log "Clients are created without a PresharedKey (--no-psk or NO_PSK=1 in $CONFIG_FILE)."
        fi

        # Validate --expires ONCE before creating the first client. Otherwise a
        # bad format (--expires=bad) created permanent clients while
        # set_client_expiry failed silently per-client - a temporary client
        # quietly became permanent. A bad format now aborts before any change.
        # An empty --expires= (a bot with an empty variable) is refused on "the
        # flag was seen", like --allowed-ips= below: otherwise it silently
        # created a permanent client with ok:true - the same "temporary became
        # permanent".
        if [[ "${CLI_ADD_EXPIRES_SEEN:-0}" == "1" && -z "$EXPIRES_DURATION" ]]; then
            die "Empty --expires= - pass a duration (1h, 12h, 1d, 7d, 30d, 4w) or drop the flag."
        fi
        if [[ -n "$EXPIRES_DURATION" ]]; then
            parse_duration "$EXPIRES_DURATION" >/dev/null \
                || die "Invalid --expires='$EXPIRES_DURATION'. Use: 1h, 12h, 1d, 7d, 30d, 4w."
        fi

        # --allowed-ips (Issue #253): the client's own routes at creation -
        # instead of the "add, then modify" workaround.
        # Validated and normalized ONCE before creating the first client -
        # after the --expires pattern above: an invalid list must not create
        # clients with the global mode "halfway through the batch".
        # Gate on "the flag was seen", not on a non-empty value: an empty
        # --allowed-ips= must not silently fall back to the global mode - that
        # WIDENS the routes (a bot with an empty variable due to an upstream
        # bug would hand out broader access with ok:true). An empty value is
        # an input error; refuse it explicitly.
        if [[ "${CLI_ADD_ALLOWED_IPS_SEEN:-0}" == "1" ]]; then
            # A new library helper: on a half-updated server (fresh manage
            # next to an old awg_common.sh) it is missing - refuse explicitly,
            # the way modify does when awg_normalize_csv is absent (it
            # appeared in patch 5.27.1, which the MAJOR.MINOR check misses).
            command -v awg_validate_allowed_ips_list >/dev/null 2>&1 || {
                die "awg_common.sh is outdated: awg_validate_allowed_ips_list is missing. Update both halves to the same version."
            }
            [[ -n "$CLI_ADD_ALLOWED_IPS" ]] \
                || die "Empty --allowed-ips= - pass a CIDR list (e.g. 10.0.0.0/8, 192.168.0.0/16) or drop the flag."
            if ! awg_validate_allowed_ips_list "$CLI_ADD_ALLOWED_IPS"; then
                die "Invalid --allowed-ips='$CLI_ADD_ALLOWED_IPS'. Expected a comma-separated list of IPv4/IPv6 CIDRs (e.g. 10.0.0.0/8, 192.168.0.0/16)."
            fi
            _aip_cli=$(awg_normalize_csv "$CLI_ADD_ALLOWED_IPS")
            [[ -n "$_aip_cli" ]] || die "Normalizing --allowed-ips produced an empty value."
            CLI_ADD_ALLOWED_IPS="$_aip_cli"
            # The env contract of generate_client/render_client_config (like
            # CLIENT_PSK for --psk). Applies to every name in the batch, like
            # --expires.
            export CLIENT_ALLOWED_IPS="$CLI_ADD_ALLOWED_IPS"
            log "Custom AllowedIPs for new clients (--allowed-ips): $CLI_ADD_ALLOWED_IPS"
        fi

        _added=0
        _jr=()
        for _cname in "${ARGS[@]}"; do
            validate_client_name "$_cname" || { _cmd_rc=1; _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"invalid_name\"}"); continue; }

            if grep -qxF "#_Name = ${_cname}" "$SERVER_CONF_FILE"; then
                # _cmd_rc=1 - parity with remove ("No clients to remove") and
                # regen ("not found, skipping"): a no-op for this name must be
                # distinguishable via the exit code for automation (Issue #175).
                log_warn "Client '$_cname' already exists, skipping."
                _cmd_rc=1
                _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"exists\"}")
                continue
            fi

            # In batch mode each client gets its own PSK: reset to "auto"
            # so generate_client generates a new one every iteration.
            if (( _add_psk )); then
                export CLIENT_PSK="auto"
            fi

            # Stale artifacts of a same-named client from the past (the QR
            # may not regenerate if qrencode disappeared): without cleanup the
            # [[ -f ]] checks below would report someone else's old file as
            # fresh - both in the log and in JSON. The expiry stamp too: the
            # name is absent from awg0.conf, so the stamp is someone else's (a
            # former client, a restore), and without cleanup a permanent client
            # would inherit its deadline and cron would delete it at the old
            # stamp. For --expires the stamp is set below, after generate_client.
            # A failed stamp removal refuses this client: otherwise it would be
            # created with someone else's deadline while the reply said permanent.
            # The files and the stamp are removed under .awg_config.lock with the
            # name checked again: otherwise a parallel add of the same name or a
            # restore could have created the client, and we would erase its fresh
            # QR, vpn:// and deadline. The lock is released before
            # generate_client: it takes it itself, and flock is not re-entrant.
            _stale_stamp="${EXPIRY_DIR:-$AWG_DIR/expiry}/${_cname}"
            _stamp_state=ok
            exec {_stamp_lock_fd}>"${AWG_DIR}/.awg_config.lock"
            if ! flock -x -w 30 "$_stamp_lock_fd"; then
                _stamp_state=lock
            elif grep -qxF "#_Name = ${_cname}" "$SERVER_CONF_FILE"; then
                _stamp_state=exists
            else
                rm -f "$AWG_DIR/${_cname}.png" "$AWG_DIR/${_cname}.vpnuri" "$AWG_DIR/${_cname}.vpnuri.png" \
                    "$AWG_DIR/clients/${_cname}.png" "$AWG_DIR/clients/${_cname}.vpnuri" "$AWG_DIR/clients/${_cname}.vpnuri.png"
                if ! rm -f "$_stale_stamp" 2>/dev/null || [[ -e "$_stale_stamp" || -L "$_stale_stamp" ]]; then
                    _stamp_state=stuck
                fi
            fi
            exec {_stamp_lock_fd}>&-
            case "$_stamp_state" in
                exists)
                    log_warn "Client '$_cname' already exists, skipping."
                    _cmd_rc=1
                    _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"exists\"}")
                    continue ;;
                lock)
                    log_error "Could not acquire the configuration lock - client '$_cname' not created."
                    _cmd_rc=1
                    _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"error\"}")
                    continue ;;
                stuck)
                    log_error "Could not remove the old expiry stamp $_stale_stamp - client '$_cname' not created, it would otherwise inherit someone else's deadline."
                    _cmd_rc=1
                    _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"error\"}")
                    continue ;;
            esac

            log "Adding '$_cname'..."
            _warn_android_name_len "$_cname"
            if generate_client "$_cname"; then
                log "Client '$_cname' added."
                # Mention .png only if the QR was actually created (qrencode
                # may be absent) - symmetric to the .vpnuri check below.
                if [[ -f "$(awg_client_dir "$_cname")/${_cname}.png" ]]; then
                    log "Files: $(awg_client_dir "$_cname")/${_cname}.conf, $(awg_client_dir "$_cname")/${_cname}.png"
                else
                    log "Files: $(awg_client_dir "$_cname")/${_cname}.conf"
                fi
                if [[ -f "$(awg_client_dir "$_cname")/${_cname}.vpnuri" ]]; then
                    log "vpn:// URI: $(awg_client_dir "$_cname")/${_cname}.vpnuri"
                fi
                if [[ -n "$EXPIRES_DURATION" ]]; then
                    # The stamp is written under the config lock and only if it
                    # does not exist yet: the client is visible after
                    # generate_client, and expiry set may already have given it
                    # an expiry - that expiry is not overwritten. Under the same
                    # lock remove_client_expiry decides whether to drop the cron
                    # job, so a written stamp does not lose it.
                    _exp_set_rc=0 _exp_fd=""
                    if ! exec {_exp_fd}>"${AWG_DIR}/.awg_config.lock" || ! flock -x -w 30 "$_exp_fd"; then
                        _exp_set_rc=3
                    elif [[ -e "${EXPIRY_DIR:-$AWG_DIR/expiry}/${_cname}" || -L "${EXPIRY_DIR:-$AWG_DIR/expiry}/${_cname}" ]]; then
                        _exp_set_rc=2
                    else
                        set_client_expiry "$_cname" "$EXPIRES_DURATION" || _exp_set_rc=1
                    fi
                    [[ -n "$_exp_fd" ]] && exec {_exp_fd}>&-
                    if (( _exp_set_rc == 2 )); then
                        log_warn "Another command set the expiry of '$_cname' while it was being created - keeping it."
                    elif (( _exp_set_rc == 3 )); then
                        log_error "Client '$_cname' created, but the expiry is NOT set: the config lock was not taken. The client is permanent - set the expiry with expiry $_cname set $EXPIRES_DURATION."
                        _cmd_rc=1
                    elif (( _exp_set_rc == 0 )); then
                        install_expiry_cron || { log_error "Client '$_cname' created with an expiry, but the auto-removal cron was NOT installed - the expired client will not be removed automatically."; _cmd_rc=1; }
                    else
                        # Format is validated above, so this is a write failure
                        # (FS/permissions). The client exists and works but has NO
                        # auto-expiry - signal it so a temporary client does not
                        # silently stay permanent.
                        log_error "Client '$_cname' created, but expiry was NOT set (expiry write error). The client is permanent - set the expiry again or remove it."
                        _cmd_rc=1
                    fi
                fi
                ((_added++))
                # JSON success entry: qr/vpnuri are paths if the file really
                # exists at response time (generate_client reports success
                # even when QR/URI failed); expires_at is epoch or null.
                _jqr="null"; _juri="null"; _jexp="null"
                [[ -f "$(awg_client_dir "$_cname")/${_cname}.png" ]] && _jqr="\"$(json_escape "$(awg_client_dir "$_cname")/${_cname}.png")\""
                [[ -f "$(awg_client_dir "$_cname")/${_cname}.vpnuri" ]] && _juri="\"$(json_escape "$(awg_client_dir "$_cname")/${_cname}.vpnuri")\""
                if [[ -n "$EXPIRES_DURATION" ]]; then
                    _jexp_val=$(get_client_expiry "$_cname" 2>/dev/null) || _jexp_val=""
                    # The same canonical form list_clients and the expiry check
                    # use: otherwise three places would disagree on what a valid
                    # marker is, and a non-canonical number breaks strict parsing.
                    [[ "$_jexp_val" =~ ^(0|[1-9][0-9]*)$ && "${#_jexp_val}" -le 15 ]] && _jexp="$_jexp_val"
                fi
                # The applied AllowedIPs (maintainer request in Issue #253):
                # routes are read from the created .conf - the source of truth.
                # The value may differ from the flag argument: a full-tunnel
                # IPv4 list gets an IPv6 route added (the iOS rule). This spares a bot
                # its verification call after creation.
                _jaip="null"
                _jaip_val=$(sed -n '/^\[Peer\]/,$ s/^AllowedIPs[ \t]*=[ \t]*//p' "$(awg_client_dir "$_cname")/${_cname}.conf")
                if [[ -n "$_jaip_val" ]]; then
                    _jaip="\"$(json_escape "$_jaip_val")\""
                else
                    # We have just written the file, so an empty result is a
                    # read failure; it must not pass silently under ok:true,
                    # and the reason (sed's stderr) is not suppressed. The
                    # null ambiguity is disambiguated the same way
                    # expires_at_error does it in this very [Unreleased].
                    log_error "Failed to read the applied AllowedIPs of client '$_cname' from $(awg_client_dir "$_cname")/${_cname}.conf - the JSON carries allowed_ips:null."
                fi
                _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"created\",\"conf\":\"$(json_escape "$(awg_client_dir "$_cname")/${_cname}.conf")\",\"qr\":$_jqr,\"vpnuri\":$_juri,\"expires_at\":$_jexp,\"allowed_ips\":$_jaip}")
            else
                log_error "Error adding client '$_cname'."
                _cmd_rc=1
                _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"error\"}")
            fi
        done

        _japplied=false
        if [[ $_added -gt 0 ]]; then
            if [[ "${AWG_SKIP_APPLY:-0}" == "1" ]]; then
                apply_config
                log "Clients added: $_added. Apply deferred (AWG_SKIP_APPLY=1)."
            elif apply_config; then
                _japplied=true
                log "Clients added: $_added. Configuration applied."
            else
                log_error "Clients added: $_added, but apply_config failed. Config written but NOT applied to live interface. Check: systemctl status awg-quick@awg0"
                _cmd_rc=1
            fi
        fi
        if [[ "$JSON_OUTPUT" -eq 1 ]]; then
            _jrj=""
            [[ ${#_jr[@]} -gt 0 ]] && _jrj=$(IFS=,; printf '%s' "${_jr[*]}")
            _jok=false; [[ "$_cmd_rc" -eq 0 ]] && _jok=true
            json_out "{\"command\":\"add\",\"ok\":$_jok,\"added\":$_added,\"failed\":$(( ${#ARGS[@]} - _added )),\"applied\":$_japplied,\"results\":[$_jrj]}"
        fi
        # Hygiene: do not let CLIENT_PSK leak into later operations
        unset CLIENT_PSK
        # Hygiene: the same for CLIENT_ALLOWED_IPS (Issue #253)
        unset CLIENT_ALLOWED_IPS
        ;;

    remove)
        [[ ${#ARGS[@]} -eq 0 ]] && die "Client name not specified."

        # Validate all names before removing
        _valid_names=()
        _jr=()
        for _rname in "${ARGS[@]}"; do
            validate_client_name "$_rname" || { _cmd_rc=1; _jr+=("{\"name\":\"$(json_escape "$_rname")\",\"status\":\"invalid_name\"}"); continue; }
            if ! grep -qxF "#_Name = ${_rname}" "$SERVER_CONF_FILE"; then
                # _cmd_rc=1 (v5.21.0): a partial not-found used to give rc 0 -
                # asymmetric with add (exists -> rc 1) and regen (not-found ->
                # rc 1). Spec 3.4: 'remove a ghost' = partial success = rc 1.
                log_warn "Client '$_rname' not found, skipping."
                _cmd_rc=1
                _jr+=("{\"name\":\"$(json_escape "$_rname")\",\"status\":\"not_found\"}")
                continue
            fi
            _valid_names+=("$_rname")
        done

        if [[ ${#_valid_names[@]} -eq 0 ]]; then
            log_error "No clients to remove."
            _cmd_rc=1
        else
            # Confirmation
            if [[ ${#_valid_names[@]} -eq 1 ]]; then
                if ! confirm_action "remove" "client '${_valid_names[0]}'"; then exit 1; fi
            else
                if ! confirm_action "remove" "${#_valid_names[@]} clients"; then exit 1; fi
            fi

            # Ensure module is loaded before any mutations (apply_config / awg syncconf).
            # AWG_SKIP_APPLY=1 (offline/batch edit without apply): skip the module check —
            # apply_config will no-op anyway, and the command must work on a dev machine.
            if [[ "${AWG_SKIP_APPLY:-0}" != "1" ]]; then
                # rc=2 (module OK, service did not start) does not block remove -
                # symmetric with add: apply_config reports the failure itself.
                ensure_amneziawg_kernel_module; _mod_rc=$?
                if [[ "$_mod_rc" -eq 1 ]]; then
                    die "amneziawg kernel module unavailable. Run 'manage repair-module' and try again."
                elif [[ "$_mod_rc" -eq 2 ]]; then
                    log_warn "awg-quick@awg0 service is not active - the config will be written but may not be applied."
                fi
            fi

            _removed=0
            for _rname in "${_valid_names[@]}"; do
                log "Removing '$_rname'..."
                if remove_peer_from_server "$_rname"; then
                    # Files and the expiry stamp go under the lock and only while
                    # the name is still absent from the config: between dropping
                    # the peer and the cleanup a rename or add may have given the
                    # name to another client, whose files and expiry must stay.
                    # Same as the cron job.
                    _rm_cl=0; _expiry_cleanup_if_absent "$_rname" || _rm_cl=$?
                    if (( _rm_cl == 2 )); then
                        log_warn "The name '$_rname' is already taken by another client (rename or add during the removal): its files and expiry are kept."
                    elif (( _rm_cl != 0 )); then
                        # No lock: deleting blind is not allowed, another client
                        # may hold the name by now. Keep the files, name them, rc 1.
                        log_error "Client '$_rname' was removed from the server, but its files were not deleted: the config lock was not acquired. If client '$_rname' is not in list, delete them by hand: $(awg_client_dir "$_rname")/${_rname}.conf, .png, .vpnuri, .vpnuri.png, $KEYS_DIR/${_rname}.private, .public, ${EXPIRY_DIR:-$AWG_DIR/expiry}/${_rname}"
                        _cmd_rc=1
                    fi
                    log "Client '$_rname' removed."
                    ((_removed++))
                    _jr+=("{\"name\":\"$(json_escape "$_rname")\",\"status\":\"removed\"}")
                else
                    log_error "Error removing '$_rname'."
                    _cmd_rc=1
                    _jr+=("{\"name\":\"$(json_escape "$_rname")\",\"status\":\"error\"}")
                fi
            done

            _japplied=false
            if [[ $_removed -gt 0 ]]; then
                if [[ "${AWG_SKIP_APPLY:-0}" == "1" ]]; then
                    apply_config
                    log "Clients removed: $_removed. Apply deferred (AWG_SKIP_APPLY=1)."
                elif apply_config; then
                    _japplied=true
                    log "Clients removed: $_removed. Configuration applied."
                else
                    log_error "Clients removed: $_removed, but apply_config failed. Peers removed from config but may still be present on live interface. Check: systemctl status awg-quick@awg0"
                    _cmd_rc=1
                fi
            fi
        fi
        if [[ "$JSON_OUTPUT" -eq 1 ]]; then
            _jrj=""
            [[ ${#_jr[@]} -gt 0 ]] && _jrj=$(IFS=,; printf '%s' "${_jr[*]}")
            _jok=false; [[ "$_cmd_rc" -eq 0 ]] && _jok=true
            json_out "{\"command\":\"remove\",\"ok\":$_jok,\"removed\":${_removed:-0},\"failed\":$(( ${#ARGS[@]} - ${_removed:-0} )),\"applied\":${_japplied:-false},\"results\":[$_jrj]}"
        fi
        ;;

    list)
        list_clients || _cmd_rc=1
        ;;

    stats)
        stats_clients || _cmd_rc=1
        ;;

    regen)
        log "Regenerating config and QR files..."
        # Editing AWG_* in awgsetup_cfg.init after the install does not reach
        # clients (awg0.conf is the source of truth). That used to be silent (#196).
        warn_awg_init_drift
        # --reset-routes (Issue #170): pass the flag to regenerate_client via
        # ENV - a regular regen preserves per-client AllowedIPs, with the flag
        # every client gets the global routing mode from awgsetup_cfg.init.
        if [[ "${CLI_RESET_ROUTES:-0}" == "1" ]]; then
            export AWG_REGEN_RESET_ROUTES=1
            log "AllowedIPs of all regenerated clients will be reset to the global routing mode (--reset-routes)."
        fi
        _jr=()
        _regen_count=0
        _regen_total=0
        if [[ ${#ARGS[@]} -eq 0 ]]; then
            # No arguments — regenerate all clients (preserves prior behaviour).
            all_clients=$(grep '^#_Name = ' "$SERVER_CONF_FILE" | sed 's/^#_Name = //')
            if [[ -z "$all_clients" ]]; then
                # Empty list is a regular no-op: rc 0, regenerated=0 in JSON.
                log "No clients found."
            else
                while IFS= read -r cname; do
                    cname="${cname## }"; cname="${cname%% }"
                    [[ -z "$cname" ]] && continue
                    _regen_total=$((_regen_total + 1))
                    log "Regenerating '$cname'..."
                    if regenerate_client "$cname"; then
                        _regen_count=$((_regen_count + 1))
                        _jr+=("$(_regen_json_entry "$cname")")
                    else
                        log_warn "Regeneration error '$cname'"
                        _cmd_rc=1
                        _jr+=("{\"name\":\"$(json_escape "$cname")\",\"status\":\"error\"}")
                    fi
                done <<< "$all_clients"
                log "Regeneration completed."
            fi
        else
            # With arguments — process each name individually (parity with add/remove).
            # Until v5.11.5 only $CLIENT_NAME (=ARGS[0]) was read here, the rest were
            # silently dropped (Issue #70).
            _regen_total=${#ARGS[@]}
            for _cname in "${ARGS[@]}"; do
                validate_client_name "$_cname" || { _cmd_rc=1; _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"invalid_name\"}"); continue; }
                if ! grep -qxF "#_Name = ${_cname}" "$SERVER_CONF_FILE"; then
                    log_warn "Client '$_cname' not found, skipping."
                    _cmd_rc=1
                    _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"not_found\"}")
                    continue
                fi
                log "Regenerating '$_cname'..."
                if regenerate_client "$_cname"; then
                    _regen_count=$((_regen_count + 1))
                    _jr+=("$(_regen_json_entry "$_cname")")
                else
                    log_error "Regeneration error '$_cname'."
                    _cmd_rc=1
                    _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"error\"}")
                fi
            done
            if [[ $_regen_count -gt 0 ]]; then
                log "Regeneration completed. Processed: $_regen_count of ${#ARGS[@]}."
            fi
        fi
        if [[ "$JSON_OUTPUT" -eq 1 ]]; then
            _jrj=""
            [[ ${#_jr[@]} -gt 0 ]] && _jrj=$(IFS=,; printf '%s' "${_jr[*]}")
            _jok=false; [[ "$_cmd_rc" -eq 0 ]] && _jok=true
            _jreset=false; [[ "${CLI_RESET_ROUTES:-0}" == "1" ]] && _jreset=true
            # regen does not change server state (keys and IPs are reused,
            # no apply needed) - the envelope has no applied field on purpose.
            json_out "{\"command\":\"regen\",\"ok\":$_jok,\"regenerated\":$_regen_count,\"failed\":$(( _regen_total - _regen_count )),\"reset_routes\":$_jreset,\"results\":[$_jrj]}"
        fi
        ;;

    modify)
        [[ -z "$CLIENT_NAME" ]] && die "Client name not specified."
        validate_client_name "$CLIENT_NAME" || { _JSON_ERR="invalid client name"; exit 1; }
        if modify_client "$CLIENT_NAME" "$PARAM" "$VALUE"; then
            # modify edits ONLY the client config (DNS/Endpoint/AllowedIPs/PersistentKeepalive):
            # server state does not change, no apply needed - the envelope has
            # no applied field on purpose (symmetry with regen).
            # qr/vpnuri - as in add: a path if the file exists at response time.
            # modify removes the previous copies before the .conf edit, so a path
            # leads to a file built in this run (unless a parallel operation
            # touched the same client), and null means there is no current file.
            _jqr="null"; _juri="null"
            [[ -f "$(awg_client_dir "$CLIENT_NAME")/${CLIENT_NAME}.png" ]] && _jqr="\"$(json_escape "$(awg_client_dir "$CLIENT_NAME")/${CLIENT_NAME}.png")\""
            [[ -f "$(awg_client_dir "$CLIENT_NAME")/${CLIENT_NAME}.vpnuri" ]] && _juri="\"$(json_escape "$(awg_client_dir "$CLIENT_NAME")/${CLIENT_NAME}.vpnuri")\""
            json_out "{\"command\":\"modify\",\"ok\":true,\"name\":\"$(json_escape "$CLIENT_NAME")\",\"param\":\"$(json_escape "$PARAM")\",\"value\":\"$(json_escape "$VALUE")\",\"qr\":$_jqr,\"vpnuri\":$_juri}"
        else
            _cmd_rc=1
        fi
        ;;

    backup)
        if backup_configs; then
            _jsize=null
            if [[ -n "${LAST_BACKUP_PATH:-}" && -f "$LAST_BACKUP_PATH" ]]; then
                _jsize=$(stat -c%s "$LAST_BACKUP_PATH" 2>/dev/null) || _jsize=null
            fi
            json_out "{\"command\":\"backup\",\"ok\":true,\"path\":\"$(json_escape "${LAST_BACKUP_PATH:-}")\",\"size_bytes\":$_jsize}"
        else
            _cmd_rc=1
        fi
        ;;

    restore)
        if restore_backup "$CLIENT_NAME"; then # CLIENT_NAME is used as [file]
            _jclients=$(grep -c '^\[Peer\]' "$SERVER_CONF_FILE" 2>/dev/null) || _jclients=0
            _jkeys=false
            [[ -n "$(find "$KEYS_DIR" -maxdepth 1 -name '*.private' -print -quit 2>/dev/null)" ]] && _jkeys=true
            # clients = number of [Peer] blocks in the RESTORED server config
            # (spec 3.3: not files in clients/ - those can diverge).
            json_out "{\"command\":\"restore\",\"ok\":true,\"source\":\"$(json_escape "${_RESTORE_SOURCE:-}")\",\"applied\":true,\"rolled_back\":false,\"restored\":{\"server_conf\":true,\"clients\":$_jclients,\"keys\":$_jkeys}}"
        else
            _cmd_rc=1
            # Envelope on failure too: the bot needs to know whether a rollback
            # happened. error is human-readable text; decide by ok/rc.
            if [[ "$JSON_OUTPUT" -eq 1 ]]; then
                _jrb=false; [[ "${_RESTORE_ROLLED_BACK:-0}" == "1" ]] && _jrb=true
                _jrc=""
                if [[ "$_jrb" == true ]]; then
                    _jrc=',"rollback_complete":true'
                    [[ "${_RESTORE_ROLLBACK_COMPLETE:-1}" == "1" ]] || _jrc=',"rollback_complete":false'
                fi
                json_out "{\"command\":\"restore\",\"ok\":false,\"error\":\"$(json_escape "${_JSON_ERR:-restore failed (see stderr)}")\",\"source\":\"$(json_escape "${_RESTORE_SOURCE:-}")\",\"applied\":false,\"rolled_back\":$_jrb${_jrc},\"rc\":1}"
            fi
        fi
        ;;

    check|status)
        warn_awg_init_drift
        check_server || _cmd_rc=1
        ;;

    show)
        show_awg_status || _cmd_rc=1
        ;;

    qr)
        if [[ ${#ARGS[@]} -gt 1 ]]; then
            _JSON_ERR="qr takes one client name"
            log_error "$_JSON_ERR."
            _cmd_rc=1
        else
            show_client_qr "$CLIENT_NAME" "${CLI_QR_VPN:-0}" || _cmd_rc=1
        fi
        ;;

    exit-ip)
        change_exit_ip "$CLIENT_NAME" || exit 1
        ;;
    port)
        change_server_port "$CLIENT_NAME" || exit 1
        ;;
    block-ru)
        block_ru_cmd "${ARGS[@]}" || _cmd_rc=1
        ;;
    expiry)
        client_expiry_cmd "${ARGS[@]}" || _cmd_rc=1
        ;;
    rename)
        rename_client "${ARGS[@]}" || _cmd_rc=1
        ;;
    restart)
        log "Restarting service..."
        # Warn BEFORE confirm_action: with --yes/AWG_YES=1 there is no prompt, and
        # a non-interactive run can cut you off from the server just as well.
        awg_warn_interface_disruption
        if ! confirm_action "restart" "service"; then exit 1; fi
        # Verify kernel module is loaded before systemctl restart (mode=module-only —
        # the restart below starts the unit explicitly, so an extra start from ensure
        # would be redundant).
        ensure_amneziawg_kernel_module module-only \
            || die "amneziawg kernel module unavailable. Run 'manage repair-module' and try again."
        if ! systemctl restart awg-quick@awg0; then
            _JSON_ERR="service restart failed"
            log_error "Restart error."
            _log_service_status
            exit 1
        else
            # The interface has been recreated, so the device-parameter snapshot
            # must catch up with the config. Otherwise apply_config would compare
            # against a stale set and either warn for nothing or MISS a future
            # removal silently (if this restart is what added the parameter).
            awg_record_device_params
            log "Service restarted."
            _jactive=false
            systemctl is-active --quiet awg-quick@awg0 2>/dev/null && _jactive=true
            json_out "{\"command\":\"restart\",\"ok\":true,\"unit\":\"awg-quick@awg0\",\"active\":$_jactive}"
        fi
        ;;

    repair-module|repair)
        # Explicit user-facing command: after a kernel upgrade the module may
        # need a DKMS rebuild.
        log "Repairing amneziawg kernel module (may take up to 5 minutes — DKMS rebuild)..."
        # The PPA path with a new helper (v5.37.1+, track K): build, load and
        # configure through the helper, without ensure_amneziawg_kernel_module -
        # it would bypass the helper's refusals (unlocked dkms autoinstall, apt).
        _kmod_helper_class
        _kh_path=legacy
        case "$_KH_CLASS" in
            current)
                if [[ "$(id -u)" -ne 0 ]]; then
                    _JSON_ERR="repair-module needs root: sudo bash $0 repair-module"; log_error "$_JSON_ERR"
                    json_out "{\"command\":\"repair-module\",\"ok\":false,\"module_loaded\":null,\"service_active\":null,\"rc\":null,\"helper\":\"current\",\"path\":\"refused\",\"repair_rc\":null,\"finish_rc\":null,\"status_complete\":null,\"packages\":null,\"source\":null,\"fix_disabled\":null,\"kernels_without_module\":null,\"unfinished_without_module\":null,\"kernels_unknown\":null,\"running_module_on_disk\":null,\"running_headers\":null,\"error\":\"$(json_escape "$_JSON_ERR")\"}"
                    exit 1
                fi
                _kh_rc=0; _kmod_repair_via_helper || _kh_rc=$?
                if [[ "$_kh_rc" -ne 10 ]]; then
                    if [[ "$_kh_rc" -ne 0 ]]; then
                        _cmd_rc=1
                        if [[ "$JSON_OUTPUT" -eq 1 && "$_JSON_EMITTED" -eq 0 ]]; then
                            json_out "{\"command\":\"repair-module\",\"ok\":false,\"module_loaded\":null,\"service_active\":null,\"rc\":null,\"helper\":\"current\",\"path\":\"refused\",\"repair_rc\":null,\"finish_rc\":null,\"status_complete\":null,\"packages\":null,\"source\":null,\"fix_disabled\":null,\"kernels_without_module\":null,\"unfinished_without_module\":null,\"kernels_unknown\":null,\"running_module_on_disk\":null,\"running_headers\":null,\"error\":\"$(json_escape "${_JSON_ERR:-repair-module failed}")\"}"
                        fi
                    fi
                    _kh_path=helper
                fi ;;
            broken)
                _JSON_ERR="the module helper does not answer as expected"
                log_error "The helper $AWG_ENSURE_HELPER is there, but does not run or answers oddly. Nothing changed. Update it: sudo bash install_amneziawg_en.sh --repair-module (the installer checks admission itself)."
                json_out "{\"command\":\"repair-module\",\"ok\":false,\"module_loaded\":null,\"service_active\":null,\"rc\":null,\"helper\":\"broken\",\"path\":\"refused\",\"repair_rc\":null,\"finish_rc\":null,\"status_complete\":null,\"packages\":null,\"source\":null,\"fix_disabled\":null,\"kernels_without_module\":null,\"unfinished_without_module\":null,\"kernels_unknown\":null,\"running_module_on_disk\":null,\"running_headers\":null,\"error\":\"$(json_escape "$_JSON_ERR")\"}"
                exit 1 ;;
            *)
                # No helper or a known old one: classify here.
                _kmod_legacy_class
                if [[ "$_KL" == query ]]; then
                    _JSON_ERR="could not query dpkg"
                    log_error "Could not query dpkg about the module packages. Nothing changed, try again later."
                    json_out "{\"command\":\"repair-module\",\"ok\":false,\"module_loaded\":null,\"service_active\":null,\"rc\":null,\"helper\":\"$_KH_CLASS\",\"path\":\"refused\",\"repair_rc\":null,\"finish_rc\":null,\"status_complete\":null,\"packages\":null,\"source\":null,\"fix_disabled\":null,\"kernels_without_module\":null,\"unfinished_without_module\":null,\"kernels_unknown\":null,\"running_module_on_disk\":null,\"running_headers\":null,\"error\":\"$(json_escape "$_JSON_ERR")\"}"
                    exit 1
                fi
                if [[ "$_KL" == dkms ]]; then
                    log_warn "The module helper is outdated or missing: it does not fix the source for kernel 7.0. Update it: sudo bash install_amneziawg_en.sh --repair-module (if the installer admits this path). Now - the previous way of repair."
                fi ;;
        esac
        # The previous v5.37.0 path: the ARM prebuilt, the pinned 2.0, no
        # package, an old helper. The block below is not re-indented on purpose
        # (a diff that shows the change).
        if [[ "$_kh_path" == legacy ]]; then
        AWG_ALLOW_APT_IN_ENSURE=1 ensure_amneziawg_kernel_module full; _mod_rc=$?
        _jmod=true; _jsvc=false
        case "$_mod_rc" in
            0)
                _jsvc=true
                log "amneziawg kernel module repaired, awg-quick@awg0 service is active."
                ;;
            2)
                # Previously this case masqueraded as success: "service is
                # active" + exit 0 while the service was down (Issue #175).
                log_error "The kernel module is fine, but the awg-quick@awg0 service did NOT start."
                log_error "Diagnostics: systemctl status awg-quick@awg0; journalctl -u awg-quick@awg0 -n 50"
                _cmd_rc=1
                ;;
            *)
                _jmod=false
                log_error "Could not repair the kernel module. See log above; manual recovery may be required."
                _cmd_rc=1
                ;;
        esac
        if [[ "$JSON_OUTPUT" -eq 1 ]]; then
            _jok=false; [[ "$_cmd_rc" -eq 0 ]] && _jok=true
            # rc here = ensure_amneziawg_kernel_module code (0/1/2), not the exit code.
            # The helper's facts were not collected on this path - null, not false.
            json_out "{\"command\":\"repair-module\",\"ok\":$_jok,\"module_loaded\":$_jmod,\"service_active\":$_jsvc,\"rc\":$_mod_rc,\"helper\":\"$_KH_CLASS\",\"path\":\"legacy\",\"repair_rc\":null,\"finish_rc\":null,\"status_complete\":null,\"packages\":null,\"source\":null,\"fix_disabled\":null,\"kernels_without_module\":null,\"unfinished_without_module\":null,\"kernels_unknown\":null,\"running_module_on_disk\":null,\"running_headers\":null}"
        fi
        fi
        ;;

    diagnose)
        diagnose_server || _cmd_rc=1
        ;;

    # No help) branch here on purpose: every path that sets COMMAND="help"
    # (-h/--help, unknown option, positional help) is intercepted BEFORE the
    # dispatcher by the early `usage` (which terminates the process via exit).

    *)
        log_error "Unknown command: '$COMMAND'"
        _cmd_rc=1
        usage
        ;;
esac

log "Management script finished."
exit $_cmd_rc
