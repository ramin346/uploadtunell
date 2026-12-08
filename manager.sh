#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 ]] || { echo "Run as root"; exit 1; }
cd "$(dirname "$(readlink -f "$0")")"
repo="$PWD"
valid_port(){ [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
diagnostics(){
 read -rp 'Peer IPv4: ' ip
 [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
 read -rp 'Peer TCP port [22]: ' p; p=${p:-22}
 valid_port "$p" || return 1
 echo '=== ICMP latency / loss / jitter (mdev) ==='
 ping -c 10 -W 2 "$ip" || true
 echo '=== TCP reachability ==='
 for i in 1 2 3; do
  if timeout 5 bash -c 'exec 3<>/dev/tcp/$1/$2' _ "$ip" "$p"; then echo "TCP $i OK"; else echo "TCP $i FAILED"; fi
 done
 echo '=== Local resources ==='; uptime; free -h
 echo '=== Reverse ping and peer resources (SSH) ==='
 read -rp 'Local public IPv4: ' localip
 [[ "$localip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
 ssh -o ConnectTimeout=8 "root@$ip" "ping -c 10 -W 2 $localip; uptime; free -h" || true
 echo 'ICMP failure alone does not establish TCP failure. Throughput is not measured by this test.'
}
backhaul_config(){
 read -rp 'Role (server on Iran / client abroad): ' role
 [[ "$role" == server || "$role" == client ]] || return 1
 read -rp 'Transport (tcp/tcpmux/ws/wsmux): ' transport
 case "$transport" in tcp|tcpmux|ws|wsmux) ;; *) return 1;; esac
 read -rp 'Control port: ' cp; valid_port "$cp" || return 1; cp=$((10#$cp))
 read -rp 'Iran IPv4: ' ip
 [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
 read -rsp 'Shared token (64 hex characters; generate with openssl rand -hex 32): ' token; echo
 [[ "$token" =~ ^[a-fA-F0-9]{64}$ ]] || return 1
 dir="/etc/uploadtunell/backhaul-$cp-$role"
 unit="uploadtunell-backhaul-$cp-$role"
 [[ ! -e "$dir" && ! -e "/etc/systemd/system/$unit.service" ]] || { echo 'Already exists'; return 1; }
 read -rp 'Path to trusted installed Backhaul executable: ' binary
 [[ "$binary" =~ ^/[a-zA-Z0-9_./-]+$ && -x "$binary" ]] || return 1
 if [[ "$role" == server ]]; then
  read -rp 'Public listening port: ' lp; read -rp 'Foreign Xray port: ' rp
  valid_port "$lp" && valid_port "$rp" || return 1
  lp=$((10#$lp)); rp=$((10#$rp))
  [[ "$lp" != "$cp" ]] || return 1
  for p in "$lp" "$cp"; do
   if ss -H -lnt "sport = :$p" | grep -q .; then echo "Port $p busy"; return 1; fi
  done
 fi
 umask 077; mkdir -p "$dir"
 {
 echo "[$role]"
 if [[ "$role" == server ]]; then
  echo "bind_addr = \"0.0.0.0:$cp\""
  echo "ports = [\"$lp=127.0.0.1:$rp\"]"
  echo 'heartbeat = 40'
 else
  echo "remote_addr = \"$ip:$cp\""
  echo 'connection_pool = 8'; echo 'retry_interval = 3'
 fi
 echo "transport = \"$transport\""; echo "token = \"$token\""
 echo 'nodelay = true'; echo 'keepalive_period = 75'; echo 'web_port = 0'; echo 'sniffer = false'; echo 'skip_optz = true'; echo 'log_level = "info"'
 } > "$dir/config.toml"
 cat > "/etc/systemd/system/$unit.service" <<EOF
[Unit]
Description=UploadTunell Backhaul $role
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=$binary -c $dir/config.toml
Restart=always
RestartSec=5
LimitNOFILE=65536
[Install]
WantedBy=multi-user.target
EOF
 systemctl daemon-reload
 systemctl enable --now "$unit"
 systemctl status "$unit" --no-pager || true
 echo 'TCP/WS transports do not provide independent TLS encryption. Preserve Xray TLS/REALITY.'
}
while true; do
 printf '\n\033[1;36m========== UPLOADTUNELL PRO ==========\033[0m\n1) SSH tunnel\n2) Status (all tunnels)\n3) Restart SSH\n4) Remove SSH\n5) Update script\n6) Network diagnostics\n7) Configure Backhaul\n8) Backhaul logs\n0) Exit\n'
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
 2) systemctl list-units --all 'uploadtunell-*' --no-pager ;;
 6) diagnostics || echo 'Diagnostics incomplete' ;;
 7) backhaul_config || echo 'Configuration incomplete' ;;
 8) journalctl -u 'uploadtunell-backhaul-*' -n 80 --no-pager ;;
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
