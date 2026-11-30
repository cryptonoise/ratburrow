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

RB_VERSION="2.9"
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
padc() { local t="$1" w="$2" n=${#1}; if [ "$n" -lt "$w" ]; then printf '%s%*s' "$t" $((w - n)) ""; else printf '%s' "$t"; fi; }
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
  awk -v raw="$RAW" '{ if (substr($0, 1, 1) == "\001") { print substr($0, 2) >> raw; fflush(raw) } else { print; fflush(); print >> raw; fflush(raw) } }' <"$TMPD/out.fifo" >&3 &
  AWK_PID=$!
  exec >"$TMPD/out.fifo"
  REPORT_OK=1
}
rawo() { if [ "$REPORT_OK" = 1 ]; then awk '{ print "\001" $0 }'; else cat >/dev/null; fi; }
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
  [ -n "$scr" ] && sed 's/\r$//' "$file" | grep -v '^#KV ' | grep -E -- "$scr" | head -n 60 | sed 's/^ *//; s/^/    /'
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
  local pat='xray|v2ray|sing-box|clash|mihomo|hiddify|happ|incy|v2box|wireguard|openvpn|tailscale|nekoray|outline|amnezia|zerotier|warp|nordvpn|protonvpn' found=""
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
RSSH=(); BSSH=(); PROXY_CMD=""
ssh_arrays() {
  local common=(-o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o "UserKnownHostsFile=$TMPD/kh" -o LogLevel=ERROR
    -o ConnectTimeout=10 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o Compression=no
    -o Ciphers=aes128-gcm@openssh.com,aes128-ctr,chacha20-poly1305@openssh.com)
  RSSH=("${common[@]}" -i "$RKEY" -p "$RELAY_PORT")
  BSSH=("${common[@]}" -i "${BKEY:-$RKEY}" -p "$BACKEND_PORT")
  PROXY_CMD="ssh ${RSSH[*]} -W %h:%p root@$RELAY_IP"
}
rs() { ssh "${RSSH[@]}" "root@$RELAY_IP" "$@"; }
rsA() { ssh -A "${RSSH[@]}" "root@$RELAY_IP" "$@"; }
bs_direct() { ssh "${BSSH[@]}" "root@$BACKEND_IP" "$@"; }
bs_via() { ssh "${BSSH[@]}" -o "ProxyCommand=$PROXY_CMD" "root@$BACKEND_IP" "$@"; }
bs() { if [ "$BK_MODE" = direct ]; then bs_direct "$@"; else bs_via "$@"; fi; }
bsA() { if [ "$BK_MODE" = direct ]; then ssh -A "${BSSH[@]}" "root@$BACKEND_IP" "$@"; else ssh -A "${BSSH[@]}" -o "ProxyCommand=$PROXY_CMD" "root@$BACKEND_IP" "$@"; fi; }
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
for k in net.ipv4.tcp_congestion_control net.core.default_qdisc net.ipv4.tcp_mtu_probing net.ipv4.tcp_slow_start_after_idle net.ipv4.tcp_notsent_lowat net.core.rmem_max net.core.wmem_max net.ipv4.tcp_rmem net.ipv4.tcp_wmem; do echo "$k = $(sysctl -n $k 2>/dev/null)"; done
ctc=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null); ctm=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)
[ -n "$ctc" ] && echo "conntrack:   $ctc из $ctm"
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
sleep 2
mb() { awk -v b="$1" 'BEGIN { printf "%.1f", b * 8 / 1000000 }'; }
cdown() { local r; r=$(curl -s -o /dev/null -m 25 -x "socks5h://127.0.0.1:$1" -w '%{speed_download} %{http_code}' 'https://speed.cloudflare.com/__down?bytes=90000000' 2>/dev/null); [ "${r##* }" = 200 ] && echo "${r%% *}"; }
cdown4() {
  local i pids=""
  i=1
  while [ "$i" -le "$max_streams" ]; do ( curl -s -o /dev/null -m 25 -x "socks5h://127.0.0.1:$1" -w '%{speed_download}\n' 'https://speed.cloudflare.com/__down?bytes=52428800' >"$tmp/d.$i" 2>/dev/null ) & pids="$pids $!"; i=$((i + 1)); done
  wait $pids
  cat "$tmp"/d.* 2>/dev/null | awk '{ s += $1 } END { print s + 0 }'; rm -f "$tmp"/d.*
}
cup() { head -c 20971520 /dev/zero 2>/dev/null | curl -s -o /dev/null -m 45 -x "socks5h://127.0.0.1:$1" -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{speed_upload}' 'https://speed.cloudflare.com/__up' 2>/dev/null; }
bigger() { awk -v a="${1:-0}" -v b="${2:-0}" 'BEGIN { print (a + 0 > b + 0) ? a : b }'; }

echo "— путь 1: через nginx (127.0.0.1:443, TLS, HTTP/2), как ходят пользователи"
ip=$(curl -4 -s --max-time 25 -x socks5h://127.0.0.1:21483 https://api.ipify.org | tr -d '[:space:]')
echo "выходной IP цепочки: ${ip:-нет ответа} (должен быть IP BACKEND: ${BIP:-?})"
echo "— задержка через цепочку (google generate_204, 6 запросов)"
for i in 1 2 3 4 5 6; do
  curl -s -o /dev/null -m 15 -x socks5h://127.0.0.1:21483 -w '%{http_code} tcp=%{time_connect} ttfb=%{time_starttransfer} total=%{time_total}\n' https://www.google.com/generate_204
  sleep 0.3
done | tee "$tmp/lat"
lat=$(awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^ttfb=/) { sub(/ttfb=/, "", $i); s += $i; n++ } } END { if (n) printf "%.0f", s / n * 1000; else print 0 }' "$tmp/lat")
code=$(tail -n 1 "$tmp/lat" | awk '{ print $1 }')
echo "задержка до первого байта через цепочку: ${lat} мс (среднее из 6)"
d1=$(cdown 21483)
if [ -n "$d1" ]; then echo "через цепочку: скачивание, 1 поток (90 МБ / до 25 с): $(mb "$d1") Мбит/с"; else echo "через цепочку: скачивание, 1 поток: недоступно (отказ Cloudflare)"; fi
s4=$(cdown4 21483)
echo "через цепочку: скачивание, $max_streams поток(а/ов) (по 50 МБ): $(mb "$s4") Мбит/с суммарно"
ua=$(cup 21483); ub=$(cup 21483); u1=$(bigger "$ua" "$ub")
echo "через цепочку: загрузка, 1 поток (2 замера по 20 МБ): $(mb "${ua:-0}") / $(mb "${ub:-0}") Мбит/с"

echo "— путь 2: напрямую в inbound 127.0.0.1:21443, минуя nginx (без TLS)"
ip2=$(curl -4 -s --max-time 15 -x socks5h://127.0.0.1:21484 https://api.ipify.org | tr -d '[:space:]')
if [ -n "$ip2" ]; then
  dd1=$(cdown 21484); da=$(cup 21484); db2=$(cup 21484); du1=$(bigger "$da" "$db2")
  echo "минуя nginx: скачивание, 1 поток: $([ -n "$dd1" ] && echo "$(mb "$dd1") Мбит/с" || echo недоступно); загрузка, 1 поток (2 замера): $(mb "${da:-0}") / $(mb "${db2:-0}") Мбит/с"
  [ -n "$dd1" ] && echo "#KV dn_down1=$(mb "$dd1")"
  echo "#KV dn_up1=$(mb "${du1:-0}")"
else
  echo "подключение напрямую к inbound 21443 не удалось (возможно, он принимает только TLS): сравнение с nginx пропущено"
  echo "#KV dn_skipped=1"
fi
echo "#KV exit_ip=${ip}"
echo "#KV backend_ip=${BIP}"
echo "#KV lat_ttfb=${lat}"
echo "#KV code=${code}"
[ -n "$d1" ] && echo "#KV down1=$(mb "$d1")"
echo "#KV down4=$(mb "$s4")"
echo "#KV up1=$(mb "${u1:-0}")"
EOS

IFS= read -r -d '' R_WATCH_START <<'EOS'
# фоновый сэмплер: раз в секунду пишет счётчики CPU и тики процессов xray и nginx (до 150 с)
f=/tmp/.st-watch
[ -f $f.pid ] && kill "$(cat $f.pid 2>/dev/null)" 2>/dev/null
rm -f $f.log $f.pid
cat >$f.sh <<'SMP'
n=0
while [ $n -lt 150 ]; do
  read -r _ u ni sy id w q sq st _ </proc/stat
  xt=$(for p in $(pgrep -f 'xray-linux' 2>/dev/null); do cat /proc/$p/stat 2>/dev/null; done | awk '{ s += $14 + $15 } END { print s + 0 }')
  nt=$(for p in $(pgrep -x nginx 2>/dev/null); do cat /proc/$p/stat 2>/dev/null; done | awk '{ s += $14 + $15 } END { print s + 0 }')
  echo "$u $ni $sy $id $w $q $sq $st $xt $nt" >>/tmp/.st-watch.log
  n=$((n + 1)); sleep 1
done
SMP
( setsid bash $f.sh >/dev/null 2>&1 </dev/null & echo $! >$f.pid )
EOS

IFS= read -r -d '' R_WATCH_STOP <<'EOS'
role=$1; f=/tmp/.st-watch
[ -f $f.pid ] && kill "$(cat $f.pid 2>/dev/null)" 2>/dev/null
cores=$(nproc 2>/dev/null || echo 1); hz=$(getconf CLK_TCK 2>/dev/null || echo 100)
if [ ! -s $f.log ]; then echo "нет данных сэмплера"; rm -f $f.log $f.pid $f.sh; exit 0; fi
awk -v cores="$cores" -v hz="$hz" -v role="$role" '
  { n++; for (i = 1; i <= 10; i++) v[n, i] = $i }
  END {
    if (n < 7) { print "слишком короткий замер CPU"; exit }
    for (k = 2; k <= n; k++) {
      t = 0; for (i = 1; i <= 8; i++) t += v[k, i] - v[k - 1, i]; if (t < 1) t = 1
      T[k] = t; I[k] = (v[k, 4] - v[k - 1, 4]) + (v[k, 5] - v[k - 1, 5])
      US[k] = (v[k, 1] - v[k - 1, 1]) + (v[k, 2] - v[k - 1, 2]); SY[k] = v[k, 3] - v[k - 1, 3]
      SQ[k] = (v[k, 6] - v[k - 1, 6]) + (v[k, 7] - v[k - 1, 7]); ST[k] = v[k, 8] - v[k - 1, 8]
      X[k] = v[k, 9] - v[k - 1, 9]; G[k] = v[k, 10] - v[k - 1, 10]
      if ((T[k] - I[k]) * 100 / T[k] >= 90) hot++
    }
    best = -1; bk = 0
    for (k = 6; k <= n; k++) {
      t = 0; b = 0; for (j = k - 4; j <= k; j++) { t += T[j]; b += T[j] - I[j] }
      pc = b * 100 / t; if (pc > best) { best = pc; bk = k }
    }
    t = 0; us = 0; sy = 0; sq = 0; st = 0; xr = 0; ng = 0
    for (j = bk - 4; j <= bk; j++) { t += T[j]; us += US[j]; sy += SY[j]; sq += SQ[j]; st += ST[j]; xr += X[j]; ng += G[j] }
    printf "%s: пик за 5 с — CPU занят %.0f%% (user %.0f%%, system %.0f%%, softirq %.0f%%, steal %.0f%%)\n", role, best, us * 100 / t, sy * 100 / t, sq * 100 / t, st * 100 / t
    printf "    процессы в пике: xray %.0f%% одного ядра, nginx %.0f%% одного ядра (ядер: %d)\n", xr * 100 / (5 * hz), ng * 100 / (5 * hz), cores
    printf "    секунд с загрузкой CPU ≥90%%: %d из %d\n", hot, n - 1
    printf "#KV cpu_peak=%.0f\n#KV cpu_xray=%.0f\n#KV cpu_nginx=%.0f\n#KV cpu_softirq=%.0f\n#KV cpu_hot=%d\n#KV cpu_secs=%d\n", best, xr * 100 / (5 * hz), ng * 100 / (5 * hz), sq * 100 / t, hot, n - 1
  }' $f.log
rm -f $f.log $f.pid $f.sh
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
  local tag=$1 runner=$2 ip=$3 port=$4 r mbps mb
  r=$(rx "$runner" R_SEG "$ip" "$port" 8 2>&1 | tail -n 1)
  if ! [[ "$r" =~ ^[0-9.]+\ [0-9]+\ [0-9.]+$ ]]; then echo "  не удалось: ${r:-нет ответа}"; return 1; fi
  mbps=${r%% *}; mb=$(pick_mb "$mbps" 1)
  r=$(rx "$runner" R_SEG "$ip" "$port" "$mb" 2>&1 | tail -n 1)
  if [[ "$r" =~ ^[0-9.]+\ [0-9]+\ [0-9.]+$ ]]; then
    res_put "$tag" S "${r%% *}"
    printf '  %s %8s Мбит/с   (%s МБ, %s с)\n' "$(padc "$5" 34)" "${r%% *}" "$(awk -v b="$(echo "$r" | awk '{print $2}')" 'BEGIN { printf "%.0f", b / 1048576 }')" "$(echo "$r" | awk '{print $3}')"
  else echo "  не удалось: ${r:-нет ответа}"; fi
}

# масштабирование по числу потоков: 1/2/4/8 (вперёд) или 1/4 (назад); потолок одного потока и число потоков, после которого рост прекращается
seg_scale() {
  local tag=$1 runner=$2 ip=$3 port=$4 title=$5; shift 5
  local n r v best=0 bestn=1 line="" prev="" first=""
  for n in "$@"; do
    r=$(rx "$runner" R_SEGN "$ip" "$port" 16 "$n" 2>&1 | tail -n 1)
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
  local ip4 ip6 sysdns extdns doh dohstatus tlsout v bytes n r tmpd tcpdns
  echo "— внешний IPv4 и проверка маршрута"
  ip4=$(curl -4 -sS -m 12 https://api.ipify.org 2>/dev/null | tr -d '[:space:]')
  echo "IPv4 выхода: ${ip4:-нет ответа}"
  if [ -n "$expected" ] && [ "$ip4" = "$expected" ]; then echo "Путь IPv4 совпадает с публичным адресом BACKEND ($expected)."; echo "#KV route_backend_match=1"
  elif [ -n "$expected" ]; then echo "Путь IPv4 не совпадает с адресом BACKEND ($expected); маршрут через цепочку не подтверждён."; echo "#KV route_backend_match=0"; fi
  ip6=$(curl -6 -sS -m 8 https://api64.ipify.org 2>/dev/null | tr -d '[:space:]')
  echo "IPv6 выхода: ${ip6:-IPv6-маршрут не обнаружен}"
  if [ -n "$ip6" ] && [ -n "$expected" ] && [ "$ip4" = "$expected" ]; then echo "ВНИМАНИЕ: IPv4 совпал с BACKEND, но IPv6 доступен отдельно; проверьте маршрут IPv6 внутри туннеля."; fi
  echo "— DNS"
  if [ -n "$domain" ] && have dig; then
    sysdns=$(dig +time=2 +tries=1 +short A "$domain" 2>/dev/null | sort -u | tr '\n' ',')
    extdns=$(dig @1.1.1.1 +time=2 +tries=1 +short A "$domain" 2>/dev/null | sort -u | tr '\n' ',')
    echo "DNS системы: ${sysdns:-нет ответа}; DNS 1.1.1.1: ${extdns:-нет ответа}"
    tcpdns=$(dig @1.1.1.1 +tcp +time=3 +tries=1 +short A "$domain" 2>/dev/null | sort -u | tr '\n' ',')
    echo "DNS 1.1.1.1 TCP: ${tcpdns:-нет ответа}"
    if [ -n "$sysdns" ] && [ -n "$extdns" ] && [ "$sysdns" != "$extdns" ]; then echo "DNS-ответы различаются; возможны CDN или политика резолвера, это не доказательство подмены."; fi
  elif [ -n "$domain" ]; then echo "dig отсутствует: подробное сравнение DNS пропущено."; fi
  if [ -n "$domain" ]; then
    doh=$(curl -4 -sS -m 12 -H 'accept: application/dns-json' "https://cloudflare-dns.com/dns-query?name=$domain&type=A" 2>/dev/null)
    dohstatus=$(printf '%s' "$doh" | sed -n 's/.*"Status"[ ]*:[ ]*\\([0-9][0-9]*\\).*/\\1/p')
    echo "DNS-over-HTTPS Cloudflare: ${dohstatus:-нет ответа}"
  fi
  echo "— TLS и протоколы"
  if [ -n "$domain" ] && have openssl; then
    for v in tls1_2 tls1_3; do
      tlsout=$(openssl s_client -connect "$relay:443" -servername "$domain" -"$v" -alpn 'h2,http/1.1' </dev/null 2>&1)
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
    if [ "$bytes" = 16384 ] || [ "$bytes" = 32768 ]; then r=$(curl -4 -sS -o /dev/null -m 25 -w '%{http_code} %{size_download} %{time_total} %{speed_download}' "https://speed.cloudflare.com/__down?bytes=$bytes" 2>&1); echo "download repeat bytes=$bytes: ${r:-нет ответа}"; fi
  done
  for bytes in 8192 16384 32768 65536 262144 1048576; do
    r=$(head -c "$bytes" /dev/zero 2>/dev/null | curl -4 -sS -o /dev/null -m 25 -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{http_code} %{size_upload} %{time_total} %{speed_upload}' https://speed.cloudflare.com/__up 2>&1)
    echo "upload bytes=$bytes: ${r:-нет ответа}"
    if [ "$bytes" = 16384 ] || [ "$bytes" = 32768 ]; then r=$(head -c "$bytes" /dev/zero 2>/dev/null | curl -4 -sS -o /dev/null -m 25 -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{http_code} %{size_upload} %{time_total} %{speed_upload}' https://speed.cloudflare.com/__up 2>&1); echo "upload repeat bytes=$bytes: ${r:-нет ответа}"; fi
  done
  echo "— длительные передачи: $long_mb МБ, три независимых соединения"
  for n in 1 2 3; do r=$(curl -4 -sS -o /dev/null -m 75 -w '%{http_code} %{size_download} %{time_total} %{speed_download}' "https://speed.cloudflare.com/__down?bytes=$((long_mb * 1048576))" 2>&1); echo "long download $n/3: ${r:-нет ответа}"; done
  r=$(head -c 8388608 /dev/zero 2>/dev/null | curl -4 -sS -o /dev/null -m 75 -X POST -H 'Content-Type: application/octet-stream' --data-binary @- -w '%{http_code} sent=%{size_upload} time=%{time_total} speed=%{speed_upload}' https://speed.cloudflare.com/__up 2>&1)
  echo "upload 8 MB: ${r:-нет ответа}"
  echo "— параллельная загрузка ($streams поток(а/ов), по 16 МБ)"
  tmpd=$(mktemp -d "${TMPDIR:-/tmp}/rbdeep.XXXXXX" 2>/dev/null || mktemp -d); n=1; pids=""
  while [ "$n" -le "$streams" ]; do ( curl -4 -sS -o /dev/null -m 45 -w '%{speed_download}\n' "https://speed.cloudflare.com/__down?bytes=16777216" >"$tmpd/$n" 2>/dev/null ) & pids="$pids $!"; n=$((n + 1)); done
  wait $pids
  awk '{s += $1; n++} END { if (n) printf "Суммарная скорость: %.1f Мбит/с по %d потокам\n", s * 8 / 1000000, n; else print "Параллельная загрузка: нет результатов" }' "$tmpd"/* 2>/dev/null
  rm -rf "$tmpd"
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
      else okm "SSH root@$BACKEND_IP:$BACKEND_PORT: доступ только через relay (прямой путь закрыт файрволом)"; fi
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
      emit "  ${B}▸${R} ${lbl}: $(chip info "ОЖИДАЕМО ЗАКРЫТ") прямой SSH на BACKEND закрыт; доступ проверен через RELAY, отказ не является потерей на пути клиента."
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
section "Сквозной клиентский тест: DNS, IPv4/IPv6, TLS, HTTP/2/3, длинные потоки"
note "Проверяется текущий системный маршрут. При активном туннеле это путь клиента через всю цепочку; внешний IPv4 сопоставляется с адресом BACKEND."
note "Размеры 8/16/32/64 КБ и выше проверяются в обоих направлениях на независимых соединениях; затем идут три длительные передачи и параллельная нагрузка."
run "Клиент → интернет: подробная проверка текущего маршрута и поведения передачи" "f_client_deep \"$BACKEND_IP\" \"$RELAY_IP\" \"$DOMAIN\" \"$ADAPT_LONG_MB\" \"$ADAPT_STREAMS\"" "curl / DNS / TLS / HTTP1.1 / HTTP2 / HTTP3 / repeated transfer-size probes / long downloads and upload" "(IPv4|IPv6|DNS|TLS|HTTP|QUIC|ECH|JA3|download|upload|long|Суммарная|repeat|порог|маршрут)"
cp "$RT_OUT" "$TMPD/client.deep.out" 2>/dev/null

# ───────────────────────── 4–6. серверы изнутри ─────────────────────────
if [ $RELAY_OK -eq 1 ] || [ $BACKEND_OK -eq 1 ]; then
  section "Серверы: состояние (ресурсы, ядро, службы, живые соединения)"
  note "Замер CPU идёт 5 секунд: steal показывает, мешают ли соседи по гипервизору."
  [ $RELAY_OK -eq 1 ] && par_start surv_relay "rx rs R_SURVEY relay"
  [ $BACKEND_OK -eq 1 ] && par_start surv_backend "rx bs R_SURVEY backend"
  par_wait "Сбор сведений с серверов"
  [ $RELAY_OK -eq 1 ] && par_show surv_relay "RELAY ($RELAY_IP): ресурсы, сеть, службы" "ssh root@relay (скрипт сбора сведений)" '^(ОС|ядро|аптайм|нагрузка|CPU|память|Mem|Swap|swap|кольцо|qdisc|net\.ipv4\.tcp_congestion|net\.core\.default_qdisc|TCP|Xray|3x-ui|nginx|chain|туннель|мост|сертификат|▲)'
  [ $BACKEND_OK -eq 1 ] && par_show surv_backend "BACKEND ($BACKEND_IP): ресурсы, сеть, службы" "ssh root@backend (скрипт сбора сведений)" '^(ОС|ядро|аптайм|нагрузка|CPU|память|Mem|Swap|swap|кольцо|qdisc|net\.ipv4\.tcp_congestion|net\.core\.default_qdisc|TCP|Xray|chain|туннель|мост|▲)'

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
    run "client ↔ BACKEND через RELAY: весь физический путь цепочки (1 поток)" "speed_path via bs_via '' 0" "ssh -o ProxyCommand=… root@backend" '.'
    [ "$BK_MODE" = direct ] && run "client ↔ BACKEND напрямую, мимо relay (1 поток)" "speed_path direct bs_direct '' 0" "ssh root@backend" '.'
    if [ $AGENT_OK -eq 1 ]; then
      run "RELAY ↔ BACKEND: канал между серверами в обе стороны" "
        seg_test r2b rsA $BACKEND_IP $BACKEND_PORT 'relay → backend (загрузка)'
        seg_test b2r bsA $RELAY_IP $RELAY_PORT 'backend → relay (скачивание)'
        seg_scale r2b rsA $BACKEND_IP $BACKEND_PORT 'relay → backend: потоки' ${SCALE_ARGS_STR}
        seg_scale b2r bsA $RELAY_IP $RELAY_PORT 'backend → relay: потоки' ${SCALE_ARGS_STR}" "ssh -A relay: dd | ssh backend wc -c; ssh -A backend: dd | ssh relay wc -c (1/2/4/8 параллельных потоков)" '.'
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
c=$GRN; fgt "$RETR_PCT" 4 && c=$BRED || { fgt "$RETR_PCT" 1.5 && c=$BYLW; }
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
  if fgt "$RETR_PCT" 4; then fnd 2 client "Повторных TCP-сегментов у клиента ${RETR_PCT}%: пакеты теряются на пути (учтите, что в счётчик попал и наш замер скорости)."
  elif fgt "$RETR_PCT" 1.5; then fnd 1 client "Повторных TCP-сегментов у клиента ${RETR_PCT}%: заметные потери на пути."; fi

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
    if num_ok "$j" && [ "$k" = relay ] && fgt "$j" 15; then fnd 1 c2r "Большой джиттер до relay: ${j} мс (стандартное отклонение RTT). Это даёт рывки скорости и видео."; fi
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
    if [ "$tpid" = backendssh ] && [ "$BK_MODE" = via ]; then
      : # BACKEND намеренно закрыт снаружи; доступ через RELAY уже проверен отдельно.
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
    [ -n "$oom" ] && [ "$oom" -gt 0 ] && fnd 1 $seg "$HN: в журнале ядра $oom записей OOM-killer: процессы убивались из-за нехватки памяти."
    [ -n "$ctf" ] && [ "$ctf" -gt 0 ] && fnd 2 $seg "$HN: переполнение таблицы conntrack ($ctf записей в журнале ядра): новые соединения отбрасываются."
    if [ -n "$ct" ] && [ -n "$ctm" ] && [ "$ctm" -gt 0 ] && awk -v a="$ct" -v b="$ctm" 'BEGIN { exit !(a > b * 0.8) }'; then fnd 2 $seg "$HN: таблица conntrack заполнена на $((ct * 100 / ctm))% ($ct из $ctm)."; fi
    local qd rc rmx; qd=$(kvget "$f" qdisc_dev); rc=$(kvn "$f" ring_cur); rmx=$(kvn "$f" ring_max)
    if [ "$cc" = bbr ] && [ -n "${qd// /}" ]; then
      case " $qd " in *" fq "*) : ;; *) fnd 1 $seg "$HN: BBR включён, но на сетевом интерфейсе работает qdisc «${qd% }», а не fq: pacing BBR может работать не оптимально. Проверьте фактический qdisc и настройки сетевого стека; скрипт не может подтвердить, какая версия установщика применяла настройки." ;; esac
    fi
    if [ -n "$rc" ] && [ -n "$rmx" ] && [ "$rmx" -gt "$rc" ] && [ "$(gv "SV_${h}_nic" 0)" -gt 0 ]; then fnd 1 $seg "$HN: кольцо приёма сетевой карты ${rc} при максимуме ${rmx}, а за тест были ошибки/потери интерфейса: можно проверить возможность увеличения кольца (ethtool -G); само по себе меньшее кольцо не доказывает причину потерь."; fi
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
      if fgt "$rp" 4; then fnd 2 $seg "$HN: за время теста повторно передано ${rp}% TCP-сегментов: потери на пути от этого сервера."
      elif fgt "$rp" 1.5; then fnd 1 $seg "$HN: за время теста повторно передано ${rp}% TCP-сегментов (в счётчик попали и наши замеры скорости)."; fi
    fi
    local nic mem lis; nic=$(gv "SV_${h}_nic" 0); mem=$(gv "SV_${h}_mem" 0); lis=$(gv "SV_${h}_listen" 0)
    [ "${nic:-0}" -gt 0 ] && fnd 1 $seg "$HN: счётчики сетевой карты выросли на $nic (ошибки и потери в драйвере или очереди)."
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
    dn_d=$(kvn "$TMPD/bench.out" dn_down1); dn_u=$(kvn "$TMPD/bench.out" dn_up1); raw_up=$(res_get r2b S)
    if [ -n "$cd1" ] && [ -n "$cu1" ] && awk -v d="$cd1" -v u="$cu1" 'BEGIN { exit !(d > 20 && u < d * 0.4) }'; then
      fnd 1 chain "Загрузка через цепочку (${cu1} Мбит/с) в $(fdiv "$cd1" "$cu1") раза ниже скачивания (${cd1})."
      if [ -n "$dn_u" ]; then
        if awk -v a="$dn_u" -v b="$cu1" 'BEGIN { exit !(a > b * 1.5 && a - b > 10) }'; then fnd 1 chain "Минуя nginx загрузка ${dn_u} Мбит/с, через nginx ${cu1}: узкое место в nginx (буферы или окна HTTP/2 для stream-up, один worker на 1 ядре)."
        else fnd 1 chain "Загрузка ${dn_u} Мбит/с и напрямую в Xray, без nginx: nginx не виноват, ограничение в Xray, туннеле relay ↔ backend или на backend."; fi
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
      if [ "$wp" -ge 90 ]; then fnd 2 $WS "$WN: во время сквозного теста CPU упирается в предел (пик ${wp}%, ≥90% в течение ${wt} с из ${wc}; xray ${wx:-?}% ядра, nginx ${wn:-?}%, softirq ${wq:-?}%): на этом сервере скорость ограничена процессором."
      elif [ "$wp" -ge 70 ]; then fnd 1 $WS "$WN: во время сквозного теста CPU занят до ${wp}% (xray ${wx:-?}% ядра, nginx ${wn:-?}%): запас небольшой."
      else fnd 0 $WS "$WN: CPU во время сквозного теста не упирается в предел (пик ${wp}%)."; fi
    done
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
segline chain "RELAY → BACKEND → ИНТЕРНЕТ (Xray)" "$detail_chain"

seg_name() {
  case "$1" in client) echo "клиент" ;; c2r) echo "клиент→relay" ;; rhost) echo "relay" ;; r2b) echo "relay↔backend" ;; bhost) echo "backend" ;; b2n) echo "backend→интернет" ;; chain) echo "цепочка" ;; *) echo "$1" ;; esac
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
pen() { SC_SPEED=$((SC_SPEED - $1)); }
SC_SPEED=100; SC_STEALTH=100; STEALTH_KNOWN=0
# Штрафуем по одному разу за участок и только по максимальной серьёзности:
# несколько связанных симптомов одного узкого места не должны обрушать оценку повторно.
for seg in client c2r rhost r2b bhost b2n chain; do
  maxsev=0
  for i in "${!F_SEV[@]}"; do
    if [ "${F_SEG[$i]}" = "$seg" ] && [ "${F_SEV[$i]}" -gt "$maxsev" ]; then maxsev=${F_SEV[$i]}; fi
  done
  case "$seg" in client) m=1 ;; *) m=2 ;; esac
  case "$maxsev" in 2) pen $((9 * m)) ;; 1) pen $((3 * m)) ;; esac
done
cd1=$(kvget "$TMPD/bench.out" down1); cd4=$(kvget "$TMPD/bench.out" down4); cu1=$(kvget "$TMPD/bench.out" up1)
cdn=""; [ -n "$cd4" ] && cdn=$cd4; [ -z "$cdn" ] && cdn=$cd1
if num_ok "$cu1"; then if flt "$cu1" 20; then pen 15; elif flt "$cu1" 50; then pen 8; elif flt "$cu1" 100; then pen 3; fi; fi
if num_ok "$cdn"; then if flt "$cdn" 20; then pen 15; elif flt "$cdn" 50; then pen 8; elif flt "$cdn" 100; then pen 3; fi; fi
ch_ratio=""; if num_ok "$cdn" && num_ok "$cu1" && fgt "$cu1" 0.1; then ch_ratio=$(fdiv "$cdn" "$cu1"); if fgt "$ch_ratio" 3; then pen 15; elif fgt "$ch_ratio" 2; then pen 8; elif fgt "$ch_ratio" 1.5; then pen 3; fi; fi
[ "$SC_SPEED" -lt 0 ] && SC_SPEED=0
# скрытность: параметры TLS relay, «заморозка», видимый сайт
if [ -s "$TMPD/tls.out" ]; then
  STEALTH_KNOWN=1
  if [ "$(kvget "$TMPD/tls.out" tls)" != ok ]; then SC_STEALTH=$((SC_STEALTH - 50))
  else
    grep -q 'TLSv1\.3' "$TMPD/tls.out" || SC_STEALTH=$((SC_STEALTH - 25))
    grep -qi 'ALPN.*h2' "$TMPD/tls.out" || SC_STEALTH=$((SC_STEALTH - 10))
    case "$(kvget "$TMPD/tls.out" cert)" in expired) SC_STEALTH=$((SC_STEALTH - 40)) ;; 7d) SC_STEALTH=$((SC_STEALTH - 30)) ;; 20d) SC_STEALTH=$((SC_STEALTH - 10)) ;; esac
  fi
  [ -z "$DOMAIN" ] || [ -n "${RL_TTFB:-}" ] || SC_STEALTH=$((SC_STEALTH - 15))
  fz=$(res_get relay D1); if num_ok "$fz" && flt "$fz" 0.3; then SC_STEALTH=$((SC_STEALTH - 40)); fi
  [ "$SC_STEALTH" -lt 0 ] && SC_STEALTH=0
fi
if [ $STEALTH_KNOWN -eq 1 ]; then SC_ALL=$(( (SC_SPEED * 6 + SC_STEALTH * 4) / 10 )); else SC_ALL=$SC_SPEED; fi
grade() { if [ "$1" -ge 90 ]; then echo A; elif [ "$1" -ge 80 ]; then echo B; elif [ "$1" -ge 70 ]; then echo C; elif [ "$1" -ge 55 ]; then echo D; else echo F; fi; }
scchip() { if [ "$1" -ge 85 ]; then chip ok "$1 / 100 · $(grade "$1")"; elif [ "$1" -ge 65 ]; then chip warn "$1 / 100 · $(grade "$1")"; else chip bad "$1 / 100 · $(grade "$1")"; fi; }

emit ""; emit ""
if [ $IS_TTY -eq 1 ]; then emit "${ACC}══${R} ${PL_N} СВОДКА ${R}${PL_T} оценка канала и главные проблемы ${R}"; else emit "══ СВОДКА: оценка канала и главные проблемы"; fi
emit ""
emit "  ${B}Общая оценка${R}      $(scchip "$SC_ALL")"
emit "  Скорость            $(scchip "$SC_SPEED")   ${D}насколько быстро и ровно работает цепочка${R}"
if [ $STEALTH_KNOWN -eq 1 ]; then emit "  Скрытность          $(scchip "$SC_STEALTH")   ${D}TLS, HTTP/2, сертификат, видимый сайт, отсутствие «заморозки»${R}"
else emit "  Скрытность          $(chip info "нет данных")   ${D}не удалось проверить TLS relay (нужен openssl и домен)${R}"; fi

mrow() { # название | значение | вид (ok warn bad info)
  emit "  $(padc "$1" 46) $(padc "$2" 34) $(chip "$3" "$4")"
}
kind_up() { if ! num_ok "$1"; then echo info; elif flt "$1" "$2"; then echo bad; elif flt "$1" "$3"; then echo warn; else echo ok; fi; }
emit ""; emit "${B}  Метрики состояния канала${R}"
v1=$(pval client\>relay AVG); v2=$(pval client\>relay MDEV); v3=$(pval client\>relay LOSS)
if num_ok "$v1"; then if fgt "$v1" 80; then k=bad; elif fgt "$v1" 40; then k=warn; else k=ok; fi; mrow "Задержка клиент → relay" "${v1} мс, джиттер ${v2} мс" $k "$([ $k = ok ] && echo ОК || echo ВНИМАНИЕ)"; fi
if num_ok "$v3"; then k=$(loss_sev "$v3"); case $k in 0) kk=ok; tt=ОК ;; 1) kk=warn; tt=ВНИМАНИЕ ;; *) kk=bad; tt=ПЛОХО ;; esac; mrow "Потери клиент → relay (ICMP)" "${v3}%" $kk $tt; fi
rd=$(res_get relay D1); ru=$(res_get relay U1); rd4=$(res_get relay D4); ru4=$(res_get relay U4)
if num_ok "$rd" && num_ok "$ru"; then
  mn=$(awk -v a="$rd" -v b="$ru" 'BEGIN { print (a < b) ? a : b }'); k=$(kind_up "$mn" 20 60)
  mrow "Скорость клиент ↔ relay ↓ / ↑ (1 поток)" "$(fmt1 "$rd") / $(fmt1 "$ru") Мбит/с" $k "$([ $k = ok ] && echo ОК || { [ $k = warn ] && echo НИЗКАЯ || echo ОЧЕНЬ\ НИЗКАЯ; })"
  if fgt "$ru" 0.1; then ra=$(fdiv "$rd" "$ru"); if fgt "$ra" 3; then k=bad; elif fgt "$ra" 1.7; then k=warn; else k=ok; fi; mrow "Асимметрия клиент ↔ relay (↓ / ↑)" "${ra}×" $k "$([ $k = ok ] && echo ОК || echo ПЕРЕКОС)"; fi
fi
if [ "$(res_get relay BU)" = 1 ]; then mrow "Профиль загрузки на relay" "всплеск, затем ~$(fmt1 "$(res_get relay PU)") Мбит/с" warn "ШЕЙПЕР"
elif [ -n "$(res_get relay BU)" ]; then mrow "Профиль загрузки на relay" "ровный" ok "ОК"; fi
if num_ok "$sc1" 2>/dev/null && num_ok "$scb"; then mrow "Канал relay → backend (1 поток / потолок)" "$(fmt1 "$sc1") / $(fmt1 "$scb") Мбит/с, ${scn} пот." info "ИНФО"; fi
rr=$(res_get b2r SCBEST); [ -z "$rr" ] && rr=$(res_get b2r S)
sc1=$(res_get r2b SC1); scb=$(res_get r2b SCBEST); scn=$(res_get r2b SCN)
rf=$scb; [ -z "$rf" ] && rf=$(res_get r2b S)
if num_ok "$rf" && num_ok "$rr" && fgt "$rf" 0.1; then ra=$(fdiv "$rr" "$rf"); if fgt "$ra" 4; then k=bad; elif fgt "$ra" 2; then k=warn; else k=ok; fi; mrow "Асимметрия relay ↔ backend (обратно / вперёд)" "${ra}×" $k "$([ $k = ok ] && echo ОК || echo ПЕРЕКОС)"; fi
if num_ok "$cdn" && num_ok "$cu1"; then
  mn=$(awk -v a="$cdn" -v b="$cu1" 'BEGIN { print (a < b) ? a : b }'); k=$(kind_up "$mn" 20 50)
  mrow "Скорость цепочки ↓ / ↑ (через Xray)" "$(fmt1 "$cdn") / $(fmt1 "$cu1") Мбит/с" $k "$([ $k = ok ] && echo ОК || { [ $k = warn ] && echo СРЕДНЯЯ || echo НИЗКАЯ; })"
  if [ -n "$ch_ratio" ]; then if fgt "$ch_ratio" 3; then k=bad; elif fgt "$ch_ratio" 1.7; then k=warn; else k=ok; fi; mrow "Асимметрия цепочки (↓ / ↑)" "${ch_ratio}×" $k "$([ $k = ok ] && echo ОК || echo ПЕРЕКОС)"; fi
fi
lt=$(kvget "$TMPD/bench.out" lat_ttfb)
if num_ok "$lt" && [ "$lt" -gt 0 ]; then if [ "$lt" -gt 500 ]; then k=bad; elif [ "$lt" -gt 250 ]; then k=warn; else k=ok; fi; mrow "Задержка через цепочку (до 1-го байта)" "${lt} мс" $k "$([ $k = ok ] && echo ОК || echo ВЫСОКАЯ)"; fi
for h in relay backend; do
  [ -s "$TMPD/watch.$h" ] || continue
  wp=$(kvn "$TMPD/watch.$h" cpu_peak); [ -n "$wp" ] || continue
  if [ "$wp" -ge 90 ]; then k=bad; tt=УПОР; elif [ "$wp" -ge 70 ]; then k=warn; tt=ВЫСОКАЯ; else k=ok; tt=ОК; fi
  stv=$(gv "SV_${h}_steal" "")
  mrow "CPU $(echo $h | tr a-z A-Z) под нагрузкой (пик 5 с)" "${wp}%$( [ -n "$stv" ] && echo ", steal ${stv}%")" $k $tt
done
for h in relay backend; do
  pv=$(gv "SV_${h}_pct" ""); [ -n "$pv" ] || continue
  k=$(tcp_sev "$pv"); case $k in 0) kk=ok; tt=ОК ;; 1) kk=warn; tt=ВНИМАНИЕ ;; *) kk=bad; tt=ПЛОХО ;; esac
  mrow "Повторы TCP на $(echo $h | tr a-z A-Z) за тест" "${pv}%" $kk $tt
done
if [ -s "$TMPD/tls.out" ] && [ "$(kvget "$TMPD/tls.out" tls)" = ok ]; then
  tv=$(grep -o 'TLSv1\.[23]' "$TMPD/tls.out" | head -n1); av=h2; grep -qi 'ALPN.*h2' "$TMPD/tls.out" || av="нет h2"
  if [ "$tv" = TLSv1.3 ] && [ "$av" = h2 ]; then k=ok; tt=ОК; else k=warn; tt=НЕТИПИЧНО; fi
  mrow "TLS relay" "${tv:-?}, ${av}, сертификат: $(kvget "$TMPD/tls.out" cert)" $k $tt
fi
fz=$(res_get relay D1)
if num_ok "$fz"; then if flt "$fz" 0.3; then mrow "«Заморозка» потока после ~16 КБ" "обнаружена" bad ЕСТЬ; else mrow "«Заморозка» потока после ~16 КБ" "не обнаружена" ok ОК; fi; fi
if grep -q 'версии различаются' "$TMPD/par.surv_relay" 2>/dev/null; then mrow "Версии Xray RELAY / BACKEND" "различаются" warn ВНИМАНИЕ; fi

# ---------- главные проблемы ----------
emit ""; emit "${B}  Главные проблемы${R}"
np=0
for lvl in 2 1; do
  for i in "${!F_SEV[@]}"; do
    [ "${F_SEV[$i]}" = "$lvl" ] || continue
    np=$((np + 1)); [ $np -gt 6 ] && continue
    emit "   $(sevchip "$lvl") ${B}$(seg_name "${F_SEG[$i]}")${R}  ${F_TXT[$i]}"
  done
done
[ $np -gt 6 ] && emit "   ${D}… и ещё $((np - 6)): см. «Все наблюдения» выше и отчёт в файле${R}"
if [ $np -eq 0 ]; then emit "   $(chip ok ОК) серьёзных проблем не найдено"; fi
emit ""
if [ "$SC_ALL" -ge 85 ] && [ $np -eq 0 ]; then emit "  ${BGRN}Вывод:${R} канал быстрый и ровный, признаков вмешательства по параметрам TLS не видно."
elif [ "$SC_ALL" -ge 65 ]; then emit "  ${BYLW}Вывод:${R} канал рабочий, но есть замечания (см. «Главные проблемы»)."
else emit "  ${BRED}Вывод:${R} канал заметно ограничен, начинайте с первой проблемы в списке."; fi
emit ""
finish_report
