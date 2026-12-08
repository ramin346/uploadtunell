#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 ]] || exit 1
name=utwg0
base=/etc/uploadtunell/wireguard
conf=/etc/wireguard/$name.conf
unit=wg-quick@$name
valid_ip(){ python3 -c 'import ipaddress,sys; assert ipaddress.ip_address(sys.argv[1]).version==4' "$1"; }
ports(){
 local raw="$1" p
 raw=$\{raw// /}
 [[ "$raw" =~ ^[0-9]+(,[0-9]+)*$ ]] || return 1
 IFS=, read -ra pp <<< "$raw"
 for p in "$\{pp[@]}"; do [[ "$p" =~ ^[1-9][0-9]{0,4}$ ]] && ((p<=65535)) || return 1; done
}
forward(){
 local p="$1"
 cat >"/etc/systemd/system/utwg-port-$p.service" <<EOF
[Unit]
Description=UploadTunell WireGuard TCP port $p
After=wg-quick@utwg0.service
Requires=wg-quick@utwg0.service
[Service]
ExecStart=/usr/bin/socat TCP4-LISTEN:$p,reuseaddr,fork TCP4:10.77.0.2:$p
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
EOF
 systemctl daemon-reload && systemctl enable --now "utwg-port-$p.service"
}
add(){
 [[ -f "$base/peer" ]] || { echo 'Run on configured Iran server'; return 1; }
 read -rp 'Config TCP ports (comma separated): ' raw
 ports "$raw" || return 1
 local p
 for p in "$\{pp[@]}"; do
  [[ ! -e /etc/systemd/system/utwg-port-$p.service && -z "$(ss -H -lnt "sport = :$p")" ]] || { echo "Port $p busy"; return 1; }
 done
 for p in "$\{pp[@]}"; do forward "$p" || return 1; done
}
create(){
 [[ ! -e "$conf" && ! -e "$base/peer" ]] || { echo 'Existing tunnel; delete first'; return 1; }
 read -rp 'Iran public IPv4: ' iran; valid_ip "$iran" || return 1
 read -rp 'Foreign public IPv4 (root SSH key required): ' peer; valid_ip "$peer" || return 1
 read -rp 'WireGuard UDP port [51820]: ' port; port=$\{port:-51820}
 [[ "$port" =~ ^[1-9][0-9]{0,4}$ ]] && ((port<=65535)) || return 1
 read -rp 'Install packages and create tunnel on both servers? [y/N]: ' yes; [[ "$yes" == y ]] || return 0
 apt-get install -y wireguard-tools socat iperf3 || return 1
 ssh -o StrictHostKeyChecking=ask -o ConnectTimeout=10 root@"$peer" 'true' || return 1
 remote(){ ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10 root@"$peer" "$@"; }
 remote 'apt-get install -y wireguard-tools iperf3 && test ! -e /etc/wireguard/utwg0.conf && ! ip link show utwg0 >/dev/null 2>&1' || return 1
 [[ -z "$(ss -H -lnu "sport = :$port")" ]] || return 1
 ip link show "$name" >/dev/null 2>&1 && return 1
 ip route get 10.77.0.2 | grep -q 'dev utwg0' && return 1
 umask 077; mkdir -p "$base" /etc/wireguard
 local priv pub rpub
 priv=$(wg genkey) || return 1; pub=$(printf '%s' "$priv" | wg pubkey) || return 1
 rpub=$(remote 'umask 077; mkdir -p /etc/uploadtunell/wireguard /etc/wireguard; wg genkey > /etc/uploadtunell/wireguard/private; wg pubkey < /etc/uploadtunell/wireguard/private') || return 1
 [[ "$rpub" =~ ^[A-Za-z0-9+/]{43}=$ ]] || return 1
 cat >"$conf" <<EOF
[Interface]
Address = 10.77.0.1/30
ListenPort = $port
PrivateKey = $priv
[Peer]
PublicKey = $rpub
AllowedIPs = 10.77.0.2/32
EOF
 printf '%s\n' "$peer" >"$base/peer"
 remote "umask 077; { printf '[Interface]\nAddress = 10.77.0.2/30\nPrivateKey = '; cat /etc/uploadtunell/wireguard/private; printf '\n[Peer]\nPublicKey = %s\nAllowedIPs = 10.77.0.1/32\nEndpoint = %s:%s\nPersistentKeepalive = 25\n' '$pub' '$iran' '$port'; } > /etc/wireguard/utwg0.conf; rm -f /etc/uploadtunell/wireguard/private" || return 1
 systemctl enable --now "$unit" || return 1
 remote 'systemctl enable --now wg-quick@utwg0' || return 1
 echo "Allow UDP $port on Iran firewall. No default route or firewall rules changed."
 ping -c 3 -W 2 10.77.0.2 || { echo 'No ping; inspect handshake/firewall before adding ports'; return 1; }
 add
}
remove_port(){
 read -rp 'TCP port to delete: ' p
 [[ "$p" =~ ^[1-9][0-9]{0,4}$ && -f /etc/systemd/system/utwg-port-$p.service ]] || return 1
 read -rp 'Confirm [y/N]: ' yes; [[ "$yes" == y ]] || return 0
 systemctl disable --now "utwg-port-$p.service" && rm "/etc/systemd/system/utwg-port-$p.service" && systemctl daemon-reload
}
delete(){
 read -rp 'Delete local WireGuard and its forwards? [y/N]: ' yes; [[ "$yes" == y ]] || return 0
 shopt -s nullglob
 for f in /etc/systemd/system/utwg-port-*.service; do systemctl disable --now "$\{f##*/}" || return 1; rm "$f"; done
 systemctl disable --now "$unit" || return 1
 rm -f "$conf" "$base/peer" "$base/private"
 systemctl daemon-reload
 echo 'Local removal complete. Repeat on foreign server.'
}
while true; do
 printf '\nWIREGUARD MANAGER\n1) Create pair (run on Iran)\n2) Add config ports\n3) Remove config port\n4) Status / handshake / traffic\n5) Ping and MTU probe\n6) Speed test instructions\n7) Delete local tunnel\n0) Back\n'
 read -rp 'Option: ' c
 case "$c" in
 1) create || echo 'Setup incomplete; inspect status or delete local configuration before retry';;
 2) add || echo 'Add failed';;
 3) remove_port || echo 'Remove failed';;
 4) wg show "$name" || true; systemctl list-units --all 'utwg-port-*' --no-pager;;
 5) ping -c 10 -W 2 10.77.0.2 || true; ping -c 3 -M do -s 1372 10.77.0.2 || true;;
 6) echo 'Foreign: iperf3 -s -B 10.77.0.2'; echo 'Iran: iperf3 -c 10.77.0.2 -t 10; iperf3 -c 10.77.0.2 -t 10 -R'; echo 'Stop test server after use.';;
 7) delete || echo 'Delete failed';;
 0) exit;;
 esac
done
