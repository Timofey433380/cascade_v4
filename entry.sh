#!/bin/bash
# Установщик входного сервера каскада. Только для пустой машины.
# Ставит Xray 26.6.27 сразу, VLESS + XHTTP + REALITY и маршрут на выход.
# Ссылку подписки не создаёт.
set -euo pipefail

XRAY_VERSION="v26.6.27"
GEO_IP_URL="https://github.com/runetfreedom/russia-v2ray-rules-dat/releases/latest/download/geoip.dat"
GEO_SITE_URL="https://github.com/runetfreedom/russia-v2ray-rules-dat/releases/latest/download/geosite.dat"

die() {
  echo "Остановка: $*" >&2
  exit 1
}

[[ "$(id -u)" -eq 0 ]] || die "запускайте от root: sudo bash entry.sh"
[[ ! -e /usr/local/etc/xray/.cascade-installed ]] || die "каскад на этой машине уже установлен. Скрипт рассчитан на пустую машину."
[[ ! -e /usr/local/etc/xray/config.json ]] || die "конфиг Xray уже есть. Новый выход на работающем входе подключают скриптом add-exit.sh."

valid_ipv4() {
  local ip="$1" octet
  [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for octet in "${BASH_REMATCH[@]:1:4}"; do
    ((10#$octet <= 255)) || return 1
  done
}

valid_port() {
  [[ "$1" =~ ^[0-9]+$ ]] || return 1
  ((10#$1 >= 1 && 10#$1 <= 65535)) || return 1
}

prompt() {
  local __var="$1" text="$2" default="${3:-}" reply
  if [[ -n "$default" ]]; then
    read -rp "$text [$default]: " reply
    printf -v "$__var" '%s' "${reply:-$default}"
  else
    while true; do
      read -rp "$text: " reply
      if [[ -n "$reply" ]]; then
        printf -v "$__var" '%s' "$reply"
        return
      fi
      echo "Пустое значение не подходит."
    done
  fi
}

echo "Вставьте одну строку, которую напечатал установщик выходного сервера."
while true; do
  read -rp "Ссылка выходного сервера: " EXIT_LINK
  EXIT_LINK="${EXIT_LINK//$'\r'/}"
  if [[ "$EXIT_LINK" == vless://* && "$EXIT_LINK" != *" "* ]]; then
    break
  fi
  echo "Нужна одна ссылка vless:// без пробелов."
done
umask 077
printf '%s\n' "$EXIT_LINK" > /root/exit.link
chmod 600 /root/exit.link
umask 022

prompt PORT "Порт для клиентов" "443"
valid_port "$PORT" || die "порт должен быть от 1 до 65535"
if command -v ss >/dev/null 2>&1 && ss -lntH | awk '{print $4}' | grep -Eq "(^|:|])${PORT}$"; then
  die "порт ${PORT} уже занят"
fi

echo "Ставлю пакеты."
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y curl ca-certificates wget python3 jq openssl qrencode

python3 - << 'PY'
import socket, sys, urllib.parse
from pathlib import Path

raw = Path("/root/exit.link").read_text().strip()
if not raw.startswith("vless://"):
    sys.exit("это не ссылка vless://")
rest = raw[8:]
frag = ""
if "#" in rest:
    rest, frag = rest.split("#", 1)
    frag = urllib.parse.unquote(frag)
uid, rest = rest.split("@", 1)
hostport, query = (rest.split("?", 1) + [""])[:2]
if hostport.startswith("["):
    sys.exit("нужен IPv4 выходного сервера")
address, port_s = hostport.rsplit(":", 1)
port = int(port_s)
q = {}
for pair in query.split("&"):
    if "=" not in pair:
        continue
    key, value = pair.split("=", 1)
    q[urllib.parse.unquote(key)] = urllib.parse.unquote(value)
need = (("security", "reality"), ("type", "tcp"), ("flow", "xtls-rprx-vision"))
for key, exp in need:
    if q.get(key) != exp:
        sys.exit("в ссылке поле " + key + " должно быть " + exp)
for key in ("pbk", "sni", "sid", "fp"):
    if not q.get(key) or any(ch.isspace() for ch in q[key]):
        sys.exit("в ссылке нет поля " + key)
tag = frag or "exit"
if not tag.isascii() or not all(ch.isalnum() or ch in "._-" for ch in tag):
    sys.exit("имя после # содержит недопустимые символы")
try:
    socket.create_connection((address, port), 5).close()
except OSError as exc:
    sys.exit("с этой машины нет связи с %s:%s (%s). Сначала откройте порт на выходном сервере." % (address, port, exc.__class__.__name__))
print("tcp_open %s:%s" % (address, port))
PY

if ! sysctl net.ipv4.tcp_congestion_control | grep -q '= bbr$'; then
  grep -q '^net.core.default_qdisc=fq$' /etc/sysctl.conf || echo 'net.core.default_qdisc=fq' >> /etc/sysctl.conf
  grep -q '^net.ipv4.tcp_congestion_control=bbr$' /etc/sysctl.conf || echo 'net.ipv4.tcp_congestion_control=bbr' >> /etc/sysctl.conf
  sysctl -w net.core.default_qdisc=fq >/dev/null
  sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null
fi

echo "Ставлю ядро ${XRAY_VERSION}."
curl -fsSL -o /tmp/install-release.sh https://github.com/XTLS/Xray-install/raw/main/install-release.sh
bash /tmp/install-release.sh install --version "$XRAY_VERSION" --without-geodata
hash -r
ver="$(/usr/local/bin/xray version)"
printf '%s\n' "${ver%%$'\n'*}"
printf '%s\n' "$ver" | grep -q "Xray 26.6.27" || die "установилось другое ядро"

PUBLIC_IP="$(curl -4 -fsS --max-time 10 https://ipv4.icanhazip.com | tr -d '[:space:]' || true)"
if ! valid_ipv4 "${PUBLIC_IP:-}"; then
  prompt PUBLIC_IP "Внешний IPv4 этой машины"
  valid_ipv4 "$PUBLIC_IP" || die "нужен внешний IPv4 этой машины"
fi

export PORT PUBLIC_IP
python3 - << 'PY'
import json, os, subprocess, urllib.parse
from pathlib import Path

port = int(os.environ["PORT"])
public_ip = os.environ["PUBLIC_IP"]
xray = "/usr/local/bin/xray"
raw = Path("/root/exit.link").read_text().strip()
rest = raw[8:]
frag = ""
if "#" in rest:
    rest, frag = rest.split("#", 1)
    frag = urllib.parse.unquote(frag)
uid, rest = rest.split("@", 1)
hostport, query = (rest.split("?", 1) + [""])[:2]
address, port_s = hostport.rsplit(":", 1)
exit_port = int(port_s)
q = {}
for pair in query.split("&"):
    if "=" not in pair:
        continue
    key, value = pair.split("=", 1)
    q[urllib.parse.unquote(key)] = urllib.parse.unquote(value)
tag = frag or "exit"

def field(text, prefix):
    for line in text.splitlines():
        if line.startswith(prefix):
            return line.split(":", 1)[1].strip()
    raise SystemExit("xray x25519 не напечатал " + prefix)

keys = subprocess.check_output([xray, "x25519"], text=True)
private = field(keys, "PrivateKey:")
public = field(keys, "Password")
client = subprocess.check_output([xray, "uuid"], text=True).strip()
short = subprocess.check_output(["openssl", "rand", "-hex", "8"], text=True).strip()

cfg = {
    "log": {"loglevel": "warning"},
    "routing": {
        "domainStrategy": "IPIfNonMatch",
        "rules": [
            {
                "type": "field",
                "outboundTag": "direct",
                "domain": [
                    "ext:geosite.dat:ru-available-only-inside",
                    "regexp:.*\\.ru$",
                    "regexp:.*\\.su$",
                    "regexp:.*\\.xn--p1ai$",
                ],
            },
            {
                "type": "field",
                "outboundTag": "direct",
                "ip": ["ext:geoip.dat:ru"],
            },
            {
                "type": "field",
                "outboundTag": "block",
                "domain": ["geosite:category-ads-all"],
            },
            {
                "type": "field",
                "outboundTag": tag,
                "network": "TCP,UDP",
            },
        ],
    },
    "inbounds": [{
        "listen": "0.0.0.0",
        "port": port,
        "protocol": "vless",
        "settings": {
            "clients": [{"email": "main", "id": client, "flow": ""}],
            "decryption": "none",
        },
        "streamSettings": {
            "network": "xhttp",
            "xhttpSettings": {"path": "/"},
            "security": "reality",
            "realitySettings": {
                "show": False,
                "target": "github.com:443",
                "serverNames": ["github.com", "www.github.com"],
                "privateKey": private,
                "minClientVer": "",
                "maxClientVer": "",
                "maxTimeDiff": 0,
                "shortIds": [short],
            },
        },
        "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic"]},
    }],
    "outbounds": [
        {"protocol": "blackhole", "tag": "block"},
        {
            "tag": "direct",
            "protocol": "freedom",
            "settings": {"domainStrategy": "AsIs", "redirect": "", "noises": []},
        },
        {
            "protocol": "vless",
            "tag": tag,
            "settings": {
                "address": address,
                "port": exit_port,
                "id": uid,
                "flow": "xtls-rprx-vision",
                "encryption": "none",
                "testseed": [900, 500, 900, 256],
            },
            "streamSettings": {
                "network": "tcp",
                "security": "reality",
                "realitySettings": {
                    "publicKey": q["pbk"],
                    "fingerprint": q["fp"],
                    "serverName": q["sni"],
                    "shortId": q["sid"],
                    "spiderX": q.get("spx") or "/",
                    "mldsa65Verify": "",
                },
                "tcpSettings": {"header": {"type": "none"}},
            },
        },
    ],
    "policy": {"levels": {"0": {"handshake": 3, "connIdle": 180}}},
}

etc = Path("/usr/local/etc/xray")
etc.mkdir(parents=True, exist_ok=True)
(etc / "config.json").write_text(json.dumps(cfg, indent=2, ensure_ascii=False) + "\n")
os.chmod(etc / "config.json", 0o644)
(etc / ".keys").write_text(
    "shortsid: %s\nuuid: %s\nPrivateKey: %s\nPassword: %s\n" % (short, client, private, public)
)
os.chmod(etc / ".keys", 0o600)
link = (
    "vless://%s@%s:%s?security=reality&path=%%2F&host=&mode=auto&sni=github.com"
    "&fp=firefox&pbk=%s&sid=%s&spx=%%2F&type=xhttp&encryption=none#main"
) % (client, public_ip, port, public, short)
Path("/root/client.link").write_text(link + "\n")
os.chmod("/root/client.link", 0o600)
print("config_written tag=%s" % tag)
PY

cat > /usr/local/bin/userlist << 'EOF'
#!/bin/bash
mapfile -t emails < <(jq -r '.inbounds[0].settings.clients[].email' /usr/local/etc/xray/config.json)
if [[ ${#emails[@]} -eq 0 ]]; then
  echo "Список клиентов пуст"
  exit 1
fi
echo "Список клиентов:"
for i in "${!emails[@]}"; do
  echo "$((i + 1)). ${emails[$i]}"
done
EOF

cat > /usr/local/bin/mainuser << 'EOF'
#!/bin/bash
port="$(jq -r '.inbounds[0].port' /usr/local/etc/xray/config.json)"
uuid="$(awk -F': ' '/^uuid: / {print $2}' /usr/local/etc/xray/.keys)"
pbk="$(awk -F': ' '/^Password: / {print $2}' /usr/local/etc/xray/.keys)"
sid="$(awk -F': ' '/^shortsid: / {print $2}' /usr/local/etc/xray/.keys)"
sni="$(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0]' /usr/local/etc/xray/config.json)"
ip="$(curl -4 -fsS --max-time 10 https://ipv4.icanhazip.com | tr -d '[:space:]')"
link="vless://${uuid}@${ip}:${port}?security=reality&path=%2F&host=&mode=auto&sni=${sni}&fp=firefox&pbk=${pbk}&sid=${sid}&spx=%2F&type=xhttp&encryption=none#main"
umask 077
printf '%s\n' "$link" > /root/client.link
echo ""
echo "Ссылка клиента. Это не ссылка подписки."
echo "$link"
echo ""
echo "QR-код:"
echo "$link" | qrencode -t ansiutf8
EOF

cat > /usr/local/bin/newuser << 'EOF'
#!/bin/bash
read -rp "Введите имя пользователя (email): " email
if [[ -z "$email" || "$email" == *" "* ]]; then
  echo "Имя пользователя не может быть пустым или содержать пробелы."
  exit 1
fi
if jq -e --arg email "$email" '.inbounds[0].settings.clients[] | select(.email == $email)' /usr/local/etc/xray/config.json >/dev/null; then
  echo "Пользователь с таким именем уже существует."
  exit 1
fi
uuid="$(/usr/local/bin/xray uuid)"
jq --arg email "$email" --arg uuid "$uuid" \
  '.inbounds[0].settings.clients += [{"email": $email, "id": $uuid, "flow": ""}]' \
  /usr/local/etc/xray/config.json > /tmp/xray-user.json
mv /tmp/xray-user.json /usr/local/etc/xray/config.json
systemctl restart xray
port="$(jq -r '.inbounds[0].port' /usr/local/etc/xray/config.json)"
pbk="$(awk -F': ' '/^Password: / {print $2}' /usr/local/etc/xray/.keys)"
sid="$(awk -F': ' '/^shortsid: / {print $2}' /usr/local/etc/xray/.keys)"
sni="$(jq -r '.inbounds[0].streamSettings.realitySettings.serverNames[0]' /usr/local/etc/xray/config.json)"
ip="$(curl -4 -fsS --max-time 10 https://ipv4.icanhazip.com | tr -d '[:space:]')"
link="vless://${uuid}@${ip}:${port}?security=reality&path=%2F&host=&mode=auto&sni=${sni}&fp=firefox&pbk=${pbk}&sid=${sid}&spx=%2F&type=xhttp&encryption=none#${email}"
echo ""
echo "Ссылка клиента. Это не ссылка подписки."
echo "$link"
echo ""
echo "$link" | qrencode -t ansiutf8
EOF

cat > /usr/local/bin/rmuser << 'EOF'
#!/bin/bash
mapfile -t emails < <(jq -r '.inbounds[0].settings.clients[].email' /usr/local/etc/xray/config.json)
if [[ ${#emails[@]} -eq 0 ]]; then
  echo "Нет клиентов для удаления."
  exit 1
fi
echo "Список клиентов:"
for i in "${!emails[@]}"; do
  echo "$((i + 1)). ${emails[$i]}"
done
read -rp "Введите номер клиента для удаления: " choice
if ! [[ "$choice" =~ ^[0-9]+$ ]] || ((choice < 1 || choice > ${#emails[@]})); then
  echo "Номер должен быть от 1 до ${#emails[@]}"
  exit 1
fi
selected="${emails[$((choice - 1))]}"
if [[ "$selected" == "main" ]]; then
  echo "Пользователя main не удаляют: его ссылка лежит в /root/client.link."
  exit 1
fi
jq --arg email "$selected" '(.inbounds[0].settings.clients) |= map(select(.email != $email))' \
  /usr/local/etc/xray/config.json > /tmp/xray-user.json
mv /tmp/xray-user.json /usr/local/etc/xray/config.json
systemctl restart xray
echo "Клиент $selected удалён."
EOF

cat > /usr/local/bin/sharelink << 'EOF'
#!/bin/bash
exec /usr/local/bin/mainuser
EOF
chmod 755 /usr/local/bin/userlist /usr/local/bin/mainuser /usr/local/bin/newuser /usr/local/bin/rmuser /usr/local/bin/sharelink

mkdir -p /usr/local/share/renewgeo /usr/local/share/xray
cat > /usr/local/share/renewgeo/renewgeofiles << EOF
#!/bin/bash
set -euo pipefail
tmp=\$(mktemp -d)
trap 'rm -rf "\$tmp"' EXIT
wget -q -O "\$tmp/geoip.dat" "$GEO_IP_URL"
wget -q -O "\$tmp/geosite.dat" "$GEO_SITE_URL"
test "\$(stat -c%s "\$tmp/geoip.dat")" -gt 100000
test "\$(stat -c%s "\$tmp/geosite.dat")" -gt 100000
changed=0
for name in geoip.dat geosite.dat; do
  if ! cmp -s "\$tmp/\$name" "/usr/local/share/xray/\$name"; then
    install -m 644 "\$tmp/\$name" "/usr/local/share/xray/\$name"
    changed=1
  fi
done
if [[ "\$changed" -eq 1 ]]; then
  systemctl restart xray
fi
EOF
chmod 755 /usr/local/share/renewgeo/renewgeofiles

echo "Скачиваю геофайлы."
tmp="$(mktemp -d)"
wget -q -O "$tmp/geoip.dat" "$GEO_IP_URL"
wget -q -O "$tmp/geosite.dat" "$GEO_SITE_URL"
test "$(stat -c%s "$tmp/geoip.dat")" -gt 100000
test "$(stat -c%s "$tmp/geosite.dat")" -gt 100000
install -m 644 "$tmp/geoip.dat" /usr/local/share/xray/geoip.dat
install -m 644 "$tmp/geosite.dat" /usr/local/share/xray/geosite.dat
rm -rf "$tmp"

current=/tmp/cron.cascade
crontab -l > "$current" 2>/dev/null || true
grep -v renewgeofiles "$current" > "${current}.new" || true
echo '17 */6 * * * bash /usr/local/share/renewgeo/renewgeofiles' >> "${current}.new"
crontab "${current}.new"
rm -f "$current" "${current}.new"

export XRAY_LOCATION_ASSET=/usr/local/share/xray
/usr/local/bin/xray run -test -c /usr/local/etc/xray/config.json

if command -v ufw >/dev/null 2>&1 && ufw status | grep -q "Status: active"; then
  ufw allow "${PORT}/tcp"
  ufw allow "${PORT}/udp"
  echo "Файрвол уже был включён. Для клиентов открыт порт ${PORT}."
else
  echo "Локальный файрвол выключен, скрипт его не включает. Порт ${PORT} должен быть открыт в панели хостера."
fi

systemctl restart xray
sleep 0.5
systemctl is-active --quiet xray || die "служба xray не активна"
touch /usr/local/etc/xray/.cascade-installed

echo ""
echo "Ссылка клиента. В приложение добавляют её. Ссылку подписки скрипт не создаёт."
cat /root/client.link
echo "QR-код:"
qrencode -t ansiutf8 < /root/client.link || true
echo "Файл: /root/client.link"
echo "Стратегия: $(jq -r '.routing.domainStrategy' /usr/local/etc/xray/config.json)"
echo "xray=26.6.27"
echo "active=$(systemctl is-active xray)"
echo "port=${PORT}"
echo "geo_cron=every-6h-minute-17"
echo "RESULT=ok"
