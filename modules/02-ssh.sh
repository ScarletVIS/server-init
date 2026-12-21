#!/usr/bin/env bash
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/../lib/common.sh"
preflight
existing_user
ensure_access

case "$ACCESS" in
  1) methods=password ;;
  2) methods=publickey ;;
  3) methods=publickey,password ;;
esac
if [[ $ACCESS != 1 ]]; then
  as_user ssh-keygen -l -f "$HOME_DIR/.ssh/authorized_keys" >/dev/null ||
    die "Нет читаемого authorized_keys с действительным ключом."
fi
if [[ $ACCESS != 2 ]]; then
  [[ $(passwd -S "$NEWUSER" | awk '{print $2}') == P ]] || die "Нет активного пароля."
fi
command -v ss >/dev/null || die "Нужен iproute2."
if compgen -G '/run/server-init-ssh.*/pending' >/dev/null; then
  die "Незавершённый сеанс SSH. Дождись отката или проверь каталог /run/server-init-ssh.*."
fi
sshd -t
config=/etc/ssh/sshd_config.d/00-server-init.conf
[[ ! -L "$config" ]] || die "Конфиг — символическая ссылка."
if [[ -f "$config" ]]; then
  grep -qx '# server-init' "$config" || die "Чужой файл $config."
fi
if compgen -G '/etc/ssh/sshd_config.d/00-hardening-*.conf' >/dev/null; then
  die "Обнаружены старые файлы 00-hardening-*.conf. См. миграцию в README."
fi
current=$(sshd -T | awk '$1=="port"{print $2}')
if ! valid_port "$current" || ! listening "$current"; then
  die "Нужен один действующий порт SSH."
fi
if [[ -z ${SSH_PORT:-} ]]; then
  ask "Порт SSH [$current, r — случайный]: " SSH_PORT
  SSH_PORT=${SSH_PORT:-$current}
  if [[ $SSH_PORT == r ]]; then SSH_PORT=$(shuf -i 20000-60000 -n1); fi
fi
valid_port "$SSH_PORT" || die "Некорректный порт."
if [[ $SSH_PORT != "$current" ]] && listening "$SSH_PORT"; then die "Порт занят."; fi

disable=no
if confirm "Запретить root по SSH для всего сервера?" n; then
  disable=yes
  id -nG "$NEWUSER" | tr ' ' '\n' | grep -qx sudo || die "Пользователь не состоит в sudo."
  [[ $(passwd -S "$NEWUSER" | awk '{print $2}') == P ]] || die "Настрой локальный пароль sudo."
fi
say "Проверь доступ к консоли восстановления и открой TCP $SSH_PORT в сетевых фильтрах."
say "Правило $methods будет действовать для $NEWUSER. Предыдущий управляемый файл заменится."
confirm "Начать проверку с автоматическим откатом через 10 минут?" n || skip

install -d -m 0755 /etc/ssh/sshd_config.d
work=$(mktemp -d /run/server-init-ssh.XXXXXXXX)
unit=server-init-ssh-${work##*.}
tx="$work/transaction"
install -m 0700 "$HERE/../lib/ssh-transaction.sh" "$tx"
if systemctl is-active --quiet ssh.socket; then touch "$work/socket"; fi
if [[ -f "$config" ]]; then cp -p "$config" "$work/original"; fi

# Сначала добавить порт к прежней политике, сохранив старые правила и вход.
if [[ $SSH_PORT != "$current" ]]; then
  {
    echo "Port $SSH_PORT"
    if [[ -f "$config" ]]; then cat "$config"; else echo "Port $current"; fi
  } > "$work/stage"
fi
{
  echo '# server-init'
  echo "Port $SSH_PORT"
  if [[ $disable == yes ]]; then
    echo 'PermitRootLogin no'
  elif [[ -f "$config" ]] && grep -qx 'PermitRootLogin no' "$config"; then
    echo 'PermitRootLogin no'
  fi
  # Сохраняем управляемые блоки остальных пользователей при повторном запуске.
  if [[ -f "$config" ]]; then
    awk -v user="$NEWUSER" '$1=="Match" {keep=($2=="User" && $3!=user)} keep' "$config"
  fi
  echo "Match User $NEWUSER"
  echo "    AuthenticationMethods $methods"
  echo "    PubkeyAuthentication yes"
  if [[ $ACCESS == 2 ]]; then echo '    PasswordAuthentication no'; else echo '    PasswordAuthentication yes'; fi
  echo '    KbdInteractiveAuthentication no'
} > "$work/final"

rollback() {
  if [[ -f $work/pending ]]; then
    err "Возвращаю предыдущие настройки SSH."
    if ! "$tx" rollback; then err "Проверь консоль и $work. Таймер оставлен активным."; return; fi
  fi
  systemctl stop "$unit.timer" || warn "Проверь таймер $unit.timer."
}
systemd-run --unit="$unit" --on-active=10min --timer-property=AccuracySec=1s "$tx" rollback
touch "$work/pending"
trap rollback EXIT
trap 'exit 1' HUP INT TERM
say "Для немедленного отката из консоли: sudo $tx rollback"
verify() {
  local answer
  for _ in {1..10}; do
    if listening "$SSH_PORT"; then break; fi
    sleep 1
  done
  listening "$SSH_PORT" || die "Новый порт не слушается."
  say "Не закрывай эту сессию. Из второго терминала: ssh -o ControlPath=none -p $SSH_PORT $NEWUSER@<сервер>"
  if [[ $disable == yes ]]; then say "В новой сессии обязательно проверь sudo -k && sudo id -u (ожидается 0)."; fi
  ask "После успешной проверки введи $NEWUSER@$SSH_PORT (иначе Enter для отката): " answer
  [[ $answer == "$NEWUSER@$SSH_PORT" && -f $work/pending ]] || die "Вход не подтверждён."
}

if [[ -f $work/stage ]]; then
  "$tx" stage "$NEWUSER" "$SSH_PORT"
  listening "$current" || die "Прежний порт недоступен."
fi
verify
"$tx" final "$NEWUSER" "$SSH_PORT" "$methods" "$disable"
say "Применена новая политика. Проверь вход повторно."
verify
if [[ $SSH_PORT != "$current" ]] && listening "$current"; then die "Старый порт не закрылся."; fi
"$tx" commit
if [[ ${SERVER_INIT_STEP:-} == 1 ]]; then printf '%s\n' "$SSH_PORT" >&3; fi
ok "SSH подтверждён на $SSH_PORT. Резервная копия до перезагрузки: $work"
