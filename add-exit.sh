#!/bin/bash
# Подключает новый выход к уже работающему входному серверу.
# Ядро не переустанавливает. Прежние профили и общее правило маршрута сохраняет.
# Спрашивает ссылку выходного сервера и имя профиля из двух латинских букв.
set -euo pipefail

die() {
  echo "Остановка: $*" >&2
  exit 1
}

prompt() {
  local __var="$1" text="$2" reply
  while true; do
    read -rp "$text: " reply
    reply="${reply//$'\r'/}"
    if [[ -n "$reply" ]]; then
      printf -v "$__var" '%s' "$reply"
      return
    fi
    echo "Пустое значение не подходит."
  done
}

[[ "$(id -u)" -eq 0 ]] || die "запускайте от root: sudo bash add-exit.sh"
[[ -f /usr/local/etc/xray/config.json ]] || die "на этой машине нет конфига Xray. Для пустого входа запускают entry.sh."
[[ -f /usr/local/etc/xray/.keys ]] || die "нет файла /usr/local/etc/xray/.keys"
[[ -x /usr/local/bin/xray ]] || die "нет /usr/local/bin/xray"
ver="$(/usr/local/bin/xray version 2>&1 || true)"
first="${ver%%$'\n'*}"
printf '%s\n' "$ver" | grep -q "Xray 26.6.27" || die "нужно ядро Xray 26.6.27, сейчас: ${first}"

echo "Текущий файл /root/exit.link не изменяется. Новая клиентская ссылка появится в конце."
prompt EXIT_LINK "Ссылка выходного сервера"
[[ "$EXIT_LINK" == vless://* && "$EXIT_LINK" != *" "* ]] || die "нужна одна ссылка vless:// без пробелов"
if ! printf '%s' "$EXIT_LINK" | python3 -c 'import sys; sys.stdin.buffer.read().decode("ascii")'; then
  die "в ссылке есть символ вне латиницы. Вставьте её ещё раз одной строкой."
fi

prompt NAME "Имя профиля, две латинские буквы"
NAME="$(printf '%s' "$NAME" | tr '[:lower:]' '[:upper:]')"
[[ "$NAME" =~ ^[A-Z]{2}$ ]] || die "имя должно быть из двух латинских букв, например BR"

umask 077
printf '%s\n' "$EXIT_LINK" > /root/new-exit.link
chmod 600 /root/new-exit.link
trap 'rm -f /root/new-exit.link' EXIT

export PROFILE="$NAME"
export LINK_FILE=/root/new-exit.link
export XRAY_CONFIG=/usr/local/etc/xray/config.json
export XRAY_KEYS=/usr/local/etc/xray/.keys
export XRAY_SUB=/root/subscription.txt
export XRAY_OUT=/tmp/xray-config-new.json
export XRAY_NEWSUB=/tmp/subscription-new.txt

python3 - << 'PY'
import json, os, socket, urllib.parse, urllib.request, uuid
from pathlib import Path

def die(msg):
    raise SystemExit(msg)

link_file = Path(os.environ["LINK_FILE"])
cfg_path = Path(os.environ["XRAY_CONFIG"])
keys_path = Path(os.environ["XRAY_KEYS"])
sub_path = Path(os.environ["XRAY_SUB"])
out_path = Path(os.environ["XRAY_OUT"])
newsub_path = Path(os.environ["XRAY_NEWSUB"])
label = os.environ["PROFILE"].strip()
if len(label) != 2 or not label.isascii() or not label.isalpha():
    die("имя должно быть из двух латинских букв")
email, show = label.lower(), label.upper()

try:
    raw = link_file.read_bytes().decode("ascii").strip()
except UnicodeDecodeError:
    die("ссылка содержит символ вне латиницы. Вставьте её ещё раз одной строкой.")
if not raw.startswith("vless://") or any(ch.isspace() for ch in raw):
    die("нужна одна ссылка vless:// без пробелов")
rest = raw[8:]
if "#" in rest:
    rest = rest.split("#", 1)[0]
uid, rest = rest.split("@", 1)
hostport, query = (rest.split("?", 1) + [""])[:2]
if hostport.startswith("["):
    die("нужен IPv4 выходного сервера")
address, port_s = hostport.rsplit(":", 1)
try:
    port = int(port_s)
except ValueError:
    die("в ссылке не читается порт")
if port < 1 or port > 65535:
    die("в ссылке не читается порт")
q = {}
for pair in query.split("&"):
    if "=" not in pair:
        continue
    key, value = pair.split("=", 1)
    q[urllib.parse.unquote(key)] = urllib.parse.unquote(value)
need = (("security", "reality"), ("type", "tcp"), ("flow", "xtls-rprx-vision"))
for key, exp in need:
    if q.get(key) != exp:
        die("в ссылке поле " + key + " должно быть " + exp)
for key in ("pbk", "sni", "sid", "fp"):
    if not q.get(key) or any(ch.isspace() for ch in q[key]):
        die("в ссылке нет поля " + key)

cfg = json.loads(cfg_path.read_text())
if cfg.get("routing", {}).get("domainStrategy") != "IPIfNonMatch":
    die("стратегия маршрута должна остаться IPIfNonMatch")
rules = cfg["routing"]["rules"]
hit = [i for i, rule in enumerate(rules) if "network" in rule]
if len(hit) != 1 or hit[0] != len(rules) - 1:
    die("общее правило маршрута должно быть единственным и последним")
catch_all = rules[-1].get("outboundTag")
clients = cfg["inbounds"][0]["settings"]["clients"]
if email in {client.get("email") for client in clients}:
    die("профиль " + email + " уже есть")
outs = cfg["outbounds"]
tag = "vless-" + address
if any(item.get("tag") == tag for item in outs):
    die("исходящее " + tag + " уже есть")
if any((item.get("settings") or {}).get("address") == address for item in outs):
    die("адрес " + address + " уже подключён")
old = sub_path.read_text().splitlines() if sub_path.exists() else []
if any(line.strip().endswith("#" + show) for line in old):
    die("в подписке уже есть имя " + show)

if os.environ.get("SKIP_TCP") != "1":
    try:
        socket.create_connection((address, port), 5).close()
    except OSError as exc:
        die("с этой машины нет связи с %s:%s (%s)" % (address, port, exc.__class__.__name__))
    print("tcp_open %s:%s" % (address, port))

rows = keys_path.read_text().splitlines()

def grab(needle):
    vals = [line.split(": ", 1)[1].strip() for line in rows if needle in line and ": " in line]
    if not vals or not vals[0] or " " in vals[0]:
        die("в .keys нет поля " + needle)
    return vals[0]

pbk = grab("Password")
sid = grab("shortsid")
sni = cfg["inbounds"][0]["streamSettings"]["realitySettings"]["serverNames"][0]
listen_port = cfg["inbounds"][0]["port"]
entry_ip = os.environ.get("ENTRY_IP", "").strip()
if not entry_ip:
    with urllib.request.urlopen("https://ipv4.icanhazip.com", timeout=10) as resp:
        entry_ip = resp.read().decode().strip()
client_id = str(uuid.uuid4())
clients.append({"email": email, "id": client_id, "flow": ""})
outs.append({
    "protocol": "vless",
    "tag": tag,
    "settings": {
        "address": address,
        "port": port,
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
})
rules.insert(hit[0], {"type": "field", "user": [email], "outboundTag": tag})
if "network" not in rules[-1] or rules[-1].get("outboundTag") != catch_all:
    die("общее правило маршрута сместилось")
link = (
    "vless://%s@%s:%s?security=reality&path=%%2F&host=&mode=auto"
    "&sni=%s&fp=firefox&pbk=%s&sid=%s&spx=%%2F&type=xhttp"
    "&encryption=none#%s"
) % (client_id, entry_ip, listen_port, sni, pbk, sid, show)
kept = [line for line in old if line.strip()]
text = "\n".join(kept + [link]) + "\n"
out_path.write_text(json.dumps(cfg, indent=2, ensure_ascii=False) + "\n")
os.chmod(out_path, 0o644)
newsub_path.write_text(text)
os.chmod(newsub_path, 0o600)
order = []
for rule in rules:
    if rule.get("user"):
        order.append("%s->%s" % (rule["user"][0], rule["outboundTag"]))
    else:
        order.append(rule.get("outboundTag"))
names = [line.rsplit("#", 1)[-1] for line in text.splitlines()]
print("prepared tag=%s address=%s port=%s profile=%s" % (tag, address, port, show))
print("rules=" + ",".join(order))
print("subscription_names=" + ",".join(names))
print("catch_all=" + catch_all)
PY

[[ -s /tmp/xray-config-new.json && -s /tmp/subscription-new.txt ]] || die "скрипт не подготовил конфиг"
/usr/local/bin/xray run -test -c /tmp/xray-config-new.json
echo "test_exit=0"

stamp="$(date +%Y%m%d%H%M%S)"
backup="/usr/local/etc/xray/config.json.before-${NAME,,}-${stamp}"
sub_backup="/root/subscription.txt.before-${NAME,,}-${stamp}"
cp -a /usr/local/etc/xray/config.json "$backup"
had_sub=0
if [[ -f /root/subscription.txt ]]; then
  cp -a /root/subscription.txt "$sub_backup"
  had_sub=1
fi

restore() {
  cp -a "$backup" /usr/local/etc/xray/config.json
  if [[ "$had_sub" -eq 1 ]]; then
    cp -a "$sub_backup" /root/subscription.txt
  else
    rm -f /root/subscription.txt
  fi
  systemctl restart xray || true
}

cp /tmp/xray-config-new.json /usr/local/etc/xray/config.json
cp /tmp/subscription-new.txt /root/subscription.txt
chmod 600 /root/subscription.txt

if ! /usr/local/bin/xray run -test -c /usr/local/etc/xray/config.json; then
  restore
  die "проверка конфига не прошла, возвращён прежний файл $backup"
fi
systemctl restart xray
sleep 0.5
if ! systemctl is-active --quiet xray; then
  restore
  die "служба xray не активна, возвращён прежний конфиг $backup"
fi

echo ""
echo "Ссылка для INCY. Это профиль на входном сервере."
grep "#${NAME}$" /root/subscription.txt
echo ""
echo "QR-код:"
if command -v qrencode >/dev/null 2>&1; then
  grep "#${NAME}$" /root/subscription.txt | qrencode -t ansiutf8 || true
fi
echo "Подписка: /root/subscription.txt"
echo "Копия конфига: $backup"
echo "xray=26.6.27"
echo "active=$(systemctl is-active xray)"
echo "profile=${NAME}"
jq -r '.routing.domainStrategy, .routing.rules[-1].outboundTag' /usr/local/etc/xray/config.json
awk -F'#' '{print $NF}' /root/subscription.txt
echo "RESULT=ok"
