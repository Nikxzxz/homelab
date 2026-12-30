#!/usr/bin/env bash
# diagnose-and-fix.sh - finds out what went wrong on the VAIO, then offers fixes.
# Run on the VAIO with:  sudo bash diagnose-and-fix.sh
#
# PART 1 (diagnose) only reads. It changes nothing.
# PART 2 (fix) changes ONE thing, and only if you type y. It backs up first.
# Things on the router, the cable and your devices cannot be fixed by a script,
# so the end of the report lists those as a checklist.

if [ "$EUID" -ne 0 ]; then
  echo "Run with sudo:  sudo bash $0"
  exit 1
fi

USER_NAME="${SUDO_USER:-niko}"
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"
LAN="192.168.1."
MY_KEY="SHA256:TwcDDUoVs5vfq9wUeihkMheQ+UOqPwS3OhN/ajZZcko"
REPORT="$USER_HOME/diagnose-$(date +%F-%H%M).txt"
: > "$REPORT"
chown "$USER_NAME" "$REPORT" 2>/dev/null

say()  { echo "$@" | tee -a "$REPORT"; }
find_ok()   { say "[ OK ] $1"; }
find_look() { say "[LOOK] $1"; PROBLEMS=$((PROBLEMS + 1)); }
PROBLEMS=0

ETH="$(ls /sys/class/net | grep -E '^en' | head -1)"

say "Diagnosis for $(hostname), $(date)"
say "Ethernet interface: ${ETH:-none found}"
say "Uptime: $(uptime -p)"
say

##############################################################################
say "=== PART 1: DIAGNOSE (read-only) ==="
say

# 1. Did the last restart look clean?
say "--- 1. How the previous boot ended ---"
if journalctl -b -1 -n 1 --no-pager >/dev/null 2>&1; then
  END="$(journalctl -b -1 -n 40 --no-pager 2>/dev/null)"
  if echo "$END" | grep -qiE 'Reached target.*(Power-Off|Reboot|Shutdown)|Shutting down|systemd-shutdown|Stopped target'; then
    find_ok "Previous boot ended with a normal shutdown sequence"
  else
    find_look "Previous boot's log just stops, with no shutdown sequence. That points to a power cut or crash."
  fi
else
  say "       No previous-boot log is stored, so this can't be checked."
  say "       (Fix: make logs persistent with:  sudo mkdir -p /var/log/journal)"
fi

# 2. Ethernet link drops
say
say "--- 2. Ethernet link drops since this boot ---"
DROPS="$(journalctl -k -b 2>/dev/null | grep -c "${ETH:-enp}.*Link is Down" || true)"
say "       Link-down events: $DROPS"
if [ "$DROPS" -gt 1 ]; then
  find_look "The cable link dropped $DROPS times. Reseat the cable or try another cable or router port."
else
  find_ok "No repeated Ethernet link drops"
fi

# 3. DNS queries blocked from outside the home network
say
say "--- 3. DNS questions the firewall blocked (last 24h) ---"
BLOCKED="$(journalctl -k --since '24 hours ago' 2>/dev/null | grep 'UFW BLOCK' | grep -E 'DPT=53 ' | grep -v "SRC=${LAN//./\\.}" || true)"
if [ -n "$BLOCKED" ]; then
  NBLOCKED="$(printf '%s\n' "$BLOCKED" | grep -c 'UFW BLOCK')"
else
  NBLOCKED=0
fi
say "       Blocked DNS questions from non-home addresses: $NBLOCKED"
if [ "$NBLOCKED" -gt 0 ]; then
  say "       From (address, count):"
  printf '%s\n' "$BLOCKED" | grep -oE 'SRC=[0-9.]+' | sort | uniq -c | sed 's/^/         /' | tee -a "$REPORT"
  say "       First: $(printf '%s\n' "$BLOCKED" | head -1 | awk '{print $1, $2, $3}')"
  say "       Last:  $(printf '%s\n' "$BLOCKED" | tail -1 | awk '{print $1, $2, $3}')"
  find_look "This matches the router forwarding the house's DNS to the VAIO under its own internet address. Put the router DNS back to its old values."
else
  find_ok "No DNS questions blocked from outside your home network"
fi

# 4. Pi-hole state
say
say "--- 4. Pi-hole ---"
systemctl is-active --quiet pihole-FTL && find_ok "pihole-FTL is running" || find_look "pihole-FTL is NOT running"
DHCP="$(pihole-FTL --config dhcp.active 2>/dev/null)"
say "       Pi-hole DHCP server active: ${DHCP:-unknown}"
if [ "$DHCP" = "true" ]; then
  find_ok "Pi-hole DHCP is ON, by design: it hands out addresses and DNS for the house"
  say "       Note: the router home DHCP switch should be OFF, so the VAIO is the ONLY DHCP server. If it is down, devices lose their address when their lease runs out."
  say "       Pi-hole DHCP settings:"
  pihole-FTL --config dhcp 2>/dev/null | sed 's/^/         /' | tee -a "$REPORT"
else
  find_ok "Pi-hole is not acting as a DHCP server"
fi
say "       Upstream DNS: $(pihole-FTL --config dns.upstreams 2>/dev/null)"
say "       Listening mode: $(pihole-FTL --config dns.listeningMode 2>/dev/null)"
if command -v dig >/dev/null 2>&1 && [ -n "$ETH" ]; then
  IP="$(ip -4 -br a show "$ETH" | awk '{print $3}' | cut -d/ -f1)"
  A="$(dig @"$IP" google.com +short +time=3 +tries=1 | head -1)"
  B="$(dig @"$IP" doubleclick.net +short +time=3 +tries=1 | head -1)"
  [ -n "$A" ] && find_ok "Pi-hole resolves google.com ($A)" || find_look "Pi-hole did NOT resolve google.com"
  [ "$B" = "0.0.0.0" ] && find_ok "Pi-hole blocks doubleclick.net" || find_look "doubleclick.net was not blocked (got: ${B:-nothing})"
fi

# 5. Firewall rules
say
say "--- 5. Firewall rules ---"
ufw status numbered | sed 's/^/       /' | tee -a "$REPORT"
HAS_SSH=0
ufw status | grep -qE "^22/tcp.*ALLOW.*192\.168\.1\.0/24" && HAS_SSH=1
[ "$HAS_SSH" -eq 1 ] && find_ok "SSH is allowed from your home network" || find_look "No LAN-only SSH rule found. Do NOT change the firewall until this is fixed."
DHCP_RULES="$(ufw status | grep -cE '^67/udp' || true)"
if [ "$DHCP_RULES" -gt 0 ] && [ "$DHCP" = "true" ]; then
  find_ok "The 67/udp rule(s) are needed: Pi-hole is the DHCP server"
elif [ "$DHCP_RULES" -gt 0 ]; then
  find_look "Found $DHCP_RULES rule(s) opening DHCP (67/udp) to anywhere, but Pi-hole DHCP is off."
  say "       Commands that touched ufw today (shows who added them):"
  journalctl _COMM=sudo --since today 2>/dev/null | grep -i ufw | sed -E 's/^.*COMMAND=/         /' | tee -a "$REPORT"
else
  find_ok "No stray DHCP rules"
fi
if ufw status | grep -qE '^53 .*172\.18\.0\.0/16'; then
  say "       Note: a rule lets Docker's network (172.18.0.0/16) query DNS. Probably harmless; left alone."
fi

# 6. Who logged in
say
say "--- 6. SSH logins today ---"
ACC="$(journalctl -u ssh --since today 2>/dev/null | grep 'Accepted' || true)"
if [ -n "$ACC" ]; then
  printf '%s\n' "$ACC" | grep -oE 'Accepted [a-z]+ for [a-z]+ from [0-9a-f.:]+' | sort | uniq -c | sed 's/^/       /' | tee -a "$REPORT"
  if printf '%s\n' "$ACC" | grep -q 'Accepted password'; then
    find_look "A password login was accepted. Password login should be off."
  fi
  if printf '%s\n' "$ACC" | grep 'Accepted publickey' | grep -vq "$MY_KEY"; then
    find_look "A login used a key that is NOT your Windows key. Check ~/.ssh/authorized_keys."
  else
    find_ok "Every key login used your Windows key"
  fi
  if printf '%s\n' "$ACC" | grep -oE 'from [0-9.]+' | grep -qv "from ${LAN//./\\.}"; then
    find_look "A login came from outside your home network."
  fi
else
  say "       No accepted logins in the journal today."
fi

# 7. Network config sanity
say
say "--- 7. Network config ---"
DEF="$(ip route show default | awk '{print $5}' | head -1)"
say "       Default route goes out through: ${DEF:-nothing}"
[ "$DEF" = "$ETH" ] && find_ok "Internet goes out through Ethernet" || find_look "Default route is not on Ethernet"
grep -qE '^iface .* inet static' /etc/network/interfaces 2>/dev/null && find_ok "A static address is configured" || find_look "No static address found in /etc/network/interfaces"

say
say "Problems found: $PROBLEMS"
say

##############################################################################
say "=== PART 2: FIX ==="
say

FIXED=0
if [ "$DHCP_RULES" -gt 0 ] && [ "$DHCP" != "true" ]; then
  if [ "$HAS_SSH" -ne 1 ]; then
    say "Skipping the firewall fix: the SSH rule was not found, and removing rules could lock you out."
  else
    say "Fix A: remove the stray DHCP firewall rule(s) (67/udp)."
    say "       Pi-hole's DHCP is off, so nothing needs port 67."
    say "       Your SSH, Kuma and Pi-hole rules are NOT touched."
    read -r -p "Remove them? (y/N) " ANS
    if [ "$ANS" = "y" ] || [ "$ANS" = "Y" ]; then
      BK="$USER_HOME/ufw-backup-$(date +%F-%H%M)"
      mkdir -p "$BK" && cp /etc/ufw/user.rules /etc/ufw/user6.rules "$BK"/ && chown -R "$USER_NAME" "$BK"
      say "       Backed up the rules to $BK"
      # Delete matching 67/udp rules from highest rule number to lowest so indices don't shift
      mapfile -t NUMS < <(ufw status numbered | awk '/67\/udp/ {match($0, /^\[ *([0-9]+)\]/, a); if (a[1]) print a[1]}' | sort -rn)
      for n in "${NUMS[@]}"; do
        yes | ufw delete "$n" >/dev/null 2>&1
      done
      # Re-check that SSH is still allowed.
      if ufw status | grep -qE "^22/tcp.*ALLOW.*192\.168\.1\.0/24"; then
        say "[ OK ] SSH rule still present."
        if ufw status | grep -qE '^67/udp'; then
          say "[LOOK] A 67/udp rule is still listed. Run: sudo ufw status numbered"
        else
          say "[ OK ] DHCP rule(s) removed."
        fi
        FIXED=1
      else
        say "[FAIL] SSH rule missing after the change! Restoring the backup."
        cp "$BK"/user.rules "$BK"/user6.rules /etc/ufw/ && ufw reload >/dev/null 2>&1
        say "       Backup restored. Check:  sudo ufw status numbered"
      fi
    else
      say "       Skipped."
    fi
  fi
else
  say "No automatic fixes were needed or safe to do."
  if [ "$DHCP" = "true" ]; then
    say "Pi-hole DHCP is on and the router home DHCP is meant to be OFF. This script will not"
    say "turn Pi-hole DHCP off: switch the router home DHCP ON first, or devices get no address."
  fi
fi

##############################################################################
say
say "=== WHAT A SCRIPT CANNOT FIX (your checklist) ==="
if [ "$DHCP" = "true" ]; then
say "[ ] Router: Settings > LAN. The HOME network DHCP Server switch should be OFF (Pi-hole does it)."
say "[ ] README: write the VAIO-is-down plan. Recovery = switch the router home DHCP back ON."
say "[ ] Consider a longer Pi-hole lease (for example 7 days) so a short outage is survivable."
say "[ ] Know how to set a static address on your PC (for example 192.168.1.50, gateway 192.168.1.1)."
else
say "[ ] Router: Internet > DNS must be 45.90.28.118 and 45.90.30.118 (the old values),"
say "    not the VAIO's address. Whole-house DNS through the Gigabox breaks the firewall rule."
say "[ ] Router: Settings/LAN DHCP page - note the address range and DNS it hands out,"
say "    and whether you changed it. Send a screenshot before turning Pi-hole DHCP off."
say "[ ] Cable: push the Ethernet plug in at both ends, or try another cable or router port."
say "[ ] Devices: set DNS by hand on one device at a time to ${IP:-the VAIO address}."
say "[ ] Router: reserve the VAIO's Ethernet MAC ($(cat /sys/class/net/${ETH}/address 2>/dev/null)) if you can find the setting."
fi
say "[ ] If 'previous boot' looked like a power cut: check the charger and battery."
say
say "Report saved to: $REPORT"
say "Paste the output back so it can be read and turned into your README notes."
say "Before pasting, read it once. It includes IP addresses (fine) but no passwords."
