#!/usr/bin/env bash
set -Eeuo pipefail

# Akash disposable gaming box bootstrap
# Ubuntu 24.04 + NVIDIA GPU passthrough
# Builds: fake 1080p60 display -> Xorg -> XFCE -> Sunshine/NVENC
#
# Run as root:
#   bash bootstrap-akash-gaming.sh
#
# Assumes the Akash workload already exposes the ports you intend to use.

export DEBIAN_FRONTEND=noninteractive
LOG=/var/log/akash-gaming-bootstrap.log
exec > >(tee -a "$LOG") 2>&1

say() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
die() { printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "Run this script as root."

say "Checking NVIDIA passthrough"
command -v nvidia-smi >/dev/null || die "nvidia-smi is missing."
nvidia-smi || die "NVIDIA GPU is not usable."
[[ -e /dev/nvidiactl ]] || die "/dev/nvidiactl is missing."
[[ -d /dev/dri ]] || die "/dev/dri is missing."

GPU_PCI_HEX="$(nvidia-smi --query-gpu=pci.bus_id --format=csv,noheader | head -1 | tr -d ' ')"
[[ -n "$GPU_PCI_HEX" ]] || die "Could not determine NVIDIA PCI Bus ID."

# Convert e.g. 00000000:88:00.0 -> PCI:136:0:0 for Xorg.
BUS_HEX="$(printf '%s' "$GPU_PCI_HEX" | sed -E 's/.*:([0-9A-Fa-f]{2}):([0-9A-Fa-f]{2})\.([0-9]+)$/\1/')"
DEV_HEX="$(printf '%s' "$GPU_PCI_HEX" | sed -E 's/.*:([0-9A-Fa-f]{2}):([0-9A-Fa-f]{2})\.([0-9]+)$/\2/')"
FUNC_DEC="$(printf '%s' "$GPU_PCI_HEX" | sed -E 's/.*:([0-9A-Fa-f]{2}):([0-9A-Fa-f]{2})\.([0-9]+)$/\3/')"
BUS_DEC=$((16#$BUS_HEX))
DEV_DEC=$((16#$DEV_HEX))
XORG_BUSID="PCI:${BUS_DEC}:${DEV_DEC}:${FUNC_DEC}"
echo "GPU PCI: $GPU_PCI_HEX -> Xorg BusID: $XORG_BUSID"

say "Enabling i386 and installing desktop/graphics dependencies"
dpkg --add-architecture i386
apt-get update
apt-get install -y \
  xorg xfce4 xfce4-terminal dbus-x11 \
  mesa-utils vulkan-tools \
  libvulkan1 libvulkan1:i386 \
  curl wget unzip sudo ffmpeg python3 edid-decode read-edid \
  ca-certificates

say "Installing Sunshine from LizardByte stable repository"
curl -1sLf 'https://dl.cloudsmith.io/public/lizardbyte/stable/cfg/setup/bash.deb.sh' | bash
apt-get update
apt-get install -y sunshine

say "Creating gamer user"
if ! id gamer >/dev/null 2>&1; then
  useradd -m -s /bin/bash gamer
fi
usermod -aG video,render,audio gamer || true
chown -R gamer:gamer /home/gamer

say "Generating a 1920x1080@60 EDID"
mkdir -p /etc/X11/xorg.conf.d
python3 - <<'PY'
e = bytearray(128)
e[0:8] = bytes.fromhex("00ffffffffffff00")
e[8:18] = bytes.fromhex("1234567800000000011e")
e[18] = 1
e[19] = 4
e[20] = 0x80
e[21] = 52
e[22] = 29
e[23] = 120
e[24] = 0x0a
e[35] = e[36] = e[37] = 0x01

# 1920x1080 @ 60 Hz, 148.5 MHz
e[54:72] = bytes.fromhex("023a801871382d40582c4500341d1100001e")

name = bytearray(18)
name[:5] = bytes.fromhex("000000fc00")
name[5:18] = b"Akash1080p\n  "
e[72:90] = name

e[90:108] = bytes.fromhex("000000fd00324b1e5311000a202020202020")
e[108:126] = bytes.fromhex("000000100000000000000000000000000000")
e[126] = 0
e[127] = (-sum(e[:127])) & 0xff

with open("/etc/X11/1080p.bin", "wb") as f:
    f.write(e)
PY

edid-decode /etc/X11/1080p.bin | grep -E '1920x1080|Checksum' || true

say "Writing NVIDIA headless Xorg configuration"
cat >/etc/X11/xorg.conf.d/10-nvidia-headless.conf <<EOF
Section "Device"
    Identifier "NVIDIA"
    Driver "nvidia"
    BusID "$XORG_BUSID"
    Option "AllowEmptyInitialConfiguration" "True"
    Option "ConnectedMonitor" "DFP-0"
    Option "CustomEDID" "DFP-0:/etc/X11/1080p.bin"
EndSection

Section "Screen"
    Identifier "Screen0"
    Device "NVIDIA"
    DefaultDepth 24
    Option "MetaModes" "DFP-0: 1920x1080_60 +0+0"
EndSection

Section "ServerLayout"
    Identifier "Layout0"
    Screen 0 "Screen0"
EndSection
EOF

say "Configuring Sunshine for X11 + NVENC"
mkdir -p /home/gamer/.config/sunshine
cat >/home/gamer/.config/sunshine/sunshine.conf <<'EOF'
capture = x11
encoder = nvenc
output_name = 0
EOF
chown -R gamer:gamer /home/gamer/.config

# For X11 capture we don't need Sunshine's KMS capability.
SUNSHINE_BIN="$(command -v sunshine)"
setcap -r "$(readlink -f "$SUNSHINE_BIN")" 2>/dev/null || true

say "Creating startup helper"
cat >/usr/local/bin/start-cloud-gaming <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

pkill sunshine 2>/dev/null || true
pkill -u gamer xfce4-session 2>/dev/null || true
pkill Xorg 2>/dev/null || true
sleep 2

mkdir -p /tmp/runtime-gamer
chown gamer:gamer /tmp/runtime-gamer
chmod 700 /tmp/runtime-gamer

Xorg :0 -noreset +extension GLX +extension RANDR +extension RENDER \
  >/tmp/xorg.log 2>&1 &
sleep 5

DISPLAY=:0 xrandr --listmonitors
DISPLAY=:0 xrandr --query | head -20

sudo -u gamer env \
  DISPLAY=:0 \
  DBUS_SESSION_BUS_ADDRESS= \
  dbus-run-session startxfce4 >/tmp/xfce.log 2>&1 &
sleep 5

sudo -u gamer env \
  HOME=/home/gamer \
  DISPLAY=:0 \
  XDG_RUNTIME_DIR=/tmp/runtime-gamer \
  sunshine >/tmp/sunshine.log 2>&1 &
sleep 5

echo
echo "----- Sunshine summary -----"
grep -E 'Screencasting|Streaming display|Found H\.264|Found HEVC|Found AV1|Fatal:|Error: Video failed' \
  /tmp/sunshine.log | tail -30 || true
EOF
chmod +x /usr/local/bin/start-cloud-gaming

say "Starting Xorg, XFCE and Sunshine"
/usr/local/bin/start-cloud-gaming

say "Validating GPU-backed OpenGL"
sudo -u gamer env DISPLAY=:0 glxinfo -B | \
  grep -E 'direct rendering|OpenGL vendor|OpenGL renderer' || true

say "Validating NVENC independently"
ffmpeg -hide_banner -loglevel error \
  -f lavfi -i testsrc2=size=1920x1080:rate=60 \
  -t 1 -c:v h264_nvenc -preset p4 -f null - \
  && echo "NVENC test: PASS" \
  || echo "NVENC test: FAIL"

echo
echo "============================================================"
echo "BOOTSTRAP COMPLETE"
echo "Logs:"
echo "  bootstrap : $LOG"
echo "  Xorg      : /tmp/xorg.log"
echo "  XFCE      : /tmp/xfce.log"
echo "  Sunshine  : /tmp/sunshine.log"
echo
echo "Restart the graphics stack anytime with:"
echo "  start-cloud-gaming"
echo "============================================================"
