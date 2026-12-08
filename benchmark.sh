#!/usr/bin/env bash
set -euo pipefail
bin=/usr/local/lib/uploadtunell/backhaul
[[ -x "$bin" ]] || { echo 'Install Backhaul on both servers first (option 9).'; exit 1; }
read -rp 'Iran public IPv4: ' iran
read -rp 'Foreign IPv4 (SSH root): ' peer
for ip in "$iran" "$peer"; do [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 1; done
read -rp 'Temporary control port [39081]: ' cp; cp=$\{cp:-39081}
read -rp 'Temporary test port [39082]: ' tp; tp=$\{tp:-39082}
for p in "$cp" "$tp"; do [[ "$p" =~ ^[1-9][0-9]{0,4}$ ]] && ((p<=65535 && p>=1024)) || exit 1; done
[[ "$cp" != "$tp" ]] || exit 1
echo 'Run on Iran. Allow foreign IP to reach temporary control port. Tests consume bandwidth.'
read -rp 'Proceed? [y/N]: ' yes; [[ "$yes" == y ]] || exit 0
command -v iperf3 >/dev/null || apt-get install -y iperf3
ssh -o StrictHostKeyChecking=ask -o ConnectTimeout=10 root@"$peer" 'command -v iperf3 >/dev/null || apt-get install -y iperf3'
ssh -o BatchMode=yes -o StrictHostKeyChecking=yes root@"$peer" "test -x '$bin'" || { echo 'Passwordless SSH and remote Backhaul required'; exit 1; }
remote(){ ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=10 root@"$peer" "$@"; }
for p in "$cp" "$tp"; do [[ -z "$(ss -H -lnt "sport = :$p")" ]] || { echo "Local port $p busy"; exit 1; }; done
[[ -z "$(remote "ss -H -lnt 'sport = :$tp'")" ]] || { echo 'Remote test port busy'; exit 1; }
d=$(mktemp -d); rd=$(remote 'mktemp -d /tmp/uploadbench.XXXXXXXX')
[[ "$rd" =~ ^/tmp/uploadbench\.[a-zA-Z0-9]+$ ]] || exit 1
localpid=
cleanup(){ if [[ -n "$localpid" ]]; then kill "$localpid" 2>/dev/null || true; wait "$localpid" 2>/dev/null || true; fi; remote "for f in '$rd'/client.pid '$rd'/iperf.pid; do if test -f \"\$f\"; then kill \$(cat \"\$f\") 2>/dev/null || true; fi; done; rm -rf -- '$rd'" || true; rm -rf -- "$d"; }
trap cleanup EXIT
trap 'exit 130' INT TERM
echo '=== Direct link ==='; ping -c 10 -W 2 "$peer" || true
remote "ping -c 10 -W 2 '$iran' || true; uptime; free -h"
remote "nohup timeout 600 iperf3 -s -B 127.0.0.1 -p '$tp' >'$rd/iperf.log' 2>&1 </dev/null & echo \$! >'$rd/iperf.pid'"
token=$(openssl rand -hex 32)
measure(){ timeout 25 iperf3 -c 127.0.0.1 -p "$tp" -t 5 -P 3 -J "$@" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(round(d["end"]["sum_received"]["bits_per_second"]/1e6,2))'; }
for mode in tcp tcpmux ws wsmux ssh; do
 echo "=== $mode ==="
 if [[ "$mode" == ssh ]]; then
  ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ExitOnForwardFailure=yes -NT -L "127.0.0.1:$tp:127.0.0.1:$tp" root@"$peer" >"$d/local.log" 2>&1 & localpid=$!
 else
  cat >"$d/server.toml" <<EOF
[server]
bind_addr = "0.0.0.0:$cp"
transport = "$mode"
token = "$token"
ports = ["127.0.0.1:$tp=127.0.0.1:$tp"]
EOF
  cat >"$d/client.toml" <<EOF
[client]
remote_addr = "$iran:$cp"
transport = "$mode"
token = "$token"
connection_pool = 8
EOF
  "$bin" -c "$d/server.toml" >"$d/local.log" 2>&1 & localpid=$!
  remote "umask 077; cat >'$rd/client.toml'" <"$d/client.toml"
  remote "nohup timeout 90 '$bin' -c '$rd/client.toml' >'$rd/client.log' 2>&1 </dev/null & echo \$! >'$rd/client.pid'"
 fi
 sleep 5
 up=$(measure 2>/dev/null) || up=FAIL
 down=$(measure -R 2>/dev/null) || down=FAIL
 printf '%s upload=%s download=%s Mbps\n' "$mode" "$up" "$down"
 printf '%s %s %s\n' "$mode" "$up" "$down" >>"$d/results"
 kill "$localpid" 2>/dev/null || true; wait "$localpid" 2>/dev/null || true; localpid=
 remote "if test -f '$rd/client.pid'; then kill \$(cat '$rd/client.pid') 2>/dev/null || true; rm -f '$rd/client.pid'; fi"
 sleep 2
done
python3 - "$d/results" <<'PY'
import sys
rows=[]
for line in open(sys.argv[1]):
    mode,up,down=line.split()
    try: rows.append((min(float(up),float(down)),mode,up,down))
    except ValueError: pass
print("Recommendation (highest minimum bidirectional throughput):",max(rows)[1] if rows else "No successful method")
PY
echo 'Temporary tests finished. No production service changed.'
