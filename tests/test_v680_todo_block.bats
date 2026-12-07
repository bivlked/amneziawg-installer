#!/usr/bin/env bats
# D#224 - the installer ends with a "left to do by hand" block.
#
# A warning that asks the user to act is called as `_AWG_TODO=1 log_warn "..."`
# (a reissue: `_AWG_TODO=${_AWG_HAS_CLIENTS:-0}`). The installer's log_warn then
# also appends the line to $AWG_DIR/.pending-actions, and step99_finish prints
# the list once, numbered and without repeats, before the last line. The list is
# a file because the install runs in three processes across two reboots.
#
# The real functions are lifted out of both installers with awk; log_msg is a
# stub that prints the level and the text.

RU="$BATS_TEST_DIRNAME/../install_amneziawg.sh"
EN="$BATS_TEST_DIRNAME/../install_amneziawg_en.sh"
LIB_RU="$BATS_TEST_DIRNAME/../awg_common.sh"
LIB_EN="$BATS_TEST_DIRNAME/../awg_common_en.sh"

setup() { T=$(mktemp -d); }
teardown() { rm -rf "$T"; }

_fn() { awk -v n="$1" 'index($0, n"() {") == 1 {p=1} p {print} p && /^\}/ {exit}' "$2"; }
_line() { grep -m1 "^$1() " "$2"; }
# _marks <pattern> <file>: code lines (not comments) carrying <pattern>
_marks() { grep -v '^[[:space:]]*#' "$2" | grep -cF "$1"; }

# _run <installer> <snippet>: run <snippet> with the installer's log_warn,
# log, _awg_todo_add and _awg_todo_report.
_run() {
    local f="$1" snippet="$2" defs
    defs="$(_line log "$f")
$(_line log_warn "$f")
$(_fn _awg_todo_add "$f")
$(_fn _awg_todo_report "$f")"
    run bash -c "
        set -u
        log_msg() { printf '%s %s\n' \"\$1\" \"\$2\"; }
        LOG_FILE=/x/install.log
        $defs
        $snippet"
}

@test "todo: a marked warning is shown and recorded, an unmarked one only shown" {
    for f in "$RU" "$EN"; do
        rm -f "$T/p"
        _run "$f" "AWG_TODO_FILE='$T/p'
            _AWG_TODO=1 log_warn 'do this: sudo ufw enable'
            log_warn 'just so you know'
            _AWG_TODO=0 log_warn 'not this one either'
            log_warn 'and the mark does not stick'"
        [ "$status" -eq 0 ]
        [[ "$output" == *"WARN do this: sudo ufw enable"* ]]
        [[ "$output" == *"WARN just so you know"* ]]
        [ "$(cat "$T/p")" = "do this: sudo ufw enable" ] || { echo "$f: $(cat "$T/p")"; return 1; }
    done
}

@test "todo: without AWG_TODO_FILE (uninstall, repair, guard) nothing is written anywhere" {
    for f in "$RU" "$EN"; do
        _run "$f" "cd '$T'; _AWG_TODO=1 log_warn 'do this'; AWG_TODO_FILE=''; _AWG_TODO=1 log_warn 'and this'; ls -A"
        [ "$status" -eq 0 ]
        [[ "$output" == *"WARN do this"* && "$output" == *"WARN and this"* ]]
        [ "$(ls -A "$T")" = "" ] || { echo "$f: $(ls -A "$T")"; return 1; }
    done
}

@test "todo: a reissue is recorded only when clients are out" {
    for f in "$RU" "$EN"; do
        rm -f "$T/p"
        _run "$f" "AWG_TODO_FILE='$T/p'
            _AWG_TODO=\${_AWG_HAS_CLIENTS:-0} log_warn 'regen: none yet, unset'
            _AWG_HAS_CLIENTS=0; _AWG_TODO=\${_AWG_HAS_CLIENTS:-0} log_warn 'regen: none yet'
            _AWG_HAS_CLIENTS=1; _AWG_TODO=\${_AWG_HAS_CLIENTS:-0} log_warn 'regen: clients are out'"
        [ "$status" -eq 0 ]
        [ "$(cat "$T/p")" = "regen: clients are out" ] || { echo "$f: $(cat "$T/p")"; return 1; }
    done
}

@test "todo: the block is numbered, keeps the order, drops repeats and blank lines" {
    for f in "$RU" "$EN"; do
        printf '%s\n' "first: regen" "" "second: ufw enable" "first: regen" "third: --ipopts-guard" "second: ufw enable" > "$T/p"
        _run "$f" "AWG_TODO_FILE='$T/p'; _awg_todo_report"
        [ "$status" -eq 0 ]
        items=$(printf '%s\n' "$output" | grep -E '^WARN +[0-9]+\. ')
        [ "$items" = "WARN   1. first: regen
WARN   2. second: ufw enable
WARN   3. third: --ipopts-guard" ] || { echo "$f: $output"; return 1; }
        # a heading names the log, and it comes first
        [ "$(printf '%s\n' "$output" | head -1 | grep -c '/x/install.log')" = "1" ]
    done
}

@test "todo: no file, an empty file or no AWG_TODO_FILE print no block" {
    for f in "$RU" "$EN"; do
        _run "$f" "AWG_TODO_FILE='$T/none'; _awg_todo_report; : > '$T/empty'; AWG_TODO_FILE='$T/empty'; _awg_todo_report; AWG_TODO_FILE=''; _awg_todo_report; echo END"
        [ "$status" -eq 0 ]
        [ "$output" = "END" ] || { echo "$f: $output"; return 1; }
    done
}

@test "wiring: initialize_setup sets the list before any step 0 warning and clears it only on a new run" {
    for f in "$RU" "$EN"; do
        body=$(_fn initialize_setup "$f")
        n_set=$(grep -n 'AWG_TODO_FILE="\$AWG_DIR/.pending-actions"' <<<"$body" | cut -d: -f1)
        n_clear=$(grep -n '\[\[ -f "\$STATE_FILE" \]\] || rm -f "\$AWG_TODO_FILE"' <<<"$body" | cut -d: -f1)
        n_clients=$(grep -n '_AWG_HAS_CLIENTS=1' <<<"$body" | cut -d: -f1)
        n_first=$(grep -n '_AWG_TODO=' <<<"$body" | head -1 | cut -d: -f1)
        n_cfg=$(grep -n 'if \[\[ -f "\$CONFIG_FILE" \]\]; then' <<<"$body" | head -1 | cut -d: -f1)
        [ -n "$n_set" ] && [ -n "$n_clear" ] && [ -n "$n_clients" ] && [ -n "$n_first" ] && [ -n "$n_cfg" ] \
            || { echo "$f: set=$n_set clear=$n_clear clients=$n_clients first=$n_first cfg=$n_cfg"; return 1; }
        (( n_set < n_clear && n_clear < n_cfg && n_clients < n_first ))
        # the file is set nowhere else: --uninstall, --repair-module, --ipopts-guard never write it
        [ "$(grep -c 'AWG_TODO_FILE=' "$f")" = "1" ]
        # the clients check reads the server config, not the settings file
        grep -q "grep -q '^\\\\\[Peer\\\\\]' \"\$SERVER_CONF_FILE\"" <<<"$body"
    done
}

@test "wiring: step99 prints the block before the last line, then removes the list" {
    for f in "$RU" "$EN"; do
        body=$(_fn step99_finish "$f")
        n_state=$(grep -n 'rm -f "\$STATE_FILE"' <<<"$body" | cut -d: -f1)
        n_rep=$(grep -n '^    _awg_todo_report$' <<<"$body" | cut -d: -f1)
        n_rm=$(grep -n 'rm -f "\$AWG_TODO_FILE"' <<<"$body" | cut -d: -f1)
        n_last=$(grep -n 'Установка полностью завершена\|Installation fully completed' <<<"$body" | cut -d: -f1)
        [ -n "$n_state" ] && [ -n "$n_rep" ] && [ -n "$n_rm" ] && [ -n "$n_last" ]
        (( n_state < n_rep && n_rep < n_rm && n_rm < n_last ))
    done
}

@test "sites: the manual actions are marked in both installers and both libraries, the same count" {
    local ru en
    for pair in "1:$RU:$EN" "0:$LIB_RU:$LIB_EN"; do
        IFS=: read -r inst a b <<<"$pair"
        ru=$(_marks '_AWG_TODO=1 log_warn "' "$a"); en=$(_marks '_AWG_TODO=1 log_warn "' "$b")
        [ "$ru" = "$en" ] || { echo "$a $ru vs $b $en"; return 1; }
        if [ "$inst" = 1 ]; then
            [ "$ru" -eq 11 ] || { echo "installer marks: $ru"; return 1; }
            [ "$(_marks '_AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "' "$a")" = 8 ]
            [ "$(_marks '_AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "' "$b")" = 8 ]
        else
            [ "$ru" -eq 2 ] || { echo "library marks: $ru"; return 1; }
        fi
    done
    # named actions, one line each, in RU
    for needle in 'regen --reset-routes' 'sudo ufw enable' '--ipopts-guard"' 'apt-get install ${meta_candidates[0]}' \
                  'apt-mark hold amneziawg-dkms amneziawg.' 'проверьте автозапуск вручную' 'rm -f $STATE_FILE"'; do
        grep -F -- "$needle" "$RU" | grep -q '_AWG_TODO=' || { echo "RU not marked: $needle"; return 1; }
    done
    for needle in 'regen --reset-routes' 'sudo ufw enable' '--ipopts-guard"' 'apt-get install ${meta_candidates[0]}' \
                  'apt-mark hold amneziawg-dkms amneziawg.' 'check autostart manually' 'rm -f $STATE_FILE"'; do
        grep -F -- "$needle" "$EN" | grep -q '_AWG_TODO=' || { echo "EN not marked: $needle"; return 1; }
    done
}

@test "library: a marked warning under manage is a plain warning (manage's log_warn ignores the mark)" {
    for lib in "$LIB_RU" "$LIB_EN"; do
        run bash -c "
            log_warn() { echo \"[WARN] \$1\"; }
            log() { :; }; log_error() { :; }; log_debug() { :; }
            AWG_TODO_FILE='$T/p'
            source '$lib' >/dev/null 2>&1
            _awg_home_dir() { echo /root/awg; }
            awg_jc_go_warn 125 1
            ls -A '$T'"
        [ "$status" -eq 0 ]
        [[ "$output" == *"[WARN]"*"122"* ]] || { echo "$lib: $output"; return 1; }
        [[ "$output" != *"p"$'\n'* && "${output##*$'\n'}" != "p" ]] || { echo "$lib wrote: $output"; return 1; }
    done
}
