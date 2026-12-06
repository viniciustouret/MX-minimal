FROM debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    debootstrap \
    dosfstools \
    gnupg \
    grub-efi-amd64-bin \
    grub-pc-bin \
    grub-common \
    grub2-common \
    isolinux \
    mtools \
    squashfs-tools \
    syslinux-common \
    xorriso \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /work
