#!/usr/bin/env bash
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/../lib/common.sh"
preflight
packages=("$@")
line=""
if (( $# == 0 )); then
  ask "Имена пакетов через пробел (Enter — пропуск): " line
  read -ra packages <<< "$line"
fi
(( ${#packages[@]} )) || skip
for package in "${packages[@]}"; do
  [[ $package =~ ^[a-z0-9][a-z0-9.+-]*[a-z0-9.+]$ ]] || die "Некорректное имя пакета: $package"
done
export DEBIAN_FRONTEND=noninteractive
apt-get update -y -o APT::Update::Error-Mode=any
apt-get install -y --no-remove "${packages[@]}"
ok "Установлено: ${packages[*]}"
