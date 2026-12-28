#!/usr/bin/env bash
# SUPERSEDED 2026-12-28 by setup-bond.sh (both Ethernet ports bonded + Wi-Fi backup on .52). Kept for history; do not run.
# Its static eno0 config made the server unreachable whenever eno0 had no cable (see README, Cable and Wi-Fi failover).
# Make the cable (eno0, Intel 1 Gbit/s -> router) the server's main connection; Wi-Fi stays as backup.
#   Wired : 192.168.4.51 (same address as before: port forwards, SearXNG, docs unchanged)
#   Wi-Fi : 192.168.4.52, backup only (lower-priority default routes), power saving off
#
# Run:   sudo bash ~/HomeLab/server/setup-wired.sh
#
# Safety net: the switch runs as a background systemd job, so it finishes even if your SSH session drops.
#   - If the router can't be reached over the cable within 30 s, it puts everything back right away.
#   - Otherwise it waits up to 3 minutes for a confirmation:  touch /tmp/wired-ok   (from a new SSH login)
#     No confirmation -> it puts everything back (Wi-Fi on 192.168.4.51, as before).
# Services pause for about 5-15 s during the switch. Undo later by hand:  sudo bash setup-wired.sh --revert
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }

WIRED=eno0
WIFI=wlp130s0
F=/etc/network/interfaces
D=/etc/network/interfaces.d/$WIRED
SYS=/etc/sysctl.d/60-wired-and-wifi.conf
BAK=/root/interfaces.bak-wired
OK=/tmp/wired-ok
LOG=/root/setup-wired.log

revert() {
    echo "$(date +%T) reverting to Wi-Fi only"
    ifdown "$WIRED" 2>/dev/null || true
    ip addr flush dev "$WIRED" scope global 2>/dev/null || true
    ifdown "$WIFI" 2>/dev/null || true
    ip addr flush dev "$WIFI" scope global 2>/dev/null || true
    [ -f "$BAK" ] && cp -p "$BAK" "$F"
    rm -f "$D" "$SYS"
    sysctl -q -w net.ipv4.conf.all.arp_ignore=0 net.ipv4.conf.all.arp_announce=0 || true
    ifup "$WIFI" || true
    ip route | grep default || true
    echo "$(date +%T) reverted"
}

switch() {
    exec >>"$LOG" 2>&1
    echo "=== $(date) switching to $WIRED"
    ifdown "$WIFI" || true
    ip addr flush dev "$WIFI" scope global || true
    ifup "$WIRED" || { echo "ifup $WIRED failed"; revert; return; }
    ifup "$WIFI" || echo "Wi-Fi backup did not come up (not critical)"
    ip -4 -br addr; ip route | grep default || true
    for _ in $(seq 15); do
        ping -c1 -W2 -I "$WIRED" 192.168.4.1 >/dev/null 2>&1 && break
        sleep 2
    done
    if ! ping -c1 -W2 -I "$WIRED" 192.168.4.1 >/dev/null 2>&1; then
        echo "router NOT reachable over $WIRED"; revert; return
    fi
    echo "$(date +%T) router reachable over $WIRED; waiting up to 180 s for $OK"
    for _ in $(seq 180); do
        if [ -f "$OK" ]; then echo "$(date +%T) confirmed, keeping the wired setup"; rm -f "$OK"; return; fi
        sleep 1
    done
    echo "no confirmation"; revert
}

case "${1:-}" in
    --revert) revert; exit ;;
    --switch) switch; exit ;;
esac

[ -e /sys/class/net/$WIRED ] || { echo "$WIRED not found - nothing changed"; exit 1; }
[ "$(cat /sys/class/net/$WIRED/carrier 2>/dev/null || echo 0)" = 1 ] || ip link set "$WIRED" up
sleep 3
[ "$(cat /sys/class/net/$WIRED/carrier 2>/dev/null)" = 1 ] || { echo "no cable signal on $WIRED - nothing changed"; exit 1; }
[ -e "$D" ] && { echo "$D exists: already set up? (undo: --revert)"; exit 1; }

cp -p "$F" "$BAK"
cp -p "$F" /root/interfaces.bak-$(date +%Y%m%d-%H%M)
rm -f "$OK"

cat > "$D" <<EOF
# Wired link to the router. Primary connection (server/setup-wired.sh in the HomeLab repo).
auto $WIRED
iface $WIRED inet static
    address 192.168.4.51/22
    gateway 192.168.4.1
EOF

# Two interfaces on the same network: only answer ARP for an address on the interface that owns it,
# so the router keeps sending 192.168.4.51 traffic to the cable.
cat > "$SYS" <<EOF
net.ipv4.conf.all.arp_ignore = 1
net.ipv4.conf.all.arp_announce = 2
EOF
sysctl -q -p "$SYS"

python3 - "$F" "$WIFI" <<'EOF'
import sys, re
p, wifi = sys.argv[1], sys.argv[2]
s = open(p).read()
# Old board's NIC (not on this machine): comment out.
s = re.sub(r"^(allow-hotplug enp1s0\n(?:iface enp1s0 .*\n)(?:[ \t]+.*\n)*)",
           lambda m: "# (old board, not present)\n" + "".join("# " + l + "\n" for l in m.group(1).splitlines()),
           s, count=1, flags=re.M)
old = re.search(r"# Wi-Fi configuration\nallow-hotplug %s\niface %s inet static\n(?:[ \t]+.*\n?)*" % (wifi, wifi), s)
assert old, "Wi-Fi stanza not found"
new = f"""# Wi-Fi configuration (BACKUP; the cable is primary, see interfaces.d/)
allow-hotplug {wifi}
iface {wifi} inet static
        address 192.168.4.52/22
        wpa-conf /etc/wpa_supplicant/wpa_supplicant.conf
        post-up iw dev {wifi} set power_save off 2>/dev/null || true
        post-up ip route add default via 192.168.4.1 dev {wifi} metric 600 || true
        post-up sysctl -q -w net.ipv6.conf.{wifi}.ra_defrtr_metric=2048 || true
        pre-down ip route del default via 192.168.4.1 dev {wifi} metric 600 || true
"""
s = s[:old.start()] + new + s[old.end():]
open(p, "w").write(s)
print("interfaces updated")
EOF

systemd-run --unit=setup-wired --collect /bin/bash "$(readlink -f "$0")" --switch
echo "Switching in the background now (services pause ~5-15 s). Log: sudo tail -f $LOG"
echo "Then, from a NEW SSH login, confirm within 3 minutes:   touch $OK"
