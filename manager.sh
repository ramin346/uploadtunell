#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 ]] || { echo "Run as root"; exit 1; }
cd "$(dirname "$(readlink -f "$0")")"
repo="$PWD"
valid_port(){ [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
install_backhaul(){
 local arch tmp asset url
 case "$(uname -m)" in x86_64) arch=amd64;; aarch64|arm64) arch=arm64;; *) echo 'Unsupported architecture'; return 1;; esac
 for cmd in curl python3 tar; do command -v "$cmd" >/dev/null || { echo "Missing $cmd; install dependencies via option 17"; return 1; }; done
 tmp=$(mktemp -d) || return 1
 asset="backhaul_linux_$arch.tar.gz"
 url=$(curl -fsSL --max-time 30 https://api.github.com/repos/Musixal/Backhaul/releases/latest | python3 -c 'import json,sys; d=json.load(sys.stdin); print(next(a["browser_download_url"] for a in d["assets"] if a["name"]==sys.argv[1]))' "$asset") || { rm -rf "$tmp"; return 1; }
 [[ "$url" == https://github.com/Musixal/Backhaul/releases/download/* || "$url" == https://github.com/musixal/backhaul/releases/download/* ]] || { rm -rf "$tmp"; return 1; }
 echo "Official release: $url"
 curl -fL --max-time 180 "$url" -o "$tmp/archive.tar.gz" && tar -xOzf "$tmp/archive.tar.gz" backhaul > "$tmp/backhaul" || { rm -rf "$tmp"; echo 'Download/extraction failed'; return 1; }
 chmod 755 "$tmp/backhaul"
 install -d /usr/local/lib/uploadtunell
 install -m 755 "$tmp/backhaul" /usr/local/lib/uploadtunell/backhaul.new && mv /usr/local/lib/uploadtunell/backhaul.new /usr/local/lib/uploadtunell/backhaul || { rm -rf "$tmp"; return 1; }
 rm -rf "$tmp"
 echo 'Backhaul installed. Existing services are not restarted automatically.'
}
manage_service(){
 local action="$1" unit n i cp role dir yes
 local -a units=()
 local f
 shopt -s nullglob
 for f in /etc/systemd/system/uploadtunell-backhaul-*.service; do
  unit=${f##*/}
  [[ "$unit" =~ ^uploadtunell-backhaul-[0-9]+-(server|client)\.service$ ]] && units+=("$unit")
 done
 shopt -u nullglob
 (("${#units[@]}" > 0)) || { echo 'No Backhaul tunnels found'; return 0; }
 for i in "${!units[@]}"; do
  unit=${units[$i]}
  echo "$((i+1))) $unit [$(systemctl is-active "$unit" || true)]"
  dir="/etc/uploadtunell/${unit#uploadtunell-}"; dir=${dir%.service}
  grep -E '^(ports|remote_addr|transport) =' "$dir/config.toml" 2>/dev/null || true
 done
 read -rp 'Select tunnel number (0 to cancel): ' n
 [[ "$n" =~ ^[0-9]{1,5}$ ]] || return 1
 n=$((10#$n)); ((n>0 && n<=${#units[@]})) || return 0
 unit=${units[n-1]}
 dir="/etc/uploadtunell/${unit#uploadtunell-}"; dir=${dir%.service}
 case "$action" in
 add)
  [[ "$unit" == *-server.service ]] || { echo 'Add ports on Iran server only'; return 1; }
  local raw p backup
  read -rp 'New config ports (comma separated): ' raw
  raw=${raw// /}
  [[ "$raw" =~ ^[0-9]+(,[0-9]+)*$ ]] || return 1
  local -a newports
  IFS=, read -ra newports <<< "$raw"
  cp=${unit#uploadtunell-backhaul-}; cp=${cp%-server.service}
  for p in "${newports[@]}"; do
   valid_port "$p" || return 1
   p=$((10#$p))
   [[ "$p" != "$cp" ]] || { echo 'Control port conflict'; return 1; }
   if ss -H -lnt "sport = :$p" | grep -q .; then echo "Port $p busy"; return 1; fi
  done
  read -rp 'Apply and restart tunnel (brief interruption)? [y/N]: ' yes
  [[ "$yes" == y ]] || return 0
  backup=$(mktemp "$dir/config.backup.XXXXXX") || return 1
  cp -p "$dir/config.toml" "$backup" || return 1
  if ! python3 - "$dir/config.toml" "$raw" <<'PY'
import sys,re,json,os,tempfile
path,raw=sys.argv[1:]
with open(path) as f: data=f.read()
m=re.search(r'^ports[ \t]*=[ \t]*(\[[^\n]*\])[ \t]*$',data,re.M)
if not m: sys.exit("Unsupported ports format")
ports=json.loads(m.group(1))
used={int(x.split("=")[0]) for x in ports}
for p in dict.fromkeys(map(int,raw.split(","))):
    if p in used: sys.exit("Port already configured: "+str(p))
    ports.append(f"{p}=127.0.0.1:{p}")
fd,tmp=tempfile.mkstemp(dir=os.path.dirname(path))
with os.fdopen(fd,"w") as f: f.write(data[:m.start()]+"ports = "+json.dumps(ports)+data[m.end():])
os.replace(tmp,path)
PY
  then rm -f "$backup"; return 1; fi
  if systemctl restart "$unit" && sleep 3 && systemctl is-active --quiet "$unit"; then
   echo "Ports added. Backup: $backup"
  else
   cp -p "$backup" "$dir/config.toml"; systemctl restart "$unit" || true
   echo 'Restart failed; previous config restored'; return 1
  fi;;
 logs) journalctl -u "$unit" -n 50 -f;;
 restart|stop|start) systemctl "$action" "$unit";;
 remove)
  read -rp "Delete $unit and its local config? [y/N]: " yes
  [[ "$yes" == y ]] || return 0
  systemctl disable --now "$unit" && rm -- "/etc/systemd/system/$unit" && rm -f -- "$dir/config.toml" && { rmdir "$dir" 2>/dev/null || true; } && systemctl daemon-reload || return 1
  echo 'Local tunnel deleted. Repeat on the other server if needed.';;
 esac
}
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
 if [[ "$role" == client ]]; then
  read -rp 'Iran IPv4: ' ip
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
 fi
 read -rsp 'Shared token (64 hex characters; generate with openssl rand -hex 32): ' token; echo
 [[ "$token" =~ ^[a-fA-F0-9]{64}$ ]] || return 1
 dir="/etc/uploadtunell/backhaul-$cp-$role"
 unit="uploadtunell-backhaul-$cp-$role"
 [[ ! -e "$dir" && ! -e "/etc/systemd/system/$unit.service" ]] || { echo 'Already exists'; return 1; }
 binary=/usr/local/lib/uploadtunell/backhaul
 [[ -x "$binary" ]] || install_backhaul || return 1
 if [[ "$role" == server ]]; then
  echo 'Config ports: same port on Iran and foreign Xray.'
  read -rp 'Config ports (comma separated, e.g. 15621,443,8443): ' rawports
  rawports=${rawports// /}
  [[ "$rawports" =~ ^[0-9]+(,[0-9]+)*$ ]] || { echo 'Invalid port list'; return 1; }
  IFS=, read -ra config_ports <<< "$rawports"
  declare -A seen=()
  mappings=()
  for p in "${config_ports[@]}"; do
   valid_port "$p" || { echo "Invalid port: $p"; return 1; }
   p=$((10#$p))
   [[ "$p" != "$cp" && -z "${seen[$p]:-}" ]] || { echo "Duplicate or control port: $p"; return 1; }
   seen[$p]=1
   mappings+=("\"$p=127.0.0.1:$p\"")
  done
  for p in "$cp" "${!seen[@]}"; do
   if ss -H -lnt "sport = :$p" | grep -q .; then echo "Port $p busy"; return 1; fi
  done
  portlist=$(IFS=,; echo "${mappings[*]}")
  echo "Config port mappings: $portlist"
  read -rp 'Create tunnel with these ports? [y/N]: ' confirm
  [[ "$confirm" == y ]] || return 1
 fi
 umask 077; mkdir -p "$dir"
 {
 echo "[$role]"
 if [[ "$role" == server ]]; then
  echo "bind_addr = \"0.0.0.0:$cp\""
  echo "ports = [$portlist]"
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
 printf '\n\033[1;36m========================================\n           UPLOADTUNELL PRO\n========================================\033[0m\n'
 printf '\n\033[1;32m BACKHAUL\033[0m\n  1) Create tunnel (multi-port)\n  2) Add ports to existing tunnel\n  3) Delete tunnel\n  4) Restart tunnel\n  5) Stop tunnel\n  6) Start tunnel\n  7) Recent logs\n  8) Live logs\n  9) Install / update binary\n 10) Generate token\n'
 printf '\n\033[1;34m SSH\033[0m\n 11) Create SSH tunnel\n 12) Restart SSH tunnel\n 13) Delete SSH tunnel\n'
 printf '\n\033[1;33m TOOLS\033[0m\n 14) All tunnel status\n 15) Network diagnostics\n 16) Listening ports\n 17) Install dependencies\n 18) Smart tunnel benchmark\n 19) Update script\n  0) Exit\n\n'
 read -rp 'Option: ' choice
 case "$choice" in
 11)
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
 14) systemctl list-units --all 'uploadtunell-*' --no-pager ;;
 15) diagnostics || echo 'Diagnostics incomplete' ;;
 1) backhaul_config || echo 'Configuration incomplete' ;;
 7) journalctl -u 'uploadtunell-backhaul-*' -n 80 --no-pager ;;
 17) apt-get update && apt-get install -y curl python3 tar openssl iputils-ping iproute2 openssh-client || echo 'Dependency installation failed' ;;
 9) install_backhaul || echo 'Installation failed' ;;
 10) openssl rand -hex 32 ;;
 4) manage_service restart || true ;;
 5) manage_service stop || true ;;
 6) manage_service start || true ;;
 3) manage_service remove || true ;;
 8) manage_service logs || true ;;
 16) ss -lntup ;;
 12|13)
  read -rp 'Local tunnel port: ' lp
  valid_port "$lp" || continue
  lp=$((10#$lp)); unit="uploadtunell-tcp-$lp"
  [[ -f /etc/systemd/system/$unit.service ]] || { echo 'Not found'; continue; }
  if [[ "$choice" == 12 ]]; then systemctl restart "$unit"; else
   read -rp 'Remove this tunnel? [y/N] ' confirm
   [[ "$confirm" == y ]] || continue
   systemctl disable --now "$unit"
   rm "/etc/systemd/system/$unit.service"
   systemctl daemon-reload
   echo 'Local service removed. Revoke its SSH public key on the remote server if no longer needed.'
  fi ;;
 2) manage_service add || echo "Port update failed" ;;
 18) bash "$repo/benchmark.sh" || echo "Benchmark incomplete" ;;
 19) git -C "$repo" pull --ff-only origin main && exec bash "$repo/manager.sh" ;;
 2) manage_service add || echo "Port update failed" ;;
 0) exit ;;
 *) echo 'Invalid option' ;;
 esac
done
,data,re.M)
if not m: sys.exit("Unsupported ports format")
ports=json.loads(m.group(1))
used={int(x.split("=")[0]) for x in ports}
for p in dict.fromkeys(map(int,raw.split(","))):
    if p in used: sys.exit("Port already configured: "+str(p))
    ports.append(f"{p}=127.0.0.1:{p}")
fd,tmp=tempfile.mkstemp(dir=os.path.dirname(path))
with os.fdopen(fd,"w") as f: f.write(data[:m.start()]+"ports = "+json.dumps(ports)+data[m.end():])
os.replace(tmp,path)
PY
  if [[ $? != 0 ]]; then rm -f "$backup"; return 1; fi
  if systemctl restart "$unit" && sleep 2 && systemctl is-active --quiet "$unit"; then
   echo "Ports added. Backup: $backup"
  else
   cp -p "$backup" "$dir/config.toml"; systemctl restart "$unit" || true
   echo 'Restart failed; previous config restored'; return 1
  fi;;
 logs) journalctl -u "$unit" -n 50 -f;;
 restart|stop|start) systemctl "$action" "$unit";;
 remove)
  read -rp "Delete $unit and its local config? [y/N]: " yes
  [[ "$yes" == y ]] || return 0
  systemctl disable --now "$unit" && rm -- "/etc/systemd/system/$unit" && rm -f -- "$dir/config.toml" && { rmdir "$dir" 2>/dev/null || true; } && systemctl daemon-reload || return 1
  echo 'Local tunnel deleted. Repeat on the other server if needed.';;
 esac
}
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
 if [[ "$role" == client ]]; then
  read -rp 'Iran IPv4: ' ip
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
 fi
 read -rsp 'Shared token (64 hex characters; generate with openssl rand -hex 32): ' token; echo
 [[ "$token" =~ ^[a-fA-F0-9]{64}$ ]] || return 1
 dir="/etc/uploadtunell/backhaul-$cp-$role"
 unit="uploadtunell-backhaul-$cp-$role"
 [[ ! -e "$dir" && ! -e "/etc/systemd/system/$unit.service" ]] || { echo 'Already exists'; return 1; }
 binary=/usr/local/lib/uploadtunell/backhaul
 [[ -x "$binary" ]] || install_backhaul || return 1
 if [[ "$role" == server ]]; then
  echo 'Config ports: same port on Iran and foreign Xray.'
  read -rp 'Config ports (comma separated, e.g. 15621,443,8443): ' rawports
  rawports=${rawports// /}
  [[ "$rawports" =~ ^[0-9]+(,[0-9]+)*$ ]] || { echo 'Invalid port list'; return 1; }
  IFS=, read -ra config_ports <<< "$rawports"
  declare -A seen=()
  mappings=()
  for p in "${config_ports[@]}"; do
   valid_port "$p" || { echo "Invalid port: $p"; return 1; }
   p=$((10#$p))
   [[ "$p" != "$cp" && -z "${seen[$p]:-}" ]] || { echo "Duplicate or control port: $p"; return 1; }
   seen[$p]=1
   mappings+=("\"$p=127.0.0.1:$p\"")
  done
  for p in "$cp" "${!seen[@]}"; do
   if ss -H -lnt "sport = :$p" | grep -q .; then echo "Port $p busy"; return 1; fi
  done
  portlist=$(IFS=,; echo "${mappings[*]}")
  echo "Config port mappings: $portlist"
  read -rp 'Create tunnel with these ports? [y/N]: ' confirm
  [[ "$confirm" == y ]] || return 1
 fi
 umask 077; mkdir -p "$dir"
 {
 echo "[$role]"
 if [[ "$role" == server ]]; then
  echo "bind_addr = \"0.0.0.0:$cp\""
  echo "ports = [$portlist]"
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
 printf '\n\033[1;36m========================================\n           UPLOADTUNELL PRO\n========================================\033[0m\n'
 printf '\n\033[1;32m BACKHAUL\033[0m\n  7) Create tunnel (multi-port)\n 15) Delete tunnel\n 12) Restart tunnel\n 13) Stop tunnel\n 14) Start tunnel\n  8) Recent logs\n 16) Live logs\n 10) Install / update binary\n 11) Generate token\n'
 printf '\n\033[1;34m SSH\033[0m\n  1) Create SSH tunnel\n  3) Restart SSH tunnel\n  4) Delete SSH tunnel\n'
 printf '\n\033[1;33m TOOLS\033[0m\n  2) All tunnel status\n  6) Network diagnostics\n 17) Listening ports\n  9) Install dependencies\n  5) Update script\n  0) Exit\n\n'
 read -rp 'Option: ' choice
 case "$choice" in
 11)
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
 14) systemctl list-units --all 'uploadtunell-*' --no-pager ;;
 15) diagnostics || echo 'Diagnostics incomplete' ;;
 1) backhaul_config || echo 'Configuration incomplete' ;;
 7) journalctl -u 'uploadtunell-backhaul-*' -n 80 --no-pager ;;
 17) apt-get update && apt-get install -y curl python3 tar openssl iputils-ping iproute2 openssh-client || echo 'Dependency installation failed' ;;
 9) install_backhaul || echo 'Installation failed' ;;
 10) openssl rand -hex 32 ;;
 4) manage_service restart || true ;;
 5) manage_service stop || true ;;
 6) manage_service start || true ;;
 3) manage_service remove || true ;;
 8) manage_service logs || true ;;
 16) ss -lntup ;;
 12|13)
  read -rp 'Local tunnel port: ' lp
  valid_port "$lp" || continue
  lp=$((10#$lp)); unit="uploadtunell-tcp-$lp"
  [[ -f /etc/systemd/system/$unit.service ]] || { echo 'Not found'; continue; }
  if [[ "$choice" == 12 ]]; then systemctl restart "$unit"; else
   read -rp 'Remove this tunnel? [y/N] ' confirm
   [[ "$confirm" == y ]] || continue
   systemctl disable --now "$unit"
   rm "/etc/systemd/system/$unit.service"
   systemctl daemon-reload
   echo 'Local service removed. Revoke its SSH public key on the remote server if no longer needed.'
  fi ;;
 18) git -C "$repo" pull --ff-only origin main && exec bash "$repo/manager.sh" ;;
 0) exit ;;
 *) echo 'Invalid option' ;;
 esac
done
