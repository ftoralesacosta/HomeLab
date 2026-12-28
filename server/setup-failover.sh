#!/usr/bin/env bash
# Cable in EITHER Ethernet port works, and with no cable Wi-Fi really takes over.
#
# Why Wi-Fi backup failed before (setup-wired.sh): eno0 was configured "static 192.168.4.51 + gateway".
# With the cable unplugged/in the other port, Linux still kept 192.168.4.51, the LAN route and the
# metric-0 default route on the dead eno0, so every reply (even to Wi-Fi's 192.168.4.52) was sent
# into the unplugged port. And arp_ignore=1 meant nobody answered for 192.168.4.51 over Wi-Fi, so
# the port forwards / `debian` alias were dead too. enp129s0 had no config at all.
#
# New setup:
#   - eno0 + enp129s0: link up only (no address from ifupdown)
#   - homelab-netfailover.service moves 192.168.4.51 to: cable in eno0 -> cable in enp129s0 -> Wi-Fi,
#     within ~2-4 s, with a gratuitous ARP so the router follows immediately
#   - Wi-Fi keeps 192.168.4.52 as always (unchanged)
#   - ignore_routes_with_linkdown=1: routes on an unplugged port are never used
#
# Run:      sudo bash ~/HomeLab/server/setup-failover.sh
#           then from a NEW ssh login within 3 minutes:   touch /tmp/failover-ok
#           (no confirmation -> everything is put back automatically)
# Test:     sudo bash ~/HomeLab/server/setup-failover.sh --selftest
#           (takes eno0 down for 60 s: 192.168.4.51 should move to Wi-Fi and back)
# Status:   homelab-netfailover --status ;  journalctl -u homelab-netfailover
# Undo:     sudo bash ~/HomeLab/server/setup-failover.sh --revert
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }

HERE=$(dirname "$(readlink -f "$0")")
ADDR=192.168.4.51
GW=192.168.4.1
OLD=/etc/network/interfaces.d/eno0
NEW=/etc/network/interfaces.d/wired
SYS=/etc/sysctl.d/60-wired-and-wifi.conf
BIN=/usr/local/sbin/homelab-netfailover
UNIT=/etc/systemd/system/homelab-netfailover.service
BAKDIR=/root/failover-backup
OK=/tmp/failover-ok
LOG=/root/setup-failover.log

revert() {
    echo "$(date +%T) reverting to the old setup (static eno0)"
    systemctl disable --now homelab-netfailover 2>/dev/null || true
    rm -f "$UNIT" "$NEW"; systemctl daemon-reload
    [ -f "$BAKDIR/eno0" ] && cp -p "$BAKDIR/eno0" "$OLD"
    [ -f "$BAKDIR/60-wired-and-wifi.conf" ] && cp -p "$BAKDIR/60-wired-and-wifi.conf" "$SYS"
    sysctl -q -w net.ipv4.conf.all.ignore_routes_with_linkdown=0 net.ipv4.conf.default.ignore_routes_with_linkdown=0 \
                 net.ipv6.conf.all.ignore_routes_with_linkdown=0 net.ipv6.conf.default.ignore_routes_with_linkdown=0 || true
    ip addr del $ADDR/32 dev wlp130s0 2>/dev/null || true
    ip addr del $ADDR/22 dev enp129s0 2>/dev/null || true
    ip route del default via $GW dev enp129s0 2>/dev/null || true
    ip addr replace $ADDR/22 dev eno0
    ip route del default via $GW dev eno0 metric 100 2>/dev/null || true
    ip route replace default via $GW dev eno0 onlink
    ip -4 -br addr; ip route | grep default || true
    echo "$(date +%T) reverted"
}

switch() {
    exec >>"$LOG" 2>&1
    echo "=== $(date) switching to failover setup"
    rm -f "$OLD"
    systemctl daemon-reload
    systemctl enable --now homelab-netfailover
    sleep 5
    ip route del default via $GW dev eno0 metric 0 2>/dev/null || true   # old ifupdown route
    ip -4 -br addr; ip route | grep default || true
    if ! ping -c2 -W2 -I $ADDR $GW >/dev/null 2>&1; then
        echo "router NOT reachable from $ADDR"; revert; return
    fi
    echo "$(date +%T) router reachable; waiting up to 180 s for $OK"
    for _ in $(seq 180); do
        if [ -f "$OK" ]; then echo "$(date +%T) confirmed, keeping the failover setup"; rm -f "$OK"; return; fi
        sleep 1
    done
    echo "no confirmation"; revert
}

selftest() {
    exec >>"$LOG" 2>&1
    echo "=== $(date) selftest: eno0 down for 60 s"
    ip link set eno0 down
    sleep 60
    ip link set eno0 up
    echo "$(date +%T) selftest: eno0 back up"
    journalctl -u homelab-netfailover --since "-2min" --no-pager | tail -5
}

case "${1:-}" in
    --revert)   revert; exit ;;
    --switch)   switch; exit ;;
    --selftest-run) selftest; exit ;;
    --selftest)
        systemctl is-active -q homelab-netfailover || { echo "failover service not running"; exit 1; }
        systemd-run --unit=failover-selftest --collect /bin/bash "$(readlink -f "$0")" --selftest-run
        echo "eno0 is going down for 60 s. Wi-Fi should take over 192.168.4.51 within a few seconds."
        echo "Watch: journalctl -fu homelab-netfailover    Log: $LOG"
        exit ;;
esac

[ -f "$UNIT" ] && { echo "already installed (undo: --revert)"; exit 1; }
[ -f "$HERE/homelab-netfailover" ] || { echo "missing $HERE/homelab-netfailover"; exit 1; }

mkdir -p "$BAKDIR"
[ -f "$OLD" ] && cp -p "$OLD" "$BAKDIR/eno0"
[ -f "$SYS" ] && cp -p "$SYS" "$BAKDIR/60-wired-and-wifi.conf"
cp -p /etc/network/interfaces "$BAKDIR/interfaces"
rm -f "$OK"

install -D -m 755 "$HERE/homelab-netfailover" "$BIN"

cat > "$NEW" <<'EOF'
# Both Ethernet ports: link up only. homelab-netfailover.service puts 192.168.4.51 on whichever
# port has a cable (eno0 preferred), or on Wi-Fi if neither does. (server/setup-failover.sh, HomeLab repo)
allow-hotplug eno0
iface eno0 inet manual

allow-hotplug enp129s0
iface enp129s0 inet manual
EOF

cat > "$SYS" <<'EOF'
# Two+ interfaces on the same network: only answer ARP for an address on the interface that has it.
net.ipv4.conf.all.arp_ignore = 1
net.ipv4.conf.all.arp_announce = 2
# Never use routes on an unplugged port (otherwise replies go into a dead cable).
net.ipv4.conf.all.ignore_routes_with_linkdown = 1
net.ipv4.conf.default.ignore_routes_with_linkdown = 1
net.ipv6.conf.all.ignore_routes_with_linkdown = 1
net.ipv6.conf.default.ignore_routes_with_linkdown = 1
EOF
sysctl -q -p "$SYS"
for d in eno0 enp129s0 wlp130s0; do
    sysctl -q -w net.ipv4.conf.$d.ignore_routes_with_linkdown=1 net.ipv6.conf.$d.ignore_routes_with_linkdown=1 2>/dev/null || true
done

cat > "$UNIT" <<EOF
[Unit]
Description=Keep $ADDR on whichever link works (eno0, enp129s0, then Wi-Fi)
After=networking.service
Wants=networking.service
Before=network-online.target docker.service

[Service]
ExecStartPre=$BIN --once
ExecStart=$BIN
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target network-online.target
EOF

systemd-run --unit=setup-failover --collect /bin/bash "$(readlink -f "$0")" --switch
echo "Switching in the background now (no downtime expected). Log: sudo tail -f $LOG"
echo "Then, from a NEW SSH login, confirm within 3 minutes:   touch $OK"
