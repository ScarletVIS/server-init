#!/usr/bin/env bash
# Транзакция одного конфигурационного файла. Временный файл рядом с целью
# позволяет заменить его одним rename. Резервные копии доступны только root.
service_prepare() {
  service_name=$1
  target=$2
  [[ ! -L $target ]] || die "Символическая ссылка: $target"
  backup=$(mktemp -d "/var/backups/server-init-$1.XXXXXXXX")
  active=no
  enabled=no
  systemctl is-active --quiet "$service_name" && active=yes
  systemctl is-enabled --quiet "$service_name" && enabled=yes
  if [[ -f $target ]]; then cp -p "$target" "$backup/original"; fi
  say "Каталог восстановления: $backup"
  candidate=$(mktemp "$target.XXXXXXXX${3:-}")
  changed=no
  trap service_cleanup EXIT
  trap 'exit 1' HUP INT TERM
}

service_cleanup() {
  rm -f "$candidate"
  if [[ $changed == yes ]]; then
    err "Откат $service_name. Копия в $backup."
    if [[ -f $backup/original ]]; then
      if ! cp -p "$backup/original" "$candidate" || ! mv -fT "$candidate" "$target"; then
        die "Ошибка восстановления $target"
      fi
    else
      rm -f "$target"
    fi
    if [[ $active == yes ]]; then systemctl restart "$service_name"; else systemctl stop "$service_name"; fi
    if [[ $enabled == no ]]; then systemctl disable "$service_name"; fi
  fi
}

service_replace() {
  changed=yes
  mv -fT "$candidate" "$target"
}

service_start() {
  systemctl enable "$service_name"
  systemctl restart "$service_name"
  systemctl is-active --quiet "$service_name"
}
