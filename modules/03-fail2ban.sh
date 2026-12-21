#!/usr/bin/env bash
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/../lib/common.sh"
source "$HERE/../lib/service.sh"
preflight
confirm "Установить Fail2ban?" y || skip

jail=no
if confirm "Настроить jail для sshd?" y; then
  jail=yes
  ask "bantime [1h]: " ban
  ask "findtime [10m]: " find
  ask "maxretry [5]: " retries
  ban=${ban:-1h}; find=${find:-10m}; retries=${retries:-5}
  [[ $ban =~ ^[1-9][0-9]*[smhdw]?$ && $find =~ ^[1-9][0-9]*[smhdw]?$ &&
     $retries =~ ^[1-9][0-9]*$ ]] || die "Некорректные интервалы или число попыток."
  actual=$(sshd -T | awk '$1=="port"{print $2}')
  if [[ -z ${SSH_PORT:-} ]]; then
    ask "Порт SSH [$actual]: " SSH_PORT
    SSH_PORT=${SSH_PORT:-$actual}
  fi
  if ! valid_port "$SSH_PORT" || [[ $actual != "$SSH_PORT" ]] || ! listening "$SSH_PORT"; then
    die "Порт не соответствует активной конфигурации sshd."
  fi
fi
export DEBIAN_FRONTEND=noninteractive
apt-get update -y -o APT::Update::Error-Mode=any
if [[ $VERSION_ID == 24.04 ]]; then
  # В исходной версии Noble отсутствует совместимость с Python 3.12 (LP #2055114).
  version=$(LC_ALL=C apt-cache policy fail2ban | awk '$1=="Candidate:" {print $2}')
  dpkg --compare-versions "$version" ge 1.0.2-3ubuntu0.1 ||
    die "Для Fail2ban нужен репозиторий noble-updates (universe) и версия от 1.0.2-3ubuntu0.1."
fi
apt-get install -y --no-remove fail2ban python3-systemd iptables
if [[ $jail == yes ]]; then
  service_prepare fail2ban /etc/fail2ban/jail.d/99-server-init.local
  cat >"$candidate" <<CONFIG
[sshd]
enabled = true
backend = systemd
port = $SSH_PORT
bantime = $ban
findtime = $find
maxretry = $retries
CONFIG
  service_replace
  fail2ban-client -t
  service_start
  for _ in {1..10}; do
    if fail2ban-client status sshd >/dev/null 2>&1; then break; fi
    sleep 1
  done
  fail2ban-client status sshd
  actions=$(fail2ban-client get sshd actions)
  found=no
  while read -r action; do
    [[ $action =~ ^[[:alnum:]_.-]+$ ]] || continue
    if [[ $(fail2ban-client get sshd action "$action" port) == "$SSH_PORT" ]]; then found=yes; fi
  done <<< "$actions"
  [[ $found == yes ]] || die "Не подтверждён порт блокировки SSH."
  changed=no
else
  systemctl enable --now fail2ban
  systemctl is-active --quiet fail2ban
fi
ok "Fail2ban запущен."
