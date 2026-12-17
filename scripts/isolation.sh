#!/usr/bin/env bash
set -euo pipefail
# Egress isolation for the Day 1 run. Linux runner only: it uses iptables and tcpdump through sudo, so it must never run on
# a developer's machine. The runner user runs it and calls sudo for each command that needs root; nothing runs as root as a
# whole. It mirrors the block in the application's e2e workflow (that version is inline there and cannot be called here).
#   start   installs tcpdump if it is missing, probes https://ghcr.io/v2/ and https://1.1.1.1 from the kind network before
#           the block (the control: both must answer), then DROPs NEW connections leaving the kind bridge and starts the
#           canary capture
#   canary  from a container on the kind network, both probes must time out (curl 28). 1.1.1.1 must then be in the canary
#           capture, which proves the capture sees the traffic. A Day 1 capture then starts
#   stop    removes the DROP rule, stops the Day 1 capture and reads it as text. The text must be empty
#   sums    SHA256SUMS over the evidence folder (the last step)
# Captures and text go under build/egress; stop copies the text into build/evidence/egress.
# Limits (see docs/day1.md): the Docker daemon runs on the host and is not blocked; private addresses are not captured;
# IPv6 is captured but not blocked. Name lookups that leave the kind network are dropped and captured like other traffic.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
# shellcheck source=scripts/checks.sh
source "$(dirname "$0")/checks.sh"

EGRESS="$BUILD_DIR/egress"
EVID="$BUILD_DIR/evidence"
TOOLS_IMAGE="${TOOLS_IMAGE:-product-day1-tools:local}"
COMMENT="product-day1-egress"
FILTER='(ip and not dst net 10.0.0.0/8 and not dst net 172.16.0.0/12 and not dst net 192.168.0.0/16 and not dst net 127.0.0.0/8 and not dst net 169.254.0.0/16 and not multicast) or (ip6 and not dst net fc00::/7 and not dst net fe80::/10 and not dst host ::1 and not multicast)'

_bridge() {
  local b
  b="$(docker network inspect kind -f '{{index .Options "com.docker.network.bridge.name"}}' 2>/dev/null)" || true
  [[ -n "$b" ]] || b="br-$(docker network inspect kind -f '{{.Id}}' | cut -c1-12)"
  ip link show "$b" >/dev/null || die "kind bridge interface not found: $b"
  echo "$b"
}

# _probe NAME URL: curl from the kind network, and the exit code. ghcr.io is resolved before the block (start writes its
# address), so curl 28 means the connection was dropped, not that a name lookup timed out.
_probe() {
  local rc=0 ip
  ip="$(cat "$EGRESS/ghcr-ip.txt")"
  docker run --rm --network kind --pull never --cap-drop ALL "$TOOLS_IMAGE" curl -sS --max-time 8 \
    --resolve "ghcr.io:443:$ip" -o /dev/null "$2" || rc=$?
  echo "$rc"
}

# _capture NAME BRIDGE: tcpdump on the bridge writes EGRESS/NAME.pcap. The root shell writes tcpdump's own pid to
# NAME.pid (exec keeps the pid), so stop signals tcpdump itself, not sudo.
_capture() {
  local bridge="$1" name="$2"
  rm -f "$EGRESS/$name.pid" "$EGRESS/$name.pcap"
  rm -f "$EGRESS/$name.tcpdump.log"
  # setsid detaches tcpdump from this step's session, so it survives the end of the workflow step. The log redirect is on
  # the background job's own file; only tcpdump runs as root.
  # shellcheck disable=SC2024
  sudo setsid sh -c 'echo $$ > "$1"; exec tcpdump -U -n -i "$2" -w "$3" "$4"' sh \
    "$EGRESS/$name.pid" "$bridge" "$EGRESS/$name.pcap" "$FILTER" \
    > "$EGRESS/$name.tcpdump.log" 2>&1 < /dev/null &
  for _ in $(seq 1 50); do [[ -s "$EGRESS/$name.pid" ]] && break; sleep 0.2; done
  [[ -s "$EGRESS/$name.pid" ]] || die "capture $name wrote no pid"
  # The pid is written before tcpdump opens anything. Wait until tcpdump says it listens, or fail with its log.
  for _ in $(seq 1 150); do
    grep -q 'listening on' "$EGRESS/$name.tcpdump.log" 2>/dev/null && break
    sudo kill -0 "$(cat "$EGRESS/$name.pid")" 2>/dev/null || break
    sleep 0.2
  done
  if ! grep -q 'listening on' "$EGRESS/$name.tcpdump.log" 2>/dev/null \
    || ! sudo kill -0 "$(cat "$EGRESS/$name.pid")" 2>/dev/null; then
    cat "$EGRESS/$name.tcpdump.log" >&2
    die "capture $name is not listening (tcpdump's log is above)"
  fi
}

# _stop_capture NAME: stops tcpdump, which must still be running, and writes its capture as text. Any failure stops.
_stop_capture() {
  local name="$1" pid rlog="$EGRESS/$1.read.log"
  [[ -s "$EGRESS/$name.pid" ]] || die "no capture $name was started"
  pid="$(cat "$EGRESS/$name.pid")"
  if ! sudo kill -0 "$pid" 2>/dev/null; then
    cat "$EGRESS/$name.tcpdump.log" >&2
    die "tcpdump for $name stopped before the stop: the capture is not complete"
  fi
  sudo kill -TERM "$pid"
  for _ in $(seq 1 20); do sudo kill -0 "$pid" 2>/dev/null || break; sleep 1; done
  sudo kill -0 "$pid" 2>/dev/null && die "tcpdump for $name did not exit after SIGTERM"
  sudo chmod a+r "$EGRESS/$name.pcap" || die "cannot read the $name capture"
  capture_readable "$EGRESS/$name.pcap" || die "the $name capture is missing or has no pcap header"
  # The redirect writes a file this user owns; only tcpdump runs as root
  # shellcheck disable=SC2024
  if ! sudo tcpdump -n -r "$EGRESS/$name.pcap" > "$EGRESS/$name.txt" 2>"$rlog"; then
    cat "$rlog" >&2
    die "cannot read the $name capture as text"
  fi
}

start() {
  local bridge
  mkdir -p "$EGRESS"
  command -v tcpdump >/dev/null 2>&1 || { sudo apt-get update -qq && sudo apt-get install -y -qq tcpdump; }
  command -v tcpdump >/dev/null 2>&1 || die "tcpdump is not installed and could not be installed"
  bridge="$(_bridge)"
  echo "$bridge" > "$EGRESS/egress-bridge.txt"
  # The name is resolved once, before the block, from the runner's resolver
  local ip
  ip="$(getent ahostsv4 ghcr.io | awk 'NR==1 { print $1 }')"
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "cannot resolve ghcr.io before the block"
  echo "$ip" > "$EGRESS/ghcr-ip.txt"
  # The control: before the block, the same probes must reach their hosts. Otherwise a later failure proves nothing.
  for url in https://ghcr.io/v2/ https://1.1.1.1; do
    [[ "$(_probe control "$url")" -eq 0 ]] || die "control: $url is not reachable before the block, so the block proves nothing"
  done
  sudo iptables -L DOCKER-USER -n >/dev/null || die "DOCKER-USER chain not found"
  sudo iptables -I DOCKER-USER 1 -i "$bridge" ! -o "$bridge" -m conntrack --ctstate NEW -m comment --comment "$COMMENT" -j DROP
  sudo iptables -C DOCKER-USER -i "$bridge" ! -o "$bridge" -m conntrack --ctstate NEW -m comment --comment "$COMMENT" -j DROP \
    || die "the egress DROP rule is not in place"
  _capture "$bridge" canary
  echo "control reachable; egress blocked on $bridge; canary capture running"
}

canary() {
  local url rc
  for url in https://ghcr.io/v2/ https://1.1.1.1; do
    rc="$(_probe canary "$url")"
    egress_blocked "$rc" || die "$url: curl exit $rc, expected a timeout (28): a lookup or TLS failure does not prove the block"
    echo "$url timed out as required"
  done
  _stop_capture canary
  grep -qE '> 1\.1\.1\.1\.[0-9]+:' "$EGRESS/canary.txt" || die "the canary capture does not show 1.1.1.1: the capture is not proven"
  echo "canary: both blocked, and 1.1.1.1 is in the capture"
  _capture "$(cat "$EGRESS/egress-bridge.txt")" day1
}

stop() {
  local bridge f
  [[ -s "$EGRESS/egress-bridge.txt" ]] || die "no egress block was started (no $EGRESS/egress-bridge.txt)"
  bridge="$(cat "$EGRESS/egress-bridge.txt")"
  # The canary's evidence is kept before anything below can stop: a failed canary must still leave its text
  mkdir -p "$EVID/egress"
  for f in canary.txt canary.tcpdump.log egress-bridge.txt; do
    if [[ -f "$EGRESS/$f" ]]; then cp "$EGRESS/$f" "$EVID/egress/"; fi
  done
  if sudo iptables -C DOCKER-USER -i "$bridge" ! -o "$bridge" -m conntrack --ctstate NEW -m comment --comment "$COMMENT" -j DROP 2>/dev/null; then
    sudo iptables -D DOCKER-USER -i "$bridge" ! -o "$bridge" -m conntrack --ctstate NEW -m comment --comment "$COMMENT" -j DROP
  fi
  sudo iptables -C DOCKER-USER -i "$bridge" ! -o "$bridge" -m conntrack --ctstate NEW -m comment --comment "$COMMENT" -j DROP 2>/dev/null \
    && die "the egress DROP rule is still in place"
  _stop_capture day1
  cp "$EGRESS/day1.txt" "$EGRESS/day1.tcpdump.log" "$EVID/egress/"
  no_external_packets "$EGRESS/day1.txt" || { cat "$EGRESS/day1.txt" >&2; die "public traffic from the kind network during Day 1"; }
  echo "no external packets captured during Day 1 (the capture was read as text)"
}

# sums: SHA256SUMS over every file of the evidence folder, relative to it. Run last, after the scan.
sums() {
  [[ -d "$EVID" && -n "$(find "$EVID" -type f -print -quit)" ]] || die "no evidence to sum in $EVID"
  (
    cd "$EVID"
    files="$(find . -type f ! -name SHA256SUMS | LC_ALL=C sort)"
    while IFS= read -r f; do
      echo "$(sha256 "$f")  $f"
    done <<< "$files" > SHA256SUMS
  )
  echo "SHA256SUMS written for $(wc -l < "$EVID/SHA256SUMS" | tr -d ' ') file(s) in $EVID"
}

case "${1:-}" in
  start)  start ;;
  canary) canary ;;
  stop)   stop ;;
  sums)   sums ;;
  *) die "usage: isolation.sh start|canary|stop|sums" ;;
esac
