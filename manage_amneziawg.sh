#!/bin/bash

# Проверка минимальной версии Bash
if [[ "${BASH_VERSINFO[0]}" -lt 4 ]]; then
    echo "ОШИБКА: Требуется Bash >= 4.0 (текущая: ${BASH_VERSION})" >&2; exit 1
fi

# ==============================================================================
# Скрипт для управления пользователями (пирами) AmneziaWG 3.x и 2.0
# Автор: @bivlked
# Версия: 6.8.0
# Дата: 2026-12-08
# Репозиторий: https://github.com/bivlked/amneziawg-installer
# ==============================================================================

# --- Безопасный режим и Константы ---
# shellcheck disable=SC2034
SCRIPT_VERSION="6.8.0"
set -o pipefail
# awg show раскрашивает подписи, если в окружении WG_COLOR_MODE=always, даже при
# выводе в канал. Тогда фильтр секретов не узнаёт «header protection key» и
# пропускает ключ в show и check, check ложно пишет «Параметры обфускации не
# обнаружены», а diagnose не находит jc/jmin/jmax, и проверка Jmin > Jmax видит 0
# и 0 и молча проходит. Цвет инструментам здесь не нужен, поэтому он выключен для
# всего скрипта.
export WG_COLOR_MODE=never
# В Debian su без дефиса, как и запуск из cron, оставляет PATH без каталогов sbin.
# Тогда sysctl и ufw, которые скрипт зовёт по имени, не находятся, и check ложно
# сообщает, что IP forwarding выключен, а UFW не установлен. Недостающие каталоги
# дописываются в конец, чтобы не перебить порядок, выбранный пользователем.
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
# Помощник модуля ядра и пути, которые смотрит repair-module (тесты подменяют
# эти три строки в копии скрипта; одно присваивание на строку).
AWG_ENSURE_HELPER=/usr/local/sbin/amneziawg-ensure-module
KMOD_MODULES_DIR=/lib/modules
KMOD_SYS_DIR=/sys/module
# Помощник защиты от CVE-2026-98432 (ставит установщик); тесты подменяют путь.
AWG_IPOPTS_HELPER=/usr/local/sbin/amneziawg-ipopts-guard
NO_COLOR=0
VERBOSE_LIST=0
JSON_OUTPUT=0
EXPIRES_DURATION=""
CLI_ADD_EXPIRES_SEEN=0
CLI_CARRIER=""

# --- Автоочистка временных файлов и директорий ---
# _manage_temp_dirs хранит mktemp -d пути для backup/restore.
# _awg_cleanup из awg_common.sh удаляет файлы (awg_mktemp), но не директории —
# поэтому здесь chained cleanup: сначала наши директории, потом библиотечный.
# Гарантирует что SIGINT во время backup_configs/restore_backup не оставит
# orphan /tmp/tmp.XXXX (audit).
_manage_temp_dirs=()

# Путь пишем в переменную по имени (printf -v), БЕЗ command substitution: при
# td=$(manage_mktempdir) append в _manage_temp_dirs уходил в сабшелл и терялся,
# а cleanup на INT/TERM/EXIT эти папки не удалял. Вызов:
# manage_mktempdir_var td || die ...
manage_mktempdir_var() {
    local __rv="$1" __d
    __d=$(mktemp -d) || return 1
    _manage_temp_dirs+=("$__d")
    printf -v "$__rv" '%s' "$__d"
}

_manage_cleaned=0
_manage_cleanup() {
    # Идемпотентно: на INT/TERM зовётся из сигнального обработчика, затем ещё раз
    # на EXIT - повтор должен быть no-op.
    [[ "$_manage_cleaned" -eq 1 ]] && return 0
    _manage_cleaned=1
    local d
    for d in "${_manage_temp_dirs[@]}"; do
        [[ -d "$d" ]] && rm -rf "$d"
    done
    type _awg_cleanup &>/dev/null && _awg_cleanup
    # Проба модуля третьей линии (restore в 3.1) убирает за собой сама и
    # оставляет запись, только если снять временный интерфейс не удалось.
    # Разбирать запись из общего каталога здесь не берёмся, но и промолчать о
    # возможном остатке на рабочем сервере нельзя.
    if [[ -e "${TMPDIR:-/tmp}/awg31probe.$$.iface" ]]; then
        log_warn "Проба модуля могла оставить временный интерфейс: найдите его так - ip link show type amneziawg | grep awgp$$ - и уберите: ip link del <имя>. Запись пробы: ${TMPDIR:-/tmp}/awg31probe.$$.iface"
    fi
}
# На INT/TERM раньше cleanup срабатывал, но скрипт НЕ завершался - выполнение шло
# дальше после прерванной команды, и cleanup повторялся на EXIT. Теперь сигнал =
# cleanup + явный выход 130/143. restore_backup на время destructive-фазы ставит
# СВОЙ INT/TERM-обработчик (с откатом), затем снимает его в _restore_cleanup.
_manage_on_signal() {
    _manage_cleanup
    exit "$1"
}

# ==============================================================================
# JSON-хелперы (v5.21.0)
# ==============================================================================
# Определены ДО установки EXIT-trap: _manage_on_exit зовёт _json_exit_guard,
# а тот - json_escape. Ранний выход (ошибка опций) без этих определений дал бы
# "command not found" вместо аварийного JSON.

# Побайтовая замена невалидного UTF-8 на U+FFFD. Именно замена, не iconv -c:
# молчаливая потеря байтов делает текст ошибки бессмысленным ровно тогда,
# когда он нужнее всего. iconv печатает валидный префикс до первого битого
# байта: префикс забираем, битый байт заменяем, хвост прогоняем снова.
# Вызывается только когда валидация уже провалилась - на валидном входе цена 0.
_json_utf8_sanitize() {
    local s="$1" out="" prefix
    local LC_ALL=C   # ${#} и ${:offset} должны считать БАЙТЫ, не символы
    while [[ -n "$s" ]]; do
        if printf '%s' "$s" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; then
            out+="$s"
            break
        fi
        # Сентинель X сохраняет хвостовые \n префикса ($() их режет).
        prefix=$(printf '%s' "$s" | iconv -f UTF-8 -t UTF-8 2>/dev/null; printf X)
        prefix="${prefix%X}"
        out+="${prefix}"$'\xEF\xBF\xBD'
        s="${s:$(( ${#prefix} + 1 ))}"
    done
    printf '%s' "$out"
}

# Экранирование строки для безопасного включения в JSON. Помимо базовых
# \\ \" \n \r \t экранирует ВСЕ управляющие C0 (0x01-0x1F) как \u00XX - jq
# отвергает сырой ESC/BEL (тот же класс, что ESC-баг vpn:// в v5.20.0), а
# аварийный путь кормит сюда произвольный текст ошибок и пути из --conf-dir.
# Битый UTF-8 -> U+FFFD. NUL не обрабатываем: bash-переменная его не донесёт.
json_escape() {
    local s="$1"
    # Fork-free fast-path через printf %q: чистые строки (имена, IP, наши
    # статус-литералы, включая валидную кириллицу) %q возвращает как есть -
    # iconv-спавн не нужен (важно для list/stats: сотни вызовов за прогон).
    # Битые байты и C0 %q ВСЕГДА квотит ($'...') -> уходят на iconv-проверку.
    # Ложное срабатывание (пробелы/скобки) стоит одной дешёвой валидации.
    # НЕ подходит как детектор сам по себе: сравнение длин символы==байты
    # битый UTF-8 пропускает (каждый битый байт считается «символом»).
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
    # Редкий путь: остальные C0 (после замен выше \n\r\t уже двухсимвольные).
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

# Единственная точка печати JSON в stdout. Правило контракта: при --json
# stdout содержит РОВНО ОДИН JSON-документ, включая любой провал.
_JSON_EMITTED=0
_JSON_ERR=""
json_out() {
    [[ "${JSON_OUTPUT:-0}" -eq 1 ]] || return 0
    [[ "$_JSON_EMITTED" -eq 1 ]] && return 0    # защита от двойной эмиссии
    _JSON_EMITTED=1
    printf '%s\n' "$1"
}

# Аварийная эмиссия на EXIT: любой путь выхода с rc!=0, не напечатавший свой
# конверт (die, голый exit, отказ strict-confirm, сигнал, ошибка usage),
# оставляет боту {"command","ok":false,"error","rc"} вместо пустого stdout.
# rc приходит АРГУМЕНТОМ: guard зовётся из _manage_on_exit, и читать $? здесь
# уже поздно. Поле error - человекочитаемый текст (может быть локализован),
# машинные решения бот принимает по ok/rc/status.
_json_exit_guard() {
    local rc="$1"
    [[ "${JSON_OUTPUT:-0}" -eq 1 && "$_JSON_EMITTED" -eq 0 && "$rc" -ne 0 ]] || return 0
    # show/diagnose вне JSON-контракта (--json задокументированно не поддержан):
    # их человеческий вывод уже ушёл в stdout, аварийный объект сверху дал бы
    # смешанный поток вместо "ровно одного документа".
    case "${COMMAND:-}" in show|diagnose) return 0 ;; esac
    json_out "{\"command\":\"$(json_escape "${COMMAND:-}")\",\"ok\":false,\"error\":\"$(json_escape "${_JSON_ERR:-command failed}")\",\"rc\":$rc}"
}

# ЕДИНСТВЕННЫЙ обработчик EXIT. Guard живёт здесь, а НЕ внутри идемпотентного
# _manage_cleanup: сигнальный путь зовёт cleanup напрямую (в тот момент $? ещё
# не 130/143 - guard соврал бы rc), а повторный вызов cleanup на EXIT упирается
# в _manage_cleaned=1 (guard после этой проверки не выполнился бы вовсе).
# Здесь же rc честный на всех путях, включая exit 130/143 из сигнальных хуков.
_manage_on_exit() {
    local rc=$?
    _json_exit_guard "$rc"
    _manage_cleanup
}
trap _manage_on_exit EXIT
trap '_manage_on_signal 130' INT
trap '_manage_on_signal 143' TERM

# Путь годится в строку cron, в sed s|...| и в юнит systemd: абсолютный,
# только латиница, цифры и . _ - /, без // и без компонентов . и ..; конечный /
# снимает вызывающий. Функция одна и та же во всех шести скриптах.
_awg_dir_syntax_ok() {
    local p="${1-}"
    [[ "$p" =~ ^/[A-Za-z0-9._/-]+$ ]] || return 1
    [[ "$p" != *//* && "$p" != */ ]] || return 1
    [[ "/$p/" != */./* && "/$p/" != */../* ]] || return 1
    return 0
}

# Указатель рабочей папки нестандартной установки: обычный файл владельца
# процесса, без записи группы и других, ровно одна строка с путём к
# существующей папке (не символической ссылке). Значение не исполняется.
# Нет файла - пустой stdout и код 0; испорчен - код 1 и причина в stdout.
# Функция одна и та же во всех шести скриптах.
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

# --- Обработка аргументов ---
COMMAND=""
HELP_EXIT_RC=0   # C1: 0 = явный help (exit 0); ставится в 1 для ошибок использования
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
            # Только запоминаем; валидация - ПОСЛЕ цикла (см. ниже): внутри
            # цикла --json мог быть ещё не разобран ('add x --apply-mode=bad
            # --json'), и аварийный JSON-guard молчал бы при ошибке здесь.
            _CLI_APPLY_MODE="${1#*=}"
            shift ;;
        --psk)             CLI_ADD_PSK=1; shift ;;
        --no-psk)          CLI_ADD_NO_PSK=1; shift ;;
        --allowed-ips=*)   CLI_ADD_ALLOWED_IPS="${1#*=}"; CLI_ADD_ALLOWED_IPS_SEEN=1; shift ;;
        --reset-routes)    CLI_RESET_ROUTES=1; shift ;;
        --yes)             CLI_YES=1; shift ;;
        --carrier=*)       CLI_CARRIER="${1#*=}"; shift ;;
        --vpn)             CLI_QR_VPN=1; shift ;;
        --*)               echo "Неизвестная опция: $1" >&2; for _rest in "$@"; do [[ "$_rest" == "--json" ]] && JSON_OUTPUT=1; done; COMMAND="help"; HELP_EXIT_RC=1; break ;;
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

# Канонизация алиасов (контракт 3.2): бот не должен разбирать, как его набрали.
# Диспетчер ниже матчит оба написания, поэтому канонизация безопасна и для
# человеческого пути.
case "$COMMAND" in
    status) COMMAND="check" ;;
    repair) COMMAND="repair-module" ;;
esac

# --vpn нужен только qr: с другой командой он молча ничего бы не значил.
if [[ "${CLI_QR_VPN:-0}" == "1" && "$COMMAND" != "qr" && "$COMMAND" != "help" ]]; then
    _JSON_ERR="--vpn работает только с командой qr"
    echo "$_JSON_ERR" >&2
    exit 1
fi

# --psk и --no-psk нужны только add: с другой командой (regen, list) они молча
# ничего бы не значили, а вместе противоречат друг другу.
if [[ "${CLI_ADD_PSK:-0}" == "1" || "${CLI_ADD_NO_PSK:-0}" == "1" ]] \
    && [[ "$COMMAND" != "add" && "$COMMAND" != "help" ]]; then
    _JSON_ERR="--psk и --no-psk работают только с командой add"
    echo "$_JSON_ERR" >&2
    exit 1
fi
if [[ "${CLI_ADD_PSK:-0}" == "1" && "${CLI_ADD_NO_PSK:-0}" == "1" ]]; then
    _JSON_ERR="--psk и --no-psk противоречат друг другу: оставьте один из флагов"
    echo "$_JSON_ERR" >&2
    exit 1
fi

# Валидация --apply-mode после разбора ВСЕХ опций (--json уже известен).
# Опечатка (--apply-mode=restrat) молча работала бы как syncconf - пользователь,
# обходящий проблему режимом restart, не узнал бы, что режим не применился.
if [[ -n "${_CLI_APPLY_MODE:-}" ]]; then
    case "$_CLI_APPLY_MODE" in
        syncconf|restart) export AWG_APPLY_MODE="$_CLI_APPLY_MODE" ;;
        *)
            _JSON_ERR="Недопустимое значение --apply-mode: '$_CLI_APPLY_MODE' (ожидается: syncconf или restart)"
            echo "$_JSON_ERR" >&2
            exit 1 ;;
    esac
fi

# Без --conf-dir рабочая папка берётся из указателя нестандартной установки
# (установщик с --conf-dir, #268), если он есть. help работает и при
# испорченном указателе, остальные команды останавливаются, а не идут в /root/awg.
if [[ "$CLI_CONF_DIR_SET" -eq 0 ]]; then
    if ! _awg_ptr=$(_awg_dir_read_pointer); then
        if [[ "$COMMAND" != "help" ]]; then
            _JSON_ERR="указатель рабочей папки испорчен"
            printf '%s\n' "Файл ${AWG_DIR_POINTER:-/etc/amneziawg-installer.dir}, где записана рабочая папка установки, испорчен (${_awg_ptr}). Исправьте его или укажите папку явно: --conf-dir=ПАПКА." >&2
            exit 1
        fi
        _awg_ptr=""
    fi
    [[ -n "$_awg_ptr" ]] && AWG_DIR="$_awg_ptr"
    unset _awg_ptr
fi

# Обновляем пути после возможного переопределения --conf-dir
CONFIG_FILE="$AWG_DIR/awgsetup_cfg.init"
KEYS_DIR="$AWG_DIR/keys"
COMMON_SCRIPT_PATH="$AWG_DIR/awg_common.sh"
LOG_FILE="$AWG_DIR/manage_amneziawg.log"

# ==============================================================================
# Функции логирования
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
        echo "[$ts] ERROR: Ошибка записи лога $LOG_FILE" >&2
    fi

    # WARN и ERROR в stderr (симметрия с install_amneziawg.sh:110+, важно
    # для CI/automation парсинга: stdout = «данные», stderr = «диагностика»).
    if [[ "$type" == "ERROR" || "$type" == "WARN" ]]; then
        printf "${color_start}%s${color_end}\n" "$entry" >&2
    elif [[ "${JSON_OUTPUT:-0}" -eq 1 ]]; then
        # В режиме --json stdout обязан содержать ТОЛЬКО JSON (jq/automation).
        # INFO/DEBUG уводим в stderr, иначе list/show/stats --json печатают INFO-строки
        # перед JSON и ломают парсинг (подтверждено на biHetzner).
        printf "${color_start}%s${color_end}\n" "$entry" >&2
    else
        printf "${color_start}%s${color_end}\n" "$entry"
    fi
}

log()       { log_msg "INFO" "$1"; }
log_warn()  { log_msg "WARN" "$1"; }
log_error() { log_msg "ERROR" "$1"; }
log_debug() { if [[ "$VERBOSE_LIST" -eq 1 ]]; then log_msg "DEBUG" "$1"; fi; }
# die дублирует сообщение в _JSON_ERR: аварийный JSON guard-а несёт
# осмысленный текст вместо дефолтного "command failed".
die()       { _JSON_ERR="$1"; log_error "$1"; exit 1; }

# ==============================================================================
# Утилиты
# ==============================================================================

is_interactive() { [[ -t 0 && -t 1 ]]; }

# Экранирование спецсимволов для sed (предотвращает command injection)
escape_sed() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//&/\\&}"
    s="${s//#/\\#}"
    s="${s////\\/}"
    printf '%s' "$s"
}

confirm_action() {
    # CLI флаг --yes или ENV AWG_YES=1 пропускают confirm-prompt — для скриптов,
    # cron, Ansible и интерактивных вызовов где явно подтвердили заранее.
    if [[ "${CLI_YES:-0}" == "1" || "${AWG_YES:-0}" == "1" ]]; then
        return 0
    fi
    if ! is_interactive; then
        # AWG_STRICT_CONFIRM=1 (opt-in, v5.21.0): неинтерактивный запуск без
        # явного --yes/AWG_YES=1 отклоняется вместо тихого согласия - защита
        # от destructive-команд из пайплайнов, где никто не смотрит на экран.
        # Дефолт 0 сохраняет прежнее поведение; строго строка "1", не "true".
        # ENV действует на один запуск и НЕ персистится в awgsetup_cfg.init.
        if [[ "${AWG_STRICT_CONFIRM:-0}" == "1" ]]; then
            _JSON_ERR="AWG_STRICT_CONFIRM=1: non-interactive run requires --yes"
            log_error "AWG_STRICT_CONFIRM=1: неинтерактивный запуск требует --yes (или AWG_YES=1). Действие отменено."
            return 1
        fi
        return 0
    fi
    local action="$1" subject="$2"
    read -rp "Вы действительно хотите $action $subject? [y/N]: " confirm < /dev/tty
    # Принимаем y/yes (регистронезависимо) + случайные пробелы/CR по краям.
    if [[ "$confirm" =~ ^[[:space:]]*[Yy]([Ee][Ss])?[[:space:]]*$ ]]; then
        return 0
    else
        _JSON_ERR="confirmation denied"
        log "Действие отменено."
        return 1
    fi
}

validate_client_name() {
    local name="$1"
    if [[ -z "$name" ]]; then log_error "Имя пустое."; return 1; fi
    if [[ ${#name} -gt 63 ]]; then log_error "Имя > 63 симв."; return 1; fi
    if ! [[ "$name" =~ ^[a-zA-Z0-9_-]+$ ]]; then log_error "Имя содержит недоп. символы."; return 1; fi
    return 0
}

# JSON-запись успешной перегенерации (v5.21.0). qr/vpnuri - пути, если файл
# существует на момент ответа. regenerate_client удаляет прежние до перезаписи
# .conf и пересобирает их best-effort: несобранный файл даёт null, а не путь к
# старой копии; гарантий свежести при параллельной операции контракт не даёт.
_regen_json_entry() {
    local name="$1" _jqr="null" _juri="null" _cd
    _cd=$(awg_client_dir "$name")
    [[ -f "$_cd/${name}.png" ]] && _jqr="\"$(json_escape "$_cd/${name}.png")\""
    [[ -f "$_cd/${name}.vpnuri" ]] && _juri="\"$(json_escape "$_cd/${name}.vpnuri")\""
    printf '%s' "{\"name\":\"$(json_escape "$name")\",\"status\":\"regenerated\",\"conf\":\"$(json_escape "$_cd/${name}.conf")\",\"qr\":$_jqr,\"vpnuri\":$_juri}"
}

# ==============================================================================
# Проверка зависимостей
# ==============================================================================

# Сверка совместимости awg_common.sh с этим скриптом. Файлы обновляются парой;
# если обновили только один, рассинхрон иначе всплывает как "command not found"
# в случайном месте (issue #183). Сверяем MAJOR.MINOR: расхождение в patch
# допускаем (в пределах minor ломающих изменений в библиотеку не вносим), а вот
# другой minor или библиотека без версии (старее этой проверки) = стоп.
_check_common_compat() {
    local have="${AWG_COMMON_VERSION:-}"
    local want="$SCRIPT_VERSION"
    # Сравниваем MAJOR и MINOR по отдельности как ЧИСЛА, а не через ${v%.*}
    # (тот схлопывал бы "5.20" и "5.9" в "5"). Формат X.Y.* с числовыми X.Y
    # обязателен: пустая/двухкомпонентная/нечисловая версия библиотеки не
    # проходит и приводит к die. Хвост после MINOR (patch, -rc1) игнорируется.
    local re='^([0-9]+)\.([0-9]+)\.'
    if [[ "$have" =~ $re ]]; then
        local have_mj="${BASH_REMATCH[1]}" have_mn="${BASH_REMATCH[2]}"
        if [[ "$want" =~ $re ]]; then
            [[ "$have_mj" == "${BASH_REMATCH[1]}" && "$have_mn" == "${BASH_REMATCH[2]}" ]] && return 0
        fi
    fi
    die "awg_common.sh (${have:-без версии}) несовместима с manage_amneziawg.sh ($want). Обнови обе половины под одну версию:
  wget -O $AWG_DIR/manage_amneziawg.sh https://raw.githubusercontent.com/bivlked/amneziawg-installer/v$want/manage_amneziawg.sh
  wget -O $COMMON_SCRIPT_PATH https://raw.githubusercontent.com/bivlked/amneziawg-installer/v$want/awg_common.sh
  chmod 700 $AWG_DIR/manage_amneziawg.sh $COMMON_SCRIPT_PATH"
}

check_dependencies() {
    log "Проверка зависимостей..."
    local ok=1

    if [[ ! -f "$CONFIG_FILE" ]]; then
        log_error "Не найден: $CONFIG_FILE"
        ok=0
    fi
    if [[ ! -f "$COMMON_SCRIPT_PATH" ]]; then
        log_error "Не найден: $COMMON_SCRIPT_PATH"
        ok=0
    fi
    if [[ ! -f "$SERVER_CONF_FILE" ]]; then
        log_error "Не найден: $SERVER_CONF_FILE"
        ok=0
    fi
    if [[ "$ok" -eq 0 ]]; then
        die "Не найдены файлы установки. Запустите install_amneziawg.sh."
    fi

    if ! command -v awg &>/dev/null; then die "'awg' не найден."; fi
    if ! command -v qrencode &>/dev/null; then log_warn "qrencode не найден (QR-коды не будут созданы)."; fi

    # Подключаем общую библиотеку.
    # Сбрасываем перед source, чтобы версию задавала ТОЛЬКО библиотека, а не
    # унаследованное окружение (иначе старая библиотека без переменной могла бы
    # ложно пройти проверку совместимости).
    unset AWG_COMMON_VERSION
    # shellcheck source=/dev/null
    source "$COMMON_SCRIPT_PATH" || die "Ошибка загрузки $COMMON_SCRIPT_PATH"
    _check_common_compat
    # Библиотека того же minor, но старше самозащиты от трассировки: без запасного
    # варианта каждая защищённая функция manage (list, stats, check, diagnose,
    # modify, вывод статуса службы) падала бы под bash -x с "command not found".
    # Запасной вариант повторяет библиотечный: без выключения трассировки строка
    # самозащиты вызывала бы функцию снова и снова.
    declare -F _awg_xtrace_guard >/dev/null || _awg_xtrace_guard() { local _xt=0 _rc=0; case $- in *x*) _xt=1; set +x ;; esac; "$@" || _rc=$?; if (( _xt )); then set -x; fi; return "$_rc"; }

    log "Зависимости OK."
}

# ==============================================================================
# Резервное копирование
# ==============================================================================

# _init_clients_subdir <init>: 1, если в init записано CLIENTS_SUBDIR=1, 0 - если
# ключа нет или он 0, и bad, если строка ключа есть, но значение не 0 и не 1.
# Файл читается в подоболочке тем же разбором, что у всех команд, и ключ из
# окружения в ответ не попадает.
_init_clients_subdir() {
    (unset CLIENTS_SUBDIR; safe_load_config "$1" >/dev/null 2>&1
     if [[ "${CLIENTS_SUBDIR:-}" == 1 ]]; then echo 1
     elif [[ -z "${CLIENTS_SUBDIR:-}" ]] && grep -qE '^[[:space:]]*(export[[:space:]]+)?CLIENTS_SUBDIR=' "$1" 2>/dev/null; then echo bad
     else echo 0; fi)
}

# _restore_client_dest <файл из clients/ архива> <папка клиентов>: куда его
# вернуть. Файлы клиентов - в папку клиентов, остальное (awgsetup_cfg.init) - в
# $AWG_DIR, как до 6.6.0.
_restore_client_dest() {
    # Серверный конфиг рядом с клиентами (--server-conf внутри $AWG_DIR) - на прежнее место.
    if [[ "$SERVER_CONF_FILE" == "$AWG_DIR/${1##*/}" ]]; then
        printf '%s\n' "$AWG_DIR/${1##*/}"
        return 0
    fi
    case "${1##*/}" in
        *.conf|*.png|*.vpnuri) printf '%s\n' "$2/${1##*/}" ;;
        *) printf '%s\n' "$AWG_DIR/${1##*/}" ;;
    esac
}

# Внутренняя функция: выполняет бэкап без захвата блокировки.
# Вызывается только из контекста, где .awg_backup.lock уже удерживается.
#
# Контракт обработки ошибок (v5.11.0 A1.1):
#   - Критичные артефакты (awg0.conf, CONFIG_FILE, server_*.key, клиентские
#     *.conf, $KEYS_DIR/*) — при ошибке cp возвращает 1 (не продолжает
#     молча). Повреждённый backup опаснее отсутствующего.
#   - Опциональные (QR *.png, *.vpnuri, expiry/, cron) — ошибка cp → log_warn,
#     продолжаем. Они восстанавливаются из конфига.
#   - Отсутствие глобов (клиентов нет) отличается от cp-failure через
#     compgen -G pre-check.
# По успеху устанавливает LAST_BACKUP_PATH (используется restore_backup
# для rollback snapshot).
_backup_configs_nolock() {
    # --no-prune: не удалять старые бэкапы после создания. Используется
    # pre-restore snapshot'ом: иначе при уже накопленных 10 бэкапах prune
    # обрезал бы самый старый, которым может оказаться именно выбранный для
    # восстановления файл (он лежит в той же папке $AWG_DIR/backups).
    # --snapshot: снимок перед restore. Файл ключа защиты заголовков (обычный
    # файл; ссылку или каталог restore отвергает до снимка) берётся как есть, без
    # проверки согласованности: откат обязан вернуть ровно то, что было, а
    # restore должен оставаться способом починить испорченный ключ.
    local no_prune=0 snapshot=0
    while [[ "${1:-}" == --* ]]; do
        case "$1" in
            --no-prune) no_prune=1 ;;
            --snapshot) snapshot=1 ;;
            *) break ;;
        esac
        shift
    done
    log "Создание бэкапа..."
    local bd="$AWG_DIR/backups"
    # Режим 700 только при создании: chmod на существующем каталоге с ACL
    # пересчитывает маску и гасит именованные записи (issue #256).
    if [[ ! -d "$bd" ]]; then
        mkdir -m 700 "$bd" || die "Ошибка mkdir $bd"
    fi
    local ts bf td
    # Миллисекундная точность в timestamp защищает от collision при rapid-fire
    # backup'ах (например, regen → backup → modify → backup в одной секунде).
    ts=$(date +%F_%H-%M-%S.%3N)
    bf="$bd/awg_backup_${ts}.tar.gz"
    # Файл на этом пути tar переписал бы, оставив ему прежние права.
    if [[ -e "$bf" || -L "$bf" ]]; then
        die "Путь бэкапа уже занят: $bf. Уберите этот файл или повторите позже."
    fi
    manage_mktempdir_var td || die "Ошибка создания временной директории"

    mkdir -p "$td/server" "$td/clients" "$td/keys"

    # Серверный конфиг (mandatory)
    if [[ -f "$SERVER_CONF_FILE" ]]; then
        if ! cp -a "$SERVER_CONF_FILE" "$td/server/"; then
            log_error "Не удалось сохранить $SERVER_CONF_FILE в бэкап."
            rm -rf "$td"
            return 1
        fi
    else
        log_warn "Серверный конфиг отсутствует ($SERVER_CONF_FILE) — в бэкап не попадёт."
    fi
    # Опциональные файлы рядом с awg0.conf (backup'ы от modify, и т.п.)
    if compgen -G "${SERVER_CONF_FILE}.*" > /dev/null; then
        cp -a "${SERVER_CONF_FILE}".* "$td/server/" 2>/dev/null || \
            log_warn "Не удалось сохранить ${SERVER_CONF_FILE}.* (некритично)."
    fi

    # Метаданные клиентов (mandatory)
    if [[ -f "$CONFIG_FILE" ]]; then
        if ! cp -a "$CONFIG_FILE" "$td/clients/"; then
            log_error "Не удалось сохранить $CONFIG_FILE в бэкап."
            rm -rf "$td"
            return 1
        fi
    fi
    # Файлы клиентов (*.conf - обязательно, *.png и *.vpnuri - по возможности,
    # их перевыпускают из конфигов) из $AWG_DIR и из $AWG_DIR/clients (D#436) в
    # один раздел clients/ архива, как до 6.6.0. Файлы одного клиента в обеих
    # папках - отказ: в архиве они слились бы в один комплект, а одинаковое имя
    # файла вторая копия молча затёрла бы.
    local _bd _bf _bn _nm
    for _bd in "$AWG_DIR" "$AWG_DIR/clients"; do
        for _bf in "$_bd"/*.conf "$_bd"/*.png "$_bd"/*.vpnuri; do
            [[ -e "$_bf" || -L "$_bf" ]] || continue
            _bn="${_bf##*/}"
            _nm="${_bn%.vpnuri.png}"; _nm="${_nm%.png}"; _nm="${_nm%.vpnuri}"; _nm="${_nm%.conf}"
            if [[ "$_bd" != "$AWG_DIR" ]] && awg_client_in_both "$_nm"; then
                log_error "Файлы клиента $_nm лежат и в $AWG_DIR, и в $AWG_DIR/clients - бэкап не создан. Оставьте одну копию и повторите."
                rm -rf "$td"
                return 1
            fi
            if [[ -e "$td/clients/$_bn" || -L "$td/clients/$_bn" ]]; then
                log_error "Файл $_bn есть и в $AWG_DIR, и в $AWG_DIR/clients - бэкап не создан. Оставьте одну копию и повторите."
                rm -rf "$td"
                return 1
            fi
            if [[ "$_bn" == *.conf ]]; then
                if ! cp -a "$_bf" "$td/clients/"; then
                    log_error "Не удалось сохранить клиентские *.conf в бэкап."
                    rm -rf "$td"
                    return 1
                fi
            else
                cp -a "$_bf" "$td/clients/" 2>/dev/null || \
                    log_warn "Не удалось сохранить $_bf (некритично)."
            fi
        done
    done

    # Ключи клиентов (critical если существуют)
    if compgen -G "$KEYS_DIR/*" > /dev/null; then
        if ! cp -a "$KEYS_DIR"/* "$td/keys/"; then
            log_error "Не удалось сохранить ключи клиентов ($KEYS_DIR) в бэкап."
            rm -rf "$td"
            return 1
        fi
    fi

    # Ключи сервера (mandatory если существуют)
    if [[ -f "$AWG_DIR/server_private.key" ]]; then
        if ! cp -a "$AWG_DIR/server_private.key" "$td/"; then
            log_error "Не удалось сохранить server_private.key в бэкап."
            rm -rf "$td"
            return 1
        fi
    fi
    if [[ -f "$AWG_DIR/server_public.key" ]]; then
        if ! cp -a "$AWG_DIR/server_public.key" "$td/"; then
            log_error "Не удалось сохранить server_public.key в бэкап."
            rm -rf "$td"
            return 1
        fi
    fi

    # Ключ защиты заголовков (3.1). На установке 3.1 он обязателен: без него бэкап
    # не восстановить в рабочий сервер. awg_hpk_ensure сверяет файл с awg0.conf и
    # восстанавливает потерянный файл из конфига; расхождение - отказ бэкапа с
    # названной причиной. Снимок перед restore берёт файл как есть (см. --snapshot).
    local _hpk _hpk_gen
    if ! _hpk=$(awg_hpk_path); then
        log_error "AWG_DIR не задан: ключ защиты заголовков в бэкап не попадёт."
        rm -rf "$td"
        return 1
    fi
    if (( snapshot )); then
        if [[ -f "$_hpk" && ! -L "$_hpk" ]] && ! cp -a "$_hpk" "$td/"; then
            log_error "Не удалось сохранить $_hpk в снимок."
            rm -rf "$td"
            return 1
        fi
    else
        # Проверка при любом маркере: испорченный маркер или маркер 2.0 при ключе в
        # awg0.conf дали бы архив, который restore потом отвергнет. Без ключа
        # awg_hpk_ensure только предупреждает, и бэкап идёт как раньше.
        if ! awg_hpk_ensure manage; then
            log_error "Ключ защиты заголовков не согласован с установкой (причина выше) - бэкап не создан: такой архив не восстановился бы."
            rm -rf "$td"
            return 1
        fi
        _hpk_gen=$(_awg_generation_from_init "$CONFIG_FILE") || _hpk_gen=""
        if [[ "$_hpk_gen" == "3.1" ]]; then
            if ! cp -a "$_hpk" "$td/" || ! chmod 600 "$td/server_hpk.key"; then
                log_error "Установка 3.1: ключ защиты заголовков ($_hpk) в бэкап не сохранён - бэкап не создан."
                rm -rf "$td"
                return 1
            fi
        fi
    fi

    # Expiry (critical — Unix epoch метки не восстановимы из других конфигов).
    # Потеря этих данных меняет поведение expiry-enforcement после restore.
    if [[ -d "${EXPIRY_DIR:-$AWG_DIR/expiry}" ]]; then
        if ! cp -a "${EXPIRY_DIR:-$AWG_DIR/expiry}" "$td/expiry"; then
            log_error "Не удалось сохранить expiry/ в бэкап."
            rm -rf "$td"
            return 1
        fi
    fi
    # Cron awg-expiry (critical — без него expiry-enforcement перестаёт работать).
    if [[ -f /etc/cron.d/awg-expiry ]]; then
        if ! cp -a /etc/cron.d/awg-expiry "$td/"; then
            log_error "Не удалось сохранить /etc/cron.d/awg-expiry в бэкап."
            rm -rf "$td"
            return 1
        fi
    fi

    # Архив рождается под umask 077: без ACL это 600, а при default ACL на
    # backups/ права задаёт ACL. chmod после tar сбросил бы её маску (issue #256).
    ( umask 077; tar -czf "$bf" -C "$td" . ) || { rm -rf "$td"; rm -f "$bf"; die "Ошибка tar $bf"; }
    log_debug "tar: архив создан $bf"
    rm -rf "$td"

    # Оставляем максимум 10 бэкапов (кроме режима --no-prune)
    if [[ "$no_prune" -eq 0 ]]; then
        find "$bd" -maxdepth 1 -name "awg_backup_*.tar.gz" -printf '%T@ %p\n' | \
            sort -nr | tail -n +11 | cut -d' ' -f2- | xargs -r rm -f || \
            log_warn "Ошибка удаления старых бэкапов"
    fi

    LAST_BACKUP_PATH="$bf"
    log "Бэкап создан: $bf"
}

backup_configs() {
    local backup_lockfile="${AWG_DIR}/.awg_backup.lock"
    local backup_lock_fd
    exec {backup_lock_fd}>"$backup_lockfile"
    if ! flock -x -w 30 "$backup_lock_fd"; then
        log_error "Таймаут ожидания блокировки backup (30 сек). Другая операция backup/restore уже запущена."
        exec {backup_lock_fd}>&-
        return 1
    fi
    # Дополнительно берём конфиг-лок: параллельный `manage add/remove` мог
    # изменить awg0.conf/keys МЕЖДУ копированием server/ и clients/ в tmpdir -
    # каждый файл в бэкапе цел (atomic mv), но набор рассинхронизирован
    # (peer-mismatch при restore). restore_backup держит оба лока - бэкап
    # должен делать так же. ВАЖНО: в restore _backup_configs_nolock вызывается
    # под уже взятым конфиг-локом - здесь лок берётся только для прямой
    # команды backup (flock non-reentrant, см. контракт в awg_common.sh).
    local config_lockfile="${AWG_DIR}/.awg_config.lock"
    local config_lock_fd
    exec {config_lock_fd}>"$config_lockfile"
    if ! flock -x -w 30 "$config_lock_fd"; then
        log_error "Таймаут ожидания блокировки конфига (30 сек)."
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

# Откат к pre-restore snapshot (v5.11.0 A5.1).
# Вызывается из restore_backup при любой ошибке после начала destructive ops.
# Извлекает snapshot из $1 и копирует файлы обратно в исходные пути, затем
# пытается запустить сервис. Не критично, если cp какого-то файла провалится:
# цель — вернуть систему в рабочее состояние best-effort, чтобы пользователь
# не остался без VPN.
_restore_do_rollback() {
    local _snap="$1"
    if [[ -z "$_snap" || ! -f "$_snap" ]]; then
        log_error "Rollback snapshot недоступен ($_snap) — требуется ручное восстановление."
        return 1
    fi
    log_warn "Откат к состоянию до restore ($(basename "$_snap"))..."
    local _rtd
    manage_mktempdir_var _rtd || {
        log_error "Не удалось создать tmpdir для отката. Ручное: tar -xzf $_snap -C /"
        return 1
    }
    if ! tar -xzf "$_snap" --no-same-owner --no-same-permissions -C "$_rtd" 2>/dev/null; then
        rm -rf "$_rtd"
        log_error "Не удалось распаковать rollback snapshot ($_snap). Ручное восстановление: tar -xzf $_snap -C <нужная папка>"
        return 1
    fi
    local _scdir _inc=0
    _scdir=$(dirname "$SERVER_CONF_FILE")
    # Клиентские файлы и ключи приводятся ровно к снимку, а не накладываются
    # поверх: restore уже заменил их набором из архива, и клиент из архива,
    # которого до restore не было, иначе остался бы рядом с прежними (при смене
    # поколения - профиль чужого поколения).
    # Конфиги и ключи клиентов снимок берёт целиком (сбой копирования - отказ
    # снимка), QR и vpnuri - по возможности, они перевыпускаются из конфигов.
    # Сбой копирования после удаления называется вслух: иначе откат молча
    # оставил бы пустой набор при rolled_back=true.
    if [[ -d "$_rtd/clients" ]]; then
        rm -f "$AWG_DIR"/*.conf "$AWG_DIR"/*.png "$AWG_DIR"/*.vpnuri 2>/dev/null
        [[ -L "$AWG_DIR/clients" ]] \
            || rm -f "$AWG_DIR"/clients/*.conf "$AWG_DIR"/clients/*.png "$AWG_DIR"/clients/*.vpnuri 2>/dev/null
        if compgen -G "$AWG_DIR/*.conf" >/dev/null || compgen -G "$AWG_DIR/*.png" >/dev/null \
            || compgen -G "$AWG_DIR/*.vpnuri" >/dev/null || compgen -G "$AWG_DIR/clients/*.conf" >/dev/null \
            || compgen -G "$AWG_DIR/clients/*.png" >/dev/null || compgen -G "$AWG_DIR/clients/*.vpnuri" >/dev/null; then
            log_error "Откат: не удалось убрать клиентские файлы из архива в $AWG_DIR - рядом с файлами из снимка остались лишние."
            _inc=1
        fi
    fi
    if [[ -d "$_rtd/keys" ]]; then
        rm -f "$KEYS_DIR"/* 2>/dev/null
        if compgen -G "$KEYS_DIR/*" >/dev/null; then
            log_error "Откат: не удалось убрать ключи клиентов из архива в $KEYS_DIR."
            _inc=1
        fi
    fi
    if compgen -G "$_rtd/server/*" >/dev/null && ! cp -a "$_rtd/server/"* "$_scdir/" 2>/dev/null; then
        log_error "Откат: серверный конфиг не возвращён в $_scdir. Он есть в снимке $_snap (каталог server/)."
        _inc=1
    fi
    # Файлы клиентов и метки срока - через awg_copy_inherit, как в restore
    # (issue #437): снимок распакован без ACL, и под umask 077 у root cp -a
    # дал бы им пустую маску, то есть отнял бы доступ, выданный через ACL.
    local _rf _dst _cf_bad=0 _cd_ok=1 _rcd="$AWG_DIR"
    if [[ -d "$_rtd/clients" ]]; then
        # Снимок снят с этого сервера до restore, поэтому раскладка файлов
        # клиентов в нём та, что была (D#436).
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
        log_error "Откат: клиентские файлы не возвращены в $_rcd. Они есть в снимке $_snap (каталог clients/)."
        _inc=1
    fi
    if compgen -G "$_rtd/keys/*" >/dev/null && ! cp -a "$_rtd/keys/"* "$KEYS_DIR/" 2>/dev/null; then
        log_error "Откат: ключи клиентов не возвращены в $KEYS_DIR. Они есть в снимке $_snap (каталог keys/)."
        _inc=1
    fi
    local _kf
    for _kf in server_private.key server_public.key; do
        if [[ -f "$_rtd/$_kf" ]] && ! cp -a "$_rtd/$_kf" "$AWG_DIR/" 2>/dev/null; then
            log_error "Откат: $_kf не возвращён в $AWG_DIR. Он есть в снимке $_snap."
            _inc=1
        fi
    done
    # Файл ключа защиты заголовков: как в снимке. restore не начинается, если на
    # месте ключа ссылка или каталог, поэтому здесь он либо обычный файл, либо его
    # нет. Нет в снимке - его положил restore, и он убирается; есть - возвращается
    # с правами 600 без перехода по ссылке на месте назначения.
    local _hpk
    if _hpk=$(awg_hpk_path 2>/dev/null); then
        if [[ -f "$_rtd/server_hpk.key" ]]; then
            if ! ( umask 077; cp --remove-destination "$_rtd/server_hpk.key" "$_hpk" ) 2>/dev/null \
                || ! chmod 600 "$_hpk" 2>/dev/null; then
                log_error "Откат: ключ защиты заголовков не возвращён в $_hpk. Он есть в снимке $_snap."
                _inc=1
            fi
        elif [[ -f "$_hpk" && ! -L "$_hpk" ]]; then
            rm -f "$_hpk" 2>/dev/null || { log_error "Откат: не удалось убрать $_hpk, положенный restore."; _inc=1; }
        fi
    fi
    # Метки срока приводятся ровно к снимку. restore мог положить метки из
    # архива, и такая метка у клиента, бессрочного до restore, означала бы его
    # удаление cron в срок из архива при rolled_back=true. Снимок снят с
    # каталога целиком, поэтому метка, которой в нём нет, пришла из архива.
    local _edir="${EXPIRY_DIR:-$AWG_DIR/expiry}" _ef
    if [[ -d "$_edir" ]]; then
        for _ef in "$_edir"/*; do
            [[ -e "$_ef" || -L "$_ef" ]] || continue
            [[ -e "$_rtd/expiry/${_ef##*/}" ]] && continue
            rm -f "$_ef" 2>/dev/null
            if [[ -e "$_ef" || -L "$_ef" ]]; then
                log_error "Откат: не удалось удалить метку срока $_ef из архива - клиент '${_ef##*/}' может быть удалён cron в срок из архива. Удалите метку вручную."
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
            log_error "Откат: метки срока из снимка не восстановлены в $_edir - проверьте сроки клиентов (manage list)."
            _inc=1
        fi
    fi
    if [[ -f "$_rtd/awg-expiry" ]] && ! cp -a "$_rtd/awg-expiry" /etc/cron.d/awg-expiry 2>/dev/null; then
        log_error "Откат: /etc/cron.d/awg-expiry не возвращён - без него клиенты с истёкшим сроком не удаляются. Он есть в снимке $_snap."
        _inc=1
    fi
    rm -rf "$_rtd"
    # Файлы отката скопированы - для JSON-конверта rolled_back=true даже если
    # сервис ниже не стартует (состояние ФС уже возвращено к pre-restore).
    _RESTORE_ROLLED_BACK=1
    # Неполный откат отличается в JSON-конверте: rollback_complete=false.
    _RESTORE_ROLLBACK_COMPLETE=1
    if (( _inc )); then
        _RESTORE_ROLLBACK_COMPLETE=0
        log_error "Откат неполный (причины выше): недостающие файлы есть в снимке $_snap."
    fi

    log "Откат завершён — пытаюсь запустить сервис..."
    if systemctl start awg-quick@awg0; then
        log "Сервис запущен после отката."
        return 0
    else
        log_error "Сервис не стартовал после отката — проверьте: systemctl status awg-quick@awg0"
        return 1
    fi
}

# Возвращает 0, если в пути есть '..' как ЦЕЛЫЙ компонент (parent traversal):
# ровно "..", префикс "../", "/../" в середине или "/.." в конце. Подстрока
# ".." внутри имени (my..backup.conf, v1..2) легитимна - прежний substring-чек
# ложно отклонял такие файлы при restore чужих/модифицированных архивов.
_path_has_parent_component() {
    local p="$1"
    [[ "$p" == ".." || "$p" == "../"* || "$p" == *"/../"* || "$p" == *"/.." ]]
}

# _restore_check_candidate <распакованный бэкап> : проверка кандидата restore на
# ЕГО путях, в подоболочке с переопределёнными CONFIG_FILE, SERVER_CONF_FILE и
# AWG_DIR, а не на живых. Правила ключа - те же, что у awg_hpk_ensure: маркер из
# init бэкапа (в бэкапе нет init - маркер остаётся живым, как и после restore),
# ключ в его awg0.conf и файл ключа в корне бэкапа согласованы; потерянный файл
# восстанавливается из конфига внутри распакованного каталога. Затем
# validate_awg_config на конфиге кандидата; причины отказа печатают сами проверки.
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

    # 🔴 awg_copy_inherit появилась в библиотеке 6.4.1, а _check_common_compat
    # сверяет только MAJOR.MINOR. На полуобновлённом сервере (свежий manage рядом
    # со старой библиотекой) restore дошёл бы до копирования клиентов и упал бы
    # уже после остановки сервиса. Проверяем до любых изменений.
    if ! declare -F awg_copy_inherit > /dev/null; then
        log_error "awg_common.sh старше manage_amneziawg.sh (нет awg_copy_inherit): обновите оба скрипта, restore не начат."
        return 1
    fi

    if [[ -z "$bf" ]]; then
        if ! is_interactive; then
            die "Путь к бэкапу обязателен в неинтерактивном режиме: restore <файл>"
        fi
        if [[ ! -d "$bd" ]] || [[ -z "$(ls -A "$bd" 2>/dev/null)" ]]; then
            die "Бэкапы не найдены в $bd."
        fi
        local backups
        backups=$(find "$bd" -maxdepth 1 -name "awg_backup_*.tar.gz" | sort -r)
        if [[ -z "$backups" ]]; then die "Бэкапы не найдены."; fi

        echo "Доступные бэкапы:"
        local i=1
        local bl=()
        while IFS= read -r f; do
            echo "  $i) $(basename "$f")"
            bl[$i]="$f"
            ((i++))
        done <<< "$backups"

        read -rp "Номер для восстановления (0-отмена): " choice < /dev/tty
        if ! [[ "$choice" =~ ^[0-9]+$ ]] || [[ "$choice" -eq 0 ]] || [[ "$choice" -ge "$i" ]]; then
            log "Отмена."
            return 1
        fi
        bf="${bl[$choice]}"
    fi

    if [[ ! -f "$bf" ]]; then die "Файл бэкапа '$bf' не найден."; fi
    _RESTORE_SOURCE="$bf"   # для JSON-конверта restore (v5.21.0)
    log "Восстановление из $bf"
    if ! confirm_action "восстановить" "конфигурацию из '$bf'"; then return 1; fi

    # v5.11.0 A5.1: rollback infrastructure.
    # _rollback_snap заполнится после _backup_configs_nolock — до этого
    # момента destructive ops не выполняются, откат не нужен.
    # _destructive_ops_started=1 ставится перед первой деструктивной
    # операцией (после systemctl stop) — rollback делаем только когда
    # система реально изменена, иначе cp тех же байт это no-op overhead.
    # _restore_ok=1 выставляется только на финальном успехе.
    local _rollback_snap=""
    local _restore_ok=0
    local _destructive_ops_started=0
    local td=""

    # Захват блокировки backup (внешняя) — предотвращает параллельные backup/restore
    local backup_lockfile="${AWG_DIR}/.awg_backup.lock"
    local backup_lock_fd
    exec {backup_lock_fd}>"$backup_lockfile"
    if ! flock -x -w 30 "$backup_lock_fd"; then
        log_error "Таймаут ожидания блокировки backup (30 сек). Другая операция backup/restore уже запущена."
        exec {backup_lock_fd}>&-
        return 1
    fi

    # Захват блокировки конфига (внутренняя) — предотвращает изменение конфига во время restore
    local config_lockfile="${AWG_DIR}/.awg_config.lock"
    local config_lock_fd
    exec {config_lock_fd}>"$config_lockfile"
    if ! flock -x -w 30 "$config_lock_fd"; then
        log_error "Таймаут ожидания блокировки конфига (30 сек)."
        exec {config_lock_fd}>&-
        exec {backup_lock_fd}>&-
        return 1
    fi

    # Cleanup-хук: вызывается на любом return (через trap RETURN).
    # При _restore_ok=0 И _destructive_ops_started=1 → rollback к
    # _rollback_snap. Всегда → удаление временной директории и снятие
    # блокировок. Первым делом сбрасываем RETURN trap — bash `trap ...
    # RETURN` имеет global lifetime и без очистки срабатывал бы на
    # любом последующем return в этом shell.
    _restore_cleanup() {
        # Порядок важен: сначала захватываем $? (return-code функции
        # restore_backup), потом снимаем RETURN trap. Swap сломал бы
        # захват, т.к. `trap - RETURN` — builtin, затирает $? в 0.
        # Реентранс невозможен: `local` и `trap -` не вызывают функций,
        # а после `trap - RETURN` наш trap уже снят.
        local _rc=$?
        # Снимаем RETURN и ВОССТАНАВЛИВАЕМ глобальные INT/TERM (локальные хуки
        # restore выставлены ниже). Просто `trap -` сбросил бы их в default и
        # менеджер после restore потерял бы B1-поведение signal -> cleanup+exit.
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
    # INT/TERM в ходе restore: тот же rollback+cleanup, что и на обычном return
    # (_restore_cleanup видит локальные _restore_ok/_rollback_snap/td), затем выход
    # с сигнальным кодом. Перекрывает глобальный _manage_on_signal, чтобы прерывание
    # destructive-фазы не оставило систему без отката. _restore_cleanup сам снимет
    # эти хуки (trap - INT TERM выше).
    trap '_restore_cleanup; exit 130' INT
    trap '_restore_cleanup; exit 143' TERM

    manage_mktempdir_var td || {
        log_error "Ошибка создания временной директории"
        return 1
    }

    # Pre-extraction валидация: проверяем содержимое tar до распаковки.
    # Defense-in-depth: наш threat model (root-only локальные бэкапы) делает
    # эксплуатацию маловероятной, но crafted или подменённый архив мог бы
    # использовать path traversal (../), абсолютные пути, symlinks или device
    # файлы для перезаписи произвольных системных файлов при распаковке от root.

    # Проверка типов через verbose listing: отклоняем block/char/FIFO/symlink ('l')
    # и hardlink ('h') - оба класса ссылок небезопасны при распаковке.
    local _tar_verbose _vline _tc
    _tar_verbose=$(tar -tvzf "$bf" 2>/dev/null) || {
        log_error "Не удалось прочитать содержимое архива $bf"
        return 1
    }
    while IFS= read -r _vline; do
        [[ -z "$_vline" ]] && continue
        _tc="${_vline:0:1}"
        case "$_tc" in
            b|c|p|h|l)
                log_error "Архив содержит опасный тип файла ('${_tc}'): '${_vline}' — восстановление отменено."
                return 1
                ;;
        esac
    done <<< "$_tar_verbose"

    # Проверка путей: абсолютные пути и path traversal
    local _tar_list _bad_entry
    _tar_list=$(tar -tzf "$bf" 2>/dev/null) || {
        log_error "Не удалось прочитать содержимое архива $bf"
        return 1
    }
    while IFS= read -r _bad_entry; do
        [[ -z "$_bad_entry" ]] && continue
        # Абсолютные пути
        if [[ "$_bad_entry" == /* ]]; then
            log_error "Архив содержит абсолютный путь: '$_bad_entry' — восстановление отменено."
            return 1
        fi
        # Parent directory traversal ('..' только как компонент пути)
        if _path_has_parent_component "$_bad_entry"; then
            log_error "Архив содержит path traversal (..): '$_bad_entry' — восстановление отменено."
            return 1
        fi
    done <<< "$_tar_list"
    log_debug "Pre-extraction проверка пройдена: $(echo "$_tar_list" | wc -l) файлов в архиве."

    if ! tar -xzf "$bf" --no-same-owner --no-same-permissions -C "$td"; then
        log_error "Ошибка tar $bf"
        return 1
    fi

    # Post-extraction проверка: нет symlinks в распакованном дереве
    local _symlinks
    _symlinks=$(find "$td" -type l 2>/dev/null)
    if [[ -n "$_symlinks" ]]; then
        log_error "Архив содержит symlinks (возможная symlink attack):"
        while IFS= read -r _sl; do log_error "  $_sl → $(readlink "$_sl")"; done <<< "$_symlinks"
        return 1
    fi

    # Проверка полноты бэкапа ДО остановки сервиса. Бэкап без серверного конфига
    # бесполезен (VPN без него не поднять), а пустой server/ ронял `cp "$td/server/"*`
    # уже ПОСЛЕ stop и форсил откат рабочей системы. Проверяем до destructive-фазы:
    # сервис не трогаем, откат не нужен.
    local _srv_base
    _srv_base=$(basename "$SERVER_CONF_FILE")
    if [[ ! -f "$td/server/$_srv_base" ]]; then
        log_error "Бэкап неполный: отсутствует серверный конфиг ($_srv_base) - восстановление отменено."
        return 1
    fi

    # Бэкап возвращает и awgsetup_cfg.init, то есть маркер поколения. Смена
    # поколения при restore не запрещена (явное действие, согласованный набор),
    # но молчаливой быть не должна: предупреждение печатается ЗДЕСЬ, пока сервис
    # ещё работает и restore можно прервать.
    # Гейт совместимости сверяет только MAJOR.MINOR, а функция новая: на сервере
    # с обновлённым manage и старой библиотекой вызов упал бы «command not found»
    # молча (класс issue #183). Тогда предупреждаем о самой библиотеке.
    if command -v awg_restore_generation_notice >/dev/null 2>&1; then
        awg_restore_generation_notice "$td/clients/awgsetup_cfg.init" "$CONFIG_FILE"
    else
        log_warn "awg_common.sh устарела: нет awg_restore_generation_notice, проверка поколения при восстановлении пропущена. Обновите скрипты (раздел «Как обновить скрипты» в ADVANCED.md)."
    fi

    # Кандидат проверяется целиком ДО снимка и ДО остановки сервиса: маркер, ключ
    # в конфиге и файл ключа согласованы, конфиг проходит валидацию. Отказ здесь
    # ничего не останавливает, ничего не переписывает и снимка не оставляет.
    if ! _restore_check_candidate "$td"; then
        log_error "Бэкап не прошёл проверку (причина выше) - восстановление отменено, сервис не остановлен, файлы не менялись."
        return 1
    fi
    local _cand_init="$td/clients/awgsetup_cfg.init" _cand_gen _hpk
    [[ -f "$_cand_init" ]] || _cand_init="$CONFIG_FILE"
    _cand_gen=$(_awg_generation_from_init "$_cand_init") || _cand_gen=""
    _hpk=$(awg_hpk_path) || { log_error "AWG_DIR не задан - восстановление отменено."; return 1; }
    # На месте файла ключа ссылка или каталог: снимок и откат вернуть такое ровно
    # не могут, а запись ключа прошла бы мимо. Это ручная правка, её разбирает человек.
    if [[ -L "$_hpk" || ( -e "$_hpk" && ! -f "$_hpk" ) ]]; then
        log_error "$_hpk - не обычный файл (ссылка или каталог): восстановление отменено, сервис не остановлен, файлы не менялись. Уберите его вручную и повторите restore."
        return 1
    fi
    # Бэкап поколения 3.1 возвращается только туда, где третья линия поднимется:
    # модуль второй линии ключ защиты заголовков принимает молча, сервис бы
    # стартовал, а клиенты не подключились бы. Проверка - та же, что у
    # установщика на шаге 3 (решение Р6, 27 sep 2026).
    if [[ "$_cand_gen" == "3.1" ]]; then
        local _blk=""
        # Библиотека без проверки (новый manage при старой awg_common.sh той же
        # MAJOR.MINOR) - отказ, а не проход: неизвестность здесь значит запрет.
        if ! declare -F awg31_restore_blocker >/dev/null || ! declare -F _awg31_restore_blocker_reason >/dev/null; then
            log_error "awg_common.sh устарела: в ней нет проверки окружения третьей линии, а без неё бэкап 3.1 не восстанавливается. Обновите скрипты (раздел «Как обновить скрипты» в ADVANCED.md). Восстановление отменено, сервис не остановлен, файлы не менялись."
            return 1
        fi
        _blk=$(awg31_restore_blocker) || :
        if [[ "$_blk" != pass ]]; then
            log_error "Бэкап поколения 3.1 на этом сервере не восстановить: $(_awg31_restore_blocker_reason "$_blk"). Сервис поднялся бы, а клиенты не подключились бы. Восстановление отменено, сервис не остановлен, файлы не менялись."
            return 1
        fi
    fi

    if [[ -L "$AWG_DIR/clients" ]]; then
        log_error "$AWG_DIR/clients - символьная ссылка, а должна быть папкой: восстановление отменено, сервис не остановлен, файлы не менялись."
        return 1
    fi
    log "Создание бэкапа текущей..."
    # --no-prune: выбранный для восстановления $bf лежит в той же папке бэкапов;
    # prune после создания pre-restore снапшота мог бы удалить именно его.
    if ! _backup_configs_nolock --no-prune --snapshot; then
        log_error "Не удалось создать бэкап текущей конфигурации."
        return 1
    fi
    # Фиксируем rollback snapshot (устанавливается _backup_configs_nolock)
    _rollback_snap="${LAST_BACKUP_PATH:-}"

    log "Остановка сервиса..."
    if ! systemctl stop awg-quick@awg0; then
        log_error "Сервис не остановлен - восстановление отменено, файлы не менялись (снимок текущего состояния: ${_rollback_snap}). Проверьте: systemctl status awg-quick@awg0"
        return 1
    fi
    # Параметры устройства, в том числе ключ защиты заголовков, на живом
    # интерфейсе залипают, поэтому restore идёт только через пересоздание awg0.
    # Интерфейс, оставшийся после остановки, - отказ до замены файлов. Сервис
    # уже остановлен, поэтому его пробуем запустить снова и честно говорим итог.
    if ip link show awg0 >/dev/null 2>&1; then
        log_error "Интерфейс awg0 остался после остановки сервиса - восстановление отменено, файлы не менялись."
        if systemctl start awg-quick@awg0; then
            log_warn "Сервис запущен снова на прежних файлах. Снимите awg0 (awg-quick down awg0) и повторите restore."
        else
            log_error "Сервис не запустился снова: он остановлен, awg0 остался. Снимите awg0 (awg-quick down awg0), затем systemctl start awg-quick@awg0 или повторите restore."
            _log_service_status
        fi
        return 1
    fi

    # С этого момента destructive ops. Все error paths → trap _restore_cleanup → rollback.
    _destructive_ops_started=1
    if [[ -d "$td/server" ]]; then
        log "Восстановление конфига сервера..."
        local server_conf_dir
        server_conf_dir=$(dirname "$SERVER_CONF_FILE")
        mkdir -p "$server_conf_dir"
        if ! cp -a "$td/server/"* "$server_conf_dir/"; then
            log_error "Ошибка копирования server — восстановление прервано (запуск отката)."
            return 1
        fi
        chmod 600 "$server_conf_dir"/*.conf 2>/dev/null
        chmod 700 "$server_conf_dir"
        log_debug "Конфиг сервера восстановлен в $server_conf_dir"
    fi

    if [[ -d "$td/clients" ]]; then
        log "Восстановление файлов клиентов..."
        # C11: чистая замена, не merge. Удаляю stale client-артефакты, которых
        # нет в бэкапе (иначе клиент, удалённый после снятия бэкапа, остаётся
        # orphan .conf/.png/.vpnuri). Scope строго managed client-globs - НЕ
        # трогаю скрипты, server-ключи, backups/, логи, .lock, awgsetup_cfg.init.
        # Раскладка файлов клиентов - свойство этого сервера, а не архива (D#436):
        # архив сервера без папки, восстановленный на установку с --clients-subdir,
        # кладёт клиентов в $AWG_DIR/clients, и ключ в init остаётся прежним.
        local _rsub _rcd="$AWG_DIR"
        _rsub=$(_init_clients_subdir "$CONFIG_FILE")
        [[ "$_rsub" == 1 ]] && _rcd="$AWG_DIR/clients"
        rm -f "$AWG_DIR"/*.conf "$AWG_DIR"/*.png "$AWG_DIR"/*.vpnuri \
            "$AWG_DIR"/clients/*.conf "$AWG_DIR"/clients/*.png "$AWG_DIR"/clients/*.vpnuri 2>/dev/null || true
        # Пустой clients/ - валидный случай (сервер без клиентских конфигов):
        # prune выше уже дал чистую замену, copy просто пропускаем (без compgen
        # голый glob "$td/clients/"* остался бы литералом и уронил cp -> откат).
        if compgen -G "$td/clients/*" > /dev/null; then
            # Копия через awg_copy_inherit, а не cp -a с chmod 600 после: так
            # файлы получают default ACL каталога, если он есть (issue #437).
            if ! awg_client_dir_ensure "$_rcd"; then
                log_error "Не удалось подготовить папку $_rcd - восстановление прервано (запуск отката)."
                return 1
            fi
            local _rf
            for _rf in "$td/clients/"*; do
                [[ -f "$_rf" ]] || continue
                if ! awg_copy_inherit "$_rf" "$(_restore_client_dest "$_rf" "$_rcd")"; then
                    log_error "Ошибка копирования ${_rf##*/} из clients - восстановление прервано (запуск отката)."
                    return 1
                fi
            done
            if [[ "$_rsub" == 1 ]] || grep -qE '^(export[[:space:]]+)?CLIENTS_SUBDIR=' "$CONFIG_FILE" 2>/dev/null; then
                if ! _txn_set_init_key CLIENTS_SUBDIR "$_rsub"; then
                    log_error "Не удалось сохранить CLIENTS_SUBDIR=$_rsub в $CONFIG_FILE - восстановление прервано (запуск отката)."
                    return 1
                fi
            fi
            chmod 600 "$CONFIG_FILE" 2>/dev/null
            log_debug "Файлы клиентов восстановлены в $_rcd"
        else
            log_debug "Бэкап без клиентских файлов (clients/ пуст) - пропуск копирования."
        fi
    fi

    if [[ -d "$td/keys" ]]; then
        log "Восстановление ключей..."
        mkdir -p "$KEYS_DIR"
        # C11: удаляю stale client-ключи, которых нет в бэкапе (server-ключи
        # лежат в AWG_DIR, не в KEYS_DIR, поэтому не затрагиваются).
        rm -f "$KEYS_DIR"/* 2>/dev/null || true
        # C2: keys/ в бэкапе может быть пустым (сервер без клиентских ключей).
        # Без compgen-guard голый glob "$td/keys/*" остался бы литералом, cp упал
        # бы, и весь restore ушёл бы в откат. Пустой keys/ - не ошибка.
        if ! compgen -G "$td/keys/*" > /dev/null; then
            log_debug "Бэкап без клиентских ключей (keys/ пуст) - пропуск, не ошибка."
        elif ! cp -a "$td/keys/"* "$KEYS_DIR/"; then
            log_error "Ошибка копирования keys — восстановление прервано (запуск отката)."
            return 1
        else
            chmod 600 "$KEYS_DIR"/* 2>/dev/null
            log_debug "Ключи восстановлены в $KEYS_DIR"
        fi
    fi

    # Серверные ключи: cp -a сохраняет mode из архива, поэтому форсируем 600
    # независимо от того с какими правами они лежали в backup-е (audit fix).
    if [[ -f "$td/server_private.key" ]]; then
        if ! cp -a "$td/server_private.key" "$AWG_DIR/"; then
            log_error "Ошибка копирования server_private.key — восстановление прервано (запуск отката)."
            return 1
        fi
        chmod 600 "$AWG_DIR/server_private.key" 2>/dev/null || true
    fi
    if [[ -f "$td/server_public.key" ]]; then
        if ! cp -a "$td/server_public.key" "$AWG_DIR/"; then
            log_error "Ошибка копирования server_public.key — восстановление прервано (запуск отката)."
            return 1
        fi
        chmod 600 "$AWG_DIR/server_public.key" 2>/dev/null || true
    fi
    # Ключ защиты заголовков: только для кандидата 3.1, файл уже сверен с его
    # awg0.conf. Права 600 с момента создания, ссылка на месте назначения
    # заменяется, а не пишется насквозь.
    if [[ "$_cand_gen" == "3.1" ]]; then
        if ! ( umask 077; cp --remove-destination "$td/server_hpk.key" "$_hpk" ) || ! chmod 600 "$_hpk"; then
            log_error "Ошибка копирования ключа защиты заголовков в $_hpk - восстановление прервано (запуск отката)."
            return 1
        fi
    fi

    if [[ -d "$td/expiry" ]]; then
        log "Восстановление данных expiry..."
        mkdir -p "${EXPIRY_DIR:-$AWG_DIR/expiry}"
        # C11: expiry НЕ пруним намеренно. Orphan-метки для несуществующих клиентов
        # безвредны: check_expired_clients при истечении распознаёт отсутствие peer
        # в конфиге и зачищает метку с артефактами сам. Prune здесь был бы небезопасен:
        # и rm, и последующий cp - best-effort (|| true), так что сбой copy после
        # prune молча оставил бы expiry пустым. Сами client-артефакты пруним выше.
        local _ef
        for _ef in "$td/expiry/"*; do
            [[ -f "$_ef" ]] || continue
            awg_copy_inherit "$_ef" "${EXPIRY_DIR:-$AWG_DIR/expiry}/${_ef##*/}" "$AWG_DIR" || true
        done
    fi
    # Метка срока без пары в архиве у клиента, который в архиве ЕСТЬ, осталась
    # от текущего состояния (одноимённый клиент, созданный после бэкапа): без
    # зачистки бессрочный по бэкапу клиент получил бы чужой срок и был бы удалён
    # cron. Удаляются только метки имён из восстановленного awg0.conf, которых
    # нет в expiry/ архива (или expiry/ в архиве нет вовсе); метки
    # несуществующих клиентов не трогаем (см. C11 выше), метки из архива тоже.
    # Имена берёт sed, а не цикл по строкам: под bash -x цикл печатал бы в трассу
    # строку PrivateKey серверного конфига.
    local _exp_names _exp_name _exp_stamp
    _exp_names=$(sed -n 's/^#_Name = //p' "$td/server/$_srv_base")
    while IFS= read -r _exp_name; do
        [[ "$_exp_name" =~ ^[a-zA-Z0-9_-]+$ ]] || continue
        _exp_stamp="${EXPIRY_DIR:-$AWG_DIR/expiry}/$_exp_name"
        if [[ -e "$td/expiry/$_exp_name" ]]; then
            # Метка из архива обязана лечь на место: cp выше best-effort, и при
            # его сбое у клиента остался бы текущий, чужой срок.
            if ! cmp -s "$td/expiry/$_exp_name" "$_exp_stamp"; then
                log_error "Метка срока клиента '$_exp_name' из архива не восстановлена в $_exp_stamp - запуск отката."
                return 1
            fi
            continue
        fi
        if ! rm -f "$_exp_stamp" 2>/dev/null || [[ -e "$_exp_stamp" || -L "$_exp_stamp" ]]; then
            log_error "Не удалось удалить метку срока $_exp_stamp: клиент '$_exp_name' бессрочный по бэкапу получил бы чужой срок - запуск отката."
            return 1
        fi
    done <<< "$_exp_names"
    # cron срока не копируется из бэкапа: в нём путь рабочей папки сервера, где
    # бэкап снят (у установки с --conf-dir это не /root/awg, #268). Он пишется
    # заново для папки этого сервера; не записался - откат.
    if [[ -f "$td/awg-expiry" ]] && ! install_expiry_cron; then
        log_error "Не удалось записать cron срока действия клиентов - запуск отката."
        return 1
    fi

    # Pre-flight: валидация восстановленного конфига ДО старта сервиса.
    # Если конфиг invalid — сервис гарантированно упадёт, лучше откатиться
    # сейчас и объяснить причину, чем стартовать сломанный awg-quick@awg0.
    if ! validate_awg_config >/dev/null 2>&1; then
        log_error "Восстановленный серверный конфиг не прошёл валидацию — запуск отката."
        return 1
    fi

    log "Запуск сервиса..."
    if ! systemctl start awg-quick@awg0; then
        log_error "Ошибка запуска сервиса — запуск отката."
        _log_service_status
        return 1
    fi

    # Успех — rollback не нужен, trap выполнит только cleanup
    _restore_ok=1
    # Восстановлена установка не 3.1, а файл ключа от прежней 3.1 остался: он не
    # удаляется, а уходит в archive/<время>-3.1/, чтобы к 3.1 можно было вернуться.
    # Перенос после успешного старта, поэтому откат его не касается.
    if [[ "$_cand_gen" != "3.1" ]] && [[ -e "$_hpk" || -L "$_hpk" ]]; then
        local _arch
        _arch="$AWG_DIR/archive/$(date +%F_%H-%M-%S.%3N)-3.1"
        if mkdir -p "$AWG_DIR/archive" && chmod 700 "$AWG_DIR/archive" && mkdir -m 700 "$_arch" \
            && mv -n "$_hpk" "$_arch/" && [[ ! -e "$_hpk" && ! -L "$_hpk" ]]; then
            log "Файл ключа защиты заголовков перенесён в $_arch/: восстановленная установка ${_cand_gen:-2.0} его не использует."
        else
            log_warn "Не удалось перенести $_hpk в архив: установка ${_cand_gen:-2.0} его не использует, файл можно убрать вручную."
        fi
    fi
    # Восстановление подменило awg0.conf и пересоздало интерфейс, поэтому снимок
    # набора device-параметров надо взять заново: он должен описывать то, что
    # стоит на живом интерфейсе СЕЙЧАС, а не до восстановления.
    awg_record_device_params
    log "Восстановление завершено."
    return 0
}

# ==============================================================================
# Изменение параметра клиента
# ==============================================================================

modify_client() {
    case $- in *x*) _awg_xtrace_guard modify_client "$@"; return ;; esac
    local name="$1" param="$2" value="$3"

    if [[ -z "$name" || -z "$param" || -z "$value" ]]; then
        log_error "Использование: modify <имя> <параметр> <значение>"
        return 1
    fi

    # Валидация ДО взятия блокировки (ранние return не требуют fd cleanup)
    local allowed_params="DNS|Endpoint|AllowedIPs|PersistentKeepalive"
    if ! [[ "$param" =~ ^($allowed_params)$ ]]; then
        log_error "Параметр '$param' нельзя изменить через modify."
        log_error "Допустимые параметры: ${allowed_params//|/, }"
        return 1
    fi

    case "$param" in
        DNS)
            # Структурная проверка списка DNS: только IPv4/IPv6 через запятую, без
            # FQDN. Живёт в библиотечном awg_validate_dns_list и разделяется с
            # CLIENT_DNS из awgsetup_cfg.init: две инлайн-копии тихо разъезжаются, а
            # прежний цикл здесь раскрывал шаблоны в текущем каталоге.
            command -v awg_validate_dns_list >/dev/null 2>&1 || {
                log_error "awg_common.sh устарела: нет awg_validate_dns_list. Обнови обе половины под одну версию."
                return 1
            }
            awg_validate_dns_list "$value" || return 1
            ;;
        PersistentKeepalive)
            if ! [[ "$value" =~ ^[0-9]+$ ]] || [[ "$value" -gt 65535 ]]; then
                log_error "Невалидный PersistentKeepalive: '$value' (допустимо: 0-65535)"
                return 1
            fi ;;
        Endpoint)
            # C5: помимо отсечения опасных символов - позитивная проверка host:port.
            case "$value" in
                *$'\n'*|*$'\r'*|*\\*|*\"*|*\'*|*' '*|*$'\t'*|"")
                    log_error "Невалидный Endpoint: '$value'"
                    return 1 ;;
            esac
            local _eh _ept
            if [[ "$value" == \[*\]:* ]]; then
                _eh="${value%]:*}"; _eh="${_eh#\[}"   # IPv6 без скобок
                _ept="${value##*]:}"
                _valid_ipv6 "$_eh" || { log_error "Невалидный Endpoint '$value': некорректный IPv6-хост"; return 1; }
            else
                _eh="${value%:*}"; _ept="${value##*:}"
                _valid_host_or_ipv4 "$_eh" || { log_error "Невалидный Endpoint '$value': ожидается host:port (FQDN / IPv4 / [IPv6])"; return 1; }
            fi
            { [[ "$_ept" =~ ^[0-9]+$ ]] && [[ "$_ept" -ge 1 && "$_ept" -le 65535 ]]; } || { log_error "Невалидный Endpoint '$value': порт должен быть 1-65535"; return 1; }
            ;;
        AllowedIPs)
            # C5: позитивная проверка CIDR-списка. С Issue #253 проверка живёт
            # в библиотечном хелпере awg_validate_allowed_ips_list и разделяется
            # с `add --allowed-ips`: две инлайн-копии тихо разъезжаются (список
            # запрещённых маркеров уже жил в двух файлах и разъехался - чинили
            # отдельным PR).
            command -v awg_validate_allowed_ips_list >/dev/null 2>&1 || {
                log_error "awg_common.sh устарела: нет awg_validate_allowed_ips_list. Обнови обе половины под одну версию."
                return 1
            }
            awg_validate_allowed_ips_list "$value" || return 1
            ;;
    esac

    # Блокировка перед state-проверками (защита от TOCTOU с concurrent remove)
    local modify_lockfile="${AWG_DIR}/.awg_config.lock"
    local modify_lock_fd
    exec {modify_lock_fd}>"$modify_lockfile"
    if ! flock -x -w 10 "$modify_lock_fd"; then
        log_error "Не удалось получить блокировку конфигурации (другая операция выполняется)"
        exec {modify_lock_fd}>&-
        return 1
    fi

    # Ключ защиты заголовков - до первой записи: ниже modify удаляет QR и vpn:// и
    # переписывает .conf, а load_awg_params увидит только generate_vpn_uri в конце.
    command -v awg_hpk_ensure >/dev/null 2>&1 || {
        log_error "awg_common.sh устарела: нет awg_hpk_ensure. Обновите обе половины под одну версию."
        _JSON_ERR="awg_common.sh устарела: нет awg_hpk_ensure"
        exec {modify_lock_fd}>&-
        return 1
    }
    if ! awg_hpk_ensure manage; then
        _JSON_ERR="ключ защиты заголовков не согласован"
        exec {modify_lock_fd}>&-
        return 1
    fi

    if ! grep -qxF "#_Name = ${name}" "$SERVER_CONF_FILE"; then
        exec {modify_lock_fd}>&-
        die "Клиент '$name' не найден."
    fi

    # Файлы клиента в обеих папках (D#436): какую копию править, не понять.
    if ! awg_client_refuse_both "$name"; then
        exec {modify_lock_fd}>&-
        return 1
    fi
    local _cdir
    _cdir=$(awg_client_dir "$name")
    local cf="$_cdir/$name.conf"
    if [[ ! -f "$cf" ]]; then exec {modify_lock_fd}>&-; die "Файл $cf не найден."; fi

    if ! grep -q -E "^${param}[[:space:]]*=" "$cf"; then
        log_error "Параметр '$param' не найден в $cf."
        exec {modify_lock_fd}>&-
        return 1
    fi

    # Строки I1-I5 самого клиентского конфига проходят ту же проверку, что и
    # серверные: QR modify кодирует из этого файла как есть (I1-I5 для vpn://
    # берутся с сервера и проверяются в load_awg_params), а опасное значение
    # могло попасть сюда раньше, например через regen до появления проверки.
    # Такой профиль не перевыпускаю и ни .conf, ни файлы не трогаю.
    command -v awg_cps_check_safe >/dev/null 2>&1 || {
        log_error "awg_common.sh устарела: нет awg_cps_check_safe. Обновите обе половины под одну версию."
        _JSON_ERR="awg_common.sh устарела: нет awg_cps_check_safe"
        exec {modify_lock_fd}>&-
        return 1
    }
    local _cl _ck _cw _cbad=0 _cfirst=""
    while IFS= read -r _cl || [[ -n "$_cl" ]]; do
        [[ "$_cl" =~ ^[[:space:]]*([Ii][1-5])[[:space:]]*=(.*)$ ]] || continue
        _ck="${BASH_REMATCH[1]}"
        if ! _cw=$(awg_cps_check_safe "${BASH_REMATCH[2]}"); then
            log_error "Параметр '$_ck' в $cf небезопасен: ${_cw} (апстрим amneziawg-linux-kernel-module#233)"
            _cbad=1
            [[ -n "$_cfirst" ]] || _cfirst="$_ck: $_cw"
        fi
    done < "$cf"
    if [[ "$_cbad" -eq 1 ]]; then
        log_error "Профиль '$name' с таким значением не перевыпускаю. Выполните regen '$name': он перепишет I1-I5 с сервера, но вернёт к серверному и Endpoint, так что изменённый Endpoint потом повторите через modify. Если regen тоже откажет, небезопасное значение лежит в $SERVER_CONF_FILE."
        _JSON_ERR="небезопасный I1-I5 в клиентском конфиге $cf ($_cfirst)"
        exec {modify_lock_fd}>&-
        return 1
    fi

    log "Изменение '$param' на '$value' для '$name'..."
    local bak
    bak="${cf}.bak-$(date +%F_%H-%M-%S)"
    # v5.11.0 A5.2: бэкап критически важен — если cp провалился, без бэкапа
    # destructive sed может повредить конфиг без возможности отката. Выходим.
    if ! cp "$cf" "$bak"; then
        log_error "Не удалось создать бэкап '$bak' — destructive sed отменён."
        exec {modify_lock_fd}>&-
        return 1
    fi
    log "Бэкап: $bak"

    # Списочные параметры приводим к каноническому "a, b, c" (D#38): установщик
    # пишет их с пробелом после запятой, и modify не должен оставлять в конфиге
    # второй, слипшийся вариант того же значения.
    #
    # 🔴 Проверка наличия функции обязательна. _check_common_compat сверяет
    # только MAJOR.MINOR и осознанно пропускает расхождение в patch, а
    # awg_normalize_csv появилась в патче 5.27.1. На полуобновлённом сервере
    # (свежий manage рядом со старой библиотекой) вызов дал бы пустую строку,
    # и она молча уехала бы в конфиг вместо списка маршрутов.
    case "$param" in
        AllowedIPs|DNS)
            command -v awg_normalize_csv >/dev/null 2>&1 || {
                log_error "awg_common.sh устарела: нет awg_normalize_csv. Обнови обе половины под одну версию."
                exec {modify_lock_fd}>&-
                return 1
            }
            local _norm
            _norm=$(awg_normalize_csv "$value")
            [[ -n "$_norm" ]] || {
                log_error "Нормализация '$param' дала пустое значение - правка отменена."
                exec {modify_lock_fd}>&-
                return 1
            }
            value="$_norm"
            log "Значение приведено к виду: $value"
            # modify пишет ровно то, что попросили - это его контракт, и через
            # него же снимают IPv6-маршрут те, кому нужен работающий IPv6. Но
            # если заданный список это полный туннель БЕЗ IPv6-маршрута (::/0 или
            # 2000::/3), клиент теряет маршрут, который ему дают add и regen, и
            # его IPv6 снова идёт мимо туннеля. Публичные рецепты вида
            # `modify <имя> AllowedIPs "$ALLOWED_IPS"` делают ровно это.
            # Значение записываем как просили, но молчать об этом нельзя.
            # Проверять наличие _is_full_tunnel здесь не нужно:
            # check_dependencies зовёт _check_common_compat ДО диспетчера
            # команд, и расхождение MAJOR.MINOR приводит к die, поэтому «свежий
            # manage рядом со старой библиотекой» до этого места не доживает.
            # С CLIENT_IPV6_DIRECT=1 список режима 2 без IPv6 - выбранная схема, и
            # предупреждать о ней нечего; у 0.0.0.0/0 ::/0 нужен и с ключом (iOS).
            # init до modify не загружен, поэтому ключ читается здесь, в подоболочке.
            # Адрес сервера из Endpoint клиента: список, где у него уже есть дыра,
            # остаётся для проверок ниже полным туннелем и списком сервера.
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
                log_warn "AllowedIPs клиента '$name' задан полным туннелем без IPv6-маршрута - IPv6 устройства пойдёт мимо туннеля со своим настоящим адресом. Вернуть маршрут: regen '$name'."
            fi
            # Список пишется как попросили, но если он ведёт в туннель адрес
            # самого сервера, Linux awg-quick завернёт в туннель и пакеты к
            # серверу. regen сохраняет список и делает в нём дыру у адреса.
            if [[ "$param" == "AllowedIPs" && -n "$_AWG_CARVE_EPS" ]] \
               && [[ "$(_aip_v4_norm "$value")" != "$(_AWG_CARVE_EPS="" _aip_v4_norm "$value")" ]]; then
                log_warn "AllowedIPs клиента '$name' ведёт в туннель адрес самого сервера ($_AWG_CARVE_EPS). Приложения ставят маршрут до сервера сами, а Linux awg-quick завернёт в туннель и пакеты к серверу, и связь не пойдёт. Исключить адрес из списка: regen '$name'."
            fi
            ;;
        Endpoint)
            # Новый адрес сервера под маршрутами клиента: та же петля у Linux
            # awg-quick. regen вернул бы Endpoint к серверному, поэтому только
            # предупреждаем.
            local _ep4 _cur_aip
            _ep4=$(_aip_endpoint_v4 "$value")
            _cur_aip=$(sed -n '/^\[Peer\]/,$ s/^AllowedIPs[ \t]*=[ \t]*//p' "$cf" | paste -sd, - | tr -d '\r')
            if [[ -n "$_ep4" && -n "$_cur_aip" ]] \
               && [[ "$(_AWG_CARVE_EPS="$_ep4" _aip_v4_norm "$_cur_aip")" != "$(_AWG_CARVE_EPS="" _aip_v4_norm "$_cur_aip")" ]]; then
                log_warn "Новый Endpoint клиента '$name' ($_ep4) попадает в его AllowedIPs. Приложения ставят маршрут до сервера сами, а Linux awg-quick завернёт в туннель и пакеты к серверу. Если клиент на Linux, задайте AllowedIPs без этого адреса (modify '$name' AllowedIPs)."
            fi
            ;;
    esac

    # QR и vpn:// удаляются ДО правки .conf и собираются заново после неё.
    # Прежняя копия несёт старые значения, и тот, кто раздаёт эти файлы, выдал
    # бы её за актуальную. Удаление до правки даёт два свойства: отказ или
    # прерывание перевыпуска оставляют отсутствие файла, а не старую копию, а
    # отказ удаления возвращает ошибку при нетронутом .conf. Проверки значения
    # стоят выше, поэтому отвергнутая правка файлы не трогает.
    local _df
    for _df in "$_cdir/${name}.png" "$_cdir/${name}.vpnuri" "$_cdir/${name}.vpnuri.png"; do
        [[ -e "$_df" || -L "$_df" ]] || continue
        if ! rm -f "$_df" || [[ -e "$_df" || -L "$_df" ]]; then
            log_error "Не удалось удалить $_df перед правкой - параметр '$param' не изменён."
            log_warn "Устраните причину и повторите этот modify: он пересоберёт QR и vpn://, удалённые до этого файла."
            _JSON_ERR="не удалось удалить $_df, .conf не изменён; после устранения причины повторите modify"
            rm -f "$bak"
            exec {modify_lock_fd}>&-
            return 1
        fi
    done

    local escaped_value
    escaped_value=$(escape_sed "$value")
    if ! sed -i "s#^${param}[[:space:]]*=[[:space:]]*.*#${param} = ${escaped_value}#" "$cf"; then
        log_error "Ошибка sed. Восстановление..."
        # После успешного отката .bak идентичен конфигу - удаляем, чтобы
        # повторные неудачные modify не копили .bak-файлы в $AWG_DIR.
        if cp "$bak" "$cf"; then
            rm -f "$bak"
            log_warn "QR и vpn:// клиента '$name' могли быть удалены до правки - устраните причину и повторите modify, он их пересоберёт."
            _JSON_ERR="правка отменена, .conf восстановлен; повторите modify, он пересоберёт QR и vpn://"
        else
            log_error "Не удалось восстановить $cf из $bak - бэкап оставлен, верните его вручную."
            _JSON_ERR="правка не удалась, .conf не восстановлен; бэкап: $bak"
        fi
        exec {modify_lock_fd}>&-
        return 1
    fi
    # Требуем НЕПУСТОЕ значение: префиксная проверка пропускала строку вида
    # "AllowedIPs = ", то есть обнуление настройки рапортовалось как успех, а
    # бэкап при этом удалялся.
    if ! grep -q -E "^${param} = .+" "$cf"; then
        log_error "Замена не выполнена для '$param'. Восстановление..."
        if cp "$bak" "$cf"; then
            rm -f "$bak"
            log_warn "QR и vpn:// клиента '$name' могли быть удалены до правки - устраните причину и повторите modify, он их пересоберёт."
            _JSON_ERR="правка отменена, .conf восстановлен; повторите modify, он пересоберёт QR и vpn://"
        else
            log_error "Не удалось восстановить $cf из $bak - бэкап оставлен, верните его вручную."
            _JSON_ERR="правка не удалась, .conf не восстановлен; бэкап: $bak"
        fi
        exec {modify_lock_fd}>&-
        return 1
    fi
    log_debug "sed: ${param} = ${value} в $cf"
    # Address следует за маршрутами: адрес стока IPv6 нужен ровно при 2000::/3
    # без ::/0 (см. AWG_V6_SINK_PREFIX в библиотеке).
    # _check_common_compat сверяет только MAJOR.MINOR, поэтому библиотека,
    # отстающая патчем, до сюда доживает. Без функции правку не откатываем:
    # такая библиотека сама 2000::/3 не пишет, а откат выдал бы её за отказ.
    if [[ "$param" == "AllowedIPs" ]] && ! declare -F _sync_v6_sink_address >/dev/null; then
        log_warn "Библиотека awg_common.sh старее этого скрипта: Address клиента '$name' не выровнен по маршрутам. Обновите awg_common.sh и выполните regen '$name'."
    elif [[ "$param" == "AllowedIPs" ]] && ! _sync_v6_sink_address "$cf"; then
        log_error "Не удалось привести Address клиента '$name' к новым маршрутам. Восстановление..."
        if cp "$bak" "$cf"; then
            rm -f "$bak"
            log_warn "QR и vpn:// клиента '$name' могли быть удалены до правки - устраните причину и повторите modify, он их пересоберёт."
            _JSON_ERR="правка отменена, .conf восстановлен; повторите modify, он пересоберёт QR и vpn://"
        else
            log_error "Не удалось восстановить $cf из $bak - бэкап оставлен, верните его вручную."
            _JSON_ERR="правка не удалась, .conf не восстановлен; бэкап: $bak"
        fi
        exec {modify_lock_fd}>&-
        return 1
    fi

    log "Параметр '$param' изменен."
    rm -f "$bak"

    log "Перегенерация QR-кода и vpn:// URI..."
    generate_qr "$name" || log_warn "Не удалось обновить QR-код - файла ${name}.png сейчас нет."
    if generate_vpn_uri "$name"; then
        generate_qr_vpnuri "$name" || log_warn "Не удалось обновить QR vpn:// - файла ${name}.vpnuri.png сейчас нет."
    else
        log_warn "Не удалось обновить vpn:// URI - файлов ${name}.vpnuri и ${name}.vpnuri.png сейчас нет."
    fi

    exec {modify_lock_fd}>&-
    return 0
}

# ==============================================================================
# Проверка состояния сервера
# ==============================================================================

# _log_service_status : вывести `systemctl status awg-quick@awg0` через log_error.
# В хвосте статуса идут строки журнала службы, а туда попадает stderr `awg setconf`:
# при испорченном ключе в awg0.conf это `Line unrecognized: `PrivateKey=<значение>'`
# или `Key is not the correct length or format: `<значение>'`, то есть почти
# настоящий ключ. Поэтому текст идёт через фильтр секретов (его правила без якоря
# написаны ровно под эту форму с префиксом журнала), а при отказе фильтра не
# выводится вовсе. Под трассировкой (bash -x) тело выполняется без неё.
_log_service_status() {
    case $- in *x*) _awg_xtrace_guard _log_service_status; return ;; esac
    local status_out line
    status_out=$(systemctl status awg-quick@awg0 --no-pager 2>&1) || true
    if ! status_out=$(printf '%s\n' "$status_out" | _mask_report_secrets); then
        log_error "  Фильтр секретов не отработал: состояние службы скрыто. Смотрите: systemctl status awg-quick@awg0"
        return 0
    fi
    while IFS= read -r line; do log_error "  $line"; done <<< "$status_out"
}

# show_awg_status : команда show. Вывод awg show идёт потоком через фильтр секретов
# (ключ защиты заголовков awg show печатает открытым текстом); stderr сливается в
# тот же поток, иначе он обходил бы фильтр. Коды берутся из PIPESTATUS сразу после
# конвейера: 124 - таймаут и называется отдельно, сбой самого фильтра - тоже отказ.
show_awg_status() {
    log "Статус AmneziaWG..."
    local -a _st
    # Нечитаемый маркер не прячет вывод awg show, но команда завершается с ошибкой:
    # иначе автоматика, смотрящая на код возврата, видела бы успех при неизвестном
    # поколении, тогда как check и diagnose в том же случае отказывают.
    local _awg_err="" _gen="" _gen_rc=0
    if _gen=$(_awg_generation_from_init "$CONFIG_FILE"); then
        log "Поколение протокола установки: $_gen (по маркеру AWG_PROTOCOL)"
    else
        log_error "Маркер поколения AWG_PROTOCOL в $CONFIG_FILE не читается: поколение установки неизвестно"
        _gen_rc=1
    fi
    timeout 10 awg show 2>&1 | _mask_report_secrets
    _st=("${PIPESTATUS[@]}")
    if [[ "${_st[0]}" -eq 124 ]]; then
        _awg_err="awg show не ответил за 10 секунд - похоже на зацикленный дамп интерфейса, проверьте размер I1-I5."
    elif [[ "${_st[0]}" -ne 0 ]]; then
        _awg_err="Ошибка awg show (код ${_st[0]})."
    fi
    # Сначала фильтр: если он упал первым, awg show получает SIGPIPE (141), и ошибка
    # фильтра выглядела бы ошибкой awg show. Любой другой код awg show (например,
    # таймаут) называется второй строкой.
    if [[ "${_st[1]:-1}" -ne 0 ]]; then
        log_error "Фильтр секретов не отработал: вывод awg show показан не полностью."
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

# _conf_jc : Jc из [Interface] серверного конфига так, как его применят
# amneziawg-tools (ключ без учёта регистра, последнее значение), без ведущих
# нулей; пусто, если ключа нет, файл не читается или значение не число. С ним
# check и diagnose сверяют интерфейс, на котором awg show не печатает jc.
_conf_jc() {
    local pairs sec k v jc=""
    pairs=$(_awg_conf_pairs "$SERVER_CONF_FILE" 2>/dev/null) || return 0
    while IFS=$'\t' read -r sec k v; do
        if [[ "$sec" == interface && "$k" == jc ]]; then jc="$v"; fi
    done <<< "$pairs"
    [[ "$jc" =~ ^[0-9]+$ ]] || return 0
    _awg_dec_strip "$jc"
}

# Защита от CVE-2026-98432 (правило против TCP-пакетов с IP-опциями, ставит
# установщик): только сообщение, вердикт check не меняет - туннель работает и
# без неё. Отказ самого запроса называется отдельно, а не выдаётся за
# «правила нет».
_ipopts_guard_report() {
    local _rc=0 _how="запустите установщик последней версии с флагом --ipopts-guard (ADVANCED, раздел про CVE-2026-98432)"
    log "Защита от CVE-2026-98432:"
    if [[ ! -x "$AWG_IPOPTS_HELPER" ]]; then
        log_warn " - Защита установщика не стоит (нет $AWG_IPOPTS_HELPER). Поставить: $_how"
        return 0
    fi
    timeout 10 "$AWG_IPOPTS_HELPER" status >/dev/null 2>&1 || _rc=$?
    if [[ "$_rc" -eq 1 ]]; then
        log_warn " - Правила нет, хотя помощник стоит. Вернуть: sudo systemctl restart amneziawg-ipopts-guard.service, либо $_how"
    elif [[ "$_rc" -ne 0 ]]; then
        log_warn " - Проверить правило не удалось (amneziawg-ipopts-guard status, код $_rc). Причина: sudo $AWG_IPOPTS_HELPER status"
    elif ! systemctl is-enabled --quiet amneziawg-ipopts-guard.service 2>/dev/null; then
        log_warn " - Правило стоит, но юнит amneziawg-ipopts-guard.service не включён: после перезагрузки правила не будет. Включить: sudo systemctl enable amneziawg-ipopts-guard.service"
    else
        log " - Стоит: TCP-пакеты с IP-опциями отбрасываются (amneziawg-ipopts-guard.service)."
    fi
    return 0
}

check_server() {
    case $- in *x*) _awg_xtrace_guard check_server; return ;; esac
    log "Проверка состояния сервера AmneziaWG..."
    local ok=1
    # Поколение протокола установки - по маркеру AWG_PROTOCOL, а не по версии
    # модуля: модуль третьей линии спокойно работает с конфигурацией второй.
    # Нечитаемый маркер - провал проверки, а не тихое
    # «2.0»: иначе check подтвердил бы поколение, которого никто не знает.
    local _c_proto="" _c_proto_json=null _c_proto_err=null
    if _c_proto=$(_awg_generation_from_init "$CONFIG_FILE"); then
        _c_proto_json="\"$_c_proto\""
        log " - Поколение протокола установки: $_c_proto (по маркеру AWG_PROTOCOL)"
    else
        _c_proto_err='"unreadable"'
        log_error " - Маркер поколения AWG_PROTOCOL в $CONFIG_FILE не читается: поколение установки неизвестно"
        ok=0
    fi
    # Снимок для JSON-конверта (v5.21.0): собирается по ходу человеческих
    # проверок, чтобы данные и вердикт шли из одного прогона.
    local _c_svc_active=false _c_present=false _c_mtu=null _c_addrs=""
    local _c_listen=false _c_mod=false _c_ufw_active=false _c_allowed=false
    local _c_mod_ver=""

    log "Статус сервиса:"
    # Текст статуса идёт через фильтр секретов: в строках журнала службы бывает
    # ключ из испорченного awg0.conf (подробно у _log_service_status). Код
    # systemctl берётся присваиванием, до фильтра. Перехватывается только stdout:
    # статус и строки журнала идут туда, а собственный stderr systemctl ключей не
    # несёт и остаётся в stderr, как раньше. В --json текст уходит в stderr:
    # stdout занят контрактом.
    local _svc_out _svc_rc=0
    _svc_out=$(systemctl status awg-quick@awg0 --no-pager) || _svc_rc=$?
    if ! _svc_out=$(printf '%s\n' "$_svc_out" | _mask_report_secrets); then
        _svc_out=""
        log_error " - Фильтр секретов не отработал: вывод systemctl status скрыт"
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

    log "Интерфейс awg0:"
    local _ip_out
    if ! _ip_out=$(ip addr show awg0 2>/dev/null); then
        log_error " - Интерфейс не найден!"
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

    log "Прослушивание порта:"
    safe_load_config "$CONFIG_FILE" 2>/dev/null
    # Порт - ListenPort живого awg0.conf, init только без этой строки
    # (_server_port_resolve).
    local port _drift _c_port_src=null _c_port_mismatch=false
    _server_port_resolve
    port="$_SRV_PORT"
    # Для мониторинга в JSON: откуда взят порт и согласен ли с ним init.
    if [[ "$_SRV_PORT_FILE" == "$SERVER_CONF_FILE" ]]; then
        _c_port_src='"listen_port"'
    elif (( port > 0 || _SRV_PORT_BAD )); then
        _c_port_src='"init"'
    fi
    (( _SRV_PORT_MISMATCH )) && _c_port_mismatch=true
    if [[ "$port" -eq 0 ]]; then
        if (( _SRV_PORT_BAD )); then
            # В конфиге что-то лежит, но портом это не является: файл повреждён,
            # а не «настройка не задана». Молчать нельзя - для мониторинга это
            # такая же поломка, как незапущенный сервис.
            log_error " - Порт в $_SRV_PORT_FILE некорректный: '$(_port_shown "$_SRV_PORT_RAW")'."
            ok=0
        else
            log_warn " - Не удалось определить порт."
        fi
    else
        # Вывод ss сначала целиком в переменную: в конвейере `ss | grep -q` под
        # pipefail grep выходил на первом совпадении, ss получал SIGPIPE, и
        # найденный порт читался как «не прослушивается». Отказ самого ss, как
        # и раньше, значит «не прослушивается».
        local _ss_out _ss_rc=0
        _ss_out=$(ss -lunp) || _ss_rc=$?
        if (( _ss_rc != 0 )) || ! grep -qF -- ":${port} " <<< "$_ss_out"; then
            log_error " - Порт ${port}/udp НЕ прослушивается!"
            ok=0
        else
            _c_listen=true
            log " - Порт ${port}/udp прослушивается."
        fi
    fi
    _drift=$(_server_port_drift_text)
    [[ -z "$_drift" ]] || log_warn " - ${_drift}"

    log "Настройки ядра:"
    local fwd
    fwd=$(sysctl -n net.ipv4.ip_forward)
    if [[ "$fwd" != "1" ]]; then
        log_error " - IP Forwarding выключен ($fwd)!"
        ok=0
    else
        log " - IP Forwarding включен."
    fi

    # Адрес выхода (I#384): правило SNAT в PostUp есть, а адреса на интерфейсе нет -
    # трафик клиентов наружу не идёт, хотя сервис active и рукопожатия проходят.
    local _exit_ip
    _exit_ip=$(_exit_ip_current)
    if [[ -n "$_exit_ip" ]]; then
        log "Адрес выхода:"
        if _exit_ifaddrs | grep -qxF -- "$_exit_ip"; then
            log " - $_exit_ip на интерфейсе сервера."
        else
            log_error " - $_exit_ip нет на интерфейсах сервера: трафик клиентов уходит с этим адресом, но ответы на него обычно перестают приходить. Верните адрес (например, в netplan) или снимите его: manage exit-ip off"
            ok=0
        fi
    fi

    log "Модуль ядра:"
    # Паттерн из diagnose: точное имя модуля в первом столбце lsmod.
    if lsmod 2>/dev/null | awk '$1 == "amneziawg" {f=1} END {exit !f}'; then
        _c_mod=true
        # Версия модуля: у линии 3.0 строка начинается с 3., у 2.0 - с 1.
        # (имена тегов upstream исторически не совпадают с версией протокола,
        #  поэтому печатаем сырое значение и не выводим протокол по догадке).
        # awg_module_version спрашивает ЗАГРУЖЕННЫЙ модуль, а modinfo (файл на
        # диске) оставляет вторым путём - см. пояснение у функции в awg_common.sh.
        _c_mod_ver=$(awg_module_version)
        if [[ -n "$_c_mod_ver" ]]; then
            log " - Модуль amneziawg загружен (версия $_c_mod_ver)."
        else
            log " - Модуль amneziawg загружен."
        fi
    else
        # WARN, не ok=0: на userspace-инсталляциях (amneziawg-go, LXC) модуля
        # нет и не будет, а сломанный kernel-путь и так валит сервис/интерфейс.
        # Готовый ARM-пакет без модуля под текущее ядро - не userspace, а смена
        # ядра: там «это норма» уводила бы в сторону (замер 3 nov 2026).
        if awg_prebuilt_needs_rerun; then
            log_warn " - Модуль amneziawg не загружен."
            awg_prebuilt_rerun_hint log_warn
        elif [[ -n "$(find "${AWG_MODULES_DIR:-/lib/modules}/$(uname -r)" -name 'amneziawg.ko*' -type f -size +0c -print -quit 2>/dev/null)" ]]; then
            # Файл модуля под это ядро есть, а модуль не загружен: это не userspace.
            # Так бывает со сборкой под другие заголовки одноимённого ядра
            # (24.04 HWE -> 26.04, замер 10 nov 2026). Её пересобирает помощник
            # версии 4; помощник версии 3 такой модуль пропускает, и тогда путь -
            # установщик, который ставит новый помощник. Без помощника, со
            # старым (1-2), с закреплённым amneziawg-dkms или со стоящим пребилтом
            # установщик этот путь не чинит, там строка прежняя.
            log_warn " - Модуль amneziawg не загружен, хотя файл модуля для ядра $(uname -r) есть на диске."
            log_warn "   Причина: journalctl -u amneziawg-ensure-module -b; dmesg | grep amneziawg"
            _kmod_helper_class
            if [[ "$_KH_CLASS" == current && "$_KH_VER" -lt 4 ]] && _kmod_installer_repair_admits; then
                log_warn "   Пересборка: помощник модуля на этом сервере версии ${_KH_VER} и такой модуль не пересобирает; обновите его и пересоберите модуль: sudo bash install_amneziawg.sh --repair-module"
            else
                log_warn "   Пересборка: sudo bash $AWG_DIR/manage_amneziawg.sh repair-module"
            fi
        else
            log_warn " - Модуль amneziawg не загружен (для userspace-режима это норма)."
        fi
    fi

    log "Правила UFW:"
    if command -v ufw &>/dev/null; then
        local _ufw_st
        _ufw_st=$(ufw status 2>/dev/null | head -1)
        [[ "$_ufw_st" == "Status: active" ]] && _c_ufw_active=true
        if [[ "$port" -eq 0 ]]; then
            # Порт не определился выше - grep по "0/udp" дал бы ложный warning.
            log_warn " - Порт не определён, проверка правила UFW пропущена."
        elif [[ "$_c_ufw_active" != true ]]; then
            # Раньше inactive UFW маскировался под "правило не найдено":
            # grep по выводу inactive-статуса не находил порт и ругался не на то.
            log_warn " - UFW не активен (${_ufw_st:-нет статуса})."
        elif ufw status 2>/dev/null | grep -qE "^${port}/udp[[:space:]]+ALLOW"; then
            # Строгий паттерн из diagnose: именно ALLOW, а не любое упоминание
            # порта (прежний grep -qw не отличал ALLOW от DENY).
            _c_allowed=true
            log " - Правило UFW для ${port}/udp есть."
        else
            log_warn " - Правило UFW для ${port}/udp не найдено! Открыть: sudo ufw allow ${port}/udp"
        fi
    else
        log_warn " - UFW не установлен."
    fi

    log "Статус AmneziaWG:"
    # Раньше awg show вызывался через process substitution без проверки exit code,
    # из-за чего check мог отрапортовать "Состояние OK" даже когда awg упал.
    # Теперь захватываем вывод и проверяем exit code (audit).
    local _awg_out _check_rc=0 _filter_ok=1
    # timeout: без него переросшие I1-I5 подвешивают check намертво
    # (amneziawg-linux-kernel-module#228). Отказ здесь и так громкий, границы
    # по времени не хватало.
    # Код возврата берётся присваиванием: в форме `if ! out=$(...); then rc=$?` $? -
    # это код отрицания, всегда 0, и ветка таймаута не срабатывала никогда. Вывод
    # идёт через фильтр секретов: awg show печатает ключ защиты заголовков открытым
    # текстом, а эти строки уходят на экран и в журнал.
    _awg_out=$(timeout 10 awg show awg0 2>&1) || _check_rc=$?
    if ! _awg_out=$(printf '%s\n' "$_awg_out" | _mask_report_secrets); then
        _awg_out=""
        _filter_ok=0
        log_error " - Фильтр секретов не отработал: вывод awg show скрыт"
        ok=0
    fi
    if [[ "$_check_rc" -ne 0 ]]; then
        [[ "$_check_rc" -eq 124 ]] && _awg_out="awg show не ответил за 10 секунд - похоже на зацикленный дамп интерфейса, проверьте размер I1-I5"
        if [[ -n "$_awg_out" ]]; then
            log_error " - awg show awg0 завершился с ошибкой:"
            while IFS= read -r _l; do log_error "  $_l"; done <<< "$_awg_out"
        else
            log_error " - awg show awg0 завершился с ошибкой (код $_check_rc)"
        fi
        ok=0
    # Вывод, скрытый отказавшим фильтром, не оценивается: предупреждение про параметры
    # обфускации было бы ложным. Упавший awg show в этом случае уже назван выше: таймаут
    # текстом, остальные коды числом.
    elif (( _filter_ok )); then
        while IFS= read -r _l; do log "  $_l"; done <<< "$_awg_out"
        # Строку jc awg show печатает только при ненулевом значении. Если её
        # нет, а строки S или H на месте, интерфейс работает с Jc = 0, и это
        # сверяется с awg0.conf: ноль, которого там нет, - расхождение.
        local _cjc
        if grep -qE '^[[:space:]]*jc:' <<< "$_awg_out"; then
            log " - Параметры обфускации: активны"
        elif grep -qE '^[[:space:]]*(s[1-4]|h[1-4]):' <<< "$_awg_out"; then
            _cjc=$(_conf_jc)
            if [[ -z "$_cjc" || "$_cjc" == 0 ]]; then
                log " - Параметры обфускации: активны (Jc = 0: junk-пакеты выключены)"
            else
                log_warn " - Параметры обфускации: на интерфейсе Jc = 0, а в awg0.conf Jc=${_cjc}. Применить конфиг: sudo systemctl restart awg-quick@awg0"
            fi
        else
            log_warn " - Параметры обфускации не обнаружены"
        fi
        # Jc за чертой amneziawg-go - по интерфейсу, то есть по тому, что
        # применено. Правило awg_jc_go_overflow из awg_common.sh записано здесь
        # же: manage сверяет с библиотекой только MAJOR.MINOR, и рядом может
        # лежать библиотека прошлого патча без этой функции. Предупреждение,
        # вердикт check оно не меняет. Длина - до арифметики, как в diagnose.
        local _ijc _ini
        _ijc=$(awk '/^[[:space:]]*jc:/ {print $2; exit}' <<< "$_awg_out")
        _ini=$(grep -cE '^[[:space:]]*i[1-5]:' <<< "$_awg_out") || true
        if [[ "$_ijc" =~ ^[0-9]+$ ]] && (( ${#_ijc} > 3 || 10#$_ijc + _ini + 1 > 128 )); then
            log_warn " - Jc=$_ijc при $_ini из I1-I5: клиенты на amneziawg-go упадут на первом рукопожатии (больше 128 пакетов в одной пачке, amneziawg-go#111). Сервер на модуле ядра работает, падают клиенты."
            log_warn "   Исправить, не трогая остальные параметры: Jc не больше 122 в $SERVER_CONF_FILE, затем sudo systemctl restart awg-quick@awg0 и sudo bash $0 regen"
        fi
    fi
    # Пакет данных той же длины, что пакет рукопожатия (Г2.14): только предупреждение,
    # вердикт check не меняется - туннель работает, теряется часть небольших пакетов.
    awg_size_collision_warn
    # Модуль ядра, доступный непривилегированным процессам через user namespaces
    # (ошибка вендора amneziawg-linux-kernel-module#233): только предупреждение,
    # вердикт check не меняется - сервер работает. Со старой библиотекой того же
    # MAJOR.MINOR функции нет: говорим, что проверка пропущена, а не молчим.
    if declare -F awg_userns_module_warn >/dev/null; then
        awg_userns_module_warn
    else
        log_warn " - Проверка доступа к модулю ядра без root пропущена: awg_common.sh старше manage. Обновите обе половины под одну версию."
    fi
    _ipopts_guard_report

    # Клиенты, чьи файлы лежат и в $AWG_DIR, и в $AWG_DIR/clients (D#436): regen,
    # modify, rename и backup им откажут, поэтому check называет их заранее.
    local _c_both=() _c_bn _c_jboth=""
    while IFS= read -r _c_bn; do
        [[ -n "$_c_bn" ]] && awg_client_in_both "$_c_bn" && _c_both+=("$_c_bn")
    done < <(sed -n 's/^#_Name = //p' "$SERVER_CONF_FILE" 2>/dev/null)
    if (( ${#_c_both[@]} )); then
        log_warn "Файлы клиентов лежат и в $AWG_DIR, и в $AWG_DIR/clients: ${_c_both[*]}. Оставьте по одной копии: пока их две, regen, modify, rename и backup отказывают."
    fi

    # Запрет block-ru (D#418): при жалобе «российский сайт не открывается» он виден
    # здесь, а не только в manage block-ru. Не действующий запрет - предупреждение,
    # вердикт check не меняется: туннель работает.
    _br_paths; _br_state
    if [[ "$_br_force" == true ]]; then
        log " - block-ru: клиентам закрыт выход на российские IPv4-адреса, сетей в наборе: ${_br_n}."
    elif [[ "$_br_en" == true ]]; then
        log_warn " - block-ru включён, но не действует: ${_br_why}"
    elif [[ "$_br_left" == true ]]; then
        log_warn " - block-ru выключен, но его правило или набор сетей остались, клиентам может быть закрыт выход на российские адреса. Снять до конца: sudo bash $0 block-ru off"
    elif [[ "$_br_left" == null ]]; then
        log_warn " - block-ru выключен, но остались ли его правило или набор, ${_br_why}"
    fi

    if [[ "${JSON_OUTPUT:-0}" -eq 1 ]]; then
        local _c_clients _jok=false _c_ep _c_jep=null _c_jexit=null
        _c_clients=$(grep -c '^\[Peer\]' "$SERVER_CONF_FILE" 2>/dev/null) || _c_clients=0
        [[ "$ok" -eq 1 ]] && _jok=true
        for _c_bn in "${_c_both[@]}"; do _c_jboth+="${_c_jboth:+,}\"$(json_escape "$_c_bn")\""; done
        # Адреса входа и выхода для GUI (#439). Вход - только сохранённый
        # AWG_ENDPOINT: без него add и regen спрашивают публичный IP у внешних
        # сервисов (до 5 с на каждый), а check опрашивают регулярно. Подоболочка
        # с пустым значением - чтобы переменная окружения не сошла за сохранённую.
        _c_ep=$(AWG_ENDPOINT=""; safe_load_config "$CONFIG_FILE" >/dev/null 2>&1; printf '%s' "${AWG_ENDPOINT:-}")
        [[ -n "$_c_ep" ]] && _c_jep="\"$(json_escape "$_c_ep")\""
        [[ -n "$_exit_ip" ]] && _c_jexit="\"$(json_escape "$_exit_ip")\""
        json_out "{\"command\":\"check\",\"ok\":$_jok,\"service\":{\"unit\":\"awg-quick@awg0\",\"active\":$_c_svc_active},\"interface\":{\"name\":\"awg0\",\"present\":$_c_present,\"mtu\":$_c_mtu,\"addresses\":[$_c_addrs]},\"port\":{\"number\":$port,\"proto\":\"udp\",\"listening\":$_c_listen,\"source\":$_c_port_src,\"init_mismatch\":$_c_port_mismatch},\"module\":{\"loaded\":$_c_mod,\"version\":$([[ -n "$_c_mod_ver" ]] && printf '"%s"' "$(json_escape "$_c_mod_ver")" || printf 'null')},\"clients\":{\"total\":$_c_clients,\"in_both_folders\":[$_c_jboth]},\"firewall\":{\"ufw_active\":$_c_ufw_active,\"port_allowed\":$_c_allowed},\"protocol\":$_c_proto_json,\"protocol_error\":$_c_proto_err,\"script_version\":\"$(json_escape "${SCRIPT_VERSION:-}")\",\"common_version\":\"$(json_escape "${AWG_COMMON_VERSION:-}")\",\"endpoint\":$_c_jep,\"exit_ip\":$_c_jexit,\"block_ru\":{\"enabled\":$_br_en,\"in_force\":$_br_force,\"networks\":${_br_nj:-${_br_n:-0}},\"leftover\":$_br_left,\"unverified\":${_br_uj:-null}}}"
    fi

    if [[ "$ok" -eq 1 ]]; then
        log "Проверка завершена: Состояние OK."
        return 0
    else
        log_error "Проверка завершена: ОБНАРУЖЕНЫ ПРОБЛЕМЫ!"
        return 1
    fi
}

# ==============================================================================
# Diagnose: self-troubleshooting с опциональным сравнением по оператору
# ==============================================================================

# Известные операторы и рекомендуемые AWG-параметры.
# Формат: jc_min jc_max jmin_lo jmin_hi jmax_offset_lo jmax_offset_hi i1_mode
#   i1_mode: random (случайный "<r N>" ЛИБО пакет осмысленной формы - см. ветку
#           random ниже), absent (I1 не должно быть), binary ("<r N><b 0xHEX>")
# Источник: ADVANCED.md operator matrix (только подтверждённые ✅ строки).
# Megafon Москва из таблицы пока 🔄 тестируется (Jc=3, Jmin=80, Jmax=268) -
# параметры широкие и не вписываются в mobile preset; добавим когда оператор
# подтвердят и зафиксируют диапазоны. T-Mobile MO US - Discussion #45 (o2me).
# ==============================================================================
# Модуль ядра: путь через помощник amneziawg-ensure-module (трек K, ядро 7.0)
# ==============================================================================

# Какой помощник стоит. _KH_CLASS:
#   current  - версия 3 и новее: есть --repair, --finish и --status (версия
#              3, v6.3.0 и старше, не пересобирает модуль, который уже лежит
#              на диске; номер версии - в _KH_VER);
#   outdated - заведомо старый: версия 1-2, либо помощник до v5.37.1, который
#              на --version отвечает кодом 2, пустым stdout и «missing or
#              unknown mode» в stderr;
#   absent   - файла нет (серверы до v5.12.0, ARM-пребилт);
#   broken   - файл есть, но не исполняется или отвечает непонятно.
# 0 - install --repair-module пустит этот сервер по пакетам: amneziawg-dkms
# стоит и не закреплён (hold), ни одного пакета amneziawg-kmod-* (ARM-пребилт)
# не стоит. 1 - иначе, и когда dpkg ответить не смог. Закреплённый пакет - это
# модуль пинового пути или ARM-пребилт; установщик отказывает и при любом
# стоящем пребилте (тот же разбор, что _awg_kmod_prebuilt_present).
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

# Без нового помощника классифицируем сервер сами, и каждый запрос
# закрывается при сбое. _KL: legacy (пребилт ARM или пакета amneziawg-dkms
# нет - их штатный путь), dkms (пакет стоит: путь PPA со старым помощником),
# query (dpkg спросить не удалось - отказ).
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

# Разбор вывода «помощник --status» (контракт - в mode_status помощника, та
# же проверка, что в установщике). Принимается только целый отчёт: каждая
# запись со всеми ключами и допустимыми значениями, ровно одна запись о
# текущем ядре, по одной path/source/module/packages, ядра без повторов,
# последняя строка status, код, совпадающий с complete. Неизвестные записи и
# лишние ключи в конце записи пропускаются. Заполняет _KS_*.
_KS_OK=0 _KS_COMPLETE=0 _KS_KIND="" _KS_REASON="" _KS_SRC="" _KS_FIX="" _KS_LOADED="" _KS_AUDIT="" _KS_TIME=""
_KS_KERNELS=()
# Аргументы: файл вывода, код возврата --status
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

# Запуск --status во временный файл и разбор; stderr помощника - в лог.
_kmod_status_run() {
    local sf code=0
    _KS_OK=0
    manage_mktempdir_var sf || return 0
    sf="$sf/status"
    timeout 60 "$AWG_ENSURE_HELPER" --status > "$sf" 2>> "$LOG_FILE" || code=$?
    _kmod_status_parse "$sf" "$code"
}

# Загрузка модуля текущего ядра и старт сервиса. 0 - модуль загружен И сервис
# активен; 1 - модуль не загружен; 2 - модуль подтверждённо загружен, сервис
# не стал активным. Успех сервиса не перекрывает сбой загрузки.
_kmod_load_and_start() {
    local cur
    cur=$(uname -r)
    if [[ ! -d "$KMOD_SYS_DIR/amneziawg" ]]; then
        if [[ -n "$(find "$KMOD_MODULES_DIR/$cur" -name 'amneziawg.ko*' -type f -size +0c -print -quit 2>/dev/null)" ]]; then
            # Помощник обновляет индекс только у ядер с заголовками, а модуль
            # без заголовков бывает: устаревший индекс не даст modprobe найти его.
            depmod -a "$cur" || log_warn "depmod -a $cur завершился с ошибкой."
            modprobe amneziawg || log_warn "modprobe amneziawg завершился с ошибкой."
        fi
    fi
    [[ -d "$KMOD_SYS_DIR/amneziawg" ]] || return 1
    _ensure_awg_quick_running awg0 || return 2
    return 0
}

# Строка JSON-массива из имён ядер (имена уже проверены разбором).
_kmod_json_list() {
    local out="" k
    for k in "$@"; do out="${out:+$out,}\"$k\""; done
    printf '[%s]' "$out"
}

# repair-module через помощник. Код: 0 - успех; 1 - сбой или отказ;
# 10 - помощник сообщил путь пребилта, пиновый путь или «пакета нет» (их
# штатный прежний путь, решает вызывающий).
_kmod_repair_via_helper() {
    local hrc=0 frc="" mrc=1 cur k rel run mod hdr pkg rmod="null" rhdr="null" ok=0 other=0 pend_mod=0
    local -a nomod=() unfin=() unk=()
    local -A khdr=()
    # Что делать с ядром без модуля: если заголовки стоят, ставить их снова
    # бесполезно, причина в другом (она в строках выше).
    _kmod_fix_hint() {
        if [[ "${khdr[$1]:-}" == ok ]]; then
            printf 'Заголовки стоят, но модуля нет (причина в строках выше): запустите repair-module снова'
        else
            printf 'Поставьте linux-headers-%s и запустите repair-module снова' "$1"
        fi
    }
    _kh() { if [[ "$JSON_OUTPUT" -eq 1 ]]; then "$AWG_ENSURE_HELPER" "$@" >&2; else "$AWG_ENSURE_HELPER" "$@"; fi; }
    cur=$(uname -r)
    _kmod_status_run
    if [[ "$_KS_OK" -ne 1 ]]; then
        _JSON_ERR="состояние модуля не получено (amneziawg-ensure-module --status)"
        log_error "Не удалось получить состояние модуля от помощника ($AWG_ENSURE_HELPER --status). Ничего не меняю; подробности в $LOG_FILE."
        return 1
    fi
    case "$_KS_KIND" in
        prebuilt|pinned|none) return 10 ;;
        ppa)
            # Неполный статус - не разрешение собирать: что-то не удалось
            # проверить, и от root это ненормально.
            if [[ "$_KS_COMPLETE" -ne 1 ]]; then
                _JSON_ERR="состояние модуля определено не полностью"
                log_error "Состояние модуля определено не полностью (часть проверок помощника не удалась, подробности в $LOG_FILE). Ничего не меняю: устраните причину и запустите repair-module снова."
                return 1
            fi ;;
        refused)
            _JSON_ERR="repair-module: путь не допущен ($_KS_REASON)"
            case "$_KS_REASON" in
                query)     log_error "Не удалось опросить dpkg или apt-mark. Ничего не меняю, повторите позже." ;;
                nodkms)    log_error "dkms не установлен: собрать модуль нечем. Ничего не меняю." ;;
                noreg)     log_error "Пакет amneziawg-dkms стоит, но модуль не зарегистрирован в DKMS. Ничего не меняю; ручной путь - ADVANCED.md, раздел kernel-70-backport-adv." ;;
                ambiguous) log_error "Регистрация модуля в DKMS не одна или указывает не туда (подробности в $LOG_FILE). Ничего не меняю." ;;
                owner)     log_error "Исходник модуля принадлежит не пакету amneziawg-dkms. Ничего не меняю." ;;
                *)         log_error "Путь восстановления не допущен ($_KS_REASON). Ничего не меняю." ;;
            esac
            return 1 ;;
    esac
    # Нет модуля и нет заголовков у текущего ядра: apt здесь не зовём (он
    # взялся бы донастраивать и то, что --finish не пропустил бы).
    for k in "${_KS_KERNELS[@]}"; do
        [[ "$k" =~ release=([^ ]+)\ running=1\ image=[01]\ module=0\ headers=missing ]] || continue
        _JSON_ERR="у текущего ядра нет заголовков"
        log_error "У текущего ядра ${BASH_REMATCH[1]} нет ни модуля AmneziaWG, ни заголовков. Поставьте их: sudo apt install linux-headers-${BASH_REMATCH[1]} - затем запустите repair-module снова."
        return 1
    done
    log "Сборка модуля помощником (--repair)..."
    _kh --repair || hrc=$?
    mrc=0; _kmod_load_and_start || mrc=$?
    if [[ "$hrc" -eq 0 ]]; then
        _kh --finish && frc=0 || frc=$?
    else
        log_warn "Помощник --repair завершился с кодом $hrc, причина выше: донастройку пакетов (dpkg --configure -a) не запускаю."
    fi
    _kmod_status_run
    log "Время проверки: $(date '+%F %T'). Снимка нет: изменения apt во время и после проверки здесь не учтены."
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
            log_warn "У ядра $rel нет модуля AmneziaWG, в него не загружайтесь. $(_kmod_fix_hint "$rel"), либо удалите это ядро."
        done
        for rel in "${unfin[@]}"; do
            log_error "Недонастроенное ядро $rel без модуля AmneziaWG: донастройка (dpkg --configure -a) сделала бы его загрузочным без туннеля. $(_kmod_fix_hint "$rel"), либо удалите это ядро."
        done
        for rel in "${unk[@]}"; do log_warn "Модуль ядра $rel проверить не удалось (каталог модулей не читается)."; done
        [[ "$_KS_FIX" == disabled ]] && log "Правка исходника отключена вручную (--revert); включить снова: sudo $AWG_ENSURE_HELPER --enable"
        if [[ "$mrc" -eq 0 && "$_KS_AUDIT" == unfinished ]]; then
            log_warn "Работающий туннель не значит, что apt починен: пакеты не донастроены."
        fi
        if [[ "$pend_mod" -eq 1 ]]; then
            log_warn "Собранный модуль не завершает настройку ядра: initramfs и загрузчик обновит dpkg --configure -a."
        fi
        [[ "$other" -eq 1 ]] && log "Загрузка модуля в другом ядре не проверена: после перезагрузки в него проверьте lsmod | grep amneziawg."
        [[ "$_KS_COMPLETE" -eq 1 ]] || log_warn "Состояние определено не полностью (часть проверок не удалась), подробности в $LOG_FILE."
        if [[ "$hrc" -eq 0 && "$mrc" -eq 0 && "${frc:-1}" -eq 0 && "$_KS_COMPLETE" -eq 1 && "$_KS_AUDIT" == empty && ${#unfin[@]} -eq 0 ]]; then
            ok=1
        fi
    else
        log_warn "Итоговое состояние модуля получить не удалось ($AWG_ENSURE_HELPER --status): перед перезагрузкой проверьте dkms status amneziawg и dpkg --audit сами."
    fi
    case "$mrc" in
        1) log_error "Модуль ядра amneziawg для $cur не загружен."
           # Помощник версии 3 пропускает ядро, у которого файл модуля уже
           # есть, и сборка под чужие заголовки одноимённого ядра остаётся.
           if [[ "$_KH_VER" -lt 4 && -n "$(find "$KMOD_MODULES_DIR/$cur" -name 'amneziawg.ko*' -type f -size +0c -print -quit 2>/dev/null)" ]]; then
               log_error "Помощник модуля на этом сервере версии ${_KH_VER}: он не пересобирает модуль, который уже лежит на диске. Обновите помощник и пересоберите модуль: sudo bash install_amneziawg.sh --repair-module (как скачать и проверить установщик - ADVANCED.md, раздел kernel-70-backport-adv)."
           fi ;;
        2) log_error "Модуль ядра в порядке, но сервис awg-quick@awg0 НЕ запустился."
           log_error "Диагностика: systemctl status awg-quick@awg0; journalctl -u awg-quick@awg0 -n 50" ;;
    esac
    if [[ "$ok" -eq 1 ]]; then
        log "Модуль и сервис текущего ядра восстановлены; недонастроенных пакетов нет. Перезагрузку команда не делает."
    else
        _JSON_ERR="${_JSON_ERR:-восстановление не завершено}"
        log_error "Восстановление не завершено (сборка: $hrc, загрузка и сервис: $mrc, пакеты: ${frc:-не запускалась}). Подробности выше."
    fi
    if [[ "$JSON_OUTPUT" -eq 1 ]]; then
        # Факт, которого нет, - null, а не false или пустой список.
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

# diagnose: модуль по загрузочным ядрам, исходник и пакеты - по --status
# помощника. Только INFO/WARN, без FAIL: старое ядро образа без заголовков
# иначе держало бы диагностику красной навсегда. Меняет счётчики ok и warn
# вызывающего.
_diag_kmod_facts() {
    local k rel run mod hdr pkg flagged=0
    _kmod_helper_class
    case "$_KH_CLASS" in
        current) ;;
        broken)
            _diag_line WARN "Помощник модуля $AWG_ENSURE_HELPER не исполняется или отвечает непонятно"
            echo "        Fix: sudo bash install_amneziawg.sh --repair-module (допуск установщик проверит сам)"
            warn=$((warn+1)); return 0 ;;
        *)
            _kmod_legacy_class
            if [[ "$_KL" == dkms ]]; then
                _diag_line WARN "Помощник модуля устарел или отсутствует: исходник под ядро 7.0 он не правит, модуль по ядрам не проверен"
                echo "        Fix: sudo bash install_amneziawg.sh --repair-module (если установщик допустит этот путь)"
                warn=$((warn+1))
            elif [[ "$_KL" == query ]]; then
                _diag_line WARN "Не удалось опросить dpkg о пакетах модуля: путь модуля не определён"
                warn=$((warn+1))
            fi
            return 0 ;;
    esac
    if [[ "$(id -u)" -ne 0 ]]; then
        _diag_line INFO "Модуль по всем ядрам: проверка требует root (sudo bash $0 diagnose)"
        return 0
    fi
    _kmod_status_run
    if [[ "$_KS_OK" -ne 1 ]]; then
        _diag_line WARN "Состояние модуля по ядрам получить не удалось ($AWG_ENSURE_HELPER --status), подробности в $LOG_FILE"
        warn=$((warn+1)); return 0
    fi
    case "$_KS_KIND" in
        ppa) ;;
        refused)
            _diag_line WARN "repair-module на этом сервере не допущен (причина: $_KS_REASON)"
            warn=$((warn+1)); return 0 ;;
        *)
            _diag_line INFO "Модуль ставился не из PPA (путь: $_KS_KIND), проверка по ядрам не выполнялась"
            return 0 ;;
    esac
    [[ "$_KS_SRC" == foreign ]] && _diag_line INFO "Исходник модуля не совпадает с проверенным: правку под ядро 7.0 помощник к нему не применяет"
    [[ "$_KS_FIX" == disabled ]] && _diag_line INFO "Правка исходника отключена вручную (--revert); включить: sudo $AWG_ENSURE_HELPER --enable"
    for k in "${_KS_KERNELS[@]}"; do
        [[ "$k" =~ release=([^ ]+)\ running=([01])\ image=[01]\ module=([^ ]+)\ headers=([^ ]+)\ package=([^ ]+) ]] || continue
        rel="${BASH_REMATCH[1]}" run="${BASH_REMATCH[2]}" mod="${BASH_REMATCH[3]}" hdr="${BASH_REMATCH[4]}" pkg="${BASH_REMATCH[5]}"
        # Заголовки стоят - ставить их снова бесполезно.
        local _dfix="sudo apt install linux-headers-$rel, затем sudo bash $0 repair-module (или удалите это ядро)"
        [[ "$hdr" == ok ]] && _dfix="sudo bash $0 repair-module (заголовки стоят; если модуль снова не появится, причина будет в выводе) или удалите это ядро"
        if [[ "$mod" == 0 && "$pkg" == unfinished ]]; then
            _diag_line WARN "Недонастроенное ядро $rel без модуля AmneziaWG: донастройка сделала бы его загрузочным без туннеля"
            echo "        Fix: $_dfix"
            warn=$((warn+1)); flagged=1
        elif [[ "$run" -eq 1 && "$mod" == 0 ]]; then
            # Загруженный модуль переживает удаление файла: проверка «модуль
            # загружен» выше этого не видит, а перезагрузка оставит без туннеля.
            _diag_line WARN "У текущего ядра $rel нет файла модуля AmneziaWG на диске: после перезагрузки туннеля не будет"
            echo "        Fix: sudo bash $0 repair-module"
            warn=$((warn+1)); flagged=1
        elif [[ "$run" -eq 0 && "$mod" == 0 ]]; then
            _diag_line WARN "У ядра $rel нет модуля AmneziaWG: в него не загружайтесь"
            echo "        Fix: $_dfix"
            warn=$((warn+1)); flagged=1
        elif [[ "$mod" == unknown ]]; then
            _diag_line WARN "Модуль ядра $rel проверить не удалось (каталог модулей не читается)"
            warn=$((warn+1)); flagged=1
        fi
        if [[ "$hdr" == broken ]]; then
            _diag_line WARN "Ссылка на заголовки ядра $rel битая ($KMOD_MODULES_DIR/$rel/build): модуль для него не собирается"
            warn=$((warn+1)); flagged=1
        fi
    done
    case "$_KS_AUDIT" in
        unfinished)
            _diag_line WARN "Есть недонастроенные пакеты (dpkg --audit): работающий туннель не значит, что apt починен"
            echo "        Fix: sudo bash $0 repair-module"
            warn=$((warn+1)); flagged=1 ;;
        failed)
            _diag_line WARN "dpkg --audit не выполнился: недонастроенные пакеты не проверены"
            warn=$((warn+1)); flagged=1 ;;
    esac
    if [[ "$_KS_COMPLETE" -ne 1 ]]; then
        _diag_line WARN "Состояние модуля по ядрам определено не полностью, подробности в $LOG_FILE"
        warn=$((warn+1)); flagged=1
    fi
    if [[ "$flagged" -eq 0 ]]; then
        _diag_line OK "Модуль на диске у всех загрузочных ядер, недонастроенных пакетов нет"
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

# Вывод одной строки результата с цветом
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

# Главная функция: пробегается по health-checks + опционально сравнивает с оператором
# _diag_cps_guard : размер CPS из КОНФИГА, до любого `awg show` В ДИАГНОСТИКЕ.
# ⚠️ Это утверждение про diagnose, а не про весь скрипт: у check, stats, show
# и list своей проверки размера нет, они защищены только таймаутом.
#
# Отдельной функцией, а не куском diagnose_server, по двум причинам. Во-первых,
# так её можно прогнать в тесте: `source` самого скрипта запускает main и
# печатает справку, а извлечение функции awk-диапазоном - принятый здесь приём.
# Во-вторых, у блока появляется имя, по которому видно, что он делает.
#
# Пишет в вызывающего две переменные: `_cps_unsafe` (1 = дальше интерфейс не
# читать) и `warn` (счётчик предупреждений диагностики).
_diag_cps_guard() {
    # 0. Размер CPS - СЧИТАЕТСЯ ИЗ ФАЙЛА И ДО ЛЮБОГО `awg show`.
    # Порядок тут не стилистический. Дальше I1 читается из `awg show`, а именно
    # этот вызов и зависает, когда I1-I5 слишком велики: дамп интерфейса
    # перестаёт продвигаться и повторяется бесконечно (upstream #228). Проверка,
    # стоящая после него, не напечаталась бы никогда - ровно в том случае, ради
    # которого написана.
    local _cps_i _cps_total=0 _cps_vals=()
    local _cps_rc=0
    if [[ -r "$SERVER_CONF_FILE" ]]; then
        for _cps_i in I1 I2 I3 I4 I5; do
            _cps_vals+=("$(sed -n "s/^[[:space:]]*${_cps_i}[[:space:]]*=[[:space:]]*//p" "$SERVER_CONF_FILE" | head -n 1)")
        done
        _cps_total=$(awg_cps_decoded_size "${_cps_vals[@]}") || _cps_rc=$?
        # Порог с запасом. Апстрим называет опасной зоной примерно 3.5 КБ, но
        # точная граница зависит от длины имени интерфейса, наличия ключа защиты
        # заголовков и семейства адреса каждого пира, то есть считать её у себя
        # мы не можем. Наш генератор даёт максимум 128 байт (до сентября 2026 было
        # 256), документированные рецепты - столько же, поэтому килобайт заведомо означает правку руками, а
        # до зацикливания остаётся кратный запас.
        if [[ "$_cps_total" =~ ^[0-9]+$ && "$_cps_total" -gt 1024 ]]; then
            _cps_unsafe=1
            _diag_line WARN "CPS (I1-I5) занимает ${_cps_total} байт - это много"
            echo "        Слишком большие I1-I5 подвешивают чтение интерфейса: дамп перестаёт"
            echo "        продвигаться и повторяется бесконечно, а на роутере это роняет устройство."
            # Путь берём из переменной, а не литералом: сообщение обязано
            # называть тот файл, который мы прочитали.
            echo "        Fix: сократить I1-I5 в $SERVER_CONF_FILE, затем"
            echo "        sudo systemctl restart awg-quick@awg0"
            warn=$((warn+1))
        elif [[ "$_cps_rc" -ne 0 || ! "$_cps_total" =~ ^[0-9]+$ ]]; then
            # Разобрать не удалось. Занижение неотличимо от «размер маленький»,
            # поэтому молчать нельзя: считаем размер небезопасным и говорим об
            # этом, а не выдаём непроверенное за проверенное.
            _cps_unsafe=1
            _diag_line WARN "размер CPS (I1-I5) определить не удалось - в конфиге нераспознанные теги"
            warn=$((warn+1))
        fi
    else
        # Тот же класс: «не смог прочитать» обязано звучать, иначе следующий
        # шаг пойдёт на опасный дамп с видом, будто проверка прошла.
        _cps_unsafe=1
        _diag_line WARN "конфиг $SERVER_CONF_FILE не прочитан - размер CPS не проверен"
        warn=$((warn+1))
    fi
}

diagnose_server() {
    case $- in *x*) _awg_xtrace_guard diagnose_server; return ;; esac
    local carrier="${CLI_CARRIER}"
    local ok=0 warn=0 fail=0

    log "Диагностика сервера AmneziaWG..."
    if [[ -n "$carrier" ]] && ! _diagnose_carrier_known "$carrier" >/dev/null; then
        log_error "Неизвестный оператор: '$carrier'"
        log_error "Поддерживаемые: $(_diagnose_carrier_list)"
        return 1
    fi

    local _cps_unsafe=0
    _diag_cps_guard

    # 1. Kernel module
    if lsmod 2>/dev/null | awk '$1 == "amneziawg" {f=1} END {exit !f}'; then
        local _d_mod_ver _d_mod_build
        # 🔴 Поколение протокола по строке версии НЕ выводим. Здесь стояла
        # догадка `== 3.*` -> литерал "AmneziaWG 3.0", и она врала: замер на
        # стенде 30 aug 2026 дал `3.1.20260812` и для сборки PPA от 14 aug, и
        # для сборки от 28 aug, то есть 3.1-модуль объявлялся третьей нулевой.
        # Тот же запрет уже стоял в check выше ("не выводим протокол по
        # догадке"), но этот путь его не соблюдал.
        # Сборку различают srcversion и версия пакета - их и печатаем: без них
        # отчёт не отвечает на вопрос, какая сборка у пользователя.
        _d_mod_ver=$(awg_module_version)
        _d_mod_build=$(awg_module_build_id)
        if [[ -n "$_d_mod_ver" && -n "$_d_mod_build" ]]; then
            _diag_line OK "Модуль ядра amneziawg загружен (версия $_d_mod_ver; $_d_mod_build)"
        elif [[ -n "$_d_mod_ver" ]]; then
            _diag_line OK "Модуль ядра amneziawg загружен (версия $_d_mod_ver)"
        elif [[ -n "$_d_mod_build" ]]; then
            _diag_line OK "Модуль ядра amneziawg загружен ($_d_mod_build)"
        else
            _diag_line OK "Модуль ядра amneziawg загружен"
        fi
        ok=$((ok+1))
    else
        _diag_line FAIL "Модуль ядра amneziawg НЕ загружен"
        echo "        Fix: sudo bash $0 repair-module"
        fail=$((fail+1))
    fi

    # 1b. Модуль по загрузочным ядрам, исходник, пакеты (трек K, ядро 7.0).
    _diag_kmod_facts

    # 1a. Поколение конфигурации - по маркеру установки. Строка стоит рядом с
    # версией модуля намеренно: модуль третьей линии и конфигурация второй -
    # штатное сочетание, и без пояснения их легко принять за расхождение.
    local _d_gen=""
    if _d_gen=$(_awg_generation_from_init "$CONFIG_FILE"); then
        _diag_line INFO "Поколение конфигурации: $_d_gen (по маркеру установки; версия модуля поколение не определяет)"
    else
        _diag_line FAIL "Маркер поколения AWG_PROTOCOL в $CONFIG_FILE не читается: поколение конфигурации неизвестно"
        fail=$((fail+1))
    fi

    # 1c. Пакет данных той же длины, что пакет рукопожатия (Г2.14): часть небольших
    # пакетов молча теряется. Предупреждение, не провал: туннель работает.
    local _sc_msg _sc_fix
    while IFS=$'\t' read -r _sc_msg _sc_fix; do
        [[ -n "$_sc_msg" ]] || continue
        _diag_line WARN "$_sc_msg"
        echo "        Fix: $_sc_fix"
        warn=$((warn+1))
    done <<< "$(awg_size_collision_lines)"

    # 1d. Модуль ядра доступен непривилегированным процессам через user namespaces
    # (amneziawg-linux-kernel-module#233). Предупреждение, не провал: сервер работает.
    local _un_msg _un_fix
    if declare -F awg_userns_module_lines >/dev/null; then
        while IFS=$'\t' read -r _un_msg _un_fix; do
            [[ -n "$_un_msg" ]] || continue
            _diag_line WARN "$_un_msg"
            echo "        Fix: $_un_fix"
            warn=$((warn+1))
        done <<< "$(awg_userns_module_lines)"
    else
        _diag_line WARN "Проверка доступа к модулю ядра без root пропущена: awg_common.sh старше manage"
        echo "        Fix: обновите обе половины (manage и awg_common.sh) под одну версию"
        warn=$((warn+1))
    fi

    # 2. Service active
    if systemctl is-active --quiet awg-quick@awg0 2>/dev/null; then
        _diag_line OK "Сервис awg-quick@awg0 активен"; ok=$((ok+1))
    else
        _diag_line FAIL "Сервис awg-quick@awg0 НЕактивен"
        echo "        Fix: sudo systemctl start awg-quick@awg0"
        fail=$((fail+1))
    fi

    # 2a. Запрет block-ru (D#418): клиенты не открывают российские сайты нарочно.
    _br_paths; _br_state
    if [[ "$_br_force" == true ]]; then
        _diag_line INFO "block-ru: клиентам закрыт выход на российские IPv4-адреса, сетей в наборе: ${_br_n} (выключить: sudo bash $0 block-ru off)"
    elif [[ "$_br_en" == true ]]; then
        _diag_line WARN "block-ru включён, но не действует: ${_br_why}"
        warn=$((warn+1))
    elif [[ "$_br_left" == true ]]; then
        _diag_line WARN "block-ru выключен, но его правило или набор сетей остались: клиентам может быть закрыт выход на российские адреса"
        echo "        Fix: sudo bash $0 block-ru off"
        warn=$((warn+1))
    elif [[ "$_br_left" == null ]]; then
        _diag_line WARN "block-ru выключен, но остались ли его правило или набор, ${_br_why}"
        warn=$((warn+1))
    else
        _diag_line INFO "block-ru выключен: российские адреса клиентам открыты"
    fi

    # 3. Interface awg0 UP
    if ip link show awg0 2>/dev/null | grep -qE "state (UP|UNKNOWN)"; then
        local awg_ip
        awg_ip=$(ip -4 -o addr show awg0 2>/dev/null | awk '{print $4; exit}')
        _diag_line OK "Интерфейс awg0 UP (${awg_ip:-?})"; ok=$((ok+1))
    else
        _diag_line FAIL "Интерфейс awg0 не UP (или не существует)"
        fail=$((fail+1))
    fi

    # 4. sysctl ip_forward
    local fwd
    fwd=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo "?")
    if [[ "$fwd" == "1" ]]; then
        _diag_line OK "sysctl net.ipv4.ip_forward=1"; ok=$((ok+1))
    else
        _diag_line FAIL "sysctl net.ipv4.ip_forward=$fwd (требуется 1)"
        echo "        Fix: echo 'net.ipv4.ip_forward=1' | sudo tee -a /etc/sysctl.d/99-awg.conf && sudo sysctl --system"
        fail=$((fail+1))
    fi

    # 5. BBR congestion control (recommended, not required)
    local cc
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "?")
    if [[ "$cc" == "bbr" ]]; then
        _diag_line OK "sysctl tcp_congestion_control=bbr"; ok=$((ok+1))
    else
        _diag_line WARN "sysctl tcp_congestion_control=$cc (рекомендуется bbr)"
        warn=$((warn+1))
    fi

    # 6. UFW state + AWG port
    safe_load_config "$CONFIG_FILE" 2>/dev/null
    # Порт берётся без дефолта: подставить 39743 и отчитаться по нему значило бы
    # утверждать про порт, которого в конфиге нет. Заодно значение больше не
    # попадает сырым в regex ниже, где '.*' совпадал с любым правилом. Источник -
    # ListenPort живого awg0.conf, init только без этой строки (_server_port_resolve).
    local awg_port _drift
    _server_port_resolve
    awg_port="$_SRV_PORT"
    if command -v ufw &>/dev/null; then
        local ufw_st
        ufw_st=$(ufw status 2>/dev/null | head -1)
        if [[ "$awg_port" -eq 0 ]]; then
            # Состояние фаервола называю и здесь: это отдельная находка, и
            # терять её из-за неисправного порта нельзя.
            local _ufw_state_txt="UFW active"
            [[ "$ufw_st" == "Status: active" ]] || _ufw_state_txt="UFW не active ($ufw_st)"
            if (( _SRV_PORT_BAD )); then
                _diag_line FAIL "${_ufw_state_txt}; порт в $_SRV_PORT_FILE некорректный ('$(_port_shown "$_SRV_PORT_RAW")'), правило не проверено"
                fail=$((fail+1))
            else
                _diag_line WARN "${_ufw_state_txt}; порт в конфиге не найден, правило не проверено"
                warn=$((warn+1))
            fi
        elif [[ "$ufw_st" == "Status: active" ]]; then
            if ufw status 2>/dev/null | grep -qE "^${awg_port}/udp[[:space:]]+ALLOW"; then
                _diag_line OK "UFW active, ${awg_port}/udp ALLOW"; ok=$((ok+1))
            else
                _diag_line WARN "UFW active, но ${awg_port}/udp не в ALLOW (трафик может не приходить)"
                echo "        Fix: sudo ufw allow ${awg_port}/udp"
                warn=$((warn+1))
            fi
        else
            _diag_line WARN "UFW не active ($ufw_st)"; warn=$((warn+1))
        fi
    else
        _diag_line WARN "ufw не установлен"; warn=$((warn+1))
        # Без ufw проверки правила нет, но битый порт - отдельная находка, и
        # отсутствие ufw не должно её прятать.
        if (( _SRV_PORT_BAD )); then
            _diag_line FAIL "порт в $_SRV_PORT_FILE некорректный ('$(_port_shown "$_SRV_PORT_RAW")')"
            fail=$((fail+1))
        fi
    fi
    _drift=$(_server_port_drift_text)
    if [[ -n "$_drift" ]]; then
        _diag_line WARN "$_drift"; warn=$((warn+1))
    fi

    # 7. Peer count
    # 🔴 Дамп интерфейса пропускается, если размер CPS признан небезопасным:
    # предупредить и тут же полезть в тот самый вызов, который зацикливается,
    # значит не защитить никого. Таймаут ограничивает время, но не память, а
    # растущий читатель на роутере как раз память и съедает.
    local peer_count _peers_out _show_rc=0
    if [[ "$_cps_unsafe" -eq 1 ]]; then
        _diag_line WARN "чтение интерфейса пропущено из-за размера CPS (см. выше)"
        warn=$((warn+1))
    elif _peers_out=$(timeout 10 awg show awg0 peers 2>/dev/null); then
        peer_count=$(printf '%s\n' "$_peers_out" | grep -c . || true)
        _diag_line INFO "Peers сконфигурировано: $peer_count"
    else
        # 🔴 Раньше здесь стоял конвейер с `wc -l`, и код возврата терялся в
        # нём целиком: при таймауте печаталось «Peers сконфигурировано: 0», то
        # есть «не смог проверить» читалось как «проверил, пиров нет». Код 124
        # называется отдельно - он означает ровно тот зацикленный дамп, ради
        # которого написана вся эта проверка.
        _show_rc=$?
        if [[ "$_show_rc" -eq 124 ]]; then
            _diag_line FAIL "awg show не ответил за 10 секунд - похоже на зацикленный дамп интерфейса"
            fail=$((fail+1))
            # 🔴 Зацикливание живёт на ИНТЕРФЕЙСЕ, а сторож читает ФАЙЛ, и эти
            # два состояния расходятся: у выполнившего наш же совет «сократить
            # I1-I5» файл уже мал, а интерфейс ещё нет. Раз вызов только что
            # завис, шаг 8 обязан в него не ходить - иначе мы удваиваем ровно
            # ту экспозицию, ради которой всё это написано.
            _cps_unsafe=1
        else
            _diag_line WARN "awg show завершился с кодом $_show_rc - число пиров не определено"
            warn=$((warn+1))
        fi
    fi

    # 8. AWG params snapshot (один вызов awg show вместо четырёх)
    # 🔴 Состояние ТРЁХЗНАЧНОЕ, а не «строка пустая». Пустая строка одинаково
    # означает «параметра нет» и «мы до интерфейса не дошли», и это
    # противоположные утверждения: сторож срабатывает ровно тогда, когда I1
    # огромен, а прежняя форма ${i1:-absent} печатала в этот момент
    # «I1=absent». Соврать про I1 в отчёте о слишком большом I1 - худшее, что
    # эта команда могла сделать.
    local _awg_show="" _awg_read=0 _show2_rc=0 jc jmin jmax i1
    if [[ "$_cps_unsafe" -ne 1 ]]; then
        # stderr не выбрасываем: полоса ВЫШЕ зацикливания отвечает
        # `Unable to access interface: Message too long`, и это единственная
        # строка, которая называет причину. Голый код возврата вместо неё -
        # потеря диагностики на ровном месте.
        if _awg_show=$(timeout 10 awg show awg0 2>&1); then
            _awg_read=1
        else
            _show2_rc=$?
            if [[ "$_show2_rc" -eq 124 ]]; then
                _diag_line FAIL "awg show не ответил за 10 секунд - параметры интерфейса не прочитаны"
                fail=$((fail+1))
                _cps_unsafe=1
            else
                # Первая строка ошибки идёт в отчёт, который публикуют в issue: через фильтр.
                _awg_show=$(printf '%s\n' "${_awg_show%%$'\n'*}" | _mask_report_secrets) || _awg_show="вывод скрыт: фильтр секретов не отработал"
                _diag_line WARN "awg show завершился с кодом $_show2_rc - параметры интерфейса не прочитаны${_awg_show:+: ${_awg_show}}"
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
        # Строки jc, jmin и jmax awg show печатает только ненулевыми. Если jc
        # нет, а строки S или H на месте, интерфейс работает с Jc = 0 (и с нулём
        # в отсутствующих jmin/jmax), и это сверяется с awg0.conf. Без строк S
        # и H отсутствие jc ничего не доказывает: Jc остаётся неизвестным, а не
        # нулевым. Непрочитанный интерфейс идёт веткой else ниже.
        local _jc_note="" _cjc
        if [[ -z "$jc" ]] && grep -qE '^[[:space:]]*(s[1-4]|h[1-4]):' <<< "$_awg_show"; then
            jc=0
            jmin="${jmin:-0}"
            jmax="${jmax:-0}"
            _jc_note=" (junk-пакеты выключены)"
        fi
        _diag_line INFO "AWG params: Jc=${jc:-?}${_jc_note} Jmin=${jmin:-?} Jmax=${jmax:-?} I1=${i1:-absent}"
        if [[ -z "$jc" ]]; then
            _diag_line WARN "в выводе awg show нет параметров обфускации (строк jc, S и H): значения не проверялись"
            warn=$((warn+1))
        elif [[ -n "$_jc_note" ]]; then
            _cjc=$(_conf_jc)
            if [[ -n "$_cjc" && "$_cjc" != 0 ]]; then
                _diag_line WARN "на интерфейсе Jc=0, а в awg0.conf Jc=${_cjc}: конфиг не применён"
                echo "        Fix: sudo systemctl restart awg-quick@awg0"
                warn=$((warn+1))
            fi
        fi
        # Jc за чертой amneziawg-go: правило awg_jc_go_overflow из awg_common.sh,
        # но записанное здесь - блок шага 8 исполняется и сам по себе. Длина
        # проверяется до арифметики: огромное число bash молча заворачивает.
        local _dni
        _dni=$(grep -cE '^[[:space:]]*i[1-5]:' <<< "$_awg_show") || true
        if [[ "$jc" =~ ^[0-9]+$ ]] && (( ${#jc} > 3 || 10#$jc + _dni + 1 > 128 )); then
            _diag_line WARN "Jc=$jc при $_dni из I1-I5: клиенты на amneziawg-go упадут на первом рукопожатии (больше 128 пакетов в одной пачке, amneziawg-go#111)"
            echo "        Fix: Jc не больше 122 в awg0.conf, затем sudo systemctl restart awg-quick@awg0 и sudo bash $0 regen"
            warn=$((warn+1))
        fi
        # Модуль ядра пару Jmin/Jmax между собой не сравнивает, и при Jmin больше
        # Jmax пишет мусорный пакет за границу буфера размера Jmax
        # (amneziawg-linux-kernel-module#225). Наш генератор такую пару не
        # выдаёт; она появляется только ручной правкой awg0.conf.
        # awg show печатает jmin и jmax только ненулевыми, поэтому отсутствующая
        # строка значит 0: Jmin без Jmax (или Jmax = 0) - та же недопустимая пара.
        local _jmin_n="${jmin:-0}" _jmax_n="${jmax:-0}"
        if [[ "$_jmin_n" =~ ^[0-9]+$ && "$_jmax_n" =~ ^[0-9]+$ && "$_jmin_n" -gt "$_jmax_n" ]]; then
            _diag_line FAIL "Jmin ($_jmin_n) больше Jmax ($_jmax_n): пара недопустима, модуль ядра с ней пишет за границу буфера (amneziawg-linux-kernel-module#225)"
            echo "        Fix: в awg0.conf сделать Jmax не меньше Jmin, затем sudo systemctl restart awg-quick@awg0"
            fail=$((fail+1))
        fi
    else
        _diag_line INFO "AWG params: интерфейс не прочитан, значения не проверялись"
    fi

    # 9. Carrier comparison
    # 🔴 Сравнивать непрочитанное нельзя. У профиля со значением i1_mode=absent
    # проверка `[[ -z "$i1" ]]` на непрочитанном интерфейсе давала зелёный OK
    # «I1 отсутствует» - галочку, удостоверяющую ровно то условие, из-за
    # которого мы отказались смотреть, да ещё и в итоговом счётчике.
    if [[ -n "$carrier" && "$_awg_read" -ne 1 ]]; then
        echo ""
        log "Сравнение с профилем оператора '$carrier'..."
        _diag_line WARN "пропущено: параметры интерфейса не прочитаны, сравнивать не с чем"
        warn=$((warn+1))
    elif [[ -n "$carrier" ]]; then
        echo ""
        log "Сравнение с профилем оператора '$carrier'..."
        local row
        row=$(_diagnose_carrier_known "$carrier")
        # row: jc_min jc_max jmin_lo jmin_hi jmax_off_lo jmax_off_hi i1_mode
        local rc_jc_min rc_jc_max rc_jmin_lo rc_jmin_hi rc_jmax_off_lo rc_jmax_off_hi rc_i1
        read -r rc_jc_min rc_jc_max rc_jmin_lo rc_jmin_hi rc_jmax_off_lo rc_jmax_off_hi rc_i1 <<<"$row"

        # Jc range check
        if [[ -n "$jc" && "$jc" =~ ^[0-9]+$ && "$jc" -ge "$rc_jc_min" && "$jc" -le "$rc_jc_max" ]]; then
            _diag_line OK "Jc=$jc в диапазоне [$rc_jc_min..$rc_jc_max] для $carrier"; ok=$((ok+1))
        else
            _diag_line WARN "Jc=${jc:-?} вне рекомендуемого [$rc_jc_min..$rc_jc_max] для $carrier"
            warn=$((warn+1))
        fi

        # Jmin range check
        if [[ -n "$jmin" && "$jmin" =~ ^[0-9]+$ && "$jmin" -ge "$rc_jmin_lo" && "$jmin" -le "$rc_jmin_hi" ]]; then
            _diag_line OK "Jmin=$jmin в диапазоне [$rc_jmin_lo..$rc_jmin_hi] для $carrier"; ok=$((ok+1))
        else
            _diag_line WARN "Jmin=${jmin:-?} вне рекомендуемого [$rc_jmin_lo..$rc_jmin_hi] для $carrier"
            warn=$((warn+1))
        fi

        # Jmax offset check (Jmax should be in [Jmin+off_lo, Jmin+off_hi])
        if [[ -n "$jmax" && -n "$jmin" && "$jmax" =~ ^[0-9]+$ && "$jmin" =~ ^[0-9]+$ ]]; then
            local jmax_off=$((jmax - jmin))
            if [[ "$jmax_off" -ge "$rc_jmax_off_lo" && "$jmax_off" -le "$rc_jmax_off_hi" ]]; then
                _diag_line OK "Jmax-Jmin=$jmax_off в диапазоне [$rc_jmax_off_lo..$rc_jmax_off_hi]"; ok=$((ok+1))
            else
                _diag_line WARN "Jmax-Jmin=$jmax_off вне [$rc_jmax_off_lo..$rc_jmax_off_hi] (для $carrier меньше Jmax часто стабильнее)"
                warn=$((warn+1))
            fi
        else
            _diag_line WARN "Jmax-Jmin не удалось вычислить (Jmax=${jmax:-?}, Jmin=${jmin:-?})"
            warn=$((warn+1))
        fi

        # I1 mode check
        case "$rc_i1" in
            absent)
                if [[ -z "$i1" || "$i1" == "absent" ]]; then
                    _diag_line OK "I1 отсутствует (требуется для $carrier)"; ok=$((ok+1))
                else
                    _diag_line WARN "I1=$i1, но $carrier требует I1=absent"
                    echo "        Fix: отредактировать /etc/amnezia/amneziawg/awg0.conf, удалить строку 'I1 = ...', sudo systemctl restart awg-quick@awg0"
                    warn=$((warn+1))
                fi
                ;;
            random)
                if [[ -n "$i1" && "$i1" =~ ^\<r\ [0-9]+\>$ ]]; then
                    _diag_line OK "I1 random ($i1) - подходит для $carrier"; ok=$((ok+1))
                elif awg_cps_is_shaped "$i1"; then
                    # 🔴 Не ругаться на собственный дефолт. С сентября 2026
                    # установщик пишет I1 формы DNS-ответа, и профиль оператора,
                    # собранный на форме `<r N>`, эту форму подтверждает, но
                    # обратного не утверждает. Прежняя редакция сваливала любой
                    # структурный пакет в «нестандартный формат» и тем толкала
                    # пользователя обратно к случайным байтам - ровно к тому,
                    # что на МТС замерено как неработающее.
                    #
                    # Что считать структурой - решает awg_cps_is_shaped, и её
                    # границы объяснены там же. Здесь важно, почему проверка
                    # вынесена в общую библиотеку: первые две редакции этого
                    # условия писались прямо тут и обе оказались слишком
                    # широкими (сначала подстрока `<b 0x...>`, потом якорь,
                    # пропускавший `<r 99>` и непереносимый `<c>`). Одна
                    # проверка в одном месте - и её можно испытать напрямую.
                    _diag_line OK "I1 структурный ($i1)"; ok=$((ok+1))
                    echo "        Профиль $carrier подтверждён на форме <r N>; структурный пакет на нём отдельно не замерялся. На МТС (Москва) пакет такой формы прошёл там, где случайный не прошёл ни разу."
                elif [[ -z "$i1" ]]; then
                    _diag_line WARN "I1 отсутствует, $carrier обычно работает с I1 random (<r N>)"
                    warn=$((warn+1))
                else
                    _diag_line WARN "I1=$i1 нестандартный формат (для $carrier обычно <r N>)"
                    warn=$((warn+1))
                fi
                ;;
            binary)
                if [[ -n "$i1" && "$i1" =~ ^\<r\ [0-9]+\>\<b\ 0x[0-9A-Fa-f]+\> ]]; then
                    _diag_line OK "I1 binary ($i1) - подходит для $carrier"; ok=$((ok+1))
                else
                    _diag_line WARN "I1=${i1:-absent}, $carrier (T-Mobile MO) требует binary I1 (<r N><b 0xHEX>)"
                    warn=$((warn+1))
                fi
                ;;
        esac
    fi

    # Summary
    echo ""
    log "Итого: OK=$ok WARN=$warn FAIL=$fail"
    if [[ "$fail" -gt 0 ]]; then
        return 1
    fi
    return 0
}

# ==============================================================================
# Список клиентов
# ==============================================================================

list_clients() {
    case $- in *x*) _awg_xtrace_guard list_clients; return ;; esac
    log "Получение списка клиентов..."
    local clients
    clients=$(grep '^#_Name = ' "$SERVER_CONF_FILE" | sed 's/^#_Name = //' | sort) || clients=""
    if [[ -z "$clients" ]]; then
        if [[ "$JSON_OUTPUT" -eq 1 ]]; then
            json_out "[]"
        else
            log "Клиенты не найдены."
        fi
        return 0
    fi

    local verbose=$VERBOSE_LIST
    local act=0 tot=0

    # Однопроходный парсинг серверного конфига: name → pubkey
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

    # Однопроходный парсинг awg show dump: pubkey → handshake timestamp
    local -A _pk_to_hs
    # 🔴 Пустой дамп НЕ означает «ни у кого нет рукопожатия». Таймаут добавлен
    # этим же релизом, и без разбора отказа он превратил заметное зависание в
    # правдоподобную и полностью неверную таблицу: всем клиентам «Нет
    # handshake», в --json тем же составом. Честное состояние в коде уже есть -
    # это дефолт "Нет данных"/no_data, надо просто его не затирать.
    local awg_dump _dump_ok=0 _dump_rc=0
    if awg_dump=$(timeout 10 awg show awg0 dump 2>/dev/null); then
        _dump_ok=1
    else
        _dump_rc=$?
        awg_dump=""
        if [[ "$_dump_rc" -eq 124 ]]; then
            log_warn "awg show dump не ответил за 10 секунд - состояние клиентов неизвестно (похоже на зацикленный дамп: проверьте размер I1-I5)"
        else
            log_warn "awg show dump завершился с кодом $_dump_rc - состояние клиентов неизвестно"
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
            printf "%-20s | %-7s | %-7s | %-36s | %-15s | %s\n" "Имя клиента" "Conf" "QR" "IP-адрес" "Ключ (нач.)" "Статус"
            printf -- "-%.0s" {1..114}
            echo
        else
            printf "%-20s | %-7s | %-7s | %s\n" "Имя клиента" "Conf" "QR" "Статус"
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

        local cf="?" png="?" pk="-" ip="-" ip6="-" st="Нет данных" st_code="no_data"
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
                    # Адрес стока IPv6 (режим 2) - служебный, не IPv6 клиента.
                    # declare -F: библиотека того же MAJOR.MINOR, но старше
                    # патчем, этой функции не знает.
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
                # Ключ известен, состояние интерфейса - нет. Оставляем дефолт
                # "Нет данных"/no_data: он и означает «не смотрели».
                pk="${current_pk:0:10}..."
            elif [[ -n "$current_pk" ]]; then
                pk="${current_pk:0:10}..."
                local handshake="${_pk_to_hs[$current_pk]:-0}"
                if [[ "$handshake" =~ ^[0-9]+$ && "$handshake" -gt 0 ]]; then
                    local diff=$((now - handshake))
                    if [[ $diff -lt 180 ]]; then
                        st="Активен"; st_code="active"
                        [[ "$NO_COLOR" -eq 0 ]] && color_start="\033[0;32m"
                        ((act++))
                    elif [[ $diff -lt 86400 ]]; then
                        st="Недавно"; st_code="recent"
                        [[ "$NO_COLOR" -eq 0 ]] && color_start="\033[0;33m"
                        ((act++))
                    else
                        st="Нет handshake"; st_code="no_handshake"
                        [[ "$NO_COLOR" -eq 0 ]] && color_start="\033[0;37m"
                    fi
                else
                    st="Нет handshake"; st_code="no_handshake"
                    [[ "$NO_COLOR" -eq 0 ]] && color_start="\033[0;37m"
                fi
            else
                pk="?"
                st="Ошибка ключа"; st_code="key_error"
                [[ "$NO_COLOR" -eq 0 ]] && color_start="\033[0;31m"
            fi
        fi
        # Срок действия. Читаем в ОБОИХ режимах вывода: таблице нужна строка
        # остатка, а JSON отдаёт expires_at (issue #250) - без него внешний
        # потребитель не отличит клиента со сроком от бессрочного, не читая
        # файлы на сервере.
        #
        # Три состояния, и они РАЗНЫЕ. Метки нет - клиент бессрочный, оба ключа
        # null. Метка прочитана и разобрана - число. Метка ЕСТЬ, но значение из
        # неё получить не удалось - expires_at остаётся null, а expires_at_error
        # становится "unreadable". Разница между первым и третьим принципиальна:
        # голый null означал бы «бессрочный по замыслу», хотя срок кто-то задал.
        # Причина, по которой не удалось, уходит в log_warn (stderr и журнал),
        # потому что потребителю JSON нужен один вопрос - можно ли доверять
        # значению, - а разбираться с конкретным файлом будет администратор.
        #
        # Числом считается ТОЛЬКО каноническая десятичная запись не длиннее 15
        # знаков. Ведущий ноль отвергается не из педантизма: JSON такие числа
        # запрещает, и строгий разборщик у потребителя (Python, .NET, Go) уронил
        # бы ВЕСЬ документ из-за одного клиента. Длина ограничена по той же
        # причине - значение за пределами int64 отвергнут Go и .NET, а bash
        # вдобавок молча заворачивает такое число в арифметике.
        # 🔴 Предел именно 15, а не «сколько похоже на дату»: parse_duration
        # верхней границы не имеет, и --expires=100000d даёт законные 11 знаков.
        # Более тесный предел молча ломал бы такой срок - клиент жил бы вечно, а
        # выдача называла его метку нечитаемой. 15 знаков заведомо внутри int64 и
        # внутри точного диапазона чисел JavaScript (2^53).
        #
        # Оба ключа присутствуют ВСЕГДА, «неприменимо» выражается значением
        # null. Ключ, появляющийся только иногда, делает форму записи зависящей
        # от данных, и строгий потребитель со сверкой набора полей на этом
        # спотыкается - ровно так спотыкается наш собственный контрактный тест
        # tests/test_v5210_freeze_list_stats.bats.
        local exp_str="" _jexp="null" _jexp_err="null"
        local exp_ts="" _exp_rc=0 _exp_file="$EXPIRY_DIR/$name"
        if [[ ! "$name" =~ ^[a-zA-Z0-9_-]+$ ]]; then
            # Имя приходит из #_Name серверного конфига и подставляется в путь.
            # check_expired_clients валидирует его перед тем же действием, и по
            # той же причине: файл читается от root, а '../' в имени увёл бы
            # чтение за пределы каталога меток.
            log_warn "Клиент '$name': имя не проходит проверку, срок действия не читаю."
            _jexp_err='"unreadable"'
            [[ "$JSON_OUTPUT" -ne 1 ]] && exp_str=" [expiry не читается]"
        elif [[ -e "$_exp_file" || -L "$_exp_file" ]]; then
            # Проверка существования отдельно от чтения обязательна: помощник
            # возвращает пустую строку и для отсутствующего файла, и для
            # пустого, и для каталога на месте файла. Без неё сломанная метка
            # молча выдавалась бы за «клиент бессрочный».
            exp_ts=$(get_client_expiry "$name" 2>/dev/null) || _exp_rc=$?
            if [[ "$_exp_rc" -ne 0 ]]; then
                # Файл есть, а прочитать не вышло: ошибка ввода-вывода, запрет
                # модуля безопасности, обрыв чтения. Код возврата тут
                # единственный источник правды - вывод в этом случае пуст и
                # неотличим от пустого файла.
                # ⚠️ Отказ по ПРАВАМ сюда не относится: скрипт работает от root,
                # а root проверку прав обходит (замерено на стенде: chmod 000 на
                # метке значение не скрыл). Ветка нужна для остальных случаев.
                log_warn "Клиент '$name': метка срока не прочитана (код $_exp_rc), файл $_exp_file."
                _jexp_err='"unreadable"'
                [[ "$JSON_OUTPUT" -ne 1 ]] && exp_str=" [expiry не читается]"
            elif [[ "$exp_ts" =~ ^(0|[1-9][0-9]*)$ && "${#exp_ts}" -le 15 ]]; then
                _jexp="$exp_ts"
                [[ "$JSON_OUTPUT" -ne 1 ]] && exp_str=" [$(format_remaining "$exp_ts")]"
            else
                log_warn "Клиент '$name': метка срока не разобрана, файл $_exp_file."
                _jexp_err='"unreadable"'
                [[ "$JSON_OUTPUT" -ne 1 ]] && exp_str=" [expiry не читается]"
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
        log "Всего клиентов: $tot, Активных/Недавно: $act"
    fi
}

# ==============================================================================
# Статистика трафика
# ==============================================================================

# json_escape определён в блоке JSON-хелперов в начале файла (перенесён в
# v5.21.0: EXIT-guard зовёт его на любом раннем выходе, значит определение
# обязано стоять выше установки trap).

# Форматирование размера в человекочитаемый формат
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
            log "Клиенты не найдены."
        fi
        return 0
    fi

    # Получаем данные awg show awg0
    local awg_dump _stats_rc=0
    awg_dump=$(timeout 10 awg show awg0 dump 2>/dev/null) || {
        _stats_rc=$?
        if [[ "$_stats_rc" -eq 124 ]]; then
            log_error "awg show dump не ответил за 10 секунд - похоже на зацикленный дамп интерфейса, проверьте размер I1-I5."
        else
            log_error "Ошибка получения данных awg show."
        fi
        return 1
    }

    # Маппинг: публичный ключ → имя клиента (single-pass)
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
    # date +%s один раз до цикла (а не subprocess на каждого пира);
    # точности секундного среза для статусов active/recent достаточно.
    local _stats_now
    _stats_now=$(date +%s)

    # awg show dump: каждая строка пира = pubkey psk endpoint allowed-ips latest-handshake rx tx keepalive
    # shellcheck disable=SC2034
    while IFS=$'\t' read -r pk psk ep aips handshake rx tx keepalive; do
        local cname="${pk_to_name[$pk]:-unknown}"
        if [[ "$cname" == "unknown" ]]; then continue; fi

        # awg show dump - вывод ядерной утилиты, но в JSON и арифметику значения
        # должны идти каноничными десятичными числами. Регекс требует именно
        # такой вид (0 либо без ведущего нуля): "08" прошло бы ^[0-9]+$, но дало
        # бы невалидный JSON ("rx":08) и восьмеричную ошибку в $((...)). Всё
        # прочее (нечисловое, битая строка dump вида a[$(...)]) тоже обнуляется.
        [[ "$rx" =~ ^(0|[1-9][0-9]*)$ ]] || rx=0
        [[ "$tx" =~ ^(0|[1-9][0-9]*)$ ]] || tx=0
        [[ "$handshake" =~ ^(0|[1-9][0-9]*)$ ]] || handshake=0

        local ip="-"
        local _scd
        _scd=$(awg_client_dir "$cname")
        if [[ -f "$_scd/${cname}.conf" ]]; then
            ip=$(grep -oP 'Address = \K[0-9.]+' "$_scd/${cname}.conf" 2>/dev/null) || ip="?"
        fi

        local hs_str="никогда"
        local status="Неактивен" status_code="inactive"
        if [[ "$handshake" =~ ^[0-9]+$ && "$handshake" -gt 0 ]]; then
            local diff=$((_stats_now - handshake))
            if [[ $diff -lt 180 ]]; then
                status="Активен"; status_code="active"
            elif [[ $diff -lt 86400 ]]; then
                status="Недавно"; status_code="recent"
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
        log "Статистика трафика клиентов:"
        echo ""
        printf "%-15s | %-15s | %-12s | %-12s | %-19s | %s\n" "Имя" "IP" "Получено" "Отправлено" "Последний handshake" "Статус"
        printf -- "-%.0s" {1..95}
        echo
        for row in "${table_rows[@]}"; do
            echo "$row"
        done
        echo ""
        log "Итого: Получено $(format_bytes "$total_rx"), Отправлено $(format_bytes "$total_tx")"
    fi
}

# ==============================================================================
# Справка
# ==============================================================================

# Размер окна терминала "строки столбцы"; пусто, если терминала нет (вывод в
# файл, cron). Отдельная функция, чтобы тесты могли подставить размер.
_qr_term_size() {
    # Скобки: ошибку открытия /dev/tty перенаправление 2> справа от < не глушит.
    { stty size </dev/tty; } 2>/dev/null || true
}

# qr <имя> [--vpn] (#375): QR-код конфига клиента (или ссылки vpn://) прямо в
# терминал, без копирования картинки с сервера. Сам код печатается напрямую,
# не через логгер. Ширина кода в символах равна числу модулей, высота - вдвое
# меньше (ansiutf8 рисует две строки модулей в одной строке терминала); код,
# который не влезает в окно, телефон не прочитает, поэтому команда о нём
# предупреждает, но печатает всё равно. Флаги qrencode как у PNG: -8 только
# для vpn://.
show_client_qr() {
    # Под bash -x трасса несла бы QR целиком, то есть приватный ключ клиента.
    case $- in *x*) _awg_xtrace_guard show_client_qr "$@"; return ;; esac
    local name="$1" vpn="${2:-0}" file what qr ascii modules need_rows size rows cols
    local -a flags=()
    if [[ "${JSON_OUTPUT:-0}" -eq 1 ]]; then
        _JSON_ERR="qr печатает QR-код в терминал, --json не поддерживается"
        log_error "$_JSON_ERR."
        return 1
    fi
    if [[ -z "$name" ]]; then
        _JSON_ERR="не указано имя клиента"
        log_error "Не указано имя клиента: sudo bash $0 qr <имя> [--vpn]"
        return 1
    fi
    validate_client_name "$name" || { _JSON_ERR="невалидное имя клиента"; return 1; }
    if ! grep -qxF "#_Name = ${name}" "$SERVER_CONF_FILE"; then
        _JSON_ERR="клиент не найден"
        log_error "Клиент '$name' не найден."
        return 1
    fi
    if [[ "$vpn" -eq 1 ]]; then
        file="$(awg_client_files_dir "$name")/${name}.vpnuri"; flags=(-8); what="ссылки vpn:// (приложение Amnezia VPN)"
    else
        file="$(awg_client_files_dir "$name")/${name}.conf"; what="конфига (приложение AmneziaWG)"
    fi
    if [[ ! -s "$file" ]]; then
        _JSON_ERR="нет файла клиента"
        log_error "Нет файла $file. Пересоздать файлы клиента: sudo bash $0 regen $name"
        return 1
    fi
    if ! command -v qrencode >/dev/null 2>&1; then
        _JSON_ERR="qrencode не установлен"
        log_error "qrencode не установлен: sudo apt install qrencode"
        return 1
    fi
    # Сначала строим код целиком: при отказе на экран не попадёт половина.
    if ! qr=$(qrencode -t ansiutf8 "${flags[@]}" -r "$file"); then
        _JSON_ERR="qrencode не построил QR-код"
        log_error "qrencode не смог построить QR-код из $file."
        return 1
    fi
    # Число модулей - по ASCII-виду (два символа на модуль, от локали не зависит).
    if ascii=$(qrencode -t ASCII "${flags[@]}" -r "$file" 2>/dev/null); then
        ascii="${ascii%%$'\n'*}"
        modules=$(( ${#ascii} / 2 ))
        need_rows=$(( (modules + 1) / 2 ))
        size=$(_qr_term_size)
        if [[ "$size" =~ ^([0-9]+)\ ([0-9]+)$ ]]; then
            rows="${BASH_REMATCH[1]}"; cols="${BASH_REMATCH[2]}"
            # «0 0» отдают консоли хостеров (VNC, последовательная): размер неизвестен.
            if (( rows > 0 && cols > 0 )) && (( modules > cols || need_rows > rows )); then
                log_warn "QR-код занимает ${modules} символов в ширину и ${need_rows} строк, а окно терминала ${cols} на ${rows}. Увеличьте окно или уменьшите шрифт: код, который не виден целиком, телефон не прочитает."
            fi
        fi
    fi
    log_warn "В QR-коде приватный ключ клиента. Выводите его, когда экран никто не видит, а после сканирования очистите терминал командой clear."
    log "QR-код ${what} клиента '${name}':"
    printf '%s\n' "$qr"
    return 0
}

# Общее для manage port и manage exit-ip: обе команды меняют живой awg0.conf и
# init одной транзакцией под .awg_config.lock (её же берут add, remove и
# regen): копии, правка и откат идут под одной блокировкой, копии с уникальными
# именами. Откат проверяет каждый свой шаг; копия удаляется, только когда файл
# из неё восстановлен, иначе путь к ней печатается.
_txn_lock() {
    exec {_TXN_FD}>"${AWG_DIR}/.awg_config.lock" || { log_error "Не открыть ${AWG_DIR}/.awg_config.lock."; return 1; }
    if ! flock -w 10 "$_TXN_FD"; then
        exec {_TXN_FD}>&-
        _TXN_FD=""
        log_error "Конфиг занят другой командой (.awg_config.lock), повторите позже. Ничего не изменено."
        return 1
    fi
}
_txn_unlock() {
    [[ -n "${_TXN_FD:-}" ]] && exec {_TXN_FD}>&-
    _TXN_FD=""
}
# _txn_backup: копии awg0.conf и init (если есть) в _TXN_BAK_CONF/_TXN_BAK_INIT.
_txn_backup() {
    _TXN_BAK_CONF=""; _TXN_BAK_INIT=""
    _TXN_BAK_CONF=$(mktemp "${SERVER_CONF_FILE}.bak.XXXXXX") && cp -p "$SERVER_CONF_FILE" "$_TXN_BAK_CONF" \
        || { rm -f "$_TXN_BAK_CONF"; _TXN_BAK_CONF=""; log_error "Не удалось сделать копию $SERVER_CONF_FILE. Ничего не изменено."; return 1; }
    if [[ -f "$CONFIG_FILE" ]]; then
        _TXN_BAK_INIT=$(mktemp "${CONFIG_FILE}.bak.XXXXXX") && cp -p "$CONFIG_FILE" "$_TXN_BAK_INIT" \
            || { rm -f "$_TXN_BAK_CONF" "$_TXN_BAK_INIT"; _TXN_BAK_CONF=""; _TXN_BAK_INIT=""; log_error "Не удалось сделать копию $CONFIG_FILE. Ничего не изменено."; return 1; }
    fi
}
_txn_drop_backups() { rm -f "${_TXN_BAK_CONF:-}" "${_TXN_BAK_INIT:-}"; _TXN_BAK_CONF=""; _TXN_BAK_INIT=""; }
# _txn_restore: файлы из копий. Код 0 - оба файла восстановлены.
_txn_restore() {
    local ok=0
    if cp -p "$_TXN_BAK_CONF" "$SERVER_CONF_FILE"; then rm -f "$_TXN_BAK_CONF"
    else ok=1; log_error "$SERVER_CONF_FILE не восстановлен, прежний файл: $_TXN_BAK_CONF"; fi
    if [[ -n "$_TXN_BAK_INIT" ]]; then
        if cp -p "$_TXN_BAK_INIT" "$CONFIG_FILE"; then rm -f "$_TXN_BAK_INIT"
        else ok=1; log_error "$CONFIG_FILE не восстановлен, прежний файл: $_TXN_BAK_INIT"; fi
    fi
    return "$ok"
}
# _txn_write_file <файл> <фильтр...>: файл через фильтр в temp рядом, chmod 600, mv.
_txn_write_file() {
    local f="$1" tmp; shift
    tmp=$(mktemp "${f}.new.XXXXXX") || return 1
    if "$@" < "$f" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$f"; then return 0; fi
    rm -f "$tmp"
    return 1
}
# _txn_set_init_key <KEY> <value>: export KEY=value в init (заменить или дописать).
_txn_set_init_key() {
    local key="$1" val="$2"
    [[ -f "$CONFIG_FILE" ]] || return 0
    _txn_write_file "$CONFIG_FILE" awk -v k="$key" -v v="$val" '
        { sub(/\r$/, "") }
        $0 ~ "^(export[ \t]+)?" k "=" { if (!done) print "export " k "=" v; done = 1; next }
        { print }
        END { if (!done) print "export " k "=" v }'
}

# manage port <N>: смена UDP-порта работающего сервера одной командой.
# Новый порт пишется в ListenPort живого awg0.conf и в AWG_PORT init (их читают
# разные команды: клиенты, vpn://, check и diagnose - awg0.conf, переустановка -
# init, --uninstall - оба). Если ufw установлен, новый порт открывается ДО
# перезапуска, а старый закрывается ПОСЛЕ, даже при выключенном UFW: иначе
# включение UFW потом закрыло бы VPN. Затем перевыпускаются все клиенты: порт
# входит в Endpoint каждого конфига. Сбой перезапуска возвращает оба файла,
# поднимает сервер на старом порту и снимает правило нового порта, если его
# добавила эта команда.

# _port_read_listen: значение ListenPort из awg0.conf так, как его применит awg:
# ключ без учёта регистра, при нескольких строках - последняя, без пробелов и без
# комментария после '#'. Ненулевой код - строки ListenPort или файла нет; пустое
# значение при коде 0 - строка есть, но пустая. Всё после первого '=' остаётся
# в значении: '51820=x' портом не считается.
_port_read_listen() {
    awk '{ l = $0; sub(/\r$/, "", l); k = l
           if (!sub(/=.*/, "", k)) next
           gsub(/[[:space:]]/, "", k)
           if (tolower(k) != "listenport") next
           v = l; sub(/^[^=]*=/, "", v); sub(/#.*/, "", v); gsub(/[[:space:]]/, "", v)
           last = v; f = 1 }
         END { if (f) print last; exit !f }' "$SERVER_CONF_FILE" 2>/dev/null
}
# _port_init_raw: AWG_PORT из init как записан, пусто - ключа или файла нет. Init
# читается заново, с AWG_PORT снятым из окружения: иначе значение из окружения
# root выдало бы себя за порт init.
_port_init_raw() {
    (unset AWG_PORT; safe_load_config "$CONFIG_FILE" >/dev/null 2>&1; printf '%s' "${AWG_PORT:-}")
}
# _server_port_resolve: порт сервера для check и diagnose. Источник - ListenPort
# живого awg0.conf: его слушает сервер и его получают клиенты. AWG_PORT из init
# берётся, только когда строки ListenPort нет (конфиг ещё не создан или строку
# удалили). Раньше обе команды брали init, и после смены порта правкой awg0.conf
# check подтверждал правило UFW старого порта. Битый ListenPort не заменяется
# портом init: это неисправность самого конфига, и её надо показать.
# Ставит:
#   _SRV_PORT          число или 0, если порт не определён;
#   _SRV_PORT_RAW      значение как записано (для текста отказа);
#   _SRV_PORT_FILE     файл, откуда взят порт;
#   _SRV_PORT_BAD      1 - значение записано, но портом не является;
#   _SRV_PORT_NOLINE   1 - awg0.conf есть, а строки ListenPort в нём нет;
#   _SRV_PORT_ZERO     1 - ListenPort = 0: awg берёт случайный порт, как и без строки;
#   _SRV_PORT_INIT     порт init (0 - нет или некорректный), _SRV_PORT_INIT_RAW - как записан;
#   _SRV_PORT_MISMATCH 1 - init есть и не согласен с ListenPort.
_server_port_resolve() {
    local _live=""
    _SRV_PORT_INIT_RAW=$(_port_init_raw)
    _SRV_PORT_INIT=$(_sanitize_port "$_SRV_PORT_INIT_RAW")
    _SRV_PORT_NOLINE=0 _SRV_PORT_ZERO=0
    if _live=$(_port_read_listen) && ! _port_is_random "$_live"; then
        _SRV_PORT_RAW="$_live"; _SRV_PORT_FILE="$SERVER_CONF_FILE"
    elif _port_is_random "$_live"; then
        # ListenPort = 0: постоянного порта нет, проверять нечего. Порт init здесь
        # не подходит: сервер слушает другой, и проверка по init соврала бы.
        _SRV_PORT_ZERO=1; _SRV_PORT_RAW=""; _SRV_PORT_FILE=""
    elif [[ -e "$SERVER_CONF_FILE" && ! ( -f "$SERVER_CONF_FILE" && -r "$SERVER_CONF_FILE" ) ]]; then
        # awg0.conf есть, но не читается: это неисправность, а не повод взять init.
        _SRV_PORT_RAW=""; _SRV_PORT_FILE="$SERVER_CONF_FILE"
    else
        [[ -e "$SERVER_CONF_FILE" ]] && _SRV_PORT_NOLINE=1
        _SRV_PORT_RAW="$_SRV_PORT_INIT_RAW"; _SRV_PORT_FILE="$CONFIG_FILE"
    fi
    _SRV_PORT=$(_sanitize_port "$_SRV_PORT_RAW")
    _SRV_PORT_BAD=0
    # Пустая строка ListenPort - тоже неисправность: awg setconf пустой порт не
    # примет, и интерфейс не поднимется.
    if (( _SRV_PORT == 0 )) && [[ -n "$_SRV_PORT_RAW" || "$_SRV_PORT_FILE" == "$SERVER_CONF_FILE" ]]; then
        _SRV_PORT_BAD=1
    fi
    _SRV_PORT_MISMATCH=0
    if [[ "$_SRV_PORT_FILE" == "$SERVER_CONF_FILE" && -f "$CONFIG_FILE" ]] && (( _SRV_PORT > 0 && _SRV_PORT_INIT != _SRV_PORT )); then
        _SRV_PORT_MISMATCH=1
    fi
}
# _port_is_random <значение>: 0 (и '00'...) в ListenPort - законная настройка,
# awg берёт случайный порт, как и без строки. Это не битый конфиг.
_port_is_random() {
    [[ "$1" =~ ^0+$ ]]
}
# _port_shown <значение>: обрезано до 32 символов, управляющие заменены на '?':
# строка в конфиге произвольная и может нести перевод строки или ESC.
_port_shown() {
    local v="${1:0:32}"
    printf '%s' "${v//[^[:print:]]/?}"
}
# _server_port_drift_text: пусто, если с портом всё сходится; иначе строка
# предупреждения для check и diagnose. Переустановка (с --force или при
# остановленном сервисе) берёт порт из init, поэтому отставший init вернул бы
# серверу старый порт.
_server_port_drift_text() {
    if (( _SRV_PORT_NOLINE || _SRV_PORT_ZERO )); then
        if (( _SRV_PORT_ZERO )); then
            printf 'В %s ListenPort = 0: сервер слушает случайный порт, который меняется при каждом запуске, порт и правило UFW не проверены. Закрепить порт: sudo bash %s port <порт>' "$SERVER_CONF_FILE" "$0"
            return 0
        else
            printf 'В %s нет строки ListenPort: сервер слушает случайный порт, который меняется при каждом запуске.' "$SERVER_CONF_FILE"
        fi
        (( _SRV_PORT > 0 )) && printf ' Проверка идёт по порту из %s.' "$CONFIG_FILE"
        return 0
    fi
    (( _SRV_PORT_MISMATCH )) || return 0
    if (( _SRV_PORT_INIT > 0 )); then
        printf 'Порт в %s (%s) не совпадает с ListenPort в %s (%s), проверка идёт по %s. Переустановка без --port вернула бы порт %s. Записать %s в init: sudo bash %s port %s' \
            "$CONFIG_FILE" "$_SRV_PORT_INIT" "$SERVER_CONF_FILE" "$_SRV_PORT" "$_SRV_PORT" "$_SRV_PORT_INIT" "$_SRV_PORT" "$0" "$_SRV_PORT"
    elif [[ -n "$_SRV_PORT_INIT_RAW" ]]; then
        printf "Порт в %s некорректный ('%s'), проверка идёт по ListenPort %s. Записать %s в init: sudo bash %s port %s" \
            "$CONFIG_FILE" "$(_port_shown "$_SRV_PORT_INIT_RAW")" "$_SRV_PORT" "$_SRV_PORT" "$0" "$_SRV_PORT"
    else
        printf 'В %s нет AWG_PORT, проверка идёт по ListenPort %s. Переустановка без --port выбрала бы порт сама. Записать %s в init: sudo bash %s port %s' \
            "$CONFIG_FILE" "$_SRV_PORT" "$_SRV_PORT" "$0" "$_SRV_PORT"
    fi
}
_port_listening() {
    # grep без -q дочитывает вывод: иначе при pipefail писатель ловит SIGPIPE и найденное считается ненайденным.
    ss -Hlun 2>/dev/null | awk '{n=split($4,a,":"); print a[n]}' | grep -xF -- "$1" >/dev/null
}
_port_ufw_has() {
    # ufw show added lists the rules also while UFW is off; status shows them only when on.
    LC_ALL=C ufw show added 2>/dev/null | grep -E "^ufw allow ${1}/udp([[:space:]]|$)" >/dev/null \
        || LC_ALL=C ufw status 2>/dev/null | grep -E "^${1}/udp[[:space:]]+ALLOW" >/dev/null
}
# _port_init_lags <порт>: код 0 - init есть, а AWG_PORT в нём другой, битый или
# отсутствует.
_port_init_lags() {
    [[ -f "$CONFIG_FILE" ]] || return 1
    [[ "$(_sanitize_port "$(_port_init_raw)")" != "$1" ]]
}
# _port_sync_init <порт>: ListenPort уже равен порту, init отстал. Пишется только
# AWG_PORT в init, под той же блокировкой: сервер, UFW и клиенты не трогаются.
# Клиентов не перевыпускаю сам: после ручной смены порта их могли уже раздать.
_port_sync_init() {
    local new="$1" cur
    _txn_lock || { _JSON_ERR="config locked"; return 1; }
    cur=$(_port_read_listen)
    if [[ "$(_sanitize_port "$cur")" != "$new" ]]; then
        _txn_unlock
        _JSON_ERR="ListenPort changed meanwhile"
        log_error "Пока команда ждала блокировку, ListenPort в $SERVER_CONF_FILE сменился на '$(_port_shown "$cur")'. Ничего не изменено, повторите команду."
        return 1
    fi
    if ! _port_init_lags "$new"; then
        _txn_unlock
        log "Сервер уже слушает ${new}/udp, менять нечего."
        json_out "{\"command\":\"port\",\"ok\":true,\"old\":$new,\"new\":$new,\"changed\":false}"
        return 0
    fi
    if ! _txn_set_init_key AWG_PORT "$new"; then
        _txn_unlock
        _JSON_ERR="init write failed"
        log_error "Не удалось записать AWG_PORT=${new} в $CONFIG_FILE. Ничего не изменено."
        return 1
    fi
    _txn_unlock
    log "ListenPort в $SERVER_CONF_FILE уже ${new}, теперь и AWG_PORT в $CONFIG_FILE = ${new}. Сервер, UFW и клиенты не тронуты."
    log "Если клиентам раздавались конфиги со старым портом, перевыпустите их: sudo bash $0 regen"
    json_out "{\"command\":\"port\",\"ok\":true,\"old\":$new,\"new\":$new,\"changed\":false,\"init_synced\":true}"
    return 0
}
change_server_port() {
    local new="$1" old old_raw have_ufw=0 added_rule=0 cname ok=0 fail=0 rb
    if ! [[ "$new" =~ ^[1-9][0-9]{0,4}$ ]] || (( new > 65535 )); then
        _JSON_ERR="invalid port"
        log_error "Некорректный порт '${new}': нужно число от 1 до 65535 без ведущих нулей."
        return 1
    fi
    # Значение приводится к числу: '039743' - тот же порт 39743, и сравнение строк
    # отправило бы команду с текущим портом в полную смену порта. ListenPort = 0
    # (случайный порт) даёт old=0: с него переход на постоянный порт разрешён.
    old_raw=$(_port_read_listen); old=$(_sanitize_port "$old_raw")
    if (( old == 0 )) && ! _port_is_random "$old_raw"; then
        _JSON_ERR="no ListenPort in server config"
        log_error "В $SERVER_CONF_FILE нет корректного ListenPort."
        return 1
    fi
    if [[ "$new" == "$old" ]]; then
        # Порт меняли правкой awg0.conf, а init остался со старым: это и чинит
        # команда с текущим портом (её называют check и diagnose).
        _port_init_lags "$new" && { _port_sync_init "$new"; return; }
        log "Сервер уже слушает ${new}/udp, менять нечего."
        json_out "{\"command\":\"port\",\"ok\":true,\"old\":$old,\"new\":$new,\"changed\":false}"
        return 0
    fi
    if _port_listening "$new"; then
        _JSON_ERR="port busy"
        log_error "Порт ${new}/udp уже занят другой программой."
        return 1
    fi
    log_warn "Порт сервера сменится с ${old} на ${new}: подключённые клиенты отключатся, у всех клиентов поменяются конфиги и QR (перевыпуск сделается сам), их нужно будет раздать заново. Проброс порта на роутере и фаервол хостера, если они есть, поменяйте сами."
    confirm_action "сменить порт" "сервера с ${old} на ${new}" || return 1
    _txn_lock || { _JSON_ERR="config locked"; return 1; }
    # Другая команда могла сменить порт, пока эта ждала блокировку: старый порт
    # перечитывается под ней, иначе закрылось бы правило не того порта.
    old_raw=$(_port_read_listen); old=$(_sanitize_port "$old_raw")
    if (( old == 0 )) && ! _port_is_random "$old_raw"; then
        _txn_unlock
        _JSON_ERR="no ListenPort in server config"
        log_error "В $SERVER_CONF_FILE нет корректного ListenPort."
        return 1
    fi
    if [[ "$new" == "$old" ]]; then
        _txn_unlock
        log "Сервер уже слушает ${new}/udp, менять нечего."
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
            log_error "UFW не открыл ${new}/udp, порт не изменён."
            return 1
        fi
    fi
    # Ключ без учёта регистра (I), как его читают awg и _port_read_listen. После
    # записи порт перечитывается: строку, которую чтение видит, а sed не узнал
    # (например, 'Listen Port = N'), иначе молча оставили бы на старом порту.
    if ! _txn_write_file "$SERVER_CONF_FILE" sed -E "s/^([[:space:]]*ListenPort[[:space:]]*=[[:space:]]*)[0-9]+/\1${new}/I" \
        || [[ "$(_sanitize_port "$(_port_read_listen)")" != "$new" ]] \
        || ! _txn_set_init_key AWG_PORT "$new" || ! systemctl restart awg-quick@awg0; then
        log_error "Не удалось перейти на ${new}/udp, возвращаю ${old}/udp."
        rb=0
        _txn_restore || rb=1
        systemctl restart awg-quick@awg0 || { rb=1; log_error "Сервер не поднялся и на старом порту: systemctl status awg-quick@awg0"; }
        if (( added_rule )); then
            ufw delete allow "${new}/udp" >/dev/null 2>&1 || { rb=1; log_warn "UFW не удалил правило нового порта: sudo ufw delete allow ${new}/udp"; }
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
    # У случайного порта (old=0) правила в UFW нет, снимать нечего.
    if (( have_ufw && old > 0 )); then
        ufw delete allow "${old}/udp" >/dev/null 2>&1 || log_warn "UFW не удалил правило старого порта: sudo ufw delete allow ${old}/udp"
    fi
    log "Порт сервера сменён: ${old} -> ${new}/udp. Перевыпуск клиентов..."
    while IFS= read -r cname; do
        [[ -z "$cname" ]] && continue
        if regenerate_client "$cname"; then ok=$((ok + 1)); else fail=$((fail + 1)); log_warn "Клиент '$cname' не перевыпущен: sudo bash $0 regen $cname"; fi
    done < <(grep '^#_Name = ' "$SERVER_CONF_FILE" | sed 's/^#_Name = //; s/[[:space:]\r]*$//')
    log "Перевыпущено клиентов: $ok, с ошибкой: $fail. Раздайте клиентам новые конфиги или QR из $AWG_DIR."
    (( fail == 0 )) || _JSON_ERR="port changed, some clients were not regenerated"
    json_out "{\"command\":\"port\",\"ok\":$([[ $fail -eq 0 ]] && echo true || echo false),\"old\":$old,\"new\":$new,\"changed\":true,\"regenerated\":$ok,\"failed\":$fail}"
    (( fail == 0 ))
}

# _txn_restore_present: каждая копия транзакции, которая ещё есть, возвращается на
# место сама по себе: откат мог успеть вернуть одну из них. Для обработчиков сигналов.
_txn_restore_present() {
    if [[ -n "${_TXN_BAK_CONF:-}" && -f "$_TXN_BAK_CONF" ]]; then
        cp -p "$_TXN_BAK_CONF" "$SERVER_CONF_FILE" && rm -f "$_TXN_BAK_CONF"
    fi
    if [[ -n "${_TXN_BAK_INIT:-}" && -f "$_TXN_BAK_INIT" ]]; then
        cp -p "$_TXN_BAK_INIT" "$CONFIG_FILE" && rm -f "$_TXN_BAK_INIT"
    fi
}
# _txn_trap_on <обработчик>: свой INT/TERM на время транзакции; _txn_trap_off - общий.
# SC2064: имя обработчика подставляется сразу, так и задумано.
# shellcheck disable=SC2064
_txn_trap_on()  { trap "$1 130" INT; trap "$1 143" TERM; }
_txn_trap_off() { trap '_manage_on_signal 130' INT; trap '_manage_on_signal 143' TERM; }

# Сигнал посреди смены порта: файлы возвращаются из копий, сервис перезапускается на
# старом порту, правило UFW нового порта снимается, только если его добавила эта
# команда. new и added_rule видны из change_server_port.
_port_txn_on_signal() {
    # Повторный INT/TERM не обрывает восстановление.
    trap '' INT TERM
    _txn_restore_present
    systemctl restart awg-quick@awg0 || log_error "Сервер не поднялся и на старом порту: systemctl status awg-quick@awg0"
    if (( ${added_rule:-0} )); then
        ufw delete allow "${new}/udp" >/dev/null 2>&1 || log_warn "UFW не удалил правило нового порта: sudo ufw delete allow ${new}/udp"
    fi
    _txn_unlock
    log_error "Команда port прервана: прежний порт возвращён."
    _manage_on_signal "$1"
}
# Сигнал, пока exit-ip держит сервис остановленным: файлы возвращаются из копий,
# правило SNAT нового адреса снимается, сервис поднимается на прежнем конфиге,
# иначе VPN остался бы лежать. want, subnet и nic видны из change_exit_ip.
_exit_txn_on_signal() {
    # Повторный INT/TERM не обрывает восстановление между stop и start.
    trap '' INT TERM
    local _n=0
    # Сигнал мог прийти, когда сервис уже поднят или ещё поднимается (activating) на
    # новом конфиге: сначала остановка, пока на диске новый файл (его PostDown снимет
    # своё правило), потом возврат файлов. stop остановленного сервиса ничего не делает.
    systemctl stop awg-quick@awg0
    _txn_restore_present

    if [[ "${want:-off}" != off && -n "${subnet:-}" && -n "${nic:-}" ]]; then
        while (( ++_n <= 16 )) && iptables -t nat -C POSTROUTING -s "$subnet" -o "$nic" -j SNAT --to-source "$want" 2>/dev/null; do
            iptables -t nat -D POSTROUTING -s "$subnet" -o "$nic" -j SNAT --to-source "$want" 2>/dev/null || break
        done
    fi
    systemctl start awg-quick@awg0 || log_error "Сервис не запустился: systemctl status awg-quick@awg0"
    _txn_unlock
    log_error "Команда exit-ip прервана: прежние настройки возвращены."
    _manage_on_signal "$1"
}

# manage exit-ip <IPv4|off>: адрес, с которого трафик клиентов уходит в интернет
# (I#384). Меняется правило SNAT этой команды (подсеть клиентов и внешний интерфейс из
# awg0.conf) в PostUp/PostDown живого awg0.conf и AWG_EXIT_IP в init; клиентов
# не трогает: подключаются они к прежнему адресу входа. Порядок: сервис
# останавливается ДО правки файла (PostDown снимает старое правило), остаток
# правила снимается явно, старые соединения клиентов сбрасываются из conntrack,
# затем файл правится и сервис стартует. Не стартовал - новое правило снимается,
# файлы возвращаются, сервис стартует на прежних.
_exit_ifaddrs() {
    # Адреса IPv4 на интерфейсах, кроме туннельных awg*/wg* и loopback.
    ip -4 -o addr show 2>/dev/null | awk '$2 !~ /^(awg|wg|lo)/ {for(i=1;i<NF;i++) if($i=="inet"){split($(i+1),a,"/"); print a[1]}}'
}
_exit_rule() { printf 'iptables -t nat -%s POSTROUTING -s %s -o %s -j SNAT --to-source %s' "$1" "$2" "$3" "$4"; }
# Адрес выхода из правила manage exit-ip: SNAT для своей подсети и своего
# интерфейса, тем же сопоставлением, что в change_exit_ip. Чужие правила SNAT
# в PostUp не в счёт, даже если стоят раньше. Нет правила - пустая строка.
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
            log_error "Некорректный адрес выхода '${want}': нужен IPv4 или off."
            return 1
        fi
        if ! _exit_ifaddrs | grep -qxF -- "$want"; then
            _JSON_ERR="exit address not on an interface"
            log_error "Адреса $want нет на внешних интерфейсах сервера (туннельные и loopback не в счёт). Пропишите его постоянно (например, в netplan) и повторите."
            return 1
        fi
        local endpoint
        endpoint=$(AWG_ENDPOINT=""; safe_load_config "$CONFIG_FILE" >/dev/null 2>&1; printf '%s' "${AWG_ENDPOINT:-}")
        if [[ -n "$endpoint" && "$endpoint" == "$want" ]]; then
            _JSON_ERR="exit address equals entry address"
            log_error "$want - адрес входа (AWG_ENDPOINT), к нему подключаются клиенты. Адрес выхода должен быть другим."
            return 1
        fi
        # AWG_ENDPOINT бывает именем: сравниваются адреса, в которые оно резолвится
        # (ревью PR #389). Не резолвится - не отказ, но и не молча. 127.x не в счёт:
        # getent читает и /etc/hosts, а cloud-init пишет туда 127.0.1.1 для имени сервера.
        if [[ -n "$endpoint" && ! "$endpoint" =~ ^[0-9.]+$ && "$endpoint" != *:* ]]; then
            local rr
            if rr=$(timeout 10 getent ahostsv4 "$endpoint" 2>/dev/null | awk '$1 !~ /^127\./ {print $1}' | sort -u) && [[ -n "$rr" ]]; then
                if grep -qxF -- "$want" <<<"$rr"; then
                    _JSON_ERR="exit address equals entry address"
                    log_error "$want - в этот адрес резолвится имя входа $endpoint (AWG_ENDPOINT), к нему подключаются клиенты. Адрес выхода должен быть другим."
                    return 1
                fi
            else
                log_warn "Имя входа $endpoint не резолвится в IPv4-адрес (127.x из /etc/hosts не в счёт): проверить, что оно не указывает на адрес выхода $want, не удалось. Клиенты должны подключаться к другому адресу."
            fi
        fi
        # Без AWG_ENDPOINT клиенты подключаются к основному адресу (источник маршрута по умолчанию).
        if [[ -z "$endpoint" ]]; then
            local src
            src=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}' | head -n 1)
            if [[ -n "$src" && "$src" == "$want" ]]; then
                _JSON_ERR="exit address equals entry address"
                log_error "$want - основной адрес сервера: без AWG_ENDPOINT клиенты подключаются к нему. Адрес выхода должен быть другим."
                return 1
            fi
        fi
    fi
    v6=$(ALLOW_IPV6_TUNNEL=""; safe_load_config "$CONFIG_FILE" >/dev/null 2>&1; printf '%s' "${ALLOW_IPV6_TUNNEL:-0}")
    if grep -E '^[[:space:]]*Address[[:space:]]*=' "$SERVER_CONF_FILE" | grep -q ':'; then v6=1; fi
    if [[ "$want" != off && "$v6" == "1" ]]; then
        _JSON_ERR="exit address with IPv6 tunnel"
        log_error "Адрес выхода не сочетается с IPv6-туннелем клиентов: SNAT меняет только IPv4, IPv6 клиентов уходил бы мимо адреса выхода."
        return 1
    fi
    nic=$(grep -E '^PostUp[[:space:]]*=' "$SERVER_CONF_FILE" | tr -d '\r' | grep -oE 'iptables -t nat -A POSTROUTING -o [A-Za-z0-9._-]+ -j MASQUERADE' | head -1 | awk '{print $7}')
    subnet=$(awk -F= '/^[[:space:]]*Address[[:space:]]*=/{gsub(/[[:space:]\r]/,"",$2); split($2,a,","); print a[1]; exit}' "$SERVER_CONF_FILE")
    if [[ -z "$nic" || ! "$subnet" =~ ^[0-9.]+/[0-9]+$ ]]; then
        _JSON_ERR="cannot read nic or subnet from server config"
        log_error "В $SERVER_CONF_FILE не найдены MASQUERADE в PostUp или IPv4 в Address: правило выхода не к чему привязать."
        return 1
    fi
    # Правило этой команды - только для своей подсети и своего интерфейса: чужие SNAT в
    # PostUp (другие подсети) команда не трогает.
    snat_re="; iptables -t nat -[ID] POSTROUTING -s ${subnet//./[.]} -o ${nic//./[.]} -j SNAT --to-source [0-9.]+"
    cur=$(grep -E '^PostUp[[:space:]]*=' "$SERVER_CONF_FILE" | tr -d '\r' | grep -oE -- "-s ${subnet//./[.]} -o ${nic//./[.]} -j SNAT --to-source [0-9.]+" | head -1 | awk '{print $NF}')
    if [[ "$want" == "${cur:-off}" ]]; then
        log "Адрес выхода уже ${want}, менять нечего."
        json_out "{\"command\":\"exit-ip\",\"ok\":true,\"exit_ip\":\"${cur}\",\"changed\":false}"
        return 0
    fi
    log_warn "Сервис перезапустится, подключённые клиенты на несколько секунд потеряют связь. Конфиги клиентов не меняются."
    confirm_action "сменить адрес выхода" "на ${want}" || return 1
    _txn_lock || { _JSON_ERR="config locked"; return 1; }
    _txn_backup || { _txn_unlock; _JSON_ERR="backup failed"; return 1; }
    _txn_trap_on _exit_txn_on_signal
    if ! systemctl stop awg-quick@awg0; then
        # stop мог сорваться посреди разборки: прежний конфиг поднимается снова
        # (на работающем сервисе start ничего не делает).
        systemctl start awg-quick@awg0 || log_error "Сервис не запустился: systemctl status awg-quick@awg0"
        _txn_trap_off
        _txn_drop_backups; _txn_unlock
        _JSON_ERR="service stop failed"
        log_error "Сервис не остановился: адрес выхода не изменён. Проверьте: systemctl status awg-quick@awg0"
        return 1
    fi
    # PostDown мог оборваться раньше этого правила: тогда старое SNAT осталось
    # бы выше MASQUERADE, и трафик продолжал бы уходить с прежнего адреса.
    local _drain=0
    while [[ -n "$cur" ]] && iptables -t nat -C POSTROUTING -s "$subnet" -o "$nic" -j SNAT --to-source "$cur" 2>/dev/null; do
        # 16 проходов хватает на любой реальный остаток; правило, оставшееся после них, считается неснятым.
        if (( ++_drain > 16 )) || ! iptables -t nat -D POSTROUTING -s "$subnet" -o "$nic" -j SNAT --to-source "$cur"; then
            systemctl start awg-quick@awg0 || log_error "Сервис не запустился: systemctl status awg-quick@awg0"
            _txn_trap_off
            _txn_drop_backups; _txn_unlock
            _JSON_ERR="old exit rule could not be removed"
            log_error "Не удалось снять прежнее правило SNAT на ${cur}: адрес выхода не изменён."
            return 1
        fi
    done
    # Уже открытые соединения клиентов держат старую подмену адреса в conntrack.
    if command -v conntrack >/dev/null 2>&1; then
        conntrack -D -s "${subnet%/*}" --mask-src "$(_exit_prefix_mask "${subnet#*/}")" >/dev/null 2>&1 || true
    else
        log_warn "Нет утилиты conntrack: уже открытые соединения клиентов сохранят прежний адрес до переподключения (apt update && apt install conntrack)."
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
        log_error "Не удалось применить адрес выхода ${want}, возвращаю прежние настройки."
        rb=0
        if [[ "$want" != off ]]; then
            _drain=0
            while iptables -t nat -C POSTROUTING -s "$subnet" -o "$nic" -j SNAT --to-source "$want" 2>/dev/null; do
                if (( ++_drain > 16 )) || ! iptables -t nat -D POSTROUTING -s "$subnet" -o "$nic" -j SNAT --to-source "$want"; then
                    rb=1
                    log_error "Правило SNAT на ${want} осталось в iptables, снимите его: iptables -t nat -D POSTROUTING -s ${subnet} -o ${nic} -j SNAT --to-source ${want}"
                    break
                fi
            done
        fi
        _txn_restore || rb=1
        systemctl start awg-quick@awg0 || { rb=1; log_error "Сервер не поднялся и на прежних настройках: systemctl status awg-quick@awg0"; }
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
        log "Адрес выхода снят: трафик клиентов уходит с того же адреса, к которому они подключаются."
    else
        log "Адрес выхода: ${want}. Проверить с клиента: curl -s ifconfig.me должен вернуть ${want}."
    fi
    json_out "{\"command\":\"exit-ip\",\"ok\":true,\"exit_ip\":\"$([[ $want == off ]] || printf '%s' "$want")\",\"changed\":true}"
}

# manage block-ru [status|on|off|update]: клиентам VPN закрыт выход на российские
# IPv4-адреса (D#418). manage пишет помощник awg-block-ru.sh и юнит awg-block-ru,
# привязанный к awg-quick@awg0 (PartOf + Requisite + WantedBy): после каждого
# старта awg0 помощник ставит правило REJECT наверх FORWARD, выше ACCEPT из
# PostUp. Юнит НЕ вызывает manage: exit-ip и port держат блокировку конфига, пока
# запускают awg-quick, а старт awg-quick тянет этот юнит - вызов manage из юнита
# ждал бы ту же блокировку. Старт юнита берёт список из кэша, а в сеть идёт,
# только если кэша нет или он негоден. Свежий список скачивает update помощника:
# по reload юнита (cron раз в неделю) и из manage block-ru update напрямую.
_BR_UNIT=awg-block-ru.service
_BR_SET=awg_block_ru
_br_paths() {
    _BR_HELPER="$AWG_DIR/awg-block-ru.sh"
    _BR_UNIT_FILE="${AWG_SYSTEMD_DIR:-/etc/systemd/system}/$_BR_UNIT"
    _BR_CRON="${AWG_CRON_DIR:-/etc/cron.d}/awg-block-ru"
}
_br_rule() { printf '%s' "FORWARD -i awg0 -m set --match-set $_BR_SET dst -j REJECT --reject-with icmp-admin-prohibited"; }

# Текст помощника. @@DIR@@ и @@VER@@ подставляет _br_write_files.
_br_helper_text() {
    cat << 'HELPER'
#!/bin/bash
# Создан командой manage block-ru (amneziawg-installer); правки затрутся следующим
# manage block-ru on. Свои сети и адреса - в block-ru.extra рядом, по одному на строку.
# apply - список из кэша (скачать, только если кэша нет или он негоден) и правило
# наверх FORWARD; update - скачать свежий список и применить; prefetch - только
# скачать список, если его нет или он негоден; stop - снять правило.
# Коды: 0 - готово; 1 - ошибка; 3 - с ipdeny и ipverse свежего списка нет, действует
# прежний или снимок из релиза (сказано в выводе);
# 4 - запрет выключен (manage block-ru off), ничего не сделано.
set -u -o pipefail
IF=awg0
DIR='@@DIR@@'
LIST="$DIR/block-ru.zone"
EXTRA="$DIR/block-ru.extra"
URLS="https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone https://raw.githubusercontent.com/ipverse/country-ip-blocks/master/country/ru/ipv4-aggregated.txt https://raw.githubusercontent.com/bivlked/amneziawg-installer/v@@VER@@/cascade/ru.zone"
SET=awg_block_ru
RULE=(FORWARD -i "$IF" -m set --match-set "$SET" dst -j REJECT --reject-with icmp-admin-prohibited)
# -w: на iptables-legacy занятая блокировка xtables без него читалась бы как
# «правила нет».
IPT=(iptables -w 10)
NET='^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$'
ONE='^([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]{1,2})?$'

exec 9> "$DIR/.block-ru.lock" || exit 1
if ! flock -w 120 9; then
    echo "ОШИБКА: другой запуск awg-block-ru не завершился за 120 с." >&2
    exit 1
fi

# После manage block-ru off помощника на месте нет: запуск, дождавшийся
# блокировки уже после off, ничего не возвращает.
if [ "${1:-}" != stop ] && [ ! -e "$DIR/awg-block-ru.sh" ]; then
    echo "Запрет выключен (manage block-ru off), ничего не делаю." >&2
    exit 4
fi

# Сети по строке на входе - так же строго, как их примет ipset: октеты 0-255,
# префикс 8-32 (/0 или /1 закрыл бы клиентам почти весь интернет; самый короткий
# префикс в настоящих списках /13). Код 1 - есть негодная.
strict() { awk -F'[./]' 'NF != 5 || $1 > 255 || $2 > 255 || $3 > 255 || $4 > 255 || $5 < 8 || $5 > 32 { bad = 1 } END { exit bad }'; }

# Не меньше 1000 сетей, каждая непустая строка без # - сеть IPv4, и каждая
# сеть годна для ipset: иначе такой список попал бы в кэш и после перезагрузки
# не загружался бы никогда.
list_ok() {
    local n bad
    n=$(grep -cE "$NET" "$1")
    bad=$(grep -vE "$NET" "$1" | grep -cvE '^[[:space:]]*(#.*)?$')
    [ "$n" -ge 1000 ] && [ "$bad" -eq 0 ] && grep -E "$NET" "$1" | strict
}
cache_ok() { [ -s "$LIST" ] && list_ok "$LIST"; }
cache_snap() { case "$(head -n 1 "$LIST" 2> /dev/null)" in "# source: https://raw.githubusercontent.com/bivlked/amneziawg-installer/"*/cascade/ru.zone) return 0 ;; esac; return 1; }

# Скачанный список лежит отдельно ($NEW) и становится кэшем (keep), только когда
# ipset его принял: годный прежний кэш негодным не затирается. Прерванный запуск
# (тайм-аут юнита) свой файл за собой убирает.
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
                # Без строки источника кэш из снимка считался бы живым и
                # держался бы против новых снимков: такой ответ - отказ.
                if ! sed -i "1i # source: $url" "$NEW"; then
                    echo "Список с $url не записался на диск, пропускаю." >&2
                    continue
                fi
                echo "Список российских сетей взят: $url"
                [ "$url" = "${URLS##* }" ] && SNAP=1
                return 0
            fi
            echo "Ответ $url не похож на список сетей, пропускаю." >&2
        else
            echo "Не скачалось: $url" >&2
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
    echo "Список не сохранился в $LIST, после перезагрузки возьмётся прежний." >&2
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
            echo "В $EXTRA пропущена строка, это не адрес IPv4 и не сеть с префиксом от /8 до /32: $line" >&2
        fi
    done < "$EXTRA"
}

# Новый набор собирается рядом и подменяет старый целиком: пока он грузится,
# действует прежний, а сбой загрузки старый не трогает.
load() {
    local src="$1" tmpset="${SET}_new"
    ipset create "$SET" hash:net maxelem 262144 -exist || return 1
    ipset destroy "$tmpset" 2> /dev/null
    ipset create "$tmpset" hash:net maxelem 262144 || return 1
    if ! grep -E "$NET" "$src" | sed "s/^/add $tmpset /" | ipset restore -exist; then
        ipset destroy "$tmpset" 2> /dev/null
        return 1
    fi
    # Свои сети - по одной: строку, которую ipset не примет, пропустить, а не
    # сорвать из-за неё всю загрузку.
    extra_lines | while IFS= read -r net; do
        ipset add "$tmpset" "$net" -exist 2> /dev/null || echo "ipset не принял строку из $EXTRA, пропускаю: $net" >&2
    done
    ipset swap "$tmpset" "$SET" && ipset destroy "$tmpset"
}

rule_off() {
    local n=0
    while "${IPT[@]}" -C "${RULE[@]}" 2> /dev/null; do
        if (( ++n > 16 )) || ! "${IPT[@]}" -D "${RULE[@]}"; then
            echo "ОШИБКА: правило $SET не снимается из FORWARD." >&2
            return 1
        fi
    done
}

# Правило должно стоять первым: awg-quick при старте ставит наверх ACCEPT для
# всего, что приходит из туннеля, и запрет ниже него не действует.
rule_on() {
    [ "$("${IPT[@]}" -S FORWARD 2> /dev/null | sed -n 2p)" = "-A ${RULE[*]}" ] && return 0
    rule_off || return 1
    "${IPT[@]}" -I "${RULE[@]}"
}

count() { ipset list "$SET" 2> /dev/null | awk -F': ' '/^Number of entries/ {print $2; exit}'; }

# Отказ не снимает запрет. При restart юнита ExecStop уже убрал правило, при
# update оно на месте; в обоих случаях при непустом наборе в памяти правило
# стоит на нём, а запуск всё равно завершается ошибкой.
fail() {
    if [ "$(count)" -gt 0 ] 2> /dev/null && rule_on; then
        echo "ОШИБКА: $1, запрет держится на прежнем наборе." >&2
    else
        echo "ОШИБКА: $1, запрет НЕ действует." >&2
    fi
    exit 1
}

rc=0 fetched=0 src="$LIST"
case "${1:-}" in
    apply)
        # Набор ещё в памяти (рестарт awg0): правило встаёт сразу, до проверки
        # списка, чтобы окно без запрета после старта awg0 было как можно короче.
        if [ "$(count)" -gt 0 ] 2> /dev/null; then
            rule_on || true
        fi
        if ! cache_ok; then
            fetch || fail "списка российских сетей нет и он не скачался"
            fetched=1 src="$NEW"
        fi
        ;;
    update)
        # Ответил только снимок с тега релиза: он старше кэша, взятого с ipdeny
        # или ipverse, поэтому годный кэш остаётся, а запуск кончается кодом 3.
        # Кэш, который сам взят из снимка, уступает: новый снимок не старше его.
        # Кэш без строки источника (от помощника до неё) считается живым.
        if fetch && { [ "$SNAP" -eq 0 ] || ! cache_ok || cache_snap; }; then
            fetched=1 src="$NEW"
            if [ "$SNAP" -eq 1 ]; then
                echo "С ipdeny.com и ipverse свежего списка не получено, взят снимок из релиза." >&2
                rc=3
            fi
        else
            [ -z "$NEW" ] || rm -f "$NEW"
            NEW=""
            cache_ok || fail "свежий список не скачался, а прежнего нет"
            if [ "$SNAP" -eq 1 ]; then
                echo "С ipdeny.com и ipverse свежего списка не получено, а снимок из релиза старее прежнего списка: действует прежний." >&2
            else
                echo "Свежий список не скачался, действует прежний." >&2
            fi
            rc=3
        fi
        ;;
    prefetch)
        cache_ok && exit 0
        if ! fetch; then
            echo "ОШИБКА: списка российских сетей нет и он не скачался." >&2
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
        echo "Использование: $0 apply|update|prefetch|stop" >&2
        exit 2
        ;;
esac
# Список прошёл проверку, но ipset его не принял: один раз взять свежий.
if ! load "$src"; then
    if (( fetched == 0 )) && fetch; then
        rc=0 fetched=1
        if [ "${1:-}" = update ] && [ "$SNAP" -eq 1 ]; then
            echo "Прежний список ipset не принял, взят снимок из релиза: свежий список не скачался." >&2
            rc=3
        fi
        load "$NEW" || fail "набор $SET не загрузился"
    else
        fail "набор $SET не загрузился"
    fi
fi
(( fetched == 0 )) || keep || true
if ! rule_on; then
    echo "ОШИБКА: правило в FORWARD не встало, запрет НЕ действует." >&2
    exit 1
fi
echo "Запрет выхода на российские адреса действует, сетей в наборе: $(count)"
exit "$rc"
HELPER
}

_br_unit_text() {
    cat << UNIT
[Unit]
Description=AmneziaWG: клиентам закрыт выход на российские IPv4 (manage block-ru)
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

# Пишет помощник, юнит и cron атомарно (временный файл + mv). cron делает
# reload-or-restart: юнит, у которого не удался прошлый старт (сети не было),
# поднимется, а не откажет, как откажет reload неактивного.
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
    # Минута случайная: серверы не идут за списком в одну и ту же секунду.
    min=$(( RANDOM % 60 ))
    t=$(mktemp "${_BR_CRON%/*}/.awg-block-ru.XXXXXX") || return 1
    if ! { printf '# manage block-ru: свежий список российских сетей раз в неделю\n%s 4 * * 1 root systemctl is-active --quiet awg-quick@awg0 && systemctl reload-or-restart %s\n' "$min" "$_BR_UNIT" > "$t" \
            && chmod 644 "$t" && mv -f "$t" "$_BR_CRON"; }; then
        rm -f "$t"
        return 1
    fi
}

# Помощник на диске сверяется с текстом этой версии manage: после обновления
# скриптов включённый запрет иначе работал бы на прежнем помощнике (cron и юнит
# зовут его напрямую), без новых источников и проверок списка. Переписывается
# только помощник, атомарно; уже запущенный помощник дочитывает свою копию. Занята
# блокировка (идёт update или off) - пропуск, сверка будет при следующем запуске.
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
    # Неудачная запись (кончилось место) оставит в $t обрезанный файл: он не
    # должен заменить помощник, который запускают cron и юнит.
    if ! _br_helper_text | sed -e "s|@@DIR@@|$AWG_DIR|" -e "s|@@VER@@|$SCRIPT_VERSION|" > "$t"; then
        rm -f "$t"
        exec {fd}>&-
        log_warn "Помощник запрета block-ru (awg-block-ru.sh) не обновился: запрет работает на прежнем. Повторите: manage block-ru on"
        return 1
    fi
    if cmp -s "$t" "$_BR_HELPER"; then
        rm -f "$t"
        exec {fd}>&-
        return 0
    fi
    if chmod 700 "$t" && mv -f "$t" "$_BR_HELPER"; then
        exec {fd}>&-
        log "Помощник запрета block-ru (awg-block-ru.sh) обновлён до версии $SCRIPT_VERSION."
        return 0
    fi
    rm -f "$t"
    exec {fd}>&-
    log_warn "Помощник запрета block-ru (awg-block-ru.sh) не обновился: запрет работает на прежнем. Повторите: manage block-ru on"
    return 1
}

_br_remove_files() {
    if [[ -f "$_BR_UNIT_FILE" ]]; then
        systemctl disable --now "$_BR_UNIT" >&2 || log_warn "systemctl disable --now $_BR_UNIT вернул ошибку."
    fi
    # Cron снимается сразу: не взялась блокировка ниже - он не должен через
    # неделю поднять выключенный юнит обратно.
    rm -f "$_BR_CRON"
    # Файлы удаляются под блокировкой помощника: manage block-ru update, который
    # ждёт её, после неё помощника не найдёт и ничего не вернёт. Брать её только
    # после disable --now: ExecStop сам ждёт эту блокировку. Не взялась - ничего
    # не удалять: запуск, который её держит, мог уже пройти проверку и вернул бы
    # запрет после off. Файл блокировки не удаляется: иначе следующий запуск взял
    # бы блокировку на другом файле.
    local fd=""
    if ! exec {fd}>> "$AWG_DIR/.block-ru.lock" || ! flock -w 120 "$fd"; then
        [[ -n "$fd" ]] && exec {fd}>&-
        log_error "Блокировку awg-block-ru за 120 с взять не удалось, файлы запрета не удалены. Повторите: manage block-ru off"
        return 1
    fi
    rm -f "$_BR_UNIT_FILE" "$_BR_CRON" "$_BR_HELPER" "$AWG_DIR/block-ru.zone"
    systemctl daemon-reload >&2 || true
    [[ -n "$fd" ]] && exec {fd}>&-
}

# Снимает правило без помощника (остаток после сбоя ExecStop или ручной правки).
_br_rule_drain() {
    local n=0 r
    r=$(_br_rule)
    # shellcheck disable=SC2086  # правило намеренно делится на слова
    while iptables -w 10 -C $r 2> /dev/null; do
        # shellcheck disable=SC2086
        if (( ++n > 16 )) || ! iptables -w 10 -D $r; then
            log_error "Правило $_BR_SET не снимается из FORWARD: iptables -D $r"
            return 1
        fi
    done
}

_br_need_ipset() {
    command -v ipset > /dev/null 2>&1 && return 0
    log "Ставлю пакет ipset..."
    # stdin из /dev/null: timeout ставит себя и apt в новую группу процессов, фоновую
    # для терминала, а apt с терминалом на stdin переводит его в raw для dpkg и потом
    # виснет, возвращая его, пока timeout не убьёт (5 минут и сбитый терминал, D#418).
    local rc=0 to=0
    timeout 300 env DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y ipset < /dev/null >> "$LOG_FILE" 2>&1 || rc=$?
    # 124 - apt убит по тайм-ауту, возможно посреди dpkg. Второй круг update и install
    # занял бы ещё до десяти минут и упёрся бы в то же. Пакет при этом мог уже
    # распаковаться (apt убит на триггерах): решает наличие ipset, а не код.
    (( rc == 124 )) && to=1
    if (( rc != 0 && rc != 124 )); then
        timeout 300 env DEBIAN_FRONTEND=noninteractive apt-get update < /dev/null >> "$LOG_FILE" 2>&1 || { (( $? == 124 )) && to=1; }
        timeout 300 env DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y ipset < /dev/null >> "$LOG_FILE" 2>&1 || { (( $? == 124 )) && to=1; }
    fi
    hash -r
    if command -v ipset > /dev/null 2>&1; then
        (( to )) && log_warn "apt прерван по тайм-ауту, но ipset на месте. Доделайте прерванную установку пакетов: dpkg --configure -a"
        return 0
    fi
    if (( to )); then
        _JSON_ERR="ipset install timed out"
        log_error "Пакет ipset не поставился за 300 с (подробности в $LOG_FILE). Проверьте, не занят ли apt другим процессом, и доделайте прерванную установку: dpkg --configure -a && apt update && apt install -y ipset, затем повторите."
        return 1
    fi
    _JSON_ERR="ipset is not installed"
    log_error "Пакет ipset не поставился (подробности в $LOG_FILE). Поставьте его вручную и повторите: apt update && apt install -y ipset"
    return 1
}

# Правило выше нашего, которое не может пропустить клиента VPN наружу. dockerd
# стартует позже awg-block-ru и ставит свои переходы на верх FORWARD, поэтому
# правила судятся по содержимому, а не по имени цепочки:
# - правило с -i или -o моста Docker (docker0, br-<12 hex>) без отрицания касается
#   только трафика контейнеров;
# - DROP и REJECT клиента не пропускают, RETURN из подцепочки возвращает в FORWARD;
# - переход в пользовательскую цепочку безвреден, если безвредны все её правила
#   (глубина до 4).
# Всё остальное, в том числе ACCEPT, встроенные цели и RETURN в самой FORWARD,
# считается способным пропустить клиентов. Комментарии вырезаются до разбора.
_br_rule_inert() {
    local r="$1" depth="$2" kind="" t="" re_br='(^|[^!]) -[io] (docker0|br-[0-9a-f]{12})( |$)'
    # Значения в кавычках (комментарии, --string, имена) заменяются пустыми "":
    # ни мост, ни цель внутри них не ищутся. Цель - последний -j или -g строки,
    # как его печатает iptables -S; цель в кавычках остаётся "" и, как неизвестная
    # цепочка, считается опасной.
    r=$(sed -E 's/"([^"\\]|\\.)*"/""/g; s/ --comment [^ ]+//g' <<< "$r")
    [[ "$r" =~ $re_br ]] && return 0
    read -r kind t <<< "$(sed -nE 's/.* -([jg]) ([^ ]+).*/\1 \2/p' <<< "$r")"
    [[ -n "$t" ]] || return 0
    # goto из самой FORWARD назад не возвращается: пакет после цепочки получает политику.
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
    # Такой цепочки нет: цель встроенная (ACCEPT, LOG, MASQUERADE) или
    # неизвестная, она считается способной пропустить клиентов. iptables
    # отвечает на это кодом 1, но бывает и код 0 с пустым выводом (iptables-nft
    # 1.8.10 под WSL2, замер 7 dec 2026; на Ubuntu 24.04 и Debian 12/13 код 1),
    # поэтому цепочка признаётся только по строке -N.
    # Прочие коды (4 - нет прав или занят xtables-lock) - ответа нет.
    if (( rc == 1 )) || { (( rc == 0 )) && ! grep -qxF -- "-N $c" <<< "$out"; }; then return 1; fi
    (( rc == 0 )) || return 2
    while IFS= read -r r; do
        [[ "$r" == "-A $c "* ]] || continue
        _br_rule_inert "${r#"-A $c"}" "$depth" || return $?
    done <<< "$out"
    return 0
}

# Правило стоит первым по существу: выше него в FORWARD нет ничего, что может
# пропустить клиентов.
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

# Заполняет _br_en, _br_act, _br_rule, _br_first, _br_force, _br_set (набор есть),
# _br_left (запрет выключен, но правило или набор остались) (true, false или
# null, когда не проверено; _br_en и _br_act только true/false), _br_n
# (число сетей в наборе), _br_why (почему включённый запрет не действует) и
# _br_unk (что проверить не удалось). Действует запрет, только если всё сразу:
# юнит включён и запущен, правило есть и стоит первым, набор не пуст.
# «Не удалось проверить» не равно «нет»: iptables -C отвечает 1, когда правила
# нет, и 2, когда нет набора, а прочие коды (4 - нет прав или занят xtables-lock)
# и отказ iptables -S или ipset list значат, что ответа нет. Такие проверки дают
# null в _br_rule, _br_first, _br_set, а за ними в _br_force и _br_left; для JSON
# готовы _br_nj (число сетей или null) и _br_uj (что не проверено, или null).
# Причина называет, что не проверено.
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
            _br_set=null; _br_unk="${_br_unk:+$_br_unk; }набор $_BR_SET (ipset list не ответил)"
        fi
    fi
    [[ "$_br_n" =~ ^[0-9]+$ ]] || _br_n=0
    if command -v iptables > /dev/null 2>&1; then
        # shellcheck disable=SC2046  # правило намеренно делится на слова
        iptables -w 10 -C $(_br_rule) 2> /dev/null || _br_rc=$?
        if (( _br_rc == 0 )); then
            _br_rule=true
        elif (( _br_rc == 2 )) && [[ "$_br_set" == false ]]; then
            : # набора нет, значит, и правила на нём нет
        elif (( _br_rc != 1 )); then
            _br_rule=null; _br_unk="${_br_unk:+$_br_unk; }правило в FORWARD (iptables -C, код $_br_rc)"
        fi
    fi
    # Правило есть, но не первое: ACCEPT из PostUp выше него пропускает клиентов.
    # Безвредные правила выше него не мешают (_br_rule_inert).
    if [[ "$_br_rule" == true ]]; then
        _br_rc=0; _br_rule_first || _br_rc=$?
        case "$_br_rc" in
            0) _br_first=true ;;
            1) ;;
            *) _br_first=null; _br_unk="${_br_unk:+$_br_unk; }порядок правил в FORWARD (iptables -S не ответил)" ;;
        esac
    fi
    # Для JSON: число сетей (null, когда набор не прочитан) и что проверить не
    # удалось (null, когда проверено всё).
    _br_nj=$_br_n; [[ "$_br_set" == null ]] && _br_nj=null
    _br_uj=null; [[ -n "$_br_unk" ]] && _br_uj="\"$(json_escape "$_br_unk")\""
    if [[ "$_br_en" != true ]]; then
        if [[ "$_br_rule" == true ]] || [[ "$_br_set" == true ]]; then
            _br_left=true
        elif [[ -n "$_br_unk" ]]; then
            _br_left=null; _br_why="проверить не удалось: ${_br_unk}. Это не значит, что запрета нет: iptables или ipset сейчас не ответили (занят xtables-lock, нет прав?). Повторите: sudo bash $0 block-ru"
        fi
        return 0
    elif ! systemctl is-active --quiet awg-quick@awg0 2> /dev/null; then
        _br_why="сервис awg-quick@awg0 остановлен, запрет встанет вместе с ним (sudo systemctl start awg-quick@awg0)"
    elif [[ "$_br_act" != true && "$_br_rule" == true && "$_br_first" == true ]] && (( _br_n > 0 )); then
        _br_why="прошлый запуск помощника не удался (journalctl -u awg-block-ru -n 30), правило пока держится на прежнем наборе, но юнит его после следующего старта awg0 может не вернуть. Поднять: sudo systemctl restart awg-block-ru"
    elif [[ "$_br_act" != true ]]; then
        _br_why="юнит awg-block-ru не запущен или его прошлый запуск не удался (journalctl -u awg-block-ru -n 30). Поднять: sudo systemctl restart awg-block-ru"
    elif [[ -n "$_br_unk" ]]; then
        _br_force=null; _br_why="проверить не удалось: ${_br_unk}. Это не значит, что запрета нет: iptables или ipset сейчас не ответили (занят xtables-lock, нет прав?). Повторите: sudo bash $0 block-ru"
    elif [[ "$_br_rule" != true ]]; then
        _br_why="правила в FORWARD нет. Вернуть: sudo systemctl restart awg-block-ru"
    elif [[ "$_br_first" != true ]]; then
        _br_why="правило стоит в FORWARD не первым, и правило выше него пропускает клиентов. Вернуть наверх: sudo systemctl restart awg-block-ru"
    elif (( _br_n == 0 )); then
        _br_why="набор $_BR_SET пуст. Загрузить: sudo systemctl restart awg-block-ru"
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
        log "Запрет выхода клиентов на российские адреса: включён и действует, сетей в наборе: ${_br_n}."
    elif [[ "$_br_en" == true ]]; then
        log_warn "Запрет выхода клиентов на российские адреса включён, но НЕ действует: ${_br_why}"
    elif [[ "$_br_left" == true ]]; then
        log_warn "Запрет выхода клиентов на российские адреса выключен, но его правило или набор сетей остались: клиентам может быть закрыт выход на российские адреса. Снять до конца: sudo bash $0 block-ru off"
    elif [[ "$_br_left" == null ]]; then
        log_warn "Запрет выхода клиентов на российские адреса выключен, но остались ли его правило или набор, ${_br_why}"
    else
        log "Запрет выхода клиентов на российские адреса: выключен (включить: manage block-ru on)."
    fi
    _br_json false
}

# on на сервере, где запрет уже был, при сбое старта прежнее не снимает: файлы
# остаются, а помощник держит правило на наборе в памяти (fail).
_block_ru_on() {
    local was_on=0 v6 dns d
    [[ -f "$_BR_UNIT_FILE" ]] && was_on=1
    if [[ ! "$AWG_DIR" =~ ^/[A-Za-z0-9._/-]+$ ]]; then
        _JSON_ERR="unsupported work directory path"
        log_error "Путь рабочей папки '$AWG_DIR' содержит пробелы или спецсимволы: юниту systemd он не подходит."
        return 1
    fi
    if ! command -v iptables > /dev/null 2>&1; then
        _JSON_ERR="iptables not found"
        log_error "Нет iptables: правило запрета ставить нечем."
        return 1
    fi
    confirm_action "включить" "запрет выхода клиентов VPN на российские адреса" || return 1
    _br_need_ipset || return 1
    if ! _br_write_files; then
        _JSON_ERR="cannot write block-ru files"
        log_error "Не удалось записать помощник, юнит или cron запрета."
        (( was_on == 0 )) && _br_remove_files
        return 1
    fi
    systemctl daemon-reload >&2 || true
    local started=1
    systemctl enable "$_BR_UNIT" >&2 || started=0
    # awg0 остановлен: юнит с Requisite=awg-quick@awg0 сейчас не запустится, он
    # поднимется вместе с awg0. Список скачивается уже сейчас: при старте awg0
    # (часто это загрузка сервера) сети может ещё не быть, и запрет не встал бы.
    if (( started )) && ! systemctl is-active --quiet awg-quick@awg0; then
        if ! "$_BR_HELPER" prefetch >&2; then
            _JSON_ERR="list of Russian networks not downloaded"
            if (( was_on == 1 )); then
                log_error "Список российских сетей не скачался. Запрет остаётся включённым и встанет с awg0, если к тому времени список скачается; проверьте доступ сервера к ipdeny.com и raw.githubusercontent.com и повторите."
            else
                log_error "Список российских сетей не скачался, запрет не включён. Проверьте доступ сервера к ipdeny.com и raw.githubusercontent.com и повторите."
            fi
            (( was_on == 0 )) && _br_remove_files
            return 1
        fi
        log_warn "Сервис awg-quick@awg0 сейчас остановлен: запрет включён и встанет вместе с ним (sudo systemctl start awg-quick@awg0)."
        _br_state
        _br_json "$([[ $was_on == 1 ]] && echo false || echo true)"
        return 0
    fi
    (( started )) && { systemctl restart "$_BR_UNIT" >&2 || started=0; }
    if (( ! started )); then
        _JSON_ERR="block-ru unit failed to start"
        log_error "Запрет не включился. Подробности: journalctl -u awg-block-ru -n 30"
        if (( was_on == 0 )); then
            _br_remove_files
            _br_rule_drain || true
            ipset destroy "$_BR_SET" 2> /dev/null || true
        fi
        return 1
    fi
    _br_state
    if [[ "$_br_force" != true ]]; then
        log_warn "Юнит запущен, но запрет НЕ действует: ${_br_why}"
    fi
    v6=$(ALLOW_IPV6_TUNNEL=""; safe_load_config "$CONFIG_FILE" > /dev/null 2>&1; printf '%s' "${ALLOW_IPV6_TUNNEL:-0}")
    if grep -E '^[[:space:]]*Address[[:space:]]*=' "$SERVER_CONF_FILE" | grep -q ':'; then v6=1; fi
    if [[ "$v6" == "1" ]]; then
        log_warn "У клиентов включён IPv6-туннель, а список только IPv4: российские IPv6-адреса остаются открыты."
    fi
    dns=$(CLIENT_DNS=""; safe_load_config "$CONFIG_FILE" > /dev/null 2>&1; printf '%s' "${CLIENT_DNS:-}")
    for d in ${dns//,/ }; do
        _valid_ipv4 "$d" || continue
        if ipset test "$_BR_SET" "$d" > /dev/null 2>&1; then
            log_warn "DNS клиентов $d входит в список российских сетей: запрет закроет и его, имена у клиентов перестанут разрешаться. Смените CLIENT_DNS и перевыпустите клиентов (manage regen)."
        fi
    done
    if ipset list -n 2> /dev/null | grep -qx ru; then
        log_warn "На сервере есть набор ru от каскада (CASCADE.md): если этот сервер отправляет российский трафик клиентов напрямую, запрет его теперь отбивает."
    fi
    log "Запрет включён: клиентам VPN закрыт выход на российские IPv4-адреса, сетей в наборе: ${_br_n}. Список обновляется раз в неделю, вручную: manage block-ru update."
    log "Свои адреса и сети (например, сайты за зарубежным CDN) - в $AWG_DIR/block-ru.extra по одному на строку, затем: systemctl restart awg-block-ru"
    _br_json "$([[ $was_on == 1 ]] && echo false || echo true)"
}

_block_ru_off() {
    # «И так выключен» - только когда правила и набора точно нет: непроверенное
    # (null) снимается, как стоящее.
    _br_state
    if [[ ! -f "$_BR_UNIT_FILE" && ! -f "$_BR_CRON" && ! -f "$_BR_HELPER" ]] \
        && [[ "$_br_rule" == false && "$_br_set" == false ]]; then
        log "Запрет выхода на российские адреса и так выключен."
        _br_json false
        return 0
    fi
    confirm_action "выключить" "запрет выхода клиентов VPN на российские адреса" || return 1
    local rc=0
    if ! _br_remove_files; then
        _JSON_ERR="block-ru lock busy"
        return 1
    fi
    _br_rule_drain || rc=1
    if ipset list "$_BR_SET" > /dev/null 2>&1 && ! ipset destroy "$_BR_SET"; then
        log_warn "Набор $_BR_SET не удалился (на него ещё ссылается правило?): ipset destroy $_BR_SET"
        rc=1
    fi
    # Временный набор остаётся, если помощника прервали посреди загрузки.
    ipset destroy "${_BR_SET}_new" 2> /dev/null || true
    # Итог проверяем заново: снятие, которому iptables или ipset не ответили,
    # само ошибки не видит.
    _br_state
    if (( rc == 0 )) && [[ "$_br_rule" != false || "$_br_set" != false ]]; then
        log_error "После снятия правило или набор $_BR_SET на месте${_br_unk:+ или не проверены (не удалось проверить: $_br_unk)}. Повторите: manage block-ru off"
        rc=1
    fi
    if (( rc != 0 )); then
        _JSON_ERR="block-ru removed incompletely"
        return 1
    fi
    log "Запрет снят: клиентам снова открыты российские адреса."
    [[ -s "$AWG_DIR/block-ru.extra" ]] && log "Список своих адресов оставлен: $AWG_DIR/block-ru.extra"
    _br_json true
}

# Помощник запускается напрямую, а не через reload: так его вывод виден здесь.
_block_ru_update() {
    local rc=0
    if [[ ! -f "$_BR_UNIT_FILE" || ! -x "$_BR_HELPER" ]]; then
        _JSON_ERR="block-ru is off"
        log_error "Запрет выключен, обновлять нечего. Включить: manage block-ru on"
        return 1
    fi
    if ! systemctl is-active --quiet "$_BR_UNIT"; then
        _JSON_ERR="block-ru unit is not active"
        log_error "Юнит awg-block-ru не активен: awg0 остановлен или прошлый запуск помощника не удался (journalctl -u awg-block-ru -n 30). Поднять: sudo systemctl restart awg-block-ru"
        return 1
    fi
    "$_BR_HELPER" update >&2 || rc=$?
    case "$rc" in
        0) log "Список российских сетей обновлён." ;;
        3) log_warn "Свежий список с ipdeny.com и ipverse не получен (подробности выше), запрет действует." ;;
        4)
            _JSON_ERR="block-ru is off"
            log_error "Запрет выключили, пока шло обновление: обновлять нечего."
            return 1 ;;
        *)
            _JSON_ERR="block-ru update failed"
            log_error "Обновить запрет не удалось (подробности выше)."
            return 1 ;;
    esac
    _br_state; _br_json "$([[ $rc == 0 ]] && echo true || echo false)"
}

block_ru_cmd() {
    _br_paths
    if (( $# > 1 )); then
        _JSON_ERR="too many block-ru arguments"
        log_error "block-ru принимает один аргумент (status, on, off или update), получено: $*"
        return 1
    fi
    case "${1:-status}" in
        status) _block_ru_status ;;
        on)     _block_ru_on ;;
        off)    _block_ru_off ;;
        update) _block_ru_update ;;
        *)
            _JSON_ERR="unknown block-ru argument"
            log_error "Неизвестный аргумент block-ru: '$1' (ожидается: status, on, off или update)."
            return 1 ;;
    esac
}

# Срок действия существующего клиента (issue #250): показать, задать от текущего
# момента, продлить от текущего срока, снять. Ключи, peer и конфиг клиента не
# меняются, поэтому применять конфигурацию не нужно: срок исполняет крон
# /etc/cron.d/awg-expiry.
# client_expiry_cmd <имя> [show|set <срок>|extend <срок>|clear]
client_expiry_cmd() {
    local name="${1:-}" action="${2:-show}" dur="${3:-}"
    local secs=0 efile lock_fd cur="" cur_state new="" now changed=false tmp
    if (( $# > 3 )); then
        _JSON_ERR="too many expiry arguments"
        log_error "expiry принимает имя, действие и срок, получено лишнее: $*"
        return 1
    fi
    if [[ "${CLI_ADD_EXPIRES_SEEN:-0}" == "1" ]]; then
        _JSON_ERR="--expires works only with add"
        log_error "--expires работает только с add. Для существующего клиента: expiry <имя> set <срок>."
        return 1
    fi
    if [[ -z "$name" ]]; then
        _JSON_ERR="client name required"
        log_error "Не указано имя клиента: expiry <имя> [set <срок>|extend <срок>|clear]."
        return 1
    fi
    validate_client_name "$name" || { _JSON_ERR="invalid client name"; return 1; }
    case "$action" in
        show|clear)
            if [[ -n "$dur" ]]; then
                _JSON_ERR="unexpected argument"
                log_error "expiry $action не принимает срок, получено: '$dur'."
                return 1
            fi ;;
        set|extend)
            if [[ -z "$dur" ]]; then
                _JSON_ERR="duration required"
                log_error "Укажите срок: expiry $name $action 30d (форматы 1h, 12h, 1d, 7d, 30d, 4w)."
                return 1
            fi
            secs=$(parse_duration "$dur") || { _JSON_ERR="invalid duration"; return 1; } ;;
        *)
            _JSON_ERR="unknown expiry action"
            log_error "Неизвестное действие expiry: '$action' (ожидается: set, extend или clear; без действия - показать срок)."
            return 1 ;;
    esac

    efile="${EXPIRY_DIR:-$AWG_DIR/expiry}/$name"
    # Та же блокировка, под которой remove_peer_from_server сверяет метку перед
    # удалением истёкшего клиента: продление не теряется, даже если крон уже
    # решил удалять, а клиент не может исчезнуть между проверкой и записью.
    if ! exec {lock_fd}>"${AWG_DIR}/.awg_config.lock"; then
        _JSON_ERR="cannot open config lock"
        log_error "Не удалось открыть блокировку конфига."
        return 1
    fi
    if ! flock -x -w 30 "$lock_fd"; then
        exec {lock_fd}>&-
        _JSON_ERR="config lock timeout"
        log_error "Не удалось получить блокировку конфига за 30 с."
        return 1
    fi
    if [[ ! -r "$SERVER_CONF_FILE" ]]; then
        exec {lock_fd}>&-
        _JSON_ERR="server config unreadable"
        log_error "Серверный конфиг $SERVER_CONF_FILE не читается."
        return 1
    fi
    if ! grep -qxF "#_Name = ${name}" "$SERVER_CONF_FILE"; then
        exec {lock_fd}>&-
        _JSON_ERR="client not found"
        log_error "Клиент '$name' не найден."
        return 1
    fi
    # Форма значения та же, что у list_clients и check_expired_clients:
    # каноническая десятичная запись не длиннее 15 знаков.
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
                log_error "У клиента '$name' нет срока, продлевать нечего: задайте его через expiry $name set $dur."
                return 1
            fi
            if [[ "$cur_state" == bad ]]; then
                exec {lock_fd}>&-
                _JSON_ERR="expiry unreadable, use set"
                log_error "Метка срока клиента '$name' не читается: задайте срок заново через expiry $name set $dur."
                return 1
            fi
            # Истёкший, но ещё не удалённый крон-ом клиент продлевается от
            # текущего момента, а не от прошедшей даты.
            if (( cur > now )); then new=$((cur + secs)); else new=$((now + secs)); fi ;;
        clear) new="" ;;
    esac
    if [[ "$action" == set || "$action" == extend ]]; then
        # Итог не длиннее 15 знаков, как требуют list_clients и крон: extend
        # от уже длинной метки иначе записал бы значение, которое они отвергнут.
        if (( ${#new} > 15 )); then
            exec {lock_fd}>&-
            _JSON_ERR="expiry too long"
            log_error "Срок клиента '$name' после $action выходит за 15 знаков - такую метку не примут ни list, ни крон."
            return 1
        fi
        # Каталог на месте метки (или ссылку на каталог) mv принял бы как цель и
        # положил бы файл внутрь, отчитавшись успехом, а крон каталог пропускает.
        if [[ -d "$efile" ]]; then
            exec {lock_fd}>&-
            _JSON_ERR="expiry stamp is a directory"
            log_error "На месте метки срока '$name' лежит каталог $efile: уберите его вручную и задайте срок заново."
            return 1
        fi
        # Временный файл - в AWG_DIR, а не в expiry/: крон перебирает expiry/*.
        # awg_mktemp_client (6.4.1) сохраняет ACL каталога для метки (issue #437);
        # со старой библиотекой без неё - прежний awg_mktemp.
        local _mk=awg_mktemp
        declare -F awg_mktemp_client > /dev/null && _mk=awg_mktemp_client
        if ! mkdir -p "${efile%/*}" || ! tmp=$("$_mk" "$AWG_DIR") \
            || ! printf '%s\n' "$new" > "$tmp" || ! mv -f "$tmp" "$efile"; then
            [[ -n "${tmp:-}" ]] && rm -f "$tmp"
            exec {lock_fd}>&-
            _JSON_ERR="cannot write expiry"
            log_error "Не удалось записать срок клиента '$name'."
            return 1
        fi
        changed=true
        # Крон ставится под той же блокировкой, под которой remove_client_expiry
        # снимает его, когда меток не осталось.
        if ! install_expiry_cron; then
            exec {lock_fd}>&-
            _JSON_ERR="expiry written, cron not installed"
            log_error "Срок клиента '$name' записан, но крон автоудаления не установлен: истёкший клиент сам не удалится. Повторять команду не нужно, срок уже записан: проверьте $EXPIRY_CRON, крон поставит следующий expiry set или add --expires."
            return 1
        fi
    elif [[ "$action" == clear && "$cur_state" != none ]]; then
        remove_client_expiry "$name" locked
        if [[ -e "$efile" || -L "$efile" ]]; then
            exec {lock_fd}>&-
            _JSON_ERR="cannot remove expiry"
            log_error "Не удалось снять срок клиента '$name': метка осталась."
            return 1
        fi
        changed=true
    fi
    exec {lock_fd}>&-

    if [[ -n "$new" ]]; then
        log "Срок действия '$name': $(date -d "@$new" '+%F %T' 2>/dev/null || echo "$new") ($(format_remaining "$new"))."
    elif [[ "$action" == show && "$cur_state" == bad ]]; then
        log_warn "Метка срока клиента '$name' не читается. Задайте срок заново через expiry $name set <срок> или снимите через expiry $name clear."
    else
        log "Клиент '$name' бессрочный."
    fi
    local _jnew=null _jprev=null _jerr=null
    [[ -n "$new" ]] && _jnew="$new"
    [[ -n "$cur" ]] && _jprev="$cur"
    [[ "$action" == show && "$cur_state" == bad ]] && _jerr='"unreadable"'
    json_out "{\"command\":\"expiry\",\"ok\":true,\"name\":\"$(json_escape "$name")\",\"action\":\"$action\",\"expires_at\":$_jnew,\"expires_at_error\":$_jerr,\"previous\":$_jprev,\"changed\":$changed}"
    return 0
}

# Приложения AmneziaWG и WireGuard для Android берут имя туннеля из имени
# файла .conf, а имя туннеля там не длиннее 15 символов: файл с длинным именем
# не импортируется. Сервер такое имя принимает, поэтому только предупреждаем.
_warn_android_name_len() {
    (( ${#1} > 15 )) || return 0
    log_warn "Имя '$1' длиннее 15 символов: приложение AmneziaWG на Android не импортирует файл $1.conf (имя туннеля там до 15 символов). Для Android выберите имя короче или переименуйте файл перед импортом."
}

# Переименование клиента без новых ключей (D#247). Имя живёт только на сервере:
# метка "#_Name" в awg0.conf и имена файлов клиента. В конфиге клиента, в обоих
# QR и в ссылке vpn:// его нет (description ссылки - имя сервера), поэтому файлы
# переезжают как есть, с прежними правами и ACL, а интерфейс не трогается:
# метка - комментарий, его срезает awg-quick strip перед syncconf.
# Всё делается под одной блокировкой конфига. Метка в awg0.conf пишется
# последней: если до неё что-то не удалось, перенесённые файлы возвращаются,
# и клиент остаётся под старым именем целиком; файл, который вернуть не
# удалось, команда называет в ошибке.
# rename_client <старое> <новое>
rename_client() {
    if (( $# != 2 )); then
        _JSON_ERR="rename needs two names: rename <old> <new>"
        log_error "Использование: rename <старое имя> <новое имя>."
        return 1
    fi
    local old="$1" new="$2" lock_fd tmp="" src dst i j cnt grc rc=0 traps
    local edir="${EXPIRY_DIR:-$AWG_DIR/expiry}"
    local -a pre suf srcs=() dsts=() moved=() busy=() stuck=()
    validate_client_name "$old" || { _JSON_ERR="invalid client name: $old"; return 1; }
    validate_client_name "$new" || { _JSON_ERR="invalid client name: $new"; return 1; }
    if [[ "$old" == "$new" ]]; then
        _JSON_ERR="same name"
        log_error "Новое имя совпадает со старым: '$old'."
        return 1
    fi
    if ! exec {lock_fd}>"${AWG_DIR}/.awg_config.lock"; then
        _JSON_ERR="cannot open config lock"
        log_error "Не удалось открыть блокировку конфига."
        return 1
    fi
    if ! flock -x -w 30 "$lock_fd"; then
        exec {lock_fd}>&-
        _JSON_ERR="config lock timeout"
        log_error "Не удалось получить блокировку конфига за 30 с. Ничего не изменено."
        return 1
    fi
    if [[ ! -r "$SERVER_CONF_FILE" ]]; then
        exec {lock_fd}>&-
        _JSON_ERR="server config unreadable"
        log_error "Серверный конфиг $SERVER_CONF_FILE не читается."
        return 1
    fi
    # Код 2 у grep - отказ чтения: это не «не найден» и не «метка не одна».
    cnt=$(grep -cxF "#_Name = ${old}" "$SERVER_CONF_FILE"); grc=$?
    if (( grc > 1 )); then
        exec {lock_fd}>&-
        _JSON_ERR="server config read failed"
        log_error "Серверный конфиг $SERVER_CONF_FILE не прочитан. Ничего не изменено."
        return 1
    fi
    if [[ "$cnt" != 1 ]]; then
        exec {lock_fd}>&-
        if [[ "$cnt" == 0 ]]; then
            _JSON_ERR="client not found"
            log_error "Клиент '$old' не найден."
        else
            _JSON_ERR="client marker is not unique"
            log_error "Метка '#_Name = $old' встречается в $SERVER_CONF_FILE не один раз - переименовывать нечего однозначно. Ничего не изменено."
        fi
        return 1
    fi
    grep -qxF "#_Name = ${new}" "$SERVER_CONF_FILE"; grc=$?
    if (( grc == 0 )); then
        exec {lock_fd}>&-
        _JSON_ERR="client already exists: $new"
        log_error "Клиент '$new' уже существует."
        return 1
    elif (( grc > 1 )); then
        exec {lock_fd}>&-
        _JSON_ERR="server config read failed"
        log_error "Серверный конфиг $SERVER_CONF_FILE не прочитан. Ничего не изменено."
        return 1
    fi

    # Восемь видов файлов: конфиг, два QR, ссылка, два ключа, метка срока и
    # копии .conf.bak-*, которые modify оставляет, когда не смог вернуть конфиг.
    # Папка файлов клиента (D#436): там лежат его файлы. Файлы в обеих папках - отказ.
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
    # Любая копия .conf.bak-* нового имени - чужая, даже с суффиксом, которого
    # у старого клиента нет: после переноса она легла бы рядом с его файлами.
    for dst in "$AWG_DIR/${new}.conf.bak-"* "$AWG_DIR/clients/${new}.conf.bak-"*; do
        [[ -e "$dst" || -L "$dst" ]] && busy+=("$dst")
    done
    # Файлы нового имени во второй папке тоже чужие: после переноса имя
    # оказалось бы в обеих папках.
    for d in "$AWG_DIR" "$AWG_DIR/clients"; do
        [[ "$d" == "$cdir" ]] && continue
        for s in .conf .png .vpnuri .vpnuri.png; do
            [[ -e "$d/${new}$s" || -L "$d/${new}$s" ]] && busy+=("$d/${new}$s")
        done
    done
    # Файл нового имени без клиента - остаток прежнего клиента или чужой файл.
    # Перезаписывать его молча нельзя: в нём может быть чужой ключ или срок.
    if (( ${#busy[@]} )); then
        exec {lock_fd}>&-
        _JSON_ERR="files of the new name already exist: ${busy[*]}"
        log_error "Клиента '$new' нет, но его файлы уже лежат на диске: ${busy[*]}. Уберите их или выберите другое имя. Ничего не изменено."
        return 1
    fi

    # Обрыв SSH или Ctrl+C посреди переноса оставил бы клиента наполовину под
    # новым именем: на время переноса сигналы игнорируются, после - прежние.
    traps=$(trap -p INT TERM HUP)
    trap '' INT TERM HUP
    for i in "${!srcs[@]}"; do
        if mv -T -- "${srcs[i]}" "${dsts[i]}"; then
            moved+=("$i")
        else
            rc=1
            log_error "Не удалось перенести ${srcs[i]} в ${dsts[i]}."
            break
        fi
    done
    if (( rc == 0 )); then
        # Новый awg0.conf отличается одной строкой; проверка до mv: пустой или
        # обрезанный результат (ENOSPC) не должен заменить рабочий конфиг.
        # Строки считает awk: он дописывает перевод строки, которого могло не
        # быть в конце файла, а wc -l такую последнюю строку не считает.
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
            log_error "Не удалось записать новое имя в $SERVER_CONF_FILE."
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
            log_error "Переименование не удалось, и не все файлы вернулись под имя '$old': ${stuck[*]}. В $SERVER_CONF_FILE клиент по-прежнему '$old': верните эти файлы вручную (mv)."
        else
            _JSON_ERR="rename failed, nothing changed"
            log_error "Переименование не удалось. Файлы возвращены, клиент '$old' не изменился."
        fi
        return 1
    fi

    log "Клиент '$old' переименован в '$new' (файлов перенесено: ${#srcs[@]}). Ключи, адрес и конфиг клиента прежние, применять конфигурацию не нужно."
    _warn_android_name_len "$new"
    local _jconf=null _jqr=null _juri=null _jexp=null _jexperr=null _jv=""
    [[ -f "$cdir/${new}.conf" ]] && _jconf="\"$(json_escape "$cdir/${new}.conf")\""
    [[ -f "$cdir/${new}.png" ]] && _jqr="\"$(json_escape "$cdir/${new}.png")\""
    [[ -f "$cdir/${new}.vpnuri" ]] && _juri="\"$(json_escape "$cdir/${new}.vpnuri")\""
    # Та же каноническая форма метки, что у list, expiry и крона. Метка есть, но
    # не читается - это expires_at_error, как у list, а не «бессрочный».
    if [[ -e "$edir/$new" || -L "$edir/$new" ]]; then
        if [[ -f "$edir/$new" ]] && _jv=$(cat "$edir/$new" 2>/dev/null) \
            && [[ "$_jv" =~ ^(0|[1-9][0-9]*)$ && ${#_jv} -le 15 ]]; then
            _jexp="$_jv"
        else
            _jexperr='"unreadable"'
            log_warn "Метка срока клиента '$new' перенесена, но не читается. Задайте срок заново через expiry $new set <срок> или снимите через expiry $new clear."
        fi
    fi
    json_out "{\"command\":\"rename\",\"ok\":true,\"old\":\"$(json_escape "$old")\",\"new\":\"$(json_escape "$new")\",\"conf\":$_jconf,\"qr\":$_jqr,\"vpnuri\":$_juri,\"expires_at\":$_jexp,\"expires_at_error\":$_jexperr}"
    return 0
}

usage() {
    # C1: явный help (rc=0) -> stdout + exit 0; ошибка использования (rc!=0,
    # дефолт) -> stderr + exit 1. Явные help-вызовы передают 0, error-вызовы
    # опускают аргумент (получают 1).
    local _rc="${1:-1}"
    if [[ "$_rc" -ne 0 && "${JSON_OUTPUT:-0}" -eq 1 ]]; then
        # --json + ошибка использования: текст справки боту не нужен, а exec >&2
        # ниже угнал бы stdout у аварийного JSON-guard-а (exec переезжает fd
        # всего процесса, guard стреляет ПОЗЖЕ, на EXIT). Причина уже в stderr.
        _JSON_ERR="${_JSON_ERR:-invalid usage (unknown option or command)}"
        exit "$_rc"
    fi
    [[ "$_rc" -ne 0 ]] && exec >&2
    echo ""
    echo "Скрипт управления AmneziaWG (v${SCRIPT_VERSION})"
    echo "=============================================="
    echo "Использование: $0 [ОПЦИИ] <КОМАНДА> [АРГУМЕНТЫ]"
    echo ""
    echo "Опции:"
    echo "  -h, --help            Показать эту справку"
    echo "  -v, --verbose         Расширенный вывод (для команды list)"
    echo "  --no-color            Отключить цветной вывод"
    echo "  --json                Машиночитаемый JSON-вывод (большинство команд; детали в ADVANCED.md)"
    echo "                        ENV AWG_STRICT_CONFIRM=1: не-TTY запуск без --yes отказывает (rc 1)"
    echo "  --expires=ВРЕМЯ       Срок действия при add (1h, 12h, 1d, 7d, 30d, 4w)"
    echo "  --conf-dir=ПУТЬ       Указать директорию AWG (умолч: $AWG_DIR)"
    echo "  --server-conf=ПУТЬ    Указать файл конфига сервера"
    echo "  --apply-mode=РЕЖИМ    syncconf (умолч.) или restart (обход kernel panic)"
    echo "  --psk                 (только для add) PresharedKey клиенту, даже если сервер"
    echo "                        поставлен с --no-psk (по умолчанию PSK и так есть у каждого нового)"
    echo "  --no-psk              (только для add) создать клиента без PresharedKey"
    echo "  --allowed-ips=СПИСОК  (только для add) индивидуальные AllowedIPs клиента - CIDR через"
    echo "                        запятую; без флага - глобальный режим маршрутизации сервера"
    echo "  --reset-routes        (только для regen) сбросить AllowedIPs клиентов на текущий"
    echo "                        глобальный режим маршрутизации (Issue #170)"
    echo "  --yes                 Не спрашивать подтверждение (эквивалент ENV AWG_YES=1)"
    echo "  --carrier=NAME        (только для diagnose) сравнить AWG-параметры с профилем оператора"
    echo "                        Доступные: beeline_msk yota_msk tele2_msk tele2_krasnoyarsk"
    echo "                                   tattelecom megafon_regions tmobile_us"
    echo "                        Exit code: 1 только при FAIL или неизвестном операторе (WARN -> 0)"
    echo ""
    echo "Команды:"
    echo "  add <имя> [имя2 ...]        Добавить клиента(ов). --expires применяется ко всем"
    echo "  remove <имя> [имя2 ...]     Удалить клиента(ов)"
    echo "  list [-v] [--json]    Показать список клиентов (--json: машиночитаемый, с client_ipv6)"
    echo "  stats [--json]        Статистика трафика по клиентам"
    echo "  regen [имя ...] [--reset-routes]  Перегенерировать файлы клиента(ов), можно несколько имён"
    echo "  port <номер>                Сменить UDP-порт сервера (UFW, init, перевыпуск всех клиентов); с текущим портом - поправить отставший init"
    echo "  exit-ip <IPv4|off>          Адрес, с которого трафик клиентов уходит в интернет (клиенты не меняются)"
    echo "  block-ru [on|off|update]    Закрыть клиентам выход на российские IPv4-адреса; без аргумента - состояние"
    echo "  modify <имя> <пар> <зн> Изменить параметр клиента"
    echo "  rename <старое> <новое>     Переименовать клиента: ключи, адрес и конфиг клиента прежние"
    echo "  expiry <имя> [set|extend <срок>|clear]  Срок клиента без смены ключей: показать, задать"
    echo "                        от текущего момента, продлить от текущего срока, снять"
    echo "  backup                Создать бэкап"
    echo "  restore [файл]        Восстановить из бэкапа"
    echo "  check | status        Проверить состояние сервера"
    echo "  diagnose [--carrier=N] Self-troubleshooting: kernel/sysctl/UFW + сравнение с оператором"
    echo "  show                  Показать статус \`awg show\`"
    echo "  qr <имя> [--vpn]      QR-код конфига клиента прямо в терминале (для AmneziaWG);"
    echo "                        с --vpn - QR ссылки vpn:// (для Amnezia VPN)"
    echo "  restart               Перезапустить сервис AmneziaWG"
    echo "  repair-module         Восстановить модуль ядра после kernel upgrade (alias: repair)"
    echo "                        (dkms autoinstall + modprobe + запуск awg-quick)"
    echo "  help                  Показать эту справку"
    echo ""
    exit "$_rc"
}

# ==============================================================================
# Основная логика
# ==============================================================================

if [[ -z "$COMMAND" ]]; then
    usage 1
fi
if [[ "$COMMAND" == "help" ]]; then
    usage "$HELP_EXIT_RC"
fi

check_dependencies || { _JSON_ERR="отсутствуют зависимости (диагностика в stderr)"; exit 1; }
cd "$AWG_DIR" || die "Ошибка перехода в $AWG_DIR"

# Ключ раскладки файлов клиентов (D#436) читается один раз для всех команд:
# иначе папку клиента без .conf команды, которые сами init не грузят (rename,
# qr), искали бы так, будто сервер без папки. Испорченное значение - отказ, как
# у установщика: подставить 0 значило бы молча класть файлы не туда, а restore
# ещё и переписал бы выбор на 0. check и diagnose его называют и работают дальше.
CLIENTS_SUBDIR=$(_init_clients_subdir "$CONFIG_FILE")
if [[ "$CLIENTS_SUBDIR" == bad ]]; then
    CLIENTS_SUBDIR=0
    _cs_msg="Строка CLIENTS_SUBDIR в $CONFIG_FILE не разобрана: непонятно, в какой папке файлы клиентов. Нужен вид export CLIENTS_SUBDIR=1 (папка $AWG_DIR/clients) или export CLIENTS_SUBDIR=0, без отступа и без пробелов. Исправьте строку и повторите."
    if [[ "$COMMAND" == check || "$COMMAND" == diagnose ]]; then
        log_warn "$_cs_msg"
    else
        die "$_cs_msg"
    fi
fi
log "Запуск команды '$COMMAND'..."
_cmd_rc=0
_br_refresh_helper || true

case $COMMAND in
    add)
        [[ ${#ARGS[@]} -eq 0 ]] && die "Не указано имя клиента."

        # Гарантируем, что модуль ядра amneziawg загружен и awg-quick@awg0 активен.
        # Без этого apply_config (awg syncconf) упадёт. См. также 'manage repair-module'.
        # AWG_SKIP_APPLY=1 (offline/batch edit без apply): пропускаем проверку модуля —
        # apply_config сам сделает no-op, и команда должна работать на dev-машине.
        if [[ "${AWG_SKIP_APPLY:-0}" != "1" ]]; then
            # rc=2 (модуль OK, сервис не поднялся) не блокирует add: конфиг
            # записывается, а apply_config сам явно сообщит о неприменении.
            ensure_amneziawg_kernel_module; _mod_rc=$?
            if [[ "$_mod_rc" -eq 1 ]]; then
                die "Модуль ядра amneziawg недоступен. Запустите 'manage repair-module' и повторите."
            elif [[ "$_mod_rc" -eq 2 ]]; then
                log_warn "Сервис awg-quick@awg0 не активен - конфиг будет записан, но применение может не сработать."
            fi
        fi

        # PresharedKey по умолчанию (D#371): CLIENT_PSK="auto" -> generate_client
        # сам сгенерирует PSK через `awg genpsk`, каждому клиенту batch-а свой.
        # Без PSK: --no-psk или NO_PSK=1 в init (установка с --no-psk); --psk
        # включает его поверх NO_PSK=1. Уже выданных клиентов это не касается.
        _add_psk=1
        if [[ "${CLI_ADD_NO_PSK:-0}" == "1" ]]; then
            _add_psk=0
        elif [[ "${CLI_ADD_PSK:-0}" != "1" ]]; then
            _saved_no_psk=$(NO_PSK=""; safe_load_config "$CONFIG_FILE" >/dev/null 2>&1; printf '%s' "${NO_PSK:-0}")
            [[ "$_saved_no_psk" == "1" ]] && _add_psk=0
        fi
        if (( _add_psk )); then
            export CLIENT_PSK="auto"
            log "PresharedKey будет сгенерирован для каждого нового клиента."
        else
            unset CLIENT_PSK
            log "Клиенты создаются без PresharedKey (--no-psk или NO_PSK=1 в $CONFIG_FILE)."
        fi

        # --expires валидируем ОДИН раз ДО создания первого клиента. Иначе при
        # неверном формате (--expires=bad) клиенты создавались permanent, а
        # set_client_expiry молча падал per-client - временный клиент незаметно
        # становился постоянным. Плохой формат теперь рушит команду до изменений.
        # Пустой --expires= (бот с пустой переменной) отвергаем по «флаг видели»,
        # как --allowed-ips= ниже: иначе он молча создавал бессрочного клиента
        # с ok:true - тот же «временный стал постоянным».
        if [[ "${CLI_ADD_EXPIRES_SEEN:-0}" == "1" && -z "$EXPIRES_DURATION" ]]; then
            die "Пустой --expires= - укажите срок (1h, 12h, 1d, 7d, 30d, 4w) или уберите флаг."
        fi
        if [[ -n "$EXPIRES_DURATION" ]]; then
            parse_duration "$EXPIRES_DURATION" >/dev/null \
                || die "Некорректный --expires='$EXPIRES_DURATION'. Используйте: 1h, 12h, 1d, 7d, 30d, 4w."
        fi

        # --allowed-ips (Issue #253): индивидуальные маршруты клиента при
        # создании - вместо обходного решения «add, затем modify».
        # Валидация и нормализация ОДИН раз ДО создания первого клиента - по
        # образцу --expires выше: невалидный список не должен создавать
        # клиентов с глобальным режимом "на половине batch-а".
        # Гейт по «флаг видели», а не по непустому значению: пустой
        # --allowed-ips= не должен молча откатываться к глобальному режиму -
        # это расширяет маршруты (бот с пустой переменной из-за ошибки выше
        # раздал бы более широкий доступ с ok:true). Пустое значение -
        # ошибка ввода, отвергаем явно.
        if [[ "${CLI_ADD_ALLOWED_IPS_SEEN:-0}" == "1" ]]; then
            # Новый хелпер библиотеки: на полуобновлённом сервере (свежий
            # manage рядом со старой awg_common.sh) его нет - отказ явно, как
            # modify делает при отсутствии awg_normalize_csv (появилась в
            # патче 5.27.1, MAJOR.MINOR-проверка её не ловит).
            command -v awg_validate_allowed_ips_list >/dev/null 2>&1 || {
                die "awg_common.sh устарела: нет awg_validate_allowed_ips_list. Обнови обе половины под одну версию."
            }
            [[ -n "$CLI_ADD_ALLOWED_IPS" ]] \
                || die "Пустой --allowed-ips= - укажите список CIDR (например: 10.0.0.0/8, 192.168.0.0/16) или уберите флаг."
            if ! awg_validate_allowed_ips_list "$CLI_ADD_ALLOWED_IPS"; then
                die "Некорректный --allowed-ips='$CLI_ADD_ALLOWED_IPS'. Ожидается список CIDR IPv4/IPv6 через запятую (например: 10.0.0.0/8, 192.168.0.0/16)."
            fi
            _aip_cli=$(awg_normalize_csv "$CLI_ADD_ALLOWED_IPS")
            [[ -n "$_aip_cli" ]] || die "Нормализация --allowed-ips дала пустое значение."
            CLI_ADD_ALLOWED_IPS="$_aip_cli"
            # Env-контракт generate_client/render_client_config (как CLIENT_PSK
            # у --psk). Применяется ко всем именам batch-а, как --expires.
            export CLIENT_ALLOWED_IPS="$CLI_ADD_ALLOWED_IPS"
            log "Индивидуальные AllowedIPs для новых клиентов (--allowed-ips): $CLI_ADD_ALLOWED_IPS"
        fi

        _added=0
        _jr=()
        for _cname in "${ARGS[@]}"; do
            validate_client_name "$_cname" || { _cmd_rc=1; _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"invalid_name\"}"); continue; }

            if grep -qxF "#_Name = ${_cname}" "$SERVER_CONF_FILE"; then
                # _cmd_rc=1 - паритет с remove ("Нет клиентов для удаления") и
                # regen ("не найден, пропуск"): no-op по этому имени должен быть
                # различим по exit-коду для автоматизации (Issue #175).
                log_warn "Клиент '$_cname' уже существует, пропуск."
                _cmd_rc=1
                _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"exists\"}")
                continue
            fi

            # В batch-режиме каждому клиенту — свой PSK: сбрасываем на "auto"
            # чтобы generate_client сгенерировал новый.
            if (( _add_psk )); then
                export CLIENT_PSK="auto"
            fi

            # Стейл-артефакты одноимённого клиента из прошлого (QR мог не
            # пересоздаться, если qrencode пропал): без зачистки проверка
            # [[ -f ]] ниже рапортовала бы чужой старый файл как свежий -
            # и в логе, и в JSON. Туда же метка срока: имени нет в awg0.conf,
            # значит метка чужая (прежний клиент, restore), и без зачистки
            # бессрочный клиент получил бы её срок, а cron удалил бы его в момент
            # старой метки. Для --expires метка ставится ниже, после generate_client.
            # Неудавшееся удаление метки - отказ по этому клиенту: иначе он
            # создался бы с чужим сроком, а ответ рапортовал бы бессрочного.
            # Файлы и метку снимаем под .awg_config.lock с повторной проверкой
            # имени: иначе параллельный add того же имени или restore мог успеть
            # создать клиента, и мы стёрли бы его свежие QR, vpn:// и срок.
            # Блокировку отпускаем до generate_client: он берёт её сам, а flock
            # не реентерабелен.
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
                    log_warn "Клиент '$_cname' уже существует, пропуск."
                    _cmd_rc=1
                    _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"exists\"}")
                    continue ;;
                lock)
                    log_error "Не удалось получить блокировку конфигурации - клиент '$_cname' не создан."
                    _cmd_rc=1
                    _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"error\"}")
                    continue ;;
                stuck)
                    log_error "Не удалось удалить старую метку срока $_stale_stamp - клиент '$_cname' не создан, иначе он получил бы чужой срок."
                    _cmd_rc=1
                    _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"error\"}")
                    continue ;;
            esac

            log "Добавление '$_cname'..."
            _warn_android_name_len "$_cname"
            if generate_client "$_cname"; then
                log "Клиент '$_cname' добавлен."
                # .png упоминаем только если QR реально создан (qrencode может
                # отсутствовать) - симметрично проверке .vpnuri ниже.
                if [[ -f "$(awg_client_dir "$_cname")/${_cname}.png" ]]; then
                    log "Файлы: $(awg_client_dir "$_cname")/${_cname}.conf, $(awg_client_dir "$_cname")/${_cname}.png"
                else
                    log "Файлы: $(awg_client_dir "$_cname")/${_cname}.conf"
                fi
                if [[ -f "$(awg_client_dir "$_cname")/${_cname}.vpnuri" ]]; then
                    log "vpn:// URI: $(awg_client_dir "$_cname")/${_cname}.vpnuri"
                fi
                if [[ -n "$EXPIRES_DURATION" ]]; then
                    # Метку ставим под блокировкой конфига и только если её ещё
                    # нет: клиент уже виден после generate_client, и expiry set
                    # мог успеть задать ему срок - такой срок не перетираем.
                    # Под той же блокировкой remove_client_expiry решает, снимать
                    # ли cron, так что записанная метка его не потеряет.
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
                        log_warn "Срок клиента '$_cname' задала другая команда, пока шло создание - оставляю его."
                    elif (( _exp_set_rc == 3 )); then
                        log_error "Клиент '$_cname' создан, но срок действия НЕ установлен: блокировка конфига не получена. Клиент постоянный - задайте срок через expiry $_cname set $EXPIRES_DURATION."
                        _cmd_rc=1
                    elif (( _exp_set_rc == 0 )); then
                        install_expiry_cron || { log_error "Клиент '$_cname' создан со сроком, но cron автоудаления НЕ установлен - истёкший клиент сам не удалится."; _cmd_rc=1; }
                    else
                        # Формат проверен выше, значит сбой записи expiry (FS/права).
                        # Клиент создан и рабочий, но БЕЗ авто-срока - сигналим явно,
                        # чтобы временный клиент не остался незаметно постоянным.
                        log_error "Клиент '$_cname' создан, но срок действия НЕ установлен (ошибка записи expiry). Клиент постоянный - задайте срок повторно или удалите."
                        _cmd_rc=1
                    fi
                fi
                ((_added++))
                # JSON-запись успеха: qr/vpnuri - пути, если файл реально
                # существует на момент ответа (generate_client рапортует успех
                # и при провале QR/URI); expires_at - epoch или null.
                _jqr="null"; _juri="null"; _jexp="null"
                [[ -f "$(awg_client_dir "$_cname")/${_cname}.png" ]] && _jqr="\"$(json_escape "$(awg_client_dir "$_cname")/${_cname}.png")\""
                [[ -f "$(awg_client_dir "$_cname")/${_cname}.vpnuri" ]] && _juri="\"$(json_escape "$(awg_client_dir "$_cname")/${_cname}.vpnuri")\""
                if [[ -n "$EXPIRES_DURATION" ]]; then
                    _jexp_val=$(get_client_expiry "$_cname" 2>/dev/null) || _jexp_val=""
                    # Та же каноническая форма, что в list_clients и в проверке
                    # истечения: иначе три места по-разному решали бы, что такое
                    # валидная метка, а неканоническое число ломает строгий разбор.
                    [[ "$_jexp_val" =~ ^(0|[1-9][0-9]*)$ && "${#_jexp_val}" -le 15 ]] && _jexp="$_jexp_val"
                fi
                # Применённый AllowedIPs (просьба мейнтейнера в Issue #253):
                # маршруты читаются из созданного .conf - источник правды.
                # Значение может отличаться от аргумента флага: полный туннель
                # IPv4 дополняется IPv6-маршрутом (iOS-правило). Боту это снимает
                # проверочный вызов после создания.
                _jaip="null"
                _jaip_val=$(sed -n '/^\[Peer\]/,$ s/^AllowedIPs[ \t]*=[ \t]*//p' "$(awg_client_dir "$_cname")/${_cname}.conf")
                if [[ -n "$_jaip_val" ]]; then
                    _jaip="\"$(json_escape "$_jaip_val")\""
                else
                    # Файл только что написали мы, так что пустой результат -
                    # отказ чтения, и при ok:true молчать о нём нельзя; причину
                    # (stderr sed) не глушим. Двусмысленность null разведена по
                    # образцу expires_at_error из этого же [Unreleased].
                    log_error "Не удалось прочитать применённый AllowedIPs клиента '$_cname' из $(awg_client_dir "$_cname")/${_cname}.conf - в JSON ушло allowed_ips:null."
                fi
                _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"created\",\"conf\":\"$(json_escape "$(awg_client_dir "$_cname")/${_cname}.conf")\",\"qr\":$_jqr,\"vpnuri\":$_juri,\"expires_at\":$_jexp,\"allowed_ips\":$_jaip}")
            else
                log_error "Ошибка добавления клиента '$_cname'."
                _cmd_rc=1
                _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"error\"}")
            fi
        done

        _japplied=false
        if [[ $_added -gt 0 ]]; then
            if [[ "${AWG_SKIP_APPLY:-0}" == "1" ]]; then
                # apply_config сам залогирует и вернёт 0
                apply_config
                log "Добавлено клиентов: $_added. Применение отложено (AWG_SKIP_APPLY=1)."
            elif apply_config; then
                _japplied=true
                log "Добавлено клиентов: $_added. Конфигурация применена."
            else
                log_error "Добавлено клиентов: $_added, но apply_config упал. Конфиг записан, но НЕ применён к live интерфейсу. Проверьте: systemctl status awg-quick@awg0"
                _cmd_rc=1
            fi
        fi
        if [[ "$JSON_OUTPUT" -eq 1 ]]; then
            _jrj=""
            [[ ${#_jr[@]} -gt 0 ]] && _jrj=$(IFS=,; printf '%s' "${_jr[*]}")
            _jok=false; [[ "$_cmd_rc" -eq 0 ]] && _jok=true
            json_out "{\"command\":\"add\",\"ok\":$_jok,\"added\":$_added,\"failed\":$(( ${#ARGS[@]} - _added )),\"applied\":$_japplied,\"results\":[$_jrj]}"
        fi
        # Hygiene: CLIENT_PSK не должен протекать в будущие операции
        unset CLIENT_PSK
        # Hygiene: то же для CLIENT_ALLOWED_IPS (Issue #253)
        unset CLIENT_ALLOWED_IPS
        ;;

    remove)
        [[ ${#ARGS[@]} -eq 0 ]] && die "Не указано имя клиента."

        # Валидация всех имён перед удалением
        _valid_names=()
        _jr=()
        for _rname in "${ARGS[@]}"; do
            validate_client_name "$_rname" || { _cmd_rc=1; _jr+=("{\"name\":\"$(json_escape "$_rname")\",\"status\":\"invalid_name\"}"); continue; }
            if ! grep -qxF "#_Name = ${_rname}" "$SERVER_CONF_FILE"; then
                # _cmd_rc=1 (v5.21.0): раньше частичный not-found давал rc 0 -
                # асимметрия с add (exists -> rc 1) и regen (not-found -> rc 1).
                # Спека 3.4: 'remove a ghost' = частичный успех = rc 1.
                log_warn "Клиент '$_rname' не найден, пропуск."
                _cmd_rc=1
                _jr+=("{\"name\":\"$(json_escape "$_rname")\",\"status\":\"not_found\"}")
                continue
            fi
            _valid_names+=("$_rname")
        done

        if [[ ${#_valid_names[@]} -eq 0 ]]; then
            log_error "Нет клиентов для удаления."
            _cmd_rc=1
        else
            # Подтверждение
            if [[ ${#_valid_names[@]} -eq 1 ]]; then
                if ! confirm_action "удалить" "клиента '${_valid_names[0]}'"; then exit 1; fi
            else
                if ! confirm_action "удалить" "${#_valid_names[@]} клиентов"; then exit 1; fi
            fi

            # Гарантируем загруженный модуль до любых мутаций (apply_config / awg syncconf).
            # AWG_SKIP_APPLY=1 (offline/batch edit без apply): пропускаем проверку модуля —
            # apply_config сам сделает no-op, и команда должна работать на dev-машине.
            if [[ "${AWG_SKIP_APPLY:-0}" != "1" ]]; then
                # rc=2 (модуль OK, сервис не поднялся) не блокирует remove -
                # симметрично add: apply_config сам явно сообщит о неприменении.
                ensure_amneziawg_kernel_module; _mod_rc=$?
                if [[ "$_mod_rc" -eq 1 ]]; then
                    die "Модуль ядра amneziawg недоступен. Запустите 'manage repair-module' и повторите."
                elif [[ "$_mod_rc" -eq 2 ]]; then
                    log_warn "Сервис awg-quick@awg0 не активен - конфиг будет записан, но применение может не сработать."
                fi
            fi

            _removed=0
            for _rname in "${_valid_names[@]}"; do
                log "Удаление '$_rname'..."
                if remove_peer_from_server "$_rname"; then
                    # Файлы и метку срока - под блокировкой и только если имени
                    # в конфиге по-прежнему нет: между снятием пира и зачисткой
                    # rename или add мог отдать это имя другому клиенту, и его
                    # файлы и срок стирать нельзя. Как у крона.
                    _rm_cl=0; _expiry_cleanup_if_absent "$_rname" || _rm_cl=$?
                    if (( _rm_cl == 2 )); then
                        log_warn "Имя '$_rname' уже занял другой клиент (rename или add во время удаления): его файлы и срок оставлены."
                    elif (( _rm_cl != 0 )); then
                        # Блокировку не дали: удалять вслепую нельзя, имя мог уже
                        # занять другой клиент. Файлы оставляем и называем, код 1.
                        log_error "Клиент '$_rname' снят с сервера, но его файлы не удалены: блокировка конфига не получена. Если клиента '$_rname' нет в list, удалите вручную: $(awg_client_dir "$_rname")/${_rname}.conf, .png, .vpnuri, .vpnuri.png, $KEYS_DIR/${_rname}.private, .public, ${EXPIRY_DIR:-$AWG_DIR/expiry}/${_rname}"
                        _cmd_rc=1
                    fi
                    log "Клиент '$_rname' удалён."
                    ((_removed++))
                    _jr+=("{\"name\":\"$(json_escape "$_rname")\",\"status\":\"removed\"}")
                else
                    log_error "Ошибка удаления '$_rname'."
                    _cmd_rc=1
                    _jr+=("{\"name\":\"$(json_escape "$_rname")\",\"status\":\"error\"}")
                fi
            done

            _japplied=false
            if [[ $_removed -gt 0 ]]; then
                if [[ "${AWG_SKIP_APPLY:-0}" == "1" ]]; then
                    apply_config
                    log "Удалено клиентов: $_removed. Применение отложено (AWG_SKIP_APPLY=1)."
                elif apply_config; then
                    _japplied=true
                    log "Удалено клиентов: $_removed. Конфигурация применена."
                else
                    log_error "Удалено клиентов: $_removed, но apply_config упал. Peer-ы убраны из конфига, но могут оставаться на live интерфейсе. Проверьте: systemctl status awg-quick@awg0"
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
        log "Перегенерация файлов конфигурации и QR..."
        # Правка AWG_* в awgsetup_cfg.init после установки на клиентов не влияет
        # (источник истины - awg0.conf). Раньше это проходило молча (#196).
        warn_awg_init_drift
        # --reset-routes (Issue #170): передаём флаг в regenerate_client через
        # ENV - обычный regen сохраняет индивидуальные AllowedIPs клиентов, с
        # флагом ставит всем глобальный режим из awgsetup_cfg.init.
        if [[ "${CLI_RESET_ROUTES:-0}" == "1" ]]; then
            export AWG_REGEN_RESET_ROUTES=1
            log "AllowedIPs всех перегенерируемых клиентов будут сброшены на глобальный режим (--reset-routes)."
        fi
        _jr=()
        _regen_count=0
        _regen_total=0
        if [[ ${#ARGS[@]} -eq 0 ]]; then
            # Без аргументов — все клиенты (сохраняет прежнее поведение).
            all_clients=$(grep '^#_Name = ' "$SERVER_CONF_FILE" | sed 's/^#_Name = //')
            if [[ -z "$all_clients" ]]; then
                # Пустой список - штатный no-op: rc 0, в JSON regenerated=0.
                log "Клиенты не найдены."
            else
                while IFS= read -r cname; do
                    cname="${cname## }"; cname="${cname%% }"
                    [[ -z "$cname" ]] && continue
                    _regen_total=$((_regen_total + 1))
                    log "Перегенерация '$cname'..."
                    if regenerate_client "$cname"; then
                        _regen_count=$((_regen_count + 1))
                        _jr+=("$(_regen_json_entry "$cname")")
                    else
                        log_warn "Ошибка перегенерации '$cname'"
                        _cmd_rc=1
                        _jr+=("{\"name\":\"$(json_escape "$cname")\",\"status\":\"error\"}")
                    fi
                done <<< "$all_clients"
                log "Перегенерация завершена."
            fi
        else
            # С аргументами — обрабатываем каждое имя отдельно (паритет с add/remove).
            # До v5.11.5 здесь читался только $CLIENT_NAME (=ARGS[0]), остальные имена
            # молча терялись (Issue #70).
            _regen_total=${#ARGS[@]}
            for _cname in "${ARGS[@]}"; do
                validate_client_name "$_cname" || { _cmd_rc=1; _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"invalid_name\"}"); continue; }
                if ! grep -qxF "#_Name = ${_cname}" "$SERVER_CONF_FILE"; then
                    log_warn "Клиент '$_cname' не найден, пропуск."
                    _cmd_rc=1
                    _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"not_found\"}")
                    continue
                fi
                log "Перегенерация '$_cname'..."
                if regenerate_client "$_cname"; then
                    _regen_count=$((_regen_count + 1))
                    _jr+=("$(_regen_json_entry "$_cname")")
                else
                    log_error "Ошибка перегенерации '$_cname'."
                    _cmd_rc=1
                    _jr+=("{\"name\":\"$(json_escape "$_cname")\",\"status\":\"error\"}")
                fi
            done
            if [[ $_regen_count -gt 0 ]]; then
                log "Перегенерация завершена. Обработано: $_regen_count из ${#ARGS[@]}."
            fi
        fi
        if [[ "$JSON_OUTPUT" -eq 1 ]]; then
            _jrj=""
            [[ ${#_jr[@]} -gt 0 ]] && _jrj=$(IFS=,; printf '%s' "${_jr[*]}")
            _jok=false; [[ "$_cmd_rc" -eq 0 ]] && _jok=true
            _jreset=false; [[ "${CLI_RESET_ROUTES:-0}" == "1" ]] && _jreset=true
            # regen не меняет серверное состояние (ключи и IP переиспользуются,
            # apply не требуется) - поля applied в конверте нет намеренно.
            json_out "{\"command\":\"regen\",\"ok\":$_jok,\"regenerated\":$_regen_count,\"failed\":$(( _regen_total - _regen_count )),\"reset_routes\":$_jreset,\"results\":[$_jrj]}"
        fi
        ;;

    modify)
        [[ -z "$CLIENT_NAME" ]] && die "Не указано имя клиента."
        validate_client_name "$CLIENT_NAME" || { _JSON_ERR="невалидное имя клиента"; exit 1; }
        if modify_client "$CLIENT_NAME" "$PARAM" "$VALUE"; then
            # modify правит ТОЛЬКО клиентский конфиг (DNS/Endpoint/AllowedIPs/PersistentKeepalive):
            # серверное состояние не меняется, apply не нужен - поля applied
            # в конверте нет намеренно (симметрия с regen).
            # qr/vpnuri - как у add: путь, если файл есть на момент ответа.
            # modify удаляет прежние копии до правки .conf, поэтому путь ведёт
            # на файл, собранный в этом запуске (если параллельно с тем же
            # клиентом ничего не делали), а null значит, что актуального файла нет.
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
        if restore_backup "$CLIENT_NAME"; then # CLIENT_NAME используется как [файл]
            _jclients=$(grep -c '^\[Peer\]' "$SERVER_CONF_FILE" 2>/dev/null) || _jclients=0
            _jkeys=false
            [[ -n "$(find "$KEYS_DIR" -maxdepth 1 -name '*.private' -print -quit 2>/dev/null)" ]] && _jkeys=true
            # clients = число [Peer] в ВОССТАНОВЛЕННОМ серверном конфиге
            # (спека 3.3: не файлов в clients/ - они могут расходиться).
            json_out "{\"command\":\"restore\",\"ok\":true,\"source\":\"$(json_escape "${_RESTORE_SOURCE:-}")\",\"applied\":true,\"rolled_back\":false,\"restored\":{\"server_conf\":true,\"clients\":$_jclients,\"keys\":$_jkeys}}"
        else
            _cmd_rc=1
            # Конверт и на провале: боту важно знать, был ли откат. error -
            # человекочитаемый текст, машинные решения по ok/rc.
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
            _JSON_ERR="qr принимает одно имя клиента"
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
        log "Перезапуск сервиса..."
        # Предупреждение ДО confirm_action: при --yes/AWG_YES=1 подтверждения не
        # будет, а отрезать себя от сервера можно и неинтерактивным запуском.
        awg_warn_interface_disruption
        if ! confirm_action "перезапустить" "сервис"; then exit 1; fi
        # Перед systemctl restart убеждаемся, что модуль ядра загружен (mode=module-only,
        # т.к. сам systemctl ниже стартует unit явно — повторный start от ensure избыточен).
        ensure_amneziawg_kernel_module module-only \
            || die "Модуль ядра amneziawg недоступен. Запустите 'manage repair-module' и повторите."
        if ! systemctl restart awg-quick@awg0; then
            _JSON_ERR="service restart failed"
            log_error "Ошибка перезапуска."
            _log_service_status
            exit 1
        else
            # Интерфейс пересоздан - снимок набора device-параметров обязан
            # догнать конфиг. Иначе apply_config сравнивал бы с устаревшим
            # набором и либо предупреждал впустую, либо ПРОПУСТИЛ бы будущее
            # снятие молча (если этим перезапуском параметр как раз добавили).
            awg_record_device_params
            log "Сервис перезапущен."
            _jactive=false
            systemctl is-active --quiet awg-quick@awg0 2>/dev/null && _jactive=true
            json_out "{\"command\":\"restart\",\"ok\":true,\"unit\":\"awg-quick@awg0\",\"active\":$_jactive}"
        fi
        ;;

    repair-module|repair)
        # Явная пользовательская команда: после kernel upgrade модуль может
        # требовать пересборки DKMS.
        log "Восстановление модуля ядра amneziawg (может занять до 5 минут — DKMS rebuild)..."
        # Путь PPA с новым помощником (v5.37.1+, трек K): сборка, загрузка и
        # донастройка через помощник, без ensure_amneziawg_kernel_module - тот
        # обошёл бы отказы помощника (dkms autoinstall без блокировки, apt).
        _kmod_helper_class
        _kh_path=legacy
        case "$_KH_CLASS" in
            current)
                if [[ "$(id -u)" -ne 0 ]]; then
                    _JSON_ERR="repair-module требует root: sudo bash $0 repair-module"; log_error "$_JSON_ERR"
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
                _JSON_ERR="помощник модуля не отвечает как ожидалось"
                log_error "Помощник $AWG_ENSURE_HELPER есть, но не исполняется или отвечает непонятно. Ничего не меняю. Обновите его: sudo bash install_amneziawg.sh --repair-module (допуск установщик проверит сам)."
                json_out "{\"command\":\"repair-module\",\"ok\":false,\"module_loaded\":null,\"service_active\":null,\"rc\":null,\"helper\":\"broken\",\"path\":\"refused\",\"repair_rc\":null,\"finish_rc\":null,\"status_complete\":null,\"packages\":null,\"source\":null,\"fix_disabled\":null,\"kernels_without_module\":null,\"unfinished_without_module\":null,\"kernels_unknown\":null,\"running_module_on_disk\":null,\"running_headers\":null,\"error\":\"$(json_escape "$_JSON_ERR")\"}"
                exit 1 ;;
            *)
                # Нет помощника или он заведомо старый: классифицируем сами.
                _kmod_legacy_class
                if [[ "$_KL" == query ]]; then
                    _JSON_ERR="не удалось опросить dpkg"
                    log_error "Не удалось опросить dpkg о пакетах модуля. Ничего не меняю, повторите позже."
                    json_out "{\"command\":\"repair-module\",\"ok\":false,\"module_loaded\":null,\"service_active\":null,\"rc\":null,\"helper\":\"$_KH_CLASS\",\"path\":\"refused\",\"repair_rc\":null,\"finish_rc\":null,\"status_complete\":null,\"packages\":null,\"source\":null,\"fix_disabled\":null,\"kernels_without_module\":null,\"unfinished_without_module\":null,\"kernels_unknown\":null,\"running_module_on_disk\":null,\"running_headers\":null,\"error\":\"$(json_escape "$_JSON_ERR")\"}"
                    exit 1
                fi
                if [[ "$_KL" == dkms ]]; then
                    log_warn "Помощник модуля устарел или отсутствует: исходник под ядро 7.0 он не правит. Обновите его: sudo bash install_amneziawg.sh --repair-module (если установщик допустит этот путь). Сейчас - прежний способ восстановления."
                fi ;;
        esac
        # Прежний путь v5.37.0: пребилт ARM, пиновый 2.0, пакета нет, старый
        # помощник. Блок ниже не перевыровнен намеренно (дифф по делу).
        if [[ "$_kh_path" == legacy ]]; then
        AWG_ALLOW_APT_IN_ENSURE=1 ensure_amneziawg_kernel_module full; _mod_rc=$?
        _jmod=true; _jsvc=false
        case "$_mod_rc" in
            0)
                _jsvc=true
                log "Модуль ядра amneziawg восстановлен, сервис awg-quick@awg0 активен."
                ;;
            2)
                # Раньше этот случай маскировался под успех: "сервис активен" +
                # exit 0 при лежащем сервисе (Issue #175).
                log_error "Модуль ядра в порядке, но сервис awg-quick@awg0 НЕ запустился."
                log_error "Диагностика: systemctl status awg-quick@awg0; journalctl -u awg-quick@awg0 -n 50"
                _cmd_rc=1
                ;;
            *)
                _jmod=false
                log_error "Не удалось восстановить модуль ядра. См. лог выше; при необходимости выполните ручное восстановление."
                _cmd_rc=1
                ;;
        esac
        if [[ "$JSON_OUTPUT" -eq 1 ]]; then
            _jok=false; [[ "$_cmd_rc" -eq 0 ]] && _jok=true
            # rc здесь = код ensure_amneziawg_kernel_module (0/1/2), не exit-код.
            # Факты помощника на этом пути не собирались - null, а не false.
            json_out "{\"command\":\"repair-module\",\"ok\":$_jok,\"module_loaded\":$_jmod,\"service_active\":$_jsvc,\"rc\":$_mod_rc,\"helper\":\"$_KH_CLASS\",\"path\":\"legacy\",\"repair_rc\":null,\"finish_rc\":null,\"status_complete\":null,\"packages\":null,\"source\":null,\"fix_disabled\":null,\"kernels_without_module\":null,\"unfinished_without_module\":null,\"kernels_unknown\":null,\"running_module_on_disk\":null,\"running_headers\":null}"
        fi
        fi
        ;;

    diagnose)
        diagnose_server || _cmd_rc=1
        ;;

    # Ветки help) здесь нет намеренно: все пути, выставляющие COMMAND="help"
    # (-h/--help, неизвестная опция, позиционный help), перехватываются ДО
    # диспетчера ранним `usage` (он завершает процесс через exit).

    *)
        log_error "Неизвестная команда: '$COMMAND'"
        _cmd_rc=1
        usage
        ;;
esac

log "Скрипт управления завершил работу."
exit $_cmd_rc
