#!/usr/bin/env bash
# idle-power.sh - lowers the VAIO's idle power use, with your permission at each step.
#
#   sudo bash idle-power.sh          show current state, then offer each change (y/N)
#   sudo bash idle-power.sh --undo   put everything back
#
# What it will NEVER touch: Ethernet, SSH, the firewall, Pi-hole, Docker, the CPU
# governor, PCIe link power (ASPM), disk power settings, or sleep/suspend.
# Those can cause dropped connections or a server that stops answering.
#
# Changes are saved as a small boot service, so they survive a reboot.
# Measure with a wattmeter before and after, and keep only what helps.

if [ "$EUID" -ne 0 ]; then
  echo "Run with sudo:  sudo bash $0"
  exit 1
fi

SCRIPT=/usr/local/sbin/idle-power-apply.sh
UNIT=/etc/systemd/system/idle-power.service

ask() { read -r -p "$1 (y/N) " ANS; [ "$ANS" = "y" ] || [ "$ANS" = "Y" ]; }

##############################################################################
if [ "$1" = "--undo" ]; then
  echo "Undoing idle power changes..."
  systemctl disable --now idle-power.service 2>/dev/null
  rm -f "$UNIT" "$SCRIPT"
  systemctl daemon-reload
  command -v rfkill >/dev/null && { rfkill unblock wifi; rfkill unblock bluetooth; }
  setterm --blank 0 --powerdown 0 < /dev/tty1 > /dev/tty1 2>/dev/null || true
  for d in /sys/bus/pci/devices/*; do
    [ "$(cat "$d/vendor" 2>/dev/null)" = "0x1002" ] && echo on > "$d/power/control" 2>/dev/null
  done
  for b in /sys/class/power_supply/BAT*; do
    [ -e "$b/charge_control_end_threshold" ] && echo 100 > "$b/charge_control_end_threshold" 2>/dev/null
  done
  [ -w /sys/module/snd_hda_intel/parameters/power_save ] && echo 0 > /sys/module/snd_hda_intel/parameters/power_save
  echo "Done. Everything is back to the defaults. Reboot to be certain."
  exit 0
fi

##############################################################################
echo "=== Current state ==="
echo "Console blank timeout: $(cat /sys/module/kernel/parameters/consoleblank 2>/dev/null) s (0 = never)"
command -v rfkill >/dev/null && { echo "Radios:"; rfkill list 2>/dev/null | sed 's/^/  /'; }
for d in /sys/bus/pci/devices/*; do
  if [ "$(cat "$d/vendor" 2>/dev/null)" = "0x1002" ]; then
    echo "AMD graphics $(basename "$d"): runtime power control=$(cat "$d/power/control" 2>/dev/null), status=$(cat "$d/power/runtime_status" 2>/dev/null)"
  fi
done
for b in /sys/class/power_supply/BAT*; do
  [ -d "$b" ] && echo "Battery: $(cat "$b/capacity")%, limit setting available: $([ -e "$b/charge_control_end_threshold" ] && echo yes || echo no)"
done
echo

CMDS=""
add() { CMDS="$CMDS
$1"; }

echo "=== Offer 1: turn the screen off when idle ==="
echo "Blanks the console after 1 minute. Any key wakes it. Safe: SSH is unaffected."
if ask "Apply?"; then
  add "setterm --blank 1 --powerdown 1 --term linux < /dev/tty1 > /dev/tty1 2>/dev/null || true"
fi

echo
echo "=== Offer 2: switch off Wi-Fi and Bluetooth radios ==="
echo "You are on Ethernet, so the Wi-Fi card does nothing but draw power."
echo "Reversible with --undo. Do NOT do this if you want Wi-Fi as a fallback."
if command -v rfkill >/dev/null && ask "Apply?"; then
  add "rfkill block wifi"
  add "rfkill block bluetooth"
fi

echo
echo "=== Offer 3: audio chip power saving ==="
echo "A server has no use for sound. Harmless."
if [ -w /sys/module/snd_hda_intel/parameters/power_save ] && ask "Apply?"; then
  add "[ -w /sys/module/snd_hda_intel/parameters/power_save ] && echo 1 > /sys/module/snd_hda_intel/parameters/power_save"
fi

echo
echo "=== Offer 4: let the idle AMD graphics card sleep ==="
echo "Your radeon driver is blacklisted, so the card may sit fully powered."
echo "This asks the kernel to put it into a low-power state. It might save nothing,"
echo "and on some laptops it can cause a hang. Try it only if you can reach the keyboard."
echo "The BIOS option to disable the discrete GPU is the better fix."
if ask "Try it?"; then
  for d in /sys/bus/pci/devices/*; do
    if [ "$(cat "$d/vendor" 2>/dev/null)" = "0x1002" ]; then
      add "[ -w \"$d/power/control\" ] && echo auto > \"$d/power/control\""
    fi
  done
fi

echo
echo "=== Offer 5: limit battery charge to 80% ==="
echo "Protects an always-plugged-in battery. Trade-off: less backup time in a power cut."
BATOK=0
for b in /sys/class/power_supply/BAT*; do [ -e "$b/charge_control_end_threshold" ] && BATOK=1; done
if [ "$BATOK" -eq 1 ]; then
  if ask "Apply?"; then
    for b in /sys/class/power_supply/BAT*; do
      [ -e "$b/charge_control_end_threshold" ] && add "[ -w \"$b/charge_control_end_threshold\" ] && echo 80 > \"$b/charge_control_end_threshold\""
    done
  fi
else
  echo "Not supported on this laptop. Skipping."
fi

if [ -z "$CMDS" ]; then
  echo
  echo "Nothing chosen. Nothing changed."
  exit 0
fi

##############################################################################
echo
echo "=== Applying ==="
{
  echo "#!/usr/bin/env bash"
  echo "# Written by idle-power.sh. Remove everything with: sudo bash idle-power.sh --undo"
  echo "$CMDS"
} > "$SCRIPT"
chmod 755 "$SCRIPT"

cat > "$UNIT" <<'EOF'
[Unit]
Description=Idle power saving settings
After=multi-user.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/idle-power-apply.sh

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable idle-power.service >/dev/null 2>&1
systemctl restart idle-power.service

echo "Saved to $SCRIPT and enabled at boot."
echo
echo "=== New state ==="
echo "Console blank timeout: $(cat /sys/module/kernel/parameters/consoleblank 2>/dev/null) s"
command -v rfkill >/dev/null && rfkill list 2>/dev/null | sed 's/^/  /'
for d in /sys/bus/pci/devices/*; do
  [ "$(cat "$d/vendor" 2>/dev/null)" = "0x1002" ] && echo "AMD graphics: control=$(cat "$d/power/control"), status=$(cat "$d/power/runtime_status")"
done
echo
echo "Check the network still works:  ip -br a   and   ping -c 3 1.1.1.1"
echo "Then read your wattmeter and compare with your earlier number."
echo "To put everything back:  sudo bash $0 --undo"
