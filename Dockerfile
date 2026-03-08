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
