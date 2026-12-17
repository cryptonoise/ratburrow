#!/usr/bin/env bash
# rbcheker.sh — сквозная диагностика цепочки: клиент → RELAY → BACKEND → интернет и обратно.
# Работает на macOS, Linux и Windows (Git Bash). Отчёт выводится в консоль и сохраняется в папку «Загрузки» (rbcheker_дата_время.txt).
#   cd / && curl -fsSL https://raw.githubusercontent.com/cryptonoise/ratburrow/refs/heads/main/rbcheker.sh | sudo bash
#   Windows (Git Bash, без sudo): curl -fsSL <та же ссылка> | bash
# Совместимость: bash 3.2 (стандартный на macOS), без ассоциативных массивов.

# Если каталог, из которого запущен скрипт, удалён или недоступен, дочерние команды
# наследуют невалидный cwd и Bash печатает повторяющиеся getcwd/job-working-directory.
# В этом случае переходим в /; при нормальном cwd исходный каталог не меняется.
if ! (pwd -P >/dev/null 2>&1); then
  cd / 2>/dev/null || { echo "не удалось перейти в доступный рабочий каталог"; exit 1; }
fi

# При запуске «curl | bash» stdin — сам скрипт: любая команда, читающая stdin (ssh), съедала остаток, и итог не печатался.
# Поэтому остаток сохраняется во временный файл и запускается оттуда.
if [ ! -t 0 ] && [ -z "${RB_SELF:-}" ]; then
  RB_SELF=$(mktemp /tmp/rbcheker.run.XXXXXX) && cat >"$RB_SELF" && export RB_SELF && exec bash "$RB_SELF" "$@"
fi
[ -n "${RB_SELF:-}" ] && rm -f "$RB_SELF"

RB_VERSION="3.6"
set -o pipefail

case "$(uname -s)" in
  Darwin) PLAT=mac ;;
  MINGW* | MSYS* | CYGWIN*) PLAT=win ;;
  *) PLAT=linux ;;
esac
IS_ROOT=0; [ "$(id -u)" -eq 0 ] && IS_ROOT=1
[ $PLAT = win ] && export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
[ $PLAT = mac ] && export PATH="$PATH:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin"
if locale -a 2>/dev/null | grep -qix 'C.UTF-8'; then export LC_ALL=C.UTF-8
elif locale -a 2>/dev/null | grep -qi '^en_US.utf-\?8$'; then export LC_ALL=en_US.UTF-8
else export LC_ALL=C; fi

# ───────────────────────── параметры ─────────────────────────
RELAY_IP=""; BACKEND_IP=""; DOMAIN=""; RELAY_PORT=1119; BACKEND_PORT=1119
SPEED=1; REMOTE=1
COUNT=100; PING_I=0.2; MTR_COUNT=150; PROBES=60; XFER_SEC=7; BIG_COUNT=50
case $PLAT in
  mac) PING_W=2000; PING_DF="-D"; [ $IS_ROOT -eq 0 ] && { PING_I=1; COUNT=30; BIG_COUNT=20; } ;;
  win) PING_I=1; COUNT=40; BIG_COUNT=20 ;;
  *) PING_W=2; PING_DF="-M do" ;;
esac

TMO=""; have() { command -v "$1" >/dev/null 2>&1; }
have timeout && TMO="timeout"; have gtimeout && TMO="gtimeout"

# ───────────────────────── оформление ─────────────────────────
# «это терминал» определяется один раз: внутри $(...) и после перенаправления вывода [ -t 1 ] всегда ложно
IS_TTY=0; [ -t 1 ] && IS_TTY=1
if [ $IS_TTY -eq 1 ]; then
  B=$'\033[1m'; D=$'\033[2m'; R=$'\033[0m'; RED=$'\033[31m'; GRN=$'\033[32m'; YLW=$'\033[33m'; CYN=$'\033[36m'
  BRED=$'\033[1;31m'; BYLW=$'\033[1;33m'; BGRN=$'\033[1;32m'; BCYN=$'\033[1;96m'
  # чипы и плашки на сплошном фоне: одинаково видны на светлой и тёмной теме терминала
  CH_OK=$'\033[1;38;5;16;48;5;42m'; CH_WARN=$'\033[1;38;5;16;48;5;220m'; CH_BAD=$'\033[1;38;5;231;48;5;196m'; CH_INFO=$'\033[1;38;5;231;48;5;33m'
  PL_N=$'\033[1;38;5;231;48;5;201m'; PL_T=$'\033[1;38;5;231;48;5;27m'; ACC=$'\033[1;38;5;39m'
else
  B=""; D=""; R=""; RED=""; GRN=""; YLW=""; CYN=""; BRED=""; BYLW=""; BGRN=""; BCYN=""
  CH_OK=""; CH_WARN=""; CH_BAD=""; CH_INFO=""; PL_N=""; PL_T=""; ACC=""
fi
FRAMES=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏)
GRAD=(39 45 51 50 49 48 78 114 150 186 222 216 210 204 198 199 165 129 93 63)

grad_text() {
  local s="$1" i n=${#1} out=""
  if [ $IS_TTY -ne 1 ]; then printf '%s' "$s"; return; fi
  for ((i = 0; i < n; i++)); do out+=$'\033[38;5;'"${GRAD[i * ${#GRAD[@]} / n]}"'m'"${s:i:1}"; done
  printf '%s%s' "$out" "$R"
}
# цветной чип: chip ok|warn|bad|info текст
chip() {
  local k=$1 c; shift
  case $k in ok) c=$CH_OK ;; warn) c=$CH_WARN ;; bad) c=$CH_BAD ;; *) c=$CH_INFO ;; esac
  if [ $IS_TTY -eq 1 ]; then printf '%s %s %s' "$c" "$*" "$R"; else printf '[%s]' "$*"; fi
}
sevchip() { case $1 in 2) chip bad ПРОБЛЕМА ;; 1) chip warn ВНИМАНИЕ ;; *) chip ok ОК ;; esac; }
# дополнение пробелами до ширины w по числу символов (printf %-Ns считает байты и сбивает кириллицу)
# длина в символах: считаются байты минус «хвостовые» байты UTF-8 (0x80–0xBF); ${#var} на macOS даёт байты и сбивает выравнивание кириллицы
clen() { printf '%s' "$1" | LC_ALL=C tr -d '\200-\277' | wc -c | tr -d ' '; }
padc() { local t="$1" w="$2" n; n=$(clen "$1"); if [ "$n" -lt "$w" ]; then printf '%s%*s' "$t" $((w - n)) ""; else printf '%s' "$t"; fi; }
# подсказка и ввод при перенаправленном выводе: промпт идёт прямо в терминал
ptty() { printf "$@" >&3; }

TMPD=$(mktemp -d /tmp/rbcheker.XXXXXX) || { echo "не удалось создать временный каталог"; exit 1; }
AGENT_PID=""
exec 3>&1
RAW="$TMPD/report.raw"; REPORT_OK=0; REPORT_DONE=0; REPORT_PATH=""; AWK_PID=""
# Весь вывод идёт через awk: обычные строки на экран и в файл, строки с префиксом \001 только в файл (сырой вывод команд).
report_start() {
  : >"$RAW"
  mkfifo "$TMPD/out.fifo" 2>/dev/null || return 0
  awk -v raw="$RAW" '{ c = substr($0, 1, 1); if (c == "\001") { print substr($0, 2) >> raw; fflush(raw) } else if (c == "\002") { print substr($0, 2); fflush() } else { print; fflush(); print >> raw; fflush(raw) } }' <"$TMPD/out.fifo" >&3 &
  AWK_PID=$!
  exec >"$TMPD/out.fifo"
  REPORT_OK=1
}
rawo() { if [ "$REPORT_OK" = 1 ]; then awk '{ print "\001" $0 }'; else cat >/dev/null; fi; }
# строки только для экрана: в файле отчёта они уже есть в сыром выводе
scro() { if [ "$REPORT_OK" = 1 ]; then awk '{ print "\002" $0 }'; else cat; fi; }
report_dir() {
  local uh d; uh=$(user_home)
  if [ $PLAT = win ] && [ -n "${USERPROFILE:-}" ] && have cygpath; then d="$(cygpath -u "$USERPROFILE")/Downloads"; else d="$uh/Downloads"; fi
  [ -d "$d" ] || mkdir -p "$d" 2>/dev/null || d="$uh"
  echo "$d"
}
finish_report() {
  [ "$REPORT_DONE" = 1 ] && return 0
  REPORT_DONE=1
  [ "$REPORT_OK" = 1 ] || return 0
  exec >&-
  [ -n "$AWK_PID" ] && wait "$AWK_PID" 2>/dev/null
  exec >&3
  local d f; d=$(report_dir); f="$d/rbcheker_$(date '+%Y-%m-%d_%H-%M-%S').txt"
  if sed $'s/\033\\[[0-9;?]*[a-zA-Z]//g' "$RAW" | tr -d '\r' >"$f" 2>/dev/null; then
    [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ] && chown "$SUDO_USER" "$f" 2>/dev/null
    REPORT_PATH="$f"
    printf '\n  %sОтчёт сохранён:%s %s\n  %sв нём публичные IP клиента и серверов: не публикуйте файл целиком%s\n\n' "$B" "$R" "$f" "$D" "$R"
  else
    printf '\n  не удалось сохранить отчёт в %s\n' "$d"
  fi
}
cleanup() {
  local p
  finish_report
  for p in $(jobs -p 2>/dev/null); do kill "$p" 2>/dev/null; done
  [ -n "$AGENT_PID" ] && kill "$AGENT_PID" 2>/dev/null
  rm -rf "$TMPD"
  [ $IS_TTY -eq 1 ] && printf '\033[?25h' >&3 2>/dev/null
  return 0
}
trap cleanup EXIT
trap 'echo; echo "прервано"; exit 130' INT TERM

emit() { printf '%s\n' "$*"; }
SEC_N=0
# плашка раздела: номер и название на сплошном фоне
section() {
  SEC_N=$((SEC_N + 1)); emit ""; emit ""
  if [ $IS_TTY -eq 1 ]; then emit "${ACC}══${R} ${PL_N} ${SEC_N} ${R}${PL_T} $* ${R}"; else emit "══ ${SEC_N}. $*"; fi
}
# заголовок карточки теста: card "название" ["справа"]
card() { emit ""; emit "${ACC}▍${R}${B} $1${R}${2:+  $2}"; }
note() { emit "  ${D}$*${R}"; }
okm() { emit "  ${GRN}✔${R} $*"; }
warnm() { emit "  ${BYLW}▲${R} $*"; }
failm() { emit "  ${BRED}✖${R} $*"; }
wincv() { if have iconv; then iconv -f CP866 -t UTF-8 -c 2>/dev/null; else cat; fi; }

# ───────────────────────── запуск команд ─────────────────────────
spin_msg() {
  local msg=$1 i=$2 t0=$3
  printf '\r\033[K  \033[38;5;%sm%s\033[0m %s \033[2m%s с\033[0m' "${GRAD[i % ${#GRAD[@]}]}" "${FRAMES[i % ${#FRAMES[@]}]}" "$msg" "$((SECONDS - t0))" >&3
}
spin() {
  local pid=$1 msg=$2 i=0 t0=$SECONDS
  printf '\033[?25l' >&3
  while kill -0 "$pid" 2>/dev/null; do spin_msg "$msg" $i $t0; i=$((i + 1)); sleep 0.08; done
  printf '\r\033[K\033[?25h' >&3
}

show_out() {
  local f="$1" n=0 l
  while IFS= read -r l || [ -n "$l" ]; do
    case "$l" in "#KV "*) continue ;; esac
    n=$((n + 1)); [ $n -le 220 ] && emit "    ${l%$'\r'}"
  done <"$f"
  [ $n -eq 0 ] && emit "    ${D}(нет вывода)${R}"
  [ $n -gt 220 ] && emit "    ${D}… ещё $((n - 220)) строк опущены${R}"
  return 0
}
# сырой вывод команды: целиком в файл отчёта; на экран только строки, подходящие под регулярное выражение $3 (если оно задано)
raw_card() {
  local file="$1" shown="$2" scr="${3:-}"
  { printf '$ %s\n' "$shown"; sed 's/\r$//' "$file" | grep -v '^#KV '; } | rawo
  [ -n "$scr" ] && sed 's/\r$//' "$file" | grep -v '^#KV ' | grep -E -- "$scr" | head -n 60 | sed 's/^ *//; s/^/    /' | scro
  return 0
}

RT_N=0; RT_OUT=""; RT_RC=0; RT_SEC=0
run() {
  local desc="$1" cmd="$2" shown="${3:-$2}" scr="${4:-}" t0=$SECONDS pid
  RT_N=$((RT_N + 1)); RT_OUT="$TMPD/out.$RT_N"
  ( eval "$cmd" ) >"$RT_OUT" 2>&1 </dev/null &
  pid=$!
  [ $IS_TTY -eq 1 ] && spin "$pid" "$desc"
  wait "$pid"; RT_RC=$?
  RT_SEC=$((SECONDS - t0))
  card "$desc" "${D}${RT_SEC} с${R}"
  raw_card "$RT_OUT" "$shown" "$scr"
  if [ "$RT_RC" -ne 0 ]; then emit "  ${BYLW}▲${R} код возврата ${RT_RC}"; [ -z "$scr" ] && show_out "$RT_OUT"; fi
  return 0
}

PAR_PIDS=""; PAR_T0=0
par_start() {
  [ -z "$PAR_PIDS" ] && PAR_T0=$SECONDS
  ( eval "$2" ) >"$TMPD/par.$1" 2>&1 </dev/null &
  PAR_PIDS="$PAR_PIDS $!"
}
par_alive() { local p; for p in $PAR_PIDS; do kill -0 "$p" 2>/dev/null && return 0; done; return 1; }
par_wait() {
  local i=0 p
  if [ $IS_TTY -eq 1 ]; then
    printf '\033[?25l' >&3
    while par_alive; do spin_msg "$1" $i $PAR_T0; i=$((i + 1)); sleep 0.08; done
    printf '\r\033[K\033[?25h' >&3
  fi
  for p in $PAR_PIDS; do wait "$p"; done
  PAR_PIDS=""
}
# сырой вывод только в файл отчёта, на экране ничего: итог печатают разборщики (ping_line, mtr_line)
par_raw() { printf '## %s\n' "$2" | rawo; raw_card "$TMPD/par.$1" "${3:-$2}" ""; }
par_show() {
  card "$2"
  raw_card "$TMPD/par.$1" "${3:-$2}" "${4:-}"
}

# ───────────────────────── ввод ─────────────────────────
ask_host() {
  local q="$1" var="$2" req="${3:-0}" a hint
  if [ "$req" = "1" ]; then hint="обязательно"; else hint="Enter — пропустить"; fi
  while true; do
    printf '  %s%s%s %s(%s)%s: ' "$B" "$q" "$R" "$D" "$hint" "$R"
    IFS= read -r a </dev/tty || { echo; echo "ввод прерван"; exit 1; }
    a="${a//[[:space:]]/}"
    if [ -z "$a" ]; then
      if [ "$req" = "1" ]; then echo "  ${BYLW}▲${R} этот адрес обязателен, введите IP или имя хоста"; continue; fi
      printf -v "$var" '%s' ""; return 0
    fi
    if [[ "$a" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]]; then printf -v "$var" '%s' "$a"; return 0; fi
    echo "  ${BRED}недопустимый адрес${R}, введите IP или имя хоста ещё раз"
  done
}
ask_port() {
  local q="$1" var="$2" def="$3" a
  while true; do
    printf '  %s%s%s %s(Enter — %s)%s: ' "$B" "$q" "$R" "$D" "$def" "$R"
    IFS= read -r a </dev/tty || exit 1
    a="${a//[[:space:]]/}"; [ -z "$a" ] && a="$def"
    if [[ "$a" =~ ^[0-9]+$ ]] && [ "$a" -ge 1 ] && [ "$a" -le 65535 ]; then printf -v "$var" '%s' "$a"; return 0; fi
    echo "  ${BRED}порт должен быть числом 1–65535${R}"
  done
}
user_home() { local h="$HOME"; [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ] && h=$(eval echo "~$SUDO_USER" 2>/dev/null || echo "$HOME"); echo "$h"; }
key_install() {
  local p="$1" dest="$2" uh
  p="${p#\"}"; p="${p%\"}"; p="${p#\'}"; p="${p%\'}"; p="${p//\\ / }"
  case "$p" in "~"*) uh=$(user_home); p="$uh${p#\~}" ;; esac
  if [ $PLAT = win ] && have cygpath; then case "$p" in [A-Za-z]:* | *\\*) p=$(cygpath -u "$p" 2>/dev/null || echo "$p") ;; esac; fi
  [ -f "$p" ] || return 1
  cp "$p" "$dest" 2>/dev/null && chmod 600 "$dest"
}
key_valid() { ssh-keygen -y -P "" -f "$1" >/dev/null 2>&1; }
read_key() {
  local dest="$1" what="$2" line tries=0 old="" ok=0
  while [ $tries -lt 4 ]; do
    tries=$((tries + 1))
    ptty '  %s%s%s %s(путь к файлу ключа — надёжнее всего; либо вставка ключа целиком, ввод скрыт; Enter — пропустить)%s: ' "$B" "$what" "$R" "$D" "$R"
    # эхо выключаем на всё время ввода, иначе строки многострочной вставки печатаются в терминал открытым текстом
    old=$(stty -g </dev/tty 2>/dev/null); [ -n "$old" ] && stty -echo </dev/tty 2>/dev/null
    if ! IFS= read -r line </dev/tty; then [ -n "$old" ] && stty "$old" </dev/tty 2>/dev/null; ptty '\n'; return 1; fi
    line="${line//$'\r'/}"
    if [[ "$line" == -----BEGIN* ]]; then
      printf '%s\n' "$line" >"$dest"
      while IFS= read -r line </dev/tty; do
        line="${line//$'\r'/}"; printf '%s\n' "$line" >>"$dest"
        [[ "$line" == -----END* ]] && break
      done
      chmod 600 "$dest"; ok=1
    fi
    [ -n "$old" ] && stty "$old" </dev/tty 2>/dev/null
    ptty '\n'
    if [ $ok -eq 0 ]; then
      [ -z "$line" ] && return 1
      if ! key_install "$line" "$dest"; then echo "  ${BYLW}▲${R} файл не найден"; continue; fi
    fi
    ok=0
    if key_valid "$dest"; then return 0; fi
    echo "  ${BRED}✖${R} ключ не читается (неверный формат или защищён паролем: такие не поддерживаются)"; rm -f "$dest"
  done
  return 1
}

# ───────────────────────── разбор результатов ─────────────────────────
num_ok() { [[ "${1:-}" =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; }
fgt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 >= b + 0) }'; }
flt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 < b + 0) }'; }
f1() { awk -v a="${1:-0}" 'BEGIN { printf "%.1f", a + 0 }'; }
fdiv() { awk -v a="$1" -v b="$2" 'BEGIN { if (b + 0 > 0) printf "%.2f", a / b; else print "0" }'; }
setv() { printf -v "$1" '%s' "${2:-}"; }
num0() { if [[ "${1:-}" =~ ^[0-9]+$ ]]; then echo "$1"; else echo 0; fi; }
kvget() { sed -n "s/^#KV $2=//p" "$1" 2>/dev/null | head -n1; }
sevc() { case $1 in 2) printf '%s' "${BRED}ПРОБЛЕМА${R}" ;; 1) printf '%s' "${BYLW}ВНИМАНИЕ${R}" ;; *) printf '%s' "${GRN}ОК${R}" ;; esac; }
sevcol() { case $1 in 2) printf '%s' "$BRED" ;; 1) printf '%s' "$BYLW" ;; *) printf '%s' "$GRN" ;; esac; }
loss_sev() {
  local l="$1"
  if ! num_ok "$l"; then echo 0; elif fgt "$l" 99; then echo 0
  elif fgt "$l" 2; then echo 2; elif fgt "$l" 0.5; then echo 1; else echo 0; fi
}

tcp_sev() { if fgt "$1" 2; then echo 2; elif fgt "$1" 0.5; then echo 1; else echo 0; fi; }
# повторные передачи у BBR при нормальной работе доходят до ~1-2%: предупреждаем с 2%, проблема с 5%
retr_sev() { if fgt "$1" 5; then echo 2; elif fgt "$1" 2; then echo 1; else echo 0; fi; }
ping_cmd() {
  local n=$1 ip=$2 sz="${3:-}"
  case $PLAT in
    win) echo "ping -n $n -w 2000 ${sz:+-l $sz} $ip | wincv" ;;
    mac) echo "ping -n -c $n -i $PING_I -W $PING_W -q ${sz:+-s $sz} $ip" ;;
    *) echo "ping -n -c $n -i $PING_I -W $PING_W -q ${sz:+-s $sz} $ip" ;;
  esac
}

PG_LOSS="-"; PG_MIN="-"; PG_AVG="-"; PG_MAX="-"; PG_MDEV="-"
parse_ping() {
  local f="$1" n="$2" line
  PG_LOSS="-"; PG_MIN="-"; PG_AVG="-"; PG_MAX="-"; PG_MDEV="-"
  if [ $PLAT = win ]; then
    line=$(LC_ALL=C awk -v n="$n" '
      /TTL=/ { c++; k = 0; m = split($0, a, /[ \t]+/)
        for (i = 1; i <= m; i++) if (a[i] ~ /[=<][0-9]+/) { k++
          if (k == 2) { v = a[i]; sub(/^[^=<]*[=<]/, "", v); sub(/[^0-9.].*$/, "", v); t = v + 0; if (a[i] ~ /</ && t <= 1) t = 0.5
            r[c] = t; s += t; q += t * t; if (c == 1 || t < mn) mn = t; if (t > mx) mx = t } } }
      END { if (n < 1) n = 1
        loss = (n - c) * 100 / n; if (loss < 0) loss = 0
        if (c > 0) { avg = s / c; v = q / c - avg * avg; if (v < 0) v = 0; printf "%.1f %.1f %.1f %.1f %.1f\n", loss, mn, avg, mx, sqrt(v) }
        else printf "%.1f - - - -\n", loss }' "$f")
    read -r PG_LOSS PG_MIN PG_AVG PG_MAX PG_MDEV <<<"$line"
  else
    PG_LOSS=$(grep -oE '[0-9.]+% packet loss' "$f" | grep -oE '^[0-9.]+')
    line=$(sed -n 's/.*= \([0-9.]*\)\/\([0-9.]*\)\/\([0-9.]*\)\/\([0-9.]*\) ms.*/\1 \2 \3 \4/p' "$f" | head -n1)
    read -r PG_MIN PG_AVG PG_MAX PG_MDEV <<<"$line"
  fi
  PG_LOSS="${PG_LOSS:--}"; PG_MIN="${PG_MIN:--}"; PG_AVG="${PG_AVG:--}"; PG_MAX="${PG_MAX:--}"; PG_MDEV="${PG_MDEV:--}"
}

P_KEY=(); P_FROM=(); P_TO=(); P_ADDR=(); P_LOSS=(); P_MIN=(); P_AVG=(); P_MAX=(); P_MDEV=()
padd() {
  local from="$1" to="$2" addr="$3" file="$4" n="$5"
  parse_ping "$file" "$n"
  P_KEY+=("$from>$to"); P_FROM+=("$from"); P_TO+=("$to"); P_ADDR+=("$addr")
  P_LOSS+=("$PG_LOSS"); P_MIN+=("$PG_MIN"); P_AVG+=("$PG_AVG"); P_MAX+=("$PG_MAX"); P_MDEV+=("$PG_MDEV")
}
pidx() { local i; for i in "${!P_KEY[@]}"; do [ "${P_KEY[$i]}" = "$1" ] && { echo "$i"; return; }; done; }
pval() {
  local i; i=$(pidx "$1"); [ -n "$i" ] || { echo "-"; return; }
  case "$2" in LOSS) echo "${P_LOSS[$i]}" ;; MIN) echo "${P_MIN[$i]}" ;; AVG) echo "${P_AVG[$i]}" ;; MAX) echo "${P_MAX[$i]}" ;; MDEV) echo "${P_MDEV[$i]}" ;; esac
}
verdict_word() {
  local l="$1"
  if ! num_ok "$l"; then echo "н/д"; elif fgt "$l" 99; then echo "нет ответа"
  elif fgt "$l" 2; then echo "ПЛОХО"; elif fgt "$l" 0.5; then echo "ВНИМАНИЕ"; else echo "ОК"; fi
}
ping_line() {
  local key="$1" label="$2" l a j w k lab
  l=$(pval "$key" LOSS); a=$(pval "$key" AVG); j=$(pval "$key" MDEV)
  w=$(verdict_word "$l")
  case "$w" in "н/д" | "нет ответа") k=info ;; ОК) k=ok ;; ВНИМАНИЕ) k=warn ;; *) k=bad ;; esac
  lab=$(padc "$label" 26)
  emit "  ${B}▸${R} ${lab} $(chip $k "$w")  потери ${B}${l}%${R}   RTT ${B}${a}${R} мс   джиттер ${j} мс"
  case "$key" in *">client") [ "$w" = "нет ответа" ] && emit "      ${D}клиент за NAT/CGNAT не отвечает на ICMP с серверов — это норма, а не потеря пакетов${R}" ;; esac
}

blk_extract() { awk -v t="##$2 $3 " 'index($0, t) == 1 { on = 1; next } /^##/ { on = 0 } on' "$1"; }

mtr_analyze() {
  awk '
    { loss = ""
      for (i = 2; i <= NF; i++) if ($i ~ /^[0-9]+(\.[0-9]+)?%$/) { loss = $i; host = $(i - 1); break }
      if (loss == "") { if ($0 ~ /\?\?\?/ && $0 ~ /\|--/) dark = 1; next }
      dark = 0
      sub(/%/, "", loss); hop = $1; gsub(/[^0-9]/, "", hop)
      n++; H[n] = hop; A[n] = host; L[n] = loss + 0 }
    END {
      if (!n) { print "none|||||"; exit }
      fin = L[n]
      if (dark) { printf "blocked|%s|||%s|%s\n", fin, L[n], A[n]; exit }
      if (fin >= 99) { printf "blocked|%s|||%s|%s\n", fin, L[n], A[n]; exit }
      j = n; while (j >= 1 && L[j] >= 2) j--
      s = j + 1
      if (s > n) { printf "ok|%s|||%s|%s\n", fin, "", A[n]; exit }
      printf "loss|%s|%s|%s|%s|%s\n", fin, H[s], A[s], L[s], A[n]
    }' "$1"
}
pathping_to_mtr() {
  LC_ALL=C awk '{ gsub(/ *\/ */, "/"); gsub(/ *= */, "=") }
    NF >= 5 && $1 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+\/[0-9]+=[0-9]+%$/ { split($3, x, "="); printf "%s.|-- %s %s\n", $1, $5, x[2] }' "$1"
}
M_NAME=(); M_RES=()
madd() { M_NAME+=("$1"); M_RES+=("$(mtr_analyze "$2")"); }
# ложная потеря mtr: на цели потери по mtr, а ping до той же цели чистый (роутер или CGNAT режет ICMP-ответы при частых пробах)
mtr_false_pos() {
  local pl; pl=$(pval "$1" LOSS)
  num_ok "$pl" && ! fgt "$pl" 99 && ! fgt "$pl" 2
}
mtr_line() {
  local name="$1" label="$2" res st fin hop hip hloss last lab
  res=$(mtr_analyze "$3"); IFS='|' read -r st fin hop hip hloss last <<<"$res"
  label="${label% (маршрут)}"
  lab=$(padc "$label (маршрут)" 30)
  case "$st" in
    loss)
      if mtr_false_pos "$name"; then
        emit "  ${B}▸${R} ${lab} $(chip ok ОК)  ${D}потери mtr на хопе ${hop} ложные: ping до цели $(pval "$name" LOSS)% (роутер/CGNAT режет ICMP-ответы)${R}"
      else
        emit "  ${B}▸${R} ${lab} $(chip bad ПОТЕРИ)  ${hloss}% с хопа ${hop} (${hip}) до цели, на цели ${fin}%"
      fi ;;
    ok) emit "  ${B}▸${R} ${lab} $(chip ok ОК)  потерь до цели нет (на цели ${fin}%)" ;;
    blocked)
      case "$name" in
        *">client") emit "  ${B}▸${R} ${lab} $(chip info НЕТ\ ОТВЕТА)  ${D}клиент за NAT/CGNAT или файрволом: это норма${R}" ;;
        *) emit "  ${B}▸${R} ${lab} $(chip info НЕТ\ ОТВЕТА)  ${D}цель не отвечает на ICMP, по маршруту судить нельзя${R}" ;;
      esac ;;
    *) emit "  ${B}▸${R} ${lab} $(chip info НЕТ\ ДАННЫХ)" ;;
  esac
}

# ───────────────────────── счётчики клиента до/после ─────────────────────────
snmp_val() { awk -v p="$1:" -v k="$2" '$1 == p { if (!h) { for (i = 2; i <= NF; i++) c[$i] = i; h = 1 } else { print $(c[k]); exit } }' /proc/net/snmp; }
snap() {
  local p=$1 f tcp udp
  case $PLAT in
    mac)
      set -- $(netstat -I "$DEV" -d -b 2>/dev/null | awk '
        NR == 1 { dc = ($NF == "Drop") ? 0 : 1; next }
        $3 ~ /^<Link/ && !d { d = 1; print $(NF - 7 + dc), $(NF - 6 + dc), $(NF - 4 + dc), $(NF - 3 + dc), (dc ? 0 : $NF) }')
      setv "${p}_rx_packets" "$(num0 "${1:-0}")"; setv "${p}_rx_errors" "$(num0 "${2:-0}")"; setv "${p}_rx_dropped" 0; setv "${p}_rx_fifo_errors" 0
      setv "${p}_tx_packets" "$(num0 "${3:-0}")"; setv "${p}_tx_errors" "$(num0 "${4:-0}")"; setv "${p}_tx_dropped" "$(num0 "${5:-0}")"
      tcp=$(netstat -s -p tcp 2>/dev/null); udp=$(netstat -s -p udp 2>/dev/null)
      setv "${p}_tcp_out" "$(num0 "$(awk '$2 == "packets" && $3 == "sent" { print $1; exit }' <<<"$tcp")")"
      setv "${p}_tcp_retr" "$(num0 "$(awk '$2 == "data" && $3 == "packets" && /retransmitted/ { print $1; exit }' <<<"$tcp")")"
      setv "${p}_udp_inerr" "$(num0 "$(awk '/with bad checksum/ { print $1; exit }' <<<"$udp")")"
      setv "${p}_udp_rcvbuf" "$(num0 "$(awk '/dropped due to full socket buffers/ { print $1; exit }' <<<"$udp")")"
      setv "${p}_ip_disc" 0 ;;
    win)
      set -- $(netstat -e 2>/dev/null | wincv | tr -d '\r' | awk '
        { n = NF; if (n >= 2 && $n ~ /^[0-9]+$/ && $(n - 1) ~ /^[0-9]+$/) { r++; a[r] = $(n - 1); b[r] = $n } }
        END { print a[2], a[4], a[5], b[2], b[4], b[5] }')
      setv "${p}_rx_packets" "$(num0 "${1:-0}")"; setv "${p}_rx_dropped" "$(num0 "${2:-0}")"; setv "${p}_rx_errors" "$(num0 "${3:-0}")"; setv "${p}_rx_fifo_errors" 0
      setv "${p}_tx_packets" "$(num0 "${4:-0}")"; setv "${p}_tx_dropped" "$(num0 "${5:-0}")"; setv "${p}_tx_errors" "$(num0 "${6:-0}")"
      set -- $(netstat -s -p tcp 2>/dev/null | wincv | tr -d '\r' | awk '/=[ \t]*[0-9]+[ \t]*$/ { n++; v[n] = $NF } END { print v[7], v[8] }')
      setv "${p}_tcp_out" "$(num0 "${1:-0}")"; setv "${p}_tcp_retr" "$(num0 "${2:-0}")"
      setv "${p}_udp_inerr" 0; setv "${p}_udp_rcvbuf" 0; setv "${p}_ip_disc" 0 ;;
    *)
      for f in rx_packets rx_errors rx_dropped rx_fifo_errors tx_packets tx_errors tx_dropped; do setv "${p}_$f" "$(num0 "$(cat "/sys/class/net/$DEV/statistics/$f" 2>/dev/null)")"; done
      setv "${p}_tcp_out" "$(num0 "$(snmp_val Tcp OutSegs)")"; setv "${p}_tcp_retr" "$(num0 "$(snmp_val Tcp RetransSegs)")"
      setv "${p}_udp_inerr" "$(num0 "$(snmp_val Udp InErrors)")"; setv "${p}_udp_rcvbuf" "$(num0 "$(snmp_val Udp RcvbufErrors)")"
      setv "${p}_ip_disc" "$(num0 "$(snmp_val Ip InDiscards)")" ;;
  esac
}
delta() { local k1="C1_$1" k0="C0_$1"; echo $(( ${!k1:-0} - ${!k0:-0} )); }

# ───────────────────────── сбор сведений на клиенте ─────────────────────────
f_system() {
  echo "время (UTC): $(date -u '+%F %T')"
  echo "хост:        $(hostname)"
  echo "ядро:        $(uname -srm)"
  case $PLAT in
    mac)
      echo "ОС:          $(sw_vers -productName) $(sw_vers -productVersion)"
      echo "аптайм:      $(uptime)"
      echo "нагрузка:    $(sysctl -n vm.loadavg)"
      echo "CPU:         $(sysctl -n hw.ncpu) ($(sysctl -n machdep.cpu.brand_string 2>/dev/null))"
      echo "память:      $(( $(sysctl -n hw.memsize) / 1048576 )) МБ" ;;
    win)
      powershell.exe -NoProfile -Command '$o = Get-CimInstance Win32_OperatingSystem; $c = Get-CimInstance Win32_Processor | Select-Object -First 1; "ОС:          " + $o.Caption + " " + $o.Version; "загрузка ОС: " + $o.LastBootUpTime; "CPU:         " + $c.NumberOfLogicalProcessors + " (" + $c.Name + ")"; "память:      " + [math]::Round($o.TotalVisibleMemorySize / 1024) + " МБ"' 2>/dev/null | tr -d '\r' ;;
    *)
      (. /etc/os-release 2>/dev/null && echo "ОС:          ${PRETTY_NAME:-?}")
      echo "аптайм:      $(uptime -p 2>/dev/null || uptime)"
      echo "нагрузка:    $(cut -d' ' -f1-3 /proc/loadavg)"
      echo "CPU:         $(nproc) ($(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ //'))"
      free -m ;;
  esac
}
f_ipinfo() { curl -4 -sS -m 10 "https://ipinfo.io/${1:+$1/}json" 2>&1 | grep -E '"(ip|hostname|city|region|country|org)"' || echo "ipinfo.io не ответил"; }
f_netinfo() {
  case $PLAT in
    mac) ifconfig "$DEV" | head -n 12; echo; netstat -rn -f inet | head -n 20; echo; scutil --dns | grep -E 'nameserver\[|search domain' | sed 's/^ *//' | awk '!seen[$0]++' | head -n 10 ;;
    win) { ipconfig /all; echo; route print -4; } 2>&1 | wincv | tr -d '\r' | grep -vE '^[[:space:]]*$' | head -n 90 ;;
    *) ip -br addr; echo; ip -4 route; echo; ip -d link show dev "$DEV" | sed -n 1,4p; echo; grep -vE '^[[:space:]]*(#|$)' /etc/resolv.conf ;;
  esac
}
f_nic() {
  case $PLAT in
    mac)
      ifconfig "$DEV" | grep -E 'mtu|media|status|options'
      if have wdutil && [ $IS_ROOT -eq 1 ]; then
        echo "— Wi-Fi (wdutil):"
        local wi r n
        wi=$(wdutil info 2>/dev/null)
        printf '%s\n' "$wi" | grep -E 'SSID|RSSI|Noise|Tx Rate|Channel|PHY Mode' | grep -vE 'RSSI +: 0 dBm|Supported Channels' | head -n 10
        r=$(printf '%s\n' "$wi" | awk '/RSSI/ && $3 != 0 { print $3; exit }')
        n=$(printf '%s\n' "$wi" | awk '/Noise/ { print $3; exit }')
        [ -n "$r" ] && echo "#KV rssi=$r" && echo "#KV noise=${n:-0}"
      fi
      echo; sysctl net.inet.tcp.delayed_ack net.inet.tcp.sendspace net.inet.tcp.recvspace net.inet.tcp.mssdflt 2>&1 ;;
    win)
      { netsh interface ipv4 show subinterfaces; echo; netsh wlan show interfaces; echo; netsh interface tcp show global; } 2>&1 | wincv | tr -d '\r' | grep -vE '^[[:space:]]*$'
      local sg; sg=$(netsh wlan show interfaces 2>/dev/null | wincv | tr -d '\r' | awk -F: '/[0-9]+%/ { gsub(/[ %]/, "", $2); print $2; exit }')
      [ -n "$sg" ] && echo "#KV signal_pct=$sg" ;;
    *)
      if have ethtool; then
        ethtool -i "$DEV" 2>&1; ethtool "$DEV" 2>&1 | grep -E 'Speed|Duplex|Link detected'
        echo "— счётчики с ошибками/потерями (ethtool -S):"; ethtool -S "$DEV" 2>&1 | grep -iE 'drop|err|miss|fifo|discard' | head -30
      else echo "ethtool не установлен"; fi
      echo; tc qdisc show dev "$DEV" 2>&1
      echo; sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc net.ipv4.tcp_mtu_probing 2>&1 ;;
  esac
}
f_vpn() {
  local pat='xray|v2ray|sing-box|clash|mihomo|hiddify|throne|incy|v2box|wireguard|openvpn|tailscale|nekoray|outline|amnezia|zerotier|warp|nordvpn|protonvpn' found=""
  case $PLAT in
    mac)
      echo "— системный прокси:"; scutil --proxy 2>/dev/null | grep -E '(HTTP|HTTPS|SOCKS)Enable|ProxyAutoConfigEnable' | sed 's/^ *//'
      echo "— туннельные интерфейсы с адресом:"; ifconfig 2>/dev/null | awk '/^(utun|ipsec|ppp|tun|tap)[0-9]*:/ { n = $1 } /^[a-z]/ && !/^(utun|ipsec|ppp|tun|tap)/ { n = "" } /inet / && n { print "  " n, $2 }'
      found=$(ps -axo comm 2>/dev/null | grep -iE "$pat" | sed 's|.*/||' | sort -u | tr '\n' ' ') ;;
    win)
      echo "— системный прокси:"; netsh winhttp show proxy 2>&1 | wincv | tr -d '\r' | grep -vE '^[[:space:]]*$'
      echo "— активные адаптеры:"; powershell.exe -NoProfile -Command 'Get-NetAdapter | Where-Object Status -eq "Up" | ForEach-Object { "  " + $_.Name + " | " + $_.InterfaceDescription + " | " + $_.LinkSpeed }' 2>/dev/null | tr -d '\r'
      found=$(tasklist 2>/dev/null | wincv | awk '{ print $1 }' | grep -iE "$pat" | sort -u | tr '\n' ' ') ;;
    *)
      echo "— прокси в окружении:"; env | grep -iE '^(https?|all|socks)_proxy=' || echo "  нет"
      echo "— туннельные интерфейсы:"; ip -br addr 2>/dev/null | grep -E '^(tun|tap|wg|ppp|tailscale)' || echo "  нет"
      found=$(ps -eo comm 2>/dev/null | grep -iE "$pat" | sort -u | tr '\n' ' ') ;;
  esac
  case $PLAT in
    win) : ;;
    *) echo "#KV env_proxy=$(env | grep -iE '^(https?|all|socks)_proxy=' | head -n1 | cut -d= -f1)" ;;
  esac
  echo "— запущенные VPN/прокси-приложения (сами по себе тесту не мешают): ${found:-не найдены}"
  echo "#KV vpn_procs=${found// /,}"
}

now_ms() {
  if have perl; then perl -MTime::HiRes=time -e 'printf "%d\n", time() * 1000'
  elif have python3; then python3 -c 'import time; print(int(time.time() * 1000))'
  else echo $(( $(date +%s) * 1000 )); fi
}

f_mtu() {
  local ip="$1" lo=1200 hi=1472 mid ok
  mtu_ok() {
    if [ $PLAT = win ]; then ping -n 1 -f -l "$1" -w 1500 "$ip" 2>/dev/null | grep -q 'TTL='
    else ping -n $PING_DF -c 2 -W $PING_W -s "$1" "$ip" >/dev/null 2>&1; fi
  }
  if ! mtu_ok $lo; then echo "ICMP до $ip не проходит: проверить MTU нельзя"; return 0; fi
  while [ $lo -lt $hi ]; do
    mid=$(((lo + hi + 1) / 2))
    if mtu_ok $mid; then lo=$mid; else hi=$((mid - 1)); fi
  done
  echo "максимальный payload без фрагментации: $lo байт, MTU пути = $((lo + 28))"
}

f_curl() {
  local url="$1" i; shift
  for i in 1 2 3 4 5; do
    curl -4 -o /dev/null -s -m 15 "$@" -w 'dns=%{time_namelookup}с  tcp=%{time_connect}с  tls=%{time_appconnect}с  ttfb=%{time_starttransfer}с  всего=%{time_total}с  код=%{http_code}\n' "$url" || echo "ошибка curl (код $?)"
    sleep 0.4
  done
}
curl_avg() {
  awk '{ for (i = 1; i <= NF; i++) { split($i, a, "="); v = a[2]; sub(/с$/, "", v)
      if (a[1] == "tcp") t += v; if (a[1] == "tls") s += v; if (a[1] == "ttfb") f += v } n++ }
    END { if (n) printf "%d %d %d\n", t / n * 1000, s / n * 1000, f / n * 1000 }' "$1"
}
# итог по замеру curl: среднее tcp / tls / первый байт и чип
curl_line() {
  local lab="$1" f="$2" tcp tls ttfb ok n k
  read -r tcp tls ttfb <<<"$(curl_avg "$f")"
  n=$(grep -c 'код=' "$f" 2>/dev/null); ok=$(grep -cE 'код=(200|204|301|302|304)' "$f" 2>/dev/null)
  if [ -z "${tcp:-}" ] || [ "${ok:-0}" -eq 0 ]; then emit "  ${B}▸${R} ${lab}: $(chip bad не отвечает)"; return 0; fi
  if flt "$ttfb" 400; then k=ok; elif flt "$ttfb" 1000; then k=warn; else k=bad; fi
  emit "  ${B}▸${R} ${lab}: $(chip $k "${ttfb} мс")  tcp ${tcp} мс  tls ${tls} мс  первый байт ${ttfb} мс  ${D}(успешно ${ok} из ${n})${R}"
}

tcp_probe() {
  local host="$1" port="$2" sch="$3" n="$4" i t
  for ((i = 1; i <= n; i++)); do
    if [ "$sch" = https ]; then
      t=$(curl -k -s -o /dev/null --connect-timeout 3 -m 4 -w '%{time_connect}' "https://$host:$port/" 2>/dev/null </dev/null)
    else
      t=$(curl -s -o /dev/null --connect-timeout 3 -m 2 -w '%{time_connect}' "telnet://$host:$port" 2>/dev/null </dev/null)
    fi
    echo "${t:-0}"
    sleep 0.2
  done
}
tcp_stats() {
  awk '{ v = $1 + 0; n++
      if (v > 0) { ok++; ms = v * 1000; s += ms; q += ms * ms; a[ok] = ms; if (ok == 1 || ms < mn) mn = ms; if (ms > mx) mx = ms; if (ms > 900) slow++ } }
    END { fail = n - ok; avg = ok ? s / ok : 0; var = ok ? q / ok - avg * avg : 0; if (var < 0) var = 0
      for (i = 2; i <= ok; i++) { x = a[i]; j = i - 1; while (j >= 1 && a[j] > x) { a[j + 1] = a[j]; j-- } a[j + 1] = x }
      p = ok ? a[int(ok * 0.95 + 0.999)] : 0
      printf "%d %d %d %.0f %.0f %.0f %.1f %.0f %d\n", n, ok, fail, mn, avg, mx, sqrt(var), p, slow }' "$1"
}

f_tls() {
  local host="$1" sni="$2" out rc d=7
  out=$(echo | ${TMO:+$TMO 15 }openssl s_client -connect "$host:443" ${sni:+-servername "$sni"} -alpn h2 2>&1)
  if ! printf '%s' "$out" | grep -q 'BEGIN CERTIFICATE'; then
    echo "TLS-рукопожатие не удалось${sni:+ (SNI $sni)}: $(printf '%s' "$out" | grep -iE 'error|alert|refused|timed' | head -n 1)"
    echo "#KV tls=fail"; return 0
  fi
  printf '%s\n' "$out" | grep -E 'Protocol|Cipher is|ALPN|Verify return|Verification' | sed 's/^ *//' | head -n 6
  printf '%s' "$out" | openssl x509 -noout -subject -issuer -dates 2>/dev/null
  printf '%s' "$out" | openssl x509 -noout -checkend 0 >/dev/null 2>&1 || { echo "#KV cert=expired"; echo "#KV tls=ok"; return 0; }
  if ! printf '%s' "$out" | openssl x509 -noout -checkend 604800 >/dev/null 2>&1; then echo "#KV cert=7d"
  elif ! printf '%s' "$out" | openssl x509 -noout -checkend 1728000 >/dev/null 2>&1; then echo "#KV cert=20d"
  else echo "#KV cert=ok"; fi
  echo "#KV tls=ok"
}

# ───────────────────────── SSH ─────────────────────────
BKEY_NEW=0; HAVE_KEY=0; RELAY_OK=0; BACKEND_OK=0; BK_MODE=none; AGENT_OK=0; RKEY=""; BKEY=""
RSSH=(); BSSH=(); PROXY_CMD=""; SSH_X=()
ssh_arrays() {
  local common=(-o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o "UserKnownHostsFile=$TMPD/kh" -o LogLevel=ERROR
    -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o Compression=no
    -o Ciphers=aes128-gcm@openssh.com,aes128-ctr,chacha20-poly1305@openssh.com)
  # одно переиспользуемое соединение на сервер; ControlPath с токеном %C нельзя помещать в строку ProxyCommand (ssh раскрывает в ней токены сам и падает)
  local mux=(-o ControlMaster=auto -o "ControlPath=$TMPD/cm-%C" -o ControlPersist=120)
  RSSH=("${common[@]}" "${mux[@]}" -i "$RKEY" -p "$RELAY_PORT")
  BSSH=("${common[@]}" "${mux[@]}" -i "${BKEY:-$RKEY}" -p "$BACKEND_PORT")
  PROXY_CMD="ssh ${common[*]} -o ControlMaster=no -o ControlPath=none -i $RKEY -p $RELAY_PORT -W %h:%p root@$RELAY_IP"
}
rs() { ssh "${SSH_X[@]}" "${RSSH[@]}" "root@$RELAY_IP" "$@"; }
rsA() { ssh -A "${SSH_X[@]}" "${RSSH[@]}" "root@$RELAY_IP" "$@"; }
bs_direct() { ssh "${SSH_X[@]}" "${BSSH[@]}" "root@$BACKEND_IP" "$@"; }
bs_via() { ssh "${SSH_X[@]}" "${BSSH[@]}" -o "ProxyCommand=$PROXY_CMD" "root@$BACKEND_IP" "$@"; }
bs() { if [ "$BK_MODE" = direct ]; then bs_direct "$@"; else bs_via "$@"; fi; }
bsA() { if [ "$BK_MODE" = direct ]; then ssh -A "${SSH_X[@]}" "${BSSH[@]}" "root@$BACKEND_IP" "$@"; else ssh -A "${SSH_X[@]}" "${BSSH[@]}" -o "ProxyCommand=$PROXY_CMD" "root@$BACKEND_IP" "$@"; fi; }
ssh_try() { "$@" true </dev/null >/dev/null 2>"$TMPD/ssh.err"; }
ssh_reason() {
  local e; e=$(tail -n 3 "$TMPD/ssh.err" 2>/dev/null | tr '\n' ' ')
  case "$e" in
    *"Permission denied"*) echo "ключ не принят (его публичная часть должна быть в authorized_keys пользователя root)" ;;
    *"timed out"*) echo "таймаут: порт закрыт файрволом или указан не тот порт" ;;
    *"refused"*) echo "соединение отклонено: SSH не слушает на этом порту" ;;
    *) echo "${e:-неизвестная ошибка}" ;;
  esac
}
rx() {
  local f=$1 sv=$2 a; shift 2
  a=$(printf ' %q' "$@")
  printf '%s\n' "${!sv}" | $f "f=\$(mktemp) || exit 1; cat >\"\$f\"; bash \"\$f\"$a </dev/null; rc=\$?; rm -f \"\$f\"; exit \$rc"
}

# ───────────────────────── скрипты, выполняемые на серверах ─────────────────────────
IFS= read -r -d '' R_ROTATE <<'EOS'
act=${1:-}
CF=/etc/chain-bridge/config.json
BAK=/etc/chain-bridge/config.rotate-test.bak
[ -f "$CF" ] || { echo "конфиг моста не найден: $CF"; echo "#KV rot_nocfg=1"; exit 3; }
up() { systemctl is-active --quiet chain-bridge && ss -tnH state established '( dport = :443 )' 2>/dev/null | grep -q .; }
wait_up() { local i; for i in $(seq 1 30); do up && return 0; sleep 2; done; return 1; }
case "$act" in
  status)
    v=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["outbounds"][0]["streamSettings"]["xhttpSettings"].get("xmux", {}).get("hMaxReusableSecs", ""))' "$CF" 2>/dev/null)
    echo "срок жизни соединений моста (hMaxReusableSecs): ${v:-не задан}"
    echo "#KV rot_cfg=$v"
    ;;
  set)
    RNG=${2:?}
    [[ "$RNG" =~ ^[0-9]+(-[0-9]+)?$ ]] || { echo "неверный диапазон: $RNG" >&2; exit 1; }
    [ -f "$BAK" ] || cp -f "$CF" "$BAK"
    NEW="${CF%.json}.next.json"
    python3 - "$CF" "$NEW" "$RNG" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
v = sys.argv[3]
c["outbounds"][0]["streamSettings"]["xhttpSettings"].setdefault("xmux", {})["hMaxReusableSecs"] = int(v) if v.isdigit() else v
json.dump(c, open(sys.argv[2], "w"), indent=2)
PY
    chown --reference="$CF" "$NEW"; chmod --reference="$CF" "$NEW"
    if ! /usr/local/bin/chain-xray run -test -c "$NEW" >/dev/null 2>&1; then rm -f "$NEW" "$BAK"; echo "конфиг моста с временным сроком не прошёл проверку Xray" >&2; exit 1; fi
    mv -f "$NEW" "$CF"
    # страховка: если проверку прервут, прежний конфиг вернётся сам через 15 минут
    systemctl stop chain-rotate-restore.timer chain-rotate-restore.service >/dev/null 2>&1 || true
    systemd-run --quiet --unit=chain-rotate-restore --on-active=900 /bin/bash -c "[ -f $BAK ] && mv -f $BAK $CF && systemctl restart chain-bridge" >/dev/null 2>&1 || true
    systemctl restart chain-bridge
    wait_up || { echo "мост не подключился с временным сроком жизни соединений" >&2; exit 2; }
    echo "мост перезапущен: временный срок жизни соединений $RNG с"
    ;;
  restore)
    systemctl stop chain-rotate-restore.timer chain-rotate-restore.service >/dev/null 2>&1 || true
    [ -f "$BAK" ] || { echo "временного конфига нет: прежний уже на месте"; exit 0; }
    mv -f "$BAK" "$CF"
    systemctl restart chain-bridge
    wait_up || { echo "мост не подключился после возврата прежнего конфига" >&2; exit 2; }
    echo "прежний конфиг моста возвращён"
    ;;
  peers)
    ss -tnH state established '( dport = :443 )' 2>/dev/null | awk -v p="${2:-}" 'index($4, p ":") == 1 { print $3 }' | sort -u
    ;;
  *) echo "неизвестное действие: $act" >&2; exit 1 ;;
esac
EOS

IFS= read -r -d '' R_SURVEY <<'EOS'
role=$1
dev=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')
cores=$(nproc 2>/dev/null || echo 1)
echo "хост:        $(hostname)"
( . /etc/os-release 2>/dev/null; echo "ОС:          ${PRETTY_NAME:-?}" )
echo "ядро:        $(uname -sr)"
echo "аптайм:      $(uptime -p 2>/dev/null || uptime)"
echo "нагрузка:    $(cut -d' ' -f1-3 /proc/loadavg)   ядер: $cores"
echo "виртуализ.:  $(systemd-detect-virt 2>/dev/null || echo н/д)"
echo "CPU:         $(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ //')"
echo "время (UTC): $(date -u '+%F %T')"
free -m
echo "— интерфейс $dev, MTU $(cat /sys/class/net/$dev/mtu 2>/dev/null)"
ip -br addr show dev "$dev" 2>/dev/null
command -v ethtool >/dev/null 2>&1 && ethtool "$dev" 2>/dev/null | grep -E 'Speed|Duplex' | grep -v Unknown
tc qdisc show dev "$dev" 2>/dev/null | head -n 2
qdn=$(tc qdisc show dev "$dev" 2>/dev/null | awk '{ print $2 }' | sort -u | tr '\n' ' ')
ringc=""; ringm=""
if command -v ethtool >/dev/null 2>&1; then
  rg=$(ethtool -g "$dev" 2>/dev/null | awk '/^Pre-set/ { p = 1 } /^Current/ { p = 2 } /^RX:/ { if (p == 1) m = $2; if (p == 2) c = $2 } END { print c, m }')
  ringc=${rg% *}; ringm=${rg#* }
  [ -n "$ringc" ] && [ "$ringc" != "$rg" ] && echo "кольцо приёма NIC: сейчас $ringc, максимум $ringm"
fi
for k in net.ipv4.tcp_congestion_control net.core.default_qdisc net.ipv4.tcp_mtu_probing net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_notsent_lowat net.ipv4.tcp_no_metrics_save net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem; do echo "$k = $(sysctl -n $k 2>/dev/null)"; done
ctc=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null); ctm=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)
[ -n "$ctc" ] && echo "conntrack:   $ctc из $ctm"
echo "— регулятор скорости и состояние ядра"
gf=${CHAIN_GOV_FILE:-/run/chain-governor}
mrate=$(tc qdisc show dev "$dev" 2>/dev/null | grep -o 'maxrate [0-9.]*[KMG]bit' | head -n1 | awk '{ print $2 }')
mrm=$(printf '%s' "$mrate" | awk '{ v = $0 + 0; if ($0 ~ /Gbit/) v *= 1000; else if ($0 ~ /Kbit/) v /= 1000; printf "%.0f", v }')
if [ -n "$mrate" ]; then echo "потолок fq maxrate на интерфейсе: $mrate на каждый поток"; else echo "потолка fq maxrate на интерфейсе нет"; fi
echo "#KV gov_maxrate_mbit=${mrm}"
if [ -r "$gf" ]; then
  gg() { sed -n "s/^$1=//p" "$gf" 2>/dev/null | head -n1; }
  echo "регулятор: уровень $(gg lvl), причина $(gg reason), бюджет $(gg bud) Мбит/с, потолок на поток $(gg cap) Мбит/с, пик исходящей $(gg peak) Мбит/с, повторы TCP $(gg retrans_bp) bp, пауза до $(gg cool)"
  echo "#KV gov_lvl=$(gg lvl)"; echo "#KV gov_reason=$(gg reason)"; echo "#KV gov_bud=$(gg bud)"; echo "#KV gov_cap=$(gg cap)"; echo "#KV gov_peak=$(gg peak)"
fi
if command -v chain-health >/dev/null 2>&1; then chain-health --show 2>/dev/null | grep -iE 'ограничен|регулятор' | head -n 3; fi
if [ -s /var/log/chain-incidents.log ]; then
  echo "записи регулятора в журнале сбоев (6 последних):"; grep 'ограничение скорости' /var/log/chain-incidents.log 2>/dev/null | tail -n 6 | cut -c1-260
fi
cw=$(ss -tan state close-wait 2>/dev/null | tail -n +2 | wc -l)
tmu=$(awk '/^TCP:/ { for (i = 1; i <= NF; i++) if ($i == "mem") print $(i + 1) }' /proc/net/sockstat 2>/dev/null)
tmp=$(awk '{ print $2 }' /proc/sys/net/ipv4/tcp_mem 2>/dev/null)
tmt=$(ip tcp_metrics show 2>/dev/null | wc -l)
echo "память TCP: ${tmu:-?} стр. при пороге давления ${tmp:-?}; сокетов в CLOSE_WAIT: $cw; записей tcp_metrics: $tmt"
echo "#KV tcp_mem_used=${tmu}"; echo "#KV tcp_mem_press=${tmp}"; echo "#KV closewait=${cw}"; echo "#KV tcp_metrics=${tmt}"
echo "— соединения"
ss -s 2>/dev/null | head -n 4
if [ "$role" = relay ]; then filter="sport = :443"; else filter="dport = :443"; fi
flows=$(ss -tin state established "( $filter )" 2>/dev/null | awk '
  { if (match($0, /rtt:[0-9.]+/)) { r = substr($0, RSTART + 4, RLENGTH - 4) + 0; n++; sr += r; if (r > mr) mr = r }
    if (match($0, /bytes_sent:[0-9]+/)) bs += substr($0, RSTART + 11, RLENGTH - 11)
    if (match($0, /bytes_retrans:[0-9]+/)) { x = substr($0, RSTART + 14, RLENGTH - 14) + 0; br += x; if (x > 0) rf++ } }
  END { printf "%d %.1f %.1f %d %.0f %.0f\n", n, n ? sr / n : 0, mr, rf, bs, br }')
set -- $flows
echo "соединения 443 (${filter}): ${1:-0} шт., RTT среднее ${2:-0} мс, максимум ${3:-0} мс, с повторными передачами: ${4:-0}"
rp=$(awk -v s="${5:-0}" -v r="${6:-0}" 'BEGIN { if (s > 0) printf "%.2f", r * 100 / s; else print "0" }')
echo "повторно передано байт у живых соединений: ${rp}% от отправленных"
m=$(free -m | awk '/^Mem:/ {print $2, $7}'); s=$(free -m | awk '/^Swap:/ {print $2, $3}')
read -r _ a1 b1 c1 d1 e1 f1 g1 h1 _ </proc/stat
sleep 5
read -r _ a2 b2 c2 d2 e2 f2 g2 h2 _ </proc/stat
# поля /proc/stat: user nice system idle iowait irq softirq steal
tot=$(( (a2+b2+c2+d2+e2+f2+g2+h2) - (a1+b1+c1+d1+e1+f1+g1+h1) )); st=$((h2-h1)); io=$((e2-e1)); idl=$((d2-d1)); sq=$(( (f2+g2)-(f1+g1) ))
stp=$(awk -v s="$st" -v t="$tot" 'BEGIN { if (t > 0) printf "%.1f", s * 100 / t; else print "0" }')
iop=$(awk -v s="$io" -v t="$tot" 'BEGIN { if (t > 0) printf "%.1f", s * 100 / t; else print "0" }')
bzp=$(awk -v i="$idl" -v w="$io" -v t="$tot" 'BEGIN { if (t > 0) printf "%.1f", (t - i - w) * 100 / t; else print "0" }')
sqp=$(awk -v s="$sq" -v t="$tot" 'BEGIN { if (t > 0) printf "%.1f", s * 100 / t; else print "0" }')
echo "CPU за 5 с (в простое): занят ${bzp}% (из них softirq ${sqp}%), steal ${stp}% (чужая нагрузка на хосте), iowait ${iop}%"
echo "— ошибки ядра (OOM, conntrack)"
oom=$(dmesg 2>/dev/null | grep -ciE 'out of memory|oom-kill|killed process')
ctf=$(dmesg 2>/dev/null | grep -ci 'table full')
echo "записей OOM: $oom, переполнений conntrack: $ctf"
dmesg 2>/dev/null | grep -iE 'out of memory|oom-kill|killed process|table full' | tail -n 3
echo "— службы"
bad=""
for u in x-ui nginx chain-bridge chain-health.timer chain-memguard; do
  if systemctl list-unit-files "$u*" --no-legend 2>/dev/null | grep -q .; then
    stt=$(systemctl is-active "$u" 2>/dev/null); echo "  $u: $stt"
    [ "$stt" = active ] || bad="$bad $u"
  fi
done
echo "— ошибки в журнале за 30 минут"
journalctl -p err --since "-30 min" --no-pager -n 10 2>/dev/null | tail -n 10
for c in chain-status "chain-memory status"; do
  if command -v ${c%% *} >/dev/null 2>&1; then echo "— $c"; $c 2>&1 | head -n 40; fi
done
[ -s /var/log/chain-incidents.log ] && { echo "— сбои (/var/log/chain-incidents.log, 8 последних)"; tail -n 8 /var/log/chain-incidents.log; }
echo "#KV cores=$cores"
echo "#KV load1=$(cut -d' ' -f1 /proc/loadavg)"
echo "#KV mem_total=${m%% *}"
echo "#KV mem_avail=${m##* }"
echo "#KV swap_total=${s%% *}"
echo "#KV swap_used=${s##* }"
echo "#KV cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)"
echo "#KV qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null)"
echo "#KV qdisc_dev=${qdn}"
offv=""
if command -v ethtool >/dev/null 2>&1; then
  offv=$(ethtool -k "$dev" 2>/dev/null | awk '/^tcp-segmentation-offload:/ { n = "tso" } /^generic-segmentation-offload:/ { n = "gso" } /^generic-receive-offload:/ { n = "gro" } n { v = $2; if (index($0, "[fixed]")) v = v "-fixed"; printf "%s=%s ", n, v; n = "" }')
  [ -n "$offv" ] && echo "оффлоады сетевой карты: $offv"
fi
echo "#KV offload=${offv}"
if command -v fail2ban-client >/dev/null 2>&1; then
  f2b=$(fail2ban-client status sshd 2>/dev/null)
  fb=$(printf '%s\n' "$f2b" | sed -n 's/.*Banned IP list:[[:space:]]*//p')
  fn=$(printf '%s\n' "$f2b" | sed -n 's/.*Currently banned:[[:space:]]*//p')
  echo "fail2ban (sshd): сейчас забанено ${fn:-0}${fb:+: $fb}"
  echo "#KV f2b_banned=${fb}"
fi
mx=$(sshd -T 2>/dev/null | sed -n 's/^maxstartups //p' | head -n1)
[ -n "$mx" ] && echo "sshd MaxStartups: $mx"
echo "#KV maxstartups=${mx}"
sdrop=$(journalctl -u ssh -u sshd --since "-30 min" --no-pager 2>/dev/null | grep -ciE 'drop connection|maxstartups|banner exchange|Connection reset by|kex_exchange_identification')
echo "sshd: записей о сброшенных или сорванных подключениях за 30 минут: ${sdrop:-0}"
echo "#KV ssh_drops=${sdrop:-0}"
echo "ufw (правила):"; ufw status 2>/dev/null | sed -n '1,14p' | sed 's/^/  /'
echo "#KV ring_cur=${ringc}"
echo "#KV ring_max=${ringm}"
echo "#KV busy=$bzp"
echo "#KV softirq=$sqp"
echo "#KV ct_count=${ctc:-0}"
echo "#KV ct_max=${ctm:-0}"
echo "#KV flows=${1:-0}"
echo "#KV flows_retr_pct=$rp"
echo "#KV steal=$stp"
echo "#KV oom=$oom"
echo "#KV ct_full=$ctf"
echo "#KV svc_bad=${bad# }"
EOS

IFS= read -r -d '' R_SNAP <<'EOS'
dev=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}')
for f in rx_packets rx_errors rx_dropped tx_packets tx_errors tx_dropped; do echo "$f=$(cat /sys/class/net/$dev/statistics/$f 2>/dev/null || echo 0)"; done
awk '/^Tcp:/ { if (!h) { for (i = 2; i <= NF; i++) c[$i] = i; h = 1 } else { print "tcp_out=" $(c["OutSegs"]); print "tcp_retr=" $(c["RetransSegs"]) } }' /proc/net/snmp
awk '/^Udp:/ { if (!h) { for (i = 2; i <= NF; i++) c[$i] = i; h = 1 } else { print "udp_rcvbuf=" $(c["RcvbufErrors"]); print "udp_inerr=" $(c["InErrors"]) } }' /proc/net/snmp
awk '/^Ip:/ { if (!h) { for (i = 2; i <= NF; i++) c[$i] = i; h = 1 } else { print "ip_disc=" $(c["InDiscards"]) } }' /proc/net/snmp
awk '/^TcpExt:/ { if (!h) { for (i = 2; i <= NF; i++) c[$i] = i; h = 1 } else {
  n = split("TCPTimeouts TCPSynRetrans ListenOverflows ListenDrops TCPBacklogDrop TCPRcvQDrop TCPMemoryPressures TCPAbortOnMemory", k, " ")
  for (j = 1; j <= n; j++) if (k[j] in c) print "x_" k[j] "=" $(c[k[j]]) } }' /proc/net/netstat
awk '/^cpu / { t = 0; for (i = 2; i <= 9; i++) t += $i; print "cpu_total=" t; print "cpu_steal=" $9; print "cpu_iowait=" $6 }' /proc/stat
EOS

IFS= read -r -d '' R_NET <<'EOS'
role=$1; pn=$2; mn=$3; shift 3
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
for t in "$@"; do ( ping -n -c "$pn" -i 0.2 -W 2 -q "${t#*=}" >"$d/p.${t%%=*}" 2>&1 ) & done; wait
for t in "$@"; do echo "##PING ${t%%=*} ${t#*=}"; cat "$d/p.${t%%=*}"; done
if command -v mtr >/dev/null 2>&1; then
  for t in "$@"; do ( mtr -rwn -i 0.2 -c "$mn" "${t#*=}" >"$d/m.${t%%=*}" 2>&1 ) & done; wait
  for t in "$@"; do echo "##MTR ${t%%=*} ${t#*=}"; cat "$d/m.${t%%=*}"; done
else
  echo "mtr не установлен на этом сервере: маршруты не построены"
fi
EOS

IFS= read -r -d '' R_SPEED <<'EOS'
max_streams=${1:-4}
mb() { awk -v b="$1" 'BEGIN { printf "%.1f", b * 8 / 1000000 }'; }
d1=$(curl -4 -s -o /dev/null -m 25 -w '%{speed_download} %{http_code}' 'https://speed.cloudflare.com/__down?bytes=90000000' 2>/dev/null)
if [ "${d1##* }" = 200 ]; then echo "скачивание, 1 поток (Cloudflare, 90 МБ / до 25 с): $(mb "${d1%% *}") Мбит/с, HTTP 200"; else echo "скачивание, 1 поток: недоступно (HTTP ${d1##* })"; d1=""; fi
dir=$(mktemp -d); trap 'rm -rf "$dir"' EXIT
pids=""
i=1
while [ "$i" -le "$max_streams" ]; do ( curl -4 -s -o /dev/null -m 25 -w '%{speed_download}\n' 'https://speed.cloudflare.com/__down?bytes=52428800' >"$dir/d.$i" 2>/dev/null ) & pids="$pids $!"; i=$((i + 1)); done; wait $pids
s4=$(cat "$dir"/d.* | awk '{ s += $1 } END { print s + 0 }')
echo "скачивание, $max_streams поток(а/ов) (по 50 МБ): $(mb "$s4") Мбит/с суммарно"
u1=$(head -c 20971520 /dev/zero 2>/dev/null | curl -4 -s -o /dev/null -m 45 -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{speed_upload} %{http_code}' 'https://speed.cloudflare.com/__up' 2>/dev/null)
u2=$(head -c 20971520 /dev/zero 2>/dev/null | curl -4 -s -o /dev/null -m 45 -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{speed_upload} %{http_code}' 'https://speed.cloudflare.com/__up' 2>/dev/null)
ub=$(awk -v a="${u1%% *}" -v b="${u2%% *}" 'BEGIN { print (a + 0 > b + 0) ? a : b }')
echo "загрузка, 1 поток (Cloudflare, 2 замера по 20 МБ): $(mb "${u1%% *}") / $(mb "${u2%% *}") Мбит/с, HTTP ${u2##* }"
for u in https://ya.ru https://www.google.com/generate_204 https://www.cloudflare.com/cdn-cgi/trace; do
  echo "$u: $(curl -4 -s -o /dev/null -m 10 -w 'dns=%{time_namelookup} tcp=%{time_connect} tls=%{time_appconnect} ttfb=%{time_starttransfer} код=%{http_code}' "$u" 2>/dev/null)"
done
[ -n "$d1" ] && echo "#KV down1=$(mb "${d1%% *}")"
echo "#KV down4=$(mb "$s4")"
echo "#KV up1=$(mb "$ub")"
EOS

IFS= read -r -d '' R_BENCH <<'EOS'
max_streams=${1:-4}
conf=/root/.chain-setup.conf
get() { sed -n "s/^$1=//p" "$conf" 2>/dev/null | head -n1; }
D=$(get DOMAIN); BIP=$(get BACKEND_IP)
xray=$(ls /usr/local/x-ui/bin/xray-linux-* 2>/dev/null | head -n1)
if [ -z "$D" ] || [ ! -x "$xray" ]; then echo "нет данных установки RatBurrow или Xray из 3x-ui: сквозной тест пропущен"; echo "#KV skipped=1"; exit 0; fi
tmp=$(mktemp -d); PID=""; PID2=""
trap '[ -n "$PID" ] && kill $PID 2>/dev/null; [ -n "$PID2" ] && kill $PID2 2>/dev/null; rm -rf "$tmp"' EXIT
python3 - "$D" "$tmp/c.json" "$tmp/c2.json" <<'PY' || { echo "не удалось прочитать инбаунд пользователей из базы 3x-ui"; echo "#KV skipped=1"; exit 0; }
import json, sqlite3, sys
domain, out, out2 = sys.argv[1:4]
db = sqlite3.connect("/etc/x-ui/x-ui.db")
st, se = db.execute("select stream_settings, settings from inbounds where port = 21443 limit 1").fetchone()
xh = json.loads(st)["xhttpSettings"]
uid = json.loads(se)["clients"][0]["id"]
def cfg(lport, vport, stream):
    return {"log": {"loglevel": "warning"},
            "inbounds": [{"listen": "127.0.0.1", "port": lport, "protocol": "socks", "settings": {"udp": False}}],
            "outbounds": [{"protocol": "vless", "settings": {"address": "127.0.0.1", "port": vport, "id": uid, "encryption": "none"},
                           "streamSettings": stream}]}
tls = {"network": "xhttp", "security": "tls", "tlsSettings": {"serverName": domain, "fingerprint": "chrome", "alpn": ["h2"]}, "xhttpSettings": xh}
plain = {"network": "xhttp", "security": "none", "xhttpSettings": xh}
json.dump(cfg(21483, 443, tls), open(out, "w"))
json.dump(cfg(21484, 21443, plain), open(out2, "w"))
PY
"$xray" run -c "$tmp/c.json" >"$tmp/x.log" 2>&1 </dev/null &
PID=$!
"$xray" run -c "$tmp/c2.json" >"$tmp/x2.log" 2>&1 </dev/null &
PID2=$!
# PID тестовых клиентов Xray: сэмплер CPU вычитает их из нагрузки relay (в настоящей схеме клиент работает не на relay)
echo "$PID $PID2" >/tmp/.rb-bench.pids
rm -f /tmp/.rb-phase.log
sleep 2
mb() { awk -v b="$1" 'BEGIN { printf "%.1f", b * 8 / 1000000 }'; }
now() { date +%s.%N; }
cdown() { local r; r=$(curl -s -o /dev/null -m 25 -x "socks5h://127.0.0.1:$1" -w '%{speed_download} %{http_code}' 'https://speed.cloudflare.com/__down?bytes=90000000' 2>/dev/null); [ "${r##* }" = 200 ] && echo "${r%% *}"; }
cdownN() {
  local i=1 pids=""
  while [ "$i" -le "$max_streams" ]; do ( curl -s -o /dev/null -m 25 -x "socks5h://127.0.0.1:$1" -w '%{http_code} %{speed_download}\n' 'https://speed.cloudflare.com/__down?bytes=50000000' >"$tmp/d.$i" 2>/dev/null ) & pids="$pids $!"; i=$((i + 1)); done
  wait $pids
  cat "$tmp"/d.* 2>/dev/null | awk '$1 == 200 { s += $2 } END { if (s > 0) print s }'; rm -f "$tmp"/d.*
}
cup() { head -c 20971520 /dev/zero 2>/dev/null | curl -s -o /dev/null -m 45 -x "socks5h://127.0.0.1:$1" -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{speed_upload} %{http_code}' 'https://speed.cloudflare.com/__up' 2>/dev/null | awk '$2 == 200 { print $1 }'; }
cupN() {
  local i=1 pids=""
  while [ "$i" -le "$max_streams" ]; do ( head -c 12582912 /dev/zero 2>/dev/null | curl -s -o /dev/null -m 45 -x "socks5h://127.0.0.1:$1" -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{http_code} %{speed_upload}\n' 'https://speed.cloudflare.com/__up' >"$tmp/u.$i" 2>/dev/null ) & pids="$pids $!"; i=$((i + 1)); done
  wait $pids
  cat "$tmp"/u.* 2>/dev/null | awk '$1 == 200 { s += $2 } END { if (s > 0) print s }'; rm -f "$tmp"/u.*
}
med() { sort -n | awk '{ a[NR] = $1 } END { if (NR == 0) print ""; else if (NR % 2) print a[(NR + 1) / 2]; else printf "%.0f\n", (a[NR / 2] + a[NR / 2 + 1]) / 2 }'; }
# фаза: замер с отметкой времени для расчёта CPU по фазам (сэмплер читает /tmp/.rb-phase.log)
phase() { # метка команда порт
  local t0 t1 v
  t0=$(now); v=$("$2" "$3"); t1=$(now)
  [ -n "$v" ] && echo "P $1 $t0 $t1 $(mb "$v")" >>/tmp/.rb-phase.log
  echo "$v"
}

echo "— путь 1: через nginx (127.0.0.1:443, TLS, HTTP/2), как ходят пользователи"
ip=$(curl -4 -s --max-time 25 -x socks5h://127.0.0.1:21483 https://api.ipify.org | tr -d '[:space:]')
echo "выходной IP цепочки: ${ip:-нет ответа} (должен быть IP BACKEND: ${BIP:-?})"
for i in 1 2 3 4 5 6; do
  curl -s -o /dev/null -m 15 -x socks5h://127.0.0.1:21483 -w '%{http_code} tcp=%{time_connect} ttfb=%{time_starttransfer} total=%{time_total}\n' https://www.google.com/generate_204
  sleep 0.3
done >"$tmp/lat"
lat=$(awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^ttfb=/) { sub(/ttfb=/, "", $i); s += $i; n++ } } END { if (n) printf "%.0f", s / n * 1000; else print 0 }' "$tmp/lat")
latmax=$(awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^ttfb=/) { sub(/ttfb=/, "", $i); if ($i + 0 > m) m = $i + 0 } } END { printf "%.0f", m * 1000 }' "$tmp/lat")
code=$(tail -n 1 "$tmp/lat" | awk '{ print $1 }')
echo "задержка до первого байта через цепочку: ${lat} мс (среднее из 6, максимум ${latmax} мс)"

ip2=$(curl -4 -s --max-time 15 -x socks5h://127.0.0.1:21484 https://api.ipify.org | tr -d '[:space:]')
# прогрев: первые замеры идут по холодным соединениям туннеля и занижены, поэтому их отбрасываем
echo "— прогрев туннеля (результаты не учитываются)"
cup 21483 >/dev/null; cdown 21483 >/dev/null
[ -n "$ip2" ] && { cup 21484 >/dev/null; cdown 21484 >/dev/null; }
echo "— три раунда; порядок путей чередуется, чтобы разница не зависела от очередности"
: >"$tmp/ng_up"; : >"$tmp/ng_dn"; : >"$tmp/dn_up"; : >"$tmp/dn_dn"
pair_win=0; pair_n=0
for rnd in 1 2 3; do
  if [ $((rnd % 2)) -eq 1 ]; then order="ng dn"; else order="dn ng"; fi
  for pth in $order; do
    if [ "$pth" = ng ]; then port=21483; else port=21484; [ -n "$ip2" ] || continue; fi
    u=$(phase "${pth}_up" cup $port); d=$(phase "${pth}_dn" cdown $port)
    [ -n "$u" ] && echo "$u" >>"$tmp/${pth}_up"; [ -n "$d" ] && echo "$d" >>"$tmp/${pth}_dn"
    eval "r${rnd}_${pth}_u=\"$u\"; r${rnd}_${pth}_d=\"$d\""
  done
  if [ -n "$ip2" ]; then
    eval "a=\$r${rnd}_ng_u; b=\$r${rnd}_dn_u"
    if [ -n "$a" ] && [ -n "$b" ]; then pair_n=$((pair_n + 1)); awk -v a="$a" -v b="$b" 'BEGIN { exit !(b > a * 1.3) }' && pair_win=$((pair_win + 1)); fi
  fi
done
list() { awk '{ printf "%s%.1f", (NR > 1 ? " / " : ""), $1 * 8 / 1000000 }' "$1"; }
ng_up=$(med <"$tmp/ng_up"); ng_dn=$(med <"$tmp/ng_dn")
echo "через nginx:  скачивание, 1 поток: $([ -n "$ng_dn" ] && echo "$(mb "$ng_dn") Мбит/с (медиана; замеры $(list "$tmp/ng_dn"))" || echo недоступно)"
echo "через nginx:  загрузка, 1 поток: $([ -n "$ng_up" ] && echo "$(mb "$ng_up") Мбит/с (медиана; замеры $(list "$tmp/ng_up"))" || echo недоступно)"
sN=$(phase ng_dnN cdownN 21483)
echo "через nginx:  скачивание, $max_streams потока(ов) (по 50 МБ): $([ -n "$sN" ] && echo "$(mb "$sN") Мбит/с суммарно" || echo недоступно)"
uN=$(phase ng_upN cupN 21483)
echo "через nginx:  загрузка, $max_streams потока(ов) (по 12 МБ): $([ -n "$uN" ] && echo "$(mb "$uN") Мбит/с суммарно" || echo недоступно)"
if [ -n "$ip2" ]; then
  dn_up=$(med <"$tmp/dn_up"); dn_dn=$(med <"$tmp/dn_dn")
  echo "— путь 2: напрямую в inbound 127.0.0.1:21443, минуя nginx (без TLS)"
  echo "минуя nginx:  скачивание, 1 поток: $([ -n "$dn_dn" ] && echo "$(mb "$dn_dn") Мбит/с (медиана; замеры $(list "$tmp/dn_dn"))" || echo недоступно)"
  echo "минуя nginx:  загрузка, 1 поток: $([ -n "$dn_up" ] && echo "$(mb "$dn_up") Мбит/с (медиана; замеры $(list "$tmp/dn_up"))" || echo недоступно)"
  echo "быстрее минуя nginx более чем на 30% (загрузка): в $pair_win из $pair_n раундов"
  [ -n "$dn_dn" ] && echo "#KV dn_down1=$(mb "$dn_dn")"
  [ -n "$dn_up" ] && echo "#KV dn_up1=$(mb "$dn_up")"
  echo "#KV pair_win=$pair_win"; echo "#KV pair_n=$pair_n"
else
  echo "подключение напрямую к inbound 21443 не удалось (возможно, он принимает только TLS): сравнение с nginx пропущено"
  echo "#KV dn_skipped=1"
fi
echo "#KV exit_ip=${ip}"
echo "#KV backend_ip=${BIP}"
echo "#KV lat_ttfb=${lat}"
echo "#KV lat_max=${latmax}"
echo "#KV code=${code}"
[ -n "$ng_dn" ] && echo "#KV down1=$(mb "$ng_dn")"
[ -n "$sN" ] && echo "#KV down4=$(mb "$sN")"
[ -n "$ng_up" ] && echo "#KV up1=$(mb "$ng_up")"
[ -n "$uN" ] && echo "#KV upN=$(mb "$uN")"
[ -s "$tmp/ng_up" ] && echo "#KV up1_min=$(sort -n "$tmp/ng_up" | head -n1 | awk '{ printf "%.1f", $1 * 8 / 1000000 }')" && echo "#KV up1_max=$(sort -n "$tmp/ng_up" | tail -n1 | awk '{ printf "%.1f", $1 * 8 / 1000000 }')"
echo "#KV streams=$max_streams"
EOS

# Захват пакетов на BACKEND от адреса клиента: приходят ли его SYN и ICMP, отвечает ли BACKEND. Отличает блокировку на пути от firewall BACKEND.
IFS= read -r -d '' R_SYNWATCH <<'EOS'
cip=$1; dur=${2:-45}
command -v python3 >/dev/null 2>&1 || { echo "на сервере нет python3: захват пакетов невозможен"; echo "#KV sw_skipped=1"; exit 0; }
python3 - "$cip" "$dur" <<'PY'
import socket, struct, sys, time
cip = socket.inet_aton(sys.argv[1]); dur = float(sys.argv[2])
try:
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.ntohs(3))
except Exception as e:
    print("захват пакетов недоступен: %s" % e); print("#KV sw_skipped=1"); sys.exit(0)
s.settimeout(0.5)
end = time.time() + dur
syn_in = {}; icmp_in = 0; repl_tcp = 0; repl_icmp = 0
while time.time() < end:
    try: pkt = s.recv(65535)
    except socket.timeout: continue
    if len(pkt) < 34 or pkt[12:14] != b"\x08\x00": continue
    ihl = (pkt[14] & 15) * 4; proto = pkt[23]; src = pkt[26:30]; dst = pkt[30:34]; off = 14 + ihl
    if src == cip:
        if proto == 6 and len(pkt) >= off + 14:
            dport = struct.unpack("!H", pkt[off + 2:off + 4])[0]; fl = pkt[off + 13]
            if fl & 0x12 == 0x02: syn_in[dport] = syn_in.get(dport, 0) + 1
        elif proto == 1 and len(pkt) > off and pkt[off] == 8: icmp_in += 1
    elif dst == cip:
        if proto == 6 and len(pkt) >= off + 14:
            fl = pkt[off + 13]
            if fl & 0x12 == 0x12 or fl & 0x04: repl_tcp += 1
        elif proto == 1 and len(pkt) > off and pkt[off] in (0, 3): repl_icmp += 1
ports = ", ".join("%d×%d" % (p, c) for p, c in sorted(syn_in.items()))
print("за %.0f с на BACKEND от %s: TCP SYN — %d (порты: %s), ICMP echo — %d" % (dur, sys.argv[1], sum(syn_in.values()), ports or "нет", icmp_in))
print("ответов BACKEND этому адресу: TCP SYN-ACK или RST — %d, ICMP — %d" % (repl_tcp, repl_icmp))
print("#KV sw_syn=%d\n#KV sw_icmp=%d\n#KV sw_rtcp=%d\n#KV sw_ricmp=%d\n#KV sw_ports=%s" % (sum(syn_in.values()), icmp_in, repl_tcp, repl_icmp, ports.replace(" ", "")))
PY
EOS

IFS= read -r -d '' R_WATCH_START <<'EOS'

# фоновый сэмплер: раз в секунду пишет время, счётчики CPU и тики процессов xray, nginx и тестового клиента (до 240 с)
f=/tmp/.rb-watch
[ -f $f.pid ] && kill "$(cat $f.pid 2>/dev/null)" 2>/dev/null
rm -f $f.log $f.pid
cat >$f.sh <<'SMP'
n=0
while [ $n -lt 240 ]; do
  read -r _ u ni sy id w q sq st _ </proc/stat
  xt=$(for p in $(pgrep -f 'xray-linux' 2>/dev/null); do cat /proc/$p/stat 2>/dev/null; done | awk '{ s += $14 + $15 } END { print s + 0 }')
  nt=$(for p in $(pgrep -x nginx 2>/dev/null); do cat /proc/$p/stat 2>/dev/null; done | awk '{ s += $14 + $15 } END { print s + 0 }')
  cl=0
  if [ -s /tmp/.rb-bench.pids ]; then cl=$(for p in $(cat /tmp/.rb-bench.pids 2>/dev/null); do cat /proc/$p/stat 2>/dev/null; done | awk '{ s += $14 + $15 } END { print s + 0 }'); fi
  echo "$(date +%s.%N) $u $ni $sy $id $w $q $sq $st $xt $nt $cl" >>/tmp/.rb-watch.log
  n=$((n + 1)); sleep 1
done
SMP
( setsid bash $f.sh >/dev/null 2>&1 </dev/null & echo $! >$f.pid )
EOS

IFS= read -r -d '' R_WATCH_STOP <<'EOS'
role=$1; f=/tmp/.rb-watch
[ -f $f.pid ] && kill "$(cat $f.pid 2>/dev/null)" 2>/dev/null
cores=$(nproc 2>/dev/null || echo 1); hz=$(getconf CLK_TCK 2>/dev/null || echo 100)
if [ ! -s $f.log ]; then echo "нет данных сэмплера"; rm -f $f.log $f.pid $f.sh /tmp/.rb-phase.log; exit 0; fi
ph=/tmp/.rb-phase.log; [ -s "$ph" ] || ph=/dev/null
awk -v cores="$cores" -v hz="$hz" -v role="$role" -v phf="$ph" '
  function med(arr, n,   i, j, t, a) { for (i = 1; i <= n; i++) a[i] = arr[i]
    for (i = 2; i <= n; i++) { t = a[i]; for (j = i - 1; j >= 1 && a[j] > t; j--) a[j + 1] = a[j]; a[j + 1] = t }
    return (n % 2) ? a[(n + 1) / 2] : (a[n / 2] + a[n / 2 + 1]) / 2 }
  { n++; for (i = 1; i <= 12; i++) v[n, i] = $i }
  END {
    if (n < 7) { print "слишком короткий замер CPU"; exit }
    for (k = 2; k <= n; k++) {
      t = 0; for (i = 2; i <= 9; i++) t += v[k, i] - v[k - 1, i]; if (t < 1) t = 1
      T[k] = t; I[k] = (v[k, 5] - v[k - 1, 5]) + (v[k, 6] - v[k - 1, 6])
      US[k] = (v[k, 2] - v[k - 1, 2]) + (v[k, 3] - v[k - 1, 3]); SY[k] = v[k, 4] - v[k - 1, 4]
      SQ[k] = (v[k, 7] - v[k - 1, 7]) + (v[k, 8] - v[k - 1, 8]); ST[k] = v[k, 9] - v[k - 1, 9]
      X[k] = v[k, 10] - v[k - 1, 10]; G[k] = v[k, 11] - v[k - 1, 11]; C[k] = v[k, 12] - v[k - 1, 12]
      if (C[k] < 0) { C[k] = 0; BAD[k] = 1 }   # процессы тестового клиента уже завершились: такие секунды не учитываем
      E[k] = (v[k, 1] + v[k - 1, 1]) / 2
      if ((T[k] - I[k]) * 100 / T[k] >= 90) hot++
    }
    best = -1; bk = 0
    for (k = 6; k <= n; k++) {
      t = 0; b = 0; for (j = k - 4; j <= k; j++) { t += T[j]; b += T[j] - I[j] }
      pc = b * 100 / t; if (pc > best) { best = pc; bk = k }
    }
    t = 0; us = 0; sy = 0; sq = 0; st = 0; xr = 0; ng = 0; cl = 0
    for (j = bk - 4; j <= bk; j++) { t += T[j]; us += US[j]; sy += SY[j]; sq += SQ[j]; st += ST[j]; xr += X[j]; ng += G[j]; cl += C[j] }
    clp = cl * 100 / (5 * hz * cores); srv = best - clp; if (srv < 0) srv = 0
    srvx = (xr - cl) * 100 / (5 * hz); if (srvx < 0) srvx = 0
    printf "%s: пик за 5 с — CPU занят %.0f%% (user %.0f%%, system %.0f%%, softirq %.0f%%, steal %.0f%%)\n", role, best, us * 100 / t, sy * 100 / t, sq * 100 / t, st * 100 / t
    printf "    процессы в пике (доля одного ядра): серверный xray %.0f%%, nginx %.0f%%, тестовый Xray-клиент %.0f%% (ядер: %d)\n", srvx, ng * 100 / (5 * hz), cl * 100 / (5 * hz), cores
    if (cl > 0) printf "    тестовый клиент работает на самом relay (в настоящей схеме он на устройстве клиента): оценка нагрузки сервера без него ≈ %.0f%%\n", srv
    printf "    секунд с загрузкой CPU ≥90%%: %d из %d\n", hot, n - 1
    printf "#KV cpu_peak=%.0f\n#KV cpu_client=%.0f\n#KV cpu_server_est=%.0f\n#KV cpu_xray=%.0f\n#KV cpu_nginx=%.0f\n#KV cpu_softirq=%.0f\n#KV cpu_system=%.0f\n#KV cpu_hot=%d\n#KV cpu_secs=%d\n", best, clp, srv, srvx, ng * 100 / (5 * hz), sq * 100 / t, sy * 100 / t, hot, n - 1
    # CPU по фазам теста: нагрузка сервера и оценка потолка по процессору
    np = 0
    while ((getline line < phf) > 0) { split(line, f, " "); if (f[1] != "P") continue; np++; PL[np] = f[2]; P0[np] = f[3]; P1[np] = f[4]; PM[np] = f[5] }
    if (np > 0) {
      for (q = 1; q <= np; q++) {
        tt = 0; bb = 0; cc = 0; cnt = 0; badw = 0
        for (k = 2; k <= n; k++) if (E[k] >= P0[q] + 0.5 && E[k] <= P1[q] - 0.3) { if (BAD[k]) badw = 1; tt += T[k]; bb += T[k] - I[k]; cc += C[k]; cnt++ }
        if (cnt < 2 || tt <= 0 || badw) continue
        busy = bb * 100 / tt; cp = cc * 100 / (cnt * hz * cores); if (cp > busy) cp = busy; sv = busy - cp; if (sv < 1) sv = 1
        L = PL[q]; if (!(L in NC)) { NC[L] = 0; ORD[++nl] = L }
        NC[L]++; MB[L, NC[L]] = PM[q]; SV[L, NC[L]] = sv; CL[L, NC[L]] = cp; BU[L, NC[L]] = busy
        if (PM[q] > 1) CE[L, NC[L]] = PM[q] * 100 / sv; else CE[L, NC[L]] = 0
      }
      if (nl > 0) print "    CPU по фазам теста (медиана по повторам): скорость → CPU сервера → оценка потолка по процессору"
      for (a = 1; a <= nl; a++) {
        L = ORD[a]; m = NC[L]
        for (q = 1; q <= m; q++) { x1[q] = MB[L, q]; x2[q] = SV[L, q]; x3[q] = CE[L, q]; x4[q] = CL[L, q]; x5[q] = BU[L, q] }
        mm = med(x1, m); ms = med(x2, m); mc = med(x3, m); mk = med(x4, m); mbz = med(x5, m)
        printf "      %-8s %7.1f Мбит/с   CPU всего %3.0f%%, тестовый клиент %3.0f%%, сервер ≈ %3.0f%%   потолок ≈ %.0f Мбит/с\n", L, mm, mbz, mk, ms, mc
        printf "#KV ph_%s_mbit=%.1f\n#KV ph_%s_srv=%.0f\n#KV ph_%s_ceil=%.0f\n", L, mm, L, ms, L, mc
      }
    }
  }' $f.log
rm -f $f.log $f.pid $f.sh /tmp/.rb-phase.log /tmp/.rb-bench.pids
EOS

IFS= read -r -d '' R_SEG <<'EOS'
ip=$1; port=$2; mb=$3
o="-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 -o Ciphers=aes128-gcm@openssh.com,aes128-ctr,chacha20-poly1305@openssh.com"
t0=$(date +%s.%N)
ssh $o -p "$port" "root@$ip" true </dev/null || { echo "ERR ssh не прошёл (агент не передан или ключ не принят)"; exit 1; }
t1=$(date +%s.%N)
n=$(dd if=/dev/zero bs=1048576 count="$mb" 2>/dev/null | ssh $o -p "$port" "root@$ip" 'wc -c')
t2=$(date +%s.%N)
awk -v n="$n" -v a="$t0" -v b="$t1" -v c="$t2" 'BEGIN { hs = b - a; s = c - b - hs; if (s < 0.2) s = 0.2; printf "%.1f %d %.2f\n", n * 8 / s / 1000000, n, s }'
EOS

# несколько параллельных потоков между серверами: показывает, сколько соединений нужно, чтобы выбрать скорость пути (потолок одного потока)
IFS= read -r -d '' R_SEGN <<'EOS'
ip=$1; port=$2; mb=$3; k=$4
o="-o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 -o Ciphers=aes128-gcm@openssh.com,aes128-ctr,chacha20-poly1305@openssh.com"
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
t0=$(date +%s.%N)
ssh $o -p "$port" "root@$ip" true </dev/null || { echo "ERR ssh не прошёл"; exit 1; }
t1=$(date +%s.%N)
pids=""
for ((i = 1; i <= k; i++)); do
  ( dd if=/dev/zero bs=1048576 count="$mb" 2>/dev/null | ssh $o -p "$port" "root@$ip" 'wc -c' >"$d/$i" 2>/dev/null ) &
  pids="$pids $!"
done
wait $pids
t2=$(date +%s.%N)
n=$(cat "$d"/* 2>/dev/null | awk '{ s += $1 } END { print s + 0 }')
awk -v n="$n" -v a="$t0" -v b="$t1" -v c="$t2" 'BEGIN { hs = b - a; s = c - b - hs; if (s < 0.2) s = 0.2; printf "%.1f %d %.2f\n", n * 8 / s / 1000000, n, s }'
EOS

# ───────────────────────── замер скорости ─────────────────────────
hs_measure() {
  local p=$1 t0 t1 k out=""
  for k in 1 2 3; do
    t0=$(now_ms); $p true </dev/null >/dev/null 2>&1; t1=$(now_ms)
    out="$out $(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f", (b - a) / 1000 }')"
  done
  printf '%s\n' $out | sort -n | sed -n 2p
}
xfer() {
  if [ "${3:-1}" -gt 1 ]; then SSH_X=(-o ControlPath=none -o ControlMaster=no); else SSH_X=(); fi
  local p=$1 dir=$2 n=$3 mb=$4 hs=$5 i t0 t1 pids="" pfx="$TMPD/xf.$RANDOM"
  t0=$(now_ms)
  for ((i = 1; i <= n; i++)); do
    if [ "$dir" = down ]; then
      if [ -n "${XF_TL:-}" ] && [ "$n" -eq 1 ] && have perl; then
        { $p "head -c $((mb * 1048576)) /dev/zero" </dev/null 2>/dev/null | perl -MTime::HiRes=time -e '$t=time; $s=0; $b=0; while (sysread(STDIN, $d, 262144)) { $l=length($d); $b+=$l; $s+=$l; while (time-$t >= 1) { push @a,$s; $s=0; $t+=1 } } push @a,$s; open(F,">",$ARGV[0]); print F join(" ",@a),"\n"; close F; print "$b\n"' "$XF_TL" >"$pfx.$i"; } &
      else
        { $p "head -c $((mb * 1048576)) /dev/zero" </dev/null 2>/dev/null | wc -c >"$pfx.$i"; } &
      fi
    else
      if [ -n "${XF_TL:-}" ] && [ "$n" -eq 1 ] && have perl; then
        { perl -MTime::HiRes=time -e '$n=$ARGV[0]*4; $buf="\0" x 262144; $t=time; $s=0; for ($k=0; $k<$n; $k++) { syswrite(STDOUT,$buf) or last; $s+=262144; while (time-$t >= 1) { push @a,$s; $s=0; $t+=1 } } push @a,$s; open(F,">",$ARGV[1]); print F join(" ",@a),"\n"; close F' "$mb" "$XF_TL" 2>/dev/null | $p "wc -c" 2>/dev/null >"$pfx.$i"; } &
      else
        { dd if=/dev/zero bs=1048576 count="$mb" 2>/dev/null | $p "wc -c" 2>/dev/null >"$pfx.$i"; } &
      fi
    fi
    pids="$pids $!"
  done
  wait $pids
  t1=$(now_ms)
  cat "$pfx".* 2>/dev/null | awk -v a="$t0" -v b="$t1" -v hs="$hs" '{ s += $1 } END { t = (b - a) / 1000 - hs; if (t < 0.2) t = 0.2; printf "%.1f %d %.2f\n", s * 8 / t / 1000000, s, t }'
  rm -f "$pfx".*
}
# профиль скорости по секундам: строка из блоков и признак «всплеск, затем полка» (шейпер: первые секунды быстрые, потом резко медленнее)
spark_line() {
  awk -v f="$1" 'BEGIN { getline line < f; n = split(line, a, " "); if (n < 3) { print ""; exit }
    m = 0; for (i = 1; i <= n; i++) { v[i] = a[i] * 8 / 1000000; if (v[i] > m) m = v[i] }
    split("▁ ▂ ▃ ▄ ▅ ▆ ▇ █", g, " "); out = ""
    for (i = 1; i <= n; i++) { k = (m > 0) ? int(v[i] / m * 7.999) + 1 : 1; out = out g[k] }
    h = int(n * 0.4); if (h < 1) h = 1
    fs = 0; fc = 0; for (i = 1; i <= 2 && i <= n; i++) { fs += v[i]; fc++ }
    ls = 0; lc = 0; for (i = n - h + 1; i <= n; i++) { if (i > 2) { ls += v[i]; lc++ } }
    fa = fc ? fs / fc : 0; la = lc ? ls / lc : 0
    printf "%s %.0f %.0f %.0f %d\n", out, m, fa, la, (la > 0 && fa > la * 1.8 && n >= 5) ? 1 : 0 }'
}
# если замер вышел короче 60% целевого времени, он не успел выйти из медленного старта TCP: повторяем с большим объёмом (до 3 раз)
xfer_fit() {
  local p=$1 dir=$2 n=$3 mb=$4 hs=$5 r t k=0
  while :; do
    r=$(xfer "$p" "$dir" "$n" "$mb" "$hs"); t=$(echo "$r" | awk '{ print $3 }'); k=$((k + 1))
    if [ $k -ge 3 ] || [ "$mb" -ge 300 ] || ! awk -v t="${t:-0}" -v s="$XFER_SEC" 'BEGIN { exit !(t < s * 0.6) }'; then break; fi
    mb=$(awk -v m="$mb" -v t="${t:-0}" -v s="$XFER_SEC" 'BEGIN { if (t < 0.3) t = 0.3; m = m * s / t * 1.1; if (m > 300) m = 300; printf "%d", m }')
  done
  echo "$r"
}
pick_mb() { awk -v r="$1" -v s="$XFER_SEC" -v n="${2:-1}" 'BEGIN { m = r / 8 * s * 1.2 / n; if (m < 4) m = 4; if (m > 300) m = 300; printf "%d", m }'; }
res_put() { printf '%s %s\n' "$2" "$3" >>"$TMPD/res.$1"; }
res_get() { awk -v k="$2" '$1 == k { print $2; exit }' "$TMPD/res.$1" 2>/dev/null; }

speed_path() {
  local tag=$1 p=$2 pingto=$3 multi=$4 hs dir r mbps mb mb4 sz lp_n lp
  hs=$(hs_measure "$p")
  rm -f "$TMPD/res.$tag"
  for dir in down up; do
    r=$(xfer_fit "$p" "$dir" 1 6 "$hs"); mbps=${r%% *}
    mb=$(pick_mb "${mbps:-0}" 1)
    if [ -n "$pingto" ]; then
      if [ "$PING_I" = 0.2 ] && [ $PLAT != win ]; then lp_n=$((XFER_SEC * 5)); else lp_n=$XFER_SEC; fi
      eval "$(ping_cmd "$lp_n" "$pingto")" >"$TMPD/lp.$tag.$dir" 2>&1 </dev/null &
      lp=$!
    fi
    XF_TL="$TMPD/tl.$tag.$dir"; rm -f "$XF_TL"
    r=$(xfer_fit "$p" "$dir" 1 "$mb" "$hs"); mbps=${r%% *}; sz=$(awk -v b="$(echo "$r" | awk '{print $2}')" 'BEGIN { printf "%.0f", b / 1048576 }')
    XF_TL=""
    [ -n "$pingto" ] && wait "$lp" 2>/dev/null
    if ! awk -v m="${mbps:-0}" -v z="${sz:-0}" 'BEGIN { exit !(m + 0 > 0 && z + 0 > 0) }'; then
      printf '  %s %s\n' "$(padc "$([ $dir = down ] && echo 'скачивание, 1 поток' || echo 'загрузка, 1 поток')" 34)" "не удалось: обрыв SSH-соединения или нет данных (замер не учитывается)"
      echo "speed_path $tag $dir: обрыв замера" >>"$TMPD/chk.fail"
      continue
    fi
    res_put "$tag" "$([ $dir = down ] && echo D1 || echo U1)" "$mbps"
    printf '  %s %8s Мбит/с   (%s МБ, %s с)\n' "$(padc "$([ $dir = down ] && echo 'скачивание, 1 поток' || echo 'загрузка, 1 поток')" 34)" "$mbps" "$sz" "$(echo "$r" | awk '{print $3}')"
    if [ -s "$TMPD/tl.$tag.$dir" ]; then
      read -r sp_s sp_pk sp_fa sp_la sp_burst <<<"$(spark_line "$TMPD/tl.$tag.$dir")"
      if [ -n "${sp_s:-}" ]; then
        printf '  %s %s  пик %s, первые 2 с %s, последние секунды %s Мбит/с\n' "$(padc "  профиль по секундам" 34)" "$sp_s" "$sp_pk" "$sp_fa" "$sp_la"
        res_put "$tag" "$([ $dir = down ] && echo BD || echo BU)" "$sp_burst"
        res_put "$tag" "$([ $dir = down ] && echo PD || echo PU)" "$sp_la"
        [ "$sp_burst" = 1 ] && printf '  %s %s\n' "$(padc "" 34)" "всплеск в начале, затем «полка»: так выглядит ограничение скорости (шейпер) на пути"
      fi
    fi
    if [ -n "$pingto" ]; then
      parse_ping "$TMPD/lp.$tag.$dir" "$lp_n"
      res_put "$tag" "$([ $dir = down ] && echo LD || echo LU)" "$PG_AVG"
      res_put "$tag" "$([ $dir = down ] && echo LDL || echo LUL)" "$PG_LOSS"
      printf '  %s RTT %s мс, потери %s%%\n' "$(padc "  пинг до ${pingto} под нагрузкой" 34)" "$PG_AVG" "$PG_LOSS"
    fi
    if [ "$multi" -gt 1 ]; then
      mb4=$(pick_mb "${mbps:-0}" "$multi")
      r=$(xfer_fit "$p" "$dir" "$multi" "$mb4" "$hs"); mbps=${r%% *}
      res_put "$tag" "$([ $dir = down ] && echo D4 || echo U4)" "$mbps"
      printf '  %s %8s Мбит/с   (%s МБ суммарно, %s с)\n' "$(padc "$([ $dir = down ] && echo "скачивание, $multi пот." || echo "загрузка, $multi пот.")" 34)" "$mbps" "$(awk -v b="$(echo "$r" | awk '{print $2}')" 'BEGIN { printf "%.0f", b / 1048576 }')" "$(echo "$r" | awk '{print $3}')"
    fi
  done
}
seg_test() {
  local tag=$1 runner=$2 ip=$3 port=$4 r mbps mb=8 k=0 t
  while :; do
    r=$(rx "$runner" R_SEG "$ip" "$port" "$mb" 2>&1 | tail -n 1); k=$((k + 1))
    if ! [[ "$r" =~ ^[0-9.]+\ [0-9]+\ [0-9.]+$ ]]; then echo "  не удалось: ${r:-нет ответа}"; return 1; fi
    t=${r##* }; mbps=${r%% *}
    # замер короче 60% целевого времени не вышел из медленного старта TCP: повторяем с большим объёмом (до 4 раз)
    if [ $k -ge 4 ] || [ "$mb" -ge 400 ] || ! awk -v t="$t" -v s="$XFER_SEC" 'BEGIN { exit !(t < s * 0.6) }'; then break; fi
    mb=$(awk -v m="$mb" -v t="$t" -v s="$XFER_SEC" 'BEGIN { if (t < 0.3) t = 0.3; m = m * s / t * 1.1; if (m > 400) m = 400; printf "%d", m }')
  done
  res_put "$tag" S "$mbps"; res_put "$tag" SMB "$mb"
  printf '  %s %8s Мбит/с   (%s МБ, %s с)\n' "$(padc "$5" 34)" "$mbps" "$(awk -v b="$(echo "$r" | awk '{print $2}')" 'BEGIN { printf "%.0f", b / 1048576 }')" "$t"
}

# масштабирование по числу потоков: 1/2/4/8 (вперёд) или 1/4 (назад); потолок одного потока и число потоков, после которого рост прекращается
seg_scale() {
  local tag=$1 runner=$2 ip=$3 port=$4 title=$5; shift 5
  local n r v best=0 bestn=1 line="" first="" mb t k
  mb=$(res_get "$tag" SMB); [[ "$mb" =~ ^[0-9]+$ ]] || mb=24
  [ "$mb" -gt 64 ] && mb=64   # на каждый поток; суммарный объём растёт вместе с числом потоков
  for n in "$@"; do
    r=$(rx "$runner" R_SEGN "$ip" "$port" "$mb" "$n" 2>&1 | tail -n 1)
    if ! [[ "$r" =~ ^[0-9.]+\ [0-9]+\ [0-9.]+$ ]]; then echo "  $title: не удалось (${r:-нет ответа})"; return 1; fi
    v=${r%% *}; res_put "$tag" "SC$n" "$v"
    [ -z "$first" ] && first=$v
    line="$line  ${n}: ${v}"
    if awk -v v="$v" -v b="$best" 'BEGIN { exit !(v > b) }'; then best=$v; fi
  done
  for n in "$@"; do
    v=$(res_get "$tag" "SC$n")
    if awk -v v="$v" -v b="$best" 'BEGIN { exit !(v >= b * 0.9) }'; then bestn=$n; break; fi
  done
  res_put "$tag" SCBEST "$best"; res_put "$tag" SCN "$bestn"; res_put "$tag" SC1 "$first"
  printf '  %s %s   Мбит/с по числу потоков\n' "$(padc "$title" 34)" "$line"
  printf '  %s потолок %s Мбит/с достигается при %s пот. (один поток даёт %s)\n' "$(padc "" 34)" "$best" "$bestn" "$first"
}

# Подробный клиентский end-to-end набор по текущему системному маршруту.
f_client_deep() {
  local expected="$1" relay="$2" domain="$3" long_mb="$4" streams="$5"
  local ip4 ip6 sysdns extdns doh dohstatus tlsout v bytes n r tcpdns thr_slow=0 tt
  echo "— внешний IPv4 и проверка маршрута"
  ip4=$(curl -4 -sS -m 12 https://api.ipify.org 2>/dev/null | tr -d '[:space:]')
  echo "IPv4 выхода: ${ip4:-нет ответа}"
  if [ -n "$expected" ] && [ "$ip4" = "$expected" ]; then echo "Путь IPv4 совпадает с публичным адресом BACKEND ($expected)."; echo "#KV route_backend_match=1"
  elif [ -n "$expected" ]; then echo "Путь IPv4 не совпадает с адресом BACKEND ($expected); маршрут через цепочку не подтверждён."; echo "#KV route_backend_match=0"; fi
  ip6=$(curl -6 -sS -m 8 https://api64.ipify.org 2>/dev/null | tr -d '[:space:]')
  case "$ip6" in *:*) : ;; *) ip6="" ;; esac   # api64 при отсутствии IPv6 отдаёт IPv4: это не IPv6-адрес
  echo "IPv6 выхода: ${ip6:-IPv6-маршрут не обнаружен}"
  if [ -n "$ip6" ] && [ -n "$expected" ] && [ "$ip4" = "$expected" ]; then echo "ВНИМАНИЕ: IPv4 совпал с BACKEND, но IPv6 доступен отдельно; проверьте маршрут IPv6 внутри туннеля."; fi
  echo "— DNS"
  if [ -n "$domain" ] && have dig; then
    sysdns=$(dig +time=2 +tries=1 +short A "$domain" 2>/dev/null | sort -u | tr '\n' ',')
    extdns=$(dig @1.1.1.1 +time=2 +tries=1 +short A "$domain" 2>/dev/null | sort -u | tr '\n' ',')
    sysdns=${sysdns%,}; extdns=${extdns%,}; tcpdns=${tcpdns%,}
    echo "DNS системы: ${sysdns:-нет ответа}; DNS 1.1.1.1: ${extdns:-нет ответа}"
    tcpdns=$(dig @1.1.1.1 +tcp +time=3 +tries=1 +short A "$domain" 2>/dev/null | sort -u | tr '\n' ',')
    tcpdns=${tcpdns%,}
    echo "DNS 1.1.1.1 TCP: ${tcpdns:-нет ответа}"
    if [ -n "$sysdns" ] && [ -n "$extdns" ] && [ "$sysdns" != "$extdns" ]; then echo "DNS-ответы различаются; возможны CDN или политика резолвера, это не доказательство подмены."; fi
  elif [ -n "$domain" ]; then echo "dig отсутствует: подробное сравнение DNS пропущено."; fi
  if [ -n "$domain" ]; then
    local dn dok=0 dtot=0 dfail=""
    for dn in "cloudflare-dns.com|https://cloudflare-dns.com/dns-query" "dns.google|https://dns.google/resolve" "dns.quad9.net|https://dns.quad9.net:5053/dns-query"; do
      dtot=$((dtot + 1))
      doh=$(curl -4 -sS -m 10 -H 'accept: application/dns-json' "${dn#*|}?name=$domain&type=A" 2>/dev/null | tr -d '\000')
      dohstatus=$(printf '%s' "$doh" | sed -n 's/.*"Status"[ ]*:[ ]*\([0-9][0-9]*\).*/\1/p')
      if [ -n "$dohstatus" ]; then dok=$((dok + 1)); echo "DNS-over-HTTPS ${dn%%|*}: Status $dohstatus"; else dfail="$dfail ${dn%%|*}"; echo "DNS-over-HTTPS ${dn%%|*}: нет ответа"; fi
    done
    # Cloudflare по адресу без имени (SNI): отличает фильтр по имени от фильтра по адресу
    doh=$(curl -4 -sS -m 10 -k -H 'accept: application/dns-json' "https://1.1.1.1/dns-query?name=$domain&type=A" 2>/dev/null | tr -d '\000')
    if printf '%s' "$doh" | grep -q '"Status"'; then echo "DNS-over-HTTPS Cloudflare по адресу 1.1.1.1 без SNI: ответ получен"; echo "#KV doh_ip_ok=1"; else echo "DNS-over-HTTPS Cloudflare по адресу 1.1.1.1 без SNI: нет ответа"; echo "#KV doh_ip_ok=0"; fi
    echo "#KV doh_ok=$dok"; echo "#KV doh_total=$dtot"; echo "#KV doh_fail=${dfail# }"
  fi
  echo "— TLS и протоколы"
  if [ -n "$domain" ] && have openssl; then
    for v in tls1_2 tls1_3; do
      tlsout=$(openssl s_client -connect "$relay:443" -servername "$domain" -"$v" -alpn 'h2,http/1.1' </dev/null 2>&1 | tr -d '\000')
      if printf '%s' "$tlsout" | grep -Eq 'Cipher is|Cipher[[:space:]]*:'; then echo "$v: handshake OK"; printf '%s\n' "$tlsout" | grep -Ei 'Protocol|Cipher|ALPN protocol|ALPN negotiated|Verify return code|verify error|notAfter' | head -n 8
      else echo "$v: handshake failed or unsupported"; printf '%s\n' "$tlsout" | grep -Ei 'error|alert|unsupported|refused|timed out' | head -n 4; fi
    done
    echo "JA3/JA4: числовой отпечаток и решение сетевого фильтра не измеряются этим endpoint-тестом."
  else echo "TLS 1.2/1.3: пропущено (нужны домен и OpenSSL)."; fi
  if [ -n "$domain" ]; then
    echo "HTTP/1.1: $(curl -4 --http1.1 -sS -o /dev/null -m 15 --resolve "$domain:443:$relay" -w 'http=%{http_version} code=%{http_code} tcp=%{time_connect} tls=%{time_appconnect} ttfb=%{time_starttransfer}' "https://$domain/" 2>&1)"
    if curl -V 2>/dev/null | grep -q HTTP2; then echo "HTTP/2: $(curl -4 --http2 -sS -o /dev/null -m 15 --resolve "$domain:443:$relay" -w 'http=%{http_version} code=%{http_code} tcp=%{time_connect} tls=%{time_appconnect} ttfb=%{time_starttransfer}' "https://$domain/" 2>&1)"; else echo "HTTP/2: curl без поддержки HTTP/2."; fi
    if curl -V 2>/dev/null | grep -q HTTP3; then echo "HTTP/3/QUIC: $(curl -4 --http3-only -sS -o /dev/null -m 15 --resolve "$domain:443:$relay" -w 'http=%{http_version} code=%{http_code} total=%{time_total}' "https://$domain/" 2>&1)"; else echo "HTTP/3/QUIC: curl без поддержки HTTP/3."; fi
    if curl -V 2>/dev/null | grep -qi ECH; then echo "ECH: клиентский curl заявляет поддержку; фактическое принятие зависит от DNS HTTPS/SVCB."; else echo "ECH: клиентский curl без поддержки ECH; браузерный режим не проверен."; fi
  fi
  echo "— порог передачи в обоих направлениях (каждый запрос — новое соединение)"
  for bytes in 8192 16384 32768 65536 262144 1048576; do
    r=$(curl -4 -sS -o /dev/null -m 25 -w '%{http_code} %{size_download} %{time_total} %{speed_download}' "https://speed.cloudflare.com/__down?bytes=$bytes" 2>&1)
    echo "download bytes=$bytes: ${r:-нет ответа}"
    tt=$(printf '%s' "$r" | awk '{ print $3 }'); awk -v t="${tt:-0}" 'BEGIN { exit !(t + 0 >= 1) }' && thr_slow=$((thr_slow + 1))
    if [ "$bytes" = 16384 ] || [ "$bytes" = 32768 ]; then r=$(curl -4 -sS -o /dev/null -m 25 -w '%{http_code} %{size_download} %{time_total} %{speed_download}' "https://speed.cloudflare.com/__down?bytes=$bytes" 2>&1); echo "download repeat bytes=$bytes: ${r:-нет ответа}"; fi
  done
  for bytes in 8192 16384 32768 65536 262144 1048576; do
    r=$(head -c "$bytes" /dev/zero 2>/dev/null | curl -4 -sS -o /dev/null -m 25 -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{http_code} %{size_upload} %{time_total} %{speed_upload}' https://speed.cloudflare.com/__up 2>&1)
    echo "upload bytes=$bytes: ${r:-нет ответа}"
    tt=$(printf '%s' "$r" | awk '{ print $3 }'); awk -v t="${tt:-0}" 'BEGIN { exit !(t + 0 >= 1) }' && thr_slow=$((thr_slow + 1))
    if [ "$bytes" = 16384 ] || [ "$bytes" = 32768 ]; then r=$(head -c "$bytes" /dev/zero 2>/dev/null | curl -4 -sS -o /dev/null -m 25 -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{http_code} %{size_upload} %{time_total} %{speed_upload}' https://speed.cloudflare.com/__up 2>&1); echo "upload repeat bytes=$bytes: ${r:-нет ответа}"; fi
  done
  echo "запросов с временем ≥1 с в пороговом тесте: $thr_slow из 12 (одиночный выброс около 2 с похож на потерянный SYN)"
  echo "#KV thr_slow=$thr_slow"
  echo "— повтор крупных передач: 3×1 МБ вниз и 3×1 МБ вверх, ошибки считаются (одиночный сбой TLS отличить от закономерного можно только повтором)"
  local rep_ok rep_bad rep_msg
  for dirn in down up; do
    rep_ok=0; rep_bad=0; rep_msg=""
    for n in 1 2 3; do
      if [ "$dirn" = down ]; then r=$(curl -4 -sS -o /dev/null -m 25 -w '%{http_code}' "https://speed.cloudflare.com/__down?bytes=1048576" 2>&1)
      else r=$(head -c 1048576 /dev/zero 2>/dev/null | curl -4 -sS -o /dev/null -m 25 -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{http_code}' https://speed.cloudflare.com/__up 2>&1); fi
      if [ "${r: -3}" = 200 ] && ! printf '%s' "$r" | grep -q 'curl:'; then rep_ok=$((rep_ok + 1)); else rep_bad=$((rep_bad + 1)); rep_msg="$rep_msg $(printf '%s' "$r" | tr '\n' ' ' | cut -c1-90)"; fi
      sleep 1
    done
    echo "повтор 1 МБ ${dirn}: успешно $rep_ok из 3${rep_msg:+; ошибки:$rep_msg}"
    echo "#KV rep_${dirn}_bad=$rep_bad"
  done
  echo "— длительные передачи: $long_mb МБ, три независимых соединения"
  for n in 1 2 3; do r=$(curl -4 -sS -o /dev/null -m 75 -w '%{http_code} %{size_download} %{time_total} %{speed_download}' "https://speed.cloudflare.com/__down?bytes=$((long_mb * 1048576))" 2>&1); echo "long download $n/3: ${r:-нет ответа}"; done
  r=$(head -c 8388608 /dev/zero 2>/dev/null | curl -4 -sS -o /dev/null -m 75 -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{http_code} sent=%{size_upload} time=%{time_total} speed=%{speed_upload}' https://speed.cloudflare.com/__up 2>&1)
  echo "upload 8 MB: ${r:-нет ответа}"
  echo "— серия из 6 загрузок по 20 МБ подряд напрямую в Cloudflare (спад скорости к концу серии означает ограничение у провайдера клиента, а не у relay)"
  local ser="" sp
  for n in 1 2 3 4 5 6; do
    sp=$(head -c 20971520 /dev/zero 2>/dev/null | curl -4 -sS -o /dev/null -m 60 -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{http_code} %{speed_upload}' https://speed.cloudflare.com/__up 2>/dev/null)
    [ "${sp%% *}" = 200 ] && ser="$ser $(awk -v b="${sp#* }" 'BEGIN { printf "%.0f", b * 8 / 1000000 }')"
  done
  echo "скорость загрузки по порядку, Мбит/с:${ser:- нет данных}"
  echo "#KV dir_up_series=${ser# }"
}

# Проверка поведения relay на «чужие» запросы: что увидит сканер или случайный посетитель. Всё, кроме секретного пути, должно выглядеть как обычный сайт.
f_probe() {
  local relay=$1 domain=$2 bad=0 r code lab hd srv hsts alt cn ipc c80 u
  if [ -z "$domain" ]; then echo "домен не указан: пробы сайта пропущены"; echo "#KV pr_skipped=1"; return 0; fi
  u="https://$domain"
  probe() { # метка, остальные аргументы curl
    lab=$1; shift
    r=$(curl -4 -sS -m 12 -o /dev/null -w '%{http_code} %{size_download} %{http_version} %{time_total}' "$@" 2>&1 | tr -d '\000' | tr '\n' ' ')
    code=${r%% *}
    case "$code" in 000 | 5[0-9][0-9] | "") bad=$((bad + 1)); echo "$lab: ОТКЛОНЕНИЕ: ${r:-нет ответа}" ;; *) echo "$lab: HTTP $code, ${r#* }" ;; esac
  }
  echo "— запросы, которые отправляют сканеры и случайные посетители (ожидается ответ обычного сайта: 200, 301, 403 или 404, без обрывов и ошибок 5xx)"
  probe "GET /" --resolve "$domain:443:$relay" "$u/"
  probe "GET /robots.txt" --resolve "$domain:443:$relay" "$u/robots.txt"
  probe "GET /favicon.ico" --resolve "$domain:443:$relay" "$u/favicon.ico"
  probe "GET несуществующий путь" --resolve "$domain:443:$relay" "$u/rb-probe-$RANDOM$RANDOM"
  probe "GET /admin" --resolve "$domain:443:$relay" "$u/admin"
  probe "GET /.env" --resolve "$domain:443:$relay" "$u/.env"
  probe "GET /wp-login.php" --resolve "$domain:443:$relay" "$u/wp-login.php"
  probe "POST /" --resolve "$domain:443:$relay" -X POST -d 'x=1' "$u/"
  probe "OPTIONS /" --resolve "$domain:443:$relay" -X OPTIONS "$u/"
  probe "HEAD /" --resolve "$domain:443:$relay" -I "$u/"
  probe "HTTP/1.0 GET /" --resolve "$domain:443:$relay" --http1.0 "$u/"
  probe "GET / по IP без SNI" -k "https://$relay/"
  ipc=$(curl -4 -sS -m 10 -k -o /dev/null -w '%{http_code}' "https://$relay/" 2>/dev/null)
  probe "GET / с чужим SNI" -k --resolve "other.example.com:443:$relay" "https://other.example.com/"
  hd=$(curl -4 -sSI -m 12 --resolve "$domain:443:$relay" "$u/" 2>/dev/null | tr -d '\r\000')
  srv=$(printf '%s\n' "$hd" | sed -n 's/^[Ss]erver: *//p' | head -n1)
  hsts=$(printf '%s\n' "$hd" | grep -ic '^strict-transport-security')
  alt=$(printf '%s\n' "$hd" | grep -ic '^alt-svc')
  echo "заголовок Server: ${srv:-нет}; HSTS: $([ "${hsts:-0}" -gt 0 ] && echo есть || echo нет); Alt-Svc (HTTP/3): $([ "${alt:-0}" -gt 0 ] && echo есть || echo нет)"
  if have openssl; then
    cn=$(openssl s_client -connect "$relay:443" </dev/null 2>/dev/null | openssl x509 -noout -subject 2>/dev/null | sed 's/^subject= *//' | head -n1)
    echo "сертификат без SNI (так видит сервер сканер по IP): ${cn:-соединение без сертификата}"
    echo "#KV pr_nosni_cn=${cn}"
  fi
  c80=$(curl -4 -sS -m 8 -o /dev/null -w '%{http_code} %{redirect_url}' "http://$relay/" 2>/dev/null)
  echo "порт 80: ${c80:-не отвечает}"
  echo "#KV pr_bad=$bad"
  echo "#KV pr_server=${srv}"
  echo "#KV pr_hsts=${hsts:-0}"
  echo "#KV pr_altsvc=${alt:-0}"
  echo "#KV pr_ip_code=${ipc}"
  echo "#KV pr_80=${c80%% *}"
}

# Настоящий клиентский путь: клиентский Xray по ссылке vless:// проходит XHTTP/TLS на relay → backend → интернет. Ссылка нигде не выводится и не сохраняется.
# Клиентский Xray для проверок настоящего пути: из PATH или скачанный во временную папку $1. Печатает путь, сообщения идут в stderr; код 1 — Xray получить не удалось
cc_xray_get() {
  local tmp=$1 xray asset
  xray=$(command -v xray 2>/dev/null)
  if [ -z "$xray" ]; then
    case "$(uname -s)-$(uname -m)" in
      Darwin-arm64) asset=Xray-macos-arm64-v8a.zip ;; Darwin-x86_64) asset=Xray-macos-64.zip ;;
      Linux-x86_64) asset=Xray-linux-64.zip ;; Linux-aarch64 | Linux-arm64) asset=Xray-linux-arm64-v8a.zip ;;
      MINGW* | MSYS* | CYGWIN*) asset=Xray-windows-64.zip ;; *) asset="" ;;
    esac
    if [ -z "$asset" ] || ! have unzip; then echo "нет готового Xray для этой системы или нет unzip: установите xray в PATH и повторите" >&2; return 1; fi
    echo "скачивание клиентского Xray ($asset) с github.com/XTLS/Xray-core во временную папку" >&2
    if ! curl -fsSL -m 180 -o "$tmp/x.zip" "https://github.com/XTLS/Xray-core/releases/latest/download/$asset" 2>/dev/null || ! unzip -o -q "$tmp/x.zip" -d "$tmp/xr" 2>/dev/null; then echo "не удалось скачать или распаковать Xray" >&2; return 1; fi
    xray=$(ls "$tmp/xr/xray" "$tmp/xr/xray.exe" 2>/dev/null | head -n1); chmod +x "$xray" 2>/dev/null
  fi
  "$xray" version >/dev/null 2>&1 || { echo "Xray не запускается" >&2; return 1; }
  echo "клиентский Xray: $("$xray" version 2>/dev/null | head -n1)" >&2
  printf '%s' "$xray"
}
# Конфиг клиентского Xray (SOCKS на 127.0.0.1:$2) по ссылке vless:// $1 → файл $3
cc_cfg_make() {
  python3 - "$1" "$2" "$3" <<'PY'
import json, sys, urllib.parse as u
link, port, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
x = u.urlparse(link)
q = {k: v[0] for k, v in u.parse_qs(x.query).items()}
uid = u.unquote(x.username or ""); host = x.hostname; prt = x.port or 443
net = q.get("type", "tcp"); sec = q.get("security", "none")
st = {"network": net, "security": sec}
if sec == "tls":
    st["tlsSettings"] = {"serverName": q.get("sni") or q.get("host") or host, "fingerprint": q.get("fp", "chrome"), "alpn": (q.get("alpn") or "h2").split(",")}
elif sec == "reality":
    st["realitySettings"] = {"serverName": q.get("sni", ""), "fingerprint": q.get("fp", "chrome"), "publicKey": q.get("pbk", ""), "shortId": q.get("sid", ""), "spiderX": q.get("spx", "")}
if net == "xhttp":
    xs = {"path": q.get("path", "/"), "mode": q.get("mode", "auto")}
    if q.get("host"): xs["host"] = q["host"]
    if q.get("extra"): xs["extra"] = json.loads(q["extra"])
    st["xhttpSettings"] = xs
elif net == "ws":
    st["wsSettings"] = {"path": q.get("path", "/"), "headers": {"Host": q.get("host", "")}}
elif net == "grpc":
    st["grpcSettings"] = {"serviceName": q.get("serviceName", "")}
vs = {"address": host, "port": prt, "id": uid, "encryption": q.get("encryption", "none")}
if q.get("flow"): vs["flow"] = q["flow"]
cfg = {"log": {"loglevel": "warning"},
       "inbounds": [{"listen": "127.0.0.1", "port": port, "protocol": "socks", "settings": {"udp": False}}],
       "outbounds": [{"protocol": "vless", "settings": vs, "streamSettings": st}]}
json.dump(cfg, open(out, "w"))
PY
}

f_client_chain() {
  local backend=$1 streams=$2 xray tmp pid="" port=21485 asset ip lat code i rnd order pth u d sN uN
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/rbchain.XXXXXX" 2>/dev/null || mktemp -d)
  cc_done() { [ -n "$pid" ] && kill "$pid" 2>/dev/null; rm -rf "$tmp"; }
  have python3 && python3 -c 'import json, urllib.parse' 2>/dev/null || { echo "нужен python3: тест настоящего пути пропущен"; echo "#KV cc_skipped=1"; cc_done; return 0; }
  xray=$(cc_xray_get "$tmp") || { echo "#KV cc_skipped=1"; cc_done; return 0; }
  cc_cfg_make "$CLIENT_LINK" "$port" "$tmp/c.json" || { echo "ссылка не разобрана (поддерживаются vless:// с xhttp, tcp, ws, grpc; tls или reality)"; echo "#KV cc_skipped=1"; cc_done; return 0; }
  "$xray" run -c "$tmp/c.json" >"$tmp/x.log" 2>&1 </dev/null &
  pid=$!
  sleep 3
  ip=$(curl -4 -s --max-time 25 -x "socks5h://127.0.0.1:$port" https://api.ipify.org 2>/dev/null | tr -d '[:space:]')
  echo "выходной IP клиентского пути: ${ip:-нет ответа} (ожидается IP BACKEND: ${backend:-?})"
  if [ -z "$ip" ]; then echo "клиентский Xray не получил ответа; журнал (UUID скрыт):"; sed 's/[0-9a-f]\{8\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{12\}/<uuid>/g' "$tmp/x.log" | tail -n 6; echo "#KV cc_exit_ip="; cc_done; return 0; fi
  for i in 1 2 3 4 5 6; do curl -s -o /dev/null -m 15 -x "socks5h://127.0.0.1:$port" -w '%{http_code} ttfb=%{time_starttransfer}\n' https://www.google.com/generate_204; sleep 0.3; done >"$tmp/lat"
  lat=$(awk '{ sub(/ttfb=/, "", $2); s += $2; n++ } END { if (n) printf "%.0f", s / n * 1000; else print 0 }' "$tmp/lat")
  code=$(tail -n 1 "$tmp/lat" | awk '{ print $1 }')
  echo "задержка до первого байта по настоящему пути: ${lat} мс (среднее из 6)"
  mbq() { awk -v b="$1" 'BEGIN { printf "%.1f", b * 8 / 1000000 }'; }
  cdown() { local r; r=$(curl -s -o /dev/null -m 25 -x "socks5h://127.0.0.1:$port" -w '%{speed_download} %{http_code}' 'https://speed.cloudflare.com/__down?bytes=90000000' 2>/dev/null); [ "${r##* }" = 200 ] && echo "${r%% *}"; }
  cup() { head -c 20971520 /dev/zero 2>/dev/null | curl -s -o /dev/null -m 45 -x "socks5h://127.0.0.1:$port" -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{speed_upload} %{http_code}' 'https://speed.cloudflare.com/__up' 2>/dev/null | awk '$2 == 200 { print $1 }'; }
  cmed() { sort -n | awk '{ a[NR] = $1 } END { if (NR == 0) print ""; else if (NR % 2) print a[(NR + 1) / 2]; else printf "%.0f\n", (a[NR / 2] + a[NR / 2 + 1]) / 2 }'; }
  clist() { awk '{ printf "%s%.1f", (NR > 1 ? " / " : ""), $1 * 8 / 1000000 }' "$1"; }
  echo "— прогрев (не учитывается), затем пять замеров скорости"
  cup >/dev/null; cdown >/dev/null
  : >"$tmp/up"; : >"$tmp/dn"
  for rnd in 1 2 3 4 5; do u=$(cup); d=$(cdown); [ -n "$u" ] && echo "$u" >>"$tmp/up"; [ -n "$d" ] && echo "$d" >>"$tmp/dn"; done
  u=$(cmed <"$tmp/up"); d=$(cmed <"$tmp/dn")
  echo "по настоящему пути: скачивание, 1 поток: $([ -n "$d" ] && echo "$(mbq "$d") Мбит/с (медиана; замеры $(clist "$tmp/dn"))" || echo недоступно)"
  echo "по настоящему пути: загрузка, 1 поток: $([ -n "$u" ] && echo "$(mbq "$u") Мбит/с (медиана; замеры $(clist "$tmp/up"))" || echo недоступно)"
  i=1; local pids=""
  while [ "$i" -le "$streams" ]; do ( curl -s -o /dev/null -m 25 -x "socks5h://127.0.0.1:$port" -w '%{http_code} %{speed_download}\n' 'https://speed.cloudflare.com/__down?bytes=50000000' >"$tmp/dN.$i" 2>/dev/null ) & pids="$pids $!"; i=$((i + 1)); done; wait $pids
  sN=$(cat "$tmp"/dN.* 2>/dev/null | awk '$1 == 200 { s += $2 } END { if (s > 0) print s }')
  i=1; pids=""
  while [ "$i" -le "$streams" ]; do ( head -c 12582912 /dev/zero 2>/dev/null | curl -s -o /dev/null -m 45 -x "socks5h://127.0.0.1:$port" -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{http_code} %{speed_upload}\n' 'https://speed.cloudflare.com/__up' >"$tmp/uN.$i" 2>/dev/null ) & pids="$pids $!"; i=$((i + 1)); done; wait $pids
  uN=$(cat "$tmp"/uN.* 2>/dev/null | awk '$1 == 200 { s += $2 } END { if (s > 0) print s }')
  echo "по настоящему пути: скачивание, $streams потока(ов): $([ -n "$sN" ] && echo "$(mbq "$sN") Мбит/с суммарно" || echo недоступно)"
  echo "по настоящему пути: загрузка, $streams потока(ов): $([ -n "$uN" ] && echo "$(mbq "$uN") Мбит/с суммарно" || echo недоступно)"
  echo "#KV cc_exit_ip=${ip}"; echo "#KV cc_lat=${lat}"; echo "#KV cc_code=${code}"
  [ -n "$d" ] && echo "#KV cc_down1=$(mbq "$d")"
  [ -n "$u" ] && echo "#KV cc_up1=$(mbq "$u")"
  [ -s "$tmp/up" ] && echo "#KV cc_up1_min=$(sort -n "$tmp/up" | head -n1 | awk '{ printf "%.1f", $1 * 8 / 1000000 }')" && echo "#KV cc_up1_max=$(sort -n "$tmp/up" | tail -n1 | awk '{ printf "%.1f", $1 * 8 / 1000000 }')"
  [ -n "$sN" ] && echo "#KV cc_downN=$(mbq "$sN")"
  [ -n "$uN" ] && echo "#KV cc_upN=$(mbq "$uN")"
  cc_done
}

# Ротация соединений моста. cfg — только прочитать срок жизни соединений из конфига BACKEND; test — ещё и проверить на практике:
# на BACKEND временно ставится короткий срок $3, по настоящему клиентскому пути идут медленные загрузка и выгрузка, параллельно открываются новые потоки;
# прежний конфиг возвращается всегда (при прерывании — по ловушке, на BACKEND есть страховочный таймер на 15 минут)
f_rotate_chain() {
  local mode=$1 relay=$2 rng=$3 size=24000000 rate=200k port=21486 tmp pid="" xray applied=0 ip i=0 n0 n1 newc tot=0 bad=0 pd pu dc="" ds=0 uc="" us=0 okd=0 oku=0 pass=1 P
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/rbrot.XXXXXX" 2>/dev/null || mktemp -d)
  rr_restore() { local rc; rx bs R_ROTATE restore; rc=$?; [ $rc -eq 0 ] && applied=0; return $rc; }
  rr_done() { [ -n "$pid" ] && kill "$pid" 2>/dev/null; [ "$applied" = 1 ] && rr_restore >/dev/null 2>&1; rm -rf "$tmp"; }
  trap 'echo "прервано: возвращаю прежний конфиг моста"; rr_done; exit 130' INT TERM
  echo "— срок жизни соединений моста в конфиге BACKEND"
  rx bs R_ROTATE status || { echo "#KV rot_skipped=1"; rr_done; return 0; }
  if [ "$mode" != test ]; then rr_done; return 0; fi
  have python3 && have curl || { echo "нужны python3 и curl: проверка ротации пропущена"; echo "#KV rot_skipped=1"; rr_done; return 0; }
  xray=$(cc_xray_get "$tmp") || { echo "#KV rot_skipped=1"; rr_done; return 0; }
  cc_cfg_make "$CLIENT_LINK" "$port" "$tmp/c.json" || { echo "ссылка не разобрана: проверка ротации пропущена"; echo "#KV rot_skipped=1"; rr_done; return 0; }
  P="socks5h://127.0.0.1:$port"
  echo "— на BACKEND временно ставится срок жизни соединений $rng с, мост перезапускается"
  applied=1
  if ! rx bs R_ROTATE set "$rng"; then
    echo "не удалось применить временный срок: прежний конфиг моста возвращается"
    rr_restore; echo "#KV rot_skipped=1"; rr_done; return 0
  fi
  "$xray" run -c "$tmp/c.json" >"$tmp/x.log" 2>&1 </dev/null &
  pid=$!
  sleep 3
  ip=$(curl -4 -s --max-time 25 -x "$P" https://api.ipify.org 2>/dev/null | tr -d '[:space:]')
  if [ -z "$ip" ]; then
    echo "клиентский путь не отвечает после перезапуска моста: проверка прервана"
    rr_restore; echo "#KV rot_skipped=1"; rr_done; return 0
  fi
  rx bs R_ROTATE peers "$relay" >"$tmp/seen" 2>/dev/null; n0=$(wc -l <"$tmp/seen" | tr -d ' ')
  echo "— по клиентскому пути идут загрузка и выгрузка по $size байт (около 2 минут), каждые 10 с открывается новый поток; соединений моста в начале: $n0"
  curl -s -o /dev/null -m 220 --limit-rate "$rate" -x "$P" -w '%{http_code} %{size_download}' "https://speed.cloudflare.com/__down?bytes=$size" >"$tmp/down" 2>/dev/null &
  pd=$!
  head -c "$size" /dev/zero 2>/dev/null | curl -s -o /dev/null -m 220 --limit-rate "$rate" -x "$P" -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{http_code} %{size_upload}' 'https://speed.cloudflare.com/__up' >"$tmp/up" 2>/dev/null &
  pu=$!
  while kill -0 "$pd" 2>/dev/null || kill -0 "$pu" 2>/dev/null; do
    sleep 10; i=$((i + 1))
    rx bs R_ROTATE peers "$relay" >>"$tmp/seen" 2>/dev/null
    tot=$((tot + 1))
    [ "$(curl -s -o /dev/null -m 20 -w '%{http_code}' -x "$P" https://www.google.com/generate_204 2>/dev/null)" = 204 ] || bad=$((bad + 1))
  done
  wait "$pd" "$pu" 2>/dev/null || true
  kill "$pid" 2>/dev/null; pid=""
  n1=$(sort -u "$tmp/seen" | wc -l | tr -d ' '); newc=$((n1 - n0))
  echo "— возврат прежнего конфига моста"
  if ! rr_restore; then echo "ВНИМАНИЕ: прежний конфиг моста не вернулся сразу; он вернётся сам в течение 15 минут"; fi
  read -r dc ds <"$tmp/down" 2>/dev/null || true; read -r uc us <"$tmp/up" 2>/dev/null || true
  [ "${dc:-}" = 200 ] && [ "${ds:-0}" -ge "$size" ] 2>/dev/null && okd=1
  [ "${uc:-}" = 200 ] && [ "${us:-0}" -ge "$size" ] 2>/dev/null && oku=1
  if [ $okd = 1 ]; then echo "загрузка дошла целиком (${ds} байт)"; else echo "загрузка не дошла: HTTP ${dc:-нет ответа}, получено ${ds:-0} из $size байт"; pass=0; fi
  if [ $oku = 1 ]; then echo "выгрузка дошла целиком (${us} байт)"; else echo "выгрузка не дошла: HTTP ${uc:-нет ответа}, отправлено ${us:-0} из $size байт"; pass=0; fi
  if [ "$bad" -eq 0 ]; then echo "новые потоки во время ротации: открылись все ($tot из $tot)"; else echo "новые потоки во время ротации: не открылись $bad из $tot"; pass=0; fi
  if [ "$newc" -ge 1 ]; then echo "ротация наблюдалась: за время проверки появилось новых соединений моста: $newc"
  else echo "ротация не замечена: новых соединений моста нет; результат по загрузкам не показателен"; pass=0; fi
  echo "#KV rot_run=1"; echo "#KV rot_pass=$pass"; echo "#KV rot_new=$newc"; echo "#KV rot_bad=$bad"; echo "#KV rot_tot=$tot"; echo "#KV rot_down=$okd"; echo "#KV rot_up=$oku"
  rr_done
}

# Прямые пробы клиента к BACKEND: ICMP, TCP на несколько портов (открыт, отказ RST или тишина), трасса TCP. Результат сопоставляется с захватом на BACKEND.
f_backend_direct() {
  local ip=$1 ports=$2 p n t rc open="" refused="" tmo="" ic loss
  echo "— ICMP: 5 эхо-запросов с клиента на $ip"
  ic=$(eval "$(ping_cmd 5 "$ip")" 2>&1 | tr -d '\000')
  loss=$(printf '%s\n' "$ic" | grep -oE '[0-9.]+% packet loss|[0-9.]+% loss' | head -n1 | sed 's/%.*//')
  echo "потери ICMP: ${loss:-н/д}%"
  echo "#KV bk_icmp_loss=${loss:-}"
  echo "— TCP: по 2 попытки на каждый порт (открыт, отказ RST означает «хост достижим, порт закрыт», тишина — пакет потерян или отброшен)"
  for p in $ports; do
    for n in 1 2; do
      t=$(curl -s -o /dev/null --connect-timeout 3 -m 4 -w '%{time_connect}' "telnet://$ip:$p" 2>/dev/null </dev/null); rc=$?
      if [ "$rc" -eq 0 ] && awk -v v="${t:-0}" 'BEGIN { exit !(v > 0) }'; then echo "порт $p, попытка $n: открыт ($(awk -v v="$t" 'BEGIN { printf "%.0f", v * 1000 }') мс)"; case " $open " in *" $p "*) : ;; *) open="$open $p" ;; esac
      elif [ "$rc" -eq 7 ]; then echo "порт $p, попытка $n: отказ в соединении (RST): хост ответил, порт закрыт"; case " $refused " in *" $p "*) : ;; *) refused="$refused $p" ;; esac
      elif [ "$rc" -eq 28 ] || [ "$rc" -eq 0 ]; then echo "порт $p, попытка $n: тишина за 3 с (SYN без ответа)"; case " $tmo " in *" $p "*) : ;; *) tmo="$tmo $p" ;; esac
      else echo "порт $p, попытка $n: ошибка curl $rc"; fi
    done
  done
  echo "#KV bk_open=${open# }"; echo "#KV bk_refused=${refused# }"; echo "#KV bk_timeout=${tmo# }"
  if have mtr && [ "$(id -u)" = 0 ]; then
    p=${ports%% *}
    echo "— трасса TCP на порт $p (где обрывается именно TCP; сравните с маршрутом ICMP)"
    mtr -rwn -T -P "$p" -c 12 "$ip" 2>&1 | tr -d '\000' >"${TMPD:-/tmp}/bk_tcpmtr.out"
    tail -n 12 "${TMPD:-/tmp}/bk_tcpmtr.out"
    echo "— контроль: та же трасса TCP до relay:443 (адрес, который заведомо проходит) и до backend:443"
    mtr -rwn -T -P 443 -c 8 "$RELAY_IP" 2>&1 | tr -d '\000' >"${TMPD:-/tmp}/bk_ctl_relay.out"
    mtr -rwn -T -P 443 -c 8 "$ip" 2>&1 | tr -d '\000' >"${TMPD:-/tmp}/bk_ctl_bk443.out"
    local lh f hh
    lh() { awk '/\|--/ { h = $1; sub(/\.\|--.*/, "", h); if ($2 != "???") { lh = h; la = $2 } } END { printf "%s %s", lh + 0, la }' "$1"; }
    echo "TCP-трасса до backend:$p — последний ответивший хоп: $(lh "${TMPD:-/tmp}/bk_tcpmtr.out")"
    echo "TCP-трасса до backend:443 — последний ответивший хоп: $(lh "${TMPD:-/tmp}/bk_ctl_bk443.out")"
    echo "TCP-трасса до relay:443 (контроль) — последний ответивший хоп: $(lh "${TMPD:-/tmp}/bk_ctl_relay.out")"
    echo "#KV tr_bk_hop=$(lh "${TMPD:-/tmp}/bk_tcpmtr.out" | cut -d' ' -f1)"
    echo "#KV tr_bk443_hop=$(lh "${TMPD:-/tmp}/bk_ctl_bk443.out" | cut -d' ' -f1)"
    echo "#KV tr_relay_hop=$(lh "${TMPD:-/tmp}/bk_ctl_relay.out" | cut -d' ' -f1)"
  fi
}

# Внешняя проверка: открыт ли порт BACKEND с разных точек мира (check-host.net). Нужна только по согласию: на сервис передаётся IP BACKEND.
f_ext_check() {
  local ip=$1 port=$2 req id res
  have python3 || { echo "нужен python3: внешняя проверка пропущена"; echo "#KV ext_skipped=1"; return 0; }
  req=$(curl -sS -m 20 -H 'Accept: application/json' "https://check-host.net/check-tcp?host=$ip:$port&max_nodes=20" 2>/dev/null)
  id=$(printf '%s' "$req" | python3 -c 'import sys, json
try: print(json.load(sys.stdin).get("request_id", ""))
except Exception: print("")' 2>/dev/null)
  [ -n "$id" ] || { echo "check-host.net не принял запрос"; echo "#KV ext_skipped=1"; return 0; }
  echo "запрос принят, ждём ответов от узлов (10 с)"
  sleep 10
  res=$(curl -sS -m 20 -H 'Accept: application/json' "https://check-host.net/check-result/$id" 2>/dev/null)
  printf '%s' "$res" | python3 -c 'import sys, json
try: d = json.load(sys.stdin)
except Exception:
    print("ответ check-host.net не разобран"); print("#KV ext_skipped=1"); sys.exit(0)
ru = [0, 0]; wd = [0, 0]; okn = []; badn = []
for node, v in d.items():
    if v is None: continue
    if v and isinstance(v[0], list): v = v[0]
    ok = bool(v) and isinstance(v[0], dict) and "time" in v[0]
    g = ru if node.startswith("ru") else wd
    g[1] += 1
    if ok: g[0] += 1; okn.append(node.split(".")[0])
    else: badn.append(node.split(".")[0])
print("из RU: порт открыт на %d из %d узлов; из других стран: на %d из %d узлов" % (ru[0], ru[1], wd[0], wd[1]))
if badn: print("не подключились узлы: " + ", ".join(sorted(badn)))
print("#KV ext_ru_ok=%d\n#KV ext_ru_n=%d\n#KV ext_w_ok=%d\n#KV ext_w_n=%d" % (ru[0], ru[1], wd[0], wd[1]))'
}

# запрос согласия на внешнюю проверку
ask_ext() {
  EXT_CHECK="${RB_EXT_CHECK:-}"
  if [ -z "$EXT_CHECK" ] && [ -n "$BACKEND_IP" ]; then
    local ans
    printf '  %sВнешняя проверка доступности BACKEND с разных точек (check-host.net)%s %s(передаётся IP BACKEND; Enter — нет, y — да)%s: ' "$B" "$R" "$D" "$R"
    IFS= read -r ans </dev/tty || ans=""
    case "$ans" in y | Y | д | Д) EXT_CHECK=1 ;; *) EXT_CHECK=0 ;; esac
  fi
}

# запрос ссылки клиента (скрытый ввод); переменная RB_VLESS_LINK тоже подходит
ask_link() {
  CLIENT_LINK="${RB_VLESS_LINK:-}"
  if [ -z "$CLIENT_LINK" ]; then
    printf '  %sСсылка клиента vless://%s %s(Enter — пропустить; даёт замер настоящего пути клиент → relay → backend; ввод скрыт)%s: ' "$B" "$R" "$D" "$R"
    local old; old=$(stty -g </dev/tty 2>/dev/null); [ -n "$old" ] && stty -echo </dev/tty 2>/dev/null
    IFS= read -r CLIENT_LINK </dev/tty || CLIENT_LINK=""
    [ -n "$old" ] && stty "$old" </dev/tty 2>/dev/null
    echo
  fi
  CLIENT_LINK="${CLIENT_LINK//$'\r'/}"
  case "$CLIENT_LINK" in vless://* | "") : ;; *) echo "  ${BYLW}▲${R} ссылка должна начинаться с vless://: пропущено"; CLIENT_LINK="" ;; esac
}

# проверка ротации соединений моста: временно меняет конфиг BACKEND и дважды перезапускает мост; спрашивается только при ссылке клиента и адресе BACKEND (RB_ROTATE_TEST=1 включает, 0 отключает)
ask_rotate() {
  ROTATE_TEST="${RB_ROTATE_TEST:-}"
  if [ -z "$ROTATE_TEST" ] && [ -n "${CLIENT_LINK:-}" ] && [ -n "$BACKEND_IP" ] && [ "$HAVE_KEY" -eq 1 ]; then
    local ans
    printf '  %sПроверка ротации соединений моста%s %s(на время теста меняет срок жизни соединений на BACKEND и дважды перезапускает мост, потом возвращает прежний конфиг; Enter — нет, y — да)%s: ' "$B" "$R" "$D" "$R"
    IFS= read -r ans </dev/tty || ans=""
    case "$ans" in y | Y | д | Д) ROTATE_TEST=1 ;; *) ROTATE_TEST=0 ;; esac
  fi
  ROTATE_TEST="${ROTATE_TEST:-0}"
}

# ───────────────────────── приветствие и ввод ─────────────────────────
echo
printf '  '; grad_text "rbcheker"; printf '  %sv%s%s\n' "$D" "$RB_VERSION" "$R"
echo "  ${D}тест клиента → RELAY отдельно; RELAY → BACKEND → интернет (Xray)${R}"
echo

if ! { : </dev/tty; } 2>/dev/null; then
  echo "нет терминала для ввода адресов: запустите скрипт в интерактивной сессии"
  exit 1
fi

ask_host "IP relay" RELAY_IP 1
ask_host "IP backend" BACKEND_IP 0
ask_host "Домен relay (SNI, нужен для проверки сертификата)" DOMAIN 0

echo "  ${D}Приватный ключ root нужен, чтобы заглянуть внутрь серверов по SSH (состояние, скорость relay↔backend, тест через Xray).${R}"
if read_key "$TMPD/key.r" "Приватный ключ root для RELAY"; then
  HAVE_KEY=1
  ask_port "SSH-порт relay" RELAY_PORT 1119
  if [ -n "$BACKEND_IP" ]; then
    ask_port "SSH-порт backend" BACKEND_PORT 1119
    while true; do
      printf '  %sSSH-ключ backend такой же, как на relay?%s %s(Enter или 1 — да, 0 — нет)%s: ' "$B" "$R" "$D" "$R"
      IFS= read -r a </dev/tty || a=1
      a="${a//[[:space:]]/}"
      case "$a" in
        "" | 1) break ;;
        0) if read_key "$TMPD/key.b" "Приватный ключ root для BACKEND"; then BKEY_NEW=1; break; fi
           echo "  ${BYLW}▲${R} ключ не получен, ответьте ещё раз" ;;
        *) echo "  ${BRED}введите 1 или 0${R}" ;;
      esac
    done
  fi
else
  echo "  ${BYLW}▲${R} ключ не указан: серверы проверяются только снаружи (с клиента)"
fi
echo

# ───────────────────────── подготовка ─────────────────────────
case $PLAT in
  mac)
    DEV=$(route -n get 77.88.8.8 2>/dev/null | awk '/interface:/ { print $2; exit }')
    GW=$(route -n get default 2>/dev/null | awk '/gateway:/ { print $2; exit }')
    LOCAL_IP=$([ -n "$DEV" ] && ifconfig "$DEV" 2>/dev/null | awk '$1 == "inet" { print $2; exit }') ;;
  win)
    set -- $(route print -4 0.0.0.0 2>/dev/null | wincv | tr -d '\r' | awk '$1 == "0.0.0.0" && $2 == "0.0.0.0" && $3 ~ /^[0-9.]+$/ { print $5, $3, $4 }' | sort -n | head -n 1)
    GW="${2:-}"; LOCAL_IP="${3:-}"; DEV="$LOCAL_IP" ;;
  *)
    DEV=$(ip -4 route get 77.88.8.8 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}')
    LOCAL_IP=$(ip -4 route get 77.88.8.8 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit }}')
    GW=$(ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit }}') ;;
esac
if [ -z "$DEV" ]; then echo "не удалось определить сетевой интерфейс (нет маршрута по умолчанию?)"; exit 1; fi
PUB_IP=$(curl -4 -s -m 8 https://ifconfig.me 2>/dev/null); num_ok "${PUB_IP//./}" || PUB_IP="${LOCAL_IP:-?}"

if [ $IS_ROOT -eq 0 ] && [ $PLAT != win ]; then
  if [ $PLAT = mac ]; then warnm "запущено не от root: пинг идёт с интервалом 1 с (меньше пакетов), mtr недоступен. Запускайте через sudo"
  else warnm "запущено не от root: интервал пинга и mtr могут быть ограничены"; fi
fi
if [ $PLAT = win ]; then note "Windows: пинг идёт с интервалом 1 с (${COUNT} пакетов), маршруты строит pathping"; fi

if [ $PLAT = mac ]; then
  if ! have mtr && have brew; then
    if [ $IS_ROOT -eq 1 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
      run "Установка mtr через Homebrew" "sudo -u $SUDO_USER env HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1 $(command -v brew) install mtr"
    elif [ $IS_ROOT -eq 0 ]; then
      run "Установка mtr через Homebrew" "HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_ENV_HINTS=1 brew install mtr"
    fi
  fi
  have mtr || warnm "mtr не установлен: выполните «brew install mtr» и запускайте через sudo; маршруты будут пропущены"
elif [ $PLAT = linux ]; then
  miss=()
  have ping || miss+=(iputils-ping); have ip || miss+=(iproute2); have curl || miss+=(curl); have mtr || miss+=(mtr-tiny); have openssl || miss+=(openssl)
  if [ ${#miss[@]} -gt 0 ]; then
    if [ $IS_ROOT -eq 1 ] && have apt-get; then
      run "Установка недостающих пакетов: ${miss[*]}" "DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ${miss[*]}"
    else warnm "не хватает: ${miss[*]} (соответствующие проверки будут пропущены)"; fi
  fi
else
  have curl || warnm "curl не найден: проверки TCP/TLS будут пропущены"
fi
have ping || { echo "ping не найден: продолжать нельзя"; exit 1; }
have ssh || { [ $HAVE_KEY -eq 1 ] && warnm "ssh не найден: проверка серверов изнутри невозможна" && HAVE_KEY=0; }

ask_link
ask_ext
ask_rotate

# ───────────────────────── 1. параметры и доступ ─────────────────────────
report_start
printf '# rbcheker.sh v%s | %s UTC | клиент %s | relay %s | backend %s | домен %s\n' "$RB_VERSION" "$(date -u '+%F %T')" "$PUB_IP" "$RELAY_IP" "${BACKEND_IP:-нет}" "${DOMAIN:-нет}" | rawo
section "Параметры и доступ"
emit "  клиент: ${B}$PUB_IP${R}   интерфейс: $DEV   локальный IP: ${LOCAL_IP:-?}   шлюз: ${GW:-нет}   система: $PLAT"
emit "  relay: ${B}${RELAY_IP}${R}   backend: ${B}${BACKEND_IP:-не указан}${R}   домен (SNI): ${B}${DOMAIN:-не указан}${R}"

if [ $HAVE_KEY -eq 1 ]; then
  RKEY="$TMPD/key.r"; BKEY="$RKEY"; [ "$BKEY_NEW" = 1 ] && BKEY="$TMPD/key.b"; ssh_arrays
  if ssh_try rs; then RELAY_OK=1; okm "SSH root@$RELAY_IP:$RELAY_PORT: доступ есть"
  else failm "SSH relay: $(ssh_reason)"; fi
  if [ -n "$BACKEND_IP" ]; then
    try_backend() {
      if ssh_try bs_direct; then BK_MODE=direct; BACKEND_OK=1
      elif [ $RELAY_OK -eq 1 ] && ssh_try bs_via; then BK_MODE=via; BACKEND_OK=1
      else BACKEND_OK=0; fi
    }
    try_backend
    if [ $BACKEND_OK -eq 0 ] && grep -q 'Permission denied' "$TMPD/ssh.err" 2>/dev/null; then
      warnm "BACKEND не принял этот ключ"
      if read_key "$TMPD/key.b" "Приватный ключ root для BACKEND"; then BKEY="$TMPD/key.b"; ssh_arrays; try_backend; fi
    fi
    if [ $BACKEND_OK -eq 1 ]; then
      if [ "$BK_MODE" = direct ]; then okm "SSH root@$BACKEND_IP:$BACKEND_PORT: доступ напрямую"
      else okm "SSH root@$BACKEND_IP:$BACKEND_PORT: прямой SSH с клиента не проходит, доступ через relay (причина разбирается в разделе «Клиент → BACKEND напрямую»)"; fi
    else failm "SSH backend: $(ssh_reason)"; fi
  fi
  if [ $RELAY_OK -eq 1 ] || [ $BACKEND_OK -eq 1 ]; then
    if have ssh-agent && have ssh-add; then
      eval "$(ssh-agent -s 2>/dev/null)" >/dev/null 2>&1
      AGENT_PID="${SSH_AGENT_PID:-}"
      if ssh-add "$RKEY" >/dev/null 2>&1; then AGENT_OK=1; [ "$BKEY" != "$RKEY" ] && { ssh-add "$BKEY" >/dev/null 2>&1 || AGENT_OK=0; }; fi
    fi
    [ $AGENT_OK -eq 1 ] && note "ssh-agent запущен на время теста: ключ передаётся только на ваши серверы, чтобы померить канал relay↔backend самих серверов" || warnm "ssh-agent недоступен: скорость relay↔backend между серверами не измеряется"
  fi
  if [ $RELAY_OK -eq 1 ] && ! rs 'command -v mtr >/dev/null' </dev/null >/dev/null 2>&1; then
    ptty '  %sНа RELAY нет mtr%s — установить (apt-get install mtr-tiny)? %s[Y/n]%s: ' "$B" "$R" "$D" "$R"
    IFS= read -r a </dev/tty || a=n
    case "$a" in n | N | н | Н) : ;; *) run "Установка mtr на RELAY" "rs 'DEBIAN_FRONTEND=noninteractive apt-get update -qq; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq mtr-tiny'" "ssh root@relay apt-get install mtr-tiny" ;; esac
  fi
  if [ $BACKEND_OK -eq 1 ] && ! bs 'command -v mtr >/dev/null' </dev/null >/dev/null 2>&1; then
    ptty '  %sНа BACKEND нет mtr%s — установить (apt-get install mtr-tiny)? %s[Y/n]%s: ' "$B" "$R" "$D" "$R"
    IFS= read -r a </dev/tty || a=n
    case "$a" in n | N | н | Н) : ;; *) run "Установка mtr на BACKEND" "bs 'DEBIAN_FRONTEND=noninteractive apt-get update -qq; DEBIAN_FRONTEND=noninteractive apt-get install -y -qq mtr-tiny'" "ssh root@backend apt-get install mtr-tiny" ;; esac
  fi
fi

# ───────────────────────── адаптация нагрузки ─────────────────────────
LOCAL_CORES=2; LOCAL_MEM_MB=2048
case $PLAT in
  mac) LOCAL_CORES=$(sysctl -n hw.ncpu 2>/dev/null || echo 2); lm=$(sysctl -n hw.memsize 2>/dev/null || echo 2147483648); LOCAL_MEM_MB=$(awk -v b="$lm" 'BEGIN { printf "%d", b / 1048576 }') ;;
  linux) LOCAL_CORES=$(nproc 2>/dev/null || echo 2); LOCAL_MEM_MB=$(awk '/MemTotal:/ { printf "%d", $2 / 1024; exit }' /proc/meminfo 2>/dev/null) ;;
  win) LOCAL_CORES=${NUMBER_OF_PROCESSORS:-2}; LOCAL_MEM_MB=2048 ;;
esac
[[ "$LOCAL_CORES" =~ ^[0-9]+$ ]] || LOCAL_CORES=2
[[ "$LOCAL_MEM_MB" =~ ^[0-9]+$ ]] || LOCAL_MEM_MB=2048
WEAK_CORES=$LOCAL_CORES; WEAK_MEM_MB=$LOCAL_MEM_MB
RELAY_CORES=0; RELAY_MEM_MB=0; BACKEND_CORES=0; BACKEND_MEM_MB=0
R_CAPS='c=$(nproc 2>/dev/null || echo 1); m=$(awk "/MemTotal:/ {printf \"%d\", \$2/1024; exit}" /proc/meminfo 2>/dev/null); echo "${c:-1} ${m:-1024}"'
if [ "$RELAY_OK" -eq 1 ]; then
  caps=$(rs "$R_CAPS" 2>/dev/null); read -r RELAY_CORES RELAY_MEM_MB <<<"$caps"
  [[ "$RELAY_CORES" =~ ^[0-9]+$ ]] || RELAY_CORES=1
  [[ "$RELAY_MEM_MB" =~ ^[0-9]+$ ]] || RELAY_MEM_MB=1024
  [ "$RELAY_CORES" -lt "$WEAK_CORES" ] && WEAK_CORES=$RELAY_CORES
  [ "$RELAY_MEM_MB" -lt "$WEAK_MEM_MB" ] && WEAK_MEM_MB=$RELAY_MEM_MB
fi
if [ "$BACKEND_OK" -eq 1 ]; then
  caps=$(bs "$R_CAPS" 2>/dev/null); read -r BACKEND_CORES BACKEND_MEM_MB <<<"$caps"
  [[ "$BACKEND_CORES" =~ ^[0-9]+$ ]] || BACKEND_CORES=1
  [[ "$BACKEND_MEM_MB" =~ ^[0-9]+$ ]] || BACKEND_MEM_MB=1024
  [ "$BACKEND_CORES" -lt "$WEAK_CORES" ] && WEAK_CORES=$BACKEND_CORES
  [ "$BACKEND_MEM_MB" -lt "$WEAK_MEM_MB" ] && WEAK_MEM_MB=$BACKEND_MEM_MB
fi
if [ "$WEAK_CORES" -le 1 ] || [ "$WEAK_MEM_MB" -lt 1536 ]; then
  ADAPT_STREAMS=2; XFER_SEC=5; COUNT=40; MTR_COUNT=50; BIG_COUNT=15; ADAPT_LONG_MB=32; ADAPT_CLASS="бережный"
elif [ "$WEAK_CORES" -le 2 ] || [ "$WEAK_MEM_MB" -lt 3072 ]; then
  ADAPT_STREAMS=4; XFER_SEC=7; COUNT=60; MTR_COUNT=100; BIG_COUNT=30; ADAPT_LONG_MB=64; ADAPT_CLASS="сбалансированный"
else
  ADAPT_STREAMS=8; XFER_SEC=9; COUNT=100; MTR_COUNT=150; BIG_COUNT=50; ADAPT_LONG_MB=128; ADAPT_CLASS="расширенный"
fi
SCALE_ARGS=(1)
[ "$ADAPT_STREAMS" -ge 2 ] && SCALE_ARGS+=(2)
[ "$ADAPT_STREAMS" -ge 4 ] && SCALE_ARGS+=(4)
[ "$ADAPT_STREAMS" -ge 8 ] && SCALE_ARGS+=(8)
SCALE_ARGS_STR="${SCALE_ARGS[*]}"
emit "  ресурсы: клиент ${LOCAL_CORES} CPU / ${LOCAL_MEM_MB} МБ; RELAY ${RELAY_CORES:-н/д} CPU / ${RELAY_MEM_MB:-н/д} МБ; BACKEND ${BACKEND_CORES:-н/д} CPU / ${BACKEND_MEM_MB:-н/д} МБ"
emit "  профиль: ${ADAPT_CLASS}; до ${ADAPT_STREAMS} потоков; замер ${XFER_SEC} с; длительная передача ${ADAPT_LONG_MB} МБ"

snap C0
T_START=$SECONDS
if [ $RELAY_OK -eq 1 ]; then rx rs R_SNAP >"$TMPD/snap.relay.0" 2>/dev/null; fi
if [ $BACKEND_OK -eq 1 ]; then rx bs R_SNAP >"$TMPD/snap.backend.0" 2>/dev/null; fi

# ───────────────────────── 2. клиент ─────────────────────────
section "Клиент"
run "Система, ядро, процессор, память" "f_system" "date; hostname; uname -srm; ОС, CPU, память" '^(ОС|CPU|память|нагрузка|аптайм)'
have curl && run "Публичный IP и провайдер клиента (ASN, город)" "f_ipinfo" "curl -4 -sS https://ipinfo.io/json" '"(ip|city|org)"'
run "Адреса, маршруты, DNS-серверы" "f_netinfo" "параметры интерфейса $DEV, таблица маршрутов, DNS" 'nameserver'
run "Сетевой интерфейс: параметры, Wi-Fi, TCP-настройки" "f_nic" "параметры интерфейса, Wi-Fi, настройки TCP" 'mtu|status|RSSI|Noise|Tx Rate|PHY Mode|Channel|Speed|Link detected'
cp "$RT_OUT" "$TMPD/nic.out"
run "VPN и прокси на клиенте: включён ли VPN" "f_vpn" "маршрут до интернета, системный прокси, туннельные интерфейсы"
cp "$RT_OUT" "$TMPD/vpn.out"
VPN_PROCS=$(kvget "$TMPD/vpn.out" vpn_procs)
# VPN считается включённым, только если трафик до интернета реально идёт через туннельный интерфейс
# или в окружении задан прокси (его использует curl). Запущенное приложение в режиме локального прокси не мешает.
VPN_ACTIVE=0; VPN_WHY=""; VPN_KNOWN=1; VPN_IF=0
case "$DEV" in utun* | ipsec* | ppp* | tun* | tap* | wg*) VPN_ACTIVE=1; VPN_IF=1; VPN_WHY="маршрут до интернета идёт через туннельный интерфейс $DEV" ;; esac
VPN_ENVP=$(kvget "$TMPD/vpn.out" env_proxy)
if [ $VPN_ACTIVE -eq 0 ] && [ -n "$VPN_ENVP" ]; then VPN_ACTIVE=1; VPN_WHY="в окружении задан прокси ($VPN_ENVP), curl идёт через него"; fi
[ $PLAT = win ] && VPN_KNOWN=0
if [ $VPN_KNOWN -eq 1 ]; then
  if [ $VPN_ACTIVE -eq 1 ]; then warnm "VPN/прокси включён: ${VPN_WHY}. Тест идёт не напрямую — отключите VPN и повторите"
  else okm "VPN не включён: трафик теста идёт напрямую через $DEV"; fi
fi

if have curl; then
  run "Где находятся серверы: RELAY (ASN, город)" "f_ipinfo $RELAY_IP" "curl -4 -sS https://ipinfo.io/$RELAY_IP/json" '"(city|org)"'
  [ -n "$BACKEND_IP" ] && run "Где находятся серверы: BACKEND (ASN, город)" "f_ipinfo $BACKEND_IP" "curl -4 -sS https://ipinfo.io/$BACKEND_IP/json" '"(city|org)"'
fi

# ───────────────────────── 3. клиент → цепочка ─────────────────────────
section "Клиент → RELAY и BACKEND: задержки и потери (ICMP, ${COUNT} пакетов на цель)"
note "ICMP-потери не всегда равны потерям TCP, но потери на шлюзе или у контрольных адресов объясняют просадки скорости."
TL=()
[ -n "$GW" ] && TL+=("gateway|$GW")
TL+=("yandex|77.88.8.8" "vk|vk.com" "cloudflare|1.1.1.1" "relay|$RELAY_IP")
[ -n "$BACKEND_IP" ] && TL+=("backend|$BACKEND_IP")
for t in "${TL[@]}"; do par_start "p_${t%%|*}" "$(ping_cmd "$COUNT" "${t#*|}")"; done
par_wait "ICMP до ${#TL[@]} целей параллельно"
card "Пинг (ICMP): ${COUNT} пакетов на каждую цель"
for t in "${TL[@]}"; do
  par_raw "p_${t%%|*}" "Пинг: ${t%%|*} (${t#*|}), $COUNT пакетов" "$(ping_cmd "$COUNT" "${t#*|}" | sed 's/ | wincv//')"
  padd client "${t%%|*}" "${t#*|}" "$TMPD/par.p_${t%%|*}" "$COUNT"
  ping_line "client>${t%%|*}" "${t%%|*}"
done

emit ""; emit "${B}  Крупные пакеты (1400 байт): потери, зависящие от размера, указывают на MTU или фрагментацию${R}"
for t in "relay|$RELAY_IP" ${BACKEND_IP:+"backend|$BACKEND_IP"}; do par_start "b_${t%%|*}" "$(ping_cmd "$BIG_COUNT" "${t#*|}" 1400)"; done
par_wait "ICMP крупными пакетами"
for t in "relay|$RELAY_IP" ${BACKEND_IP:+"backend|$BACKEND_IP"}; do
  padd client "${t%%|*}-1400B" "${t#*|}" "$TMPD/par.b_${t%%|*}" "$BIG_COUNT"
  ping_line "client>${t%%|*}-1400B" "${t%%|*} (1400 Б)"
done

section "Клиент → RELAY и BACKEND: MTU пути"
MTU_NAME=(); MTU_VAL=()
MTU_T=("yandex|77.88.8.8" "relay|$RELAY_IP"); [ -n "$BACKEND_IP" ] && MTU_T+=("backend|$BACKEND_IP")
for t in "${MTU_T[@]}"; do par_start "mtu_${t%%|*}" "f_mtu ${t#*|}"; done
par_wait "MTU пути: ${#MTU_T[@]} цели параллельно"
card "MTU пути (двоичный поиск по размеру пакета без фрагментации)"
for t in "${MTU_T[@]}"; do
  par_raw "mtu_${t%%|*}" "MTU до ${t%%|*} (${t#*|})" "ping $PING_DF -s <размер> ${t#*|} (двоичный поиск)"
  MTU_NAME+=("${t%%|*}"); MTU_VAL+=("$(sed -n 's/.*MTU пути = \([0-9]*\).*/\1/p' "$TMPD/par.mtu_${t%%|*}")")
  if [ -n "${MTU_VAL[${#MTU_VAL[@]}-1]}" ]; then emit "  ${B}▸${R} $(padc "${t%%|*}" 26) MTU пути ${B}${MTU_VAL[${#MTU_VAL[@]}-1]}${R} байт"
  else emit "  ${B}▸${R} $(padc "${t%%|*}" 26) $(chip info "ICMP не проходит")"; fi
done

section "Клиент → RELAY и BACKEND: TCP-соединения (${PROBES} попыток)"
note "Каждая попытка — новое TCP-соединение. Соединение дольше 0.9 с значит, что первый SYN был потерян и ушёл на повтор."
if have curl; then
  par_start tp_relay443 "tcp_probe $RELAY_IP 443 https $PROBES"
  TPL=("relay443|relay:443|$RELAY_IP")
  if [ $HAVE_KEY -eq 1 ]; then par_start tp_relayssh "tcp_probe $RELAY_IP $RELAY_PORT ssh $PROBES"; TPL+=("relayssh|relay:$RELAY_PORT (ssh)|$RELAY_IP"); fi
  if [ $HAVE_KEY -eq 1 ] && [ -n "$BACKEND_IP" ]; then par_start tp_backendssh "tcp_probe $BACKEND_IP $BACKEND_PORT ssh $PROBES"; TPL+=("backendssh|backend:$BACKEND_PORT (ssh)|$BACKEND_IP"); fi
  par_wait "TCP-соединения: ${#TPL[@]} цели параллельно"
  for t in "${TPL[@]}"; do
    id=${t%%|*}; rest=${t#*|}; lbl=${rest%%|*}
    s=$(tcp_stats "$TMPD/par.tp_$id"); setv "TP_$id" "$s"
    read -r tn tok tfail tmin tavg tmax tsd tp95 tslow <<<"$s"
    card "TCP-соединения: $lbl"
    emit "    успешно ${tok} из ${tn}, connect: min ${tmin} / avg ${tavg} / max ${tmax} / p95 ${tp95} мс, джиттер ${tsd} мс, медленных (>0.9 с): ${tslow}"
    sv=0; if [ "$tn" -gt 0 ]; then pf=$(awk -v f="$tfail" -v n="$tn" 'BEGIN { printf "%.1f", f * 100 / n }'); sv=$(tcp_sev "$pf"); fi
    ps=$(awk -v f="$tslow" -v n="$tn" 'BEGIN { printf "%.1f", f * 100 / (n ? n : 1) }')
    if [ "$id" = backendssh ] && [ "$BK_MODE" = via ]; then
      emit "  ${B}▸${R} ${lbl}: $(chip info "ПРЯМОЙ ПУТЬ НЕ ПРОХОДИТ") прямое TCP-подключение с клиента к BACKEND не проходит; доступ проверен через RELAY. Причина (firewall BACKEND или блокировка на пути) определена в разделе «Клиент → BACKEND напрямую»."
    else
      c=$(sevcol "$sv"); emit "  ${B}▸${R} ${lbl}: отказов ${c}${pf:-0}%${R}, потерянных SYN (оценка по повторам) ${ps}%"
    fi
  done
else
  warnm "curl не найден: раздел пропущен"
fi

section "Клиент → RELAY и BACKEND: маршруты"
if [ $PLAT = win ]; then
  note "Windows: маршрут и потери по хопам строит pathping (медленнее mtr, ICMP-потери на промежуточных хопах часто ложные)."
  MT=("relay|$RELAY_IP" "yandex|77.88.8.8" "cloudflare|1.1.1.1")
  [ -n "$BACKEND_IP" ] && MT=("relay|$RELAY_IP" "backend|$BACKEND_IP" "yandex|77.88.8.8" "cloudflare|1.1.1.1")
  for t in "${MT[@]}"; do par_start "m_${t%%|*}" "pathping -n -q 25 -p 150 -h 25 -w 800 ${t#*|} | wincv"; done
  par_wait "pathping ${#MT[@]} целей параллельно"
  for t in "${MT[@]}"; do
    par_raw "m_${t%%|*}" "Маршрут (pathping): ${t%%|*} (${t#*|})" "pathping -n -q 25 -p 150 -h 25 ${t#*|}"
    pathping_to_mtr "$TMPD/par.m_${t%%|*}" >"$TMPD/mt.${t%%|*}"
    madd "client>${t%%|*}" "$TMPD/mt.${t%%|*}"; mtr_line "client>${t%%|*}" "${t%%|*}" "$TMPD/mt.${t%%|*}"
  done
elif have mtr && { [ $PLAT != mac ] || [ $IS_ROOT -eq 1 ]; }; then
  note "Хоп, на котором потери ≥2% не исчезают до самой цели, — возможный участок потерь. Потери только на промежуточном хопе обычно ложные (роутер режет ICMP). Цели проверяются по очереди: одновременные mtr перегружают ICMP-лимит роутера и дают ложные потери."
  if [ $IS_ROOT -eq 1 ]; then margs_long="-i 0.2 -c $MTR_COUNT"; margs_short="-i 0.2 -c 60"; else margs_long="-c 30"; margs_short="-c 30"; fi
  MT=("relay|$RELAY_IP|$margs_long")
  [ -n "$BACKEND_IP" ] && MT+=("backend|$BACKEND_IP|$margs_long")
  MT+=("yandex|77.88.8.8|$margs_short" "vk|vk.com|$margs_short" "cloudflare|1.1.1.1|$margs_short")
  card "Маршруты (mtr): цели по очереди, ${MTR_COUNT} проб до relay и backend"
  mi=0
  for t in "${MT[@]}"; do
    mi=$((mi + 1)); mname=${t%%|*}; mrest=${t#*|}; maddr=${mrest%%|*}; margs=${mrest#*|}
    par_start "m_$mname" "${TMO:+$TMO 240 }mtr -rwn $margs $maddr"
    par_wait "mtr $mi из ${#MT[@]}: $mname ($maddr)"
    par_raw "m_$mname" "Маршрут (mtr): $mname ($maddr)" "mtr -rwn $margs $maddr"
    madd "client>$mname" "$TMPD/par.m_$mname"; mtr_line "client>$mname" "$mname" "$TMPD/par.m_$mname"
  done
  # CGNAT: в первых хопах адрес из 100.64.0.0/10
  CGNAT=0
  if cat "$TMPD"/par.m_* 2>/dev/null | grep -qE '\|-- +100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.'; then
    CGNAT=1
    emit ""; emit "  ${B}▸${R} провайдер клиента использует ${B}CGNAT${R} (в маршруте адрес из диапазона 100.64.0.0/10): внешний ICMP до клиента не доходит, а число одновременных соединений и портов у такого NAT ограничено"
  fi
else
  warnm "mtr недоступен: раздел пропущен"
fi

section "Клиент → RELAY: TLS и HTTPS"
if have curl; then
  if have openssl; then
    run "TLS-рукопожатие с relay: версия, шифр, ALPN, сертификат" "f_tls $RELAY_IP '$DOMAIN'" "openssl s_client -connect $RELAY_IP:443 ${DOMAIN:+-servername $DOMAIN} -alpn h2" 'Protocol|Cipher is|ALPN|Verif|notAfter'
    cp "$RT_OUT" "$TMPD/tls.out"
  else warnm "openssl не найден: сертификат не проверен"; fi
  if [ -n "$DOMAIN" ]; then
    run "HTTPS к relay по домену ($DOMAIN → $RELAY_IP): dns / tcp / tls / первый байт" "f_curl https://$DOMAIN/ --resolve $DOMAIN:443:$RELAY_IP" "curl -4 --resolve $DOMAIN:443:$RELAY_IP https://$DOMAIN/  (×5)"
    read -r RL_TCP RL_TLS RL_TTFB <<<"$(curl_avg "$RT_OUT")"
    curl_line "до relay" "$RT_OUT"
  fi
  run "Яндекс: dns / tcp / tls / первый байт" "f_curl https://ya.ru" "curl -4 -w '…' https://ya.ru  (×5)"
  curl_line "Яндекс" "$RT_OUT"
  run "VK" "f_curl https://vk.com" "curl -4 -w '…' https://vk.com  (×5)"
  curl_line "VK" "$RT_OUT"
  run "Cloudflare (зарубежный ориентир)" "f_curl https://www.cloudflare.com/cdn-cgi/trace" "curl -4 -w '…' https://www.cloudflare.com/cdn-cgi/trace  (×5)"
  curl_line "Cloudflare" "$RT_OUT"
  run "GitHub (нужен установщику)" "f_curl https://raw.githubusercontent.com/cryptonoise/ratburrow/refs/heads/main/README.md" "curl -4 -w '…' https://raw.githubusercontent.com/…  (×5)"
  curl_line "GitHub" "$RT_OUT"
else
  warnm "curl не найден: раздел пропущен"
fi

# ───────────────────────── 3A. end-to-end и сетевые ограничения ─────────────────────────
if [ -n "$BACKEND_IP" ]; then
  section "Клиент → BACKEND напрямую: бан, «полубан» или firewall?"
  note "Если с клиента не получается подключиться к BACKEND, а с relay получается, надо понять, кто блокирует: firewall самого BACKEND (порты открыты только для relay), провайдер клиента на пути туда или на обратном пути. Для этого на BACKEND на время проб включается захват пакетов от вашего адреса."
  SYN_CAP=0
  if [ ${BACKEND_OK:-0} -eq 1 ] && [[ "$PUB_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    par_start synw "rx bs R_SYNWATCH \"$PUB_IP\" 45"
    SYN_CAP=1; sleep 3
  fi
  run "Пробы клиента → BACKEND: ICMP, TCP на порты ${BACKEND_PORT}, 443, 80, 22, 8443 и трасса TCP" "f_backend_direct \"$BACKEND_IP\" \"$BACKEND_PORT 443 80 22 8443\"" "ping и curl telnet:// к $BACKEND_IP, mtr -T" '^(—|потери ICMP|порт |TCP-трасса|#)'
  cp "$RT_OUT" "$TMPD/bk_direct.out" 2>/dev/null
  if [ "${EXT_CHECK:-0}" = 1 ]; then
    run "Внешняя проверка порта ${BACKEND_PORT} BACKEND (check-host.net)" "f_ext_check \"$BACKEND_IP\" \"$BACKEND_PORT\"" "check-host.net: check-tcp $BACKEND_IP:$BACKEND_PORT" '.'
    cp "$RT_OUT" "$TMPD/ext.out" 2>/dev/null
  fi
  if [ $SYN_CAP -eq 1 ]; then
    par_wait "захват пакетов на BACKEND (идёт до 45 с)"
    par_show synw "Захват пакетов на BACKEND от ${PUB_IP}" "python3 AF_PACKET на BACKEND: SYN, ICMP и ответы" '^(за |ответов|захват|на сервере)'
  else
    note "Захват пакетов на BACKEND не запускался: нет SSH-доступа к BACKEND или не определён публичный IPv4 клиента. Причину блокировки по одним клиентским пробам определить нельзя."
  fi
fi

section "Клиент → RELAY: как relay отвечает на чужие запросы"
note "Всё, кроме секретного пути, должно выглядеть как обычный сайт: сканер или случайный посетитель не должен увидеть обрывов, ошибок 5xx или странных ответов."
run "Пробы сайта relay (сканеры, чужой SNI, запрос по IP, порт 80)" "f_probe \"$RELAY_IP\" \"$DOMAIN\"" "curl / openssl к $RELAY_IP:443 и :80" '.'
cp "$RT_OUT" "$TMPD/probe.out" 2>/dev/null

section "Сквозной клиентский тест: DNS, IPv4/IPv6, TLS, HTTP/2/3, длинные потоки"
note "Проверяется текущий системный маршрут. При активном туннеле это путь клиента через всю цепочку; внешний IPv4 сопоставляется с адресом BACKEND."
note "Размеры 8/16/32/64 КБ и выше проверяются в обоих направлениях на независимых соединениях; затем идут три длительные передачи и параллельная нагрузка."
run "Клиент → интернет: подробная проверка текущего маршрута и поведения передачи" "f_client_deep \"$BACKEND_IP\" \"$RELAY_IP\" \"$DOMAIN\" \"$ADAPT_LONG_MB\" \"$ADAPT_STREAMS\"" "curl / DNS / TLS / HTTP1.1 / HTTP2 / HTTP3 / repeated transfer-size probes / long downloads and upload" "(IPv4|IPv6|DNS|TLS|HTTP|QUIC|ECH|JA3|download|upload|long|Суммарная|repeat|порог|маршрут)"
cp "$RT_OUT" "$TMPD/client.deep.out" 2>/dev/null

if [ -n "${CLIENT_LINK:-}" ]; then
  section "Клиент → цепочка: настоящий клиентский путь (XHTTP по ссылке клиента)"
  note "Клиентский Xray с вашей ссылкой проходит весь путь клиент → RELAY:443 → BACKEND → интернет: так ходит реальный трафик (в отличие от SSH-замеров и прямого пути к Cloudflare выше)."
  run "Клиентский Xray: настоящий путь, задержка и скорость (медианы)" "f_client_chain \"$BACKEND_IP\" \"$ADAPT_STREAMS\"" "xray (клиент) → vless://… (ссылка скрыта) → speed.cloudflare.com" '^(клиентский|скачивание|выходной|задержка|по настоящему|нужен|ссылка|не удалось|нет готового|Xray)'
  cp "$RT_OUT" "$TMPD/cc.out" 2>/dev/null
fi

if [ $BACKEND_OK -eq 1 ]; then
  section "Ротация соединений моста BACKEND → RELAY"
  if [ "${ROTATE_TEST:-0}" = 1 ] && [ -n "${CLIENT_LINK:-}" ]; then
    note "На BACKEND временно ставится срок жизни соединений ${ROT_TEST_RANGE:-30-50} с (мост перезапустится дважды); по настоящему клиентскому пути идут медленные загрузка и выгрузка, параллельно открываются новые потоки. Прежний конфиг возвращается всегда."
    run "Ротация моста: загрузки и новые потоки во время смены соединений" "f_rotate_chain test \"$RELAY_IP\" \"${ROT_TEST_RANGE:-30-50}\"" "xray (клиент) → vless://… (ссылка скрыта); на BACKEND: временный hMaxReusableSecs" '^(—|срок|мост|загрузка|выгрузка|новые|ротация|клиент|прежний|ВНИМАНИЕ|не удалось|нужны|ссылка|прервано|нет готового|Xray)'
  else
    note "Только чтение конфига моста. Активная проверка включается ответом «y» на вопрос в начале (нужна ссылка клиента) или переменной RB_ROTATE_TEST=1."
    run "Срок жизни соединений моста (чтение конфига BACKEND)" "f_rotate_chain cfg \"$RELAY_IP\" \"\"" "ssh root@backend: hMaxReusableSecs в конфиге моста" '^(срок|конфиг)'
  fi
  cp "$RT_OUT" "$TMPD/rot.out" 2>/dev/null
fi

# ───────────────────────── 4–6. серверы изнутри ─────────────────────────
if [ $RELAY_OK -eq 1 ] || [ $BACKEND_OK -eq 1 ]; then
  section "Серверы: состояние (ресурсы, ядро, службы, живые соединения)"
  note "Замер CPU идёт 5 секунд: steal показывает, мешают ли соседи по гипервизору."
  [ $RELAY_OK -eq 1 ] && par_start surv_relay "rx rs R_SURVEY relay"
  [ $BACKEND_OK -eq 1 ] && par_start surv_backend "rx bs R_SURVEY backend"
  par_wait "Сбор сведений с серверов"
  [ $RELAY_OK -eq 1 ] && par_show surv_relay "RELAY ($RELAY_IP): ресурсы, сеть, службы" "ssh root@relay (скрипт сбора сведений)" '^(ОС|ядро|аптайм|нагрузка|CPU|память|Mem|Swap|swap|кольцо|оффлоады|fail2ban|sshd|ufw|qdisc|net\.ipv4\.tcp_congestion|net\.core\.default_qdisc|TCP|Xray|3x-ui|nginx|chain|туннель|мост|сертификат|▲)'
  [ $BACKEND_OK -eq 1 ] && par_show surv_backend "BACKEND ($BACKEND_IP): ресурсы, сеть, службы" "ssh root@backend (скрипт сбора сведений)" '^(ОС|ядро|аптайм|нагрузка|CPU|память|Mem|Swap|swap|кольцо|оффлоады|fail2ban|sshd|ufw|qdisc|net\.ipv4\.tcp_congestion|net\.core\.default_qdisc|TCP|Xray|chain|туннель|мост|▲)'

  section "Серверы: сеть изнутри цепочки (ICMP и маршруты с самих серверов)"
  note "Показывает путь relay ↔ backend в обе стороны, возвратный путь до клиента и выход серверов в интернет."
  if [ $RELAY_OK -eq 1 ]; then
    RT_T=()
    [ -n "$BACKEND_IP" ] && RT_T+=("backend=$BACKEND_IP")
    RT_T+=("client=$PUB_IP" "yandex=77.88.8.8" "cloudflare=1.1.1.1")
    par_start net_relay "rx rs R_NET relay $COUNT $MTR_COUNT ${RT_T[*]}"
  fi
  if [ $BACKEND_OK -eq 1 ]; then
    BT_T=("relay=$RELAY_IP" "client=$PUB_IP" "cloudflare=1.1.1.1" "google=8.8.8.8" "yandex=77.88.8.8")
    par_start net_backend "rx bs R_NET backend $COUNT $MTR_COUNT ${BT_T[*]}"
  fi
  par_wait "Пинг и mtr с серверов"
  if [ $RELAY_OK -eq 1 ]; then
    par_show net_relay "С RELAY: пинг и маршруты до backend, клиента, Яндекса, Cloudflare" "ssh root@relay: ping -c $COUNT -i 0.2 …; mtr -rwn -c $MTR_COUNT …"
    for t in "${RT_T[@]}"; do
      nm=${t%%=*}; ad=${t#*=}
      blk_extract "$TMPD/par.net_relay" PING "$nm" >"$TMPD/rp.$nm"; padd relay "$nm" "$ad" "$TMPD/rp.$nm" "$COUNT"; ping_line "relay>$nm" "relay → $nm"
      blk_extract "$TMPD/par.net_relay" MTR "$nm" >"$TMPD/rm.$nm"
      if [ -s "$TMPD/rm.$nm" ]; then madd "relay>$nm" "$TMPD/rm.$nm"; mtr_line "relay>$nm" "relay → $nm (маршрут)" "$TMPD/rm.$nm"; fi
    done
  fi
  if [ $BACKEND_OK -eq 1 ]; then
    par_show net_backend "С BACKEND: пинг и маршруты до relay, клиента, Cloudflare, Google, Яндекса" "ssh root@backend: ping -c $COUNT -i 0.2 …; mtr -rwn -c $MTR_COUNT …"
    for t in "${BT_T[@]}"; do
      nm=${t%%=*}; ad=${t#*=}
      blk_extract "$TMPD/par.net_backend" PING "$nm" >"$TMPD/bp.$nm"; padd backend "$nm" "$ad" "$TMPD/bp.$nm" "$COUNT"; ping_line "backend>$nm" "backend → $nm"
      blk_extract "$TMPD/par.net_backend" MTR "$nm" >"$TMPD/bm.$nm"
      if [ -s "$TMPD/bm.$nm" ]; then madd "backend>$nm" "$TMPD/bm.$nm"; mtr_line "backend>$nm" "backend → $nm (маршрут)" "$TMPD/bm.$nm"; fi
    done
  fi

  section "Серверы: прямой выход в интернет (скорость и задержки без VPN-цепочки)"
  note "Скачивание и загрузка с Cloudflare прямо с серверов: показывает пределы канала самих серверов."
  [ $RELAY_OK -eq 1 ] && par_start spd_relay "rx rs R_SPEED $ADAPT_STREAMS"
  [ $BACKEND_OK -eq 1 ] && par_start spd_backend "rx bs R_SPEED $ADAPT_STREAMS"
  par_wait "Скорость серверов в интернет"
  [ $RELAY_OK -eq 1 ] && par_show spd_relay "RELAY: скорость в интернет" "ssh root@relay: curl speed.cloudflare.com" 'скачивание|загрузка|недоступно'
  [ $BACKEND_OK -eq 1 ] && par_show spd_backend "BACKEND: скорость в интернет" "ssh root@backend: curl speed.cloudflare.com" 'скачивание|загрузка|недоступно'
fi

# ───────────────────────── 7. пропускная способность ─────────────────────────
if [ $SPEED -eq 1 ] && [ $RELAY_OK -eq 1 ]; then
  section "Пропускная способность по участкам (SSH-потоки, шифрование aes-gcm)"
  note "Скорость здесь измеряется по SSH-порту RELAY (${RELAY_PORT}); отдельный тест выше проверяет установление TCP/TLS-соединений к RELAY:443. Это не замер пропускной способности HTTPS/443: для него нужен совместимый тестовый endpoint на стороне RELAY. Порты не открываются. Размер подбирается так, чтобы каждый SSH-замер длился около ${XFER_SEC} с."
  run "client ↔ RELAY: скачивание и загрузка, 1 и до ${ADAPT_STREAMS} потоков, пинг под нагрузкой" "speed_path relay rs $RELAY_IP $ADAPT_STREAMS" "ssh root@relay: head -c N /dev/zero | cat; dd | ssh … wc -c" '.'
  if [ $BACKEND_OK -eq 1 ]; then
    run "client ↔ BACKEND через RELAY: весь физический путь цепочки (1 поток)" "echo '— замер 1'; speed_path via bs_via '' 0; echo '— замер 2 (повтор: проверка стабильности)'; speed_path via2 bs_via '' 0" "ssh -o ProxyCommand=… root@backend (два замера)" '.'
    [ "$BK_MODE" = direct ] && run "client ↔ BACKEND напрямую, мимо relay (1 поток)" "speed_path direct bs_direct '' 0" "ssh root@backend" '.'
    if [ $AGENT_OK -eq 1 ]; then
      run "RELAY ↔ BACKEND: канал между серверами в обе стороны" "
        rx rs R_WATCH_START >/dev/null 2>&1
        seg_test r2b rsA $BACKEND_IP $BACKEND_PORT 'relay → backend (загрузка)'
        seg_test b2r bsA $RELAY_IP $RELAY_PORT 'backend → relay (скачивание)'
        seg_scale r2b rsA $BACKEND_IP $BACKEND_PORT 'relay → backend: потоки' 1 2 4 8
        seg_scale b2r bsA $RELAY_IP $RELAY_PORT 'backend → relay: потоки' 1 2 4
        rx rs R_WATCH_STOP RELAY >\"$TMPD/watch.scale\" 2>&1
        grep -E 'пик за' \"$TMPD/watch.scale\" | sed 's/^/  CPU relay во время этих замеров: /'" "ssh -A relay: dd | ssh backend wc -c; ssh -A backend: dd | ssh relay wc -c (1/2/4/8 параллельных потоков; сервер ↔ сервер, не зависит от профиля клиента)" '.'
    fi
  fi
fi

# ───────────────────────── 8. цепочка через Xray ─────────────────────────
if [ $RELAY_OK -eq 1 ]; then
  section "RELAY → BACKEND → интернет: тест Xray-цепочки через nginx"
  note "Временный Xray-клиент запускается на RELAY и проверяет путь RELAY → BACKEND → интернет. Участок клиент → RELAY сюда не входит; его скорость отдельно измеряется по SSH, а TCP/TLS-доступность RELAY:443 проверяется отдельно."
  rx rs R_WATCH_START >/dev/null 2>&1
  [ $BACKEND_OK -eq 1 ] && rx bs R_WATCH_START >/dev/null 2>&1
  run "Сквозной тест через Xray на RELAY: через nginx и напрямую в inbound" "rx rs R_BENCH $ADAPT_STREAMS" "ssh root@relay: временный xray-клиент → 127.0.0.1:443 (nginx) и → 127.0.0.1:21443 (минуя nginx), curl через socks5" '^(—|выходной|задержка|через цепочку|минуя|подключение)'
  cp "$RT_OUT" "$TMPD/bench.out"
  rx rs R_WATCH_STOP RELAY >"$TMPD/watch.relay" 2>&1
  [ $BACKEND_OK -eq 1 ] && rx bs R_WATCH_STOP BACKEND >"$TMPD/watch.backend" 2>&1
  card "Загрузка CPU серверов во время сквозного теста"
  emit "${D}  \$ сэмплер /proc/stat раз в секунду на RELAY и BACKEND, самое нагруженное окно 5 с${R}"
  for h in relay backend; do [ -s "$TMPD/watch.$h" ] && show_out "$TMPD/watch.$h"; done
fi

# ───────────────────────── 9. счётчики ─────────────────────────
section "Счётчики за время теста ($((SECONDS - T_START)) с)"
snap C1
case $PLAT in
  mac) run "Статистика интерфейса $DEV (ошибки и потери)" "netstat -I $DEV -d -b" ;;
  win) run "Статистика интерфейса" "netstat -e | wincv" "netstat -e" ;;
  *) run "Статистика интерфейса $DEV (ошибки и потери в ядре)" "ip -s -s link show dev $DEV" ;;
esac
D_RXE=$(delta rx_errors); D_RXD=$(delta rx_dropped); D_TXE=$(delta tx_errors); D_TXD=$(delta tx_dropped); D_FIFO=$(delta rx_fifo_errors)
D_OUT=$(delta tcp_out); D_RETR=$(delta tcp_retr); D_UDPE=$(delta udp_inerr); D_UDPB=$(delta udp_rcvbuf); D_DISC=$(delta ip_disc)
RETR_PCT=$(awk -v r="$D_RETR" -v o="$D_OUT" 'BEGIN { if (o > 0) printf "%.2f", r * 100 / o; else print "0.00" }')
emit ""
emit "${B}  Клиент: изменение счётчиков${R}"
emit "    интерфейс $DEV:  rx_errors=$D_RXE  rx_dropped=$D_RXD  rx_fifo=$D_FIFO  tx_errors=$D_TXE  tx_dropped=$D_TXD"
emit "    IP: InDiscards=$D_DISC   UDP: InErrors=$D_UDPE  RcvbufErrors=$D_UDPB"
c=$GRN; fgt "$RETR_PCT" 5 && c=$BRED || { fgt "$RETR_PCT" 2 && c=$BYLW; }
emit "    TCP: отправлено сегментов=$D_OUT  из них повторных=$D_RETR (${c}${RETR_PCT}%${R})"
note "(TCP-счётчики включают весь трафик клиента за время теста, в том числе наши замеры скорости)"

rd() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n1; }
rdelta() { echo $(( $(num0 "$(rd "$2" "$3")") - $(num0 "$(rd "$1" "$3")") )); }
for h in relay backend; do
  [ -s "$TMPD/snap.$h.0" ] || continue
  if [ $h = relay ]; then rx rs R_SNAP >"$TMPD/snap.$h.1" 2>/dev/null; else rx bs R_SNAP >"$TMPD/snap.$h.1" 2>/dev/null; fi
  [ -s "$TMPD/snap.$h.1" ] || continue
  a="$TMPD/snap.$h.0"; b="$TMPD/snap.$h.1"
  o=$(rdelta "$a" "$b" tcp_out); r=$(rdelta "$a" "$b" tcp_retr)
  setv "SV_${h}_pct" "$(awk -v r="$r" -v o="$o" 'BEGIN { if (o > 0) printf "%.2f", r * 100 / o; else print "0.00" }')"
  setv "SV_${h}_out" "$o"
  ct=$(rdelta "$a" "$b" cpu_total); sl=$(rdelta "$a" "$b" cpu_steal)
  setv "SV_${h}_steal" "$(awk -v r="$sl" -v o="$ct" 'BEGIN { if (o > 0) printf "%.1f", r * 100 / o; else print "0.0" }')"
  setv "SV_${h}_nic" "$(( $(rdelta "$a" "$b" rx_errors) + $(rdelta "$a" "$b" rx_dropped) + $(rdelta "$a" "$b" tx_errors) + $(rdelta "$a" "$b" tx_dropped) ))"
  setv "SV_${h}_mem" "$(( $(rdelta "$a" "$b" x_TCPMemoryPressures) + $(rdelta "$a" "$b" x_TCPAbortOnMemory) ))"
  setv "SV_${h}_listen" "$(( $(rdelta "$a" "$b" x_ListenOverflows) + $(rdelta "$a" "$b" x_ListenDrops) ))"
  setv "SV_${h}_syn" "$(rdelta "$a" "$b" x_TCPSynRetrans)"
  setv "SV_${h}_to" "$(rdelta "$a" "$b" x_TCPTimeouts)"
  setv "SV_${h}_udp" "$(rdelta "$a" "$b" udp_rcvbuf)"
  hv="SV_${h}_pct"; sv="SV_${h}_steal"; nv="SV_${h}_nic"; mv="SV_${h}_mem"; lv="SV_${h}_listen"; yv="SV_${h}_syn"; tv="SV_${h}_to"; uv="SV_${h}_udp"
  emit ""; emit "${B}  $(echo "$h" | tr a-z A-Z): изменение счётчиков${R}"
  emit "    интерфейс: ошибок и потерь=${!nv}   TCP: отправлено=$o, повторно=$r (${!hv}%), таймаутов=${!tv}, повторов SYN=${!yv}"
  emit "    переполнение очередей приёма (listen)=${!lv}   нехватка памяти TCP=${!mv}   UDP RcvbufErrors=${!uv}   steal за тест=${!sv}%"
done

# ───────────────────────── анализ ─────────────────────────
F_SEV=(); F_SEG=(); F_TXT=()
fnd() { F_SEV+=("$1"); F_SEG+=("$2"); F_TXT+=("$3"); segset "$2" "$1"; }
segset() { local k="SEG_$1"; [ "$2" -gt "$(num0 "${!k:-0}")" ] && setv "$k" "$2"; setv "SEGT_$1" 1; return 0; }
seg_touch() { setv "SEGT_$1" 1; }
gv() { local k="$1"; echo "${!k:-$2}"; }
kvn() { local v; v=$(kvget "$1" "$2"); num_ok "$v" && echo "$v" || echo ""; }

analyze() {
  local i k v l a j gl w
  seg_touch client; seg_touch c2r
  # ---- клиент ----
  gl=$(pval client\>gateway LOSS)
  if num_ok "$gl" && ! fgt "$gl" 99; then
    if [ "$(loss_sev "$gl")" -gt 0 ]; then fnd "$(loss_sev "$gl")" client "Потери ${gl}% уже до вашего шлюза (${GW}): проблема в локальной сети клиента (Wi-Fi, роутер, кабель) или на первом участке у провайдера. Результаты остальных участков недостоверны."; fi
  fi
  local gj gmx
  gj=$(pval client\>gateway MDEV); gmx=$(pval client\>gateway MAX)
  if num_ok "$gj" && fgt "$gj" 10; then
    fnd 1 client "Нестабильна локальная сеть: уже до шлюза ${GW} джиттер ${gj} мс (максимальный RTT ${gmx} мс). Источник — Wi-Fi, роутер или фоновая работа компьютера (поиск сетей, синхронизации). Пинги и скорость до серверов измеряются с этой погрешностью; для чистого замера подключитесь кабелем."
  fi
  local refbad=0 refn=0 reflist=""
  for k in yandex vk cloudflare; do
    l=$(pval "client>$k" LOSS)
    if num_ok "$l" && ! fgt "$l" 99; then refn=$((refn + 1)); if fgt "$l" 2; then refbad=$((refbad + 1)); reflist="$reflist $k=${l}%"; fi; fi
  done
  if [ $refbad -gt 0 ]; then fnd 2 client "Потери ≥2% до контрольных адресов:${reflist}. Если шлюз чистый, причина дальше шлюза: магистраль или стык вашего провайдера, это не вина серверов."
  elif [ $refn -gt 0 ]; then fnd 0 client "Интернет-канал клиента исправен: потерь ≥2% до Яндекса, VK и Cloudflare нет."; fi
  if [ $VPN_KNOWN -eq 1 ]; then
    if [ $VPN_ACTIVE -eq 1 ]; then fnd 1 client "VPN/прокси включён (${VPN_WHY}). Тест шёл не напрямую: отключите VPN и повторите."
    else fnd 0 client "VPN не включён: тест шёл напрямую через $DEV."; fi
  fi
  local rssi noise snr sg
  rssi=$(kvn "$TMPD/nic.out" rssi); noise=$(kvn "$TMPD/nic.out" noise); sg=$(kvn "$TMPD/nic.out" signal_pct)
  if [ -n "$rssi" ]; then
    snr=$(awk -v r="$rssi" -v n="${noise:--95}" 'BEGIN { printf "%d", r - n }')
    if [ "$snr" -lt 15 ]; then fnd 2 client "Слабый Wi-Fi: RSSI ${rssi} dBm, SNR ${snr} дБ. Потери и просадки скорости могут быть от Wi-Fi: подключитесь кабелем."
    elif [ "$rssi" -lt -70 ] || [ "$snr" -lt 25 ]; then fnd 1 client "Wi-Fi не идеален: RSSI ${rssi} dBm, SNR ${snr} дБ. Для чистого теста лучше кабель."
    else fnd 0 client "Wi-Fi в норме: RSSI ${rssi} dBm, SNR ${snr} дБ."; fi
  elif [ -n "$sg" ]; then
    if [ "$sg" -lt 50 ]; then fnd 2 client "Слабый Wi-Fi: уровень сигнала ${sg}%. Подключитесь кабелем."
    elif [ "$sg" -lt 70 ]; then fnd 1 client "Wi-Fi не идеален: уровень сигнала ${sg}%."; fi
  fi
  if [ "$((D_RXE + D_RXD + D_FIFO + D_TXE + D_TXD))" -gt 0 ]; then fnd 1 client "Счётчики интерфейса $DEV выросли (rx_errors=$D_RXE rx_dropped=$D_RXD tx_errors=$D_TXE tx_dropped=$D_TXD): потери на самом клиенте (драйвер, Wi-Fi, виртуальная карта)."
  else fnd 0 client "Счётчики интерфейса $DEV не росли: клиент сам пакеты не теряет."; fi
  if fgt "$RETR_PCT" 5; then fnd 2 client "Повторных TCP-сегментов у клиента ${RETR_PCT}%: пакеты теряются на пути (учтите, что в счётчик попал и наш замер скорости)."
  elif fgt "$RETR_PCT" 2; then fnd 1 client "Повторных TCP-сегментов у клиента ${RETR_PCT}%: заметные потери на пути."; fi

  # ---- клиент → relay ----
  for k in relay backend; do
    [ "$k" = backend ] && [ -z "$BACKEND_IP" ] && continue
    l=$(pval "client>$k" LOSS); j=$(pval "client>$k" MDEV); a=$(pval "client>$k" AVG)
    if num_ok "$l"; then
      if fgt "$l" 99; then fnd 0 c2r "$k не отвечает на ICMP: пинг закрыт; ориентируйтесь на TCP-пробы и скорость."
      elif [ "$(loss_sev "$l")" -gt 0 ]; then
        if [ "$k" = relay ]; then
          if [ "$gl" != "-" ] && [ "$(loss_sev "$gl")" -gt 0 ]; then fnd "$(loss_sev "$l")" c2r "Потери ${l}% до $k, но потери есть уже до шлюза клиента: сначала исправьте локальный канал."
          elif [ $refbad -eq 0 ]; then fnd "$(loss_sev "$l")" c2r "Потери ${l}% до $k при чистых шлюзе и контрольных адресах: проблема на маршруте клиент → $k или в сети хостера $k."
          else fnd "$(loss_sev "$l")" c2r "Потери ${l}% до $k; часть контрольных адресов тоже теряет (${reflist# }): возможна общая проблема провайдера клиента."; fi
        else fnd "$(loss_sev "$l")" c2r "Потери ${l}% до $k (прямой путь клиент → backend, справочно; пользовательский трафик ходит через relay)."; fi
      fi
    fi
    if num_ok "$j" && [ "$k" = relay ] && fgt "$j" 15; then
      local gjr; gjr=$(pval client\>gateway MDEV)
      if num_ok "$gjr" && fgt "$gjr" 10 && awk -v a="$j" -v b="$gjr" 'BEGIN { exit !(a - b < 12) }'; then
        fnd 0 c2r "Джиттер до relay ${j} мс почти целиком объясняется локальной сетью клиента: уже до шлюза он ${gjr} мс. К пути до relay это не относится."
      else
        fnd 1 c2r "Большой джиттер до relay: ${j} мс (стандартное отклонение RTT). Это даёт рывки скорости и видео."
      fi
    fi
    l=$(pval "client>$k-1400B" LOSS); local l0; l0=$(pval "client>$k" LOSS)
    if [ "$k" = relay ] && num_ok "$l" && num_ok "$l0" && ! fgt "$l" 99; then
      if awk -v a="$l" -v b="$l0" 'BEGIN { exit !(a - b >= 3) }'; then fnd 1 c2r "Потери растут с размером пакета: ${l0}% (56 Б) → ${l}% (1400 Б). Признак MTU/фрагментации или шейпера по размеру на пути до relay."; fi
    fi
  done
  if [ "$(pval client\>relay LOSS)" != "-" ] && ! fgt "$(pval client\>relay LOSS)" 99 && [ "$(loss_sev "$(pval client\>relay LOSS)")" -eq 0 ]; then fnd 0 c2r "ICMP до relay: потерь нет, RTT avg $(pval client\>relay AVG) мс."; fi

  local tpid tn tok tfail tmin tavg tmax tsd tp95 tslow pf ps sv
  for tpid in relay443 relayssh backendssh; do
    k="TP_$tpid"; v="${!k:-}"; [ -n "$v" ] || continue
    read -r tn tok tfail tmin tavg tmax tsd tp95 tslow <<<"$v"
    [ "${tn:-0}" -gt 0 ] || continue
    pf=$(awk -v f="$tfail" -v n="$tn" 'BEGIN { printf "%.1f", f * 100 / n }'); sv=$(tcp_sev "$pf")
    ps=$(awk -v f="$tslow" -v n="$tn" 'BEGIN { printf "%.1f", f * 100 / n }')
    local seg=c2r lbl="relay:443"; case $tpid in relayssh) lbl="relay:$RELAY_PORT" ;; backendssh) lbl="backend:$BACKEND_PORT (прямой путь, справочно)" ;; esac
    if [ "$tpid" = backendssh ] && { [ "$BK_MODE" = via ] || [ -s "$TMPD/bk_direct.out" ]; }; then
      : # BACKEND закрыт снаружи или причина недоступности разобрана отдельно (захват пакетов на BACKEND): двойного штрафа нет.
    else
      if [ "$sv" -gt 0 ]; then fnd "$sv" $seg "TCP-соединения к ${lbl}: отказов ${pf}% из ${tn}$(fgt "$pf" 99 && echo ' (порт не отвечает совсем)'). Это реальные потери на пути (SYN не доходит или не возвращается), для TCP это хуже, чем ICMP."; fi
      if fgt "$ps" 3 && [ "$sv" -eq 0 ] && ! fgt "$tavg" 400; then fnd 1 c2r "TCP-соединения к ${lbl}: ${ps}% попыток потратили >0.9 с (потерянный SYN ушёл на повтор). Потери есть, но соединение со второй попытки проходит."; fi
    fi
    if [ "$tpid" = relay443 ] && [ "$sv" -eq 0 ] && ! fgt "$ps" 3; then fnd 0 c2r "TCP-соединения к relay:443: ${tok} из ${tn} успешно, connect avg ${tavg} мс, p95 ${tp95} мс."; fi
  done

  for i in "${!M_NAME[@]}"; do
    IFS='|' read -r st fin hop hip hloss last <<<"${M_RES[$i]}"
    [ "$st" = loss ] || continue
    mtr_false_pos "${M_NAME[$i]}" && continue
    local mn="${M_NAME[$i]}" ms=c2r
    case "$mn" in
      client\>relay | client\>backend) ms=c2r ;; client\>yandex | client\>vk | client\>cloudflare) ms=client ;;
      relay\>backend | backend\>relay) ms=r2b ;;
      relay\>client) ms=c2r ;; relay\>*) ms=rhost ;; backend\>client) ms=c2r ;; backend\>*) ms=b2n ;;
    esac
    fnd 2 $ms "mtr ${mn/>/ → }: потери ${hloss}% начинаются с хопа ${hop} (${hip}) и сохраняются до цели (${fin}% на ${last}). Это место нужно проверять."
  done

  for i in "${!MTU_NAME[@]}"; do
    v=${MTU_VAL[$i]}
    [ -n "$v" ] || continue
    if [ "$v" -lt 1400 ]; then fnd 1 c2r "MTU пути до ${MTU_NAME[$i]} равен ${v}: сильно меньше 1500, крупные пакеты фрагментируются или теряются."
    elif [ "$v" -lt 1500 ] && [ "${MTU_NAME[$i]}" = relay ]; then fnd 0 c2r "MTU пути до relay ${v} (PPPoE и подобные каналы дают 1492): это нормально для TLS-трафика."; fi
  done

  if [ -s "$TMPD/tls.out" ]; then
    case "$(kvget "$TMPD/tls.out" tls)" in
      fail) if [ -n "$DOMAIN" ]; then fnd 2 c2r "TLS-рукопожатие с relay по домену $DOMAIN не удалось: клиенты не смогут подключиться."; else fnd 0 c2r "TLS-рукопожатие с relay по голому IP не прошло (без домена SNI это ожидаемо). Укажите домен, чтобы проверить сертификат."; fi ;;
    esac
    case "$(kvget "$TMPD/tls.out" cert)" in
      expired) fnd 2 c2r "Сертификат relay просрочен." ;;
      7d) fnd 2 c2r "Сертификат relay истекает менее чем через 7 дней." ;;
      20d) fnd 1 c2r "Сертификат relay истекает менее чем через 20 дней." ;;
      ok) fnd 0 c2r "Сертификат relay действителен более 20 дней." ;;
    esac
  fi

  # ---- скорость ----
  local d1 d4 u1 u4 ld lu ldl lul idle
  d1=$(res_get relay D1); d4=$(res_get relay D4); u1=$(res_get relay U1); u4=$(res_get relay U4)
  ld=$(res_get relay LD); lu=$(res_get relay LU); ldl=$(res_get relay LDL); lul=$(res_get relay LUL)
  idle=$(pval client\>relay AVG)
  if [ -n "$d1" ]; then
    seg_touch c2r
    for v in "$d1" "$u1" "$d4" "$u4"; do
      num_ok "$v" || continue
      if flt "$v" 3; then fnd 2 c2r "Скорость client ↔ relay очень низкая: ${v} Мбит/с (SSH-поток)."; break
      elif flt "$v" 10; then fnd 1 c2r "Скорость client ↔ relay низкая: ${v} Мбит/с (SSH-поток)."; break; fi
    done
    if num_ok "$d4" && num_ok "$d1" && fgt "$d4" 1 && awk -v a="$d4" -v b="$d1" 'BEGIN { exit !(a > b * 1.8 && a - b > 10) }'; then
      fnd 1 c2r "Один TCP-поток до relay (${d1} Мбит/с) в $(fdiv "$d4" "$d1") раза медленнее четырёх (${d4}): типичный признак потерь или большого RTT на пути. Скорость отдельной загрузки в клиенте ограничена одним потоком; несколько соединений xmux компенсируют это."
    elif num_ok "$d4" && num_ok "$d1" && awk -v a="$d4" -v b="$d1" 'BEGIN { exit !(a < b * 0.7 && b > 10) }'; then
      fnd 1 c2r "Четыре потока до relay (${d4} Мбит/с) медленнее одного (${d1}): возможен шейпер или ограничение числа соединений на пути."
    fi
    local lim
    for lim in "LD:$ld:скачивании" "LU:$lu:загрузке"; do
      v=$(echo "$lim" | cut -d: -f2); w=$(echo "$lim" | cut -d: -f3)
      if num_ok "$v" && num_ok "$idle"; then
        local inc; inc=$(awk -v a="$v" -v b="$idle" 'BEGIN { printf "%d", a - b }')
        if [ "$inc" -gt 150 ]; then fnd 2 c2r "Пинг до relay при ${w} растёт на ${inc} мс (с ${idle} до ${v}): bufferbloat на канале клиента или провайдера, из-за него страдают видео и интерактив."
        elif [ "$inc" -gt 60 ]; then fnd 1 c2r "Пинг до relay при ${w} растёт на ${inc} мс (с ${idle} до ${v}): заметный bufferbloat."; fi
      fi
    done
    for lim in "$ldl:скачивании" "$lul:загрузке"; do
      v=${lim%%:*}; w=${lim#*:}
      if num_ok "$v" && fgt "$v" 2 && ! fgt "$v" 99; then fnd 1 c2r "Под нагрузкой при ${w} теряется ${v}% пакетов пинга до relay: канал перегружается (шейпер/очередь)."; fi
    done
  fi
  local bv bu rd1 ru1
  bv=$(res_get via D1); bu=$(res_get via U1)
  local bv2 bu2; bv2=$(res_get via2 D1); bu2=$(res_get via2 U1)
  if num_ok "$bu" && num_ok "$bu2" && awk -v a="$bu" -v b="$bu2" 'BEGIN { m = (a > b) ? a : b; n = (a > b) ? b : a; exit !(n > 0 && m > n * 2) }'; then
    fnd 1 r2b "Два замера загрузки на backend через relay разошлись более чем вдвое (${bu} и ${bu2} Мбит/с): канал нестабилен, вывод по одному прогону ненадёжен."
  fi
  bv=$(printf '%s\n%s\n' "$bv" "$bv2" | awk 'NF && $1 + 0 > m { m = $1 + 0 } END { if (m > 0) print m }')
  bu=$(printf '%s\n%s\n' "$bu" "$bu2" | awk 'NF && $1 + 0 > m { m = $1 + 0 } END { if (m > 0) print m }')
  if [ -n "$bv" ] && [ -n "$d1" ] && fgt "$d1" 5; then
    if awk -v a="$bv" -v b="$d1" 'BEGIN { exit !(a < b * 0.6) }'; then fnd 1 r2b "Скачивание до backend через relay (${bv} Мбит/с) заметно хуже, чем до самого relay (${d1}): узкое место на участке relay ↔ backend."; fi
    if num_ok "$bu" && num_ok "$u1" && awk -v a="$bu" -v b="$u1" 'BEGIN { exit !(a < b * 0.6) }'; then fnd 1 r2b "Загрузка на backend через relay (${bu} Мбит/с) заметно хуже, чем на relay (${u1}): узкое место на участке relay ↔ backend."; fi
  fi
  if [ -n "$bv" ] && [ "$BK_MODE" = direct ]; then
    local dd; dd=$(res_get direct D1)
    if num_ok "$dd" && num_ok "$bv" && awk -v a="$bv" -v b="$dd" 'BEGIN { exit !(b > 5 && a < b * 0.5) }'; then fnd 0 r2b "Напрямую до backend скорость ${dd} Мбит/с, через relay ${bv}: цепочка режет скорость относительно прямого пути."; fi
    local d_rtt v_rtt; d_rtt=$(pval client\>backend AVG)
    v_rtt=$(awk -v a="$(pval client\>relay AVG)" -v b="$(pval relay\>backend AVG)" 'BEGIN { if (a ~ /^[0-9.]+$/ && b ~ /^[0-9.]+$/) printf "%.1f", a + b }')
    if num_ok "$d_rtt" && [ -n "$v_rtt" ]; then fnd 0 r2b "RTT через цепочку (клиент → relay → backend) ≈ ${v_rtt} мс, напрямую клиент → backend ${d_rtt} мс."; fi
  fi
  local sr sb
  sr=$(res_get r2b S); sb=$(res_get b2r S)
  if [ -n "$sr" ] || [ -n "$sb" ]; then
    seg_touch r2b
    for v in "$sr" "$sb"; do num_ok "$v" || continue; if flt "$v" 3; then fnd 2 r2b "Канал между серверами очень медленный: ${v} Мбит/с."; break; elif flt "$v" 10; then fnd 1 r2b "Канал между серверами медленный: ${v} Мбит/с."; break; fi; done
    if num_ok "$sr" && num_ok "$sb"; then
      if awk -v a="$sr" -v b="$sb" 'BEGIN { exit !(a > 0 && b > 0 && (a > b * 3 || b > a * 3)) }'; then fnd 1 r2b "Канал relay ↔ backend несимметричен: relay → backend ${sr} Мбит/с, backend → relay ${sb} Мбит/с. Пользовательское скачивание идёт по направлению backend → relay."
      else fnd 0 r2b "Канал relay ↔ backend: relay → backend ${sr} Мбит/с, backend → relay ${sb} Мбит/с."; fi
    fi
  fi

  # ---- relay ↔ backend, backend → интернет ----
  for k in relay\>backend backend\>relay; do
    l=$(pval "$k" LOSS); j=$(pval "$k" MDEV)
    num_ok "$l" || continue
    seg_touch r2b
    if fgt "$l" 99; then fnd 0 r2b "${k/>/ → } не отвечает на ICMP (закрыт файрволом)."
    elif [ "$(loss_sev "$l")" -gt 0 ]; then fnd 1 r2b "В одном ICMP-замере обнаружены потери ${l}% на участке ${k/>/ → }. Это предварительный сигнал, а не подтверждённая проблема стыка: повторите замер; вывод делается только при устойчивых потерях, подтверждённых повторным ping/mtr."; fi
    if num_ok "$j" && fgt "$j" 15; then
      local backend_steal; backend_steal=$(gv "SV_backend_steal" "")
      if num_ok "$backend_steal" && fgt "$backend_steal" 5; then
        fnd 0 r2b "Джиттер на участке ${k/>/ → } составляет ${j} мс, при этом steal BACKEND за тест ${backend_steal}%. Вероятный источник всплесков — планировщик виртуальной машины BACKEND; это не доказывает проблему стыка хостеров."
      else
        fnd 1 r2b "Большой джиттер на участке ${k/>/ → }: ${j} мс. По одному замеру источник не локализован."
      fi
    fi
  done

  local bl=0 bn=0
  for k in cloudflare google yandex; do l=$(pval "backend>$k" LOSS); if num_ok "$l" && ! fgt "$l" 99; then bn=$((bn + 1)); fgt "$l" 2 && bl=$((bl + 1)); fi; done
  if [ $bn -gt 0 ]; then seg_touch b2n; if [ $bl -ge 2 ]; then fnd 2 b2n "С backend потери ≥2% до нескольких внешних адресов: проблема на выходе хостера backend в интернет."; elif [ $bl -eq 1 ]; then fnd 1 b2n "С backend потери ≥2% до одного из внешних адресов: возможна проблема маршрута до него."; else fnd 0 b2n "С backend внешние адреса отвечают без потерь."; fi; fi
  local bd bu2 rd2
  if [ -s "$TMPD/par.spd_backend" ]; then
    bd=$(kvn "$TMPD/par.spd_backend" down1); bu2=$(kvn "$TMPD/par.spd_backend" up1); seg_touch b2n
    if [ -n "$bd" ]; then if flt "$bd" 5; then fnd 2 b2n "Скорость backend → интернет очень низкая: ${bd} Мбит/с (скачивание с Cloudflare)."; elif flt "$bd" 20; then fnd 1 b2n "Скорость backend → интернет низкая: ${bd} Мбит/с."; else fnd 0 b2n "Backend → интернет: скачивание ${bd} Мбит/с, загрузка ${bu2:-?} Мбит/с."; fi; fi
  fi
  if [ -s "$TMPD/par.spd_relay" ]; then
    rd2=$(kvn "$TMPD/par.spd_relay" down1)
    if [ -n "$rd2" ] && flt "$rd2" 20; then fnd 1 rhost "Скорость relay → интернет низкая: ${rd2} Мбит/с (скачивание с Cloudflare): проверьте канал и тариф хостера relay."; fi
  fi

  # ---- хосты ----
  local h seg f
  for h in relay backend; do
    f="$TMPD/par.surv_$h"; [ -s "$f" ] || continue
    [ $h = relay ] && seg=rhost || seg=bhost
    seg_touch $seg
    local cores load m_t m_a sw_t sw_u st oom ctf cc ct ctm fl fr svc
    cores=$(kvn "$f" cores); load=$(kvn "$f" load1); m_t=$(kvn "$f" mem_total); m_a=$(kvn "$f" mem_avail); sw_t=$(kvn "$f" swap_total); sw_u=$(kvn "$f" swap_used)
    st=$(kvn "$f" steal); oom=$(kvn "$f" oom); ctf=$(kvn "$f" ct_full); cc=$(kvget "$f" cc); ct=$(kvn "$f" ct_count); ctm=$(kvn "$f" ct_max); fl=$(kvn "$f" flows); fr=$(kvn "$f" flows_retr_pct); svc=$(kvget "$f" svc_bad)
    local HN; HN=$(echo "$h" | tr a-z A-Z)
    if [ -n "$st" ]; then
      if fgt "$st" 15; then fnd 2 $seg "$HN: steal ${st}%: соседи по гипервизору отбирают процессор, сервер даёт рывки. Фактор, который может влиять на предсказуемость работы и производительность."
      elif fgt "$st" 5; then fnd 1 $seg "$HN: steal ${st}% (замер 5 с): заметная чужая нагрузка на хосте виртуализации."; fi
    fi
    local sst; sst=$(gv "SV_${h}_steal" "")
    if [ -n "$sst" ] && fgt "$sst" 5 && { [ -z "$st" ] || ! fgt "$st" 5; }; then fnd 1 $seg "$HN: средний steal за весь тест ${sst}%."; fi
    if [ -n "$load" ] && [ -n "$cores" ]; then
      local lr; lr=$(fdiv "$load" "$cores")
      if fgt "$lr" 3; then fnd 2 $seg "$HN: нагрузка ${load} на ${cores} ядер (в ${lr} раза выше числа ядер): процессор перегружен."
      elif fgt "$lr" 1.5; then fnd 1 $seg "$HN: нагрузка ${load} на ${cores} ядер: процессор близок к перегрузке."; fi
    fi
    if [ -n "$m_t" ] && [ -n "$m_a" ] && [ "$m_t" -gt 0 ]; then
      local mp; mp=$(awk -v a="$m_a" -v t="$m_t" 'BEGIN { printf "%.0f", a * 100 / t }')
      if [ "$mp" -lt 4 ]; then fnd 2 $seg "$HN: свободной памяти ${mp}% (${m_a} из ${m_t} МБ): риск OOM и просадок скорости."
      elif [ "$mp" -lt 8 ]; then fnd 1 $seg "$HN: свободной памяти ${mp}% (${m_a} из ${m_t} МБ)."; fi
    fi
    if [ -n "$sw_t" ] && [ "$sw_t" -gt 0 ] && [ -n "$sw_u" ]; then
      local sp; sp=$(awk -v a="$sw_u" -v t="$sw_t" 'BEGIN { printf "%.0f", a * 100 / t }')
      if [ "$sp" -gt 80 ]; then fnd 2 $seg "$HN: своп заполнен на ${sp}%: канал при этом почти неработающий."
      elif [ "$sp" -gt 50 ]; then fnd 1 $seg "$HN: своп заполнен на ${sp}%."; fi
    fi
    local gmr glv grs gbd gcp cwn tcpm_u tcpm_p
    gmr=$(kvn "$f" gov_maxrate_mbit); glv=$(kvn "$f" gov_lvl); grs=$(kvget "$f" gov_reason); gbd=$(kvn "$f" gov_bud); gcp=$(kvn "$f" gov_cap)
    cwn=$(kvn "$f" closewait); tcpm_u=$(kvn "$f" tcp_mem_used); tcpm_p=$(kvn "$f" tcp_mem_press)
    if [ -n "$gmr" ] && [ "$gmr" -gt 0 ]; then
      fnd 2 $seg "$HN: на интерфейсе стоит потолок fq maxrate ${gmr} Мбит/с на поток (регулятор: уровень ${glv:-?}, причина ${grs:-?}, общий бюджет ${gbd:-?} Мбит/с): скорость в тестах ограничена им, а не каналом. Это защитный механизм, во время обычной передачи он включаться не должен."
    elif [ -n "$glv" ] && [ "$glv" -gt 0 ]; then
      fnd 1 $seg "$HN: регулятор в состоянии «уровень ${glv}», но потолка fq на интерфейсе нет: состояние регулятора и ядро расходятся."
    fi
    [ -n "$m_a" ] && [ "$m_a" -lt 100 ] && fnd 1 $seg "$HN: свободно ${m_a} МБ ОЗУ: это ниже порога 100 МБ, при котором регулятор включает аварийное ограничение скорости."
    [ -n "$cwn" ] && [ "$cwn" -gt 300 ] && fnd 1 $seg "$HN: ${cwn} сокетов в CLOSE_WAIT: приложение не закрывает соединения после закрытия с другой стороны (копится до перезапуска службы или перезагрузки)."
    if [ -n "$tcpm_u" ] && [ -n "$tcpm_p" ] && [ "$tcpm_p" -gt 0 ] && awk -v a="$tcpm_u" -v b="$tcpm_p" 'BEGIN { exit !(a > b * 0.8) }'; then fnd 1 $seg "$HN: память TCP ${tcpm_u} стр. при пороге давления ${tcpm_p}: ядро близко к урезанию окон сокетов."; fi
    [ -n "$oom" ] && [ "$oom" -gt 0 ] && fnd 1 $seg "$HN: в журнале ядра $oom записей OOM-killer: процессы убивались из-за нехватки памяти."
    [ -n "$ctf" ] && [ "$ctf" -gt 0 ] && fnd 2 $seg "$HN: переполнение таблицы conntrack ($ctf записей в журнале ядра): новые соединения отбрасываются."
    if [ -n "$ct" ] && [ -n "$ctm" ] && [ "$ctm" -gt 0 ] && awk -v a="$ct" -v b="$ctm" 'BEGIN { exit !(a > b * 0.8) }'; then fnd 2 $seg "$HN: таблица conntrack заполнена на $((ct * 100 / ctm))% ($ct из $ctm)."; fi
    local qd rc rmx; qd=$(kvget "$f" qdisc_dev); rc=$(kvn "$f" ring_cur); rmx=$(kvn "$f" ring_max)
    if [ "$cc" = bbr ] && [ -n "${qd// /}" ]; then
      case " $qd " in *" fq "*) : ;; *) fnd 1 $seg "$HN: BBR включён, но на сетевом интерфейсе работает qdisc «${qd% }», а не fq: pacing BBR может работать не оптимально. Проверьте фактический qdisc и настройки сетевого стека; скрипт не может подтвердить, какая версия установщика применяла настройки." ;; esac
    fi
    if [ -n "$rc" ] && [ -n "$rmx" ] && [ "$rmx" -gt "$rc" ] && [ "$(awk -v n="$(gv "SV_${h}_nic" 0)" -v p="$(gv "SV_${h}_out" 0)" 'BEGIN { if (p > 0) printf "%.0f", n * 1000000 / p; else print 0 }')" -ge 200 ]; then fnd 1 $seg "$HN: кольцо приёма сетевой карты ${rc} при максимуме ${rmx}, а за тест были ошибки/потери интерфейса: можно проверить возможность увеличения кольца (ethtool -G); само по себе меньшее кольцо не доказывает причину потерь."; fi
    if [ -n "$cc" ] && [ "$cc" != bbr ]; then fnd 1 $seg "$HN: алгоритм перегрузки TCP «$cc», а не bbr: на каналах с потерями скорость заметно ниже."; fi
    if [ -n "$svc" ]; then fnd 2 $seg "$HN: не работают службы: ${svc}."; fi
    if [ -n "$fl" ] && [ "$fl" -gt 0 ] && [ -n "$fr" ]; then
      if fgt "$fr" 5; then fnd 2 $seg "$HN: у живых соединений на 443 повторно передано ${fr}% байт (${fl} соединений): потери на пути к клиентам или к другому серверу цепочки."
      elif fgt "$fr" 2; then fnd 1 $seg "$HN: у живых соединений на 443 повторно передано ${fr}% байт (${fl} соединений)."; fi
    fi
    local udp_rcvbuf; udp_rcvbuf=$(gv "SV_${h}_udp" 0)
    if [ "${udp_rcvbuf:-0}" -gt 0 ]; then
      fnd 1 $seg "$HN: за время теста вырос UDP RcvbufErrors на ${udp_rcvbuf}: ядро не смогло поместить часть входящих UDP-пакетов в socket buffer. Нужно определить источник UDP (например, DNS/QUIC/Xray); сам счётчик не доказывает, что достаточно просто увеличить буфер."
    fi
    local rp; rp=$(gv "SV_${h}_pct" "")
    if [ -n "$rp" ]; then
      if fgt "$rp" 5; then fnd 2 $seg "$HN: за время теста повторно передано ${rp}% TCP-сегментов: потери на пути от этого сервера."
      elif fgt "$rp" 2; then fnd 1 $seg "$HN: за время теста повторно передано ${rp}% TCP-сегментов (в счётчик попали и наши замеры скорости)."; fi
    fi
    local nic mem lis; nic=$(gv "SV_${h}_nic" 0); mem=$(gv "SV_${h}_mem" 0); lis=$(gv "SV_${h}_listen" 0)
    if [ "${nic:-0}" -gt 0 ]; then
      local nout nppm; nout=$(gv "SV_${h}_out" 0); nppm=$(awk -v n="$nic" -v p="$nout" 'BEGIN { if (p > 0) printf "%.0f", n * 1000000 / p; else print 999999 }')
      if [ "$nppm" -ge 200 ]; then fnd 1 $seg "$HN: счётчики сетевой карты выросли на $nic (≈${nppm} на миллион пакетов): ошибки и потери в драйвере или очереди."
      else fnd 0 $seg "$HN: счётчики сетевой карты выросли на $nic при $nout исходящих сегментах (≈${nppm} на миллион): единичные, это норма."; fi
    fi
    [ "${mem:-0}" -gt 0 ] && fnd 1 $seg "$HN: давление памяти TCP ($mem событий): ядро режет окна из-за нехватки памяти сокетов."
    [ "${lis:-0}" -gt 0 ] && fnd 1 $seg "$HN: переполнение очереди приёма соединений ($lis событий): сервер не успевает принимать."
  done

  # ---- часы ----
  local sk
  for h in relay backend; do
    [ -s "$TMPD/skew.$h" ] || continue
    sk=$(cat "$TMPD/skew.$h"); [ $h = relay ] && seg=rhost || seg=bhost
    if awk -v s="$sk" 'BEGIN { if (s < 0) s = -s; exit !(s > 60) }'; then fnd 2 $seg "$(echo "$h" | tr a-z A-Z): часы расходятся с клиентом на ${sk} с: протоколы с проверкой времени (TLS, Reality) могут отвергать соединения."
    elif awk -v s="$sk" 'BEGIN { if (s < 0) s = -s; exit !(s > 5) }'; then fnd 1 $seg "$(echo "$h" | tr a-z A-Z): часы расходятся с клиентом на ${sk} с."; fi
  done

  # ---- цепочка через Xray ----
  if [ -s "$TMPD/bench.out" ] && [ -z "$(kvget "$TMPD/bench.out" skipped)" ]; then
    local ex bk lat code cd1 cd4 cu1
    ex=$(kvget "$TMPD/bench.out" exit_ip); bk=$(kvget "$TMPD/bench.out" backend_ip); lat=$(kvn "$TMPD/bench.out" lat_ttfb); code=$(kvget "$TMPD/bench.out" code)
    cd1=$(kvn "$TMPD/bench.out" down1); cd4=$(kvn "$TMPD/bench.out" down4); cu1=$(kvn "$TMPD/bench.out" up1)
    seg_touch chain
    if [ -z "$ex" ]; then fnd 2 chain "Сквозной тест через Xray на RELAY: нет ответа. Цепочка relay → backend не работает или не отвечает (смотрите вывод теста и chain-status)."
    elif [ -n "$bk" ] && [ "$ex" != "$bk" ]; then fnd 2 chain "Выходной IP цепочки ${ex} не совпадает с IP BACKEND ${bk}: трафик выходит не через backend."
    else fnd 0 chain "Сквозной тест через Xray: выходной IP ${ex} совпадает с BACKEND."; fi
    [ -n "$code" ] && [ "$code" != 204 ] && fnd 2 chain "generate_204 через цепочку вернул HTTP ${code}, ожидается 204."
    [ -n "$lat" ] && [ "$lat" -gt 0 ] && fnd 0 chain "Задержка до первого байта через цепочку (relay → backend → интернет): ${lat} мс."
    if [ -n "$cd1" ]; then
      if flt "$cd1" 3; then fnd 2 chain "Скорость через цепочку очень низкая: ${cd1} Мбит/с (1 поток, с relay)."
      elif flt "$cd1" 10; then fnd 1 chain "Скорость через цепочку низкая: ${cd1} Мбит/с (1 поток, с relay)."; fi
      local bd2; bd2=$(kvn "$TMPD/par.spd_backend" down1)
      if [ -n "$bd2" ] && awk -v a="$cd1" -v b="$bd2" 'BEGIN { exit !(b > 10 && a < b * 0.4) }'; then fnd 1 chain "Через цепочку скачивание ${cd1} Мбит/с, а сам backend качает ${bd2}: туннель relay ↔ backend или Xray режут скорость."; fi
      if [ -n "$cd4" ] && awk -v a="$cd4" -v b="$cd1" 'BEGIN { exit !(a > b * 1.8 && a - b > 10) }'; then fnd 1 chain "Один поток через цепочку (${cd1} Мбит/с) в разы медленнее четырёх (${cd4}): одиночное соединение упирается в потери или окно на участке relay ↔ backend."; fi
      fnd 0 chain "Через цепочку с relay: скачивание ${cd1} Мбит/с (1 поток), ${cd4:-?} Мбит/с (4 потока), загрузка ${cu1:-?} Мбит/с."
    fi
    # асимметрия загрузки и локализация узкого места
    local dn_d dn_u raw_up
    dn_d=$(kvn "$TMPD/bench.out" dn_down1); dn_u=$(kvn "$TMPD/bench.out" dn_up1); raw_up=$(res_get r2b SC1); [ -z "$raw_up" ] && raw_up=$(res_get r2b S)
    if [ -n "$cd1" ] && [ -n "$cu1" ] && awk -v d="$cd1" -v u="$cu1" 'BEGIN { exit !(d > 20 && u < d * 0.4) }'; then
      local sevx=1; [ -n "$(kvget "$TMPD/cc.out" cc_up1)" ] && sevx=0
      fnd $sevx chain "Тест на relay (RELAY → BACKEND → интернет): загрузка ${cu1} Мбит/с в $(fdiv "$cd1" "$cu1") раза ниже скачивания (${cd1}).${sevx:+}$([ $sevx = 0 ] && echo " Для пользователей важнее замер по настоящему клиентскому пути (раздел выше), он учтён в оценке.")"
      if [ -n "$dn_u" ]; then
        local pw pn; pw=$(kvn "$TMPD/bench.out" pair_win); pn=$(kvn "$TMPD/bench.out" pair_n)
        if [ -n "$pn" ] && [ "$pn" -ge 2 ] && [ "${pw:-0}" -ge $(( (pn * 2 + 2) / 3 )) ] && awk -v a="$dn_u" -v b="$cu1" 'BEGIN { exit !(a > b * 1.5 && a - b > 10) }'; then
          fnd 1 chain "Мимо nginx загрузка стабильно быстрее (${dn_u} против ${cu1} Мбит/с, в ${pw} из ${pn} раундов). Часть разницы — TLS на стороне тестового клиента (он работает на самом relay), поэтому сверяйте с CPU сервера: если он ниже предела, смотрите буферы и окна HTTP/2 в nginx."
        else
          fnd 0 chain "Через nginx ${cu1} Мбит/с, мимо него ${dn_u}: разница в пределах разброса прогретых замеров, nginx отдельным узким местом не подтверждён."
        fi
      fi
      if [ -n "$raw_up" ] && awk -v a="$raw_up" -v b="$cu1" 'BEGIN { exit !(a > b * 2) }'; then fnd 1 chain "Сырой канал relay → backend даёт ${raw_up} Мбит/с, а через Xray-туннель ${cu1}: потери скорости в программном слое (Xray, мост, CPU), а не в сети."; fi
    fi
    # CPU серверов во время теста
    local wh wp wx wn wq wt wc
    for wh in relay backend; do
      [ -s "$TMPD/watch.$wh" ] || continue
      wp=$(kvn "$TMPD/watch.$wh" cpu_peak); wx=$(kvn "$TMPD/watch.$wh" cpu_xray); wn=$(kvn "$TMPD/watch.$wh" cpu_nginx); wq=$(kvn "$TMPD/watch.$wh" cpu_softirq); wt=$(kvn "$TMPD/watch.$wh" cpu_hot); wc=$(kvn "$TMPD/watch.$wh" cpu_secs)
      [ -n "$wp" ] || continue
      local WS=rhost WN=RELAY; [ $wh = backend ] && { WS=bhost; WN=BACKEND; }
      local wsv; wsv=$(kvn "$TMPD/watch.$wh" cpu_server_est); [ -z "$wsv" ] && wsv=$wp
      if [ "$wsv" -ge 85 ]; then fnd 2 $WS "$WN: серверная часть упирается в CPU (≈${wsv}%, всего ${wp}%; xray ${wx:-?}% ядра, nginx ${wn:-?}%, softirq ${wq:-?}%): скорость ограничена процессором этого сервера."
      elif [ "$wsv" -ge 65 ]; then fnd 1 $WS "$WN: серверная часть занимает до ≈${wsv}% CPU при пике ${wp}% (xray ${wx:-?}% ядра, nginx ${wn:-?}%): запас небольшой."
      elif [ "$wp" -ge 90 ]; then fnd 0 $WS "$WN: CPU занят на ${wp}%, но значительная часть — тестовый Xray-клиент на самом сервере; серверная часть ≈${wsv}%. В обычной работе предела нет."
      else fnd 0 $WS "$WN: CPU во время сквозного теста не упирается в предел (пик ${wp}%)."; fi
    done
    # оценка потолка relay по процессору: скорость фазы, делённая на долю CPU, которую занимала серверная часть
    local cu cdw lowc ctext
    cu=$(kvn "$TMPD/watch.relay" ph_ng_up_ceil); cdw=$(kvn "$TMPD/watch.relay" ph_ng_dn_ceil)
    if [ -n "$cu$cdw" ]; then
      lowc=$(printf '%s\n%s\n' "${cu:-99999}" "${cdw:-99999}" | sort -n | head -n1)
      ctext="Оценка потолка RELAY по процессору (без тестового клиента): вниз ≈ ${cdw:-н/д}, вверх ≈ ${cu:-н/д} Мбит/с."
      if [ "$lowc" -lt 60 ]; then fnd 2 rhost "$ctext Это ниже типичного домашнего канала: relay станет узким местом."
      elif [ "$lowc" -lt 120 ]; then fnd 1 rhost "$ctext Для быстрых каналов запас небольшой."
      else fnd 0 rhost "$ctext"; fi
    fi
  fi
  # ---- профиль скорости по секундам: всплеск, затем «полка» (признак шейпера) ----
  local bu bd pu pd
  bu=$(res_get relay BU); bd=$(res_get relay BD); pu=$(res_get relay PU); pd=$(res_get relay PD)
  [ "$bu" = 1 ] && fnd 1 c2r "Загрузка на relay начинается быстро, потом падает до ~${pu} Мбит/с: так выглядит ограничение скорости (шейпер) на пути у провайдера клиента. Реальная устойчивая отдача клиента около ${pu} Мбит/с."
  [ "$bd" = 1 ] && fnd 1 c2r "Скачивание с relay начинается быстро, потом падает до ~${pd} Мбит/с: ограничение скорости на пути."
  # ---- масштабирование потоков relay ↔ backend ----
  local sc1 scb scn rb
  sc1=$(res_get r2b SC1); scb=$(res_get r2b SCBEST); scn=$(res_get r2b SCN); rb=$(res_get b2r SCBEST)
  if num_ok "$sc1" && num_ok "$scb"; then
    if awk -v a="$sc1" -v b="$scb" 'BEGIN { exit !(a < b * 0.5) }'; then
      fnd 0 r2b "Один поток relay → backend даёт ${sc1} Мбит/с, потолок ${scb} при ${scn} потоках: скорость пути набирается числом соединений, туннелю нужно не меньше ${scn} соединений (XMUX_CONNECTIONS в ratburrow)."
    else fnd 0 r2b "Канал relay → backend: ${sc1} Мбит/с одним потоком, потолок ${scb} Мбит/с."; fi
    if num_ok "$rb" && awk -v a="$scb" -v b="$rb" 'BEGIN { exit !(a > 0 && b > a * 3) }'; then
      fnd 1 r2b "Даже с несколькими потоками relay → backend (${scb} Мбит/с) в $(fdiv "$rb" "$scb") раза медленнее обратного направления (${rb}): несимметричный маршрут между хостерами, это верхний предел загрузки пользователей."
    fi
  fi
  # ---- «заморозка» потока после ~16 КБ: если крупные передачи идут, её нет ----
  local fz_r fz_d
  fz_r=$(res_get relay D1); fz_d=$(res_get direct D1)
  if num_ok "$fz_r"; then
    if flt "$fz_r" 0.3; then fnd 2 c2r "Скачивание с relay почти встало (${fz_r} Мбит/с): похоже на «заморозку» TCP-потока после ~16 КБ у провайдера клиента."
    else fnd 0 c2r "Заморозка потока после ~16 КБ у relay не обнаружена: сотни мегабайт переданы без зависаний."; fi
  fi
  if num_ok "$fz_d" && flt "$fz_d" 0.3; then fnd 1 c2r "Прямое скачивание с backend почти встало (${fz_d} Мбит/с): возможна «заморозка» потока после ~16 КБ на зарубежный адрес."; fi
  # ---- скрытность канала: параметры TLS relay ----
  if [ -s "$TMPD/tls.out" ] && [ "$(kvget "$TMPD/tls.out" tls)" = ok ]; then
    if grep -q 'TLSv1\.3' "$TMPD/tls.out"; then fnd 0 c2r "Relay отвечает по TLS 1.3 (как современные сайты)."
    else fnd 1 c2r "Relay отвечает не по TLS 1.3: версия отличается от типичных современных сайтов."; fi
    if grep -qi 'ALPN.*h2' "$TMPD/tls.out"; then fnd 0 c2r "Relay согласует HTTP/2 (ALPN h2), как обычный веб-сервер."
    else fnd 1 c2r "Relay не согласовал HTTP/2 (ALPN h2): нетипично для современного сайта."; fi
  fi
  # ---- повторные передачи на прямом пути ----
  local rbd rbu rtot
  rbd=$(kvn "$TMPD/client.deep.out" rep_down_bad); rbu=$(kvn "$TMPD/client.deep.out" rep_up_bad)
  if [ -n "$rbd$rbu" ]; then
    rtot=$(( ${rbd:-0} + ${rbu:-0} ))
    if [ "$rtot" -ge 2 ]; then fnd 2 client "Передачи по 1 МБ на прямом пути к Cloudflare сорвались ${rtot} раз из 6 (вниз ${rbd:-0}, вверх ${rbu:-0}): канал или путь портят либо обрывают соединения. Повторите без Wi-Fi и VPN; если повторяется, проблема у провайдера клиента."
    elif [ "$rtot" -eq 1 ]; then fnd 1 client "Одна передача из 6 (1 МБ) сорвалась на прямом пути к Cloudflare и не повторилась. Сигнал слабый, но его стоит перепроверить повторным прогоном."
    else fnd 0 client "Повторные передачи по 1 МБ вниз и вверх прошли без ошибок (6 из 6)."; fi
  fi
  # ---- ротация соединений моста ----
  if [ -s "$TMPD/rot.out" ] && [ -z "$(kvget "$TMPD/rot.out" rot_nocfg)" ] && [ -z "$(kvget "$TMPD/rot.out" rot_skipped)" ]; then
    local rcfg rrun rpass rnew rbad rtot
    rcfg=$(kvget "$TMPD/rot.out" rot_cfg); rrun=$(kvget "$TMPD/rot.out" rot_run); rpass=$(kvget "$TMPD/rot.out" rot_pass)
    rnew=$(kvn "$TMPD/rot.out" rot_new); rbad=$(kvn "$TMPD/rot.out" rot_bad); rtot=$(kvn "$TMPD/rot.out" rot_tot)
    seg_touch chain
    if [ -z "$rcfg" ]; then fnd 1 chain "У моста не задан срок жизни соединений (hMaxReusableSecs): соединения BACKEND → RELAY живут бессрочно, а ровная долгоживущая форма трафика заметнее. Включается в ratburrow.sh переменной TUNNEL_ROTATE через «Обновить компоненты»."
    else fnd 0 chain "У моста задан срок жизни соединений: ${rcfg} с, соединения ротируются."; fi
    if [ "$rrun" = 1 ]; then
      if [ "$rpass" = 1 ]; then fnd 0 chain "Проверка ротации пройдена: загрузка и выгрузка по 24 МБ дошли целиком, новые потоки открылись без ошибок (${rtot:-0} из ${rtot:-0}), новых соединений моста за время проверки: ${rnew:-0}."
      else fnd 2 chain "Проверка ротации не пройдена: передачи дошли не целиком, новые потоки открывались с ошибками (${rbad:-0} из ${rtot:-0}) или ротация не наблюдалась (новых соединений ${rnew:-0}). Детали выше; ротацию в боевом режиме лучше отключить (TUNNEL_ROTATE=0)."; fi
    fi
  fi
  # ---- настоящий клиентский путь (по ссылке) ----
  if [ -s "$TMPD/cc.out" ] && [ -z "$(kvget "$TMPD/cc.out" cc_skipped)" ]; then
    local cx cdd cuu cdn2 cun clt
    cx=$(kvget "$TMPD/cc.out" cc_exit_ip); cdd=$(kvn "$TMPD/cc.out" cc_down1); cuu=$(kvn "$TMPD/cc.out" cc_up1)
    cdn2=$(kvn "$TMPD/cc.out" cc_downN); cun=$(kvn "$TMPD/cc.out" cc_upN); clt=$(kvn "$TMPD/cc.out" cc_lat)
    seg_touch chain
    if [ -z "$cx" ]; then fnd 2 chain "Клиентский Xray по вашей ссылке не получил ответа: путь клиент → relay:443 → backend не работает (журнал в отчёте)."
    elif [ -n "$BACKEND_IP" ] && [ "$cx" != "$BACKEND_IP" ]; then fnd 2 chain "Выходной IP настоящего клиентского пути ${cx} не совпадает с IP BACKEND ${BACKEND_IP}."
    else
      fnd 0 chain "Настоящий клиентский путь работает: выходной IP ${cx} — BACKEND."
      [ -n "$cdd$cuu" ] && fnd 0 chain "Настоящий клиентский путь: скачивание ${cdd:-н/д} Мбит/с (1 поток), ${cdn2:-н/д} (${ADAPT_STREAMS} потока), загрузка ${cuu:-н/д} (1 поток), ${cun:-н/д} (${ADAPT_STREAMS} потока), задержка ${clt:-н/д} мс."
      if [ -n "$cdd" ] && [ -n "$cuu" ] && awk -v d="$cdd" -v u="$cuu" 'BEGIN { exit !(d > 20 && u < d / 3) }'; then fnd 1 chain "По настоящему пути загрузка (${cuu} Мбит/с) в $(fdiv "$cdd" "$cuu") раза ниже скачивания (${cdd}): перекос между направлениями, который чувствуют пользователи."; fi
      [ -n "$cuu" ] && flt "$cuu" 5 && fnd 1 chain "Загрузка по настоящему пути очень низкая: ${cuu} Мбит/с."
    fi
  fi
  # ---- пробы сайта relay ----
  if [ -s "$TMPD/probe.out" ] && [ -z "$(kvget "$TMPD/probe.out" pr_skipped)" ]; then
    local pb psv pcn
    pb=$(kvn "$TMPD/probe.out" pr_bad); psv=$(kvget "$TMPD/probe.out" pr_server); pcn=$(kvget "$TMPD/probe.out" pr_nosni_cn)
    if [ "${pb:-0}" -gt 0 ]; then fnd 1 c2r "Relay отвечает необычно (обрыв, пустой ответ или 5xx) на ${pb} из 13 проб: у обычного сайта такого не бывает, сканер заметит отличие. Подробности в разделе про чужие запросы."
    else fnd 0 c2r "Relay отвечает на чужие запросы как обычный сайт: на 13 пробах обрывов и ошибок 5xx нет."; fi
    if printf '%s' "$psv" | grep -Eq '[0-9]+\.[0-9]+'; then fnd 0 c2r "Заголовок Server показывает версию (${psv}): так делают многие сайты, но её можно скрыть (server_tokens off)."; fi
    if [ -n "$pcn" ] && [ -n "$DOMAIN" ] && ! printf '%s' "$pcn" | grep -qi "$DOMAIN"; then fnd 0 c2r "При подключении по IP без SNI relay показывает сертификат «${pcn}», а не ${DOMAIN}: сканер по IP увидит другой сайт. Это обычное поведение веб-сервера, но если нужно, сделайте сертификат домена сертификатом по умолчанию."; fi
  fi
  # ---- число соединений туннеля ----
  local tnc rcores
  tnc=$(sed -n 's/.*соединений от BACKEND: *\([0-9][0-9]*\).*/\1/p' "$TMPD/par.surv_relay" 2>/dev/null | head -n1)
  rcores=${RELAY_CORES:-1}
  if [ -n "$tnc" ]; then
    TUN_CONNS=$tnc
    if [ "$tnc" -gt 8 ]; then fnd 1 rhost "Туннель BACKEND → RELAY состоит из ${tnc} параллельных соединений: на ${rcores} CPU выше 4–8 прироста скорости обычно нет (см. масштабирование потоков), а много одинаковых долгоживущих соединений к одному адресу — заметный поведенческий признак. Лимит соединений моста задаётся параметром TUNNEL_CONNECTIONS (ratburrow 4.29, по умолчанию 8; XMUX_CONNECTIONS относится к соединениям клиентов, а не моста)."
    else fnd 0 rhost "Туннель BACKEND → RELAY: ${tnc} параллельных соединений."; fi
  fi
  # ---- оффлоады сетевой карты ----
  local hh offv sgm
  for hh in relay backend; do
    offv=$(kvget "$TMPD/par.surv_$hh" offload); [ -n "$offv" ] || continue
    [ $hh = relay ] && sgm=rhost || sgm=bhost
    case "$offv" in *gro=off* | *gso=off*) fnd 1 $sgm "$(echo "$hh" | tr a-z A-Z): отключены оффлоады сетевой карты (${offv}): растёт нагрузка на CPU. Включите их (ethtool -K)." ;; esac
  done
  # ---- прямой доступ клиент → BACKEND: блокировка на пути или firewall ----
  BK_STATE=""; seg_touch direct
  if [ -s "$TMPD/bk_direct.out" ]; then
    local bo br bt swk sws swr swi swri tmh
    bo=$(kvget "$TMPD/bk_direct.out" bk_open); br=$(kvget "$TMPD/bk_direct.out" bk_refused); bt=$(kvget "$TMPD/bk_direct.out" bk_timeout)
    swk=$(kvget "$TMPD/par.synw" sw_skipped); sws=$(kvn "$TMPD/par.synw" sw_syn); swr=$(kvn "$TMPD/par.synw" sw_rtcp); swi=$(kvn "$TMPD/par.synw" sw_icmp); swri=$(kvn "$TMPD/par.synw" sw_ricmp)
    tmh=""
    if [ -s "$TMPD/bk_tcpmtr.out" ]; then local tr; tr=$(mtr_analyze "$TMPD/bk_tcpmtr.out"); IFS='|' read -r _ _ _ _ _ tmh <<<"$tr"; fi
    if [ -n "$bo" ]; then
      BK_STATE=open
      fnd 0 direct "BACKEND достижим с клиента напрямую: открыты порты ${bo}. Это не ошибка, но для скрытности лучше открывать на BACKEND только relay."
    elif [ -n "$br" ]; then
      BK_STATE=reachable
      fnd 0 direct "BACKEND достижим с клиента (порты ${br} отвечают отказом RST): пакеты доходят в обе стороны, блокировки на пути нет."
    elif [ -n "$bt" ]; then
      if [ -n "$swk" ] || [ -z "$(kvget "$TMPD/par.synw" sw_syn)" ]; then
        BK_STATE=unknown
        fnd 1 direct "С клиента нет ответа от BACKEND ни на одном порту (${bt}), а захват пакетов на BACKEND недоступен (нужен SSH-доступ к BACKEND и python3): отличить firewall от блокировки на пути нельзя."
      elif [ "${sws:-0}" -eq 0 ]; then
        BK_STATE=blocked_in
        fnd 2 direct "Пакеты клиента не доходят до BACKEND: за время проб на BACKEND не пришло ни одного SYN от вашего адреса, хотя с relay те же порты открыты. Это блокировка или «полубан» на пути клиент → BACKEND (провайдер клиента, транзит или адрес/подсеть BACKEND в списках оператора).${tmh:+ Последний ответивший хоп TCP-трассы: ${tmh}.} VPN при этом работает, потому что идёт через relay."
      elif [ "${swr:-0}" -eq 0 ]; then
        BK_STATE=firewall
        fnd 0 direct "Пакеты клиента доходят до BACKEND (SYN от вас: ${sws}), но он не отвечает: порты открыты только для relay (firewall BACKEND). Это ваша настройка, а не блокировка провайдера; скрытности это помогает."
      else
        BK_STATE=blocked_out
        fnd 2 direct "BACKEND отвечает клиенту (${swr} ответов SYN-ACK или RST), но ответы до клиента не доходят: блокировка «полубан» на обратном пути (провайдер клиента или транзит)."
      fi
    fi
    if [ -n "$swi" ] && [ "${swi:-0}" -gt 0 ] && [ "${swri:-0}" -gt 0 ] && [ "$(kvget "$TMPD/bk_direct.out" bk_icmp_loss)" = 100 ]; then
      fnd 1 direct "BACKEND получил ICMP от клиента и ответил (${swri} ответов), но клиент их не получил: ответы теряются на обратном пути."
    fi
  fi
  # ---- SSH relay виден из интернета ----
  local tpv tpn tpo
  tpv="${TP_relayssh:-}"
  if [ -n "$tpv" ]; then read -r tpn tpo _ <<<"$tpv"; [ "${tpo:-0}" -gt 0 ] && fnd 0 rhost "SSH на RELAY (порт ${RELAY_PORT}) открыт из интернета: сканер увидит OpenSSH. Для обычного сервера это нормально; доступ можно ограничить списком адресов, если ваш IP постоянен."; fi
  # ---- падение скорости загрузки у провайдера клиента (шейпер) ----
  local ccu_min ccu_max ccu1 ccuN sers sf sl serflat=""
  sers=$(kvget "$TMPD/client.deep.out" dir_up_series)
  if [ -n "$sers" ] && [ "$(printf '%s\n' $sers | wc -l | tr -d ' ')" -ge 4 ]; then
    sf=$(printf '%s\n' $sers | head -n2 | awk '{ s += $1 } END { printf "%.0f", s / NR }'); sl=$(printf '%s\n' $sers | tail -n2 | awk '{ s += $1 } END { printf "%.0f", s / NR }')
    if awk -v a="$sf" -v b="$sl" 'BEGIN { exit !(b > 0 && a > b * 1.6) }'; then serflat=0; else serflat=1; fi
  fi
  ccu_min=$(kvn "$TMPD/cc.out" cc_up1_min); ccu_max=$(kvn "$TMPD/cc.out" cc_up1_max); ccu1=$(kvn "$TMPD/cc.out" cc_up1); ccuN=$(kvn "$TMPD/cc.out" cc_upN)
  if [ -n "$ccu1" ] && [ -n "$ccuN" ] && awk -v a="$ccuN" -v b="$ccu1" 'BEGIN { exit !(b > 20 && a < b * 0.7) }'; then
    fnd 1 client "Параллельная загрузка по настоящему пути слабее одиночной: ${ADAPT_STREAMS} потока дают ${ccuN} Мбит/с, один — ${ccu1}. Суммарная скорость не растёт с числом потоков.$([ "$serflat" = 1 ] && echo " Прямая серия загрузок в Cloudflare при этом ровная (${sers} Мбит/с): канал клиента держит скорость, значит просадка не у провайдера, а внутри цепочки (выбор соединения туннеля, потери между relay и backend, нагрузка relay).")$([ "$serflat" = 0 ] && echo " Прямая серия в Cloudflare тоже падает: ограничение исходящей скорости (шейпер) у провайдера клиента.")$([ -z "$serflat" ] && echo " Источник (провайдер клиента или цепочка) без прямой серии загрузок определить нельзя.")"
  fi
  if [ -n "$ccu_min" ] && [ -n "$ccu_max" ] && awk -v a="$ccu_min" -v b="$ccu_max" 'BEGIN { exit !(a > 0 && b > a * 2) }'; then
    fnd 1 client "Одиночные загрузки по настоящему пути заметно разнятся от замера к замеру (${ccu_min} – ${ccu_max} Мбит/с): скорость то высокая, то на порядок ниже.$([ "$serflat" = 1 ] && echo " Прямая серия загрузок в Cloudflare ровная (${sers} Мбит/с), поэтому причина не в провайдере клиента: вероятнее всего загрузка попадает на разные соединения туннеля BACKEND → RELAY, часть из которых работает намного хуже. Проверьте лимит соединений моста (TUNNEL_CONNECTIONS) и потери на пути relay ↔ backend.")$([ "$serflat" = 0 ] && echo " Прямая серия в Cloudflare тоже падает: это похоже на ограничение исходящей скорости (шейпер) у провайдера клиента.")"
  fi
  sers=$(kvget "$TMPD/client.deep.out" dir_up_series)
  if [ -n "$sers" ] && [ "$(printf '%s\n' $sers | wc -l | tr -d ' ')" -ge 4 ]; then
    sf=$(printf '%s\n' $sers | head -n2 | awk '{ s += $1 } END { printf "%.0f", s / NR }'); sl=$(printf '%s\n' $sers | tail -n2 | awk '{ s += $1 } END { printf "%.0f", s / NR }')
    if awk -v a="$sf" -v b="$sl" 'BEGIN { exit !(b > 0 && a > b * 1.6) }'; then
      fnd 1 client "Серия загрузок напрямую в Cloudflare (без VPN и relay) падает с ${sf} до ${sl} Мбит/с: ограничение исходящей скорости у провайдера клиента, а не у relay."
    else fnd 0 client "Серия из загрузок напрямую в Cloudflare держится ровно (${sers} Мбит/с): шейпера исходящей скорости на прямом канале не видно."; fi
  fi
  # ---- DNS-over-HTTPS ----
  local dok dtot dfl dipo
  dok=$(kvn "$TMPD/client.deep.out" doh_ok); dtot=$(kvn "$TMPD/client.deep.out" doh_total); dfl=$(kvget "$TMPD/client.deep.out" doh_fail); dipo=$(kvget "$TMPD/client.deep.out" doh_ip_ok)
  if [ -n "$dtot" ] && [ "${dok:-0}" -eq 0 ]; then fnd 1 client "DNS-over-HTTPS не отвечает ни на одном из ${dtot} серверов: шифрованный DNS на этом канале блокируется или режется."
  elif [ -n "$dtot" ] && [ -n "$dfl" ]; then fnd 0 client "DNS-over-HTTPS: не отвечают ${dfl}, остальные работают$([ "$dipo" = 1 ] && echo '; тот же Cloudflare по адресу без имени отвечает, значит режется по имени (SNI), а не по адресу')$([ "$dipo" = 0 ] && echo '; Cloudflare по адресу без имени тоже не отвечает, значит блокируется адрес'). На обычную работу цепочки это не влияет."; fi
  # ---- потерянные первые пакеты соединений ----
  local thr; thr=$(kvn "$TMPD/client.deep.out" thr_slow)
  if [ -n "$thr" ]; then
    if [ "$thr" -ge 3 ]; then fnd 1 client "В пороговом тесте ${thr} из 12 запросов заняли ≥1 с (обычно 0.1–0.3 с): на пути теряются первые пакеты соединений (SYN) или канал рывками."
    elif [ "$thr" -ge 1 ]; then fnd 0 client "В пороговом тесте ${thr} из 12 запросов заняли ≥1 с: единичный выброс, похожий на потерянный SYN; не повторяется — не считается."; fi
  fi
  # ---- нестабильность SSH до серверов, fail2ban ----
  local sshbad f2b fn_bk
  sshbad=$(cat "$TMPD"/par.* "$TMPD"/out.[0-9]* 2>/dev/null | grep -ciE 'banner exchange|Connection timed out|Connection reset by|kex_exchange_identification|Connection refused')
  if [ "${sshbad:-0}" -gt 0 ]; then
    fnd 1 bhost "SSH к серверам в этом прогоне срывался ${sshbad} раз (таймаут до приветствия, сброс или отказ): данные по BACKEND неполные. Причины: ограничение MaxStartups, fail2ban, лимит новых соединений у хостера или блокировка. Журналы и забаненные адреса смотрите в сборе по серверу (fail2ban, sshd, ufw)."
  fi
  f2b=$(kvget "$TMPD/par.surv_backend" f2b_banned)
  if [ -n "$f2b" ]; then
    case " $f2b " in *" $RELAY_IP "*) fnd 2 bhost "fail2ban на BACKEND забанил адрес RELAY ${RELAY_IP}: SSH relay → backend будет срываться. Разбан: fail2ban-client set sshd unbanip ${RELAY_IP}." ;; esac
    case " $f2b " in *" $PUB_IP "*) fnd 2 bhost "fail2ban на BACKEND забанил адрес вашего клиента ${PUB_IP}: прямой SSH с него не пройдёт. Разбан: fail2ban-client set sshd unbanip ${PUB_IP}." ;; esac
  fi
  # ---- внешняя проверка порта BACKEND ----
  if [ -s "$TMPD/ext.out" ] && [ -z "$(kvget "$TMPD/ext.out" ext_skipped)" ] && [ "${BK_STATE:-}" != open ] && [ "${BK_STATE:-}" != reachable ]; then
    local er en wo wn
    er=$(kvn "$TMPD/ext.out" ext_ru_ok); en=$(kvn "$TMPD/ext.out" ext_ru_n); wo=$(kvn "$TMPD/ext.out" ext_w_ok); wn=$(kvn "$TMPD/ext.out" ext_w_n)
    if [ "${wn:-0}" -gt 0 ] || [ "${en:-0}" -gt 0 ]; then
      if [ "${wo:-0}" -ge $(( (${wn:-0} + 1) / 2 )) ] && [ "${wn:-0}" -gt 0 ] && [ "${en:-0}" -gt 0 ] && [ "${er:-0}" -lt $(( (${en:-0} + 1) / 2 )) ]; then
        fnd 2 direct "Порт ${BACKEND_PORT} BACKEND открыт с внешних точек в других странах (${wo} из ${wn}), но из RU недоступен (${er} из ${en}): это блокировка со стороны операторов RU, а не firewall BACKEND."
      elif [ "${wn:-0}" -gt 0 ] && [ "${wo:-0}" -ge $(( (${wn:-0} + 1) / 2 )) ]; then
        fnd 1 direct "С внешних точек порт ${BACKEND_PORT} BACKEND открыт (за рубежом ${wo} из ${wn}$([ "${en:-0}" -gt 0 ] && echo ", из RU ${er} из ${en}")), а с вашего клиента нет: блокировка именно на вашем провайдере или для вашего адреса."
      elif [ "${wn:-0}" -gt 0 ]; then
        fnd 0 direct "Порт ${BACKEND_PORT} BACKEND закрыт и с внешних точек (${wo} из ${wn} за рубежом): он открыт только для relay (firewall BACKEND или фильтр хостера), к блокировке провайдером клиента это не относится."
      fi
    fi
  fi
  # ---- сравнение контрольных TCP-трасс ----
  local trb trr trb443
  trb=$(kvn "$TMPD/bk_direct.out" tr_bk_hop); trr=$(kvn "$TMPD/bk_direct.out" tr_relay_hop); trb443=$(kvn "$TMPD/bk_direct.out" tr_bk443_hop)
  if [ -n "$trb" ] && [ -n "$trr" ] && [ "$trr" -gt "$trb" ]; then
    fnd 0 direct "TCP-трасса до relay:443 доходит до хопа ${trr}, а до backend:${BACKEND_PORT} обрывается на хопе ${trb}${trb443:+ (до backend:443 — на ${trb443})}: TCP-пакеты к BACKEND отбрасываются после хопа ${trb}, а пакеты к relay проходят."
  fi

}
for h in relay backend; do
  if [ "$h" = relay ] && [ $RELAY_OK -eq 1 ]; then
    t0=$(now_ms); e=$(rs 'date +%s.%N' </dev/null 2>/dev/null); t1=$(now_ms)
    [ -n "$e" ] && awk -v e="$e" -v a="$t0" -v b="$t1" 'BEGIN { printf "%.1f", e - (a + b) / 2000 }' >"$TMPD/skew.relay"
  fi
  if [ "$h" = backend ] && [ $BACKEND_OK -eq 1 ]; then
    t0=$(now_ms); e=$(bs 'date +%s.%N' </dev/null 2>/dev/null); t1=$(now_ms)
    [ -n "$e" ] && awk -v e="$e" -v a="$t0" -v b="$t1" 'BEGIN { printf "%.1f", e - (a + b) / 2000 }' >"$TMPD/skew.backend"
  fi
done
[ $RELAY_OK -eq 1 ] && seg_touch rhost
[ $BACKEND_OK -eq 1 ] && seg_touch bhost
analyze

# ───────────────────────── итог ─────────────────────────
# плашка итога
emit ""; emit ""
if [ $IS_TTY -eq 1 ]; then emit "${ACC}══${R} ${PL_N} ИТОГ ${R}${PL_T} rbcheker.sh $RB_VERSION ${R}"; else emit "══ ИТОГ: rbcheker.sh $RB_VERSION"; fi
emit "  клиент: ${B}${PUB_IP}${R} ($(hostname)), интерфейс $DEV, шлюз ${GW:-нет}"
emit "  relay:  ${RELAY_IP}   backend: ${BACKEND_IP:-не указан}   домен: ${DOMAIN:-не указан}"
emit "  время:  $(date -u '+%F %T') UTC, тест шёл $((SECONDS - T_START)) с"
emit ""
printf -v hdr '  %-8s %-10s %-16s %7s %8s %8s %8s %8s  %s' "от" "до" "адрес" "потери%" "min" "avg" "max" "джиттер" "оценка"
emit "${B}${hdr}${R}"
for i in "${!P_KEY[@]}"; do
  v=$(verdict_word "${P_LOSS[$i]}")
  case "$v" in "ОК") k=ok ;; "ПЛОХО") k=bad ;; "н/д" | "нет ответа") k=info ;; *) k=warn ;; esac
  printf -v row '  %-8s %-10s %-16s %7s %8s %8s %8s %8s  ' "${P_FROM[$i]}" "${P_TO[$i]}" "${P_ADDR[$i]}" "${P_LOSS[$i]}" "${P_MIN[$i]}" "${P_AVG[$i]}" "${P_MAX[$i]}" "${P_MDEV[$i]}"
  emit "${row}$(chip $k "$v")"
done
emit "  ${D}время в мс; джиттер — стандартное отклонение RTT${R}"

segline() {
  local key="$1" label="$2" detail="$3" k="SEG_$1" t="SEGT_$1" s st
  s=$(num0 "${!k:-0}")
  if [ -z "${!t:-}" ]; then st=$(chip info "не проверялось"); else st=$(sevchip "$s"); fi
  emit "  $(padc "$label" 40)${st}"
  [ -n "$detail" ] && emit "      ${D}${detail}${R}"
}
emit ""
emit "${B}  Карта цепочки: клиент → RELAY → BACKEND → интернет${R}"
detail_c2r="ICMP до relay: потери $(pval client\>relay LOSS)%, RTT $(pval client\>relay AVG) мс, джиттер $(pval client\>relay MDEV) мс"
[ -n "$(res_get relay D1)" ] && detail_c2r="$detail_c2r; скорость ↓$(res_get relay D1) / ↑$(res_get relay U1) Мбит/с (1 поток), ↓$(res_get relay D4) / ↑$(res_get relay U4) (${ADAPT_STREAMS} потока)"
detail_r2b=""
[ "$(pval relay\>backend LOSS)" != "-" ] && detail_r2b="relay→backend: потери $(pval relay\>backend LOSS)%, RTT $(pval relay\>backend AVG) мс; backend→relay: потери $(pval backend\>relay LOSS)%, RTT $(pval backend\>relay AVG) мс"
[ -n "$(res_get r2b S)" ] && detail_r2b="$detail_r2b; скорость ↑$(res_get r2b S) / ↓$(res_get b2r S) Мбит/с"
detail_b2n=""
[ "$(pval backend\>cloudflare LOSS)" != "-" ] && detail_b2n="backend→Cloudflare: потери $(pval backend\>cloudflare LOSS)%, RTT $(pval backend\>cloudflare AVG) мс"
[ -n "$(kvn "$TMPD/par.spd_backend" down1 2>/dev/null)" ] && detail_b2n="$detail_b2n; скорость ↓$(kvn "$TMPD/par.spd_backend" down1) / ↑$(kvn "$TMPD/par.spd_backend" up1) Мбит/с"
detail_chain=""
[ -s "$TMPD/bench.out" ] && [ -n "$(kvget "$TMPD/bench.out" up1)" ] && detail_chain="через Xray с relay: ↓$(kvget "$TMPD/bench.out" down1) / ↑$(kvget "$TMPD/bench.out" up1) Мбит/с, задержка $(kvget "$TMPD/bench.out" lat_ttfb) мс"
segline client "КЛИЕНТ (ваш канал и компьютер)" "шлюз: потери $(pval client\>gateway LOSS)%"
segline c2r "КЛИЕНТ → RELAY (участок 1)" "$detail_c2r"
segline rhost "RELAY (сервер)" ""
segline r2b "RELAY ↔ BACKEND (участок 2)" "$detail_r2b"
segline bhost "BACKEND (сервер)" ""
segline b2n "BACKEND → ИНТЕРНЕТ (участок 3)" "$detail_b2n"
[ -n "${BK_STATE:-}" ] && segline direct "КЛИЕНТ → BACKEND напрямую (справочно, не часть цепочки)" ""
segline chain "RELAY → BACKEND → ИНТЕРНЕТ (Xray)" "$detail_chain"

seg_name() {
  case "$1" in client) echo "клиент" ;; c2r) echo "клиент→relay" ;; rhost) echo "relay" ;; r2b) echo "relay↔backend" ;; bhost) echo "backend" ;; b2n) echo "backend→интернет" ;; chain) echo "цепочка" ;; direct) echo "клиент→BACKEND напрямую" ;; *) echo "$1" ;; esac
}
emit ""
emit "${B}  Все наблюдения${R}"
if [ -s "$TMPD/client.deep.out" ]; then
  if grep -q "route_backend_match=1" "$TMPD/client.deep.out"; then emit "   ${D}Сквозной маршрут: внешний IPv4 совпал с BACKEND; тесты текущего системного маршрута относятся к цепочке.${R}"; else emit "   ${D}Сквозной маршрут: прохождение через BACKEND не подтверждено; клиентские результаты относятся к текущему системному маршруту.${R}"; fi
fi
emit "   ${D}Не измеряются напрямую внутреннее решение фильтра, JA3/JA4-классификация на стороне оператора и активное зондирование; результаты показывают наблюдаемые симптомы, а не гарантию.${R}"
if [ ${#F_SEV[@]} -eq 0 ]; then emit "   нет данных для выводов"; fi
for lvl in 2 1 0; do
  for i in "${!F_SEV[@]}"; do
    [ "${F_SEV[$i]}" = "$lvl" ] || continue
    emit "   $(sevchip "$lvl") ${D}$(seg_name "${F_SEG[$i]}"):${R} ${F_TXT[$i]}"
  done
done

# ---------- сводная оценка ----------
fmt1() { awk -v a="$1" 'BEGIN { printf "%.0f", a + 0 }'; }
PEN_LIST=(); SPN_LIST=()
pen() { SC_SPEED=$((SC_SPEED - $1)); PEN_LIST+=("−$1  $2"); }
spen() { SC_STEALTH=$((SC_STEALTH - $1)); SPN_LIST+=("−$1  $2"); }
seg_owner() {
  case "$1" in
    client) echo "канал, Wi-Fi и оборудование клиента (вне ratburrow)" ;;
    direct) echo "провайдер клиента или транзит, если пакеты не доходят; firewall BACKEND, если доходят (ваша настройка)" ;;
    c2r) echo "провайдер клиента и маршрут до relay (вне ratburrow)" ;;
    rhost | bhost) echo "сервер: настройки ratburrow или тариф хостера (смотрите текст)" ;;
    r2b) echo "стык между хостерами; ratburrow влияет числом соединений туннеля" ;;
    b2n) echo "хостер backend (вне ratburrow)" ;;
    chain) echo "ratburrow: Xray, nginx, мост, настройки туннеля" ;;
    *) echo "" ;;
  esac
}
SC_SPEED=100; SC_STEALTH=100; STEALTH_KNOWN=0
# Штрафуем по одному разу за участок и только по максимальной серьёзности:
# несколько связанных симптомов одного узкого места не должны обрушать оценку повторно.
for seg in client direct c2r rhost r2b bhost b2n chain; do
  maxsev=0; first=""
  for i in "${!F_SEV[@]}"; do
    if [ "${F_SEG[$i]}" = "$seg" ] && [ "${F_SEV[$i]}" -gt "$maxsev" ]; then maxsev=${F_SEV[$i]}; first="${F_TXT[$i]}"; fi
  done
  case "$seg" in client | direct) m=1 ;; *) m=2 ;; esac
  case "$maxsev" in
    2) pen $((9 * m)) "$(seg_name "$seg"): ${first:0:95}" ;;
    1) pen $((3 * m)) "$(seg_name "$seg"): ${first:0:95}" ;;
  esac
done
# скорость цепочки: если есть замер по настоящему клиентскому пути, берём его, иначе замер Xray-клиента на relay
cd1=$(kvget "$TMPD/bench.out" down1); cd4=$(kvget "$TMPD/bench.out" down4); cu1=$(kvget "$TMPD/bench.out" up1)
cdn=""; [ -n "$cd4" ] && cdn=$cd4; [ -z "$cdn" ] && cdn=$cd1
ccd=$(kvn "$TMPD/cc.out" cc_down1); ccdn=$(kvn "$TMPD/cc.out" cc_downN); ccu=$(kvn "$TMPD/cc.out" cc_up1); ccun=$(kvn "$TMPD/cc.out" cc_upN)
CH_SRC="Xray-клиент на relay"
if [ -n "$ccd" ] && [ -n "$ccu" ]; then CH_SRC="настоящий клиентский путь"; cdn=${ccdn:-$ccd}; cu1=$ccu; fi
if num_ok "$cu1"; then if flt "$cu1" 20; then pen 15 "загрузка по цепочке ${cu1} Мбит/с"; elif flt "$cu1" 50; then pen 8 "загрузка по цепочке ${cu1} Мбит/с"; elif flt "$cu1" 100; then pen 3 "загрузка по цепочке ${cu1} Мбит/с"; fi; fi
if num_ok "$cdn"; then if flt "$cdn" 20; then pen 15 "скачивание по цепочке ${cdn} Мбит/с"; elif flt "$cdn" 50; then pen 8 "скачивание по цепочке ${cdn} Мбит/с"; elif flt "$cdn" 100; then pen 3 "скачивание по цепочке ${cdn} Мбит/с"; fi; fi
ch_ratio=""
if num_ok "$cdn" && num_ok "$cu1" && fgt "$cu1" 0.1; then
  ch_ratio=$(fdiv "$cdn" "$cu1")
  if fgt "$ch_ratio" 3; then pen 15 "перекос скачивание/загрузка по цепочке ${ch_ratio}×"; elif fgt "$ch_ratio" 2; then pen 8 "перекос скачивание/загрузка по цепочке ${ch_ratio}×"; elif fgt "$ch_ratio" 1.5; then pen 3 "перекос скачивание/загрузка по цепочке ${ch_ratio}×"; fi
fi
[ "$SC_SPEED" -lt 0 ] && SC_SPEED=0
# скрытность: параметры TLS relay, реакция на чужие запросы, «заморозка», число соединений туннеля
if [ -s "$TMPD/tls.out" ]; then
  STEALTH_KNOWN=1
  if [ "$(kvget "$TMPD/tls.out" tls)" != ok ]; then spen 50 "TLS-рукопожатие с relay не удалось"
  else
    grep -q 'TLSv1\.3' "$TMPD/tls.out" || spen 25 "relay отвечает не по TLS 1.3"
    grep -qi 'ALPN.*h2' "$TMPD/tls.out" || spen 10 "relay не согласует HTTP/2"
    case "$(kvget "$TMPD/tls.out" cert)" in expired) spen 40 "сертификат просрочен" ;; 7d) spen 30 "сертификат истекает менее чем через 7 дней" ;; 20d) spen 10 "сертификат истекает менее чем через 20 дней" ;; esac
  fi
  [ -z "$DOMAIN" ] || [ -n "${RL_TTFB:-}" ] || spen 15 "сайт relay по домену не отвечает"
  fz=$(res_get relay D1); if num_ok "$fz" && flt "$fz" 0.3; then spen 40 "крупные передачи с relay почти встают («заморозка»)"; fi
  prb=$(kvn "$TMPD/probe.out" pr_bad); if [ -n "$prb" ] && [ "$prb" -gt 0 ]; then n=$((prb * 10)); [ $n -gt 30 ] && n=30; spen $n "relay отвечает необычно на $prb проб(ы) сайта"; fi
  if [ -n "${TUN_CONNS:-}" ] && [ "$TUN_CONNS" -gt 8 ]; then spen 5 "в туннеле ${TUN_CONNS} параллельных соединений"; fi
  [ "$SC_STEALTH" -lt 0 ] && SC_STEALTH=0
fi
if [ $STEALTH_KNOWN -eq 1 ]; then SC_ALL=$(( (SC_SPEED * 6 + SC_STEALTH * 4) / 10 )); else SC_ALL=$SC_SPEED; fi
grade() { if [ "$1" -ge 90 ]; then echo A; elif [ "$1" -ge 80 ]; then echo B; elif [ "$1" -ge 70 ]; then echo C; elif [ "$1" -ge 55 ]; then echo D; else echo F; fi; }
scchip() { if [ "$1" -ge 85 ]; then chip ok "$1 / 100 · $(grade "$1")"; elif [ "$1" -ge 65 ]; then chip warn "$1 / 100 · $(grade "$1")"; else chip bad "$1 / 100 · $(grade "$1")"; fi; }

emit ""; emit ""
if [ $IS_TTY -eq 1 ]; then emit "${ACC}══${R} ${PL_N} СВОДКА ${R}${PL_T} оценка канала и главные проблемы ${R}"; else emit "══ СВОДКА: оценка канала и главные проблемы"; fi
emit ""
emit "  ${B}Общая оценка${R}      $(scchip "$SC_ALL")"
emit "  Скорость            $(scchip "$SC_SPEED")   ${D}насколько быстро и ровно работает цепочка (по участкам и замерам)${R}"
if [ $STEALTH_KNOWN -eq 1 ]; then emit "  Скрытность          $(scchip "$SC_STEALTH")   ${D}по доступным признакам: TLS, HTTP/2, сертификат, ответы на чужие запросы, «заморозка», число соединений туннеля${R}"
else emit "  Скрытность          $(chip info "нет данных")   ${D}не удалось проверить TLS relay (нужен openssl и домен)${R}"; fi
if [ ${#PEN_LIST[@]} -gt 0 ]; then
  emit "  ${D}из чего сложена оценка скорости (баллы вычитаются из 100):${R}"
  for i in "${!PEN_LIST[@]}"; do [ "$i" -lt 6 ] && emit "    ${D}${PEN_LIST[$i]}${R}"; done
fi
if [ ${#SPN_LIST[@]} -gt 0 ]; then
  emit "  ${D}из чего сложена оценка скрытности:${R}"
  for i in "${!SPN_LIST[@]}"; do [ "$i" -lt 6 ] && emit "    ${D}${SPN_LIST[$i]}${R}"; done
fi
emit "  ${D}условия: замеры скорости цепочки взяты с источника «${CH_SRC}»; профиль нагрузки «${ADAPT_CLASS}».${R}"

# ---------- полнота отчёта: какие проверки не выполнились (выводы по таким участкам неполные) ----------
MISS=(); PLAN_N=0
chk() { PLAN_N=$((PLAN_N + 1)); eval "$2" >/dev/null 2>&1 || MISS+=("$1"); }
chk "SSH-доступ к BACKEND (без него нет серверных данных BACKEND, захвата пакетов и теста relay ↔ backend)" '[ -z "$BACKEND_IP" ] || [ $BACKEND_OK -eq 1 ]'
chk "серверный сбор данных RELAY" '[ $RELAY_OK -ne 1 ] || grep -q "^хост:" "$TMPD/par.surv_relay"'
chk "серверный сбор данных BACKEND" '[ $BACKEND_OK -ne 1 ] || grep -q "^хост:" "$TMPD/par.surv_backend"'
chk "пинги и маршруты с BACKEND" '[ $BACKEND_OK -ne 1 ] || num_ok "$(pval backend\>relay LOSS)"'
chk "скорость BACKEND в интернет" '[ $BACKEND_OK -ne 1 ] || [ -n "$(kvn "$TMPD/par.spd_backend" down1)" ]'
chk "канал relay ↔ backend (SSH)" '[ $BACKEND_OK -ne 1 ] || [ -n "$(res_get r2b S)" ]'
chk "масштабирование потоков relay ↔ backend" '[ $BACKEND_OK -ne 1 ] || [ -n "$(res_get r2b SC1)" ]'
chk "замеры client ↔ BACKEND через relay" '[ $BACKEND_OK -ne 1 ] || { [ -n "$(res_get via D1)$(res_get via2 D1)" ] && [ -n "$(res_get via U1)$(res_get via2 U1)" ]; }'
chk "сквозной тест Xray на relay" '[ $RELAY_OK -ne 1 ] || [ -n "$(kvget "$TMPD/bench.out" up1)" ]'
chk "CPU RELAY во время теста" '[ $RELAY_OK -ne 1 ] || [ -n "$(kvn "$TMPD/watch.relay" cpu_peak)" ]'
chk "CPU BACKEND во время теста" '[ $BACKEND_OK -ne 1 ] || [ -n "$(kvn "$TMPD/watch.backend" cpu_peak)" ]'
chk "счётчики BACKEND за тест" '[ $BACKEND_OK -ne 1 ] || [ -n "$(gv SV_backend_pct "")" ]'
if [ -s "$TMPD/chk.fail" ]; then while IFS= read -r ln; do PLAN_N=$((PLAN_N + 1)); MISS+=("$ln"); done <"$TMPD/chk.fail"; fi
DONE_N=$((PLAN_N - ${#MISS[@]}))
if [ ${#MISS[@]} -eq 0 ]; then emit "  Полнота отчёта      $(chip ok "${DONE_N} из ${PLAN_N} проверок")   ${D}все запланированные проверки выполнены${R}"
else
  if [ $((DONE_N * 100 / PLAN_N)) -lt 70 ]; then k=bad; else k=warn; fi
  emit "  Полнота отчёта      $(chip $k "${DONE_N} из ${PLAN_N} проверок")   ${D}не выполнено: ${#MISS[@]}; выводы по этим участкам неполные, оценка скорости может быть искажена${R}"
  for ln in "${MISS[@]}"; do emit "    ${D}нет данных: ${ln}${R}"; done
fi
if [ -z "${CLIENT_LINK:-}" ] && [ $VPN_ACTIVE -eq 0 ]; then
  emit "  ${D}VPN был выключен и ссылка клиента не передана: клиентские замеры к Cloudflare показывают прямой канал, а не цепочку. Для настоящего пути передайте ссылку клиента (vless://) при запуске.${R}"
fi

MR_L=(); MR_V=(); MR_K=(); MR_T=()
mrow() { MR_L+=("$1"); MR_V+=("$2"); MR_K+=("$3"); MR_T+=("$4"); }
mflush() {
  local i w1=0 w2=0
  local c1 c2
  for i in "${!MR_L[@]}"; do c1=$(clen "${MR_L[$i]}"); c2=$(clen "${MR_V[$i]}"); [ "$c1" -gt $w1 ] && w1=$c1; [ "$c2" -gt $w2 ] && w2=$c2; done
  for i in "${!MR_L[@]}"; do emit "  $(padc "${MR_L[$i]}" $w1)  $(padc "${MR_V[$i]}" $w2)  $(chip "${MR_K[$i]}" "${MR_T[$i]}")"; done
  MR_L=(); MR_V=(); MR_K=(); MR_T=()
}
kind_up() { if ! num_ok "$1"; then echo info; elif flt "$1" "$2"; then echo bad; elif flt "$1" "$3"; then echo warn; else echo ok; fi; }
word_up() { case "$1" in ok) echo ОК ;; warn) echo СРЕДНЯЯ ;; bad) echo НИЗКАЯ ;; *) echo ИНФО ;; esac; }
word_ratio() { case "$1" in ok) echo ОК ;; warn) echo ПЕРЕКОС ;; bad) echo СИЛЬНЫЙ\ ПЕРЕКОС ;; *) echo ИНФО ;; esac; }
sev_word() { case "$1" in 0) echo ОК ;; 1) echo ВНИМАНИЕ ;; *) echo ПЛОХО ;; esac; }
sev_kind() { case "$1" in 0) echo ok ;; 1) echo warn ;; *) echo bad ;; esac; }
ratio_kind() { if fgt "$1" "$3"; then echo bad; elif fgt "$1" "$2"; then echo warn; else echo ok; fi; }

emit ""; emit "${B}  Метрики: клиент и участок до relay${R}"
v1=$(pval client\>relay AVG); v2=$(pval client\>relay MDEV); v3=$(pval client\>relay LOSS)
gj=$(pval client\>gateway MDEV); gv=$(pval client\>gateway AVG)
if num_ok "$gj"; then if fgt "$gj" 10; then k=warn; tt=НЕСТАБИЛЬНА; else k=ok; tt=ОК; fi; mrow "Локальная сеть клиента (до шлюза)" "RTT ${gv} мс, джиттер ${gj} мс" $k $tt; fi
if num_ok "$v1"; then if fgt "$v1" 80; then k=bad; elif fgt "$v1" 40; then k=warn; else k=ok; fi; mrow "Задержка клиент → relay" "${v1} мс, джиттер ${v2} мс" $k "$([ $k = ok ] && echo ОК || echo ВНИМАНИЕ)"; fi
if num_ok "$v3"; then k=$(loss_sev "$v3"); mrow "Потери клиент → relay (ICMP)" "${v3}%" "$(sev_kind $k)" "$(sev_word $k)"; fi
rd=$(res_get relay D1); ru=$(res_get relay U1); rd4=$(res_get relay D4); ru4=$(res_get relay U4)
if num_ok "$rd" && num_ok "$ru"; then
  mn=$(awk -v a="$rd" -v b="$ru" 'BEGIN { print (a < b) ? a : b }'); k=$(kind_up "$mn" 20 60)
  mrow "Скорость клиент ↔ relay ↓ / ↑ (SSH, 1 поток)" "$(fmt1 "$rd") / $(fmt1 "$ru") Мбит/с" $k "$(word_up $k)"
  if fgt "$ru" 0.1; then ra=$(fdiv "$rd" "$ru"); mrow "Асимметрия клиент ↔ relay (↓ / ↑)" "${ra}×" "$(ratio_kind "$ra" 1.7 3)" "$(word_ratio "$(ratio_kind "$ra" 1.7 3)")"; fi
fi
if [ "$(res_get relay BU)" = 1 ]; then mrow "Профиль загрузки на relay" "всплеск, затем ~$(fmt1 "$(res_get relay PU)") Мбит/с" warn "ШЕЙПЕР"
elif [ -n "$(res_get relay BU)" ]; then mrow "Профиль загрузки на relay" "ровный" ok "ОК"; fi
fz=$(res_get relay D1)
if num_ok "$fz"; then if flt "$fz" 0.3; then mrow "«Заморозка» потока после ~16 КБ" "обнаружена" bad ЕСТЬ; else mrow "«Заморозка» потока после ~16 КБ" "не обнаружена" ok ОК; fi; fi
ser=$(kvget "$TMPD/client.deep.out" dir_up_series)
if [ -n "$ser" ] && [ "$(printf '%s\n' $ser | wc -l | tr -d ' ')" -ge 4 ]; then
  sf=$(printf '%s\n' $ser | head -n2 | awk '{ s += $1 } END { printf "%.0f", s / NR }'); sl=$(printf '%s\n' $ser | tail -n2 | awk '{ s += $1 } END { printf "%.0f", s / NR }')
  if awk -v a="$sf" -v b="$sl" 'BEGIN { exit !(b > 0 && a > b * 1.6) }'; then mrow "Серия загрузок в Cloudflare (начало → конец)" "${sf} → ${sl} Мбит/с" warn "ШЕЙПЕР"; else mrow "Серия загрузок в Cloudflare (начало → конец)" "${sf} → ${sl} Мбит/с" ok "РОВНО"; fi
fi
dk=$(kvn "$TMPD/client.deep.out" doh_ok); dt=$(kvn "$TMPD/client.deep.out" doh_total)
if [ -n "$dt" ]; then if [ "${dk:-0}" -eq "$dt" ]; then mrow "DNS-over-HTTPS (3 сервера)" "работают все" ok ОК; elif [ "${dk:-0}" -eq 0 ]; then mrow "DNS-over-HTTPS (3 сервера)" "не отвечает ни один" bad БЛОК; else mrow "DNS-over-HTTPS (3 сервера)" "работают ${dk} из ${dt}" warn ЧАСТИЧНО; fi; fi
if [ -n "$(kvget "$TMPD/client.deep.out" rep_down_bad)" ]; then
  rt=$(( $(num0 "$(kvget "$TMPD/client.deep.out" rep_down_bad)") + $(num0 "$(kvget "$TMPD/client.deep.out" rep_up_bad)") ))
  if [ "$rt" -eq 0 ]; then mrow "Повторные передачи 1 МБ (прямой путь)" "6 из 6 без ошибок" ok ОК; elif [ "$rt" -eq 1 ]; then mrow "Повторные передачи 1 МБ (прямой путь)" "1 ошибка из 6" warn ВНИМАНИЕ; else mrow "Повторные передачи 1 МБ (прямой путь)" "$rt ошибок из 6" bad ПЛОХО; fi
fi
case "${BK_STATE:-}" in
  open) mrow "Прямой доступ клиент → BACKEND" "открыты порты, достижим" info "ИНФО" ;;
  reachable) mrow "Прямой доступ клиент → BACKEND" "достижим (порты закрыты, ответ RST)" ok "ОК" ;;
  firewall) mrow "Прямой доступ клиент → BACKEND" "закрыт firewall BACKEND, пакеты доходят" ok "ОЖИДАЕМО" ;;
  blocked_in) mrow "Прямой доступ клиент → BACKEND" "пакеты до BACKEND не доходят" bad "БЛОКИРОВКА" ;;
  blocked_out) mrow "Прямой доступ клиент → BACKEND" "ответы BACKEND до клиента не доходят" bad "БЛОКИРОВКА" ;;
  unknown) mrow "Прямой доступ клиент → BACKEND" "нет ответа, причина не определена" warn "НЕЯСНО" ;;
esac
mflush

emit ""; emit "${B}  Метрики: участок relay ↔ backend и серверы${R}"
sc1=$(res_get r2b SC1); scb=$(res_get r2b SCBEST); scn=$(res_get r2b SCN)
rr=$(res_get b2r SCBEST); [ -z "$rr" ] && rr=$(res_get b2r S)
rf=$scb; [ -z "$rf" ] && rf=$(res_get r2b S)
if num_ok "$sc1" && num_ok "$scb"; then mrow "Канал relay → backend (1 поток / потолок)" "$(fmt1 "$sc1") / $(fmt1 "$scb") Мбит/с, потолок при ${scn} пот." info "ИНФО"; fi
if num_ok "$rf" && num_ok "$rr" && fgt "$rf" 0.1; then ra=$(fdiv "$rr" "$rf"); mrow "Асимметрия relay ↔ backend (обратно / вперёд)" "${ra}×" "$(ratio_kind "$ra" 2 4)" "$(word_ratio "$(ratio_kind "$ra" 2 4)")"; fi
for h in relay backend; do
  [ -s "$TMPD/watch.$h" ] || continue
  wp=$(kvn "$TMPD/watch.$h" cpu_peak); [ -n "$wp" ] || continue
  wsv=$(kvn "$TMPD/watch.$h" cpu_server_est); [ -z "$wsv" ] && wsv=$wp
  if [ "$wsv" -ge 85 ]; then k=bad; tt=УПОР; elif [ "$wsv" -ge 65 ]; then k=warn; tt=ВЫСОКАЯ; else k=ok; tt=ОК; fi
  stv=$(gv "SV_${h}_steal" "")
  mrow "CPU $(echo $h | tr a-z A-Z): сервер (пик всего)" "≈${wsv}% (${wp}%)$( [ -n "$stv" ] && echo ", steal ${stv}%")" $k $tt
done
cu=$(kvn "$TMPD/watch.relay" ph_ng_up_ceil); cdw=$(kvn "$TMPD/watch.relay" ph_ng_dn_ceil)
if [ -n "$cu$cdw" ]; then
  lowc=$(printf '%s\n%s\n' "${cu:-99999}" "${cdw:-99999}" | sort -n | head -n1)
  if [ "$lowc" -lt 60 ]; then k=bad; elif [ "$lowc" -lt 120 ]; then k=warn; else k=ok; fi
  mrow "Оценка потолка RELAY по CPU (↓ / ↑)" "≈ ${cdw:-н/д} / ${cu:-н/д} Мбит/с" $k "$(word_up $k)"
fi
for h in relay backend; do
  pv=$(gv "SV_${h}_pct" ""); [ -n "$pv" ] || continue
  k=$(retr_sev "$pv"); mrow "Повторы TCP на $(echo $h | tr a-z A-Z) за тест" "${pv}%" "$(sev_kind $k)" "$(sev_word $k)"
done
if [ -n "${TUN_CONNS:-}" ]; then if [ "$TUN_CONNS" -gt 8 ]; then k=warn; tt=МНОГО; else k=ok; tt=ОК; fi; mrow "Соединений в туннеле BACKEND → RELAY" "$TUN_CONNS" $k $tt; fi
sb2=$(cat "$TMPD"/par.* "$TMPD"/out.[0-9]* 2>/dev/null | grep -ciE 'banner exchange|Connection timed out|Connection reset by|kex_exchange_identification|Connection refused')
if [ "${sb2:-0}" -eq 0 ]; then mrow "SSH к серверам во время теста" "без срывов" ok ОК; else mrow "SSH к серверам во время теста" "срывов: ${sb2}" warn НЕСТАБИЛЕН; fi
if [ -s "$TMPD/ext.out" ] && [ -z "$(kvget "$TMPD/ext.out" ext_skipped)" ]; then
  mrow "Порт BACKEND с внешних точек (RU / мир)" "$(kvn "$TMPD/ext.out" ext_ru_ok) из $(kvn "$TMPD/ext.out" ext_ru_n) / $(kvn "$TMPD/ext.out" ext_w_ok) из $(kvn "$TMPD/ext.out" ext_w_n)" info "ИНФО"
fi
if grep -q 'версии различаются' "$TMPD/par.surv_relay" 2>/dev/null; then mrow "Версии Xray RELAY / BACKEND" "различаются" warn ВНИМАНИЕ; fi
mflush

emit ""; emit "${B}  Метрики: цепочка целиком${R}"
if num_ok "$cdn" && num_ok "$cu1"; then
  mn=$(awk -v a="$cdn" -v b="$cu1" 'BEGIN { print (a < b) ? a : b }'); k=$(kind_up "$mn" 20 50)
  mrow "Скорость цепочки ↓ / ↑ (${CH_SRC})" "$(fmt1 "$cdn") / $(fmt1 "$cu1") Мбит/с" $k "$(word_up $k)"
  [ -n "$ch_ratio" ] && mrow "Асимметрия цепочки (↓ / ↑)" "${ch_ratio}×" "$(ratio_kind "$ch_ratio" 1.7 3)" "$(word_ratio "$(ratio_kind "$ch_ratio" 1.7 3)")"
fi
u1min=$(kvget "$TMPD/bench.out" up1_min); u1max=$(kvget "$TMPD/bench.out" up1_max); u1src="тест на relay"
if [ -n "$(kvn "$TMPD/cc.out" cc_up1_min)" ]; then u1min=$(kvn "$TMPD/cc.out" cc_up1_min); u1max=$(kvn "$TMPD/cc.out" cc_up1_max); u1src="настоящий путь"; fi
if num_ok "$u1min" && num_ok "$u1max" && fgt "$u1min" 0.1; then ra=$(fdiv "$u1max" "$u1min"); if fgt "$ra" 2; then k=warn; tt="РАЗБРОС (шейпер?)"; else k=ok; tt=СТАБИЛЬНО; fi; mrow "Разброс загрузки по 3 замерам: ${u1src} (мин – макс)" "${u1min} – ${u1max} Мбит/с" $k "$tt"; fi
lt=$(kvget "$TMPD/bench.out" lat_ttfb); [ -n "$ccd" ] && lt=$(kvn "$TMPD/cc.out" cc_lat)
if num_ok "$lt" && [ "$lt" -gt 0 ]; then if [ "$lt" -gt 500 ]; then k=bad; elif [ "$lt" -gt 250 ]; then k=warn; else k=ok; fi; mrow "Задержка через цепочку (до 1-го байта)" "${lt} мс" $k "$([ $k = ok ] && echo ОК || echo ВЫСОКАЯ)"; fi
mflush

emit ""; emit "${B}  Метрики: скрытность${R}"
if [ -s "$TMPD/tls.out" ] && [ "$(kvget "$TMPD/tls.out" tls)" = ok ]; then
  tv=$(grep -o 'TLSv1\.[23]' "$TMPD/tls.out" | head -n1); av=h2; grep -qi 'ALPN.*h2' "$TMPD/tls.out" || av="нет h2"
  if [ "$tv" = TLSv1.3 ] && [ "$av" = h2 ]; then k=ok; tt=ОК; else k=warn; tt=НЕТИПИЧНО; fi
  mrow "TLS relay" "${tv:-?}, ${av}, сертификат: $(kvget "$TMPD/tls.out" cert)" $k $tt
fi
if [ -s "$TMPD/probe.out" ] && [ -z "$(kvget "$TMPD/probe.out" pr_skipped)" ]; then
  prb=$(kvn "$TMPD/probe.out" pr_bad)
  if [ "${prb:-0}" -eq 0 ]; then mrow "Ответы relay на чужие запросы" "13 из 13 как у обычного сайта" ok ОК; else mrow "Ответы relay на чужие запросы" "необычно на ${prb} из 13" warn ВНИМАНИЕ; fi
fi
mflush
if [ -z "$(kvget "$TMPD/tls.out" tls)" ] && [ ! -s "$TMPD/probe.out" ]; then emit "  ${D}данных о скрытности нет${R}"; fi

# ---------- сравнение с прошлым прогоном ----------
rbkv() { printf '#RB %s=%s\n' "$1" "$2" | rawo; }
rb_prev=$(ls -1 "$(report_dir)"/rbcheker_*.txt 2>/dev/null | sort | tail -n1)
CMP_KEYS=(score_all score_speed score_stealth relay_rtt relay_jit relay_loss c2r_d1 c2r_u1 chain_down chain_up chain_lat relay_ceil_dn relay_ceil_up cpu_relay_srv retr_relay retr_backend steal_backend tun_conns probe_bad gw_jit)
CMP_LBL=("Общая оценка" "Оценка скорости" "Оценка скрытности" "RTT до relay, мс" "Джиттер до relay, мс" "Потери до relay, %" "Скорость client↔relay вниз" "Скорость client↔relay вверх" "Цепочка вниз, Мбит/с" "Цепочка вверх, Мбит/с" "Задержка цепочки, мс" "Потолок relay вниз, Мбит/с" "Потолок relay вверх, Мбит/с" "CPU сервера relay, %" "Повторы TCP relay, %" "Повторы TCP backend, %" "Steal backend, %" "Соединений туннеля" "Необычных ответов relay" "Джиттер локальной сети, мс")
# 1 — больше лучше, 0 — меньше лучше
CMP_DIR=(1 1 1 0 0 0 1 1 1 1 0 1 1 0 0 0 0 0 0 0)
CMP_NOW=(
  "$SC_ALL" "$SC_SPEED" "$([ $STEALTH_KNOWN -eq 1 ] && echo $SC_STEALTH)" "$v1" "$v2" "$v3"
  "$rd" "$ru" "$cdn" "$cu1" "$lt" "$cdw" "$cu" "$(kvn "$TMPD/watch.relay" cpu_server_est)"
  "$(gv SV_relay_pct '')" "$(gv SV_backend_pct '')" "$(gv SV_backend_steal '')" "${TUN_CONNS:-}" "$(kvn "$TMPD/probe.out" pr_bad)" "$gj"
)
if [ -n "$rb_prev" ]; then
  emit ""; emit "${B}  Сравнение с прошлым прогоном${R} ${D}($(basename "$rb_prev" .txt | sed 's/^rbcheker_//; s/_/ /'))${R}"
  cmp_n=0
  for i in "${!CMP_KEYS[@]}"; do
    pv=$(sed -n "s/^#RB ${CMP_KEYS[$i]}=//p" "$rb_prev" 2>/dev/null | head -n1); nv="${CMP_NOW[$i]}"
    num_ok "$pv" && num_ok "$nv" || continue
    cmp_n=$((cmp_n + 1))
    dl=$(awk -v a="$pv" -v b="$nv" 'BEGIN { if (a + 0 == 0) { if (b + 0 == 0) print 0; else print 100 } else printf "%.0f", (b - a) * 100 / a }')
    if [ "${CMP_DIR[$i]}" = 1 ]; then good=$dl; else good=$((0 - dl)); fi
    thr=10
    case "${CMP_KEYS[$i]}" in score_*) good=$(awk -v a="$pv" -v b="$nv" 'BEGIN { printf "%.0f", b - a }'); thr=5 ;; esac   # оценки сравниваем в баллах, остальное в процентах
    if [ "$good" -ge $thr ]; then k=ok; tt=ЛУЧШЕ; elif [ "$good" -le $((0 - thr)) ]; then k=bad; tt=ХУЖЕ; else k=warn; tt="БЕЗ ИЗМЕНЕНИЙ"; fi
    [ "$k" = warn ] && k=info
    mrow "${CMP_LBL[$i]}" "было ${pv} → стало ${nv} (${dl}%)" $k "$tt"
  done
  [ $cmp_n -eq 0 ] && emit "  ${D}в прошлом отчёте нет сопоставимых метрик (он создан старой версией)${R}"
  mflush
fi

# ---------- главные проблемы ----------
emit ""; emit "${B}  Главные проблемы${R}"
np=0
for lvl in 2 1; do
  for i in "${!F_SEV[@]}"; do
    [ "${F_SEV[$i]}" = "$lvl" ] || continue
    np=$((np + 1)); [ $np -gt 6 ] && continue
    emit "   $(sevchip "$lvl") ${B}$(seg_name "${F_SEG[$i]}")${R}  ${F_TXT[$i]}"
    emit "        ${D}кто чинит: $(seg_owner "${F_SEG[$i]}")${R}"
  done
done
[ $np -gt 6 ] && emit "   ${D}… и ещё $((np - 6)): см. «Все наблюдения» выше и отчёт в файле${R}"
if [ $np -eq 0 ]; then emit "   $(chip ok ОК) серьёзных проблем не найдено"; fi
emit ""
if [ "$SC_ALL" -ge 85 ] && [ $np -eq 0 ]; then emit "  ${BGRN}Вывод:${R} канал быстрый и ровный, отличий от обычного сайта по проверенным признакам не видно."
elif [ "$SC_ALL" -ge 65 ]; then emit "  ${BYLW}Вывод:${R} канал рабочий, но есть замечания (см. «Главные проблемы»)."
else emit "  ${BRED}Вывод:${R} канал заметно ограничен, начинайте с первой проблемы в списке."; fi
emit ""

# ---------- машинная сводка в конец файла (для сравнения прогонов и для передачи разработчику) ----------
rbkv version "$RB_VERSION"; rbkv time "$(date -u '+%F %T')"
rbkv score_all "$SC_ALL"; rbkv score_speed "$SC_SPEED"; [ $STEALTH_KNOWN -eq 1 ] && rbkv score_stealth "$SC_STEALTH"
for i in "${!CMP_KEYS[@]}"; do case "${CMP_KEYS[$i]}" in score_*) continue ;; esac; [ -n "${CMP_NOW[$i]}" ] && rbkv "${CMP_KEYS[$i]}" "${CMP_NOW[$i]}"; done
rbkv profile "$ADAPT_CLASS"; rbkv chain_source "$CH_SRC"; rbkv backend_direct "${BK_STATE:-н/д}"; rbkv completeness "${DONE_N}/${PLAN_N}"
[ -n "$(kvn "$TMPD/client.deep.out" thr_slow)" ] && rbkv thr_slow "$(kvn "$TMPD/client.deep.out" thr_slow)"
[ -n "$(kvget "$TMPD/client.deep.out" dir_up_series)" ] && rbkv dir_up_series "$(kvget "$TMPD/client.deep.out" dir_up_series)"
finish_report
