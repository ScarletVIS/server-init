#!/usr/bin/env bash
#
# 07-ssl.sh — отдельные сайты Nginx или один общий сертификат.
# Режимы: nginx / apache / standalone / webroot. Автопродление certbot ставит
# системным таймером сам. Запуск отдельно:  sudo ./modules/07-ssl.sh
#
# Важно: A/AAAA-запись домена должна указывать на этот сервер, а порты 80/443
# быть доступны снаружи — иначе валидация Let's Encrypt не пройдёт.
#
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/../lib/common.sh"
preflight

valid_domain() {
  [[ "$1" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$ ]]
}

hdr "SSL-сертификат (Let's Encrypt)"
confirm "Выпустить SSL-сертификат на домен?" n || skip

say "1) Сайты на одном VPS — свой сертификат и конфиг Nginx для каждого домена"
say "2) Один сертификат для всех введённых имён (nginx/apache/standalone/webroot)"
mode=""
ask "Режим [1]: " mode
case "${mode:-1}" in
  1) exec python3 -I "$HERE/../lib/nginx_sites.py" ;;
  2) ;;
  *) die "Нужен режим 1 или 2." ;;
esac

say "Этот режим объединяет имена в один сертификат."
declare -a DOMAINS=()
say "Вводи домены по одному (example.com, www.example.com). Пустая строка — конец."
while :; do
  ask "Домен: " d
  if [[ -z "$d" ]]; then
    [[ ${#DOMAINS[@]} -eq 0 ]] && { warn "Нужен хотя бы один домен."; continue; }
    break
  fi
  d="${d,,}"
  if valid_domain "$d"; then
    DOMAINS+=("$d"); ok "принят (${#DOMAINS[@]})"
  else
    warn "Не похоже на доменное имя — пропущен."
  fi
done

# email для уведомлений об истечении
ask "Email для Let's Encrypt (пусто — без email): " LE_EMAIL

# способ валидации/установки
say ""
m=""
say "Способ выпуска:"
say "  1) nginx      (certbot сам пропишет сертификат в конфиг nginx)"
say "  2) apache     (certbot сам пропишет сертификат в конфиг apache)"
say "  3) standalone (поднимет временный сервер на :80 — веб-сервер должен быть остановлен)"
say "  4) webroot    (указать каталог, который уже отдаёт работающий веб-сервер)"
while :; do
  ask "Выбор [1-4]: " m
  case "$m" in
    1) METHOD=nginx;      break ;;
    2) METHOD=apache;     break ;;
    3) METHOD=standalone; break ;;
    4) METHOD=webroot;    break ;;
    *) warn "Введи 1, 2, 3 или 4." ;;
  esac
done

WEBROOT=""
if [[ "$METHOD" == webroot ]]; then
  while :; do
    ask "Каталог webroot (например /var/www/html): " WEBROOT
    [[ -n "$WEBROOT" && -d "$WEBROOT" ]] && break
    warn "Каталог не существует."
  done
fi

STAGING=0
say ""
say "Пробный выпуск --dry-run использует staging, не устанавливает сертификат."
confirm "Выполнить только пробный выпуск?" y && STAGING=1

REDIRECT=0
if [[ $STAGING == 0 && ( $METHOD == nginx || $METHOD == apache ) ]]; then
  confirm "Включить редирект HTTP→HTTPS?" y && REDIRECT=1
fi

# ─── выполнение ──────────────────────────────────────────────────────────────
export DEBIAN_FRONTEND=noninteractive
apt-get update -y -o APT::Update::Error-Mode=any
case "$METHOD" in
  nginx)  apt-get install -y --no-remove certbot python3-certbot-nginx  ;;
  apache) apt-get install -y --no-remove certbot python3-certbot-apache ;;
  *)      apt-get install -y --no-remove certbot                        ;;
esac

# для nginx/apache плагин правит конфиг существующего сервера — предупредим, если его нет
if [[ "$METHOD" == nginx  ]] && ! command -v nginx  >/dev/null 2>&1; then
  die "nginx не найден в системе — certbot не сможет прописать сертификат."
fi
if [[ "$METHOD" == apache ]] && ! command -v apache2 >/dev/null 2>&1; then
  die "apache2 не найден в системе — certbot не сможет прописать сертификат."
fi

# собираем аргументы certbot
declare -a ARGS=()
case "$METHOD" in
  nginx)      ARGS+=(--nginx) ;;
  apache)     ARGS+=(--apache) ;;
  standalone) ARGS+=(certonly --standalone) ;;
  webroot)    ARGS+=(certonly --webroot -w "$WEBROOT") ;;
esac
for d in "${DOMAINS[@]}"; do ARGS+=(-d "$d"); done
if [[ -n "$LE_EMAIL" ]]; then
  ARGS+=(-m "$LE_EMAIL")
else
  ARGS+=(--register-unsafely-without-email)
fi
ARGS+=(--agree-tos -n --expand --cert-name "${DOMAINS[0]}")
if (( STAGING )); then
  if [[ $METHOD == nginx || $METHOD == apache ]]; then ARGS=(certonly "${ARGS[@]}"); fi
  ARGS+=(--dry-run)
fi
if [[ $STAGING == 0 && ( $METHOD == nginx || $METHOD == apache ) ]]; then
  if (( REDIRECT )); then ARGS+=(--redirect); else ARGS+=(--no-redirect); fi
fi
certbot "${ARGS[@]}"
if (( STAGING )); then
  ok "Пробный выпуск успешен. Запусти повторно для установки."
else
  ok "Сертификат для ${DOMAINS[*]} получен. Проверяю продление."
  systemctl enable --now certbot.timer
  systemctl is-active --quiet certbot.timer
  certbot renew --dry-run --no-random-sleep-on-renew --cert-name "${DOMAINS[0]}"
  ok "Таймер и проверка продления прошли успешно."
fi
