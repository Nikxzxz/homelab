# Homelab: Debian 13 on a Sony VAIO

A small home server built on an old laptop to learn Linux administration, networking and security. It runs headless (no desktop) and is managed over SSH. It blocks ads for the whole house with Pi-hole, monitors itself with Uptime Kuma and Beszel, can be reached remotely through Tailscale, and is backed up with a tested script.

Everything here was installed, broken, debugged and fixed by hand. The "Problems I hit" section is the most useful part.

## What it runs

| Service | How it runs | What it does |
|---|---|---|
| Pi-hole v6 | Installed on the host | DNS ad blocking, and DHCP for the home network |
| Unbound | Installed on the host (`127.0.0.1:5335`) | Local DNS-over-TLS forwarder (Quad9 / Cloudflare on port 853) with DNSSEC validation, used as Pi-hole's upstream |
| Tailscale | Installed on the host | Private VPN for reaching the server from outside the house, without opening ports on the router |
| Uptime Kuma v2 | Docker Compose (`uptime-kuma/docker-compose.yml`) | Monitoring dashboard (router, the server, Pi-hole DNS) |
| Dockge | Docker Compose (`stacks/dockge/compose.yaml`, live at `/opt/dockge`) | Web page for managing compose stacks |
| Homepage | Docker Compose (`stacks/get-homepage/compose.yaml`, live at `/opt/stacks/get-homepage`) | Dashboard of my services |
| Beszel | Docker Compose (`stacks/beszel/compose.yaml`, live at `/opt/stacks/beszel`) | System monitoring (hub and agent) |
| Nginx Proxy Manager | Docker Compose (`stacks/nginx-proxy-manager/compose.yaml`, live at `/opt/stacks/nginx-proxy-manager`) | Reverse proxy. Runs on ports 8080 and 4443 because Pi-hole already uses 80 and 443 |
| PairDrop | Docker Compose (`stacks/pairdrop/compose.yaml`, live at `/opt/stacks/pairdrop`) | Local AirDrop-style file sharing between devices (port 3002) |
| Vaultwarden | Docker Compose (`stacks/vaultwarden/compose.yaml`, live at `/opt/stacks/vaultwarden`) | Self-hosted Bitwarden-compatible password vault (port 8222, served over HTTPS via `tailscale serve`, signups disabled) |

## Hardware and network

- Sony VAIO laptop, reused instead of buying new hardware
- Debian 13, minimal install: SSH server and standard utilities only
- Wired Ethernet with a static address set in `/etc/network/interfaces`. Wi-Fi is switched off, because DNS for the whole house should not depend on a wireless link.
- The ISP router's DHCP server for the home network is switched off. Pi-hole hands out addresses and tells devices to use Pi-hole for DNS. The guest network is separate and does not use Pi-hole.
- Pi-hole forwards to local Unbound (`127.0.0.1#5335`), which encrypts lookups via DNS-over-TLS to Quad9 and Cloudflare on port 853 with DNSSEC validation.
- Pi-hole also holds local `*.home` DNS records (`dash.home`, `drop.home`, `vault.home`, `pihole.home`, `kuma.home`, `beszel.home`, `dockge.home`, `npm.home`) pointing to the server.
- The router has no port mappings and its exposed-host (DMZ) feature is off, so nothing from the internet reaches the server directly.

## Remote access

I installed Tailscale on the server from its apt repository and signed in with `tailscale up`. My own devices share a private network (a tailnet), so I can reach the server from outside the house without port forwarding.

Tested: I opened the Kuma dashboard from my phone on mobile data, using the Tailscale address. That was before I bound the Docker apps to the home-network address (see Security), so those apps are no longer reachable over Tailscale. Services that run on the host, such as SSH, still are.

I do not publish my Tailscale addresses, tailnet name or device names.

## Security

- SSH key login only. Password login is disabled in `sshd_config`, and I tested that a password attempt is refused.
- Firewall (`ufw`): deny all incoming by default. SSH and Pi-hole (DNS and the admin page) are allowed from my home network only. Port 67/udp is open on the Ethernet port because Pi-hole serves DHCP.
- Docker bypasses `ufw` for published ports, so each app's port is bound to the server's home-network address in its compose file (for example `192.168.1.22:5001:5001`). After the change, `docker ps` showed no port on `0.0.0.0`.
- Dockge, Nginx Proxy Manager and Beszel require a login. Homepage has no login of its own, so I rely on it being reachable only from my home network.
- Dockge and Homepage mount the Docker socket (Homepage read-only). That is effectively root-level access to the server, so who can reach them matters.
- Tailscale adds its own firewall rules, and by default they accept traffic that arrives over the tailnet. So my `ufw` "home network only" rules do not limit devices on my tailnet for host services like SSH. Only my own devices are on it, and the Tailscale account sign-in is protected with 2-Step Verification on the Google account I sign in with.
- Automatic security updates with `unattended-upgrades`, confirmed with a dry run and the systemd timers. It does not reboot by itself, so I check for a pending reboot.
- Secrets stay out of the repo. `.gitignore` excludes `data/`, `.env`, `letsencrypt/`, `beszel_data/`, and backup archives, and I check `git ls-files` before every push.
- `scripts/diagnose-and-fix.sh` reads the logs for logins from unknown addresses or keys, failed SSH attempts, and traffic the firewall blocked.

## If the VAIO goes down

Because the VAIO is the only DHCP server on the home network, everything depends on it.

**What I would see:** websites stop loading although Wi-Fi shows connected, and new devices cannot join. Devices that already have an address keep it until their lease runs out (24 hours by default), but their DNS server is dead.

**What I would do:**
1. Check the VAIO: power, cable, lights.
2. If it cannot be fixed quickly, log in to the router at its LAN address and switch the home network's DHCP server on. If my PC has lost its address, set one by hand (for example `192.168.1.50`, mask `255.255.255.0`, gateway `192.168.1.1`).
3. For one device, setting DNS by hand to `1.1.1.1` gets it online straight away.
4. When the VAIO is back, switch the router's DHCP off again. Two DHCP servers on one network clash.

## Problems I hit

Each one: what I saw, the cause, the fix, what I learned.

**1. Boot flooded with `radeon` errors.**
The old `radeon` driver failed on the laptop's discrete AMD card, spamming the screen. Fixed by blacklisting it in `/etc/modprobe.d/` and rebuilding the initramfs. *Lesson:* a `sed` command I used to add `nomodeset` had a typo (`-` instead of `_`) and silently did nothing. The fix still worked because of the blacklist, but I only found out later by reading the shell history. Check that a command actually changed something.

**2. Locked out of my own login.**
Recovered by editing the boot entry in GRUB (`init=/bin/bash`), remounting the disk read-write and resetting the password. *Lesson:* anyone with physical access and no disk encryption can do this, so physical security matters.

**3. SSH was refused to `127.0.1.1`.**
`hostname -i` returned the loopback address, which only points back at the same machine. `hostname -I` gave the real LAN address. *Lesson:* loopback versus network addresses.

**4. Docker said "permission denied".**
I had added my user to the `docker` group, but group changes only apply to new login sessions. Logging out and back in fixed it. The server's own console kept the old session, so SSH worked while the console did not.

**5. Uptime Kuma warned it was outdated.**
I had pinned the `:1` image tag, which is no longer maintained. I backed up the data folder, changed the tag to `:2`, and ran `docker compose pull` then `up -d`. *Lesson:* `pull` only downloads an image. The container is not replaced until `up -d`, and the container ID changing is the proof. Data survived because it lives in a volume on the host.

**6. Whole-house DNS stopped working when I pointed the router at Pi-hole.**
Websites failed everywhere. The firewall log (`journalctl -k`, `UFW BLOCK` lines) showed DNS queries to port 53 being dropped. They arrived from the router's own internet address, not from a home address, and my rule only allowed my home network. The blocks stopped once devices got their DNS from Pi-hole directly through its DHCP, with the router's home DHCP switched off. *Lesson:* read the firewall logs before changing a network-wide setting.

**7. Wired link dropped several times, and the Ethernet port was down after install.**
Debian only configured the interface it was installed over, so Ethernet had to be added to `/etc/network/interfaces` by hand. The link also flapped several times soon after, and was stable afterwards (one drop in 16 hours). I did not isolate the cause; a loose cable or port is my best guess.

**8. Commands failing for dull reasons.**
Multi-line pastes splitting into broken commands, and running Linux commands in Windows PowerShell (or the reverse). *Lesson:* read the prompt before pressing Enter. `PS C:\...>` is Windows, `user@host:~$` is the server.

**9. New apps were open on every network interface.**
After adding Dockge, Homepage, Beszel and Nginx Proxy Manager, a script I wrote to inventory the server showed their ports listening on `0.0.0.0`, even though `ufw` had no rules for them. Docker edits the firewall itself, so `ufw` does not cover published ports. I bound each port to the server's home-network address in the compose files, using a script that backs up each file, restarts the stack, and rolls back if a container does not come back. *Lesson:* `ufw status` does not show what is really reachable. Check with `ss` or `docker ps`.

**10. Outbound port 53 DNS was intercepted upstream.**
After installing Unbound for recursive DNS, direct queries to root servers returned recursive answers (`ra` flag) and stripped DNSSEC keys, causing `SERVFAIL`. Port 853 was open, so switching Unbound to DNS-over-TLS (`forward-tls-upstream: yes` to Quad9 and Cloudflare) restored DNSSEC validation and encrypted all outgoing lookups.

## Power

I wrote `scripts/idle-power.sh` to apply low-risk idle settings with a prompt before each change, and an `--undo` option. Applied at boot by a small systemd service:

- Console screen blanking after 60 seconds
- Wi-Fi and Bluetooth switched off with `rfkill`
- Audio chip power saving
- Sony VAIO battery charge limit set to 80% (`/etc/tmpfiles.d/sony-battery-care.conf`)
- CPU Turbo Boost disabled (`/etc/tmpfiles.d/no-turbo.conf`) — dropped idle CPU temperature by ~11 C

What did **not** help: allowing the discrete AMD graphics card to runtime-suspend. Its status stayed `active`, so I removed that line instead of keeping a setting that does nothing. I did not measure wattage, so I make no claim about savings. Untested idea: the BIOS may allow disabling the discrete GPU, which is probably the largest remaining saving.

I deliberately did not use `powertop --auto-tune`, PCIe power saving or sleep. They can cause dropped links, and sleep would take DNS offline.

## Backups

`scripts/backup-homelab.sh` saves the compose files, the apps' data (stopping the containers for a few seconds so databases copy cleanly), a Pi-hole export (Teleporter), and key config files. It covers `~/homelab`, `/opt/stacks`, `/opt/dockge`, Unbound config, and Sony power/battery `tmpfiles.d` configs. Scheduled nightly at 04:00 via `/etc/cron.d/homelab-backup`. It never saves private SSH keys, and keeps the 7 newest archives. `--verify` unpacks an archive into a temporary folder and checks the contents, including a SQLite integrity check on Kuma's database. I copy backups to my PC, because a backup that only lives on the server is lost with the server.

Archives contain password hashes and keys, so they are never committed.

## Scripts

| Script | Purpose |
|---|---|
| `scripts/test-homelab.sh` | Read-only pass/fail check of the whole setup |
| `scripts/diagnose-and-fix.sh` | Finds network and firewall problems; offers one safe fix with a backup |
| `scripts/network-report.sh` | Read-only snapshot of interfaces, DNS and firewall, secrets masked |
| `scripts/inventory-check.sh` | Read-only list of everything added recently, compared with this README |
| `scripts/harden-docker-ports.sh` | Binds published Docker ports to the home-network address; dry run first, with backup and rollback |
| `scripts/idle-power.sh` | Optional idle power settings, with `--undo` |
| `scripts/backup-homelab.sh` | Backup and test-restore check |

All are run with `sudo bash <script>` on the server. Read a script before running it.

## What I would improve

- Run monitoring on a second machine. Kuma is on the VAIO, so it cannot alert me when the VAIO itself is down.
- Pin the `latest` image tags (Homepage, Beszel, Nginx Proxy Manager) so upgrades are deliberate.
- Reduce how much of the server Docker-socket apps can control.
- Re-test remote access from outside the house after the port changes, and decide how to reach the Docker apps over Tailscale.
- Do a full restore test: start a second Kuma on another port from a backup.
- Schedule backups and keep an encrypted copy somewhere off the premises.
- Lengthen the DHCP lease so a short outage is survivable.
- Measure idle power with a wattmeter before and after each change.
- Limit which tailnet devices can reach which ports (Tailscale access rules).

## Change log

- 2026-12-04: Installed Debian 13 headless, fixed the `radeon` boot errors, set up SSH keys, Docker and Uptime Kuma.
- 2026-12-05: Added the firewall and automatic updates. Installed Pi-hole and worked out the DNS and DHCP design after the whole-house outage.
- 2026-12-10: Added idle power settings.
- 2026-12-11: Added backups with a verify step.
- 2026-12-12: Added Tailscale for remote access, plus Dockge, Homepage, Beszel and Nginx Proxy Manager.
- 2026-12-18: Bound all published Docker ports to the home-network address, and extended the backup to cover `/opt/stacks` and `/opt/dockge`.
- 2026-12-30: Updated Debian kernel, Tailscale and Pi-hole v6.7; added Unbound with DNS-over-TLS (Quad9/Cloudflare) and DNSSEC; capped VAIO battery at 80% and disabled CPU Turbo Boost; cleaned unused Docker images; added PairDrop and Vaultwarden (tailnet-only HTTPS via `tailscale serve`, signups disabled); configured Homepage dashboard, `*.home` local DNS records, and nightly 04:00 backups (including Unbound and `tmpfiles.d` configs).

## How I built this

I used an AI assistant for guidance and to draft the scripts. I ran every command myself, read the output, and debugged what went wrong. The problems above are mine.

## License

MIT
