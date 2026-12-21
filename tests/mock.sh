#!/usr/bin/env bash
set -eu
name=${0##*/}
echo "$name $*" >> "$BOX/calls"
case $name in
  id)
    [[ ${MISSING:-} != yes ]] || exit 1
    case $1 in
      -u) echo 1001 ;;
      -nG) echo 'demo sudo' ;;
    esac ;;
  getent) echo "demo:x:1001:1001::$BOX/home:/bin/bash" ;;
  runuser) shift 3; exec "$@" ;;
  passwd) echo "demo P" ;;
  adduser) exit 1 ;;
  sshd)
    case "$1" in
      -t) [[ ${INVALID:-} != yes || ! -e "$BOX/etc/ssh/sshd_config.d/00-server-init.conf" ]] ;;
      -T)
        config="$BOX/etc/ssh/sshd_config.d/00-server-init.conf"
        if [[ -e $config ]]; then
          awk '/^(Port|PermitRootLogin|    AuthenticationMethods) / {print tolower($1),$2}' "$config"
        else
          echo "port 22"
        fi ;;
    esac ;;
  ss)
    if [[ $* == *:22 || $* == *:1080* ]]; then echo LISTEN; fi ;;
  apt-cache) echo "Candidate: ${F2B_VERSION:-1.0.2-3ubuntu0.1}" ;;
  apt-get) exit "${APT_RC:-0}" ;;
  systemctl)
    if [[ $1 == restart && ${BAD_RESTART:-} == 1 && ! -f $BOX/failed ]]; then
      touch "$BOX/failed"
      exit 1
    fi
    [[ ${3:-} != ssh.socket ]] ;;
  xray)
    [[ ${!#} == *.json && ${BAD_XRAY:-} != 1 ]] ;;
  fail2ban-client)
    if [[ $1 == status ]]; then exit "${JAIL_RC:-0}"; fi
    if [[ $1 == get ]]; then
      if [[ $3 == actions ]]; then echo iptables-multiport; else echo 22; fi
    fi ;;
  git)
    if [[ -n ${GIT_ASKPASS:-} ]]; then
      test "$("$GIT_ASKPASS")" = fake-secret
      echo "$GIT_ASKPASS" > "$BOX/askpass"
    fi
    exit "${GIT_RC:-0}" ;;
  dpkg-query) echo "${PKG:-absent}" ;;
  curl) touch "${@: -1}" ;;
  sleep) : ;;
esac
