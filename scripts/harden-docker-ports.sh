#!/usr/bin/env bash
# harden-docker-ports.sh - stops your Docker apps answering on every network interface.
#
#   sudo bash harden-docker-ports.sh            DRY RUN: shows what it WOULD change. Changes nothing.
#   sudo bash harden-docker-ports.sh --apply    asks y/N for each stack, then changes it
#   sudo bash harden-docker-ports.sh --undo     puts the saved backups back
#
# THE PROBLEM: a compose line like  - "5001:5001"  publishes the port on ALL interfaces
# (home network, Tailscale, anything else), and Docker bypasses ufw, so your firewall
# rules do not limit it. Changing it to  - "192.168.1.22:5001:5001"  makes it answer
# only on your home-network address.
#
# SAFETY: before changing a file it saves a copy (compose.yaml.bak-DATE). After
# restarting the stack it checks every container came back. If one did not, it puts the
# old file back and restarts it, and tells you.
#
# SIDE EFFECT: those ports stop answering on the Tailscale address. If you want a
# service reachable over Tailscale, say no for that stack.
#
# It never touches Pi-hole, Tailscale or SSH, and never edits anything except the
# "ports:" lines of compose files that Docker is already running.

MODE="dry"
[ "$1" = "--apply" ] && MODE="apply"
[ "$1" = "--undo" ] && MODE="undo"

if [ "$EUID" -ne 0 ]; then
  echo "Run with sudo:  sudo bash $0 [--apply|--undo]"
  exit 1
fi
if ! command -v docker >/dev/null 2>&1; then
  echo "Docker is not installed."
  exit 1
fi

# Which compose command exists?
if docker compose version >/dev/null 2>&1; then
  DC="docker compose"
elif command -v docker-compose >/dev/null 2>&1; then
  DC="docker-compose"
else
  echo "Neither 'docker compose' nor 'docker-compose' was found."
  exit 1
fi

# The VAIO's home-network address (from the interface the default route uses)
IFACE="$(ip route show default | awk '{print $5; exit}')"
IP="$(ip -4 -o addr show dev "$IFACE" | awk '{print $4}' | cut -d/ -f1 | head -1)"
case "$IP" in
  192.168.*|10.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*) ;;
  *) echo "Could not find a home-network address (got: '$IP'). Stopping."; exit 1 ;;
esac
echo "Home-network address: $IP  (interface $IFACE)"
echo "Mode: $MODE"
echo

# Rewrite the ports: lines of a compose file read on stdin; print the result.
# Only list items inside a "ports:" block that look like HOST:CONTAINER[/proto] change.
# Lines that already name an address, and everything else, pass through untouched.
rewrite_ports() {
  perl -e '
    my $ip = shift; my $in = 0; my $pind = 0;
    while (<STDIN>) {
      if (/^(\s*)ports:\s*$/) { $in = 1; $pind = length($1); print; next; }
      if ($in) {
        if (/^\s*$/ || /^\s*#/) { print; next; }
        /^(\s*)/; my $ind = length($1);
        if ($ind <= $pind) { $in = 0; }
        else {
          s/^(\s*-\s*)(["\x27]?)(\d+:\d+(?:\/(?:tcp|udp))?)(["\x27]?)\s*$/$1$2$ip:$3$4\n/;
        }
      }
      print;
    }
  ' "$IP"
}

# Find every compose file Docker is running, from the labels Compose puts on containers.
declare -A CF_PROJECT CF_DIR
for c in $(docker ps -a --format '{{.Names}}'); do
  f="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "$c")"
  p="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$c")"
  d="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$c")"
  f="${f%%,*}"
  [ -z "$f" ] && continue
  CF_PROJECT["$f"]="$p"
  CF_DIR["$f"]="$d"
done

if [ "${#CF_PROJECT[@]}" -eq 0 ]; then
  echo "No compose-managed containers found."
  exit 0
fi

project_ok() {
  # every container of the project must be running
  local proj="$1" bad
  bad="$(docker ps -a --filter "label=com.docker.compose.project=$proj" --format '{{.Names}} {{.State}}' | grep -v ' running$')"
  [ -z "$bad" ]
}

restart_stack() {
  local file="$1" proj="${CF_PROJECT[$file]}" dir="${CF_DIR[$file]}"
  ( cd "$dir" && $DC -p "$proj" -f "$file" up -d ) >/dev/null 2>&1
}

##############################################################################
if [ "$MODE" = "undo" ]; then
  for f in "${!CF_PROJECT[@]}"; do
    bak="$(ls -1t "$f".bak-* 2>/dev/null | head -1)"
    if [ -n "$bak" ]; then
      echo "Restoring $f from $(basename "$bak")"
      cat "$bak" > "$f"
      restart_stack "$f"
      project_ok "${CF_PROJECT[$f]}" && echo "  [ OK ] ${CF_PROJECT[$f]} is running" || echo "  [FAIL] ${CF_PROJECT[$f]} is not fully running"
    fi
  done
  exit 0
fi

##############################################################################
CHANGED=0
for f in "${!CF_PROJECT[@]}"; do
  proj="${CF_PROJECT[$f]}"
  echo "=== $proj  ($f) ==="
  if [ ! -f "$f" ]; then echo "  File not found, skipping."; echo; continue; fi
  if grep -qE '^\s*(published|target):' "$f"; then
    echo "  Uses the long ports syntax. This script does not edit that. Skipping."; echo; continue
  fi

  NEW="$(mktemp)"
  rewrite_ports < "$f" > "$NEW"
  if cmp -s "$f" "$NEW"; then
    echo "  Nothing to change (no unbound ports, or already limited)."
    rm -f "$NEW"; echo; continue
  fi

  echo "  This is what would change:"
  diff -u "$f" "$NEW" | tail -n +3 | sed 's/^/    /'

  if [ "$MODE" = "dry" ]; then
    rm -f "$NEW"; echo; continue
  fi

  read -r -p "  Apply this to '$proj'? (y/N) " ANS
  if [ "$ANS" != "y" ] && [ "$ANS" != "Y" ]; then
    echo "  Skipped."; rm -f "$NEW"; echo; continue
  fi

  BAK="$f.bak-$(date +%Y%m%d-%H%M)"
  cp -p "$f" "$BAK" && echo "  Backup saved: $BAK"
  cat "$NEW" > "$f"
  rm -f "$NEW"

  restart_stack "$f"
  sleep 8
  if project_ok "$proj"; then
    echo "  [ OK ] All containers of '$proj' are running."
    CHANGED=$((CHANGED + 1))
  else
    echo "  [FAIL] Something did not come back. Putting the old file back."
    cat "$BAK" > "$f"
    restart_stack "$f"
    project_ok "$proj" && echo "  Old settings restored and running." || echo "  Still not running. Check:  docker ps -a   and   docker logs <name>"
  fi
  echo
done

if [ "$MODE" = "dry" ]; then
  echo "Dry run only. Nothing was changed."
  echo "To apply, run:  sudo bash $0 --apply"
  exit 0
fi

echo "=== Where Docker ports listen now ==="
ss -H -tlpn 2>/dev/null | grep docker-proxy | awk '{print "  " $4}' | sort -u
echo
echo "Anything showing 0.0.0.0 or [::] is still open on every interface."
echo "Stacks changed: $CHANGED. Now open each page from your PC to check it still loads."
echo "To go back:  sudo bash $0 --undo"
