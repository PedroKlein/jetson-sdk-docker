# Flash Jetson Orin Nano to NVMe from Arch Linux

A guide for flashing NVIDIA Jetson Orin Nano (JetPack 6.2 / L4T 36.4.3) directly to NVMe SSD using Docker on Arch Linux, without needing Ubuntu or an SD card.

## Why This Guide Exists

NVIDIA's SDK Manager only officially supports Ubuntu. On Arch Linux, the flashing tools fail because they depend on:

- **NFS kernel server** to transfer the rootfs to the Jetson during initrd flashing
- **Debian/Ubuntu utilities** (dpkg, apt-get) for BSP preparation
- **ext4 filesystem** for NFS export support

This guide uses a Docker container running Ubuntu 22.04 with carefully configured bind mounts and NFS to make it work on Arch Linux with any filesystem (btrfs, ext4, xfs, etc).

## Prerequisites

- Arch Linux host with Docker installed
- Jetson Orin Nano Developer Kit with NVMe SSD installed
- USB-C cable connecting Jetson to host
- NVIDIA Developer account (free, for SDK Manager login)
- ~60GB free disk space
- Internet connection

## Overview

```
Arch Host (btrfs/any fs)
  |
  |- ext4 loopback image (60GB) -- mounted at /home/<user>/jetson-workspace
  |    |
  |    |- bind-mounted into Docker as /home/jetson/nvidia
  |    |- NFS exports served by host's NFS daemon
  |
  |- Docker container (Ubuntu 22.04, --network host, --privileged)
  |    |
  |    |- SDK Manager downloads/flashes via NFS
  |    |- USB passthrough to Jetson in recovery mode
  |
  |- Jetson Orin Nano (USB recovery mode)
       |
       |- Boots initrd via USB
       |- Mounts rootfs via NFS from host
       |- Writes to NVMe SSD
```

## Step 1: Install Required Packages on Arch

```bash
sudo pacman -S docker nfs-utils

sudo systemctl enable --now docker
sudo usermod -aG docker $USER
# Log out and back in for group changes to take effect
```

## Step 2: Enable NFS on Arch Host

The Jetson's initrd flashing process requires NFS. Load the kernel modules and start the server:

```bash
sudo modprobe nfsd
sudo modprobe nfs
sudo systemctl enable --now nfs-server
```

Verify NFS is running:

```bash
rpcinfo -p | grep nfs
# Should show port 2049
```

## Step 3: Create ext4 Loopback Image

NFS cannot export directories on btrfs, overlay, or other non-ext4 filesystems. Create a dedicated ext4 image for the SDK workspace:

```bash
# Create a 60GB ext4 image (~5 minutes)
dd if=/dev/zero of=$HOME/jetson-workspace.img bs=1M count=60000 status=progress

# Format as ext4
mkfs.ext4 $HOME/jetson-workspace.img

# Mount it
mkdir -p $HOME/jetson-workspace
sudo mount -o loop $HOME/jetson-workspace.img $HOME/jetson-workspace
sudo chown $USER:$USER $HOME/jetson-workspace

# Verify it's ext4
df -T $HOME/jetson-workspace
# Must show "ext4"
```

## Step 4: Build Docker Image

Create the Dockerfile:

```bash
mkdir -p /tmp/jetson-docker && cat > /tmp/jetson-docker/Dockerfile << 'EOF'
FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y \
    wget curl python3 python3-pip sudo lsb-release \
    libusb-1.0-0 libusb-0.1-4 usbutils \
    libncurses5 libtinfo5 libc6-i386 \
    libx11-6 libxext6 libxrender1 libxtst6 libxi6 \
    libfreetype6 libfontconfig1 \
    libgtk-3-0 libcanberra-gtk3-0 \
    nfs-common nfs-kernel-server rpcbind \
    sshpass openssh-client \
    bzip2 qemu-user-static binfmt-support \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /jetson
CMD ["/bin/bash"]
EOF

docker build -t jetson-flash-env /tmp/jetson-docker/
```

## Step 5: Put Jetson in Recovery Mode

1. **Power OFF** the Jetson completely (remove power cable)
2. **Connect USB-C** cable from Jetson to your Arch host
3. **Short pins 9-10** on the J14 header with a jumper wire or paperclip
4. **Connect power** to the Jetson while keeping pins shorted
5. **Wait 3 seconds**, then remove the jumper

Verify the Jetson is detected:

```bash
lsusb | grep NVIDIA
# Expected: Bus XXX Device XXX: ID 0955:7523 NVIDIA Corp. APX
```

## Step 6: Fix USB Permissions

Allow Docker to access the USB device:

```bash
# Find bus/device numbers from lsusb output
# Example: Bus 001 Device 026
sudo chmod 666 /dev/bus/usb/001/026  # Replace with your actual numbers
```

For a permanent fix, create a udev rule:

```bash
echo 'SUBSYSTEM=="usb", ATTR{idVendor}=="0955", ATTR{idProduct}=="7523", MODE="0666"' \
  | sudo tee /etc/udev/rules.d/99-jetson.rules
sudo udevadm control --reload-rules
sudo udevadm trigger
```

## Step 7: Disable Firewall

The Jetson communicates over USB network (IPv6 fc00:1:1::/64) during flashing. Any firewall will block NFS traffic and cause `mount.nfs: Connection timed out`:

```bash
# If using UFW
sudo ufw disable

# If using nftables
sudo systemctl stop nftables

# If using iptables directly
sudo iptables-legacy -I INPUT -s fc00:1:1::/64 -j ACCEPT
sudo ip6tables-legacy -I INPUT -s fc00:1:1::/64 -j ACCEPT
```

> **Important:** Re-enable your firewall after flashing is complete.

## Step 8: Start Docker Container

```bash
xhost +local:docker

docker run -it --rm --privileged \
  -v /dev:/dev \
  -v /dev/bus/usb:/dev/bus/usb \
  -v $HOME/jetson-workspace:/home/jetson/nvidia \
  --network host \
  -e DISPLAY=$DISPLAY \
  -v /tmp/.X11-unix:/tmp/.X11-unix \
  --hostname jetson-flash \
  jetson-flash-env
```

Key flags explained:
- `--privileged`: Full device access for USB and NFS
- `-v $HOME/jetson-workspace:/home/jetson/nvidia`: Maps ext4 volume into container
- `--network host`: Container shares host network (required for NFS)
- `-e DISPLAY` + `-v /tmp/.X11-unix`: X11 forwarding for SDK Manager GUI

## Step 9: Configure Container

Inside the Docker container:

```bash
# Fix hostname resolution (prevents "unable to resolve host" warnings)
echo "127.0.0.1 jetson-flash" >> /etc/hosts

# Create a regular user (SDK Manager refuses to run as root)
useradd -m -u 1000 -s /bin/bash jetson
usermod -aG sudo jetson
echo "jetson:jetson" | chpasswd

# Fix home directory permissions
chown -R jetson:root /home/jetson

# Install SDK Manager
wget https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64/cuda-keyring_1.1-1_all.deb
dpkg -i cuda-keyring_1.1-1_all.deb
apt-get update
apt-get install -y sdkmanager

# Switch to regular user
su - jetson
export DISPLAY=:1
```

## Step 10: Configure NFS Exports on Arch Host

**This is critical.** Since Docker uses `--network host`, the host's NFS daemon serves exports. The SDK Manager workspace paths must be exported from the **host side**.

Open a **new terminal on your Arch host** and run:

```bash
# Create bind mount so container paths exist on host
sudo mkdir -p /home/jetson/nvidia
sudo mount --bind $HOME/jetson-workspace /home/jetson/nvidia
```

> **Note:** You must wait until Step 11 completes the SDK download before adding NFS exports,
> because the directories don't exist until SDK Manager creates them. See Step 12.

## Step 11: Run SDK Manager

Inside the container (as the `jetson` user):

```bash
sdkmanager
```

Configure SDK Manager:
1. **Login** with your NVIDIA Developer account
2. **Step 1 - Target Hardware:** Jetson Orin Nano 8GB Developer Kit
3. **Step 2 - JetPack Version:** 6.2
4. **Step 2 - Components:** Jetson Linux (skip DeepStream/GXF, install later if needed)
5. **Step 2 - OEM Configuration:** Runtime
6. **Step 2 - Storage Device:** NVMe
7. Accept licenses and continue

SDK Manager will download components (~30-60 minutes depending on internet speed).

## Step 12: Add NFS Exports Before Flash Starts

After SDK Manager finishes downloading and **before** (or when) the flash step starts, add NFS exports on your **Arch host**:

```bash
# Determine the exact SDK path (adjust JetPack version if different)
BASE="/home/jetson/nvidia/nvidia_sdk/JetPack_6.2.2_Linux_JETSON_ORIN_NANO_TARGETS/Linux_for_Tegra"

# Verify the directories exist
ls -d "$BASE/rootfs" "$BASE/tools/kernel_flash/images" "$BASE/tools/kernel_flash/tmp"

# Add NFS exports
sudo bash -c "cat >> /etc/exports << EOF
$BASE/rootfs *(rw,nohide,insecure,no_subtree_check,async,no_root_squash)
$BASE/tools/kernel_flash/images *(rw,nohide,insecure,no_subtree_check,async,no_root_squash)
$BASE/tools/kernel_flash/tmp *(rw,nohide,insecure,no_subtree_check,async,no_root_squash)
EOF"

# Apply exports
sudo exportfs -ra

# Verify all three are exported
showmount -e localhost
```

You should see all three directories in the export list.

## Step 13: Wait for Flash to Complete

The flash process takes 20-40 minutes. You'll see:

1. **Generating flash package** (~5 minutes)
2. **NFS export setup** (should succeed with our configuration)
3. **Jetson boots into initrd** ("Waiting for target to boot-up...")
4. **SSH connection established** ("SSH ready")
5. **NFS mount and flash** (rootfs written to NVMe)
6. **Flash complete**

> **Note:** The SDK Manager progress bar may freeze during flashing. Monitor the
> **Terminal** tab in SDK Manager for actual progress. Look for "Flash complete" or
> "Success" messages.

## Step 14: Post-Flash Setup

After the flash completes:

1. **Exit** the Docker container
2. **Remove** the recovery jumper from pins 9-10
3. **Disconnect** and **reconnect** power to the Jetson
4. **Connect** a display (HDMI/DisplayPort) and keyboard/mouse
5. **Complete** the Ubuntu OEM setup wizard on the Jetson

## Step 15: Verify Installation

On the Jetson after first boot:

```bash
# Check JetPack version
head -n 1 /etc/nv_tegra_release
# Expected: R36 (release), REVISION: 4.3

# Verify NVMe is root device
df -h /
# Expected: /dev/nvme0n1p1

# Install full JetPack (optional)
sudo apt update
sudo apt install -y nvidia-jetpack
```

## Step 16: Cleanup

On your Arch host:

```bash
# Re-enable firewall
sudo ufw enable  # or: sudo systemctl start nftables

# Remove NFS exports
sudo truncate -s 0 /etc/exports
sudo exportfs -ra

# Unmount bind mount
sudo umount /home/jetson/nvidia
sudo rmdir /home/jetson/nvidia /home/jetson

# Unmount ext4 image (or keep for future use)
sudo umount $HOME/jetson-workspace

# Optionally remove the ext4 image to free 60GB
# rm $HOME/jetson-workspace.img
```

## Troubleshooting

### "does not support NFS export"
Your SDK workspace is not on ext4. Verify with `df -T $HOME/jetson-workspace`. Must show `ext4`.

### "mount.nfs: Connection timed out"
Firewall is blocking NFS traffic. Disable UFW/nftables/iptables or add rules for the `fc00:1:1::/64` subnet.

### "NFS server is not running" / "no support in current kernel"
NFS kernel modules not loaded. Run `sudo modprobe nfsd && sudo systemctl restart nfs-server`.

### SDK Manager won't run as root
Create a regular user inside the container. SDK Manager refuses to run as root.

### USB device not visible in container
Fix permissions: `sudo chmod 666 /dev/bus/usb/XXX/YYY` (replace with actual bus/device from `lsusb`).

### "unable to resolve host jetson-flash"
Add `echo "127.0.0.1 jetson-flash" >> /etc/hosts` inside the container.

### showmount shows empty export list
Exports must be added on the **Arch host**, not inside the container. With `--network host`, the host's NFS daemon serves all exports.

### Progress bar stuck at 19% or 99%
Check the **Terminal** tab in SDK Manager for actual progress. The progress bar is unreliable. Look for "Flash complete" or "Success" in the logs.

### Flash hangs at "Waiting for target to boot-up"
Check USB cable and connection. Try a different USB port. Ensure Jetson is in recovery mode (`lsusb | grep 0955:7523`).

## What Doesn't Work on Arch Linux

| Method | Why It Fails |
|--------|-------------|
| JetsonHacks scripts | Require dpkg, apt-get (Ubuntu/Debian only) |
| Docker without ext4 | NFS can't export overlay/btrfs filesystems |
| QEMU/KVM USB passthrough | USB emulation unreliable for NVIDIA's flash protocol |
| VirtualBox USB passthrough | Same USB emulation issues as QEMU |
| Docker without host NFS | Container can't run its own NFS daemon (no systemd) |

## Architecture Notes

The initrd flashing process works as follows:

1. SDK Manager sends a minimal initrd to the Jetson via USB
2. The Jetson boots the initrd and establishes a USB network (fc00:1:1::/64)
3. The Jetson mounts the rootfs from the host via NFS over the USB network
4. The Jetson writes the rootfs to the NVMe SSD
5. The Jetson reboots into the installed system

This is why NFS, ext4, network access, and firewall configuration are all critical.
