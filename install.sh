#!/bin/bash
# install.sh — Copy eGPU management scripts, udev rules, and configs into place.
#
# Run as root: sudo ./install.sh
#
# What this does:
#   1. Copies scripts to /usr/local/bin/
#   2. Copies udev rules to /etc/udev/rules.d/
#   3. Copies modprobe blacklist to /etc/modprobe.d/
#   4. Optionally copies triggerhappy config (physical eject button)
#   5. Reloads udev rules
#
# After running, you still need to:
#   - Edit the udev rules for your dock name and TB route
#   - Edit script GPU PCI IDs if not using AMD Radeon RX 9070 XT
#   - Configure GRUB boot parameters (see README.md)
#   - Reboot

set -e

if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: Run as root (sudo ./install.sh)"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "Installing eGPU management toolkit..."

# Scripts
install -m 755 "$SCRIPT_DIR/scripts/egpu-connect.sh" /usr/local/bin/
install -m 755 "$SCRIPT_DIR/scripts/egpu-disconnect.sh" /usr/local/bin/
install -m 755 "$SCRIPT_DIR/scripts/egpu-safe-eject" /usr/local/bin/
install -m 755 "$SCRIPT_DIR/scripts/egpu-clear-iov-register.py" /usr/local/bin/
echo "  Installed scripts to /usr/local/bin/"

# udev rules
install -m 644 "$SCRIPT_DIR/udev/99-egpu-thunderbolt.rules" /etc/udev/rules.d/
echo "  Installed udev rules to /etc/udev/rules.d/"

# modprobe blacklist
install -m 644 "$SCRIPT_DIR/modprobe/blacklist-egpu.conf" /etc/modprobe.d/
echo "  Installed modprobe blacklist to /etc/modprobe.d/"

# triggerhappy (optional — only if thd is installed)
if command -v thd >/dev/null 2>&1; then
    mkdir -p /etc/triggerhappy/triggers.d
    install -m 644 "$SCRIPT_DIR/triggerhappy/egpu-eject.conf" /etc/triggerhappy/triggers.d/
    echo "  Installed triggerhappy config (physical eject button)"
else
    echo "  Skipped triggerhappy config (thd not installed)"
fi

# Reload udev
udevadm control --reload-rules
echo "  Reloaded udev rules"

echo ""
echo "Done! Before rebooting:"
echo "  1. Edit /etc/udev/rules.d/99-egpu-thunderbolt.rules for your dock"
echo "  2. Edit GPU PCI IDs in scripts if needed (default: 1002:7590 / 1002:ab40)"
echo "  3. Configure GRUB boot parameters (see README.md)"
echo "  4. Reboot"
