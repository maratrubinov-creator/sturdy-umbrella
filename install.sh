#!/usr/bin/env bash
# install.sh — установка и управление оригинальной MHSanaei/3x-ui v3.12.0.
# Целевая среда: выделенный чистый VPS с systemd. Запуск из сохранённого файла.
# Начало: sudo bash install.sh install     Справка: bash install.sh --help
# Источники форматов и архитектуры:
# https://github.com/MHSanaei/3x-ui/releases/tag/v3.12.0
# https://docs.sanaei.dev/docs/reference/api/clients/
# https://docs.sanaei.dev/docs/reference/api/hosts/
# https://xtls.github.io/en/config/transports/hysteria.html
# https://github.com/xPROMSx/3x-ui-auto-nginx
# https://github.com/itsnotkubrick/3X-UI_KIT
# https://github.com/mozaroc/3x-ui-pro
# https://github.com/GFW4Fun/x-ui-pro
# Часть 1. Настройки, конфигуратор, проверка и установка.
# Резервный архив содержит ключи TLS, пароли и токены. Храните его как ключ SSH.
set -Eeuo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
unset CDPATH
S=/etc/xui-mgr
DB=/etc/x-ui/x-ui.db
APP=/usr/local/x-ui
MGR=/usr/local/bin/xui-mgr
NG=/etc/nginx/nginx.conf
LE=/etc/letsencrypt/xui-mgr
WEBROOT=/var/www/acme
HOOK=/etc/letsencrypt/renewal-hooks/deploy/65-xui-mgr
TUNE=/etc/sysctl.d/99-xui-network-tuning.conf
MOD=/etc/modules-load.d/xui-mgr-bbr.conf
BACK=/var/backups/xui-mgr
SITE=/var/www/html/xui-mgr
RELEASE=v3.12.0
SELF=$(readlink -f -- "$0")
TMP=''
ACTIVE_ROLLBACK=0
say() { printf '%s\n' "$*"; }
die() { say "$*" >&2; exit 1; }
yesno() { local a; read -r -p "$1 [y/N] " a; [[ $a == [yY] || $a == [дД] ]]; }
ask() { local v; read -r -p "$1 [$2] " v; printf '%s' "${v:-$2}"; }
require_root() { [[ $EUID -eq 0 ]] || die 'Запустите через sudo.'; }
help_text() {
    cat <<'HELP'
sudo bash install.sh install       первичная установка / продолжение прерванной
sudo xui-mgr                      интерактивное меню (также sudo xm)
sudo xui-mgr status | access | diag | tunnels [клиент]
sudo xui-mgr list | add ИМЯ | del ИМЯ | links ИМЯ
sudo xui-mgr options | domains     смена настроек с сохранением подписок
sudo xui-mgr backup               закрытый архив в /var/backups/xui-mgr
sudo xui-mgr restore /путь/к/своему.tar.gz
sudo xui-mgr renew [--dry-run]     проверка автоматического продления
sudo xui-mgr uninstall            предложить бэкап, затем удалить установку
bash install.sh --check            локальная проверка генератора, без root
На новой машине можно сразу запустить sudo bash install.sh restore /путь/к/архиву.
HELP
}

py() {
    python3 - "$@" <<'XUI_PYTHON'
# Вложенный модуль использует стандартную библиотеку для JSON, TLS и SQLite.
# Все секреты читаются из закрытых файлов, а пользовательские данные SQL
# передаются параметрами. Внешние HTTP-запросы панели здесь не используются.
import base64
import hashlib
import http.client
import ipaddress
import json
import os
import re
import secrets
import shutil
import socket
import sqlite3
import ssl
import subprocess
import sys
import tarfile
import time
import uuid
from pathlib import Path, PurePosixPath
from urllib.parse import urlsplit, parse_qs, quote

ROOT = Path("/etc/xui-mgr")
STATE = ROOT / "state.json"
PANEL = Path("/usr/local/x-ui")
DB = Path("/etc/x-ui/x-ui.db")
NGINX = Path("/etc/nginx/nginx.conf")
LE = Path("/etc/letsencrypt/xui-mgr")
SITE = Path("/var/www/html/xui-mgr")
LABELS = {"reality": "REALITY", "hy": "Hysteria2", "ws": "WebSocket", "xhttp": "XHTTP"}
VISION = "xtls-rprx-vision"


def fail(message):
    raise SystemExit(message)


def dump(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"))


def atomic(path, data, mode=0o600):
    import tempfile
    fd, filename = tempfile.mkstemp(dir=path.parent, prefix=".xui-")
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data if isinstance(data, bytes) else data.encode())
            stream.flush()
            os.fsync(stream.fileno())
        os.chmod(filename, mode)
        os.replace(filename, path)
    finally:
        Path(filename).unlink(missing_ok=True)


def fqdn(value):
    value = value.strip().rstrip(".").lower().encode("idna").decode()
    labels = value.split(".")
    if len(labels) < 2 or len(value) > 253 or not all(
        re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", x) for x in labels
    ) or not re.search("[a-z]", labels[-1]):
        fail("Введите полное DNS-имя, например vpn.example.org.")
    return value


def domains(s):
    return sorted(set(filter(None, (s["panel"], s["reality"], s["cdn"]))))


def direct(s):
    return s["reality"] or s["panel"]


def lineage(s):
    return "origin-" + hashlib.sha256(" ".join(domains(s)).encode()).hexdigest()[:20]


def certdir(s):
    return LE / "live" / lineage(s)


def configure_names(s, panel, reality, peer, cdn):
    s["panel"] = fqdn(panel)
    s["reality"] = fqdn(reality) if reality else ""
    if s["panel"] == s["reality"]:
        fail("В двухдоменном режиме нужны разные имена.")
    s["peer"] = s["reality"] or fqdn(peer)
    s["cdn"] = fqdn(cdn) if cdn else ""
    if not s["reality"] and s["peer"] in domains(s):
        fail("В одном домене внешний SNI должен отличаться от локальных имён.")
    if s["cdn"] and s["cdn"] == direct(s):
        fail("Имя REALITY/Hysteria2 должно вести прямо на VPS. Для CDN укажите другой поддомен.")
    if s["cdn"] and s["cdn"] == s["peer"]:
        fail("SNI REALITY и имя CDN должны различаться.")


def keypair(xray):
    result = subprocess.check_output([xray, "x25519"], text=True)
    found = {}
    for line in result.splitlines():
        label, sep, value = line.partition(":")
        if not sep or not re.fullmatch(r"[A-Za-z0-9_-]{43}", value.strip()):
            continue
        label = label.lower().replace(" ", "")
        if "private" in label:
            found["private"] = value.strip()
        elif "public" in label or "password" in label:
            found["public"] = value.strip()
    if set(found) != {"private", "public"}:
        fail("Не удалось распознать пару X25519 из комплектного Xray.")
    return found


def fresh(xray):
    s = keypair(xray)
    s.update(version="v3.12.0", login="admin-" + secrets.token_hex(5),
             password=secrets.token_urlsafe(27), ids=[secrets.token_hex(8) for _ in range(8)],
             paths={k: secrets.token_hex(16) for k in ("panel", "sub", "json", "yaml", "ws", "xhttp")},
             ports={}, fallbackAuth=secrets.token_urlsafe(32), first="owner")
    for key in ("panel", "sub", "ws", "xhttp"):
        while True:
            port = 20000 + secrets.randbelow(40000)
            if port in s["ports"].values():
                continue
            with socket.socket() as sock:
                try:
                    sock.bind(("127.0.0.1", port))
                except OSError:
                    continue
            s["ports"][key] = port
            break
    return s


def path_for(s, key):
    prefix = {"sub": "/sub", "json": "/json", "yaml": "/clash"}.get(key, "")
    return prefix + "/" + s["paths"][key] + "/"


def check_peer(s, local_ips):
    if s["reality"]:
        return
    host = s["peer"]
    ctx = ssl.create_default_context()
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.set_alpn_protocols(["h2"])
    # Одна проверка выбранного узла. Исключаем петлю на собственный stream.
    for ip in resolve(host):
        if not ipaddress.ip_address(ip).is_global or ip in local_ips:
            fail("Внешний SNI указывает на локальный или непубличный адрес.")
    with socket.create_connection((host, 443), timeout=7) as tcp:
        with ctx.wrap_socket(tcp, server_hostname=host) as tls:
            if tls.selected_alpn_protocol() != "h2":
                fail("Внешний SNI не согласовал HTTP/2.")


def resolve(host):
    addrs = set()
    for family in ("A", "AAAA"):
        out = subprocess.check_output(["dig", "+short", "+time=4", "+tries=2", family, host], text=True)
        for line in out.splitlines():
            try:
                addrs.add(str(ipaddress.ip_address(line.strip())))
            except ValueError:
                pass  # dig также выводит промежуточные CNAME
    if not addrs:
        fail("Нет доступной записи A/AAAA у " + host)
    return addrs


def check_dns(s, extra_ips):
    ipdata = json.loads(subprocess.check_output(["ip", "-j", "address"]))
    local = {str(ipaddress.ip_address(a["local"])) for i in ipdata for a in i["addr_info"]}
    local.update(str(ipaddress.ip_address(v)) for v in extra_ips.split() if v)
    for name in domains(s):
        ips = resolve(name)
        print(name, "→", ", ".join(sorted(ips)))
        if any(not ipaddress.ip_address(i).is_global for i in ips):
            fail("Для публичного сертификата требуются публичные DNS-записи.")
        if name == direct(s) and not ips <= local:
            fail("A/AAAA не совпадают с адресами VPS. Для NAT задайте внешний IP в мастере.")
        if name == direct(s):
            s["udp6"] = any(":" in ip for ip in ips)
            if s["udp6"] and (not socket.has_ipv6 or
                Path("/proc/sys/net/ipv6/bindv6only").read_text().strip() != "0"):
                fail("AAAA требует работающего dual-stack. Проверьте IPv6 или уберите AAAA.")
    check_peer(s, local)


def panel_settings(s):
    urls = {key: "https://" + s["panel"] + path_for(s, key) for key in ("sub","json","yaml")}
    # Штатный routing-профиль v3.12 встраивается в JSON Xray и передаётся Happ.
    routing = {"Name":"RU Direct","GlobalProxy":"true","DomainStrategy":"IPOnDemand",
               "RouteOrder":"block-direct-proxy",
               "DirectSites":["geosite:category-ru","domain:localhost","domain:local"],
               "DirectIp":["geoip:private","geoip:ru"]}
    return {
        "webListen":"127.0.0.1", "webPort":str(s["ports"]["panel"]), "webDomain":s["panel"],
        "webBasePath":path_for(s,"panel"), "webCertFile":"", "webKeyFile":"",
        "trustedProxyCIDRs":"127.0.0.1/32,::1/128",
        "subEnable":"true", "subListen":"127.0.0.1", "subPort":str(s["ports"]["sub"]),
        "subDomain":s["panel"], "subCertFile":"", "subKeyFile":"",
        "subPath":path_for(s,"sub"), "subURI":urls["sub"], "subEncrypt":"true",
        "subJsonEnable":"true", "subJsonPath":path_for(s,"json"), "subJsonURI":urls["json"],
        "subClashEnable":"true", "subClashPath":path_for(s,"yaml"), "subClashURI":urls["yaml"],
        "subClashAutoDetect":"false", "subJsonAutoDetect":"false",
        "subJsonRoutingRules":dump(routing) if s["split"] else "", "subJsonRules":"",
        "subClashEnableRouting":str(s["split"]).lower(),
        "subClashRules":("rules:\n  - DOMAIN-SUFFIX,local,DIRECT\n  - DOMAIN,localhost,DIRECT\n"
                         "  - GEOSITE,category-ru,DIRECT\n  - GEOIP,private,DIRECT,no-resolve\n"
                         "  - GEOIP,RU,DIRECT\n" if s["split"] else "")
    }


def bootstrap_db(s, first, db_path=None):
    # Служба остановлена. Миграции и начальную схему создаёт официальный бинарник.
    with sqlite3.connect(DB if db_path is None else db_path) as db:
        for key, value in panel_settings(s).items():
            changed = db.execute("UPDATE settings SET value=? WHERE key=?", (value,key)).rowcount
            if not changed:
                db.execute("INSERT INTO settings(key,value) VALUES (?,?)", (key,value))
        if first:
            import bcrypt
            # В 3X-UI v3.12.0 migrate создаёт таблицу users. Первый пользователь
            # штатно появляется лишь при запуске службы (EnsureFirstUser).
            users = db.execute("SELECT username FROM users").fetchall()
            if not users:
                hashed = bcrypt.hashpw(s["password"].encode(), bcrypt.gensalt(rounds=12)).decode()
                db.execute("INSERT INTO users(username,password) VALUES (?,?)", (s["login"], hashed))
            elif (s["login"],) not in users:
                fail(f"База содержит другие учётные записи ({len(users)}). Проверьте соответствие базы и state.json.")


def desired(s, kind):
    port = {"hy":443, "reality":8443, **s["ports"]}[kind]
    settings = {"decryption":"none"}
    stream = {"security":"none"}
    listen = "127.0.0.1"
    if kind == "reality":
        target = "127.0.0.1:9443" if s["reality"] else s["peer"] + ":443"
        stream.update(network="tcp",security="reality",
            tcpSettings={"header":{"type":"none"}},
            sockopt={"acceptProxyProtocol":True},
            realitySettings={"target":target,"xver":1 if s["reality"] else 0,
                "serverNames":[s["peer"]],"privateKey":s["private"],"shortIds":s["ids"],
                "settings":{"publicKey":s["public"],"fingerprint":"chrome","serverName":s["peer"],"spiderX":"/"}})
    elif kind == "hy":
        listen = "::" if s["udp6"] else "0.0.0.0"
        settings = {"version":2}
        cert = certdir(s)
        stream.update(network="hysteria",security="tls",
            tlsSettings={"serverName":direct(s),"minVersion":"1.3","alpn":["h3"],
                "certificates":[{"certificateFile":str(cert/"fullchain.pem"),"keyFile":str(cert/"privkey.pem")}]},
            hysteriaSettings={"version":2,"udpIdleTimeout":60,"auth":s["fallbackAuth"],
                "masquerade":{"type":"string","statusCode":200,"content":(SITE/"index.html").read_text(),
                              "headers":{"Content-Type":"text/html; charset=utf-8"}}})
    elif kind == "ws":
        stream.update(network="ws",wsSettings={"path":path_for(s,"ws")})
    else:
        stream.update(network="xhttp",xhttpSettings={"path":path_for(s,"xhttp"),"mode":"packet-up"})
    return {"enable":kind in ("reality","hy") or s[kind], "listen":listen,"port":port,
        "remark":LABELS[kind],"protocol":"hysteria" if kind=="hy" else "vless",
        "settings":dump(settings),"streamSettings":dump(stream),
        "sniffing":dump({"enabled":True,"destOverride":["http","tls","quic"],"routeOnly":True})}


def host_row(s, kind, inbound):
    cdn = kind in ("xhttp","ws")
    address = (s["cdn"] or s["panel"]) if cdn else direct(s)
    host = {"inboundIds":[inbound],"remark":"xui-mgr-"+kind,"hosts":[address],"port":443,
            "sni":s["peer"] if kind=="reality" else address,
            "security":"tls" if cdn else "same", "isDisabled":False}
    if cdn:
        host.update(path=path_for(s,kind),hostHeader=address)
    return host


def api(s, route, body=None):
    con = http.client.HTTPConnection("127.0.0.1", s["ports"]["panel"],timeout=30)
    headers = {"Host":s["panel"],"Authorization":"Bearer "+(ROOT/"token").read_text().strip(),
               "Content-Type":"application/json","Accept":"application/json","X-Forwarded-Proto":"https"}
    try:
        con.request("GET" if body is None else "POST", path_for(s,"panel")+"panel/api/"+route,
                    None if body is None else dump(body).encode(),headers)
        res = con.getresponse()
        raw = res.read()
        if res.status != 200:
            fail(f"Локальный API ({route.split('/')[0]}), HTTP {res.status}.")
        data = json.loads(raw)
        if data.get("success") is not True:
            # Тексты upstream иногда содержат исходный JSON с ключами.
            fail("3X-UI отклонила операцию " + "/".join(route.split("/")[:2]) +
                 ". Подробности смотрите в локальном журнале x-ui.")
        return data.get("obj")
    finally:
        con.close()


def sync_inbounds(s):
    existing = api(s,"inbounds/list") or []
    hosts = api(s,"hosts/list") or []
    for kind in LABELS:
        entry = desired(s,kind)
        matches = [it for it in existing if it["port"]==entry["port"] and it["protocol"]==entry["protocol"]]
        if len(matches)>1 or (matches and matches[0]["remark"] != LABELS[kind]):
            fail("Конфликт управляемого inbound: " + LABELS[kind])
        if matches:
            current = matches[0]
            idx = current["id"]
            # Счётчики, теги и ограничения существующего inbound сохраняются.
            update = {**current, **entry}
            update.pop("clientStats",None)
            api(s,f"inbounds/update/{idx}",update)
        else:
            api(s,"inbounds/add",{**entry,"expiryTime":0,"total":0})
            after = api(s,"inbounds/list")
            idx = next(i["id"] for i in after if i["remark"]==entry["remark"] and i["port"]==entry["port"])
        group = [h for h in hosts if h.get("remark")=="xui-mgr-"+kind and idx in h["inboundIds"]]
        endpoint = "hosts/update/"+quote(group[0]["groupId"],safe="") if group else "hosts/add"
        api(s,endpoint,host_row(s,kind,idx))


def clients():
    with sqlite3.connect(f"file:{DB}?mode=ro",uri=True) as db:
        return dict(db.execute("SELECT email,sub_id FROM clients ORDER BY email"))


def add(s, email):
    if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.@+-]{0,95}",email):
        fail("Имя клиента: до 96 латинских букв, цифр, знаки _.@+-.")
    if email in clients():
        fail("Клиент с таким именем уже существует.")
    ports = {desired(s,k)["port"]:LABELS[k] for k in LABELS}
    ids = [r["id"] for r in api(s,"inbounds/list") if ports.get(r["port"])==r["remark"]]
    if len(ids)!=len(LABELS):
        fail("Отсутствует управляемый inbound.")
    # При включении ранее отключённого WS/XHTTP клиент уже будет привязан.
    api(s,"clients/add",{"client":{"email":email,"id":str(uuid.uuid4()),"auth":secrets.token_urlsafe(24),
        "flow":VISION,"subId":secrets.token_hex(16),"enable":True,"totalGB":0,"expiryTime":0},"inboundIds":ids})


def links(s, email):
    sid = clients().get(email)
    if not sid:
        fail("У клиента нет подписки.")
    base = "https://" + s["panel"]
    for key,title in (("sub","Подписка"),("json","Xray/Happ"),("yaml","FlClash/Mihomo")):
        print(title, base + path_for(s,key) + sid)
    subprocess.run(["qrencode","-t","ANSIUTF8"],input=(base+path_for(s,"sub")+sid).encode(),check=True)

# Конфигурация Nginx полностью собирается как кандидат. На её этапе нет
# изменений в активном процессе. Проверку и атомарную подмену выполняет Bash.
def nginx_conf(s, bootstrap, modern, ipv6):
    acme = """
    server {
        listen 80 default_server;
        @HTTP6@
        server_name _;
        location ^~ /.well-known/acme-challenge/ { root /var/www/acme; try_files $uri =404; }
        location / { return 404; }
    }
""".replace("@HTTP6@", "listen [::]:80 default_server;" if ipv6 else "")
    head = """# Настроено xui-mgr
include /etc/nginx/modules-enabled/*.conf;
user www-data;
worker_processes auto;
pid /run/nginx.pid;
error_log /var/log/nginx/error.log crit;
events { worker_connections 8192; multi_accept on; }
"""
    http = """
http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    access_log off;
    server_tokens off;
    keepalive_timeout 300s;
    keepalive_requests 100000;
    sendfile on;
    tcp_nopush on;
    tcp_nodelay on;
    http2_max_concurrent_streams 256;
    http2_body_preread_size 128k;
    client_body_buffer_size 512k;
    proxy_buffering off;
    proxy_request_buffering off;
    proxy_http_version 1.1;
    proxy_read_timeout 300s;
    proxy_send_timeout 300s;
    map $http_upgrade $xui_connection { default upgrade; '' ''; }
    map "$arg_provider:$http_user_agent" $xui_yaml {
        default 0;
        ~*^1: 0;
        ~*^[^:]*:.*(flclash|mihomo|clash|stash|rabbit-hole) 1;
    }
"""
    if bootstrap:
        return head + http + acme + "}\n"

    stream = """
stream {
    map $ssl_preread_server_name $xui_backend {
        @PEER@ 127.0.0.1:8443;
        @PANEL_NAMES@
        default 127.0.0.1:9443;
    }
    server {
        listen 443;
        @TCP6@
        ssl_preread on;
        proxy_protocol on;
        proxy_connect_timeout 8s;
        proxy_timeout 1h;
        proxy_socket_keepalive on;
        proxy_pass $xui_backend;
    }
}
""".replace("@PEER@",s["peer"]).replace("@TCP6@","listen [::]:443;" if ipv6 else "").replace(
        "@PANEL_NAMES@", "\n        ".join(f"{h} 127.0.0.1:7443;" for h in sorted({s["panel"],s["cdn"]}-{""})))
    def tls_server(port, names, routes):
        suffix = "" if modern else " http2"
        switch = "http2 on;" if modern else ""
        cert = certdir(s)
        return f"""
    server {{
        listen 127.0.0.1:{port} ssl proxy_protocol{suffix};
        {switch}
        server_name {names};
        set_real_ip_from 127.0.0.1;
        real_ip_header proxy_protocol;
        ssl_protocols TLSv1.2 TLSv1.3;
        ssl_certificate {cert}/fullchain.pem;
        ssl_certificate_key {cert}/privkey.pem;
        root {SITE};
        index index.html;
        {routes}
        location / {{ try_files $uri $uri/ =404; }}
    }}
"""
    def location(key, port, extra="", user_agent=None, upgrade=False):
        headers = f"""
            proxy_set_header Host $host;
            proxy_set_header X-Forwarded-Host $host;
            proxy_set_header X-Forwarded-Port 443;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Forwarded-For $remote_addr;
            proxy_set_header X-Real-IP $remote_addr;
            proxy_set_header Forwarded "";
            proxy_set_header Connection {'$xui_connection' if upgrade else '""'};
"""
        if upgrade:
            headers += "            proxy_set_header Upgrade $http_upgrade;\n"
        if user_agent:
            headers += f'            proxy_set_header User-Agent "{user_agent}";\n'
        return f"""
        location ^~ {path_for(s,key)} {{
            {extra}
            {headers}
            proxy_pass http://127.0.0.1:{port};
        }}
"""
    sub = s["ports"]["sub"]
    p = path_for(s,"sub")
    rewrite = "if ($xui_yaml) { rewrite ^"+p+"([^/]+)$ "+path_for(s,"yaml")+"$1 last; }"
    panel = location("panel",s["ports"]["panel"],upgrade=True)
    panel += location("sub",sub,rewrite + '\n            proxy_set_header Accept "text/plain";',"xui-raw")
    panel += location("json",sub)
    panel += location("yaml",sub)
    cdn = ""
    if s["ws"]:
        cdn += location("ws",s["ports"]["ws"],upgrade=True)
    if s["xhttp"]:
        cdn += location("xhttp",s["ports"]["xhttp"],"client_max_body_size 32m;")
    if s["cdn"] == s["panel"]:
        panel += cdn
    web = tls_server(9443,direct(s),"")
    web += tls_server(7443,s["panel"],panel)
    if s["cdn"] and s["cdn"] != s["panel"]:
        web += tls_server(7443,s["cdn"],cdn)
    return head + stream + http + acme + web + "}\n"


def fetch(s, key, sid, agent, query=""):
    # TLS/SNI и проверка публичной цепочки остаются включёнными.
    # Меняем только TCP-адрес, чтобы проверять этот origin даже за CDN.
    host = s["panel"]
    con = http.client.HTTPSConnection(host,443,timeout=10)
    con._create_connection = lambda addr,timeout,source: socket.create_connection(("127.0.0.1",443),timeout)
    try:
        con.request("GET",path_for(s,key)+sid+query,headers={"User-Agent":agent,"Accept":"*/*"})
        response = con.getresponse()
        data = response.read()
        if response.status != 200:
            fail(f"Проверка HTTPS {key}: HTTP {response.status}.")
        return data
    finally:
        con.close()


def verify_profiles(s, email):
    import yaml
    sid = clients()[email]
    plain = base64.b64decode(fetch(s,"sub",sid,"FlClash","?provider=1").strip(),validate=True)
    raw = [urlsplit(line) for line in plain.decode().splitlines() if line.strip()]
    expected = {"reality","hy"} | {key for key in ("ws","xhttp") if s[key]}
    actual = set()
    for url in raw:
        args = parse_qs(url.query)
        kind = ("hy" if url.scheme in ("hysteria2","hy2") else
                args.get("type",["tcp"])[0] if args.get("security")!=["reality"] else "reality")
        if kind not in LABELS:  # Клиент может иметь дополнительные записи в панели.
            continue
        if url.port != 443 or url.hostname != host_row(s,kind,0)["hosts"][0]:
            fail("Подписка содержит неверный адрес/порт: "+kind)
        if kind == "reality" and (args.get("flow")!=[VISION] or args.get("pbk")!=[s["public"]]
                                   or args.get("sni")!=[s["peer"]] or not set(args.get("sid",[])) & set(s["ids"])):
            fail("Ссылка REALITY не прошла проверку flow, SNI или ключа.")
        if kind=="hy" and not url.username:
            fail("В ссылке Hysteria2 отсутствует auth.")
        if kind in ("xhttp","ws") and (args.get("security")!=["tls"] or args.get("path")!=[path_for(s,kind)]):
            fail("Ссылка CDN содержит неверные TLS или путь: "+kind)
        actual.add(kind)
    if actual!=expected:
        fail("Набор протоколов в исходной подписке отличается от выбранного.")
    clash = yaml.safe_load(fetch(s,"sub",sid,"FlClash"))
    if not isinstance(clash,dict) or not clash.get("proxies"):
        fail("FlClash не получил YAML с узлами.")
    if not {"hysteria2","vless"} <= {x.get("type") for x in clash["proxies"]}:
        fail("В YAML отсутствует Hysteria2 или VLESS.")
    if any(v.get("port")!=443 or v.get("server") in ("localhost","127.0.0.1","0.0.0.0")
           for v in clash["proxies"]):
        fail("В YAML обнаружен внутренний адрес или порт.")
    docs = json.loads(fetch(s,"json",sid,"Happ"))
    if isinstance(docs,dict):
        docs=[docs]
    if not docs or not all(doc.get("outbounds") for doc in docs):
        fail("Некорректная JSON-подписка.")
    if s["split"]:
        if not {"GEOSITE,category-ru,DIRECT","GEOIP,RU,DIRECT"} <= set(clash.get("rules",[])):
            fail("В профиле Mihomo отсутствуют правила RU.")
        for doc in docs:
            routing=doc["routing"]
            rules=[r for r in routing["rules"] if r.get("outboundTag")=="direct"]
            if routing.get("domainStrategy")!="IPOnDemand" or not all(
                any(value in r.get(key,[]) for r in rules)
                for key,value in (("domain","geosite:category-ru"),("ip","geoip:ru"),("ip","geoip:private"))):
                fail("В JSON отсутствует полная маршрутизация RU/Direct.")
    return docs


def tunnel_test(s,email):
    # Запускаем настоящий Xray-клиент для каждого профиля, обходим DNS CDN
    # только для входа на VPS. Тестовый HTTPS-запрос выходит через прокси.
    import tempfile
    docs = verify_profiles(s,email)
    seen=set()
    xray = next((PANEL/"bin").glob("xray-linux-*"))
    for doc in docs:
        out = next(o for o in doc["outbounds"] if o.get("tag")=="proxy")
        stream=out["streamSettings"]
        kind="hy" if out["protocol"]=="hysteria" else (
            "reality" if stream.get("security")=="reality" else stream["network"])
        if kind not in LABELS:
            continue
        settings=out["settings"]
        entry=settings["vnext"][0] if settings.get("vnext") else settings
        if entry.get("port")!=443:
            fail("В JSON получен неправильный порт "+kind)
        original=entry["address"]
        if original != host_row(s,kind,0)["hosts"][0]:
            fail("В JSON получен неправильный домен "+kind)
        entry["address"]="127.0.0.1"
        if stream.get("security")=="tls":
            stream.setdefault("tlsSettings",{}).setdefault("serverName",original)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1",0))
            port=sock.getsockname()[1]
        cfg={"log":{"loglevel":"warning"},"inbounds":[{"listen":"127.0.0.1","port":port,
              "protocol":"socks","settings":{"udp":True}}],"outbounds":[out]}
        with tempfile.TemporaryDirectory() as tmp:
            file=Path(tmp)/"client.json"
            atomic(file,dump(cfg))
            proc=subprocess.Popen([str(xray),"run","-c",str(file)],cwd=PANEL/"bin",
                                  stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            try:
                for _ in range(60):
                    if proc.poll() is not None:
                        fail("Xray-клиент не принял профиль "+kind)
                    try:
                        with socket.create_connection(("127.0.0.1",port),.2):
                            break
                    except OSError:
                        time.sleep(.1)
                result=subprocess.run(["curl","-q","--noproxy","","--socks5-hostname",f"127.0.0.1:{port}",
                    "--max-time","20","-fsS","-o","/dev/null","https://example.com/"])
                if result.returncode:
                    fail("HTTPS через "+LABELS[kind]+" не прошёл.")
                print(LABELS[kind], "→ HTTPS через origin: OK",flush=True)
                seen.add(kind)
            finally:
                proc.terminate()
                try:
                    proc.wait(4)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
    want={"hy","reality"}|{k for k in ("ws","xhttp") if s[k]}
    if want-seen:
        fail("В JSON нет профилей для теста: "+", ".join(sorted(want-seen)))

def http3(s):
    # aioquic проверяет сертификат и передаёт SNI домена, UDP идёт на loopback.
    import asyncio
    from aioquic.asyncio import connect, QuicConnectionProtocol
    from aioquic.h3.connection import H3Connection, H3_ALPN
    from aioquic.h3.events import HeadersReceived, DataReceived
    from aioquic.quic.configuration import QuicConfiguration
    from aioquic.quic.events import ConnectionTerminated
    host=direct(s)
    class Request(QuicConnectionProtocol):
        def __init__(self,*args,**kwargs):
            super().__init__(*args,**kwargs)
            self.http=H3Connection(self._quic)
            self.done=asyncio.get_running_loop().create_future()
            self.body=bytearray()
            self.status=b""
            self.stream_id=-1

        def quic_event_received(self,event):
            if isinstance(event,ConnectionTerminated) and not self.done.done():
                self.done.set_exception(RuntimeError("Соединение QUIC завершилось"))
            for msg in self.http.handle_event(event):
                if not isinstance(msg,(HeadersReceived,DataReceived)) or msg.stream_id!=self.stream_id:
                    continue
                if isinstance(msg,HeadersReceived):
                    self.status=dict(msg.headers).get(b":status",self.status)
                else:
                    self.body.extend(msg.data)
                if msg.stream_ended and not self.done.done():
                    self.done.set_result((self.status,self.body))

        async def get_page(self):
            self.stream_id=self._quic.get_next_available_stream_id()
            self.http.send_headers(self.stream_id,[(b":method",b"GET"),(b":scheme",b"https"),
                (b":authority",host.encode()),(b":path",b"/")],end_stream=True)
            self.transmit()
            return await self.done

    async def verify():
        conf=QuicConfiguration(is_client=True,alpn_protocols=H3_ALPN)
        conf.server_name=host
        conf.load_verify_locations(cafile="/etc/ssl/certs/ca-certificates.crt")
        async with connect("127.0.0.1",443,configuration=conf,create_protocol=Request) as client:
            return await client.get_page()
    async def timed():
        return await asyncio.wait_for(verify(),15)
    status,body=asyncio.run(timed())
    if status!=b"200" or body!=(SITE/"index.html").read_bytes():
        fail("HTTP/3 не вернул ожидаемый сайт.")
    print("HTTP/3 без авторизации вернул сайт и действительный сертификат.")


def selftest():
    # Только генерируем кандидаты в памяти. Этот тест можно запускать до установки.
    # Дополнительно проверяем сохранность admin-настроек при смене числа доменов.
    s={"paths":{k:str(i)*32 for i,k in enumerate(("panel","sub","json","yaml","ws","xhttp"),1)},
       "ports":{"panel":31403,"sub":31404,"ws":31405,"xhttp":31406},
       "ws":True,"xhttp":True,"split":True,"private":"a"*43,"public":"b"*43,"ids":["cd"*8]*8}
    count=0
    for two in (True,False):
        configure_names(s,"panel.example.org","vpn.example.org" if two else "",
                        "peer.example.net","panel.example.org" if two else "cdn.example.org")
        reality=json.loads(desired(s,"reality")["streamSettings"])
        assert reality["realitySettings"]["xver"]==(1 if two else 0)
        assert reality["realitySettings"]["target"]==("127.0.0.1:9443" if two else "peer.example.net:443")
        assert host_row(s,"reality",7)["hosts"]==[direct(s)]
        assert host_row(s,"ws",8)["security"]=="tls"
        assert panel_settings(s)["subURI"].startswith("https://panel.example.org/sub/")
        for modern in (True,False):
            for ipv6 in (True,False):
                for split in (True,False):
                    for ws,xhttp in ((False,False),(False,True),(True,False),(True,True)):
                        s.update(ws=ws,xhttp=xhttp,split=split)
                        text=nginx_conf(s,False,modern,ipv6)
                        assert text.count("{")==text.count("}")
                        assert "ssl_preread on;" in text and "proxy_protocol on;" in text
                        assert ("http2 on;" in text)==modern and ("listen [::]:443;" in text)==ipv6
                        assert (path_for(s,"ws") in text)==ws
                        assert (path_for(s,"xhttp") in text)==xhttp
                        profile=panel_settings(s)["subJsonRoutingRules"]
                        assert bool(profile)==split
                        if split:
                            assert json.loads(profile)["DomainStrategy"]=="IPOnDemand"
                        assert not re.search(r"@[A-Z_]+@",text)
                        count+=1
    print(f"Синтаксис Bash и вложенного Python: OK. Проверено вариантов конфигурации: {count}.",flush=True)
    if (PANEL/"x-ui").is_file() and os.access(ROOT/"release-ok", os.R_OK):
        # На подготовленном VPS проверяем именно установленный бинарник. База,
        # рабочий каталог и файлы этого прогона живут во временном каталоге.
        import tempfile
        import bcrypt
        with tempfile.TemporaryDirectory() as work:
            path = Path(work)/"x-ui.db"
            env = {**os.environ, "XUI_DB_TYPE":"sqlite", "XUI_DB_FOLDER":work, "XUI_DB_DSN":""}
            subprocess.run([str(PANEL/"x-ui"),"migrate"],cwd=work,env=env,check=True,
                           stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=60)
            if not path.is_file():
                fail("Проверочная миграция не создала временную базу.")
            s.update(login="check-"+secrets.token_hex(8), password=secrets.token_urlsafe(24))
            bootstrap_db(s,True,path)
            bootstrap_db(s,True,path)
            with sqlite3.connect(path) as db:
                users = db.execute("SELECT username,password FROM users").fetchall()
            if len(users)!=1 or users[0][0]!=s["login"] or not bcrypt.checkpw(s["password"].encode(),users[0][1].encode()):
                fail("Проверка создания администратора не прошла.")
            print("Миграция установленной 3X-UI и создание администратора во временной базе: OK.")

# Архив переносим между машинами одной версии. В нём нет внешних путей.
# Для SQLite используем online-backup API: это включает подтверждённые записи WAL.
ARCHIVE_FILES = {"state.json":STATE, "token":ROOT/"token", "nginx.conf":NGINX}
ARCHIVE_DIRS = {"panel":DB.parent, "acme":LE, "site":SITE}


def pack(dest, tmp):
    with sqlite3.connect(f"file:{DB}?mode=ro",uri=True) as src, sqlite3.connect(tmp/"snapshot.db") as dst:
        src.backup(dst)
        dst.execute("PRAGMA journal_mode=DELETE")  # Самодостаточный файл без WAL/SHM.
        if dst.execute("PRAGMA quick_check").fetchone()!=("ok",):
            fail("Резервная копия SQLite не прошла проверку.")
    with tarfile.open(dest,"w:gz",dereference=False) as tar:
        for name,path in ARCHIVE_FILES.items():
            tar.add(path,arcname=name,recursive=False)
        for root,folder in ARCHIVE_DIRS.items():
            for path in sorted(folder.rglob("*")):
                if path.name.startswith(".certbot.lock") or path in (DB,Path(str(DB)+"-wal"),Path(str(DB)+"-shm"),Path(str(DB)+"-journal")):
                    continue
                if path.is_file() or path.is_symlink() or path.is_dir():
                    tar.add(path,arcname=str(Path(root)/path.relative_to(folder)),recursive=False)
        tar.add(tmp/"snapshot.db",arcname="panel/x-ui.db")


def unpack(source, tmp):
    seen=set()
    with tarfile.open(source,"r:gz") as tar:
        entries=tar.getmembers()
        byname={m.name:m for m in entries}
        for m in entries:
            p=PurePosixPath(m.name)
            if (not p.parts or p.is_absolute() or ".." in p.parts or str(p)!=m.name or
                m.name in seen or not (m.name in ARCHIVE_FILES or p.parts[0] in ARCHIVE_DIRS)):
                fail("Недопустимый путь в архиве.")
            seen.add(m.name)
            if any(str(i) in byname and not byname[str(i)].isdir() for i in p.parents):
                fail("Родитель записи архива не является каталогом.")
            if m.issym():
                # Разрешены только стандартные относительные ссылки Certbot live → archive.
                if (len(p.parts)!=4 or p.parts[:2]!=("acme","live") or
                    not re.fullmatch(r"[a-z0-9-]+",p.parts[2]) or
                    p.name not in ("cert.pem","privkey.pem","fullchain.pem","chain.pem")):
                    fail("Посторонняя символьная ссылка в архиве.")
                target=m.linkname
                if not re.fullmatch(r"\.\./\.\./archive/"+re.escape(p.parts[2])+"/"+
                                    re.escape(p.stem)+r"\d+\.pem",target):
                    fail("Неправильная ссылка Certbot.")
                member=byname.get("acme/archive/"+p.parts[2]+"/"+PurePosixPath(target).name)
                if member is None or not member.isfile():
                    fail("В архиве отсутствует файл сертификата.")
            elif not (m.isdir() or m.isfile()):
                fail("Специальные файлы в архиве не поддерживаются.")
        if not (set(ARCHIVE_FILES)|{"panel/x-ui.db","site/index.html"})<=seen:
            fail("В архиве отсутствуют обязательные файлы.")
        # Никаких extractall с владельцами, правами или непроверенными ссылками.
        for m in entries:
            out=tmp/m.name
            out.parent.mkdir(parents=True,exist_ok=True)
            if m.isdir():
                out.mkdir(exist_ok=True)
            elif m.issym():
                out.symlink_to(m.linkname)
            else:
                with tar.extractfile(m) as inp, out.open("xb") as fp:
                    shutil.copyfileobj(inp,fp)
                out.chmod(0o600)
    state=json.loads((tmp/"state.json").read_text())
    if state.get("version")!="v3.12.0":
        fail("Версия архива отличается от версии установщика.")
    with sqlite3.connect(f"file:{tmp}/panel/x-ui.db?mode=ro&immutable=1",uri=True) as db:
        if db.execute("PRAGMA integrity_check").fetchall()!=[("ok",)]:
            fail("Нарушена целостность SQLite в архиве.")


def sysctl_clean(path, tuning):
    # Удаляем только активные присваивания управляемым ключам.
    # Остальные строки, включая комментарии администратора, сохраняются.
    keys={line.split("=",1)[0].strip() for line in tuning.splitlines() if "=" in line}
    original=path.read_text()
    clean="".join(line for line in original.splitlines(keepends=True)
                  if line.split("=",1)[0].strip().lstrip("-").replace("/",".") not in keys)
    if clean!=original:
        atomic(path,clean,path.stat().st_mode & 0o777)


def inspect_ports(s):
    # ss -H выводит в 4-м поле локальный endpoint для TCP/UDP LISTEN/UNCONN.
    for proto, keys in (("t",{"panel":s["ports"]["panel"],"sub":s["ports"]["sub"],"REALITY":8443,
                              "HTTPS панели":7443,"сайт":9443,"WS":s["ports"]["ws"],"XHTTP":s["ports"]["xhttp"]}),
                         ("u",{})):
        lines=subprocess.check_output(["ss","-H","-ln"+proto+"p"],text=True).splitlines()
        parsed=[(line.split()[3].rsplit(":",1),line) for line in lines]
        on443=[line for (addr,port),line in parsed if port=="443"]
        process="nginx" if proto=="t" else "xray"
        if not any(process in l.lower() for l in on443):
            fail("На 443 отсутствует ожидаемый процесс "+process)
        for label,port in keys.items():
            addresses=[addr for (addr,n),line in parsed if n==str(port)]
            enabled=label not in ("WS","XHTTP") or s[label.lower()]
            if (enabled and not addresses) or any(addr!="127.0.0.1" for addr in addresses):
                fail(f"Проблема с привязкой {label} на порту {port}.")
    print("443/TCP → Nginx, 443/UDP → Xray; внутренние слушатели проверены.")


def dispatch():
    op,*args=sys.argv[1:]
    if op=="selftest":
        selftest(); return
    if op=="unpack":
        unpack(Path(args[0]),Path(args[1])); return
    if op=="clean-sysctl":
        sysctl_clean(Path(args[0]),Path(args[1]).read_text()); return
    if op=="gen":
        result=fresh(args[0])
        atomic(Path(args[1]),dump(result)); return
    if op=="form":
        # Параметры мастера — не секреты. Секреты остаются в закрытом state.json.
        dest,panel,reality,peer,cdn,ws,xhttp,split,email,ips=args
        s=json.loads(Path(dest).read_text())
        configure_names(s,panel,reality,peer,cdn)
        s.update(ws=ws=="1",xhttp=xhttp=="1",split=split=="1",email=email,nat=ips)
        if (s["ws"] or s["xhttp"]) and not s["cdn"]:
            fail("Для WS/XHTTP укажите имя CDN.")
        if email and (not re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+",email) or email.startswith("-")):
            fail("Для Let's Encrypt укажите корректный email или оставьте поле пустым.")
        check_dns(s,ips); atomic(Path(dest),dump(s)); return
    if op=="nginx":
        inp,out,bootstrap,modern,ipv6=args
        s={} if bootstrap=="1" else json.loads(Path(inp).read_text())
        atomic(Path(out),nginx_conf(s,bootstrap=="1",modern=="1",ipv6=="1")); return
    if op=="pack":
        pack(Path(args[0]),Path(args[1])); return
    s=json.loads(STATE.read_text())
    if op=="http3":
        http3(s)
    elif op=="settings":
        bootstrap_db(s,args[0]=="1")
    elif op=="sync":
        sync_inbounds(s)
    elif op=="add":
        add(s,args[0]); links(s,args[0])
    elif op=="first":
        if s["first"] not in clients():
            add(s,s["first"])
    elif op=="del":
        email=args[0]
        if email not in clients(): fail("Нет такого клиента.")
        api(s,"clients/del/"+quote(email,safe=""),{})
    elif op=="list":
        for name in clients(): print(name)
    elif op=="links":
        links(s,args[0])
    elif op=="access":
        print("Панель:", "https://"+s["panel"]+path_for(s,"panel"))
        print("Исходный логин:",s["login"],"\nИсходный пароль:",s["password"])
        if s["first"] in clients(): links(s,s["first"])
    elif op=="lineage":
        print(lineage(s))
    elif op=="panelcheck":
        reply=json.loads(fetch(s,"panel","csrf-token","xui-mgr"))
        if reply.get("success") is not True or not reply.get("obj"):
            fail("Публичный HTTPS-путь панели не выдал CSRF-токен.")
        print("Публичный путь панели и её локальный HTTP-сервер: OK.")
    elif op=="ports":
        inspect_ports(s)
    elif op in ("verify","tunnels"):
        names=clients()
        if args and args[0]: email=args[0]
        elif s["first"] in names: email=s["first"]
        else: email=next(iter(names),None)
        if not email:
            print("Нет клиентов для проверки подписок."); return
        if email not in names: fail("Нет такого клиента.")
        if op=="verify": verify_profiles(s,email); print("Base64, JSON и YAML прошли проверку.")
        else: tunnel_test(s,email)
    else:
        fail("Неизвестная внутренняя команда.")


if __name__=="__main__":
    try:
        dispatch()
    except (OSError,ValueError,KeyError,StopIteration,sqlite3.Error,subprocess.SubprocessError) as err:
        # Не печатаем объекты с секретами. Класс ошибки помогает диагностике.
        fail("Сбой операции "+sys.argv[1]+" ("+type(err).__name__+")."+
             (" "+str(err) if isinstance(err,(OSError,sqlite3.Error)) else ""))
XUI_PYTHON
}

os_check() {
    [[ -d /run/systemd/system && -r /etc/os-release ]] || die 'Требуется Linux с работающим systemd.'
    # shellcheck disable=SC1091
    . /etc/os-release
    case "$ID:$VERSION_ID" in ubuntu:22.04|ubuntu:24.04|ubuntu:26.04|debian:12|debian:13) ;; *) die "Неподдерживаемая ОС: $PRETTY_NAME";; esac
    if grep -Eiq 'qemu|kvm' /proc/cpuinfo && ! grep -Eqw aes /proc/cpuinfo; then
        say 'CPU QEMU без AES. Если гипервизор под вашим управлением, выберите host-passthrough.'
    fi
}
arch_name() {
    case $(uname -m) in x86_64) echo amd64;; aarch64|arm64) echo arm64;; i?86) echo 386;;
        armv7*) echo armv7;; armv6*) echo armv6;; s390x) echo s390x;; *) die 'Нет подходящего архива 3X-UI.';; esac
}
xray_bin() {
    local files=("$APP"/bin/xray-linux-*)
    [[ ${#files[@]} == 1 && -x ${files[0]} ]] || die 'Отсутствует комплектный Xray.'
    printf '%s' "${files[0]}"
}
new_host() {
    # Первый запуск нельзя смешивать с работающей панелью или чужим сервером Nginx.
    local path
    for path in "$APP" /etc/x-ui "$MGR" /usr/local/bin/xm "$SITE" "$LE" "$HOOK" "$TUNE" "$MOD" \
      /etc/systemd/system/x-ui.service /etc/systemd/system/xui-mgr-renew.service /etc/systemd/system/xui-mgr-renew.timer \
      /etc/systemd/system/xui-mgr-network.service /etc/default/x-ui; do
        [[ ! -e $path && ! -L $path ]] || die "Обнаружена существующая установка: $path"
    done
    ! systemctl cat x-ui.service >/dev/null 2>&1 || die 'Уже есть служба x-ui.'
    ! systemctl is-active --quiet nginx || die 'Nginx уже запущен. Для установки нужен свободный VPS.'
    local listening
    listening=$(ss -H -ltn '( sport = :80 or sport = :443 or sport = :7443 or sport = :8443 or sport = :9443 )')
    [[ -z $listening && -z $(ss -H -lun 'sport = :443') ]] || die 'Занят один из требуемых портов.'
    install -d -m 700 "$S"
    if systemctl is-enabled --quiet nginx 2>/dev/null; then touch "$S/nginx.was-enabled"; fi
    touch "$S/owned"
}
packages() {
    export DEBIAN_FRONTEND=noninteractive
    (umask 022; apt-get update)
    local edition=nginx-full
    if ! apt-cache show "$edition" 2>/dev/null | grep '^Package:' >/dev/null; then edition=nginx; fi
    (umask 022; apt-get install -y --no-install-recommends curl wget jq sqlite3 "$edition" libnginx-mod-stream \
        certbot ufw qrencode openssl python3 python3-bcrypt python3-yaml iproute2 ca-certificates \
        dnsutils kmod procps util-linux xz-utils tar)
    # Если curl без HTTP/3, диагностика может использовать пакетный стек aioquic.
    if ! curl -V | grep -qw HTTP3 && apt-cache show python3-aioquic 2>/dev/null | grep '^Package:' >/dev/null; then
        (umask 022; apt-get install -y --no-install-recommends python3-aioquic) || say 'Дополнительная проверка HTTP/3 может быть недоступна.'
    fi
    [[ -r $NG ]] || die 'Не найден системный nginx.conf.'
    if [[ ! -f $S/nginx.original ]]; then cp -p "$NG" "$S/nginx.original"; fi
}
download_panel() {
    local arch asset base expected actual stage
    arch=$(arch_name); asset=x-ui-linux-$arch.tar.gz
    base="https://github.com/MHSanaei/3x-ui/releases/download/$RELEASE"
    if [[ -f $S/release-ok && -x $APP/x-ui ]]; then return; fi
    curl -q --proto '=https' --proto-redir '=https' -fLsS --retry 3 "$base/$asset.sha256" -o "$TMP/digest"
    expected=$(awk 'NR==1 {print tolower($1)}' "$TMP/digest")
    [[ $expected =~ ^[0-9a-f]{64}$ ]] || die 'В релизе отсутствует корректная SHA-256.'
    curl -q --proto '=https' --proto-redir '=https' -fLsS --retry 3 "$base/$asset" -o "$TMP/$asset"
    actual=$(sha256sum "$TMP/$asset"); [[ ${actual%% *} == "$expected" ]] || die 'Контрольная сумма архива не совпала.'
    stage=$(mktemp -d /usr/local/.xui-download.XXXXXXXX)
    printf '%s\n' "$stage" > "$TMP/release-stage"
    tar -xzf "$TMP/$asset" --no-same-owner -C "$stage"
    [[ -f $stage/x-ui/x-ui ]] || die 'Неожиданная структура архива.'
    chmod +x "$stage"/x-ui/x-ui "$stage"/x-ui/bin/xray-linux-*
    if [[ -d $APP && ! -f $S/release-ok ]]; then
        # Прерывание возможно между атомарной подменой каталога и записью отметки.
        cmp -s "$APP/x-ui" "$stage/x-ui/x-ui" || die 'Содержимое каталога панели постороннее.'
    else mv -T "$stage/x-ui" "$APP"; fi
    printf '%s\n' "$actual" > "$S/release-ok"
    rm -rf -- "$stage"
}
ssh_ports() {
    {
        if [[ -n ${SSH_CONNECTION:-} ]]; then awk '{print $4}' <<<"$SSH_CONNECTION"; fi
        if command -v sshd >/dev/null; then sshd -T 2>/dev/null | awk '$1=="port"{print $2}' || true; fi
        # socket activation может переопределять Port из sshd_config.
        systemctl show -p Listen --value ssh.socket 2>/dev/null |
            grep -Eo '(:|^)[0-9]+ \(Stream\)' | grep -Eo '[0-9]+' || true
        ss -H -ltnp | awk '/"sshd"/ {n=split($4,a,":"); print a[n]}'
    } | awk '/^[0-9]+$/ && $1>0 && $1<65536' | sort -un
}
firewall() {
    local ports p rule before
    ports=$(ssh_ports)
    if [[ -z $ports ]]; then
        read -r -p 'Не удалось определить порт SSH. Укажите рабочий порт SSH: ' p
        [[ $p =~ ^[0-9]{1,5}$ && 10#$p -ge 1 && 10#$p -le 65535 ]] || die 'Некорректный SSH-порт.'
        ports=$p
    fi
    say "Разрешаю TCP-порты SSH: $(xargs <<<"$ports")."
    for p in $ports; do ufw allow "$p/tcp"; done
    for rule in 80/tcp 443/tcp 443/udp; do
        before=$(ufw show added)
        ufw allow "$rule"
        if ! grep -Fqx "ufw allow $rule" <<<"$before" &&
            ufw show added | grep -Fx "ufw allow $rule" >/dev/null; then
            echo "$rule" >>"$S/firewall.added"
        fi
    done
    ufw --force enable
}
tuning() {
    cat > "$TMP/sysctl" <<'SYSCTL'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
fs.file-max=2097152
net.core.rmem_max=16777216
net.core.wmem_max=16777216
net.ipv4.tcp_rmem=4096 87380 16777216
net.ipv4.tcp_wmem=4096 65536 16777216
net.ipv4.tcp_timestamps=1
net.ipv4.tcp_sack=1
net.ipv4.tcp_window_scaling=1
SYSCTL
    if [[ ! -f $S/sysctl.before ]]; then
        while IFS='=' read -r k v; do
            v=$(sysctl -n "$k" 2>/dev/null) || continue
            printf '%s=%s\n' "$k" "$v"
        done <"$TMP/sysctl" >"$TMP/old-sysctl"
        install -m 600 "$TMP/old-sysctl" "$S/sysctl.before"
    fi
    if [[ -f /etc/sysctl.conf ]]; then
        [[ -e $S/sysctl.original ]] || cp -p /etc/sysctl.conf "$S/sysctl.original"
        py clean-sysctl /etc/sysctl.conf "$TMP/sysctl"
        sha256sum /etc/sysctl.conf > "$S/sysctl.after.sha"
    fi
    install -m 644 "$TMP/sysctl" "$TUNE"
    if modprobe tcp_bbr 2>/dev/null; then
        printf 'tcp_bbr\n' > "$MOD"; chmod 644 "$MOD"
    fi
    modprobe sch_fq 2>/dev/null || true
    if ! sysctl --system >"$TMP/sysctl.log" 2>&1; then
        say 'Часть параметров ядро отклонило. Подробности в /etc/xui-mgr/sysctl.log.'
    fi
    install -m 600 "$TMP/sysctl.log" "$S/sysctl.log"
    report_tuning
}
report_tuning() {
    local cc k v got
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
    if [[ $cc != bbr ]]; then
        say "ПРЕДУПРЕЖДЕНИЕ: TCP использует ${cc:-неизвестно}; ядро $(uname -r), виртуализация $(systemd-detect-virt || true). Проверьте поддержку BBR у хостера."
    else say "TCP congestion control: bbr"; fi
    if [[ -f $TUNE ]]; then
        while IFS='=' read -r k v; do
            got=$(sysctl -n "$k" 2>/dev/null | xargs || true)
            [[ $got == "$v" ]] || say "Расхождение $k: ожидается $v, получено $got"
        done < "$TUNE"
    fi
}
units() {
    cat > /etc/systemd/system/x-ui.service <<'UNIT'
[Unit]
Description=3X-UI panel and Xray
After=network-online.target systemd-sysctl.service
Wants=network-online.target
[Service]
Type=simple
WorkingDirectory=/usr/local/x-ui
ExecStart=/usr/local/x-ui/x-ui
Environment=XUI_DB_FOLDER=/etc/x-ui
Environment=XRAY_LOCATION_ASSET=/usr/local/x-ui/bin
UMask=0077
Restart=on-failure
RestartSec=4s
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
UNIT
    install -d -m 755 "$(dirname "$HOOK")"
    cat >"$HOOK" <<'RENEW'
#!/usr/bin/env bash
set -Eeuo pipefail
case "${RENEWED_LINEAGE:-}" in /etc/letsencrypt/xui-mgr/live/origin-*) ;; *) exit 0;; esac
nginx -t
systemctl reload nginx
systemctl restart x-ui
RENEW
    chmod 755 "$HOOK"
    cat > /etc/systemd/system/xui-mgr-network.service <<'UNIT'
[Unit]
Description=Apply and verify XUI TCP tuning after network startup
Wants=network-online.target
After=network-online.target systemd-sysctl.service systemd-modules-load.service ufw.service
Before=x-ui.service nginx.service
ConditionPathExists=/etc/sysctl.d/99-xui-network-tuning.conf
[Service]
Type=oneshot
ExecStart=/usr/local/bin/xui-mgr boot-network
RemainAfterExit=yes
[Install]
WantedBy=multi-user.target
UNIT
    cat > /etc/systemd/system/xui-mgr-renew.service <<'UNIT'
[Unit]
Description=Renew active xui-mgr certificate
After=network-online.target nginx.service
[Service]
Type=oneshot
ExecStart=/usr/local/bin/xui-mgr renew
UNIT
    cat > /etc/systemd/system/xui-mgr-renew.timer <<'UNIT'
[Unit]
Description=Check xui-mgr certificate twice a day
[Timer]
OnCalendar=*-*-* 03,15:00:00
RandomizedDelaySec=45m
Persistent=true
[Install]
WantedBy=timers.target
UNIT
    chmod 644 /etc/systemd/system/{x-ui.service,xui-mgr-network.service,xui-mgr-renew.service,xui-mgr-renew.timer}
    systemctl daemon-reload
}
cover() {
    install -d -m 755 /var/www/html "$SITE" "$WEBROOT"
    cat > "$SITE/index.html" <<'HTML'
<!doctype html><html lang="ru"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Полевой журнал · Северная тропа</title><style>
:root{color-scheme:light dark}body{max-width:48rem;margin:auto;padding:3rem 1.5rem;font:18px/1.6 Georgia,serif;background:#f4f1e8;color:#24362d}
header,footer{font:14px/1.6 system-ui;border-block-end:1px solid #87978b;padding-bottom:1rem}
h1{font-size:clamp(2rem,7vw,4rem);line-height:1.04}h2{font-size:1.4rem}article{padding:1rem 0}footer{border-block-start:1px solid #87978b;padding-top:1rem}
@media(prefers-color-scheme:dark){body{background:#1d2823;color:#e4e6d9}}</style>
<header>Северная тропа / Полевые заметки</header><main><h1>Утро у воды</h1>
<p>Заметки для тех, кто любит возвращаться в одно и то же место и каждый раз замечать новое.</p>
<article><h2>Когда стихает ветер</h2><p>На открытой воде ещё видна рябь, а у мостков уже отражается лес. По границе этих двух полос удобно следить за сменой ветра.</p></article>
<article><h2>Что записать в блокнот</h2><p>Время выхода, состояние тропы и уровень воды у знакомого камня. Через месяц три короткие строки расскажут больше, чем случайная фотография.</p></article></main>
<footer>Архив наблюдений · Запись из полевого блокнота</footer></html>
HTML
    chmod 644 "$SITE/index.html"
}
ng_render() {
    local modern=0 ipv6=0 version
    version=$(nginx -v 2>&1); version=${version##*/}; version=${version%% *}
    if dpkg --compare-versions "$version" ge 1.25.1; then modern=1; fi
    if [[ -f /proc/net/if_inet6 && $(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null) != 1 ]]; then ipv6=1; fi
    py nginx "$1" "$2" "$3" "$modern" "$ipv6"
}
ng_apply() {
    # Тестируем до перемещения. После перемещения тестируем основной путь и
    # перезагружаем master. При любой ошибке возвращаем последний файл.
    local candidate=$1 new prev dir
    dir=$(dirname "$NG")
    new=$(mktemp "$dir/.xui-new.XXXXXXXX"); prev=$(mktemp "$dir/.xui-old.XXXXXXXX")
    cp -p "$NG" "$prev"; install -m 600 "$candidate" "$new"
    if ! nginx -t -c "$new"; then rm -f "$new" "$prev"; return 1; fi
    mv -fT "$new" "$NG"
    if nginx -t && systemctl reload-or-restart nginx && systemctl is-active --quiet nginx; then
        rm -f "$prev"; return 0
    fi
    mv -fT "$prev" "$NG"
    nginx -t && systemctl reload-or-restart nginx
    return 1
}

prepare_host() {
    os_check
    if [[ ! -f $S/owned ]]; then
        [[ ! -e $S ]] || die 'Каталог /etc/xui-mgr уже существует без отметки владельца.'
        new_host
    fi
    if [[ ! -f $S/prepared ]]; then
        packages
        firewall
        tuning
        download_panel
        cover
        units
    fi
    # При повторном запуске пакеты уже подготовлены, но копия для xm может быть старой.
    if ! cmp -s -- "$SELF" "$MGR"; then
        local next
        next=$(mktemp "$(dirname "$MGR")/.xui-mgr.XXXXXXXX")
        if ! install -m 755 -- "$SELF" "$next" || ! mv -fT -- "$next" "$MGR"; then
            rm -f -- "$next"
            die 'Не удалось сохранить обновлённый xui-mgr.'
        fi
    fi
    if [[ ! -f $S/prepared ]]; then
        ln -sfn "$MGR" /usr/local/bin/xm
        touch "$S/prepared"
    fi
}
read_form() {
    local file=$1 mode=$2 panel='' reality='' peer='' cdn='' mail='' nat='' ws=0 xhttp=0 split=0 nd=2
    if jq -e 'has("panel")' "$file" >/dev/null; then
        panel=$(jq -r .panel "$file"); reality=$(jq -r .reality "$file"); peer=$(jq -r .peer "$file")
        cdn=$(jq -r .cdn "$file"); mail=$(jq -r .email "$file"); nat=$(jq -r '.nat // ""' "$file")
        ws=$(jq -r 'if .ws then 1 else 0 end' "$file")
        xhttp=$(jq -r 'if .xhttp then 1 else 0 end' "$file")
        split=$(jq -r 'if .split then 1 else 0 end' "$file")
        [[ -n $reality ]] || nd=1
    fi
    if [[ $mode != options ]]; then
        nd=$(ask 'Режим: 1 — один домен, 2 — панель + REALITY' "$nd")
        [[ $nd == 1 || $nd == 2 ]] || die 'Выберите 1 или 2.'
        panel=$(ask 'Домен панели' "$panel")
        if [[ $nd == 2 ]]; then
            reality=$(ask 'Домен REALITY + Hysteria2 (DNS only)' "$reality")
            [[ -n $reality ]] || die 'Введите второй домен.'
            peer=$reality
        else
            if [[ -n $reality ]]; then peer=''; fi
            reality=''; peer=$(ask 'Внешний SNI REALITY с TLS 1.3/h2' "${peer:-www.microsoft.com}")
        fi
        mail=$(ask "Email для Let's Encrypt (необязательно)" "$mail")
        nat=$(ask 'Дополнительные публичные IP при NAT, через пробел (на обычном VPS Enter)' "$nat")
    fi
    if [[ $mode != domains ]]; then
        ws=0; xhttp=0; split=0
        if yesno 'Включить VLESS + XHTTP (packet-up) для CDN?'; then xhttp=1; fi
        if yesno 'Включить VLESS + WebSocket для CDN?'; then ws=1; fi
        if yesno 'Включить RU/локальные напрямую в JSON и Mihomo?'; then split=1; fi
    fi
    if [[ $ws == 1 || $xhttp == 1 ]]; then
        if [[ $nd == 2 && -z $cdn ]]; then cdn=$panel; fi
        say 'CDN-домен можно переключить в Proxied после выпуска TLS. В Cloudflare выберите Full (strict).'
        cdn=$(ask 'Имя CDN (при одном основном домене — отдельный поддомен)' "$cdn")
    else cdn=''; fi
    py form "$file" "$panel" "$reality" "$peer" "$cdn" "$ws" "$xhttp" "$split" "$mail" "$nat"
}
probe_webroot() {
    # DNS, Host и выбор сокета задаёт вызывающая сторона. Проверяем и код,
    # и тело, чтобы чужой виртуальный хост с ответом 200 не прошёл проверку.
    local url=$1 status code ip rc
    shift
    if status=$(curl -q --noproxy '*' -sS --connect-timeout 2 --max-time 5 \
            --max-filesize 65536 -o "$TMP/acme.body" -w '%{http_code} %{remote_ip}' \
            "$@" "$url" 2>"$TMP/acme.curl-error"); then
        code=${status%% *}; ip=${status#* }
        printf 'HTTP %s, IP %s' "$code" "${ip:-?}"
        [[ $code == 200 ]] || return 1
        if ! cmp -s -- "$CHALLENGE" "$TMP/acme.body"; then
            printf ' (получен другой файл)'
            return 1
        fi
    else
        rc=$?
        printf 'curl %s (%s)' "$rc" "$(cat "$TMP/acme.curl-error")"
        return 1
    fi
}
check_webroot() {
    local domain=$1 url detail deadline
    url="http://$domain/.well-known/acme-challenge/${CHALLENGE##*/}"
    # Reload асинхронный. Старый worker ещё может отвечать с прежним webroot.
    # Каждый запрос — новое соединение, с настоящим Host, прямо в местный Nginx.
    deadline=$((SECONDS + 12))
    until detail=$(probe_webroot "$url" --resolve "$domain:80:127.0.0.1"); do
        if (( SECONDS >= deadline )); then
            say "Локальный Nginx, $domain через 127.0.0.1:80 — $detail." >&2
            namei -l "$CHALLENGE" >&2 || true
            ss -ltnp 'sport = :80' >&2 || true
            die 'Nginx не отдал проверочный файл. Проверьте владельца сокета, права прохода www-data и журнал nginx.'
        fi
        sleep .4
    done
    say "Локальный webroot $domain — $detail, файл совпал."
    # Обращение с VPS к его публичному имени может идти через NAT/CDN.
    # Итоговую доступность извне проверяет сам центр сертификации.
    if detail=$(probe_webroot "$url" --location --max-redirs 3 --proto-redir '=http,https'); then
        say "Публичное имя $domain с этого VPS — $detail, файл совпал."
    else
        say "Публичное имя $domain с этого VPS — $detail. Результат внешней проверки покажет Certbot." >&2
    fi
}
certificate() {
    local file=$1 cn d mail version
    local -a dns args=()
    mapfile -t dns < <(jq -r '[.panel,.reality,.cdn]|unique[]|select(length>0)' "$file")
    cn=$(python3 -c 'import sys,hashlib;print("origin-"+hashlib.sha256(" ".join(sys.argv[1:]).encode()).hexdigest()[:20])' "${dns[@]}")
    if [[ -f $LE/live/$cn/fullchain.pem ]] && openssl x509 -in "$LE/live/$cn/fullchain.pem" -checkend 604800 -noout; then
        return
    fi
    install -d -m 755 "$WEBROOT" "$WEBROOT/.well-known" "$WEBROOT/.well-known/acme-challenge"
    CHALLENGE=$(mktemp "$WEBROOT/.well-known/acme-challenge/xui-XXXXXXXXXXXX")
    openssl rand -hex 16 >"$CHALLENGE"
    chmod 644 "$CHALLENGE"
    for d in "${dns[@]}"; do
        check_webroot "$d"
        args+=(-d "$d")
    done
    rm -f "$CHALLENGE"; CHALLENGE=''
    mail=$(jq -r '.email // ""' "$file")
    if [[ -n $mail ]]; then
        args+=(--email "$mail")
    else
        version=$(certbot --version)
        if dpkg --compare-versions "${version##* }" lt 3.3.0; then args+=(--register-unsafely-without-email); fi
    fi
    certbot certonly --non-interactive --agree-tos --webroot -w "$WEBROOT" \
        --config-dir "$LE" --work-dir /var/lib/xui-mgr-certbot --logs-dir /var/log/xui-mgr-certbot \
        --cert-name "$cn" --keep-until-expiring "${args[@]}"
}
renew_cert() {
    local -a extra=()
    case ${1:-} in --dry-run) extra=(--dry-run);; '') ;; *) die 'Допускается только --dry-run.';; esac
    certbot renew --config-dir "$LE" --work-dir /var/lib/xui-mgr-certbot --logs-dir /var/log/xui-mgr-certbot \
        --cert-name "$(py lineage)" --deploy-hook "$HOOK" "${extra[@]}"
}
started() {
    local i port
    port=$(jq -r '.ports.panel' "$S/state.json")
    for ((i=0;i<60;i++)); do
        if ss -H -ltn "sport = :$port" | grep -F "127.0.0.1:$port " >/dev/null; then return; fi
        sleep .5
    done
    die 'Панель не открыла локальный сокет. См. journalctl -u x-ui -n 40.'
}
init_db() {
    install -d -m 700 /etc/x-ui
    (cd "$APP"; "$APP/x-ui" migrate) >"$TMP/migration.log" 2>&1 ||
        die 'Бинарник панели не смог мигрировать базу.'
    [[ -s $DB ]] || die 'Не создана база панели.'
    if [[ ! -s $S/token ]]; then
        (cd "$APP"; "$APP/x-ui" setting -getApiToken -tokenName xui-mgr -tokenScope admin) >"$TMP/token.log" 2>&1
        awk '$1=="apiToken:" && length($2)>=16 {print $2}' "$TMP/token.log" >"$TMP/api-token"
        [[ $(wc -l <"$TMP/api-token") == 1 ]] || die '3X-UI не выдала токен менеджера.'
        install -m 600 "$TMP/api-token" "$S/token"
    fi
}
archive_to() {
    local stage
    stage=$(mktemp -d "$TMP/pack.XXXXXXXX")
    py pack "$1" "$stage" || return 1
    chmod 600 "$1"
}
backup_now() {
    install -d -m 700 "$BACK"
    local a file
    a=$(mktemp "$BACK/.new.XXXXXXXX")
    archive_to "$a"
    file="$BACK/xui-$(date -u +%Y%m%dT%H%M%SZ)-${a##*.}.tar.gz"
    mv -T "$a" "$file"; say "$file"
}
begin_change() {
    # Снимок хранится на диске до конца смены. После аварийного reboot
    # следующая команда сначала вернёт рабочую версию.
    touch "$S/panel-was-stopped"
    systemctl stop x-ui
    if ! (set -e; archive_to "$S/previous.partial"); then
        systemctl start x-ui
        die 'Не удалось создать снимок перед изменением.'
    fi
    mv -T "$S/previous.partial" "$S/previous.tar.gz"
    ACTIVE_ROLLBACK=1
    rm -f "$S/panel-was-stopped"
}
load_payload() {
    local dir=$1
    # Старые WAL/SHM удаляются вместе с каталогом только при остановленной службе.
    systemctl stop x-ui
    rm -rf -- /etc/x-ui "$LE" "$SITE"
    install -d -m 700 /etc/x-ui "$LE"
    install -d -m 755 "$SITE"
    cp -a "$dir/panel/." /etc/x-ui/
    cp -a "$dir/acme/." "$LE/"
    cp -a "$dir/site/." "$SITE/"
    find "$SITE" -type d -exec chmod 755 {} +
    find "$SITE" -type f -exec chmod 644 {} +
    install -m 600 "$dir/state.json" "$S/state.json"
    install -m 600 "$dir/token" "$S/token"
    # Путь сертификата уже восстановлен, поэтому можно тестировать кандидат.
    if nginx -t -c "$dir/nginx.conf" 2>/dev/null; then
        ng_apply "$dir/nginx.conf"
    else
        say 'Собираю эквивалентный конфиг для установленной версии Nginx.'
        ng_render "$S/state.json" "$TMP/restored-nginx.conf" 0
        ng_apply "$TMP/restored-nginx.conf"
    fi
    systemctl start x-ui
}
rollback() {
    local dir
    dir=$(mktemp -d "$TMP/rollback.XXXXXXXX")
    # Защитный дочерний shell сохраняет errexit даже при вызове обработчика.
    (set -Eeuo pipefail; py unpack "$S/previous.tar.gz" "$dir"; load_payload "$dir"; started)
}
finish() {
    local rc=$? rb=0
    trap - EXIT INT TERM HUP
    set +e
    if [[ $ACTIVE_ROLLBACK == 1 && -f $S/previous.tar.gz ]]; then
        say 'Возвращаю исходную конфигурацию…' >&2
        ( set -e; rollback ) ; rb=$?
        if (( rb == 0 )); then rm -f "$S/previous.tar.gz"; else say 'Снимок сохранён в /etc/xui-mgr/previous.tar.gz. Следующий запуск повторит восстановление.' >&2; fi
        (( rc != 0 )) || rc=1
    fi
    if [[ -e $S/panel-was-stopped && ! -e $S/previous.tar.gz ]]; then
        systemctl start x-ui && rm -f "$S/panel-was-stopped"
    fi
    if [[ -n ${CHALLENGE:-} ]]; then rm -f "$CHALLENGE"; fi
    if [[ -n $TMP && -d $TMP ]]; then
        if [[ -f $TMP/release-stage ]]; then
            local stage; stage=$(cat "$TMP/release-stage")
            [[ $stage == /usr/local/.xui-download.* ]] && rm -rf -- "$stage"
        fi
        rm -rf -- "$TMP"
    fi
    exit "$rc"
}
commit_change() { rm -f "$S/previous.tar.gz"; ACTIVE_ROLLBACK=0; }
check_origin() {
    local host expected first i
    host=$(jq -r .panel "$S/state.json")
    first=$(jq -r .reality "$S/state.json")
    for expected in "$host" "$first"; do
        [[ -n $expected ]] || continue
        local ok=0
        for ((i=0;i<8;i++)); do
            if curl -q --noproxy '*' -fsS --max-time 8 --resolve "$expected:443:127.0.0.1" \
                "https://$expected/" -o "$TMP/cover.received" &&
                cmp -s "$SITE/index.html" "$TMP/cover.received"; then ok=1; break; fi
            sleep .5
        done
        [[ $ok == 1 ]] || die "Не получен сайт с действительным сертификатом на $expected."
    done
    py panelcheck
    py ports
}
configure() {
    local mode=$1 first=0 draft="$TMP/candidate.json"
    if [[ -e $S/state.json ]]; then cp "$S/state.json" "$draft"; else py gen "$(xray_bin)" "$draft"; fi
    read_form "$draft" "$mode"
    if [[ ! -e $S/ready ]]; then
        first=1
        ng_render "$draft" "$TMP/bootstrap.conf" 1; ng_apply "$TMP/bootstrap.conf"
    fi
    certificate "$draft"
    ng_render "$draft" "$TMP/nginx.conf" 0
    nginx -t -c "$TMP/nginx.conf"
    if [[ $first == 0 ]]; then
        begin_change
    else
        systemctl stop x-ui
    fi
    install -m 600 "$draft" "$S/state.new"; mv -fT "$S/state.new" "$S/state.json"
    if [[ $first == 1 ]]; then init_db; fi
    py settings "$first"
    systemctl start x-ui; started
    py sync
    if [[ $first == 1 ]]; then py first; fi
    # Перезапуск после API гарантирует проверку именно сохраняемой конфигурации.
    systemctl restart x-ui; started
    ng_apply "$TMP/nginx.conf"
    wait_xray
    check_origin
    py verify
    systemctl enable xui-mgr-network.service
    systemctl enable --now nginx x-ui xui-mgr-renew.timer
    touch "$S/ready"; commit_change
    py access
}
wait_xray() {
    local i
    for ((i=0;i<60;i++)); do
        if ss -H -lunp 'sport = :443' | grep -i xray >/dev/null; then return; fi
        sleep .5
    done
    die 'На UDP/443 не появился Xray. Проверьте journalctl -u x-ui.'
}
import_archive() {
    local source dir
    source=$(realpath -e -- "$1"); [[ -f $source ]] || die 'Файл архива не найден.'
    say 'Восстановление заменит базу, ключи, настройки Nginx и учётные данные содержимым выбранного архива.'
    yesno 'Восстановить этот доверенный архив?' || return 0
    dir=$(mktemp -d "$TMP/import.XXXXXXXX")
    py unpack "$source" "$dir"
    prepare_host
    if [[ -f $S/ready ]]; then begin_change; fi
    load_payload "$dir"
    started; wait_xray; check_origin; py verify
    systemctl enable xui-mgr-network.service
    systemctl enable --now x-ui nginx xui-mgr-renew.timer
    touch "$S/ready"; commit_change; say 'Архив восстановлен.'
}
# Часть 2. Диагностика, управление клиентами и интерактивное меню.
status_cmd() {
    say "3X-UI $RELEASE"
    for unit in x-ui nginx xui-mgr-renew.timer; do
        printf '%s: ' "$unit"; systemctl is-active "$unit" || true
    done
    report_tuning
}
diagnose() {
    local host cert
    status_cmd
    nginx -t
    ss -lntup '( sport = :443 or sport = :7443 or sport = :8443 or sport = :9443 )'
    ufw status
    cert="$LE/live/$(py lineage)/fullchain.pem"
    openssl x509 -noout -subject -dates -ext subjectAltName -in "$cert"
    openssl x509 -noout -checkend 604800 -in "$cert"
    systemctl list-timers --all xui-mgr-renew.timer
    check_origin
    py verify
    host=$(jq -r 'if .reality=="" then .panel else .reality end' "$S/state.json")
    if curl -V | grep -qw HTTP3; then
        curl -q --noproxy '*' --http3-only --max-time 12 -fsS --resolve "$host:443:127.0.0.1" \
            "https://$host/" -o "$TMP/h3.html"
        cmp "$SITE/index.html" "$TMP/h3.html" && say 'HTTP/3 без авторизации вернул сайт.'
    elif python3 -c 'import aioquic' >/dev/null 2>&1; then
        py http3
    else
        say 'HTTP/3-ответ не проверен: для этого теста нужен curl с HTTP3 или python3-aioquic.'
    fi
}
remove_all() {
    local rule
    say 'Удаление остановит Xray и панель, удалит их базу, сайт и закрытые ключи этой установки.'
    if [[ -f $S/ready ]] && yesno 'Сначала сохранить резервный архив?'; then backup_now; fi
    yesno 'Подтверждаете удаление этой установки?' || return 0
    systemctl disable --now xui-mgr-renew.timer xui-mgr-network.service x-ui 2>/dev/null || true
    if [[ -f $S/nginx.original ]]; then
        ng_apply "$S/nginx.original"
        systemctl stop nginx
        if [[ ! -e $S/nginx.was-enabled ]]; then systemctl disable nginx; fi
    fi
    rm -f /etc/systemd/system/{x-ui.service,xui-mgr-network.service,xui-mgr-renew.service,xui-mgr-renew.timer} "$HOOK"
    systemctl daemon-reload
    rm -rf -- "$APP" /etc/x-ui "$SITE" "$LE" /var/lib/xui-mgr-certbot /var/log/xui-mgr-certbot
    rm -f "$MOD" "$TUNE"
    if [[ -f $S/sysctl.original && -f $S/sysctl.after.sha ]]; then
        if sha256sum --status -c "$S/sysctl.after.sha"; then
            cp -p "$S/sysctl.original" /etc/sysctl.conf
        else
            install -d -m 700 "$BACK"
            cp -p "$S/sysctl.original" "$BACK/sysctl.conf.before-xui"
            say 'sysctl.conf менялся вручную. Исходная копия сохранена в каталоге резервных копий.'
        fi
    fi
    if [[ -f $S/sysctl.before ]]; then sysctl -p "$S/sysctl.before" >/dev/null 2>&1 || true; fi
    sysctl --system >/dev/null 2>&1 || true
    if [[ -f $S/firewall.added ]]; then
        while read -r rule; do
            case $rule in 80/tcp|443/tcp|443/udp)
                if [[ $rule == */tcp ]] && ssh_ports | grep -Fx "${rule%/tcp}" >/dev/null; then continue; fi
                ufw --force delete allow "$rule" || true;;
            esac
        done < <(sort -u "$S/firewall.added")
    fi
    rm -f "$MGR" /usr/local/bin/xm
    rm -rf -- "$S"
    say 'Удалено. Резервные архивы, пакеты ОС и разрешения SSH сохранены.'
}
menu() {
    local action name file
    cat <<'MENU'
1  Данные доступа              6  Удалить клиента
2  Статус служб и BBR          7  CDN и маршрутизация RU/Direct
3  Список клиентов             8  Смена доменов / SNI
4  Добавить клиента            9  Создать резервный архив
5  Ссылки и QR                10  Восстановить архив
11 Диагностика                12  Проверить туннели реальным Xray-клиентом
13 Полное удаление             0  Выход
MENU
    read -r -p '> ' action
    case $action in
      0) return;; 1) py access; status_cmd;; 2) status_cmd;; 3) py list;;
      4|5|6) read -r -p 'Имя клиента: ' name
        case $action in 4) py add "$name";; 5) py links "$name";; 6) delete_user "$name";; esac;;
      7) configure options;; 8) configure domains;; 9) backup_now;;
      10) read -r -p 'Абсолютный путь к архиву: ' file; import_archive "$file";;
      11) diagnose;; 12) py tunnels;; 13) remove_all;; *) die 'Нет такого пункта.';;
    esac
}
delete_user() {
    if yesno "Удалить клиента $1 из всех протоколов?"; then py del "$1"; fi
}
main() {
    local op=${1:-menu}
    case $op in --help|-h|help) help_text; return;; --check) bash -n "$SELF"; py selftest; return;; esac
    require_root
    if [[ $op == boot-network ]]; then
        [[ -f $S/owned && -f $TUNE ]] || die 'Отсутствует конфигурация сети.'
        if ! sysctl -p "$TUNE"; then say 'Ядро отклонило часть параметров.'; fi
        report_tuning
        return
    fi
    TMP=$(mktemp -d /var/tmp/xui-mgr.XXXXXXXX)
    trap finish EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM HUP
    # Один писатель для менеджера, Certbot и восстановления после сбоя.
    exec 9>/run/xui-mgr.lock
    flock -w 60 9 || die 'Менеджер занят другой операцией.'
    if [[ -f $S/previous.tar.gz ]]; then
        say 'Восстанавливаю контрольную точку незавершённой операции.'
        rollback; rm -f "$S/previous.tar.gz" "$S/panel-was-stopped"
    elif [[ -f $S/panel-was-stopped ]]; then
        systemctl start x-ui; rm -f "$S/panel-was-stopped"
    fi
    case $op in
      install) prepare_host; if [[ -f $S/ready ]]; then say 'Уже установлено. Управление: sudo xm'; else configure install; fi;;
      restore) [[ $# == 2 ]] || die 'Нужен путь к архиву.'; import_archive "$2";;
      uninstall) [[ -f $S/owned ]] || die 'Управляемой установки нет.'; remove_all;;
      menu) if [[ -f $S/ready ]]; then menu; else prepare_host; configure install; fi;;
      *) [[ -f $S/ready ]] || die 'Сначала выполните sudo bash install.sh install (или restore).'
         case $op in
           status) status_cmd;; access) py access; status_cmd;; list) py list;;
           diag) diagnose;; tunnels) py tunnels "${2:-}";; backup) backup_now;;
           add|links|del) [[ $# == 2 ]] || die 'Укажите имя клиента.'
             if [[ $op == del ]]; then delete_user "$2"; else py "$op" "$2"; fi;;
           options|domains) configure "$op";; renew) renew_cert "${2:-}";;
           *) help_text; exit 2;;
         esac;;
    esac
}
main "$@"
