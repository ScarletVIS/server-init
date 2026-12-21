#!/usr/bin/env bash
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/../lib/common.sh"
source "$HERE/../lib/service.sh"
preflight
confirm "Настроить клиент Xray (VLESS)?" n || skip
unset uri password
uri="" mode=""
secret "Ссылка vless:// (скрыта): " uri
ask "Порт SOCKS5 [10808]: " socks
ask "Порт HTTP [10809]: " http
socks=${socks:-10808}
http=${http:-10809}
host=127.0.0.1
password=""
if confirm "Разрешить доступ из доверенной локальной сети?" n; then
  warn "Ограничь клиентов файрволом. Аутентификация локального прокси не шифрует соединение."
  ask "Частный IPv4 этого компьютера: " host
  [[ $host != 127.0.0.1 ]] || die "Выбери частный адрес интерфейса."
  secret "Пароль для пользователя proxy (от 12 символов): " password
fi
ask "1) Все запросы к прокси  2) Только выбранные сервисы: " mode
presets=""
domains=()
if [[ $mode == 2 ]]; then
  say "1 Telegram  2 YouTube  3 Google  4 OpenAI  5 X  6 Meta  7 Netflix  8 Discord"
  ask "Номера через пробел: " presets
  while :; do
    ask "Дополнительный домен (пусто — закончить): " domain
    [[ -n $domain ]] || break
    domains+=("$domain")
  done
fi
# Секреты передаются через stdin, не через командную строку.
render() {
  printf '%s\n' "$uri" "$host" "$password" "$socks" "$http" "$mode" "$presets" "${domains[@]}" |
    python3 -I "$HERE/../lib/xray_config.py"
}
render >/dev/null
bash "$HERE/../lib/install-xray.sh"
xray=/usr/local/lib/server-init-xray/v26.11.9/xray
dir=/usr/local/etc/xray
install -d -o root -g server-init-xray -m 0750 "$dir"
service_prepare xray "$dir/config.json" .json
render > "$candidate"
unset password uri
chown root:server-init-xray "$candidate"
chmod 640 "$candidate"
runuser -u server-init-xray -- "$xray" run -test -format json -config "$candidate" > "$backup/validation.log" 2>&1 ||
  die "Конфигурация отклонена. Закрытый лог: $backup/validation.log"
service_replace
service_start
sleep 1
systemctl is-active --quiet xray
if ! listening "$socks" || ! listening "$http"; then die "Не открылись порты прокси."; fi
changed=no
ok "SOCKS5 $host:$socks, HTTP $host:$http. Проверены локальные порты, доступность внешнего сервера проверь отдельно."
