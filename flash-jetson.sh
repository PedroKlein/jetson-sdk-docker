#!/bin/bash
# Flash Jetson Orin Nano to NVMe from Arch Linux
# This script automates the setup process described in README.md
#
# Usage: ./flash-jetson.sh
#
# Prerequisites:
#   - Docker installed and running
#   - NFS modules loaded (sudo modprobe nfsd)
#   - NFS server running (sudo systemctl start nfs-server)
#   - Jetson in recovery mode and connected via USB
#   - Firewall disabled or NFS ports open for fc00:1:1::/64

set -e

WORKSPACE="$HOME/jetson-workspace"
WORKSPACE_IMG="$HOME/jetson-workspace.img"
WORKSPACE_SIZE_MB=60000
DOCKER_IMAGE="jetson-flash-env"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "=== Jetson Orin Nano NVMe Flash Tool ==="
echo ""

# --- Preflight Checks ---

echo "[1/8] Checking prerequisites..."

# Docker
if ! command -v docker &>/dev/null; then
    echo "Error: Docker not installed. Run: sudo pacman -S docker"
    exit 1
fi
if ! docker info &>/dev/null; then
    echo "Error: Docker daemon not running. Run: sudo systemctl start docker"
    exit 1
fi

# NFS
if ! lsmod | grep -q nfsd; then
    echo "Error: NFS kernel module not loaded. Run: sudo modprobe nfsd"
    exit 1
fi
if ! rpcinfo -p 2>/dev/null | grep -q nfs; then
    echo "Error: NFS server not running. Run: sudo systemctl start nfs-server"
    exit 1
fi

# Jetson USB
if ! lsusb 2>/dev/null | grep -q "0955:7523"; then
    echo "Warning: Jetson not detected in recovery mode (0955:7523)"
    echo "Make sure Jetson is in recovery mode and connected via USB"
    echo ""
    read -p "Continue anyway? (y/N): " choice
    [[ "$choice" =~ ^[Yy]$ ]] || exit 1
else
    echo "  Jetson detected: $(lsusb | grep 0955:7523)"
fi

echo "  All prerequisites OK"
echo ""

# --- ext4 Workspace ---

echo "[2/8] Setting up ext4 workspace..."

if [ ! -f "$WORKSPACE_IMG" ]; then
    echo "  Creating ${WORKSPACE_SIZE_MB}MB ext4 image (this takes a few minutes)..."
    dd if=/dev/zero of="$WORKSPACE_IMG" bs=1M count=$WORKSPACE_SIZE_MB status=progress
    mkfs.ext4 "$WORKSPACE_IMG"
    echo "  ext4 image created"
else
    echo "  Using existing image: $WORKSPACE_IMG"
fi

mkdir -p "$WORKSPACE"
if ! mountpoint -q "$WORKSPACE" 2>/dev/null; then
    echo "  Mounting ext4 image..."
    sudo mount -o loop "$WORKSPACE_IMG" "$WORKSPACE"
    sudo chown "$USER:$USER" "$WORKSPACE"
fi

FS_TYPE=$(df -T "$WORKSPACE" | tail -1 | awk '{print $2}')
if [ "$FS_TYPE" != "ext4" ]; then
    echo "Error: Workspace is $FS_TYPE, must be ext4"
    exit 1
fi
echo "  Workspace ready: $WORKSPACE (ext4)"
echo ""

# --- Docker Image ---

echo "[3/8] Building Docker image..."
docker build -t "$DOCKER_IMAGE" "$SCRIPT_DIR" 2>&1 | tail -5
echo "  Docker image ready"
echo ""

# --- USB Permissions ---

echo "[4/8] Fixing USB permissions..."
JETSON_USB=$(lsusb | grep "0955:7523" | head -1)
if [ -n "$JETSON_USB" ]; then
    BUS=$(echo "$JETSON_USB" | awk '{print $2}')
    DEV=$(echo "$JETSON_USB" | awk '{print $4}' | tr -d ':')
    sudo chmod 666 "/dev/bus/usb/$BUS/$DEV"
    echo "  USB permissions fixed for Bus $BUS Device $DEV"
fi
echo ""

# --- Bind Mount ---

echo "[5/8] Creating bind mount for NFS..."
sudo mkdir -p /home/jetson/nvidia
if ! mountpoint -q /home/jetson/nvidia 2>/dev/null; then
    sudo mount --bind "$WORKSPACE" /home/jetson/nvidia
fi
echo "  Bind mount ready: /home/jetson/nvidia -> $WORKSPACE"
echo ""

# --- X11 ---

echo "[6/8] Setting up X11 forwarding..."
xhost +local:docker 2>/dev/null || true
echo "  X11 ready"
echo ""

# --- Firewall Warning ---

echo "[7/8] Checking firewall..."
if iptables-legacy -L -n 2>/dev/null | grep -q "policy DROP"; then
    echo ""
    echo "  WARNING: Firewall detected with DROP policy!"
    echo "  NFS traffic from the Jetson will be blocked."
    echo "  Run: sudo ufw disable"
    echo "  (Re-enable after flashing: sudo ufw enable)"
    echo ""
    read -p "  Continue anyway? (y/N): " choice
    [[ "$choice" =~ ^[Yy]$ ]] || exit 1
else
    echo "  No blocking firewall detected"
fi
echo ""

# --- Start Container ---

echo "[8/8] Starting Docker container..."
echo ""
echo "============================================"
echo "  INSIDE THE CONTAINER, RUN:"
echo "============================================"
echo ""
echo "  # Fix hostname"
echo "  echo '127.0.0.1 jetson-flash' >> /etc/hosts"
echo ""
echo "  # Create user (SDK Manager can't run as root)"
echo "  useradd -m -u 1000 -s /bin/bash jetson"
echo "  usermod -aG sudo jetson"
echo "  echo 'jetson:jetson' | chpasswd"
echo "  chown -R jetson:root /home/jetson"
echo ""
echo "  # Install SDK Manager"
echo "  wget https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64/cuda-keyring_1.1-1_all.deb"
echo "  dpkg -i cuda-keyring_1.1-1_all.deb"
echo "  apt-get update && apt-get install -y sdkmanager"
echo ""
echo "  # Switch to user and run SDK Manager"
echo "  su - jetson"
echo "  export DISPLAY=:1  # or :0"
echo "  sdkmanager"
echo ""
echo "============================================"
echo "  AFTER SDK DOWNLOADS, ON ARCH HOST RUN:"
echo "============================================"
echo ""
echo "  See README.md Step 12 for NFS export commands"
echo ""
echo "============================================"
echo ""
read -p "Press Enter to start the container..."

docker run -it --rm --privileged \
    -v /dev:/dev \
    -v /dev/bus/usb:/dev/bus/usb \
    -v "$WORKSPACE":/home/jetson/nvidia \
    --network host \
    -e DISPLAY="$DISPLAY" \
    -v /tmp/.X11-unix:/tmp/.X11-unix \
    --hostname jetson-flash \
    "$DOCKER_IMAGE"

echo ""
echo "Container exited."
echo ""
echo "If flashing completed successfully:"
echo "  1. Remove recovery jumper from Jetson pins 9-10"
echo "  2. Power cycle the Jetson"
echo "  3. Complete OEM setup on Jetson display"
echo ""
echo "Cleanup:"
echo "  sudo ufw enable              # Re-enable firewall"
echo "  sudo umount /home/jetson/nvidia"
echo "  sudo umount $WORKSPACE"
echo "  sudo truncate -s 0 /etc/exports && sudo exportfs -ra"
