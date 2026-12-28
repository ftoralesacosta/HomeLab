#!/usr/bin/env bash
# NOTE: this was a one-time migration (run 2026-12-28) from the old homelab-netfailover setup, which is now
# removed, so --revert no longer applies. To recreate on a fresh install: apt install ifenslave, add
# "bonding" to /etc/modules, and put the bond0 stanza below (wired.new) in /etc/network/interfaces.d/wired.
#
# Bond both Ethernet ports (kernel bonding, active-backup) so a cable in EITHER port works,
# and keep Wi-Fi as an independent backup with its own fixed address.
#
#   bond0 (eno0 + enp129s0) : 192.168.4.51, default route metric 0. eno0 (Intel) preferred.
#                             Port forwards / ftoralesacosta.me point here.
#   wlp130s0 (Wi-Fi)        : 192.168.4.52, default route metric 600 (unchanged, /etc/network/interfaces)
#   ignore_routes_with_linkdown=1 (sysctl, unchanged): with no cable at all, bond0's routes are
#                             ignored and everything uses Wi-Fi; reach the server via 192.168.4.52.
#
# Replaces setup-failover.sh / homelab-netfailover.service (removed after you confirm).
#
# Run:   sudo bash ~/HomeLab/server/setup-bond.sh
#        then from a NEW ssh login within 3 minutes:   touch /tmp/bond-ok
#        (no confirmation, or router unreachable over bond0 -> back to the previous setup)
# Undo:  sudo bash ~/HomeLab/server/setup-bond.sh --revert
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }

GW=192.168.4.1
ADDR=192.168.4.51
MAC=$(cat /sys/class/net/eno0/address 2>/dev/null || true)   # bond keeps eno0's MAC: router ARP unchanged
F=/etc/network/interfaces.d/wired
BAKDIR=/root/bond-backup
OK=/tmp/bond-ok
LOG=/root/setup-bond.log
FAIL_BIN=/usr/local/sbin/homelab-netfailover
FAIL_UNIT=/etc/systemd/system/homelab-netfailover.service

revert() {
    echo "$(date +%T) reverting to the previous setup (homelab-netfailover)"
    ifdown --force bond0 2>/dev/null || true
    ip link del bond0 2>/dev/null || true
    cp -p "$BAKDIR/wired" "$F"
    ip link set eno0 up; ip link set enp129s0 up
    systemctl enable --now homelab-netfailover || true
    sleep 5
    ip -4 -br addr; ip route | grep default || true
    echo "$(date +%T) reverted"
}

switch() {
    exec >>"$LOG" 2>&1
    echo "=== $(date) switching to bond0"
    systemctl disable --now homelab-netfailover
    ifdown --force eno0 enp129s0 2>/dev/null || true          # old 'manual' stanzas
    for d in eno0 enp129s0; do ip addr del $ADDR/22 dev $d 2>/dev/null || true; done
    ip addr del $ADDR/32 dev wlp130s0 2>/dev/null || true
    ip route del default via $GW metric 100 2>/dev/null || true
    cp "$BAKDIR/wired.new" "$F"
    ifup bond0 || { echo "ifup bond0 failed"; revert; return; }
    sleep 3
    cat /proc/net/bonding/bond0 | grep -E "Mode|Currently Active|Slave Interface|MII Status|Speed" || true
    ip -4 -br addr; ip route | grep default || true
    for _ in $(seq 15); do
        ping -c1 -W2 -I bond0 $GW >/dev/null 2>&1 && break
        sleep 2
    done
    if ! ping -c1 -W2 -I bond0 $GW >/dev/null 2>&1; then
        echo "router NOT reachable over bond0"; revert; return
    fi
    echo "$(date +%T) router reachable over bond0; waiting up to 180 s for $OK"
    for _ in $(seq 180); do
        if [ -f "$OK" ]; then
            echo "$(date +%T) confirmed, keeping bond0; removing homelab-netfailover"
            rm -f "$OK" "$FAIL_UNIT" "$FAIL_BIN"; systemctl daemon-reload
            return
        fi
        sleep 1
    done
    echo "no confirmation"; revert
}

case "${1:-}" in
    --revert) revert; exit ;;
    --switch) switch; exit ;;
esac

[ -n "$MAC" ] || { echo "eno0 not found - nothing changed"; exit 1; }
grep -q bond0 "$F" 2>/dev/null && { echo "already bonded (undo: --revert)"; exit 1; }
[ -f "$FAIL_UNIT" ] || { echo "expected homelab-netfailover to be installed first - nothing changed"; exit 1; }

if ! dpkg -s ifenslave >/dev/null 2>&1; then
    echo "installing ifenslave..."
    apt-get install -y ifenslave
fi
modprobe bonding
grep -qx bonding /etc/modules || echo bonding >> /etc/modules

mkdir -p "$BAKDIR"
cp -p "$F" "$BAKDIR/wired"
cp -p /etc/network/interfaces "$BAKDIR/interfaces"
rm -f "$OK"

cat > "$BAKDIR/wired.new" <<EOF
# Both Ethernet ports bonded (active-backup): a cable in EITHER port gives 192.168.4.51.
# eno0 (Intel 1 GbE) preferred; enp129s0 (Realtek 2.5 GbE) takes over in ~0.1 s.
# Wi-Fi is separate: 192.168.4.52 (/etc/network/interfaces). (server/setup-bond.sh, HomeLab repo)
auto bond0
iface bond0 inet static
    address 192.168.4.51/22
    gateway 192.168.4.1
    hwaddress ether $MAC
    bond-slaves eno0 enp129s0
    bond-mode active-backup
    bond-primary eno0
    bond-miimon 100
EOF

systemd-run --unit=setup-bond --collect /bin/bash "$(readlink -f "$0")" --switch
echo "Switching in the background now (SSH may pause ~5-10 s). Log: sudo tail -f $LOG"
echo "Then, from a NEW SSH login, confirm within 3 minutes:   touch $OK"
