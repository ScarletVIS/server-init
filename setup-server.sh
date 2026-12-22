#!/usr/bin/env bash
#
# setup-server.sh — оркестратор первоначальной настройки свежего Ubuntu.
# Сам ничего не делает руками: собирает общие параметры (пользователь, тип
# доступа) один раз и по очереди запускает модули из ./modules. Каждый модуль
# самодостаточен и может запускаться отдельно:
#
#   sudo ./setup-server.sh            # всё по шагам, с вопросом перед каждым
#   sudo ./modules/02-ssh.sh          # только харденинг SSH
#   sudo ./modules/05-packages.sh make git htop
#
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/lib/common.sh"
require_root
require_ubuntu
hdr "Ubuntu $VERSION_ID · общие параметры"
ensure_user
ensure_access

# В дочерние процессы уходят только параметры, код из файла не загружается.
result=$(mktemp)
trap 'rm -f "$result"' EXIT
done_steps=0
skipped=0
run_step() {
  local mod="$1" desc="$2" rc
  if ! confirm "Шаг: $desc — выполнить?" y; then
    skipped=$((skipped+1))
    return 0
  fi
  if SERVER_INIT_STEP=1 bash "$HERE/modules/$mod" 3>"$result"; then
    if [[ $(<"$result") == skip ]]; then
      skipped=$((skipped+1))
      return 0
    fi
    if [[ $mod == 02-ssh.sh ]]; then
      SSH_PORT=$(<"$result")
      valid_port "$SSH_PORT" || die "Не подтверждён порт SSH."
      export SSH_PORT
    fi
    done_steps=$((done_steps+1))
  else
    rc=$?
    die "Сбой на шаге «$desc» (код $rc). Выполнено: $done_steps, пропущено: $skipped. Дальнейшие шаги остановлены."
  fi
}

run_step 01-user.sh     "пользователь"
run_step 02-ssh.sh      "настройка SSH"
run_step 03-fail2ban.sh "Fail2ban"
run_step 04-docker.sh   "Docker"
run_step 05-packages.sh "пакеты"
run_step 06-project.sh  "проект из Git"
run_step 07-ssl.sh      "сайты Nginx и сертификаты Let's Encrypt"
run_step 08-proxy.sh    "клиент Xray"

ok "Выполнено: $done_steps, пропущено: $skipped."
