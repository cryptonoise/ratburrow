#!/usr/bin/env bash
# RatBurrow: служебные скрипты RELAY и BACKEND (make_scripts: создаются в $TMPD).
# Часть основного скрипта: подключается из ratburrow.sh (source) и отдельно не запускается.
RB_PART_VERSION="4.76"
if [ "${BASH_SOURCE[0]}" = "$0" ]; then echo "Это часть RatBurrow, запускайте ratburrow.sh"; exit 1; fi

# ───────────────────────── скрипты установки (создаются в $TMPD) ─────────────────────────
make_scripts() {
  local D="$TMPD"

  # Генератор Honeypot вынесен в отдельный файл rb-honeypot.sh (репозиторий): скачивается в момент, когда нужен (honeypot_fetch)

  # «Живой» сайт: дополнения nginx и chain-site-refresh с публикацией записей блога (ставятся при установке и при обновлении)
  cat > "$D/site-nginx.py" <<'PYEOF'
#!/usr/bin/env python3
# nginx для «живого» сайта: кэш и сжатие статики, форма, вход в портал, журнал только для страниц сайта.
# Подключается одной строкой include в конфиг сайта; секретные пути и панель не затрагиваются. При ошибке nginx -t возвращается прежнее состояние.
import os, re, shutil, subprocess, sys

CONF = os.environ.get("RB_NGINX_CONF", "/etc/nginx/sites-available/xpn.conf")
SNIP = os.environ.get("RB_NGINX_SNIPPET", "/etc/nginx/snippets/chain-site-extras.conf")
RELOAD = os.environ.get("RB_NGINX_RELOAD", "systemctl reload nginx").split()
TEST = os.environ.get("RB_NGINX_TEST", "nginx -t").split()
LOG = "/var/log/nginx/site-access.log"
INC = "    include %s;\n" % SNIP

SNIPPET = """# Управляется скриптом установки: файл перезаписывается при обновлении.
location ~* \\.(?:css|js|png|jpe?g|webp|gif|svg|ico|woff2?|webmanifest)$ {
    if ($uri ~ "/\\.") { return 404; }
    expires 30d;
    gzip on; gzip_vary on; gzip_min_length 512;
    gzip_types text/css application/javascript image/svg+xml application/manifest+json;
    access_log LOG;
    limit_req zone=chain_site burst=60 nodelay;
    try_files $uri =404;
}
location ~* \\.(?:html?|xml|txt)$ {
    if ($uri ~ "/\\.") { return 404; }
    gzip on; gzip_vary on; gzip_min_length 512;
    gzip_types text/plain application/xml application/rss+xml;
    access_log LOG;
    limit_req zone=chain_site burst=30 nodelay;
    try_files $uri =404;
}
location ~ /$ {
    if ($uri ~ "/\\.") { return 404; }
    gzip on; gzip_vary on; gzip_min_length 512;
    access_log LOG;
    limit_req zone=chain_site burst=30 nodelay;
    try_files $uri/index.html =404;
}
location = /contact/send {
    limit_req zone=chain_site burst=5 nodelay;
    access_log LOG;
    if ($request_method != POST) { return 302 /#contact; }
    error_page 405 =200 /sent.html;
    try_files /sent.html =404;
}
location = /portal/auth {
    limit_req zone=chain_site burst=5 nodelay;
    access_log LOG;
    if ($request_method != POST) { return 302 /portal/; }
    error_page 405 =401 /portal/denied.html;
    try_files /portal/denied.html =404;
}
""".replace("LOG", LOG)


def run(cmd):
    return subprocess.call(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def main():
    try:
        conf = open(CONF, encoding="utf-8").read()
    except OSError:
        sys.exit("конфиг сайта не найден: " + CONF)
    old_snip = open(SNIP, encoding="utf-8").read() if os.path.exists(SNIP) else None
    os.makedirs(os.path.dirname(SNIP), exist_ok=True)
    os.makedirs(os.path.dirname(LOG), exist_ok=True)
    open(SNIP, "w", encoding="utf-8").write(SNIPPET)
    new = conf
    if SNIP not in conf:
        m = re.search(r"^[ \t]*location ~ /\\\.\(\?!well-known\)", conf, re.M)
        if m is None:
            ms = list(re.finditer(r"^[ \t]*location / \{", conf, re.M))
            m = ms[-1] if ms else None
        if m is None:
            sys.exit("не найдено место для include в конфиге сайта")
        new = conf[:m.start()] + INC + conf[m.start():]
    if new != conf:
        shutil.copyfile(CONF, CONF + ".bak-site")
        open(CONF, "w", encoding="utf-8").write(new)
    if run(TEST) != 0:
        open(CONF, "w", encoding="utf-8").write(conf)
        if old_snip is None:
            os.remove(SNIP)
        else:
            open(SNIP, "w", encoding="utf-8").write(old_snip)
        sys.exit("nginx -t не прошёл, прежняя конфигурация возвращена")
    if run(RELOAD) != 0:
        sys.exit("не удалось перезагрузить nginx")
    print("nginx: дополнения сайта применены")


main()
PYEOF
  cat > "$D/site-refresh.py" <<'PYEOF'
#!/usr/bin/env python3
# Обновляет содержимое «живых» эндпоинтов сайта; набор путей выбран при установке (/etc/chain-site.endpoints), запускается таймером
import datetime, json, os, random, re, sys
try:
    domain = open("/etc/chain-site.domain").read().strip()
    eps = json.load(open("/etc/chain-site.endpoints"))
except (OSError, ValueError):
    sys.exit(0)
root = "/var/www/honeypot/" + domain
if not os.path.isdir(root):
    sys.exit(0)
import subprocess
engine = root + "/.site/site.py"
if len(sys.argv) > 1 and sys.argv[1] == "warm":   # обращения к собственному сайту (по таймеру, нерегулярно)
    if os.path.isfile(engine):
        subprocess.call(["python3", engine, "warm", root], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=600)
    sys.exit(0)
name = domain.split(".")[0].capitalize()
try:
    t = re.search(r"<title>(.*?)</title>", open(root + "/index.html", encoding="utf-8").read(), re.S | re.I)
    if t:
        name = re.split(r"\s+[—|–-]\s+", t.group(1).strip())[0] or name
except OSError:
    pass
now = datetime.datetime.now(datetime.timezone.utc)
day = random.Random(now.strftime("%Y%m%d") + domain)
minute = random.Random(now.strftime("%Y%m%d%H") + str(now.minute // 5) + domain)
comps = [("Web application", 99.98), ("API", 99.96), ("Authentication", 99.99), ("Background jobs", 99.94)]
rows = [(c, u, minute.randint(38, 140)) for c, u in comps]
bars = "".join('<i class="%s"></i>' % ("w" if day.random() < 0.03 else "g") for _ in range(90))
html = """<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>%(n)s — System status</title><style>body{font:16px/1.5 system-ui,sans-serif;margin:0;background:#f6f7f9;color:#1b1f24}
main{max-width:720px;margin:40px auto;padding:0 20px}h1{font-size:24px;margin:0 0 4px}.ok{color:#1a7f37;font-weight:600}
.card{background:#fff;border:1px solid #e3e6ea;border-radius:10px;padding:6px 18px;margin:18px 0}
.r{display:flex;justify-content:space-between;padding:12px 0;border-bottom:1px solid #eef0f2}.r:last-child{border:0}.s{color:#6a737d;font-size:14px}
.b{display:flex;gap:2px;height:30px;margin-top:10px}.b i{flex:1;border-radius:2px}.g{background:#2da44e}.w{background:#d4a72c}
small{color:#6a737d}</style></head><body><main><h1>%(n)s Status</h1><div class="ok">All systems operational</div>
<div class="card">%(rows)s</div><div class="card"><div class="r"><span>Uptime — last 90 days</span><span class="s">99.97%%</span></div>
<div class="b">%(bars)s</div><p><small>Updated %(t)s UTC</small></p></div></main></body></html>
""" % {"n": name, "t": now.strftime("%Y-%m-%d %H:%M"), "bars": bars,
       "rows": "".join('<div class="r"><span>%s</span><span class="s">%.2f%% · %d ms</span></div>' % (c, u, ms) for c, u, ms in rows)}
site = random.Random(domain)   # значения, стабильные для этого сайта
svc = domain.split(".")[0]
ver = "%d.%d.%d" % (site.randint(1, 4), site.randint(0, 19), site.randint(0, 9))
build = "%07x" % site.getrandbits(28)
start = datetime.datetime(2025, 1, 1, tzinfo=datetime.timezone.utc) + datetime.timedelta(days=site.randint(0, 400))
up = int((now - start).total_seconds())
ts = now.strftime("%Y-%m-%dT%H:%M:%SZ")
expires = (now + datetime.timedelta(days=365)).strftime("%Y-%m-%dT00:00:00.000Z")
bodies = {
    # Health
    "health_json": json.dumps({
        "status": "ok",
        "service": svc,
        "version": ver,
        "uptime_seconds": up,
        "timestamp": ts
    }),

    # Status
    "status_json": json.dumps({
        "status": "operational",
        "components": [
            {"name": c, "status": "operational", "latency_ms": ms}
            for c, u, ms in rows
        ],
        "updated_at": ts
    }),

    # Ping
    "ping_json": json.dumps({
        "pong": True,
        "time": int(now.timestamp())
    }),

    # Version
    "version_json": json.dumps({
        "name": svc,
        "version": ver,
        "build": build
    }),

    # Ready
    "ready_json": json.dumps({
        "ready": True
    }),

    # Info
    "info_json": json.dumps({
        "service": svc,
        "version": ver,
        "build": build,
        "status": "operational",
        "components": len(rows),
        "updated_at": ts
    }),

    # Uptime
    "uptime_json": json.dumps({
        "service": svc,
        "uptime_seconds": up,
        "started_at": start.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "updated_at": ts
    }),

    # Prometheus metrics
    "metrics_text": "\n".join(
        [
            "# HELP process_uptime_seconds Process uptime in seconds",
            "# TYPE process_uptime_seconds gauge",
            "process_uptime_seconds %d" % up,
            "# HELP service_component_latency_ms Component response latency",
            "# TYPE service_component_latency_ms gauge",
        ] + [
            'service_component_latency_ms{component="%s"} %d' %
            (c.lower().replace(" ", "_"), ms)
            for c, u, ms in rows
        ]
    ) + "\n",

    # Text responses
    "text_ok": "OK\n",
    "text_pong": "pong\n",

    # Standard files
    "robots": "User-agent: *\nDisallow: /api/\nDisallow: /admin/\n",

    "security": (
        "Contact: mailto:security@%s\n"
        "Expires: %s\n"
        "Preferred-Languages: en\n"
    ) % (domain, expires),

    # HTML status page
    "status_html": html,
}
os.makedirs(root + "/.ep", exist_ok=True)
for e in eps:
    body = bodies.get(e.get("kind"))
    if body is None or not re.fullmatch(r"[0-9a-f]{12}", str(e.get("id", ""))):
        continue
    fn = root + "/.ep/" + e["id"]
    open(fn + ".tmp", "w", encoding="utf-8").write(body)
    os.replace(fn + ".tmp", fn)

# записи блога, список, лента, карта сайта, год в подвале: движок лежит в каталоге сайта и сам решает, есть ли что публиковать
if os.path.isfile(engine):
    subprocess.call(["python3", engine, "publish", root], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300)

PYEOF

  # RELAY: пакеты (обновление системы делает пункт «Подготовить сервер»)
  cat > "$D/relay-pkgs.sh" <<'EOF'
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1 APT_LISTCHANGES_FRONTEND=none
APT=(apt-get -o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
timeout --foreground 1800 "${APT[@]}" update -qq
timeout --foreground 1800 "${APT[@]}" install -y curl unzip nginx certbot ufw sqlite3 python3 openssl dnsutils ca-certificates gzip iproute2 cron socat tzdata tar
EOF

  # 3x-ui: три отдельных шага, чтобы у каждого был свой счётчик времени
  cat > "$D/xui-fetch.sh" <<'__CHAIN_EOF__'
set -e
# установщик 3x-ui нужной версии: до 4 попыток, каждая не дольше 60 с
for i in 1 2 3 4; do
  if curl -4 -fsSL --connect-timeout 10 --max-time 60 "https://raw.githubusercontent.com/mhsanaei/3x-ui/${1:?не передана версия 3x-ui}/install.sh" -o /tmp/3xui-install.sh && [ -s /tmp/3xui-install.sh ]; then
    exit 0
  fi
  echo "попытка $i не удалась, повтор" >&2
  sleep 2
done
echo "установщик 3x-ui не скачан за 4 попытки" >&2
exit 1
__CHAIN_EOF__
  cat > "$D/xui-install.sh" <<'__CHAIN_EOF__'
set -e
export XUI_NONINTERACTIVE=1 XUI_DB_TYPE=sqlite XUI_SSL_MODE=none XUI_PANEL_PORT="$1" XUI_ENABLE_FAIL2BAN=false
# Установщик 3x-ui сам скачивает архив и x-ui.sh долго и без общего лимита времени; архив уже скачан и проверен предыдущими шагами,
# поэтому в копии установщика (версия закреплена) эти загрузки заменяются копированием из /tmp/xui-cache.
# Если фрагменты не найдены (другая версия), установщик работает как есть и скачивает всё сам.
if [ -s /tmp/xui-cache/x-ui.tar.gz ] && [ -s /tmp/xui-cache/x-ui.sh ]; then
  python3 - <<'PY' || echo "патч установщика не применён: он скачает архив сам (возможны задержки)" >&2
import sys
p = "/tmp/3xui-install.sh"
s = open(p, encoding="utf-8").read()
subs = [
    ("curl -fLR --retry 5 --retry-delay 3 --connect-timeout 15 --speed-limit 1 --speed-time 300 -o ${xui_folder}-linux-$(arch).tar.gz ${url}",
     "cp -f /tmp/xui-cache/x-ui.tar.gz ${xui_folder}-linux-$(arch).tar.gz", 1),
    ('verify_release_checksum "${url}" "${xui_folder}-linux-$(arch).tar.gz"', "true", 1),
    ('require_repo_files "${script_ref}" "${required_files[@]}"', "true", 1),
    ('curl -fLRo "${xui_script_temp}" "https://raw.githubusercontent.com/MHSanaei/3x-ui/${script_ref}/x-ui.sh"',
     'cp -f /tmp/xui-cache/x-ui.sh "${xui_script_temp}"', 1),
    ("apt-get update && apt-get install -y -q cron curl tar tzdata socat ca-certificates openssl",
     "dpkg -s cron curl tar tzdata socat ca-certificates openssl >/dev/null 2>&1 || { apt-get update && apt-get install -y -q cron curl tar tzdata socat ca-certificates openssl; }", 2),
]
for old, new, n in subs:
    if s.count(old) != n:
        print("не найден фрагмент установщика: " + old[:70], file=sys.stderr)
        sys.exit(3)
for old, new, n in subs:
    s = s.replace(old, new)
open(p, "w", encoding="utf-8").write(s)
print("установщик подготовлен: загрузки заменены копированием из кэша")
PY
fi
bash /tmp/3xui-install.sh "${2:-}" </dev/null
__CHAIN_EOF__
  cat > "$D/xui-download.sh" <<'__CHAIN_EOF__'
set -e
# Архив панели, контрольная сумма и x-ui.sh скачиваются здесь, а не в установщике 3x-ui: у него загрузка без общего лимита времени
# (оборвётся, только если 300 секунд подряд не идёт ни байта, и так до 5 раз) — отсюда прежние «10+ минут».
# Здесь зависшая загрузка обрывается через 30 с (скорость ниже 20 КБ/с), общий лимит попытки 25 минут, попыток до 3. Архив большой (около 80 МБ).
V="${1:?не передана версия 3x-ui}"
case "$(uname -m)" in
  x86_64 | amd64) A=amd64 ;;
  aarch64 | arm64) A=arm64 ;;
  *) echo "архитектура $(uname -m): предзагрузка не поддерживается" >&2; exit 3 ;;
esac
D=/tmp/xui-cache
rm -rf "$D"; mkdir -p "$D"
B="https://github.com/MHSanaei/3x-ui/releases/download/$V/x-ui-linux-$A.tar.gz"
dl() { curl -4 -fsSL --connect-timeout 10 --max-time "$3" --speed-limit 20480 --speed-time 30 -o "$2" "$1"; }
ok=0
for i in 1 2 3; do
  echo "попытка $i: $B" >&2
  rm -f "$D/x-ui.tar.gz"
  if dl "$B" "$D/x-ui.tar.gz" 1500 && [ -s "$D/x-ui.tar.gz" ]; then ok=1; break; fi
  echo "попытка $i не удалась (обрыв или скорость ниже 20 КБ/с), повтор" >&2
  sleep 2
done
[ "$ok" = 1 ] || { echo "архив 3x-ui не скачан за 3 попытки" >&2; exit 1; }
ok=0
for i in 1 2 3; do dl "$B.sha256" "$D/x-ui.tar.gz.sha256" 30 && [ -s "$D/x-ui.tar.gz.sha256" ] && ok=1 && break; sleep 2; done
[ "$ok" = 1 ] || { echo "контрольная сумма архива не скачана" >&2; exit 1; }
ok=0
for i in 1 2 3; do dl "https://raw.githubusercontent.com/MHSanaei/3x-ui/$V/x-ui.sh" "$D/x-ui.sh" 30 && [ -s "$D/x-ui.sh" ] && ok=1 && break; sleep 2; done
[ "$ok" = 1 ] || { echo "x-ui.sh не скачан" >&2; exit 1; }
echo "скачано: $(du -h "$D/x-ui.tar.gz" | cut -f1)"
__CHAIN_EOF__
  cat > "$D/xui-verify.sh" <<'__CHAIN_EOF__'
set -e
D=/tmp/xui-cache
want=$(awk 'NR==1{print $1}' "$D/x-ui.tar.gz.sha256")
have=$(sha256sum "$D/x-ui.tar.gz" | awk '{print $1}')
if [[ ! "$want" =~ ^[0-9a-f]{64}$ ]] || [ "$want" != "$have" ]; then
  echo "контрольная сумма не совпала: ожидалось ${want:-<нет>}, получено $have" >&2
  rm -rf "$D"
  exit 1
fi
tar tzf "$D/x-ui.tar.gz" >/dev/null
head -c 100 "$D/x-ui.sh" | grep -q '^#!'
echo "SHA-256 совпала, архив читается: $have"
__CHAIN_EOF__
  cat > "$D/xui-check.sh" <<'EOF'
set -e
/usr/local/x-ui/x-ui setting -listenIP 127.0.0.1 || true
systemctl restart x-ui
sleep 3
systemctl is-active --quiet x-ui
ss -tlnH | grep -q "127.0.0.1:$1"
EOF

  cat > "$D/nginx-temp.sh" <<'EOF'
set -e
DOMAIN="$1"
mkdir -p /var/www/certbot
# стандартная страница «Welcome to nginx» выдаёт сервер при обращении по IP и ломает маскировку — убираем
rm -f /etc/nginx/sites-enabled/default
V6=""
if [ -e /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null || echo 1)" = 0 ]; then V6=1; fi
L6_80=""
[ -n "$V6" ] && L6_80="listen [::]:80;"
cat > /etc/nginx/sites-available/xpn.conf <<EOT
server {
    listen 80;
    $L6_80
    server_name $DOMAIN;

    server_tokens off;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/certbot;
    }

    # Временный HTTP-конфиг уже публикует Honeypot на корне домена.
    root /var/www/honeypot/$DOMAIN;
    index index.html;
    location ~ /\.(?!well-known) { return 404; }
    location / { try_files \$uri \$uri/ =404; }
}
EOT
ln -sf /etc/nginx/sites-available/xpn.conf /etc/nginx/sites-enabled/xpn.conf
nginx -t
systemctl enable --now nginx
systemctl reload nginx
EOF

  # RELAY: nginx не должен копить освобождённую память в heap glibc (на длинных потоках heap раздувался до 1+ ГБ при ~300 МБ живых данных:
  # динамический порог mmap в glibc растёт, крупные буферы уходят в brk-heap и фрагментируют его). Явные MALLOC_* отключают динамику:
  # крупные выделения идут через mmap и сразу возвращаются системе; перезапуск nginx нужен, чтобы переменные попали в процесс.
  cat > "$D/nginx-malloc.sh" <<'EOF'
set -e
DD=/etc/systemd/system/nginx.service.d
mkdir -p "$DD"
cat > "$DD/chain-malloc.conf" <<'EOT'
[Service]
Environment=MALLOC_MMAP_THRESHOLD_=131072
Environment=MALLOC_TRIM_THRESHOLD_=131072
Environment=MALLOC_ARENA_MAX=1
OOMScoreAdjust=-500
Restart=always
RestartSec=2
EOT
systemctl daemon-reload
F=/etc/nginx/conf.d/chain-limit.conf
if [ -f "$F" ]; then
  # параметры пропускной способности XHTTP (stream-up): те же, что nginx-final.py пишет при установке; прежние строки заменяются
  sed -i '/^# Пропускная способность XHTTP/d; /^# окно приёма/d; /^# размер кадров ответа HTTP\/2/d; /^# буфер чтения ответа Xray/d; /^http2_body_preread_size /d; /^http2_chunk_size /d; /^grpc_buffer_size /d' "$F"
  cat >> "$F" <<'EOT2'
# Пропускная способность XHTTP (stream-up) через HTTP/2.
# окно приёма на поток (по умолчанию 64k): скорость одного потока вверх ≈ окно / RTT: при 60 мс 64k даёт около 1 МБ/с, 1m около 16 МБ/с, 2m около 32 МБ/с (4m расходовали память nginx: фрагментация heap; с MALLOC_* в юните 2m безопасно)
http2_body_preread_size 2m;
# размер кадров ответа HTTP/2 (по умолчанию 8k): клиенты принимают кадры до 16k, меньше кадров — меньше нагрузка на процессор при скачивании
http2_chunk_size 16k;
# буфер чтения ответа Xray (по умолчанию 4–8k): крупнее — меньше системных вызовов при высокой скорости
grpc_buffer_size 64k;
EOT2
  # оборванные клиентами соединения закрываются сразу, без ожидания FIN: буферы освобождаются быстрее
  grep -q '^reset_timedout_connection' "$F" || echo 'reset_timedout_connection on;' >> "$F"
  # TLS 1.3: AES-128-GCM первым. Его выбирают большинство сайтов для Chrome (одинаковый ответ сервера, как у обычных сайтов),
  # и он дешевле по процессору, чем AES-256, что важно на одном ядре. Директива есть с nginx 1.19.4.
  sed -i '/^ssl_conf_command Ciphersuites /d' "$F"
  ngv=$(nginx -v 2>&1 | sed -n 's#.*nginx/\([0-9.]*\).*#\1#p')
  if [ -n "$ngv" ] && [ "$(printf '%s\n' 1.19.4 "$ngv" | sort -V | head -n1)" = 1.19.4 ]; then
    echo 'ssl_conf_command Ciphersuites TLS_AES_128_GCM_SHA256:TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256;' >> "$F"
    nginx -t >/dev/null 2>&1 || sed -i '/^ssl_conf_command Ciphersuites /d' "$F"
  fi
fi
nginx -t
systemctl restart nginx
sleep 2
systemctl is-active --quiet nginx
# Проверка по /proc/PID/environ здесь невозможна: nginx затирает свою область environ заголовком процесса («nginx: worker process»),
# поэтому MALLOC_* там не видны, даже когда применены. Проверяем то, что задаёт systemd: переменные в окружении службы и отсутствие
# непрочитанных изменений юнита (daemon-reload выполнен, nginx перезапущен после него).
envs=$(systemctl show -p Environment --value nginx)
for v in MALLOC_MMAP_THRESHOLD_=131072 MALLOC_TRIM_THRESHOLD_=131072 MALLOC_ARENA_MAX=1; do
  printf '%s' "$envs" | grep -q -- "$v" || { echo "в окружении службы nginx нет $v" >&2; exit 1; }
done
[ "$(systemctl show -p NeedDaemonReload --value nginx)" = no ] || { echo "юнит nginx изменён после загрузки: нужен daemon-reload" >&2; exit 1; }
m=$(systemctl show -p MainPID --value nginx)
rss=$(ps -o rss= --ppid "$m" 2>/dev/null | awk '{ s += $1 } END { print s + 0 }')
echo "nginx перезапущен, MALLOC_* заданы в окружении службы (в /proc/PID/environ nginx их не показывает); RSS workers: ${rss} kB"
EOF

  # RELAY и BACKEND: ограничения памяти для VPS с 1 ГБ ОЗУ. Скрипт ставит инструмент /usr/local/sbin/chain-memory (apply | activate | remove | status)
  # и вызывает его с переданными аргументами. Инструмент: сжатый своп в ОЗУ (zram) или файл подкачки, потолок TCP-памяти и размеров сокетных буферов,
  # защита x-ui, Xray и моста от OOM (OOMScoreAdjust, автоперезапуск).
  cat > "$D/mem-tune.sh" <<'EOF'
set -u
install -d /usr/local/sbin
cat > /usr/local/sbin/chain-memory <<'EOT'
#!/bin/bash
# chain-memory: ограничения памяти для VPS с малым ОЗУ (RELAY и BACKEND)
#   apply     записать настройки: sysctl, zram/своп, защита служб от OOM (службы не перезапускаются)
#   activate  вернуть страницы из дискового свопа в ОЗУ, если памяти заведомо хватает
#   diag      собрать данные о памяти (для разбора, кто её занимает)
#   remove    убрать всё, что поставил apply
#   status    показать текущее состояние
exec </dev/null
set -u
CONF=/etc/sysctl.d/99-zz-chain-memory.conf
SWAPFILE=/swapfile-chain
UNITS="x-ui chain-bridge"
MEM_MB=$(awk '/^MemTotal:/ { printf "%d", $2 / 1024 }' /proc/meminfo)

unit_exists() { systemctl cat "$1.service" >/dev/null 2>&1; }
zram_active() { swapon --show=NAME --noheadings 2>/dev/null | grep -q '^/dev/zram'; }

make_swapfile() {  # запас на диске с приоритетом ниже zram: 4 ГБ при ≥ 7 ГБ свободного места, 2 ГБ при ≥ 5 ГБ
  local avail gb
  if [ -e "$SWAPFILE" ]; then
    swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$SWAPFILE" || swapon -p 10 "$SWAPFILE" 2>/dev/null || true
    echo "своп-файл: $SWAPFILE уже есть"; return 0
  fi
  avail=$(df -Pm / | awk 'NR == 2 { print $4 }')
  if   [ "${avail:-0}" -ge 7168 ]; then gb=4
  elif [ "${avail:-0}" -ge 5120 ]; then gb=2
  else echo "своп-файл: не создан (свободно ${avail:-0} МБ)"; return 0; fi
  fallocate -l "${gb}G" "$SWAPFILE" 2>/dev/null && chmod 600 "$SWAPFILE" && mkswap "$SWAPFILE" >/dev/null 2>&1 && swapon -p 10 "$SWAPFILE" 2>/dev/null \
    || { swapoff "$SWAPFILE" 2>/dev/null; rm -f "$SWAPFILE"
         dd if=/dev/zero of="$SWAPFILE" bs=1M count=$(( gb * 1024 )) status=none 2>/dev/null && chmod 600 "$SWAPFILE" && mkswap "$SWAPFILE" >/dev/null 2>&1 && swapon -p 10 "$SWAPFILE" 2>/dev/null; } \
    || { swapoff "$SWAPFILE" 2>/dev/null; rm -f "$SWAPFILE"; echo "своп-файл: создать не удалось (контейнер без поддержки подкачки?)"; return 0; }
  grep -q "^$SWAPFILE " /etc/fstab || echo "$SWAPFILE none swap sw,pri=10 0 0" >> /etc/fstab
  echo "своп-файл: $SWAPFILE ${gb} ГБ"
}

# на ОЗУ до 1,5 ГБ zram не используется: трафик (видео, TLS) почти не сжимается (замер: 276 МБ данных заняли 236 МБ ОЗУ), zram забивает ОЗУ
# несжимаемыми страницами и своп «заполняется» (панель: память 93%, подкачка 91%). Своп только на диске (NVMe), swappiness низкий.
drop_zram() {
  local disk_mb d data_mb avail_mb
  systemctl disable chain-zram.service >/dev/null 2>&1 || true
  zram_active || return 0
  disk_mb=$(swapon --show=NAME,SIZE --noheadings --bytes 2>/dev/null | awk '$1 !~ /^\/dev\/zram/ { s += $2 } END { printf "%d", s / 1048576 }')
  if [ "${disk_mb:-0}" -lt 1024 ]; then echo "своп: zram оставлен (дискового свопа меньше 1 ГБ)"; return 0; fi
  data_mb=$(zramctl --noheadings --bytes --output DATA 2>/dev/null | awk '{ s += $1 } END { printf "%d", s / 1048576 }')
  avail_mb=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo)
  if [ "$avail_mb" -gt $(( ${data_mb:-0} / 3 + 80 )) ]; then
    for d in $(swapon --show=NAME --noheadings 2>/dev/null | grep '^/dev/zram'); do
      timeout 300 swapoff "$d" 2>/dev/null && zramctl --reset "$d" 2>/dev/null
    done
  fi
  if zram_active; then
    echo "своп: zram отключён для следующей загрузки; сейчас в нём ${data_mb:-?} МБ данных и памяти для выгрузки не хватает — перезагрузите сервер (reboot), и ОЗУ освободится"
  else
    echo "своп: zram отключён, ОЗУ освобождена"
  fi
}

# лишние службы на малой ОЗУ: multipathd (≈ 25 МБ) нужен только для SAN/multipath-дисков
trim_services() {
  [ "$MEM_MB" -le 1536 ] || return 0
  if systemctl is-active --quiet multipathd.service 2>/dev/null && [ -z "$(multipath -ll 2>/dev/null)" ]; then
    systemctl disable --now multipathd.service multipathd.socket >/dev/null 2>&1 || true
    : > /var/lib/chain-memory.multipathd
    echo "multipathd: отключён (multipath-устройств нет), освобождено ~25 МБ"
  fi
}

# своп: на ОЗУ до 1,5 ГБ — только файл на диске; больше — zram (сжатая подкачка в ОЗУ); если ядро без zram и подкачки нет совсем — файл 1 ГБ
setup_swap() {
  local total avail
  if [ "$MEM_MB" -le 1536 ]; then
    make_swapfile
    drop_zram
    return 0
  fi
  if ! zram_active && modprobe zram 2>/dev/null && command -v zramctl >/dev/null 2>&1; then
    cat > /usr/local/sbin/chain-zram <<'EOZ'
#!/bin/bash
# zram-своп: размер — половина ОЗУ (не более 2 ГБ); данные сжимаются, реально занимают в 2–3 раза меньше
case "${1:-start}" in
  start)
    modprobe zram || exit 1
    mb=$(awk '/^MemTotal:/ { m = int($2 / 2048); if (m > 2048) m = 2048; print m }' /proc/meminfo)
    dev=""
    for alg in zstd lz4 lzo-rle ""; do
      if [ -n "$alg" ]; then dev=$(zramctl --find --size "${mb}M" --algorithm "$alg" 2>/dev/null) || dev=""
      else dev=$(zramctl --find --size "${mb}M" 2>/dev/null) || dev=""; fi
      [ -n "$dev" ] && break
    done
    [ -n "$dev" ] || exit 1
    mkswap "$dev" >/dev/null && swapon -p 100 "$dev"
    ;;
  stop)
    for d in $(swapon --show=NAME --noheadings 2>/dev/null | grep '^/dev/zram'); do swapoff "$d" && zramctl --reset "$d"; done
    ;;
esac
EOZ
    chmod 755 /usr/local/sbin/chain-zram
    cat > /etc/systemd/system/chain-zram.service <<'EOZ'
[Unit]
Description=zram swap (chain-memory)

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/chain-zram start
ExecStop=/usr/local/sbin/chain-zram stop

[Install]
WantedBy=multi-user.target
EOZ
    systemctl daemon-reload
    systemctl enable chain-zram.service >/dev/null 2>&1 || true
    systemctl restart chain-zram.service >/dev/null 2>&1 || true
  fi
  if zram_active; then echo "своп: zram включён"; return 0; fi
  total=$(awk '/^SwapTotal:/ { print int($2 / 1024) }' /proc/meminfo)
  if [ "${total:-0}" -ge 256 ]; then echo "своп: уже есть (${total} МБ), zram недоступен"; return 0; fi
  avail=$(df -Pm / | awk 'NR == 2 { print $4 }')
  if [ "${avail:-0}" -ge 4096 ] && [ ! -e "$SWAPFILE" ]; then
    { fallocate -l 1G "$SWAPFILE" 2>/dev/null || dd if=/dev/zero of="$SWAPFILE" bs=1M count=1024 status=none; } \
      && chmod 600 "$SWAPFILE" && mkswap "$SWAPFILE" >/dev/null && swapon -p 10 "$SWAPFILE" \
      && { grep -q "^$SWAPFILE " /etc/fstab || echo "$SWAPFILE none swap sw,pri=10 0 0" >> /etc/fstab; echo "своп: файл $SWAPFILE 1 ГБ"; } \
      || { swapoff "$SWAPFILE" 2>/dev/null; rm -f "$SWAPFILE"; echo "своп: создать не удалось (контейнер без поддержки подкачки?)"; }
  else
    echo "своп: не создан (мало места на диске или файл уже есть)"
  fi
}

# sysctl: потолок памяти TCP и размеры буферов по объёму ОЗУ. Файл 99-zz грузится после 99-relay-network-tuning.conf и переопределяет его
write_sysctl() {
  local buf pages sw=30
  if   [ "$MEM_MB" -le 1536 ]; then buf=8388608     # 8 МБ: при 60 мс RTT хватает на ~1 Гбит/с на соединение
  elif [ "$MEM_MB" -le 3072 ]; then buf=16777216
  else buf=33554432; fi
  pages=$(( MEM_MB * 256 ))
  [ "$MEM_MB" -gt 1536 ] && zram_active && sw=100
  {
    echo "# chain-memory: ограничения памяти (ОЗУ ${MEM_MB} МБ)"
    echo "net.core.rmem_max=$buf"
    echo "net.core.wmem_max=$buf"
    echo "net.ipv4.tcp_rmem=4096 131072 $buf"
    echo "net.ipv4.tcp_wmem=4096 65536 $buf"
    [ "$MEM_MB" -le 3072 ] && echo "net.ipv4.tcp_mem=$(( pages * 10 / 100 )) $(( pages * 15 / 100 )) $(( pages * 22 / 100 ))"
    echo "# неотправленный хвост в сокете: 512 КБ (было 128 КБ) — при 200 Мбит/с это ~20 мс запаса, очередь отправки не пустеет при задержках планировщика на 1 ядре"
    echo "net.ipv4.tcp_notsent_lowat=524288"
    echo "vm.swappiness=$sw"
    [ "$MEM_MB" -gt 1536 ] && zram_active && echo "vm.page-cluster=0"
    [ "$MEM_MB" -le 3072 ] && echo "vm.min_free_kbytes=32768"
  } > "$CONF"
  sysctl -q -p "$CONF" >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
}

# защита служб: x-ui, Xray и мост не должны останавливаться из-за памяти. Жёстких лимитов (MemoryMax, MemoryHigh, GOMEMLIMIT) нет:
# они сами убивали или тормозили Xray. OOMScoreAdjust=-500 — ядро при нехватке памяти трогает их в последнюю очередь, Restart=always — служба поднимется сама
write_limits() {
  local u d
  for u in $UNITS; do
    unit_exists "$u" || continue
    d=/etc/systemd/system/$u.service.d
    mkdir -p "$d"
    cat > "$d/chain-memory.conf" <<EOD
[Service]
OOMScoreAdjust=-500
Restart=always
RestartSec=3
EOD
    echo "защита: $u (OOMScoreAdjust -500, автоперезапуск)"
  done
  systemctl daemon-reload
  return 0
}

# страницы из дискового свопа возвращаются в ОЗУ, только если памяти заведомо хватает (иначе swapoff сам вызвал бы нехватку памяти)
reclaim_swap() {
  local dev used_mb avail_mb
  while read -r dev used_mb; do
    [ -n "$dev" ] || continue
    case "$dev" in /dev/zram*) continue ;; esac
    [ "${used_mb:-0}" -ge 64 ] || continue
    avail_mb=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo)
    if [ "$avail_mb" -gt $(( used_mb * 3 / 2 + 150 )) ]; then
      if timeout 300 swapoff "$dev" 2>/dev/null; then
        swapon -a 2>/dev/null || true
        swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$dev" || swapon "$dev" 2>/dev/null || true
        echo "своп: $dev очищен (было занято ${used_mb} МБ)"
      fi
    else
      echo "своп: $dev занят ${used_mb} МБ, свободной памяти мало — очистка пропущена"
    fi
  done < <(swapon --show=NAME,USED --bytes --noheadings 2>/dev/null | awk '{ printf "%s %d\n", $1, $2 / 1048576 }')
}

do_activate() {
  reclaim_swap
}

do_remove() {
  local u
  for u in $UNITS; do
    rm -f "/etc/systemd/system/$u.service.d/chain-memory.conf"
    rmdir "/etc/systemd/system/$u.service.d" 2>/dev/null || true
  done
  if [ -f /var/lib/chain-memory.multipathd ]; then systemctl enable --now multipathd.socket multipathd.service >/dev/null 2>&1 || true; rm -f /var/lib/chain-memory.multipathd; fi
  rm -f "$CONF"
  systemctl disable --now chain-zram.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/chain-zram.service /usr/local/sbin/chain-zram
  if [ -e "$SWAPFILE" ]; then
    swapoff "$SWAPFILE" 2>/dev/null || true
    sed -i "\|^$SWAPFILE |d" /etc/fstab
    rm -f "$SWAPFILE"
  fi
  systemctl daemon-reload
  sysctl --system >/dev/null 2>&1 || true
  rm -f /usr/local/sbin/chain-memory
  echo "ограничения памяти сняты (лимиты в уже запущенных службах исчезнут при их перезапуске)"
}

do_diag() {
  echo "== free"; free -m
  echo "== процессы по RSS (КБ)"; ps -eo pid,rss,comm --sort=-rss | head -8
  echo "== cgroup x-ui"; for f in memory.current memory.max memory.high memory.events; do echo "$f: $(tr '\n' ' ' < /sys/fs/cgroup/system.slice/x-ui.service/$f 2>/dev/null)"; done
  echo "== своп / zram"; swapon --show; zramctl 2>/dev/null
  echo "== память сокетов TCP (страницы по 4 КБ)"; grep -E '^(TCP|sockets)' /proc/net/sockstat; sysctl net.ipv4.tcp_mem
  echo "== ядро: slab (топ)"; slabtop -o -s c 2>/dev/null | sed -n '1,12p'
  echo "== ядро: нехватка памяти, убитые процессы, TCP out of memory"; dmesg -T 2>/dev/null | grep -iE 'out of memory|oom-kill|killed process|tcp: out of memory' | tail -15
  echo "== x-ui: журнал"; journalctl -u x-ui -n 25 --no-pager -o cat 2>/dev/null
  echo "== nginx: ошибки"; tail -n 15 /var/log/nginx/error.log 2>/dev/null
}

do_status() {
  echo "ОЗУ: ${MEM_MB} МБ"; free -m | sed -n '1,3p'
  echo "своп:"; swapon --show 2>/dev/null | sed 's/^/  /'
  sysctl net.core.rmem_max net.ipv4.tcp_mem vm.swappiness 2>/dev/null | sed 's/^/  /'
  if [ -r /sys/fs/cgroup/system.slice/x-ui.service/memory.current ]; then
  echo "cgroup x-ui: $(cat /sys/fs/cgroup/system.slice/x-ui.service/memory.current 2>/dev/null) байт, max=$(cat /sys/fs/cgroup/system.slice/x-ui.service/memory.max 2>/dev/null)"
  fi
}

[ "$#" -gt 0 ] || set -- status
for a in "$@"; do
  case "$a" in
    apply)    setup_swap; trim_services; write_sysctl; write_limits ;;
    activate) do_activate ;;
    remove)   do_remove ;;
    status)   do_status ;;
    diag)     do_diag ;;
    *) echo "использование: chain-memory apply|activate|remove|status|diag" >&2; exit 1 ;;
  esac
done
EOT
chmod 755 /usr/local/sbin/chain-memory
exec /usr/local/sbin/chain-memory "$@"
EOF

  cat > "$D/cert.sh" <<'EOF'
DOMAIN="$1"; EMAIL="$2"
mkdir -p /var/www/certbot
certbot certonly --webroot -w /var/www/certbot -d "$DOMAIN" --non-interactive --agree-tos -m "$EMAIL" --deploy-hook "systemctl reload nginx"
EOF

  cat > "$D/sub-setup.sh" <<'EOF'
set -e
DOMAIN="$1"; SCHEME="$2"; TITLE="${3:-}"
systemctl stop x-ui
python3 - "$DOMAIN" "$SCHEME" "$TITLE" <<'PY'
import sqlite3, sys
domain, scheme = sys.argv[1], sys.argv[2]
title = sys.argv[3] if len(sys.argv) > 3 else ""
c = sqlite3.connect("/etc/x-ui/x-ui.db")

def get(k, d=""):
    r = c.execute("select value from settings where key=?", (k,)).fetchone()
    return r[0] if r and r[0] else d

def put(k, v):
    if c.execute("select 1 from settings where key=?", (k,)).fetchone():
        c.execute("update settings set value=? where key=?", (v, k))
    else:
        c.execute("insert into settings(key,value) values(?,?)", (k, v))

norm = lambda p: "/" + p.strip("/") + "/"
sp, jp, cp = (norm(get(k, d)) for k, d in (("subPath", "/sub/"), ("subJsonPath", "/json/"), ("subClashPath", "/clash/")))
put("subEnable", "true")
put("subListen", "127.0.0.1")
put("subPort", get("subPort", "2096"))
base = scheme + "://" + domain
put("subURI", base + sp)
put("subJsonURI", base + jp)
put("subClashURI", base + cp)
if title:
    put("subTitle", title)   # клиенты показывают как имя подписки (заголовок Profile-Title)
c.commit()
print(sp)
PY
systemctl start x-ui
sleep 2
systemctl is-active --quiet x-ui
EOF

  cat > "$D/f2b-ignore.sh" <<'EOF'
IP="$1"
J=/etc/fail2ban/jail.local
[ -f "$J" ] || exit 0
if grep -q '^ignoreip' "$J"; then
  grep -q "$IP" "$J" || sed -i "s|^ignoreip.*|& $IP|" "$J"
else
  sed -i "/^\[sshd\]/a ignoreip = 127.0.0.1/8 ::1 $IP" "$J"
fi
systemctl restart fail2ban >/dev/null 2>&1 || true
exit 0
EOF

  cat > "$D/helper-relay.sh" <<'EOF'
set -e
cat > /usr/local/bin/sync-sub-path <<'EOT2'
#!/usr/bin/env python3
# Берёт пути подписки из базы 3x-ui и прописывает их в nginx (xpn.conf, блок sub-paths).
# Запускается таймером каждые 15 секунд: если путь в панели изменили, nginx подхватит сам.
import re, sqlite3, subprocess, sys

DB = "/etc/x-ui/x-ui.db"
CONF = "/etc/nginx/sites-available/xpn.conf"
BEGIN, END = "    # BEGIN sub-paths\n", "    # END sub-paths\n"

try:
    txt = open(CONF).read()
except OSError:
    sys.exit(0)
if BEGIN not in txt or END not in txt:
    sys.exit(0)
try:
    c = sqlite3.connect(DB, timeout=5)

    def get(k, d):
        r = c.execute("select value from settings where key=?", (k,)).fetchone()
        return (r[0] if r and r[0] else d)

    port = get("subPort", "2096")
    paths = []
    for k, d in (("subPath", "/sub/"), ("subJsonPath", "/json/"), ("subClashPath", "/clash/")):
        p = "/" + get(k, d).strip("/") + "/"
        if p != "//" and p not in paths:
            paths.append(p)
except Exception as e:
    sys.exit("sync-sub-path: не удалось прочитать настройки панели: %s" % e)

loc = (
    "    location ^~ {p} {{\n"
    "        proxy_pass http://127.0.0.1:{port};\n"
    "        proxy_set_header Host $host;\n"
    "        proxy_set_header X-Forwarded-Proto $scheme;\n"
    "    }}\n\n"
)
block = BEGIN + "".join(loc.format(p=p, port=port) for p in paths) + END
new = re.sub(re.escape(BEGIN) + ".*?" + re.escape(END), lambda m: block, txt, flags=re.S)
if new == txt:
    sys.exit(0)
open(CONF, "w").write(new)
if subprocess.call(["nginx", "-t"], stderr=subprocess.DEVNULL) != 0:
    open(CONF, "w").write(txt)
    sys.exit("sync-sub-path: nginx -t не прошёл, изменения отменены")
subprocess.call(["systemctl", "reload", "nginx"])
print("sync-sub-path: nginx обновлён, пути подписки: " + " ".join(paths))
EOT2
chmod +x /usr/local/bin/sync-sub-path
cat > /etc/systemd/system/sync-sub-path.service <<'EOT3'
[Unit]
Description=Sync 3x-ui subscription paths into nginx

[Service]
Type=oneshot
LogLevelMax=notice
ExecStart=/usr/local/bin/sync-sub-path
EOT3
cat > /etc/systemd/system/sync-sub-path.timer <<'EOT3'
[Unit]
Description=Sync 3x-ui subscription paths into nginx every 15 seconds

[Timer]
OnBootSec=30
OnUnitActiveSec=15
AccuracySec=1s

[Install]
WantedBy=timers.target
EOT3
systemctl daemon-reload
systemctl enable --now sync-sub-path.timer >/dev/null 2>&1
cat > /usr/local/bin/chain-set-backend <<'EOT4'
#!/bin/bash
# Смена IP BACKEND: туннельный путь на RELAY принимает подключения только с этого адреса (any — без ограничения)
set -e
NEW="${1:-}"; [ -n "$NEW" ] || { echo "usage: chain-set-backend НОВЫЙ_IP_BACKEND | any"; exit 1; }
F=/etc/nginx/chain-backend.conf
if [ "$NEW" = any ]; then
  printf 'allow all;\n' > "$F"
else
  [[ "$NEW" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "неверный IP"; exit 1; }
  printf 'allow %s;\nallow 127.0.0.1;\ndeny all;\n' "$NEW" > "$F"
fi
nginx -t 2>/dev/null && systemctl reload nginx
[ -f /root/.chain-setup.conf ] && sed -i "s/^BACKEND_IP=.*/BACKEND_IP=$NEW/" /root/.chain-setup.conf
echo "BACKEND (туннельный путь): $NEW"
if [ "$NEW" != any ]; then
  echo "жду подключения моста (до 90 с)…"
  for _ in $(seq 1 45); do
    if [ "$(ss -tnH state established '( sport = :21444 )' 2>/dev/null | wc -l)" -ge 1 ]; then echo "мост подключён"; exit 0; fi
    sleep 2
  done
  /usr/local/bin/chain-incident "мост" "после chain-set-backend мост не подключился за 90 с" "новый адрес BACKEND: $NEW; проверьте, что мост запущен и соединение идёт с этого IP" >/dev/null 2>&1 || true
  echo "мост не подключился за 90 с: проверьте IP BACKEND и состояние моста (journalctl -u chain-bridge на BACKEND)"
  exit 1
fi
EOT4
chmod +x /usr/local/bin/chain-set-backend
cat > /usr/local/bin/chain-status <<'EOT5'
#!/bin/bash
# Состояние цепочки на RELAY
conf=/root/.chain-setup.conf
get() { sed -n "s/^$1=//p" "$conf" 2>/dev/null | head -n1; }
D=$(get DOMAIN); TP=$(get TUNNEL_PATH); UP=$(get USER_PATH)
st() { systemctl is-active --quiet "$1" && echo "работает" || echo "НЕ РАБОТАЕТ"; }
echo "nginx:        $(st nginx)"
echo "3x-ui:        $(st x-ui)"
n=$(ss -tnH state established "( sport = :21444 )" 2>/dev/null | wc -l)
echo "туннель:      соединений от BACKEND: $n $([ "$n" -ge 1 ] && echo '(мост подключён)' || echo '(моста нет — проверьте chain-bridge на BACKEND)')"
echo "BACKEND:      $(get BACKEND_IP) ($(head -n1 /etc/nginx/chain-backend.conf 2>/dev/null))"
echo "Xray RELAY:   $(cat /var/lib/chain/xray-version 2>/dev/null || echo '?') (версия на BACKEND: chain-update-bridge --status)"
exp=$(openssl x509 -enddate -noout -in "/etc/letsencrypt/live/$D/fullchain.pem" 2>/dev/null | cut -d= -f2)
echo "сертификат:   до ${exp:-?}"
code=$(curl -s -o /dev/null -w '%{http_code}' --resolve "$D:443:127.0.0.1" "https://$D/" 2>/dev/null)
echo "сайт:         HTTP ${code:-000} (ожидается 200)"
code=$(curl -s -o /dev/null -w '%{http_code}' --http1.1 --resolve "$D:443:127.0.0.1" "https://$D/$UP/" 2>/dev/null)
echo "проба пути:   HTTP ${code:-000} для чужого запроса (ожидается 404)"
EOT5
chmod +x /usr/local/bin/chain-status
cat > /usr/local/bin/chain-test <<'EOT9'
#!/bin/bash
# Сквозная проверка цепочки на RELAY: клиент → nginx → туннель → BACKEND → интернет (настройки берутся из инбаунда пользователей VPN)
conf=/root/.chain-setup.conf
get() { sed -n "s/^$1=//p" "$conf" 2>/dev/null | head -n1; }
D=$(get DOMAIN); UP=$(get USER_PATH)
xray=$(ls /usr/local/x-ui/bin/xray-linux-* 2>/dev/null | head -n1)
[ -n "$D" ] && [ -n "$UP" ] && [ -x "$xray" ] || { echo "нет данных установки или Xray из 3x-ui"; exit 1; }
tmp=$(mktemp -d); trap 'kill $PID 2>/dev/null; rm -rf "$tmp"' EXIT
python3 - "$D" "$tmp/c.json" <<'PY' || { echo "не удалось прочитать инбаунд пользователей из базы 3x-ui"; exit 1; }
import json, sqlite3, sys
domain, out = sys.argv[1:3]
db = sqlite3.connect("/etc/x-ui/x-ui.db")
st, se = db.execute("select stream_settings, settings from inbounds where port = 21443 limit 1").fetchone()
xh = json.loads(st)["xhttpSettings"]
uid = json.loads(se)["clients"][0]["id"]
json.dump({"log": {"loglevel": "warning"},
           "inbounds": [{"listen": "127.0.0.1", "port": 21482, "protocol": "socks", "settings": {"udp": False}}],
           "outbounds": [{"protocol": "vless", "settings": {"address": "127.0.0.1", "port": 443, "id": uid, "encryption": "none"},
                          "streamSettings": {"network": "xhttp", "security": "tls",
                                             "tlsSettings": {"serverName": domain, "fingerprint": "chrome", "alpn": ["h2"]},
                                             "xhttpSettings": xh}}]}, open(out, "w"))
print("XHTTP:", json.dumps(xh, ensure_ascii=False))
PY
/usr/local/bin/chain-status
"$xray" run -c "$tmp/c.json" >"$tmp/x.log" 2>&1 </dev/null &
PID=$!
sleep 2
P=socks5h://127.0.0.1:21482
ip=$(curl -4 -s --max-time 25 -x "$P" https://api.ipify.org | tr -d '[:space:]')
g=$(curl -s -o /dev/null -w '%{http_code}' --max-time 25 -x "$P" https://www.google.com/generate_204)
echo "выходной IP цепочки: ${ip:-нет ответа} (должен быть IP BACKEND: $(get BACKEND_IP))"
echo "google generate_204: HTTP ${g:-000} (ожидается 204)"
if [ -n "$ip" ]; then echo "ИТОГ: цепочка RELAY → BACKEND работает; если в клиенте интернета нет — смотрите настройки/ссылку клиента"; else
  echo "ИТОГ: цепочка не работает"; echo "--- лог тестового клиента ---"; tail -n 15 "$tmp/x.log"; exit 1; fi
EOT9
chmod +x /usr/local/bin/chain-test
cat > /usr/local/bin/chain-site-refresh <<'EOT6'
#!/usr/bin/env python3
# Обновляет содержимое «живых» эндпоинтов сайта; набор путей выбран при установке (/etc/chain-site.endpoints), запускается таймером
import datetime, json, os, random, re, sys
try:
    domain = open("/etc/chain-site.domain").read().strip()
    eps = json.load(open("/etc/chain-site.endpoints"))
except (OSError, ValueError):
    sys.exit(0)
root = "/var/www/honeypot/" + domain
if not os.path.isdir(root):
    sys.exit(0)
name = domain.split(".")[0].capitalize()
try:
    t = re.search(r"<title>(.*?)</title>", open(root + "/index.html", encoding="utf-8").read(), re.S | re.I)
    if t:
        name = re.split(r"\s+[—|–-]\s+", t.group(1).strip())[0] or name
except OSError:
    pass
now = datetime.datetime.now(datetime.timezone.utc)
day = random.Random(now.strftime("%Y%m%d") + domain)
minute = random.Random(now.strftime("%Y%m%d%H") + str(now.minute // 5) + domain)
comps = [("Web application", 99.98), ("API", 99.96), ("Authentication", 99.99), ("Background jobs", 99.94)]
rows = [(c, u, minute.randint(38, 140)) for c, u in comps]
bars = "".join('<i class="%s"></i>' % ("w" if day.random() < 0.03 else "g") for _ in range(90))
html = """<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>%(n)s — System status</title><style>body{font:16px/1.5 system-ui,sans-serif;margin:0;background:#f6f7f9;color:#1b1f24}
main{max-width:720px;margin:40px auto;padding:0 20px}h1{font-size:24px;margin:0 0 4px}.ok{color:#1a7f37;font-weight:600}
.card{background:#fff;border:1px solid #e3e6ea;border-radius:10px;padding:6px 18px;margin:18px 0}
.r{display:flex;justify-content:space-between;padding:12px 0;border-bottom:1px solid #eef0f2}.r:last-child{border:0}.s{color:#6a737d;font-size:14px}
.b{display:flex;gap:2px;height:30px;margin-top:10px}.b i{flex:1;border-radius:2px}.g{background:#2da44e}.w{background:#d4a72c}
small{color:#6a737d}</style></head><body><main><h1>%(n)s Status</h1><div class="ok">All systems operational</div>
<div class="card">%(rows)s</div><div class="card"><div class="r"><span>Uptime — last 90 days</span><span class="s">99.97%%</span></div>
<div class="b">%(bars)s</div><p><small>Updated %(t)s UTC</small></p></div></main></body></html>
""" % {"n": name, "t": now.strftime("%Y-%m-%d %H:%M"), "bars": bars,
       "rows": "".join('<div class="r"><span>%s</span><span class="s">%.2f%% · %d ms</span></div>' % (c, u, ms) for c, u, ms in rows)}
site = random.Random(domain)   # значения, стабильные для этого сайта
svc = domain.split(".")[0]
ver = "%d.%d.%d" % (site.randint(1, 4), site.randint(0, 19), site.randint(0, 9))
build = "%07x" % site.getrandbits(28)
start = datetime.datetime(2025, 1, 1, tzinfo=datetime.timezone.utc) + datetime.timedelta(days=site.randint(0, 400))
up = int((now - start).total_seconds())
ts = now.strftime("%Y-%m-%dT%H:%M:%SZ")
expires = (now + datetime.timedelta(days=365)).strftime("%Y-%m-%dT00:00:00.000Z")
bodies = {
    # Health
    "health_json": json.dumps({
        "status": "ok",
        "service": svc,
        "version": ver,
        "uptime_seconds": up,
        "timestamp": ts
    }),

    # Status
    "status_json": json.dumps({
        "status": "operational",
        "components": [
            {"name": c, "status": "operational", "latency_ms": ms}
            for c, u, ms in rows
        ],
        "updated_at": ts
    }),

    # Ping
    "ping_json": json.dumps({
        "pong": True,
        "time": int(now.timestamp())
    }),

    # Version
    "version_json": json.dumps({
        "name": svc,
        "version": ver,
        "build": build
    }),

    # Ready
    "ready_json": json.dumps({
        "ready": True
    }),

    # Info
    "info_json": json.dumps({
        "service": svc,
        "version": ver,
        "build": build,
        "status": "operational",
        "components": len(rows),
        "updated_at": ts
    }),

    # Uptime
    "uptime_json": json.dumps({
        "service": svc,
        "uptime_seconds": up,
        "started_at": start.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "updated_at": ts
    }),

    # Prometheus metrics
    "metrics_text": "\n".join(
        [
            "# HELP process_uptime_seconds Process uptime in seconds",
            "# TYPE process_uptime_seconds gauge",
            "process_uptime_seconds %d" % up,
            "# HELP service_component_latency_ms Component response latency",
            "# TYPE service_component_latency_ms gauge",
        ] + [
            'service_component_latency_ms{component="%s"} %d' %
            (c.lower().replace(" ", "_"), ms)
            for c, u, ms in rows
        ]
    ) + "\n",

    # Text responses
    "text_ok": "OK\n",
    "text_pong": "pong\n",

    # Standard files
    "robots": "User-agent: *\nDisallow: /api/\nDisallow: /admin/\n",

    "security": (
        "Contact: mailto:security@%s\n"
        "Expires: %s\n"
        "Preferred-Languages: en\n"
    ) % (domain, expires),

    # HTML status page
    "status_html": html,
}
os.makedirs(root + "/.ep", exist_ok=True)
for e in eps:
    body = bodies.get(e.get("kind"))
    if body is None or not re.fullmatch(r"[0-9a-f]{12}", str(e.get("id", ""))):
        continue
    fn = root + "/.ep/" + e["id"]
    open(fn + ".tmp", "w", encoding="utf-8").write(body)
    os.replace(fn + ".tmp", fn)
EOT6
chmod +x /usr/local/bin/chain-site-refresh
cat > /etc/systemd/system/chain-site-refresh.service <<'EOT7'
[Unit]
Description=Refresh status pages of the site

[Service]
Type=oneshot
ExecStart=/usr/local/bin/chain-site-refresh
EOT7
cat > /etc/systemd/system/chain-site-refresh.timer <<'EOT7'
[Unit]
Description=Refresh status pages every 5 minutes

[Timer]
OnBootSec=60
OnUnitActiveSec=300

[Install]
WantedBy=timers.target
EOT7
# версия Xray на RELAY: мост BACKEND читает её (nginx отдаёт файл только с IP BACKEND) и подтягивает такую же
mkdir -p /var/lib/chain
cat > /usr/local/bin/chain-xray-version <<'EOT8'
#!/bin/bash
# Записывает версию Xray из 3x-ui в /var/lib/chain/xray-version
x=$(ls /usr/local/x-ui/bin/xray-linux-* 2>/dev/null | head -n1)
[ -x "$x" ] || exit 0
v=$("$x" version 2>/dev/null | awk 'NR==1{print $2}')
[[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 0
mkdir -p /var/lib/chain
printf '%s\n' "$v" > /var/lib/chain/xray-version.tmp && mv -f /var/lib/chain/xray-version.tmp /var/lib/chain/xray-version
chmod 644 /var/lib/chain/xray-version
EOT8
chmod +x /usr/local/bin/chain-xray-version
cat > /etc/systemd/system/chain-xray-version.service <<'EOT8'
[Unit]
Description=Publish Xray version for the bridge

[Service]
Type=oneshot
ExecStart=/usr/local/bin/chain-xray-version
EOT8
cat > /etc/systemd/system/chain-xray-version.path <<'EOT8'
[Unit]
Description=Publish Xray version when 3x-ui updates the core

[Path]
PathChanged=/usr/local/x-ui/bin
Unit=chain-xray-version.service

[Install]
WantedBy=multi-user.target
EOT8
systemctl daemon-reload
systemctl disable --now chain-xray-version.timer >/dev/null 2>&1 || true
rm -f /etc/systemd/system/chain-xray-version.timer
systemctl enable --now chain-site-refresh.timer chain-xray-version.path >/dev/null 2>&1
/usr/local/bin/chain-xray-version || true
EOF


  # сетевые твики на BACKEND (та же функция, что и на RELAY)
  { declare -f net_tune_install tune_network; echo 'tune_network "$@"'; } > "$D/tune.sh"
  { declare -f net_tune_install; echo 'net_tune_install "$@"'; } > "$D/net-tune.sh"

  # RELAY: финальный конфиг nginx (сайт, панель, секретные пути, «живые» эндпоинты)
  cat > "$D/nginx-final.py" <<'PYEOF'
import os, re, subprocess, sys

domain, upath, tpath, uport, tport, backend = sys.argv[1:7]
v6 = os.path.exists("/proc/net/if_inet6") and open("/proc/sys/net/ipv6/conf/all/disable_ipv6").read().strip() == "0"
ver = subprocess.run(["nginx", "-v"], capture_output=True, text=True).stderr
m = re.search(r"nginx/(\d+)\.(\d+)\.(\d+)", ver)
newer = tuple(int(x) for x in m.groups()) >= (1, 25, 1) if m else False

if newer:
    listen_ssl = "listen 443 ssl default_server so_keepalive=60s:15s:4;\n" + ("    listen [::]:443 ssl default_server so_keepalive=60s:15s:4;\n" if v6 else "") + "    http2 on;"
else:
    listen_ssl = "listen 443 ssl http2 default_server so_keepalive=60s:15s:4;" + ("\n    listen [::]:443 ssl http2 default_server so_keepalive=60s:15s:4;" if v6 else "")
listen_80 = "listen 80 default_server;" + ("\n    listen [::]:80 default_server;" if v6 else "")

try:
    os.remove("/etc/nginx/sites-enabled/default")   # иначе два default_server на портах 80/443
except OSError:
    pass
os.makedirs("/etc/nginx/snippets", exist_ok=True)
os.makedirs("/etc/nginx/conf.d", exist_ok=True)
os.makedirs("/var/www/certbot", exist_ok=True)

open("/etc/nginx/snippets/chain-headers.conf", "w").write(
    'add_header X-Content-Type-Options "nosniff" always;\n'
    'add_header X-Frame-Options "SAMEORIGIN" always;\n'
    'add_header Referrer-Policy "strict-origin-when-cross-origin" always;\n'
    'add_header Strict-Transport-Security "max-age=63072000; includeSubDomains" always;\n')
CIPHER_LINE = ("# TLS 1.3: AES-128-GCM первым (как у большинства сайтов для Chrome; дешевле по процессору)\n"
               "ssl_conf_command Ciphersuites TLS_AES_128_GCM_SHA256:TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256;\n") if m and tuple(int(x) for x in m.groups()) >= (1, 19, 4) else ""
open("/etc/nginx/conf.d/chain-limit.conf", "w").write(
    "limit_req_zone $binary_remote_addr zone=chain_site:10m rate=10r/s;\nlimit_req_status 503;\n"
    "# Пропускная способность XHTTP (stream-up) через HTTP/2.\n"
    "# окно приёма на поток (по умолчанию 64k): скорость одного потока вверх ≈ окно / RTT: при 60 мс 64k даёт около 1 МБ/с, 1m около 16 МБ/с, 2m около 32 МБ/с (4m расходовали память nginx: фрагментация heap; с MALLOC_* в юните 2m безопасно)\n"
    "http2_body_preread_size 2m;\n"
    "# размер кадров ответа HTTP/2 (по умолчанию 8k): клиенты принимают кадры до 16k, меньше кадров — меньше нагрузка на процессор при скачивании\n"
    "http2_chunk_size 16k;\n"
    "# буфер чтения ответа Xray (по умолчанию 4–8k): крупнее — меньше системных вызовов при высокой скорости\n"
    "grpc_buffer_size 64k;\n"
    "keepalive_requests 100000;\n"
    + CIPHER_LINE)
if not os.path.exists("/etc/nginx/chain-backend.conf"):
    open("/etc/nginx/chain-backend.conf", "w").write(
        "allow all;\n" if backend == "any" else "allow %s;\nallow 127.0.0.1;\ndeny all;\n" % backend)

tpl = r"""server {
    @@LISTEN80@@
    server_name @@DOMAIN@@;
    server_tokens off;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/certbot;
    }
    location / {
        return 301 https://@@DOMAIN@@$request_uri;
    }
}

server {
    @@LISTENSSL@@
    server_name @@DOMAIN@@;

    ssl_certificate     /etc/letsencrypt/live/@@DOMAIN@@/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/@@DOMAIN@@/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;
    ssl_prefer_server_ciphers on;
    ssl_session_cache shared:SSL:10m;
    ssl_session_timeout 10m;
    ssl_session_tickets off;

    server_tokens off;
    access_log off;
    include /etc/nginx/snippets/chain-headers.conf;

    root /var/www/honeypot/@@DOMAIN@@;
    index index.html;
    error_page 404 /404.html;
    location = /404.html { internal; }

    # BEGIN sub-paths
    # END sub-paths

    # Канал пользователей (VLESS + XHTTP): только HTTP/2 и только точный секретный путь, остальное — 404.
    # Таймауты большие намеренно: поток «скачивания» XHTTP молчит, пока идёт долгая загрузка, и короткий
    # grpc_read_timeout рвал такие загрузки; «мёртвые» соединения закрывает so_keepalive на listen.
    location ^~ /@@UPATH@@/ {
        if ($server_protocol != "HTTP/2.0") { return 404; }
        limit_except GET POST { deny all; }
        client_max_body_size 0;
        client_body_timeout 24h;
        grpc_read_timeout 24h;
        grpc_send_timeout 24h;
        grpc_set_header Host $host;
        grpc_intercept_errors on;
        error_page 400 401 403 405 =404 /404.html;
        grpc_pass grpc://127.0.0.1:@@UPORT@@;
    }

    # Туннель: сюда сам подключается мост BACKEND; другим адресам — 404
    location ^~ /@@TPATH@@/ {
        if ($server_protocol != "HTTP/2.0") { return 404; }
        include /etc/nginx/chain-backend.conf;
        error_page 403 =404 /404.html;
        client_max_body_size 0;
        client_body_timeout 24h;
        grpc_read_timeout 24h;
        grpc_send_timeout 24h;
        grpc_set_header Host $host;
        grpc_pass grpc://127.0.0.1:@@TPORT@@;
    }

    # Версия Xray для синхронизации моста BACKEND (доступна только с IP BACKEND)
    location = /@@VPATH@@/ {
        include /etc/nginx/chain-backend.conf;
        error_page 403 =404 /404.html;
        default_type text/plain;
        add_header Cache-Control "no-store" always;
        # root+try_files: alias на файл без «/» давал 500 из-за обработчика index (…xray-versionindex.html)
        root /var/lib/chain;
        try_files /xray-version =404;
    }

    # «Живой» сайт: эндпоинты (случайный набор, выбран при установке)
@@ENDPOINTS@@
    location ^~ /api/ {
        limit_req zone=chain_site burst=30 nodelay;
        default_type application/json;
        include /etc/nginx/snippets/chain-headers.conf;
        add_header WWW-Authenticate 'Bearer realm="api"' always;
        return 401 '{"error":"unauthorized","message":"Missing or invalid API key"}';
    }

    location ~ /\.(?!well-known) { return 404; }
    location / {
        limit_req zone=chain_site burst=100 nodelay;
        try_files $uri $uri/ =404;
    }
}
"""
import json
vpath = sys.argv[7] if len(sys.argv) > 7 else "x"
CT = {
    "health_json": "application/json",
    "status_json": "application/json",
    "ping_json": "application/json",
    "version_json": "application/json",
    "ready_json": "application/json",
    "info_json": "application/json",
    "uptime_json": "application/json",
    "metrics_text": "text/plain",
    "text_ok": "text/plain",
    "text_pong": "text/plain",
    "robots": "text/plain",
    "security": "text/plain",
    "status_html": "text/html"
}
blocks = []
try:
    eps = json.load(open("/etc/chain-site.endpoints"))
except (OSError, ValueError):
    eps = []
for e in eps:
    if e.get("kind") not in CT or not re.fullmatch(r"[0-9a-f]{12}", str(e.get("id", ""))) or not re.fullmatch(r"/[A-Za-z0-9._/-]+", str(e.get("path", ""))):
        continue
    for q in ([e["path"], e["path"] + "/"] if e["kind"] == "status_html" else [e["path"]]):
        blocks.append("    location = %s {\n        limit_req zone=chain_site burst=30 nodelay;\n        default_type %s;\n"
                      "        include /etc/nginx/snippets/chain-headers.conf;\n        add_header Cache-Control \"no-store\" always;\n"
                      "        try_files /.ep/%s =404;\n    }\n" % (q, CT[e["kind"]], e["id"]))
conf = (tpl.replace("@@ENDPOINTS@@", "".join(blocks)).replace("@@VPATH@@", vpath).replace("@@LISTEN80@@", listen_80).replace("@@LISTENSSL@@", listen_ssl)
        .replace("@@DOMAIN@@", domain).replace("@@UPATH@@", upath).replace("@@TPATH@@", tpath)
        .replace("@@UPORT@@", uport).replace("@@TPORT@@", tport))
assert "proxy_pass http://127.0.0.1:999;" not in conf, "панель не должна публиковаться через nginx"
open("/etc/nginx/sites-available/xpn.conf", "w").write(conf)
if not os.path.islink("/etc/nginx/sites-enabled/xpn.conf"):
    try:
        os.symlink("/etc/nginx/sites-available/xpn.conf", "/etc/nginx/sites-enabled/xpn.conf")
    except FileExistsError:
        pass
if subprocess.call(["nginx", "-t"]) != 0:
    sys.exit("nginx -t не прошёл")
subprocess.check_call(["systemctl", "reload", "nginx"])
subprocess.call(["systemctl", "enable", "--now", "certbot.timer"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
for f in ("/etc/letsencrypt/renewal-hooks/pre/stop-nginx.sh", "/etc/letsencrypt/renewal-hooks/post/start-nginx.sh"):
    try:
        os.remove(f)
    except OSError:
        pass
PYEOF

  # RELAY: инбаунды 3x-ui через API (пользователи + туннель с reverse) и маршрутизация «пользователи → туннель»
  cat > "$D/chain-inbounds.py" <<'PYEOF'
import json, os, secrets, string, sys, urllib.parse, urllib.request, uuid

base, token, domain, upath, tpath, uport, tport = sys.argv[1:8]
uport, tport = int(uport), int(tport)
tunnel_obfs = len(sys.argv) > 8 and sys.argv[8] == "1"   # padding-обфускация на туннеле BACKEND → RELAY


def api(path, body=None, form=None, method=None):
    if body is not None:
        data, ctype = json.dumps(body).encode(), "application/json"
    elif form is not None:
        data, ctype = urllib.parse.urlencode(form).encode(), "application/x-www-form-urlencoded"
    else:
        data, ctype = None, "application/json"
    req = urllib.request.Request(base + path, data=data, method=method,
                                 headers={"Authorization": "Bearer " + token, "Content-Type": ctype})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.loads(r.read())


def stream(path, ext=None, obfs=False, xmux=False, mode=None):
    # и пользователям, и туннелю — stream-up: один длинный POST на поток, без нарезки на пакеты. Загрузка крупных файлов устойчивее,
    # сервер не копит POST в памяти. scMaxEachPostBytes, scMinPostsIntervalMs и scMaxBufferedPosts относятся только к packet-up и не задаются
    xh = {"path": "/" + path + "/", "host": domain, "mode": mode or "stream-up", "xPaddingBytes": "100-1000"}
    if obfs:
        # padding-обфускация: оба конца (RELAY и мост) наши, поэтому клиентские приложения не затрагиваются
        xh.update({"xPaddingObfsMode": True, "xPaddingKey": "_dc", "xPaddingHeader": "X-Cache", "xPaddingMethod": "tokenish"})
    if xmux:
        # ротация соединений у клиентов (попадает в ссылку подписки через extra). XMUX не отключаем: без него Xray всё равно берёт свои значения
        # по умолчанию (повторное использование соединений остаётся), а наши hMax*/keepalive задают привычный для браузера ритм смены соединений.
        # maxConnections — сколько TCP-соединений клиент держит к RELAY: на пути с потерями каждое соединение ограничено по скорости само по себе,
        # поэтому параллельные загрузки (несколько файлов сразу) идут быстрее при 4 соединениях, чем при 2
        # hKeepAlivePeriod: через столько секунд клиент проверяет «зависшее» соединение (+15 с ожидания ответа),
        # то есть это и есть время до восстановления после обрыва: не увеличивать
        xh["xmux"] = {"maxConnections": int(os.environ.get("XMUX_CONNECTIONS", "4")), "hMaxRequestTimes": "600-900", "hMaxReusableSecs": "1800-3000", "hKeepAlivePeriod": 20}
    s = {"network": "xhttp", "security": "none", "xhttpSettings": xh}
    if ext:
        s["externalProxy"] = ext
    return json.dumps(s)


# панель после перезапуска отвечает не сразу
import time
for _ in range(60):
    try:
        api("/panel/api/inbounds/list")
        break
    except Exception:
        time.sleep(1)
else:
    sys.exit("API панели не отвечает")

sniff = json.dumps({"enabled": False, "destOverride": ["http", "tls"], "metadataOnly": False, "routeOnly": False})
alnum = string.ascii_lowercase + string.digits
existing = {i.get("remark"): i for i in (api("/panel/api/inbounds/list").get("obj") or [])}
users_inb = existing.get("VPN")
tunnel_inb = existing.get("TUNNEL")


def first_client(inb):
    s = inb.get("settings")
    s = json.loads(s) if isinstance(s, str) else s
    return s["clients"][0]


# пользователи: VLESS + XHTTP, TLS снаружи (nginx); во внешней ссылке/подписке — домен:443 с TLS
if users_inb:
    c = first_client(users_inb)
    user_id, sub_id = c["id"], c.get("subId", "")
else:
    user_id, sub_id = str(uuid.uuid4()), "".join(secrets.choice(alnum) for _ in range(16))
    settings = {"clients": [{"id": user_id, "email": "User", "flow": "", "limitIp": 0, "totalGB": 0, "expiryTime": 0,
                             "enable": True, "subId": sub_id, "comment": "", "reset": 0}],
                "decryption": "none", "fallbacks": []}
    ext = [{"forceTls": "tls", "dest": domain, "port": 443, "remark": "", "sni": domain,
            "fingerprint": "chrome", "alpn": ["h2"]}]
    r = api("/panel/api/inbounds/add", body={"remark": "VPN", "enable": True, "listen": "127.0.0.1", "port": uport,
                                             "protocol": "vless", "settings": json.dumps(settings),
                                             "streamSettings": stream(upath, ext, False, True), "sniffing": sniff, "tag": "VPN"})
    if not r.get("success"):
        sys.exit("не удалось создать инбаунд пользователей: %s" % r.get("msg"))

# туннель: клиент с reverse-тегом; в подписки не попадает
if tunnel_inb:
    tunnel_id = first_client(tunnel_inb)["id"]
    # инбаунд уже есть: мост должен получить ровно те же настройки padding, что стоят на нём
    try:
        ss = tunnel_inb.get("streamSettings")
        ss = json.loads(ss) if isinstance(ss, str) else ss
        tunnel_obfs = bool(ss["xhttpSettings"].get("xPaddingObfsMode"))
    except Exception:
        tunnel_obfs = False
else:
    tunnel_id = str(uuid.uuid4())
    settings = {"clients": [{"id": tunnel_id, "email": "TUNNEL", "flow": "", "limitIp": 0, "totalGB": 0, "expiryTime": 0,
                             "enable": True, "subId": "".join(secrets.choice(alnum) for _ in range(16)), "comment": "",
                             "reset": 0, "reverse": {"tag": "r-tunnel"}}],
                "decryption": "none", "fallbacks": []}
    r = api("/panel/api/inbounds/add", body={"remark": "TUNNEL", "enable": True, "listen": "127.0.0.1", "port": tport,
                                             "protocol": "vless", "settings": json.dumps(settings),
                                             "streamSettings": stream(tpath, None, tunnel_obfs, mode="stream-up"), "sniffing": sniff, "tag": "TUNNEL",
                                             "excludeFromSub": True})
    if not r.get("success"):
        sys.exit("не удалось создать инбаунд туннеля: %s" % r.get("msg"))

# актуальный тег инбаунда пользователей (панель могла присвоить свой, если запрошенный занят)
inb_now = api("/panel/api/inbounds/list").get("obj") or []
users_tag = next((i.get("tag") for i in inb_now if i.get("port") == uport), None) or "VPN"

# маршрутизация: всё из инбаунда пользователей — только в туннель (если моста нет, соединение сбрасывается, прямого выхода с RELAY нет)
r = api("/panel/api/xray/", form={})
o = r["obj"]
o = json.loads(o) if isinstance(o, str) else o
xs = o["xraySetting"]
xs = json.loads(xs) if isinstance(xs, str) else xs
rules = xs.setdefault("routing", {}).setdefault("rules", [])
rule = {"type": "field", "inboundTag": [users_tag], "outboundTag": "r-tunnel"}
if rule not in rules:
    idx = 0
    for i, x in enumerate(rules):
        if x.get("outboundTag") in ("api", "blocked"):
            idx = i + 1
    rules.insert(idx, rule)
    r = api("/panel/api/xray/update", form={"xraySetting": json.dumps(xs), "outboundTestUrl": "https://www.google.com/generate_204"})
    if not r.get("success"):
        sys.exit("не удалось сохранить маршрутизацию: %s" % r.get("msg"))

print(json.dumps({"user_id": user_id, "sub_id": sub_id, "tunnel_id": tunnel_id, "tunnel_obfs": 1 if tunnel_obfs else 0}))
PYEOF

  # RELAY: случайный набор «живых» эндпоинтов сайта (создаётся только при установке)
  cat > "$D/site-endpoints.py" <<'PYEOF'
import json, os, random, secrets
POOL = [
    # Health — состояние приложения
    ("/health", "health_json"),
    ("/healthz", "text_ok"),
    ("/livez", "text_ok"),
    ("/readyz", "text_ok"),
    ("/live", "text_ok"),
    ("/api/health", "health_json"),
    ("/api/v1/health", "health_json"),
    ("/api/v2/health", "health_json"),
    ("/v1/health", "health_json"),
    ("/service/health", "health_json"),
    ("/api/ready", "ready_json"),
    ("/api/v1/ready", "ready_json"),
    ("/api/live", "ready_json"),

    # Status — состояние компонентов
    ("/status", "status_html"),
    ("/status/summary", "status_html"),
    ("/api/status", "status_json"),
    ("/api/v1/status", "status_json"),
    ("/api/v2/status", "status_json"),
    ("/v1/status", "status_json"),
    ("/service/status", "status_json"),

    # Ping — проверка доступности
    ("/ping", "text_pong"),
    ("/api/ping", "ping_json"),
    ("/api/v1/ping", "ping_json"),
    ("/api/v2/ping", "ping_json"),
    ("/v1/ping", "ping_json"),

    # Version / Build — сведения о версии
    ("/version", "version_json"),
    ("/api/version", "version_json"),
    ("/api/v1/version", "version_json"),
    ("/api/v2/version", "version_json"),
    ("/v1/version", "version_json"),
    ("/build", "version_json"),
    ("/api/build", "version_json"),

    # Info — сведения о приложении
    ("/info", "info_json"),
    ("/api/info", "info_json"),
    ("/api/v1/info", "info_json"),
    ("/v1/info", "info_json"),

    # Uptime — время работы
    ("/uptime", "uptime_json"),
    ("/api/uptime", "uptime_json"),
    ("/v1/uptime", "uptime_json"),

    # Metrics — метрики приложения
    ("/metrics", "metrics_text"),
    ("/metrics/prometheus", "metrics_text"),
    ("/api/metrics", "metrics_text"),
    ("/api/v1/metrics", "metrics_text"),

    # Стандартные служебные файлы
    ("/robots.txt", "robots"),
    ("/.well-known/security.txt", "security"),
]
rnd = random.SystemRandom()
while True:
    pick = rnd.sample(POOL, rnd.randint(2, 5))
    if len({k for _, k in pick}) >= 2:   # разные форматы ответов
        break
eps = [{"path": p, "kind": k, "id": secrets.token_hex(6)} for p, k in pick]
json.dump(eps, open("/etc/chain-site.endpoints", "w"))
os.chmod("/etc/chain-site.endpoints", 0o644)
print(", ".join(p for p, _ in pick))
PYEOF

  # BACKEND: мост Xray (обратный туннель к RELAY)
  cat > "$D/bridge-install.sh" <<'EOF'
set -Eeuo pipefail
RELAY="$1"; DOMAIN="$2"; TPATH="$3"; TUUID="$4"; VPATH="${5:-}"; TOBFS="${6:-0}"; XRAYV="${7:-}"; TCONN="${8:-8}"; TROT="${9:-}"
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a
case "$(uname -m)" in
  x86_64 | amd64) ARCH=64 ;;
  aarch64 | arm64) ARCH=arm64-v8a ;;
  *) echo "неподдерживаемая архитектура: $(uname -m)" >&2; exit 1 ;;
esac
need=()
for c in curl unzip python3 sha256sum; do command -v "$c" >/dev/null 2>&1 || need+=("$c"); done
if [ ${#need[@]} -gt 0 ]; then
  apt-get -o DPkg::Lock::Timeout=300 update -qq
  apt-get -o DPkg::Lock::Timeout=300 install -y curl unzip python3 coreutils ca-certificates
fi
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
if [ -n "$XRAYV" ]; then URL="https://github.com/XTLS/Xray-core/releases/download/v${XRAYV#v}/Xray-linux-$ARCH.zip"; else URL="https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-$ARCH.zip"; fi
curl -fsSL --retry 3 -o "$tmp/x.zip" "$URL"
curl -fsSL --retry 3 -o "$tmp/x.dgst" "$URL.dgst"
want=$(sed -n 's/^SHA2-256= *//p' "$tmp/x.dgst" | head -n1 | tr -d '[:space:]')
have=$(sha256sum "$tmp/x.zip" | awk '{ print $1 }')
[ -n "$want" ] && [ "$want" = "$have" ] || { echo "контрольная сумма Xray не совпала" >&2; exit 1; }
unzip -oq "$tmp/x.zip" xray -d "$tmp"
install -m 755 "$tmp/xray" /usr/local/bin/chain-xray
id chainbridge >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin chainbridge
mkdir -p /etc/chain-bridge
python3 - "$RELAY" "$DOMAIN" "$TPATH" "$TUUID" "$TOBFS" "$TCONN" "$TROT" <<'PY'
import json, re, subprocess, sys
relay, domain, tpath, tuuid, tobfs, tconn, trot = sys.argv[1:8]
# xmux моста: keepalive и лимит TCP-соединений. Без maxConnections Xray открывает соединения по числу параллельных потоков (их набегало 20 и более),
# а на одном ядре и пути с потерями много малозагруженных соединений хуже нескольких «прогретых»; 0 — не ограничивать
bridge_xmux = {"hKeepAlivePeriod": 15}
if tconn.isdigit() and int(tconn) > 0: bridge_xmux["maxConnections"] = int(tconn)
# срок жизни соединения моста: по его истечении соединению не назначаются новые запросы, а закрывается оно после последнего идущего
# (идущие загрузки не обрываются); случайный срок из диапазона убирает ровный ритм. Без этого поля при заданных maxConnections/hKeepAlivePeriod
# соединения моста живут бессрочно. Пустое значение или 0 — не задавать
if trot and trot != "0":
    bridge_xmux["hMaxReusableSecs"] = int(trot) if trot.isdigit() else trot
cfg = {
    "log": {"loglevel": "warning", "access": "none"},
    "outbounds": [
        {"tag": "tunnel", "protocol": "vless",
         "settings": {"address": relay, "port": 443, "id": tuuid, "encryption": "none", "reverse": {"tag": "r-in"}},
         "streamSettings": {"network": "xhttp", "security": "tls",
                            "tlsSettings": {"serverName": domain, "fingerprint": "chrome", "alpn": ["h2"]},
                            "xhttpSettings": {"host": domain, "path": "/" + tpath + "/", "mode": "stream-up", "xPaddingBytes": "100-1000",
                                            # keepalive HTTP/2 (PING раз в ~15 с): без него молча умершее соединение мост замечает только через минуты
                                            "xmux": bridge_xmux}}},
        # ВАЖНО: без явных finalRules Xray блокирует весь трафик reverse-моста (vless-reverse) на 30–90 с.
        # geoip:private не используем — ему нужен geoip.dat, а на BACKEND ставится только бинарник xray.
        {"tag": "direct", "protocol": "freedom",
         "settings": {"finalRules": [
             {"action": "block", "ip": ["0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
                                        "172.16.0.0/12", "192.0.0.0/24", "192.168.0.0/16", "198.18.0.0/15",
                                        "224.0.0.0/4", "240.0.0.0/4", "::1/128", "fc00::/7", "fe80::/10", "ff00::/8"]},
             {"action": "allow"}]}},
    ],
    "routing": {"rules": [{"type": "field", "inboundTag": ["r-in"], "outboundTag": "direct"}]},
}
if tobfs == "1":   # те же параметры padding, что на инбаунде туннеля у RELAY
    cfg["outbounds"][0]["streamSettings"]["xhttpSettings"].update(
        {"xPaddingObfsMode": True, "xPaddingKey": "_dc", "xPaddingHeader": "X-Cache", "xPaddingMethod": "tokenish"})
# свои публичные адреса BACKEND — в список запретов выхода (через туннель нельзя обращаться к самому серверу по его внешнему IP)
own = []
for fam, flag, plen in (("inet", "-4", 32), ("inet6", "-6", 128)):
    out = subprocess.run(["ip", "-o", flag, "addr", "show", "scope", "global"], capture_output=True, text=True).stdout
    own += ["%s/%d" % (m.group(1), plen) for m in re.finditer(r"\b%s\s+([0-9a-fA-F:.]+)/\d+" % fam, out)]
cfg["outbounds"][1]["settings"]["finalRules"][0]["ip"] += own
# буфер соединения Xray (по умолчанию 512 КБ на соединение в каждую сторону): на малой ОЗУ меньше, см. relay-harden.py
try:
    mem_mb = int([l for l in open("/proc/meminfo") if l.startswith("MemTotal:")][0].split()[1]) // 1024
except Exception:
    mem_mb = 0
buf = 128 if 0 < mem_mb <= 1536 else (256 if 0 < mem_mb <= 4096 else 0)
if buf:
    cfg["policy"] = {"levels": {"0": {"bufferSize": buf}}}
json.dump(cfg, open("/etc/chain-bridge/config.json", "w"), indent=2)
PY
chown -R root:chainbridge /etc/chain-bridge
chmod 750 /etc/chain-bridge; chmod 640 /etc/chain-bridge/config.json
/usr/local/bin/chain-xray run -test -c /etc/chain-bridge/config.json
# параметры синхронизации версии Xray с RELAY
cat > /etc/chain-bridge/sync.conf <<EOT
RELAY_IP=$RELAY
DOMAIN=$DOMAIN
VPATH=$VPATH
EOT
chmod 600 /etc/chain-bridge/sync.conf
cat > /etc/systemd/system/chain-bridge.service <<'EOT'
[Unit]
Description=chain bridge (Xray reverse tunnel to RELAY)
After=network-online.target
Wants=network-online.target

[Service]
User=chainbridge
Group=chainbridge
ExecStart=/usr/local/bin/chain-xray run -c /etc/chain-bridge/config.json
Restart=always
RestartSec=3
LimitNOFILE=65535
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
CapabilityBoundingSet=
AmbientCapabilities=

[Install]
WantedBy=multi-user.target
EOT
systemctl disable --now chain-update-bridge.timer >/dev/null 2>&1 || true
rm -f /etc/systemd/system/chain-update-bridge.service /etc/systemd/system/chain-update-bridge.timer /etc/chain-bridge/autosync
systemctl daemon-reload
systemctl enable chain-bridge >/dev/null 2>&1
systemctl restart chain-bridge
sleep 3
systemctl is-active --quiet chain-bridge
EOF

  # RELAY: chain-health (состояние цепочки, счётчик соединений, перезапуск моста по SSH-ключу), автотест после перезагрузки, проверка сертификата; убирает путь /health, чинит путь версии Xray
  cat > "$D/health-relay.sh" <<'__CHAIN_EOF__'
set -Eeuo pipefail
VPATH="${1:?не передан секретный путь версии}"
F=/etc/nginx/sites-available/xpn.conf
[ -f "$F" ] || { echo "нет $F: сначала настройте канал" >&2; exit 1; }
mkdir -p /var/lib/chain
cat > /usr/local/bin/chain-health <<'EOT_H'
#!/bin/bash
# chain-health — состояние цепочки на RELAY (запускается таймером chain-health.timer раз в 30 с).
# Пишет /var/lib/chain/health (соединения моста, сквозная проверка), считает новые соединения в минуту (nginx stub_status, без адресов клиентов),
# записывает сбои в /var/log/chain-incidents.log и, если мост пропал, просит BACKEND перезапустить его по SSH
# (отдельный ключ /root/.ssh/chain-restart; на BACKEND он разрешает только одну команду — перезапуск моста).
#   chain-health          обновить состояние
#   chain-health --show   показать состояние (его выводит и chain-status)
# Адаптивность: при высокой нагрузке (передача данных, ЦПУ, ОЗУ) сторож не рвёт соединения. Сквозная проверка откладывается и сбоем не считается,
# перезапуск моста откладывается. Скорость ограничивается (fq maxrate на основном интерфейсе) только в двух случаях: угроза самой службе (ОЗУ почти кончилась,
# процессор не успевает даже служебные задачи) или устойчивые TCP-повторы на исходящих потоках. Ограничение по повторам пробное: оно остаётся, только если повторы
# снизились, а скорость не просела. Любое ограничение ограничено по времени и после снятия выдерживает паузу: застрять на сниженной скорости оно не может.
H=${CHAIN_HEALTH_FILE:-/var/lib/chain/health}
ST=${CHAIN_HEALTH_STATE:-/var/lib/chain/state}
MET=${CHAIN_HEALTH_METRICS:-/var/lib/chain/metrics}
conf=${CHAIN_SETUP_CONF:-/root/.chain-setup.conf}
now=${CHAIN_HEALTH_NOW:-$(date +%s)}
RKEY=${CHAIN_RESTART_KEY:-/root/.ssh/chain-restart}
STATUS_URL=${CHAIN_STATUS_URL:-http://127.0.0.1:21480/nginx_status}
get() { sed -n "s/^$1=//p" "$conf" 2>/dev/null | head -n1; }
kv() { sed -n "s/^$1=//p" "$H" 2>/dev/null | head -n1; }
sv() { sed -n "s/^$1=//p" "$ST" 2>/dev/null | head -n1; }
setst() { { grep -v "^$1=" "$ST" 2>/dev/null || true; printf '%s=%s\n' "$1" "$2"; } > "$ST.tmp" && mv -f "$ST.tmp" "$ST"; }
inc() { /usr/local/bin/chain-incident "$@" >/dev/null 2>&1 || true; }
MARK=${CHAIN_MARKER_FILE:-/root/.chain-setup.installed}
GOV_MIN_TX=25          # Мбит/с: аварийное ограничение (ОЗУ, ЦПУ) включается, только если исходящего трафика не меньше
GOV_MIN_BUDGET=40      # Мбит/с: общий бюджет аварийного ограничения ниже не опускается
GOV_MIN_FLOW=8         # Мбит/с: потолок на один поток ниже не опускается (в потоке моста идут сразу несколько загрузок)
GOV_SOFT_PCT=80        # аварийный уровень 1: бюджет — доля недавнего пика исходящей скорости, %
GOV_HARD_PCT=55        # аварийный уровень 2 (только при остатке ОЗУ меньше 60 МБ): то же, %
GOV_MAX_LVL=2          # уровней аварийного ограничения: 1 — мягкое, 2 — жёсткое
GOV_MAX_SECS=240       # аварийное ограничение держится не дольше этого времени подряд, с
GOV_COOLDOWN=900       # пауза после снятия по времени, с (не действует при остатке ОЗУ меньше 60 МБ)
GOV_NET_ON=0           # 1 — включить пробное ограничение по повторам TCP; выключено: при BBR повторы от 3% — обычное дело, проба срабатывала в начале каждой загрузки
GOV_NET_MIN_TX=20      # Мбит/с: пробное ограничение включается, только если исходящего трафика не меньше (ниже потолок в 20 Мбит/с ничего не меняет)
GOV_NET_PCT=85         # бюджет пробы: доля недавнего пика исходящей скорости, %
GOV_NET_FLOOR_PCT=60   # ...но не ниже этой доли пика, %: ограничение не может превратиться в провал скорости
GOV_NET_MAX_SECS=600   # проба держится не дольше этого времени, с; затем пауза GOV_NET_PAUSE и новая проба, если повторы вернулись
GOV_NET_PAUSE=300      # пауза после снятия пробы по времени, с
GOV_NET_COOLDOWN=900   # если проба не помогла (повторы не снизились или скорость просела), следующая не раньше, чем через столько секунд
GOVF=${CHAIN_GOV_FILE:-/run/chain-governor}   # состояние регулятора: в /run, после перезагрузки ограничения нет и состояние сбрасывается само
gget() { sed -n "s/^$1=//p" "$GOVF" 2>/dev/null | head -n1; }
gset() { { grep -v "^$1=" "$GOVF" 2>/dev/null || true; printf '%s=%s\n' "$1" "$2"; } > "$GOVF.tmp" && mv -f "$GOVF.tmp" "$GOVF"; }
mget() { sed -n "s/^$1=//p" "$MARK" 2>/dev/null | head -n1; }
mset() { [ -f "$MARK" ] || return 0; if grep -q "^$1=" "$MARK"; then sed -i "s|^$1=.*|$1=$2|" "$MARK"; else printf '%s=%s\n' "$1" "$2" >> "$MARK"; fi; }
if [ "${1:-}" = "--show" ]; then
  if [ ! -r "$H" ]; then echo "сторож:       данных нет (chain-health ещё не запускался)"; exit 0; fi
  checked_at=$(kv ts); bridge_conns=$(kv conns); e2e_state=$(kv e2e); e2e_at=$(kv e2e_ts); load_shown=$(kv load); [ "$(kv e2e_defer)" = 1 ] && e2e_state="$e2e_state, проверка отложена: идёт передача данных или высокая нагрузка"
  echo "сторож:       проверено $((now - ${checked_at:-0})) с назад; соединений моста: ${bridge_conns:-?}; сквозная проверка: ${e2e_state:-?} ($((now - ${e2e_at:-0})) с назад)"
  gov_level=$(kv gov); gov_level=${gov_level:-0}
  if [ "$gov_level" -gt 0 ] 2>/dev/null; then gtxt="ограничение скорости: уровень $gov_level, общий бюджет $(gget bud) Мбит/с, потолок на поток $(gget cap) Мбит/с, активных потоков $(gget na)"; else gtxt="ограничений нет"; fi
  echo "регулятор:    $gtxt; причина $(gget reason | grep . || echo нет), повторы TCP $(gget retrans_bp | awk '{printf "%.2f%%", $1/100}') за интервал; ЦПУ ${load_shown:-?}%, свободно ОЗУ $(kv mem) МБ, трафик $(kv rate) КБ/с"
  [ -s "$MET" ] && tail -n 20 "$MET" | awk '{s+=$3;n++;a=$4} END{if(n) printf "нагрузка:      новых соединений в минуту: %.1f (среднее за %d замеров), активных сейчас: %s\n", s/n, n, a}'
  relay_xray=$(mget XRAY_VERSION); peer_xray=$(mget PEER_XRAY_VERSION); peer_seen=$(mget PEER_XRAY_SEEN)
  if [ -n "$relay_xray" ] && [ -n "$peer_xray" ] && [ "$relay_xray" != "$peer_xray" ]; then
    peer_note=""; [[ "$peer_seen" =~ ^[0-9]+$ ]] && peer_note=" (проверено при запуске скрипта $(date -d "@$peer_seen" '+%F %H:%M'))"
    echo "Xray:         ▲ версии различаются: RELAY $relay_xray, BACKEND $peer_xray$peer_note; выберите «Обновить Xray» в меню скрипта"
  fi
  if [ -s /var/log/chain-incidents.log ]; then echo "сбои (3 последних, всё: chain-incident --show):"; tail -n 3 /var/log/chain-incidents.log | sed 's/^/  /'; else echo "сбои:         записей нет"; fi
  exit 0
fi
# плановые работы (обновление ratburrow): службы перезапускаются намеренно, сбой не записываем и мост не трогаем
MF=${CHAIN_MAINT_FILE:-/run/chain-maintenance}
if [ -e "$MF" ] && [ $((now - $(stat -c %Y "$MF" 2>/dev/null || echo 0))) -lt 1200 ]; then exit 0; fi
mkdir -p "$(dirname "$H")"
exec 9>"${CHAIN_HEALTH_LOCK:-/run/chain-health.lock}"; flock -n 9 || exit 0

# сквозная проверка: 0 — прошла, 1 — не прошла, 2 — нет условий (nginx/3x-ui не работают, нет данных)
e2e_probe() {
  local D xray tmp pid port=21483 code ip mt=${1:-12}
  D=$(get DOMAIN)
  xray=$(ls /usr/local/x-ui/bin/xray-linux-* 2>/dev/null | head -n1)
  [ -n "$D" ] && [ -x "$xray" ] || return 2
  systemctl is-active --quiet nginx && systemctl is-active --quiet x-ui || return 2
  ss -tlnH "( sport = :21443 )" 2>/dev/null | grep -q . || return 2
  tmp=$(mktemp -d)
  python3 - "$D" "$tmp/c.json" "$port" <<'PY' || { rm -rf "$tmp"; return 2; }
import json, sqlite3, sys
domain, out, port = sys.argv[1:4]
db = sqlite3.connect("/etc/x-ui/x-ui.db")
st, se = db.execute("select stream_settings, settings from inbounds where port = 21443 limit 1").fetchone()
xh = json.loads(st)["xhttpSettings"]
uid = json.loads(se)["clients"][0]["id"]
json.dump({"log": {"loglevel": "none"},
           "inbounds": [{"listen": "127.0.0.1", "port": int(port), "protocol": "socks", "settings": {"udp": False}}],
           "outbounds": [{"protocol": "vless", "settings": {"address": "127.0.0.1", "port": 443, "id": uid, "encryption": "none"},
                          "streamSettings": {"network": "xhttp", "security": "tls",
                                             "tlsSettings": {"serverName": domain, "fingerprint": "chrome", "alpn": ["h2"]},
                                             "xhttpSettings": xh}}]}, open(out, "w"))
PY
  "$xray" run -c "$tmp/c.json" >/dev/null 2>&1 </dev/null &
  pid=$!
  sleep 2
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time $mt -x "socks5h://127.0.0.1:$port" https://www.google.com/generate_204 2>/dev/null)
  ip=""
  [ "$code" = 204 ] || ip=$(curl -4 -s --max-time $mt -x "socks5h://127.0.0.1:$port" https://api.ipify.org 2>/dev/null | tr -d '[:space:]')
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; rm -rf "$tmp"
  [ "$code" = 204 ] || [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

# просим BACKEND перезапустить мост (ключ разрешает на BACKEND только эту команду); не чаще 4 раз в час
repair() {
  local ip port out rc n
  ip=$(get BACKEND_IP); port=$(get BACKEND_PORT)
  if systemctl cat chain-bridge >/dev/null 2>&1; then   # BACKEND на этом же сервере: перезапускаем напрямую
    systemctl restart chain-bridge; echo "$now" >> "$ST.repairs"; setst grace $((now + 180)); setst ef 0
    inc "мост" "мост перезапущен на этом сервере" "причина: $1"; return 0
  fi
  n=$(awk -v t="$now" '$1 > t-3600' "$ST.repairs" 2>/dev/null | wc -l)
  if [ "$n" -ge 4 ]; then inc "мост" "автоперезапуск моста пропущен" "уже было 4 перезапуска за последний час"; setst grace $((now + 600)); return 0; fi
  if [ -z "$ip" ] || [ ! -r "$RKEY" ]; then inc "мост" "перезапуск моста невозможен" "нет адреса BACKEND в настройках или ключа $RKEY"; setst grace $((now + 900)); return 0; fi
  rc=0; out=$(timeout 30 ssh -i "$RKEY" -p "${port:-22}" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10 "root@$ip" "$1" 2>&1) || rc=$?
  echo "$now" >> "$ST.repairs"; tail -n 20 "$ST.repairs" > "$ST.repairs.tmp" && mv -f "$ST.repairs.tmp" "$ST.repairs"
  setst grace $((now + 180))
  if [ "$rc" -eq 0 ]; then
    inc "мост" "RELAY попросил BACKEND перезапустить мост" "причина: $1"
    setst ef 0
  else
    inc "мост" "не удалось перезапустить мост по SSH" "ssh завершился с кодом $rc: $(printf '%s' "$out" | tail -n 1 | cut -c1-160)"
  fi
}

# службы RELAY
for s in nginx x-ui; do
  if systemctl is-active --quiet "$s"; then
    if [ "$(sv "svc_$s")" = fail ]; then inc --ok "$s" "служба снова работает"; setst "svc_$s" ok; fi
  else
    setst "svc_$s" fail
    inc "$s" "служба не работает" "systemctl is-active: $(systemctl is-active "$s" 2>&1 | head -n1)"
  fi
done

# соединения моста
conns=$(ss -tnH state established "( sport = :21444 )" 2>/dev/null | wc -l)
cf=$(sv cf); cf=${cf:-0}
if [ "$conns" -ge 1 ]; then
  [ "$cf" -ge 2 ] && inc --ok "мост" "мост снова подключён к RELAY"
  cf=0
else
  cf=$((cf + 1))
  [ "$cf" -ge 2 ] && inc "мост" "мост не подключён" "на туннельном пути нет соединений минуту и дольше"
fi
setst cf "$cf"

# ── адаптивный регулятор нагрузки ──
# Мерит нагрузку (ЦПУ, давление ЦПУ, свободная ОЗУ, трафик интерфейса) и долю повторов TCP. busy — занято: проверки откладываются, мост не перезапускается.
# Высокий ЦПУ на одном ядре во время передачи данных — норма, поэтому сам по себе скорость не режет. Ограничение — общий бюджет (Мбит/с), который делится между потоками
# по справедливости (max-min): поток, которому нужно меньше его доли, не ограничен вовсе, неиспользованное достаётся быстрым.
# Два вида ограничения, оба временные:
#   load — угроза службе: свободной ОЗУ меньше 100 МБ или ЦПУ занят так, что не успевают служебные задачи (нагрузка ≥ 400% и давление ≥ 80). Бюджет — 80% недавнего пика
#          (не ниже 40 Мбит/с); второй уровень (55%) только при остатке ОЗУ меньше 60 МБ; не дольше 4 минут подряд, затем пауза 15 минут.
#   tcp  — устойчивые повторы (≥ 3% по ВСЕМ потокам, два замера подряд) при исходящем трафике от 20 Мбит/с. Это проба: бюджет 85% скорости на момент включения (не ниже 60% пика);
#          через минуту повторы должны снизиться минимум на четверть, а скорость остаться не ниже 70% прежней. Не помогло — снимается, пауза 15 минут. Помогло — держится до 10 минут,
#          потом пауза и новая проба, если повторы вернулись. Ужесточения шагами нет.
# ── замер нагрузки и исходящего трафика ──
gov_dev=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1)
cpu_count=$(nproc 2>/dev/null || echo 1)
load1=$(cut -d' ' -f1 /proc/loadavg 2>/dev/null)
load_pct=$(awk -v l="${load1:-0}" -v n="${cpu_count:-1}" 'BEGIN{printf "%d", l*100/n}')
cpu_psi=$(awk '/^some/{for(i=1;i<=NF;i++) if($i ~ /^avg10=/){printf "%d", substr($i,7)}}' /proc/pressure/cpu 2>/dev/null); cpu_psi=${cpu_psi:-0}
mem_avail_mb=$(awk '/MemAvailable/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null); mem_avail_mb=${mem_avail_mb:-9999}
traffic_kbs=0; tx_mbit=0   # rate — трафик в обе стороны, КБ/с; txr — исходящий, Мбит/с
if [ -n "$gov_dev" ]; then
  dev_line=$(sed -n "s/^ *$gov_dev: *//p" /proc/net/dev 2>/dev/null | head -n1)
  dev_bytes=$(awk '{print $1+$9}' <<<"$dev_line"); dev_tx_bytes=$(awk '{print $9}' <<<"$dev_line")
  prev_dev_bytes=$(gget nb); prev_dev_ts=$(gget nb_ts); prev_tx_bytes=$(gget tb)
  if [[ "$dev_bytes" =~ ^[0-9]+$ ]] && [[ "$dev_tx_bytes" =~ ^[0-9]+$ ]]; then
    if [[ "$prev_dev_bytes" =~ ^[0-9]+$ ]] && [[ "$prev_tx_bytes" =~ ^[0-9]+$ ]] && [[ "$prev_dev_ts" =~ ^[0-9]+$ ]] && [ "$now" -gt "$prev_dev_ts" ] && [ "$dev_bytes" -ge "$prev_dev_bytes" ] && [ "$dev_tx_bytes" -ge "$prev_tx_bytes" ]; then
      traffic_kbs=$(( (dev_bytes - prev_dev_bytes) / (now - prev_dev_ts) / 1024 ))
      tx_mbit=$(( (dev_tx_bytes - prev_tx_bytes) * 8 / (now - prev_dev_ts) / 1000000 ))
    fi
    gset nb "$dev_bytes"; gset tb "$dev_tx_bytes"; gset nb_ts "$now"
  fi
fi
# ── доля повторов TCP ──
# Доля повторов по активным TCP-потокам RELAY: прирост retrans к data_segs_out по ВСЕМ потокам. Поток без поля retrans в ss считается с нулём повторов (ss выводит это поле только
# после первой повторной передачи): иначе чистые потоки выпадают из знаменателя и доля завышается (один поток с повторами из восьми давал 6% при реальных 0,04%).
# Адреса хранятся лишь в снимке /run и не попадают в журнал; при смене набора соединений берём только пары, видимые в обоих снимках.
gov_loss() {
  local snap="$GOVF.tcpflows" pts; pts=$(gget loss_ts); pts=${pts:-0}
  ss -tnHi state established '( sport = :443 )' 2>/dev/null | awk -v now="$now" -v pts="$pts" -v snap="$snap" '
    BEGIN {
      while ((getline ln < snap) > 0) { n = split(ln, a, " "); if (n >= 3) { prev[a[1]] = a[2] + 0; prevds[a[1]] = a[3] + 0 } }
      close(snap); dt = now - pts
    }
    /^(ESTAB|[0-9])/ { o = ($1 ~ /^ESTAB/) ? 1 : 0; key = $(3 + o) "|" $(4 + o); next }
    key != "" {
      ds = 0; rt = 0
      if (match($0, /data_segs_out:[0-9]+/)) ds = substr($0, RSTART + 14, RLENGTH - 14) + 0
      if (match($0, /retrans:[0-9]+\/[0-9]+/)) { split(substr($0, RSTART + 8, RLENGTH - 8), rr, "/"); rt = rr[2] + 0 }
      cur[key] = rt; curds[key] = ds; key = ""
    }
    END {
      dr = 0; dseg = 0
      for (k in cur) {
        print k, cur[k], curds[k] > snap
        if ((k in prev) && (k in prevds) && dt > 0 && dt <= 120 && cur[k] >= prev[k] && curds[k] >= prevds[k]) { dr += cur[k] - prev[k]; dseg += curds[k] - prevds[k] }
      }
      close(snap)
      if (dseg > 0) printf "%d\n", dr * 10000 / dseg; else print 0
    }'
  gset loss_ts "$now"
}
# ── сигналы: пик, повторы, аварийная нагрузка ──
# недавний пик исходящей скорости (убывает на 3% за замер, полураспад ≈ 11 мин): от него считаются бюджеты и нижние пределы
peak_tx=$(gget peak); [[ "$peak_tx" =~ ^[0-9]+$ ]] || peak_tx=0
peak_decayed=$(( peak_tx * 97 / 100 ))
if [ "$tx_mbit" -ge "$peak_decayed" ]; then peak_tx=$tx_mbit; else peak_tx=$peak_decayed; fi
gset peak "$peak_tx"
retrans_bp=$(gov_loss); retrans_bp=${retrans_bp:-0}; gset retrans_bp "$retrans_bp"
loss_samples=$(gget nco); [[ "$loss_samples" =~ ^[0-9]+$ ]] || loss_samples=0
if [ "$tx_mbit" -ge "$GOV_NET_MIN_TX" ] && [ "$retrans_bp" -ge 300 ]; then loss_samples=$((loss_samples + 1)); else loss_samples=0; fi
gset nco "$loss_samples"
loss_over=0; [ "$GOV_NET_ON" = 1 ] && [ "$loss_samples" -ge 2 ] && loss_over=1
emergency=0; critical=0
if [ "$mem_avail_mb" -lt 100 ] || { [ "$load_pct" -ge 400 ] && [ "$cpu_psi" -ge 80 ]; }; then emergency=1; fi
if [ "$mem_avail_mb" -lt 60 ]; then critical=1; emergency=1; fi
overloaded=0; busy=0
if [ "$emergency" = 1 ] || [ "$loss_over" = 1 ]; then overloaded=1; fi
if [ "$overloaded" = 1 ] || [ "$load_pct" -ge 80 ] || [ "$cpu_psi" -ge 25 ] || [ "$mem_avail_mb" -lt 200 ] || [ "$traffic_kbs" -ge 100 ]; then busy=1; fi

# потолок скорости на каждый поток на основном интерфейсе: fq maxrate. Соединения не рвутся: TCP сам подстраивается, давление идёт до отправителя
gov_apply() {   # gov_apply МБИТ_С (0 — снять)
  command -v tc >/dev/null 2>&1 && [ -n "$gov_dev" ] || return 0
  if [ "$1" -eq 0 ]; then
    if [ -x /usr/local/sbin/rb-net-tune ]; then /usr/local/sbin/rb-net-tune fq >/dev/null 2>&1; else tc qdisc replace dev "$gov_dev" root fq 2>/dev/null; fi
  elif tc qdisc show dev "$gov_dev" 2>/dev/null | grep -q '^qdisc mq '; then
    for c in $(tc qdisc show dev "$gov_dev" 2>/dev/null | awk '$4 == "parent" { print $5 }'); do tc qdisc replace dev "$gov_dev" parent "$c" fq maxrate "${1}mbit" 2>/dev/null; done
  else
    tc qdisc replace dev "$gov_dev" root fq maxrate "${1}mbit" 2>/dev/null
  fi
  return 0
}
# скорости активных потоков порта 443 за прошедший интервал, Мбит/с (по строке на поток); снимок счётчиков — в /run, без адресов в журналах
gov_flows() {
  local snap="$GOVF.flows" pts; pts=$(gget fl_ts); pts=${pts:-0}
  ss -tnHi state established '( sport = :443 )' 2>/dev/null | awk -v now="$now" -v pts="$pts" -v snap="$snap" '
    BEGIN { while ((getline ln < snap) > 0) { if (split(ln, a, " ") >= 2) prev[a[1]] = a[2] } close(snap); dt = now - pts }
    /^(ESTAB|[0-9])/ { o = ($1 ~ /^ESTAB/) ? 1 : 0; key = $(3 + o) "|" $(4 + o); next }
    key != "" && match($0, /bytes_sent:[0-9]+/) { cur[key] = substr($0, RSTART + 11, RLENGTH - 11) + 0; key = ""; next }
    key != "" && match($0, /bytes_acked:[0-9]+/) { cur[key] = substr($0, RSTART + 12, RLENGTH - 12) + 0; key = ""; next }
    END {
      for (k in cur) {
        print k, cur[k] > snap
        if ((k in prev) && dt > 0 && dt <= 120 && cur[k] >= prev[k]) { r = (cur[k] - prev[k]) * 8 / dt / 1000000; if (r >= 0.3) printf "%.2f\n", r }
      }
      close(snap)
    }'
  gset fl_ts "$now"
}
# потолок на поток по бюджету и спросу активных потоков (max-min): gov_cap БЮДЖЕТ ПРЕЖНИЙ_ПОТОЛОК, скорости потоков — на stdin
gov_cap() {
  local min_flow="${3:-$GOV_MIN_FLOW}"
  grep . | sort -g | awk -v B="$1" -v P="${2:-0}" -v M="$min_flow" '
    { r[NR] = $1 + 0 }
    END {
      c = B; rem = B
      for (i = 1; i <= NR; i++) {
        d = r[i]; if (P > 0 && d >= 0.85 * P) d = 1e9      # поток упирался в прежний потолок: его спрос неизвестен, считаем неограниченным
        sh = rem / (NR - i + 1)
        if (d <= sh) rem -= d; else { c = sh; break }
      }
      if (c < M) c = M
      printf "%d\n", c + 0.5
    }'
  return 0
}
# ── решение: состояние читается из /run, затем один шаг автомата ──
# Состояние: lvl — уровень (0 — ограничения нет), reason — вид (load | tcp), ts — момент включения, cool — не включать до этого времени, cap — потолок на поток, Мбит/с,
# bud0 — база бюджета, calm и oc — замеров подряд без давления и с давлением, base_r, base_t, chk — повторы и скорость на момент пробы и итог проверки эффекта.
gov_level=$(gget lvl); calm_samples=$(gget calm); emerg_samples=$(gget oc); engaged_at=$(gget ts); budget_base=$(gget bud0); flow_cap=$(gget cap); cooldown_until=$(gget cool)
gov_kind=$(gget reason); base_retrans=$(gget base_r); base_tx=$(gget base_t); effect_checked=$(gget chk)
[[ "$gov_level" =~ ^[0-9]+$ ]] || gov_level=0; [ "$gov_level" -le "$GOV_MAX_LVL" ] || gov_level=$GOV_MAX_LVL   # уровень вне диапазона не обнуляем: потолок снимется обычным порядком
[[ "$calm_samples" =~ ^[0-9]+$ ]] || calm_samples=0; [[ "$emerg_samples" =~ ^[0-9]+$ ]] || emerg_samples=0; [[ "$engaged_at" =~ ^[0-9]+$ ]] || engaged_at=0
[[ "$budget_base" =~ ^[0-9]+$ ]] || budget_base=0; [[ "$flow_cap" =~ ^[0-9]+$ ]] || flow_cap=0; [[ "$cooldown_until" =~ ^[0-9]+$ ]] || cooldown_until=0
[[ "$base_retrans" =~ ^[0-9]+$ ]] || base_retrans=0; [[ "$base_tx" =~ ^[0-9]+$ ]] || base_tx=0; [[ "$effect_checked" =~ ^[0-9]+$ ]] || effect_checked=0
[ "$gov_kind" = tcp ] || gov_kind=load
# потолок остался без уровня (сбой, прежняя версия): снимаем
if [ "$gov_level" -eq 0 ] && [ "$flow_cap" -gt 0 ]; then gov_apply 0; gset cap 0; gset bud 0; flow_cap=0; fi
wanted_level=0; [ "$emergency" = 1 ] && wanted_level=1; [ "$critical" = 1 ] && wanted_level=2
if [ "$emergency" = 1 ]; then emerg_samples=$((emerg_samples + 1)); calm_samples=0; else emerg_samples=0; calm_samples=$((calm_samples + 1)); fi
new_level=$gov_level; new_kind=$gov_kind; release_cause=""; held_secs=$((now - engaged_at))
if [ "$gov_level" -eq 0 ]; then
  if [ "$wanted_level" -gt 0 ] && { [ "$emerg_samples" -ge 2 ] || [ "$wanted_level" -eq 2 ]; } && { [ "$wanted_level" -eq 2 ] || { [ "$now" -ge "$cooldown_until" ] && [ "$tx_mbit" -ge "$GOV_MIN_TX" ]; }; }; then
    # аварийное: давление держится минимум два замера (≈1 мин); остаток ОЗУ меньше 60 МБ — сразу, без паузы и порога скорости
    new_level=$wanted_level; new_kind=load; engaged_at=$now; budget_base=$peak_tx; [ "$tx_mbit" -le "$budget_base" ] || budget_base=$tx_mbit
  elif [ "$loss_over" = 1 ] && [ "$now" -ge "$cooldown_until" ]; then
    # пробное ограничение по повторам (txr уже не меньше GOV_NET_MIN_TX: иначе nco не растёт)
    new_level=1; new_kind=tcp; engaged_at=$now; budget_base=$peak_tx; [ "$tx_mbit" -le "$budget_base" ] || budget_base=$tx_mbit; base_retrans=$retrans_bp; base_tx=$budget_base; effect_checked=0
  fi
elif [ "$gov_kind" = tcp ]; then
  if [ "$wanted_level" -gt 0 ] && [ "$emerg_samples" -ge 2 ]; then
    new_level=$wanted_level; new_kind=load; engaged_at=$now; budget_base=$peak_tx; [ "$tx_mbit" -le "$budget_base" ] || budget_base=$tx_mbit   # угроза службе важнее пробы
  elif [ "$effect_checked" = 0 ] && [ "$held_secs" -ge 60 ]; then
    # проверка эффекта: повторы снизились минимум на четверть, скорость не ниже 70% прежней
    if [ $((retrans_bp * 100)) -le $((base_retrans * 75)) ] && [ $((tx_mbit * 100)) -ge $((base_tx * 70)) ]; then effect_checked=1
    else new_level=0; release_cause=useless; cooldown_until=$((now + GOV_NET_COOLDOWN)); fi
  elif [ "$held_secs" -ge "$GOV_NET_MAX_SECS" ]; then new_level=0; release_cause=time; cooldown_until=$((now + GOV_NET_PAUSE)); fi
else
  if [ "$held_secs" -ge "$GOV_MAX_SECS" ]; then new_level=0; release_cause=time; cooldown_until=$((now + GOV_COOLDOWN))
  elif [ "$wanted_level" -gt "$gov_level" ]; then new_level=$wanted_level
  elif [ "$calm_samples" -ge 2 ]; then new_level=$((gov_level - 1)); calm_samples=0; release_cause=calm; fi   # давление спало ≈ на минуту: снимаем по шагу
fi
gset calm "$calm_samples"; gset oc "$emerg_samples"; gset cool "$cooldown_until"; gset ts "$engaged_at"; gset bud0 "$budget_base"; gset base_r "$base_retrans"; gset base_t "$base_tx"; gset chk "$effect_checked"
# ── применение потолка ──
flow_rates=""; active_flows=0; budget=0; new_flow_cap=0
if [ "$overloaded" = 1 ] || [ "$new_level" -gt 0 ]; then
  flow_rates=$(gov_flows); active_flows=$(printf '%s\n' "$flow_rates" | grep -c . || true)
elif [ -e "$GOVF.flows" ]; then rm -f "$GOVF.flows"; gset fl_ts 0; fi
if [ "$new_level" -gt 0 ]; then
  if [ "$new_kind" = tcp ]; then
    budget=$(( budget_base * GOV_NET_PCT / 100 )); budget_floor=$(( peak_tx * GOV_NET_FLOOR_PCT / 100 )); [ "$budget_floor" -ge 20 ] || budget_floor=20
    [ "$budget" -ge "$budget_floor" ] || budget=$budget_floor
  else
    budget_pct=$GOV_SOFT_PCT; [ "$new_level" -ge 2 ] && budget_pct=$GOV_HARD_PCT
    budget=$(( budget_base * budget_pct / 100 )); [ "$budget" -ge "$GOV_MIN_BUDGET" ] || budget=$GOV_MIN_BUDGET
  fi
  new_flow_cap=$(printf '%s\n' "$flow_rates" | gov_cap "$budget" "$flow_cap" "$GOV_MIN_FLOW")
  cap_changed=0
  { [ "$new_level" != "$gov_level" ] || [ "$new_kind" != "$gov_kind" ] || [ "$flow_cap" -eq 0 ]; } && cap_changed=1
  if [ "$cap_changed" = 0 ] && awk -v a="$new_flow_cap" -v b="$flow_cap" 'BEGIN { d = a - b; if (d < 0) d = -d; exit !(d * 100 >= b * 15) }'; then cap_changed=1; fi   # потолок перенастраивается, если сдвинулся на 15% и больше
  if [ "$cap_changed" = 1 ]; then gov_apply "$new_flow_cap"; gset cap "$new_flow_cap"; flow_cap=$new_flow_cap; fi
  gset bud "$budget"; gset na "$active_flows"; gset reason "$new_kind"
fi
# ── журнал событий и снятие ограничения ──
if [ "$new_level" != "$gov_level" ] || [ "$new_kind" != "$gov_kind" ]; then
  gset lvl "$new_level"
  if [ "$new_level" -gt "$gov_level" ] || { [ "$new_level" -gt 0 ] && [ "$new_kind" != "$gov_kind" ]; }; then
    inc --info "нагрузка" "ограничение скорости: уровень $new_level, причина $new_kind, повторы TCP ${retrans_bp} bp, бюджет ${budget} Мбит/с, потолок на поток ${new_flow_cap} Мбит/с (активных потоков: $active_flows); ЦПУ ${load_pct}%, свободно ОЗУ ${mem_avail_mb} МБ, исходящий трафик ${tx_mbit} Мбит/с; соединения не обрываются"
  elif [ "$new_level" -eq 0 ]; then
    gov_apply 0; gset cap 0; gset bud 0; gset reason ""; flow_cap=0
    case "$release_cause" in
      useless) inc --info "нагрузка" "ограничение скорости не помогло (повторы не снизились или скорость просела): снято, пауза ${GOV_NET_COOLDOWN} с; причина не в скорости RELAY" ;;
      time) inc --info "нагрузка" "ограничение скорости снято по времени, пауза до следующей пробы" ;;
      *) inc --ok "нагрузка" "нагрузка спала, ограничение скорости снято" ;;
    esac
  fi
  gov_level=$new_level
fi

# сквозная проверка (не чаще раза в 2 мин и только при подключённом мосте).
# Под нагрузкой (идёт передача данных, высокая загрузка или мало ОЗУ) проверка откладывается и сбоем не считается: запрос проверки конкурирует
# с трафиком и под нагрузкой срабатывал бы ложно: мост перезапускался бы и обрывал идущие загрузки. Отложение — не дольше 30 минут.
# Провал проверки повторяется с увеличенным таймаутом, прежде чем считаться сбоем.
e2e=$(kv e2e); e2e_ts=$(kv e2e_ts); e2e=${e2e:-unknown}; e2e_ts=${e2e_ts:-0}
[[ "$e2e_ts" =~ ^[0-9]+$ ]] || e2e_ts=0
ef=$(sv ef); ef=${ef:-0}
defer=0
if [ "$conns" -ge 1 ] && { [ "${CHAIN_HEALTH_FORCE_E2E:-0}" = 1 ] || [ $((now - e2e_ts)) -ge 120 ]; }; then
  if [ "${CHAIN_HEALTH_FORCE_E2E:-0}" != 1 ] && [ "$busy" = 1 ] && [ $((now - e2e_ts)) -lt 1800 ]; then
    defer=1
  else
    rc=0; e2e_probe 15 || rc=$?
    if [ "$rc" -eq 1 ]; then rc=0; sleep 5; e2e_probe 30 || rc=$?; fi
    case $rc in 0) e2e=ok ;; 1) e2e=fail ;; *) e2e=unknown ;; esac
    e2e_ts=$now
    if [ "$e2e" = fail ]; then
      ef=$((ef + 1))
      [ "$ef" -eq 1 ] && setst ef_first "$now"
      # состояние на момент сбоя: по нему потом видно, где порвалось (мост, служба, нагрузка, сеть до BACKEND)
      fctx="соединений моста: ${conns}; nginx: $(systemctl is-active nginx 2>&1 | head -n1); x-ui: $(systemctl is-active x-ui 2>&1 | head -n1); нагрузка: $(cut -d' ' -f1 /proc/loadavg 2>/dev/null); ЦПУ ${load_pct}%; трафик ${traffic_kbs} КБ/с; свободно ОЗУ: ${mem_avail_mb} МБ"
      fbip=$(sed -n 's/^BACKEND_IP=//p' /root/.chain-setup.conf 2>/dev/null | head -n1)
      if [ -n "$fbip" ]; then fping=$(ping -c 2 -W 1 -q "$fbip" 2>/dev/null | sed -n 's/.* \([0-9.]*\)% packet loss.*/\1/p' | head -n1); fctx="$fctx; ping BACKEND: потери ${fping:-нет ответа}%"; fi
      inc "цепочка" "сквозная проверка не прошла" "запрос клиент → nginx → мост → интернет не получил ответа (две попытки); на момент сбоя — $fctx"
    elif [ "$e2e" = ok ]; then
      [ "$ef" -ge 1 ] && inc --ok "цепочка" "сквозная проверка проходит"
      ef=0
    fi
    setst ef "$ef"
  fi
fi

# нагрузка: новые соединения в минуту (суммарно по nginx, без адресов клиентов)
stt=$(curl -s --max-time 3 "$STATUS_URL" 2>/dev/null || true)
acc=$(printf '%s\n' "$stt" | awk 'NR==3{print $1}'); act=$(printf '%s\n' "$stt" | awk '/Active connections/{print $3}')
if [[ "$acc" =~ ^[0-9]+$ ]]; then
  pa=$(sv acc); pt=$(sv acc_ts)
  if [[ "$pa" =~ ^[0-9]+$ ]] && [[ "$pt" =~ ^[0-9]+$ ]] && [ "$now" -gt "$pt" ] && [ "$acc" -ge "$pa" ]; then
    conn_rate=$(awk -v d=$((acc - pa)) -v s=$((now - pt)) 'BEGIN{printf "%.1f", d*60/s}')
    printf '%s %s %s %s\n' "$now" "$acc" "$conn_rate" "${act:-0}" >> "$MET"
    tail -n 240 "$MET" > "$MET.tmp" && mv -f "$MET.tmp" "$MET"
  fi
  setst acc "$acc"; setst acc_ts "$now"
fi

# перезапуск моста: нет соединений ~3 мин или три неудачные сквозные проверки подряд. Пока идёт передача данных или высокая нагрузка,
# перезапуск из-за проверки откладывается (до 15 минут с первого сбоя): он обрывает все идущие загрузки. «Нет соединений» откладыванию не подлежит.
grace=$(sv grace); grace=${grace:-0}; ef=$(sv ef); ef=${ef:-0}
need=""
[ "$cf" -ge 6 ] && need="no-bridge"
[ "$ef" -ge 3 ] && need=${need:-e2e-fail}
if [ "$need" = e2e-fail ] && [ "$conns" -ge 1 ] && [ "$busy" = 1 ]; then
  efirst=$(sv ef_first); [[ "$efirst" =~ ^[0-9]+$ ]] || efirst=$now
  if [ $((now - efirst)) -lt 900 ]; then
    if [ "$(sv repair_deferred)" != 1 ]; then
      inc --info "мост" "перезапуск моста отложен: идёт передача данных или высокая нагрузка (ЦПУ ${load_pct}%, трафик ${traffic_kbs} КБ/с); соединения не обрываются, проверка продолжается"
      setst repair_deferred 1
    fi
    need=""
  fi
fi
if [ -z "$need" ] && [ "$ef" -eq 0 ] && [ "$(sv repair_deferred)" = 1 ]; then setst repair_deferred 0; fi
if [ -n "$need" ] && [ "$now" -ge "$grace" ]; then setst repair_deferred 0; repair "$need"; fi

# версия Xray на RELAY: запоминается в метке установки (и при обновлении через панель 3x-ui — по смене файла)
xbin=""; for b in /usr/local/x-ui/bin/xray-linux-*; do case "$b" in *.prev) continue ;; esac; xbin=$b; break; done
if [ -x "$xbin" ]; then
  stamp=$(stat -c '%Y:%s' "$xbin" 2>/dev/null)
  if [ -n "$stamp" ] && [ "$stamp" != "$(sv xbin_stamp)" ]; then
    xv=$("$xbin" version 2>/dev/null | awk 'NR==1{print $2}')
    if [ -n "$xv" ]; then
      old=$(mget XRAY_VERSION)
      if [ "$xv" != "$old" ]; then
        mset XRAY_VERSION "$xv"; mset XRAY_UPDATED "$now"
        if [ -n "$old" ]; then
          mset XRAY_SOURCE external
          inc --info "Xray" "Xray на RELAY изменён: $old → $xv (обнаружено автоматически, например обновление через панель 3x-ui)"
        else
          mset XRAY_SOURCE detected
        fi
      fi
      setst xbin_stamp "$stamp"
    fi
  fi
fi


printf 'ts=%s\nconns=%s\ne2e=%s\ne2e_ts=%s\ne2e_defer=%s\nbusy=%s\ngov=%s\nload=%s\npsi=%s\nmem=%s\nrate=%s\n' "$now" "$conns" "$e2e" "$e2e_ts" "$defer" "$busy" "$gov_level" "$load_pct" "$cpu_psi" "$mem_avail_mb" "$traffic_kbs" > "$H.tmp" && mv -f "$H.tmp" "$H"
chmod 644 "$H"
EOT_H
chmod +x /usr/local/bin/chain-health

cat > /usr/local/bin/chain-certcheck <<'EOT_C'
#!/bin/bash
# chain-certcheck — раз в неделю: срок сертификата и пробное продление (certbot renew --dry-run). Результат — в журнал сбоев.
#   chain-certcheck          полная проверка
#   chain-certcheck --days   только сколько дней осталось
conf=${CHAIN_SETUP_CONF:-/root/.chain-setup.conf}
D=$(sed -n 's/^DOMAIN=//p' "$conf" 2>/dev/null | head -n1)
cert=/etc/letsencrypt/live/$D/fullchain.pem
FLAG=/var/lib/chain/cert-failed
inc() { /usr/local/bin/chain-incident "$@" >/dev/null 2>&1 || true; }
days() {
  local end; end=$(openssl x509 -enddate -noout -in "$cert" 2>/dev/null | cut -d= -f2)
  [ -n "$end" ] || return 1
  echo $(( ($(date -d "$end" +%s) - $(date +%s)) / 86400 ))
}
if [ "${1:-}" = "--days" ]; then days || echo "?"; exit 0; fi
bad=0
d=$(days) || { inc "сертификат" "сертификат не найден" "нет файла $cert"; touch "$FLAG"; exit 1; }
if [ "$d" -lt 21 ]; then inc "сертификат" "срок сертификата истекает" "осталось $d дн.; автопродление должно срабатывать за 30 дн."; bad=1; fi
rc=0; out=$(timeout 240 certbot renew --dry-run --cert-name "$D" 2>&1) || rc=$?
if [ "$rc" -ne 0 ]; then
  inc "сертификат" "пробное продление не прошло" "certbot: $(printf '%s' "$out" | grep -aiE 'error|fail|timeout|connection|unauthorized|detail' | tail -n 1 | cut -c1-200)"
  bad=1
fi
if [ "$bad" -eq 0 ]; then
  [ -e "$FLAG" ] && inc --ok "сертификат" "срок $d дн., пробное продление проходит"
  rm -f "$FLAG"
else touch "$FLAG"; fi
exit "$bad"
EOT_C
chmod +x /usr/local/bin/chain-certcheck

cat > /usr/local/bin/chain-boot-test <<'EOT_B'
#!/bin/bash
# chain-boot-test — автотест после перезагрузки RELAY: службы, мост, сквозная проверка, «без моста нет выхода», срок сертификата.
# Итог пишется в /var/log/chain-incidents.log (компонент «автотест»).
inc() { /usr/local/bin/chain-incident "$@" >/dev/null 2>&1 || true; }
bad=0
for i in $(seq 1 36); do systemctl is-active --quiet nginx && systemctl is-active --quiet x-ui && break; sleep 5; done
for s in nginx x-ui; do
  systemctl is-active --quiet "$s" || { inc "автотест" "после перезагрузки $s не запустился" "systemctl is-active: $(systemctl is-active "$s" 2>&1 | head -n1)"; bad=1; }
done
c=0
for i in $(seq 1 48); do c=$(ss -tnH state established "( sport = :21444 )" 2>/dev/null | wc -l); [ "$c" -ge 1 ] && break; sleep 5; done
if [ "$c" -lt 1 ]; then
  inc "автотест" "после перезагрузки мост не подключился за 4 минуты" "соединений на туннельном пути нет; BACKEND мог ещё не запуститься или нет связи"
  bad=1
else
  CHAIN_HEALTH_FORCE_E2E=1 /usr/local/bin/chain-health || true
  e=$(sed -n 's/^e2e=//p' /var/lib/chain/health 2>/dev/null | head -n1)
  [ "$e" = ok ] || { inc "автотест" "после перезагрузки сквозная проверка не прошла" "результат проверки: ${e:-нет данных}"; bad=1; }
fi
if [ -x /usr/local/bin/chain-failclosed ]; then
  rc=0; /usr/local/bin/chain-failclosed --quiet || rc=$?
  case $rc in
    0) ;;
    1) inc "автотест" "УТЕЧКА: без моста трафик пользователей выходит с IP RELAY" "проверка chain-failclosed вернула «выход есть»"; bad=1 ;;
    *) inc "автотест" "проверка «без моста нет выхода» не выполнена" "chain-failclosed завершилась с кодом $rc (запустите вручную для подробностей)"; bad=1 ;;
  esac
fi
d=$(/usr/local/bin/chain-certcheck --days 2>/dev/null)
if [[ "$d" =~ ^-?[0-9]+$ ]] && [ "$d" -lt 14 ]; then inc "автотест" "срок сертификата меньше 14 дней" "осталось $d дн."; bad=1; fi
[ "$bad" -eq 0 ] && inc --ok "автотест" "после перезагрузки всё в порядке"
exit 0
EOT_B
chmod +x /usr/local/bin/chain-boot-test

cat > /etc/nginx/conf.d/chain-status.conf <<'EOT_N'
# служебный счётчик соединений nginx (только localhost) — для chain-health
server {
    listen 127.0.0.1:21480;
    access_log off;
    location = /nginx_status { stub_status; allow 127.0.0.1; deny all; }
}
EOT_N

cat > /etc/systemd/system/chain-health.service <<'EOT_S'
[Unit]
Description=chain health (состояние цепочки на RELAY)

[Service]
Type=oneshot
ExecStart=/usr/local/bin/chain-health
EOT_S
cat > /etc/systemd/system/chain-health.timer <<'EOT_T'
[Unit]
Description=chain health: раз в 30 секунд

[Timer]
OnBootSec=60
OnUnitActiveSec=30
AccuracySec=5

[Install]
WantedBy=timers.target
EOT_T
cat > /etc/systemd/system/chain-certcheck.service <<'EOT_S'
[Unit]
Description=chain: проверка срока и продления сертификата

[Service]
Type=oneshot
ExecStart=/usr/local/bin/chain-certcheck
EOT_S
cat > /etc/systemd/system/chain-certcheck.timer <<'EOT_T'
[Unit]
Description=chain: проверка сертификата раз в неделю

[Timer]
OnCalendar=weekly
RandomizedDelaySec=6h
Persistent=true

[Install]
WantedBy=timers.target
EOT_T
cat > /etc/systemd/system/chain-boot-test.service <<'EOT_S'
[Unit]
Description=chain: автотест после перезагрузки
After=network-online.target nginx.service x-ui.service

[Service]
Type=oneshot
TimeoutStartSec=900
ExecStart=/usr/local/bin/chain-boot-test
EOT_S
cat > /etc/systemd/system/chain-boot-test.timer <<'EOT_T'
[Unit]
Description=chain: автотест через 3 минуты после запуска системы

[Timer]
OnBootSec=3min

[Install]
WantedBy=timers.target
EOT_T
cp -p "$F" "$F.bak-health"
if ! python3 - "$F" "$VPATH" <<'PY'
# Обновляет конфиг nginx RELAY: (1) путь версии Xray отдаёт файл через root+try_files (alias на файл без «/» давал 500
# из-за обработчика index); (2) убирает путь состояния /health (BACKEND не опрашивает RELAY).
# Идемпотентно. Код возврата: 0 — готово, 2 — не найден блок версии Xray.
import re, sys
f, vp = sys.argv[1], sys.argv[2]
s = open(f).read()
pat = r"    location = /%s/ \{.*?\n    \}\n" % re.escape(vp)
m = re.search(pat, s, re.S)
if not m:
    print("блок версии Xray не найден в %s" % f)
    sys.exit(2)
ver = m.group(0)
fixed = ver.replace("        alias /var/lib/chain/xray-version;\n", "        root /var/lib/chain;\n        try_files /xray-version =404;\n")
out = s[:m.start()] + fixed + s[m.end():]
done = []
if fixed != ver:
    done.append("путь версии исправлен")
hp = r"\n    # Состояние туннеля для сторожа моста BACKEND[^\n]*\n    location = /%s/health \{.*?\n    \}\n" % re.escape(vp)
out2 = re.sub(hp, "\n", out, flags=re.S)
if out2 != out:
    done.append("путь /health убран")
    out = out2
if out != s:
    open(f, "w").write(out)
print(", ".join(done) or "уже актуально")
PY
then
  cp -p "$F.bak-health" "$F"; echo "конфиг nginx не изменён" >&2; exit 1
fi
if nginx -t >/dev/null 2>&1; then
  systemctl reload nginx
  rm -f "$F.bak-health"
else
  cp -p "$F.bak-health" "$F"; rm -f /etc/nginx/conf.d/chain-status.conf; nginx -t >&2 || true; echo "nginx -t не прошёл, конфиг возвращён" >&2; exit 1
fi
if [ -f /usr/local/bin/chain-status ] && ! grep -q 'chain-health --show' /usr/local/bin/chain-status; then
  printf '%s\n' '[ -x /usr/local/bin/chain-health ] && /usr/local/bin/chain-health --show' >> /usr/local/bin/chain-status
fi
systemctl daemon-reload
systemctl enable --now chain-health.timer chain-certcheck.timer chain-boot-test.timer >/dev/null 2>&1
/usr/local/bin/chain-health || true
__CHAIN_EOF__

  # BACKEND: локальный сторож chain-watchdog (раз в минуту, в сеть ничего не отправляет), chain-restart-bridge (команда для ключа RELAY), keepalive HTTP/2 и защита моста; идемпотентно, подходит и для уже установленного моста
  cat > "$D/watchdog-install.sh" <<'__CHAIN_EOF__'
set -Eeuo pipefail
CF=/etc/chain-bridge/config.json
[ -f "$CF" ] && [ -f /etc/chain-bridge/sync.conf ] && [ -x /usr/local/bin/chain-xray ] || { echo "мост chain-bridge не установлен" >&2; exit 1; }
NEW="${CF%.json}.next.json"   # Xray определяет формат по расширению: временный файл тоже *.json
changed=$(python3 - "$CF" "$NEW" "${1:-0}" "${2:-}" <<'PY'
import json, re, subprocess, sys
f = sys.argv[1]
tc = int(sys.argv[3]) if len(sys.argv) > 3 and sys.argv[3].isdigit() else 0
trot = sys.argv[4] if len(sys.argv) > 4 else ""
c = json.load(open(f))
changed = 0
xm = c["outbounds"][0]["streamSettings"]["xhttpSettings"].setdefault("xmux", {})
if "hKeepAlivePeriod" not in xm:
    xm["hKeepAlivePeriod"] = 15
    changed = 1
# лимит соединений моста: своё значение (в том числе заданное руками) не перезаписывается
if tc > 0 and "maxConnections" not in xm:
    xm["maxConnections"] = tc
    changed = 1
# срок жизни соединения моста (случайный из диапазона); своё значение, в том числе заданное руками, не перезаписывается
if trot and trot != "0" and "hMaxReusableSecs" not in xm:
    xm["hMaxReusableSecs"] = int(trot) if trot.isdigit() else trot
    changed = 1
# свои публичные адреса BACKEND — в список запретов выхода (через туннель нельзя обращаться к самому серверу по его внешнему IP)
own = []
for fam, plen in (("inet", 32), ("inet6", 128)):
    out = subprocess.run(["ip", "-o", "-" + ("4" if fam == "inet" else "6"), "addr", "show", "scope", "global"], capture_output=True, text=True).stdout
    for m in re.finditer(r"\b%s\s+([0-9a-fA-F:.]+)/\d+" % fam, out):
        own.append("%s/%d" % (m.group(1), plen))
for o in c["outbounds"]:
    if o.get("tag") == "direct":
        fr = o.get("settings", {}).get("finalRules", [])
        if fr and fr[0].get("action") == "block":
            have = set(fr[0].get("ip", []))
            add = [a for a in own if a not in have]
            if add:
                fr[0]["ip"] = fr[0].get("ip", []) + add
                changed = 1
if changed:
    json.dump(c, open(sys.argv[2], "w"), indent=2)
print(changed)
PY
)
if [ "$changed" = 1 ]; then
  chown --reference="$CF" "$NEW"; chmod --reference="$CF" "$NEW"
  if /usr/local/bin/chain-xray run -test -c "$NEW" >/dev/null 2>&1; then
    cp -f "$CF" "$CF.prev"; mv -f "$NEW" "$CF"
    # новый конфиг применяется перезапуском моста; если мост не поднялся и не подключился к RELAY, возвращается прежний
    systemctl restart chain-bridge 2>/dev/null || true
    sleep 6
    if ! systemctl is-active --quiet chain-bridge || ! ss -tnH state established '( dport = :443 )' 2>/dev/null | grep -q .; then
      mv -f "$CF.prev" "$CF"; systemctl restart chain-bridge 2>/dev/null || true
      echo "мост не подключился с новыми параметрами соединений: возвращён прежний конфиг" >&2; exit 1
    fi
    rm -f "$CF.prev"
  else rm -f "$NEW"; echo "обновлённый конфиг моста не прошёл проверку Xray" >&2; exit 1; fi
fi
mkdir -p /var/lib/chain-bridge/watchdog
cat > /usr/local/bin/chain-watchdog <<'EOT_WD'
#!/bin/bash
# chain-watchdog — сторож моста (BACKEND). Раз в минуту смотрит ТОЛЬКО на этот сервер, в сеть ничего не отправляет:
# жива ли служба chain-bridge и есть ли установленное соединение моста с RELAY:443.
# Нет соединения 2 минуты — запись в журнал сбоев с причиной; 3 минуты — перезапуск моста (не чаще раза в 3 мин и не больше 4 раз в час).
# Состояние RELAY проверяет сам RELAY (chain-health) и при необходимости просит перезапустить мост (chain-restart-bridge).
#   chain-watchdog            одна проверка (запускается таймером)
#   chain-watchdog --status   последнее состояние и история перезапусков
CONF=${CHAIN_BRIDGE_CONF:-/etc/chain-bridge/sync.conf}
S=${CHAIN_WD_STATE:-/var/lib/chain-bridge/watchdog}
now=${CHAIN_WD_NOW:-$(date +%s)}
get() { sed -n "s/^$1=//p" "$CONF" 2>/dev/null | head -n1; }
sv() { sed -n "s/^$1=//p" "$S/state" 2>/dev/null | head -n1; }
num() { [[ "${1:-}" =~ ^[0-9]+$ ]]; }
inc() { /usr/local/bin/chain-incident "$@" >/dev/null 2>&1 || true; }
mkdir -p "$S"
if [ "${1:-}" = "--status" ]; then
  if [ -r "$S/state" ]; then cat "$S/state"; else echo "состояния ещё нет"; fi
  echo "перезапусков за последний час: $(awk -v n="$now" '$1 > n - 3600' "$S/restarts" 2>/dev/null | wc -l)"
  echo "последние перезапуски:"; tail -n 5 "$S/restarts" 2>/dev/null | while read -r t why; do echo "  $(date -d "@$t" '+%F %T') $why"; done
  exit 0
fi
# версия Xray моста: запоминается в метке установки (и при обновлении вне скрипта — по смене файла)
MARK=${CHAIN_MARKER_FILE:-/root/.chain-setup.installed}
mget() { sed -n "s/^$1=//p" "$MARK" 2>/dev/null | head -n1; }
mset() { [ -f "$MARK" ] || return 0; if grep -q "^$1=" "$MARK"; then sed -i "s|^$1=.*|$1=$2|" "$MARK"; else printf '%s=%s\n' "$1" "$2" >> "$MARK"; fi; }
xb=${CHAIN_XRAY_BIN:-/usr/local/bin/chain-xray}
if [ -x "$xb" ]; then
  stamp=$(stat -c '%Y:%s' "$xb" 2>/dev/null)
  if [ -n "$stamp" ] && [ "$stamp" != "$(cat "$S/xbin_stamp" 2>/dev/null)" ]; then
    xv=$("$xb" version 2>/dev/null | awk 'NR==1{print $2}')
    if [ -n "$xv" ]; then
      old=$(mget XRAY_VERSION)
      if [ "$xv" != "$old" ]; then
        mset XRAY_VERSION "$xv"; mset XRAY_UPDATED "$now"
        if [ -n "$old" ]; then
          mset XRAY_SOURCE external
          inc --info "Xray" "Xray на BACKEND изменён: $old → $xv (обнаружено автоматически)"
        else
          mset XRAY_SOURCE detected
        fi
      fi
      printf '%s\n' "$stamp" > "$S/xbin_stamp"
    fi
  fi
fi
RELAY_IP=$(get RELAY_IP)
[ -n "$RELAY_IP" ] || exit 0
cf=$(sv conn_fails); grace=$(sv grace_until); dn=$(sv down)
num "$cf" || cf=0; num "$grace" || grace=0; [ "$dn" = 1 ] || dn=0
verdict=ok
if systemctl is-failed --quiet chain-bridge; then
  inc "мост" "служба chain-bridge в состоянии failed" "последняя ошибка: $(journalctl -u chain-bridge -n 20 --no-pager -o cat 2>/dev/null | grep -aiE 'error|fail|timeout|refused|reset' | tail -n 1 | cut -c1-160)"
  systemctl restart chain-bridge; verdict=restarted-failed; grace=$((now + 180))
elif ! systemctl is-active --quiet chain-bridge; then
  verdict=stopped      # мост остановлен вручную — не вмешиваемся
  cf=0
else
  conns=$(ss -tnH state established "( dst $RELAY_IP and dport = :443 )" 2>/dev/null | wc -l)
  if [ "$conns" -ge 1 ]; then
    [ "$dn" = 1 ] && inc --ok "мост" "соединение моста с RELAY восстановлено"
    cf=0; dn=0
  elif [ "$now" -lt "$grace" ]; then
    verdict=grace      # после перезапуска даём время подключиться
  else
    cf=$((cf + 1)); verdict=failing
    if [ "$cf" -ge 2 ]; then
      rc=0; timeout 5 bash -c "exec 3<>/dev/tcp/$RELAY_IP/443" 2>/dev/null || rc=$?
      case $rc in 0) tcp="TCP до RELAY:443 открывается, но мост соединение не держит" ;; 124) tcp="TCP до RELAY:443: нет ответа (таймаут)" ;; *) tcp="TCP до RELAY:443 не открывается (отказ или сброс)" ;; esac
      dn=1
      inc "мост" "нет соединения моста с RELAY" "$tcp; последняя ошибка моста: $(journalctl -u chain-bridge -n 20 --no-pager -o cat 2>/dev/null | grep -aiE 'error|fail|timeout|refused|reset' | tail -n 1 | cut -c1-120)"
    fi
    if [ "$cf" -ge 3 ]; then
      last=$(tail -n 1 "$S/restarts" 2>/dev/null | awk '{print $1}'); num "$last" || last=0
      recent=$(awk -v n="$now" '$1 > n - 3600' "$S/restarts" 2>/dev/null | wc -l)
      if [ $((now - last)) -lt 180 ]; then
        verdict=cooldown
      elif [ "$recent" -ge 4 ]; then
        verdict=rate-limited; inc "мост" "автоперезапуск моста пропущен" "уже было 4 перезапуска за последний час"
      else
        echo "$now no-connection" >> "$S/restarts"; tail -n 50 "$S/restarts" > "$S/restarts.tmp" && mv -f "$S/restarts.tmp" "$S/restarts"
        inc "мост" "мост перезапущен сторожем" "соединения с RELAY нет 3 минуты"
        systemctl restart chain-bridge
        cf=0; grace=$((now + 180)); verdict=restarted
      fi
    fi
  fi
fi
{ echo "verdict=$verdict"; echo "checked=$now"; echo "conn_fails=$cf"; echo "grace_until=$grace"; echo "down=$dn"; } > "$S/state.tmp" && mv -f "$S/state.tmp" "$S/state"
exit 0
EOT_WD
chmod +x /usr/local/bin/chain-watchdog
cat > /usr/local/bin/chain-restart-bridge <<'EOT_RB'
#!/bin/bash
# chain-restart-bridge — единственная команда, которую SSH-ключу RELAY (chain-restart) разрешено выполнять на BACKEND: перезапуск моста.
reason=${SSH_ORIGINAL_COMMAND:-}
[ "$reason" = ping ] && { echo "ключ работает"; exit 0; }
[ "$reason" = version ] && { /usr/local/bin/chain-xray version 2>/dev/null | awk 'NR==1{print "xray="$2}'; exit 0; }
[ "$reason" = cpu ] && { read -r _ u1 n1 s1 i1 w1 q1 f1 _ < /proc/stat; sleep 4; read -r _ u2 n2 s2 i2 w2 q2 f2 _ < /proc/stat; t=$(( (u2+n2+s2+i2+w2+q2+f2) - (u1+n1+s1+i1+w1+q1+f1) )); b=$(( t - (i2+w2-i1-w1) )); if [ "$t" -gt 0 ]; then echo "cpu=$(( 100*b/t ))"; else echo "cpu=0"; fi; exit 0; }
case "$reason" in
  no-bridge) why="RELAY не видит соединений моста" ;;
  e2e-fail) why="сквозная проверка на RELAY не прошла" ;;
  *) why="по запросу RELAY" ;;
esac
S=/var/lib/chain-bridge/watchdog; mkdir -p "$S"
now=$(date +%s)
last=$(tail -n 1 "$S/restarts" 2>/dev/null | awk '{print $1}'); [[ "$last" =~ ^[0-9]+$ ]] || last=0
if [ $((now - last)) -lt 120 ]; then echo "перезапуск пропущен: мост перезапускали менее 2 минут назад"; exit 0; fi
echo "$now relay:${reason:-request}" >> "$S/restarts"; tail -n 50 "$S/restarts" > "$S/restarts.tmp" && mv -f "$S/restarts.tmp" "$S/restarts"
/usr/local/bin/chain-incident "мост" "мост перезапущен по запросу RELAY" "$why" >/dev/null 2>&1 || true
systemctl restart chain-bridge
sleep 2
systemctl is-active --quiet chain-bridge && echo "мост перезапущен" || { echo "мост не запустился"; exit 1; }
EOT_RB
chmod +x /usr/local/bin/chain-restart-bridge
cat > /etc/systemd/system/chain-watchdog.service <<'EOT_S'
[Unit]
Description=chain watchdog (сторож моста, локальные проверки)

[Service]
Type=oneshot
ExecStart=/usr/local/bin/chain-watchdog
EOT_S
cat > /etc/systemd/system/chain-watchdog.timer <<'EOT_T'
[Unit]
Description=chain watchdog: раз в минуту (в сеть ничего не отправляет)

[Timer]
OnBootSec=120
OnUnitActiveSec=60
AccuracySec=5

[Install]
WantedBy=timers.target
EOT_T
systemctl daemon-reload
systemctl enable --now chain-watchdog.timer >/dev/null 2>&1
if [ "$changed" = 1 ]; then
  systemctl restart chain-bridge
  sleep 3
  systemctl is-active --quiet chain-bridge
fi
__CHAIN_EOF__

  cat > "$D/incident-install.sh" <<'__CHAIN_EOF_INCIDENT_INSTALL_SH__'
set -e
mkdir -p /var/lib/chain-incident
cat > /usr/local/bin/chain-incident <<'EOT'
#!/bin/bash
# chain-incident — журнал сбоев цепочки: /var/log/chain-incidents.log
#   chain-incident КОМПОНЕНТ "что произошло" "причина"   записать сбой (то же самое чаще раза в 30 мин не дублируется)
#   chain-incident --ok КОМПОНЕНТ "что восстановилось"    записать восстановление
#   chain-incident --info КОМПОНЕНТ "что произошло"       информационная запись (например, изменение версии Xray)
#   chain-incident --show [N]                             последние N записей (по умолчанию 30)
F=${CHAIN_INCIDENT_LOG:-/var/log/chain-incidents.log}
S=${CHAIN_INCIDENT_STATE:-/var/lib/chain-incident}
MARK=${CHAIN_MARKER_FILE:-/root/.chain-setup.installed}
role=$(sed -n 's/^ROLE=//p' "$MARK" 2>/dev/null | head -n1); role=${role:-relay}
clean() { printf '%s' "$*" | tr '\n\r|' '   ' | tr -d '\000-\010\013\014\016-\037' | cut -c1-300; }
h() { printf '%s' "$1" | md5sum | cut -c1-8; }
if [ "${1:-}" = "--show" ]; then tail -n "${2:-30}" "$F" 2>/dev/null || true; [ -s "$F" ] || echo "записей нет"; exit 0; fi
mkdir -p "$S" "$(dirname "$F")"
[ -e "$F" ] || { : > "$F"; chmod 600 "$F"; }
now=${CHAIN_INCIDENT_NOW:-$(date +%s)}
ts=$(date -d "@$now" '+%F %T')
if [ "${1:-}" = "--info" ]; then
  comp=$(clean "${2:-?}"); what=$(clean "${3:-?}")
  printf '%s | %s | %s | ИНФО: %s | —\n' "$ts" "${role^^}" "$comp" "$what" >> "$F"
  exit 0
fi
if [ "${1:-}" = "--ok" ]; then
  comp=$(clean "${2:-?}"); what=$(clean "${3:-восстановлено}")
  rm -f "$S/$(h "$comp")"-* 2>/dev/null
  printf '%s | %s | %s | ВОССТАНОВЛЕНО: %s | —\n' "$ts" "${role^^}" "$comp" "$what" >> "$F"
  exit 0
fi
comp=$(clean "${1:-?}"); what=$(clean "${2:-?}"); why=$(clean "${3:-причина не определена}")
k="$S/$(h "$comp")-$(h "$what|$why")"
if [ -f "$k" ] && [ $((now - $(cat "$k" 2>/dev/null || echo 0))) -lt 1800 ]; then exit 0; fi
printf '%s\n' "$now" > "$k"
printf '%s | %s | %s | %s | %s\n' "$ts" "${role^^}" "$comp" "$what" "$why" >> "$F"
exit 0
EOT
chmod +x /usr/local/bin/chain-incident
cat > /etc/logrotate.d/chain-incidents <<'EOT'
/var/log/chain-incidents.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
    create 600 root root
}
EOT
[ -e /var/log/chain-incidents.log ] || { : > /var/log/chain-incidents.log; chmod 600 /var/log/chain-incidents.log; }
cat > /usr/local/bin/chain-autoupdate <<'EOT_AU'
#!/bin/bash
# chain-autoupdate — проверка автообновлений системы на этом сервере.
#   chain-autoupdate [N]   статус и последние N строк журнала (по умолчанию 15)
# Код возврата: 0 — всё в порядке, 1 — есть замечания, 2 — автообновление не работает.
LOG=${AUTOUPDATE_LOG:-/var/log/auto-update.log}
CRONF=${AUTOUPDATE_CRON:-/etc/cron.d/daily-security-update}
SCR=${AUTOUPDATE_SCRIPT:-/usr/local/sbin/daily-security-update.sh}
N=${1:-15}; [[ $N =~ ^[0-9]+$ ]] || N=15
if [ -t 1 ]; then G=$'\e[32m'; Y=$'\e[33m'; E=$'\e[31m'; B=$'\e[1m'; X=$'\e[0m'; else G=; Y=; E=; B=; X=; fi
bad=0; warn=0
good() { printf '  %s✔%s %s\n' "$G" "$X" "$*"; }
wrn()  { printf '  %s⚠%s %s\n' "$Y" "$X" "$*"; warn=1; }
err()  { printf '  %s✘%s %s\n' "$E" "$X" "$*"; bad=1; }
note() { printf '  · %s\n' "$*"; }
echo "${B}Автообновление системы${X}"
# 1. расписание cron
sched=""
if [ -f "$CRONF" ]; then
  sched=$(awk '/^[0-9*]/ && /daily-security-update/ { if ($1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3=="*" && $4=="*" && $5=="*") printf "ежедневно в %02d:%02d", $2, $1; else print $1" "$2" "$3" "$4" "$5; exit }' "$CRONF")
fi
if [ -n "$sched" ]; then good "задание cron: $sched"; else err "задания cron нет ($CRONF): автообновление не запускается"; fi
if systemctl is-active --quiet cron 2>/dev/null || systemctl is-active --quiet crond 2>/dev/null; then good "служба cron запущена"; else err "служба cron не запущена: задания не выполняются (systemctl enable --now cron)"; fi
if [ -x "$SCR" ]; then good "скрипт обновления на месте: $SCR"; else err "нет исполняемого скрипта $SCR"; fi
# 2. последний запуск
now=$(date +%s); lastrun=0
if [ ! -s "$LOG" ]; then
  wrn "журнал $LOG пуст или отсутствует: запусков ещё не было"
else
  sl=$(grep -n ' start =====$' "$LOG" | tail -n1 | cut -d: -f1)
  if [ -z "$sl" ]; then
    wrn "в журнале нет отметок запуска"
  else
    block=$(tail -n +"$sl" "$LOG")
    st=$(head -n1 <<<"$block" | sed -E 's/^===== ([0-9-]+ [0-9:]+) start.*/\1/')
    se=$(date -d "$st" +%s 2>/dev/null || echo 0); lastrun=$se
    dl=$(grep -E '^===== .* done' <<<"$block" | tail -n1)
    if [ -z "$dl" ]; then
      if pgrep -f daily-security-update.sh >/dev/null 2>&1; then
        good "обновление выполняется сейчас (запущено $st)"
      else
        err "запуск от $st не завершён (прерван?): см. журнал ниже"
      fi
    else
      dt=$(sed -E 's/^===== ([0-9-]+ [0-9:]+) done.*/\1/' <<<"$dl")
      rc=$(sed -nE 's/.* done rc=([0-9]+).*/\1/p' <<<"$dl")
      errs=$(grep -ciE '^E: |^Err:|dpkg: error|could not get lock|unable to lock|returned an error' <<<"$block")
      if [ -n "$rc" ] && [ "$rc" != 0 ]; then
        err "последний запуск $st → $dt завершился с ошибкой (код $rc)"
      elif [ "${errs:-0}" -gt 0 ]; then
        err "последний запуск $st → $dt: в журнале ошибок apt — $errs"
        grep -iE '^E: |^Err:|dpkg: error|could not get lock|unable to lock|returned an error' <<<"$block" | head -n3 | sed 's/^/      /'
      else
        good "последний запуск $st → $dt: без ошибок"
      fi
    fi
    if grep -q ' reboot: ' <<<"$block"; then note "после этого обновления сервер был автоматически перезагружен"; fi
    # свежесть: расписание суточное, допускаем 26 часов
    age=$(( now - se ))
    cm=$(stat -c %Y "$CRONF" 2>/dev/null || echo 0)
    if [ "$se" -gt 0 ] && [ "$age" -gt 93600 ]; then
      cj=$(journalctl -u cron --since "-3 days" --no-pager -q 2>/dev/null | grep -c daily-security-update)
      if [ "$cm" -gt "$se" ] && [ $(( now - cm )) -lt 93600 ]; then
        wrn "задание создано недавно: первого запуска по расписанию ещё не было"
      else
        err "с последнего запуска прошло $(( age / 3600 )) ч (ожидается раз в сутки); cron за 3 суток запускал задание раз: ${cj:-0}"
      fi
    elif [ "$se" -gt 0 ]; then
      good "расписание выдерживается: с последнего запуска $(( age / 3600 )) ч"
    fi
  fi
fi
# 3. что осталось
if [ -f /var/run/reboot-required ]; then
  if grep -q 'reboot-required' "$SCR" 2>/dev/null; then wrn "нужна перезагрузка: сервер перезагрузится сам при ближайшем ночном обновлении"; else wrn "нужна перезагрузка (обновлено ядро или системные библиотеки), автоперезагрузка в скрипте обновления не настроена"; fi
else good "перезагрузка не требуется"; fi
pend=$(apt-get -s upgrade 2>/dev/null | grep -c '^Inst ')
note "пакетов ждёт обновления (по локальному списку): ${pend:-0}"
echo
echo "${B}Последние строки журнала $LOG:${X}"
if [ -s "$LOG" ]; then tail -n "$N" "$LOG" | sed 's/^/  /'; else echo "  записей нет"; fi
echo
if [ $bad -eq 1 ]; then echo "  ${E}${B}Итог: автообновление работает неправильно${X}"; exit 2
elif [ $warn -eq 1 ]; then echo "  ${Y}${B}Итог: есть замечания${X}"; exit 1
else echo "  ${G}${B}Итог: всё в порядке${X}"; exit 0; fi
EOT_AU
chmod +x /usr/local/bin/chain-autoupdate
# старый скрипт ежедневного обновления не записывал код завершения и не перезагружал сервер: обновляем (только если он есть и без проверки reboot-required)
if [ -f /usr/local/sbin/daily-security-update.sh ] && ! grep -q 'reboot-required' /usr/local/sbin/daily-security-update.sh; then
cat > /usr/local/sbin/daily-security-update.sh <<'EOT_DU'
#!/bin/bash
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
LOG_FILE="/var/log/auto-update.log"
rc=0
{
    echo "===== $(date '+%F %T') start ====="
    apt-get -o DPkg::Lock::Timeout=600 update -qq || rc=1
    apt-get -o DPkg::Lock::Timeout=600 upgrade -y -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" || rc=1
    apt-get autoremove -y || rc=1
    echo "===== $(date '+%F %T') done rc=$rc ====="
} >> "$LOG_FILE" 2>&1
# если обновления потребовали перезагрузки (ядро, системные библиотеки) и apt отработал без ошибок — перезагружаем сервер
if [ "$rc" = 0 ] && [ -f /var/run/reboot-required ]; then
    echo "===== $(date '+%F %T') reboot: после обновления нужна перезагрузка, выполняется через 1 минуту =====" >> "$LOG_FILE"
    [ -x /usr/local/bin/chain-incident ] && /usr/local/bin/chain-incident --info "автообновление" "перезагрузка сервера после обновлений (требовалась для ядра или системных библиотек)" >/dev/null 2>&1
    sync
    shutdown -r +1 "автообновление: перезагрузка после установки обновлений" >> "$LOG_FILE" 2>&1
fi
exit $rc
EOT_DU
chmod 0755 /usr/local/sbin/daily-security-update.sh
fi
__CHAIN_EOF_INCIDENT_INSTALL_SH__

  cat > "$D/bridge-tools.sh" <<'__CHAIN_EOF_BRIDGE_TOOLS_SH__'
set -Eeuo pipefail
[ -f /etc/chain-bridge/config.json ] && [ -x /usr/local/bin/chain-xray ] || { echo "мост chain-bridge не установлен" >&2; exit 1; }
cat > /usr/local/bin/chain-update-bridge <<'EOT'
#!/bin/bash
# chain-update-bridge — версия Xray моста (только вручную, по таймеру ничего не опрашивается)
#   chain-update-bridge 26.10.31   установить указанную версию (прежняя сохраняется; если мост не подключился — автоматический откат)
#   chain-update-bridge            привести Xray моста к версии RELAY (если RELAY отвечает)
#   chain-update-bridge --rollback вернуть версию, сохранённую при последнем обновлении
#   chain-update-bridge --status   показать версии на BACKEND и RELAY
CONF=/etc/chain-bridge/sync.conf; BIN=/usr/local/bin/chain-xray
get() { sed -n "s/^$1=//p" "$CONF" 2>/dev/null | head -n1; }
RELAY_IP=$(get RELAY_IP); DOMAIN=$(get DOMAIN); VPATH=$(get VPATH)
log() { logger -t chain-update "$*"; echo "$(date '+%F %T') $*"; }
inc() { /usr/local/bin/chain-incident "$@" >/dev/null 2>&1 || true; }
mark_xray() { local f=/root/.chain-setup.installed kv k; [ -f "$f" ] || return 0; for kv in "XRAY_VERSION=$1" "XRAY_UPDATED=$(date +%s)" "XRAY_SOURCE=script"; do k=${kv%%=*}; if grep -q "^$k=" "$f"; then sed -i "s|^$k=.*|$kv|" "$f"; else echo "$kv" >> "$f"; fi; done; }
cur=$("$BIN" version 2>/dev/null | awk 'NR==1{print $2}')
remote() {
  [ -n "$RELAY_IP" ] && [ -n "$DOMAIN" ] && [ -n "$VPATH" ] || return 1
  curl -fsS --max-time 15 --resolve "$DOMAIN:443:$RELAY_IP" "https://$DOMAIN/$VPATH/" 2>/dev/null | tr -d '[:space:]'
}
valid() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
wait_conn() { local _; for _ in $(seq 1 25); do sleep 1; if systemctl is-active --quiet chain-bridge && ss -tnH state established "( dst $RELAY_IP and dport = :443 )" 2>/dev/null | grep -q .; then return 0; fi; done; return 1; }
mode="${1:-sync}"
case "$mode" in
  --status | status)
    r=$(remote)
    echo "Xray на BACKEND: ${cur:-?}"
    echo "Xray на RELAY:   ${r:-недоступно}"
    [ -x "$BIN.prev" ] && echo "сохранённая предыдущая версия: $("$BIN.prev" version 2>/dev/null | awk 'NR==1{print $2}')"
    exit 0 ;;
  --rollback)
    [ -x "$BIN.prev" ] || { echo "предыдущей версии нет ($BIN.prev)"; exit 1; }
    pv=$("$BIN.prev" version 2>/dev/null | awk 'NR==1{print $2}')
    mv -f "$BIN.prev" "$BIN"; [ -n "$pv" ] && mark_xray "$pv"; systemctl restart chain-bridge
    if wait_conn; then log "откат выполнен: ${cur:-?} -> ${pv:-?}"; inc "обновление Xray" "Xray моста возвращён на предыдущую версию" "${cur:-?} -> ${pv:-?} по запросу"; exit 0; fi
    log "ОШИБКА: после отката на ${pv:-?} мост не подключился"; inc "обновление Xray" "после отката мост не подключился" "версия ${pv:-?}"; exit 1 ;;
  sync) target=$(remote) || { echo "RELAY недоступен: версия не получена"; exit 1; }; valid "$target" || { echo "RELAY вернул неверную версию"; exit 1; } ;;
  *) target="${mode#v}"; valid "$target" || { echo "использование: chain-update-bridge [ВЕРСИЯ|--rollback|--status]"; exit 1; } ;;
esac
if [ "$target" = "$cur" ]; then echo "уже установлена версия $cur"; exit 0; fi
exec 9>/run/chain-update.lock
flock -n 9 || exit 0
case "$(uname -m)" in x86_64 | amd64) ARCH=64 ;; aarch64 | arm64) ARCH=arm64-v8a ;; *) log "неподдерживаемая архитектура"; exit 1 ;; esac
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
URL="https://github.com/XTLS/Xray-core/releases/download/v$target/Xray-linux-$ARCH.zip"
if ! curl -fsSL --retry 3 --max-time 300 -o "$tmp/x.zip" "$URL" || ! curl -fsSL --retry 3 --max-time 60 -o "$tmp/x.dgst" "$URL.dgst"; then
  log "версия $target недоступна на GitHub — пропуск, BACKEND не менялся"; inc "обновление Xray" "версия $target не скачана" "GitHub не отдал файл или нет связи; BACKEND остался на ${cur:-?}"; exit 2
fi
want=$(sed -n 's/^SHA2-256= *//p' "$tmp/x.dgst" | head -n1 | tr -d '[:space:]')
have=$(sha256sum "$tmp/x.zip" | awk '{ print $1 }')
[ -n "$want" ] && [ "$want" = "$have" ] || { log "контрольная сумма $target не совпала — отмена, BACKEND не менялся"; inc "обновление Xray" "контрольная сумма $target не совпала" "обновление отменено; BACKEND остался на ${cur:-?}"; exit 2; }
unzip -oq "$tmp/x.zip" xray -d "$tmp" || { log "не удалось распаковать $target, BACKEND не менялся"; exit 2; }
# проверка конфига моста новой версией: ответ Xray сохраняется в журнал, чтобы причина была видна
terr=$("$tmp/xray" run -test -c /etc/chain-bridge/config.json 2>&1) || {
  terr=$(printf '%s' "$terr" | tail -n 3 | tr '\n' ' ' | cut -c1-300)
  log "конфиг моста не проходит проверку версией $target (${terr}) — отмена, BACKEND не менялся"
  inc "обновление Xray" "версия $target не приняла конфиг моста" "BACKEND остался на ${cur:-?}; ответ Xray: ${terr}"
  exit 2
}
cp -f "$BIN" "$BIN.prev"
install -m 755 "$tmp/xray" "$BIN.new" && mv -f "$BIN.new" "$BIN"
mark_xray "$target"
systemctl restart chain-bridge
if wait_conn; then
  log "Xray обновлён: ${cur:-?} -> $target (предыдущая версия сохранена: chain-update-bridge --rollback)"
else
  mv -f "$BIN.prev" "$BIN"
  [ -n "$cur" ] && mark_xray "$cur"
  systemctl restart chain-bridge
  log "ОШИБКА: мост не подключился на версии $target — выполнен откат на ${cur:-?}"
  inc "обновление Xray" "мост не подключился на версии $target" "автоматически выполнен откат на ${cur:-?}"
  exit 1
fi
EOT
chmod +x /usr/local/bin/chain-update-bridge
cat > /usr/local/bin/chain-set-relay <<'EOT'
#!/bin/bash
# chain-set-relay НОВЫЙ_IP_RELAY — сменить адрес RELAY у моста. Если мост не подключится к новому адресу за 40 с, прежний адрес возвращается.
CF=/etc/chain-bridge/config.json; SC=/etc/chain-bridge/sync.conf
NEW="${1:-}"; [ -n "$NEW" ] || { echo "usage: chain-set-relay НОВЫЙ_IP_RELAY"; exit 1; }
[[ "$NEW" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "неверный IP"; exit 1; }
inc() { /usr/local/bin/chain-incident "$@" >/dev/null 2>&1 || true; }
setip() {
  python3 - "$1" <<'PY'
import json, sys
f = "/etc/chain-bridge/config.json"
c = json.load(open(f))
old = c["outbounds"][0]["settings"]["address"]
c["outbounds"][0]["settings"]["address"] = sys.argv[1]
json.dump(c, open(f, "w"), indent=2)
print(old)
PY
}
old=$(setip "$NEW") || { echo "не удалось изменить конфиг моста"; exit 1; }
echo "RELAY: $old -> $NEW"
sed -i "s/^RELAY_IP=.*/RELAY_IP=$NEW/" "$SC" 2>/dev/null || true
systemctl restart chain-bridge
ok=0
for _ in $(seq 1 40); do
  sleep 1
  if systemctl is-active --quiet chain-bridge && ss -tnH state established "( dst $NEW and dport = :443 )" 2>/dev/null | grep -q .; then ok=1; break; fi
done
if [ "$ok" -eq 1 ]; then echo "готово: мост подключён к $NEW"; exit 0; fi
setip "$old" >/dev/null
sed -i "s/^RELAY_IP=.*/RELAY_IP=$old/" "$SC" 2>/dev/null || true
systemctl restart chain-bridge
inc "мост" "смена адреса RELAY отменена" "мост не подключился к $NEW за 40 с; возвращён адрес $old"
echo "мост не подключился к $NEW за 40 с — возвращён прежний адрес $old"
exit 1
EOT
chmod +x /usr/local/bin/chain-set-relay
__CHAIN_EOF_BRIDGE_TOOLS_SH__

  cat > "$D/restart-key-install.sh" <<'__CHAIN_EOF_RESTART_KEY_INSTALL_SH__'
set -Eeuo pipefail
pub=$(printf '%s' "${1:?не передан ключ}" | base64 -d)
[[ "$pub" =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+(\ [^[:space:]]+)?$ ]] || { echo "некорректный публичный ключ" >&2; exit 1; }
[ -x /usr/local/bin/chain-restart-bridge ] || { echo "нет /usr/local/bin/chain-restart-bridge (установите сторож моста)" >&2; exit 1; }
mkdir -p /root/.ssh; chmod 700 /root/.ssh
touch /root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys
sed -i '/ chain-restart@/d' /root/.ssh/authorized_keys
printf 'restrict,command="/usr/local/bin/chain-restart-bridge" %s\n' "$pub" >> /root/.ssh/authorized_keys
__CHAIN_EOF_RESTART_KEY_INSTALL_SH__

  cat > "$D/xray-update-relay.sh" <<'__CHAIN_EOF_XRAY_UPDATE_RELAY_SH__'
set -Eeuo pipefail
# Обновление ядра Xray внутри 3x-ui на RELAY: prepare (скачать, проверить, прогнать проверки на новой версии) → apply (заменить с сохранением прежней) → rollback.
cmd="${1:?prepare|apply|rollback}"; V="${2:-}"; V="${V#v}"
BIN=""; for b in /usr/local/x-ui/bin/xray-linux-*; do case "$b" in *.prev) continue ;; esac; BIN=$b; break; done
[ -n "$BIN" ] && [ -x "$BIN" ] || { echo "Xray из 3x-ui не найден" >&2; exit 1; }
NEWD=/var/lib/chain/xray-new
inc() { /usr/local/bin/chain-incident "$@" >/dev/null 2>&1 || true; }
mark_xray() { local f=/root/.chain-setup.installed kv k; [ -f "$f" ] || return 0; for kv in "XRAY_VERSION=$1" "XRAY_UPDATED=$(date +%s)" "XRAY_SOURCE=script"; do k=${kv%%=*}; if grep -q "^$k=" "$f"; then sed -i "s|^$k=.*|$kv|" "$f"; else echo "$kv" >> "$f"; fi; done; }
wait_up() { local _; for _ in $(seq 1 40); do sleep 1; if systemctl is-active --quiet x-ui && ss -tlnH "( sport = :21443 )" 2>/dev/null | grep -q .; then return 0; fi; done; return 1; }
case "$cmd" in
  prepare)
    [[ "$V" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "неверная версия Xray: $V" >&2; exit 1; }
    case "$(uname -m)" in x86_64 | amd64) ARCH=64 ;; aarch64 | arm64) ARCH=arm64-v8a ;; *) echo "неподдерживаемая архитектура" >&2; exit 1 ;; esac
    rm -rf "$NEWD"; mkdir -p "$NEWD"
    URL="https://github.com/XTLS/Xray-core/releases/download/v$V/Xray-linux-$ARCH.zip"
    curl -fsSL --retry 3 --max-time 300 -o "$NEWD/x.zip" "$URL" && curl -fsSL --retry 3 --max-time 60 -o "$NEWD/x.dgst" "$URL.dgst" || { echo "версия $V не скачана с GitHub" >&2; exit 1; }
    want=$(sed -n 's/^SHA2-256= *//p' "$NEWD/x.dgst" | head -n1 | tr -d '[:space:]'); have=$(sha256sum "$NEWD/x.zip" | awk '{print $1}')
    [ -n "$want" ] && [ "$want" = "$have" ] || { echo "контрольная сумма $V не совпала" >&2; exit 1; }
    unzip -oq "$NEWD/x.zip" xray -d "$NEWD"; chmod 755 "$NEWD/xray"
    # GeoIP/GeoSite-файлы 3x-ui лежат рядом с установленным Xray, а новый бинарник — во временном каталоге.
    # Явно указываем каталог ресурсов, иначе конфиги с geoip:/geosite: не пройдут проверку.
    test_log="$NEWD/config-test.log"
    if ! XRAY_LOCATION_ASSET="$(dirname "$BIN")" "$NEWD/xray" run -test -c /usr/local/x-ui/bin/config.json >"$test_log" 2>&1; then
      echo "текущий конфиг Xray не проходит проверку версией $V:" >&2
      if [ -s "$test_log" ]; then sed -n '1,120p' "$test_log" >&2; else echo "Xray не вывел диагностических сообщений" >&2; fi
      exit 1
    fi
    if [ -x /usr/local/bin/chain-failclosed ]; then
      rc=0; CHAIN_XRAY_BIN="$NEWD/xray" /usr/local/bin/chain-failclosed --quiet || rc=$?
      [ "$rc" -eq 1 ] && { echo "на версии $V без моста трафик выходит с IP RELAY — обновление отменено" >&2; inc "обновление Xray" "версия $V отклонена: утечка без моста" "проверка chain-failclosed на новой версии вернула «выход есть»"; exit 1; }
      [ "$rc" -eq 0 ] || echo "проверка «без моста нет выхода» на новой версии не выполнена (код $rc)" >&2
    fi
    echo "версия $V проверена и готова к установке" ;;
  apply)
    [ -x "$NEWD/xray" ] || { echo "сначала prepare" >&2; exit 1; }
    cp -f "$BIN" "$BIN.prev"
    oldv=$("$BIN.prev" version 2>/dev/null | awk 'NR==1{print $2}')
    install -m 755 "$NEWD/xray" "$BIN.new" && mv -f "$BIN.new" "$BIN"
    mark_xray "$("$BIN" version 2>/dev/null | awk 'NR==1{print $2}')"
    systemctl restart x-ui
    if wait_up; then echo "Xray на RELAY обновлён"; rm -rf "$NEWD"; exit 0; fi
    mv -f "$BIN.prev" "$BIN"; [ -n "${oldv:-}" ] && mark_xray "$oldv"; systemctl restart x-ui; wait_up || true
    inc "обновление Xray" "x-ui не поднялся на новой версии Xray" "автоматически возвращена прежняя версия"
    echo "x-ui не поднялся на новой версии — возвращена прежняя" >&2; exit 1 ;;
  rollback)
    [ -x "$BIN.prev" ] || { echo "сохранённой версии нет ($BIN.prev)" >&2; exit 1; }
    mv -f "$BIN.prev" "$BIN"; pv=$("$BIN" version 2>/dev/null | awk 'NR==1{print $2}'); [ -n "$pv" ] && mark_xray "$pv"; systemctl restart x-ui
    if wait_up; then inc "обновление Xray" "Xray на RELAY возвращён на предыдущую версию" "по запросу"; echo "откат выполнен"; else echo "после отката x-ui не поднялся" >&2; exit 1; fi ;;
  *) echo "неизвестная команда: $cmd" >&2; exit 1 ;;
esac
__CHAIN_EOF_XRAY_UPDATE_RELAY_SH__

  cat > "$D/relay-harden.py" <<'__CHAIN_EOF_RELAY_HARDEN_PY__'
#!/usr/bin/env python3
# Шаблон Xray в 3x-ui (xrayTemplateConfig):
#  1) отключает журнал доступа и DNS-журнал, чтобы на RELAY не копились адреса назначения пользователей (log.access, log.dnsLog);
#  2) на малой ОЗУ уменьшает буфер соединения policy.levels.0.bufferSize: по умолчанию Xray держит до 512 КБ на соединение в каждую сторону,
#     при сотнях соединений это сотни МБ. 128 КБ при ОЗУ до 1,5 ГБ, 256 КБ до 4 ГБ, выше — без изменений. Меньшее уже заданное значение не трогается.
# Перед правкой делает копию базы. Код возврата: 0 — готово/менять нечего, 1 — ошибка.
import json, os, shutil, sqlite3, sys, time

DB = os.environ.get("CHAIN_XUI_DB", "/etc/x-ui/x-ui.db")
if not os.path.exists(DB):
    print("база 3x-ui не найдена: %s" % DB)
    sys.exit(1)
con = sqlite3.connect(DB, timeout=30)
row = con.execute("select value from settings where key='xrayTemplateConfig'").fetchone()
if not row or not row[0]:
    print("шаблон Xray в базе не задан: менять нечего")
    sys.exit(0)
try:
    tpl = json.loads(row[0])
except Exception as e:
    print("шаблон Xray не разобран: %s" % e)
    sys.exit(1)
changed = []
log = tpl.setdefault("log", {})
want = {"access": "none", "dnsLog": False}
if str(log.get("loglevel", "")).lower() in ("debug", "info"):
    want["loglevel"] = "warning"
if not all(log.get(k) == v for k, v in want.items()):
    log.update(want); changed.append("журнал доступа и DNS-журнал отключены")
try:
    mem_mb = int(os.environ.get("CHAIN_MEM_MB") or [l for l in open("/proc/meminfo") if l.startswith("MemTotal:")][0].split()[1]) // (1 if os.environ.get("CHAIN_MEM_MB") else 1024)
except Exception:
    mem_mb = 0
buf = 128 if 0 < mem_mb <= 1536 else (256 if 0 < mem_mb <= 4096 else 0)
if buf:
    lvl = tpl.setdefault("policy", {}).setdefault("levels", {}).setdefault("0", {})
    try:
        cur = int(lvl.get("bufferSize")) if lvl.get("bufferSize") is not None else None
    except (TypeError, ValueError):
        cur = None
    if cur is None or cur > buf:
        lvl["bufferSize"] = buf; changed.append("буфер соединения %d КБ" % buf)
if not changed:
    print("менять нечего: журналы отключены, буфер соединения уже не больше нужного (или для этого объёма ОЗУ не требуется)")
    sys.exit(0)
shutil.copy2(DB, "%s.bak-%s" % (DB, time.strftime("%Y%m%d-%H%M%S")))
con.execute("update settings set value=? where key='xrayTemplateConfig'", (json.dumps(tpl, ensure_ascii=False),))
con.commit()
print("изменено: " + ", ".join(changed) + " (нужен перезапуск x-ui)")
sys.exit(0)
__CHAIN_EOF_RELAY_HARDEN_PY__

  cat > "$D/relay-tunnel-verify.py" <<'__CHAIN_EOF_RELAY_TUNNEL_VERIFY_PY__'
#!/usr/bin/env python3
# Клиент туннеля в базе 3x-ui должен нести поле reverse {tag: r-tunnel}. После ручного обновления панели оно может пропасть:
# мост подключается, а интернета нет (трафик пользователей некуда направлять). Скрипт проверяет поле и при необходимости возвращает его.
# Перед правкой делает копию базы. Код возврата: 0 — в порядке или исправлено, 1 — ошибка.
import json, os, shutil, sqlite3, sys, time

DB = os.environ.get("CHAIN_XUI_DB", "/etc/x-ui/x-ui.db")
if not os.path.exists(DB):
    print("база 3x-ui не найдена: %s" % DB)
    sys.exit(1)
con = sqlite3.connect(DB, timeout=30)
cols = [r[1] for r in con.execute("pragma table_info(inbounds)")]
sel = "select id, remark, tag, settings from inbounds" if "tag" in cols else "select id, remark, '', settings from inbounds"
fixed, seen = [], 0
for iid, remark, tag, st in con.execute(sel).fetchall():
    if "TUNNEL" not in ((remark or ""), (tag or "")):
        continue
    seen += 1
    try:
        settings = json.loads(st)
    except Exception as e:
        print("настройки инбаунда TUNNEL не разобраны: %s" % e)
        sys.exit(1)
    changed = False
    for c in settings.get("clients", []):
        rv = c.get("reverse")
        if not (isinstance(rv, dict) and rv.get("tag")):
            c["reverse"] = {"tag": "r-tunnel"}
            changed = True
    if changed:
        shutil.copy2(DB, "%s.bak-%s" % (DB, time.strftime("%Y%m%d-%H%M%S")))
        con.execute("update inbounds set settings=? where id=?", (json.dumps(settings, ensure_ascii=False), iid))
        con.commit()
        fixed.append(iid)
if not seen:
    print("инбаунд TUNNEL в базе не найден")
    sys.exit(1)
if fixed:
    print("у клиента туннеля восстановлено поле reverse (r-tunnel): нужен перезапуск x-ui")
else:
    print("клиент туннеля в порядке: reverse r-tunnel на месте")
sys.exit(0)
__CHAIN_EOF_RELAY_TUNNEL_VERIFY_PY__

  cat > "$D/failclosed.py" <<'__CHAIN_EOF_FAILCLOSED_PY__'
#!/usr/bin/env python3
# chain-failclosed — проверка: без моста RELAY не выпускает трафик пользователей в интернет сам.
# Берёт настройки Xray из 3x-ui, поднимает их временную копию на свободных портах БЕЗ моста и проверяет три случая:
#   1) контроль: маршрут пользователей временно заменён на прямой выход (должно работать — значит, проверка исправна);
#   2) моста нет: маршрут как в работе (прямого выхода быть не должно);
#   3) нет самого тега туннеля: Xray не находит исходящий и применяет исходящий по умолчанию (прямого выхода быть не должно).
# Рабочая цепочка и пользователи не затрагиваются. Код возврата: 0 — выхода нет (хорошо), 1 — ВЫХОД ЕСТЬ (утечка IP RELAY), 2 — проверить не удалось.
import copy, glob, json, os, signal, socket, subprocess, sys, tempfile, time

CONF = os.environ.get("CHAIN_XRAY_CONFIG", "/usr/local/x-ui/bin/config.json")
BIN = os.environ.get("CHAIN_XRAY_BIN") or next(iter(sorted(glob.glob("/usr/local/x-ui/bin/xray-linux-*"))), "")
URL = os.environ.get("CHAIN_TEST_URL", "https://www.google.com/generate_204")
USER_PORT, TUN_PORT = int(os.environ.get("CHAIN_USER_PORT", "21443")), int(os.environ.get("CHAIN_TUNNEL_PORT", "21444"))
T_USER, T_TUN, T_SOCKS = 21463, 21464, 21485
QUIET = "--quiet" in sys.argv


def say(msg):
    if not QUIET:
        print(msg, flush=True)


def listening(port, tries=40):
    for _ in range(tries):
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.3).close()
            return True
        except OSError:
            time.sleep(0.15)
    return False


def port_busy(port):
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        s.bind(("127.0.0.1", port))
        return False
    except OSError:
        return True
    finally:
        s.close()


def run_case(name, srv_cfg, cli_cfg, tmp):
    sp, cp = os.path.join(tmp, name + "-s.json"), os.path.join(tmp, name + "-c.json")
    json.dump(srv_cfg, open(sp, "w"))
    json.dump(cli_cfg, open(cp, "w"))
    t = subprocess.run([BIN, "run", "-test", "-c", sp], capture_output=True, text=True)
    if t.returncode != 0:
        say("  ✖ %s: Xray не принял тестовую конфигурацию: %s" % (name, (t.stdout + t.stderr).strip().splitlines()[-1:] or ""))
        return None
    procs = []
    try:
        procs.append(subprocess.Popen([BIN, "run", "-c", sp], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
        if not listening(T_USER):
            return None
        procs.append(subprocess.Popen([BIN, "run", "-c", cp], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
        if not listening(T_SOCKS):
            return None
        r = subprocess.run(["curl", "-s", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "12",
                            "--socks5-hostname", "127.0.0.1:%d" % T_SOCKS, URL],
                           capture_output=True, text=True)
        return (r.stdout or "000").strip() or "000"
    finally:
        for p in procs:
            p.send_signal(signal.SIGTERM)
        for p in procs:
            try:
                p.wait(timeout=5)
            except subprocess.TimeoutExpired:
                p.kill()


def main():
    if not BIN or not os.access(BIN, os.X_OK):
        say("Xray из 3x-ui не найден: проверка невозможна")
        return 2
    try:
        cfg = json.load(open(CONF))
    except Exception as e:
        say("не удалось прочитать настройки Xray (%s): %s" % (CONF, e))
        return 2
    inb = {i.get("port"): i for i in cfg.get("inbounds", [])}
    user_in, tun_in = inb.get(USER_PORT), inb.get(TUN_PORT)
    if not user_in or not tun_in:
        say("в настройках Xray нет инбаундов пользователей/туннеля (порты %d/%d)" % (USER_PORT, TUN_PORT))
        return 2
    for p in (T_USER, T_TUN, T_SOCKS):
        if port_busy(p):
            say("порт %d занят: проверка невозможна" % p)
            return 2
    try:
        uid = user_in["settings"]["clients"][0]["id"]
        xh = copy.deepcopy(user_in["streamSettings"]["xhttpSettings"])
    except Exception:
        say("не удалось прочитать клиента или xhttp-настройки инбаунда пользователей")
        return 2
    outs = cfg.get("outbounds", [])
    direct = next((o.get("tag") for o in outs if o.get("protocol") == "freedom" and o.get("tag")), None)
    if not direct:
        say("в настройках Xray нет исходящего freedom: проверка невозможна")
        return 2

    def server(case):
        u, t = copy.deepcopy(user_in), copy.deepcopy(tun_in)
        u["port"], t["port"] = T_USER, T_TUN
        u["listen"] = t["listen"] = "127.0.0.1"
        rules = []
        for r in copy.deepcopy(cfg.get("routing", {}).get("rules", [])):
            if r.get("outboundTag") == "api" or "api" in (r.get("inboundTag") or []):
                continue
            if case == "control" and r.get("outboundTag") == "r-tunnel":
                r["outboundTag"] = direct
            rules.append(r)
        if case == "notag":
            for c in t.get("settings", {}).get("clients", []):
                c.pop("reverse", None)
        return {"log": {"loglevel": "none"}, "inbounds": [u, t], "outbounds": copy.deepcopy(outs),
                "routing": {"domainStrategy": cfg.get("routing", {}).get("domainStrategy", "AsIs"), "rules": rules}}

    client = {"log": {"loglevel": "none"},
              "inbounds": [{"listen": "127.0.0.1", "port": T_SOCKS, "protocol": "socks", "settings": {"udp": False}}],
              "outbounds": [{"protocol": "vless",
                             "settings": {"address": "127.0.0.1", "port": T_USER, "id": uid, "encryption": "none"},
                             "streamSettings": {"network": "xhttp", "security": "none", "xhttpSettings": xh}}]}
    res = {}
    with tempfile.TemporaryDirectory() as tmp:
        for case in ("control", "nobridge", "notag"):
            res[case] = run_case(case, server(case), client, tmp)
    say("  контроль (прямой выход включён вручную): HTTP %s %s" % (res["control"], "— проверка исправна" if res["control"] == "204" else "— НЕ прошёл"))
    say("  моста нет: HTTP %s %s" % (res["nobridge"], "— выхода нет" if res["nobridge"] == "000" else "— ЕСТЬ ВЫХОД"))
    say("  тега туннеля нет: HTTP %s %s" % (res["notag"], "— выхода нет" if res["notag"] == "000" else "— ЕСТЬ ВЫХОД"))
    if res["control"] != "204" or res["nobridge"] is None or res["notag"] is None:
        say("ИТОГ: проверить не удалось (контроль не прошёл или тестовый Xray не поднялся)")
        return 2
    if res["nobridge"] != "000" or res["notag"] != "000":
        say("ИТОГ: УТЕЧКА — без моста трафик пользователей выходит в интернет с IP RELAY")
        return 1
    say("ИТОГ: без моста RELAY трафик пользователей в интернет не выпускает")
    return 0


if __name__ == "__main__":
    sys.exit(main())
__CHAIN_EOF_FAILCLOSED_PY__

  cat > "$D/xray-compare.sh" <<'__CHAIN_EOF_XRAY_COMPARE__'
#!/bin/bash
# chain-xray-compare — сравнение версий Xray на RELAY и BACKEND (запускается на RELAY).
# Спрашивает приватный SSH-ключ root для BACKEND (путь к файлу или вставка целиком), подключается к BACKEND;
# если подключиться не удалось — предлагает JumpHost (промежуточный сервер, через который доступен BACKEND).
# Использование: chain-xray-compare
set -u
MARKER="${MARKER_FILE:-/root/.chain-setup.installed}"
CONF="${CONF_FILE:-/root/.chain-setup.conf}"
if [ -t 1 ]; then G=$'\e[32m'; Y=$'\e[33m'; RD=$'\e[31m'; B=$'\e[1m'; N=$'\e[0m'; else G=; Y=; RD=; B=; N=; fi
mget() { sed -n "s/^$1=//p" "$MARKER" 2>/dev/null | head -n1; }
mset() { local k=$1 v=$2; if grep -q "^$k=" "$MARKER" 2>/dev/null; then sed -i "s|^$k=.*|$k=$v|" "$MARKER"; else printf '%s=%s\n' "$k" "$v" >> "$MARKER"; fi; }
vre='^[0-9]+\.[0-9]+\.[0-9]+$'
[ "$(id -u)" -eq 0 ] || { echo "Запустите от root: sudo chain-xray-compare"; exit 1; }
[ -f "$MARKER" ] || { echo "${RD}✖${N} метка установки не найдена: команда запускается на RELAY настроенного канала"; exit 1; }
[ "$(mget ROLE)" != backend ] || { echo "${RD}✖${N} это BACKEND; команда запускается на RELAY (на BACKEND: chain-update-bridge --status)"; exit 1; }
[ -t 0 ] || [ -r /dev/tty ] || { echo "${RD}✖${N} нужен интерактивный терминал"; exit 1; }
IP=$(mget BACKEND_IP); PORT=$(mget BACKEND_PORT); PORT=${PORT:-22}
[ -n "$IP" ] || { echo "${RD}✖${N} в метке нет адреса BACKEND"; exit 1; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# версия Xray ядра 3x-ui на RELAY
lv=""
for b in /usr/local/x-ui/bin/xray-linux-*; do
  case "$b" in *.prev) continue ;; esac
  [ -x "$b" ] && lv=$("$b" version 2>/dev/null | awk 'NR==1{print $2}')
  break
done
[[ "$lv" =~ $vre ]] || { echo "${RD}✖${N} не удалось определить версию Xray на RELAY"; exit 1; }

KEY=""
read_key() {
  local line def="" f tries=0
  f=$(sed -n 's/^KEY_PATH=//p' "$CONF" 2>/dev/null | head -n1)
  [ -n "$f" ] && [ -f "$f" ] && def=$f
  if [ -z "$def" ]; then
    for f in /root/.ssh/id_ed25519 /root/.ssh/id_rsa /root/.ssh/id_ecdsa; do [ -f "$f" ] && { def=$f; break; }; done
  fi
  while [ $tries -lt 5 ]; do
    tries=$((tries + 1))
    echo "${B}?${N} Приватный ключ root для BACKEND: путь к файлу или вставьте ключ целиком (ввод скрыт)"
    [ -n "$def" ] && echo "  Enter — использовать $def"
    IFS= read -r -s line </dev/tty || return 1
    echo
    line=${line//$'\r'/}
    if [ -z "$line" ]; then
      if [ -n "$def" ]; then KEY=$def; else echo "${RD}✖${N} ключ не указан"; continue; fi
    elif [[ "$line" == -----BEGIN* ]]; then
      KEY="$TMP/key"; printf '%s\n' "$line" > "$KEY"
      while IFS= read -r -s line </dev/tty; do
        line=${line//$'\r'/}
        printf '%s\n' "$line" >> "$KEY"
        [[ "$line" == -----END* ]] && break
      done
      echo; chmod 600 "$KEY"
    elif [ -f "$line" ]; then
      KEY=$line
    else
      echo "${RD}✖${N} файл не найден: $line"; continue
    fi
    if ssh-keygen -y -P "" -f "$KEY" >/dev/null 2>&1; then echo "${G}✔${N} ключ принят"; return 0; fi
    echo "${RD}✖${N} ключ не читается (неверный формат или защищён паролем — такие не поддерживаются)"
    KEY=""
  done
  return 1
}

# запрос версии на BACKEND: прямое подключение или через JumpHost ($1 — адрес JumpHost, пусто — напрямую)
ERR=""
ask_version() {
  local jump="${1:-}" out px=()
  [ -z "$jump" ] || px=(-o "ProxyCommand=ssh -i $KEY -p $PORT -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -W %h:%p root@$jump")
  out=$(timeout 45 ssh -i "$KEY" -p "$PORT" "${px[@]}" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 "root@$IP" '/usr/local/bin/chain-xray version' 2>"$TMP/err")
  ERR=$(tail -n1 "$TMP/err" 2>/dev/null)
  pv=$(printf '%s\n' "$out" | awk 'NR==1{print $2}')
  [[ "$pv" =~ $vre ]]
}

echo
echo "${B}Сравнение версий Xray${N}"
echo "────────────────────────────────────────────────────────────"
read_key || { echo "${RD}✖${N} ключ не получен"; exit 1; }
pv=""; jump=""
echo "  Подключение к BACKEND $IP:$PORT…"
if ! ask_version ""; then
  echo "${Y}▲${N} не удалось подключиться к BACKEND напрямую${ERR:+: $ERR}"
  while true; do
    printf '%s?%s Подключиться через JumpHost? [Y/n]: ' "$B" "$N"
    IFS= read -r ans </dev/tty || exit 1
    case "$ans" in n | N | no | нет) break ;; esac
    printf '%s?%s Адрес JumpHost (доступ по тому же ключу, порт %s): ' "$B" "$N" "$PORT"
    IFS= read -r jump </dev/tty || exit 1
    jump=${jump//[[:space:]]/}
    [[ "$jump" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "${RD}✖${N} некорректный адрес"; continue; }
    echo "  Подключение к BACKEND через $jump…"
    if ask_version "$jump"; then break; fi
    echo "${Y}▲${N} не удалось и через JumpHost $jump${ERR:+: $ERR}"
    jump=""
  done
fi
echo
if [[ ! "$pv" =~ $vre ]]; then
  echo "  RELAY    $lv"
  echo "  BACKEND  не удалось узнать"
  echo "${Y}▲${N} версии сравнить не удалось"
  exit 2
fi
echo "  RELAY    $lv"
echo "  BACKEND  $pv${jump:+  (через JumpHost $jump)}"
mset PEER_XRAY_VERSION "$pv" 2>/dev/null || true
if [ "$lv" = "$pv" ]; then
  echo "${G}✔${N} Версии совпадают"
  exit 0
fi
echo "${Y}▲${N} Версии различаются"
echo "  Привести BACKEND к версии RELAY: на BACKEND выполните chain-update-bridge, либо пункт «Обновить Xray» в меню ratburrow.sh на RELAY"
exit 3
__CHAIN_EOF_XRAY_COMPARE__

  # BACKEND: firewall — входящие только SSH, с любого адреса. Прочие правила ufw не сбрасываются.
  cat > "$D/ufw-backend.sh" <<'EOF'
set -e
ports=$( {
  ss -tlnp 2>/dev/null | awk '/"sshd"/ { n = split($4, a, ":"); print a[n] }'
  sshd -T 2>/dev/null | awk '/^port / { print $2 }'
  systemctl show ssh.socket -p Listen 2>/dev/null | sed -n 's/^Listen=.*:\([0-9][0-9]*\) (Stream)$/\1/p'
  [ -n "${SSH_CONNECTION:-}" ] && echo "$SSH_CONNECTION" | awk '{ print $4 }'
} | grep -E '^[0-9]+$' | sort -un || true )
[ -n "$ports" ] || { echo "sshd port not found" >&2; exit 1; }
command -v ufw >/dev/null 2>&1 || { apt-get -o DPkg::Lock::Timeout=300 install -y ufw; }
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
for p in $ports; do ufw allow "$p/tcp"; done
ufw --force enable
ufw status
EOF

  # BACKEND: откат моста
  cat > "$D/uninstall-backend.sh" <<'EOF'
[ -x /usr/local/sbin/chain-memory ] && /usr/local/sbin/chain-memory remove >/dev/null 2>&1 || true
systemctl disable --now chain-watchdog.timer chain-bridge chain-update-bridge.timer >/dev/null 2>&1 || true
rm -f /etc/systemd/system/chain-watchdog.service /etc/systemd/system/chain-watchdog.timer /usr/local/bin/chain-watchdog
rm -rf /var/lib/chain-bridge
rm -f /etc/systemd/system/chain-bridge.service /usr/local/bin/chain-xray /usr/local/bin/chain-xray.prev /usr/local/bin/chain-set-relay \
  /etc/systemd/system/chain-update-bridge.service /etc/systemd/system/chain-update-bridge.timer /usr/local/bin/chain-update-bridge /run/chain-update.lock
rm -rf /etc/chain-bridge
userdel chainbridge >/dev/null 2>&1 || true
rm -f /etc/sysctl.d/99-relay-network-tuning.conf /etc/modules-load.d/relay-bbr.conf
systemctl disable --now rb-net-tune.service >/dev/null 2>&1 || true
rm -f /etc/systemd/system/rb-net-tune.service /usr/local/sbin/rb-net-tune
systemctl daemon-reload
rm -f /usr/local/bin/chain-restart-bridge /usr/local/bin/chain-incident /usr/local/bin/chain-autoupdate /etc/logrotate.d/chain-incidents /etc/systemd/journald.conf.d/chain-limits.conf
rm -rf /var/lib/chain-incident
rm -f /var/log/chain-incidents.log /var/log/chain-incidents.log.*
[ -f /root/.ssh/authorized_keys ] && sed -i '/ chain-restart@/d' /root/.ssh/authorized_keys
sysctl --system >/dev/null 2>&1 || true
exit 0
EOF
}
