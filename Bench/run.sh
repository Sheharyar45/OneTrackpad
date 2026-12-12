#!/bin/bash
# Measures input delay under packet loss.
#   ./build.sh bench && sudo Bench/run.sh [seconds per test]
#
# Needs sudo because macOS only lets root emulate a bad network. It touches
# port 47800 on the loopback interface only, so other traffic is unaffected,
# and undoes everything on exit. The measuring itself runs as your own user.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
[[ $EUID -eq 0 && -n "${SUDO_USER:-}" && "$SUDO_USER" != root ]] || { echo "Run this with sudo from your own account."; exit 1; }
seconds=${1:-60}
[[ "$seconds" =~ ^[1-9][0-9]{0,3}$ ]] || { echo "Seconds must be a whole number."; exit 1; }

port=47800 out=47801 back=47802 anchor=com.apple/onetrackpad-bench
cd "$(dirname "$0")/.."
bench=$PWD/build/bench
[[ -x "$bench" ]] || { echo "Run ./build.sh bench first."; exit 1; }
user() { sudo -u "$SUDO_USER" "$@"; }

token=
cleanup() {
  trap - EXIT INT TERM
  pfctl -q -a "$anchor" -F all 2>/dev/null || true
  dnctl -q pipe delete $out 2>/dev/null || true
  dnctl -q pipe delete $back 2>/dev/null || true
  [[ -z "$token" ]] || pfctl -q -X "$token" 2>/dev/null || true
  echo "Network emulation removed."
}
trap cleanup EXIT
trap 'exit 130' INT TERM

token=$(pfctl -E 2>&1 | awk '/Token/{print $NF}')
set_link() { # one-way delay in ms, loss as a fraction
  dnctl -q pipe $out config delay "$1" plr "$2"
  dnctl -q pipe $back config delay "$1" plr "$2"
}
set_link 4 0
pfctl -q -a "$anchor" -f - 2>/dev/null <<RULES
dummynet out quick on lo0 proto { tcp, udp } from any to any port $port pipe $out
dummynet out quick on lo0 proto { tcp, udp } from any port $port to any pipe $back
RULES

read -r rtt _ <<<"$(user "$bench" probe $port)"
awk -v r="$rtt" 'BEGIN { exit !(r >= 7 && r <= 20) }' || { echo "The emulated delay did not take effect (measured ${rtt} ms, wanted about 8). Stopping."; exit 1; }

results=$PWD/Bench/results/$(date +%Y%m%d-%H%M%S)
user mkdir -p "$results"
echo "Testing 4 ms each way, ${seconds}s per test. Movement at 120 per second."
for loss in 0 0.01 0.02 0.05; do
  set_link 4 "$loss"
  label="loss-$(awk -v l="$loss" 'BEGIN { print l * 100 }')pct"
  for transport in tcp udp; do
    user "$bench" run $transport "$label" "$seconds" $port "$results/$label-$transport.json"
  done
done
echo "Saved to $results"
