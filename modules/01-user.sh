#!/usr/bin/env bash
#
# 01-user.sh — создание/настройка пользователя: sudo, пароль, публичные ключи.
# Запуск отдельно:  sudo ./modules/01-user.sh
#
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/../lib/common.sh"
preflight

hdr "Пользователь"
ensure_user
ensure_access

new=1
if id "$NEWUSER" &>/dev/null; then
  existing_user
  new=0
  confirm "Изменить существующего пользователя $NEWUSER?" n || skip
fi

admin=0
confirm "Добавить в группу sudo?" n && admin=1
password=0
unset p1 p2
p1="" p2=""
if [[ $ACCESS != 2 ]]; then
  password=1
elif (( admin )); then
  say "Для sudo нужен локальный пароль. Вход SSH останется по ключу."
  password=1
fi
if (( password )); then
  secret "Локальный пароль: " p1
  secret "Повтор: " p2
  [[ -n "$p1" && "$p1" == "$p2" ]] || die "Пароли пусты или не совпадают."
fi

keys=()
if [[ $ACCESS != 1 ]]; then
  while :; do
    ask "Публичный SSH-ключ (пусто — закончить): " key
    [[ -n "$key" ]] || break
    valid_key "$key" || die "Некорректный публичный ключ."
    keys+=("$key")
  done
  (( ${#keys[@]} )) || die "Нужен хотя бы один ключ."
fi

if (( new )); then
  adduser --disabled-password --gecos "" "$NEWUSER"
  existing_user
fi
if (( password )); then
  printf '%s:%s\n' "$NEWUSER" "$p1" | chpasswd
  unset p1 p2
fi
if (( ${#keys[@]} )); then
  # Все операции с путями, контролируемыми владельцем, выполняются без root.
  # shellcheck disable=SC2016  # Раскрытие в дочернем Bash.
  printf '%s\n' "${keys[@]}" | as_user bash -eu -c '
    umask 077
    cd "$HOME"
    mkdir -p .ssh
    chmod 700 .ssh
    cd .ssh
    touch authorized_keys
    chmod 600 authorized_keys
    while IFS= read -r key; do
      if ! grep -qxF -- "$key" authorized_keys; then
        printf "\n%s\n" "$key" >> authorized_keys
      fi
    done'
fi
if (( admin )); then usermod -aG sudo "$NEWUSER"; fi
ok "Пользователь $NEWUSER настроен."
