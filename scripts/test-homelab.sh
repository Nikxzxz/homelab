#!/usr/bin/env bash
# test-homelab.sh - read-only test of the whole VAIO homelab.
# Run on the VAIO with:  sudo bash test-homelab.sh
# It only reads settings and runs lookups. It changes nothing.
#
# [ OK ]  = test passed
# [FAIL]  = something is wrong or not finished
# [WARN]  = not broken, but worth a look

if [ "$EUID" -ne 0 ]; then
  echo "Run with sudo:  sudo bash $0"
  exit 1
fi

USER_NAME="${SUDO_USER:-niko}"
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"
IFACE="$(ip route show default | awk '{print $5; exit}')"
SERVER_IP="$(ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1)"
[ -z "$SERVER_IP" ] && SERVER_IP="$(hostname -I | awk '{print $1}')"
PASS=0
FAIL=0
WARN=0

ok()   { echo "[ OK ] $1"; PASS=$((PASS + 1)); }
bad()  { echo "[FAIL] $1"; FAIL=$((FAIL + 1)); }
warn() { echo "[WARN] $1"; WARN=$((WARN + 1)); }

check() {
  local desc="$1"
  shift
  if "$@" >/dev/null 2>&1; then ok "$desc"; else bad "$desc"; fi
}

soft() {
  local desc="$1"
  shift
  if "$@" >/dev/null 2>&1; then ok "$desc"; else warn "$desc"; fi
}

echo "Testing $(hostname) at $SERVER_IP as user $USER_NAME"
echo

echo "== System =="
check "Debian 13 (trixie)" grep -q 'trixie' /etc/os-release
check "Disk usage under 90%" bash -c '[ "$(df --output=pcent / | tail -1 | tr -dc 0-9)" -lt 90 ]'
check "Real LAN address (not 127.x)" bash -c "echo \"$SERVER_IP\" | grep -qv '^127\.'"
soft  "Memory in use under 90%" bash -c '[ "$(free | awk "/Mem:/ {printf \"%d\", \$3/\$2*100}")" -lt 90 ]'
echo "       uptime: $(uptime -p)"
REBOOTS="$(last -x reboot 2>/dev/null | grep -c '^reboot' || true)"
echo "       boots recorded: $REBOOTS (many in a short time can mean power or hardware trouble)"
if last -x shutdown 2>/dev/null | head -1 | grep -q shutdown; then
  echo "       last clean shutdown: $(last -x shutdown | head -1 | awk '{print $5,$6,$7,$8}')"
fi

echo
echo "== GPU fix =="
check "radeon is blacklisted" grep -q '^blacklist radeon' /etc/modprobe.d/blacklist-radeon.conf
check "radeon driver is not loaded" bash -c '! lsmod | grep -q "^radeon"'
if grep -q 'nomodeset' /proc/cmdline; then
  echo "       nomodeset is active on this boot"
else
  echo "       nomodeset is NOT active (fine; the blacklist alone fixes the boot errors)"
fi

echo
echo "== Lid =="
check "HandleLidSwitch=ignore" grep -q '^HandleLidSwitch=ignore' /etc/systemd/logind.conf
check "HandleLidSwitchExternalPower=ignore" grep -q '^HandleLidSwitchExternalPower=ignore' /etc/systemd/logind.conf

echo
echo "== SSH =="
check "SSH service running" systemctl is-active --quiet ssh
check "Password login is off" bash -c 'sshd -T | grep -q "^passwordauthentication no"'
check "Key login is on" bash -c 'sshd -T | grep -q "^pubkeyauthentication yes"'
check "authorized_keys exists and is not empty" test -s "$USER_HOME/.ssh/authorized_keys"
check "authorized_keys permissions are 600" bash -c "[ \"\$(stat -c %a \"$USER_HOME/.ssh/authorized_keys\")\" = 600 ]"
soft  "Root login over SSH is not allowed with a password" bash -c 'sshd -T | grep -Eq "^permitrootlogin (no|prohibit-password)"'

echo
echo "== Firewall =="
check "ufw is active" bash -c 'ufw status | grep -q "Status: active"'
check "Incoming traffic denied by default" bash -c 'ufw status verbose | grep -q "deny (incoming)"'
check "ufw allows port 22" bash -c 'ufw status | grep -q "^22/tcp"'
check "ufw allows port 3001 (Kuma)" bash -c 'ufw status | grep -q "^3001/tcp"'
check "ufw allows port 53 (Pi-hole DNS)" bash -c 'ufw status | grep -q "^53 "'
check "ufw allows port 80 (Pi-hole web)" bash -c 'ufw status | grep -q "^80/tcp"'
echo "       Reminder: a rule for 22 should say 192.168.1.0/24, not Anywhere:"
ufw status | grep -E '^(22|53|80|443|3001)' | sed 's/^/         /'

echo
echo "== Updates =="
check "Daily package list refresh on" grep -q 'Update-Package-Lists "1"' /etc/apt/apt.conf.d/20auto-upgrades
check "Unattended upgrades on" grep -q 'Unattended-Upgrade "1"' /etc/apt/apt.conf.d/20auto-upgrades
check "apt-daily-upgrade timer scheduled" bash -c 'systemctl list-timers apt-daily-upgrade.timer | grep -q apt-daily-upgrade'
soft  "No reboot pending" bash -c '[ ! -f /var/run/reboot-required ]'

echo
echo "== Docker =="
check "$USER_NAME is in the docker group" bash -c "id -nG \"$USER_NAME\" | grep -qw docker"
check "Docker service running" systemctl is-active --quiet docker
check "uptime-kuma container is running" bash -c 'docker ps --format "{{.Names}}" | grep -qx uptime-kuma'
check "uptime-kuma uses the :2 image" bash -c 'docker inspect -f "{{.Config.Image}}" uptime-kuma | grep -q ":2"'
check "uptime-kuma is healthy" bash -c 'docker inspect -f "{{.State.Health.Status}}" uptime-kuma | grep -q healthy'
check "uptime-kuma restarts automatically" bash -c 'docker inspect -f "{{.HostConfig.RestartPolicy.Name}}" uptime-kuma | grep -q unless-stopped'
check "Kuma answers on port 3001" bash -c "curl -s -o /dev/null -w '%{http_code}' http://$SERVER_IP:3001 | grep -Eq '^(200|301|302)'"
EXITED="$(docker ps -a --filter status=exited --format '{{.Names}}' | tr '\n' ' ')"
if [ -n "$EXITED" ]; then
  warn "Stopped containers you could remove: $EXITED"
else
  ok "No leftover stopped containers"
fi

echo
echo "== Pi-hole =="
if command -v pihole >/dev/null 2>&1; then
  ok "Pi-hole is installed"
  check "pihole-FTL service running" systemctl is-active --quiet pihole-FTL
  check "Something is listening on port 53" bash -c 'ss -tuln | grep -q ":53 "'
  check "Pi-hole web page answers" bash -c 'curl -s -o /dev/null -w "%{http_code}" http://localhost/admin/ | grep -Eq "^(200|301|302)"'
  if command -v dig >/dev/null 2>&1; then
    check "Pi-hole resolves a normal site (google.com)" bash -c "dig @$SERVER_IP google.com +short +time=3 +tries=1 | grep -q ."
    check "Pi-hole blocks an ad domain (doubleclick.net)" bash -c "dig @$SERVER_IP doubleclick.net +time=3 +tries=1 | grep -Eq '0\.0\.0\.0|NXDOMAIN'"
  else
    warn "dig not installed, skipping DNS tests (sudo apt install -y dnsutils)"
  fi
  echo "       Pi-hole version: $(pihole version 2>/dev/null | head -1)"
else
  bad "Pi-hole is not installed"
fi
echo "       Next step: test from Windows with:  nslookup doubleclick.net $SERVER_IP"
echo "       (The firewall does not apply to tests run on the VAIO itself.)"

echo
echo "== Git and GitHub =="
check "~/homelab is a git repo" test -d "$USER_HOME/homelab/.git"
check ".gitignore exists" test -f "$USER_HOME/homelab/.gitignore"
check ".gitignore ignores data/" grep -q '^data/' "$USER_HOME/homelab/.gitignore"
check ".gitignore ignores .env" grep -q '^\.env' "$USER_HOME/homelab/.gitignore"
check "README.md exists" test -f "$USER_HOME/homelab/README.md"
if [ -d "$USER_HOME/homelab/.git" ]; then
  if sudo -u "$USER_NAME" git -C "$USER_HOME/homelab" remote -v 2>/dev/null | grep -q origin; then
    ok "GitHub remote is set"
  else
    warn "No GitHub remote yet"
  fi
  if [ -n "$(sudo -u "$USER_NAME" git -C "$USER_HOME/homelab" ls-files 2>/dev/null | grep -E '(^|/)data/|\.env$|id_ed25519|id_rsa')" ]; then
    bad "A secret or data file is tracked by git. Remove it before pushing."
  else
    ok "No data, .env or private keys tracked by git"
  fi
fi

echo
echo "=================================="
echo "Passed: $PASS   Failed: $FAIL   Warnings: $WARN"
if [ "$FAIL" -gt 0 ]; then
  echo "For each [FAIL], say what you think is wrong before asking for help."
fi
