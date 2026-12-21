#!/usr/bin/env bash
# Эта копия работает и из таймера systemd, без исходного каталога проекта.
set -euo pipefail
cd "$(dirname "$0")"
exec 8>lock
flock 8
target=/etc/ssh/sshd_config.d/00-server-init.conf
[[ -f pending ]] || exit 1

apply() {
  sshd -t
  if [[ -f socket ]]; then
    systemctl daemon-reload
    systemctl restart ssh.socket ssh.service
  else
    systemctl reload ssh.service
  fi
}
case "$1" in
  commit) mv pending committed ;;
  rollback)
    if [[ -f original ]]; then
      cp -p original "$target.tmp.$$"
      mv -fT "$target.tmp.$$" "$target"
    else
      rm -f "$target"
    fi
    apply
    mv pending restored
    ;;
  stage|final)
    install -m 0644 "$1" "$target.tmp.$$"
    mv -fT "$target.tmp.$$" "$target"
    sshd -t
    sshd -T -C "user=$2,host=localhost,addr=127.0.0.1" > effective
    grep -qx "port $3" effective
    if [[ $1 == final ]]; then
      [[ $(grep -c '^port ' effective) == 1 ]]
      grep -qx "authenticationmethods $4" effective
      if [[ $5 == yes ]]; then grep -qx 'permitrootlogin no' effective; fi
    fi
    apply
    ;;
  *) exit 2 ;;
esac
