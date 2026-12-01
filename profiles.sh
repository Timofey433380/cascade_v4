#!/bin/bash
# Ссылки клиентов на уже работающем входе.
# list и show только читают конфиг. add добавляет одного клиента на общий выход.
set -euo pipefail

die() {
  echo "Остановка: $*" >&2
  exit 1
}

usage() {
  echo "Использование: bash profiles.sh list | show [ИМЯ] | add ИМЯ" >&2
  exit 1
}

if [[ "${PROFILES_DRY:-}" != "1" && "$(id -u)" -ne 0 ]]; then
  die "запускайте от root: sudo bash profiles.sh list"
fi

cmd="${1:-}"
name="${2:-}"
case "$cmd" in
  list|show|add) ;;
  *) usage ;;
esac
if [[ "$cmd" == "add" && -z "$name" ]]; then
  usage
fi
if [[ "$cmd" == "list" && -n "$name" ]]; then
  usage
fi

export PROFILES_CMD="$cmd"
export PROFILES_NAME="$name"
export XRAY_CONFIG="${XRAY_CONFIG:-/usr/local/etc/xray/config.json}"
export XRAY_KEYS="${XRAY_KEYS:-/usr/local/etc/xray/.keys}"
export XRAY_SUB="${XRAY_SUB:-/root/subscription.txt}"
export CLIENT_LINK="${CLIENT_LINK:-/root/client.link}"
[[ -f "$XRAY_CONFIG" ]] || die "на этой машине нет конфига Xray"
[[ -f "$XRAY_KEYS" ]] || die "нет файла /usr/local/etc/xray/.keys"

python3 - << 'PY'
import json, os, sys, urllib.request, uuid
from pathlib import Path

def die(msg):
    raise SystemExit("Остановка: " + msg)

cfg_path = Path(os.environ["XRAY_CONFIG"])
keys_path = Path(os.environ["XRAY_KEYS"])
sub_path = Path(os.environ["XRAY_SUB"])
client_link_path = Path(os.environ["CLIENT_LINK"])
cmd = os.environ["PROFILES_CMD"]
asked = os.environ.get("PROFILES_NAME", "").strip()

cfg = json.loads(cfg_path.read_text())
rules = cfg.get("routing", {}).get("rules", [])
clients = cfg["inbounds"][0]["settings"]["clients"]
outs = cfg["outbounds"]

user_route = {}
catch = None
network_rules = 0
for rule in rules:
    if rule.get("user"):
        for user in rule["user"]:
            user_route[user] = rule.get("outboundTag", "")
    if "network" in rule:
        network_rules += 1
        catch = rule.get("outboundTag", "")

by_tag = {}
for item in outs:
    settings = item.get("settings") or {}
    by_tag[item.get("tag", "")] = settings.get("address") or ""

def route_of(email):
    return user_route.get(email) or catch or ""

def label_of(email):
    if len(email) == 2 and email.isascii() and email.isalpha():
        return email.upper()
    return email

def address_of(tag):
    return by_tag.get(tag, "")

rows = keys_path.read_text().splitlines()

def grab(prefix):
    for line in rows:
        if line.startswith(prefix + ":"):
            value = line.split(":", 1)[1].strip()
            if value and " " not in value:
                return value
    die("в .keys нет поля " + prefix)

def entry_ip():
    forced = os.environ.get("ENTRY_IP", "").strip()
    if forced:
        return forced
    if client_link_path.exists():
        raw = client_link_path.read_text(errors="replace").strip()
        try:
            hostport = raw.split("://", 1)[1].split("#", 1)[0].split("@", 1)[1].split("?", 1)[0]
        except IndexError:
            hostport = ""
        if hostport and not hostport.startswith("["):
            ip = hostport.rsplit(":", 1)[0]
            parts = ip.split(".")
            if len(parts) == 4 and all(part.isdigit() and 0 <= int(part) <= 255 for part in parts):
                return ip
    with urllib.request.urlopen("https://ipv4.icanhazip.com", timeout=10) as resp:
        return resp.read().decode().strip()

def link_for(client, ip):
    inbound = cfg["inbounds"][0]
    sni = inbound["streamSettings"]["realitySettings"]["serverNames"][0]
    label = label_of(client.get("email", ""))
    return (
        "vless://%s@%s:%s?security=reality&path=%%2F&host=&mode=auto"
        "&sni=%s&fp=firefox&pbk=%s&sid=%s&spx=%%2F&type=xhttp&encryption=none#%s"
    ) % (client["id"], ip, inbound["port"], sni, grab("Password"), grab("shortsid"), label)

def selected(email):
    if not asked:
        return True
    return email.lower() == asked.lower()

if cmd == "list":
    print("профиль выход адрес")
    for client in clients:
        email = client.get("email", "")
        tag = route_of(email)
        print("%s -> %s %s" % (label_of(email), tag, address_of(tag)))
    if network_rules != 1:
        print("общее_правило=%s" % network_rules)
    raise SystemExit(0)

if cmd == "show":
    ip = entry_ip()
    found = 0
    for client in clients:
        email = client.get("email", "")
        if not selected(email):
            continue
        found += 1
        tag = route_of(email)
        print("%s -> %s %s" % (label_of(email), tag, address_of(tag)))
        print(link_for(client, ip))
        print("")
    if found == 0:
        die("профиль " + asked + " не найден")
    raise SystemExit(0)

if len(asked) != 2 or not asked.isascii() or not asked.isalpha():
    die("имя должно быть из двух латинских букв, например DE")
email = asked.lower()
label = asked.upper()
if any(client.get("email", "").lower() == email for client in clients):
    die("профиль " + label + " уже есть")
if cfg.get("routing", {}).get("domainStrategy") != "IPIfNonMatch":
    die("стратегия маршрута должна остаться IPIfNonMatch")
if network_rules != 1 or "network" not in rules[-1]:
    die("общее правило маршрута должно быть единственным и последним")
if not catch:
    die("не найден общий выход")

old_ids = {client.get("email"): client.get("id") for client in clients}
ip = entry_ip()
client_id = str(uuid.uuid4())
clients.append({"email": email, "id": client_id, "flow": ""})
for client in clients:
    if client.get("email") in old_ids and client.get("id") != old_ids[client.get("email")]:
        die("изменился идентификатор существующего профиля")
link = link_for(clients[-1], ip)
tag = route_of(email)
if tag != catch:
    die("новый профиль попал не на общий выход")

out_cfg = Path("/tmp/xray-config-profile.json")
out_sub = Path("/tmp/subscription-profile.txt")
old_lines = sub_path.read_text().splitlines() if sub_path.exists() else []
if any(line.strip().endswith("#" + label) for line in old_lines):
    die("в подписке уже есть имя " + label)
text = "\n".join([line for line in old_lines if line.strip()] + [link]) + "\n"
out_cfg.write_text(json.dumps(cfg, indent=2, ensure_ascii=False) + "\n")
out_sub.write_text(text)
print("prepared profile=%s -> %s %s" % (label, tag, address_of(tag)))
print("PROFILE_LINK")
print(link)
PY

if [[ "$cmd" != "add" ]]; then
  exit 0
fi

[[ -s /tmp/xray-config-profile.json && -s /tmp/subscription-profile.txt ]] || die "скрипт не подготовил профиль"
echo "Профиль ${name^^} пойдёт на общий выход. Текущие профили сохраняются."
echo "Xray перезапустится на пару секунд. Enter продолжает, Ctrl+C отменяет."
read -r _

export XRAY_LOCATION_ASSET="${XRAY_LOCATION_ASSET:-/usr/local/share/xray}"
if [[ "${PROFILES_DRY:-}" != "1" ]]; then
  /usr/local/bin/xray run -test -c /tmp/xray-config-profile.json
fi

stamp="$(date +%Y%m%d%H%M%S)"
backup="${XRAY_CONFIG}.before-profile-${name,,}-${stamp}"
sub_backup="${XRAY_SUB}.before-profile-${name,,}-${stamp}"
cp -a "$XRAY_CONFIG" "$backup"
had_sub=0
if [[ -f "$XRAY_SUB" ]]; then
  cp -a "$XRAY_SUB" "$sub_backup"
  had_sub=1
fi

restore() {
  cp -a "$backup" "$XRAY_CONFIG"
  if [[ "$had_sub" -eq 1 ]]; then
    cp -a "$sub_backup" "$XRAY_SUB"
  else
    rm -f "$XRAY_SUB"
  fi
  if [[ "${PROFILES_DRY:-}" != "1" ]]; then
    systemctl restart xray || true
  fi
  echo "ROLLED_BACK"
}

cp /tmp/xray-config-profile.json "$XRAY_CONFIG"
cp /tmp/subscription-profile.txt "$XRAY_SUB"
chmod 600 "$XRAY_SUB" || true

if [[ "${PROFILES_DRY:-}" == "1" ]]; then
  echo "dry profile=${name^^}"
  echo "RESULT=ok"
  exit 0
fi

if ! /usr/local/bin/xray run -test -c "$XRAY_CONFIG"; then
  restore
  die "проверка конфига не прошла, возвращён прежний файл $backup"
fi
systemctl restart xray
sleep 1
if ! systemctl is-active --quiet xray; then
  restore
  die "служба xray не активна, возвращён прежний конфиг $backup"
fi

echo ""
grep "#${name^^}$" "$XRAY_SUB"
echo "Подписка: $XRAY_SUB"
echo "Копия конфига: $backup"
echo "active=$(systemctl is-active xray)"
echo "RESULT=ok"
