#!/usr/bin/env bash
# backup-homelab.sh - backs up the things you could not easily rebuild, and tests the backup.
#
#   sudo bash backup-homelab.sh                 make a backup into ~/backups
#   sudo bash backup-homelab.sh --verify FILE   test-restore FILE into a temp folder and check it
#
# WHAT IT SAVES
#   - ~/homelab (your compose files and Kuma's data/ folder; not data-backup-v1)
#   - a Pi-hole export (Teleporter): settings, blocklists, DHCP leases
#   - key config files: network, SSH, firewall rules, lid and power settings
# WHAT IT NEVER SAVES: your SSH private keys.
#
# WARNING: the backup contains password hashes (Pi-hole, Kuma) and device names.
# Keep it private. Never put it in GitHub or a shared folder.
#
# Kuma is stopped for a few seconds while its database is copied, so the copy is
# consistent. It is started again automatically, even if something fails.

if [ "$EUID" -ne 0 ]; then
  echo "Run with sudo:  sudo bash $0"
  exit 1
fi

USER_NAME="${SUDO_USER:-niko}"
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"
DEST="$USER_HOME/backups"

##############################################################################
if [ "$1" = "--verify" ]; then
  FILE="$2"
  if [ -z "$FILE" ] || [ ! -f "$FILE" ]; then
    echo "Usage: sudo bash $0 --verify /path/to/homelab-backup-....tar.gz"
    exit 1
  fi
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  PASS=0
  FAIL=0
  ok()  { echo "[ OK ] $1"; PASS=$((PASS + 1)); }
  bad() { echo "[FAIL] $1"; FAIL=$((FAIL + 1)); }

  echo "Test-restoring $FILE into a temporary folder (nothing on the live system changes)..."
  if tar -tzf "$FILE" >/dev/null 2>&1; then ok "Archive can be read"; else bad "Archive is damaged"; fi
  tar -xzf "$FILE" -C "$TMP" 2>/dev/null
  echo "Files in the backup: $(find "$TMP" -type f | wc -l)"

  C="$TMP${USER_HOME}/homelab/uptime-kuma/docker-compose.yml"
  if [ -f "$C" ]; then ok "Compose file is in the backup"; else bad "Compose file missing"; fi
  if [ -f "$C" ] && cmp -s "$C" "$USER_HOME/homelab/uptime-kuma/docker-compose.yml"; then
    ok "Compose file matches the live one"
  else
    echo "[NOTE] Compose file differs from the live one (fine if you edited it since)."
  fi

  DB="$TMP${USER_HOME}/homelab/uptime-kuma/data/kuma.db"
  if [ -s "$DB" ]; then
    ok "Kuma database is present ($(du -h "$DB" | cut -f1))"
    if command -v sqlite3 >/dev/null 2>&1; then
      R="$(sqlite3 "$DB" 'PRAGMA integrity_check;' 2>&1)"
      [ "$R" = "ok" ] && ok "Kuma database passes an integrity check" || bad "Kuma database integrity check said: $R"
    else
      echo "[NOTE] sqlite3 is not installed, so the database was not integrity-checked."
    fi
  else
    bad "Kuma database missing or empty"
  fi

  if ls "$TMP"/pi-hole*teleporter*.zip >/dev/null 2>&1; then
    ok "Pi-hole export is in the backup"
  else
    bad "No Pi-hole export in the backup"
  fi
  [ -f "$TMP/etc/ssh/sshd_config" ] && ok "SSH config saved" || bad "SSH config missing"
  [ -f "$TMP/etc/ufw/user.rules" ] && ok "Firewall rules saved" || bad "Firewall rules missing"

  echo
  echo "Passed: $PASS   Failed: $FAIL"
  echo "A real restore test would also start Kuma from the restored data on another port."
  exit 0
fi

##############################################################################
mkdir -p "$DEST"
chown "$USER_NAME" "$DEST"
chmod 700 "$DEST"
OUT="$DEST/homelab-backup-$(date +%F-%H%M).tar.gz"
TMP="$(mktemp -d)"

KUMA_WAS_RUNNING=0
restart_kuma() {
  if [ "$KUMA_WAS_RUNNING" -eq 1 ]; then
    docker start uptime-kuma >/dev/null 2>&1 && echo "Kuma started again."
  fi
}
trap 'restart_kuma; rm -rf "$TMP"' EXIT

echo "=== 1. Pi-hole export ==="
( cd "$TMP" && pihole-FTL --teleporter >/dev/null 2>&1 )
if ls "$TMP"/*.zip >/dev/null 2>&1; then
  echo "Created: $(ls "$TMP"/*.zip | xargs -n1 basename)"
else
  echo "[WARN] Could not create the Pi-hole export from the command line."
  echo "       Do it by hand: open http://192.168.1.22/admin, then Settings, Teleporter, Export."
fi

echo
echo "=== 2. Stop Kuma briefly ==="
if docker ps --format '{{.Names}}' | grep -qx uptime-kuma; then
  KUMA_WAS_RUNNING=1
  docker stop uptime-kuma >/dev/null && echo "Kuma stopped."
else
  echo "Kuma is not running, nothing to stop."
fi

echo
echo "=== 3. Build the archive ==="
# Only include paths that exist. Paths are stored without the leading slash.
PATHS=""
for p in \
  "$USER_HOME/homelab" \
  /etc/network/interfaces \
  /etc/ssh/sshd_config \
  /etc/systemd/logind.conf \
  /etc/apt/apt.conf.d/20auto-upgrades \
  /etc/modprobe.d/blacklist-radeon.conf \
  /etc/ufw/user.rules \
  /etc/ufw/user6.rules \
  /usr/local/sbin/idle-power-apply.sh \
  /etc/systemd/system/idle-power.service \
  "$USER_HOME/.ssh/authorized_keys"
do
  [ -e "$p" ] && PATHS="$PATHS ${p#/}"
done

if ls "$TMP"/*.zip >/dev/null 2>&1; then
  tar -czf "$OUT" --exclude="${USER_HOME#/}/homelab/data-backup-v1" -C / $PATHS -C "$TMP" $(cd "$TMP" && ls *.zip)
else
  tar -czf "$OUT" --exclude="${USER_HOME#/}/homelab/data-backup-v1" -C / $PATHS
fi
RC=$?

echo
echo "=== 4. Restart Kuma ==="
restart_kuma
KUMA_WAS_RUNNING=0

if [ "$RC" -ne 0 ]; then
  echo "[FAIL] Building the archive failed (exit code $RC)."
  exit 1
fi
chown "$USER_NAME" "$OUT"
chmod 600 "$OUT"

echo
echo "=== 5. Keep only the 7 newest backups ==="
ls -1t "$DEST"/homelab-backup-*.tar.gz 2>/dev/null | tail -n +8 | while read -r old; do
  echo "Removing old backup: $(basename "$old")"
  rm -f "$old"
done

echo
echo "[ OK ] Backup saved: $OUT ($(du -h "$OUT" | cut -f1))"
echo
echo "NEXT:"
echo "  1. Test it:       sudo bash $0 --verify $OUT"
echo "  2. Copy it to your PC (run in Windows PowerShell, not here):"
echo "       scp niko@192.168.1.22:$OUT ."
echo "  A backup that only lives on the VAIO is lost if the VAIO's drive dies."
