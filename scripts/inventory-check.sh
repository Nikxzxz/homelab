#!/usr/bin/env bash
# inventory-check.sh - finds what has been ADDED to the VAIO, and what is not documented yet.
# Run on the VAIO with:  sudo bash inventory-check.sh
# Look further back (default 14 days):  sudo DAYS=30 bash inventory-check.sh
#
# It changes NOTHING. It only reads. A report is saved in your home folder.
# [LOOK] means "be able to explain this", not "this is bad".
#
# Tailscale addresses and account names are hidden in the output.

if [ "$EUID" -ne 0 ]; then
  echo "Run with sudo:  sudo bash $0"
  exit 1
fi

USER_NAME="${SUDO_USER:-niko}"
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"
REPO="$USER_HOME/homelab"
README="$REPO/README.md"
DAYS="${DAYS:-14}"
SINCE="$(date -d "-$DAYS days" +%F)"
REPORT="$USER_HOME/inventory-$(date +%F-%H%M).txt"
exec > >(tee "$REPORT") 2>&1

LOOKS=0
FLAGS=""
look() { echo "[LOOK] $1"; LOOKS=$((LOOKS + 1)); FLAGS="$FLAGS
  - $1"; }
ok()   { echo "[ OK ] $1"; }

# README text with everything except letters and digits removed, so that
# "Uptime Kuma" in the README matches a container called uptime-kuma.
README_FLAT=""
[ -f "$README" ] && README_FLAT="$(tr 'A-Z' 'a-z' < "$README" | tr -cd 'a-z0-9')"
flat() { echo "$1" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9'; }
in_readme() {
  # in_readme word... -> succeeds if any word appears in the README
  [ -z "$README_FLAT" ] && return 1
  for w in "$@"; do
    f="$(flat "$w")"
    [ -n "$f" ] && echo "$README_FLAT" | grep -q "$f" && return 0
  done
  return 1
}

echo "Inventory of $(hostname), $(date)"
echo "Looking at changes from the last $DAYS days (since $SINCE)."
[ -f "$README" ] && echo "Comparing against: $README" || echo "No README found at $README, so nothing can be compared."
echo

##############################################################################
echo "== 1. Containers (running and stopped) =="
if command -v docker >/dev/null 2>&1; then
  NAMES="$(docker ps -a --format '{{.Names}}')"
  if [ -z "$NAMES" ]; then
    echo "  No containers."
  fi
  for c in $NAMES; do
    img="$(docker inspect -f '{{.Config.Image}}' "$c")"
    state="$(docker inspect -f '{{.State.Status}}' "$c")"
    created="$(docker inspect -f '{{.Created}}' "$c" | cut -c1-10)"
    proj="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$c")"
    wdir="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$c")"
    restart="$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$c")"
    priv="$(docker inspect -f '{{.HostConfig.Privileged}}' "$c")"
    netmode="$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$c")"
    mounts="$(docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' "$c")"
    ports="$(docker port "$c" 2>/dev/null | tr '\n' ' ')"
    tag="${img##*:}"
    [ "$tag" = "$img" ] && tag="latest"
    base="${img##*/}"; base="${base%%:*}"

    echo
    echo "  $c   ($state)"
    echo "     image:   $img    created: $created    restart: ${restart:-no}"
    [ -n "$proj" ] && echo "     compose: project '$proj' in ${wdir:-unknown}"
    [ -n "$ports" ] && echo "     ports:   $ports"

    if in_readme "$c" "$base"; then
      echo "     README:  mentioned"
    else
      look "Container '$c' is not mentioned in the README"
    fi
    [ "$tag" = "latest" ] && look "Container '$c' uses the unpinned tag 'latest' ($img)"
    case "$mounts" in
      *docker.sock*) look "Container '$c' can control Docker (mounts docker.sock). That is root-level access to the VAIO, so it needs a strong login." ;;
    esac
    [ "$priv" = "true" ] && look "Container '$c' runs privileged"
    [ "$netmode" = "host" ] && look "Container '$c' uses host networking, so all its ports are on the VAIO directly"
    case "$ports" in
      *"0.0.0.0:"*|*"[::]:"*|*":::"*) look "Container '$c' publishes ports on ALL interfaces. Docker bypasses ufw, so the firewall will not limit it." ;;
    esac
  done
else
  echo "  Docker is not installed."
fi

echo
echo "  Docker volumes:"
docker volume ls --format '     {{.Name}}' 2>/dev/null
echo "  Docker networks (besides the defaults):"
docker network ls --format '     {{.Name}}' 2>/dev/null | grep -vE '^     (bridge|host|none)$'

##############################################################################
echo
echo "== 2. Everything listening on the network =="
ss -H -tulpn 2>/dev/null | awk '{print "  " $1, $5, $7}' | sort -u
echo
for p in 80 443 8080 8443; do
  who="$(ss -H -tlpn 2>/dev/null | awk -v p=":$p" '$4 ~ p"$" {print $6}' | sort -u | tr '\n' ' ')"
  [ -n "$who" ] && echo "  Port $p is used by: $who"
done

##############################################################################
echo
echo "== 3. Compose files found on the machine =="
FOUND_OUTSIDE=0
while IFS= read -r f; do
  [ -z "$f" ] && continue
  echo "  $f   (changed $(date -r "$f" +%F))"
  case "$f" in
    "$REPO"/*) ;;
    *) FOUND_OUTSIDE=1; look "Compose file outside the repo: $f (not tracked in Git, and not backed up by backup-homelab.sh)" ;;
  esac
done < <(find "$USER_HOME" /opt /srv -maxdepth 5 -type f \( -name 'docker-compose.y*ml' -o -name 'compose.y*ml' \) -not -path '*/node_modules/*' 2>/dev/null | sort)
[ "$FOUND_OUTSIDE" -eq 0 ] && ok "All compose files are inside $REPO"

##############################################################################
echo
echo "== 4. Software installed in the last $DAYS days =="
echo "  apt commands (date, command):"
HIST="$(zcat -f /var/log/apt/history.log* 2>/dev/null | awk -v since="$SINCE" '/^Start-Date:/ {d=$2} /^Commandline:/ && d >= since {sub(/^Commandline: /, ""); print "     " d "  " $0}' | sort -u)"
[ -n "$HIST" ] && echo "$HIST" || echo "     none"
echo "  Extra package repositories:"
ls /etc/apt/sources.list.d/ 2>/dev/null | sed 's/^/     /'
echo "  Files added by hand to /usr/local and /opt:"
find /usr/local/bin /usr/local/sbin /opt -maxdepth 2 -mtime -"$DAYS" -not -path '/opt' 2>/dev/null | sed 's/^/     /'

##############################################################################
echo
echo "== 5. Services and scheduled jobs added recently =="
echo "  Services switched on in the last $DAYS days:"
find /etc/systemd/system -maxdepth 3 -type l -mtime -"$DAYS" 2>/dev/null | sed 's/^/     /'
echo "  Unit files written by hand:"
find /etc/systemd/system -maxdepth 1 -type f -name '*.service' -mtime -"$DAYS" 2>/dev/null | sed 's/^/     /'
echo "  Timers:"
systemctl list-timers --no-pager 2>/dev/null | awk 'NR>1 && NF>=6 {print "     " $(NF-1)}' | sort -u
echo "  Cron jobs:"
ls /etc/cron.d 2>/dev/null | sed 's/^/     /'
for u in $(cut -d: -f1 /etc/passwd); do
  crontab -l -u "$u" >/dev/null 2>&1 && look "User $u has a personal crontab (sudo crontab -l -u $u)"
done

##############################################################################
echo
echo "== 6. Tailscale =="
if command -v tailscale >/dev/null 2>&1; then
  echo "  Devices on the tailnet (addresses and account hidden):"
  tailscale status 2>/dev/null | awk 'NF>=4 {print "     " $2, $4, $5}'
  NDEV="$(tailscale status 2>/dev/null | awk 'NF>=4' | wc -l)"
  [ "$NDEV" -gt 2 ] && look "$NDEV devices on the tailnet. Check each one is yours."
  in_readme tailscale || look "Tailscale is installed but not in the README"
else
  echo "  Not installed."
fi

##############################################################################
echo
echo "== 7. Firewall =="
ufw status numbered 2>/dev/null | sed 's/^/  /'
echo "  ufw commands run with sudo in the last $DAYS days:"
journalctl _COMM=sudo --since "$DAYS days ago" 2>/dev/null | grep -i ' ufw ' | sed -E 's/^.*COMMAND=/     /' | sort -u
echo "  NOTE: ports published by Docker are NOT limited by these rules."

##############################################################################
echo
echo "== 8. Accounts with power =="
echo "  sudo group:    $(getent group sudo | cut -d: -f4)"
echo "  docker group:  $(getent group docker | cut -d: -f4)  (docker group = root-equivalent)"
echo "  Accounts that can log in: $(grep -E '/bin/(bash|sh|zsh)$' /etc/passwd | cut -d: -f1 | tr '\n' ' ')"

##############################################################################
echo
echo "== 9. Git (is everything recorded?) =="
if [ -d "$REPO/.git" ]; then
  CH="$(sudo -u "$USER_NAME" git -C "$REPO" status --short 2>/dev/null)"
  if [ -n "$CH" ]; then
    echo "$CH" | sed 's/^/     /'
    look "There are changes in $REPO that are not committed"
  else
    ok "Nothing uncommitted in $REPO"
  fi
  UNPUSHED="$(sudo -u "$USER_NAME" git -C "$REPO" log '@{u}..HEAD' --oneline 2>/dev/null)"
  [ -n "$UNPUSHED" ] && look "Commits not pushed to GitHub yet"
  BAD="$(sudo -u "$USER_NAME" git -C "$REPO" ls-files 2>/dev/null | grep -E '(^|/)data/|(^|/)\.env$|letsencrypt|id_ed25519|id_rsa|\.pem$|\.key$|\.tar\.gz$')"
  if [ -n "$BAD" ]; then
    echo "$BAD" | sed 's/^/     /'
    look "Files that look private are tracked by Git (see above)"
  else
    ok "No data, keys or archives are tracked by Git"
  fi
  sudo -u "$USER_NAME" git -C "$REPO" check-ignore -q letsencrypt/x 2>/dev/null || \
    echo "  NOTE: 'letsencrypt/' is not in .gitignore. If you added a reverse proxy, add it."
else
  echo "  $REPO is not a git repository."
fi

##############################################################################
echo
echo "== 10. Backups =="
LAST="$(ls -1t "$USER_HOME"/backups/homelab-backup-*.tar.gz 2>/dev/null | head -1)"
if [ -n "$LAST" ]; then
  AGE=$(( ( $(date +%s) - $(stat -c %Y "$LAST") ) / 86400 ))
  echo "  Newest backup: $(basename "$LAST") ($AGE days old)"
  [ "$AGE" -gt 7 ] && look "Your newest backup is $AGE days old, and things have been added since"
else
  look "No backups found in $USER_HOME/backups"
fi

##############################################################################
echo
echo "=================================="
echo "Items to look at: $LOOKS"
if [ "$LOOKS" -gt 0 ]; then
  echo "$FLAGS"
fi
echo
echo "NEXT: for everything you added, answer the five questions in your README:"
echo "  what / why / how I checked it / what could go wrong / how to undo it."
echo "Report saved to: $REPORT"
echo "Read it before pasting: it lists IP addresses on your home network (fine) but no passwords."
