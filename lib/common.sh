#!/usr/bin/env bash
#
# lib/common.sh — общие помощники для модулей setup-server.
# Подключается из модуля так:
#   HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   source "$HERE/../lib/common.sh"
#
set -euo pipefail

# ─── оформление ──────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  B=$'\e[1m'; R=$'\e[0m'; GRN=$'\e[32m'; YEL=$'\e[33m'; RED=$'\e[31m'; CYN=$'\e[36m'
else
  B=''; R=''; GRN=''; YEL=''; RED=''; CYN=''
fi
say()  { printf '%s\n' "$*"; }
hdr()  { printf '\n%s== %s ==%s\n' "$B$CYN" "$*" "$R"; }
ok()   { printf '%s[ok]%s %s\n' "$GRN" "$R" "$*"; }
warn() { printf '%s[!]%s  %s\n' "$YEL" "$R" "$*"; }
err()  { printf '%s[x]%s  %s\n' "$RED" "$R" "$*" >&2; }

# ─── проверки/валидаторы ─────────────────────────────────────────────────────
require_root() {
  if [[ $EUID -ne 0 ]]; then
    err "Запусти от root:  sudo $0"
    exit 1
  fi
}

confirm() {                       # confirm "Вопрос?" [y|n] -> код возврата
  local p="$1" d="${2:-y}" a hint="[Y/n]"
  [[ $d == n ]] && hint="[y/N]"
  ask "$p $hint " a
  a="${a:-$d}"
  [[ ${a,,} == y* ]]
}

valid_key() {
  [[ "$1" =~ ^(ssh-(rsa|ed25519)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]] ]] &&
    printf '%s\n' "$1" | ssh-keygen -l -f - >/dev/null 2>&1
}

valid_port()     { [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 )); }
valid_username() { [[ "$1" != root && "$1" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; }

die() { err "$*"; exit 1; }
skip() {
  say "Пропуск."
  if [[ ${SERVER_INIT_STEP:-} == 1 ]]; then echo skip >&3; fi
  exit 0
}

ask() {
  read -rp "$1" "$2" || die "Ввод прерван. Действие отменено."
}

secret() {
  IFS= read -rsp "$1" "$2" || die "Ввод прерван."
  echo
}

require_ubuntu() {
  # shellcheck source=/dev/null
  . /etc/os-release
  [[ ${ID:-} == ubuntu && ${VERSION_ID:-} =~ ^(22|24|26)\.04$ ]] ||
    die "Поддерживаются Ubuntu 22.04, 24.04 и 26.04 LTS."
}

preflight() {
  require_root
  require_ubuntu
  # Конкурирующие модули не должны менять один и тот же конфиг.
  exec 9>/run/server-init.lock
  flock -n 9 || die "Другой модуль уже работает."
}

ensure_user() {
  if [[ -z ${NEWUSER:-} ]]; then ask "Имя пользователя: " NEWUSER; fi
  valid_username "$NEWUSER" || die "Укажи обычного пользователя (до 32 символов, без root)."
  export NEWUSER
}

existing_user() {
  ensure_user
  local uid
  uid=$(id -u "$NEWUSER") || die "Нет пользователя $NEWUSER."
  (( uid >= 1000 && uid != 65534 )) || die "Системная учётная запись запрещена."
  HOME_DIR=$(getent passwd "$NEWUSER" | cut -d: -f6)
  [[ "$HOME_DIR" == /* && -d "$HOME_DIR" ]] || die "Нет домашнего каталога."
}

as_user() { runuser -u "$NEWUSER" -- env HOME="$HOME_DIR" "$@"; }

ensure_access() {
  if [[ -z ${ACCESS:-} ]]; then
    say "SSH для $NEWUSER: 1) пароль  2) ключ  3) ключ И пароль"
    ask "Выбор [1-3]: " ACCESS
  fi
  [[ "$ACCESS" =~ ^[123]$ ]] || die "Неизвестный режим входа."
  export ACCESS
}

listening() { ss -H -ltn "sport = :$1" | grep -q .; }
