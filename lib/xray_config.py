"""Convert interactive input on stdin to a complete Xray client configuration."""
import ipaddress
import json
import sys
import uuid
from urllib.parse import parse_qs, urlsplit

PRESETS = {
    "1": (["telegram"], ["telegram"]),
    "2": (["youtube"], []),
    "3": (["google"], []),
    "4": (["openai"], []),
    "5": (["twitter"], ["twitter"]),
    "6": (["facebook", "instagram"], ["facebook"]),
    "7": (["netflix"], ["netflix"]),
    "8": (["discord"], []),
}


def outbound(uri):
    link = urlsplit(uri)
    if (link.scheme != "vless" or not link.hostname or not link.port
            or link.password is not None or not link.username):
        raise ValueError
    identifier = str(uuid.UUID(link.username))
    query = parse_qs(link.query)
    if any(len(values) != 1 for values in query.values()):
        raise ValueError
    q = {key: values[0] for key, values in query.items()}
    net, sec = q.get("type", "tcp"), q.get("security", "none")
    if net not in ("tcp", "ws", "grpc") or sec not in ("none", "tls", "reality"):
        raise ValueError
    stream = {"network": net, "security": sec}
    tls = {"serverName": q.get("sni", q.get("host", link.hostname)),
           "fingerprint": q.get("fp", "chrome")}
    if sec == "tls":
        if "alpn" in q:
            tls["alpn"] = [item.strip() for item in q["alpn"].split(",")]
        stream["tlsSettings"] = tls
    elif sec == "reality":
        stream["realitySettings"] = dict(tls, password=q["pbk"], shortId=q.get("sid", ""),
                                         spiderX=q.get("spx", "/"))
    path = q.get("path", "/")
    if net == "ws":
        stream["wsSettings"] = {"path": path, "host": q.get("host", link.hostname)}
    elif net == "grpc":
        stream["grpcSettings"] = {"serviceName": q.get("serviceName", ""),
                                  "multiMode": q.get("mode") == "multi"}
    elif q.get("headerType") == "http":
        request = {"path": [path], "headers": {"Host": [q.get("host", link.hostname)]}}
        stream["tcpSettings"] = {"header": {"type": "http", "request": request}}
    user = {"id": identifier, "encryption": q.get("encryption", "none")}
    if "flow" in q:
        user["flow"] = q["flow"]
    server = {"address": link.hostname, "port": link.port, "users": [user]}
    return {"tag": "proxy", "protocol": "vless", "settings": {"vnext": [server]},
            "streamSettings": stream}


def config(uri, host, password, socks, http, mode, presets, *custom):
    ip = ipaddress.IPv4Address(host)
    socks, http = int(socks), int(http)
    if socks == http or not all(1024 <= port <= 65535 for port in (socks, http)):
        raise ValueError
    socks_settings, http_settings = {"udp": True}, {}
    if host != "127.0.0.1":
        private = ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")
        if not any(ip in ipaddress.ip_network(net) for net in private) or len(password) < 12:
            raise ValueError
        users = [{"user": "proxy", "pass": password}]
        socks_settings = {"auth": "password", "users": users, "udp": False}
        http_settings = {"users": users}
    result = {
        "log": {"loglevel": "warning"},
        "inbounds": [
            {"tag": "socks", "protocol": "socks", "listen": host, "port": socks,
             "settings": socks_settings},
            {"tag": "http", "protocol": "http", "listen": host, "port": http,
             "settings": http_settings},
        ],
        "outbounds": [outbound(uri), {"tag": "direct", "protocol": "freedom"}],
    }
    if mode == "1":
        return result
    if mode != "2":
        raise ValueError
    domains, ips = [], []
    for preset in presets.split():
        sites, networks = PRESETS[preset]
        domains.extend("geosite:" + site for site in sites)
        ips.extend("geoip:" + network for network in networks)
    for domain in custom:
        if domain.strip():
            domains.append(domain if ":" in domain else "domain:" + domain)
    rules = []
    if domains:
        rules.append({"type": "field", "domain": domains, "outboundTag": "proxy"})
    if ips:
        rules.append({"type": "field", "ip": ips, "outboundTag": "proxy"})
    if not rules:
        raise ValueError
    # A direct catch-all rule would prevent the IPIfNonMatch DNS pass.
    result["outbounds"].reverse()
    result["routing"] = {"domainStrategy": "IPIfNonMatch", "rules": rules}
    return result


if __name__ == "__main__":
    try:
        json.dump(config(*sys.stdin.read().splitlines()), sys.stdout, indent=2)
    except (ValueError, KeyError, TypeError, UnicodeError):
        sys.exit("Проверь VLESS, адрес, пароль, порты и правила маршрутизации.")
