"""Interactive per-site Certbot/webroot workflow invoked by modules/07-ssl.sh."""
import ipaddress
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import sys
import tempfile
from dataclasses import dataclass

CONF = Path("/etc/nginx/conf.d")
LIVE = Path("/etc/letsencrypt/live")
WEBROOT = Path("/var/www/server-init-acme")
PROJECTS = Path("/opt/server-init")
MARK = "# Managed by server-init: "
DOMAIN = re.compile(r"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}")
IMAGE = re.compile(r"[a-z0-9][a-z0-9.:/_-]*(?:@sha256:[a-f0-9]{64})?", re.ASCII | re.I)


def run(*args, capture=False):
    result = subprocess.run(args, check=True, text=True, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE if capture else None)
    return result.stdout


def yes(prompt, default=False):
    while True:
        answer = input(prompt + (" [Y/n] " if default else " [y/N] ")).strip().lower()
        if not answer:
            return default
        if answer in ("y", "yes", "д", "да", "n", "no", "н", "нет"):
            return answer in ("y", "yes", "д", "да")


def port(prompt, default, *, host=False):
    while True:
        value = input(f"{prompt} [{default}]: ").strip() or str(default)
        if not re.fullmatch(r"[1-9][0-9]{0,4}", value) or int(value) > 65535:
            print("Нужен порт от 1 до 65535.")
            continue
        number = int(value)
        if host and number in (80, 443):
            print("Порты 80 и 443 на хосте нужны системному Nginx. Введи другой порт.")
            continue
        return number


@dataclass
class Site:
    domain: str
    backend: int
    www: bool = False
    image: str = ""
    internal: int = 80

    @property
    def names(self):
        return [self.domain] + (["www." + self.domain] if self.www else [])

    @property
    def cert(self):
        # A separate namespace protects existing SAN certificates named after a domain.
        return "server-init-" + self.domain

    @property
    def path(self):
        return CONF / (self.cert + ".conf")

    @property
    def compose(self):
        return PROJECTS / self.domain / "compose.yaml"

    def compose_text(self):
        return f"""name: {self.domain.replace('.', '_')}
services:
  app:
    image: "{self.image}"
    restart: unless-stopped
    ports:
      - "127.0.0.1:{self.backend}:{self.internal}"
"""

    def nginx(self, tls):
        names = " ".join(self.names)
        action = "return 301 https://$host$request_uri;" if tls else "return 404;"
        http = f"""{MARK}{names}
server {{
    listen 80;
    server_name {names};
    location ^~ /.well-known/acme-challenge/ {{
        root {WEBROOT};
        default_type text/plain;
        try_files $uri =404;
    }}
    location / {{ {action} }}
}}
"""
        if not tls:
            return http
        return http + f"""
server {{
    listen 443 ssl;
    server_name {names};
    ssl_certificate {LIVE / self.cert}/fullchain.pem;
    ssl_certificate_key {LIVE / self.cert}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    location / {{
        proxy_pass http://127.0.0.1:{self.backend};
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Proto https;
    }}
}}
"""

    def check_existing(self):
        if self.path.is_symlink():
            raise ValueError(f"Символическая ссылка вместо конфига: {self.path}")
        if self.path.exists():
            expected = MARK + " ".join(self.names) + "\n"
            if not self.path.read_text().startswith(expected):
                raise ValueError(f"Чужой конфиг или другой набор имён в {self.path}.")
        for other in CONF.glob("server-init-*.conf"):
            if other != self.path:
                text = other.read_text()
                if text.startswith(MARK) and f"proxy_pass http://127.0.0.1:{self.backend};" in text:
                    raise ValueError(f"Порт {self.backend} уже используется в {other}.")
        directory = LIVE / self.cert
        if directory.exists():
            san = run("openssl", "x509", "-in", directory / "cert.pem", "-noout",
                      "-ext", "subjectAltName", capture=True)
            if set(re.findall(r"DNS:([^,\s]+)", san.lower(), re.I)) != set(self.names):
                raise ValueError(f"Проверь состав сертификата {self.cert}. Изменение отменено.")

    def prepare_compose(self, trial):
        if not self.image:
            return
        if any(p.is_symlink() for p in (PROJECTS, self.compose.parent, self.compose)):
            raise ValueError("Символические ссылки в пути проекта запрещены.")
        content = self.compose_text()
        if self.compose.exists():
            if self.compose.read_text() != content:
                raise ValueError(f"Существующий {self.compose} отличается. Выбери готовый проект.")
        elif not trial:
            self.compose.parent.mkdir(parents=True, exist_ok=True)
            with self.compose.open("x") as out:
                out.write(content)
        if not trial:
            print(f"Запуск приложения: sudo docker compose -f {self.compose} up -d")


def collect():
    sites = []
    names = set()
    print("Каждый сайт получит свой сертификат. Пустая строка завершает список.")
    while True:
        domain = input("Основной домен: ").strip().lower()
        if not domain and sites:
            return sites
        if len(domain) > 230 or not DOMAIN.fullmatch(domain):
            print("Введи DNS-имя без схемы, пути и порта.")
            continue
        site = Site(domain, 18081 + len(sites))
        if site.path.is_file() and not site.path.is_symlink():
            old = site.path.read_text()
            if old.startswith(MARK):
                site.www = "www." + domain in old.splitlines()[0].split()
                match = re.search(r"proxy_pass http://127\.0\.0\.1:([0-9]+);", old)
                if match:
                    site.backend = int(match.group(1))
        site.www = yes(f"Включить www.{domain} в сертификат этого сайта?", site.www)
        site.backend = port("HTTP-порт приложения на хосте (127.0.0.1)", site.backend, host=True)
        if names.intersection(site.names) or any(s.backend == site.backend for s in sites):
            print("Домен, псевдоним или порт уже заняты. Введи сайт заново.")
            continue
        if yes("Создать отдельный compose.yaml для готового Docker-образа?"):
            site.image = input("Образ с тегом или digest: ").strip()
            if not IMAGE.fullmatch(site.image):
                raise ValueError("Некорректное имя образа.")
            site.internal = port("HTTP-порт внутри контейнера", 80)
        names.update(site.names)
        sites.append(site)


def replace(path, text):
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as tmp:
        tmp.write(text)
    try:
        os.chmod(tmp.name, 0o644)
        os.replace(tmp.name, path)
    finally:
        Path(tmp.name).unlink(missing_ok=True)


def reload_nginx(expected=None):
    # -T validates syntax and shows whether the system config includes our file.
    check = subprocess.run(["nginx", "-T"], capture_output=True, text=True)
    if check.returncode or "conflicting server name" in check.stderr:
        raise ValueError(check.stderr.strip() or "Ошибка nginx -T")
    if expected and f"# configuration file {expected}:" not in check.stdout:
        raise ValueError(f"Nginx не подключает {expected}. Проверь include в nginx.conf.")
    run("systemctl", "reload", "nginx")


def configure(site, email, trial, launch=False):
    site.check_existing()
    previous = site.path.read_text() if site.path.exists() else None
    site.prepare_compose(trial)
    if launch and site.image and not trial:
        run("docker", "compose", "-f", site.compose, "up", "-d", "--no-recreate")
    # Never remove a working HTTPS server during validation or a dry run.
    changed = False
    try:
        if previous is None:
            changed = True
            replace(site.path, site.nginx(False))
            reload_nginx(site.path)
        args = ["certbot", "certonly", "--webroot", "-w", WEBROOT, "--cert-name", site.cert,
                "--non-interactive", "--agree-tos", "--email", email]
        for name in site.names:
            args.extend(["-d", name])
        if trial:
            run(*args, "--dry-run")
            return
        run(*args, "--keep-until-expiring", "--deploy-hook", "nginx -t -q && systemctl reload nginx")
        changed = True
        replace(site.path, site.nginx(True))
        reload_nginx(site.path)
        changed = False
    finally:
        if changed:
            if previous is None:
                site.path.unlink(missing_ok=True)
            else:
                replace(site.path, previous)
            reload_nginx()
    # A renewal failure must not take the newly secured site offline.
    print(f"HTTPS настроен для {site.domain}. Проверяю продление.")
    run("certbot", "renew", "--dry-run", "--no-random-sleep-on-renew", "--cert-name", site.cert)
    if not run("ss", "-H", "-ltn", f"sport = :{site.backend}", capture=True).strip():
        print(f"[!] Порт {site.backend} пока не слушается. До запуска приложения возможен 502.")


def check_dns(site, ip):
    for name in site.names:
        addresses = {r[4][0] for r in socket.getaddrinfo(name, 80, type=socket.SOCK_STREAM)}
        if ip and addresses != {ip}:
            raise ValueError(f"Для {name} ожидался только A {ip}, получено {sorted(addresses)}.")


def apply_sites(sites, email, ip, trial):
    launch = False
    if not trial:
        if any(site.image for site in sites):
            launch = yes("Запустить указанные доверенные образы через Docker Compose с правами root?")
        run("systemctl", "enable", "--now", "certbot.timer")
        run("systemctl", "is-active", "--quiet", "certbot.timer")
    failed = []
    for site in sites:
        try:
            check_dns(site, ip)
            configure(site, email, trial, launch)
            print(f"[ok] {site.domain} — {'пробный выпуск' if trial else 'HTTPS и продление'}")
        except (OSError, ValueError, subprocess.CalledProcessError) as exc:
            print(f"[x] {site.domain}: {exc}", file=sys.stderr)
            failed.append(site.domain)
    if failed:
        print("Требуют проверки: " + ", ".join(failed), file=sys.stderr)
    return not failed


def main():
    sites = collect()
    email = input("Email для Let's Encrypt: ").strip()
    if not re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+", email):
        raise ValueError("Нужен email для Let's Encrypt.")
    ip = input("IPv4 VPS для проверки A (Enter при включённом прокси Cloudflare): ").strip()
    if ip:
        ip = str(ipaddress.IPv4Address(ip))
    print("\nПлан. В каждой зоне Cloudflare настрой A для @, открой TCP 80 и 443.")
    for site in sites:
        print(f"{site.domain} → {ip or 'IPv4 VPS'} → 127.0.0.1:{site.backend} | {site.cert}")
        if site.www:
            print(f"  CNAME www → {site.domain}")
        if site.image:
            print(f"  {site.compose} → {site.image}, порт контейнера {site.internal}")
    print("Для проверки по IP выбери DNS only. Проверь отсутствие лишних AAAA.")
    print("Для готового Compose публикуй порт только на 127.0.0.1. Порты 80/443 нужны Nginx.")
    print("Для HTTP-01 разреши /.well-known/acme-challenge/ без авторизации и кеширования.")
    trial = yes("Пробный выпуск без сохранения конфигов и сертификатов?", True)
    print("Будут установлены системные Nginx и Certbot. Для выпуска откроется проверочный путь HTTP.")
    if not yes("DNS настроен. Принять условия Let's Encrypt и продолжить?"):
        if os.environ.get("SERVER_INIT_STEP") == "1":
            os.write(3, b"skip\n")
        return 0

    os.environ["DEBIAN_FRONTEND"] = "noninteractive"
    run("apt-get", "update", "-y", "-o", "APT::Update::Error-Mode=any")
    run("apt-get", "install", "-y", "--no-remove", "nginx", "certbot", "openssl", "iproute2")
    run("nginx", "-t")
    run("systemctl", "enable", "--now", "nginx")
    WEBROOT.mkdir(parents=True, exist_ok=True)
    if trial:
        if not apply_sites(sites, email, ip, True):
            return 1
        if not yes("Проверки прошли. Выпустить боевые сертификаты сейчас с теми же параметрами?"):
            return 0
    if not apply_sites(sites, email, ip, False):
        return 1
    print("Проверь приложения и выбери Full (strict) для каждой проксируемой зоны Cloudflare.")
    return 0


def interrupted(*_):
    raise KeyboardInterrupt


if __name__ == "__main__":
    signal.signal(signal.SIGHUP, interrupted)
    signal.signal(signal.SIGTERM, interrupted)
    try:
        sys.exit(main())
    except (EOFError, KeyboardInterrupt):
        sys.exit("Ввод прерван. Настройка остановлена.")
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
