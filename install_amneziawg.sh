#!/bin/bash

# Проверка минимальной версии Bash
if [[ "${BASH_VERSINFO[0]}" -lt 4 ]]; then
    echo "ОШИБКА: Требуется Bash >= 4.0 (текущая: ${BASH_VERSION})" >&2; exit 1
fi

# ==============================================================================
# Скрипт для установки и настройки AmneziaWG 3.x (3.1 по умолчанию; 2.0 по флагу, а также на ядрах старее 6.7 и на 32-битном ARM) на Ubuntu/Debian серверах
# Автор: @bivlked
# Версия: 6.8.0
# Дата: 2026-12-08
# Репозиторий: https://github.com/bivlked/amneziawg-installer
# ==============================================================================

# --- Безопасный режим и Константы ---
set -o pipefail
# awg show раскрашивает подписи, если в окружении WG_COLOR_MODE=always, даже при
# выводе в канал. Тогда фильтр секретов не узнаёт «header protection key» и
# пропускает ключ в диагностический отчёт, а проверка службы на шаге 7 не
# находит «interface: awg0» и ложно проваливается (на «jc:» ложно предупреждает).
# Цвет инструментам здесь не нужен, поэтому он выключен для всего скрипта.
export WG_COLOR_MODE=never
# В Debian su без дефиса, как и запуск из cron, оставляет PATH без каталогов sbin.
# Тогда dpkg отказывается ставить пакеты (не находит ldconfig и start-stop-daemon),
# а reboot, dkms, sysctl, ufw и modprobe, которые скрипт зовёт по имени, не
# находятся: установка вставала уже в шаге 1.
# Недостающие каталоги дописываются в конец, чтобы не перебить порядок,
# выбранный пользователем.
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
# Временный запрет повторов скачивания apt на время работы установщика
# (CVE-2026-109518, см. _apt_noretry_enable). 99zz - последним среди apt.conf.d.
APT_NORETRY_CONF="/etc/apt/apt.conf.d/99zz-amneziawg-installer-noretries"
_apt_noretry_set=0
LOG_FILE="$AWG_DIR/install_amneziawg.log"
KEYS_DIR="$AWG_DIR/keys"
SERVER_CONF_FILE="/etc/amnezia/amneziawg/awg0.conf"
# Сетевые устройства ядра: awg0, видимый здесь, добавляет след в _awg_install_state; его отсутствие ничего не доказывает.
SYS_NET_DIR="/sys/class/net"
# Регистрации и исходники DKMS (для --repair-module; тесты подменяют).
DKMS_STATE_DIR="/var/lib/dkms"
DKMS_SRC_PREFIX="/usr/src"
# Таблица процессов и каталог dpkg (для _awg_dpkg_busy; тесты подменяют).
AWG_PROC_DIR="/proc"
AWG_DPKG_DIR="/var/lib/dpkg"
AWG_BRANCH="${AWG_BRANCH:-v${SCRIPT_VERSION}}"
COMMON_SCRIPT_URL="https://raw.githubusercontent.com/bivlked/amneziawg-installer/${AWG_BRANCH}/awg_common.sh"
COMMON_SCRIPT_PATH="$AWG_DIR/awg_common.sh"
MANAGE_SCRIPT_URL="https://raw.githubusercontent.com/bivlked/amneziawg-installer/${AWG_BRANCH}/manage_amneziawg.sh"
MANAGE_SCRIPT_PATH="$AWG_DIR/manage_amneziawg.sh"
# Рабочая папка по умолчанию, указатель нестандартной (--conf-dir) и общая
# блокировка установщика (#268). _AWG_FS_ROOT пуст; тесты подставляют песочницу.
_AWG_DEFAULT_DIR="$AWG_DIR"
AWG_DIR_POINTER="${AWG_DIR_POINTER:-/etc/amneziawg-installer.dir}"
AWG_GLOBAL_LOCK="/run/amneziawg-installer.lock"
_AWG_FS_ROOT=""
_AWG_DIR_CUSTOM=0
CLI_CONF_DIR=""; CLI_CONF_DIR_SET=0

# SHA256 checksums скачиваемых скриптов. Обновляются при каждом релизе.
# Проверяются в step5_download_scripts() после curl.
# Если AWG_BRANCH переопределён (не v$SCRIPT_VERSION), проверка пропускается.
# Формат: sha256sum output (hex, 64 chars).
COMMON_SCRIPT_SHA256="92cbacdec0fe78dc960be4c47236566886de2fc102a8748e9687c967ec81fcbe"
MANAGE_SCRIPT_SHA256="ad0d49455d83e5a98fea1e13a1c99ee4ed145caf744f235641bebc66ab902fc1"

# Пин модуля для ядер старее 6.7 без готового пакета (H0, 31 jul 2026). Модуль
# из PPA там не используется (см. _kernel_supports_awg3): модуль собирается из
# этого тега вендора, а профиль на таком сервере 2.0. До 19 nov 2026 пином был
# тег 2.0 v1.0.20260725 (коммит ae0924c), в котором нет исправления
# amneziawg-linux-kernel-module#233; вендор исправил его только в 3.1, поэтому
# пин переехал на v3.1.20261113-02, тот же тег, что у готовых пакетов для ARM.
# Модуль 3.x работает с конфигом 2.0, и этот тег собирается на Debian 12 (6.1).
# AWG2_PIN_COMMIT сверяется после clone (integrity: надёжнее хрупкого
# tarball-SHA - тег можно переместить, immutable-коммит нельзя).
AWG2_PIN_TAG="v3.1.20261113-02"
AWG2_PIN_COMMIT="63ed35de3d3f135b17e8eae0b84949e7700303be"

# Флаги CLI
UNINSTALL=0; HELP=0; HELP_EXIT_RC=0; NO_REBOOT=0; DIAGNOSTIC=0; VERBOSE=0; NO_COLOR=0; AUTO_YES=0; NO_TWEAKS=0; NO_CPS=0; NO_PSK=0; NO_PREBUILT=0; CLIENT_IPV6_DIRECT=0; KEEP_PACKAGES=""; CLIENTS_SUBDIR=0
FORCE_REINSTALL=0
REPAIR_MODULE=0
IPOPTS_GUARD=0
_AWG_KMOD_T1=0
# Помощник модуля ядра; тесты подменяют путь.
AWG_ENSURE_HELPER=/usr/local/sbin/amneziawg-ensure-module
_APT_UPDATED=0
CLI_PORT=""; CLI_SUBNET=""; CLI_DISABLE_IPV6="default"; CLI_SSH_PORT=""; CLI_SSH_PORT_SET=0
CLI_ROUTING_MODE="default"; CLI_CUSTOM_ROUTES=""; CLI_ENDPOINT=""; CLI_NO_TWEAKS=0; CLI_NO_CPS=0; CLI_NO_PSK=0; CLI_EXIT_IP=""; CLI_EXIT_IP_SET=0; CLI_NO_PREBUILT=0; CLI_CLIENT_IPV6_DIRECT=0; CLI_KEEP_PACKAGES=0; CLI_CLIENTS_SUBDIR=0
CLI_ALLOW_IPV6_TUNNEL=0
CLI_I1=""; CLI_I1_SET=0
# Закреплённый I1 приходит только из init, не из окружения вызвавшей оболочки.
AWG_I1_PIN=""
CLI_ISOLATION="default"
CLI_SERVER_NAME=""
CLI_MOBILE=0
# Поколение протокола, запрошенное флагом. Пусто = не задано; тогда действует
# маркер существующей установки, а на новой - PROTOCOL_DEFAULT ниже.
CLI_PROTOCOL=""
# 🔴 Отдельный признак «флаг подан», потому что пустое значение и
# отсутствие флага - РАЗНЫЕ случаи. Проверка вида [[ -n "$CLI_PROTOCOL" ]]
# их не различает, и тогда --protocol= молча уезжает на дефолт вместо
# внятного отказа. Найдено сторонним ревью 9 sep 2026; мой собственный
# тест это пропустил, потому что подавал пробел, а не пустую строку.
CLI_PROTOCOL_SET=0
# Поколение НОВОЙ установки без флага. С v6.0.0 это 3.1; где установщик 3.1 не
# ставит, он сам ставит 2.0 и говорит об этом вслух (автооткат, см.
# _awg31_resolve_protocol и step3_check_module). Правило чтения маркера
# существующей установки - отдельное и остаётся прежним: нет маркера = 2.0.
PROTOCOL_DEFAULT="3.1"
# Учёт текущего процесса, НЕ читается из окружения и не пишется в init:
# состояние установки на шаге 0 (0/1/2, см. _awg_install_state) - вето на
# автооткат для существующей установки - и признак «гейт post пройден в этом
# процессе», без которого шаг 6 не выдаёт профили 3.1. AWG_AUTO_FALLBACK -
# автооткат незавершённой установки на шаге 0 (перегенерация с сохранёнными J
# и возврат к шагу 3).
AWG_INSTALL_STATE_AT_START=""
AWG31_POST_OK=0
AWG_AUTO_FALLBACK=0

# --- Автоочистка временных файлов ---
_install_temp_files=()
_install_cleaned=0
# Предупреждение из ловушки, которая может сработать РАНЬШЕ, чем определён
# журнал: на сигнале во время разбора аргументов log_warn ещё не существует, и
# вызов самого сообщения об ошибке падал бы с "command not found".
_probe_warn() {
    if type log_warn >/dev/null 2>&1; then
        log_warn "$1"
    else
        printf '%s\n' "$1" >&2
    fi
}
_install_cleanup() {
    # Идемпотентно: на INT/TERM зовётся из сигнального обработчика, затем ещё раз
    # на EXIT - второй вызов должен быть no-op.
    [[ "$_install_cleaned" -eq 1 ]] && return 0
    _install_cleaned=1
    local f _probe_rec="" _probe_if="" _probe_safe="" _probe_f="" _probe_rc=0 _probe_head_rc=0 _probe_keep=0
    for f in "${_install_temp_files[@]}"; do [[ -f "$f" ]] && rm -f "$f"; done
    # Остатки пробы модуля. Ловушка внутри самой пробы убирает за собой при
    # обычном выходе, но на сигнале подоболочка может не успеть, поэтому уборка
    # продублирована здесь, где выход гарантирован.
    # 🔴 Признак того, что проба была, - ФАЙЛ на диске, а не переменная. Проба
    # вызывается через $( ), и всё, что она присвоит, до сюда не доходит: флаг в
    # переменной делал эту уборку мёртвым кодом на каждом реальном запуске.
    # 🔴 Этот блок работает при КАЖДОМ завершении установщика, включая --help, и
    # под root - поэтому он не верит ни одному байту, который прочитал.
    # Путь предсказуем (/tmp плюс наш pid, а pid виден в /proc), каталог
    # доступен всем на запись. Отсюда три проверки подряд:
    #   - только обычный файл и не символическая ссылка: по этому пути можно
    #     подложить FIFO. ⚠️ Раньше тут стояло «чтение повисло бы навсегда» - с
    #     тех пор как чтение идёт под границей, это НЕПРАВДА, и оставлять её
    #     опасно: читатель решит, что снимать эту проверку нельзя из-за
    #     зависания, а на деле без неё чтение просто выстоит границу и вернёт
    #     пусто. Настоящая цена другая: реальный остаток тогда не будет удалён,
    #     потому что имени интерфейса мы не узнаем;
    #   - имя обязано быть ровно тем, что проба ЭТОГО запуска могла создать,
    #     иначе подложенная строка вроде eth0 сняла бы машину с сети;
    #   - удаление под timeout, потому что зависший netlink - ровно то
    #     состояние, из-за которого проба и отказывает.
    # Когда пробы не было, не выполняется ни одной внешней команды вовсе:
    # compgen - встроенная.
    if compgen -G "${TMPDIR:-/tmp}/awg31probe.$$.*" >/dev/null 2>&1; then
        _probe_rec="${TMPDIR:-/tmp}/awg31probe.$$.iface"
        if [[ -f "$_probe_rec" && ! -L "$_probe_rec" ]]; then
            # 🔴 Чтение ограничено ОТДЕЛЬНЫМ процессом, а не `read -t`. Проверка
            # «обычный файл» и открытие - разные операции, между ними файл можно
            # подменить на FIFO. Замерено: `read -t` до открытия не доходит и
            # виснет насмерть, а граница вокруг процесса срабатывает.
            # Цена этой формы названа честно: появляется зависимость от head.
            # Нет head или timeout - вывод пуст, уборка уходит в ветку «пусто или
            # не читается», запись остаётся и предупреждение звучит, но реальный
            # остаток не удаляется. Это хуже, чем зависший навсегда установщик.
            # 🔴 Граница по ВРЕМЕНИ не есть граница по РАЗМЕРУ, а комментарий
            # выше обещает, что блок не верит ни одному прочитанному байту.
            # `head -n 1` на файле без переводов строки тянет его ЦЕЛИКОМ:
            # замер - файл в 20 МБ уложился в пятисекундную границу и дал
            # переменную в двадцать миллионов символов, которая затем уходит в
            # предупреждение, то есть в журнал под /root и на консоль. Каталог
            # общедоступен, pid читается из /proc, а эта уборка идёт на КАЖДОМ
            # выходе установщика, включая `--help`, где пробы не было вовсе.
            # Законная запись - это `awgp<pid>x<n>` с переводом строки, то есть
            # меньше двадцати байт; шестьдесят четыре с запасом.
            _probe_if=$(timeout -k 1 5 head -c 64 "$_probe_rec" 2>/dev/null)
            _probe_head_rc=$?
            _probe_if="${_probe_if%%$'\n'*}"
            _probe_if="${_probe_if%$'\r'}"
            # Содержимое файла из общедоступного каталога не должно уметь рисовать
            # на консоли root: наружу идут только печатаемые символы.
            _probe_safe="${_probe_if//[^[:print:]]/?}"
            if [[ "$_probe_if" =~ ^awgp$$x[1-5]$ ]]; then
                if ! timeout -k 1 5 ip link del "$_probe_if" >/dev/null 2>&1; then
                    timeout -k 1 5 ip link show "$_probe_if" >/dev/null 2>&1
                    _probe_rc=$?
                    # 🔴 Молчим ТОЛЬКО при коде 1, то есть «такого устройства
                    # нет». На Ctrl-C подоболочка пробы успевает убрать интерфейс
                    # первой, и предупреждать тогда значит отправить человека
                    # искать то, чего нет. Но таймаут и пропавший бинарь - это
                    # «не знаю», а не «убрано»: интерфейс мог остаться, и молчать
                    # о нём нельзя.
                    if (( _probe_rc != 1 )); then
                        _probe_keep=1
                        _probe_warn "Остаток пробы модуля не удалось удалить: $_probe_safe (проверка устройства вернула $_probe_rc). Уберите вручную: ip link del $_probe_safe."
                    fi
                fi
            elif [[ -n "$_probe_if" && $_probe_head_rc -ne 0 ]]; then
                # 🔴 Чтение ОБОРВАЛОСЬ, но что-то уже успело прийти: `timeout`,
                # убивая `head`, не забирает назад уже напечатанное. Значит в
                # руках у нас ОБРЫВОК, а не содержимое записи, и говорить о нём
                # как о содержимом нельзя - именно это и делала прежняя редакция,
                # потому что смотрела на непустоту раньше, чем на код возврата.
                # Цена ошибки: человеку уверенно сообщали про чужое имя, не
                # упоминали, что чтение не состоялось, и оставляли настоящий
                # остаток без единого способа его найти.
                _probe_keep=1
                _probe_warn "Запись пробы модуля прочиталась не полностью (код $_probe_head_rc), начало: $_probe_safe. Судить по ней нельзя; остаток ищите так: ip link show type amneziawg | grep awgp$$. Сама запись оставлена в каталоге временных файлов."
            elif [[ -n "$_probe_if" ]]; then
                # 🔴 Молчать тут нельзя. «Запись есть, но я её не понял» - это не
                # то же самое, что «пробы не было», и разница видна только если
                # сказать вслух. Интерфейс не трогаем: имя не то, что проба этого
                # запуска могла создать.
                _probe_keep=1
                _probe_warn "Запись пробы модуля содержит имя, которого проба этого запуска создать не могла: $_probe_safe. Интерфейс не трогаю, сама запись оставлена в каталоге временных файлов."
            elif (( _probe_head_rc == 0 )); then
                # Пусто И прочиталось: запись успели завести, но не заполнить.
                # Штатный путь сюда один - смерть между созданием файла и
                # записью имени, а `ip link add` идёт ПОСЛЕ, значит интерфейса
                # скорее всего нет. ⚠️ Именно «скорее всего»: этот блок построен
                # на том, что содержимому каталога верить нельзя, и три строки
                # выше запись с именем eth0 считается подложенной. Значит и
                # пустая запись может быть подложенной или обрезанной уже после
                # создания интерфейса. Поэтому способ найти остаток даётся и
                # здесь - он стоит одной фразы и не врёт, если посылка неверна.
                _probe_keep=1
                _probe_warn "Запись пробы модуля пуста: имя записать не успели, интерфейс скорее всего создан не был. Если сомневаетесь, посмотрите: ip link show type amneziawg | grep awgp$$. Сама запись оставлена в каталоге временных файлов."
            else
                # 🔴 Прочитать НЕ УДАЛОСЬ - и это совсем другое дело. Сюда ведут
                # сработавшая граница (подложенный FIFO, зависшее монтирование)
                # и отсутствие head или timeout. Во всех трёх случаях интерфейс
                # скорее всего ЕСТЬ, а имени его мы не знаем. Прежняя редакция
                # объявляла такому человеку, что запись «пуста или не читается»,
                # и не давала ни имени, ни команды - при том что оба журнала
                # изменений обещают обратное. Назвать интерфейс нечем, но сказать
                # КАК ЕГО НАЙТИ можно, и это единственное действие, которое тут
                # вообще доступно.
                _probe_keep=1
                _probe_warn "Запись пробы модуля не читается (код $_probe_head_rc). Остаток мог остаться; найдите его так: ip link show type amneziawg | grep awgp$$. Сама запись оставлена в каталоге временных файлов."
            fi
        elif [[ -e "$_probe_rec" || -L "$_probe_rec" ]]; then
            _probe_keep=1
            _probe_warn "Запись пробы модуля не является обычным файлом, поэтому не читается и не удаляется. Посмотрите каталог временных файлов."
        fi
        # 🔴 Записи нет вовсе - и говорить тут не о чем. Прежде эта ветка
        # срабатывала и на отсутствие записи: человеку сообщали, что она «не
        # читается», а подметание следом удаляло единственный оставшийся файл,
        # потому что защита стояла на несуществующем пути. Тот же класс «сказал и
        # тут же уничтожил улику», в ветке, написанной чтобы его закрыть.
        # 🔴 Улику, о которой только что сказали, не уничтожаем вместе с
        # остальным: совет «посмотрите запись» обязан оставаться выполнимым.
        for _probe_f in "${TMPDIR:-/tmp}/awg31probe.$$."*; do
            [[ "$_probe_keep" -eq 1 && "$_probe_f" == "$_probe_rec" ]] && continue
            rm -f "$_probe_f" 2>/dev/null
        done
    fi
    # Очистка временных файлов из awg_common.sh (если уже подключён через source)
    type _awg_cleanup &>/dev/null && _awg_cleanup
    # Запрет повторов apt живёт только пока работает установщик.
    declare -F _apt_noretry_disable >/dev/null && _apt_noretry_disable
    # Сервис, остановленный шагом 6 для смены адреса выхода, не оставляем лежать.
    declare -F _awg_start_if_stopped_for_exit >/dev/null && _awg_start_if_stopped_for_exit
    return 0
}
# На INT/TERM раньше cleanup срабатывал, но скрипт НЕ завершался - выполнение
# продолжалось после прерванной команды (опасно посреди apt/dpkg/правки конфигов),
# и cleanup ещё раз шёл на EXIT. Теперь сигнал = cleanup + явный выход 130/143.
_install_on_signal() {
    _install_cleanup
    exit "$1"
}
trap _install_cleanup EXIT
trap '_install_on_signal 130' INT
trap '_install_on_signal 143' TERM

# --- Обработка аргументов ---
# Копия аргументов: --repair-module проверяет соседей после разбора.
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
        # Форма с пробелом принимается намеренно, хотя все прочие значимые
        # флаги здесь только с "=". Этот флаг человек набирает сразу после
        # отказа, по тому, что ему напечатали, а спецификация и документы
        # пишут путь отхода как "--protocol 2.0". Придирчивость к знаку
        # равенства в этот момент стоит дороже единообразия. Пропущенное
        # значение даёт пустую строку и падает на проверке ниже.
        # Следующий аргумент берётся значением ТОЛЬКО если он на значение
        # похож. Безусловный shift съедал бы соседний флаг: «--protocol
        # --yes» отдавал бы значение "--yes" и терял автоподтверждение.
        # 🔴 Значение сбрасывается ПЕРЕД разбором следующего аргумента.
        # Без сброса повторный флаг без значения («--protocol=2.0
        # --protocol --yes») молча сохранял бы прежнее значение, и
        # установка пошла бы дальше, хотя во второй раз значения не дали.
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
        *) echo "Неизвестный аргумент: $1" >&2; HELP=1; HELP_EXIT_RC=1 ;;
    esac
    shift
done

# --repair-module работает только сам по себе: другие флаги (кроме --verbose и
# --no-color) он не выполняет, и чтобы человек не думал, что они действуют,
# такое сочетание отклоняется. Проверка до любой диспетчеризации.
if [[ "$REPAIR_MODULE" -eq 1 ]]; then
    for _a in "${_AWG_ARGV[@]}"; do
        case "$_a" in
            --repair-module|--verbose|-v|--no-color|--conf-dir=*) ;;
            *) printf '%s\n' "--repair-module не сочетается с $_a: запустите его отдельно (допустимы только --verbose, --no-color и --conf-dir)." >&2
               exit 2 ;;
        esac
    done
    unset _a
fi
# --ipopts-guard тоже работает только сам по себе, по той же причине.
if [[ "$IPOPTS_GUARD" -eq 1 ]]; then
    for _a in "${_AWG_ARGV[@]}"; do
        case "$_a" in
            --ipopts-guard|--verbose|-v|--no-color|--conf-dir=*) ;;
            *) printf '%s\n' "--ipopts-guard не сочетается с $_a: запустите его отдельно (допустимы только --verbose, --no-color и --conf-dir)." >&2
               exit 2 ;;
        esac
    done
    unset _a
fi

# --- Рабочая папка: --conf-dir и указатель (issue #268) ---
# Папка по умолчанию /root/awg. Другую задаёт --conf-dir; её путь установщик
# записывает в указатель AWG_DIR_POINTER, и повторный запуск после
# перезагрузки, --uninstall, manage и awg_common.sh находят папку без флага.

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

# Установка в папке есть (настройки или шаг установки).
_awg_dir_has_install() {
    [[ -e "$1/awgsetup_cfg.init" || -e "$1/setup_state" ]]
}

# Папку начинал этот установщик: в ней установка или его метка.
_awg_dir_owned() {
    _awg_dir_has_install "$1" || [[ -e "$1/.awg-installer" ]]
}

# Годится ли новая папка для --conf-dir. 0 - да; 1 - нет, причина в stdout.
# Файловая система смотрится через префикс _AWG_FS_ROOT (пуст; тесты
# подставляют песочницу), владелец сверяется с EUID (на сервере это root).
_awg_dir_check_new() {
    local p="$1" q="" c real own mode last="" opts=""
    local -a parts=()
    if ! _awg_dir_syntax_ok "$p"; then
        printf 'нужен абсолютный путь из латинских букв, цифр и знаков . _ - /'
        return 1
    fi
    if [[ "${p#/}" != */* ]]; then
        printf 'папка верхнего уровня %s не годится, нужна вложенная, например /opt/awg' "$p"
        return 1
    fi
    case "$p/" in
        /proc/*|/sys/*|/dev/*|/run/*|/tmp/*|/var/tmp/*|/boot/*|/etc/amnezia/*)
            printf '%s - системная или временная папка' "$p"
            return 1 ;;
    esac
    IFS=/ read -ra parts <<< "${p#/}"
    for c in "${parts[@]}"; do
        q+="/$c"
        real="${_AWG_FS_ROOT}$q"
        if [[ -L "$real" ]]; then
            printf '%s - символическая ссылка, укажите настоящий путь' "$q"
            return 1
        fi
        [[ -e "$real" ]] || break
        if [[ ! -d "$real" ]]; then
            printf '%s - не папка' "$q"
            return 1
        fi
        last="$real"
        own=""; mode=""
        read -r own mode < <(stat -c '%u %a' -- "$real" 2>/dev/null) || true
        if [[ "$own" != "$EUID" ]]; then
            printf 'владелец %s не root' "$q"
            return 1
        fi
        if [[ ! "$mode" =~ ^[0-7]+$ ]] || (( 8#$mode & 8#022 )); then
            printf 'в %s могут писать группа или другие пользователи, и папку с ключами внутри можно подменить' "$q"
            return 1
        fi
    done
    if [[ -d "${_AWG_FS_ROOT}$p" && -n "$(ls -A "${_AWG_FS_ROOT}$p" 2>/dev/null)" ]] \
        && ! _awg_dir_owned "${_AWG_FS_ROOT}$p"; then
        printf 'в %s уже лежат чужие файлы, нужна пустая или новая папка' "$p"
        return 1
    fi
    if ! opts=$(findmnt -n -o OPTIONS -T "${last:-${_AWG_FS_ROOT}/}" 2>/dev/null); then
        printf 'не удалось узнать параметры раздела %s (findmnt), noexec не проверен' "$p"
        return 1
    fi
    if [[ ",$opts," == *,noexec,* ]]; then
        printf '%s на разделе с noexec, а systemd запускает оттуда помощник block-ru' "$p"
        return 1
    fi
    return 0
}

# Выбирает рабочую папку: --conf-dir, иначе указатель, иначе /root/awg.
# Ставит AWG_DIR и _AWG_DIR_CUSTOM (1 - не папка по умолчанию). Ошибка - код 1
# и сообщение в stderr; лог ещё не открыт, его папка пока не выбрана.
_awg_dir_resolve() {
    local ptr="" d why f="${AWG_DIR_POINTER:-/etc/amneziawg-installer.dir}"
    _AWG_DIR_CUSTOM=0
    if ! ptr=$(_awg_dir_read_pointer); then
        printf 'Файл %s, где записана рабочая папка установки, испорчен (%s). Исправьте его (одна строка с путём к папке) или удалите, если установки там нет.\n' "$f" "$ptr" >&2
        return 1
    fi
    if [[ "${CLI_CONF_DIR_SET:-0}" -eq 1 ]]; then
        d="${CLI_CONF_DIR-}"
        [[ "$d" == / ]] || d="${d%/}"
        if ! _awg_dir_syntax_ok "$d"; then
            printf -- '--conf-dir=%s: нужен абсолютный путь из латинских букв, цифр и знаков . _ - /, например --conf-dir=/opt/awg\n' "${CLI_CONF_DIR-}" >&2
            return 1
        fi
        if [[ -n "$ptr" && "$d" != "$ptr" ]]; then
            printf 'Установка на этом сервере уже в %s (записано в %s). Запускайте без --conf-dir.\n' "$ptr" "$f" >&2
            return 1
        fi
        if [[ -z "$ptr" && "$d" != "$_AWG_DEFAULT_DIR" ]]; then
            if _awg_dir_has_install "$_AWG_DEFAULT_DIR"; then
                printf 'На сервере уже есть установка в %s. В другую папку можно ставить только после её удаления (sudo bash %s --uninstall).\n' "$_AWG_DEFAULT_DIR" "$0" >&2
                return 1
            fi
            if [[ "${UNINSTALL:-0}" -eq 1 ]]; then
                if ! _awg_dir_owned "$d"; then
                    printf 'В %s нет установки AmneziaWG, удалять нечего.\n' "$d" >&2
                    return 1
                fi
            elif ! why=$(_awg_dir_check_new "$d"); then
                printf -- '--conf-dir=%s не подходит: %s.\n' "$d" "$why" >&2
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

# Пути внутри рабочей папки (тот же список, что в присваиваниях наверху).
_awg_dir_paths() {
    CONFIG_FILE="$AWG_DIR/awgsetup_cfg.init"
    STATE_FILE="$AWG_DIR/setup_state"
    BOOT_CRITICAL_SNAPSHOT_FILE="$AWG_DIR/boot-critical.pkgs"
    LOG_FILE="$AWG_DIR/install_amneziawg.log"
    KEYS_DIR="$AWG_DIR/keys"
    COMMON_SCRIPT_PATH="$AWG_DIR/awg_common.sh"
    MANAGE_SCRIPT_PATH="$AWG_DIR/manage_amneziawg.sh"
}

# Общая блокировка на весь запуск, для любой папки: две установки на одном
# сервере (в /root/awg и в нестандартную папку) не идут одновременно. Под ней
# повторная проверка указателя; для нестандартной папки ещё метка в папке,
# проверка /root/awg и запись указателя.
_awg_dir_claim() {
    local f="${AWG_DIR_POINTER:-/etc/amneziawg-installer.dir}" ptr="" tmp=""
    exec 8>"$AWG_GLOBAL_LOCK" || die "Не могу открыть $AWG_GLOBAL_LOCK"
    flock -n 8 || die "Другой экземпляр установщика уже работает (блокировка $AWG_GLOBAL_LOCK). Дождитесь его завершения."
    ptr=$(_awg_dir_read_pointer) || die "Файл $f испорчен ($ptr)."
    if [[ "${_AWG_DIR_CUSTOM:-0}" -ne 1 ]]; then
        [[ -z "$ptr" ]] || die "Установка на этом сервере уже в $ptr (записано в $f), вторая в $AWG_DIR не ставится."
        return 0
    fi
    : >> "$AWG_DIR/.awg-installer" || die "Не удалось записать метку $AWG_DIR/.awg-installer"
    if [[ -n "$ptr" ]]; then
        [[ "$ptr" == "$AWG_DIR" ]] || die "Установка на этом сервере уже в $ptr (записано в $f), вторая в $AWG_DIR не ставится."
        return 0
    fi
    if _awg_dir_has_install "$_AWG_DEFAULT_DIR"; then
        die "На сервере уже есть установка в $_AWG_DEFAULT_DIR, вторая в $AWG_DIR не ставится."
    fi
    tmp=$(mktemp "${f}.XXXXXX") || die "Не удалось создать временный файл рядом с $f"
    if ! { printf '%s\n' "$AWG_DIR" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$f"; }; then
        rm -f "$tmp"
        die "Не удалось записать $f: без него повторный запуск после перезагрузки и manage не найдут $AWG_DIR."
    fi
    log "Рабочая папка $AWG_DIR записана в $f."
}

# Удаление рабочей папки при --uninstall. Если внутри что-то смонтировано или
# список монтирований не получен, не удаляем ничего (rm -rf стёр бы
# смонтированное). Если сама папка - точка монтирования, очищаем её
# содержимое. Указатель снимаем, только когда папки нет или она пуста.
# После удаления log не зовём: log_msg создал бы папку лога заново.
_awg_dir_remove() {
    local f="${AWG_DIR_POINTER:-/etc/amneziawg-installer.dir}" inner="" gone=0 mt=""
    if ! mt=$(findmnt -rn -o TARGET 2>/dev/null); then
        log_error "Не удалось получить список точек монтирования (findmnt). Папку $AWG_DIR не удаляю: внутри может быть смонтированное. Проверьте findmnt и повторите: sudo bash $0 --uninstall"
        return 1
    fi
    inner=$(awk -v d="$AWG_DIR/" 'index($0, d) == 1' <<< "$mt")
    if [[ -n "$inner" ]]; then
        log_error "Внутри $AWG_DIR смонтировано: ${inner//$'\n'/, }. Папку не удаляю, чтобы не стереть смонтированное. Отмонтируйте и повторите: sudo bash $0 --uninstall"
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
        log_error "Папка $AWG_DIR удалена не полностью. Устраните причину и повторите: sudo bash $0 --uninstall (или удалите остаток сами: rm -rf $AWG_DIR)"
        return 1
    fi
    if [[ "${_AWG_DIR_CUSTOM:-0}" -eq 1 ]] && ! rm -f "$f"; then
        printf '%s\n' "Не удалось удалить $f: удалите его сами (rm -f $f)." >&2
        return 1
    fi
    return 0
}

# Рабочая папка (#268): --conf-dir, иначе указатель нестандартной установки,
# иначе /root/awg. До любой диспетчеризации: лог, состояние и настройки лежат в ней.
if [[ "$HELP" -ne 1 ]]; then
    _awg_dir_resolve || exit 1
    _awg_dir_paths
fi

# _awg_i1_cli_check <значение> : годится ли значение --i1 (issue #196).
# 0 - да; 1 - нет, причина в stdout.
# Пускаем только теги, которые разбирают ОБЕ реализации: <b 0xHEX>, <r N>,
# <rc N>, <rd N>, <t>. <c> понимает только модуль ядра, а amneziawg-go - движок
# Android, iOS, macOS и Windows - на нём падает с "failed to parse I1": такой
# I1 ушёл бы во все клиентские профили и не завёлся бы на телефоне. <d>, <ds>,
# <dz> наоборот отвергает модуль. Потолок 1000 у <r>, <rc>, <rd> взят из
# документации вендора. Теги идут вплотную, без пробелов: строгая форма проще
# проверки «как разберёт каждая реализация», а записать значение иначе незачем.
# Шаблоны лежат в переменных: в регулярке [[ =~ ]] запись \< означала бы
# границу слова, а не угловую скобку.
_awg_i1_cli_check() {
    local v="${1-}" rest tag n total=0
    local re_b='^<b 0x([0-9a-fA-F]*)>(.*)$'
    local re_r='^<(r|rc|rd) ([0-9]+)>(.*)$'
    local re_t='^<t>(.*)$'
    local re_bad='^<(c|d|ds|dz)[ >]'
    if [[ -z "$v" ]]; then
        printf 'пустое значение (убрать I1 совсем - это --no-cps)'
        return 1
    fi
    rest="$v"
    while [[ -n "$rest" ]]; do
        if [[ "$rest" =~ $re_b ]]; then
            n="${BASH_REMATCH[1]}"; rest="${BASH_REMATCH[2]}"
            if [[ -z "$n" ]] || (( ${#n} % 2 != 0 )); then
                printf 'в теге <b 0x%s> нужно чётное число hex-символов, не меньше двух' "$n"
                return 1
            fi
            total=$(( total + ${#n} / 2 ))
        elif [[ "$rest" =~ $re_r ]]; then
            tag="${BASH_REMATCH[1]}"; n="${BASH_REMATCH[2]}"; rest="${BASH_REMATCH[3]}"
            if ! [[ "$n" =~ ^[1-9][0-9]{0,3}$ ]] || (( n > 1000 )); then
                printf 'длина в теге <%s %s> должна быть от 1 до 1000 без ведущих нулей' "$tag" "$n"
                return 1
            fi
            total=$(( total + n ))
        elif [[ "$rest" =~ $re_t ]]; then
            rest="${BASH_REMATCH[1]}"
            total=$(( total + 4 ))
        elif [[ "$rest" =~ $re_bad ]]; then
            tag="${BASH_REMATCH[1]}"
            if [[ "$tag" == c ]]; then
                printf 'тег <c> понимает только модуль ядра: amneziawg-go (Android, iOS, macOS, Windows) на нём падает с "failed to parse I1", и профиль не заведётся на телефоне'
            else
                printf 'тег <%s> модуль ядра не принимает (Invalid argument)' "$tag"
            fi
            return 1
        else
            printf 'не разобрано, начиная с "%s": допустимы только теги <b 0xHEX>, <r N>, <rc N>, <rd N> и <t>, вплотную друг к другу' "$rest"
            return 1
        fi
    done
    # Тот же потолок, что у проверки CPS в manage diagnose: слишком большие I1-I5
    # подвешивают чтение интерфейса (upstream #228), а наш генератор даёт не
    # больше 128 байт, так что килобайт - уже явный перебор.
    if (( total > 1024 )); then
        printf 'пакет выходит %s байт, а больше 1024 нельзя: слишком большой I1 подвешивает чтение состояния интерфейса, на роутере это роняет устройство' "$total"
        return 1
    fi
    return 0
}

# --i1 проверяется сразу, до любой работы: ошибка в значении иначе всплыла бы
# только на шаге 6, после обновления системы и перезагрузок. С --help проверка
# не нужна: справка всё равно завершает запуск, и плохое значение её не заслоняет.
if [[ "$CLI_I1_SET" -eq 1 && "$HELP" -ne 1 ]]; then
    if [[ "$CLI_NO_CPS" -eq 1 ]]; then
        printf '%s\n' "--i1 и --no-cps противоречат друг другу: --i1 задаёт I1, а --no-cps его убирает. Оставьте один из флагов." >&2
        exit 2
    fi
    if ! _i1_why=$(_awg_i1_cli_check "$CLI_I1"); then
        printf '%s\n' "Невалидный --i1='$CLI_I1': ${_i1_why}." >&2
        exit 2
    fi
    unset _i1_why
fi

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
die()       { log_error "КРИТИЧЕСКАЯ ОШИБКА: $1"; log_error "Установка прервана. Лог: $LOG_FILE"; exit 1; }
# Действие, которое осталось сделать руками (D#224): такое предупреждение
# вызывается как `_AWG_TODO=1 log_warn "..."` и, кроме вывода, попадает в блок
# «Осталось сделать вручную» в конце установки. Список лежит в файле, потому
# что установка идёт в трёх процессах через две перезагрузки. Файл задаёт только
# основной ход установки (initialize_setup); --uninstall, --repair-module и
# --ipopts-guard его не трогают, а manage свою метку просто не читает.
# Для перевыпуска метка - `_AWG_TODO=${_AWG_HAS_CLIENTS:-0}`: он нужен, только если
# клиенты уже выданы, а при продолжении новой установки после перезагрузки файл
# настроек уже есть, клиентов же ещё нет.
_awg_todo_add() {
    [[ -n "${AWG_TODO_FILE:-}" ]] || return 0
    printf '%s\n' "$1" >> "$AWG_TODO_FILE" 2>/dev/null || true
}
# Печатает накопленный список одним блоком, без повторов (шаг 0 идёт в каждом
# процессе установки и повторяет свои предупреждения).
_awg_todo_report() {
    [[ -n "${AWG_TODO_FILE:-}" && -s "$AWG_TODO_FILE" ]] || return 0
    local n=0 line
    log_warn "ОСТАЛОСЬ СДЕЛАТЬ ВРУЧНУЮ (подробности - в предупреждениях выше и в $LOG_FILE):"
    while IFS= read -r line; do
        n=$((n + 1))
        log_warn "  $n. $line"
    done < <(awk 'NF && !seen[$0]++' "$AWG_TODO_FILE")
    log " "
}

# CVE-2026-109518 (apt, 4 nov 2026): атакующий на HTTP-пути между apt и
# зеркалом может поставить неподписанный пакет с правами root, но только когда
# apt ПОВТОРЯЕТ скачивание пакета (Acquire::Retries больше 0, по умолчанию 3).
# Исправленный apt уже вышел, а образы хостеров ещё долго несут старый, и
# пакеты качает именно он: cleanup_system, обновление шага 1, а при
# возобновлении после перезагрузки - шаги 2-7 (модуль, UFW, fail2ban). Поэтому
# на время КАЖДОГО запуска повторы выключены файлом в apt.conf.d, при выходе
# файл снимается (_install_cleanup). Цена - apt сам не повторит скачивание при
# сбое сети: обновление шага 1 повторяет установщик, обязательный пакет
# останавливает установку, и повторный запуск продолжает с того же шага. Если
# запуск убит (SIGKILL, пропало питание), файл остаётся до следующего запуска,
# который дойдёт до шагов, или до --uninstall и только запрещает повторы; запуск,
# остановленный защитой «уже установлен», о нём предупреждает.
# --soft (для --uninstall): если файл не записался - предупредить и вернуть 1
# вместо die, и не проверять apt-config: удаление пакетов ничего не скачивает,
# а оборвать удаление на полпути хуже, чем удалить без запрета.
_apt_noretry_enable() {
    local tmp="${APT_NORETRY_CONF}.tmp.$$" eff="" err="" rc=0 soft=0
    [[ "${1:-}" == "--soft" ]] && soft=1
    # Временный файл убитого запуска: apt ругался бы на него в каждой команде.
    # Второй экземпляр установщика сюда не доходит - его отсекает flock в
    # initialize_setup.
    rm -f "$APT_NORETRY_CONF".tmp.* 2>/dev/null || true
    # Флаг до mv: сигнал между mv и флагом иначе оставил бы файл навсегда.
    _apt_noretry_set=1
    if ! err=$( { printf '%s\n' \
            '// amneziawg-installer: временно, на время установки (CVE-2026-109518).' \
            '// Установщик удаляет этот файл при выходе.' \
            'Acquire::Retries "0";' > "$tmp" \
            && mv -f "$tmp" "$APT_NORETRY_CONF"; } 2>&1 ); then
        rm -f "$tmp" 2>/dev/null
        if [[ "$soft" -eq 1 ]]; then
            log_warn "Не удалось записать $APT_NORETRY_CONF (запрет повторов apt против CVE-2026-109518): ${err:-причина не сообщена}. Удаление продолжается без него."
            return 1
        fi
        die "Не удалось записать $APT_NORETRY_CONF (запрет повторов apt против CVE-2026-109518): ${err:-причина не сообщена}"
    fi
    [[ "$soft" -eq 1 ]] && return 0
    # Повторы может вернуть /etc/apt/apt.conf (apt читает его после apt.conf.d),
    # файл с именем после нашего или APT_CONFIG со своим каталогом настроек.
    # Сказать об этом, но не останавливаться.
    if command -v apt-config >/dev/null 2>&1; then
        # stderr отдельно: заметки apt (N: Ignoring file ...) не должны попасть в значение.
        eff=$(apt-config shell R Acquire::Retries 2>/dev/null) || rc=$?
        if [[ "$rc" -ne 0 ]]; then
            err=$(apt-config shell R Acquire::Retries 2>&1 >/dev/null | tail -n 3)
            log_warn "Не удалось прочитать настройку apt (apt-config, код $rc): ${err:-нет вывода}. Действует ли запрет повторов (CVE-2026-109518), неизвестно."
        elif [[ "$eff" != "R='0'" ]]; then
            log_warn "apt всё равно повторяет скачивание (Acquire::Retries: ${eff:-не задано}): другая настройка apt перекрывает $APT_NORETRY_CONF. Защита от CVE-2026-109518 не действует; уберите эту настройку или сначала обновите apt без повторов: apt-get -o Acquire::Retries=0 update && apt-get -o Acquire::Retries=0 install --only-upgrade apt"
        fi
    else
        log_warn "apt-config не найден: не проверить, что запрет повторов apt (CVE-2026-109518) действует."
    fi
}

_apt_noretry_disable() {
    [[ "$_apt_noretry_set" -eq 1 ]] || return 0
    rm -f "$APT_NORETRY_CONF" 2>/dev/null || true
    if [[ -e "$APT_NORETRY_CONF" ]]; then
        log_warn "Не удалось удалить $APT_NORETRY_CONF: apt останется без повторов скачивания. Удалите вручную: rm -f $APT_NORETRY_CONF"
        return 0
    fi
    _apt_noretry_set=0
}

# ==============================================================================
# apt-get update wrapper, игнорирующий 404 только на source packages (deb-src).
# INLINE: нужна в шагах 1-2 до скачивания awg_common.sh (Step 5).
# Некоторые зеркала (Hetzner, AWS) не раздают source, но дефолтный ubuntu.sources
# содержит 'Types: deb deb-src'. Source не нужен (DKMS + бинарные headers).
# Возвращает 0 если update прошёл ИЛИ если все ошибки — только на source-маркерах.
# Любая другая ошибка (GPG, сетевая на binary, silent crash/OOM/SIGKILL) → non-zero.
# ==============================================================================
apt_update_tolerant() {
    # --ppa-amnezia-tolerant: дополнительно игнорируем ошибки от PPA Amnezia.
    # Используется на step 2 — там apt_wait_for_ppa_package сам делает retry
    # для outage'а ppa.launchpadcontent.net (issue #68). Без этого флага мы
    # должны fall-fail на любых non-source ошибках, иначе скрипт продолжит
    # установку на stale apt-cache (PR #69 review finding).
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

    # Фильтруем строки ошибок. Игнорируем:
    #   1. Строки про source-пакеты (deb-src / /source/ / Sources)
    #   2. Generic 'Some index files failed to download' — симптом, не причина
    # Дополнительно исключаем заведомо информационные W:-строки, которые не
    # бывают ПРИЧИНОЙ rc!=0, но переживали фильтры и превращали tolerable-сбой
    # (например deb-src 404 при задвоенных sources) в ложный fatal:
    #   - "Target ... is configured multiple times" (дубль sources-записей)
    #   - "... stored in legacy trusted.gpg keyring" (старый формат ключей)
    non_src_errors=$(printf '%s\n' "$err_output" \
        | grep -E '^(E:|Err:|W:)' \
        | grep -vE '(deb-src|/source/|Sources([^[:alpha:]]|$))' \
        | grep -vE 'Some index files failed to download' \
        | grep -vE '^W: (Target .* is configured multiple times|.* stored in legacy trusted\.gpg)' || true)

    # Запоминаем pre-PPA filter состояние: нужно различать «были реальные APT-ошибки,
    # но все на PPA Amnezia» (tolerant OK) от «классифицируемых ошибок не было
    # вообще» (OOM / silent crash — НЕ tolerant даже если в выводе мелькает PPA URL).
    [[ -n "$non_src_errors" ]] && raw_had_non_src_errors=1

    # Опционально (step 2): убираем ошибки только на PPA Amnezia — они будут
    # повторно проверены через apt_wait_for_ppa_package по apt-cache (issue #68).
    if [[ $ppa_tolerant -eq 1 && -n "$non_src_errors" ]]; then
        non_src_errors=$(printf '%s\n' "$non_src_errors" \
            | grep -vE 'ppa\.launchpadcontent\.net.*amnezia' || true)
    fi

    if [[ -z "$non_src_errors" ]]; then
        # Граничный случай: rc != 0, но ни одной классифицируемой строки E:/Err:/W:
        # не найдено (SIGKILL от OOM, silent crash, неизвестный формат вывода apt).
        # Игнорировать можно ТОЛЬКО если в выводе есть явные source-маркеры,
        # либо ppa-tolerant + были реальные APT-строки и все они — на PPA Amnezia.
        if printf '%s\n' "$err_output" | grep -qE '(deb-src|/source/|Sources([^[:alpha:]]|$))'; then
            log_warn "apt update: source packages недоступны в зеркале (ожидаемо, игнорируется)"
            return 0
        fi
        if [[ $ppa_tolerant -eq 1 && $raw_had_non_src_errors -eq 1 ]] \
            && printf '%s\n' "$err_output" | grep -qE 'ppa\.launchpadcontent\.net.*amnezia'; then
            log_warn "apt update: ошибки только на PPA Amnezia (issue #68), продолжаем с retry."
            return 0
        fi
        log_error "apt update завершился с rc=$rc без классифицируемых APT-строк — возможен silent crash / OOM / SIGKILL"
        return "$rc"
    fi

    log_error "apt update завершился с non-source ошибками:"
    printf '%s\n' "$non_src_errors" | while IFS= read -r line; do
        log_error "  $line"
    done
    return "$rc"
}

# ==============================================================================
# apt_wait_for_ppa_package <package> [max_attempts] [initial_delay_seconds]
#   Ждёт, пока пакет станет видимым в apt-cache, с экспоненциальным
#   backoff между попытками. Нужно на шаге 2 после добавления PPA
#   Amnezia: ppa.launchpadcontent.net иногда коротко лежит (issue #68),
#   и без ретрая первая холодная установка валится, хотя через минуту
#   PPA уже доступен.
#
#   ВАЖНО: проверяется именно apt-cache show, а не rc от apt-get update.
#   apt-get update toлerantно возвращает 0 даже когда какой-то InRelease
#   не скачался — поэтому простого retry на rc недостаточно для outage
#   PPA. Видимость пакета в apt-cache — единственный надёжный сигнал,
#   что PPA реально проиндексировался.
#
#   С дефолтами (3 попытки × initial=30с) сценарий такой: попытка 1 →
#   sleep 30с → apt update + попытка 2 → sleep 60с → apt update +
#   попытка 3 (последняя). После третьего fail возвращаем 1.
#   Итого ожидание между попытками ≈1.5 минуты.
#
#   Cap на delay (1800с) защищает от арифметического переполнения, если
#   кто-то вызовет helper с очень большим max.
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
        log_warn "Пакет '${pkg}' не появился в apt-cache (попытка ${attempt}/${max}, PPA пока недоступен), повтор через ${delay}с..."
        sleep "$delay"
        apt_update_tolerant >/dev/null 2>&1 || true
        delay=$(( delay * 2 > 1800 ? 1800 : delay * 2 ))
    done
    return 1
}

# _ppa_dns_verdict : почему пакет из PPA не виден. Прежде чем винить Launchpad,
# проверяем, разрешает ли сервер имена: при сломанном DNS apt не достаёт ни одного
# источника, а не только PPA (I#299). Печатает "dns-all <зеркало>" (не разрешается
# ни имя PPA, ни основное зеркало), "dns-ppa <зеркало>" (не разрешается только имя
# PPA) или ничего: имена разрешаются либо вывод был бы ненадёжен (прокси apt,
# медленный DNS, сбой проверки), и остаётся версия о недоступности Launchpad.
_ppa_dns_verdict() {
    local mirror=archive.ubuntu.com dump
    [[ "${OS_ID:-ubuntu}" == debian ]] && mirror=deb.debian.org
    # Через прокси apt обходится без DNS самого сервера: вердикт про DNS тогда
    # ничего не объясняет. Значения DIRECT и false прокси не задают. Вывод
    # apt-config разбирается одним awk, а не конвейером grep: под pipefail
    # ранний выход grep -q мог бы перевернуть результат через SIGPIPE.
    [[ -n "${http_proxy:-}${https_proxy:-}${HTTP_PROXY:-}${HTTPS_PROXY:-}" ]] && return 0
    dump="$(apt-config dump 2>/dev/null)"
    awk '{ l = tolower($0) }
         l ~ /^acquire::https?::proxy(-?auto-?detect)?(::[^ ]+)? "/ && l !~ / "(direct|false)?";$/ { f = 1 }
         END { exit !f }' <<<"$dump" && return 0
    # Вердикт только при коде 2 (имя не найдено, в том числе когда DNS не
    # отвечает). 124 - DNS не ответил и за 60 с; прочие коды - сбой самой
    # проверки. В этих случаях остаётся прежняя версия. Оба имени спрашиваются
    # одновременно, поэтому проверка занимает не больше минуты. ahosts, а не
    # hosts: hosts спрашивает IPv6 и IPv4 по очереди и ждёт вдвое дольше. Имя
    # без точки на конце: с точкой не читается /etc/hosts, а apt его читает.
    # Замер ahosts на Ubuntu 24.04 (22 oct 2026), молчащие серверы в resolv.conf:
    # 1 - 10 с, 2 - 20 с, 3 - 28 с; строка search удваивает (3 + search - 56 с);
    # молчащий вышестоящий за systemd-resolved - 20 с; отказ в соединении - мс.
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
# Справка
# ==============================================================================

show_help() {
    cat << 'EOF'
Использование: sudo bash install_amneziawg.sh [ОПЦИИ]
Скрипт для установки и настройки AmneziaWG (по умолчанию поколение 3.1; 2.0 по флагу или автоматически, где установщик 3.1 не ставит) на Ubuntu (24.04 / 26.04) и Debian (12 / 13).

Опции:
  -h, --help            Показать эту справку и выйти
  --uninstall           Удалить AmneziaWG и все его конфигурации
  --diagnostic          Создать диагностический отчет и выйти
  --repair-module       Починить модуль ядра на уже установленном сервере (ядро
                        7.0.0-38 и новее, недонастроенные пакеты после apt);
                        сочетается только с --verbose, --no-color и --conf-dir
  --ipopts-guard        Защита от CVE-2026-98432 на уже установленном сервере:
                        правило, отбрасывающее TCP-пакеты с IP-опциями, и юнит,
                        который ставит его при загрузке. VPN не трогает;
                        сочетается только с --verbose, --no-color и --conf-dir
  -v, --verbose         Расширенный вывод для отладки (включая DEBUG)
  --no-color            Отключить цветной вывод в терминале
  --port=НОМЕР          Установить UDP порт (1-65535) неинтерактивно
  --ssh-port=ПОРТ       SSH-порт для правила UFW (по умолчанию определяется
                        автоматически; список через запятую). Используйте, если
                        SSH на нестандартном порту и автодетект недоступен
  --subnet=ПОДСЕТЬ      Подсеть туннеля, CIDR /16-/30 (напр. 10.9.0.0/16) неинтерактивно
  --allow-ipv6          Оставить IPv6 включенным неинтерактивно
  --disallow-ipv6       Отключить IPv6 неинтерактивно (кроме Debian с IPv6 в ifupdown)
  --allow-ipv6-tunnel   Включить dual-stack IPv6 внутри туннеля (ULA, opt-in)
  --route-all           Режим 'Весь трафик' (0.0.0.0/0) - выбирается по умолчанию
  --route-amnezia       Режим 'Amnezia' - публичный IPv4 в туннель, частные сети мимо
  --client-ipv6-direct  С --route-amnezia: IPv6 устройств идёт напрямую, мимо VPN
                        (IPv4 через туннель, локальная сеть доступна)
  --route-custom=СЕТИ   Режим 'Пользовательский': в туннель идут только указанные сети
  --isolation=on|off    Изоляция клиентов VPN друг от друга (по умолчанию on).
                        off: подсеть туннеля добавляется в AllowedIPs клиентов
  --endpoint=АДРЕС      Внешний endpoint сервера: FQDN, IPv4 или [IPv6] (для NAT)
  --exit-ip=IPv4        Второй адрес сервера, с которого трафик клиентов уходит в
                        интернет (подключаются они по-прежнему к --endpoint);
                        адрес должен быть на интерфейсе, off снимает
  --server-name=ИМЯ     Имя сервера в приложении Amnezia при импорте vpn://
                        (по умолчанию 'AWG Server'; без кавычек и управляющих символов)
  --clients-subdir      Файлы клиентов (.conf, .png, .vpnuri) в /root/awg/clients,
                        а не прямо в /root/awg. Только для новой установки
  --conf-dir=ПУТЬ       Рабочая папка вместо /root/awg (например /opt/awg): настройки,
                        ключи, клиенты, скрипты и логи. Только для новой установки.
                        Путь запоминается в /etc/amneziawg-installer.dir, поэтому
                        повторный запуск, --uninstall и manage находят папку сами
  --mobile              Мобильный сетап одним флагом: --preset=mobile + порт 443/udp
                        (мобильные операторы часто глушат нестандартные UDP-порты).
                        Явный --port=N выигрывает над портом 443
  --protocol=2.0|3.1    Поколение протокола для новой установки или для начатой,
                        но не дошедшей до шага 6 (по умолчанию 3.1). Без флага на
                        машине, где установщик 3.1 не ставит (ядро старее 6.7,
                        архитектура не x86_64 и не arm64, включая 32-битный ARM,
                        модуль ядра второй линии или непройденная проверка модуля), ставится 2.0 с
                        объяснением; если модуль не примет и набор 2.0, установка
                        останавливается.
                        Если инструменты awg старее модуля третьей линии, установка
                        останавливается и просит их обновить.
                        --protocol=2.0 нужен, если клиенты - роутеры на стоковой
                        прошивке, стабильный Hiddify или необновлённые приложения.
                        Явный --protocol=3.1 на неподходящей машине прерывает
                        установку и называет причину. На уже настроенном сервере
                        флаг с ДРУГИМ поколением прерывает установку: поколение
                        работающей установки меняется только переустановкой с
                        перевыпуском всех клиентских профилей.
                        Принимается и форма с пробелом: --protocol 2.0
  -y, --yes             Автоматическое подтверждение (перезагрузки, UFW и т.д.)
  --no-reboot           Не перезагружать сервер самому: сохранить шаг и выйти
                        с кодом 75 (обычно вместе с --yes). Перезагрузку делает
                        Ansible или Puppet, затем запускает установщик снова
                        с теми же параметрами
  -f, --force           Принудительная переустановка поверх уже работающего AmneziaWG
                        (по умолчанию запуск на сконфигурированном сервере прерывается;
                        ENV: AWG_FORCE_REINSTALL=1 эквивалентен флагу)
  --no-tweaks           Пропустить очистку системы, оптимизацию и hardening (UFW,
                        Fail2Ban); минимальный forwarding-sysctl применяется всегда
  --keep-packages       Не удалять системные пакеты (snapd и др.), но оставить
                        фаервол, Fail2Ban и оптимизацию. Снос snapd уносит
                        установленные снапы и их данные в /var/snap
  --preset=ТИП          Набор параметров обфускации: default, mobile
                        mobile: Jc=3, узкий Jmax — для мобильных операторов (Tele2, Yota, Megafon)
  --jc=N               Задать Jc вручную (0-122, поверх preset; 0 выключает junk-пакеты)
  --jmin=N             Задать Jmin вручную (0-1280, поверх preset)
  --jmax=N             Задать Jmax вручную (0-1280, поверх preset, должно быть >= Jmin)
  --no-cps              Отключить CPS (параметр I1) - нужно, если десктопный
                        AmneziaVPN на macOS виснет при подключении (issue #159)
  --i1='<b 0x...>'      Задать I1 (маскирующий пакет) своим значением. Теги:
                        <b 0xHEX>, <r N>, <rc N>, <rd N>, <t> (N от 1 до 1000,
                        весь пакет не больше 1024 байт).
                        Значение закрепляется: переустановка его сохраняет,
                        снимают --no-cps или явный --preset/--mobile/--jc/--jmin/--jmax
  --no-psk              Создавать клиентов без PresharedKey: и клиентов установщика,
                        и новых клиентов manage add (по умолчанию у каждого свой PSK;
                        для отдельного клиента PSK вернёт manage add --psk)
  --no-prebuilt        На ARM не ставить готовый пакет модуля из релиза
                        arm-packages, а собрать модуль через DKMS

Примеры:
  sudo bash install_amneziawg.sh                             # Интерактивная установка
  sudo bash install_amneziawg.sh --port=51820 --route-all    # Неинтерактивная
  sudo bash install_amneziawg.sh --yes                       # Полностью автоматическая
  sudo bash install_amneziawg.sh --preset=mobile --yes       # Оптимизация для мобильных сетей
  sudo bash install_amneziawg.sh --uninstall                 # Удаление
  sudo bash install_amneziawg.sh --diagnostic                # Диагностика

Репозиторий: https://github.com/bivlked/amneziawg-installer
EOF
    # Явный --help завершается с 0; неизвестный аргумент - с 1 (ложный успех в CI).
    exit "${HELP_EXIT_RC:-0}"
}

# ==============================================================================
# Утилиты и валидация
# ==============================================================================

update_state() {
    local next_step=$1
    mkdir -p "$(dirname "$STATE_FILE")"
    # Атомарная запись: tmp-файл + flock + mv. Защита от битого
    # состояния при crash/power-loss между write и close.
    (
        flock -x 200
        local tmp="${STATE_FILE}.tmp.$BASHPID"
        if printf '%s\n' "$next_step" > "$tmp" && mv -f "$tmp" "$STATE_FILE"; then
            exit 0
        fi
        rm -f "$tmp" 2>/dev/null
        exit 1
    ) 200>"${STATE_FILE}.lock" || die "Ошибка записи состояния"
    log "Состояние: следующий шаг - $next_step"
}

request_reboot() {
    local next_step=$1
    update_state "$next_step"

    # Перед reboot-gate 1→2 сохраняем boot_id. На входе step 2
    # сравниваем с текущим — если совпадает, reboot не произошёл
    # и DKMS соберёт модуль под старое ядро (которое после следующего
    # reboot будет уже обновлённым на шаге 1 и не подхватит модуль).
    if [[ "$next_step" == "2" ]] && [[ -r /proc/sys/kernel/random/boot_id ]]; then
        if cat /proc/sys/kernel/random/boot_id 2>/dev/null > "$AWG_DIR/.boot_id_before_step2"; then
            log_debug "boot_id captured before reboot"
        else
            rm -f "$AWG_DIR/.boot_id_before_step2" 2>/dev/null
            log_warn "Не удалось сохранить boot_id в $AWG_DIR/.boot_id_before_step2: на шаге 2 установщик не сможет проверить, что сервер перезагружен."
        fi
    fi

    echo "" >> "$LOG_FILE"
    log_warn "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    log_warn "!!! ТРЕБУЕТСЯ ПЕРЕЗАГРУЗКА СИСТЕМЫ                        !!!"
    log_warn "!!! После перезагрузки, запустите скрипт снова командой:   !!!"
    log_warn "!!! sudo bash $0 [с теми же параметрами, если были]       !!!"
    log_warn "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!"
    echo "" >> "$LOG_FILE"
    # --no-reboot (#427): перезагружает система автоматизации. Код 75 (EX_TEMPFAIL)
    # отличает «перезагрузите и запустите снова» от конца установки (0) и от ошибки
    # (любой другой код: 1, или 2 при неверных параметрах).
    if [[ "${NO_REBOOT:-0}" -eq 1 ]]; then
        log "Перезагрузка пропущена (--no-reboot). Перезагрузите сервер и запустите скрипт снова с теми же параметрами, установка продолжится с шага ${next_step}. Код выхода 75."
        exit 75
    fi
    local confirm="y"
    if [[ "$AUTO_YES" -eq 0 ]]; then
        read -rp "Перезагрузить сейчас? [y/N]: " confirm < /dev/tty
    else
        log "Автоматическое подтверждение перезагрузки (--yes)."
    fi
    if [[ "$confirm" =~ ^[[:space:]]*[Yy]([Ee][Ss])?[[:space:]]*$ ]]; then
        log "Инициирована перезагрузка..."
        sleep 5
        if ! reboot; then die "Команда reboot не удалась."; fi
        exit 1
    else
        log "Перезагрузка отменена. Перезагрузитесь вручную и запустите скрипт снова."
        exit 1
    fi
}

# Ранний детект контейнера (LXC/OpenVZ/Docker/WSL) - кейс с 4pda: на
# контейнерном VDS установка доходила до шага 3 и падала сырым 'modprobe:
# FATAL: Module amneziawg not found' без объяснения причины. AmneziaWG ставит
# модуль ядра через DKMS, а контейнеры разделяют ядро с хостом и не дают
# загружать свои модули - честнее остановиться сразу и объяснить.
# systemd-detect-virt есть на всех поддерживаемых Ubuntu/Debian; если его
# вдруг нет - проверку пропускаем (мягкая деградация, установку не блокируем).
check_container() {
    command -v systemd-detect-virt &>/dev/null || return 0
    local virt
    virt=$(systemd-detect-virt --container 2>/dev/null) || true
    [[ -z "$virt" || "$virt" == "none" ]] && return 0
    log_error "Обнаружен контейнер: ${virt}."
    log_error "AmneziaWG требует загрузки модуля ядра (DKMS), а контейнеры (LXC/OpenVZ/Docker/WSL) разделяют ядро с хостом и не позволяют загружать свои модули."
    die "Возьмите полноценный VPS (KVM/QEMU) или bare-metal. Вариант для контейнеров - userspace amneziawg-go: ADVANCED.md, раздел 'LXC / Docker через amneziawg-go'."
}

check_os_version() {
    log "Проверка ОС..."

    # Определение через /etc/os-release (универсально для Ubuntu и Debian)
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
        log_warn "Не удалось определить ОС (/etc/os-release и lsb_release не найдены)."
        return 0
    fi
    export OS_ID OS_VERSION OS_CODENAME

    # Поддерживаемые ОС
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
        log "ОС: ${OS_ID^} $OS_VERSION ($OS_CODENAME) — поддерживается"
    else
        log_warn "Обнаружена $OS_ID $OS_VERSION ($OS_CODENAME). Скрипт протестирован на Ubuntu 24.04/26.04 и Debian 12/13."
        log_warn "Для сервера берите выпуск с поддержкой: Ubuntu 24.04 LTS, 26.04 LTS или Debian 13."
        if [[ "$AUTO_YES" -eq 0 ]]; then
            read -rp "Продолжить? [y/N]: " confirm < /dev/tty
            if ! [[ "$confirm" =~ ^[[:space:]]*[Yy]([Ee][Ss])?[[:space:]]*$ ]]; then die "Отмена."; fi
        else
            log "Продолжаем на $OS_ID $OS_VERSION (--yes)."
        fi
    fi
}

check_kernel_version() {
    # Модуль AmneziaWG (любого поколения) собирается через DKMS против ядра хоста. На ядрах
    # старше 5.15 (Ubuntu < 22.04, напр. 5.4 на 20.04) сборка обычно падает уже
    # на шаге 2 - невнятным package-failure. Предупреждаем ЯВНО и рано, до
    # обновлений и перезагрузок (issue #163). Не die: на части старых ядер модуль
    # всё же собирается (HWE и подобное), поэтому WARN + подтверждение.
    local kver kmaj kmin
    kver=$(uname -r)
    if [[ "$kver" =~ ^([0-9]+)\.([0-9]+) ]]; then
        kmaj=${BASH_REMATCH[1]}; kmin=${BASH_REMATCH[2]}
    else
        log_warn "Не удалось разобрать версию ядра ('$kver') - пропускаю проверку минимальной версии."
        return 0
    fi
    if (( kmaj < 5 || (kmaj == 5 && kmin < 15) )); then
        log_warn "Ядро $kver старее 5.15 - для сборки модуля AmneziaWG это обычно слишком старо."
        log_warn "DKMS-сборка модуля на таком ядре чаще всего падает. Рекомендуется переустановить VPS на Ubuntu 24.04 LTS или Debian 13. Скрипт работает и на Ubuntu 26.04 и на Debian 12, но у Debian 12 обычная поддержка уже закончилась - для нового сервера его брать не стоит."
        if [[ "$AUTO_YES" -eq 0 ]]; then
            read -rp "Всё равно продолжить? [y/N]: " confirm < /dev/tty
            if ! [[ "$confirm" =~ ^[[:space:]]*[Yy]([Ee][Ss])?[[:space:]]*$ ]]; then die "Отмена: ядро $kver слишком старое для сборки модуля AmneziaWG."; fi
        else
            log "Продолжаем на ядре $kver (--yes)."
        fi
    else
        log "Ядро $kver (не старее 5.15, минимума для сборки модуля AmneziaWG)."
    fi
}

# shellcheck disable=SC2120  # зовётся и с аргументом (из awg31_environment_blocker), и без него (берёт uname -r); bats передаёт версии
_kernel_supports_awg3() {
    # Возвращает 0, если версия ядра >= 6.7 - там модуль берём из PPA как есть.
    # Возвращает 1, если ядро старее 6.7 - там профиль 2.0, а модуль собирается из
    # пинового тега (_install_pinned_awg2_module).
    # ⚠️ Имя историческое, читать его буквально НЕЛЬЗЯ. Порог 6.7 появился 30-31 jul
    # 2026: 3.0-код звал nla_put_uint, которой до mainline v6.7 не было, и на 6.1
    # (Debian 12) сборка падала с 'implicit declaration of nla_put_uint'. 31 jul
    # upstream это починил (v3.0.20260731-04), и модуль третьей линии на 6.1 теперь
    # СОБИРАЕТСЯ. Порог оставлен сознательно: профиль 3.x на старых ядрах обкатан
    # меньше всего, а модуль из PPA там менялся бы с каждой сборкой вендора, тогда
    # как пиновый тег (с v6.3.5 - тег 3.1 с исправлением #233, раньше - тег 2.0)
    # сверяется по immutable-коммиту. Снимать порог после проверки профиля 3.1 на
    # старых ядрах, а не потому, что сборка снова проходит.
    # Arg $1: kernel release (default uname -r). Неразбираемую версию считаем
    # "НЕ поддерживает" -> пиновый путь с профилем 2.0 (консервативный выбор не
    # ломает связь, лишь не даёт фич 3.1).
    # Чистая функция без внешних зависимостей (bats: извлекается sed-range + source).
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

# ── Гейт окружения для профиля AmneziaWG 3.1 ─────────────────────────────────
# Гейт ДВУХЭТАПНЫЙ, и это требование плана, а не усложнение: объяснить отказ
# надо ДО первой установки пакета, а достоверно узнать, что реально приехало на
# машину, можно только ПОСЛЕ неё.
#   pre  - шаг 0, до любых изменений системы: архитектура и ядро;
#   post - шаг 3, после установки модуля и инструментов: способность tools.
#
# 🔴 Обе стадии живут ЗДЕСЬ, а не в awg_common.sh, хотя спецификация относит
# функцию к библиотеке. Причина та же, по которой установщик несёт собственный
# safe_load_config(): awg_common.sh скачивается на шаге 5, а гейт обязан
# отвечать на шагах 0 и 3, когда его на сервере ещё нет.
#
# Код причины нужен затем, чтобы отказ говорил человеку, что именно у него не
# так: один текст «3.1 недоступен» отправил бы владельца Debian 12 и владельца
# ARM в один и тот же тупик, хотя выходы у них разные.

# _awg31_host_arch : архитектура пакетов, с откатом на uname -m.
_awg31_host_arch() {
    local a=""
    a=$(dpkg --print-architecture 2>/dev/null) || a=""
    [[ -z "$a" ]] && a=$(uname -m 2>/dev/null)
    printf '%s' "$a"
}

# awg31_tools_support : понимают ли УСТАНОВЛЕННЫЕ awg-инструменты параметры 3.1.
# Возврат 0 - понимают, 1 - не понимают, не найдены либо ответили неправдоподобно.
#
# 🔴 Проверяется СПОСОБНОСТЬ, а не версия, и это не педантизм. У пакета
# amneziawg-tools из PPA строка версии - 1.0.20210914 с суффиксом сборки: это
# наследие wireguard-tools, и поддержка 3.1 по ней не видна вообще. Замер
# 7 sep 2026: PPA собирает инструменты из коммита ee0f0a9, то есть из тега
# v3.1.20260812 («feat: add awg 3.1 params»), и при этом версия пакета остаётся
# 1.0.20210914-0~202608130144. Гейт по версии заблокировал бы окружение,
# которое на деле готово, а гейт по дате сборки - тем более.
# ⚠️ И версию нельзя добавлять как ЗАПАСНОЙ признак «ещё и если --version
# обещает 3.1»: обещание версии в usage не подтверждается, а ошибка такого рода
# уходит в опасную сторону - мы бы дали 3.1-профиль инструментам, которые его
# не разбирают.
#
# Проба: `awg set` с числом аргументов меньше трёх печатает ПОЛНЫЙ usage со
# списком поддерживаемых параметров и возвращает 1, не открывая устройство
# (src/set.c апстрима: ветка argc < 3 стоит ДО config_read_cmd; диспетчер в
# wg.c зовёт function(argc - 1, argv + 1), поэтому при `awg set` внутрь приходит
# argc = 1). Наличие в этом выводе `header-protection-key` и означает, что
# инструменты знают третью линию.
#
# 🔴 Статус обязан быть РОВНО 1, и «любой ненулевой» здесь не годится. Коды
# 124 (сработал timeout), 125 (упал сам timeout) и 137 (KILL) тоже ненулевые, и
# при проверке «rc != 0» обёртка, успевшая напечатать usage с ключом и затем
# зависшая, признавалась бы поддерживающей - то есть ровно тот случай, ради
# которого timeout и поставлен. Замерено сторонним ревью 7 sep 2026.
# ⚠️ Ошибиться безопаснее в сторону отказа: цена ложного «не поддерживает» -
# установка остаётся на 2.0, которая работает везде.
awg31_tools_support() {
    local usage="" rc=0
    command -v awg >/dev/null 2>&1 || return 1
    # 🔴 -k ОБЯЗАТЕЛЕН, а не украшение. Без него timeout шлёт TERM и ЖДЁТ:
    # обёртка, игнорирующая сигнал, не ограничена вообще ничем, и шаг 3
    # встаёт намертво без единого сообщения. Вердикт при этом остался бы
    # верным (124 не равно 1, значит tools_old), но неинтерактивная
    # установка зависла бы. Найдено ревью этого PR.
    # </dev/null по той же причине, по которой в проекте все read идут
    # с /dev/tty: проба не должна съесть остаток скрипта, скормленного
    # через конвейер.
    usage=$(timeout -k 1 5 awg set </dev/null 2>&1); rc=$?
    (( rc == 1 )) || return 1
    # 🔴 ОБА имени, а не одно. Проба шлёт одной командой и ключ защиты
    # заголовков, и диапазон паддинга. Сборка инструментов, знающая только
    # первое, прошла бы этот гейт и упёрлась бы в пробу, а та говорит про права
    # и netlink - тогда как лечится всё обновлением инструментов, и для этого
    # уже есть свой код tools_old с верным советом. Замер 19 sep 2026: справка
    # настоящих инструментов 3.1 (ee0f0a9, тег v3.1.20260812) печатает оба
    # имени рядом, так что исправную сборку проверка не отсекает.
    [[ "$usage" == *header-protection-key* && "$usage" == *content-padding-addition* ]]
}

# awg31_module_support : понимает ли ЗАГРУЖЕННЫЙ модуль параметры третьей линии.
# Возврат 0 - понимает; 1 - вторая линия; 2 - проверить не удалось.
#
# 🔴 Линию НЕЛЬЗЯ выводить из строки версии модуля: замер 30 aug 2026 дал одну и
# ту же строку 3.1.20260812 у двух разных сборок. Поэтому проверяется
# СПОСОБНОСТЬ, как у инструментов: на временном интерфейсе задаётся ключ защиты
# заголовков и паддинг, затем читается обратно. Совпало - модуль третьей линии.
#
# 🔴 Ключ и паддинг задаются ОДНОЙ командой вместе с S1..S4: при заданном ключе
# модуль требует S1..S4 не меньше 12, а у свежего интерфейса они нулевые, и
# проба с одним лишь ключом отказала бы на исправном модуле третьей линии.
#
# 🔴 Отказ `awg set` сам по себе не приговор: он одинаково выглядит при модуле
# второй линии и при проблеме окружения (права, netlink, пространство имён).
# Поэтому после отказа идут ДВА контрольных шага, каждый убирает по одной вещи.
# Шаг 1 - те же размеры паддинга без параметров третьей линии: не прошёл, значит
# дело не в них и судить о модуле нельзя. Шаг 2 - то же плюс один ключ защиты
# заголовков: НАСТОЯЩИЙ отказ (код 1) здесь, И ПРИ ЖИВОМ ИНТЕРФЕЙСЕ, и есть
# вторая линия - проверка устройства тут не украшение, единицу даёт и пропавший
# интерфейс. Если ключ
# приняли, отказ был из-за паддинга, и линию по нему назвать нельзя; любой
# другой код (таймаут, пропавший бинарь) вердиктом тоже не считается.
#
# Ключ одноразовый и живёт только внутри пробы; в argv он не идёт (модулю
# передаётся путь к файлу), файл создаётся под umask 077 и удаляется при любом
# штатном завершении, включая сигнал.
awg31_module_support() {
    local verdict=""
    verdict=$(_awg31_module_probe)
    case "$verdict" in
        ok)    return 0 ;;
        line2) return 1 ;;
        *)     return 2 ;;
    esac
}

# awg20_candidate_support : применяется ли текущий набор 2.0 (AWG_Jc..AWG_I1)
# к временному интерфейсу и читается ли обратно без расхождений. 0 - да; 2 - не
# проверялся вовсе: не убран временный интерфейс прошлой пробы этого запуска
# (модуль тут ни при чём); 1 - модуль не принял набор или вернул другое.
awg20_candidate_support() {
    local verdict=""
    verdict=$(_awg31_module_probe candidate20)
    case "$verdict" in
        ok)    return 0 ;;
        stale) return 2 ;;
        *)     return 1 ;;
    esac
}

# _awg20_candidate_stale_die : отказ, когда набор 2.0 не проверялся из-за
# неубранного интерфейса прошлой пробы. Повторный запуск - новый процесс со
# своей записью, поэтому совет простой.
_awg20_candidate_stale_die() {
    # 🔴 Запись лежит в общем /tmp под предсказуемым именем и может быть
    # подложена - читается так же, как в уборке: с ограничением времени (FIFO
    # иначе повесил бы установщик), первая строка, и наружу идёт только имя по
    # маске нашей пробы. Подложенное «eth0» в совете «ip link del» сняло бы
    # машину с сети. Найдено ревью.
    local _left=""
    _left=$(timeout -k 1 5 head -c 64 "${TMPDIR:-/tmp}/awg31probe.$$.iface" 2>/dev/null)
    _left="${_left%%$'\n'*}"
    [[ "$_left" =~ ^awgp$$x[1-5]$ ]] || _left=""
    die "Набор параметров 2.0 не проверялся (вердикта о нём нет): не убран временный интерфейс прошлой проверки этого запуска (${_left:-awgp$$x*}), и установщик не стал пробовать поверх. Удаление могло не пройти из-за зависшего netlink или модуля: посмотрите dmesg и ip link show type amneziawg. Уборка на выходе попробует снять интерфейс ещё раз; если он останется, уберите его сами: timeout 5 ip link del <имя>. Затем запустите установщик снова."
}

# _awg31_module_probe : печатает ok | line2 | failed | stale (stale - осталась
# запись прошлой пробы этого процесса, проба не начата). Тело идёт в подоболочке
# (круглые скобки вместо фигурных) намеренно: так ловушка уборки не трогает
# ловушки вызывающего, а интерфейс и файл ключа убираются при любом выходе,
# включая сигнал. Вывод showconf в журнал не идёт: в нём открытым текстом лежит
# ключ защиты заголовков. Приватного ключа там нет - проба его не задаёт, а
# свежий интерфейс amneziawg его не несёт (замер 19 sep 2026 на стенде).
#
# Режим candidate20 (аргумент $1): вместо параметров третьей линии на том же
# временном интерфейсе применяется ТЕКУЩИЙ набор 2.0 из переменных AWG_Jc ..
# AWG_I1 целиком и читается обратно; печатает ok | failed | stale. Им шаг 3 проверяет
# кандидата перед автооткатом на 2.0 (контрольные шаги режима 3.1 подают
# только S1-S4 и ключ и про H-диапазоны, J и I1 ничего не доказывают). Ключ
# защиты заголовков в этом режиме не создаётся и не проверяется.
_awg31_module_probe() (
    case $- in *x*) set +x ;; esac
    umask 077
    local mode="${1:-line31}"
    # 🔴 Проба может отказать по многу разных причин, и до этой правки человек
    # не узнавал ни одной. Числа тут НЕТ намеренно: оно уже дважды разошлось с
    # кодом, причём второй раз его подняли до значения ПРЕДЫДУЩЕГО коммита -
    # ровно того, который добавил очередную причину. Сосчитать их можно одной
    # командой (`grep -c '_probe_say "'` по телу функции), а записанное число
    # гниёт молча. Важно не количество, а инвариант: молчаливых отказов нет ни
    # на одном пути, который проба выбирает САМА - обработчик сигнала ниже молчит
    # намеренно, и это единственное исключение.
    # Почему раньше не узнавал: вердикт уходит в stdout, а всё остальное
    # выбрасывалось. stdout занят, но stderr свободен и не перехватывается.
    # Ключ сюда не попадает: модулю передаётся ПУТЬ к файлу, а вывод showconf в
    # диагностику не идёт вовсе. Через log_debug, когда он есть, чтобы уважать
    # --verbose и общий формат журнала.
    _probe_say() {
        if type log_debug >/dev/null 2>&1; then
            # >&2: в manage log_debug пишет в stdout, а stdout пробы - вердикт
            log_debug "проба модуля: $1" >&2
        else
            printf 'проба модуля: %s\n' "$1" >&2
        fi
    }
    case "$mode" in line31|candidate20) : ;; *) _probe_say "неизвестный режим пробы '$mode'"; printf 'failed'; exit 0 ;; esac
    local ifn="" kf="" rec="" key="" out="" line="" ctl="" rc=0 arc=0 i=0 made=0 cleaned=0
    local klines=() kraw="" kbytes="" krc=0
    local seen=0 hpk=0 cpa=0 hpk_name=0 cpa_name=0
    command -v ip >/dev/null 2>&1  || { _probe_say "команда ip не найдена"; printf 'failed'; exit 0; }
    command -v awg >/dev/null 2>&1 || { _probe_say "команда awg не найдена"; printf 'failed'; exit 0; }

    kf=$(mktemp "${TMPDIR:-/tmp}/awg31probe.$$.XXXXXX" 2>/dev/null) || { _probe_say "не удалось создать временный файл в ${TMPDIR:-/tmp}"; printf 'failed'; exit 0; }
    # 🔴 Имя созданного интерфейса уезжает в ФАЙЛ, а не в переменную. Уборка
    # установщика живёт в родительской оболочке, а проба вызывается через $( ),
    # и всё присвоенное внутри теряется вместе с подоболочкой. Файл переживает
    # и подоболочку, и SIGKILL самой пробы - поэтому он же служит признаком
    # «проба была». ⚠️ Если SIGKILL получит весь установщик, запись и интерфейс
    # останутся до перезагрузки: следующий запуск ищет только записи своего $$.
    rec="${TMPDIR:-/tmp}/awg31probe.$$.iface"
    # 🔴 Запись прошлой пробы ЭТОГО процесса на месте - значит, её интерфейс не
    # убран (удаление не прошло), и уборка установщика ищет его по этой записи.
    # С автооткатом проба зовётся дважды за процесс (line31, затем candidate20),
    # и вторая затёрла бы запись первой: интерфейс остался бы без следа.
    # Только обычный файл: всё прочее на этом пути (каталог, ссылка) ловит отказ записи ниже.
    if [[ -f "$rec" && ! -L "$rec" ]]; then
        rm -f "$kf" 2>/dev/null
        _probe_say "осталась запись прошлой пробы этого запуска ($rec): её интерфейс не убран, новую пробу не начинаю"; printf 'stale'; exit 0
    fi
    # Уборка обязана пережить и обычный выход, и сигнал: без интерфейса на
    # машине не должно остаться следа пробы.
    _probe_cleanup() {
        # Идемпотентно по образцу _install_cleanup: на сигнале уборка идёт из
        # обработчика, а затем ещё раз на EXIT, и второй вызов обязан быть
        # пустым. Иначе на Ctrl-C уходит ещё один `ip link del` по уже удалённому
        # интерфейсу - до пяти лишних секунд молчания ровно в том состоянии
        # зависшего netlink, от которого проба и защищает.
        [[ "$cleaned" -eq 1 ]] && return 0
        cleaned=1
        rm -f "$kf" 2>/dev/null
        if [[ "$made" -eq 1 ]]; then
            # Запись снимается ТОЛЬКО после успешного удаления. Не вышло - она
            # остаётся, и уборка установщика доберёт интерфейс и скажет об этом
            # вслух. Отсюда сказать нельзя: stdout занят вердиктом.
            if timeout -k 1 5 ip link del "$ifn" >/dev/null 2>&1; then
                rm -f "$rec" 2>/dev/null
            fi
        fi
    }
    # 🔴 На сигнале нужен ЯВНЫЙ выход, а не только уборка. Без него тело пробы
    # продолжает выполняться после прерванной команды - шлёт awg set и showconf
    # по интерфейсу, который ловушка только что удалила, - и уборка идёт второй
    # раз уже на EXIT. Тот же класс, что исправлен для самого установщика выше.
    trap '_probe_cleanup' EXIT
    trap '_probe_cleanup; printf "failed"; exit 0' INT TERM HUP

    if [[ "$mode" == line31 ]]; then
    timeout -k 1 5 awg genkey </dev/null > "$kf" 2>/dev/null || { _probe_say "awg genkey не дал ключ"; printf 'failed'; exit 0; }
    # 🔴 Но читать надо ОБЕ строки. `read` берёт только первую, а модулю уходит
    # файл ЦЕЛИКОМ: файл с верной первой строкой и мусором в хвосте прошёл бы
    # проверку формы, инструмент отверг бы его, и отказ на втором контроле
    # объявил бы исправный модуль второй линией - ровно тот дефект, от которого
    # эта проба и защищает. Прежний `tr` склеивал файл целиком и такой хвост
    # ловил; библиотека (_awg_hpk_file_valid) проверяет ещё и размер файла.
    # 🔴 Проверяется САМ ФАЙЛ, а не его очищенная копия. Это ЧЕТВЁРТЫЙ заход
    # на одно и то же место, и корень все четыре раза один: я сверял то, что
    # ПРОЧИТАЛ и нормализовал, а инструменту уходит файл КАК ЕСТЬ.
    # 🔴 Здесь было хуже, чем в прошлые три раза. Проверки ССЫЛАЛИСЬ на то, что
    # библиотека требует ровно 45 байт, но сами байты НЕ СЧИТАЛИ: ожидаемая
    # строка восстанавливалась из данных, которые bash уже нормализовал, и
    # сравнивалась сама с собой. Замер 20 sep 2026: файл из 46 байт вида
    # `<44 base64><NUL><LF>` проходил ВСЕ ТРИ проверки, потому что и `mapfile`,
    # и `read -N` выбрасывают NUL. Дальше инструмент отвергал файл, отказ на
    # втором контроле объявлял исправный модуль второй линией, и человек шёл
    # пересобирать исправный модуль - ровно тот дефект, от которого эта проба
    # и защищает.
    # 🔴 Поэтому размер меряется тем же способом, что в библиотеке
    # (_awg_hpk_file_valid): `wc -c`. Встроенными средствами это НЕВОЗМОЖНО -
    # bash не умеет держать NUL в переменной вовсе, так что любой читатель его
    # молча потеряет. Прежнее обещание «в пути ключа нет внешней команды» снято
    # ОСОЗНАННО: ЗНАЧЕНИЕ ключа наружу по-прежнему не уходит - файл подаётся на
    # stdin, наружу возвращается только число, а без замера байтов обещание
    # стоило вердикта.
    # ⚠️ Точно про ПУТЬ, потому что прежняя редакция обещала лишнее: путь в argv
    # ПОПАДАЕТ - и здесь, у `timeout`/`sh`, и ниже у `awg set`, которому он и
    # передаётся. Секретом он не является: это случайное имя от `mktemp`, и его
    # единственная работа - сделать гонку трудной, а не что-то скрыть.
    # Что ловит каждая проверка (замер 20 sep 2026, по одному файлу на каждый
    # испорченный стенд genkey; числа тут снова НЕТ по той же причине):
    #   не 45 байт              -> NUL и любой байт, которого читатели не видят;
    #   строк не одна           -> две строки и мусор; даёт лучшее сообщение;
    #   файл не равен строке+\n -> нет завершающего перевода строки;
    #   форма не та             -> возврат каретки, мусор внутри строки.
    # 🔴 Проверки НАМЕРЕННО перекрываются, и «каждая своя» было бы неправдой:
    # две строки ловит и первая, и вторая. Снятие одной из двух перекрывающихся
    # вердикт не меняет - это проверено мутацией, а не объявлено.
    # 🔴 Сначала ТРОЙКА, и она отвечает НЕ ОТКРЫВАЯ файл. Это не украшение:
    # граница `timeout` вокруг `wc` НЕ ограничивает открытие, потому что
    # перенаправление `< "$kf"` выполняет ВЫЗЫВАЮЩАЯ оболочка ещё до запуска
    # `timeout`. Замер 21 sep 2026: `timeout -k 1 5 wc -c < FIFO` не возвращается
    # НИКОГДА, а та же команда с перенаправлением ВНУТРИ ограниченного процесса
    # честно отдаёт 124 через пять секунд. То есть подложенный FIFO вешал пробу
    # насмерть и молча - ровно то состояние, ради ухода от которого она писалась.
    # Поэтому здесь делается и то и другое: тройка отвечает первой и дёшево, а
    # перенаправление ушло внутрь границы и закрывает гонку между проверкой и
    # открытием. Тот же класс ловушки описан выше для `read -t`, в `_install_cleanup`.
    [[ -f "$kf" && ! -L "$kf" && -r "$kf" ]] || { _probe_say "файл ключа не обычный читаемый файл"; printf 'failed'; exit 0; }
    kbytes=$(timeout -k 1 5 sh -c 'wc -c < "$0"' "$kf" 2>/dev/null)
    krc=$?
    # 🔴 Срезаются только ПРОБЕЛЫ И ТАБУЛЯЦИИ (`[[:blank:]]`), и код возврата
    # читается. Не `[[:space:]]`: перевод строки тоже пробельный, и `4\n5`
    # склеилось бы в «45» - та же склейка, ради ухода от которой всё и менялось. Первая редакция
    # выбрасывала все нецифры (`${kbytes//[^0-9]/}`) и на код не смотрела: тогда
    # `wc`, напечатавший `4x5` и упавший, склеивался в «45» и открывал путь к
    # НЕВЕРНОМУ вердикту - сторож, поставленный ловить лишний байт, сам же его
    # и пропускал. Пробелы срезать всё равно надо: не всякий `wc` печатает число
    # без выравнивания.
    kbytes="${kbytes//[[:blank:]]/}"
    # Сравнение ТОЧНОЕ именно потому, что справа стоит литерал: поставь туда
    # переменную или образец - и точность исчезнет молча, ни один тест не
    # заметит.
    [[ $krc -eq 0 && "$kbytes" == 45 ]] || { _probe_say "файл ключа не ровно 45 байт (код $krc, байт: ${kbytes:-неизвестно})"; printf 'failed'; exit 0; }
    mapfile -t klines 2>/dev/null < "$kf" || :
    (( ${#klines[@]} == 1 )) || { _probe_say "файл ключа не состоит ровно из одной строки (строк: ${#klines[@]})"; printf 'failed'; exit 0; }
    key="${klines[0]}"
    IFS= read -r -N 46 kraw < "$kf" 2>/dev/null || :
    [[ "$kraw" == "$key"$'\n' ]] || { _probe_say "файл ключа не равен ровно одной строке с переводом строки"; printf 'failed'; exit 0; }
    # Форма ключа - тем же мерилом, что и в библиотеке (_awg_hpk_file_valid):
    # 44 символа base64. Проверки «не пусто» мало: genkey, вышедший с нулём и
    # выдавший мусор, прошёл бы её, шаг 2 отказал бы из-за ФАЙЛА КЛЮЧА, и мы
    # объявили бы второй линией исправный модуль, отправив человека пересобирать
    # его впустую.
    [[ "$key" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ ]] || { _probe_say "ключ не той формы, какой требует библиотека"; printf 'failed'; exit 0; }
    fi

    # Имя короче 15 символов и никогда не awg0: проба не имеет права трогать
    # рабочий интерфейс. Защита тут - сама ФОРМА имени (`awgp<pid>x<n>` не может
    # совпасть с awg0), и её закрепляет тест; отдельной проверки на awg0 здесь
    # нет намеренно - она была бы недостижимой строкой, читающейся как живой
    # сторож. Имя занято - берём следующее, а не пишем в чужое.
    for i in 1 2 3 4 5; do
        ifn="awgp$$x$i"
        # Зависший ip - это «не знаю», а не «имя свободно»: пойти дальше и создать
        # интерфейс на непрочитанном имени значило бы писать вслепую.
        timeout -k 1 5 ip link show "$ifn" >/dev/null 2>&1
        rc=$?
        (( rc == 0 )) && continue
        if (( rc == 124 || rc == 125 || rc == 137 )); then _probe_say "проверка имени $ifn не ответила в срок (код $rc)"; printf 'failed'; exit 0; fi
        # 🔴 Запись идёт ДО создания, а не после. Между успешным `ip link add`
        # и записью помещается сигнал, и тогда интерфейс на машине есть, а
        # уборке не по чему его найти - ровно та тихая потеря, ради которой эта
        # запись и заводилась. Не удалось записать - не создаём НИЧЕГО: честный
        # отказ лучше следа, о котором никто не узнает.
        # 🔴 set -C (O_EXCL) обязателен: путь предсказуем, установщик работает
        # под root, и обычный `>` пошёл бы по подложенной символической ссылке,
        # затерев чужой файл.
        rm -f "$rec" 2>/dev/null
        ( set -C; printf '%s\n' "$ifn" > "$rec" ) 2>/dev/null || { _probe_say "не удалось записать имя интерфейса в $rec"; printf 'failed'; exit 0; }
        timeout -k 1 5 ip link add "$ifn" type amneziawg >/dev/null 2>&1
        rc=$?
        if (( rc == 0 )); then made=1; break; fi
        # 🔴 Решает НАЛИЧИЕ УСТРОЙСТВА, а не код возврата. Команду могли
        # оборвать уже после того, как ядро создало интерфейс: таймаут, сигнал
        # извне, задержанное подтверждение netlink. Прежняя редакция ловила
        # только три таймаутных кода, а на любом другом стирала запись и брала
        # следующее имя - замер дал пять интерфейсов на машине и ни одной записи
        # о них. Имя построено из НАШЕГО pid, чужим оно быть не может, поэтому
        # найденное устройство - наше, и запись о нём обязана остаться.
        timeout -k 1 5 ip link show "$ifn" >/dev/null 2>&1
        arc=$?
        if (( arc != 1 )); then
            _probe_say "создание интерфейса $ifn не подтвердилось (код $rc), но устройство есть или проверить его не удалось (код $arc); запись оставлена для уборки"
            printf 'failed'; exit 0
        fi
        # Устройства нет: создание действительно не прошло, и та же причина
        # повторится на остальных именах - перебирать их незачем.
        rm -f "$rec" 2>/dev/null
        _probe_say "интерфейс $ifn не создался (код $rc), и причина повторится на остальных именах"
        printf 'failed'; exit 0
    done
    [[ "$made" -eq 1 ]] || { _probe_say "все пять временных имён заняты"; printf 'failed'; exit 0; }

    if [[ "$mode" == candidate20 ]]; then
        # Набор кандидата целиком, ровно в том виде, в каком он пойдёт в
        # awg0.conf. Пустой I1 (--no-cps) не подаётся: так его и рендерит конфиг.
        local -a cargs=(jc "${AWG_Jc-}" jmin "${AWG_Jmin-}" jmax "${AWG_Jmax-}"
                        s1 "${AWG_S1-}" s2 "${AWG_S2-}" s3 "${AWG_S3-}" s4 "${AWG_S4-}"
                        h1 "${AWG_H1-}" h2 "${AWG_H2-}" h3 "${AWG_H3-}" h4 "${AWG_H4-}")
        local -a want=("Jc = ${AWG_Jc-}" "Jmin = ${AWG_Jmin-}" "Jmax = ${AWG_Jmax-}"
                       "S1 = ${AWG_S1-}" "S2 = ${AWG_S2-}" "S3 = ${AWG_S3-}" "S4 = ${AWG_S4-}"
                       "H1 = ${AWG_H1-}" "H2 = ${AWG_H2-}" "H3 = ${AWG_H3-}" "H4 = ${AWG_H4-}")
        if [[ -n "${AWG_I1-}" ]]; then cargs+=(i1 "$AWG_I1"); want+=("I1 = $AWG_I1"); fi
        timeout -k 1 5 awg set "$ifn" "${cargs[@]}" </dev/null >/dev/null 2>&1
        rc=$?
        (( rc == 0 )) || { _probe_say "набор 2.0 не применился (awg set, код $rc)"; printf 'failed'; exit 0; }
        out=$(timeout -k 1 5 awg showconf "$ifn" </dev/null 2>/dev/null) || { _probe_say "awg showconf отказал на наборе 2.0"; printf 'failed'; exit 0; }
        local -A got=()
        while IFS= read -r line; do
            line="${line#"${line%%[![:space:]]*}"}"
            line="${line%"${line##*[![:space:]]}"}"
            [[ -n "$line" ]] && got["$line"]=1
        done <<< "$out"
        local w miss=""
        for w in "${want[@]}"; do [[ -n "${got[$w]-}" ]] || miss+=" ${w%% =*}"; done
        # Сверка ТОЧНАЯ: замер 4 oct 2026 (tools v3.1.20260812) - H-диапазоны и
        # I1 читаются обратно дословно. Несовпадение - «не знаю», а не «работает».
        if [[ -n "$miss" ]]; then
            # Что вернулось вместо них - все строки J, S, H и I (секретов в них нет): сверка точная,
            # и на другой сборке модуля форма ответа может отличаться.
            _probe_say "  строк в ответе: ${#got[@]}"
            for line in "${!got[@]}"; do
                [[ "${line,,}" =~ ^(jc|jmin|jmax|s[1-4]|h[1-4]|i[1-5])[[:space:]]*= ]] && _probe_say "  вернулось: $line"
            done
            _probe_say "набор 2.0 вернулся не теми значениями:${miss}"
            printf 'failed'
        else
            _probe_say "набор 2.0 применён и прочитан обратно без расхождений"
            printf 'ok'
        fi
        exit 0
    fi

    timeout -k 1 5 awg set "$ifn" s1 15 s2 15 s3 12 s4 12 \
        header-protection-key "$kf" content-padding-addition 32-128 </dev/null >/dev/null 2>&1
    rc=$?
    if (( rc != 0 )); then
        # Таймаут - не вердикт о модуле: ответа мы не дождались. 124 - сработал
        # timeout, 125 - упал сам timeout, 137 - KILL после -k. Контрольные шаги
        # здесь не помогут: они говорят о том, ЧТО именно отвергнуто, а после
        # зависания отвергнутого нет вовсе, и их ответ описывал бы другую
        # команду, а не ту, которая не ответила.
        if (( rc == 124 || rc == 125 || rc == 137 )); then _probe_say "основная команда awg set не ответила в срок (код $rc)"; printf 'failed'; exit 0; fi
        # Контроль в ДВА шага, потому что отказавшая команда несла два разных
        # параметра третьей линии сразу.
        # Шаг 1: те же размеры паддинга без параметров третьей линии. Не прошёл -
        # дело не в них, судить о модуле нельзя.
        timeout -k 1 5 awg set "$ifn" s1 15 s2 15 s3 12 s4 12 </dev/null >/dev/null 2>&1
        ctl=$?
        if (( ctl != 0 )); then _probe_say "контрольный шаг 1 отказал (код $ctl): дело не в параметрах третьей линии"; printf 'failed'; exit 0; fi
        # Шаг 2: то же плюс ОДИН ключ защиты заголовков. Отказ здесь - это модуль,
        # не понимающий третью линию. А если ключ приняли и отказ был из-за
        # паддинга, линию по этому отказу назвать нельзя: совет «обновите модуль»
        # был бы неверным, поэтому честнее сказать, что проверить не удалось.
        # 🔴 Шаг 2 судит по коду 1, а `awg set` отдаёт единицу на ЛЮБОЙ
        # ошибке, включая недоступный файл ключа. Если файл исчез между
        # проверкой формы и этим шагом, отказ говорил бы о ФАЙЛЕ, а мы назвали
        # бы второй линией исправный модуль.
        # 🔴 Проверяется ТО ЖЕ, что при разборе: обычный файл, не ссылка,
        # читаемый и ровно 45 байт. ⚠️ Поведенчески закреплён здесь только
        # РАЗМЕР - случаем, где файл вырос между проверкой формы и этим шагом.
        # 🔴 Но тройка -f/! -L/-r НЕ избыточна, и прежняя редакция этого
        # комментария врала, будто у неё нет своего случая. Её случай - файл,
        # размер которого измерить НЕЛЬЗЯ: по этому пути можно подложить FIFO,
        # и `wc -c` на нём стоит, а не отвечает. ⚠️ Прежняя редакция приписывала
        # защиту границе `timeout`, и это было НЕВЕРНО: граница не ограничивает
        # открытие, когда перенаправление делает вызывающая оболочка (замер и
        # разбор - у первой проверки размера). Здесь FIFO останавливает именно
        # ТРОЙКА: `-f` на нём ложно и отвечает, не открывая. Плюс она видит
        # символическую ссылку на годный файл, которую размер не видит вовсе.
        # ⚠️ Половину `! -L` ТЕСТ водит - случай с подменой файла ключа на
        # символическую ссылку. Без своего теста остались только `-f` и `-r`:
        # ни FIFO по этому пути, ни нечитаемый файл на машине разработки не
        # сделать. Прежняя форма `-s` спрашивала только «не
        # пусто» и пропускала ровно тот файл, из-за которого и ставилась, -
        # подменённый между проверкой и этим шагом.
        [[ -f "$kf" && ! -L "$kf" && -r "$kf" ]] || { _probe_say "файл ключа перед вторым контролем не обычный читаемый файл"; printf 'failed'; exit 0; }
        kbytes=$(timeout -k 1 5 sh -c 'wc -c < "$0"' "$kf" 2>/dev/null)
        krc=$?
        kbytes="${kbytes//[[:blank:]]/}"
        [[ $krc -eq 0 && "$kbytes" == 45 ]] || { _probe_say "файл ключа перед вторым контролем не ровно 45 байт (код $krc, байт: ${kbytes:-неизвестно})"; printf 'failed'; exit 0; }
        timeout -k 1 5 awg set "$ifn" s1 15 s2 15 s3 12 s4 12 \
            header-protection-key "$kf" </dev/null >/dev/null 2>&1
        ctl=$?
        # Вердикт о модуле даёт только НАСТОЯЩИЙ отказ инструмента (код 1).
        # Таймаут, пропавший бинарь и прочие коды вердиктом быть не могут: иначе
        # зависшая команда объявила бы исправный модуль второй линией и отправила
        # человека пересобирать его впустую - то же самое, от чего защищает
        # проверка таймаута у основной команды.
        if (( ctl == 1 )); then
            # 🔴 Единица у `awg set` значит «любая ошибка», а не «модуль отверг».
            # Пропавший или ставший недоступным интерфейс даёт ту же единицу.
            # Проверяется он сам, а не текст ошибки: формулировки инструмента
            # меняются между версиями, а наличие устройства - нет.
            timeout -k 1 5 ip link show "$ifn" >/dev/null 2>&1 || { _probe_say "отказ на шаге 2 пришёл по исчезнувшему интерфейсу, а не по модулю"; printf 'failed'; exit 0; }
            _probe_say "вердикт: вторая линия - инструмент отверг ОДИН ключ на шаге 2, а интерфейс на месте"
            printf 'line2'
        else
            _probe_say "шаг 2 вернул код $ctl, а вердиктом о модуле считается только 1"
            printf 'failed'
        fi
        exit 0
    fi

    out=$(timeout -k 1 5 awg showconf "$ifn" </dev/null 2>/dev/null) || { _probe_say "awg showconf отказал"; printf 'failed'; exit 0; }
    # 🔴 Разбор идёт БЕЗ внешних команд, и это не стиль, а три причины.
    # 1. Ключ не должен попадать в argv НИКАКОЙ команды: argv виден кому угодно
    #    через /proc/<pid>/cmdline. Прежняя версия собирала из ключа образец и
    #    отдавала его grep, то есть обещание «в командную строку не попадает»
    #    было неверным - и в комментарии, и в журнале изменений.
    # 2. Отказ самого grep или sed (нет бинаря, ошибка образца) уводил в ветку
    #    «вторая линия», то есть человеку советовали пересобрать исправный
    #    модуль из-за отсутствующей утилиты.
    # 3. Исчезает экранирование: у случайного ключа base64 примерно в трёх
    #    случаях из четырёх есть '+' или '/', и эта ветка ими не проверялась ни
    #    разу. Сравнение целой строки экранировать нечем.
    # Замер 19 sep 2026 на стенде: ключ читается обратно ДОСЛОВНО (проверено на
    # двух разных случайных ключах), диапазон - ровно как задан.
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
    # Ответ обязан быть конфигом. `awg showconf` для существующего интерфейса
    # всегда печатает хотя бы строку [Interface] (тот же замер), поэтому нулевой
    # код с пустым или неузнаваемым выводом говорит о среде, а не о поколении:
    # подменённый бинарь, оборванный конвейер, исчезнувшее устройство.
    (( seen == 1 )) || { _probe_say "ответ awg showconf не похож на конфиг"; printf 'failed'; exit 0; }
    # 🔴 Вердикт тоже пишет, на чём основан. Раньше говорили только отказы, а
    # три вердикта молчали - и неверная «вторая линия», которая стоит человеку
    # пересборки модуля и перезагрузки, приходила БЕЗ УЛИК, в том числе под
    # `--verbose`. Самый дорогой ответ обязан быть самым прослеживаемым.
    if (( hpk == 1 && cpa == 1 )); then
        _probe_say "вердикт: третья линия - оба параметра вернулись теми же значениями"
        printf 'ok'
    elif (( hpk_name == 0 && cpa_name == 0 )); then
        # 🔴 Тихое принятие - это когда в ответе НЕТ ДАЖЕ ИМЁН обоих параметров:
        # неизвестные атрибуты netlink старый модуль пропускает молча.
        # Сравнивать здесь надо наличие ИМЕНИ, а не совпадение значения. Иначе
        # ответ, где модуль всё принял и всё вернул, но в другой форме - лишний
        # пробел, замаскированное значение, иначе записанный диапазон, - попал бы
        # в «вторую линию», и человеку посоветовали бы пересобрать исправный
        # модуль. Форма вывода закреплена одним замером на стенде, и расхождение
        # формы обязано уводить в «не смог проверить», а не в уверенный вердикт.
        _probe_say "вердикт: вторая линия - инструмент принял всё молча, в ответе нет ИМЁН обоих параметров"
        printf 'line2'
    else
        # 🔴 Сюда попадает всё остальное: вернулось одно из двух, или имена есть,
        # а значения не те. Ни то, ни другое не вторая линия. Апстрим выкатывал
        # параметры третьей линии в разное время, и промежуточная сборка знает
        # ключ, но не знает паддинг; а несовпадение значения означает, что ответ
        # мы просто не поняли. Текст про вторую линию был бы ложью в обоих своих
        # утверждениях, а совет пересобрать модуль - наугад.
        _probe_say "вернулась часть значений (ключ: $hpk, паддинг: $cpa), поколение назвать нельзя"
        printf 'failed'
    fi
    exit 0
)

# awg31_environment_blocker : пусто, если профиль 3.1 доступен на этом
# окружении; иначе КОД причины.
# Коды: arch_unknown | arch_unsupported | arm | kernel | tools_old |
#       module_line2 | module_probe_failed | internal_error.
# Arg $1: стадия, ОБЯЗАТЕЛЬНАЯ: 'pre' или 'post'.
# Arg $2: архитектура (для тестов; по умолчанию _awg31_host_arch).
# Arg $3: версия ядра (для тестов; по умолчанию uname -r).
#
# 🔴 СТАДИЯ post ВКЛЮЧАЕТ В СЕБЯ pre ЦЕЛИКОМ, и это не дублирование. Пустой
# ответ означает «ставь 3.1», поэтому каждая стадия обязана быть самостоятельным
# итоговым вердиктом. Если бы post проверял только инструменты, то вызов post на
# ARM вернул бы пусто - то есть разрешил бы то, что pre запретил, и вся защита
# держалась бы на том, что вызывающий не забыл сохранить ответ pre через
# перезагрузку. Между шагами 0 и 3 их две.
#
# 🔴 ПОРЯДОК ПРОВЕРОК ЧАСТЬ КОНТРАКТА: архитектура и ядро идут ДО пробы
# инструментов. Иначе на ARM со старыми инструментами человек получил бы
# tools_old - временную причину вместо постоянной, пошёл бы обновлять tools, что
# помочь не может в принципе, а мы бы вдобавок запустили внешний бинарь на
# платформе, на которую сознательно не выпускаем.
awg31_environment_blocker() {
    local stage="${1-}" arch="${2:-}" kver="${3:-}"

    case "$stage" in
        pre|post) : ;;
        *)
            # 🔴 Дефолта у стадии НЕТ намеренно. `${1:-pre}` выглядит удобно, но
            # делает дефолтом САМУЮ СЛАБУЮ стадию: пустая строка от
            # неустановленной переменной молча стала бы pre, и проба инструментов
            # оказалась бы пропущена без единого сообщения. Ветка ниже ловит
            # опечатку в имени стадии, а пустую строку при дефолте не поймала бы
            # по построению. Между шагами 0 и 3 две перезагрузки, вызывающий
            # читает состояние с диска - потерять переменную легко.
            #
            # 🔴 И здесь НЕ die: типичный вызов - blocker=$(awg31_environment_blocker ...),
            # а внутри подстановки die убил бы ПОДОБОЛОЧКУ, установщик пошёл бы
            # дальше, и blocker остался бы ПУСТЫМ, то есть «3.1 доступен». Поэтому
            # безопасность несёт сам вывод: непустой код блокирует в любом случае,
            # ненулевой возврат виден тем, кто статус проверяет, а человек читает
            # причину в stderr.
            printf 'internal_error'
            echo "awg31_environment_blocker: стадия должна быть pre или post, получено '${stage}'" >&2
            return 2
            ;;
    esac

    [[ -z "$arch" ]] && arch=$(_awg31_host_arch)
    [[ -z "$kver" ]] && kver=$(uname -r)
    arch="${arch//[[:space:]]/}"

    # 🔴 Не знать архитектуру - это НЕ то же самое, что знать, что она подходит.
    # Пустой ответ здесь прочитался бы как разрешение, поэтому неизвестность
    # блокирует явным кодом.
    if [[ -z "$arch" ]]; then
        printf 'arch_unknown'
        return 0
    fi

    # 🔴 БЕЛЫЙ список, а не чёрный, и это единственное место в установщике, где
    # так. Причина в том, что пустой ответ означает «выпускай»: «не ARM» здесь
    # не равно «amd64». PPA собирает dkms в том числе для riscv64, ppc64el и
    # s390x (проверено по индексу Launchpad 7 sep 2026), и при чёрном списке
    # такая машина получила бы 3.1-профиль на платформе, которую никто не мерил.
    #
    # 64-битный ARM (arm64, aarch64) с v6.2.0 в белом списке: шаг 2 при
    # поколении 3.1 ставит на нём модуль из PPA через DKMS, а не
    # ARM-пребилт. Проба модуля на
    # шаге 3 остаётся страховкой: если загрузится модуль второй линии, стадия
    # post это увидит. Код arm теперь означает весь ОСТАЛЬНОЙ ARM: 32-битный
    # (armhf, armel, armv7l) мерить не на чем, а aarch64_be (big-endian) PPA
    # не собирает. Порядок веток важен: точные имена 64-битного ARM стоят
    # раньше общего шаблона arm*|aarch64*, иначе шаблон поймал бы и их.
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
        # Линия ЗАГРУЖЕННОГО модуля проверяется ПОСЛЕ инструментов: проба
        # выполняется этими же инструментами, и со старым awg её отказ говорил бы
        # о них, а не о модуле. Человек получил бы «модуль второй линии» там, где
        # достаточно apt.
        awg31_module_support
        case $? in
            0) : ;;
            1) printf 'module_line2'; return 0 ;;
            *) printf 'module_probe_failed'; return 0 ;;
        esac
    fi

    # 🔴 Явный терминал «окружение подходит»: пустой вывод, статус 0. Без этой
    # строки последней командой функции стала бы проверка стадии, а она на pre
    # ложна - функция вернула бы 1 с пустым выводом, и подходящая машина
    # получила бы отказ «гейт не смог ответить».
    return 0
}

# _awg31_blocker_message : человеческий текст отказа по КОДУ причины.
# Arg $1: код от awg31_environment_blocker.
#
# 🔴 У каждого кода СВОЙ выход, и это весь смысл кодов. Один общий текст
# «профиль 3.1 недоступен» отправил бы владельца Debian 12, владельца ARM и
# человека со старыми инструментами в один тупик, хотя выходы у них разные:
# первому нужна другая система, второму ничего не поможет до отдельного
# замера, третьему хватит apt. Тест сверяет, что тексты РАЗНЫЕ и что каждый
# называет свой выход - иначе через год они сольются обратно в один.
#
# ⚠️ Причины делятся на постоянные (kernel, arm, arch_*) и временные
# (tools_old, module_line2). Временные называют пакет, обновление которого их
# лечит, чтобы человек не бросил машину, на которой всё почти готово.
_awg31_blocker_message() {
    local code="${1-}"
    case "$code" in
        kernel)
            printf '%s' "Профиль AmneziaWG 3.1 на этом сервере не поднять: ядро $(uname -r) старее 6.7. На таких ядрах установщик сознательно не выдаёт профиль третьей линии: там он проверен меньше всего. Выход: поставьте с --protocol=2.0, это рабочий и поддерживаемый путь. Если третья линия нужна именно на этой машине, потребуется система с ядром 6.7 или новее."
            ;;
        arm)
            # 🔴 Текст НЕ утверждает, какой модуль тут ставится, и это правка по
            # факту, а не по стилю. Прежняя редакция говорила «здесь установщик
            # ставит закреплённый модуль второй линии» - неверно: на 32-битном ARM
            # без совпадающего пребилта _try_install_prebuilt_arm возвращает 1, поток
            # уходит на DKMS, и при ядре 6.7+ приезжает НЕзакреплённый модуль из PPA.
            # Отказ обязан объяснять ПРИЧИНУ ОТКАЗА, а не описывать чужую машину по
            # памяти. 64-битный ARM (arm64) с v6.2.0 сюда не попадает.
            printf '%s' "Профиль AmneziaWG 3.1 на архитектуре '$(_awg31_host_arch)' не выдаётся: из ARM третья линия проверена только на arm64 (aarch64 little-endian), а эта архитектура под неё не мерена, и решение намеренное - до отдельного замера. Обновление пакетов ничего не изменит. Выход: --protocol=2.0."
            ;;
        arch_unsupported)
            printf '%s' "Профиль AmneziaWG 3.1 требует x86_64 или arm64, а здесь архитектура '$(_awg31_host_arch)'. Я её не мерил и выдавать на ней третью линию не буду. Выход: --protocol=2.0."
            ;;
        arch_unknown)
            printf '%s' "Не удалось определить архитектуру машины, а не знать её - не то же самое, что знать, что она подходит. Выход: --protocol=2.0. Если считаете это ошибкой, пришлите вывод 'dpkg --print-architecture' и 'uname -m'."
            ;;
        tools_old)
            printf '%s' "Установленные инструменты awg не понимают параметры третьей линии. Эта причина лечится обновлением инструментов: apt-get update && apt-get install --only-upgrade amneziawg-tools, затем запустите установщик снова. Либо поставьте с --protocol=2.0."
            ;;
        module_line2)
            printf '%s' "Загруженный модуль ядра amneziawg не понимает параметры третьей линии: он либо отвергает ключ защиты заголовков, либо принимает его молча и обратно не отдаёт. Профиль 3.1 на таком модуле собрался бы, а соединение бы не поднялось. Это лечится обновлением модуля: apt-get update && apt-get install --only-upgrade amneziawg-dkms, затем перезагрузка (модуль пересобирается под ваше ядро) и повторный запуск установщика. Либо поставьте с --protocol=2.0."
            ;;
        module_probe_failed)
            printf '%s' "Не удалось проверить, понимает ли загруженный модуль параметры третьей линии: проба либо не смогла создать временный интерфейс и получить ответ, либо получила ответ, по которому поколение назвать нельзя. Причины бывают разные - права, состояние netlink, сетевое пространство имён контейнера. Мы не знаем, подходит ли модуль, а гадать здесь нельзя. Выход: поставьте с --protocol=2.0. Если считаете это ошибкой, пришлите вывод шести команд: 'ip link add awgprobe type amneziawg', 'awg set awgprobe s1 15 s2 15 s3 12 s4 12 header-protection-key <файл с ключом 32 байта в base64> content-padding-addition 32-128' (основная команда пробы; на ней проба тоже может остановиться), 'awg set awgprobe s1 15 s2 15 s3 12 s4 12', 'awg set awgprobe s1 15 s2 15 s3 12 s4 12 header-protection-key <тот же файл>', 'awg showconf awgprobe' (чтение обратно; на нём проба тоже может остановиться) и 'ip link del awgprobe' (последняя убирает временный интерфейс за собой). Файл ключа делается так: 'umask 077; awg genkey > /tmp/probekey', и уберите его за собой: 'rm -f /tmp/probekey'. Проба останавливается и до этих команд - если не удалось создать временный файл или 'awg genkey' не дал ключ нужной формы, - а также на третьей и четвёртой командах, то есть на обоих контрольных шагах. Первая команда - тоже точка остановки, и самая частая: если модуль не загружен, тип amneziawg не зарегистрирован и интерфейс не создаётся, хотя сам инструмент awg в системе есть. Быстрее, чем гонять команды руками: запустите установщик с --verbose, проба напишет в журнал, на чём именно она остановилась."
            ;;
        internal_error)
            printf '%s' "Внутренняя ошибка гейта окружения: сам гейт получил недопустимые входные данные. Это наш дефект, а не проблема вашей машины. Поставьте с --protocol=2.0 и сообщите об этом, приложив вывод установщика."
            ;;
        *)
            # Неизвестный код НЕ считается разрешением: молчание здесь означало
            # бы, что новый код причины, добавленный позже без текста, тихо
            # превращается в пустой отказ без объяснения.
            printf '%s' "Профиль AmneziaWG 3.1 недоступен, код причины '${code}' этой версии установщика неизвестен. Поставьте с --protocol=2.0 и сообщите код разработчику."
            ;;
    esac
}

# Коды причины, при которых НЕвыбранное умолчание 3.1 уступает место 2.0. Всё
# прочее (internal_error, неизвестный код, сбой самого гейта) - не довод, что
# 2.0 здесь работает, и ведёт к отказу.
AWG31_FALLBACK_PRE_CODES="arm kernel arch_unsupported arch_unknown"
AWG31_FALLBACK_POST_CODES="tools_old module_line2 module_probe_failed"

# _awg31_code_in <код> <список> : входит ли код в список через пробел.
_awg31_code_in() {
    local c="${1-}" w
    [[ -n "$c" ]] || return 1
    for w in ${2-}; do [[ "$w" == "$c" ]] && return 0; done
    return 1
}

# _awg31_fallback_reason <код> : короткая причина для блока автоотката. Тексты
# отказов (_awg31_blocker_message) написаны для того, кто ПРОСИЛ 3.1, и советуют
# флаг; тут человек ничего не просил, ему нужна причина, а не инструкция.
_awg31_fallback_reason() {
    case "${1-}" in
        kernel)              printf '%s' "ядро $(uname -r) старее 6.7" ;;
        arm)                 printf '%s' "архитектура '$(_awg31_host_arch)' под третью линию не мерена (из ARM она проверена только на arm64, aarch64 little-endian)" ;;
        arch_unsupported)    printf '%s' "архитектура '$(_awg31_host_arch)' - не x86_64 и не arm64" ;;
        arch_unknown)        printf '%s' "архитектуру машины определить не удалось" ;;
        tools_old)           printf '%s' "установленные инструменты awg не понимают параметры третьей линии" ;;
        module_line2)        printf '%s' "загруженный модуль ядра amneziawg - второй линии" ;;
        module_probe_failed) printf '%s' "проверить модуль ядра на третью линию не удалось" ;;
        *)                   printf '%s' "код причины '${1-}'" ;;
    esac
}

# _awg31_announce_fallback <код> : громкий блок автоотката. Без вопроса,
# одинаково в интерактиве и под --yes: это сообщение о вынужденном, а не выбор.
_awg31_announce_fallback() {
    log_warn "=============================================================================="
    log_warn "Новая установка по умолчанию ставит AmneziaWG 3.1, но на этой машине установщик 3.1 не ставит:"
    log_warn "  $(_awg31_fallback_reason "${1-}") (код причины: ${1-})."
    log_warn "Ставлю AmneziaWG 2.0: с ней работают клиенты второй линии, в том числе роутеры с поддержкой AmneziaWG 2.0 в прошивке."
    log_warn "Чтобы выбрать 2.0 сознательно и не видеть этого сообщения, запускайте с --protocol=2.0."
    log_warn "=============================================================================="
}

# _awg_fallback_params : полный набор параметров 2.0 при автооткате. В отличие
# от смены поколения флагом (_awg_switch_params) переносит СОХРАНЁННЫЕ
# Jc/Jmin/Jmax: в них пресет и явные --jc/--jmin/--jmax первого запуска, а флагов
# этого процесса после перезагрузки уже нет; явный флаг текущего запуска
# приоритетнее. От поколения J не зависят, зависят S3/S4, H и CPA - их и
# пересчитывает генератор вместе со всем набором. Присваивания временные: после
# вызова CLI_* прежние, и логика --no-cps ниже не принимает их за явный флаг.
# 🔴 Явный пресет ЭТОГО запуска (--preset, --mobile) задаёт J заново: сохранённые
# J несли бы прежний пресет и перебили бы новый (Jc=6 вместо 3 у mobile). Тогда
# переносятся только явные --jc/--jmin/--jmax этого запуска. Найдено ревью.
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

# _awg31_post_fallback_allowed <код> <rc> : можно ли на шаге 3 заменить 3.1 на
# 2.0. Все условия обязательны:
#  - гейт ответил штатно, а код из известного набора (pre или post);
#  - 3.1 не выбирали (AWG_PROTOCOL_SOURCE=default);
#  - на шаге 0 ЭТОГО процесса установка была новой или незавершённой (вето
#    AWG_INSTALL_STATE_AT_START: шаг 0 и шаг 3 переписывают setup_state, и
#    пересчёт сейчас мог бы выдать существующую установку за незавершённую);
#  - и сейчас нет ни одного следа шага 6 (_awg_install_state даёт 2).
_awg31_post_fallback_allowed() {
    local code="${1-}" rc="${2-}" now=""
    [[ "$rc" == 0 ]] || return 1
    _awg31_code_in "$code" "$AWG31_FALLBACK_PRE_CODES $AWG31_FALLBACK_POST_CODES" || return 1
    [[ "${AWG_PROTOCOL_SOURCE:-}" == "default" ]] || return 1
    [[ "${AWG_INSTALL_STATE_AT_START:-}" == 0 || "${AWG_INSTALL_STATE_AT_START:-}" == 2 ]] || return 1
    now=$(_awg_install_state "$([[ -f "$CONFIG_FILE" ]] && echo 1 || echo 0)") || return 1
    [[ "$now" == 2 ]]
}

# _awg31_post_fallback <код> : автооткат на 2.0 на шаге 3. Порядок обязателен:
# один полный кандидат в памяти (сохранённые J и пресет, --no-cps), проба ИМЕННО
# его на временном интерфейсе, и только после успеха - запись init. Отказ пробы
# - die, диск не тронут: init остаётся с маркером 3.1, повтор с --protocol=2.0
# допустим (установка не дошла до шага 6).
_awg31_post_fallback() {
    local code="${1-}"
    if [[ "$code" == tools_old ]] && ! command -v awg >/dev/null 2>&1; then
        die "Профиль AmneziaWG 3.1 здесь не поднять, и автооткат на 2.0 невозможен: команды awg в системе нет вовсе, а без неё не работает ни одно поколение. Проверьте пакет amneziawg-tools (apt-get install amneziawg-tools) и запустите установщик снова."
    fi
    AWG_PROTOCOL="2.0"
    _awg_fallback_params
    if [[ "${NO_CPS:-0}" -eq 1 ]]; then AWG_I1=''; fi
    local _crc=0
    awg20_candidate_support || _crc=$?
    (( _crc == 2 )) && _awg20_candidate_stale_die
    if (( _crc != 0 )) && [[ "$code" == tools_old ]]; then
        # Замер 5 oct 2026: инструменты второй линии с модулем третьей не задают
        # диапазоны H1-H4 (Invalid argument), то есть не применяют и наш набор 2.0.
        # Лечится это обновлением инструментов, а не проверкой модуля.
        die "Профиль AmneziaWG 3.1 здесь не поднять: установленные инструменты awg не понимают параметры третьей линии (код причины: tools_old), и набор параметров 2.0 через них тоже не применился. Чаще всего это значит, что инструменты старее модуля ядра: с модулем третьей линии они не задают диапазоны H1-H4. Обновите инструменты (apt-get update && apt-get install --only-upgrade amneziawg-tools) и запустите установщик снова; init не изменён."
    fi
    if (( _crc != 0 )); then
        die "Профиль AmneziaWG 3.1 здесь не поднять ($(_awg31_fallback_reason "$code"), код причины: ${code}), а набор параметров 2.0 модуль не принял или вернул не теми значениями. Рабочего 2.0 на этой машине установщик не видит, поэтому дальше не идёт; init не изменён. Запустите с --verbose, чтобы увидеть, на чём остановилась проба, и проверьте модуль: modprobe amneziawg; dkms status."
    fi
    AWG_PROTOCOL_FALLBACK="$code"
    export AWG_PROTOCOL
    _awg_save_init
    _awg31_announce_fallback "$code"
    log "Автооткат на 2.0 на шаге 3: параметры перегенерированы, init перезаписан."
}

# _awg31_existing_refusal <код> : текст отказа для СУЩЕСТВУЮЩЕЙ установки 3.1
# (профили могли быть выданы), которая сейчас не проходит гейт. Сначала причина и
# лечение, которое не трогает установку; удаление - только последний выход.
# Совет «--protocol=2.0» здесь неуместен: резолвер его отвергнет, а внутренняя
# ошибка установщика - не вердикт о машине и не повод сносить сервер.
# Arg $2: код возврата гейта. Ненулевой - гейт сорвался, и его ответ (даже
# известный код) не вердикт: тот же текст, что для неизвестного кода.
_awg31_existing_refusal() {
    local code="${1-}" rc="${2:-0}" fix=""
    if [[ "$rc" != 0 ]] || ! _awg31_code_in "$code" "$AWG31_FALLBACK_PRE_CODES $AWG31_FALLBACK_POST_CODES"; then
        printf '%s' "Гейт окружения 3.1 не дал ответа, которому можно верить (код причины '${code:-нет}', код возврата ${rc}): это внутренняя ошибка установщика или временный сбой, а не вывод о вашей машине. Установку не удаляйте и поколение не меняйте; запустите установщик снова с --verbose и, если повторится, сообщите об ошибке, приложив вывод."
        return 0
    fi
    case "$code" in
        kernel)              fix="Загрузите ядро 6.7 или новее (оно могло смениться при перезагрузке: uname -r) и запустите установщик снова." ;;
        tools_old)           fix="Обновите инструменты: apt-get update && apt-get install --only-upgrade amneziawg-tools, затем запустите установщик снова." ;;
        module_line2)        fix="Обновите модуль: apt-get update && apt-get install --only-upgrade amneziawg-dkms, перезагрузитесь и запустите установщик снова." ;;
        module_probe_failed) fix="Проверка могла сорваться по временной причине: запустите установщик снова с --verbose, в журнале будет, на чём она остановилась." ;;
        arch_unknown)        fix="Проверьте, что отвечают dpkg --print-architecture и uname -m, и запустите установщик снова." ;;
        *)                   fix="" ;;
    esac
    printf '%s' "Профиль AmneziaWG 3.1 этой установки сейчас не проходит проверку окружения: $(_awg31_fallback_reason "$code") (код причины: ${code}).${fix:+ ${fix}} Поколение установки при этом не меняется: она могла уже выдать профили 3.1. Если починить нельзя, путь на 2.0 - удаление (sudo bash $0 --uninstall) и новая установка с --protocol=2.0."
}

# _awg_install_state <config_exists> : в каком состоянии установка, для решения,
# можно ли флагом сменить её поколение. Печатает:
#   0 - новая: нет ни init, ни setup_state, ни одного следа прежней установки;
#   1 - существующая: поколение закреплено;
#   2 - незавершённая: init есть, setup_state от 1 до 6, следов нет.
# След - всё, что появляется на шаге 6 и позже или говорит о живой установке:
# серверный конфиг и его бэкапы, ключи сервера и ключ защиты заголовков (шаг 6
# создаёт их первыми, раньше профилей), любая запись в $KEYS_DIR, файлы клиентов
# в $AWG_DIR, живой awg0. Файлы шагов 0-5 (например лог, блокировка, init,
# setup_state, скачанные скрипты, отметки загрузки и файрвола) следом не
# считаются: иначе незавершённая установка не сменилась бы никогда.
# 🔴 Любое сомнение - это 1. След, который не удалось прочитать, и живой awg0,
# который не удалось исключить, значат «профили, возможно, есть», а смена
# поколения под ними обесценила бы чужие конфиги. Без init, но со следом - тоже
# 1, а не 0: init мог потеряться при живых профилях. Без init, но с setup_state -
# тоже 1: установка начата, и как новую её не продолжить - цикл пошёл бы с
# сохранённого шага мимо гейта шага 3.
# Код возврата 1 без вывода - неверный аргумент.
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
    # Пустой $KEYS_DIR следом не является: шаг 6 создаёт его раньше ключей.
    if (( ! trace )) && [[ -e "$KEYS_DIR" || -L "$KEYS_DIR" ]]; then
        if [[ -L "$KEYS_DIR" || ! -d "$KEYS_DIR" ]]; then
            trace=1
        elif ! f=$(find "$KEYS_DIR" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) || [[ -n "$f" ]]; then
            trace=1
        fi
    fi
    # Живой awg0. Решает ip: только он видит сетевое пространство имён того,
    # кто запустил установщик, и «нет интерфейса» - только его собственный ответ
    # об отсутствии устройства (код 1 он даёт и при сбое netlink, а 127 - это
    # «нет в PATH», а не «нет интерфейса»). $SYS_NET_DIR может лишь ДОБАВИТЬ след:
    # sysfs показывает пространство имён того, кто монтировал /sys, и бывает
    # нечитаемым, поэтому его «нет» ничего не доказывает, а его «есть» - след.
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

# _awg_gen_switch_rewind : после смены поколения незавершённой установки вернуть
# её на шаг 3, если она ушла дальше. Шаг 3 для 3.1 гоняет гейт окружения post,
# шаги 4-6 проходят заново с новыми параметрами; шаги 1-2 (пакеты, модуль,
# sysctl) от поколения не зависят и не повторяются. На шаге 3 и раньше шаг не
# трогается: 1 и 2 обязаны выполниться.
# 🔴 Зовётся ДО записи init с новым маркером. Обратный порядок оставил бы окно:
# обрыв после записи маркера и до отката продолжил бы установку без флага уже
# на НОВОМ поколении с сохранённого шага (4-6), и смена на 3.1 миновала бы гейт
# шага 3. Обрыв в этом порядке безвреден: маркер ещё старый, повторяются лишь
# шаги 3-6.
# Те же правила для автоотката незавершённой установки (AWG_AUTO_FALLBACK) и для
# незавершённой установки 3.1, возобновлённой после шага 3: инструменты или
# модуль могли смениться между запусками, а профили 3.1 выдаются только после
# гейта post в ЭТОМ процессе (шаг 6 проверяет AWG31_POST_OK), поэтому шаг 3
# проходится заново и при необходимости откатывает на 2.0 до шага 6.
_awg_gen_switch_rewind() {
    local why=""
    if [[ "${AWG_GEN_SWITCHED:-0}" -eq 1 ]]; then
        why="Смена поколения"
    elif [[ "${AWG_AUTO_FALLBACK:-0}" -eq 1 ]]; then
        why="Автооткат на 2.0"
    elif [[ "${AWG_INSTALL_STATE_AT_START:-}" == 2 && "${AWG_PROTOCOL:-}" == "3.1" ]]; then
        why="Возобновление установки 3.1"
    elif [[ "${AWG_INSTALL_STATE_AT_START:-}" == 2 && -n "${AWG_PROTOCOL_FALLBACK:-}" ]]; then
        # Набор 2.0 автоотката проверяется на шаге 3; возобновление после него
        # (другие инструменты или модуль, перегенерация по флагам настройки)
        # иначе дошло бы до ключей шага 6 без проверки. Найдено ревью.
        why="Возобновление установки после автоотката на 2.0"
    else
        return 0
    fi
    local st=""
    [[ -f "$STATE_FILE" ]] && st=$(cat "$STATE_FILE" 2>/dev/null)
    if [[ "$st" =~ ^[0-9]+$ ]] && (( st > 3 )); then
        log "${why}: возврат с шага $st к шагу 3."
        update_state 3
    fi
}

# _awg_switch_params : полный набор параметров обфускации для нового поколения
# при смене поколения незавершённой установки. generate_awg_params берёт пресет
# только из CLI_PRESET и без него ставит default, поэтому сохранённый в init
# пресет (например mobile) одалживается вызову ВРЕМЕННЫМ присваиванием. Писать
# его в CLI_PRESET нельзя: логика --no-cps в initialize_setup читает CLI_PRESET
# как «человек явно задал пресет» и вернула бы CPS вопреки сохранённому NO_CPS=1.
# Сохранённые Jc/Jmin/Jmax не переносятся: набор генерируется заново по пресету,
# а явные --jc/--jmin/--jmax этого запуска действуют как обычно.
_awg_switch_params() {
    CLI_PRESET="${CLI_PRESET:-${AWG_PRESET:-default}}" generate_awg_params
}

# _awg_resolve_i1_pin : решить, какой I1 закреплён (AWG_I1_PIN, issue #196).
# --i1 ставит закрепление. --no-cps и явные --preset/--jc/--jmin/--jmax без --i1
# его снимают: так же они уже обходятся с NO_CPS, и так обещано в #196 (они
# перегенерируют весь набор вместе с I1). Без этих флагов держится закрепление,
# прочитанное из init. Зовётся до генерации набора, чтобы generate_awg_params
# увидел уже итоговое значение.
_awg_resolve_i1_pin() {
    if [[ "${CLI_I1_SET:-0}" -eq 1 ]]; then
        AWG_I1_PIN="${CLI_I1-}"
    elif [[ "${CLI_NO_CPS:-0}" -eq 1 || -n "${CLI_PRESET:-}" || -n "${CLI_JC:-}" \
            || -n "${CLI_JMIN:-}" || -n "${CLI_JMAX:-}" ]]; then
        if [[ -n "${AWG_I1_PIN:-}" ]]; then
            log_warn "Закреплённый через --i1 I1 (${AWG_I1_PIN}) снят: --no-cps, --preset, --mobile, --jc, --jmin и --jmax его сбрасывают. Вернуть - добавить --i1 к этой команде."
        fi
        AWG_I1_PIN=''
    fi
}

# _awg31_resolve_protocol : разрешить итоговое поколение установки и, если
# запрошена третья линия, пропустить окружение через гейт (стадия pre).
# Arg $1: состояние установки из _awg_install_state: 0 - новая, 1 - существующая
# (поколение закреплено), 2 - незавершённая (шаг 6 не пройден, профилей нет).
# Меняет глобальные AWG_PROTOCOL и AWG_GEN_SWITCHED (1 - поколение незавершённой
# установки сменено флагом). При отказе гейта или неверном значении флага
# завершает установку через die.
#
# 🔴 Вынесено в отдельную функцию не ради красоты, а ради проверяемости:
# внутри initialize_setup эта логика оказалась бы посреди четырёхсот строк и не
# имела бы ни одного теста, а она и есть защитный контур, ради которого фаза
# делалась. Здесь её зовёт bats напрямую.
# 🔴 Состояние передаётся АРГУМЕНТОМ, хотя bash отдал бы его и через
# динамическую область видимости вызывающего. Неявная связь пережила бы
# переименование переменной у вызывающего молча, и функция начала бы считать
# любую установку новой - то есть разрешать смену поколения там, где профили
# уже розданы.
_awg31_resolve_protocol() {
    local install_state="${1-}" _gen_from="${AWG_PROTOCOL:-}"
    # Только отсюда: признак смены не наследуется из окружения.
    AWG_GEN_SWITCHED=0

    # 🔴 Аргумент проверяется, а не подразумевается. [[ "$x" -eq 1 ]] на
    # пустой строке и на неизвестном слове одинаково даёт ЛОЖЬ, то есть
    # «установка новая», и запрошенное поколение перезаписало бы маркер
    # там, где профили уже розданы. Ошибка вызывающего не должна
    # превращаться в разрешение.
    case "$install_state" in
        0|1|2) : ;;
        *) die "_awg31_resolve_protocol: состояние установки должно быть 0, 1 или 2, получено '${install_state}'. Это внутренняя ошибка установщика, сообщите о ней." ;;
    esac

    if [[ "$CLI_PROTOCOL_SET" -eq 1 ]]; then
        case "$CLI_PROTOCOL" in
            2.0|3.1) : ;;
            *) die "--protocol='${CLI_PROTOCOL}': допустимы только 2.0 и 3.1. Пустое значение обычно означает пропущенный аргумент: пишите --protocol=2.0 или --protocol 2.0." ;;
        esac
        if [[ "$install_state" -eq 2 ]]; then
            # Установка не дошла до шага 6: серверного конфига, ключей и
            # профилей нет, раздавать заново нечего. Смена поколения здесь -
            # перегенерация параметров и повтор шагов с третьего, а не
            # перевыпуск чужих конфигов. Громко, но ПОСЛЕ гейта (в конце
            # функции): объявлять смену, которую гейт тут же отклонит, нельзя.
            if [[ "$CLI_PROTOCOL" != "$AWG_PROTOCOL" ]]; then
                AWG_PROTOCOL="$CLI_PROTOCOL"
                AWG_GEN_SWITCHED=1
            else
                log "Запрошенное поколение ${CLI_PROTOCOL} совпадает с поколением начатой установки."
            fi
            # Явный выбор: поколение больше не «по умолчанию», и причина
            # прежнего автоотката, если был, к нему не относится.
            AWG_PROTOCOL_SOURCE="explicit"
            AWG_PROTOCOL_FALLBACK=""
        elif [[ "$install_state" -eq 1 ]]; then
            # 🔴 Флаг НЕ меняет поколение существующей установки, и молчать об
            # этом нельзя. Смена поколения на месте - это перевыпуск ВСЕХ
            # клиентских профилей и раздача их людям заново; сделать её мимоходом
            # из флага значило бы обесценить чужие розданные конфиги без спроса.
            # Признак «существующая» - след шага 6 или живого интерфейса (см.
            # _awg_install_state), а не активность сервиса: --force поверх
            # рабочей установки тоже сюда попадает, и это верно, профили там
            # уже розданы.
            # 🔴 ОТКАЗ, А НЕ ПРЕДУПРЕЖДЕНИЕ. Продолжить с прежним поколением
            # значило бы отдать человеку НЕ ТО, что он попросил, а
            # предупреждение об этом утонуло бы в длинном логе установки.
            # Ровно та тихая подмена, от которой защищает весь остальной
            # код здесь.
            if [[ "$CLI_PROTOCOL" != "$AWG_PROTOCOL" ]]; then
                local _why _way _blk _blk_rc
                # Без init состояние 1 значит «остались следы прежней установки»,
                # а 2.0 в AWG_PROTOCOL тогда лишь прочтение отсутствующего файла:
                # ссылаться на маркер в нём значило бы описывать файл, которого нет.
                if [[ -f "$CONFIG_FILE" ]]; then
                    _why="установка помечена поколением ${AWG_PROTOCOL} (маркер AWG_PROTOCOL в $CONFIG_FILE) и уже дошла до шага 6 (есть ключи сервера, серверный конфиг, профили или живой awg0), либо этого не удалось исключить. Поколение такой установки на месте не меняется: если профили выданы, это перевыпуск ВСЕХ клиентских профилей и раздача их людям заново"
                    _way="Уберите флаг, чтобы продолжить на ${AWG_PROTOCOL}, либо удалите установку (sudo bash $0 --uninstall) и поставьте заново с --protocol=${CLI_PROTOCOL}."
                else
                    _why="файла настроек $CONFIG_FILE нет, но остались следы прежней установки (файл состояния, серверный конфиг, ключи, файлы клиентов или живой интерфейс awg0) либо их отсутствие не удалось подтвердить, и какие профили уже выданы, установщик не знает"
                    _way="Удалите установку (sudo bash $0 --uninstall) и поставьте заново с --protocol=${CLI_PROTOCOL}."
                fi
                # Совет удалить установку ради 3.1 честен, только если 3.1 здесь
                # вообще достижим. Стадия pre без побочных действий (архитектура,
                # ядро, открыт ли путь третьей линии), поэтому спросить её до
                # отказа дёшево; иначе человек снёс бы рабочий сервер, а новая
                # установка отказала бы тем же гейтом.
                if [[ "$CLI_PROTOCOL" == "3.1" ]]; then
                    _blk=$(awg31_environment_blocker pre); _blk_rc=$?
                    if [[ -n "$_blk" || "$_blk_rc" -ne 0 ]]; then
                        [[ -n "$_blk" ]] || _blk="internal_error"
                        log "Гейт окружения 3.1 (pre) при отказе для существующей установки: код причины '${_blk}', код возврата ${_blk_rc}."
                        _way="Не удаляйте установку ради 3.1: $(_awg31_blocker_message "$_blk")"
                    fi
                fi
                die "--protocol=${CLI_PROTOCOL} на этом сервере выполнить нельзя: ${_why}. ${_way}"
            else
                log "Запрошенное поколение ${CLI_PROTOCOL} совпадает с поколением установки."
                # Совпадающий флаг - тоже явный выбор: итог не должен называть
                # такое поколение «по умолчанию» или «автооткатом».
                AWG_PROTOCOL_SOURCE="explicit"
                AWG_PROTOCOL_FALLBACK=""
            fi
        else
            AWG_PROTOCOL="$CLI_PROTOCOL"
            AWG_PROTOCOL_SOURCE="explicit"
            AWG_PROTOCOL_FALLBACK=""
            log "Поколение для новой установки задано флагом: ${AWG_PROTOCOL}."
        fi
    elif [[ "$install_state" -eq 0 ]]; then
        # Состояния 1 и 2 без флага держат поколение, прочитанное
        # awg_installed_protocol: возобновление после перезагрузки флаг не
        # повторяет, и начатая установка 3.1 молча стала бы поколением по
        # умолчанию.
        # 🔴 Дефолт НОВОЙ установки и правило чтения маркера - РАЗНЫЕ вещи, и
        # держать их одной строкой нельзя. awg_installed_protocol обязан вечно
        # читать отсутствие маркера как 2.0: так помечены все установки,
        # сделанные до появления маркера, и менять это значило бы задним числом
        # объявить их третьей линией. Дефолт же новой установки - 3.1 с v6.0.0.
        AWG_PROTOCOL="$PROTOCOL_DEFAULT"
        AWG_PROTOCOL_SOURCE="default"
        AWG_PROTOCOL_FALLBACK=""
    fi
    # Состояния 1 и 2 без флага держат происхождение и причину отката из init
    # (их проверил initialize_setup). Пустое происхождение при маркере 3.1 -
    # автооткат запрещён: не зная, выбирал ли человек 3.1, понижать нельзя.

    # ── Гейт окружения, стадия pre ───────────────────────────────────────────
    # Зовётся ТОЛЬКО при запросе третьей линии. На обычной установке 2.0 гейт не
    # нужен и вреден: он запустил бы пробу инструментов и мог бы отказать
    # человеку, которому третья линия не сдалась вовсе.
    # Стадия pre зовётся на шаге 0 - раньше установки пакетов, правки sysctl и
    # перезагрузок. (Каталог, лог и файл блокировки к этому моменту уже созданы:
    # это наши рабочие файлы, а не изменения системы. Поправка стороннего ревью
    # 9 sep: прежняя формулировка «до первого изменения системы» была шире
    # правды.)
    if [[ "$AWG_PROTOCOL" == "3.1" ]]; then
        local _awg31_blocker _awg31_rc
        _awg31_blocker=$(awg31_environment_blocker pre); _awg31_rc=$?
        # ── Автооткат на 2.0, стадия pre ──
        # Только если 3.1 НЕ выбирали (умолчание), установка новая или не дошла
        # до шага 6 (профилей нет - понижать нечего) и причина из известного
        # набора, а гейт ответил штатно. Явный --protocol=3.1, существующая
        # установка, пустое происхождение, сбой гейта - отказ ниже, как раньше.
        # Параметры на шаге 0 ещё не сгенерированы (новая установка) либо будут
        # перегенерированы с сохранёнными J (незавершённая, AWG_AUTO_FALLBACK).
        if (( _awg31_rc == 0 )) && [[ "${AWG_PROTOCOL_SOURCE:-}" == "default" ]] \
           && [[ "$install_state" -eq 0 || "$install_state" -eq 2 ]] \
           && _awg31_code_in "$_awg31_blocker" "$AWG31_FALLBACK_PRE_CODES"; then
            log "Гейт окружения 3.1 (pre): код причины '${_awg31_blocker}', поколение не выбирали - автооткат на 2.0."
            _awg31_announce_fallback "$_awg31_blocker"
            AWG_PROTOCOL="2.0"
            AWG_PROTOCOL_FALLBACK="$_awg31_blocker"
            if [[ "$install_state" -eq 2 ]]; then AWG_AUTO_FALLBACK=1; fi
            return 0
        fi
        # Существующая установка (профили могли быть выданы): совет «--protocol=2.0»
        # резолвер ей отвергнет, поэтому отказ строится отдельно - причина, лечение,
        # удаление последним выходом, а сбой самого гейта не повод удалять.
        if [[ "$install_state" -eq 1 ]] && [[ -n "$_awg31_blocker" || "$_awg31_rc" -ne 0 ]]; then
            log "Гейт окружения 3.1 (pre) для существующей установки: код причины '${_awg31_blocker:-нет}', код возврата ${_awg31_rc}."
            die "$(_awg31_existing_refusal "$_awg31_blocker" "$_awg31_rc")"
        fi
        if [[ -n "$_awg31_blocker" ]]; then
            log "Гейт окружения 3.1 (pre): код причины '${_awg31_blocker}', код возврата ${_awg31_rc}."
            die "$(_awg31_blocker_message "$_awg31_blocker")"
        fi
        # 🔴 ГЕЙТ, КОТОРЫЙ НЕ СМОГ ОТВЕТИТЬ, - ЭТО НЕ РАЗРЕШЕНИЕ. Пустой вывод
        # означает «третья линия допустима», и одного взгляда на вывод мало:
        # сорвавшийся вызов тоже не печатает ничего, и его молчание прочиталось
        # бы как «да». Поэтому статус проверяется отдельно от вывода. Найдено
        # сторонним ревью 9 sep 2026.
        if (( _awg31_rc != 0 )); then
            die "Гейт окружения не смог проверить пригодность машины для профиля AmneziaWG 3.1 (код возврата ${_awg31_rc}, причина не названа). Не зная ответа, третью линию не выпускаем. Поставьте с --protocol=2.0 и сообщите об этом."
        fi
    fi

    # Уведомление о поколении по умолчанию - до записи init и до шага 1, без
    # вопроса и без паузы (решение владельца 27 sep): у кого роутер или старый
    # клиент, тот успевает прервать до изменений системы.
    if [[ "$install_state" -eq 0 && "$AWG_PROTOCOL" == "3.1" && "${AWG_PROTOCOL_SOURCE:-}" == "default" ]]; then
        log_warn "Поколение по умолчанию - AmneziaWG 3.1 (если инструменты или модуль его не потянут, установщик поставит 2.0 или остановится и объяснит почему). Если среди клиентов роутер без поддержки 3.1 в прошивке (стоковый Keenetic, OpenWrt со старым пакетом amneziawg), стабильный Hiddify или необновлённые приложения - прервите сейчас (Ctrl+C) и запустите с --protocol=2.0."
    fi

    if (( AWG_GEN_SWITCHED )); then
        log_warn "Установка не завершена (шаг 6 ещё ничего не создал: ни ключей сервера, ни профилей): поколение меняется ${_gen_from} -> ${AWG_PROTOCOL} по флагу --protocol. Параметры обфускации будут сгенерированы заново, установка продолжится с шага 3 (или с более раннего, если до него не дошла)."
    fi
}

check_free_space() {
    log "Проверка места..."
    local req=2048
    local avail
    avail=$(df -m / | awk 'NR==2 {print $4}')
    if [[ -z "$avail" ]]; then
        log_warn "Не удалось определить свободное место."
        return 0
    fi
    if [ "$avail" -lt "$req" ]; then
        log_warn "Доступно $avail МБ. Рекомендуется >= $req МБ."
        if [[ "$AUTO_YES" -eq 0 ]]; then
            read -rp "Продолжить? [y/N]: " confirm < /dev/tty
            if ! [[ "$confirm" =~ ^[[:space:]]*[Yy]([Ee][Ss])?[[:space:]]*$ ]]; then die "Отмена."; fi
        else
            log "Продолжаем с $avail МБ (--yes)."
        fi
    else
        log "Свободно: $avail МБ (OK)"
    fi
}

check_port_availability() {
    local port=$1
    log "Проверка порта $port..."
    local proc
    proc=$(ss -lunp | grep ":${port} ")
    if [[ -n "$proc" ]]; then
        log_error "Порт ${port}/udp уже используется! Процесс: $proc"
        return 1
    else
        log "Порт $port/udp свободен."
        return 0
    fi
}

install_packages() {
    local packages=("$@")
    local to_install=()
    local pkg
    log "Проверка пакетов: ${packages[*]}..."
    for pkg in "${packages[@]}"; do
        if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed"; then
            to_install+=("$pkg")
        fi
    done
    if [ ${#to_install[@]} -eq 0 ]; then
        log "Все пакеты уже установлены."
        return 0
    fi
    log "Установка: ${to_install[*]}..."
    if [[ "${_APT_UPDATED:-0}" -eq 0 ]]; then
        # C4: жёсткая ошибка apt_update_tolerant (GPG / сеть на binary-репо / OOM) -
        # это НЕ source-шум, а реальный сбой; продолжать на устаревшем кэше нельзя
        # (контракт стр.138, как у вызовов 1975/2108). die завершает установку, так
        # что _APT_UPDATED=1 проставляется только при успехе - иначе повторный
        # install_packages в этой сессии молча пропустил бы update.
        apt_update_tolerant || die "Ошибка apt update."
        _APT_UPDATED=1
    fi
    # Вывод apt копируется во временный файл: при отказе его хвост уходит в
    # журнал установки, иначе там остаётся одно «Ошибка установки пакетов», а
    # причина (сеть, зависимости, dpkg) только на экране (I#368). Когда вывод
    # идёт не в терминал, apt пишет WARNING про нестабильный CLI: опция
    # Disable-Script-Warning его убирает, иначе он был бы на каждой установке.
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
            { echo "--- apt install (код $_arc), последние 40 строк вывода ---"; tail -n 40 "$_aout"; } >> "$LOG_FILE" 2>/dev/null || true
        else
            log_warn "Не удалось создать временный файл: вывод apt в журнал не попал, он только на экране выше."
        fi
        # Запасной путь (только на пути PPA/DKMS шага 2, флаг _AWG_KMOD_T1).
        # Включается по ФАКТУ: пакет amneziawg-dkms в dpkg есть (распакован или
        # недонастроен), а не «был в списке запрошенных» - донастройка может
        # упасть и на установке другого пакета. Типичные причины: ядро 7.0.0-38
        # и новее (исходник модуля из PPA не учитывает бэкпорт udp_tunnel,
        # помощник накладывает правку #218), либо после in-place upgrade с 24.04
        # остались заголовки 6.8 под gcc-13 (v5.13.0). Помощник правит исходник
        # и собирает модуль (--repair); код 1 - у текущего ядра модуль есть, а у
        # другого нет (сценарий v5.13.0), установка продолжается с
        # предупреждением. Донастройку делает --finish: он не даст сделать
        # загрузочным недонастроенное ядро без модуля. Потом проверка, что
        # каждый запрошенный пакет действительно стоит: успешная донастройка
        # этого не доказывает (apt мог упасть до скачивания).
        if [[ "${_AWG_KMOD_T1:-0}" -eq 1 && -x "$AWG_ENSURE_HELPER" ]] \
                && _pkg_present amneziawg-dkms; then
            log_warn "apt install не завершился - восстанавливаю модуль AmneziaWG (исходник и сборка)..."
            local _hout _hrc _frc=1 _bad _stuck _lost
            if _hout="$(mktemp)"; then
                _install_temp_files+=("$_hout")
            else
                log_warn "Не удалось создать временный файл: точную причину отказа модуля назвать не получится."
                _hout=/dev/null
            fi
            "$AWG_ENSURE_HELPER" --repair 2>&1 | tee "$_hout"
            _hrc=${PIPESTATUS[0]}
            if [[ "$_hrc" -le 1 ]]; then
                "$AWG_ENSURE_HELPER" --finish 2>&1 | tee -a "$_hout"
                _frc=${PIPESTATUS[0]}
            fi
            # Вывод помощника - и в журнал установки: на экране он уедет вверх.
            if [[ "$_hout" != /dev/null ]]; then
                { echo "--- amneziawg-ensure-module ---"; cat "$_hout"; } >> "$LOG_FILE" 2>/dev/null || true
            fi
            _bad=$(sed -n 's/.*kernel \([^ :]*\): NOT built.*/\1/p' "$_hout" 2>/dev/null | sort -u | tr '\n' ' ')
            if [[ "$_hrc" -eq 1 ]]; then
                if [[ -n "$_bad" ]]; then
                    log_warn "Модуль собран для текущего ядра, но не для: ${_bad}- после перезагрузки в такое ядро туннеля не будет."
                elif [[ "$_hout" == /dev/null ]]; then
                    log_warn "Модуль для текущего ядра есть, но помощник сообщил о сбое, подробности выше."
                else
                    log_warn "Модуль для текущего ядра есть, но помощник сообщил о сбое (правка исходника или depmod), подробности выше: будущее обновление ядра может снова не собрать модуль."
                fi
            fi
            if [[ "$_hrc" -le 1 && "$_frc" -eq 0 ]] && _pkgs_installed_ok "${to_install[@]}"; then
                log "Модуль собран для $(uname -r), пакеты донастроены."
                # То, что не мешает донастройке, но важно перед перезагрузкой.
                grep -E 'already configured kernel\(s\) without|headers link .* is broken' "$_hout" 2>/dev/null \
                    | while IFS= read -r _line; do _line=${_line#\[*\] }; log_warn "Перед перезагрузкой: ${_line#\[*\] }"; done
                log "Пакеты установлены."
                return 0
            fi
            # The known issue is the reason only when the running kernel got no
            # module (exit 2); otherwise something else stopped the install.
            _bad=$(sed -n 's/.*kernel \([^ :]*\): NOT built \[known-issue:kernel-70-udp-tunnel\].*/\1/p' "$_hout" 2>/dev/null | sort -u | tr '\n' ' ')
            _stuck=$(sed -n 's/.*unfinished kernel(s) without the AmneziaWG module: //p' "$_hout" 2>/dev/null | tail -n 1)
            if [[ "$_hrc" -le 1 && "$_frc" -ne 0 && -n "$_stuck" ]]; then
                die "Пакеты не донастроены: донастройка сделала бы загрузочным ядро без модуля AmneziaWG (${_stuck}). Если заголовков этого ядра нет, поставьте их (linux-headers-<версия>), если стоят - причина сборки в строках выше; затем запустите: sudo bash $0 --repair-module, либо удалите это ядро."
            fi
            # Донастройка прошла, но сняла модуль у других ядер, и он не
            # вернулся, или проход сборки после неё не удался.
            _lost=$(sed -n 's/.*ERROR: packages are configured, but //p' "$_hout" 2>/dev/null | tail -n 1)
            if [[ "$_hrc" -le 1 && "$_frc" -ne 0 && -n "$_lost" ]]; then
                die "Пакеты донастроены, но восстановление модуля AmneziaWG после донастройки не завершено (${_lost%%;*}). Причина в строках выше; запустите: sudo bash $0 --repair-module"
            fi
            if [[ "$_hrc" -eq 2 && -n "$_bad" ]]; then
                die "Модуль AmneziaWG не собрался под ядро ${_bad% }: в ядре изменилась функция setup_udp_tunnel_sock, а этот исходник модуля её не учитывает. Правка, которую накладывает помощник, к нему не применилась; почему - в строках source выше (исходник отличается от проверенного, правка отключена через --revert или не наложилась). Что можно сделать: ядро без этого изменения (на Ubuntu 24.04 - обычное linux-generic вместо HWE) или исправленный модуль в PPA. Подробности: ADVANCED.md, раздел kernel-70-backport-adv."
            fi
        fi
        die "Ошибка установки пакетов."
    fi
    log "Пакеты установлены."
}

cleanup_apt() {
    log "Очистка apt..."
    apt-get clean || log_warn "Ошибка apt-get clean"
    rm -rf /var/lib/apt/lists/* || log_warn "Ошибка rm /var/lib/apt/lists/*"
    log "Кэш apt очищен."
}

configure_ipv6() {
    if [[ "$CLI_DISABLE_IPV6" != "default" ]]; then
        DISABLE_IPV6=$CLI_DISABLE_IPV6
        log "IPv6 из CLI: $DISABLE_IPV6"
    elif [[ "$AUTO_YES" -eq 1 ]]; then
        DISABLE_IPV6=1
        log "IPv6 отключен (--yes, по умолчанию)."
    else
        read -rp "Отключить IPv6 (рекомендуется)? [Y/n]: " dis_ipv6 < /dev/tty
        if [[ "$dis_ipv6" =~ ^[Nn]$ ]]; then
            DISABLE_IPV6=0
        else
            DISABLE_IPV6=1
        fi
    fi
    export DISABLE_IPV6
    log "Отключение IPv6: $(if [ "$DISABLE_IPV6" -eq 1 ]; then echo 'Да'; else echo 'Нет'; fi)"
}

# Debian с ifupdown: если в /etc/network/interfaces, interfaces.d или в файлах,
# подключённых через source и source-directory, есть секция `iface ... inet6`
# (её пишет cloud-init, когда хостер выдаёт IPv6, например Hetzner), то
# disable_ipv6=1 ломает сеть при загрузке: ifup падает на «IPv6 is disabled on
# this device», networking.service уходит в failed и останавливает dhcpcd, и
# когда истечёт аренда DHCP, сервер пропадает из сети (замер Hetzner Debian 13).
# Поэтому здесь IPv6 на хосте оставляю включённым даже при --disallow-ipv6.
# Netplan и systemd-networkd сюда не относятся, их файлов функция не читает.
# Аргументы (для тестов): каталог настроек сети, каталог sysctl.d и файл sysctl.conf.
guard_ifupdown_ipv6() {
    local netdir="${1:-/etc/network}" sysdir="${2:-/etc/sysctl.d}" sysconf="${3:-/etc/sysctl.conf}"
    local f hit="" kw arg rest sf cleaned="" i=0 n=0 rc joined
    local -a files=() words=()
    local -A seen=()
    [[ "${DISABLE_IPV6:-1}" -eq 1 ]] || return 0
    files=("$netdir/interfaces" "$netdir"/interfaces.d/*)
    # Обход файлов с подключёнными через source и source-directory, в том
    # числе вложенными. Относительный путь пробую от каталога настроек сети и от
    # каталога подключающего файла: лишний файл безопасен, пропущенный нет.
    # Повторы пропускаю; предел 256 файлов защищает от разрастания очереди.
    while (( i < ${#files[@]} && n < 256 )); do
        f="${files[i]}"
        i=$((i + 1))
        [[ -f "$f" ]] || continue
        [[ -z "${seen[$f]:-}" ]] || continue
        seen[$f]=1
        n=$((n + 1))
        rc=0
        # interfaces(5): строка, которая кончается обратной косой чертой,
        # продолжается следующей. Склеиваю такие строки до разбора, иначе IPv6
        # во второй физической строке (source, iface, address) остался бы незамеченным.
        # Как в ifupdown (проверено ifquery на Debian 13): комментарий не
        # продолжается, склейка идёт без пробела. $!N и ta вместо N и ba: на
        # последней строке склеивать нечего, а с POSIXLY_CORRECT голый N в конце
        # файла выбросил бы саму строку.
        joined=$(sed ':a;/^[[:space:]]*#/b;/\\$/{$!N;s/\\\n//;ta}' "$f" 2>/dev/null) || rc=2
        [[ "$rc" -ne 0 ]] || grep -qE '^[[:space:]]*(iface[[:space:]]+[^[:space:]]+[[:space:]]+inet6([[:space:]]|$)|(address|gateway)[[:space:]]+[0-9A-Fa-f]*:[0-9A-Fa-f:.]*(/[0-9]+)?([[:space:]]|$)|(pre-up|up|post-up)[[:space:]](.*[^[:alnum:]_.-])?ip[[:space:]]+([^[:space:]]+[[:space:]]+)*(-6|-f[a-z]*[[:space:]]+inet6|--family[[:space:]]+inet6)([[:space:]]|$)|(pre-up|up|post-up)[[:space:]].*(::|([0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}))' <<< "$joined" || rc=$?
        if [[ "$rc" -eq 0 ]]; then
            hit="$f"
            break
        elif [[ "$rc" -gt 1 ]]; then
            # Не смог прочитать - считаю, что IPv6 там есть: ошибка в эту сторону безопасна.
            hit="$f"
            log_warn "Не удалось прочитать $f при поиске настроек IPv6, считаю, что IPv6 там настроен."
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
    # Упёрся в предел и не дочитал - считаю, что IPv6 настроен: ошибка в эту
    # сторону безопасна, в обратную сервер теряет сеть.
    if [[ -z "$hit" && "$n" -ge 256 && "$i" -lt "${#files[@]}" ]]; then
        hit="$netdir"
        log_warn "Настроек сети слишком много (больше 256 файлов), не все просмотрены при поиске IPv6, считаю, что IPv6 настроен."
    fi
    [[ -n "$hit" ]] || { log_debug "ifupdown: настроек IPv6 не нашёл, просмотрено файлов: $n"; return 0; }
    DISABLE_IPV6=0
    export DISABLE_IPV6
    log_warn "В $hit настроен IPv6 (секция iface ... inet6, IPv6-адрес или команда ip -6). С выключенным IPv6 networking.service при загрузке падает, и сервер теряет сеть: сразу или когда кончится аренда адреса DHCP. Поэтому IPv6 остаётся включённым, как с --allow-ipv6. Входящие по IPv6, кроме SSH и порта VPN, закрывает UFW установщика, с --no-tweaks это задача вашего файрвола. Чтобы выключить IPv6 совсем, уберите из настроек сети IPv6 (секции inet6, IPv6-адреса, команды ip -6) и запустите установщик с --force --disallow-ipv6."
    # Шаг 1 прошлого запуска мог уже записать выключение IPv6 (старые версии
    # писали его и в /etc/sysctl.conf). При продолжении установки шаг 1 не
    # повторится, поэтому строки убираю здесь.
    for sf in "$sysdir/99-amneziawg-security.conf" "$sysdir/99-amneziawg-forwarding.conf" "$sysconf"; do
        [[ -f "$sf" ]] || continue
        grep -qE '^net\.ipv6\.conf\.(all|default|lo)\.disable_ipv6[[:space:]]*=[[:space:]]*1[[:space:]]*$' "$sf" || continue
        if sed -i --follow-symlinks -E '/^net\.ipv6\.conf\.(all|default|lo)\.disable_ipv6[[:space:]]*=[[:space:]]*1[[:space:]]*$/d' "$sf"; then
            cleaned+="${cleaned:+, }$sf"
        else
            die "Не удалось убрать выключение IPv6 из $sf: с ним сервер после перезагрузки потеряет сеть. Удалите из файла строки net.ipv6.conf.*.disable_ipv6 = 1 и запустите установщик снова."
        fi
    done
    [[ -z "$cleaned" ]] || log_warn "Убрал выключение IPv6, оставшееся от прошлого запуска, из: $cleaned. Перезагрузите сервер после установки: до перезагрузки сеть работает в урезанном виде, DHCP-клиент мог быть остановлен."
}

# Определение наличия native IPv6 на VPS.
# Native IPv6 = глобально маршрутизируемый адрес (НЕ ULA fc00::/7, НЕ link-local
# fe80::) И наличие IPv6 default-маршрута. Любого из условий по отдельности мало:
#   - global-адрес без default route -> нет выхода в IPv6-интернет (клиент с ::/0
#     получит black-hole);
#   - ULA (fddd::/...) для `ip` имеет scope global, но в интернет не маршрутизируется.
# Эхо 1 только когда выполнены оба условия, иначе 0.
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
    # Префикс стока IPv6 режима 2 (AWG_V6_SINK_PREFIX в awg_common.sh; библиотеки
    # на шаге 0 ещё нет, совпадение копий сверяет тест). Подсеть туннеля внутри него
    # сделала бы настоящие адреса клиентов неотличимыми от стока.
    local sink_prefix="fddd:2c4:2c4:ffff"
    if [[ "$ALLOW_IPV6_TUNNEL" -eq 1 ]]; then
        local _v6p="${IPV6_SUBNET%%::*}"
        _v6p="${_v6p,,}"
        if [[ "$_v6p" == "$sink_prefix" || "$_v6p" == "${sink_prefix}:"* ]]; then
            # Сервер, который УЖЕ стоит в этом префиксе и раздал клиентов, не
            # останавливаем: сменить подсеть при живых пирах нельзя (их IPv6
            # остались бы в старой), а проверки смены IPv6-подсети, как у IPv4,
            # нет. Повторный запуск тут ничего не ухудшит, поэтому предупреждение.
            # «Уже стоит» значит ровно тот же адрес сервера (префикс и длина), что
            # дала бы эта подсеть: любая другая подсеть, даже внутри стока, - это
            # новая смена, и её останавливаем, как на чистом сервере.
            # Address разбирается без конвейера: grep -m1 под pipefail мог бы
            # оборвать писателя и потерять найденный адрес.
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
                log_warn "IPV6_SUBNET ($IPV6_SUBNET) пересекается с префиксом ${sink_prefix}::/64 режима маршрутизации 2: настоящие IPv6 клиентов похожи на сток, regen и modify могут их убрать, новые клиенты с IPv6 не создадутся. Менять подсеть при выданных клиентах нельзя; чистый путь - --uninstall и установка с другой ULA-подсетью."
            else
                die "IPV6_SUBNET ($IPV6_SUBNET) пересекается с префиксом ${sink_prefix}::/64, который установщик держит для режима маршрутизации 2. Задайте другую ULA-подсеть в $CONFIG_FILE."
            fi
        fi
    fi
    # IPv6-туннель требует включённого IPv6 на хосте. Снимаю --disallow-ipv6 И
    # активно включаю IPv6 в рантайме ДО detection/render: при upgrade с дефолтной
    # прошлой установки (IPv6 был выключен в рантайме) ядро скрывает все IPv6-адреса,
    # поэтому detect_native_ipv6 дал бы false-negative, а клиент отрендерился бы с
    # IPv6 Address при выключенном в ядре IPv6 (awg-quick restart может упасть).
    if [[ "$ALLOW_IPV6_TUNNEL" -eq 1 ]]; then
        if [[ "$DISABLE_IPV6" -eq 1 ]]; then
            log_warn "--allow-ipv6-tunnel requires host IPv6 forwarding; overriding --disallow-ipv6 (DISABLE_IPV6=0)"
            DISABLE_IPV6=0
        fi
        sysctl -w net.ipv6.conf.all.disable_ipv6=0 >/dev/null 2>&1 || true
        sysctl -w net.ipv6.conf.default.disable_ipv6=0 >/dev/null 2>&1 || true
        sysctl -w net.ipv6.conf.lo.disable_ipv6=0 >/dev/null 2>&1 || true
    fi
    # Native IPv6 определяю ПОСЛЕ runtime-включения (кэширую в init для client render Phase 4).
    SERVER_HAS_NATIVE_IPV6=$(detect_native_ipv6)
    if [[ "$ALLOW_IPV6_TUNNEL" -eq 1 && "$SERVER_HAS_NATIVE_IPV6" -eq 0 ]]; then
        log_warn "Native IPv6 не обнаружен на VPS - туннель IPv6 будет работать peer-to-peer без выхода в IPv6-интернет."
    fi
    export ALLOW_IPV6_TUNNEL IPV6_SUBNET SERVER_HAS_NATIVE_IPV6 DISABLE_IPV6
}

# Безопасная загрузка конфигурации (whitelist-парсер, без source/eval)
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
                    # Строка CLIENT_DNS, которую разбор не узнал, называется: иначе новые
                    # клиенты молча получали бы DNS по умолчанию.
                    if [[ "${key^^}" == CLIENT_DNS ]]; then log_warn "Строка CLIENT_DNS в $config_file не разобрана: '$line'. Нужен вид export CLIENT_DNS='10.9.9.1' без отступа и без пробелов вокруг =. Новые клиенты получат DNS по умолчанию."; fi
                    # То же для CLIENT_IPV6_DIRECT: иначе строка, которой ключ выключают, молча
                    # не читалась бы, и IPv6 клиентов шёл бы мимо туннеля дальше.
                    if [[ "${key^^}" == CLIENT_IPV6_DIRECT ]]; then log_warn "Строка CLIENT_IPV6_DIRECT в $config_file не разобрана: '$line'. Нужен вид export CLIENT_IPV6_DIRECT=1 (или =0) без отступа и без пробелов вокруг =."; fi
                    ;;
            esac
        elif [[ "${line^^}" == *CLIENT_DNS* ]]; then
            log_warn "Строка CLIENT_DNS в $config_file не разобрана: '$line'. Нужен вид export CLIENT_DNS='10.9.9.1' без отступа и без пробелов вокруг =. Новые клиенты получат DNS по умолчанию."
        elif [[ "${line^^}" == *CLIENT_IPV6_DIRECT* ]]; then
            log_warn "Строка CLIENT_IPV6_DIRECT в $config_file не разобрана: '$line'. Нужен вид export CLIENT_IPV6_DIRECT=1 (или =0) без отступа и без пробелов вокруг =."
        fi
    done < "$config_file"
}

# Чтение одного ключа из конфига (для точечных запросов)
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

# awg_installed_protocol : поколение УСТАНОВКИ по маркеру AWG_PROTOCOL из
# awgsetup_cfg.init (файл уже загружен safe_load_config). Печатает '2.0' или '3.1'.
# 🔴 Отсутствие поля - это 2.0, а не «не знаю»: так выглядят все установки,
# сделанные до появления маркера, и любой другой ответ мог бы молча сменить им
# поколение. Любое другое значение - отказ (код 1) БЕЗ вывода и без тихого
# дефолта: испорченный маркер на сервере третьей линии иначе (когда regen начнёт
# учитывать маркер) заставил бы regen выдать профили второй, которые молча не
# подключаются. Текст ошибки печатает
# вызывающий: тело функции одинаково во всех четырёх копиях (RU/EN, общая
# библиотека/установщик), и тест паритета это проверяет.
# Необязательный аргумент - путь к init. С ним файл проверяется fail-closed
# одним anchored-grep без конвейера (конвейер под pipefail на большом файле
# получал SIGPIPE и выключал сторожа): строка вида «AWG_PROTOCOL =» в любом
# регистре при пустом значении (поле не разобралось: сдвиг, пробелы вокруг
# «=», сломанные кавычки; либо записано пустым) - это порча маркера, а не его
# отсутствие; две и больше таких строк - тоже порча (какая из них истинная,
# угадать нельзя). В обоих случаях отказ, иначе испорченный маркер тихо стал
# бы «2.0».
# 🔴 BOM в начале файла образец допускает СОЗНАТЕЛЬНО: safe_load_config такую
# строку разбирает, значит и сторож обязан её видеть. Без этого испорченный
# маркер под BOM (файл, побывавший в редакторе Windows) не совпадал с образцом,
# сторож считал маркер отсутствующим и отвечал «2.0» - то есть ровно та тихая
# подмена, против которой он и написан. По той же причине не совпадала вторая
# строка при BOM у первой, и дубль проходил как одиночный маркер.
# 🔴 Код возврата grep различается: 1 - совпадений нет (норма), 2 и выше - отказ
# самого grep (обычный файл не читается). Прежняя форма
# «|| n=0» уравнивала их и превращала отказ в «маркера нет», то есть в
# уверенное «2.0». Ошибка чтения теперь тоже отказ.
# 🔴 grep получает только обычный файл (-f): на FIFO он ждал бы писателя вечно,
# на /dev/zero читал бы бесконечно. Отсутствующий путь и необычный файл на месте
# init до grep не доходят и читаются как «маркера нет», поэтому -f убирать нельзя.
# В manage такой init до функции не доходит: check_dependencies отказывает раньше.
# Установщик на шаге 0 считает его отсутствующим и вызывает функцию с тем же
# путём; ответ «2.0» без зависания даёт ему именно проверка -f.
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

# 0 выключает junk-пакеты: модуль ядра (src/send.c) и amneziawg-go при Jc = 0
# их просто не шлют. Ведущие нули запрещены: '08' в арифметике читается как
# восьмеричное и роняет проверку, а '01' уходило в конфиг как есть.
# Потолок 122, а не 128: amneziawg-go шлёт junk-пакеты, I1-I5 и пакет рукопожатия
# одной пачкой из 128 пакетов и при переполнении падает на первом рукопожатии
# (amneziawg-go#111, подробно у awg_jc_go_overflow в awg_common.sh). 122 оставляет
# место под все пять I.
validate_jc_value() {
    local v="$1"
    [[ "$v" =~ ^(0|[1-9][0-9]{0,2})$ ]] && [[ "$v" -le 122 ]]
}

# _awg_saved_jc_guard : незавершённая первая установка, в init которой лежит Jc
# больше 122 (его сохранила версия, где потолок был 128). Профилей ещё нет,
# поэтому такой набор до конца не доводим, а останавливаемся и называем
# исправление: клиенты на amneziawg-go с ним падают. Не трогает завершённую
# установку (её источник - живой awg0.conf, о нём предупредит валидатор шага 6),
# явные --jc и --preset этого запуска (набор задаёт генератор, а --jc проверяет
# validate_jc_value), смену поколения (J генерируются заново) и не число.
# --jmin/--jmax тоже перегенерируют набор, и Jc приходит из пресета, а не из init;
# но при автооткате _awg_fallback_params переносит сохранённый Jc через CLI_JC,
# поэтому там они от проверки не освобождают. Состояние 1 (любой след шага 6 или
# сомнение) сюда не попадает намеренно: профили, возможно, уже выданы, и
# остановка с требованием нового --jc перегенерировала бы весь набор под ними.
# Там остаётся предупреждение валидатора шага 6 и рендера профилей.
_awg_saved_jc_guard() {
    [[ "${AWG_INSTALL_STATE_AT_START:-}" == 2 ]] || return 0
    [[ -z "${CLI_JC:-}" && -z "${CLI_PRESET:-}" && "${AWG_GEN_SWITCHED:-0}" != 1 ]] || return 0
    if [[ -n "${CLI_JMIN:-}${CLI_JMAX:-}" && "${AWG_AUTO_FALLBACK:-0}" != 1 ]]; then return 0; fi
    # Пробелы снимаем: строка init может нести хвостовой пробел, а в конфиг
    # значение уходит и с ним, и валидатор его срежет.
    local j="${AWG_Jc:-}"
    j="${j//[[:space:]]/}"
    [[ "$j" =~ ^[0-9]+$ ]] || return 0
    j="${j#"${j%%[!0]*}"}"
    validate_jc_value "${j:-0}" && return 0
    die "В $CONFIG_FILE сохранён Jc=$AWG_Jc, а установка ещё не завершена. Потолок Jc теперь 122: вместе с I1-I5 больший Jc может переполнить пачку из 128 пакетов, и клиенты на amneziawg-go падают на первом рукопожатии (amneziawg-go#111). Запустите установщик с безопасным значением, например --jc=6, или с --preset=default: профилей ещё нет, и новый набор никого не отключит."
}

validate_junk_size() {
    local v="$1"
    [[ "$v" =~ ^[0-9]+$ ]] && [[ "$v" -ge 0 ]] && [[ "$v" -le 1280 ]]
}

validate_port() {
    local port="$1"
    # ^[1-9][0-9]{0,4}$ запрещает ведущие нули ('0080' иначе трактуется как octal
    # в арифметике и проскакивает проверку диапазона) и ограничивает длину: без
    # лимита 64-битная арифметика (( )) переполняется и 2^64+51820 проходил бы
    # range-check. Сравнение - на чистом decimal.
    if ! [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )); then
        die "Некорректный порт: '$port'. Допустимый диапазон: 1-65535."
    fi
}

validate_subnet() {
    local subnet="$1" o
    # Самодостаточно (шаг 0, ДО загрузки awg_common.sh): не используем _valid_ipv4/
    # _cidr_bounds. Октеты без ведущих нулей ('010...' иначе трактуется как octal).
    if ! [[ "$subnet" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})/([0-9]{1,2})$ ]]; then
        die "Некорректная подсеть: '$subnet'. Ожидается CIDR /16-/30, напр. 10.9.0.0/16."
    fi
    local a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}" c="${BASH_REMATCH[3]}" d="${BASH_REMATCH[4]}" prefix="${BASH_REMATCH[5]}"
    for o in "$a" "$b" "$c" "$d"; do
        (( 10#$o <= 255 )) || die "Некорректная подсеть: '$subnet'. Октет вне диапазона 0-255."
    done
    (( 10#$prefix >= 16 && 10#$prefix <= 30 )) || die "Некорректная подсеть: '$subnet'. Поддерживается только маска /16-/30."
    # Инлайн-арифметика: адрес обязан быть network или network+1.
    local ip=$(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))
    local mask=$(( (0xFFFFFFFF << (32 - 10#$prefix)) & 0xFFFFFFFF ))
    local network=$(( ip & mask ))
    local n1=$(( network + 1 ))
    local srv="$(( (n1 >> 24) & 255 )).$(( (n1 >> 16) & 255 )).$(( (n1 >> 8) & 255 )).$(( n1 & 255 ))"
    if (( ip != network && ip != n1 )); then
        die "Некорректная подсеть: '$subnet'. Адрес сервера должен быть ${srv} (network+1) или укажите сеть."
    fi
    # Нормализация глобала к <network+1>/<prefix> (сервер = network+1).
    AWG_TUNNEL_SUBNET="${srv}/${prefix}"
}

# Сеть туннеля из CIDR-строки (<network+1>/<prefix> -> <network>/<prefix>).
# Нужен изоляции клиентов (issue #178): при отключённой изоляции в AllowedIPs
# клиентов уходит именно network-адрес. Самодостаточно (шаг 0, ДО загрузки
# awg_common.sh): не используем _cidr_bounds/_int_to_ipv4.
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

# Явный выбор изоляции клиентов (issue #178). Приоритет:
# CLI-флаг > сохранённый конфиг > интерактивный вопрос (только первый запуск,
# без --yes) > 1 (изолированно). Старый конфиг без ключа = 1: до этой фичи
# split-режимы были изолированы де-факто, поведение сохраняется.
configure_client_isolation() {
    case "$CLI_ISOLATION" in
        on)  CLIENT_ISOLATION=1; log "Изоляция клиентов из CLI: включена." ;;
        off) CLIENT_ISOLATION=0; log "Изоляция клиентов из CLI: отключена." ;;
        default)
            if [[ -n "${CLIENT_ISOLATION:-}" ]]; then
                log "Изоляция клиентов (из конфига): $( [[ "$CLIENT_ISOLATION" -eq 1 ]] && echo включена || echo отключена )."
            elif [[ "${config_exists:-0}" -eq 1 ]]; then
                CLIENT_ISOLATION=1
                log "Изоляция клиентов: включена (конфиг до v5.20 - прежнее поведение)."
            elif [[ "$AUTO_YES" -eq 1 ]]; then
                CLIENT_ISOLATION=1
                log "Изоляция клиентов: включена (--yes, по умолчанию)."
            else
                local r_iso
                read -rp "Изолировать клиентов VPN друг от друга? [Y/n]: " r_iso < /dev/tty
                case "$r_iso" in
                    [nN]*) CLIENT_ISOLATION=0; log "Изоляция клиентов отключена: клиенты будут видеть друг друга внутри VPN." ;;
                    *)     CLIENT_ISOLATION=1; log "Изоляция клиентов включена." ;;
                esac
            fi
            ;;
        *) die "Некорректное значение --isolation='$CLI_ISOLATION'. Допустимо: on|off." ;;
    esac
    export CLIENT_ISOLATION
}

# Приводит ALLOWED_IPS в соответствие с CLIENT_ISOLATION (идемпотентно,
# вызывается на каждом запуске после определения режима маршрутизации).
# Изоляция ВЫКЛ: сеть туннеля дописывается в список (режимы 2/3; в режиме 1
# 0.0.0.0/0 уже покрывает её). Изоляция ВКЛ: наш токен убирается из режима 2
# (round-trip off->on); режим 3 не трогаем - кастомный список принадлежит
# пользователю, а изоляцию всё равно обеспечивает DROP-правило на сервере.
# CLIENT_ISOLATION_NET хранит ownership нашего токена (пуст, если токен
# пользовательский или изоляция включена) - нужен, чтобы вычистить прежний
# маршрут при смене подсети туннеля (issue #178, финальный аудит).
_apply_isolation_to_allowed_ips() {
    local net
    net=$(tunnel_network_cidr "$AWG_TUNNEL_SUBNET") || return 0
    # Убираем ВЕСЬ whitespace, не только пробелы: validate_cidr_list принимает
    # табы как разделители, и токен с табом иначе не распознавался бы pattern-
    # матчем ниже - задваивание вместо no-op (ревью PR #179).
    local compact=",${ALLOWED_IPS//[[:space:]]/},"

    # Смена подсети туннеля: наш прежний токен (persisted CLIENT_ISOLATION_NET)
    # отличается от текущей сети - убираем в любом режиме и при любом состоянии
    # изоляции: токен по конструкции добавлен нами, а не пользователем.
    if [[ -n "${CLIENT_ISOLATION_NET:-}" && "$CLIENT_ISOLATION_NET" != "$net" ]]; then
        if [[ "$compact" == *",${CLIENT_ISOLATION_NET},"* ]]; then
            # Цикл, а не одиночный replace: в испорченном списке токен может
            # встречаться несколько раз - вычищаем все копии (ревью PR #179).
            while [[ "$compact" == *",${CLIENT_ISOLATION_NET},"* ]]; do
                compact="${compact/,${CLIENT_ISOLATION_NET},/,}"
            done
            compact="${compact#,}"; compact="${compact%,}"
            ALLOWED_IPS="${compact//,/, }"
            log "Смена подсети туннеля: прежний маршрут ${CLIENT_ISOLATION_NET} убран из AllowedIPs клиентов."
            compact=",${ALLOWED_IPS// /},"
        fi
        CLIENT_ISOLATION_NET=""
    fi

    if [[ "${CLIENT_ISOLATION:-1}" -eq 0 ]]; then
        if [[ "$ALLOWED_IPS_MODE" == "1" ]]; then
            CLIENT_ISOLATION_NET=""
        elif [[ "$compact" == *",${net},"* ]]; then
            # Уже есть: наш прежний (CLIENT_ISOLATION_NET==net сохранён) или
            # пользовательский (CLIENT_ISOLATION_NET пуст) - ownership не меняем.
            :
        else
            ALLOWED_IPS="${ALLOWED_IPS}, ${net}"
            CLIENT_ISOLATION_NET="$net"
            log "Изоляция отключена: подсеть туннеля ${net} добавлена в AllowedIPs клиентов."
        fi
    else
        # Изоляция ВКЛ: режим 2 - токен убираем всегда (список генерируется нами);
        # режим 3 - только если токен добавили мы (ownership в CLIENT_ISOLATION_NET).
        if [[ "$compact" == *",${net},"* ]] \
           && { [[ "$ALLOWED_IPS_MODE" == "2" ]] || [[ "${CLIENT_ISOLATION_NET:-}" == "$net" ]]; }; then
            while [[ "$compact" == *",${net},"* ]]; do
                compact="${compact/,${net},/,}"
            done
            compact="${compact#,}"; compact="${compact%,}"
            ALLOWED_IPS="${compact//,/, }"
            log "Изоляция включена: подсеть туннеля ${net} убрана из AllowedIPs клиентов."
        fi
        CLIENT_ISOLATION_NET=""
    fi
    export CLIENT_ISOLATION_NET
}

# Валидация имени сервера для vpn:// URI (D#180): поле description показывается
# в приложении Amnezia после импорта. Ограничения продиктованы хранением в
# awgsetup_cfg.init (обёртка '...') и вложением в JSON: без кавычек и бэкслеша,
# без управляющих символов ([[:cntrl:]] целиком: ESC от стрелок в интерактивном
# вводе ломал бы JSON - je() контролы не экранирует), без пробелов по краям
# (клиент показал бы визуально пустое имя). Длина - до 128 БАЙТ в C-локали
# (LC_ALL=C даёт предсказуемый счёт на любой системной локали; 128 байт
# вмещают 64 кириллических символа UTF-8).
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

# Срез пробелов по краям (для дружелюбия: случайный хвостовой пробел в
# --server-name или интерактивном вводе не должен валить установку).
_trim_ws() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# --mobile (D#38, полевой тест 26 jun): shorthand мобильного сетапа =
# --preset=mobile + порт 443/udp. Главная мобильная проблема - порт: на МТС
# дефолтный 39743/udp глушится, 443/udp (похож на QUIC/HTTP3) работает.
# Разворачивается в CLI_PRESET/CLI_PORT ДО их потребителей: явный --port
# пользователя выигрывает, противоречащий --preset - ошибка.
resolve_mobile_flag() {
    [[ "${CLI_MOBILE:-0}" -eq 1 ]] || return 0
    if [[ -n "${CLI_PRESET:-}" && "$CLI_PRESET" != "mobile" ]]; then
        die "--mobile несовместим с --preset=${CLI_PRESET}: --mobile уже включает preset mobile."
    fi
    CLI_PRESET="mobile"
    if [[ -z "$CLI_PORT" ]]; then
        CLI_PORT=443
        log "--mobile: порт 443/udp (мобильные операторы часто глушат нестандартные UDP-порты)."
    fi
}

# Имя сервера в приложении Amnezia (D#180). Приоритет: CLI-флаг > сохранённый
# конфиг > интерактивный вопрос (первый запуск без --yes) > 'AWG Server'.
# Значение из конфига перепроверяется: файл могли править руками, а имя
# уходит в JSON vpn:// URI.
configure_server_name() {
    local _name
    if [[ -n "$CLI_SERVER_NAME" ]]; then
        _name=$(_trim_ws "$CLI_SERVER_NAME")
        validate_server_name "$_name" \
            || die "Некорректное --server-name: без кавычек, бэкслеша и управляющих символов, не длиннее 128 байт."
        AWG_SERVER_NAME="$_name"
        log "Имя сервера из CLI: ${AWG_SERVER_NAME}"
    elif [[ -n "${AWG_SERVER_NAME:-}" ]]; then
        _name=$(_trim_ws "$AWG_SERVER_NAME")
        if validate_server_name "$_name"; then
            AWG_SERVER_NAME="$_name"
        else
            log_warn "AWG_SERVER_NAME из $CONFIG_FILE не валидно, использую 'AWG Server'."
            AWG_SERVER_NAME="AWG Server"
        fi
    elif [[ "${config_exists:-0}" -eq 1 || "$AUTO_YES" -eq 1 ]]; then
        AWG_SERVER_NAME="AWG Server"
    else
        local input_name
        while true; do
            read -rp "Имя сервера в приложении Amnezia [AWG Server]: " input_name < /dev/tty
            input_name=$(_trim_ws "$input_name")
            if [[ -z "$input_name" ]]; then AWG_SERVER_NAME="AWG Server"; break; fi
            if validate_server_name "$input_name"; then AWG_SERVER_NAME="$input_name"; break; fi
            log_warn "Без кавычек, бэкслеша и управляющих символов, не длиннее 128 байт. Повторите ввод."
        done
    fi
    export AWG_SERVER_NAME
}

# Guard смены подсети: [Peer]-блоки переносятся при переустановке как есть
# (render_server_config), их адреса выданы в СТАРОЙ подсети. Смена подсети
# под живыми клиентами ломает их: старые IPv4 могут выпасть из нового
# диапазона, а IPv6-суффиксы - столкнуться (decimal-кодировка /24 против
# hex у не-/24 масок даёт два пира с одним ::x). Поэтому при наличии пиров
# установка с другой подсетью прерывается (ревью PR #167). Самодостаточно
# (шаг 0, ДО загрузки awg_common.sh). Старая подсеть - первое значение
# Address в [Interface] awg0.conf: это нормализованный <network+1>/<prefix>,
# а новый AWG_TUNNEL_SUBNET к моменту вызова нормализован validate_subnet -
# строкового сравнения достаточно.
guard_subnet_change_with_peers() {
    [[ -f "$SERVER_CONF_FILE" ]] || return 0
    grep -q '^\[Peer\]' "$SERVER_CONF_FILE" 2>/dev/null || return 0
    local old_subnet
    # Address может быть dual-stack ("IPv4/n, IPv6/n") в любом порядке - берём
    # именно IPv4-элемент, а не просто первый через запятую (иначе IPv6-первый
    # Address дал бы ложную смену подсети). Нет IPv4 -> пусто -> fail-closed ниже.
    old_subnet=$(sed -n 's/^[[:space:]]*Address[[:space:]]*=[[:space:]]*//p' "$SERVER_CONF_FILE" 2>/dev/null \
        | tr ',' '\n' | sed 's/[[:space:]]//g' \
        | grep -m1 -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$')
    if [[ -z "$old_subnet" ]]; then
        # Пиры есть, а старую подсеть определить нельзя - fail-closed: молчаливое
        # продолжение перерендерило бы конфиг в новой подсети и сломало клиентов.
        die "В ${SERVER_CONF_FILE} уже есть пиры, но строка Address в [Interface] не читается - проверить смену подсети невозможно. Восстановите Address, либо удалите клиентов (sudo bash $MANAGE_SCRIPT_PATH remove <имя>), либо --uninstall и чистая установка."
    fi
    if [[ "$old_subnet" != "$AWG_TUNNEL_SUBNET" ]]; then
        die "Подсеть туннеля изменена (${old_subnet} -> ${AWG_TUNNEL_SUBNET}), но в ${SERVER_CONF_FILE} уже есть пиры: их адреса выданы в старой подсети, смена сломает клиентов. Варианты: оставьте прежнюю подсеть; удалите всех клиентов (sudo bash $MANAGE_SCRIPT_PATH remove <имя>); либо --uninstall и чистая установка."
    fi
    return 0
}

# Валидация endpoint (FQDN / IPv4 / [IPv6]).
# Возвращает 0 если endpoint безопасен и попадает под один из форматов,
# иначе 1 (caller сам решает die или log_warn + unset).
# Запрещает newline/CR/quotes/backslash чтобы предотвратить injection в
# awgsetup_cfg.init и client.conf через --endpoint флаг (audit).
validate_endpoint() {
    local ep="$1"
    [[ -n "$ep" ]] || return 1
    # Запрещаем символы которые могут сломать конфиг или внести injection
    [[ "$ep" != *$'\n'* && "$ep" != *$'\r'* && \
       "$ep" != *"'"* && "$ep" != *'"'* && "$ep" != *'\\'* && \
       "$ep" != *' '* && "$ep" != *$'\t'* ]] || return 1
    # Форма [IPv6]: структурная проверка содержимого скобок. Прежний charset-only
    # пропускал мусор вроде [:::] / [1:2:3]. Зеркало _valid_ipv6 из awg_common.sh.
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
    # Иначе FQDN или IPv4
    [[ "$ep" =~ ^([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*|[0-9]{1,3}(\.[0-9]{1,3}){3})$ ]] || return 1
    # Если IPv4 формат - дополнительно проверяем диапазон октетов 0-255
    if [[ "$ep" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        [[ "${BASH_REMATCH[1]}" -le 255 && "${BASH_REMATCH[2]}" -le 255 && \
           "${BASH_REMATCH[3]}" -le 255 && "${BASH_REMATCH[4]}" -le 255 ]] || return 1
    fi
    return 0
}

# _client_dns_shape_ok <список>: грубая проверка CLIENT_DNS на шаге 0, пока
# библиотеки ещё нет. Без пустых элементов, каждый элемент - IPv4 с октетами 0-255
# или похож на IPv6 (hex и двоеточия). Полную проверку делает awg_client_dns на
# шаге 6; здесь ловим то, что иначе всплыло бы только после шагов 1-5.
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

# _check_loaded_library: проверки шага 6 сразу после source библиотеки.
# Библиотеку установщик берёт с тега v${SCRIPT_VERSION}, поэтому установщик с main
# между релизами получает прошлую; то же бывает, когда шаг 6 продолжается после
# сбоя поверх библиотеки, скачанной прежним запуском (шаг 5 не повторяется).
# Расхождение номеров версий (библиотека от прежнего релиза) - предупреждение:
# возможности новее библиотеки не заработают. Установщик с main до релиза носит
# тот же номер, что прошлая библиотека, и его ловит только проверка функции ниже.
# CLIENT_DNS: в прошлой библиотеке awg_client_dns нет, и прямой вызов падал с кодом
# 127 и ложным «CLIENT_DNS невалиден». Пустой CLIENT_DNS такой библиотеке не нужен,
# а заданный она молча проигнорировала бы, поэтому это отказ. Совет в отказе один,
# который работает и при продолжении с шага 6: убрать строку.
_check_loaded_library() {
    if [[ "${AWG_COMMON_VERSION:-}" != "$SCRIPT_VERSION" ]]; then
        log_warn "Версия $COMMON_SCRIPT_PATH (${AWG_COMMON_VERSION:-неизвестна}) не совпадает с версией установщика ($SCRIPT_VERSION): возможности, которых в этой библиотеке нет, работать не будут."
    fi
    if declare -F awg_client_dns >/dev/null; then
        awg_client_dns >/dev/null || die "CLIENT_DNS в $CONFIG_FILE невалиден ('${CLIENT_DNS:-}'). Исправьте значение (IP через запятую) или удалите строку и запустите установщик снова."
    elif [[ -n "${CLIENT_DNS:-}" ]]; then
        die "CLIENT_DNS задан в $CONFIG_FILE, но загруженная $COMMON_SCRIPT_PATH (версия ${AWG_COMMON_VERSION:-неизвестна}) его не поддерживает. Удалите строку CLIENT_DNS и запустите установщик снова; DNS клиента потом можно сменить командой manage_amneziawg.sh modify <имя> DNS ..."
    fi
    if [[ "${CLIENTS_SUBDIR:-0}" == 1 ]] && ! declare -F awg_client_dir >/dev/null; then
        die "Установка с --clients-subdir, а загруженная $COMMON_SCRIPT_PATH (версия ${AWG_COMMON_VERSION:-неизвестна}) папку клиентов не поддерживает. Запустите установщик последней версии заново."
    fi
}

validate_cidr_list() {
    local input="$1" cidr o nospace
    input="${input//$'\r'/}"
    input="${input//$'\t'/ }"
    # Перевод строки = инъекция в awgsetup_cfg.init (read <<< видит только первую
    # строку, остальное прошло бы без проверки). Аналогично validate_endpoint.
    [[ "$input" != *$'\n'* ]] || return 1
    # Структурная проверка запятых до split: bash IFS отбрасывает хвостовой пустой
    # элемент, поэтому '10.0.0.0/24,' раньше проходил. Отвергаем ведущую/хвостовую/
    # двойную запятую и пустой ввод (пробелы игнорируем при этой проверке).
    nospace="${input// /}"
    case "$nospace" in
        ""|,*|*,|*,,*) return 1 ;;
    esac
    IFS=',' read -ra cidrs <<< "$input"
    for cidr in "${cidrs[@]}"; do
        cidr="${cidr// /}"
        # Октеты без ведущих нулей; префикс 0-32 прямо в regex (без octal-арифметики).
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
            if [ -z "$ALLOWED_IPS" ]; then die "Не указаны сети для --route-custom."; fi
        fi
        log "Режим маршрутизации из CLI: $ALLOWED_IPS_MODE"
    elif [[ "$ALLOWED_IPS_MODE" != "default" && -n "$ALLOWED_IPS_MODE" ]]; then
        # Режим УЖЕ известен - прочитан из конфига сервера либо выведен из него
        # блоком ниже по файлу, а сюда мы попали
        # только потому, что список маршрутов пуст. Его надо ПЕРЕСОБРАТЬ под
        # сохранённый режим, а не подменить режим нынешним дефолтом: иначе смена
        # дефолта установщика тихо меняет режим работающему серверу. Ветка --yes
        # раньше присваивала свой дефолт поверх сохранённого при любом его
        # значении, то есть тот же дефект был и до перевода дефолта на режим 1.
        # Режим 3 пересобрать НЕЧЕМ: его список задаёт человек. Без него ветка
        # ниже пошла бы спрашивать через /dev/tty, а когда терминала нет - read
        # падает мгновенно, валидация отвергает пустую строку, и цикл «повторите
        # ввод» крутится ВЕЧНО, ничего не печатая. Замерено: с --yes и без него
        # одинаково. Поэтому отказ безусловный, громкий и с готовым действием -
        # зависание без единой строки в логе дороже отказа.
        if [[ "$ALLOWED_IPS_MODE" == "3" && -z "$CLI_CUSTOM_ROUTES" && -z "$ALLOWED_IPS" ]]; then
            die "В $CONFIG_FILE указан режим маршрутизации 3, но список сетей пуст. Передайте --route-custom=СЕТИ либо впишите ALLOWED_IPS в конфиг."
        fi
        log_warn "Режим маршрутизации сервера: $ALLOWED_IPS_MODE, но список маршрутов пуст - пересобираю его под этот режим."
    elif [[ "$AUTO_YES" -eq 1 ]]; then
        ALLOWED_IPS_MODE=1
        log "Режим маршрутизации: весь трафик (--yes, по умолчанию)."
    else
        echo ""
        log "Выберите режим маршрутизации (AllowedIPs клиента):"
        echo "  1) Весь трафик (0.0.0.0/0) (умолч.) - привычная клиентам форма полного туннеля"
        echo "  2) Список Amnezia+DNS - публичный IPv4 в туннель, частные сети мимо него;"
        echo "     часть клиентов считает такой список раздельной маршрутизацией"
        echo "  3) Только указанные сети (Split Tunneling)"
        # Код возврата read значим и здесь: без терминала переменная r_mode
        # взялась бы ИЗ ОКРУЖЕНИЯ, и посторонний r_mode=2 молча выбрал бы режим,
        # о котором никто не спрашивал, а r_mode=3 увёл бы в запрос сетей.
        if ! read -rp "Ваш выбор [1]: " r_mode < /dev/tty; then
            r_mode=""
            log_warn "Терминал недоступен, о режиме маршрутизации спросить не смог - беру режим по умолчанию."
        fi
        ALLOWED_IPS_MODE=${r_mode:-1}
    fi
    case "$ALLOWED_IPS_MODE" in
        2) # iOS рвёт туннель, если список начинается с 0.0.0.0/5: этот блок включает
           # служебный 0.0.0.0/8, на котором ядро iOS спотыкается и не доходит до остальных
           # маршрутов. 1.0.0.0/8 + 2.0.0.0/7 + 4.0.0.0/6 = тот же охват без нулевого блока
           # (0.0.0.0/8 всё равно не маршрутизируется). Не возвращать к 0.0.0.0/5 (Issue #42).
           ALLOWED_IPS="1.0.0.0/8, 2.0.0.0/7, 4.0.0.0/6, 8.0.0.0/7, 11.0.0.0/8, 12.0.0.0/6, 16.0.0.0/4, 32.0.0.0/3, 64.0.0.0/2, 128.0.0.0/3, 160.0.0.0/5, 168.0.0.0/6, 172.0.0.0/12, 172.32.0.0/11, 172.64.0.0/10, 172.128.0.0/9, 173.0.0.0/8, 174.0.0.0/7, 176.0.0.0/4, 192.0.0.0/9, 192.128.0.0/11, 192.160.0.0/13, 192.169.0.0/16, 192.170.0.0/15, 192.172.0.0/14, 192.176.0.0/12, 192.192.0.0/10, 193.0.0.0/8, 194.0.0.0/7, 196.0.0.0/6, 200.0.0.0/5, 208.0.0.0/4, 8.8.8.8/32, 1.1.1.1/32"
           log "Выбран режим: Список Amnezia+DNS." ;;
        3) if [[ -z "$CLI_CUSTOM_ROUTES" ]]; then
               # 🔴 Проверять КОД ВОЗВРАТА read обязательно, а не только значение.
               # Без терминала (оборванная ssh-сессия, cron, запуск без -t) редирект
               # из /dev/tty падает и read не исполняется ВОВСЕ, оставляя прежнее
               # значение; на Ctrl-D он исполняется и отдаёт пустую строку. В обоих
               # случаях валидатор пустую строку отвергает, и цикл без границы
               # крутится вечно, заливая лог: замер дал больше семидесяти тысяч
               # итераций за пять секунд. Образец правильной обработки в этом же
               # файле - вопрос про удаление системных пакетов.
               local _aip_tries=0
               while :; do
                   if ! read -rp "Введите сети (a.b.c.d/xx,...): " ALLOWED_IPS < /dev/tty; then
                       die "Ввод закончился или терминал недоступен - спросить список сетей не у кого. Передайте --route-custom=СЕТИ или выберите другой режим маршрутизации."
                   fi
                   validate_cidr_list "$ALLOWED_IPS" && break
                   if (( ++_aip_tries >= 5 )); then
                       die "Пять некорректных вводов подряд. Передайте --route-custom=СЕТИ или выберите другой режим маршрутизации."
                   fi
                   log_warn "Некорректный формат CIDR: '$ALLOWED_IPS'. Ожидается: x.x.x.x/y[,x.x.x.x/y]"
               done
           else
               ALLOWED_IPS=$CLI_CUSTOM_ROUTES
               if ! validate_cidr_list "$ALLOWED_IPS"; then
                   die "Некорректный формат CIDR: '$ALLOWED_IPS'. Ожидается: x.x.x.x/y[,x.x.x.x/y]"
               fi
           fi
           log "Выбран режим: Пользовательский ($ALLOWED_IPS)" ;;
        *) # Всё нераспознанное уходит в режим по умолчанию - контракт прежний,
           # сменилось только то, КАКОЙ режим им является. Но молчать об этом
           # нельзя: человек, промахнувшийся мимо "2", иначе узнает о своём
           # режиме только из выданного конфига. Пустой ответ - это осознанный
           # выбор умолчания, о нём не предупреждаем.
           if [[ -n "$ALLOWED_IPS_MODE" && "$ALLOWED_IPS_MODE" != "1" ]]; then
               log_warn "Режим '$ALLOWED_IPS_MODE' не распознан - беру режим по умолчанию (весь трафик)."
           fi
           ALLOWED_IPS_MODE=1
           ALLOWED_IPS="0.0.0.0/0"
           log "Выбран режим: Весь трафик." ;;
    esac
    if [ -z "$ALLOWED_IPS" ]; then die "Не удалось определить AllowedIPs."; fi
    export ALLOWED_IPS_MODE ALLOWED_IPS
}

# ==============================================================================
# Генерация AWG 2.0 параметров (inline — нужны в шаге 0, до скачивания awg_common.sh)
# ==============================================================================

# Случайное число [min, max] через /dev/urandom (поддержка uint32)
rand_range() {
    local min=$1 max=$2
    local range=$((max - min + 1))
    local random_val
    random_val=$(od -An -tu4 -N4 /dev/urandom 2>/dev/null | tr -d ' ')
    if [[ -z "$random_val" || ! "$random_val" =~ ^[0-9]+$ ]]; then
        # Fallback: три $RANDOM (15 бит каждый) с XOR-перекрытием покрывают
        # биты 0-30, т.е. весь [0, 2^31-1]. Прежний вариант (RANDOM<<15|RANDOM)
        # давал только 30 бит - верхняя половина диапазона H никогда не выпадала.
        random_val=$(( (RANDOM << 16) ^ (RANDOM << 8) ^ RANDOM ))
    fi
    echo $(( (random_val % range) + min ))
}

# Случайный свободный UDP-порт для новой установки: 10000-59999, кроме 51820 и
# 51821 (порты WireGuard по умолчанию) и уже занятых. Один и тот же 39743 у всех
# установок был их общим признаком (ntc t/22685 #35). Не нашёлся - код 1.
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

# Порт по умолчанию для шага 0. Первая установка (init ещё нет) - случайный;
# при существующем init порт берётся из него, а 39743 остаётся запасным для
# init без AWG_PORT, как раньше.
_awg_default_port() {
    local p
    if [[ -f "$CONFIG_FILE" ]]; then
        printf '39743\n'
        return 0
    fi
    if p=$(_awg_pick_random_port); then
        printf '%s\n' "$p"
    else
        log_warn "Не удалось выбрать случайный свободный порт, беру 39743."
        printf '39743\n'
    fi
}

# --exit-ip (I#384): адрес выхода обязан быть IPv4 на интерфейсе этого сервера и
# не сочетается с IPv6-туннелем клиентов: SNAT меняет только IPv4, а IPv6
# клиентов уходил бы мимо адреса выхода. Текст причины - в stdout, код 1.
_awg_exit_ip_check() {
    local ip="$1" o
    if ! [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
        printf '%s\n' "адрес выхода '$ip' не похож на IPv4"
        return 1
    fi
    for o in "${BASH_REMATCH[@]:1}"; do
        if (( 10#$o > 255 )); then printf '%s\n' "адрес выхода '$ip' не похож на IPv4"; return 1; fi
    done
    if [[ "${ALLOW_IPV6_TUNNEL:-0}" == "1" ]]; then
        printf '%s\n' "адрес выхода не сочетается с IPv6-туннелем клиентов (--allow-ipv6-tunnel): SNAT меняет только IPv4, IPv6 клиентов уходил бы мимо адреса выхода"
        return 1
    fi
    if [[ -n "${AWG_ENDPOINT:-}" && "$AWG_ENDPOINT" == "$ip" ]]; then
        printf '%s\n' "$ip - адрес входа (--endpoint), к нему подключаются клиенты; адрес выхода должен быть другим"
        return 1
    fi
    # --endpoint бывает именем: тогда сравниваются адреса, в которые оно резолвится
    # (ревью PR #389). Имя, которое не резолвится, - не отказ (DNS могут настроить
    # позже), но и не молча: проверить не удалось. Предупреждение в stderr: stdout
    # этой функции вызывающий забирает как текст причины. 127.x не в счёт: getent
    # читает и /etc/hosts, а cloud-init пишет туда 127.0.1.1 для имени сервера.
    if [[ -n "${AWG_ENDPOINT:-}" && ! "$AWG_ENDPOINT" =~ ^[0-9.]+$ && "$AWG_ENDPOINT" != *:* ]]; then
        local rr
        if rr=$(timeout 10 getent ahostsv4 "$AWG_ENDPOINT" 2>/dev/null | awk '$1 !~ /^127\./ {print $1}' | sort -u) && [[ -n "$rr" ]]; then
            if grep -qxF -- "$ip" <<<"$rr"; then
                printf '%s\n' "$ip - в этот адрес резолвится имя входа $AWG_ENDPOINT (--endpoint), к нему подключаются клиенты; адрес выхода должен быть другим"
                return 1
            fi
        else
            log_warn "Имя входа $AWG_ENDPOINT не резолвится в IPv4-адрес (127.x из /etc/hosts не в счёт): проверить, что оно не указывает на адрес выхода $ip, не удалось. Клиенты должны подключаться к другому адресу." >&2
        fi
    fi
    # Без --endpoint адрес входа определяется сам: это адрес, с которого сервер выходит
    # по маршруту по умолчанию (MASQUERADE и так ставит его источником). Локально, без сети.
    if [[ -z "${AWG_ENDPOINT:-}" ]]; then
        local src
        src=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}' | head -n 1)
        if [[ -n "$src" && "$src" == "$ip" ]]; then
            printf '%s\n' "$ip - основной адрес сервера: без --endpoint клиенты подключаются к нему; адрес выхода должен быть другим (или задайте --endpoint с адресом входа)"
            return 1
        fi
    fi
    if ! ip -4 -o addr show 2>/dev/null | awk '$2 !~ /^(awg|wg|lo)/ {for(i=1;i<NF;i++) if($i=="inet"){split($(i+1),a,"/"); print a[1]}}' | grep -qxF -- "$ip"; then
        printf '%s\n' "адреса $ip нет на внешних интерфейсах сервера (туннельные и loopback не в счёт); пропишите его постоянно (например, в netplan) и повторите"
        return 1
    fi
    return 0
}

# Шаг 0: --no-psk включает, сохранённый NO_PSK=1 держится (init загружен раньше и
# затёр бы значение флага). Другое значение в init - отказ: молча считать его 0
# значило бы выдать PSK вопреки записанному выбору. Выданных клиентов не меняет.
_awg_resolve_no_psk() {
    [[ "${CLI_NO_PSK:-0}" -eq 1 ]] && NO_PSK=1
    case "${NO_PSK:-0}" in
        0|1) NO_PSK=${NO_PSK:-0} ;;
        *) die "NO_PSK в $CONFIG_FILE должен быть 0 или 1, сейчас '${NO_PSK}'. Исправьте или удалите строку." ;;
    esac
    if [[ "$NO_PSK" -eq 1 ]]; then
        log "PresharedKey для новых клиентов отключён (--no-psk / сохранённый NO_PSK=1)."
    fi
    return 0
}

# Шаг 0: адрес выхода клиентов (I#384). Флаг задаёт, сохранённый в init держится
# и проверяется заново (адрес мог пропасть), off снимает. Пустой --exit-ip= -
# отказ: так выглядит незаданная переменная, и выход молча остался бы на входе.
_awg_resolve_exit_ip() {
    local why
    if [[ "${CLI_EXIT_IP_SET:-0}" -eq 1 ]]; then
        [[ -n "$CLI_EXIT_IP" ]] || die "Пустой --exit-ip=: укажите IPv4-адрес выхода или off."
        if [[ "$CLI_EXIT_IP" == off ]]; then AWG_EXIT_IP=""; else AWG_EXIT_IP="$CLI_EXIT_IP"; fi
    fi
    if [[ -n "${AWG_EXIT_IP:-}" ]]; then
        why=$(_awg_exit_ip_check "$AWG_EXIT_IP") || die "--exit-ip: ${why}."
        log "Адрес выхода клиентов: $AWG_EXIT_IP (подключаются клиенты по-прежнему к адресу входа)."
    fi
    return 0
}

# Шаг 6: смена адреса выхода переустановкой. restart шага 7 снимал бы правила по
# PostDown уже НОВОГО файла, и старое правило SNAT осталось бы выше MASQUERADE.
# Поэтому сервис останавливается до рендера: PostDown старого файла снимает своё
# правило, шаг 7 запускает сервис заново.
_awg_stop_if_exit_ip_changed() {
    local old
    [[ -f "$SERVER_CONF_FILE" ]] || return 0
    old=$(grep -E '^PostUp[[:space:]]*=' "$SERVER_CONF_FILE" | tr -d '\r' | grep -oE 'SNAT --to-source [0-9.]+' | head -1 | awk '{print $3}')
    [[ "$old" == "${AWG_EXIT_IP:-}" ]] && return 0
    systemctl is-active --quiet awg-quick@awg0 || return 0
    log "Адрес выхода меняется ('${old:-нет}' -> '${AWG_EXIT_IP:-нет}'): сервис остановлен до записи нового конфига."
    # Отметка до stop: прерывание или отказ остановки тоже поднимают сервис на выходе.
    _AWG_STOPPED_FOR_EXIT=1
    if ! systemctl stop awg-quick@awg0; then
        die "Сервис не остановился: адрес выхода не изменён, конфиг не тронут. Проверьте: systemctl status awg-quick@awg0"
    fi
}

# Установка не дошла до шага 7 после такой остановки (отказ шага 6, die,
# прерывание): сервис поднимается на конфиге, который лежит на диске (рендер
# атомарный, откат 3.1 возвращает прежний), а не остаётся лежать до повторного
# запуска. Зовут откат шага 6 и _install_cleanup; шаг 7 снимает отметку.
_awg_start_if_stopped_for_exit() {
    [[ "${_AWG_STOPPED_FOR_EXIT:-0}" -eq 1 ]] || return 0
    _AWG_STOPPED_FOR_EXIT=0
    if systemctl start awg-quick@awg0; then
        log "Сервис, остановленный для смены адреса выхода, запущен снова."
    else
        log_error "Сервис, остановленный для смены адреса выхода, не запустился: systemctl status awg-quick@awg0"
    fi
}

# _awg_size_collisions <S1> <S2> <S3> <S4> : может ли приёмник принять пакет
# ДАННЫХ за пакет рукопожатия. Печатает по строке «класс P» на каждый такой
# случай (init, response, cookie; P - выровненная до 16 полезная нагрузка пакета
# данных), ничего - если их нет. Приёмник (модуль, src/receive.c
# awg_determine_type_and_padding; amneziawg-go DeterminePacketTypeAndPadding)
# примеряет init, response и cookie по ТОЧНОЙ длине (148 + S1, 92 + S2, 64 + S3)
# и по 4 байтам на смещении S в диапазоне H, и только потом transport. Пакет
# данных длины 32 + P + S4 с такой длиной уходит в обработчик рукопожатия и
# теряется, если эти 4 байта попали в H (замер Г2.14, 8 oct 2026). Что лежит на
# смещении, решает o = S - S4 внутри пакета данных (из P % 16 == 0 следует
# o = 12, 4, 0 по модулю 16 для init, response, cookie, поэтому другие поля и
# смещения на стыке полей не встречаются): при o < 0 случайное
# дополнение S4, при o >= 16 шифротекст, и вероятность равна доле H; при o = 4
# (response, P = 64) номер получателя, постоянный на сессию, поэтому в части
# сессий теряются все такие пакеты, в остальных ни одного; при o = 12 (init,
# P = 128) старшая половина счётчика, то есть 0, которого нет в H1 (генератор
# даёт H1 от 5, в 3.1 H1 = 1); при o = 0 (cookie, P = 32) тип самого пакета
# данных из H4, а H4 с H3 не пересекается.
# Два последних случая потерь не дают и не называются. P < 32 не бывает: IP-пакет
# короче 20 байт не существует, а keepalive (P = 0) в диапазонах генератора
# (S4 <= 27) длины рукопожатия не достигает. Модель описывает транспорт 2.0: в 3.1
# к длине добавляется ContentPaddingAddition, и от потерь там защищают одиночные
# H, а не выбор S4. Тело одинаково в установщиках и в awg_common (RU и EN) -
# сверяет тест.
_awg_size_collisions() {
    local p
    p=$(( $1 - $4 + 116 )); (( p >= 32 && p % 16 == 0 && p != 128 )) && echo "init $p"
    p=$(( $2 - $4 + 60 )); (( p >= 32 && p % 16 == 0 )) && echo "response $p"
    p=$(( $3 - $4 + 32 )); (( p >= 48 && p % 16 == 0 )) && echo "cookie $p"
    return 0
}

# Генерация 4 непересекающихся диапазонов для AWG H1-H4.
# Алгоритм: 8 случайных значений → sort → 4 пары (low, high).
# Сортировка даёт low <= high; строгие проверки ниже гарантируют зазор между
# парами (касание границ = пересечение в одной точке) и нижнюю границу >= 5
# (значения 1-4 зарезервированы под типы сообщений vanilla WireGuard).
# Минимальная ширина каждого диапазона = 1000 (для нормальной обфускации).
# Печатает 4 строки формата "low-high" в stdout.
# Возвращает 1 если за 20 попыток не удалось получить корректные диапазоны.
#
# Диапазон: [0, 2^31-1] = [0, 2147483647]. Спецификация AmneziaWG допускает
# полный uint32 (0-4294967295), но standalone Windows-клиент
# `amneziawg-windows-client` имеет UI-валидатор ограниченный 2^31-1 в
# `ui/syntax/highlighter.go:isValidHField()` (upstream bug
# amnezia-vpn/amneziawg-windows-client#85, не исправлен). Значения выше
# 2^31-1 на сервере работают, но клиентский редактор подчёркивает их
# красным и не даёт сохранять правки. Для совместимости генерируем в
# безопасной половине диапазона (#40).
#
# Оптимизация: один вызов `od -N32 -tu4` читает 32 байта = 8 uint32 значений
# одной операцией, вместо 8 отдельных subprocess через rand_range.
# Fallback на rand_range если /dev/urandom недоступен.
generate_awg_h_ranges() {
    local attempt=0 max_attempts=20
    while (( attempt < max_attempts )); do
        local raw arr=() _v
        raw=$(od -An -N32 -tu4 /dev/urandom 2>/dev/null | tr -s ' \n' '\n' | sed '/^$/d')
        if [[ -n "$raw" ]]; then
            local count=0
            while IFS= read -r _v; do
                [[ "$_v" =~ ^[0-9]+$ ]] || continue
                # Маска 0x7FFFFFFF: очищает старший бит, значение в [0, 2^31-1]
                # без bias (каждый младший бит независим).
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

# Генерация CPS-строки для I1: маскирующий пакет в форме DNS-ответа.
#
# 🔴 До 10 sep 2026 здесь стояло `<r 32..256>`, то есть от 32 до 256 байт чистой
# случайности, и на российском сотовом это ломало рукопожатие. Замер в окне
# устройств (МТС Москва, маршрут в Лос-Анджелес) дал решающую пару профилей
# ОДНОГО размера 128 байт: случайный не собрал рукопожатие ни разу, DNS-образный
# собрал за 40 секунд. Решает ФОРМА пакета, а не его размер, поэтому правка не в
# том, чтобы урезать верхнюю границу - пакет обязан на что-то походить. Вендор
# делает ровно так: его штатный первый спецпакет это поддельный DNS-ответ.
#
# ⚠️ Отказ выглядит обманчиво и его легко принять за рабочую связь: на сервере
# виден пир, endpoint переключается на мобильный адрес, счётчик принятого
# растёт, а latest handshake не двигается ни разу. Транспортные пакеты летят
# поодиночке и проходят, пакет рукопожатия летит в стартовом залпе вместе с I1
# и теряется вместе с ним.
#
# Теги только переносимые: `<b>`, `<r>`, `<rc>` понимают и модуль ядра, и
# amneziawg-go. `<r 2>` (идентификатор транзакции) и `<rc N>` (метка имени)
# раскрываются заново в КАЖДОМ пакете, поэтому это структура, а не статичный
# блоб: два подряд отправленных I1 не совпадают побайтово.
#
# Верхнюю границу держим на замеренных 128 байтах: выше не проверялось, и
# додумывать за замер тут нечего. Нижние 70 из замера НЕ следуют - они следуют
# из формы пакета, на провод не выходили ни разу, и опираются лишь на то, что
# вендорский пакет ~44 байта живёт в поле у всего парка приложения.
generate_cps_i1() {
    local label answers hex qtail ttl o1 o2 o3 o4 i
    label=$(rand_range 20 62)          # метка имени; предел DNS - 63 байта
    answers=$(rand_range 1 2)

    # Заголовок: флаги 0x8580, один вопрос, answers ответов, ноль записей
    # полномочий и дополнительных. Последний байт - длина метки, сразу за ним
    # идут её буквы.
    #
    # ⚠️ 0x8580 это QR+AA+RD+RA, то есть «авторитетный ответ» и «рекурсия
    # доступна» одновременно - для настоящего резолвера сочетание странное, и
    # переписать его на привычные 0x8180 рука тянется сама. НЕ НАДО: ровно
    # 0x8580 стоит в штатном спецпакете вендора, то есть так шлёт весь парк
    # официального приложения, и ровно с этими флагами прошёл наш замер. Правка
    # «по здравому смыслу» вывела бы нас и из замера, и из чужой большой
    # популяции в собственную маленькую.
    hex=$(printf '85800001%04x00000000%02x' "$answers" "$label")

    # Хвост вопроса: cdns.icloud.com, тип A, класс IN.
    qtail='0463646e730669636c6f756403636f6d0000010001'

    # TTL разыгрывается ОДИН раз на пакет: записи одного набора обязаны нести
    # одинаковый TTL, и резолверы так и отвечают. Разный TTL у двух записей
    # об одном имени - как раз та мелочь, по которой подделка и видна.
    case $(rand_range 1 4) in
        1) ttl='0000003c' ;;           # 60 с
        2) ttl='0000012c' ;;           # 300 с
        3) ttl='00000384' ;;           # 900 с
        *) ttl='00000e10' ;;           # 3600 с
    esac

    for (( i = 0; i < answers; i++ )); do
        # Адрес ответа. Первый октет держим в 1-221, а два служебных значения
        # перекладываем на 222 и 223. Это взаимно однозначное отображение, то
        # есть 221 равновероятное значение без 10 и 127.
        #
        # 🔴 Почему перекладка, а не перерозыгрыш в цикле, и не подмена обоих на
        # одну константу. Константа встречалась бы вдвое чаще прочих значений и
        # сама стала бы приметой. Цикл `while` был написан первым и вычеркнут:
        # `rand_range` вызывается подстановкой команд, то есть в подоболочке, и
        # любой счётчик или состояние внутри неё теряются - на стенде такой цикл
        # ушёл в бесконечный, и в установщике это был бы намертво вставший шаг.
        # Перекладка не имеет ни цикла, ни состояния и потому не может зависнуть.
        #
        # ⚠️ Это НЕ полный список служебных диапазонов: 172.16/12, 192.168/16,
        # 169.254/16 и 100.64/10 сюда попасть могут. Пакет никуда не
        # маршрутизируется и его содержимое никто не резолвит, поэтому большего
        # тут не нужно.
        o1=$(rand_range 1 221)
        case "$o1" in
            10)  o1=222 ;;
            127) o1=223 ;;
        esac
        o2=$(rand_range 0 255)
        o3=$(rand_range 0 255)
        o4=$(rand_range 1 254)
        # Указатель 0xc00c на имя из вопроса, тип A, класс IN, TTL, длина 4.
        qtail="${qtail}$(printf 'c00c00010001%s0004%02x%02x%02x%02x' \
            "$ttl" "$o1" "$o2" "$o3" "$o4")"
    done

    local out
    out=$(printf '<r 2><b 0x%s><rc %s><b 0x%s>' "$hex" "$label" "$qtail")

    # 🔴 Самопроверка перед выдачей. Без неё функция не имеет сигнала отказа
    # вовсе: её код возврата - это код последнего printf, а он успешен при
    # любом содержимом. Замер деградации (rand_range отдаёт пустую строку) дал
    # `<rc >` с пустым счётчиком и ANCOUNT=0000 при коде возврата 0 - такое
    # значение уезжает в файл настроек, в серверный конфиг и во ВСЕ клиентские
    # профили, а падает только на шаге 7, когда поднимается интерфейс. Проверка
    # стоит здесь, а не у вызывающего, потому что на этом шаге установщик
    # awg_common.sh ещё не подтянул и нашим разборщиком воспользоваться не может.
    # Заодно про `%02x`: это МИНИМАЛЬНАЯ ширина, а не обрезка, поэтому значение
    # выше 255 дало бы нечётное число hex-символов, а такой тег обе реализации
    # отвергают. Границы label и answers проверяются отдельно: сегодня их держат
    # только литеральные аргументы rand_range, и эта связь из кода не видна.
    [[ "$out" =~ ^\<r\ 2\>\<b\ 0x[0-9a-f]{22}\>\<rc\ [0-9]{1,2}\>\<b\ 0x([0-9a-f]{2})+\>$ ]] || return 1
    [[ "$label" -ge 1 && "$label" -le 63 && "$answers" -ge 1 && "$answers" -le 9 ]] || return 1

    printf '%s\n' "$out"
}

# Генерация всех AWG 2.0 параметров
# Поддерживает --preset=default|mobile и точечные --jc/--jmin/--jmax overrides
generate_awg_params() {
    local preset="${CLI_PRESET:-default}"
    log "Генерация параметров AWG ${AWG_PROTOCOL:-2.0} (preset: $preset)..."

    case "$preset" in
        default)
            # Jc 3-6: компромисс между обфускацией и совместимостью с мобильными (Discussion #38)
            AWG_Jc=$(rand_range 3 6)
            AWG_Jmin=$(rand_range 40 89)
            # Jmax = Jmin + 50..250 (~90-339 байт, Issue #42)
            AWG_Jmax=$(( AWG_Jmin + $(rand_range 50 250) ))
            ;;
        mobile)
            # Jc=3 фиксированный: alkorrnd (Tele2) — Jc=3 >95%, Jc=4 ~30%, Jc=5 <5%
            # Узкий Jmax: markmokrenko (Yota) — Jmax=70 работает, Jmax>300 блокируется
            AWG_Jc=3
            AWG_Jmin=$(rand_range 30 50)
            AWG_Jmax=$(( AWG_Jmin + $(rand_range 20 80) ))
            log "  Preset 'mobile': Jc=3, узкий Jmax для мобильных сетей"
            ;;
        *)
            die "Неизвестный preset: '$preset'. Допустимые: default, mobile"
            ;;
    esac

    # Точечные CLI overrides (поверх preset)
    if [[ -n "${CLI_JC:-}" ]]; then
        validate_jc_value "$CLI_JC" || die "Невалидный --jc=$CLI_JC (допустимо: 0-122, 0 выключает junk-пакеты)"
        AWG_Jc="$CLI_JC"
    fi
    if [[ -n "${CLI_JMIN:-}" ]]; then
        validate_junk_size "$CLI_JMIN" || die "Невалидный --jmin=$CLI_JMIN (допустимо: 0-1280)"
        AWG_Jmin="$CLI_JMIN"
    fi
    if [[ -n "${CLI_JMAX:-}" ]]; then
        validate_junk_size "$CLI_JMAX" || die "Невалидный --jmax=$CLI_JMAX (допустимо: 0-1280)"
        AWG_Jmax="$CLI_JMAX"
    fi

    # Sanity: Jmax >= Jmin
    if [[ "$AWG_Jmax" -lt "$AWG_Jmin" ]]; then
        die "Jmax ($AWG_Jmax) не может быть меньше Jmin ($AWG_Jmin)"
    fi

    AWG_PRESET="$preset"
    # Третья линия (AWG_PROTOCOL=3.1) рассчитана на ключ защиты заголовков (его
    # генерацию и запись в конфиг добавит следующая часть), а при ключе первые 12
    # байт S-паддинга служат nonce: нижние границы S3 и S4 подняты до 12 (S1 и
    # S2 и так от 15). Ветка 2.0 на ключ не рассчитана, а без ключа S ниже 12 законно,
    # поэтому её диапазоны остаются прежними.
    local _s3_min=8 _s4_min=4
    if [[ "${AWG_PROTOCOL:-2.0}" == "3.1" ]]; then
        _s3_min=12
        _s4_min=12
    fi
    AWG_S1=$(rand_range 15 150)
    AWG_S2=$(rand_range 15 150)

    # Критическое ограничение из kernel: S1+56 != S2
    # Предотвращает одинаковый размер init и response сообщений
    while [[ $((AWG_S1 + 56)) -eq $AWG_S2 ]]; do
        AWG_S2=$(rand_range 15 150)
    done

    # ⚠️ Нижние границы 2.0 (S3 от 8, S4 от 4) несовместимы с header protection из AmneziaWG 3.0.
    # Там nonce для ChaCha20 нигде не передаётся, а берётся из первых 12 байт
    # S-паддинга соответствующего сообщения (HEADER_PROTECTION_NONCE_SIZE = 12),
    # поэтому обе реализации ОТКАЗЫВАЮТ в конфиге, если при заданном ключе
    # защиты заголовков любой из S1-S4 меньше 12: модуль ядра возвращает -EINVAL
    # (src/netlink.c, проверка has_protection && val16 < HEADER_PROTECTION_NONCE_SIZE),
    # amneziawg-go отдаёт ошибку из device/uapi.go (есть с v3.0.0). То есть отказ
    # ГРОМКИЙ, тихого ослабления шифра нет - проверено по исходникам 2 aug 2026.
    # Поэтому в ветке 3.1 обе нижние границы подняты до 12 (_s3_min и _s4_min
    # выше), а ветка 2.0 на ключ не рассчитана и держит прежние диапазоны. Подъём
    # обязан действовать и в первом розыгрыше S3, и в повторе при коллизии
    # ниже, иначе повтор вернёт S3 меньше 12.
    AWG_S3=$(rand_range "$_s3_min" 55)

    # Вторая коллизия размеров: response+S2 != cookie+S3, то есть S3 != S2+28.
    # Размеры сообщений (src/messages.h модуля ядра): init 148, response 92,
    # cookie reply 64. Первые два измерены в проводе, cookie считается как
    # 4 (header) + 4 (receiver_index) + 24 (nonce) + 32 (cookie 16 + authtag 16).
    # Отсюда три условия совпадения итоговых размеров:
    #   init/response   -> S2 = S1 + 56  (проверено циклом выше)
    #   response/cookie -> S3 = S2 + 28  (проверяем здесь)
    #   init/cookie     -> S3 = S1 + 84  (недостижимо: минимум S1+84 = 99 при
    #                                     максимуме S3 = 55, цикл не нужен)
    # Перегенерируем именно S3, а не S2: S2 уже прошёл проверку на S1+56.
    while [[ $((AWG_S2 + 28)) -eq $AWG_S3 ]]; do
        AWG_S3=$(rand_range "$_s3_min" 55)
    done

    # Третья коллизия - пакет ДАННЫХ против пакетов рукопожатия (Г2.14, 8 oct 2026):
    # см. _awg_size_collisions. S4 берётся одним розыгрышем индекса по списку
    # значений без совпадения, а не циклом «тяни, пока не устроит». Каждое условие
    # запрещает не больше одного остатка S4 по модулю 16, а диапазон S4 содержит не
    # меньше 16 значений, так что свободные значения есть всегда (три условия и
    # исключённое 16 ниже снимают не больше четырёх из шестнадцати). Без помощника
    # генератор останавливается: молча пропущенная проверка выдала бы набор с потерями.
    # S4 = 16 не берётся: пакет данных длиной S4 + 32 + 16k тогда кратен 16 при любом
    # k, как у обычного WireGuard, и этот признак длины остаётся виден.
    declare -F _awg_size_collisions >/dev/null \
        || die "Внутренняя ошибка: нет _awg_size_collisions, параметры обфускации не сгенерированы."
    local _s4 _s4_free=()
    for ((_s4 = _s4_min; _s4 <= 27; _s4++)); do
        (( _s4 == 16 )) && continue
        [[ -z "$(_awg_size_collisions "$AWG_S1" "$AWG_S2" "$AWG_S3" "$_s4")" ]] && _s4_free+=("$_s4")
    done
    (( ${#_s4_free[@]} > 0 )) \
        || die "Внутренняя ошибка: нет S4 без совпадения длин (S1=$AWG_S1 S2=$AWG_S2 S3=$AWG_S3)."
    AWG_S4=${_s4_free[$(rand_range 0 $(( ${#_s4_free[@]} - 1 )))]}

    # H1-H4: 4 случайных непересекающихся uint32 диапазона.
    # Рандомизация на каждую установку защищает от ТСПУ-фингерпринта
    # по статическим H-значениям (Discussion #38, elvaleto/Klavishnik).
    # Алгоритм: 8 случайных uint32 → sort → 4 непересекающиеся пары.
    if [[ "${AWG_PROTOCOL:-2.0}" == "3.1" ]]; then
        # При ключе защиты заголовков провод статистически неотличим при любых H,
        # случайные диапазоны больше ничего не прячут; H по-прежнему обязаны не
        # пересекаться.
        AWG_H1=1
        AWG_H2=2
        AWG_H3=3
        AWG_H4=4
    else
        local _h_lines
        mapfile -t _h_lines < <(generate_awg_h_ranges) || true
        if [[ ${#_h_lines[@]} -ne 4 ]]; then
            die "Не удалось сгенерировать H1-H4 диапазоны."
        fi
        AWG_H1="${_h_lines[0]}"
        AWG_H2="${_h_lines[1]}"
        AWG_H3="${_h_lines[2]}"
        AWG_H4="${_h_lines[3]}"
    fi

    # I1: CPS concealment. Значение из --i1 (закреплено в init как AWG_I1_PIN)
    # важнее генератора: иначе автооткат шага 3, который зовёт эту функцию в
    # другом процессе, молча заменил бы его случайным.
    if [[ -n "${AWG_I1_PIN:-}" ]]; then
        AWG_I1="$AWG_I1_PIN"
    else
        AWG_I1=$(generate_cps_i1) || die "Не удалось собрать маскирующий пакет I1 - генератор вернул некорректное значение"
    fi

    # I2-I5 здесь НЕ генерируются (admin задаёт их вручную в awg0.conf, issue #71).
    # Свежая генерация набора (первая установка или --preset/--jc/--jmin/--jmax)
    # сбрасывает возможные stale I2-I5, загруженные из awgsetup_cfg.init, чтобы новый
    # набор обфускации не тащил старые значения (--preset перегенерирует весь набор).
    unset AWG_I2 AWG_I3 AWG_I4 AWG_I5

    # ContentPaddingAddition только в ветке 3.1, величина 32-128. Константа, а не
    # розыгрыш: генератор работает до скачивания awg_common.sh и
    # awg_cpa_check_safe здесь не зовёт. Что значение ниже потолка 65535 (выше tools
    # молча сворачивают его по модулю 65536), проверяет тест через этот предикат.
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
        log "  Jc=0: junk-пакеты перед рукопожатием выключены"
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
    log "Параметры AWG ${AWG_PROTOCOL:-2.0} сгенерированы."
}

# ==============================================================================
# Системная оптимизация (новое в v5.0)
# ==============================================================================

# Определение характеристик железа
detect_hardware() {
    TOTAL_RAM_MB=$(awk '/MemTotal/ {printf "%.0f", $2/1024}' /proc/meminfo)
    CPU_CORES=$(nproc)
    MAIN_NIC=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}')
    log "Железо: RAM=${TOTAL_RAM_MB}MB, CPU=${CPU_CORES} ядер, NIC=${MAIN_NIC}"
}

# _cleanup_package_list : имена пакетов, которые cleanup_system удалит на этой ОС.
# Один источник для очистки и для вопроса на шаге 0 - иначе они разъедутся.
# ⚠️ У OS_ID НЕТ дефолта намеренно: неизвестная ОС не должна получать разрушительный
# суперсет (snapd, lxd-agent-loader и снос каталогов снапов). Пусто = считаем не Ubuntu.
_cleanup_package_list() {
    local list="modemmanager networkd-dispatcher unattended-upgrades packagekit udisks2"
    [[ "${OS_ID:-}" == "ubuntu" ]] && list="snapd $list lxd-agent-loader"
    printf '%s' "$list"
}

# _boot_critical_package_list : пакеты, потеря которых оставляет сервер без
# загрузки или без сети. Ядро списка пришло из разбора Issue #223: там
# `apt full-upgrade` на шаге 1 удалил пакеты, включая udev, initramfs-tools
# и netplan.io, после чего сервер перестал грузиться. Без udev не создаётся
# /dev/disk/by-label, systemd не дожидается разделов, записанных в fstab
# метками, и уходит в аварийный режим (по умолчанию через 90 секунд ожидания,
# см. DefaultDeviceTimeoutSec; оба раздела ждались параллельно, а не по
# очереди). Часть имён добавлена по смыслу, а не по тому инциденту: потеря
# openssh-server, systemd-resolved или ifupdown отрезает доступ так же надёжно.
#
# Как до этого доходит. cleanup_system удаляет свой список, а метапакет
# ubuntu-server оказывается обратной зависимостью удаляемого и уходит вместе с
# ним. На образах, где он был единственным manual-корнем, всё висевшее под ним
# (ubuntu-standard, ubuntu-minimal и их зависимости) получает статус "больше не
# требуется". Само по себе это ещё не удаление: apt такие пакеты перечисляет и
# предлагает `apt autoremove`. Но при разрешении зависимостей во время
# обновления резолвер вправе выбрать удаление вместо обновления, и для пакета,
# который больше никому не нужен, это дешёвый выбор. В Issue #223 он его и
# сделал. Решение резолвера мы не воспроизводили: известен исход, а не мотив.
#
# ⚠️ Имена ubuntu-server/ubuntu-minimal/ubuntu-standard существуют только в
# Ubuntu. На Debian той же цепочки нет, и там список работает как обычная
# страховка: _installed_boot_critical просто не найдёт отсутствующих.
#
# ⚠️ Список НЕ равен hold-списку из cleanup_system: тот защищает во время
# purge, этот - во время обновления. Пересечение есть, назначение разное.
_boot_critical_package_list() {
    printf '%s' "udev initramfs-tools openssh-server netplan.io netplan-generator systemd-resolved ifupdown ubuntu-minimal ubuntu-standard"
}

# _pkg_present : 0, если пакет присутствует в системе в любом рабочем виде.
# Смотрим на третье поле Status, а не на подстроку "ok installed": сразу после
# purge или прерванного обновления пакет может стоять как half-configured или
# unpacked. Для наших целей он присутствует, и защищать его надо.
_pkg_present() {
    local state
    state="$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null | awk '{print $3}')"
    case "$state" in
        ""|not-installed|config-files) return 1 ;;
        *) return 0 ;;
    esac
}

# _installed_boot_critical : те из них, что реально стоят в этой системе.
# Печатает по одному имени в строке; пустой вывод - повод насторожиться,
# а не нормальная ситуация: udev есть практически на любом сервере.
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

# _awg_pkg_held <пакет> : 0, если у пакета стоит удержание (hold), иначе 1.
# Первый источник - выбор (selection) пакета в dpkg, то есть первое слово
# Status: apt сам берёт удержание оттуда, и `hold ok not-installed` (метка на
# ещё не установленном пакете) тоже удержание. Второй - список
# `apt-mark showhold`, прочитанный в переменную целиком, как запасной вариант:
# он строится по тому же выбору, только через кэш apt.
# 🔴 Список НЕ пропускается через конвейер в grep. Issue #285: на Debian 12
# проверка `apt-mark showhold | grep -qx` отказывала при стоящем hold.
# Причина у автора не доказана, но механизм воспроизводится и настоящим
# apt-mark на длинном списке удержаний: он пишет по строке, grep -q выходит на
# первом совпадении, и если в отсортированном списке после пакета есть ещё
# удержанные, следующая запись получает SIGPIPE; под pipefail конвейер тогда
# считается неуспешным, хотя строка найдена.
# Упавший showhold за список не считается, даже если что-то напечатал:
# без удержания в dpkg это остаётся отказом, а не догадкой в пользу hold.
# Пустое имя - отказ: иначе пустая строка, которую добавляет <<<, совпала бы
# с ним точно. Имя передаётся буквально (dpkg-query понимает его как маску, так
# что без * ? [) и рассчитано на пакет одной архитектуры: для пакета в
# нескольких архитектурах dpkg-query склеивает статусы без разделителя.
_awg_pkg_held() {
    local pkg="${1:-}" status holds
    [[ -n "$pkg" ]] || return 1
    status=$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null) || status=""
    [[ "${status%% *}" == "hold" ]] && return 0
    holds=$(apt-mark showhold 2>/dev/null) || return 1
    grep -qxF -- "$pkg" <<< "$holds"
}

# _awg_apt_hold_honoured : 0, только если apt соблюдает hold: настройка
# APT::Ignore-Hold прочитана и не включена ни для всех программ apt, ни
# отдельно для apt или apt-get. Программа, для которой она включена, не
# смотрит ни на один hold, и защита шага 2 от второго модуля (hold на amneziawg-dkms) ничего не держит,
# хотя проверка hold проходит. Не прочитанная настройка - тоже отказ, а не
# «выключено»: apt-get может работать и без apt-config, и тогда включённая
# настройка прошла бы молча. Причину функция пишет сама.
_awg_apt_hold_honoured() {
    local out err line key
    # Настройка спрашивается трижды: общая и в разделах Binary::apt и
    # Binary::apt-get. Раздел действует только на свою программу, и apt-config
    # (сам он программа apt-config) общей настройке его не подставляет, а
    # пакеты ставятся и через apt, и через apt-get.
    # Граница: раздел Binary::apt-config apt-config применяет к себе сам и из
    # ответа убирает. Общая "true" вместе с Binary::apt-config::APT::Ignore-Hold
    # "false" читается как выключенная, и увидеть это через apt-config нельзя.
    # Такую настройку надо собрать нарочно; разбирать файлы apt.conf руками
    # ради неё я не стал.
    local -a ask=(a APT::Ignore-Hold/b b Binary::apt::APT::Ignore-Hold/b c Binary::apt-get::APT::Ignore-Hold/b)
    # Разбирается только stdout: в stderr apt-config и при коде 0 пишет
    # уведомления (например, «N: Ignoring file ...» про лишний файл в
    # apt.conf.d), и они не должны превращать ответ в непонятный. stderr
    # читается вторым запуском и нужен только для текста отказа.
    if ! out=$(apt-config shell "${ask[@]}" 2>/dev/null); then
        err=$(apt-config shell "${ask[@]}" 2>&1 >/dev/null || true)
        log_error "Не удалось прочитать настройки apt (apt-config shell): не проверить, соблюдает ли apt hold (APT::Ignore-Hold). Ответ: $(printf '%s' "$err" | tr '\n' ' ' | tail -c 300)"
        return 1
    fi
    # По строке на каждую заданную настройку: a='false' - задана и выключена.
    # Пустой ответ - не задана ни одна. Всё прочее, включая 'true' и
    # непонятный ответ, - отказ.
    while IFS= read -r line; do
        case "$line" in
            ""|"a='false'"|"b='false'"|"c='false'") continue ;;
            "a='true'") key="APT::Ignore-Hold" ;;
            "b='true'") key="Binary::apt::APT::Ignore-Hold" ;;
            "c='true'") key="Binary::apt-get::APT::Ignore-Hold" ;;
            *)
                log_error "Непонятный ответ apt-config про APT::Ignore-Hold: $(printf '%s' "$out" | tr '\n' ' ' | tail -c 300)"
                return 1
                ;;
        esac
        log_error "В настройках apt включено $key: apt не соблюдает hold (проверка: apt-config dump | grep -i ignore-hold)."
        return 1
    done <<< "$out" || {
        # Цикл не выполнился вовсе (не открылся here-string: кончились
        # дескрипторы, а длинный ответ идёт через временный файл, и места под
        # него нет). Это «не проверил», а не «выключено».
        log_error "Не удалось разобрать ответ apt-config про APT::Ignore-Hold: не проверить, соблюдает ли apt hold."
        return 1
    }
    return 0
}

# _awg_hold_refusal_log <вывод apt-mark hold> : перед отказом показать, что
# ответили apt-mark и dpkg. Без этого причина (блокировка, пакет без кандидата,
# испорченная база dpkg) оставалась в /dev/null, а совет в тексте отказа мог
# указывать не туда. Оба ответа сворачиваются в одну строку и обрезаются с
# начала, как ответы apt в других местах: журнал ставит метку времени только
# первой строке, а причина у apt обычно в конце.
_awg_hold_refusal_log() {
    local mark dpkg
    mark=$(printf '%s' "${1:-}" | tr '\n' ' ' | tail -c 300)
    dpkg=$(dpkg-query -W -f='${Status}' amneziawg-dkms 2>&1 | tr '\n' ' ' | tail -c 300)
    log_error "Ответ apt-mark hold: ${mark:-<пусто>}"
    log_error "Статус amneziawg-dkms в dpkg: ${dpkg:-<пусто>}"
}

# _pkg_installed_ok : 0 только если пакет полностью установлен И настроен.
# Отличие от _pkg_present намеренное, и оно несимметрично по риску. Для СНИМКА
# "распакован, но не настроен" - это присутствие: пакет есть, его надо
# защищать. Для ВЕРДИКТА перед перезагрузкой - нет: initramfs-tools в
# состоянии unpacked означает, что postinst не отработал и initramfs под новое
# ядро не собран. Сервер не загрузится, хотя пакет формально "есть".
_pkg_installed_ok() {
    # Смотрим ТОЛЬКО третье поле. Полная строка Status это "<желание> <ошибка>
    # <состояние>", и привязка к "install ok installed" целиком пинит заодно
    # флаг желания: `apt-mark hold` ставит "hold ok installed", то есть
    # полностью исправный пакет читался бы как потерянный. Для нас это не
    # теория - cleanup_system специально бережёт пользовательские hold'ы.
    # Состояние installed отсекает то, ради чего предикат и заведён:
    # unpacked, half-configured, half-installed, config-files.
    [[ "$(dpkg-query -W -f='${Status}' "$1" 2>/dev/null | awk '{print $3}')" == "installed" ]]
}

# _pkgs_installed_ok <пакет>... : 0, если КАЖДЫЙ полностью установлен и настроен.
_pkgs_installed_ok() {
    local p
    for p in "$@"; do _pkg_installed_ok "$p" || return 1; done
    return 0
}

# _awg_pkg_state <пакет> : третье поле Status пакета (installed, unpacked,
# half-configured, config-files...), без учёта выбора hold; для пакета, которого
# dpkg не знает, - not-installed. Код 2, если dpkg спросить не удалось: «не смог»
# не должно читаться как «пакета нет».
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

# _awg_kmod_prebuilt_present : 0, если стоит предсобранный пакет модуля ARM;
# 1, если нет; 2, если dpkg спросить не удалось (для допуска --repair-module
# это отказ, а не «нет»: «не смог» не должно читаться как «не нашёл»).
_awg_kmod_prebuilt_present() {
    local q e
    if ! q=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'amneziawg-kmod-*' 2>/dev/null); then
        e=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'amneziawg-kmod-*' 2>&1 >/dev/null || true)
        [[ "$e" == *"no packages found matching"* ]] && return 1
        return 2
    fi
    awk '$NF != "not-installed" && $NF != "config-files" {f=1} END {exit !f}' <<<"$q"
}

# _awg_dpkg_busy : 0, если apt или dpkg работают ИЛИ это не удалось проверить
# (нет таблицы процессов, чей-то список дескрипторов не читается); 1, если
# точно свободно. Держателя файлов блокировки dpkg ищем по /proc, а не через
# fuser: psmisc может не стоять, и fuser ... || true тогда молча отвечал бы
# «свободно».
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

# Снимок ПЕРЕЖИВАЕТ перезапуски установщика и умеет только расти.
#
# Установщик сам просит запустить себя заново после отказа, а к этому моменту
# пакет уже может быть удалён: apt способен снести udev и следом упасть, и
# тогда проверка в конце шага просто не выполнится. Снимок, взятый заново в
# следующем запуске, удалённого пакета уже не увидит, и проверка сверит
# систему с обеднённым эталоном - то есть промолчит ровно про то состояние,
# ради которого написана. Поэтому объединяем с записанным ранее.
#
# Из файла берутся ТОЛЬКО известные имена: испорченный или подменённый файл не
# должен превращаться в список произвольных пакетов для установки.
_boot_critical_snapshot() {
    local now stored known union
    now="$(_installed_boot_critical)"
    stored=""
    if [[ -e "$BOOT_CRITICAL_SNAPSHOT_FILE" && ! -r "$BOOT_CRITICAL_SNAPSHOT_FILE" ]]; then
        # Иначе нечитаемый файл был бы неотличим от отсутствующего: список
        # молча ужался бы, и функция тут же перезаписала бы им историю, хотя
        # её договор - только расти.
        log_warn "Файл $BOOT_CRITICAL_SNAPSHOT_FILE существует, но не читается. Список за прошлые запуски не будет учтён."
    elif [[ -r "$BOOT_CRITICAL_SNAPSHOT_FILE" ]]; then
        known="$(_boot_critical_package_list | tr ' ' '\n')"
        stored="$(grep -Fxf <(printf '%s\n' "$known") "$BOOT_CRITICAL_SNAPSHOT_FILE" 2>/dev/null || true)"
    fi
    union="$(printf '%s\n%s\n' "$now" "$stored" | grep -v '^$' | sort -u)"
    if [[ -n "$union" ]]; then
        mkdir -p "$AWG_DIR" 2>/dev/null || true
        printf '%s\n' "$union" > "$BOOT_CRITICAL_SNAPSHOT_FILE" 2>/dev/null \
            || log_warn "Не удалось сохранить список защищаемых пакетов в $BOOT_CRITICAL_SNAPSHOT_FILE. Проверка переживёт этот запуск, но не следующий."
    fi
    printf '%s' "$union"
}

# _verify_boot_critical : последний рубеж перед перезагрузкой. Принимает снимок,
# снятый ДО обновления, и сверяет его с состоянием прямо сейчас.
#
# Вызов стоит вплотную к request_reboot и не должен от него отрываться. Смысл
# проверки в том, что после неё не выполняется больше ничего, способного
# удалить пакет: в шаге 1 между обновлением и перезагрузкой живёт ещё
# install_packages, а он зовёт apt install без --no-remove. Проверка, стоящая
# раньше него, оставила бы окно ровно того же класса, который она закрывает.
#
# Почему это вообще нужно: apt вправе удалять пакеты ради разрешения
# зависимостей, и в Issue #223 так ушёл udev - сервер перестал грузиться, а
# перезагрузку инициируем мы сами. Значит ловить надо здесь, пока доступ к
# серверу есть: после reboot чинить придётся через консоль хостера.
_verify_boot_critical() {
    local critical_before="$1"
    if [[ -z "$critical_before" ]]; then
        log_warn "Список защищаемых пакетов пуст, сверять нечего. Это ненормально для Ubuntu и Debian: проверьте dpkg-query -W udev, сервер может не загрузиться после перезагрузки."
        return 0
    fi
    local critical_lost=""
    local pkg
    for pkg in $critical_before; do
        _pkg_installed_ok "$pkg" || critical_lost+="$pkg "
    done
    [[ -n "$critical_lost" ]] || return 0
    critical_lost="${critical_lost% }"

    # Прежде чем винить обновление: неисправный dpkg даёт ровно ту же картину,
    # и сообщение "пакеты удалены" увело бы разбор не туда.
    _dpkg_usable || die "dpkg перестал отвечать, состояние пакетов проверить нечем. НЕ ПЕРЕЗАГРУЖАЙТЕ сервер. Выполните: dpkg --configure -a; apt-get check - и запустите установщик снова."

    log_warn "Исчезли пакеты, без которых сервер не загрузится: $critical_lost"
    log_warn "Восстанавливаю их..."
    local restore_out restore_rc

    # Ступень 1: ОДНА транзакция, все потерянные имена сразу.
    # Дело в том, ЧТО становится целью резолвера. Поштучно `apt-get install
    # udev` не знает про остальные потерянные имена: они не цели, и apt волен
    # оставить их отсутствующими. Одной командой целями становятся все, и apt
    # ищет набор версий, устраивающий группу целиком. В Issue #223 поштучный
    # проход дал пять отказов, а одной транзакцией там не пробовали вовсе, и
    # это причина начинать именно с неё.
    # ⚠️ Не гарантия, по двум причинам.
    # Первая: если старую версию держит пакет, которого в списке потерянных НЕТ
    # (в Issue #223 это systemd-resolved с Depends на точные 8.12 у systemd и
    # libsystemd-shared; вторым звеном там udev объявляет Breaks на systemd
    # старше 8.17, и вместе эти два условия и заперли группу), целью он не
    # станет и здесь. Тронуть его apt ВПРАВЕ и
    # иногда трогает, но это его выбор, а не обязанность: нецелевые пакеты он
    # предпочитает оставлять как есть.
    # Вторая: --no-remove прерывает транзакцию при ЛЮБОМ удалении в плане, а не
    # только при удалении защищаемого. Решение вида "снести мешающий пакет и
    # поставить группу" будет отвергнуто целиком.
    # Поэтому ступень 2 сохранена, а окончательный вердикт выносит сверка всего
    # набора. Флаг всё равно нужен: восстанавливать одно, теряя другое, нельзя.
    restore_out="$(DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y --no-remove $critical_lost 2>&1)"
    restore_rc=$?
    # Формулировка осторожная намеренно: нулевой код у apt означает "делать было
    # нечего" ровно так же, как "сделано". Что пакеты на месте, решает не эта
    # строка, а ступень 2 ниже и сверка всего набора в конце.
    if [[ "$restore_rc" -eq 0 ]]; then
        log "Одна транзакция отработала без ошибок."
    elif [[ -n "$restore_out" ]]; then
        log_warn "Одной транзакцией не вышло (код $restore_rc), пробую по одному. Ответ apt: $(printf '%s' "$restore_out" | tr '\n' ' ' | tail -c 300)"
    else
        log_warn "Одной транзакцией не вышло (код $restore_rc), причём apt не выдал ни строки. Пробую по одному."
    fi

    # Ступень 2: по одному, и только для тех, кто всё ещё отсутствует.
    # Отдельный проход нужен потому, что одно имя без кандидата на установку
    # отменяет транзакцию целиком, и тогда не восстановится ничего, включая
    # пакеты, которые ставятся прекрасно. Этот урок в проекте уже оплачен:
    # cleanup_system (она определена НИЖЕ по файлу) ставит netplan.io и
    # netplan-generator по отдельности, потому что на Debian 12 второго пакета
    # нет и он валит всю транзакцию.
    for pkg in $critical_lost; do
        _pkg_installed_ok "$pkg" && continue
        restore_out="$(DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y --no-remove "$pkg" 2>&1)"
        restore_rc=$?
        if [[ "$restore_rc" -eq 0 ]] && _pkg_installed_ok "$pkg"; then
            log "Восстановлен: $pkg"
        elif [[ "$restore_rc" -eq 0 ]]; then
            # apt возвращает ноль и когда решил, что делать нечего. Без этой
            # ветки журнал противоречил бы сам себе: "Восстановлен", а тремя
            # строками ниже "Отсутствуют критичные пакеты".
            log_warn "apt отчитался об успехе, но $pkg по-прежнему не установлен."
        elif [[ -n "$restore_out" ]]; then
            # В одну строку: log_msg ставит отметку времени только на первую,
            # а многострочный ответ ломает формат журнала ровно там, где его
            # потом будут разбирать.
            log_warn "Не удалось установить $pkg (код $restore_rc). Ответ apt: $(printf '%s' "$restore_out" | tr '\n' ' ' | tail -c 300)"
        else
            log_warn "Не удалось установить $pkg (код $restore_rc), причём apt не выдал ни строки: похоже, команда не запустилась вовсе."
        fi
    done

    # Сверяем ВЕСЬ набор, а не только пропавшее. Прямой путь к потере соседа
    # закрыт флагом --no-remove выше; это страховка на случай, если он
    # перестанет действовать.
    local still_lost=""
    for pkg in $critical_before; do
        _pkg_installed_ok "$pkg" || still_lost+="$pkg "
    done
    if [[ -n "$still_lost" ]]; then
        still_lost="${still_lost% }"
        log_error "НЕ ПЕРЕЗАГРУЖАЙТЕ сервер: в текущем состоянии он не загрузится."
        log_error "Отсутствуют критичные пакеты: $still_lost"
        log_error "Попробуйте поставить их ОДНОЙ командой, всеми именами сразу: sudo apt-get install $still_lost"
        log_error "Одной, а не по очереди: так apt подбирает версии сразу для всей группы."
        log_error "Без -y намеренно: если apt при этом захочет что-то УДАЛИТЬ, прочитайте список перед подтверждением. Потеря ещё одного пакета из перечисленных выше только усугубит положение."
        log_error "Если apt ответит, что мешает пакет, которого в команде нет (вида 'X : Breaks: Y' или 'X : Depends: Y'), допишите Y туда же: в Issue #223 так потребовался systemd, а его в списке выше нет."
        log_error "Если apt отказывается ставить из-за удержанных пакетов, снимите удержание: sudo apt-mark unhold <имя>"
        log_error "Если пакета больше нет в репозиториях (переименован после смены выпуска), уберите его имя из $BOOT_CRITICAL_SNAPSHOT_FILE"
        die "Останавливаюсь, пока доступ к серверу есть. Разберитесь с перечисленным и запустите установщик снова."
    fi
    log "Критичные пакеты восстановлены."
}


# _die_upgrade_failed : назвать причину неудачного обновления и остановиться.
#
# Вынесено в отдельную функцию не ради красоты. Пока разбор жил инлайном внутри
# step1_update_and_optimize, тесты могли проверять его только грепом по
# исходнику, и стороннее ревью показало, что почти любая мутация внутри
# переживала весь набор зелёной: удаление повторного замера блокировки,
# инверсия условия, потеря -s, потеря timeout. Функцию тест поднимает целиком и
# проверяет, КАКОЙ вердикт печатается при каком состоянии системы.
#
# Правило блока: причину называем по факту, а не по догадке. Прежняя редакция
# винила dpkg-lock безусловно, включая случай, когда fuser ничего не нашёл, и
# уводила разбор в сторону: в Issue #223 настоящим ответом был отказ резолвера.
_die_upgrade_failed() {
    local lock_holder apt_why apt_why_rc
    # Замер берём ЗАНОВО, а не переиспользуем сделанный до повторной попытки:
    # между ними прошли dpkg --configure -a и целый второй прогон apt, за
    # которые найденный процесс мог завершиться, а новый появиться.
    lock_holder="$(fuser /var/lib/dpkg/lock-frontend 2>/dev/null | tr -s ' ' || true)"
    if [[ -n "$lock_holder" ]]; then
        die "Обновление системы не прошло, и dpkg-lock занят процессами:${lock_holder}. Дождитесь их завершения либо выполните: systemctl stop unattended-upgrades; dpkg --configure -a - и запустите скрипт снова."
    fi
    if _pkg_present amneziawg-dkms; then
        log_warn "На этом сервере уже стоит модуль AmneziaWG. Если обновление ядра (7.0.0-38 и новее) оставило пакеты недонастроенными, модуль собирает и недонастроенные пакеты донастраивает: sudo bash $0 --repair-module"
    fi
    # Холостой прогон (-s) спрашивает apt, сходится ли план. Чаще всего его
    # отказ означает зависимости, но не только: непарсимый sources.list,
    # отсутствующие списки пакетов или повреждённое состояние dpkg дадут отказ
    # ровно так же. Поэтому его ответ мы ЦИТИРУЕМ, а не толкуем.
    # timeout нужен именно здесь, на фатальном пути: боевые попытки выше идут
    # без него намеренно, а тут висеть нельзя - у пользователя может остаться
    # только эта SSH-сессия. Сам timeout есть всегда, coreutils Essential.
    apt_why="$(timeout 120 env DEBIAN_FRONTEND=noninteractive apt-get upgrade -s --with-new-pkgs 2>&1)"
    apt_why_rc=$?
    if [[ "$apt_why_rc" -eq 0 ]]; then
        die "Обновление системы не прошло, но зависимости при повторной проверке сходятся - значит причина не в них. Смотрите вывод apt на экране, в файл журнала он не пишется: чаще всего это сеть или зеркало, нехватка места на диске или в /boot, либо скрипт самого пакета."
    fi
    if [[ -n "$apt_why" ]]; then
        die "Обновление системы не прошло. Повторная проверка зависимостей ответила: $(printf '%s' "$apt_why" | tr '\n' ' ' | tail -c 400)"
    fi
    # Третий исход: проверка не прошла и при этом ничего не сказала. Заявлять
    # здесь что-либо о зависимостях нельзя - ровно так неизвестное превращается
    # в уверенный неверный диагноз.
    die "Обновление системы не прошло, и повторная проверка зависимостей тоже не ответила (код $apt_why_rc, вывода нет; код 124 означает, что она не уложилась в 120 секунд). Смотрите вывод apt на экране, в файл журнала он не пишется."
}

# _warn_kept_back : сказать вслух, что обновилось не всё.
# apt-get upgrade оставляет необновлённым пакет, которому для обновления
# потребовалось бы удаление соседа, и возвращает при этом НОЛЬ. Это осознанный
# размен (см. блок обновления шага 1), но молчать о нём нельзя: у full-upgrade
# этот исход был редким (он придерживал разве что пакеты под hold и то, что
# придерживает сама Ubuntu), а у upgrade он штатный, и без отдельной строки
# он проходил бы совсем незаметно. Предупреждение, не отказ: сервер загрузится
# в любом случае, а вот при разборе будущей жалобы этот список решает.
#
# ⚠️ Точного списка "отложено" apt в машиночитаемом виде не даёт, поэтому берём
# upgradable, а это НАДМНОЖЕСТВО: туда же попадают пакеты под удержанием и
# застрявшие на неразрешимой цепочке зависимостей. Выдавать его за более узкий
# нельзя, и сообщение ниже этого не делает.
_warn_kept_back() {
    local raw rc kept list
    raw="$(apt list --upgradable 2>/dev/null)"
    rc=$?
    # Код возврата снимаем с САМОГО apt, а не с конвейера: в конвейере он
    # достаётся от awk, если не включён pipefail, и тогда отказ apt читается как
    # "обновлять нечего". Ветка ниже решает, молчать или предупредить, поэтому
    # опираться на глобальную опцию оболочки здесь нельзя.
    if [[ "$rc" -ne 0 ]]; then
        # Отказ самой проверки нельзя превращать в благополучное молчание:
        # функция существует ради диагностируемости, и её собственный отказ
        # обязан быть слышен.
        log_warn "Не удалось получить список необновившихся пакетов (apt list вернул $rc). Посмотрите вручную: apt list --upgradable"
        return 0
    fi
    kept="$(printf '%s\n' "$raw" | awk -F/ '/\//{printf "%s ", $1}')"
    [[ -n "${kept// /}" ]] || return 0
    list="${kept% }"
    # Обрезка ЯВНАЯ, с пометкой: на сервере с месяцами накопленных обновлений
    # список уходит в тысячи символов, а молчаливое усечение рядом уже названо
    # дефектом.
    if [[ "${#list}" -gt 400 ]]; then
        list="${list:0:400}... (обрезано, полный список: apt list --upgradable)"
    fi
    log "Обновились не все пакеты, на прежних версиях остались: $list"
    log "Чаще всего это значит, что обновление такого пакета потребовало бы удалить другой, и мы этого намеренно не делаем (Issue #223), либо что выпуск ещё раскатывается поэтапно. Но перечень не исчерпывающий: сюда же попадают пакеты под удержанием и застрявшие на неразрешимых зависимостях. Если список непустой и вас это беспокоит, посмотрите причину: apt-get -s upgrade"
}

# _boot_critical_guard : снять снимок и проверить его. Обёртка нужна для тех
# точек, где до неё снимок ещё не брали, то есть для шага 2.
#
# ⚠️ Самопроверки стоят ЗДЕСЬ, до присваивания, а не внутри
# _boot_critical_snapshot, и это принципиально: die внутри подстановки команд
# завершил бы только подоболочку, скрипт продолжил бы работу с пустым снимком,
# и фатальная проверка молча превратилась бы в необязательную.
_boot_critical_guard() {
    _dpkg_usable || die "dpkg не отвечает, а без него не проверить, переживут ли перезагрузку udev и initramfs-tools (Issue #223). Выполните: dpkg --configure -a; apt-get check - и запустите установщик снова."
    _pkg_present dpkg || die "Проверить состояние пакетов не удалось (dpkg-query или awk работают не так, как ожидается). Без этого нельзя убедиться, что сервер загрузится (Issue #223)."
    local snapshot
    snapshot="$(_boot_critical_snapshot)"
    _verify_boot_critical "$snapshot"
}

# _dpkg_usable : 0, если ответам dpkg можно верить.
# Отличить "пакет не установлен" от "база dpkg сломана" по коду возврата НЕЛЬЗЯ:
# замер на Ubuntu 24.04 дал rc=1 в обоих случаях. Поэтому спрашиваем про заведомо
# установленный пакет: не нашёлся и он - значит сломан сам механизм, а не пакеты.
# Без этой проверки пустой список молча пропустил бы вопрос, а шаг 1 позже отработал
# бы уже с исправным dpkg и снёс то, о чём не спрашивали.
_dpkg_usable() {
    command -v dpkg-query >/dev/null 2>&1 || return 1
    dpkg-query -W -f='${Status}' dpkg 2>/dev/null | grep -q "ok installed"
}

# _cloud_init_removable : 0, если установленный cloud-init действительно будет удалён.
# cloud-init стоит отдельно от списка выше: его удаляют только когда он НЕ управляет
# сетью. Ответ нужен в двух местах - в самой очистке и в вопросе на шаге 0, поэтому он
# живёт здесь. Иначе согласие спрашивалось бы про один набор, а удалялся другой, то есть
# ровно та претензия, из-за которой заведён issue #213.
# 🔴 Любая НЕудача проверки означает "управляет сетью, не трогаем". Цена ошибок
# несимметрична: лишний оставленный cloud-init стоит десятков мегабайт, а удалённый по
# ошибке - потери сети после перезагрузки на удалённом сервере. Поэтому от ls по маске
# здесь отказались: он отдаёт rc=2 и когда каталога нет, и когда маска не совпала.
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
    # На Debian cloud-init пишет именно сюда, а не в основной файл.
    if [ -d /etc/network/interfaces.d ] \
       && grep -rq "cloud-init" /etc/network/interfaces.d/ 2>/dev/null; then
        return 1
    fi
    return 0
}

# _snaps_dir_readable : 0, если каталог снапов есть и читается.
# Пустой ответ _user_snaps при нечитаемом каталоге означает "не смог посмотреть", а не
# "снапов нет". Путать эти случаи нельзя: от них зависит дефолт разрушительного вопроса.
_snaps_dir_readable() {
    [ -d /var/lib/snapd/snaps ] && [ -r /var/lib/snapd/snaps ]
}

# _user_snaps : имена снапов, поставленных ПОЛЬЗОВАТЕЛЕМ, по одному в строке, БЕЗ ПОВТОРОВ.
# В каталоге лежит по файлу на КАЖДУЮ удержанную ревизию, поэтому без dedup обновлённый
# однажды снап попал бы в предупреждение несколько раз подряд.
# Базовыми считаем только те, что не несут пользовательских данных: snapd, bare и core*.
# 🔴 lxd НЕ фильтруем: LXD из снапа держит контейнеры и их данные в /var/snap/lxd, и
# назвать такой хост "терять нечего" значит молча снести их.
# ⚠️ Читаем файлы, а не вывод 'snap list': бинарь snap к этому моменту мог быть уже снесён
# прошлым прогоном, и список молча оказался бы пуст.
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

# configure_client_ipv6_direct : ключ CLIENT_IPV6_DIRECT (флаг --client-ipv6-direct,
# PR #260) - IPv4 через туннель, IPv6 устройства напрямую, локальная сеть доступна.
# Только режим 2: в режиме 1 без ::/0 iOS AmneziaVPN не поднимает туннель, в режиме
# 3 IPv6-маршрута нет и так. С --allow-ipv6-tunnel ключ противоречит сам себе.
# Флаг включает, сохранённое значение держится между запусками; снять - строка
# CLIENT_IPV6_DIRECT=0 в init. Значение из файла проверяется ДО флага: иначе флаг
# перезаписал бы испорченную строку единицей и спрятал её (как у NO_PREBUILT).
configure_client_ipv6_direct() {
    case "${CLIENT_IPV6_DIRECT:-0}" in
        0|1) ;;
        *) die "CLIENT_IPV6_DIRECT='$CLIENT_IPV6_DIRECT' в $CONFIG_FILE не валиден (допустимо 0 или 1)." ;;
    esac
    [[ "${CLI_CLIENT_IPV6_DIRECT:-0}" -eq 1 ]] && CLIENT_IPV6_DIRECT=1
    if [[ "${CLIENT_IPV6_DIRECT:-0}" -ne 1 ]]; then
        CLIENT_IPV6_DIRECT=0
        return 0
    fi
    if [[ "${ALLOW_IPV6_TUNNEL:-0}" -eq 1 ]]; then
        die "--client-ipv6-direct несовместим с --allow-ipv6-tunnel: первый выпускает IPv6 устройств мимо туннеля, второй ведёт его через туннель. Выберите одно; сохранённый ключ снимается строкой CLIENT_IPV6_DIRECT=0 в $CONFIG_FILE."
    fi
    case "${ALLOWED_IPS_MODE:-}" in
        1) die "--client-ipv6-direct работает в режиме 2 (--route-amnezia). В режиме 1 маршрут ::/0 нужен iOS AmneziaVPN: без него туннель не поднимается. Запустите с --route-amnezia или снимите ключ строкой CLIENT_IPV6_DIRECT=0 в $CONFIG_FILE." ;;
        3) log_warn "--client-ipv6-direct в режиме 3 ничего не меняет: собственный список сетей IPv6-маршрута и так не получает." ;;
    esac
    log_warn "CLIENT_IPV6_DIRECT=1: IPv6 устройств клиентов пойдёт мимо VPN, напрямую через провайдера. Сайты, открытые по IPv6, увидят настоящий адрес устройства, а ресурс, заблокированный у провайдера и доступный по IPv6, останется заблокированным."
    if [[ "${config_exists:-0}" -eq 1 ]]; then
        _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "Выданным клиентам IPv6-маршрут снимет обычный перевыпуск: sudo bash $MANAGE_SCRIPT_PATH regen, затем профили нужно импортировать заново."
    fi
}

# configure_clients_subdir : ключ CLIENTS_SUBDIR (флаг --clients-subdir, D#436) -
# файлы клиентов в $AWG_DIR/clients вместо самого $AWG_DIR. Флаг включает,
# сохранённое значение держится между запусками. Значение из файла проверяется
# ДО флага, как у CLIENT_IPV6_DIRECT. Только для новой установки: на сервере, где
# клиенты уже есть, папку получили бы только новые, а переноса нет намеренно -
# такой сервер переводится переустановкой (backup, установка с флагом, restore).
configure_clients_subdir() {
    case "${CLIENTS_SUBDIR:-0}" in
        0|1) ;;
        *) die "CLIENTS_SUBDIR='$CLIENTS_SUBDIR' в $CONFIG_FILE не валиден (допустимо 0 или 1)." ;;
    esac
    if [[ "${CLI_CLIENTS_SUBDIR:-0}" -eq 1 && "${CLIENTS_SUBDIR:-0}" -ne 1 ]]; then
        if compgen -G "$AWG_DIR/*.conf" > /dev/null; then
            die "--clients-subdir работает только на новой установке: в $AWG_DIR уже есть файлы клиентов (*.conf), а переносить их установщик не умеет. Чтобы перевести этот сервер на папку: sudo bash $MANAGE_SCRIPT_PATH backup, копия архива из $AWG_DIR/backups за пределы $AWG_DIR (удаление стирает эту папку), удаление (--uninstall), установка с --clients-subdir, затем restore этого архива."
        fi
        CLIENTS_SUBDIR=1
    fi
    [[ "${CLIENTS_SUBDIR:-0}" -eq 1 ]] || CLIENTS_SUBDIR=0
    return 0
}

# Согласие на удаление системных пакетов (issue #213). Спрашиваем на ШАГЕ 0, где и так
# задаются остальные вопросы: дальше установка должна идти без участия человека.
# Ответ сохраняется в awgsetup_cfg.init, чтобы повторный или возобновлённый запуск не
# спрашивал заново и, главное, не считал молчание согласием.
configure_package_cleanup() {
    [[ "$NO_TWEAKS" -eq 1 ]] && return 0
    # Решение уже есть: флаг командной строки или запись из прошлого запуска.
    [[ -n "$KEEP_PACKAGES" ]] && return 0

    if ! _dpkg_usable; then
        KEEP_PACKAGES=1
        log_warn "Опросить dpkg не удалось, поэтому системные пакеты трогать не буду."
        return 0
    fi

    local installed=() pkg
    for pkg in $(_cleanup_package_list); do
        if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed"; then
            installed+=("$pkg")
        fi
    done
    # cloud-init удаляется отдельной веткой очистки и только когда не управляет сетью,
    # поэтому в список берём его по тому же условию: спросить надо ровно про то, что
    # реально удалят.
    if _cloud_init_removable; then
        installed+=("cloud-init")
    fi

    # Каталоги снапов сносит отдельный rm -rf, и он НЕ зависит от того, попал ли snapd
    # в список выше: пакет мог остаться в состоянии 'deinstall ok config-files'.
    local snap_dirs=0
    if [[ "${OS_ID:-}" == "ubuntu" ]] && { [ -d /snap ] || [ -d /var/snap ]; }; then
        snap_dirs=1
    fi

    if [ ${#installed[@]} -eq 0 ] && [ "$snap_dirs" -eq 0 ]; then
        KEEP_PACKAGES=0
        return 0
    fi

    # Свои снапы ищем только когда им что-то грозит: на Debian snapd в список не входит.
    local snaps="" snaps_unknown=0
    if [ "$snap_dirs" -eq 1 ] || [[ " ${installed[*]} " == *" snapd "* ]]; then
        if _snaps_dir_readable; then
            snaps="$(_user_snaps | tr '\n' ' ')"; snaps="${snaps% }"
        else
            snaps_unknown=1
        fi
    fi

    log_warn "Сервер настраивается как однозадачный, поэтому будут удалены пакеты:"
    [ ${#installed[@]} -gt 0 ] && log_warn "  ${installed[*]}"
    if [ "$snap_dirs" -eq 1 ]; then
        log_warn "  Плюс каталоги /snap, /var/snap и /var/lib/snapd со всеми снапами и их данными."
        if [ "$snaps_unknown" -eq 1 ]; then
            log_warn "  Что именно у вас установлено, проверить не удалось: каталог снапов недоступен."
        elif [[ -n "$snaps" ]]; then
            log_warn "  Ваши снапы, которые будут потеряны: $snaps"
        fi
    fi
    if [[ " ${installed[*]} " == *" cloud-init "* ]]; then
        log_warn "  Вместе с cloud-init удаляются каталоги /etc/cloud и /var/lib/cloud."
    fi

    if [[ "$AUTO_YES" -eq 1 ]]; then
        KEEP_PACKAGES=0
        log "Удаление подтверждено автоматически (--yes). Сохранить пакеты: --keep-packages."
        return 0
    fi

    # Есть что терять - удаляем ТОЛЬКО по явному "да" (allowlist, как у остальных
    # разрушительных вопросов скрипта). Прежний вариант проверял ответ на букву n, и
    # тогда "нет", "не", "ok" и любая случайная клавиша означали УДАЛИТЬ.
    local risky=0
    if [[ -n "$snaps" ]] || [ "$snaps_unknown" -eq 1 ]; then risky=1; fi

    local answer="" hint="[Y/n]"
    [ "$risky" -eq 1 ] && hint="[y/N]"
    if ! read -rp "Удалить эти пакеты? $hint: " answer < /dev/tty; then
        KEEP_PACKAGES=1
        log_warn "Терминал недоступен, вопрос задать не смог - пакеты сохраняю."
        return 0
    fi
    # Обрезаем пробелы и CR: ответ из putty приходит с \r.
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
        log "Пакеты сохраняются. Фаервол, Fail2Ban и оптимизация при этом остаются."
    fi
    return 0
}

# Удаление ненужных пакетов и сервисов
cleanup_system() {
    log "Очистка системы от ненужных компонентов..."

    # Снимок default route ДО очистки - для проверки что мы не сломали сеть.
    # Issue #84: на чистой Ubuntu 26.04 server (subiquity, без cloud-init
    # netplan-маркеров) apt-get autoremove после purge cloud-init сносил
    # netplan-generator как transitive dep, и сервер терял IP после reboot.
    local pre_default_route
    pre_default_route="$(ip -4 route show default 2>/dev/null | head -1 || true)"
    log_debug "Pre-cleanup default route: ${pre_default_route:-<none>}"

    # apt-mark hold на критичные пакеты сетевого стека: защита от случайного
    # удаления через transitive deps. Покрываем оба варианта именования netplan
    # (netplan.io на 24.04, netplan-generator на 25.10/26.04), а также
    # systemd-resolved и netcfg/ifupdown legacy. Пакета systemd-networkd
    # отдельно не существует - бинарь живёт внутри systemd, hold-ить нечего.
    # Перед hold проверяем, не держит ли пакет сам пользователь, чтобы при
    # unhold не снять его собственный hold.
    local _hold_pkgs="netplan.io netplan-generator systemd-resolved netcfg ifupdown"
    local _held_actual=()
    local _hpkg
    for _hpkg in $_hold_pkgs; do
        if dpkg-query -W -f='${Status}' "$_hpkg" 2>/dev/null | grep -q "ok installed"; then
            # Пропускаем уже залоченные пользователем - их hold не наш и снимать его нельзя.
            # Спрашиваем выбор dpkg, а не только showhold: упавший showhold не
            # должен выдать чужой hold за наш, который в конце снимается.
            if _awg_pkg_held "$_hpkg"; then
                continue
            fi
            apt-mark hold "$_hpkg" >/dev/null 2>&1 && _held_actual+=("$_hpkg")
        fi
    done
    [ ${#_held_actual[@]} -gt 0 ] && log_debug "Apt-mark hold: ${_held_actual[*]}"

    # Пакеты для удаления (безопасные для VPS)
    # snapd и lxd-agent-loader — только на Ubuntu, на Debian их нет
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
        log "Удаление: ${packages_to_remove[*]}"
        DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold purge -y "${packages_to_remove[@]}" || log_warn "Ошибка удаления некоторых пакетов"
    fi

    # Очистка snap артефактов (только Ubuntu)
    if [[ "${OS_ID:-}" == "ubuntu" && -d /snap ]]; then
        log "Очистка snap артефактов..."
        rm -rf /snap /var/snap /var/lib/snapd 2>/dev/null || log_warn "Ошибка очистки snap"
    fi

    # cloud-init: удалять только если НЕ управляет сетью
    # Консервативный подход: сначала проверяем маркеры cloud-init, затем renderer
    if dpkg-query -W -f='${Status}' cloud-init 2>/dev/null | grep -q "ok installed"; then
        if _cloud_init_removable; then
            log "Удаление cloud-init (сеть не зависит от него)..."
            # Каталоги - только когда пакета точно нет: apt ответил успехом И
            # dpkg его больше не знает. Иначе недоудалённый cloud-init
            # оставался без своих файлов, и следующее обновление спрашивало
            # про cloud.cfg (Issue #409). Код apt один ничего не доказывает:
            # например, с APT::Get::Simulate он равен 0, а не удалено при этом
            # ничего.
            local _ci_out _ci_rc=0 _ci_st
            _ci_out=$(DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold purge -y cloud-init 2>&1) || _ci_rc=$?
            _ci_st=$(LC_ALL=C dpkg-query -W -f='${Status}' cloud-init 2>&1) || true
            if [[ "$_ci_rc" -eq 0 && ( "$_ci_st" == *not-installed || "$_ci_st" == *"no packages found"* ) ]]; then
                rm -rf /etc/cloud /var/lib/cloud 2>/dev/null
            else
                log_warn "cloud-init не удалён (код apt $_ci_rc, статус в dpkg: ${_ci_st:-пусто}): он остаётся и отработает при следующей загрузке, /etc/cloud и /var/lib/cloud оставлены на месте. Ответ apt: $(printf '%s' "$_ci_out" | tail -n 3 | tr '\n' ' ')"
            fi
        else
            log_warn "cloud-init управляет сетью — пропускаем удаление."
        fi
    fi

    # apt-get autoremove убран (был источник Issue #84 на Ubuntu 26.04 ISO):
    # autoremove зачищал netplan-generator как transitive dep cloud-init.
    # Орфанные пакеты после purge займут ~50-200 МБ - приемлемо ради стабильности.
    # Пользователь может вручную: apt-get autoremove --no-install-recommends.

    # Снимаем hold, чтобы не оставлять "застывшие" пакеты в состоянии hold.
    local _upkg
    for _upkg in "${_held_actual[@]}"; do
        apt-mark unhold "$_upkg" >/dev/null 2>&1 || true
    done

    # Проверка что default route не пропал. Если пропал - пробуем восстановить.
    # Восстанавливаем netplan.io безусловно (есть на всех supported distro),
    # netplan-generator - только если он реально доступен в архивах данной
    # системы (на Debian 12 этого пакета ещё нет, apt-get install <missing>
    # абортит транзакцию даже с || true для всей строки).
    local post_default_route
    post_default_route="$(ip -4 route show default 2>/dev/null | head -1 || true)"
    if [[ -n "$pre_default_route" && -z "$post_default_route" ]]; then
        log_error "Маршрут по умолчанию потерян после очистки. Попытка восстановления..."
        DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y --no-install-recommends \
            netplan.io 2>/dev/null || true
        if apt-cache show netplan-generator &>/dev/null; then
            DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y --no-install-recommends \
                netplan-generator 2>/dev/null || true
        fi
        systemctl restart systemd-networkd 2>/dev/null || true
        netplan apply 2>/dev/null || true
        # Цикл ожидания маршрута: до ~26 секунд, проверка раз в 1-5 секунд.
        # Фиксированные sleep не годятся - время появления DHCP-маршрута
        # на медленных VM непредсказуемо.
        local _wait
        for _wait in 1 2 3 5 5 5 5; do
            post_default_route="$(ip -4 route show default 2>/dev/null | head -1 || true)"
            [[ -n "$post_default_route" ]] && break
            sleep "$_wait"
        done
        # Last-ditch: поднять интерфейс из pre_default_route. Сначала пробуем
        # networkctl renew (для systemd-networkd-managed link), если маршрут не
        # появился - переходим на dhclient (для ifupdown-managed link).
        if [[ -z "$post_default_route" ]]; then
            local _iface
            _iface="$(awk '{for (i=1; i<=NF; i++) if ($i == "dev") { print $(i+1); exit } }' <<<"$pre_default_route")"
            if [[ -n "$_iface" ]]; then
                log_warn "Финальная попытка поднять интерфейс $_iface..."
                ip link set "$_iface" up 2>/dev/null || true
                if command -v networkctl &>/dev/null; then
                    networkctl renew "$_iface" 2>/dev/null || true
                    sleep 3
                    post_default_route="$(ip -4 route show default 2>/dev/null | head -1 || true)"
                fi
                # Если networkctl не привёл маршрут к жизни (или его нет) - dhclient.
                if [[ -z "$post_default_route" ]] && command -v dhclient &>/dev/null; then
                    dhclient -4 "$_iface" 2>/dev/null || true
                    sleep 3
                    post_default_route="$(ip -4 route show default 2>/dev/null | head -1 || true)"
                fi
            fi
        fi
        if [[ -z "$post_default_route" ]]; then
            die "Сеть не восстановилась после cleanup_system. Восстановите её с консоли (например: sudo dhclient -4 <интерфейс>) и перезапустите установщик с флагом --no-tweaks."
        fi
        log_warn "Сеть восстановлена: $post_default_route"
    fi

    log "Очистка системы завершена."
}

# Настройка swap
optimize_swap() {
    log "Оптимизация swap..."
    local target_swap_mb

    if [[ $TOTAL_RAM_MB -le 2048 ]]; then
        target_swap_mb=1024
    else
        target_swap_mb=512
    fi

    # Проверяем текущий swap
    local current_swap_mb
    current_swap_mb=$(free -m | awk '/Swap:/ {print $2}')

    if [[ $current_swap_mb -ge $target_swap_mb ]]; then
        log "Swap уже достаточен: ${current_swap_mb}MB (цель: ${target_swap_mb}MB)"
    else
        log "Создание swap файла: ${target_swap_mb}MB"
        # Отключаем существующий swap файл если есть
        if [[ -f /swapfile ]]; then
            swapoff /swapfile 2>/dev/null
            rm -f /swapfile
        fi
        dd if=/dev/zero of=/swapfile bs=1M count="$target_swap_mb" status=none 2>/dev/null || {
            log_warn "Ошибка создания swap файла"
            return 1
        }
        chmod 600 /swapfile
        mkswap /swapfile >/dev/null 2>&1 || { log_warn "Ошибка mkswap"; return 1; }
        swapon /swapfile || { log_warn "Ошибка swapon"; return 1; }
        # Добавляем в fstab если отсутствует. Точная проверка по полям:
        # игнорируем закомментированные строки и partial matches (например,
        # `/swapfile.bak` или старая строка в комментарии).
        if ! awk '!/^[[:space:]]*#/ && $1 == "/swapfile" && $3 == "swap" {found=1} END {exit !(found+0)}' \
             /etc/fstab; then
            # Гарантируем перевод строки в конце файла. Без него запись
            # приклеится к последней строке fstab, и та станет некорректной:
            # получится одна строка из 11 полей вместо шести. Подстановка
            # команды срезает завершающие переводы строки, поэтому у
            # нормально завершённого файла проверка даёт пустую строку и
            # лишний перевод НЕ добавляется.
            if [[ -s /etc/fstab && -n "$(tail -c1 /etc/fstab)" ]]; then
                echo >> /etc/fstab
            fi
            echo '/swapfile none swap sw 0 0' >> /etc/fstab
        fi
        log "Swap файл создан: ${target_swap_mb}MB"
    fi

    # Настройка swappiness
    sysctl -w vm.swappiness=10 >/dev/null 2>&1
}

# Полная оптимизация системы.
# Шага с отключением GRO/GSO/TSO здесь больше нет: ethtool выключал их только до
# перезагрузки, которая идёт сразу за шагом 1, так что на готовом сервере оффлоады
# всегда были включены, и все замеры скорости сделаны именно так. Закреплять
# отключение без замера не стали: оно поднимает нагрузку на CPU.
optimize_system() {
    log "Оптимизация системы под VPN-сервер..."
    detect_hardware
    optimize_swap
    log "Оптимизация системы завершена."
}

# ==============================================================================
# Настройка sysctl (минимальная, для --no-tweaks)
# ==============================================================================

setup_minimal_sysctl() {
    log "Настройка минимального sysctl (--no-tweaks)..."
    local f="/etc/sysctl.d/99-amneziawg-forwarding.conf"
    cat > "$f" << SYSEOF
# AmneziaWG — минимальные настройки (--no-tweaks)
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
    sysctl -p "$f" >/dev/null 2>&1 || log_warn "Ошибка sysctl -p"
    log "Минимальный sysctl настроен."
}

# ==============================================================================
# Настройка sysctl (расширенная)
# ==============================================================================

setup_advanced_sysctl() {
    log "Настройка sysctl..."
    local f="/etc/sysctl.d/99-amneziawg-security.conf"

    # Адаптивные буферы по объёму RAM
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
# Автоматически сгенерировано install_amneziawg.sh v${SCRIPT_VERSION}

# --- IP Forwarding ---
net.ipv4.ip_forward = 1
$(if [[ "${DISABLE_IPV6:-1}" -eq 1 ]]; then
    echo "net.ipv6.conf.all.disable_ipv6 = 1"
    echo "net.ipv6.conf.default.disable_ipv6 = 1"
    echo "net.ipv6.conf.lo.disable_ipv6 = 1"
else
    echo "# IPv6 не отключен"
    echo "net.ipv6.conf.all.forwarding = 1"
fi)

# --- TCP/IP Hardening ---
# rp_filter = 2 (loose mode): проверяет source IP по ANY маршруту в таблице,
# а не по обратному маршруту через тот же интерфейс. Strict mode (=1) ломает
# routing на облачных хостерах (Hetzner и подобных) где шлюз в другой подсети,
# чем IP самой VPS — ответные пакеты не проходят strict reverse path check.
# Loose mode безопасен: подделанные source IP всё равно отсеиваются если для
# них нет маршрута вообще. Discussion #41 (z036).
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

# Подавление kernel warning/notice messages в VNC-консоли хостера.
# Без этого fail2ban UFW-блокировки спамят VNC окно строками типа
# "[UFW BLOCK]" и делают консоль непригодной для работы.
# Format: console_loglevel default_msg_loglevel min_console_loglevel default_console_loglevel
# Значение 3 = KERN_ERR — на консоль идут только ошибки и критические.
# Discussion #41 (z036).
kernel.printk = 3 4 1 3
EOF

    log "Применение sysctl..."
    if ! sysctl -p "$f" >/dev/null 2>&1; then
        # nf_conntrack может быть недоступен до загрузки модуля
        log_warn "Некоторые параметры sysctl не применились (nf_conntrack будет доступен позже)."
        sysctl -p "$f" 2>/dev/null || true
    fi
}

# ==============================================================================
# Фаервол и безопасность
# ==============================================================================

# Определение реального SSH-порта(ов) для корректного правила UFW.
# Без этого ufw limit 22/tcp + default deny incoming отрезает доступ к серверу
# после ufw enable, если SSH поднят на нестандартном порту (Issue #91).
# Функция самодостаточна: вызывается на шаге 4, ДО подключения awg_common.sh
# (и на шаге 0 - проверка значения --ssh-port).
# Источники:
#   1. CLI_SSH_PORT (--ssh-port=, ручной override, список через запятую) - авторитетно
#   иначе ОБЪЕДИНЕНИЕ (union, не fallback - так не пропустим реальный порт):
#   2. sshd -T   (эффективный конфиг: `Port` И `ListenAddress host:port`, учитывает drop-ins)
#   3. ss -tlnp  (реальные listening-сокеты sshd: ground truth для ListenAddress)
#   4. /etc/ssh/sshd_config + sshd_config.d/*.conf (парсинг, только если 2-3 пусты)
#   5. 22 (дефолт, если ничего не найдено)
# Выводит уникальные валидные порты (1-65535) через пробел в stdout.
# Заданный --ssh-port без единого допустимого порта: пустой вывод и код 1.
# ВАЖНО: внутри только log_warn/log_error (stderr); log() пишет в stdout и
# испортил бы перехват $(detect_ssh_ports).
detect_ssh_ports() {
    local ports="" p pp valid="" _override=0 _ok bad=""
    # awk: достаёт порт из строк `port N` и `listenaddress host:port`
    # (IPv4 и [IPv6]); голый адрес без порта пропускается.
    local awk_ports='tolower($1)=="port"&&$2~/^[0-9]+$/{print $2} tolower($1)=="listenaddress"{v=$2; if(v~/\]:[0-9]+$/){sub(/.*\]:/,"",v); print v} else if(v~/^[0-9.]+:[0-9]+$/){sub(/.*:/,"",v); print v}}'

    if [[ -n "$CLI_SSH_PORT" || "${CLI_SSH_PORT_SET:-0}" -eq 1 ]]; then
        _override=1
        # Пустой элемент (22, или 22,,2222) - тоже ошибка: так выглядит подстановка
        # незаданной переменной, и нужный порт потерялся бы молча.
        [[ ",${CLI_SSH_PORT}," =~ ,[[:space:]]*, ]] && bad="(пустой элемент)"
        # 1. Ручной override - авторитетный источник
        ports="${CLI_SSH_PORT//,/ }"
    else
        # 2. sshd -T: эффективная конфигурация (Port + ListenAddress, drop-ins)
        if command -v sshd &>/dev/null; then
            ports+=" $(sshd -T 2>/dev/null | awk "$awk_ports" | tr '\n' ' ')"
        fi
        # 3. ss: реальные listening-сокеты sshd. Объединяем, не fallback -
        #    ловит ListenAddress-порт, даже если sshd -T печатает дефолтный port 22.
        if command -v ss &>/dev/null; then
            ports+=" $(ss -H -tlnp 2>/dev/null | awk '/"sshd"/{n=split($4,a,":"); print a[n]}' | tr '\n' ' ')"
        fi
        # 4. Парсинг конфигов - только если sshd -T и ss ничего не дали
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

    # Валидация (десятичная 1-65535, 10# против octal) + дедуп с сохранением порядка
    # Разбор без раскрытия шаблонов: `for p in $ports` превращал бы
    # --ssh-port='*' в имена файлов текущего каталога.
    local -a _plist=()
    IFS=$' \t\n' read -r -d '' -a _plist <<< "$ports" || true
    for p in "${_plist[@]}"; do
        _ok=0
        # Не больше пяти значащих цифр ДО арифметики: $((10#...)) идёт по модулю
        # 2^64, и 18446744073709551638 превращалось в 22. Ведущие нули допустимы.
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
        log_error "--ssh-port='${CLI_SSH_PORT}': не порт: ${bad}. Явный список принимается только целиком - иначе UFW открыл бы не все нужные порты. Исправьте --ssh-port."
        return 1
    fi

    # 5. Дефолт, если детект ничего валидного не дал
    if [[ -z "$valid" ]]; then
        # Заданный --ssh-port без единого допустимого порта - отказ, а не 22:
        # флаг нужен ровно для нестандартного SSH, и подмена на 22 при включении
        # UFW отрезала бы доступ к серверу. Автодетект здесь не выполнялся.
        if [[ "$_override" -eq 1 ]]; then
            log_error "--ssh-port='${CLI_SSH_PORT}' не содержит ни одного допустимого порта (1-65535). UFW не будет включён с портом 22 - исправьте --ssh-port."
            return 1
        fi
        valid="22"
    fi
    printf '%s' "$valid"
}

# Образы Ubuntu в Oracle Cloud при загрузке поднимают свои правила iptables
# (/etc/iptables/rules.v4 через netfilter-persistent), которые кончаются
# `-j REJECT --reject-with icmp-host-prohibited` в INPUT и FORWARD.
# Установка ufw удаляет netfilter-persistent, но загруженные правила остаются
# в ядре до следующей загрузки, а UFW дописывает свои переходы ниже них: порт
# VPN и ответы клиентам отбиваются до ещё одной перезагрузки. Удаляется ровно
# этот REJECT, если он стоит выше первого перехода UFW в цепочке И та же строка
# есть в сохранённых правилах образа, то есть он поднят при загрузке и после
# следующей перезагрузки исчез бы сам. REJECT выше UFW, которого в файле нет,
# может быть правилом администратора: он остаётся, с предупреждением. Любые
# другие правила и тот же REJECT ниже UFW не трогаются. Шаг не роняет никогда.
# IMAGE_RULES_V4 подменяет путь к файлу (тесты).
remove_image_reject_above_ufw() {
    command -v iptables >/dev/null 2>&1 || return 0
    local chain rules line pos ufw_pos reject_pos _pass
    local saved="${IMAGE_RULES_V4:-/etc/iptables/rules.v4}"
    for chain in INPUT FORWARD; do
        # Одно удаление за проход; предел не даёт зациклиться на странном iptables.
        for _pass in 1 2 3 4 5; do
            rules=$(iptables -w 5 -S "$chain" 2>/dev/null) || {
                log_warn "Не удалось прочитать правила iptables в $chain (код $?). Если образ оставил REJECT выше UFW (Oracle Cloud), трафик VPN будет блокироваться до перезагрузки. Проверьте: iptables -S $chain"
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
                _AWG_TODO=1 log_warn "REJECT выше UFW в $chain блокирует трафик VPN. Его нет в $saved, это может быть ваше собственное правило, и установщик его не трогает. Если вы его не ставили, удалите: iptables -D $chain -j REJECT --reject-with icmp-host-prohibited"
                break
            fi
            if iptables -w 5 -D "$chain" -j REJECT --reject-with icmp-host-prohibited 2>/dev/null; then
                log "Удалено правило образа выше UFW: -A $chain -j REJECT --reject-with icmp-host-prohibited (его ставят образы Oracle Cloud; оно блокировало бы трафик VPN до следующей перезагрузки)."
            else
                _AWG_TODO=1 log_warn "Не удалось удалить правило образа выше UFW в $chain. Трафик VPN может блокироваться до перезагрузки. Удалите вручную: iptables -D $chain -j REJECT --reject-with icmp-host-prohibited"
                break
            fi
        done
    done
    return 0
}

setup_improved_firewall() {
    log "Настройка UFW..."
    if ! command -v ufw &>/dev/null; then install_packages ufw; fi

    # Определяем основной сетевой интерфейс для правила маршрутизации
    local main_nic
    main_nic=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}')
    if [[ -z "$main_nic" ]]; then
        log_warn "Не удалось определить сетевой интерфейс для UFW route."
    fi

    # Определяем реальный SSH-порт(ы), чтобы не отрезать доступ при нестандартном порту (Issue #91)
    local ssh_ports _sp
    # Отказ разбора --ssh-port - до любых вызовов ufw (включая удаление
    # правила старого порта ниже).
    ssh_ports=$(detect_ssh_ports) || die "Некорректный --ssh-port: '${CLI_SSH_PORT}'. Настройка UFW остановлена, правила не менялись."
    log "SSH-порт(ы) для правила UFW: ${ssh_ports}"

    # Смена порта при переустановке: удаляем правило старого порта до добавления
    # нового, иначе старый UDP-порт остаётся открытым навсегда - единственный
    # другой ufw delete живёт в uninstall и читает уже перезаписанный конфиг
    # (Issue #175). SSH limit-правила сознательно не трогаем: авто-удаление
    # SSH-правила при неверно определённом порте отрезало бы доступ к серверу.
    if [[ -n "${PREV_AWG_PORT:-}" && "$PREV_AWG_PORT" =~ ^[0-9]+$ \
          && "$PREV_AWG_PORT" != "$AWG_PORT" ]]; then
        if ufw delete allow "${PREV_AWG_PORT}/udp" >/dev/null 2>&1; then
            log "UFW: правило старого порта ${PREV_AWG_PORT}/udp удалено (порт изменён на ${AWG_PORT})."
            # Успех - снимаем отложенное удаление из awgsetup_cfg.init. При
            # неудаче ключ остаётся: следующий запуск повторит попытку, а не
            # потеряет её навсегда (PR #176).
            sed -i '/^export PREV_AWG_PORT=/d' "$CONFIG_FILE" 2>/dev/null \
                || log_warn "Не удалось убрать PREV_AWG_PORT из $CONFIG_FILE."
            PREV_AWG_PORT=""
        else
            log_warn "UFW: не удалось удалить правило старого порта ${PREV_AWG_PORT}/udp (возможно, правила нет). Попытка повторится при следующем запуске установки."
        fi
    fi

    local ufw_errors=0
    if ufw status 2>/dev/null | grep -q inactive; then
        log "UFW неактивен. Настройка..."
        ufw default deny incoming  || { log_warn "UFW: ошибка default deny incoming"; ufw_errors=1; }
        ufw default allow outgoing || { log_warn "UFW: ошибка default allow outgoing"; ufw_errors=1; }
        for _sp in $ssh_ports; do
            ufw limit "${_sp}/tcp" comment "SSH Rate Limit" || { log_warn "UFW: ошибка limit SSH (порт ${_sp})"; ufw_errors=1; }
        done
        ufw allow "${AWG_PORT}/udp" comment "AmneziaWG VPN" || { log_warn "UFW: ошибка allow VPN port"; ufw_errors=1; }
        if [[ -n "$main_nic" ]]; then
            ufw route allow in on awg0 out on "$main_nic" comment "AmneziaWG Routing" \
                || { log_warn "UFW: ошибка route rule"; ufw_errors=1; }
            log "Правило маршрутизации VPN добавлено (awg0 → ${main_nic})."
        fi
        if [[ "$ufw_errors" -ne 0 ]]; then
            log_error "Одна или несколько правил UFW не применились. Проверьте настройки вручную."
            return 1
        fi
        log "Правила UFW добавлены."
        log_warn "--- ВКЛЮЧЕНИЕ UFW ---"
        log_warn "UFW разрешит SSH ТОЛЬКО на порту(ах): ${ssh_ports}. Убедитесь, что подключаетесь по нему."
        if [[ "$ssh_ports" != "22" ]]; then
            log_warn "ВНИМАНИЕ: SSH на нестандартном порту. Если порт определён неверно - доступ к серверу пропадёт."
            log_warn "Override при необходимости: --ssh-port=ПОРТ"
        fi
        local confirm_ufw="y"
        if [[ "$AUTO_YES" -eq 0 ]]; then
            sleep 5
            read -rp "Включить UFW? [y/N]: " confirm_ufw < /dev/tty
        else
            log "Автоматическое включение UFW (--yes)."
        fi
        if ! [[ "$confirm_ufw" =~ ^[[:space:]]*[Yy]([Ee][Ss])?[[:space:]]*$ ]]; then
            log_warn "UFW настроен, но не активирован по вашему выбору."
            _AWG_TODO=1 log_warn "Сервер работает БЕЗ фаервола. Включить позже: sudo ufw enable"
            return 0
        fi
        if ! ufw --force enable; then die "Ошибка включения UFW."; fi
        log "UFW включен."
        # Маркер: UFW был включён нашим установщиком (а не пользователем заранее).
        # Используется в step_uninstall чтобы решить, безопасно ли отключать UFW.
        # Защита от destructive uninstall на VPS где UFW использовался для SSH/web
        # hardening ДО установки нашего скрипта (audit).
        touch "$AWG_DIR/.ufw_enabled_by_installer" 2>/dev/null || \
            log_warn "Не удалось создать UFW marker — uninstall не сможет отключить UFW автоматически."
    else
        log "UFW активен. Обновление правил..."
        for _sp in $ssh_ports; do
            ufw limit "${_sp}/tcp" comment "SSH Rate Limit" || { log_warn "UFW: ошибка limit SSH (порт ${_sp})"; ufw_errors=1; }
        done
        ufw allow "${AWG_PORT}/udp" comment "AmneziaWG VPN" || { log_warn "UFW: ошибка allow VPN port"; ufw_errors=1; }
        if [[ -n "$main_nic" ]]; then
            ufw route allow in on awg0 out on "$main_nic" comment "AmneziaWG Routing" \
                || { log_warn "UFW: ошибка route rule"; ufw_errors=1; }
        fi
        if [[ "$ufw_errors" -ne 0 ]]; then
            log_error "Одна или несколько правил UFW не применились. Проверьте настройки вручную."
            return 1
        fi
        ufw reload || log_warn "Ошибка перезагрузки UFW."
        log "Правила обновлены."
    fi
    remove_image_reject_above_ufw
    log "UFW настроен."
    log "$(ufw status verbose 2>&1)"
    return 0
}

secure_files() {
    log "Установка безопасных прав доступа..."
    # _sf_mode <700|600> <путь>: без ACL - chmod на режим; с ACL (знак + в ls -l)
    # только снять права остальных и оставить группу: у такого файла она и есть
    # маска ACL, chmod 700/600 обнулил бы её, и права, выданные через ACL
    # (например, боту), перестали бы действовать (issue #437).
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
    log "Права доступа установлены."
}

setup_fail2ban() {
    log "Настройка Fail2Ban..."
    if ! command -v fail2ban-client &>/dev/null; then
        install_packages fail2ban
        # Маркер: пакет fail2ban доустановлен нашим установщиком (а не стоял
        # до него). step_uninstall выполняет purge fail2ban только при наличии
        # маркера, чтобы не снести SSH-защиту, настроенную пользователем заранее
        # (симметрично .ufw_enabled_by_installer).
        if command -v fail2ban-client &>/dev/null; then
            touch "$AWG_DIR/.fail2ban_installed_by_installer" 2>/dev/null || \
                log_warn "Не удалось создать fail2ban marker - uninstall не будет удалять пакет fail2ban."
        fi
    fi
    if ! command -v fail2ban-client &>/dev/null; then
        log_warn "Fail2ban не установлен, пропускаем."
        return 1
    fi

    # banaction=ufw действует только при активном UFW: если на шаге 4
    # пользователь отказался включать UFW, баны добавляются в неактивный
    # набор правил и фактически не работают (fail2ban при этом "зелёный").
    if ufw status 2>/dev/null | grep -q inactive; then
        _AWG_TODO=1 log_warn "UFW не активен: fail2ban-баны (banaction=ufw) не действуют, пока UFW выключен. Включить: sudo ufw enable"
    fi

    # Debian: journald вместо rsyslog, нужен python3-systemd
    if [[ "${OS_ID:-}" == "debian" ]]; then
        install_packages python3-systemd
    fi

    mkdir -p /etc/fail2ban/jail.d 2>/dev/null

    # Backend: systemd для Debian и Ubuntu (нет rsyslog)
    local f2b_backend="systemd"

    cat > /etc/fail2ban/jail.d/amneziawg.conf << JAILEOF || { log_warn "Ошибка записи jail.d/amneziawg.conf"; return 1; }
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
    # Одну секунду, сервис перезапускается...
    sleep 1

    if systemctl is-active --quiet fail2ban; then
        log "Fail2Ban настроен и перезапущен."
    else
        log_warn "Ошибка перезапуска fail2ban"
    fi
    return 0
}

# ==============================================================================
# Проверка статуса сервиса
# ==============================================================================

check_service_status() {
    log "Проверка статуса сервиса..."
    local ok=1

    if systemctl is-failed --quiet awg-quick@awg0; then
        log_error "Сервис FAILED!"
        ok=0
    fi

    if ! ip addr show awg0 &>/dev/null; then
        log_error "Интерфейс awg0 не найден!"
        ok=0
    fi

    # timeout: перезапуск установщика поверх сервера с раздутыми вручную
    # I1-I5 иначе повис бы здесь навсегда (#228). Отказ ниже и так громкий.
    # Вывод awg show (и ss ниже) читаем из переменной, а не через конвейер:
    # grep -q выходит на первом совпадении, строка interface печатается первой,
    # и при сотнях пиров следующая запись awg получает SIGPIPE - под pipefail
    # проверка отказывала на работающем интерфейсе.
    local _show_all _show_awg0 _ss_out
    _show_all=$(timeout 10 awg show 2>/dev/null) || _show_all=""
    if ! grep -qF -- "interface: awg0" <<< "$_show_all"; then
        log_error "awg show не видит интерфейс!"
        ok=0
    fi

    # Проверка порта
    local port_check=${AWG_PORT:-0}
    if [[ "$port_check" -eq 0 ]] && [[ -f "$CONFIG_FILE" ]]; then
        # shellcheck source=/dev/null
        port_check=$(safe_read_config_key "AWG_PORT" "$CONFIG_FILE")
        port_check=${port_check:-0}
    fi
    if [[ "$port_check" -ne 0 ]]; then
        _ss_out=$(ss -lunp) || _ss_out=""
        if ! grep -qF -- ":${port_check} " <<< "$_ss_out"; then
            log_error "Порт $port_check/udp не прослушивается!"
            ok=0
        fi
    fi

    # Проверка AWG 2.0 параметров. Строку jc awg show печатает только при
    # ненулевом значении (amneziawg-tools show.c). Если её нет, а строки S или
    # H на месте, интерфейс работает с Jc = 0, и это сверяется с заданным Jc:
    # ноль, которого никто не задавал, - расхождение, а не норма. Jmin/Jmax
    # признаком активной обфускации не служат: при Jc = 0 они ни на что не влияют.
    _show_awg0=$(timeout 10 awg show awg0 2>/dev/null) || _show_awg0=""
    if grep -qE '^[[:space:]]*jc:' <<< "$_show_awg0"; then
        log "Параметры обфускации AmneziaWG ${AWG_PROTOCOL:-2.0} активны."
    elif grep -qE '^[[:space:]]*(s[1-4]|h[1-4]):' <<< "$_show_awg0"; then
        if [[ -z "${AWG_Jc:-}" || "${AWG_Jc}" =~ ^0+$ ]]; then
            log "Параметры обфускации AmneziaWG ${AWG_PROTOCOL:-2.0} активны (Jc = 0: junk-пакеты выключены)."
        else
            log_warn "На интерфейсе Jc = 0 (в awg show нет строки jc), а задан Jc=${AWG_Jc}: junk-пакеты не отправляются."
        fi
    else
        log_warn "Параметры обфускации AmneziaWG ${AWG_PROTOCOL:-2.0} не обнаружены в awg show."
    fi

    if [[ "$ok" -eq 1 ]]; then
        log "Статус сервиса и интерфейса OK."
        return 0
    else
        return 1
    fi
}

# ==============================================================================
# Диагностика
# ==============================================================================

# Отчёт собирают для вставки в ПУБЛИЧНЫЙ issue: наш же шаблон бага просит приложить
# его содержимое. Значения ключей вырезает одна общая функция, а не отдельная
# маскировка в каждой секции: секции со временем добавляются, и разовая маскировка
# внутри одной из них расходится с остальными. Именно так PresharedKey и оказался в
# отчёте открытым, пока в соседней строке маскировался PrivateKey.
# Применяется в ДВУХ точках (одна реализация, не два источника правды): на выходе
# всего отчёта и отдельно к серверному конфигу.
# ВАЖНО: второй рубеж закрывает ТОЛЬКО серверный конфиг. Вывод awg show и журнал
# через него не проходят, так что при отвязанном внешнем конвейере утекут именно они.
# ВАЖНО: маскировка AWG_ENDPOINT ниже по функции - осознанное исключение из правила
# "одна функция": она прячет адрес, а не ключ, и живёт своей строкой.
#
# Выражения КОНТЕКСТНЫЕ. Безъякорная редакция резала значение всюду, где встречалось
# имя ключа, и портила чужие поля: имя сервера - свободный текст, где разрешены
# пробелы и знак равенства, поэтому строка вида AWG_SERVER_NAME с текстом
# "PrivateKey = Office" внутри теряла и значение, и закрывающую кавычку. Имена
# клиентов от этого защищены валидацией ^[a-zA-Z0-9_-]+$ (она живёт в
# manage_amneziawg.sh и awg_common.sh, не здесь), но правленный руками #_Name может
# содержать что угодно.
#
# Четыре контекста:
#   1. строка конфигурации В НАЧАЛЕ СТРОКИ, с необязательным символом комментария.
#      Он нужен НЕ потому, что awg разберёт такую строку: он её как раз отбрасывает
#      целиком (config_read_line обрезает всё от первой решётки ДО разбора). Нужен
#      потому, что значение физически лежит в файле, который вставят в публичный
#      issue. Маскируем ДО КОНЦА СТРОКИ: разбор вычищает пробелы перед разбором,
#      поэтому запись вида "PrivateKey = AA BB=" валидна, и обрезка по первому
#      пробелу оставила бы хвост ключа в отчёте.
#   2. метка вывода awg show в начале строки. HeaderProtectionKey здесь обязателен:
#      awg show печатает его ОТКРЫТЫМ ТЕКСТОМ (show.c: key() вместо masked_key()),
#      в отличие от приватного и общего ключей, которые прячет сам. Заодно снимается
#      вопрос про WG_HIDE_KEYS=never.
#   3. "Line unrecognized: ..." - без якоря. awg печатает в stderr строку УЖЕ
#      ОЧИЩЕННУЮ (обрезана по решётке, пробелы удалены) и обёрнутую в обратный
#      апостроф с закрывающей кавычкой. Отсюда ".?" в выражении: он пропускает этот
#      апостроф. НЕ УДАЛЯТЬ ".?": без него настоящая строка не совпадает вовсе.
#      Ветка error срабатывает на ЛЮБОЙ неопознанной строке: опечатка в имени ключа,
#      ключ не в своей секции (PrivateKey внутри [Peer] уедет в stderr целиком),
#      ключ чужой реализации. Дописанный руками параметр третьей линии - лишь один
#      из случаев, а не единственный.
#      Имя берётся из полного списка параметров, которые разбирает awg (key_match
#      в src/config.c), а не только из трёх ключей: имя параметра не в своей
#      секции (RandomTrailers в [Peer], ListenPort у старых tools) нужно в разборе,
#      а значение скрывается всегда, потому что в неопознанной строке может
#      оказаться что угодно.
#   3б. "Line unrecognized: ...", которую не замаскировало правило 3, скрывается
#      целиком. awg выбрасывает из строки пробелы, поэтому обычные ошибки ручной
#      правки дают строку без известного имени и знака равенства перед значением:
#      пропущенный "=" (`PrivateKeyЗНАЧЕНИЕ'), опечатка в имени (`PrivatKey=...'),
#      двоеточие вместо "=", хвост ключа, перенесённый редактором на следующую
#      строку. Эвристику «буквы, потом =» для имени здесь применять нельзя: хвост
#      ключа base64 сам кончается на "=" и сошёл бы за имя.
#   4. "Key is not the correct length or format: ..." - то же место, но имени ключа
#      в сообщении НЕТ вовсе, поэтому по имени его не поймать.
#   4б. "Unable to parse IP address: `...'" - для значения без точки и двоеточия,
#      то есть заведомо не адреса. Так awg отвечает на AllowedIPs, в которое попал
#      ключ: печатается часть ДО первой "/", и она бывает короче 20 символов, так
#      что правило 5 её не достаёт.
#   5. значение в обратном апострофе и кавычке, целиком похожее на ключ (символы
#      base64, не короче 20). Так amneziawg-tools повторяют значение в десятке
#      сообщений (`Unable to parse %s: `%s'', адреса, endpoint, fwmark), и ключ,
#      попавший в чужое поле, иначе ушёл бы открытым текстом. Адреса, порты,
#      endpoint и числа содержат точки или двоеточия либо короче, поэтому остаются
#      видны и полезны в разборе.
# ВАЖНО: якоря у 1 и 2 означают, что эти формы НЕ ловятся в секции Service Status,
# где systemctl status добавляет свой префикс со штампом времени. Журнальная секция
# этим не страдает: journalctl вызывается там с --output=cat, то есть без префикса.
# Регистронезависимость (флаг I) - разбор конфига тоже регистронезависим (strncasecmp).
#
# ПЯТЬ СТРОКОВЫХ ЛИТЕРАЛОВ UPSTREAM, на которых всё держится: "private key:",
# "header protection key:", "Line unrecognized:", "Key is not the correct length or
# format:", "Unable to parse IP address:", плюс форма `значение' у повторённых
# значений (правило 5), и список имён параметров правила 3. Сверены с
# amneziawg-tools ee0f0a9 (src/config.c, src/show.c) 25 aug 2026, форма значений -
# с тегом v3.1.20260812 17 sep 2026.
# Переформулируют любой - фильтр молча перестанет совпадать, а тесты останутся
# зелёными, потому что зашивают те же строки. ПЕРЕСВЕРЯТЬ при обновлении tools.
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

# _diag_sysattr <файл>: значение атрибута модуля из /sys для --diagnostic.
# «Нет файла», «нет прав» и «пусто» - разные состояния, в отчёте их не сливаем.
_diag_sysattr() {
    local x
    if [[ ! -e "$1" ]]; then echo "N/A (нет файла)"
    elif [[ ! -r "$1" ]]; then echo "N/A (нет прав на чтение)"
    elif ! x=$(cat "$1" 2>/dev/null); then echo "N/A (ошибка чтения)"
    else echo "${x:-(пусто)}"
    fi
}

# _diag_module_info <каталог в /sys>: сведения о модуле для --diagnostic.
# modinfo описывает ФАЙЛ модуля на диске, а работает ЗАГРУЖЕННЫЙ модуль. Печатаем
# оба, подписав, и сравниваем srcversion. Расхождение не доказывает одну причину:
# чаще всего модуль обновлён и не перезагружен, но modinfo может найти и другой файл.
# Аргумент - каталог модуля в /sys; тесты подставляют свой.
_diag_module_info() {
    local sysd="${1:-/sys/module/amneziawg}" loaded_src="" disk_src="" mi
    echo "Загруженный модуль (${sysd}):"
    if [[ -d "$sysd" ]]; then
        echo "  version:    $(_diag_sysattr "$sysd/version")"
        echo "  srcversion: $(_diag_sysattr "$sysd/srcversion")"
        [[ -r "$sysd/initstate" ]] && echo "  initstate:  $(_diag_sysattr "$sysd/initstate")"
        [[ -r "$sysd/srcversion" ]] && loaded_src=$(cat "$sysd/srcversion" 2>/dev/null)
    else
        echo "  N/A (модуль не загружен)"
    fi
    echo "Файл модуля на диске (modinfo):"
    if ! command -v modinfo >/dev/null 2>&1; then
        echo "  N/A (команды modinfo нет)"
    elif mi=$(modinfo amneziawg 2>/dev/null); then
        echo "$mi"
        disk_src=$(printf '%s\n' "$mi" | awk '/^srcversion:/{print $2; exit}')
    else
        echo "  N/A (modinfo не нашёл модуль)"
    fi
    if [[ -n "$loaded_src" && -n "$disk_src" ]]; then
        if [[ "$loaded_src" == "$disk_src" ]]; then
            echo "srcversion: загруженный модуль совпадает с файлом на диске"
        else
            echo "srcversion: РАЗЛИЧАЕТСЯ - обычно модуль обновлён, но не перезагружен (перезагрузка сервера); реже modinfo нашёл другой файл модуля"
        fi
    fi
}

create_diagnostic_report() {
    # --diagnostic вызывается ДО initialize_setup (где живёт основной root-check):
    # под обычным пользователем запись в /root/awg падает на каждом log_msg,
    # отчёт не создаётся, а exit 0 выглядел бы как ложный успех.
    if [ "$(id -u)" -ne 0 ]; then die "Запустите скрипт от root (sudo bash $0 --diagnostic)."; fi
    log "Создание диагностики..."
    local rf _diag_umask
    rf="$AWG_DIR/diag_$(date +%F_%T).txt"
    # Файл создаётся редиректом ДО chmod, поэтому режим на момент создания задаёт
    # umask. Тот же приём, что для ключей в awg_common.sh: сузить права сразу, а не
    # чинить после. --diagnostic отрабатывает ДО secure_files, поэтому /root/awg
    # может быть создан с правами по умолчанию, и окно 0644 реально достижимо.
    _diag_umask=$(umask); umask 077
    {
        echo "=== AMNEZIAWG DIAGNOSTIC REPORT ==="
        echo ""
        echo "!!! ВНИМАНИЕ: значения PrivateKey, PresharedKey и HeaderProtectionKey"
        echo "!!! вырезаны везде, где они подписаны своим именем или меткой awg show."
        echo "!!! В отчёте остаются: IP-адреса, порты, маршруты, параметры обфускации,"
        echo "!!! имена и публичные ключи клиентов. Адрес сервера дополнительно скрыт."
        echo "!!! Перед публикацией в issue проверьте, что из этого вы не хотите раскрывать."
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
        # Второй рубеж ТОЙ ЖЕ функцией: одна реализация, две точки применения.
        # Дубля правды это не создаёт, а если внешний фильтр когда-нибудь отвяжут
        # от блока, самый опасный сырой ввод останется прикрытым.
        if [[ -f "$SERVER_CONF_FILE" ]]; then
            _mask_report_secrets < "$SERVER_CONF_FILE" || echo "ОШИБКА: не удалось прочитать или отфильтровать $SERVER_CONF_FILE"
        else
            echo "File not found"
        fi
        echo ""
        echo "--- Service Status ---"
        systemctl status awg-quick@awg0 --no-pager -l 2>/dev/null || echo "Service not found"
        echo ""
        echo "--- AWG Status ---"
        # 🔴 timeout обязателен: при переросших I1-I5 дамп интерфейса
        # зацикливается (amneziawg-linux-kernel-module#228), а это ровно та
        # команда, которую документация просит приложить к обращению. Без
        # границы попавший в дефект не смог бы собрать даже отчёт о нём.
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
        # Каскад (CASCADE.md) живёт вне awg0.conf: своя таблица, метка, ipset и правила mangle.
        # Без этого блока по отчёту нельзя понять, применено деление или нет (issue #212).
        if [ -f "$AWG_DIR/awg-routing.sh" ] || ip link show awg1 &>/dev/null; then
            # is-active печатает "inactive" И возвращает ненулевой код, поэтому подстановка
            # вида $(... || echo N/A) выдала бы ОБЕ строки сразу. Берём вывод, N/A - только на пустом.
            local _casc_active _casc_enabled _casc_out
            _casc_active=$(systemctl is-active awg-routing 2>/dev/null || true)
            _casc_enabled=$(systemctl is-enabled awg-routing 2>/dev/null || true)
            echo "unit awg-routing: active=${_casc_active:-N/A}, enabled=${_casc_enabled:-N/A}"
            # Ниже намеренно разделены "не нашёл" и "не смог посмотреть": если гасить stderr и
            # печатать одно и то же, отчёт превратит отказ команды в утверждение "правил нет",
            # и разбор уйдёт не туда. grep -m10 вместо | head -10: он не рвёт пайп, поэтому
            # pipefail не отдаёт 141 и ветка || не срабатывает после уже напечатанных строк.
            if _casc_out=$(ip rule show 2>&1); then
                grep -w fwmark <<< "$_casc_out" || echo "ip rule: правил по метке нет"
            else
                echo "ip rule: ПРОВЕРИТЬ НЕ УДАЛОСЬ: $(head -1 <<< "$_casc_out")"
            fi
            echo "table 100: $(ip route show table 100 2>/dev/null | tr '\n' '; ')"
            echo "ipset sets: $(ipset list -n 2>/dev/null | tr '\n' ' ' || echo 'N/A')"
            if _casc_out=$(ipset list ru 2>&1); then
                grep "Number of entries" <<< "$_casc_out" || echo "ipset ru: счётчик не найден"
            else
                echo "ipset ru: набора нет ($(head -1 <<< "$_casc_out"))"
            fi
            echo "ru.zone: $(stat -c '%y, %s байт' "$AWG_DIR/ru.zone" 2>/dev/null || echo 'файла нет')"
            if _casc_out=$(iptables -t mangle -S PREROUTING 2>&1); then
                grep -m10 -E "match-set|MARK" <<< "$_casc_out" || echo "mangle PREROUTING: правил каскада нет"
            else
                echo "mangle PREROUTING: ПРОВЕРИТЬ НЕ УДАЛОСЬ: $(head -1 <<< "$_casc_out")"
            fi
            # Грепаем именно "-o awg1", а не MASQUERADE: обычное MASQUERADE на внешний интерфейс
            # ставит сам установщик в PostUp, оно есть на ЛЮБОЙ установке, и по нему ветка "нет
            # правил" была бы недостижима, а отчёт показывал бы NAT на месте при отсутствующем
            # каскадном правиле. NAT проверяем обязательно: его скрипт ставит ПОСЛЕДНИМ, поэтому
            # оборванный запуск оставляет всё остальное на месте, а его - нет. Симптом при этом
            # обманчивый: российские сайты работают, остальное молчит, а отчёт без этой строки
            # показывал бы полностью исправный каскад.
            if _casc_out=$(iptables -t nat -S POSTROUTING 2>&1); then
                grep -m10 -- "-o awg1" <<< "$_casc_out" || echo "nat POSTROUTING: правила каскада (-o awg1) нет"
            else
                echo "nat POSTROUTING: ПРОВЕРИТЬ НЕ УДАЛОСЬ: $(head -1 <<< "$_casc_out")"
            fi
        else
            echo "не настроен"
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
                if [ -n "$_br_pos" ]; then echo "правило FORWARD: есть, позиция ${_br_pos}"; else echo "правило FORWARD: нет"; fi
            else
                echo "правило FORWARD: ПРОВЕРИТЬ НЕ УДАЛОСЬ: $(head -1 <<< "$_br_out")"
            fi
            if ! command -v ipset >/dev/null 2>&1; then
                echo "ipset: команды нет (пакет ipset не установлен)"
            elif _br_out=$(ipset list awg_block_ru 2>&1); then
                grep "Number of entries" <<< "$_br_out" || true
            else
                echo "ipset awg_block_ru: набора нет"
            fi
            echo "block-ru.zone: $(stat -c '%y, %s байт' "$AWG_DIR/block-ru.zone" 2>/dev/null || echo 'файла нет')"
        else
            echo "не включён"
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
        # Модуль по каждому загрузочному ядру, исходник, пакеты. Старый
        # помощник ответит «unknown mode» - это тоже ответ на вопрос поддержки.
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
    } | _mask_report_secrets > "$rf" || die "Ошибка записи отчета: $rf"
    umask "$_diag_umask"
    chmod 600 "$rf" || log_warn "Ошибка chmod отчета."
    log "Отчет: $rf"
}

# ==============================================================================
# Деинсталляция
# ==============================================================================

# Порты, правила UFW которых снимает --uninstall: AWG_PORT из init, отложенный
# PREV_AWG_PORT и ListenPort живого awg0.conf (порт меняет и manage port). Только
# номера 1-65535, без повторов; нечего прочитать - пусто. Угадывать 39743 больше
# нельзя: с случайным портом по умолчанию это было бы чужое правило.
_awg_uninstall_ports() {
    local p out="" init_port="" prev_port="" live_port=""
    if [[ -f "$CONFIG_FILE" ]]; then
        init_port=$(safe_read_config_key "AWG_PORT" "$CONFIG_FILE" 2>/dev/null)
        prev_port=$(safe_read_config_key "PREV_AWG_PORT" "$CONFIG_FILE" 2>/dev/null)
    fi
    # ListenPort так, как его применит awg (как _port_read_listen в manage): ключ
    # без учёта регистра, последняя из строк, без комментария после '#'.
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

# Запрет manage block-ru живёт вне $AWG_DIR: юнит, cron и набор ipset. Правило в
# FORWARD снимает ExecStop юнита (помощник ещё на месте, $AWG_DIR удаляется позже),
# остаток - здесь, иначе набор не удалится: на него ссылается правило.
_uninstall_block_ru() {
    local unit="${AWG_SYSTEMD_DIR:-/etc/systemd/system}/awg-block-ru.service" n=0
    local rule="FORWARD -i awg0 -m set --match-set awg_block_ru dst -j REJECT --reject-with icmp-admin-prohibited"
    if [[ -f "$unit" ]]; then
        systemctl disable --now awg-block-ru.service >/dev/null 2>&1 || log_warn "Не удалось остановить awg-block-ru.service."
        rm -f "$unit"
        systemctl daemon-reload >/dev/null 2>&1 || true
    fi
    rm -f "${AWG_CRON_DIR:-/etc/cron.d}/awg-block-ru"
    # shellcheck disable=SC2086  # правило намеренно делится на слова
    while (( n++ < 16 )) && iptables -w 10 -C $rule 2>/dev/null; do iptables -w 10 -D $rule 2>/dev/null || break; done
    if command -v ipset >/dev/null 2>&1; then
        ipset destroy awg_block_ru >/dev/null 2>&1 || true
        ipset destroy awg_block_ru_new >/dev/null 2>&1 || true
    fi
}

step_uninstall() {
    log "### ДЕИНСТАЛЛЯЦИЯ AMNEZIAWG ###"
    echo ""
    echo "ВНИМАНИЕ! Полное удаление AmneziaWG и конфигураций."
    echo "Процесс необратим!"
    echo ""
    local confirm="" backup="Y"
    if [[ "$AUTO_YES" -eq 0 ]]; then
        read -rp "Уверены? (введите 'yes'): " confirm < /dev/tty
        if [[ "$confirm" != "yes" ]]; then log "Деинсталляция отменена."; exit 1; fi
        read -rp "Создать бэкап перед удалением? [Y/n]: " backup < /dev/tty
    else
        log "Автоматическое подтверждение деинсталляции (--yes)."
    fi
    if [[ -z "$backup" || "$backup" =~ ^[[:space:]]*[Yy]([Ee][Ss])?[[:space:]]*$ ]]; then
        local bf bk_err="" bk_rb="" bk_rc=0 bk_ok=0 go=""
        bf="$HOME/awg_uninstall_backup_$(date +%F_%H-%M-%S).tar.gz"
        log "Создание бэкапа: $bf"
        # Архив рождается с правами 600 (umask), а не получает их chmod-ом после;
        # поэтому чужой файл на этом пути не переписывается: он сохранил бы свои права.
        # Код tar проверяется, и архив читается обратно: неудачный бэкап раньше
        # уходил в одну жёлтую строку, а удаление шло дальше вместе с ключами.
        if [[ -e "$bf" || -L "$bf" ]]; then
            bk_err="Путь бэкапа уже занят: $bf"
        else
            bk_err=$( (umask 077; tar -czf "$bf" -C / etc/amnezia "$AWG_DIR" --ignore-failed-read) 2>&1 ) || bk_rc=$?
            # Код 1 у GNU tar: файл менялся во время чтения (например, expiry.log
            # от cron). Архив при этом цел, решает чтение обратно.
            if (( bk_rc <= 1 )) && bk_rb=$(tar -tzf "$bf" 2>&1 > /dev/null); then
                bk_ok=1
            else
                rm -f "$bf"
                bk_err="$bk_rb"$'\n'"$bk_err"
            fi
            bk_err=$(printf '%s\n' "$bk_err" | grep -vF -e 'Removing leading' -e "\`/'" | grep . | head -n 3)
        fi
        if (( bk_ok )); then
            log "Бэкап создан: $bf"
            [[ -n "$bk_err" ]] && log_warn "tar предупредил при создании бэкапа, проверьте, всё ли в архиве:"$'\n'"$bk_err"
        else
            [[ -n "$bk_err" ]] && log_warn "$bk_err"
            if [[ "$AUTO_YES" -eq 1 ]]; then
                die "Бэкап не создан, удаление остановлено, на сервере ничего не изменено. Освободите место или устраните причину выше и повторите, либо запустите без --yes и подтвердите удаление без бэкапа."
            fi
            read -rp "Бэкап не создан. Удалить всё без бэкапа? (введите 'yes'): " go < /dev/tty
            if [[ "$go" != "yes" ]]; then log "Деинсталляция отменена, на сервере ничего не изменено."; exit 1; fi
            log_warn "Удаление продолжается без бэкапа, как подтверждено."
        fi
    fi
    # Загружаем флаг --no-tweaks из сохранённой конфигурации
    local saved_no_tweaks=0
    if [[ -f "$CONFIG_FILE" ]]; then
        # shellcheck source=/dev/null
        saved_no_tweaks=$(safe_read_config_key "NO_TWEAKS" "$CONFIG_FILE" 2>/dev/null) || saved_no_tweaks=0
        saved_no_tweaks=${saved_no_tweaks:-0}
    fi
    log "Остановка сервиса..."
    systemctl stop awg-quick@awg0 2>/dev/null
    # Изоляционные DROP-правила (issue #178): PostDown конфига на диске мог
    # уже не содержать -D DROP (прерванная переустановка on->off между шагами
    # 6 и 7) - добираем stale-правила явно, как в шаге 7.
    while iptables -D FORWARD -i awg0 -o awg0 -j DROP 2>/dev/null; do :; done
    while ip6tables -D FORWARD -i awg0 -o awg0 -j DROP 2>/dev/null; do :; done
    systemctl disable awg-quick@awg0 2>/dev/null
    modprobe -r amneziawg 2>/dev/null || true
    # v5.12.0+: автовосстановление модуля при обновлении ядра.
    # Удаляем apt hook и systemd unit ДО apt purge, чтобы хук не сработал
    # во время purge amneziawg-dkms (helper попытался бы пересобрать DKMS,
    # но пакета уже нет). Файлы могут отсутствовать у установок до v5.12.0 —
    # все операции idempotent.
    log "Удаление компонентов автовосстановления модуля (v5.12.0+)..."
    if systemctl is-enabled amneziawg-ensure-module.service &>/dev/null; then
        systemctl disable amneziawg-ensure-module.service 2>/dev/null || true
    fi
    rm -f /etc/systemd/system/amneziawg-ensure-module.service \
        /etc/apt/apt.conf.d/99-amneziawg-post-kernel \
        /etc/logrotate.d/amneziawg-ensure-module \
        /usr/local/sbin/amneziawg-ensure-module \
        2>/dev/null
    # Также подчищаем staging dotfiles, оставшиеся от прерванного install (atomic deploy).
    rm -f /etc/systemd/system/.amneziawg-ensure-module.service.new \
        /etc/apt/apt.conf.d/.99-amneziawg-post-kernel.new \
        /etc/logrotate.d/.amneziawg-ensure-module.new \
        /usr/local/sbin/.amneziawg-ensure-module.new \
        2>/dev/null || true
    rm -f /var/log/amneziawg-ensure-module.log* 2>/dev/null || true
    rm -rf /var/lib/amneziawg /run/amneziawg 2>/dev/null || true
    # Запрет повторов apt (CVE-2026-109518) действует и на apt-get purge ниже;
    # убирает его очистка при выходе. Копию, оставленную убитым запуском, он
    # тоже подхватывает, и она уходит при выходе. --soft: если файл не
    # записался, удаление идёт дальше с предупреждением, а не обрывается.
    _apt_noretry_enable --soft || true
    # Защита от CVE-2026-98432: юнит, правило и помощник. stop отдельно от
    # юнита - на случай, если юнит уже выключен, а правило осталось.
    log "Удаление защиты от CVE-2026-98432 (amneziawg-ipopts-guard)..."
    systemctl disable --now amneziawg-ipopts-guard.service 2>/dev/null || true
    if [[ -x /usr/local/sbin/amneziawg-ipopts-guard ]]; then
        /usr/local/sbin/amneziawg-ipopts-guard stop 2>/dev/null || true
        # Помощник удаляется следом, и помнить о правиле станет некому.
        local _gst=0
        /usr/local/sbin/amneziawg-ipopts-guard status || _gst=$?
        if [[ "$_gst" -eq 0 ]]; then
            log_warn "Правило против CVE-2026-98432 снять не удалось, оно уйдёт после перезагрузки. Снять сейчас: iptables -t raw -D PREROUTING -p tcp -m u32 --u32 \"0>>24&0xF=6:15\" -m comment --comment amneziawg-ipopts-guard -j DROP"
        elif [[ "$_gst" -ne 1 ]]; then
            log_warn "Снятие правила против CVE-2026-98432 не подтверждено (проверка правила не удалась, код $_gst). Проверить: iptables -t raw -S PREROUTING; снять: iptables -t raw -D PREROUTING -p tcp -m u32 --u32 \"0>>24&0xF=6:15\" -m comment --comment amneziawg-ipopts-guard -j DROP"
        fi
    fi
    rm -f /etc/systemd/system/amneziawg-ipopts-guard.service \
        /etc/systemd/system/.amneziawg-ipopts-guard.service.new \
        /usr/local/sbin/amneziawg-ipopts-guard \
        /usr/local/sbin/.amneziawg-ipopts-guard.new 2>/dev/null || true
    systemctl daemon-reload 2>/dev/null || true
    if [[ "$saved_no_tweaks" -eq 0 ]]; then
        log "Очистка правил UFW для AmneziaWG..."
        if command -v ufw &>/dev/null; then
            local _uport _uports
            # Удаление наших правил выполняется ВСЕГДА (idempotent)
            _uports=$(_awg_uninstall_ports)
            [[ -n "$_uports" ]] || log_warn "Порт VPN не найден ни в $CONFIG_FILE, ни в $SERVER_CONF_FILE: правило UFW для него проверьте сами (ufw status)."
            for _uport in $_uports; do
                ufw delete allow "${_uport}/udp" 2>/dev/null
            done
            # Для удаления route-правила нужно точное совпадение с тем как оно
            # было создано: "ufw route allow in on awg0 out on <nic>". Без "out on"
            # UFW не найдёт правило и оно останется в ufw status. Discussion #41.
            local _nic
            _nic=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}')
            if [[ -n "$_nic" ]]; then
                ufw route delete allow in on awg0 out on "$_nic" 2>/dev/null
            fi
            # Fallback: попытка удалить без out on (для совместимости со старыми правилами)
            ufw route delete allow in on awg0 2>/dev/null

            # ufw disable выполняется ТОЛЬКО если UFW был включён нашим установщиком.
            # Защита от destructive uninstall на VPS где UFW использовался для
            # SSH/web hardening ДО установки нашего скрипта (audit).
            # Backwards compat: старые установки без маркера сохраняют UFW активным.
            if [[ -f "$AWG_DIR/.ufw_enabled_by_installer" ]]; then
                log "Отключение UFW (был включён нашим установщиком)..."
                ufw --force disable 2>/dev/null
                rm -f "$AWG_DIR/.ufw_enabled_by_installer"
            else
                log "UFW оставлен активным (использовался до установки или старая версия инсталлятора)."
            fi
        fi
        log "Снятие блокировок Fail2Ban..."
        if command -v fail2ban-client &>/dev/null; then
            fail2ban-client unban --all 2>/dev/null || true
            systemctl stop fail2ban 2>/dev/null
        fi
    else
        log "Пропуск UFW/Fail2Ban (установка с --no-tweaks)."
    fi
    log "Удаление пакетов..."
    # Снять hold с PPA-пакетов (ставился на пиновом пути H0) ДО удаления PPA:
    # `apt-mark unhold` требует installed- или candidate-версию, а после удаления
    # PPA (ниже) кандидат исчезает и apt-mark падает 'Can't select ... version',
    # оставляя hold в dpkg-selection -> блокирует будущую переустановку. dpkg-
    # fallback чистит selection напрямую, если PPA уже убран прошлым прогоном.
    local _hp
    for _hp in amneziawg amneziawg-dkms; do
        apt-mark unhold "$_hp" >/dev/null 2>&1 || true
        if dpkg --get-selections "$_hp" 2>/dev/null | grep -q '[[:space:]]hold$'; then
            echo "$_hp deinstall" | dpkg --set-selections >/dev/null 2>&1 || true
        fi
    done
    # Готовые пакеты модуля на ARM (несут файл модуля в /lib/modules) - список до
    # purge, удаление отдельным вызовом ниже.
    local _kmods="" _kmods_rc=0
    _kmods=$(_awg_installed_kmod_pkgs) || _kmods_rc=$?
    if [[ "$saved_no_tweaks" -eq 0 ]]; then
        local _purge_pkgs=(amneziawg-dkms amneziawg-tools qrencode)
        # fail2ban purge-им только если сами его доустановили (маркер из
        # setup_fail2ban) - иначе пользовательская SSH-защита, стоявшая до
        # установщика, не должна исчезать вместе с VPN. Наш jail-файл
        # удаляется ниже в любом случае. Backwards compat: старые установки
        # без маркера сохраняют fail2ban установленным.
        if [[ -f "$AWG_DIR/.fail2ban_installed_by_installer" ]]; then
            _purge_pkgs+=(fail2ban)
        else
            log "fail2ban оставлен установленным (стоял до установщика или старая версия инсталлятора)."
        fi
        DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold purge -y "${_purge_pkgs[@]}" 2>/dev/null || log_warn "Ошибка purge."
    else
        DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold purge -y amneziawg-dkms amneziawg-tools qrencode 2>/dev/null || log_warn "Ошибка purge."
    fi
    # Отдельно, чтобы сбой этих пакетов не оставлял остальные; hold, если его
    # поставили руками, apt-get purge -y не даст снять.
    if (( _kmods_rc != 0 )); then
        log_warn "Не удалось спросить dpkg о готовых пакетах модуля (amneziawg-kmod-*). Проверьте: dpkg -l 'amneziawg-kmod-*'; найденные удалите: sudo apt-get purge -y <имя>."
    elif [[ -n "$_kmods" ]]; then
        local -a _kmod_pkgs=()
        local _kp _kout
        read -r -a _kmod_pkgs <<< "$_kmods"
        for _kp in "${_kmod_pkgs[@]}"; do
            apt-mark unhold "$_kp" >/dev/null 2>&1 || true
        done
        if ! _kout=$(DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold purge -y "${_kmod_pkgs[@]}" 2>&1); then
            log_warn "Не удалось удалить готовый пакет модуля: ${_kmods}. Ответ apt: $(printf '%s' "$_kout" | tr '\n' ' ' | tail -c 300)"
            log_warn "Удалите вручную: sudo apt-mark unhold ${_kmods} && sudo apt-get purge -y ${_kmods}"
        fi
    fi
    # apt-get autoremove здесь НЕ вызываем, как и в cleanup_system (Issue #84). Он чистит
    # всё, что apt считает ненужным, по всей системе, а не только оставшееся от нас; при
    # установке в #84 он так снял netplan-generator, и сервер после перезагрузки остался
    # без IP. Установки после исправления #223 помечают такие пакеты manual, старые - нет.
    # Явно поставленные пакеты (dkms, компилятор, заголовки ядра) autoremove не трогал и
    # раньше; теперь остаются и автоматические зависимости удалённых пакетов.
    log "Пакеты-зависимости, которые ставил установщик (dkms, build-essential, заголовки ядра и другие), оставлены. Если они не нужны, удалите их вручную через apt."
    log "Удаление PPA и файлов..."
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
        /etc/logrotate.d/amneziawg* || log_warn "Ошибка удаления файлов."
    if [[ "$saved_no_tweaks" -eq 0 ]]; then
        # Удаляем только наш собственный jail-файл.
        # Раньше здесь была эвристика "если jail.local содержит banaction = ufw,
        # удалить весь файл" — слишком широкий фильтр, мог снести чужой
        # jail.local с custom jails. Эвристика убрана (audit).
        # Если у юзера остался jail.local от очень старых версий нашего
        # инсталлятора — пусть сам решает что с ним делать.
        rm -f /etc/fail2ban/jail.d/amneziawg.conf 2>/dev/null
        # Если fail2ban не purge-ился (стоял до нас) - перезапускаем его без
        # нашего jail: выше он был остановлен (systemctl stop fail2ban).
        if command -v fail2ban-client &>/dev/null && [[ ! -f "$AWG_DIR/.fail2ban_installed_by_installer" ]]; then
            systemctl restart fail2ban 2>/dev/null || log_warn "Не удалось перезапустить fail2ban после удаления нашего jail."
        fi
    fi
    log "Удаление DKMS..."
    # Корректно снять DKMS-регистрацию (для всех версий amneziawg/*) и убрать
    # исходник в /usr/src, а не только состояние в /var/lib/dkms. Hold с PPA-
    # пакетов снят выше (до удаления PPA). `dkms status`: 'amneziawg/1.0.0, <kern>...'.
    if command -v dkms >/dev/null 2>&1; then
        local _dv
        while IFS= read -r _dv; do
            [[ -n "$_dv" ]] || continue
            if ! dkms remove -m amneziawg -v "$_dv" --all >/dev/null 2>&1; then
                log_warn "dkms remove amneziawg/$_dv не удался - дочищаю файлы вручную."
            fi
        done < <(dkms status 2>/dev/null | awk -F'[,/ ]+' '/^amneziawg[,/]/{print $2}' | sort -u)
    fi
    rm -rf /var/lib/dkms/amneziawg* /usr/src/amneziawg-* || log_warn "Ошибка удаления DKMS."
    # Подчистить возможно оставшийся собранный .ko (если dkms remove не отработал) + depmod.
    find /lib/modules -name 'amneziawg.ko*' -path '*/updates/dkms/*' -delete 2>/dev/null || true
    command -v depmod >/dev/null 2>&1 && depmod -a >/dev/null 2>&1 || true
    log "Восстановление sysctl..."
    # Только точные строки, которые писали legacy-версии нашего инсталлятора
    # (=1 для all/default/lo). Раньше удалялась ЛЮБАЯ строка с disable_ipv6 -
    # включая добавленные самим пользователем (например =0 override).
    if grep -qE '^net\.ipv6\.conf\.(all|default|lo)\.disable_ipv6[[:space:]]*=[[:space:]]*1[[:space:]]*$' /etc/sysctl.conf 2>/dev/null; then
        sed -i -E '/^net\.ipv6\.conf\.(all|default|lo)\.disable_ipv6[[:space:]]*=[[:space:]]*1[[:space:]]*$/d' /etc/sysctl.conf || log_warn "Ошибка sed sysctl.conf"
    fi
    sysctl -p --system 2>/dev/null
    rm -f /etc/apt/sources.list.d/*.bak-* "$AWG_DIR"/ubuntu.sources.bak-* 2>/dev/null || true
    log "Удаление cron и скриптов..."
    _uninstall_block_ru
    rm -f /etc/cron.d/awg-expiry 2>/dev/null
    log "Удаление рабочей папки $AWG_DIR..."
    # Копия лога снимается до удаления папки; последняя строка после удаления
    # пишется в копию и на экран, а не через log: log_msg создал бы папку лога снова.
    cp "$LOG_FILE" "$HOME/awg_uninstall.log" 2>/dev/null || true
    _awg_dir_remove || exit 1
    printf '%s\n' "[$(date +'%F %T')] INFO: === ДЕИНСТАЛЛЯЦИЯ ЗАВЕРШЕНА ===" | tee -a "$HOME/awg_uninstall.log" 2>/dev/null || true
    exit 0
}

# Разбор вывода «amneziawg-ensure-module --status» (контракт - в mode_status
# помощника). Принимается только целый отчёт: каждая запись со всеми своими
# ключами и допустимыми значениями, ровно одна запись о текущем ядре, по
# одной path/source/module/packages, ядра без повторов, последняя строка
# status и код, совпадающий с complete. Иначе отчёт не принят - «не знаю» не
# выдаётся за «всё в порядке». Неизвестные записи и лишние ключи в конце
# записи пропускаются (будущие версии помощника только добавляют).
# Заполняет _KS_OK (1 - принят), _KS_COMPLETE и массив _KS_KERNELS (записи
# kernel как есть).
_KS_OK=0 _KS_COMPLETE=0
_KS_KERNELS=()
# Аргументы: файл вывода, код возврата --status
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

# Предупреждения перед перезагрузкой по итоговому --status. Только
# предупреждения: код --repair-module решают этапы (обвязка, --repair,
# --finish).
_awg_kmod_status_warn() {
    local sf scode=0 k rel run mod hdr pkg how
    if ! sf="$(mktemp)"; then log_warn "Итоговое состояние ядер не проверено: не удалось создать временный файл."; return 0; fi
    _install_temp_files+=("$sf")
    timeout 60 "$AWG_ENSURE_HELPER" --status > "$sf" 2>> "$LOG_FILE" || scode=$?
    _awg_kmod_status_parse "$sf" "$scode"
    if [[ "$_KS_OK" -ne 1 ]]; then
        log_warn "Итоговое состояние ядер получить не удалось (amneziawg-ensure-module --status): перед перезагрузкой проверьте dkms status amneziawg и dpkg --audit сами."
        return 0
    fi
    for k in "${_KS_KERNELS[@]}"; do
        [[ "$k" =~ release=([^ ]+)\ running=([01])\ image=[01]\ module=([^ ]+)\ headers=([^ ]+)\ package=([^ ]+) ]] || continue
        rel="${BASH_REMATCH[1]}" run="${BASH_REMATCH[2]}" mod="${BASH_REMATCH[3]}" hdr="${BASH_REMATCH[4]}" pkg="${BASH_REMATCH[5]}"
        # Заголовки стоят - ставить их снова бесполезно, причина в другом.
        if [[ "$hdr" == ok ]]; then
            how="Заголовки стоят, но модуля нет (причина в строках выше): запустите --repair-module снова"
        else
            how="Поставьте linux-headers-$rel и запустите --repair-module снова"
        fi
        if [[ "$mod" == 0 && "$pkg" == unfinished ]]; then
            log_warn "Перед перезагрузкой: недонастроенное ядро $rel без модуля AmneziaWG - донастройка сделала бы его загрузочным без туннеля. $how, либо удалите это ядро."
        elif [[ "$run" -eq 1 && "$mod" == 0 ]]; then
            log_warn "Перед перезагрузкой: у текущего ядра $rel нет файла модуля AmneziaWG на диске, после перезагрузки туннеля не будет."
        elif [[ "$run" -eq 0 && "$mod" == 0 ]]; then
            log_warn "Перед перезагрузкой: у ядра $rel нет модуля AmneziaWG, в него не загружайтесь. $how, либо удалите это ядро."
        fi
        if [[ "$mod" == unknown ]]; then
            log_warn "Перед перезагрузкой: модуль ядра $rel проверить не удалось (каталог модулей не читается)."
        fi
        if [[ "$hdr" == broken ]]; then
            log_warn "Перед перезагрузкой: ссылка на заголовки ядра $rel битая (/lib/modules/$rel/build), модуль для него не собирается."
        fi
    done
    if [[ "$_KS_COMPLETE" -ne 1 ]]; then
        log_warn "Состояние ядер определено не полностью (часть проверок не удалась), подробности в $LOG_FILE."
    fi
}

# --repair-module: лечение модуля ядра на УЖЕ установленном сервере (трек K,
# ядро 7.0.0-38 и новее). Машину состояний не трогает и ни одной транзакции apt
# не делает: обычный повтор установщика здесь не годится, потому что шаг 1
# начинается с apt-get upgrade, а он на таком сервере падает раньше, чем
# появится новый помощник. Разворачивает новый помощник и его обвязку, затем
# помощник правит исходник и собирает модуль для ядер с заголовками, где его
# нет (--repair), и только если это удалось - донастраивает пакеты
# (dpkg --configure -a через --finish; тот не даёт сделать загрузочным
# недонастроенное ядро без модуля). Модуль не загружает, туннель не
# перезапускает, не перезагружает.
# Допуск положительный: пакет amneziawg-dkms есть, не в hold (hold ставят
# пиновый путь и ARM-пребилт), регистрация в DKMS одна и указывает на исходник
# пакета, apt не работает. Любой отказ - до каких-либо изменений.
repair_module_cmd() {
    local rc=0 hrc=0 frc=0 ver owner src out
    local -a reg=()
    if [[ "$(id -u)" -ne 0 ]]; then log_error "Запустите от root: sudo bash $0 --repair-module"; exit 1; fi
    log "### Восстановление модуля ядра AmneziaWG (--repair-module) ###"
    # Каждый запрос допуска закрывается при сбое: «не смог спросить» - отказ.
    local _q _e _prc=0
    _awg_kmod_prebuilt_present || _prc=$?
    if [[ "$_prc" -eq 0 ]]; then
        log_error "Стоит предсобранный пакет модуля (ARM), этот путь его не чинит."
        # Замер 3 nov 2026: после смены ядра модуль на таком сервере возвращает
        # обычный повторный запуск установщика, ключи и профили сохраняются.
        log_error "Модуль под новое ядро ставит обычный запуск установщика, без --repair-module: sudo bash $0"
        log_error "Запускайте его после перезагрузки, когда VPN не поднялся; установщик дважды попросит перезагрузку, после каждой запускайте ту же команду. Ключи и профили клиентов сохраняются."
        exit 1
    elif [[ "$_prc" -ne 1 ]]; then
        log_error "Не удалось спросить dpkg о предсобранных пакетах модуля. Ничего не меняю."; exit 1
    fi
    if ! _q=$(LC_ALL=C dpkg-query -W -f='${Status}' amneziawg-dkms 2>/dev/null); then
        _e=$(LC_ALL=C dpkg-query -W -f='${Status}' amneziawg-dkms 2>&1 >/dev/null || true)
        if [[ "$_e" != *"no packages found matching"* ]]; then
            log_error "Не удалось спросить dpkg о пакете amneziawg-dkms. Ничего не меняю."; exit 1
        fi
        _q="unknown ok not-installed"
    fi
    case "${_q##* }" in
        not-installed|config-files)
            log_error "Пакет amneziawg-dkms не установлен: чинить этим путём нечего (модуль ставился не из PPA или AmneziaWG не установлен)."; exit 1 ;;
    esac
    if [[ "${_q%% *}" == hold ]]; then
        log_error "amneziawg-dkms зафиксирован (hold): так установщик ставит модуль из пинового исходника (ядра старее 6.7) и предсобранный модуль ARM, этот путь их не чинит."; exit 1
    fi
    if ! _e=$(apt-mark showhold 2>/dev/null); then
        log_error "Не удалось получить список зафиксированных пакетов (apt-mark showhold). Ничего не меняю."; exit 1
    fi
    if grep -qxF amneziawg-dkms <<<"$_e"; then
        log_error "amneziawg-dkms зафиксирован (hold): так установщик ставит модуль из пинового исходника (ядра старее 6.7) и предсобранный модуль ARM, этот путь их не чинит."; exit 1
    fi
    if ! command -v dkms >/dev/null 2>&1; then log_error "dkms не установлен."; exit 1; fi
    shopt -s nullglob; reg=("$DKMS_STATE_DIR"/amneziawg/*/source); shopt -u nullglob
    if [[ ${#reg[@]} -eq 0 ]]; then
        log_error "Пакет amneziawg-dkms стоит, но модуль не зарегистрирован в DKMS. Ничего не меняю; ручной путь - ADVANCED.md, раздел kernel-70-backport-adv."; exit 1
    fi
    if [[ ${#reg[@]} -gt 1 ]]; then
        log_error "Регистраций amneziawg в DKMS: ${#reg[@]}, ожидалась одна. Ничего не меняю."; exit 1
    fi
    ver="${reg[0]%/source}"; ver="${ver##*/}"
    src=$(readlink -f -- "${reg[0]}" 2>/dev/null || true)
    if [[ -z "$src" || ! -d "$src" || "$src" != "${DKMS_SRC_PREFIX}/amneziawg-${ver}" ]]; then
        log_error "Регистрация amneziawg/${ver} в DKMS указывает на ${src:-<неразрешимый путь>}, а не на каталог ${DKMS_SRC_PREFIX}/amneziawg-${ver}. Ничего не меняю."; exit 1
    fi
    if ! owner=$(LC_ALL=C dpkg -S "${src}/dkms.conf" 2>/dev/null); then
        log_error "dpkg не знает пакета, которому принадлежит ${src}/dkms.conf. Ничего не меняю."; exit 1
    fi
    # Построчно, как в --status помощника: записи о diversion владельца не
    # называют, а каждый названный владелец обязан быть amneziawg-dkms.
    local _l _p _recs=0 _bad=""
    while IFS= read -r _l; do
        case "$_l" in "diversion by "*|"local diversion "*|"") continue ;; esac
        [[ "$_l" == *": ${src}/dkms.conf" ]] || continue
        _recs=$((_recs + 1)); _l="${_l%": ${src}/dkms.conf"}"
        for _p in ${_l//,/ }; do [[ "${_p%%:*}" == amneziawg-dkms ]] || _bad="${_bad:+$_bad }${_p%%:*}"; done
    done <<<"$owner"
    if [[ "$_recs" -eq 0 || -n "$_bad" ]]; then
        log_error "Исходник ${src} принадлежит пакету ${_bad:-<не назван>}, а не amneziawg-dkms. Ничего не меняю."; exit 1
    fi
    if _awg_dpkg_busy; then
        log_error "Работает apt или dpkg (или это не удалось проверить). Дождитесь окончания и запустите снова."; exit 1
    fi
    _awg_deploy_ensure_helper
    if ! _awg_deploy_ensure_units; then rc=1; log_error "Обвязка помощника развёрнута не полностью, подробности выше."; fi
    if ! out="$(mktemp)"; then out=/dev/null; else _install_temp_files+=("$out"); fi
    "$AWG_ENSURE_HELPER" --repair 2>&1 | tee -a "$LOG_FILE" "$out"
    hrc=${PIPESTATUS[0]}
    if [[ "$hrc" -eq 0 ]]; then
        "$AWG_ENSURE_HELPER" --finish 2>&1 | tee -a "$LOG_FILE" "$out"
        frc=${PIPESTATUS[0]}
    else
        frc=1
        log_warn "Помощник --repair завершился с кодом $hrc, причина в строках выше: донастройку пакетов (dpkg --configure -a) не запускаю."
    fi
    log "Время проверки: $(date '+%Y-%m-%d %H:%M:%S'). Изменения apt после этого момента отчёт не учитывает."
    # То, что не мешает донастройке, но важно перед перезагрузкой, - по
    # итоговому --status (он называет и уже настроенные ядра без модуля,
    # которые --finish при пустом аудите не перечисляет).
    _awg_kmod_status_warn
    if [[ "$rc" -eq 0 && "$hrc" -eq 0 && "$frc" -eq 0 ]]; then
        log "Готово: модуль на диске у всех ядер с заголовками, недонастроенных пакетов нет (dpkg --audit пуст). Перезагрузку скрипт не делает."
        if [[ ! -d "${AWG_SYS_MODULE_DIR:-/sys/module}/amneziawg" ]]; then
            log_warn "Модуль сейчас не загружен, туннель не работает. Перезагрузите сервер или выполните: sudo modprobe amneziawg && sudo systemctl restart awg-quick@awg0"
        elif [[ -f "$SERVER_CONF_FILE" ]] && ! systemctl is-active --quiet awg-quick@awg0 2>/dev/null; then
            # Помощник (--repair) пробует загрузить модуль работающего ядра, поэтому
            # загруженный модуль ещё не значит работающий туннель.
            log_warn "Модуль загружен, но сервис awg-quick@awg0 не работает, туннель выключен. Запустите: sudo systemctl restart awg-quick@awg0"
        fi
        exit 0
    fi
    log_error "Восстановление не завершено (обвязка: $rc, сборка: $hrc, пакеты: $frc). Подробности выше; ручной путь - ADVANCED.md, раздел kernel-70-backport-adv."
    exit 1
}

# ==============================================================================
# ШАГ 0: Инициализация
# ==============================================================================

# _awg_save_init : атомарно записать $CONFIG_FILE из текущих переменных.
# Временный файл в каталоге init, heredoc с проверкой записи, дописывание
# PREV_AWG_PORT, mv, chmod. Любой сбой - die, рабочий init не тронут.
# Вынесено из initialize_setup, чтобы тот же писатель служил и шагу 3
# (автооткат на 2.0): второй писатель с отдельным списком ключей разошёлся бы
# с этим молча.
_awg_save_init() {
    log "Сохранение настроек в $CONFIG_FILE..."
    # temp в каталоге итогового конфига -> mv = атомарный rename на той же ФС
    # (а не cross-fs copy+unlink, если /tmp смонтирован как tmpfs).
    local temp_conf cfg_dir
    cfg_dir="$(dirname "$CONFIG_FILE")"
    mkdir -p "$cfg_dir" 2>/dev/null
    temp_conf=$(mktemp -p "$cfg_dir") || die "Ошибка mktemp."
    _install_temp_files+=("$temp_conf")
    # Код записи проверяется: при ENOSPC/EFBIG обрезанный temp иначе заменил бы
    # рабочий init, и следующий запуск заново сгенерировал бы набор обфускации.
    cat > "$temp_conf" << EOF || { rm -f "$temp_conf"; die "Ошибка записи настроек в $temp_conf, $CONFIG_FILE не изменён"; }
# Конфигурация установки AmneziaWG (Авто-генерация)
# Используется скриптами установки и управления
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
# Параметры обфускации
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
# I1, закреплённый флагом --i1. Пусто - I1 выбирает установщик.
export AWG_I1_PIN='${AWG_I1_PIN:-}'
export AWG_I2='${AWG_I2:-}'
export AWG_I3='${AWG_I3:-}'
export AWG_I4='${AWG_I4:-}'
export AWG_I5='${AWG_I5:-}'
export AWG_PRESET='${AWG_PRESET:-default}'
export NO_TWEAKS=${NO_TWEAKS}
export KEEP_PACKAGES=${KEEP_PACKAGES:-1}
export NO_CPS=${NO_CPS}
# 1 - новые клиенты без PresharedKey (--no-psk); manage add --psk включает его для отдельного клиента.
export NO_PSK=${NO_PSK:-0}
# Адрес выхода клиентов (--exit-ip). Пусто - выход с того же адреса, что и вход.
export AWG_EXIT_IP='${AWG_EXIT_IP:-}'
export NO_PREBUILT=${NO_PREBUILT:-0}
# IPv6 устройств клиентов напрямую, мимо туннеля (только режим 2). 0 - через туннель.
export CLIENT_IPV6_DIRECT=${CLIENT_IPV6_DIRECT:-0}
# Файлы клиентов в $AWG_DIR/clients (--clients-subdir). 0 - прямо в $AWG_DIR.
export CLIENTS_SUBDIR=${CLIENTS_SUBDIR:-0}
# DNS для НОВЫХ клиентов (IP через запятую). Пусто - 1.1.1.1, 1.0.0.1.
export CLIENT_DNS='${CLIENT_DNS:-}'
export AWG_APPLY_MODE='${AWG_APPLY_MODE:-syncconf}'
export ALLOW_IPV6_TUNNEL=${ALLOW_IPV6_TUNNEL:-0}
export IPV6_SUBNET='${IPV6_SUBNET}'
export SERVER_HAS_NATIVE_IPV6=${SERVER_HAS_NATIVE_IPV6:-0}
# Как выбрано поколение (default - по умолчанию, explicit - флагом; пусто - до
# v6.0.0) и код причины, если умолчание 3.1 уступило 2.0. Используются до конца
# установки и в итоговом отчёте.
export AWG_PROTOCOL_SOURCE='${AWG_PROTOCOL_SOURCE:-}'
export AWG_PROTOCOL_FALLBACK='${AWG_PROTOCOL_FALLBACK:-}'
export AWG_CPA='${AWG_CPA:-}'
# Поколение протокола этой установки. Не редактируйте вручную: другое поколение
# требует перевыпуска всех клиентских профилей. Отсутствие поля читается как 2.0.
export AWG_PROTOCOL='${AWG_PROTOCOL}'
EOF
    # Отложенное удаление UFW-правила старого порта обязано пережить reboot:
    # шаг 4 выполняется в другом процессе после 1-2 перезагрузок, переменная
    # процесса до него не доживает (PR #176). Ключ снимает
    # setup_improved_firewall после успешного ufw delete.
    if [[ "$PREV_AWG_PORT" =~ ^[0-9]+$ ]]; then
        echo "export PREV_AWG_PORT=${PREV_AWG_PORT}" >> "$temp_conf" \
            || die "Ошибка записи PREV_AWG_PORT в $temp_conf"
    fi
    if ! mv "$temp_conf" "$CONFIG_FILE"; then
        rm -f "$temp_conf"
        die "Ошибка сохранения $CONFIG_FILE"
    fi
    chmod 600 "$CONFIG_FILE" || log_warn "Ошибка chmod $CONFIG_FILE"
    log "Настройки сохранены."
}

initialize_setup() {
    if [ "$(id -u)" -ne 0 ]; then die "Запустите скрипт от root (sudo bash $0)."; fi

    mkdir -p "$AWG_DIR" || die "Ошибка создания $AWG_DIR"
    chown root:root "$AWG_DIR"
    # Закрыть папку сразу, до записи туда чего-либо: шаг 6 ставит 700 позже,
    # а до него идут перезагрузки.
    chmod 700 "$AWG_DIR" || die "Не удалось закрыть $AWG_DIR (chmod 700)"
    _awg_dir_claim

    # Process-wide lock: предотвращает запуск двух экземпляров install_amneziawg.sh
    # одновременно. Без него два concurrent запуска могли бы прочитать одинаковый
    # setup_state, конкурентно дёргать apt-get/dkms/ufw и сломать package state
    # (audit).
    # FD выбран фиксированным (9) и не конфликтует с update_state (использует 200).
    # Lock держится открытым весь lifetime процесса — release автоматически на exit.
    INSTALL_LOCK_FILE="$AWG_DIR/.install.lock"
    exec 9>"$INSTALL_LOCK_FILE" || die "Не могу открыть $INSTALL_LOCK_FILE"
    if ! flock -n 9; then
        die "Другой экземпляр install_amneziawg.sh уже запущен. Подождите завершения, либо если процесс висит — удалите $INSTALL_LOCK_FILE и попробуйте снова."
    fi

    touch "$LOG_FILE" || die "Не удалось создать лог-файл $LOG_FILE"
    chmod 640 "$LOG_FILE"
    log "--- НАЧАЛО УСТАНОВКИ AmneziaWG (v${SCRIPT_VERSION}) ---"
    log "### ШАГ 0: Инициализация и проверка параметров ###"
    cd "$AWG_DIR" || die "Ошибка перехода в $AWG_DIR"
    log "Рабочая директория: $AWG_DIR"
    # Список ручных действий: новый запуск начинает его заново, продолжение
    # после перезагрузки дописывает.
    AWG_TODO_FILE="$AWG_DIR/.pending-actions"
    [[ -f "$STATE_FILE" ]] || rm -f "$AWG_TODO_FILE"
    _AWG_HAS_CLIENTS=0
    if [[ -f "$SERVER_CONF_FILE" ]] && grep -q '^\[Peer\]' "$SERVER_CONF_FILE" 2>/dev/null; then
        _AWG_HAS_CLIENTS=1
    fi
    log "Лог файл: $LOG_FILE"

    check_os_version
    check_container
    check_kernel_version
    check_free_space

    local default_port
    default_port=$(_awg_default_port)
    local default_subnet="10.9.9.1/24"
    local config_exists=0

    # Инициализация переменных
    AWG_PORT=$default_port
    AWG_TUNNEL_SUBNET=$default_subnet
    DISABLE_IPV6="default"
    ALLOWED_IPS_MODE="default"
    ALLOWED_IPS=""
    AWG_ENDPOINT=""
    AWG_EXIT_IP=""
    CLIENT_ISOLATION=""
    # Жёсткий сброс (не ${VAR:-}): внутренний ownership-маркер не должен
    # наследоваться из окружения - экспортированная снаружи переменная иначе
    # дотянется до удаления маршрутов из AllowedIPs (ревью PR #179).
    CLIENT_ISOLATION_NET=""

    # Жёсткий сброс до загрузки конфига: значение не должно приезжать из env.
    AWG_SERVER_NAME=""
    # Маркер поколения сбрасывается так же: `AWG_PROTOCOL=3.1 bash install.sh`
    # не должен пометить установку третьей линией мимо файла.
    AWG_PROTOCOL=""
    # Происхождение поколения и причина автоотката - тоже только из файла.
    AWG_PROTOCOL_SOURCE=""
    AWG_PROTOCOL_FALLBACK=""
    # Учёт процесса не наследуется из окружения: AWG31_POST_OK=1 снаружи
    # пропустил бы проверку шага 6.
    AWG31_POST_OK=0
    AWG_AUTO_FALLBACK=0
    AWG_INSTALL_STATE_AT_START=""
    # Пресет тоже: смена поколения берёт его из init, и значение из окружения
    # подменило бы сохранённое там, где строки в init нет.
    AWG_PRESET=""
    # CLIENT_DNS тоже только из файла: CLIENT_DNS=... bash install.sh не должен молча
    # попасть в init. Задаётся строкой в awgsetup_cfg.init.
    CLIENT_DNS=""

    # Загрузка конфига
    if [[ -f "$CONFIG_FILE" ]]; then
        log "Найден файл конфигурации $CONFIG_FILE. Загрузка настроек..."
        config_exists=1
        # shellcheck source=/dev/null
        safe_load_config "$CONFIG_FILE" || log_warn "Не удалось полностью загрузить настройки из $CONFIG_FILE."
        AWG_PORT=${AWG_PORT:-$default_port}
        AWG_TUNNEL_SUBNET=${AWG_TUNNEL_SUBNET:-$default_subnet}
        DISABLE_IPV6=${DISABLE_IPV6:-"default"}
        ALLOWED_IPS_MODE=${ALLOWED_IPS_MODE:-"default"}
        ALLOWED_IPS=${ALLOWED_IPS:-""}
        AWG_ENDPOINT=${AWG_ENDPOINT:-""}
        # CLIENT_ISOLATION из конфига: строго 0|1 (whitelist-парсер значения не
        # проверяет, а конфиг правят руками). Иначе арифметический контекст
        # [[ "on" -eq 1 ]] разыменует строку как пустую переменную (=0) и молча
        # ИНВЕРТИРУЕТ security-настройку: написал on - получил off (ревью PR #179).
        case "${CLIENT_ISOLATION:-}" in
            ""|0|1) : ;;
            *)
                log_warn "CLIENT_ISOLATION='$CLIENT_ISOLATION' в $CONFIG_FILE не валиден (допустимо 0|1) - включаю изоляцию (безопасный дефолт)."
                CLIENT_ISOLATION=1
                ;;
        esac
        # ALLOWED_IPS_MODE из конфига: строго 1|2|3. Это был единственный ключ
        # маршрутизации без проверки, и мусорное значение доезжало до
        # _apply_isolation_to_allowed_ips, где сравнения с "1" и "2" дают семантику
        # режима 3: при выключенной изоляции подсеть туннеля дописывалась к
        # 0.0.0.0/0, и клиентский профиль переставал быть точной парой
        # 0.0.0.0/0, ::/0 - ровно тем, ради чего дефолт и переводили. Проверка
        # стоит ЗДЕСЬ, а не внутри configure_routing_mode: та вызывается только при
        # пустом списке маршрутов, то есть конфиг с мусорным режимом И непустым
        # списком до неё не доходит вовсе.
        case "${ALLOWED_IPS_MODE:-}" in
            ""|default|1|2|3) : ;;
            *)
                die "ALLOWED_IPS_MODE='$ALLOWED_IPS_MODE' в $CONFIG_FILE не валиден (допустимо 1, 2 или 3). Исправьте значение либо передайте --route-all / --route-amnezia / --route-custom=СЕТИ."
                ;;
        esac
        # CLIENT_ISOLATION_NET - внутренний ownership-маркер: ровно один
        # канонический IPv4 CIDR (вывод tunnel_network_cidr). Мусор с запятыми
        # в substring-замене _apply_isolation_to_allowed_ips съел бы соседние
        # пользовательские маршруты одной заменой (ревью PR #179).
        if [[ -n "${CLIENT_ISOLATION_NET:-}" ]] \
           && [[ "$(tunnel_network_cidr "$CLIENT_ISOLATION_NET" || true)" != "$CLIENT_ISOLATION_NET" ]]; then
            log_warn "CLIENT_ISOLATION_NET='$CLIENT_ISOLATION_NET' в $CONFIG_FILE не валиден (ожидается один канонический CIDR) - сбрасываю."
            CLIENT_ISOLATION_NET=""
        fi
        log "Настройки из файла загружены."
    else
        log "Файл конфигурации $CONFIG_FILE не найден."
    fi

    # Поколение установки: из маркера в init, при его отсутствии 2.0. Читается
    # ЗДЕСЬ один раз из файла; --force (с пресетом, --no-cps, --jc* или без них)
    # и запуск при неактивном сервисе получают значение из файла и пишут его
    # обратно как есть (tests/test_protocol_marker.bats). Любой будущий
    # CLI-override обязан стоять НИЖЕ этой строки и проходить ту же проверку
    # awg_installed_protocol.
    local _proto_raw="${AWG_PROTOCOL:-}"
    AWG_PROTOCOL=$(awg_installed_protocol "$CONFIG_FILE") || die "Маркер поколения AWG_PROTOCOL в $CONFIG_FILE не читается (значение '${_proto_raw}'; допустимы 2.0 и 3.1, строка должна иметь вид export AWG_PROTOCOL='2.0'; найдено: $(grep -niE '^[[:space:]]*(export[[:space:]]+)?AWG_PROTOCOL' "$CONFIG_FILE" 2>/dev/null | head -3 | tr '\n' ' ')). Исправьте файл вручную, указав поколение, на котором сервер работает на самом деле."
    # Маркер 3.1 здесь не отказ сам по себе: решает гейт окружения в резолвере.
    # Отказ на этом месте закрыл бы смену незавершённой установки 3.1 на 2.0 и
    # её возобновление после перезагрузки.

    # Происхождение и причина отката из init: только известные значения.
    # Мусор не превращается ни в «по умолчанию» (это разрешило бы понижение), ни
    # в выдуманную причину в итоговом отчёте.
    case "$AWG_PROTOCOL_SOURCE" in
        ""|default|explicit) : ;;
        *) log_warn "AWG_PROTOCOL_SOURCE='${AWG_PROTOCOL_SOURCE}' в $CONFIG_FILE не распознан (допустимо default или explicit) - считаю происхождение неизвестным, автооткат запрещён."
           AWG_PROTOCOL_SOURCE="" ;;
    esac
    if [[ -n "$AWG_PROTOCOL_FALLBACK" ]] \
       && ! _awg31_code_in "$AWG_PROTOCOL_FALLBACK" "$AWG31_FALLBACK_PRE_CODES $AWG31_FALLBACK_POST_CODES"; then
        log_warn "AWG_PROTOCOL_FALLBACK='${AWG_PROTOCOL_FALLBACK}' в $CONFIG_FILE не распознан - сбрасываю."
        AWG_PROTOCOL_FALLBACK=""
    fi
    # Причина автоотката имеет смысл только при маркере 2.0: с маркером 3.1 её
    # оставила ручная правка, и итог назвал бы 3.1-сервер «автооткатом».
    if [[ -n "$AWG_PROTOCOL_FALLBACK" && "$AWG_PROTOCOL" != "2.0" ]]; then
        log_warn "AWG_PROTOCOL_FALLBACK='${AWG_PROTOCOL_FALLBACK}' в $CONFIG_FILE стоит при маркере ${AWG_PROTOCOL} - сбрасываю."
        AWG_PROTOCOL_FALLBACK=""
    fi

    local install_state
    install_state=$(_awg_install_state "$config_exists") \
        || die "Внутренняя ошибка: не удалось определить состояние установки."
    # Исходное состояние запоминается ДО резолвера и до записи setup_state:
    # шаг 0 ниже чинит отсутствующий setup_state, шаг 3 пишет свой, и пересчёт
    # позже мог бы превратить существующую установку (1) в незавершённую (2) -
    # то есть разрешить ей автооткат. Это вето на весь процесс.
    AWG_INSTALL_STATE_AT_START="$install_state"
    # Поколение установки и, при запросе третьей линии, гейт окружения.
    # Тело вынесено в _awg31_resolve_protocol - см. комментарий там.
    _awg31_resolve_protocol "$install_state"
    _awg_gen_switch_rewind

    # Старый порт из awgsetup_cfg.init: нужен шагу 4, чтобы удалить устаревшее
    # UFW-правило при смене порта (Issue #175). Захват ДО CLI-override, иначе
    # старое значение теряется навсегда - uninstall читает уже перезаписанный
    # конфиг и старый порт не узнает. PREV_AWG_PORT мог уже загрузиться из
    # awgsetup_cfg.init через safe_load_config - это отложенное удаление с
    # прошлого запуска: шаг 1 завершается request_reboot, до шага 4 доживает
    # только значение, записанное на диск (PR #176).
    PREV_AWG_PORT="${PREV_AWG_PORT:-}"
    _cfg_awg_port=""
    if [[ "$config_exists" -eq 1 ]]; then _cfg_awg_port="$AWG_PORT"; fi

    # Прежнее значение изоляции - для предупреждения о смене (issue #178).
    # Legacy-конфиг без ключа = 1 (изолированно): иначе переход legacy -> --isolation=off не даёт предупреждения о regen.
    _cfg_client_isolation=""
    if [[ "$config_exists" -eq 1 ]]; then _cfg_client_isolation="${CLIENT_ISOLATION:-1}"; fi

    # Прежний режим маршрутизации - для предупреждения о смене БЕЗ флага.
    # Флаг ловится через CLI_ROUTING_MODE, но режим меняется и без него: у
    # безключевого конфига он выводится, а нераспознанное значение нормализуется.
    # Legacy-конфиг без ключа даёт 'default', что заведомо не равно 1|2|3, поэтому
    # переход legacy -> нынешний дефолт предупреждение получает.
    _cfg_allowed_ips_mode=""
    if [[ "$config_exists" -eq 1 ]]; then _cfg_allowed_ips_mode="${ALLOWED_IPS_MODE:-default}"; fi

    # Прежнее имя сервера - для предупреждения о смене (D#180).
    # Legacy-конфиг без ключа = 'AWG Server' (прежний хардкод).
    _cfg_server_name=""
    if [[ "$config_exists" -eq 1 ]]; then _cfg_server_name="${AWG_SERVER_NAME:-AWG Server}"; fi

    # --mobile разворачивается в CLI_PRESET/CLI_PORT до их потребителей.
    resolve_mobile_flag

    # Переопределение из CLI
    AWG_PORT=${CLI_PORT:-$AWG_PORT}
    # Порт изменился этим запуском - прежнее значение становится отложенным
    # удалением. Если порт вернули обратно (совпал с отложенным) - удаление
    # снимается: правило снова нужно.
    if [[ -n "$_cfg_awg_port" && "$_cfg_awg_port" != "$AWG_PORT" ]]; then
        PREV_AWG_PORT="$_cfg_awg_port"
    fi
    if [[ "$PREV_AWG_PORT" == "$AWG_PORT" ]]; then PREV_AWG_PORT=""; fi
    AWG_TUNNEL_SUBNET=${CLI_SUBNET:-$AWG_TUNNEL_SUBNET}
    if [[ "$CLI_DISABLE_IPV6" != "default" ]]; then DISABLE_IPV6=$CLI_DISABLE_IPV6; fi
    if [[ "$CLI_ROUTING_MODE" != "default" ]]; then
        ALLOWED_IPS_MODE=$CLI_ROUTING_MODE
        # Явный CLI-режим вытесняет и список: раньше --route-all/--route-amnezia
        # при переустановке меняли только режим, а ALLOWED_IPS оставался старым
        # из awgsetup_cfg.init - флаг молча не действовал (Issue #170). Пустой
        # список заставит configure_routing_mode пересчитать его под новый режим.
        ALLOWED_IPS=""
        # Ownership умирает вместе со списком, который он описывал: иначе
        # stale CLIENT_ISOLATION_NET может присвоить себе токен пользователя
        # из свежего --route-custom (issue #178).
        CLIENT_ISOLATION_NET=""
        if [[ "$CLI_ROUTING_MODE" -eq 3 ]]; then ALLOWED_IPS=$CLI_CUSTOM_ROUTES; fi
    fi
    if [[ -n "$CLI_ENDPOINT" ]]; then
        if ! validate_endpoint "$CLI_ENDPOINT"; then
            die "Некорректный --endpoint: '$CLI_ENDPOINT'. Допустимые форматы: FQDN (vpn.example.com), IPv4 (1.2.3.4), [IPv6] ([2001:db8::1]). Запрещены пробелы, табы, кавычки, обратный слеш и переводы строк."
        fi
        AWG_ENDPOINT=$CLI_ENDPOINT
    fi
    # --ssh-port проверяется на шаге 0: иначе значение без единого допустимого
    # порта всплыло бы только на шаге 4, после обновления пакетов и перезагрузок. При заданном флаге detect_ssh_ports
    # ничего не зондирует, только разбирает значение.
    if [[ -n "$CLI_SSH_PORT" || "${CLI_SSH_PORT_SET:-0}" -eq 1 ]]; then
        detect_ssh_ports >/dev/null \
            || die "Некорректный --ssh-port: '$CLI_SSH_PORT'. Укажите SSH-порт числом 1-65535, несколько - через запятую (--ssh-port=2222 или --ssh-port=22,2222)."
    fi
    if [[ "$CLI_NO_TWEAKS" -eq 1 ]]; then NO_TWEAKS=1; fi
    if [[ "$CLI_KEEP_PACKAGES" -eq 1 ]]; then KEEP_PACKAGES=1; fi

    # Валидация после CLI override
    validate_port "$AWG_PORT"
    validate_subnet "$AWG_TUNNEL_SUBNET"
    # AWG_ENDPOINT мог прийти из CONFIG_FILE через safe_load_config (без CLI override).
    # Если значение есть и не валидно — log_warn + сброс в "" чтобы инсталлятор
    # вернулся к auto-detect через get_server_public_ip (audit).
    if [[ -n "$AWG_ENDPOINT" ]] && ! validate_endpoint "$AWG_ENDPOINT"; then
        log_warn "AWG_ENDPOINT='$AWG_ENDPOINT' из $CONFIG_FILE не валиден, использую auto-detect."
        AWG_ENDPOINT=""
    fi

    # Запрос у пользователя только на первом запуске
    if [[ "$config_exists" -eq 0 ]]; then
        log "Запрос настроек у пользователя (первый запуск)."
        # Интерактивный ввод: опечатка не убивает установку (валидатор в
        # subshell -> die печатает ошибку, но завершает только subshell, и
        # запрос повторяется). Финальные validate_* вне цикла остаются
        # авторитетными для CLI/конфиг-значений (там die уместен).
        if [[ "$AUTO_YES" -eq 0 ]]; then
            while true; do
                read -rp "Введите UDP порт AmneziaWG (1-65535) [${AWG_PORT}]: " input_port < /dev/tty
                [[ -z "$input_port" ]] && break
                if ( validate_port "$input_port" ); then AWG_PORT=$input_port; break; fi
                log_warn "Повторите ввод порта."
            done
        fi
        validate_port "$AWG_PORT"
        if [[ "$AUTO_YES" -eq 0 ]]; then
            while true; do
                read -rp "Введите подсеть туннеля [${AWG_TUNNEL_SUBNET}]: " input_subnet < /dev/tty
                [[ -z "$input_subnet" ]] && break
                if ( validate_subnet "$input_subnet" ); then AWG_TUNNEL_SUBNET=$input_subnet; break; fi
                log_warn "Повторите ввод подсети."
            done
        fi
        validate_subnet "$AWG_TUNNEL_SUBNET"
        if [[ "$DISABLE_IPV6" == "default" ]]; then configure_ipv6; fi
        if [[ "$ALLOWED_IPS_MODE" == "default" ]]; then configure_routing_mode; fi
    else
        log "Используются настройки из $CONFIG_FILE."
        if [[ "$ALLOWED_IPS_MODE" == "3" ]] && [[ -n "$ALLOWED_IPS" ]]; then
            if ! validate_cidr_list "$ALLOWED_IPS"; then
                die "Некорректный ALLOWED_IPS в конфиге: '$ALLOWED_IPS'. Удалите $CONFIG_FILE и запустите установку заново."
            fi
        fi
    fi

    # Согласие на удаление системных пакетов спрашиваем ВНЕ ветвления выше.
    # Раньше вызов стоял только в ветке "конфига нет", и переустановка с --force на
    # уже настроенном сервере проходила мимо вопроса: step99 удаляет файл состояния,
    # поэтому повторный запуск начинается с шага 1 и снова доходит до очистки. У
    # конфигов версий до 5.27.0 записи KEEP_PACKAGES нет вовсе, и она читалась как
    # согласие - то есть issue #213 воспроизводился на версии, которая его чинит.
    # Сама функция выходит сразу, если решение уже принято.
    if [[ -n "$KEEP_PACKAGES" && "$KEEP_PACKAGES" != "0" && "$KEEP_PACKAGES" != "1" ]]; then
        log_warn "В $CONFIG_FILE у KEEP_PACKAGES недопустимое значение '$KEEP_PACKAGES' - считаю, что пакеты надо сохранить."
        KEEP_PACKAGES=1
    fi
    configure_package_cleanup

    # Смена подсети при живых пирах запрещена - проверка до сохранения
    # init-файла и любых изменений на диске (AWG_TUNNEL_SUBNET финален).
    guard_subnet_change_with_peers

    # Значения по умолчанию
    if [[ "$DISABLE_IPV6" == "default" ]]; then DISABLE_IPV6=1; fi
    guard_ifupdown_ipv6 /etc/network /etc/sysctl.d /etc/sysctl.conf
    configure_ipv6_tunnel
    # Конфиг БЕЗ ключа ALLOWED_IPS_MODE, но СО списком - это установка старше самого
    # ключа. Чей именно это список, мы не знаем: он мог быть и пользовательским. Но
    # режим 1 ему приписывать нельзя, потому что от режима зависит работа с подсетью
    # туннеля: при выключенной изоляции режим 1 её не дописывает (0.0.0.0/0 и так
    # покрывает), а списочный дописывает - и клиенты перестали бы видеть друг друга.
    # Поэтому вывод КОНСЕРВАТИВНЫЙ: непустой список, не равный 0.0.0.0/0, считаем
    # списочным режимом. Это ровно то, что такой конфиг получал и раньше, когда все
    # безключевые конфиги становились режимом 2.
    # ⚠️ Вторая ветвь отличается от прежнего поведения, и это осознанно: безключевой
    # конфиг со списком РОВНО 0.0.0.0/0 раньше тоже получал ярлык режима 2, теперь
    # получает 1. Клиентам достаётся тот же 0.0.0.0/0; меняется только то, что при
    # выключенной изоляции подсеть туннеля больше не дописывается - её и так
    # покрывает ноль.
    if [[ "$ALLOWED_IPS_MODE" == "default" ]]; then
        if [[ -n "$ALLOWED_IPS" && "${ALLOWED_IPS//[[:space:]]/}" != "0.0.0.0/0" ]]; then
            ALLOWED_IPS_MODE=2
        else
            ALLOWED_IPS_MODE=1
        fi
    fi
    if [[ -z "$ALLOWED_IPS" ]]; then configure_routing_mode; fi

    # Изоляция клиентов (issue #178): выбор + приведение AllowedIPs.
    # Вызов до validate_cidr_list ниже - дописанная подсеть проходит ту же
    # обязательную валидацию, что и остальной список.
    configure_client_isolation
    _apply_isolation_to_allowed_ips

    # Единая обязательная валидация AllowedIPs до сохранения конфига: CLI
    # --route-custom на первом запуске присваивал ALLOWED_IPS без проверки
    # (configure_routing_mode пропускался, т.к. режим уже был 3). Проверяем
    # любой непустой список независимо от источника (CLI / конфиг / выбор режима).
    if [[ -n "$ALLOWED_IPS" ]] && ! validate_cidr_list "$ALLOWED_IPS"; then
        die "Некорректный ALLOWED_IPS: '$ALLOWED_IPS'. Ожидается список x.x.x.x/y[,x.x.x.x/y]."
    fi

    # Имя сервера для vpn:// URI (D#180): выбор источника + валидация.
    configure_server_name

    # Проверка порта (пропускаем если AWG-сервис уже слушает этот порт)
    if ! systemctl is-active --quiet awg-quick@awg0 2>/dev/null; then
        check_port_availability "$AWG_PORT" || die "Порт $AWG_PORT/udp занят."
    else
        log "Сервис AWG активен — пропуск проверки порта."
    fi

    _awg_saved_jc_guard
    _awg_resolve_i1_pin

    # Генерация AWG 2.0 параметров
    # Перегенерация если: первый запуск, смена поколения незавершённой установки
    # (у 3.1 свои нижние границы S3/S4, H и ContentPaddingAddition) ИЛИ явный CLI
    # override (--preset/--jc/--jmin/--jmax)
    if [[ -z "${AWG_Jc:-}" ]] || [[ "${AWG_GEN_SWITCHED:-0}" -eq 1 ]] || [[ "${AWG_AUTO_FALLBACK:-0}" -eq 1 ]] \
        || [[ -n "${CLI_PRESET:-}" ]] || [[ -n "${CLI_JC:-}" ]] \
        || [[ -n "${CLI_JMIN:-}" ]] || [[ -n "${CLI_JMAX:-}" ]]; then
        # generate_awg_params перегенерирует ВЕСЬ набор (S1-S4, H1-H4, I1), а
        # не только запрошенный параметр: при переустановке поверх живого
        # сервера все выданные клиентские конфиги хранят старые H1-H4 и
        # перестанут подключаться. Предупреждаем громко. При смене поколения
        # профилей ещё нет, и о ней уже сказано своим предупреждением.
        if [[ "$config_exists" -eq 1 && -n "${AWG_Jc:-}" && "${AWG_GEN_SWITCHED:-0}" -ne 1 && "${AWG_AUTO_FALLBACK:-0}" -ne 1 ]]; then
            log_warn "ВНИМАНИЕ: --preset/--jc/--jmin/--jmax при переустановке перегенерируют ВСЕ параметры обфускации (включая H1-H4/S1-S4/I1)."
            _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "Все существующие клиентские конфиги перестанут подключаться - перевыпустите их после установки: sudo bash $MANAGE_SCRIPT_PATH regen"
        fi
        if [[ "${AWG_GEN_SWITCHED:-0}" -eq 1 ]]; then
            _awg_switch_params
        elif [[ "${AWG_AUTO_FALLBACK:-0}" -eq 1 ]]; then
            _awg_fallback_params
        else
            generate_awg_params
        fi
    else
        log "Параметры обфускации уже заданы из конфига (поколение ${AWG_PROTOCOL})."
        # Установки, сделанные до сентября 2026, несут I1 из случайных байт.
        # На части мобильных сетей такой пакет отбрасывается вместе с пакетом
        # рукопожатия, и туннель не поднимается, хотя на сервере пир виден.
        # Перегенерировать его здесь молча НЕЛЬЗЯ: это сменило бы параметры
        # работающей установки без спроса. Поэтому просто называем вслух, и
        # только тем, кого это касается.
        if [[ -z "${AWG_I1_PIN:-}" && "${AWG_I1:-}" =~ ^\<r\ [0-9]+\>$ ]]; then
            log_warn "I1 здесь - случайные байты (${AWG_I1}): так делали версии до сентября 2026."
            log_warn "Если туннель не поднимается на сотовой сети, см. ADVANCED.md, раздел «Рукопожатие не собирается на мобильном интернете»."
        fi
    fi

    # --i1 (issue #196): закреплённый I1 ставится и тогда, когда набор не
    # перегенерировался, то есть при переустановке с одним --i1. Серверный конфиг
    # возьмёт его на шаге 6 (render_server_config), а у выданных клиентов I1
    # прежний, их надо перевыпустить.
    if [[ -n "${AWG_I1_PIN:-}" ]]; then
        if [[ "${CLI_I1_SET:-0}" -eq 1 && "$config_exists" -eq 1 && "${AWG_GEN_SWITCHED:-0}" -ne 1 && "${AWG_AUTO_FALLBACK:-0}" -ne 1 ]]; then
            _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "I1 будет заменён значением из --i1. У существующих клиентов прежний I1 - перевыпустите их после установки и переимпортируйте на устройствах: sudo bash $MANAGE_SCRIPT_PATH regen"
        fi
        AWG_I1="$AWG_I1_PIN"
    fi

    # CPS (I1) toggle (issue #159): --no-cps убирает параметр I1, из-за которого
    # десктопный AmneziaVPN на macOS виснет при подключении (мобильные и CLI-клиенты
    # CPS понимают). Обнуляем ТОЛЬКО I1, остальной набор обфускации (Jc/S1-S4/H1-H4)
    # не трогаем. Явные --preset/--jc/--jmin/--jmax без --no-cps возвращают CPS
    # (свежая генерация набора включает I1). Иначе держим состояние из init.
    if [[ "${CLI_NO_CPS:-0}" -eq 1 ]]; then
        NO_CPS=1
    elif [[ "${CLI_I1_SET:-0}" -eq 1 || -n "${CLI_PRESET:-}" || -n "${CLI_JC:-}" || -n "${CLI_JMIN:-}" || -n "${CLI_JMAX:-}" ]]; then
        NO_CPS=0
    fi
    if [[ "${NO_CPS:-0}" -eq 1 ]]; then
        # При смене поколения клиентов ещё нет, перевыпускать некого.
        if [[ -n "${AWG_I1:-}" && "$config_exists" -eq 1 && "${AWG_GEN_SWITCHED:-0}" -ne 1 && "${AWG_AUTO_FALLBACK:-0}" -ne 1 ]]; then
            _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "ВНИМАНИЕ: --no-cps убирает параметр I1 (CPS). Существующие клиентские конфиги с I1 перестанут подключаться - перевыпустите их: sudo bash $MANAGE_SCRIPT_PATH regen"
        fi
        AWG_I1=''
        log "CPS (I1) отключён (--no-cps / сохранённый NO_CPS=1): десктопный AmneziaVPN на macOS не поддерживает CPS."
    fi

    _awg_resolve_no_psk


    # --no-prebuilt: флаг включает, сохранённый NO_PREBUILT=1 держится между
    # перезагрузками (шаг 2 идёт в другом процессе). Снять - удалить строку из init.
    # Флаг ради безопасности: "true" или "yes" в файле при -eq 1 дали бы "нет", и молча
    # встал бы неподписанный пакет. Только 0 или 1. Проверяем значение из файла ДО
    # флага: --no-prebuilt ниже перезаписал бы испорченную строку единицей и спрятал её.
    case "${NO_PREBUILT:-0}" in
        0|1) ;;
        *) die "NO_PREBUILT='$NO_PREBUILT' в $CONFIG_FILE не валиден (допустимо 0 или 1)." ;;
    esac
    if [[ "${CLI_NO_PREBUILT:-0}" -eq 1 ]]; then
        NO_PREBUILT=1
    fi
    configure_client_ipv6_direct
    configure_clients_subdir
    # CLIENT_DNS пишется в init в одинарных кавычках: символ вне набора IP-адресов
    # сломал бы файл. Форму проверяем тут же, полную проверку делает awg_client_dns
    # на шаге 6.
    if [[ -n "${CLIENT_DNS:-}" ]]; then
        [[ "$CLIENT_DNS" =~ ^[0-9a-fA-F.:,\ ]+$ ]] \
            || die "CLIENT_DNS в $CONFIG_FILE содержит недопустимые символы ('$CLIENT_DNS'). Укажите IP через запятую или удалите строку."
        _client_dns_shape_ok "$CLIENT_DNS" \
            || die "CLIENT_DNS в $CONFIG_FILE невалиден ('$CLIENT_DNS'): нужны IP-адреса через запятую, без пустых элементов."
    fi

    _awg_resolve_exit_ip


    # Сохранение конфигурации
    _awg_save_init
    export AWG_PORT AWG_TUNNEL_SUBNET DISABLE_IPV6 ALLOWED_IPS_MODE ALLOWED_IPS AWG_ENDPOINT AWG_PROTOCOL
    log "Порт: ${AWG_PORT}/udp"
    log "Подсеть: ${AWG_TUNNEL_SUBNET}"
    log "Откл. IPv6: $DISABLE_IPV6"
    log "Режим AllowedIPs: $ALLOWED_IPS_MODE"
    log "Изоляция клиентов: $( [[ "${CLIENT_ISOLATION:-1}" -eq 1 ]] && echo включена || echo отключена )"

    log "Имя сервера: ${AWG_SERVER_NAME}"
    # Смена режима маршрутизации - операция над клиентскими конфигами: новые
    # клиенты получат новый список, но у существующих regen сознательно
    # сохраняет AllowedIPs (индивидуальные настройки modify). Подсказываем
    # явный способ применить новый режим ко всем (Issue #170).
    if [[ "$config_exists" -eq 1 ]] \
       && { [[ "$CLI_ROUTING_MODE" != "default" ]] \
            || [[ "$_cfg_allowed_ips_mode" != "$ALLOWED_IPS_MODE" ]]; }; then
        log_warn "Режим маршрутизации изменён. Существующие клиентские конфиги сохраняют старые AllowedIPs."
        _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "Применить новый режим ко всем клиентам: sudo bash $MANAGE_SCRIPT_PATH regen --reset-routes"
    fi
    # Смена изоляции - та же операция над клиентскими конфигами, что и смена
    # режима маршрутизации: новые клиенты получат новый список, существующие -
    # только через regen --reset-routes (issue #178).
    if [[ "$config_exists" -eq 1 \
          && "$_cfg_client_isolation" != "$CLIENT_ISOLATION" ]]; then
        log_warn "Режим изоляции клиентов изменён. Существующие клиентские конфиги сохраняют старые AllowedIPs."
        _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "Применить новый режим ко всем клиентам: sudo bash $MANAGE_SCRIPT_PATH regen --reset-routes"
    fi
    # Смена порта: шаг 6 пропускает уже существующих клиентов, их Endpoint
    # остаётся со старым портом и они молча перестают подключаться. Подсказываем
    # явный перевыпуск - по аналогии с предупреждением о смене режима (#170).
    if [[ "$config_exists" -eq 1 && -n "$PREV_AWG_PORT" ]]; then
        log_warn "Порт изменён (${PREV_AWG_PORT} -> ${AWG_PORT}). Существующие клиентские конфиги сохраняют старый порт в Endpoint и потеряют связь."
        _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "Перевыпустить всех клиентов: sudo bash $MANAGE_SCRIPT_PATH regen"
    fi
    # Смена имени сервера (D#180): влияет только на vpn:// URI, существующие
    # .vpnuri сохраняют старое имя до перевыпуска.
    if [[ "$config_exists" -eq 1 && "$_cfg_server_name" != "$AWG_SERVER_NAME" ]]; then
        log_warn "Имя сервера изменено ('${_cfg_server_name}' -> '${AWG_SERVER_NAME}'). Существующие vpn:// ссылки сохраняют старое имя."
        _AWG_TODO=${_AWG_HAS_CLIENTS:-0} log_warn "Перевыпустить с новым именем: sudo bash $MANAGE_SCRIPT_PATH regen"
    fi

    # Загрузка состояния
    if [[ -f "$STATE_FILE" ]]; then
        current_step=$(cat "$STATE_FILE")
        if ! [[ "$current_step" =~ ^[0-9]+$ ]]; then
            log_warn "$STATE_FILE поврежден."
            current_step=1
            update_state 1
        else
            log "Продолжение с шага $current_step."
        fi
    else
        current_step=1
        log "Начало с шага 1."
        update_state 1
    fi

    # Stale state (прерванный шаг 7 оставляет setup_state=7/99) + CLI-параметры,
    # влияющие на firewall/конфиги: без отката цикл пропустил бы шаги 4-6, новые
    # значения остались бы только в awgsetup_cfg.init, а awg0.conf, клиентские
    # конфиги и правила UFW продолжили бы жить со старыми - молча (Issue #175).
    # Возврат к шагу 4: firewall (порт) + перегенерация конфигов (шаг 6).
    if (( current_step > 4 )) && { [[ -n "$CLI_PORT" ]] || [[ -n "$CLI_SUBNET" ]] \
        || [[ -n "$CLI_SSH_PORT" ]] || [[ "$CLI_ROUTING_MODE" != "default" ]] \
        || [[ -n "$_cfg_allowed_ips_mode" && "$_cfg_allowed_ips_mode" != "$ALLOWED_IPS_MODE" ]] \
        || [[ -n "$CLI_ENDPOINT" ]] || [[ "${CLI_EXIT_IP_SET:-0}" -eq 1 ]] || [[ "$CLI_DISABLE_IPV6" != "default" ]] \
        || [[ "${CLI_ALLOW_IPV6_TUNNEL:-0}" -eq 1 ]] || [[ -n "${CLI_PRESET:-}" ]] \
        || [[ -n "${CLI_JC:-}" ]] || [[ -n "${CLI_JMIN:-}" ]] || [[ -n "${CLI_JMAX:-}" ]] \
        || [[ "${CLI_ISOLATION:-default}" != "default" ]] \
        || [[ "${CLI_NO_CPS:-0}" -eq 1 ]] || [[ "${CLI_I1_SET:-0}" -eq 1 ]] \
        || [[ "${CLI_CLIENT_IPV6_DIRECT:-0}" -eq 1 ]]; }; then
        log_warn "Незавершённая установка (шаг $current_step) + CLI-параметры конфигурации: возврат к шагу 4, чтобы firewall и конфиги были перегенерированы с новыми значениями."
        current_step=4
        update_state 4
    fi
    log "Шаг 0 завершен."
}

# ==============================================================================
# ШАГ 1: Обновление системы, очистка и оптимизация
# ==============================================================================

step1_update_and_optimize() {
    update_state 1
    log "### ШАГ 1: Обновление, очистка и оптимизация системы ###"

    # Устойчивость к dpkg-lock на первой загрузке сервера: unattended-upgrades
    # и apt-daily нередко держат блокировку несколько минут (issue #150 - тогда
    # apt full-upgrade падал сразу). DPkg::Lock::Timeout заставляет apt дождаться
    # освобождения блокировки, а не завершаться с ошибкой.
    mkdir -p /etc/apt/apt.conf.d
    printf 'DPkg::Lock::Timeout "300";\n' > /etc/apt/apt.conf.d/99-amneziawg-lock-timeout \
        || log_warn "Не удалось записать apt lock-timeout (митигация issue #150)."

    # Очистка ненужных компонентов (ДО обновления для экономии трафика/времени)
    if [[ "$NO_TWEAKS" -eq 1 ]]; then
        log "Пропуск очистки системы (--no-tweaks)."
    elif [[ "$KEEP_PACKAGES" != "0" ]]; then
        # Не строгий ноль - значит либо явный отказ, либо решение неизвестно (пустое или
        # испорченное значение из отредактированного руками конфига). Необратимое удаление
        # делаем только по записанному согласию, всё остальное трактуем как "не трогать".
        log "Пропуск очистки системы: пакеты сохраняются."
        [[ -z "$KEEP_PACKAGES" ]] \
            && log_warn "Согласие на удаление системных пакетов не записано - ничего не удаляю."
    else
        cleanup_system
    fi


    log "Обновление списка пакетов..."
    apt_update_tolerant || die "Ошибка apt update."
    # Кэш свежий: install_packages ниже не должен гонять apt update повторно
    # (источники в шаге 1 не меняются).
    _APT_UPDATED=1

    log "Разблокировка dpkg..."
    if ! apt-get check &>/dev/null; then
        log_warn "dpkg заблокирован или повреждён, исправление..."
        DEBIAN_FRONTEND=noninteractive dpkg --configure -a --force-confdef --force-confold || log_warn "dpkg --configure -a."
    fi

    # Метапакеты, под которыми висят udev, initramfs-tools и сетевой стек,
    # могли осиротеть: их роняет очистка выше, но точно так же они могут
    # прийти осиротевшими с самим образом. Поэтому блок выполняется БЕЗУСЛОВНО,
    # включая --no-tweaks и --keep-packages, когда очистки не было вовсе.
    # Возвращаем таким пакетам признак manual. Само обновление ниже удалить
    # их уже не может (по Issue #223 команда заменена: у apt-get upgrade
    # такого права нет), но статус "больше не нужен" остаётся ловушкой на
    # будущее: на него вправе опереться любая следующая операция apt. В том
    # числе НАША - install_packages ниже зовёт apt install без --no-remove, -
    # и любой autoremove, который пользователь запустит потом сам.
    # Именно manual, а не hold: hold запретил бы обновление, а обновлять их как
    # раз надо; manual лишь снимает статус "больше не нужен".
    # ⚠️ Разметка ничего не гарантирует: manual-пакет apt тоже вправе снести
    # ради разрешения зависимостей. Гарантией служит проверка
    # _verify_boot_critical перед перезагрузкой.
    #
    # Блок стоит ПОСЛЕ ремонта dpkg выше, и это не косметика: снимок строится
    # опросом dpkg. Заблокированная база отвечает нормально, а вот недоступная
    # или повреждённая даёт пустой ответ на всё сразу, и тогда защита
    # выключилась бы молча вместе с проверкой после обновления, то есть ровно
    # на тех машинах, где дефект и срабатывает. Самопроверка ниже ловит и это.
    _dpkg_usable || die "dpkg не отвечает, а без него не проверить, переживут ли обновление udev и initramfs-tools (Issue #223). Выполните: dpkg --configure -a; apt-get check - и запустите установщик снова."
    # Самопроверка предиката. _dpkg_usable отвечает только за dpkg, а предикат
    # опирается ещё и на awk: сломанный awk вернул бы пустой статус, то есть
    # "отсутствует" сразу для всех, и защита выключилась бы молча.
    _pkg_present dpkg || die "Проверить состояние пакетов не удалось (dpkg-query или awk работают не так, как ожидается). Без этого нельзя убедиться, что обновление не унесёт udev (Issue #223)."
    local critical_before
    critical_before="$(_boot_critical_snapshot)"
    if [[ -n "$critical_before" ]]; then
        log "Под защитой от удаления: $(printf '%s' "$critical_before" | tr '\n' ' ')"
        # udev есть практически на любом сервере Ubuntu и Debian. Его
        # отсутствие означает не "нечего защищать", а что машина, возможно, уже
        # повреждена - например, прерванным прошлым запуском.
        _pkg_installed_ok udev \
            || log_warn "udev не установлен или не настроен. Для Ubuntu и Debian это ненормально: проверьте dpkg-query -W udev, сервер может не загрузиться."
        # Без кавычек намеренно: список приходит именами через перевод строки,
        # и разбиение на аргументы здесь и нужно.
        apt-mark manual $critical_before >/dev/null 2>&1 \
            || log_warn "Не удалось вернуть признак manual пакетам: $(printf '%s' "$critical_before" | tr '\n' ' ') - они останутся в статусе \"больше не нужен\", проверка перед перезагрузкой это поймает."
    else
        log_warn "Ни один пакет из критичного набора не найден установленным. Для Ubuntu и Debian это необычно; проверьте: dpkg-query -W udev"
    fi
    log "Обновление системы..."
    # Именно upgrade --with-new-pkgs, а не full-upgrade. Разница здесь не
    # стилистическая: full-upgrade по определению вправе УДАЛЯТЬ установленные
    # пакеты ради разрешения зависимостей, и в Issue #223 он этим правом
    # воспользовался: унёс udev, после чего сервер перестал грузиться. У
    # upgrade такого права нет вовсе: пакет, который нельзя обновить без
    # удаления соседа, просто остаётся необновлённым.
    # --with-new-pkgs сохраняет единственное, ради чего здесь был нужен
    # full-upgrade: новое ядро приезжает пакетом с НОВЫМ именем
    # (linux-image-6.8.0-NNN-generic), а обычный upgrade новые имена ставить
    # отказывается.
    # Размен осознанный: VPN-серверу нужно не то, чтобы systemd был
    # непременно свежим, а то, чтобы машина загрузилась. Проверка
    # перед перезагрузкой остаётся вторым рубежом.
    # --force-confdef --force-confold (здесь, в dpkg --configure -a и во всех
    # остальных вызовах apt, которые ставят или удаляют пакеты: при удалении
    # apt тоже донастраивает отложенные пакеты): DEBIAN_FRONTEND=noninteractive
    # и -y не отвечают на вопрос dpkg о конфигурационном файле, который правили
    # или удалили на сервере. С открытым stdin обновление ждало ответа вечно, с
    # закрытым dpkg падал, и повтор падал так же (Issue #409). Теперь dpkg берёт
    # ответ по умолчанию, а без него оставляет текущий файл, в том числе
    # удалённый.
    if ! DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade -y --with-new-pkgs; then
        local _lock_holder
        _lock_holder="$(fuser /var/lib/dpkg/lock-frontend 2>/dev/null | tr -s ' ' || true)"
        if [[ -n "$_lock_holder" ]]; then
            log_warn "dpkg-lock занят процессами:${_lock_holder} (обычно first-boot unattended-upgrades)."
        fi
        log_warn "Обновление не прошло, чиню dpkg и повторяю..."
        DEBIAN_FRONTEND=noninteractive dpkg --configure -a --force-confdef --force-confold || true
        DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold upgrade -y --with-new-pkgs || _die_upgrade_failed
    fi
    _warn_kept_back
    log "Система обновлена."


    install_packages curl wget gpg sudo

    if [[ "$NO_TWEAKS" -eq 0 ]]; then
        # Оптимизация системы
        optimize_system
        # Настройка sysctl
        setup_advanced_sysctl
    else
        log "Пропуск оптимизации и hardening (--no-tweaks)."
        setup_minimal_sysctl
    fi

    # Проверяем ПОСЛЕДНИМ действием шага: после этой строки не выполняется
    # ничего, что могло бы удалить пакет.
    _verify_boot_critical "$critical_before"

    log "Шаг 1 успешно завершен."
    request_reboot 2
}

# ==============================================================================
# Поддержка предсобранных пакетов для ARM
# ==============================================================================

# _rpi_headers_pkg <uname -r>: мета-пакет заголовков Raspberry Pi по варианту
# ядра. В репозитории Raspberry Pi (bookworm; в trixie нет v7l) armhf несёт только rpi-v6, rpi-v7 и
# rpi-v7l, arm64 - только rpi-v8 и rpi-2712. Прежний выбор «всё, кроме Pi 5, это
# v8» на 32-битной системе просил пакет, которого в её репозитории нет, поэтому
# вариант берётся из суффикса самого ядра. Незнакомый вариант - прежнее поведение
# (2712 по подстроке, иначе v8). Ядро не от Raspberry Pi Foundation - пустой вывод.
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

# Готовые пакеты модуля (amneziawg-kmod-*), которые несут модуль для РАБОТАЮЩЕГО
# ядра, через пробел. Пакет, оставшийся от прежнего ядра, сборке DKMS под новое
# ядро не мешает и сюда не попадает. Пакет, чей список файлов не прочитать,
# считается мешающим: «не смог проверить» не равно «не мешает». Возврат 2 -
# dpkg не ответил на вопрос о пакетах вообще (ответа нет).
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

# Готовые пакеты модуля (amneziawg-kmod-*) под любое ядро, кроме удалённых
# (недонастроенные считаются), через пробел. Возврат 0 - ответ (пустой, если
# пакетов нет); 2 - dpkg спросить не удалось: «не смог» не должно читаться как
# «не нашёл» (так же, как в _awg_kmod_prebuilt_present).
_awg_installed_kmod_pkgs() {
    local q e
    if ! q=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'amneziawg-kmod-*' 2>/dev/null); then
        e=$(LC_ALL=C dpkg-query -W -f='${Package} ${Status}\n' 'amneziawg-kmod-*' 2>&1 >/dev/null || true)
        [[ "$e" == *"no packages found matching"* ]] && return 0
        return 2
    fi
    awk '$NF != "not-installed" && $NF != "config-files" {print $1}' <<<"$q" | paste -sd' ' - || return 2
}

# Перед остановкой шага 2 на ARM при уже стоящем готовом пакете вернуть hold:
# на ядрах 6.7+ шаг 2 его снимает, а ставит снова только после установки
# готового пакета. Без hold ручная установка пакетов amneziawg до повторного
# запуска (amneziawg тянет amneziawg-dkms через Depends, amneziawg-tools - через
# Recommends) могла бы поставить amneziawg-dkms, и рядом с готовым модулем встал
# бы второй.
_awg_rehold_for_prebuilt() {
    local out
    out=$(apt-mark hold amneziawg-dkms amneziawg 2>&1) || true
    if ! _awg_pkg_held amneziawg-dkms; then
        _awg_hold_refusal_log "$out"
        _AWG_TODO=1 log_warn "Не удалось вернуть hold на amneziawg-dkms. Верните вручную: sudo apt-mark hold amneziawg-dkms amneziawg. До этого не ставьте пакеты amneziawg вручную: рядом с готовым модулем мог бы встать второй."
    fi
}

# _try_install_prebuilt_arm — скачать и установить предсобранный .deb для
# текущего ARM-ядра из релиза arm-packages на GitHub.
#
# Возвращает 0 при успехе, 1 если совпадений нет или установка не удалась
# (в этом случае вызывающий код переходит к DKMS).
_try_install_prebuilt_arm() {
    local kernel arch target_id asset_name asset_url tmpfile tmpsha expected_sha actual_sha
    kernel="$(uname -r)"
    arch="$(dpkg --print-architecture)"

    # Raspberry Pi OS собирается под каждый выпуск: у trixie (13) свои цели,
    # всё остальное остаётся на bookworm.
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
        log "Предсобранный пакет для ядра $kernel ($arch) не найден"
        return 1
    fi

    asset_name="amneziawg-kmod-${target_id}_${kernel}_${arch}.deb"
    asset_url="https://github.com/bivlked/amneziawg-installer/releases/download/arm-packages/${asset_name}"

    log "Попытка установки предсобранного пакета: $asset_name"
    tmpfile="$(mktemp /tmp/amneziawg-prebuilt-XXXXXX.deb)"
    tmpsha="$(mktemp /tmp/amneziawg-prebuilt-XXXXXX.deb.sha256)"

    # Сначала скачиваем контрольную сумму SHA256
    if ! curl -fsSL --retry 2 --connect-timeout 10 --max-time 60 \
            -o "$tmpsha" "${asset_url}.sha256" 2>/dev/null; then
        log "Предсобранный пакет недоступен для $kernel — используется DKMS"
        rm -f "$tmpfile" "$tmpsha"
        return 1
    fi

    if curl -fsSL --retry 2 --connect-timeout 10 --max-time 60 \
            -o "$tmpfile" "$asset_url" 2>/dev/null; then
        # Проверяем целостность перед установкой модуля ядра
        expected_sha="$(cat "$tmpsha")"
        actual_sha="$(sha256sum "$tmpfile" | awk '{print $1}')"
        rm -f "$tmpsha"
        if [[ "$expected_sha" != "$actual_sha" ]]; then
            log_warn "Несовпадение SHA256 предсобранного пакета — скачивание отклонено"
            rm -f "$tmpfile"
            return 1
        fi

        log "Пакет скачан (SHA256 OK), установка..."
        if dpkg -i "$tmpfile" 2>/dev/null; then
            rm -f "$tmpfile"
            log "Предсобранный пакет установлен: $asset_name"
            return 0
        else
            log_warn "Ошибка установки (несовпадение vermagic или повреждённый пакет)"
            rm -f "$tmpfile"
            return 1
        fi
    else
        log "Предсобранный пакет недоступен для $kernel — используется DKMS"
        rm -f "$tmpfile" "$tmpsha"
        return 1
    fi
}

# _awg_module_src_version <version.h> : печатает WIREGUARD_VERSION исходника модуля
# (формат вендора X.Y.Z с необязательными датой и суффиксом); 1 и пустой вывод,
# если файла нет, нет define или значение странное.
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

# _awg_pin_drop_stale <каталог исходника> <нужная версия> <версия dkms> : любая
# линия модуля вендора раскладывается в один и тот же /usr/src/amneziawg-1.0.0,
# поэтому сервер, собранный из другого тега (до v6.3.5 - из тега 2.0), при
# повторном запуске оставил бы свой модуль: DKMS считает его уже собранным для
# этого ядра. Исходник другой версии (или с нечитаемой версией) и регистрация в
# DKMS, оставшаяся без исходника, поэтому убираются до раскладки нового исходника.
# Возврат: 0 - делать нечего, 2 - старая сборка убрана (её версия остаётся в
# _AWG_PIN_DROPPED для текста ошибки вызывающего кода), 1 - старая сборка
# осталась зарегистрированной в DKMS или исходник удалить не удалось.
_awg_pin_drop_stale() {
    local dir="$1" pin_ver="$2" dver="$3" src_ver="" tree="/var/lib/dkms/amneziawg/$3"
    if [[ -e "$dir" ]]; then
        src_ver=$(_awg_module_src_version "$dir/version.h") || src_ver=""
        [[ "$src_ver" == "$pin_ver" ]] && return 0
        log "Исходник модуля в $dir версии ${src_ver:-неизвестной}, а пин - $pin_ver: сначала убираю старую сборку."
    else
        [[ -z "$(dkms status -m amneziawg -v "$dver" 2>/dev/null)" && ! -e "$tree" ]] && return 0
        log "Сборка amneziawg $dver зарегистрирована в DKMS без исходника в $dir: сначала убираю её."
    fi
    # dkms remove падает и тогда, когда регистрировать нечего, поэтому итог
    # проверяется по dkms status. Оставшаяся сборка останавливает здесь, до того,
    # как тронут исходник: с новым version.h следующий запуск пропустил бы эту
    # чистку, DKMS назвал бы старую сборку собранной, и старый модуль встал бы
    # снова.
    _AWG_PIN_DROPPED="${src_ver:-unknown}"
    dkms remove -m amneziawg -v "$dver" --all >/dev/null 2>&1 || true
    # Без исходника dkms не может ни показать, ни снять регистрацию (ему нужен
    # dkms.conf, проверено на dkms 3.0.10): оставшееся дерево этой версии и
    # ссылки на него удаляются напрямую.
    if [[ ! -e "$dir/dkms.conf" && -e "$tree" ]]; then
        rm -rf "$tree"
        find "${tree%/*}" -maxdepth 1 -xtype l -delete 2>/dev/null || true
    fi
    if [[ -n "$(dkms status -m amneziawg -v "$dver" 2>/dev/null)" || -e "$tree" ]]; then
        # Частичный remove может снять сборку работающего ядра и оставить другую:
        # пометка остаётся, если модуля для этого ядра на диске больше нет.
        modinfo -k "$(uname -r)" -F version amneziawg >/dev/null 2>&1 && _AWG_PIN_DROPPED=""
        log_error "dkms remove -m amneziawg -v $dver --all не снял старую сборку: она всё ещё есть в dkms status или в /var/lib/dkms."
        log_error "Уберите её вручную (dkms status amneziawg; dkms remove -m amneziawg -v $dver --all) и запустите установщик снова."
        return 1
    fi
    if ! rm -rf "$dir" || [[ -e "$dir" ]]; then
        log_error "Не удалось удалить старый исходник модуля $dir."
        return 1
    fi
    return 2
}

# _awg_pin_trial_build <каталог исходника> <рабочий каталог> <ядро> : собирает копию
# пинового исходника под заголовки ядра до того, как тронут установленный модуль.
# На сервере, где уже стоит прежняя сборка, _awg_pin_drop_stale её убирает, и
# исходник, который не собирается под это ядро, иначе оставил бы сервер без модуля
# после следующей перезагрузки. Копия не пускает продукты сборки в исходник,
# который раскладывает dkms-install. 0 - собирается, 1 - нет.
_awg_pin_trial_build() {
    local log_file="/var/log/amneziawg-pin-trial-build.log"
    rm -rf "$2"
    if ! cp -a "$1" "$2"; then
        log_error "Не удалось скопировать пиновый исходник для пробной сборки ($2)."
        return 1
    fi
    log "Пробная сборка пинового модуля под ядро $3 до любых изменений в установленном..."
    if ! make -C "$2" KERNELDIR="/lib/modules/$3/build" module >"$log_file" 2>&1; then
        log_error "Пиновый модуль не собирается под ядро $3; ничего установленного не тронуто. Подробности: $log_file"
        rm -rf "$2"
        return 1
    fi
    rm -rf "$2"
    return 0
}

# _awg_pin_check_built <ядро> <нужная версия> : модуль amneziawg, который modprobe
# возьмёт для этого ядра, сообщает версию пина. Ловит модуль от прежней сборки,
# который DKMS не заменил. 0 да, 1 нет (с записью в лог).
_awg_pin_check_built() {
    local built_ver
    built_ver=$(modinfo -k "$1" -F version amneziawg 2>/dev/null | head -n 1) || built_ver=""
    built_ver="${built_ver//[[:space:]]/}"
    [[ "$built_ver" == "$2" ]] && return 0
    log_error "Модуль amneziawg для ядра $1 сообщает версию '${built_ver:-нет}', а из пинового исходника ожидалась $2."
    log_error "Проверьте: dkms status amneziawg; find /lib/modules/$1 -name 'amneziawg.ko*'"
    return 1
}

# H0 (31 jul 2026): на ядрах < 6.7 модуль из PPA не используется (почему именно -
# см. _kernel_supports_awg3). Собираем модуль из пинового тега вендора через DKMS
# (с 19 nov 2026 это тег 3.1 с исправлением #233; профиль остаётся 2.0):
#   1. git clone пинового тега --depth=1;
#   2. СВЕРКА commit с AWG2_PIN_COMMIT (integrity: immutable-коммит надёжнее, чем
#      SHA авто-tarball GitHub, который меняется при смене компрессии);
#   3. пробная сборка копии под работающее ядро (_awg_pin_trial_build): ничего
#      установленного не трогаем, пока не ясно, что новый исходник собирается;
#   4. убрать исходник другой версии от прежней сборки (_awg_pin_drop_stale);
#   5. upstream-механизм `make dkms-install` (кладёт в /usr/src/amneziawg-1.0.0);
#   6. dkms add/build/install под текущее ядро, затем сверка версии, которую
#      сообщает собранный модуль (_awg_pin_check_built);
#   7. modprobe-проверка (собран != загружаем: Secure Boot может блокировать), если
#      только в ядре не загружен прежний модуль: тогда новый загрузится после
#      перезагрузки.
# dkms.conf исходника несёт AUTOINSTALL=yes, поэтому наш helper amneziawg-ensure-
# module (apt-hook + systemd) пересоберёт пиновый модуль при апгрейде ядра сам -
# отдельный maintenance-код не нужен. Возврат: 0 успех, 1 провал (лог в ERROR).
_install_pinned_awg2_module() {
    local repo="https://github.com/amnezia-vpn/amneziawg-linux-kernel-module.git"
    local kver work got_commit want_ver
    # dkms_ver - это WIREGUARD_VERSION из upstream Makefile, на всех линиях одно и то
    # же 1.0.0: имя /usr/src/amneziawg-<ver> и версия в DKMS. Версия самого модуля
    # (want_ver) берётся из src/version.h.
    local dkms_ver="1.0.0"
    kver="$(uname -r)"

    if ! command -v git >/dev/null 2>&1; then
        log_error "git не установлен - невозможно получить пиновый исходник модуля."
        return 1
    fi

    work="$(mktemp -d /tmp/awg2-pin-XXXXXX)" || { log_error "mktemp -d не удался."; return 1; }

    log "Клонирование пинового исходника модуля AmneziaWG ($AWG2_PIN_TAG)..."
    # GIT_TERMINAL_PROMPT=0: публичному репозиторию пароль не нужен, а запрос
    # логина на /dev/tty на сервере без зрителя - это зависание установки
    # (D#255). GIT_ASKPASS=/bin/true закрывает и внешнюю программу запроса
    # (GIT_ASKPASS, core.askPass): на любой запрос сразу пустой ответ. Ответ
    # git сохраняется: причину отказа он называет сам.
    local _gout _gl _grc=0
    _gout="$(GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/true git clone --depth=1 --branch "$AWG2_PIN_TAG" "$repo" "$work/src" 2>&1 </dev/null)" || _grc=$?
    if [[ "$_grc" -ne 0 ]]; then
        log_error "Не удалось клонировать $repo (тег $AWG2_PIN_TAG), git вернул код ${_grc}. Ответ git:"
        [[ -n "${_gout//[[:space:]]/}" ]] || log_error "  git: вывода нет"
        while IFS= read -r _gl; do
            [[ -n "$_gl" ]] && log_error "  git: $_gl"
        done < <(printf '%s\n' "$_gout" | tail -n 10)
        log_error "Проверьте доступ к github.com."
        rm -rf "$work"; return 1
    fi

    got_commit="$(git -C "$work/src" rev-parse HEAD 2>/dev/null || echo "")"
    if [[ "$got_commit" != "$AWG2_PIN_COMMIT" ]]; then
        log_error "Пин-проверка не пройдена: тег $AWG2_PIN_TAG -> commit '${got_commit:-<пусто>}',"
        log_error "ожидался $AWG2_PIN_COMMIT. Отказ (возможна подмена/перемещение тега)."
        rm -rf "$work"; return 1
    fi
    log "Пин-коммит подтверждён: $got_commit"

    if ! want_ver=$(_awg_module_src_version "$work/src/src/version.h"); then
        log_error "В пиновом исходнике нет читаемой WIREGUARD_VERSION в src/version.h."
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

    # Разложить DKMS-исходник upstream-механизмом (Makefile лежит в src/ подпапке).
    # Вывод make сохраняем в лог: реальную причину сбоя (окружение/coreutils) иначе
    # не увидеть - в отличие от dkms build, тут make.log не создаётся.
    local _mklog="/var/log/amneziawg-pin-dkms-install.log"
    if ! make -C "$work/src/src" dkms-install PREFIX=/usr >"$_mklog" 2>&1; then
        log_error "make dkms-install не удался. Подробности: $_mklog"
        rm -rf "$work"; return 1
    fi
    rm -rf "$work"

    if [[ ! -f "/usr/src/amneziawg-${dkms_ver}/dkms.conf" ]]; then
        log_error "/usr/src/amneziawg-${dkms_ver}/dkms.conf не появился после dkms-install."
        return 1
    fi

    # add при повторном запуске отвечает "already added" и падает, поэтому его итог
    # проверяется по dkms status: после него исходник обязан быть зарегистрирован,
    # что бы ни ответил add.
    local _addout _al
    _addout=$(dkms add -m amneziawg -v "$dkms_ver" 2>&1) || true
    if [[ -z "$(dkms status -m amneziawg -v "$dkms_ver" 2>/dev/null)" ]]; then
        log_error "dkms add не зарегистрировал исходник модуля /usr/src/amneziawg-${dkms_ver}. Ответ dkms:"
        while IFS= read -r _al; do
            [[ -n "$_al" ]] && log_error "  dkms: $_al"
        done < <(printf '%s\n' "$_addout" | tail -n 10)
        return 1
    fi
    # Идемпотентность (установщик - возобновляемая машина состояний): dkms build на
    # уже собранном ядре возвращает ошибку "already built" -> собираем ТОЛЬКО если
    # для этого ядра сборки ещё нет. install --force ниже идемпотентен сам по себе.
    if dkms status -m amneziawg -v "$dkms_ver" -k "$kver" 2>/dev/null | grep -qE ': (built|installed)'; then
        log "Пиновый модуль $want_ver уже собран для ядра $kver - пропускаю dkms build."
    else
        log "Сборка пинового модуля $want_ver через DKMS (ядро $kver)..."
        if ! dkms build -m amneziawg -v "$dkms_ver" -k "$kver" >/dev/null 2>&1; then
            log_error "DKMS build пинового модуля не удался. Смотрите /var/lib/dkms/amneziawg/${dkms_ver}/${kver}/*/log/make.log"
            return 1
        fi
    fi
    if ! dkms install -m amneziawg -v "$dkms_ver" -k "$kver" --force >/dev/null 2>&1; then
        log_error "DKMS install пинового модуля не удался."
        return 1
    fi
    _awg_pin_check_built "$kver" "$want_ver" || return 1

    # Уже загруженный модуль modprobe не заменяет: при повторном запуске на
    # работающем сервере старый остаётся в ядре до перезагрузки, которую просит
    # шаг 2, а новый после неё проверяет шаг 3.
    local _loaded=""
    [[ -r /sys/module/amneziawg/version ]] && IFS= read -r _loaded < /sys/module/amneziawg/version
    _loaded="${_loaded//[[:space:]]/}"
    if [[ -n "$_loaded" && "$_loaded" != "$want_ver" ]]; then
        log "Пиновый модуль AmneziaWG $want_ver собран и установлен (DKMS $dkms_ver, ядро $kver, профиль 2.0); до перезагрузки в ядре работает $_loaded."
        return 0
    fi

    # Собран != загружаем: при включённом Secure Boot неподписанный модуль не грузится.
    if ! modprobe amneziawg 2>/dev/null; then
        log_error "Модуль собран, но modprobe amneziawg не загрузил его."
        log_error "Вероятная причина - Secure Boot: неподписанный DKMS-модуль блокируется."
        log_error "Отключите Secure Boot в BIOS/UEFI VPS либо зарегистрируйте MOK-ключ."
        return 1
    fi
    log "Пиновый модуль AmneziaWG $want_ver собран и загружен (DKMS $dkms_ver, ядро $kver, профиль 2.0)."
    return 0
}

# ==============================================================================
# Ключ PPA Amnezia
# ==============================================================================

# Открытый ключ, которым подписаны индексы ppa.launchpadcontent.net/amnezia/ppa.
# Встроен в установщик: раньше он скачивался с keyserver.ubuntu.com, и сервер,
# откуда тот недоступен, не проходил шаг 2 даже при живом PPA (D#292).
# RSA 4096, срока действия нет. Отпечаток сверен с полем signing_key_fingerprint
# страницы PPA на Launchpad и с подписями живых индексов PPA. Если Amnezia
# сменит ключ, понадобится новый релиз установщика (как и раньше из-за pin).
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

# Кладёт ключ PPA в keyring $1. Атомарно: временный файл рядом с целью,
# сверка отпечатка, mv - полу-записанный или чужой ключ на целевой путь
# не попадает.
install_amnezia_ppa_keyring() {
    local keyring_file="$1" kf_tmp keys n_keys got_fpr gpg_err
    # Сверка по ПОЛНОМУ 40-символьному отпечатку и ровно одному ключу. Ключ
    # встроен, но проверка остаётся: она ловит повреждённый, подменённый или
    # дописанный при правке файла блок. Лишний ключ в keyring apt принял бы
    # как доверенный для PPA, поэтому совпадения первого отпечатка мало.
    local ppa_key_fpr="75C9DD72C799870E310542E24166F2C257290828"
    kf_tmp=$(mktemp -p "$(dirname "$keyring_file")" ".amnezia-ppa.gpg.tmp.XXXXXX") \
        || die "Не удалось создать временный файл для GPG ключа."
    # --batch --no-tty --yes: gpg не открывает /dev/tty (non-interactive
    # SSH, cloud-init, Ansible и т.п.) и не падает с "File exists" при
    # overwrite mktemp-файла. Без этих флагов gpg в батч-режиме откажется
    # писать в уже существующий пустой tmp-файл от mktemp.
    if ! _amnezia_ppa_key_armored | gpg --batch --no-tty --yes --dearmor -o "$kf_tmp"; then
        rm -f "$kf_tmp" 2>/dev/null
        die "Ошибка импорта GPG ключа Amnezia PPA."
    fi
    # stderr gpg перехватывается: на свежем сервере gpg сообщает о созданных
    # keybox и trustdb, и новичок принял бы это за ошибку. При отказе текст
    # gpg идёт в сообщение die, а значит и в журнал установки.
    if ! gpg_err=$(gpg --batch --no-tty --show-keys --with-colons "$kf_tmp" 2>&1 >"${kf_tmp}.keys"); then
        rm -f "$kf_tmp" "${kf_tmp}.keys" 2>/dev/null
        die "gpg не смог прочитать встроенный ключ Amnezia PPA: ${gpg_err:0:500}. Проверьте, что пакет gpg установлен и работает."
    fi
    keys=$(<"${kf_tmp}.keys")
    rm -f "${kf_tmp}.keys" 2>/dev/null
    n_keys=$(grep -c '^pub:' <<< "$keys")
    got_fpr=$(awk -F: '/^fpr:/{print $10; exit}' <<< "$keys")
    if [[ "$n_keys" != 1 || "$got_fpr" != "$ppa_key_fpr" ]]; then
        rm -f "$kf_tmp" 2>/dev/null
        die "GPG ключ Amnezia PPA не прошёл проверку fingerprint: ожидался ровно один ключ ${ppa_key_fpr}, получено ключей: ${n_keys:-0}, первый: '${got_fpr:-<нет>}'. Файл установщика повреждён или изменён: скачайте его заново со страницы релиза и проверьте подпись."
    fi
    chmod 644 "$kf_tmp" || { rm -f "$kf_tmp" 2>/dev/null; die "Ошибка chmod GPG ключа."; }
    mv -f "$kf_tmp" "$keyring_file" \
        || { rm -f "$kf_tmp" 2>/dev/null; die "Ошибка перемещения GPG ключа."; }
}

# ==============================================================================
# ШАГ 2: Установка AmneziaWG и зависимостей
# ==============================================================================

# Проба PPA для Ubuntu вне noble, jammy и focal: какой suite брать. Ответ пишет
# в _PPA_SUITE, а не в stdout, потому что log печатает в stdout.
# 2xx - у PPA есть сборка для этой версии, suite остаётся.
# 5xx - PPA ответил, но сам сломан: это сбой Launchpad, а не отсутствие пакетов
# (I#68, 23 nov 2026: 503 на запросах к PPA). Подмена на noble тогда поставила
# бы сборку для чужой версии Ubuntu, поэтому suite остаётся, а недоступный PPA
# покажет обновление списков пакетов ниже.
# 404 и всё прочее, в том числе нет ответа (000) - берётся noble: DKMS соберёт
# модуль под текущее ядро (amneziawg-linux-kernel-module#118). Нет ответа
# бывает и там, где apt ходит через свой прокси, а проба нет; на версии, которую
# PPA не публикует, сохранённый suite тогда уронил бы установку с ложным советом
# подождать.
_ppa_probe_suite() {
    local codename="$1" code
    _PPA_SUITE="$codename"
    log "Проверка доступности PPA Amnezia для Ubuntu '${codename}'..."
    code=$(curl -sI -o /dev/null -w '%{http_code}' --max-time 15 --retry 2 --retry-delay 5 \
        "https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu/dists/${codename}/Release" 2>/dev/null) || true
    case "$code" in
        2??)
            log "PPA Amnezia доступен для '${codename}'."
            ;;
        5??)
            log_warn "PPA Amnezia ответил на проверку для '${codename}' кодом ${code}: это сбой Launchpad, а не отсутствие пакетов. Оставляю '${codename}'; если PPA недоступен, это покажет обновление списков пакетов ниже."
            ;;
        *)
            if [[ "$code" == 404 ]]; then
                log_warn "PPA Amnezia не публикует пакеты для Ubuntu '${codename}' (HTTP 404)."
            else
                log_warn "PPA Amnezia не ответил на проверку для '${codename}' (код ${code:-нет}), считаю, что сборки для этой версии нет."
            fi
            log_warn "Переключаюсь на 'noble': DKMS соберёт модуль под текущее ядро."
            log_warn "Контекст: https://github.com/amnezia-vpn/amneziawg-linux-kernel-module/issues/118"
            _PPA_SUITE="noble"
            ;;
    esac
}

step2_install_amnezia() {
    update_state 2

    # Guard: убедиться что юзер действительно перезагрузился перед step 2.
    # Если boot_id совпадает с сохранённым в request_reboot 2 — reboot
    # не произошёл (например, юзер случайно запустил скрипт повторно).
    # В этом случае обновление из step 1 могло подложить новое ядро на диск,
    # но работающее ядро всё ещё старое → DKMS соберёт модуль под старое,
    # после следующего reboot modprobe упадёт.
    local boot_id_file="$AWG_DIR/.boot_id_before_step2"
    if [[ -f "$boot_id_file" ]] && [[ -r /proc/sys/kernel/random/boot_id ]]; then
        local saved_boot_id current_boot_id
        saved_boot_id=$(< "$boot_id_file")
        current_boot_id=$(< /proc/sys/kernel/random/boot_id)
        if [[ -n "$saved_boot_id" ]] && [[ "$saved_boot_id" == "$current_boot_id" ]]; then
            die "Ожидалась перезагрузка перед шагом 2 (kernel upgrade активируется только после reboot). Выполните: sudo reboot — и запустите скрипт снова."
        fi
        log "Подтверждена перезагрузка (boot_id изменился) — продолжаем шаг 2"
        rm -f "$boot_id_file" 2>/dev/null || true
    fi

    log "### ШАГ 2: Установка AmneziaWG и зависимостей ###"
    _APT_UPDATED=0  # Reset: new sources will be added in this step

    # --ppa-amnezia-tolerant ОБЯЗАТЕЛЕН уже здесь: если на диске остался
    # PPA-файл с битым suite (404 Release; например questing от старой версии
    # или после in-place upgrade), строгий update умирал ДО repair-блоков ниже
    # и ремонт никогда не срабатывал (live-репро на Debian 12, v5.16.0 cycle).
    # Ошибки базовых репозиториев по-прежнему fail-closed; PPA-ошибки чинит
    # repair + post-PPA update + apt_wait_for_ppa_package ниже.
    apt_update_tolerant --ppa-amnezia-tolerant || die "Ошибка apt update."

    # PPA Amnezia (без software-properties-common)
    log "Добавление PPA Amnezia..."

    # Определение codename для PPA
    # На Debian маппим на ближайший Ubuntu codename, т.к. PPA — это Launchpad (Ubuntu)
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
            # Для Ubuntu non-LTS (questing/plucky/oracular/...) PPA Amnezia
            # пакетов не публикует — там 404 на dists/<codename>/Release.
            # Проверяем доступность через HEAD-запрос и переключаемся на
            # noble (LTS): сборка для noble корректно DKMS-собирается под
            # текущее ядро.
            # Связано: amnezia-vpn/amneziawg-linux-kernel-module#118
            case "$ppa_codename" in
                noble|jammy|focal)
                    # Known LTS — пропускаем pre-check (PPA точно опубликован)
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
    # Проверка на legacy-файлы (от add-apt-repository предыдущих версий)
    local legacy_list="/etc/apt/sources.list.d/amnezia-ubuntu-ppa-${codename}.list"
    local legacy_sources="/etc/apt/sources.list.d/amnezia-ubuntu-ppa-${codename}.sources"
    # Повторный запуск на сервере, где предыдущий (≤ v5.12.1) создал .sources
    # с «битым» Suites=questing/plucky/etc.: если найденный suite не совпадает
    # с целевым ppa_codename — удаляем файл, чтобы пересоздать ниже с правильным.
    # Та же проверка для устаревшего .sources (формат от add-apt-repository).
    # Если файл существует, но строка `Suites:` не парсится — считаем повреждённым
    # и тоже пересоздаём, иначе сломанный файл проскочит как «PPA уже добавлен».
    local existing_suite=""
    if [[ -f "$ppa_sources" ]]; then
        existing_suite=$(awk '/^Suites:/{print $2; exit}' "$ppa_sources" 2>/dev/null)
    fi
    if [[ -f "$ppa_sources" && ( -z "$existing_suite" || "$existing_suite" != "$ppa_codename" ) ]]; then
        if [[ -z "$existing_suite" ]]; then
            log_warn "$ppa_sources существует, но строка Suites: не найдена — пересоздание."
        else
            log_warn "Существующий PPA suite='${existing_suite}', целевой='${ppa_codename}' — пересоздание $ppa_sources."
        fi
        rm -f "$ppa_sources" "$ppa_list"
    fi
    local legacy_suite=""
    if [[ -f "$legacy_sources" ]]; then
        legacy_suite=$(awk '/^Suites:/{print $2; exit}' "$legacy_sources" 2>/dev/null)
    fi
    if [[ -f "$legacy_sources" && ( -z "$legacy_suite" || "$legacy_suite" != "$ppa_codename" ) ]]; then
        log_warn "Устаревший PPA-файл $legacy_sources (suite='${legacy_suite:-<пусто>}') не соответствует целевому '${ppa_codename}' — удаление."
        rm -f "$legacy_sources" "$legacy_list"
    fi
    # Тот же ремонт для traditional .list (Debian 12): suite - токен после URL
    # в строке 'deb [opts] URL <suite> main'. Без проверки файл со старым/чужим
    # suite (например после in-place upgrade bookworm->trixie) проскочил бы
    # ниже как "PPA уже добавлен", и apt продолжил бы тянуть не тот suite.
    local list_suite=""
    if [[ -f "$ppa_list" ]]; then
        list_suite=$(awk '/^deb([[:space:]]|$)/ {
            for (i = 2; i <= NF; i++) {
                if ($i ~ /^https?:/) { print $(i+1); exit }
            }
        }' "$ppa_list" 2>/dev/null)
        if [[ -z "$list_suite" || "$list_suite" != "$ppa_codename" ]]; then
            log_warn "Существующий $ppa_list (suite='${list_suite:-<пусто>}') не соответствует целевому '${ppa_codename}' - пересоздание."
            rm -f "$ppa_list"
        fi
    fi
    if [[ -f "$legacy_list" ]] || [[ -f "$legacy_sources" ]]; then
        log "PPA уже добавлен (legacy-формат)."
    elif [[ -f "$ppa_sources" ]] || [[ -f "$ppa_list" ]]; then
        log "PPA уже добавлен."
    else
        mkdir -p "$keyring_dir" || die "Не удалось создать каталог $keyring_dir."
        log "Импорт GPG ключа Amnezia PPA (встроен в установщик)..."
        install_amnezia_ppa_keyring "$keyring_file"

        # Debian 12 использует traditional .list формат, Debian 13+ и Ubuntu 24.04+ — DEB822 .sources
        if [[ "${OS_ID:-ubuntu}" == "debian" && "${OS_VERSION}" == "12" ]]; then
            log "Debian 12: используем традиционный формат .list"
            echo "deb [signed-by=${keyring_file}] https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu ${ppa_codename} main" \
                > "$ppa_list" || die "Ошибка создания $ppa_list"
            chmod 644 "$ppa_list"
        else
            cat > "$ppa_sources" <<PPASRC || die "Ошибка создания sources PPA."
Types: deb
URIs: https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu
Suites: ${ppa_codename}
Components: main
Signed-By: ${keyring_file}
PPASRC
            chmod 644 "$ppa_sources"
        fi
        log "PPA добавлен."
    fi
    # apt-get update + классификация ошибок:
    #   - Ошибки ТОЛЬКО на PPA Amnezia → продолжаем, apt_wait_for_ppa_package
    #     ниже сделает retry (issue #68: ppa.launchpadcontent.net коротко лежит).
    #   - Любая другая non-source ошибка (DNS / GPG mismatch / dpkg lock на base
    #     mirror) → fall-fail. Продолжать на stale apt-cache небезопасно —
    #     следующий apt-get install упадёт с менее actionable сообщением
    #     (PR #69 review finding).
    if ! apt_update_tolerant --ppa-amnezia-tolerant; then
        log_error "apt-get update завершился с hard error — не PPA outage (issue #68)."
        log_error "Проверьте: DNS, доступ к archive.ubuntu.com / deb.debian.org,"
        log_error "целостность ключей в /etc/apt/keyrings, занятость dpkg lock."
        die "apt update вернул ошибку (rc!=0, не PPA Amnezia)."
    fi
    # PPA добавлен, кэш обновлён: дальше в шаге 2 источники не меняются,
    # поэтому install_packages не должен повторять apt update (на медленных
    # зеркалах каждый прогон = 10-60 секунд).
    _APT_UPDATED=1
    # apt-get update толерантен к недоступному InRelease (rc=0 даже когда PPA
    # лежит). Поэтому проверяем именно появление пакета amneziawg-dkms в
    # apt-cache, с тремя попытками и backoff 30с/60с (≈1.5 мин total).
    # Кратковременный outage ppa.launchpadcontent.net (issue #68) не должен
    # валить установку.
    if ! apt_wait_for_ppa_package amneziawg-dkms 3 30; then
        log_error "Пакет amneziawg-dkms не появился в apt-cache после 3 попыток."
        local _dns_v _dns_m
        log "Проверяю, разрешает ли сервер имена (до минуты)..."
        read -r _dns_v _dns_m <<<"$(_ppa_dns_verdict)"
        case "$_dns_v" in
            dns-all)
                log_error "Сервер не может разрешить ни ppa.launchpadcontent.net, ни ${_dns_m}: не работает DNS на самом сервере, Launchpad тут ни при чём."
                log_error "Проверьте: cat /etc/resolv.conf и getent hosts ${_dns_m}. Когда имена начнут разрешаться, запустите скрипт снова той же командой."
                die "DNS на сервере не работает."
                ;;
            dns-ppa)
                log_error "Имя ppa.launchpadcontent.net не разрешается, хотя ${_dns_m} разрешается: DNS-сервер, который указан у сервера, не отдаёт адрес PPA."
                log_error "Проверьте: getent hosts ppa.launchpadcontent.net и cat /etc/resolv.conf; помогает другой DNS-сервер. Затем запустите скрипт снова той же командой."
                die "Имя PPA Amnezia не разрешается."
                ;;
        esac
        log_error "Похоже, ppa.launchpadcontent.net сейчас недоступен — это outage"
        log_error "инфраструктуры Launchpad, не баг скрипта."
        log_error "Подождите 10–15 минут и запустите скрипт снова той же командой."
        log_error "Подробнее: https://github.com/bivlked/amneziawg-installer/issues/68"
        die "PPA Amnezia временно недоступен."
    fi

    # Пакеты AmneziaWG + qrencode (БЕЗ Python!)
    log "Установка пакетов AmneziaWG..."

    # H0 (AWG 3.0, 31 jul 2026): пиновый путь модуля определяем ДО любой
    # установки пакетов - hold обязан стоять раньше даже ARM-пути с предсобранным
    # .deb, где install_packages ставит amneziawg-tools, чьи Recommends иначе
    # подтянут 3.0-модуль в обход гейта. На ядрах < 6.7 PPA-модуль = AmneziaWG 3.0,
    # его здесь не ставим (сознательно, см. _kernel_supports_awg3), а собираем
    # модуль из пинового исходника; из PPA берём только tools (version-aware, с 2.0
    # работают - проверено).
    local use_pinned_awg2=0
    if ! _kernel_supports_awg3; then
        use_pinned_awg2=1
        log "Ядро $(uname -r) старее 6.7 - профиль здесь 2.0, а модуль собирается из пинового исходника, а не берётся из PPA."
        log "Активирован путь пинового модуля из исходника ($AWG2_PIN_TAG)."
        # Re-entry: если прошлый прогон/стоковый установщик успел поставить (или
        # оставить полу-настроенным) 3.0-пакет - убрать его и его исходник, иначе
        # его failing postinst и владение /usr/src/amneziawg-* конфликтуют со сборкой.
        # Вход по состоянию пакета, а не по колонке dpkg -l: пакет под hold
        # (hi, hU, hF) тоже стоит, и его тоже нужно убрать.
        local _dkms_st="" _purge_out=""
        _dkms_st=$(_awg_pkg_state amneziawg-dkms) \
            || die "Не удалось спросить dpkg о пакете amneziawg-dkms: без ответа нельзя понять, не останется ли рядом со сборкой из пинового исходника модуль AmneziaWG 3.0. Проверьте: dpkg -l amneziawg-dkms, затем запустите установщик снова."
        if [[ "$_dkms_st" != not-installed ]]; then
            log "Обнаружен ранее установленный amneziawg-dkms (AmneziaWG 3.0) - удаляю перед пиновой сборкой."
            # apt-get откажет пакету под hold, dpkg --force-all его снимет.
            if ! _purge_out=$(DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold purge -y amneziawg-dkms amneziawg 2>&1); then
                _purge_out+=" | $(dpkg --purge --force-all amneziawg-dkms amneziawg 2>&1)" || true
            fi
            # Пакет, переживший purge, остался бы под hold ниже: проверка hold
            # прошла бы, а модуль 3.0 так и стоял бы рядом со сборкой из пина.
            _dkms_st=$(_awg_pkg_state amneziawg-dkms) \
                || die "Не удалось спросить dpkg о пакете amneziawg-dkms после удаления: без ответа нельзя понять, ушёл ли модуль AmneziaWG 3.0. Проверьте: dpkg -l amneziawg-dkms, затем запустите установщик снова."
            if [[ "$_dkms_st" != not-installed && "$_dkms_st" != config-files ]]; then
                log_error "Ответ apt и dpkg на удаление: $(printf '%s' "$_purge_out" | tr '\n' ' ' | tail -c 300)"
                die "Не удалось удалить ранее установленный amneziawg-dkms (AmneziaWG 3.0, состояние: $_dkms_st), а с ним рядом со сборкой из пинового исходника остался бы второй модуль amneziawg. Удалите его вручную: sudo dpkg --purge --force-all amneziawg-dkms amneziawg, проверьте: dpkg -l amneziawg-dkms, затем запустите установщик снова."
            fi
            command -v dkms >/dev/null 2>&1 && dkms remove -m amneziawg -v 1.0.0 --all >/dev/null 2>&1 || true
            rm -rf /var/lib/dkms/amneziawg* /usr/src/amneziawg-* 2>/dev/null || true
        fi
        # ⚠️ Hold ДО любой установки: amneziawg-tools РЕКОМЕНДУЕТ amneziawg-dkms, apt
        # по умолчанию ставит recommends -> без hold установка tools (в т.ч. на ARM-
        # пути) притащила бы 3.0-dkms, и в системе оказались бы ДВА DKMS-дерева с
        # одним именем модуля amneziawg - пиновое и пакетное из PPA. Это защитный
        # механизм, поэтому провал фатален (проверяем, что hold реально встал).
        if ! _awg_apt_hold_honoured; then
            die "Без соблюдения hold установка amneziawg-tools может подтянуть из PPA второй модуль amneziawg. Уберите APT::Ignore-Hold (где она задана: grep -r Ignore-Hold /etc/apt/apt.conf /etc/apt/apt.conf.d/) или почините apt-config, затем запустите установщик снова."
        fi
        local _hold_out=""
        _hold_out=$(apt-mark hold amneziawg-dkms amneziawg 2>&1) || true
        # Проверяем именно amneziawg-dkms - это несущий пакет: его РЕКОМЕНДУЕТ
        # amneziawg-tools и он несёт 3.0-модуль. Метапакет amneziawg держать не
        # обязательно (его Depends: amneziawg-dkms всё равно held), поэтому его
        # отдельно не верифицируем.
        if ! _awg_pkg_held amneziawg-dkms; then
            _awg_hold_refusal_log "$_hold_out"
            die "Не удалось зафиксировать amneziawg-dkms в hold. Без этого установка amneziawg-tools подтянет из PPA модуль AmneziaWG 3.0 в обход выбранного пути. Прервано (проверьте apt/dpkg lock)."
        fi
    else
        # Ядро >= 6.7: нормальный путь ставит amneziawg-dkms из PPA. Снять возможный
        # hold от прежнего пинового прогона (иначе apt install -y прервётся на held).
        apt-mark unhold amneziawg-dkms amneziawg >/dev/null 2>&1 || true
    fi

    # На ARM при поколении 2.0 (32-битный ARM, ARM64 с --protocol=2.0 или ядро старее
    # 6.7): сначала пробуем предсобранный .deb (не требует build-tools и headers).
    # При поколении 3.1 готовый пакет не ставится вовсе, см. ветку AWG_PROTOCOL ниже.
    # Откат на DKMS если совпадения нет или скачивание не удалось.
    # С 19 nov 2026 пребилты собираются из тега третьей линии v3.1.20261113-02 (в нём
    # исправление amneziawg-linux-kernel-module#233, которого во второй линии нет),
    # а не из закреплённого 2.0-тега. Модуль 3.x поднимает и конфиг 2.0, поэтому
    # профиль здесь остаётся 2.0, меняется только модуль. На ядре < 6.7
    # (use_pinned_awg2=1) это тоже верно: модуль из этого тега собирается и на 6.1,
    # а порог 6.7 решает, какой ПРОФИЛЬ выдать, а не какой модуль поставить.
    # build-arm-deb.sh не публикует пакет из исходника без исправления #233.
    # Пакеты, поставленные раньше, остаются второй линии до повторного запуска
    # установщика под новое ядро. При отсутствии совпадения _try_install_prebuilt_arm
    # вернёт 1 и мы уйдём в сборку из исходника ниже (на ядре < 6.7 это исходник
    # пинового тега AWG2_PIN_TAG). hold, выставленный выше, здесь тоже в силе (не даёт
    # tools подтянуть amneziawg-dkms через Recommends).
    local arch
    arch="$(uname -m)"
    if [[ "$arch" == "aarch64" || "$arch" == "armv7l" ]]; then
        if [[ "${NO_PREBUILT:-0}" -eq 1 ]]; then
            # --no-prebuilt: готовый .deb из релиза arm-packages проверяется только по
            # sha256 из того же релиза и не подписан; кому это важно, тот собирает сам.
            log "Готовый пакет модуля пропущен (--no-prebuilt), модуль соберётся через DKMS."
            # Готовый пакет, поставленный прошлым прогоном, сам не уйдёт: рядом встанет
            # DKMS-модуль, и в системе окажутся два дерева amneziawg.
            local _kmod _kmod_rc=0
            _kmod=$(_awg_installed_kmod_pkgs) || _kmod_rc=$?
            if (( _kmod_rc != 0 )); then
                _awg_rehold_for_prebuilt
                die "Не удалось спросить dpkg о готовых пакетах модуля (amneziawg-kmod-*), а без ответа нельзя понять, не соберётся ли с --no-prebuilt второй модуль рядом с готовым. Проверьте: dpkg -l 'amneziawg-kmod-*', затем запустите установщик снова."
            elif [[ -n "$_kmod" ]]; then
                _awg_rehold_for_prebuilt
                die "Уже установлен готовый пакет модуля: $_kmod. С --no-prebuilt рядом собрался бы второй модуль. Удалите готовый: sudo apt-get purge -y $_kmod, затем запустите установщик снова."
            fi
        elif [[ "${AWG_PROTOCOL:-}" == "3.1" ]]; then
            # С v6.2.0 для 3.1 готовый пакет не берётся. Тогда он был второй
            # линии; с 19 nov 2026 пакеты из 3.1, но причина остаётся: для 3.1
            # модуль берётся из PPA через DKMS, как на x86_64, и вместе с ним
            # ставятся помощник ensure-module и apt-хук: модуль пересобирается
            # при смене ядра, чего на пути готового пакета нет.
            log "Поколение 3.1: готовый пакет модуля не ставлю, модуль соберётся из PPA через DKMS, вместе с помощником, который пересоберёт его при смене ядра."
            # Готовый пакет от прошлого прогона мешает под ЛЮБОЕ ядро, как и с
            # --no-prebuilt (поэтому _awg_installed_kmod_pkgs, а не проверка
            # только работающего ядра): под это ядро он дал бы второе дерево
            # модуля amneziawg рядом с DKMS, а под другое - сбил бы ремонт и
            # диагностику (--repair-module, помощник --status, manage
            # repair-module и diagnose по нему относят сервер к пути готового
            # пакета). Найдено ревью ветки v6.2.0.
            local _kmod31 _kmod31_rc=0
            _kmod31=$(_awg_installed_kmod_pkgs) || _kmod31_rc=$?
            if (( _kmod31_rc != 0 )); then
                _awg_rehold_for_prebuilt
                die "Не удалось спросить dpkg о готовых пакетах модуля (amneziawg-kmod-*), а без ответа нельзя понять, не встанет ли сборка через DKMS рядом с готовым модулем. Проверьте: dpkg -l 'amneziawg-kmod-*', затем запустите установщик снова."
            elif [[ -n "$_kmod31" ]]; then
                _awg_rehold_for_prebuilt
                die "Уже установлен готовый пакет модуля: $_kmod31. Для поколения 3.1 модуль собирается через DKMS, а готовый пакет рядом с ним дал бы второй модуль или сбил бы ремонт и диагностику. Удалите готовый: sudo apt-get purge -y $_kmod31, затем запустите установщик снова."
            fi
        elif _try_install_prebuilt_arm; then
            log "Модуль ядра установлен из предсобранного пакета. Установка утилит из PPA..."
            # 🔴 Hold ОБЯЗАТЕЛЕН и здесь, НЕЗАВИСИМО от версии ядра. Выше он
            # ставится только на пиновом пути (ядро < 6.7), а в ветке >= 6.7
            # делается apt-mark unhold - и этот ARM-блок идёт ПОСЛЕ гейта.
            # Предсобранный пакет называется amneziawg-kmod-<KERNEL_ID> и не
            # объявляет Provides: amneziawg-modules, поэтому альтернативу из
            # Recommends пакета amneziawg-tools (по живым метаданным PPA:
            # "amneziawg-modules (>= 0.0.20171001) | amneziawg-dkms (>= ...)")
            # он НЕ удовлетворяет, а самого amneziawg-modules в PPA нет.
            # install_packages ставит через apt install -y С рекомендациями,
            # значит без hold apt дотянул бы amneziawg-dkms из PPA, и рядом с
            # готовым модулем в extra/ встало бы второе дерево в updates/dkms/.
            # Два дерева с модулем ОДНОГО имени - ровно то, от чего hold нужен.
            # Достижимо: target-ы пребилдов ubuntu-2404-arm64 и
            # debian-trixie-arm64 - это ядра 6.7+.
            if ! _awg_apt_hold_honoured; then
                _awg_rehold_for_prebuilt
                die "Без соблюдения hold установка amneziawg-tools может подтянуть из PPA второй модуль amneziawg рядом с готовым. Предсобранный пакет уже установлен; пакеты amneziawg вручную не ставьте. Уберите APT::Ignore-Hold (где она задана: grep -r Ignore-Hold /etc/apt/apt.conf /etc/apt/apt.conf.d/) или почините apt-config, затем запустите установщик снова: шаг выполнится заново."
            fi
            local _hold_out=""
            _hold_out=$(apt-mark hold amneziawg-dkms amneziawg 2>&1) || true
            if ! _awg_pkg_held amneziawg-dkms; then
                _awg_hold_refusal_log "$_hold_out"
                die "Не удалось зафиксировать amneziawg-dkms в hold перед установкой amneziawg-tools. Без этого рядом с предсобранным модулем встал бы модуль из PPA - два дерева с именем amneziawg. Проверьте apt/dpkg lock и запустите скрипт снова: предсобранный пакет уже установлен, шаг выполнится заново."
            fi
            install_packages "amneziawg-tools" "wireguard-tools" "qrencode"
            # ПОСТУСЛОВИЕ. Выше проверена ПРЕДПОСЫЛКА (hold стоит), а результат
            # не проверял никто - между ними apt мог поставить пакет по любой
            # причине, которую мы не предусмотрели, либо dkms остался с прошлой
            # установки этого же хоста. Проверяем факт, а не предпосылку: именно
            # он ловит настоящий отказ.
            # ⚠️ Здесь НЕ die, и это осознанно: сценарий "dkms остался с прошлого
            # прогона" - это уже сломанное состояние, но обрывать установку на
            # нём мы не готовы без прогона на ARM-стенде, а без пути к починке
            # обрыв оставит человека ни с чем. Поэтому громкое предупреждение с
            # точной командой. Ужесточение до die - отдельная задача.
            # _pkg_present, а не "ok installed": пакет в состоянии unpacked или
            # half-configured тоже лежит рядом с пребилтом.
            if _pkg_present amneziawg-dkms; then
                log_warn "ВНИМАНИЕ: рядом с предсобранным модулем в системе стоит пакет amneziawg-dkms."
                log_warn "  Чем это кончится - измерено на стенде, а не предположено: как только в"
                log_warn "  системе окажутся kernel-headers, DKMS соберётся, ВЫТЕСНИТ файл пребилда из"
                log_warn "  extra/ и после перезагрузки загрузится он, то есть сервер молча перейдёт"
                log_warn "  на другую линию протокола. Туннель при этом работать не перестанет, а"
                log_warn "  dpkg продолжит считать предсобранный пакет установленным."
                log_warn "  Убрать лишнее: sudo apt-mark unhold amneziawg-dkms && sudo apt-get purge -y amneziawg-dkms"
                log_warn "  затем sudo apt-mark hold amneziawg-dkms, переустановка модуля и перезагрузка."
            fi
            log "Шаг 2 завершен (prebuilt ARM)."
            _boot_critical_guard
            # request_reboot всегда завершает процесс (exit), сюда не вернёмся.
            request_reboot 3
        else
            log "Совпадений не найдено - откат на DKMS."
            # Готовый пакет прошлого прогона для ЭТОГО ядра (например, на Ubuntu
            # 25.10, для которой пакеты больше не собираются) рядом со сборкой
            # DKMS дал бы второе дерево модуля amneziawg.
            local _kmod_here _kmod_rc=0
            _kmod_here=$(_awg_prebuilt_for_running_kernel) || _kmod_rc=$?
            if (( _kmod_rc != 0 )); then
                _awg_rehold_for_prebuilt
                die "Не удалось спросить dpkg о готовых пакетах модуля (amneziawg-kmod-*), а без ответа нельзя понять, не встанет ли сборка через DKMS вторым модулем рядом с готовым. Проверьте: dpkg -l 'amneziawg-kmod-*', затем запустите установщик снова."
            elif [[ -n "$_kmod_here" ]]; then
                _awg_rehold_for_prebuilt
                die "Для ядра $(uname -r) уже установлен готовый пакет модуля: $_kmod_here, а поставить готовый пакет на этот раз не удалось. Сборка через DKMS поставила бы рядом второй модуль. Если причина во временном сбое сети, просто запустите установщик позже. Если готового пакета для этого ядра больше нет (так на Ubuntu 25.10), удалите прежний: sudo apt-get purge -y $_kmod_here, затем запустите установщик снова - модуль соберётся через DKMS."
            fi
        fi
    fi

    # Трек K (ядро 7.0): помощник разворачиваем ДО установки пакетов на пути
    # PPA/DKMS (и до gcc-13 ниже), потому что исходник модуля правит и модуль
    # собирает именно он.
    _awg_deploy_ensure_helper
    if [[ "$use_pinned_awg2" -eq 0 ]]; then
        # Запасной путь install_packages (T1) включается только здесь, на пути
        # PPA/DKMS: не на ARM-пребилте и не на пиновом пути.
        _AWG_KMOD_T1=1
        # Пакет модуля уже распакован прошлой попыткой: правим исходник ДО
        # первой транзакции apt (установка gcc-13 ниже - тоже транзакция).
        if _pkg_present amneziawg-dkms; then
            "$AWG_ENSURE_HELPER" --prepare \
                || log_warn "Подготовка исходника модуля не удалась, подробности выше."
        fi
    fi

    # Пакеты: на пиновом пути (ядро < 6.7) amneziawg-dkms НЕ ставим (это был бы
    # 3.0-модуль), вместо него git для сборки пинового исходника. Гейт, hold и
    # очистка ранее установленного 3.0 выполнены выше (до ARM-блока).
    local packages
    if [[ "$use_pinned_awg2" -eq 1 ]]; then
        packages=("amneziawg-tools" "wireguard-tools" "dkms"
                  "build-essential" "dpkg-dev" "git" "qrencode")
    else
        packages=("amneziawg-dkms" "amneziawg-tools" "wireguard-tools" "dkms"
                  "build-essential" "dpkg-dev" "qrencode")
    fi

    # Linux headers: на Debian может не быть точного linux-headers-$(uname -r)
    local current_headers
    current_headers="linux-headers-$(uname -r)"
    if dpkg -s "$current_headers" &>/dev/null || apt-cache show "$current_headers" &>/dev/null 2>&1; then
        packages+=("$current_headers")
    else
        log_warn "Нет headers для $(uname -r), установка общего пакета..."
        local kernel_release
        kernel_release="$(uname -r)"
        if [[ "$kernel_release" == *+rpt* || "$kernel_release" == *-rpi* ]]; then
            # Ядро Raspberry Pi Foundation (+rpt suffix) - мета-пакет RPi по варианту
            # ядра (v6/v7/v7l на armhf, v8/2712 на arm64), см. _rpi_headers_pkg.
            local rpi_headers
            rpi_headers="$(_rpi_headers_pkg "$kernel_release")"
            log "Обнаружено ядро Raspberry Pi, используем $rpi_headers"
            packages+=("$rpi_headers")
        elif [[ "${OS_ID:-ubuntu}" == "debian" ]]; then
            # На Debian: linux-headers-$(dpkg --print-architecture)
            local arch_pkg
            arch_pkg="linux-headers-$(dpkg --print-architecture 2>/dev/null || echo "amd64")"
            packages+=("$arch_pkg")
        else
            packages+=("linux-headers-generic")
        fi
    fi
    # v5.13.0: на 25.10/26.04 после in-place upgrade с 24.04 в системе могут
    # остаться kernel headers от 24.04 (6.8.x), скомпилированные gcc-13. В
    # 25.10 по умолчанию ставится только gcc-15 → dkms autoinstall в postinst
    # пакета amneziawg-dkms падает при сборке под устаревшие ядра, и dpkg
    # оставляет amneziawg* unconfigured. Если в системе обнаружены kernel
    # headers, отличные от running, заранее доставляем gcc-13 (доступен в
    # questing/universe и 26.04 archive), чтобы autoinstall прошёл для всех
    # ядер.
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
            log "Обнаружены устаревшие kernel headers (≠ $_running_kernel) — устанавливаю gcc-13 для совместимости DKMS autoinstall."
            DEBIAN_FRONTEND=noninteractive apt -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y gcc-13 \
                || log_warn "Не удалось установить gcc-13 — DKMS autoinstall может падать на устаревших ядрах."
        else
            log_warn "Обнаружены устаревшие kernel headers, но gcc-13 недоступен в repo — DKMS autoinstall может падать."
        fi
    fi
    install_packages "${packages[@]}"
    if [[ "$use_pinned_awg2" -eq 0 ]]; then
        # Упреждающая правка исходника (трек K) для будущих ядер с бэкпортом
        # udp_tunnel (7.0.0-38 и новее). Если текущее ядро уже такое, исходник
        # поправили раннее --prepare или запасной путь install_packages, и этот
        # вызов ничего не меняет. Делаем ДО мета-пакета заголовков ниже: он
        # может привезти заголовки нового ядра, и сборка под них пойдёт сразу.
        "$AWG_ENSURE_HELPER" --prepare \
            || log_warn "Подготовка исходника модуля для будущих ядер не удалась, подробности выше."
    fi
    _AWG_KMOD_T1=0

    # H0: пиновый путь - собрать модуль из пинового исходника ВМЕСТО PPA-amneziawg-dkms.
    # Headers текущего ядра уже установлены выше (в packages); hold выставлен ранее.
    if [[ "$use_pinned_awg2" -eq 1 ]]; then
        if ! _install_pinned_awg2_module; then
            log_error "Не удалось установить модуль AmneziaWG из пинового исходника."
            if [[ -n "${_AWG_PIN_DROPPED:-}" ]]; then
                log_error "Прежний модуль (версия ${_AWG_PIN_DROPPED/#unknown/неизвестна}) уже снят: VPN работает до ближайшей перезагрузки, а после неё не поднимется. Устраните причину и запустите установщик снова, он продолжит с шага 2."
            fi
            log_error "На ядрах старее 6.7 (у вас $(uname -r)) установщик берёт модуль не из"
            log_error "PPA, а собирает из исходника, и этот шаг не прошёл. Конкретная причина -"
            log_error "в строках выше; чаще всего это отсутствующие kernel headers, нехватка"
            log_error "места, оборванная сеть или собранный, но не загружаемый модуль (Secure"
            log_error "Boot). Запасной вариант: развернуть сервер на Ubuntu 24.04 LTS,"
            log_error "Ubuntu 26.04 или Debian 13, где модуль приходит пакетом из PPA."
            log_error "См. README/INSTALL_VPS."
            die "Модуль AmneziaWG из пинового исходника не установлен."
        fi
        log "Модуль AmneziaWG из пинового исходника установлен; PPA-dkms в hold."
    fi

    # v5.12.0: мета-пакет linux-headers, чтобы apt автоматически подтягивал
    # заголовки при kernel upgrade. Без меты ставится только
    # linux-headers-$(uname -r) — он не tracking новые ядра, и на следующем
    # apt upgrade DKMS-модуль не успеет пересобраться.
    #
    # Detect kernel flavor (Ubuntu cloud images: aws/azure/gcp/oracle/kvm/
    # lowlatency/raspi; Debian cloud-amd64) — обычный linux-headers-generic
    # на Azure-VM tracking не тот kernel-pipeline. Берём суффикс uname -r,
    # пробуем flavor-specific meta, fallback на generic/arch.
    local arch_meta kernel_rel
    arch_meta="$(dpkg --print-architecture 2>/dev/null || echo '')"
    kernel_rel="$(uname -r)"
    local -a meta_candidates=()
    if [[ "$kernel_rel" == *+rpt* || "$kernel_rel" == *-rpi* ]]; then
        : # RPi: мета linux-headers-rpi-{2712,v8} уже добавлена в packages выше.
    elif [[ "${OS_ID:-ubuntu}" == "ubuntu" ]]; then
        # Ubuntu uname -r формат: 6.8.0-49-generic / 6.8.0-1009-aws / ...
        local flavor="${kernel_rel##*-}"
        if [[ -n "$flavor" && "$flavor" != "$kernel_rel" ]]; then
            meta_candidates+=("linux-headers-${flavor}")
        fi
        meta_candidates+=("linux-headers-generic")
    elif [[ "${OS_ID:-}" == "debian" && -n "$arch_meta" ]]; then
        # Debian: обычное ядро 6.12.85+deb13-amd64, cloud — 6.12.85+deb13-cloud-amd64.
        [[ "$kernel_rel" == *-cloud-* ]] \
            && meta_candidates+=("linux-headers-cloud-${arch_meta}")
        meta_candidates+=("linux-headers-${arch_meta}")
    fi
    local meta meta_installed=0
    for meta in "${meta_candidates[@]}"; do
        if dpkg-query -W -f='${Status}' "$meta" 2>/dev/null \
                | grep -q 'install ok installed'; then
            log "$meta уже установлен (auto-tracking ядерных обновлений)."
            meta_installed=1
            break
        fi
        log "Установка мета-пакета $meta..."
        if DEBIAN_FRONTEND=noninteractive apt -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold install -y "$meta" 2>/dev/null; then
            log "$meta установлен."
            meta_installed=1
            break
        fi
        log_warn "Не удалось установить $meta — пробуем следующий вариант."
    done
    if [[ ${#meta_candidates[@]} -gt 0 && $meta_installed -eq 0 ]]; then
        _AWG_TODO=1 log_warn "Ни один meta-пакет kernel-headers не установлен - auto-rebuild при kernel upgrade может не работать. Частая причина - разовый сбой сети (apt в установщике не повторяет скачивание). После установки поставьте его вручную: apt-get install ${meta_candidates[0]}"
    fi

    _awg_deploy_ensure_units || true

    # DKMS статус
    log "Проверка статуса DKMS..."
    local dkms_stat
    dkms_stat=$(dkms status 2>&1)
    if ! echo "$dkms_stat" | grep -q 'amneziawg.*installed'; then
        log_warn "DKMS статус не OK."
        log_msg "WARN" "$dkms_stat"
    else
        log "DKMS статус OK."
    fi

    # Шаг 2 тоже ставит пакеты и тоже перезагружает машину, значит тот же
    # рубеж нужен и здесь.
    _boot_critical_guard

    log "Шаг 2 завершен."
    request_reboot 3
}

# Помощник amneziawg-ensure-module (v5.12.0+) и его обвязка. Две функции, потому
# что шаг 2 разворачивает помощник РАНЬШЕ установки пакетов (трек K: в нём
# единственная реализация правки исходника модуля под ядро 7.0 и сборки,
# установщик зовёт его режимами --prepare, --repair и --finish), а хук apt,
# logrotate и юнит - на прежнем месте, после пакетов. --repair-module зовёт обе.
_awg_deploy_ensure_helper() {
    # v5.12.0: standalone helper /usr/local/sbin/amneziawg-ensure-module
    # вызывается из apt hook (DPkg::Post-Invoke) и из Phase 4 systemd-юнита.
    # Helper самодостаточен — не source awg_common.sh, чтобы оставаться
    # рабочим даже после ручного перемещения /root/awg/.
    #
    # Развёртывание делается через staging-файл в той же FS, что и target,
    # с финальным `mv -f` — гарантирует atomic-подмену (cross-FS rename
    # = copy+remove, НЕ atomic). Стейджинг-файл начинается с точки —
    # apt и logrotate пропускают dotfiles при сканировании каталога.
    log "Развёртывание helper'а DKMS auto-repair..."
    mkdir -p /usr/local/sbin
    local _stage_helper=/usr/local/sbin/.amneziawg-ensure-module.new
    # Код записи проверяется, а файл - разбором и последней строкой: короткая
    # запись (ENOSPC) оставила бы обрезанный помощник, который на --version ещё
    # отвечает, а на остальных режимах падает.
    cat > "$_stage_helper" <<'AWG_ENSURE_HELPER_EOF' || { rm -f "$_stage_helper"; die "Не удалось записать helper amneziawg-ensure-module (места на диске нет?). Установленный helper не тронут."; }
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
        rm -f "$_stage_helper"; die "Записанный helper amneziawg-ensure-module неполный или повреждён (места на диске нет?). Установленный helper не тронут."
    fi
    chown root:root "$_stage_helper" 2>/dev/null || true
    chmod 0755 "$_stage_helper" \
        || { rm -f "$_stage_helper"; die "Не удалось chmod helper'а."; }
    mv -f "$_stage_helper" /usr/local/sbin/amneziawg-ensure-module \
        || { rm -f "$_stage_helper"; die "Не удалось развернуть helper amneziawg-ensure-module."; }
    log "Helper /usr/local/sbin/amneziawg-ensure-module развёрнут."
}

# Хук apt, logrotate и systemd-юнит помощника. Код 1, если юнит не удалось
# перечитать или включить (шаг 2 это только предупреждает, --repair-module
# считает ошибкой этапа).
_awg_deploy_ensure_units() {
    local _rc=0
    # v5.12.0: apt hook DPkg::Post-Invoke вызывает helper после kernel upgrade.
    mkdir -p /etc/apt/apt.conf.d
    local _stage_hook=/etc/apt/apt.conf.d/.99-amneziawg-post-kernel.new
    cat > "$_stage_hook" <<'AWG_APT_HOOK_EOF'
// amneziawg-installer (v5.12.0+): rebuild DKMS module after kernel upgrades.
// Generated by install_amneziawg.sh — do not edit; re-run the installer to refresh.
DPkg::Post-Invoke {"if [ -x /usr/local/sbin/amneziawg-ensure-module ]; then /usr/local/sbin/amneziawg-ensure-module --hook >>/var/log/amneziawg-ensure-module.log 2>&1 || true; fi";};
AWG_APT_HOOK_EOF
    chown root:root "$_stage_hook" 2>/dev/null || true
    chmod 0644 "$_stage_hook" \
        || { rm -f "$_stage_hook"; die "Не удалось chmod apt-hook."; }
    mv -f "$_stage_hook" /etc/apt/apt.conf.d/99-amneziawg-post-kernel \
        || { rm -f "$_stage_hook"; die "Не удалось развернуть apt-hook."; }
    log "Apt-hook 99-amneziawg-post-kernel установлен (auto-rebuild при apt upgrade ядра)."

    # v5.12.0: logrotate для /var/log/amneziawg-ensure-module.log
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
        || { rm -f "$_stage_logrotate"; die "Не удалось chmod logrotate-конфиг."; }
    mv -f "$_stage_logrotate" /etc/logrotate.d/amneziawg-ensure-module \
        || { rm -f "$_stage_logrotate"; die "Не удалось развернуть logrotate-конфиг."; }
    log "Logrotate-конфиг /etc/logrotate.d/amneziawg-ensure-module установлен (weekly, rotate 4)."

    # v5.12.0 Phase 4: systemd unit гарантирует, что модуль ядра построен
    # и загружен ДО старта awg-quick@awg0 на каждом boot. Type=oneshot +
    # RemainAfterExit=yes + Before=awg-quick@awg0.service — стандартный
    # pre-load pattern (после kernel upgrade DKMS пересборка может
    # понадобиться сразу при первом boot нового ядра).
    log "Развёртывание systemd-юнита amneziawg-ensure-module.service..."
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
        || { rm -f "$_stage_unit"; die "Не удалось chmod systemd unit."; }
    mv -f "$_stage_unit" /etc/systemd/system/amneziawg-ensure-module.service \
        || { rm -f "$_stage_unit"; die "Не удалось развернуть systemd unit."; }
    if ! systemctl daemon-reload; then
        log_warn "systemctl daemon-reload завершился с ошибкой — unit может не активироваться до перезагрузки."
        _rc=1
    fi
    if ! systemctl enable amneziawg-ensure-module.service; then
        log_warn "Не удалось enable amneziawg-ensure-module.service — boot-time auto-rebuild не будет срабатывать."
        _rc=1
    fi
    if [[ "$_rc" -eq 0 ]]; then
        log "Systemd-юнит amneziawg-ensure-module.service установлен и enabled (Before=awg-quick@awg0)."
    fi
    return "$_rc"
}

# _awg_deploy_ipopts_guard : защита от CVE-2026-98432 (use-after-free в ядре при
# разборе TCP SYN с IP-опциями; на сервере всегда слушает sshd). Правило в
# таблице raw отбрасывает входящие IPv4 TCP-пакеты с IP-опциями (длина
# заголовка больше 5 слов) - то же правило, что ставит приложение Amnezia.
# Легитимного TCP с IP-опциями в интернете практически нет. Таблицу raw UFW не
# сбрасывает (ни reload, ни disable), поэтому правило живёт отдельно от него, а
# после перезагрузки его возвращает юнит amneziawg-ipopts-guard.service. Ставит
# шаг 4 и режим --ipopts-guard. 0 - правило стоит и юнит включён, 1 - нет
# (причина в предупреждении).
_awg_deploy_ipopts_guard() {
    local _h=/usr/local/sbin/amneziawg-ipopts-guard
    local _u=/etc/systemd/system/amneziawg-ipopts-guard.service
    local _sh=/usr/local/sbin/.amneziawg-ipopts-guard.new
    local _su=/etc/systemd/system/.amneziawg-ipopts-guard.service.new
    if ! command -v iptables >/dev/null 2>&1; then
        log_warn "Защита от CVE-2026-98432 не поставлена: нет iptables. Поставьте пакет iptables и запустите установщик с --ipopts-guard."
        return 1
    fi
    if ! mkdir -p /usr/local/sbin /etc/systemd/system; then
        log_warn "Защита от CVE-2026-98432 не поставлена: не удалось создать каталоги для amneziawg-ipopts-guard."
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
        rm -f "$_sh"; log_warn "Защита от CVE-2026-98432 не поставлена: не удалось записать $_h."; return 1
    fi
    if ! sh -n "$_sh" || ! chmod 0755 "$_sh" || ! mv -f "$_sh" "$_h"; then
        rm -f "$_sh"; log_warn "Защита от CVE-2026-98432 не поставлена: не удалось развернуть $_h."; return 1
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
        rm -f "$_su"; log_warn "Защита от CVE-2026-98432 не поставлена: не удалось записать $_u."; return 1
    fi
    if ! chmod 0644 "$_su" || ! mv -f "$_su" "$_u"; then
        rm -f "$_su"; log_warn "Защита от CVE-2026-98432 не поставлена: не удалось развернуть $_u."; return 1
    fi
    if ! systemctl daemon-reload || ! systemctl enable amneziawg-ipopts-guard.service; then
        log_warn "Защита от CVE-2026-98432 не поставлена или не обновлена: systemd не принял юнит amneziawg-ipopts-guard.service (daemon-reload или enable)."
        return 1
    fi
    # Не restart: он снял бы правило (ExecStop) до новой вставки, и на это
    # время сервер остался бы без защиты. Работающему юниту хватает свежего
    # помощника со start: если правило стоит, тот ничего не меняет.
    if systemctl is-active --quiet amneziawg-ipopts-guard.service; then
        "$_h" start || true
    else
        systemctl start amneziawg-ipopts-guard.service || true
    fi
    local _st=0
    "$_h" status || _st=$?
    if [[ "$_st" -eq 1 ]]; then
        # Включённый юнит, который не может поставить правило, падал бы на
        # каждой загрузке и держал бы систему в состоянии degraded.
        if systemctl disable amneziawg-ipopts-guard.service >/dev/null 2>&1; then
            systemctl reset-failed amneziawg-ipopts-guard.service >/dev/null 2>&1 || true
            log_warn "Защита от CVE-2026-98432: правило не встало (amneziawg-ipopts-guard status), юнит выключен. Причина: journalctl -u amneziawg-ipopts-guard.service"
        else
            _AWG_TODO=1 log_warn "Защита от CVE-2026-98432: правило не встало, а выключить юнит не удалось: sudo systemctl disable amneziawg-ipopts-guard.service. Причина: journalctl -u amneziawg-ipopts-guard.service"
        fi
        return 1
    elif [[ "$_st" -ne 0 ]]; then
        # «Не знаю» - не повод выключать юнит: правило может стоять, и
        # выключение сняло бы его после перезагрузки.
        log_warn "Защита от CVE-2026-98432: проверить правило не удалось (код $_st, сообщение iptables выше), юнит оставлен как есть. Повторите: sudo bash $0 --ipopts-guard"
        return 1
    fi
    log "Защита от CVE-2026-98432 стоит: TCP-пакеты с IP-опциями отбрасываются (юнит amneziawg-ipopts-guard.service)."
    return 0
}

# --ipopts-guard: защита от CVE-2026-98432 на уже установленном сервере без
# повторной установки. Ставит помощник, юнит и правило и выходит: машину
# состояний, apt, UFW и туннель не трогает. Работает и без установки AmneziaWG.
ipopts_guard_cmd() {
    if [[ "$(id -u)" -ne 0 ]]; then log_error "Запустите от root: sudo bash $0 --ipopts-guard"; exit 1; fi
    log "### Защита от CVE-2026-98432 (--ipopts-guard) ###"
    if _awg_deploy_ipopts_guard; then
        log "Готово. VPN и остальные настройки сервера не менялись. Проверка: sudo bash $MANAGE_SCRIPT_PATH check (или sudo /usr/local/sbin/amneziawg-ipopts-guard status, код 0 - правило стоит)"
        exit 0
    fi
    log_error "Защиту поставить не удалось, причина в строках выше."
    exit 1
}

# ==============================================================================
# ШАГ 3: Проверка модуля ядра
# ==============================================================================

# _awg31_step3_gate : гейт post для маркера 3.1 на шаге 3 (и на шаге 6, если
# шаг 3 в этом процессе не выполнялся). Пройден - AWG31_POST_OK=1 (присвоение
# здесь, в родительской оболочке: внутри $( ) оно бы потерялось). Блокер при
# невыбранном умолчании незавершённой установки - автооткат на 2.0; иначе die.
# Arg $1: «step6» запрещает автооткат (на шаге 6 понижения нет никогда).
_awg31_step3_gate() {
    local where="${1:-step3}" _awg31_blocker _awg31_rc
    _awg31_blocker=$(awg31_environment_blocker post); _awg31_rc=$?
    if [[ -z "$_awg31_blocker" && "$_awg31_rc" -eq 0 ]]; then
        AWG31_POST_OK=1
        log "Гейт окружения 3.1 (post) пройден."
        return 0
    fi
    log "Гейт окружения 3.1 (post): код причины '${_awg31_blocker:-нет}', код возврата ${_awg31_rc}."
    if [[ "$where" == step3 ]] && _awg31_post_fallback_allowed "$_awg31_blocker" "$_awg31_rc"; then
        _awg31_post_fallback "$_awg31_blocker"
        return 0
    fi
    # Существующая - если такой была на шаге 0 ИЛИ след шага 6 есть сейчас: для
    # неё --protocol=2.0 резолвер отвергнет, и совет обязан вести к удалению.
    local _tail="" _now=""
    _now=$(_awg_install_state "$([[ -f "$CONFIG_FILE" ]] && echo 1 || echo 0)" 2>/dev/null) || _now=1
    if [[ "${AWG_INSTALL_STATE_AT_START:-}" != 0 && "${AWG_INSTALL_STATE_AT_START:-}" != 2 ]] || [[ "$_now" != 2 ]]; then
        # Существующая: причина и лечение, удаление последним выходом; сбой самого
        # гейта (код возврата не 0, причина не названа) - не повод удалять.
        die "$(_awg31_existing_refusal "$_awg31_blocker" "$_awg31_rc")"
    fi
    _tail=" Ключи сервера и профили ещё не созданы, поэтому перейти на 2.0 можно без удаления: sudo bash $0 --protocol=2.0"
    if [[ -n "$_awg31_blocker" ]]; then
        die "$(_awg31_blocker_message "$_awg31_blocker")${_tail}"
    fi
    # Тот же fail-closed, что и на шаге 0: молчание сорвавшегося гейта не
    # является разрешением.
    die "Гейт окружения не смог проверить инструменты и модуль для профиля AmneziaWG 3.1 (код возврата ${_awg31_rc}, причина не названа). Установка остановлена: не зная ответа, третью линию не выпускаем.${_tail}"
}

# Серийный номер сертификата в одном виде: без двоеточий, заглавными, без
# ведущих нулей (modinfo печатает байты через двоеточие, openssl - число).
_awg_serial_norm() { tr -d ':[:space:]' | tr 'a-f' 'A-F' | sed 's/^0*//'; }
# Серийный номер сертификата из файла: DER (так DKMS пишет mok.pub), иначе PEM.
# Не прочитался или пустой - код 1.
_awg_cert_serial() {
    local s
    command -v openssl >/dev/null 2>&1 || return 1
    s=$(openssl x509 -inform DER -in "$1" -noout -serial 2>/dev/null) \
        || s=$(openssl x509 -inform PEM -in "$1" -noout -serial 2>/dev/null) || return 1
    s=$(printf '%s' "${s#serial=}" | _awg_serial_norm)
    [[ -n "$s" ]] || return 1
    printf '%s' "$s"
}

# Подсказка к отказу modprobe по его собственным словам (#403). Под Secure Boot
# ядро с принудительной проверкой подписи отвечает "Key was rejected by service"
# и на неподписанный модуль, и на модуль с незарегистрированным ключом, поэтому
# по словам их не различить: подпись проверяем сами (modinfo -F signer). Пусто -
# модуль не подписан, регистрация ключа не поможет; не удалось спросить - даём оба
# выхода. Есть ли подпись, решает sig_id (он есть у любой подписи), а signer нужен
# только для текста: kmod без libcrypto его не показывает. "Required key not
# available" выдавали ядра до 5.4, "Operation not permitted" - lockdown; на него
# подсказку даём,
# только если mokutil подтверждает включённый Secure Boot: EPERM бывает и не от него.
# Ключ DKMS на Debian лежит в /var/lib/dkms/mok.pub, на Ubuntu в
# /var/lib/shim-signed/mok/MOK.der; путь называем, только если файл есть.
# Остальные отказы подсказки не получают. AWG_SB_ROOT - только для тестов (bats).
_awg_modprobe_hint() {
    local out="${1:-}" root="${AWG_SB_ROOT:-}" key="" signer="" sb=""
    local tail=" Затем запустите установщик ещё раз той же командой: он продолжит с шага 3."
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
        printf '%s' " Ядро не пропустило модуль: так бывает при включённом Secure Boot (проверка: mokutil --sb-state). Выключите Secure Boot в настройках UEFI либо зарегистрируйте в MOK ключ, которым подписан модуль (подписан ли он: modinfo -F signer amneziawg).$tail"
        return 0
    fi
    if [[ -z "$sigid" ]]; then
        printf '%s' " Модуль не подписан (modinfo -F signer amneziawg ничего не выводит), а при включённом Secure Boot ядро пропускает только подписанные (проверка: mokutil --sb-state). Регистрация ключа тут не поможет: выключите Secure Boot в настройках UEFI либо настройте подпись модулей в DKMS и пересоберите модуль.$tail"
        return 0
    fi
    signer=$(modinfo -F signer amneziawg 2>/dev/null) || signer=""
    signer="${signer:+ «${signer}»}"
    # Файл ключа на диске сверяется с подписью модуля по серийному номеру
    # сертификата (sig_key у modinfo). Совпал - точная команда для этого файла;
    # все прочитались и ни один не совпал - отдельное сообщение «ключ на диске
    # другой» без команды, только номер подписи для поиска нужного сертификата;
    # сверить нечем (нет sig_key, openssl не прочитал файл) - команда с оговоркой,
    # и называется в ней непрочитанный файл, а не тот, что уже не совпал; без
    # sig_key опровергнуть нечего, и тогда берётся файл, который прочитался.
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
    local how=" (попросит придумать пароль), перезагрузка, на синем экране MOK Manager выберите Enroll MOK и введите этот пароль. Экран виден только на мониторе машины или в консоли хостера, по ssh этот шаг не пройти."
    local head=" Модуль подписан ключом${signer}, но ядро этому ключу не доверяет: он не зарегистрирован в MOK, а Secure Boot включён (проверка: mokutil --sb-state)."
    local check="${unread:-$readable}"
    [[ -n "$want" ]] || check="${readable:-$unread}"
    if [[ -n "$key" ]]; then
        # mokutil --import принимает только DER: ключ в PEM сначала переводится.
        local imp="$key" conv=""
        if ! openssl x509 -inform DER -in "$root$key" -noout >/dev/null 2>&1; then
            imp=/root/dkms-mok.der
            conv="sudo openssl x509 -in $key -outform DER -out $imp && "
        fi
        printf '%s' "$head Выключите Secure Boot в настройках UEFI либо зарегистрируйте ключ DKMS: ${conv}sudo mokutil --import $imp${how}$tail"
    elif [[ -n "$want" && -n "$readable" && -z "$unread" ]]; then
        printf '%s' "$head Ключ DKMS на диске - другой, не тот, которым подписан модуль, поэтому его регистрация не поможет. Выключите Secure Boot в настройках UEFI либо зарегистрируйте в MOK сертификат того ключа, которым подписан модуль (его серийный номер: modinfo -F sig_key amneziawg).$tail"
    elif [[ -n "$check" ]]; then
        # Формат файла известен, только если он прочитался (без sig_key сверять
        # не с чем): PEM переводится в DER так же, как в ветке совпадения.
        local imp="$check" conv="" inform="-inform DER " pemhint=" (для файла в PEM - без -inform DER)"
        if [[ -n "$readable" && "$check" == "$readable" ]] && ! openssl x509 -inform DER -in "$root$check" -noout >/dev/null 2>&1; then
            imp=/root/dkms-mok.der
            conv="sudo openssl x509 -in $check -outform DER -out $imp && "
            inform="" pemhint=""
        fi
        printf '%s' "$head Выключите Secure Boot в настройках UEFI либо зарегистрируйте ключ DKMS: ${conv}sudo mokutil --import $imp${how} Сверить этот файл с подписью модуля не удалось, поэтому до регистрации проверьте, что номер из openssl x509 ${inform}-in $check -noout -serial совпадает с modinfo -F sig_key amneziawg${pemhint}: чужой ключ расширит доверие ядра, а модуль так и не загрузится.$tail"
    else
        printf '%s' "$head Выключите Secure Boot в настройках UEFI либо зарегистрируйте этот ключ в MOK (mokutil --import).$tail"
    fi
}

step3_check_module() {
    update_state 3
    log "### ШАГ 3: Проверка модуля ядра ###"
    sleep 2

    if ! lsmod | grep -q -w amneziawg; then
        log "Модуль не загружен. Загрузка..."
        local mout=""
        if ! mout=$(LC_ALL=C modprobe amneziawg 2>&1); then
            die "Ошибка modprobe amneziawg${mout:+: ${mout//$'\n'/ }}.$(_awg_modprobe_hint "$mout")"
        fi
        [[ -n "$mout" ]] && log_warn "modprobe: ${mout//$'\n'/ }"
        log "Модуль загружен."
        local mf="/etc/modules-load.d/amneziawg.conf"
        mkdir -p "$(dirname "$mf")"
        if ! grep -qxF 'amneziawg' "$mf" 2>/dev/null; then
            echo "amneziawg" > "$mf" || log_warn "Ошибка записи $mf"
            log "Добавлено в $mf."
        fi
    else
        log "Модуль amneziawg загружен."
    fi

    log "Информация о модуле:"
    modinfo amneziawg | grep -E "filename|version|vermagic|srcversion" | while IFS= read -r line; do
        log "  $line"
    done

    local cv kr
    cv=$(modinfo amneziawg 2>/dev/null | awk '/^vermagic:/{print $2}')
    if [[ -z "$cv" ]]; then
        die "Не удалось прочитать vermagic модуля amneziawg. Проверьте: modprobe amneziawg && modinfo amneziawg"
    fi
    kr=$(uname -r)
    if [[ "$cv" != "$kr" ]]; then
        log_warn "VerMagic НЕ совпадает: Модуль($cv) != Ядро($kr)!"
    else
        log "VerMagic совпадает."
    fi

    # Проверка версии awg
    if command -v awg &>/dev/null; then
        local awg_ver
        awg_ver=$(awg --version 2>/dev/null || echo "неизвестна")
        log "Версия awg: $awg_ver"
    else
        log_warn "Команда awg не найдена!"
    fi

    # ── Гейт окружения, стадия post ──────────────────────────────────────────
    # Здесь спрашивается то, чего на шаге 0 знать было нельзя: понимают ли
    # ПРИЕХАВШИЕ инструменты и загруженный модуль параметры третьей линии. Между шагами 0 и 3 две
    # перезагрузки, поэтому поколение берётся из маркера, прочитанного заново с
    # диска, а не из памяти прошлого запуска.
    #
    # ⚠️ Дефолт 2.0 здесь - единственное место, где отсутствие значения
    # читается как ответ, и это безопасно по двум причинам сразу: шаг 0
    # (initialize_setup, один раз на процесс, перед первым шагом) либо
    # выставляет маркер, либо умирает, так что пустым он сюда не доходит; а если
    # бы дошёл, ошибка увела бы в 2.0, то есть в поколение, которое работает
    # везде. Обратный дефолт был бы разрешением. Отмечено ревью PR гейта.
    if [[ "${AWG_PROTOCOL:-2.0}" == "3.1" ]]; then
        _awg31_step3_gate
    elif [[ -n "${AWG_PROTOCOL_FALLBACK:-}" ]]; then
        # Записанный автооткат (с шага 0 или с шага 3 прошлого запуска)
        # сохранил набор 2.0, а модуль и инструменты могли смениться. Тот же набор (без перегенерации) проверяется
        # на временном интерфейсе ДО шага 6: иначе непринятые H-диапазоны или
        # I1 всплыли бы только на старте сервиса, когда ключи сервера уже
        # закрепили поколение. Явный --protocol=2.0 стирает причину, и тогда
        # проверки нет - как у любой явно выбранной 2.0. Вето по состоянию тут НЕ действует: оно
        # запрещает понижение, а не проверку, и установка, которую шаг 0
        # счёл существующей (например, из-за сбоя ip), тоже проверяется.
        local _crc=0
        awg20_candidate_support || _crc=$?
        (( _crc == 2 )) && _awg20_candidate_stale_die
        if (( _crc != 0 )); then
            die "Установка автоматически перешла на AmneziaWG 2.0 ($(_awg31_fallback_reason "$AWG_PROTOCOL_FALLBACK")), но набор параметров 2.0 модуль не принял или вернул не теми значениями. Установка остановлена до шага 4. Запустите с --verbose, чтобы увидеть, на чём остановилась проба, и проверьте модуль: modprobe amneziawg; dkms status."
        fi
        log "Набор параметров 2.0 (автооткат: ${AWG_PROTOCOL_FALLBACK}) проверен на временном интерфейсе."
    fi

    log "Шаг 3 завершен."
    update_state 4
}

# ==============================================================================
# ШАГ 4: Настройка фаервола
# ==============================================================================

step4_setup_firewall() {
    update_state 4
    if [[ "$NO_TWEAKS" -eq 0 ]]; then
        log "### ШАГ 4: Настройка фаервола UFW ###"
        install_packages ufw
        setup_improved_firewall || die "Ошибка настройки UFW."
        # Защита от CVE-2026-98432 установку не останавливает: VPN работает и
        # без неё, а поставить её позже можно отдельно.
        _awg_deploy_ipopts_guard || _AWG_TODO=1 log_warn "Установка продолжается без защиты от CVE-2026-98432. Поставить её позже: sudo bash $0 --ipopts-guard"
        log "Шаг 4 завершен."
    else
        log "### ШАГ 4: Пропуск настройки UFW (--no-tweaks) ###"
        _AWG_TODO=1 log_warn "С --no-tweaks защита от CVE-2026-98432 (правило против TCP-пакетов с IP-опциями) не ставится. Поставить её отдельно: sudo bash $0 --ipopts-guard"
    fi
    update_state 5
}

# ==============================================================================
# ШАГ 5: Скачивание скриптов (БЕЗ Python!)
# ==============================================================================

verify_sha256() {
    local file="$1" expected="$2" label="$3"
    # Пропускаем проверку если:
    # - SHA не установлен (RELEASE_PLACEHOLDER — ещё не выпущен release)
    # - AWG_BRANCH переопределён (тестовая ветка)
    if [[ "$expected" == "RELEASE_PLACEHOLDER" ]]; then
        log_debug "SHA256 для $label: пропуск (placeholder, до release)."
        return 0
    fi
    if [[ "${AWG_BRANCH}" != "v${SCRIPT_VERSION}" ]]; then
        log_warn "SHA256 для $label: проверка пропущена (AWG_BRANCH=${AWG_BRANCH} != v${SCRIPT_VERSION}). Файл не верифицирован."
        return 0
    fi
    local actual
    actual=$(sha256sum "$file" 2>/dev/null | awk '{print $1}')
    if [[ "$actual" != "$expected" ]]; then
        log_error "SHA256 $label НЕ совпадает!"
        log_error "  Ожидался: $expected"
        log_error "  Получен:  $actual"
        log_error "  Файл мог быть подменён. Скачайте installer заново с GitHub."
        return 1
    fi
    log_debug "SHA256 $label: OK ($actual)"
    return 0
}

# _secure_download <url> <target> <expected_sha256> <label>
# Atomic download:
#   1. curl → mktemp на том же FS, что и target;
#   2. verify_sha256 на temp (не на target, чтобы corrupt-файл не оказался
#      на целевом пути даже на долю секунды);
#   3. chmod 700 на temp;
#   4. mv -f temp → target (атомарный rename).
# Если любой шаг падает — temp удаляется, target не трогается.
_secure_download() {
    local url="$1" target="$2" expected_sha256="$3" label="$4"
    local tmp target_dir
    target_dir=$(dirname "$target")
    tmp=$(mktemp -p "$target_dir" ".${label//\//_}.tmp.XXXXXX") \
        || die "Не удалось создать временный файл для $label"
    if ! curl -fLso "$tmp" --max-time 60 --retry 2 "$url"; then
        rm -f "$tmp" 2>/dev/null
        die "Ошибка скачивания $label"
    fi
    if ! verify_sha256 "$tmp" "$expected_sha256" "$label"; then
        rm -f "$tmp" 2>/dev/null
        die "Целостность $label не подтверждена (SHA256 mismatch). Установка прервана."
    fi
    if ! chmod 700 "$tmp"; then
        rm -f "$tmp" 2>/dev/null
        die "Ошибка chmod $label"
    fi
    if ! mv -f "$tmp" "$target"; then
        rm -f "$tmp" 2>/dev/null
        die "Ошибка перемещения $label на целевой путь"
    fi
    log "$label скачан и верифицирован."
}

step5_download_scripts() {
    update_state 5
    log "### ШАГ 5: Скачивание скриптов управления ###"
    cd "$AWG_DIR" || die "Ошибка перехода в $AWG_DIR"

    log "Скачивание $COMMON_SCRIPT_PATH..."
    _secure_download "$COMMON_SCRIPT_URL" "$COMMON_SCRIPT_PATH" \
        "$COMMON_SCRIPT_SHA256" "awg_common.sh"

    log "Скачивание $MANAGE_SCRIPT_PATH..."
    _secure_download "$MANAGE_SCRIPT_URL" "$MANAGE_SCRIPT_PATH" \
        "$MANAGE_SCRIPT_SHA256" "manage_amneziawg.sh"

    log "Шаг 5 завершен."
    update_state 6
}

# ==============================================================================
# ШАГ 6: Генерация конфигураций (нативная, без awgcfg.py)
# ==============================================================================

# _step6_undo_31 <причина> <бэкап серверного конфига или пусто> <клиент>...
# Отказ шага 6 на установке 3.1 ПОСЛЕ перезаписи серверного конфига. Профиль 3.1
# годен только комплектом, поэтому половину не оставляем: файлы клиентов,
# созданных ЭТОЙ попыткой, удаляются, серверный конфиг возвращается из бэкапа, а
# на первой установке (бэкапа нет) удаляется. Остаются ключи сервера и
# server_hpk.key (в том числе созданные этой попыткой: повторный запуск шага 6
# возьмёт их же) и сам файл бэкапа.
# Конфиг возвращается через временный файл (awg_mktemp, свежее имя) и mv: копия,
# оборванная на середине, иначе оставила бы вместо конфига его обрывок.
# Итоговое сообщение говорит, удался ли откат: если хоть один его шаг сорвался,
# состояние папки не согласовано (например, конфиг не вернулся, а файлы клиентов
# уже удалены), и повторять установку без ручной проверки нельзя.
_step6_undo_31() {
    local why="$1" bak="$2" name tmp failed=0
    shift 2
    for name in "$@"; do
        if ! _remove_client_files "$name"; then
            log_error "Файлы клиента '$name' удалены не полностью: проверьте $AWG_DIR и $KEYS_DIR"
            failed=1
        fi
    done
    if [[ -n "$bak" ]]; then
        if ! { tmp=$(awg_mktemp "$(dirname "$SERVER_CONF_FILE")") && cp -p "$bak" "$tmp" && mv -f "$tmp" "$SERVER_CONF_FILE"; }; then
            [[ -n "${tmp:-}" ]] && rm -f "$tmp"
            log_error "Серверный конфиг не возвращён из бэкапа $bak: верните его вручную"
            failed=1
        fi
    elif ! rm -f "$SERVER_CONF_FILE"; then
        log_error "Серверный конфиг $SERVER_CONF_FILE не удалён: удалите его вручную"
        failed=1
    fi
    if (( failed )); then
        die "${why}: установка 3.1 остановлена, но откат выполнен НЕ полностью (ошибки выше). Проверьте $AWG_DIR и серверный конфиг вручную, прежде чем запускать установку снова."
    fi
    _awg_start_if_stopped_for_exit
    die "${why}: установка 3.1 отменена, файлы этой попытки убраны, ключи сервера оставлены для повторного запуска."
}

step6_generate_configs() {
    update_state 6
    log "### ШАГ 6: Генерация конфигураций AmneziaWG ${AWG_PROTOCOL:-2.0} ###"
    cd "$AWG_DIR" || die "Ошибка cd $AWG_DIR"

    # Подключаем общую библиотеку
    if [[ ! -f "$COMMON_SCRIPT_PATH" ]]; then
        die "awg_common.sh не найден. Шаг 5 не выполнен?"
    fi
    # shellcheck source=/dev/null
    source "$COMMON_SCRIPT_PATH"

    # CLIENT_DNS проверяем до создания клиентов. Шаг 0 проверил только набор символов,
    # а на пути 2.0 отказ generate_client даёт лишь предупреждение: опечатка вроде
    # '10.9.9.1,' оставила бы установку без клиентов по умолчанию почти молча.
    _check_loaded_library

    # Установка 3.1: профиль годен только комплектом. Инструменты для комплекта и
    # остатки файлов клиентов проверяются ДО первого изменения, в том числе до
    # генерации ключей сервера; ключ защиты заголовков, бэкап конфига и сам рендер
    # проверяются ниже, уже после неё. Клиенты по умолчанию, которые уже есть в
    # серверном конфиге, переносятся и не пересоздаются, значит их файлы - не
    # остатки; на остатки проверяются только те, кого эта попытка создаст. На 2.0
    # шаг идёт прежним путём, при нечитаемом маркере тоже (если ключа нет; с ключом
    # шаг останавливается на проверке ключа).
    local gen31=0 client_name new_clients=() created=()
    if [[ "$(_awg_generation_from_init "$CONFIG_FILE" 2>/dev/null)" == "3.1" ]]; then
        gen31=1
    fi
    for client_name in my_phone my_laptop; do
        grep -qxF "#_Name = ${client_name}" "$SERVER_CONF_FILE" 2>/dev/null || new_clients+=("$client_name")
    done
    if (( gen31 )); then
        # Профили 3.1 выдаются только после гейта post в ЭТОМ процессе. Без шага
        # 3 сюда приходит существующая установка (состояние 1) после отката блока
        # «параметры настройки -> шаг 4»; незавершённую (2) возврат на шаг 3
        # отправляет туда сам, и здесь для неё - вторая линия защиты.
        # Инструменты или модуль могли смениться между запусками, а проверка
        # комплекта ниже модуль не пробует. Понижения здесь нет никогда.
        if [[ "${AWG31_POST_OK:-0}" -ne 1 ]]; then
            log "Гейт post в этом запуске не выполнялся - проверка перед выдачей профилей 3.1."
            _awg31_step3_gate step6
        fi
        _awg31_require_client_tools || die "Установка 3.1 остановлена до изменений: не хватает инструментов для комплекта клиента."
        _awg31_refuse_client_leftovers "${new_clients[@]}" || die "Установка 3.1 остановлена до изменений: остались файлы прежних клиентов."
    fi

    # Создаём директорию для ключей
    mkdir -p "$KEYS_DIR" || die "Ошибка создания $KEYS_DIR"

    # Генерация серверных ключей (если ещё нет)
    if [[ ! -f "$AWG_DIR/server_private.key" ]]; then
        log "Генерация серверных ключей..."
        generate_server_keys || die "Ошибка генерации серверных ключей."
    else
        log "Серверные ключи уже существуют."
    fi

    # Ключ защиты заголовков: на первой установке 3.1 создаётся, при потерянном файле
    # восстанавливается из конфига, при расхождении установка останавливается ДО
    # перезаписи серверного конфига. На 2.0 без ключа проверка ничего не делает.
    awg_hpk_ensure install || die "Ключ защиты заголовков не согласован, серверный конфиг не перезаписан."

    # Бэкап существующего серверного конфига ДО перезаписи
    if [[ -f "$SERVER_CONF_FILE" ]]; then
        local s_bak
        s_bak="${SERVER_CONF_FILE}.bak-$(date +%F_%H%M%S)"
        if ! cp "$SERVER_CONF_FILE" "$s_bak"; then
            # Без бэкапа не переписываем ни на одном поколении: пиры рендер переносит
            # именно из него, и перезапись оставила бы живой конфиг без клиентов, а на
            # 3.1 откату ещё и не к чему вернуться.
            die "Ошибка бэкапа $s_bak: серверный конфиг без бэкапа не перезаписывается, иначе клиенты потеряют доступ. Проверьте место на диске и права, затем запустите установщик снова."
        fi
        log "Бэкап серверного конфига: $s_bak"
    fi

    # Создание серверного конфига AWG 2.0 с переносом ВСЕХ существующих
    # [Peer]-блоков из бэкапа ОДНОЙ атомарной записью (render_server_config
    # доклеивает пиры в temp ДО mv). Раньше append шёл ПОСЛЕ render отдельной
    # операцией: сбой в окне между ними оставлял живой конфиг без пиров, а
    # повторный запуск шага 6 бэкапил уже безпировый файл - все клиенты
    # терялись при --force reinstall (восстановление только вручную из
    # timestamped .bak).
    # C5-история (важно сохранить семантику): восстанавливаются ВСЕ блоки,
    # включая дефолтные my_phone/my_laptop - идемпотентный цикл ниже
    # пропускает уже существующие пиры, а guard в generate_client отвергает
    # повторное создание при наличии артефактов.
    log "Создание серверного конфига..."
    _awg_stop_if_exit_ip_changed
    render_server_config "${s_bak:-}" || { _awg_start_if_stopped_for_exit; die "Ошибка создания серверного конфига."; }
    if [[ -n "${s_bak:-}" && -f "$s_bak" ]] && grep -q '^\[Peer\]' "$s_bak" 2>/dev/null; then
        log "Существующие пиры восстановлены из бэкапа."
    fi

    # Генерация клиентов по умолчанию
    log "Создание клиентов по умолчанию..."
    for client_name in my_phone my_laptop; do
        if grep -qxF "#_Name = ${client_name}" "$SERVER_CONF_FILE" 2>/dev/null; then
            log "Клиент '$client_name' уже существует."
        else
            log "Создание клиента '$client_name'..."
            # Каждому клиенту свой PresharedKey: generate_client заменяет "auto"
            # сгенерированным значением, поэтому сброс на каждой итерации.
            # NO_PSK=1 (--no-psk) - без PSK, даже если CLIENT_PSK пришёл из окружения.
            if [[ "${NO_PSK:-0}" == "1" ]]; then
                unset CLIENT_PSK
            else
                export CLIENT_PSK="auto"
            fi
            if (( gen31 )); then
                # Отсутствие файлов доказано проверкой остатков только для new_clients.
                # Имя вне этого списка было в прежнем конфиге, но рендер его не
                # перенёс: создавать такого клиента значило бы потом удалить при
                # откате файлы, которые были до попытки.
                if [[ " ${new_clients[*]} " != *" $client_name "* ]]; then
                    _step6_undo_31 "Клиент '$client_name' был в прежнем серверном конфиге, но не перенесён в новый" "${s_bak:-}" "${created[@]}"
                fi
                created+=("$client_name")
                generate_client "$client_name" || _step6_undo_31 "Клиент '$client_name' не создан" "${s_bak:-}" "${created[@]}"
            else
                generate_client "$client_name" || log_warn "Ошибка создания клиента '$client_name'"
            fi
        fi
    done
    unset CLIENT_PSK

    # generate_client на 3.1 сам снимает НОВОГО клиента с неполным комплектом, но
    # перенесённых из прежнего конфига не касается, поэтому
    # комплект сверяется целиком у КАЖДОГО клиента по умолчанию в конфиге, а не
    # только у созданных сейчас: после шага 6, прерванного сигналом или сбоем, в
    # конфиге может оказаться клиент без файлов, и повтор принял бы его молча.
    if (( gen31 )); then
        for client_name in my_phone my_laptop; do
            grep -qxF "#_Name = ${client_name}" "$SERVER_CONF_FILE" 2>/dev/null || continue
            awg_client_artifacts_check "$client_name" && continue
            # Перенесённого клиента шаг 6 не пересоздаёт, поэтому повтор сам его не
            # исправит: сообщение называет выход.
            if [[ " ${created[*]} " == *" $client_name "* ]]; then
                _step6_undo_31 "Комплект клиента '$client_name' неполон" "${s_bak:-}" "${created[@]}"
            fi
            _step6_undo_31 "Комплект уже существующего клиента '$client_name' неполон, повторный запуск его не исправит: перевыпустите клиента (sudo bash $MANAGE_SCRIPT_PATH regen $client_name) или удалите его (sudo bash $MANAGE_SCRIPT_PATH remove $client_name)" "${s_bak:-}" "${created[@]}"
        done
    fi

    # Валидация конфига
    if (( gen31 )); then
        validate_awg_config || _step6_undo_31 "Валидация конфига не пройдена" "${s_bak:-}" "${created[@]}"
    else
        validate_awg_config || log_warn "Валидация конфига выявила проблемы."
    fi

    # Установка прав доступа
    secure_files

    local _cl_dir="$AWG_DIR"
    [[ "${CLIENTS_SUBDIR:-0}" == 1 ]] && _cl_dir="$AWG_DIR/clients"
    log "Конфигурационные файлы в $_cl_dir:"
    ls -la "$_cl_dir"/*.conf "$_cl_dir"/*.png 2>/dev/null | while IFS= read -r line; do
        log "  $line"
    done

    log "Шаг 6 завершен."
    update_state 7
}

# ==============================================================================
# ШАГ 7: Запуск сервиса
# ==============================================================================

step7_start_service() {
    update_state 7
    log "### ШАГ 7: Запуск сервиса и настройка безопасности ###"

    log "Включение и запуск awg-quick@awg0..."

    # Переключение изоляции on->off: PostDown нового конфига DROP-правило не
    # снимет (его там больше нет), а down-фаза restart работает уже с новым
    # конфигом на диске. Убираем stale-правила явно, циклом - при повторных
    # прерванных запусках их могло накопиться несколько (issue #178, паттерн
    # отложенной уборки как у PREV_AWG_PORT в #175).
    if [[ "${CLIENT_ISOLATION:-1}" -eq 0 ]]; then
        while iptables -D FORWARD -i awg0 -o awg0 -j DROP 2>/dev/null; do :; done
        while ip6tables -D FORWARD -i awg0 -o awg0 -j DROP 2>/dev/null; do :; done
    fi

    if systemctl is-active --quiet awg-quick@awg0; then
        log "Сервис уже активен — перезапуск для применения конфигурации..."
        systemctl enable awg-quick@awg0 || _AWG_TODO=1 log_warn "Не удалось enable awg-quick@awg0 - проверьте автозапуск вручную"
        systemctl restart awg-quick@awg0 || die "Ошибка restart awg-quick@awg0."
    else
        systemctl enable --now awg-quick@awg0 || die "Ошибка enable --now."
    fi
    # Сервис запущен шагом 7: отметка остановки для смены адреса выхода больше не нужна.
    _AWG_STOPPED_FOR_EXIT=0
    # Интерфейс только что поднят - фиксируем набор device-параметров, чтобы
    # управляющий скрипт с самого начала знал, что стоит на живом интерфейсе.
    # Без этого первое же обнаружение снятия сравнивать было бы не с чем.
    awg_record_device_params
    log "Сервис включен и запущен."

    log "Проверка статуса сервиса..."
    local _attempt
    for _attempt in 1 2 3 4 5; do
        sleep 1
        check_service_status 2>/dev/null && break
        [[ $_attempt -lt 5 ]] && log_debug "Ожидание запуска сервиса... (попытка $_attempt/5)"
    done
    check_service_status || die "Проверка статуса сервиса не пройдена."

    # Fail2Ban
    if [[ "$NO_TWEAKS" -eq 0 ]]; then
        setup_fail2ban
    else
        log "Пропуск Fail2Ban (--no-tweaks)."
    fi

    log "Шаг 7 успешно завершен."
    update_state 99
}

# ==============================================================================
# ШАГ 99: Завершение
# ==============================================================================

# _awg_generation_summary : строка поколения для итогового отчёта. Четыре
# случая: 3.1; 2.0 флагом; 2.0 автооткатом (с причиной); 2.0 существующей
# установки без происхождения (сделана до v6.0.0, «выбрана флагом» было бы
# неправдой).
_awg_generation_summary() {
    local p="${AWG_PROTOCOL:-2.0}" src="${AWG_PROTOCOL_SOURCE:-}" fb="${AWG_PROTOCOL_FALLBACK:-}"
    if [[ "$p" == "3.1" ]]; then
        case "$src" in
            explicit) printf '%s' "3.1 (выбрано флагом)" ;;
            default)  printf '%s' "3.1 (по умолчанию)" ;;
            *)        printf '%s' "3.1" ;;
        esac
    elif [[ -n "$fb" ]]; then
        printf '%s' "2.0 - автооткат: $(_awg31_fallback_reason "$fb")"
    elif [[ "$src" == explicit ]]; then
        printf '%s' "2.0 (выбрано флагом)"
    else
        printf '%s' "2.0 (существующая установка)"
    fi
}

step99_finish() {
    log "### ЗАВЕРШЕНИЕ УСТАНОВКИ ###"
    log "=============================================================================="
    log "Установка и настройка AmneziaWG ${AWG_PROTOCOL:-2.0} УСПЕШНО ЗАВЕРШЕНА!"
    log "Поколение протокола: $(_awg_generation_summary)"
    log "Порт VPN: ${AWG_PORT}/udp (сменить: sudo bash $MANAGE_SCRIPT_PATH port <номер>)"
    local _fin_cl_dir="$AWG_DIR"
    [[ "${CLIENTS_SUBDIR:-0}" == 1 ]] && _fin_cl_dir="$AWG_DIR/clients"
    log " "
    log "КЛИЕНТСКИЕ ФАЙЛЫ:"
    log "  Конфиги (.conf) и QR-коды (.png) в: $_fin_cl_dir"
    log "  Скопируйте их безопасным способом."
    log "  Пример (на вашем ПК):"
    log "    scp root@<IP_СЕРВЕРА>:$_fin_cl_dir/*.conf ./"
    log " "
    log "ПОЛЕЗНЫЕ КОМАНДЫ:"
    log "  sudo bash $MANAGE_SCRIPT_PATH help   # Управление клиентами"
    log "  systemctl status awg-quick@awg0      # Статус VPN"
    log "  awg show                              # Статус AmneziaWG"
    log "  ufw status verbose                    # Статус Firewall"
    log " "
    if [[ "${AWG_PROTOCOL:-2.0}" == "3.1" ]]; then
        log "ВАЖНО: профили третьей линии (3.1). Нужен клиент с поддержкой AmneziaWG 3.1"
        log "       (свежие AmneziaVPN, AmneziaWG, WG Tunnel; список - раздел «Какое поколение"
        log "       AmneziaWG понимает клиент»: https://github.com/bivlked/amneziawg-installer/blob/main/ADVANCED.md#client-gen-adv)."
        log "       Роутерам без поддержки 3.1 в прошивке и стабильному Hiddify нужен сервер 2.0."
        log "       Вернуться на 2.0: sudo bash $0 --uninstall (удалит сервер и профили 3.1, по умолчанию сохранив копию в бэкап),"
        log "       затем новая установка с --protocol=2.0 и новые профили для всех клиентов."
    else
        log "ВАЖНО: Для подключения используйте клиент Amnezia VPN >= 4.8.12.7"
        log "       с поддержкой протокола AWG 2.0"
    fi
    if [[ -n "${AWG_PROTOCOL_FALLBACK:-}" ]]; then
        log_warn "Сервер поставлен на 2.0 автоматически: $(_awg31_fallback_reason "$AWG_PROTOCOL_FALLBACK")."
    fi
    log " "
    cleanup_apt
    log " "

    # Финальные проверки
    if [[ -f "$CONFIG_FILE" ]]; then
        log "Файл настроек $CONFIG_FILE: OK"
    else
        log_error "Файл настроек $CONFIG_FILE ОТСУТСТВУЕТ!"
    fi

    # Удаление файла состояния
    log "Удаление файла состояния установки..."
    # Снимок защищаемых пакетов тоже уходит: он нужен между шагами, а пережив
    # установку, стал бы стареть. Устаревшее имя (пакет переименован сменой
    # выпуска) останавливало бы следующую установку без внятной причины.
    rm -f "$STATE_FILE" "${STATE_FILE}.lock" "$AWG_DIR/.boot_id_before_step2" \
          "$BOOT_CRITICAL_SNAPSHOT_FILE" || _AWG_TODO=1 log_warn "Не удалось удалить $STATE_FILE: пока он на месте, повторный запуск установщика выходит с кодом 1. Удалите его вручную: rm -f $STATE_FILE"
    _awg_todo_report
    rm -f "$AWG_TODO_FILE" 2>/dev/null || true
    log "Установка полностью завершена. Лог: $LOG_FILE"
    log "=============================================================================="
}

# ==============================================================================
# Основной цикл выполнения
# ==============================================================================

if [[ "$HELP" -eq 1 ]]; then show_help; fi
if [[ "$UNINSTALL" -eq 1 ]]; then step_uninstall; fi
if [[ "$DIAGNOSTIC" -eq 1 ]]; then create_diagnostic_report; exit 0; fi
if [[ "$VERBOSE" -eq 1 ]]; then set -x; fi
if [[ "$REPAIR_MODULE" -eq 1 ]]; then repair_module_cmd; fi
if [[ "$IPOPTS_GUARD" -eq 1 ]]; then ipopts_guard_cmd; fi

# v5.13.0: idempotency-страж — если AmneziaWG уже установлен и работает,
# повторный запуск даром тратит ~20 минут (Step 1 ещё раз настраивает sysctl/swap/BBR,
# `apt-get upgrade` может подтянуть новое ядро и заставить пользователя
# заново перезагружаться, Step 7 рестартит awg-quick@awg0 — handshake
# отваливаются на несколько секунд). Серверные ключи, пиры и параметры
# обфускации сохраняются при повторе, но без явного opt-in это поведение
# выглядит как «тихая переустановка». Защищаемся явным флагом.
# Поднимает ENV AWG_FORCE_REINSTALL=1 ровно так же, как CLI-флаг.
if [[ "${AWG_FORCE_REINSTALL:-0}" == "1" ]]; then
    FORCE_REINSTALL=1
fi
# Возобновление после перезагрузки, которую установщик запросил сам: --force
# прогоняет шаг 1, тот перезагружает машину (состояние 2, после шага 2 - 3), и
# после перезагрузки сервис снова работает. Без этого исключения возобновление
# без флага упиралось в защиту, выходило с кодом 0 и оставляло шаги 2-7
# невыполненными. Только 2 и 3: застрявшие 7 и 99, пустой и испорченный файл
# состояния защиту не обходят, иначе живой сервер молча пошёл бы заново.
_resume_state=""
[[ -f "$STATE_FILE" ]] && _resume_state=$(cat "$STATE_FILE" 2>/dev/null)
if [[ "$FORCE_REINSTALL" -ne 1 ]] && [[ "$_resume_state" != 2 && "$_resume_state" != 3 ]] && [[ -f "$SERVER_CONF_FILE" ]] \
   && systemctl is-active --quiet awg-quick@awg0 2>/dev/null; then
    log_error "AmneziaWG уже установлен и запущен."
    # Что сделает --force, зависит от файла состояния: он не сбрасывается, и
    # initialize_setup продолжает с сохранённого шага; при шаге выше 4 параметры
    # настройки (--port, --preset и другие) откатывают его к шагу 4. Общее
    # «переустановка прогонит шаги 1 и 7» верно только без файла состояния.
    if [[ "$_resume_state" =~ ^([1-7]|99)$ ]]; then
        log_error "Прошлый запуск не завершился: в $STATE_FILE шаг $_resume_state."
        if [[ "$_resume_state" == 99 ]]; then
            log_error "С --force (или AWG_FORCE_REINSTALL=1) выполнится только завершение установки, а с параметрами настройки (--port, --preset и другие) - шаги с 4-го."
        elif (( _resume_state > 4 )); then
            log_error "С --force (или AWG_FORCE_REINSTALL=1) установка продолжится с шага $_resume_state, а с параметрами настройки (--port, --preset и другие) - с шага 4."
        else
            log_error "С --force (или AWG_FORCE_REINSTALL=1) установка продолжится с шага $_resume_state."
        fi
    elif [[ -n "$_resume_state" ]]; then
        log_error "В $STATE_FILE значение '${_resume_state:0:40}', которое установщик не пишет: файл повреждён. Проверьте его, прежде чем запускать с --force."
    elif [[ -e "$STATE_FILE" || -L "$STATE_FILE" ]]; then
        log_error "Файл $STATE_FILE пуст или не читается: он повреждён или прошлый запуск оборвался. Проверьте его, прежде чем запускать с --force."
    else
        log_error "Чтобы переустановить - добавьте --force (или AWG_FORCE_REINSTALL=1)."
        log_error "ВНИМАНИЕ: переустановка снова прогонит шаги 1 (sysctl/swap/BBR) и 7 (рестарт сервиса)."
    fi
    log_error "Параметры обфускации (Jc/Jmin/Jmax/H1-H4/I1) сохранятся, ЕСЛИ не передавать"
    log_error "--preset/--jc/--jmin/--jmax (эти флаги перегенерируют весь набор - все"
    log_error "выданные клиентские конфиги придётся перевыпустить через regen); --no-cps убирает I1."
    log_error "Для управления клиентами:  sudo bash $MANAGE_SCRIPT_PATH help"
    log_error "Для полного удаления:      sudo bash $0 --uninstall"
    # Запрет повторов apt от оборванного запуска сюда не доходит до снятия.
    if [[ -e "$APT_NORETRY_CONF" ]]; then
        log_warn "Остался $APT_NORETRY_CONF от оборванного запуска: apt на этой машине не повторяет скачивание. Если установщик сейчас не работает, удалите его: rm -f $APT_NORETRY_CONF"
    fi
    # Код 0 - только для законченной установки: так его читает система
    # автоматизации (--no-reboot). Законченная установка свой файл состояния
    # удаляет, поэтому любой оставшийся (недоделанный шаг, пустой или
    # испорченный) - код 1.
    [[ ! -e "$STATE_FILE" && ! -L "$STATE_FILE" ]] || exit 1
    exit 0
fi

initialize_setup
# До первого скачивания пакетов этого запуска (cleanup_system в шаге 1, а при
# возобновлении - шаги 2-7): CVE-2026-109518.
_apt_noretry_enable

while (( current_step < 99 )); do
    log "Выполнение шага $current_step..."
    case $current_step in
        1) step1_update_and_optimize ;;
        2) step2_install_amnezia ;;
        3) step3_check_module; current_step=4 ;;
        4) step4_setup_firewall; current_step=5 ;;
        5) step5_download_scripts; current_step=6 ;;
        6) step6_generate_configs; current_step=7 ;;
        7) step7_start_service; current_step=99 ;;
        *) die "Ошибка: Неизвестный шаг $current_step." ;;
    esac
done

if (( current_step == 99 )); then step99_finish; fi
exit 0
