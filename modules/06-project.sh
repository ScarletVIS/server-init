#!/usr/bin/env bash
#
# 06-project.sh — развернуть проект из git в ~/<папка> нового пользователя.
# Доступ: публичный / SSH deploy-ключ (генерируется) / токен по HTTPS.
# Токен передаётся через GIT_ASKPASS — он не попадает ни в argv, ни в env.
# Запуск отдельно:  sudo ./modules/06-project.sh
#
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/../lib/common.sh"
preflight

hdr "Проект из git"
confirm "Клонировать репозиторий?" n || skip
existing_user
url="" auth=""
ask "URL (git@host:org/repo.git или https://host/org/repo.git): " url
if [[ $url =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?/[a-zA-Z0-9._/-]+$ ]]; then
  transport=https
elif [[ $url =~ ^git@[a-zA-Z0-9.-]+:[a-zA-Z0-9._/-]+$ ]]; then
  transport=ssh
else
  die "Нужен HTTPS без учётных данных или SSH в формате git@host:org/repo.git."
fi
base=${url##*/}
base=${base%.git}
ask "Папка в ~/ [$base]: " folder
folder=${folder:-$base}
[[ $folder =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] || die "Недопустимое имя папки."
dest="$HOME_DIR/$folder"
if [[ -e $dest || -L $dest ]]; then say "Путь уже существует: $dest"; skip; fi
ask "Доступ: 1) публичный  2) SSH deploy key  3) HTTPS-токен: " auth
case "$auth:$transport" in
  1:*|2:ssh|3:https) ;;
  *) die "Способ доступа не соответствует протоколу." ;;
esac
if ! command -v git >/dev/null; then
  apt-get update -y -o APT::Update::Error-Mode=any
  apt-get install -y --no-remove git
fi

case "$auth" in
  1) as_user env GIT_TERMINAL_PROMPT=0 git clone -- "$url" "$dest" ;;
  2)
    key="$HOME_DIR/.ssh/id_$folder"
    as_user mkdir -p "$HOME_DIR/.ssh"
    as_user chmod 700 "$HOME_DIR/.ssh"
    if ! as_user test -f "$key"; then
      as_user ssh-keygen -q -t ed25519 -N "" -f "$key" -C "$NEWUSER-$folder"
    fi
    say "Добавь публичный deploy key с правом чтения:"
    as_user cat "$key.pub"
    confirm "Ключ добавлен? Сверь отпечаток сервера при первом подключении." n || skip
    ssh_cmd="ssh -i ~/.ssh/id_$folder -o IdentitiesOnly=yes -o StrictHostKeyChecking=ask"
    as_user git clone -c "core.sshCommand=$ssh_cmd" -- "$url" "$dest"
    ;;
  3)
    unset token
    secret "Токен только для чтения: " token
    [[ -n $token ]] || die "Пустой токен."
    # Владелец репозитория получает секрет по stdin. Его Git не сохраняет
    # токен в credential helper, адресе origin или аргументах процесса.
    # shellcheck disable=SC2016  # Раскрытие в дочернем Bash.
    printf '%s\n' "$token" | as_user bash -eu -c '
      umask 077
      tmp=$(mktemp -d /tmp/server-init-git.XXXXXXXX)
      trap '\''rm -f "$tmp/token" "$tmp/ask"; rmdir "$tmp"'\'' EXIT
      cat > "$tmp/token"
      printf "%s\n" "#!/bin/sh" "cat \"$tmp/token\"" > "$tmp/ask"
      chmod 700 "$tmp/ask"
      GIT_ASKPASS="$tmp/ask" GIT_TERMINAL_PROMPT=0 git \
        -c credential.helper= -c credential.username=x-access-token \
        -c http.followRedirects=false clone -- "$1" "$2"
    ' bash "$url" "$dest"
    unset token
    ;;
esac
ok "Проект склонирован в $dest."
