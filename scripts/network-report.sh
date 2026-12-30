#!/usr/bin/env bash
# network-report.sh - read-only snapshot of the VAIO's network and Pi-hole setup.
# Run on the VAIO with:  sudo bash network-report.sh
# It changes nothing. Wi-Fi passwords and keys are masked in the output.
# Paste the whole output back so it can be checked and used for your README.

if [ "$EUID" -ne 0 ]; then
  echo "Run with sudo:  sudo bash $0"
  exit 1
fi

mask() {
  sed -E 's/((psk|passphrase|password|key)[[:space:]]*[=:]?[[:space:]]*).*/\1XXXX (hidden)/I; s/(wpa-[a-z-]*[[:space:]]+).*/\1XXXX (hidden)/I'
}

echo "===== Report from $(hostname) on $(date) ====="

echo
echo "--- 1. Interfaces and addresses ---"
ip -br a

echo
echo "--- 2. Which interface is the way out (default route) ---"
ip route show default

echo
echo "--- 3. Ethernet link details ---"
for i in $(ls /sys/class/net | grep -E '^(en|eth)'); do
  echo "$i: state=$(cat /sys/class/net/$i/operstate) mac=$(cat /sys/class/net/$i/address)"
done
for i in $(ls /sys/class/net | grep -E '^wl'); do
  echo "$i: state=$(cat /sys/class/net/$i/operstate) mac=$(cat /sys/class/net/$i/address)"
done

echo
echo "--- 4. /etc/network/interfaces (secrets hidden) ---"
if [ -f /etc/network/interfaces ]; then
  mask < /etc/network/interfaces
else
  echo "(file not found)"
fi
echo
echo "--- 4b. /etc/network/interfaces.d/ ---"
ls /etc/network/interfaces.d/ 2>/dev/null || echo "(none)"
for f in /etc/network/interfaces.d/*; do
  [ -f "$f" ] && { echo "## $f"; mask < "$f"; }
done

echo
echo "--- 5. Network services ---"
for s in networking NetworkManager systemd-networkd wpa_supplicant; do
  printf "%-20s %s\n" "$s" "$(systemctl is-active $s 2>/dev/null)"
done

echo
echo "--- 6. DNS this machine uses ---"
cat /etc/resolv.conf | grep -v '^#'

echo
echo "--- 7. Pi-hole ---"
if command -v pihole >/dev/null 2>&1; then
  systemctl is-active pihole-FTL | sed 's/^/pihole-FTL: /'
  pihole version 2>/dev/null | head -3
  echo "Upstream DNS servers:"
  pihole-FTL --config dns.upstreams 2>/dev/null || echo "(could not read; check in the admin page)"
  echo "Listening mode:"
  pihole-FTL --config dns.listeningMode 2>/dev/null || echo "(could not read; check in the admin page)"
else
  echo "Pi-hole not found"
fi

echo
echo "--- 8. What is listening on DNS and web ports ---"
ss -tulpn | grep -E ':(53|80|443)\b' | awk '{print $1, $5, $7}'

echo
echo "--- 9. Firewall rules ---"
ufw status verbose

echo
echo "--- 10. Live DNS tests from the VAIO ---"
if command -v dig >/dev/null 2>&1; then
  IFACE="$(ip route show default | awk '{print $5; exit}')"
  IP="$(ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)"
  [ -z "$IP" ] && IP="$(hostname -I | awk '{print $1}')"
  echo "google.com via $IP:      $(dig @"$IP" google.com +short +time=3 +tries=1 | head -1)"
  echo "doubleclick.net via $IP: $(dig @"$IP" doubleclick.net +short +time=3 +tries=1 | head -1)  (0.0.0.0 means blocked)"
else
  echo "dig not installed (sudo apt install -y dnsutils)"
fi

echo
echo "===== End of report ====="
echo "Next, from Windows PowerShell, run these and paste them too:"
echo "  ipconfig /all"
echo "  nslookup doubleclick.net"
