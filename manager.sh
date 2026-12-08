#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 ]] || { echo "Run as root"; exit 1; }
cd "$(dirname "$(readlink -f "$0")")"
repo="$PWD"
valid_port(){ [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
while true; do
 printf '\nUploadTunell | TCP manager\n1) Add tunnel\n2) Status\n3) Restart\n4) Remove\n5) Update\n0) Exit\n'
 read -rp 'Option: ' choice
 case "$choice" in
 1)
  read -rp 'Foreign server IPv4: ' ip
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo 'Invalid IP'; continue; }
  read -rp 'Local listening port: ' lp
  read -rp 'Remote Xray port: ' rp
  valid_port "$lp" && valid_port "$rp" || { echo 'Invalid port'; continue; }
  lp=$((10#$lp)); rp=$((10#$rp))
  unit="uploadtunell-tcp-$lp"
  [[ ! -e /etc/systemd/system/$unit.service ]] || { echo 'Tunnel already exists'; continue; }
  if ss -H -lnt "sport = :$lp" | grep -q .; then echo 'Port busy'; continue; fi
  command -v ssh >/dev/null && command -v ssh-keygen >/dev/null && command -v ssh-copy-id >/dev/null || { echo 'Install openssh-client first'; continue; }
  install -d -m 700 /etc/uploadtunell/tcp
  key="/etc/uploadtunell/tcp/$unit"
  [[ -f "$key" ]] || ssh-keygen -q -t ed25519 -N '' -f "$key"
  echo 'Verify the remote SSH fingerprint before accepting. Enter remote root password when prompted.'
  ssh-copy-id -i "$key.pub" "root@$ip" || continue
  ssh -i "$key" -o BatchMode=yes -o StrictHostKeyChecking=yes "root@$ip" "true" || continue
  cat > "/etc/systemd/system/$unit.service" <<EOF
[Unit]
Description=UploadTunell TCP forward $lp
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=/usr/bin/ssh -NT -g -L 0.0.0.0:$lp:127.0.0.1:$rp -i $key -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o ExitOnForwardFailure=yes -o ServerAliveInterval=20 -o ServerAliveCountMax=3 root@$ip
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now "$unit"
  echo "Check status: systemctl status $unit"
  ;;
 2) systemctl list-units --all 'uploadtunell-tcp-*' --no-pager ;;
 3|4)
  read -rp 'Local tunnel port: ' lp
  valid_port "$lp" || continue
  lp=$((10#$lp)); unit="uploadtunell-tcp-$lp"
  [[ -f /etc/systemd/system/$unit.service ]] || { echo 'Not found'; continue; }
  if [[ "$choice" == 3 ]]; then systemctl restart "$unit"; else
   read -rp 'Remove this tunnel? [y/N] ' confirm
   [[ "$confirm" == y ]] || continue
   systemctl disable --now "$unit"
   rm "/etc/systemd/system/$unit.service"
   systemctl daemon-reload
   echo 'Local service removed. Revoke its SSH public key on the remote server if no longer needed.'
  fi ;;
 5) git -C "$repo" pull --ff-only origin main && exec bash "$repo/manager.sh" ;;
 0) exit ;;
 *) echo 'Invalid option' ;;
 esac
done
