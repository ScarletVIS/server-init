#!/usr/bin/env bash
# SHA-256 из метаданных релиза XTLS/Xray-core v26.11.9.
set -euo pipefail
version=v26.11.9
case $(dpkg --print-architecture) in
  amd64) arch=64; digest=b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82 ;;
  arm64) arch=arm64-v8a; digest=64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be ;;
  *) echo "Нужна архитектура amd64 или arm64." >&2; exit 1 ;;
esac
dir=/usr/local/lib/server-init-xray
unit=/etc/systemd/system/xray.service
if [[ -e $unit ]] && grep -qx '# server-init' "$unit"; then
  [[ -x $dir/$version/xray ]] && exit 0
  echo "Проверь установленную версию $dir и unit $unit." >&2
  exit 1
fi
if [[ -e $unit ]] || systemctl cat xray.service >/dev/null 2>&1 || command -v xray >/dev/null; then
  echo "Обнаружена сторонняя установка Xray. Сначала выполни миграцию по README." >&2
  exit 1
fi
export DEBIAN_FRONTEND=noninteractive
apt-get update -y -o APT::Update::Error-Mode=any
apt-get install -y --no-remove ca-certificates curl unzip python3
tmp=$(mktemp -d)
trap 'rm -f "$tmp/release.zip" "$tmp/xray" "$tmp/geoip.dat" "$tmp/geosite.dat"; rmdir "$tmp"' EXIT
cd "$tmp"
curl -fsSL --proto '=https' --max-time 180 \
  "https://github.com/XTLS/Xray-core/releases/download/$version/Xray-linux-$arch.zip" -o release.zip
printf '%s  release.zip\n' "$digest" | sha256sum -c -
unzip -q release.zip xray geoip.dat geosite.dat
install -d -m 755 "$dir/$version"
install -m 755 xray "$dir/$version/"
install -m 644 geoip.dat geosite.dat "$dir/$version/"
if ! id server-init-xray &>/dev/null; then
  useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin server-init-xray
fi
cat > "$unit" <<UNIT
# server-init
[Unit]
Description=Xray client (server-init)
After=network.target
[Service]
User=server-init-xray
Group=server-init-xray
ExecStart=$dir/$version/xray run -config /usr/local/etc/xray/config.json
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
Restart=on-failure
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
