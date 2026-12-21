#!/usr/bin/env bash
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/../lib/common.sh"
preflight
confirm "Установить Docker из официального репозитория?" n || skip
existing_user
export DEBIAN_FRONTEND=noninteractive
conflicts=()
for package in docker.io docker-doc docker-compose docker-compose-v2 podman-docker containerd runc; do
  if [[ $(dpkg-query -W -f='${db:Status-Status}' "$package" 2>/dev/null) == installed ]]; then
    conflicts+=("$package")
  fi
done
if systemctl is-active --quiet docker || systemctl is-active --quiet containerd; then
  warn "Запущен Docker или containerd. Установка может остановить работающие контейнеры."
  confirm "Продолжить в согласованное окно обслуживания?" n || skip
fi
apt-get update -y -o APT::Update::Error-Mode=any
repo=/etc/apt/sources.list.d/docker.list
line="deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $VERSION_CODENAME stable"
if [[ -e $repo ]]; then
  [[ $(cat "$repo") == "$line" ]] || die "Конфликт с $repo. Проверь существующий репозиторий."
fi
apt-get install -y --no-remove ca-certificates curl
install -m 0755 -d /etc/apt/keyrings
key=$(mktemp /etc/apt/keyrings/server-init.XXXXXXXX)
trap 'rm -f "$key"' EXIT
curl -fsS --proto '=https' https://download.docker.com/linux/ubuntu/gpg -o "$key"
chmod 644 "$key"
mv -fT "$key" /etc/apt/keyrings/docker.asc
if [[ ! -e $repo && ! -e /etc/apt/sources.list.d/docker.sources ]]; then
  printf '%s\n' "$line" > "$repo"
fi
apt-get update -y -o APT::Update::Error-Mode=any
if (( ${#conflicts[@]} )); then
  apt-get -s remove "${conflicts[@]}"
  confirm "Удалить конфликтующие пакеты и показанные зависимости?" n || skip
  apt-get remove -y "${conflicts[@]}"
fi
apt-get install -y --no-remove docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
docker info >/dev/null
docker compose version
if confirm "Выдать $NEWUSER доступ к docker (полномочия root)?" n; then
  usermod -aG docker "$NEWUSER"
  warn "Для обновления групп войди заново."
fi
ok "Docker и Compose доступны."
