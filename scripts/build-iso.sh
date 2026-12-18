#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Load defaults, allowing environment variables to override
# shellcheck source=../config.env
source "${ROOT_DIR}/config.env"

BUILD_DIR="${ROOT_DIR}/build"
CHROOT_DIR="${BUILD_DIR}/chroot"
ISO_DIR="${BUILD_DIR}/iso"
OUT_DIR="${ROOT_DIR}/out"

BUILD_DATE="$(date +%Y%m%d)"
ISO_FILE="${OUT_DIR}/${ISO_NAME}-${ARCH}.iso"

log() {
    echo -e "\n\033[1;34m[mx-minimal]\033[0m $*"
}

cleanup() {
    for mnt in "${CHROOT_DIR}/dev/pts" "${CHROOT_DIR}/dev" "${CHROOT_DIR}/proc" "${CHROOT_DIR}/sys" "${CHROOT_DIR}/run"; do
        if mountpoint -q "$mnt" 2>/dev/null; then
            umount -lf "$mnt" 2>/dev/null || true
        fi
    done
}
trap cleanup EXIT

if [[ "$(id -u)" -ne 0 ]]; then
    echo "Error: build-iso.sh must run as root (inside the builder container)." >&2
    exit 1
fi

log "Preparing build directories..."
cleanup
rm -rf "${BUILD_DIR}"
mkdir -p "${CHROOT_DIR}" "${ISO_DIR}/live" "${ISO_DIR}/boot/grub" "${OUT_DIR}"

log "Step 1/7: Bootstrapping minimal Debian ${DEBIAN_SUITE} (${ARCH})..."
debootstrap \
    --arch="${ARCH}" \
    --variant=minbase \
    --include="ca-certificates,curl,gnupg,gpgv" \
    "${DEBIAN_SUITE}" \
    "${CHROOT_DIR}" \
    "${DEBIAN_MIRROR}"

log "Step 2/7: Mounting virtual filesystems into chroot..."
mount --bind /dev "${CHROOT_DIR}/dev"
mount --bind /dev/pts "${CHROOT_DIR}/dev/pts"
mount -t proc proc "${CHROOT_DIR}/proc"
mount --bind /sys "${CHROOT_DIR}/sys"
mount -t tmpfs tmpfs "${CHROOT_DIR}/run"
cp -L /etc/resolv.conf "${CHROOT_DIR}/etc/resolv.conf"

log "Step 3/7: Configuring Debian + MX Linux ${MX_VERSION} (${MX_CODENAME}) repositories and SysVinit pinning..."
cat > "${CHROOT_DIR}/etc/apt/sources.list" <<EOF
deb ${DEBIAN_MIRROR} ${DEBIAN_SUITE} main contrib non-free non-free-firmware
deb ${DEBIAN_MIRROR} ${DEBIAN_SUITE}-updates main contrib non-free non-free-firmware
deb ${DEBIAN_SECURITY_MIRROR} ${DEBIAN_SUITE}-security main contrib non-free non-free-firmware
EOF

# Prevent systemd-sysv from replacing sysvinit-core
cat > "${CHROOT_DIR}/etc/apt/preferences.d/00-no-systemd-sysv" <<EOF
Package: systemd-sysv
Pin: release *
Pin-Priority: -1
EOF

# Prevent services from starting during package installation in chroot
cat > "${CHROOT_DIR}/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
exit 101
EOF
chmod +x "${CHROOT_DIR}/usr/sbin/policy-rc.d"

# Fetch and install MX Linux archive keyring dynamically from mxrepo.com
log "Fetching ${MX_KEYRING_PKG} from ${MX_REPO_URL}..."
KEYRING_DIR_URL="${MX_REPO_URL}/pool/main/m/${MX_KEYRING_PKG}/"
KEYRING_DEB="$(curl -fsSL "${KEYRING_DIR_URL}" | grep -oE "${MX_KEYRING_PKG}_[^\"]+_all\.deb" | sort -V | tail -n 1 || true)"

if [[ -n "${KEYRING_DEB}" ]]; then
    log "Installing ${KEYRING_DEB}..."
    curl -fsSL "${KEYRING_DIR_URL}${KEYRING_DEB}" -o "${CHROOT_DIR}/tmp/${KEYRING_DEB}"
    chroot "${CHROOT_DIR}" dpkg -i "/tmp/${KEYRING_DEB}"
    rm -f "${CHROOT_DIR}/tmp/${KEYRING_DEB}"

    MX_KEYRING_FILE="$(ls -1 "${CHROOT_DIR}"/usr/share/keyrings/mx-*-archive-keyring.gpg 2>/dev/null | head -n 1 || true)"
    SIGNED_BY_LINE=""
    if [[ -n "${MX_KEYRING_FILE}" ]]; then
        SIGNED_BY_LINE="Signed-By: ${MX_KEYRING_FILE#${CHROOT_DIR}}"
    fi

    cat > "${CHROOT_DIR}/etc/apt/sources.list.d/mx.sources" <<EOF
Types: deb
URIs: ${MX_REPO_URL}
Suites: ${DEBIAN_SUITE}
Components: main non-free
${SIGNED_BY_LINE}
EOF
else
    log "WARNING: Could not locate ${MX_KEYRING_PKG} at ${KEYRING_DIR_URL}; continuing with Debian repos only."
fi

log "Step 4/7: Installing SysVinit, kernel, live-boot, SSH, and Docker..."
chroot "${CHROOT_DIR}" /bin/bash -euo pipefail <<'CHROOT_EOF'
export DEBIAN_FRONTEND=noninteractive

apt-get update

# Core SysVinit & base utilities (no DE, no Xorg)
apt-get install -y --no-install-recommends \
    sysvinit-core \
    initscripts \
    sysv-rc \
    udev \
    kmod \
    e2fsprogs \
    dosfstools \
    procps \
    psmisc \
    iproute2 \
    iputils-ping \
    ifupdown \
    dhcpcd-base \
    net-tools \
    dnsutils \
    openssh-server \
    sudo \
    nano \
    less \
    locales \
    tzdata \
    dbus \
    iptables \
    ca-certificates \
    curl \
    gnupg \
    bash-completion \
    fastfetch \
    kbd \
    console-data \
    console-setup \
    keyboard-configuration \
    whiptail \
    fdisk \
    parted \
    rsync \
    chrony \
    grub-pc-bin \
    grub-efi-amd64-bin \
    grub2-common \
    grub-common \
    efibootmgr \
    pciutils \
    usbutils

# Install orphan-sysvinit-scripts if available in repo (provides SysV init scripts for Debian packages)
apt-get install -y --no-install-recommends orphan-sysvinit-scripts || true

# Kernel & live boot support
apt-get install -y --no-install-recommends \
    linux-image-amd64 \
    live-boot \
    initramfs-tools \
    firmware-linux-free

# Docker (Debian's docker.io is the most compatible with SysVinit + Debian base)
apt-get install -y --no-install-recommends \
    docker.io \
    docker-cli \
    containerd \
    runc

# Optional Docker Compose / Buildx if present in Trixie
apt-get install -y --no-install-recommends docker-compose || true
apt-get install -y --no-install-recommends docker-buildx || true

# Ensure systemd-sysv is not installed
if dpkg -l systemd-sysv 2>/dev/null | grep -q '^ii'; then
    echo "ERROR: systemd-sysv was unexpectedly installed!" >&2
    exit 1
fi
CHROOT_EOF

log "Step 5/7: Configuring SysVinit services, cgroup v2, Docker, SSH, and networking..."

# Silence non-critical kernel messages on tty1 (keeps all logs in dmesg)
mkdir -p "${CHROOT_DIR}/etc/sysctl.d"
cat > "${CHROOT_DIR}/etc/sysctl.d/99-quiet-console.conf" <<'EOF'
kernel.printk = 3 4 1 3
EOF

# Hostname & hosts
echo "${HOSTNAME}" > "${CHROOT_DIR}/etc/hostname"
cat > "${CHROOT_DIR}/etc/hosts" <<EOF
127.0.0.1       localhost
127.0.1.1       ${HOSTNAME}
::1             localhost ip6-localhost ip6-loopback
EOF

# MX Linux branding (/etc/os-release, /etc/lsb-release, /etc/mx-version)
cat > "${CHROOT_DIR}/etc/os-release" <<EOF
PRETTY_NAME="MX Linux ${MX_VERSION} (${MX_CODENAME}) Minimal"
NAME="MX Linux"
VERSION_ID="${MX_VERSION}"
VERSION="${MX_VERSION} (${MX_CODENAME})"
VERSION_CODENAME=${DEBIAN_SUITE}
ID=mx
ID_LIKE=debian
HOME_URL="https://mxlinux.org/"
SUPPORT_URL="https://forum.mxlinux.org/"
BUG_REPORT_URL="https://mxlinux.org/"
EOF

cat > "${CHROOT_DIR}/etc/lsb-release" <<EOF
PRETTY_NAME="MX Linux ${MX_VERSION} (${MX_CODENAME}) Minimal"
DISTRIB_ID=MX
DISTRIB_RELEASE=${MX_VERSION}
DISTRIB_CODENAME="${MX_CODENAME}"
DISTRIB_DESCRIPTION="MX Linux ${MX_VERSION} (${MX_CODENAME}) Minimal"
EOF

echo "MX-${MX_VERSION}_minimal_${ARCH} ${MX_CODENAME} (${BUILD_DATE})" > "${CHROOT_DIR}/etc/mx-version"
printf 'MX Linux %s (%s) Minimal \\n \\l\n\n' "${MX_VERSION}" "${MX_CODENAME}" > "${CHROOT_DIR}/etc/issue"
printf 'MX Linux %s (%s) Minimal\n' "${MX_VERSION}" "${MX_CODENAME}" > "${CHROOT_DIR}/etc/issue.net"

# Ensure cgroup v2 is listed in /etc/fstab so Debian's /etc/init.d/docker skips legacy cgroup v1 mounting
cat > "${CHROOT_DIR}/etc/fstab" <<'EOF'
cgroup2 /sys/fs/cgroup cgroup2 defaults 0 0
EOF

# 5a. cgroup v2 + live-boot Docker overlayfs prep init script for SysVinit
cat > "${CHROOT_DIR}/etc/init.d/cgroup2-mount" <<'EOF'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          cgroup2-mount
# Required-Start:    $local_fs
# Required-Stop:
# X-Start-Before:    containerd docker
# Default-Start:     2 3 4 5
# Default-Stop:
# Short-Description: Mount cgroup v2 and prepare /var/lib/docker on live-boot
### END INIT INFO

set -e

case "$1" in
    start)
        mkdir -p /sys/fs/cgroup
        if ! mountpoint -q /sys/fs/cgroup; then
            mount -t cgroup2 none /sys/fs/cgroup
        fi

        # In live-boot mode, / is an overlayfs; Docker's overlay2 driver cannot
        # nest on top of overlayfs, so back /var/lib/docker with tmpfs when live.
        mkdir -p /var/lib/docker
        FS_TYPE="$(stat -f -c %T /var/lib/docker 2>/dev/null || true)"
        if [ "$FS_TYPE" = "overlayfs" ] && ! mountpoint -q /var/lib/docker; then
            mount -t tmpfs -o mode=0710 tmpfs /var/lib/docker
        fi
        ;;
    stop|restart|force-reload)
        ;;
    status)
        if mountpoint -q /sys/fs/cgroup; then
            echo "cgroup2 is mounted on /sys/fs/cgroup"
            exit 0
        else
            echo "cgroup2 is NOT mounted"
            exit 3
        fi
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status}" >&2
        exit 1
        ;;
esac
exit 0
EOF
chmod 755 "${CHROOT_DIR}/etc/init.d/cgroup2-mount"

# 5b. containerd SysVinit script (only if Debian didn't provide one)
if [[ ! -f "${CHROOT_DIR}/etc/init.d/containerd" ]]; then
    cat > "${CHROOT_DIR}/etc/init.d/containerd" <<'EOF'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          containerd
# Required-Start:    $local_fs $network cgroup2-mount
# Required-Stop:     $local_fs $network
# X-Start-Before:    docker
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: containerd container runtime
### END INIT INFO

PATH=/sbin:/bin:/usr/sbin:/usr/bin
DAEMON=/usr/bin/containerd
PIDFILE=/run/containerd.pid
LOGFILE=/var/log/containerd.log

test -x "$DAEMON" || exit 0

case "$1" in
    start)
        echo -n "Starting containerd: "
        mkdir -p /run/containerd
        start-stop-daemon --start --background --make-pidfile --pidfile "$PIDFILE" \
            --no-close --exec "$DAEMON" >> "$LOGFILE" 2>&1
        i=0
        while [ "$i" -lt 20 ] && [ ! -S /run/containerd/containerd.sock ]; do
            sleep 0.25
            i=$((i + 1))
        done
        echo "done."
        ;;
    stop)
        echo -n "Stopping containerd: "
        start-stop-daemon --stop --quiet --oknodo --pidfile "$PIDFILE" --retry=TERM/15/KILL/5
        rm -f "$PIDFILE"
        echo "done."
        ;;
    restart|force-reload)
        "$0" stop
        sleep 1
        "$0" start
        ;;
    status)
        if start-stop-daemon --status --pidfile "$PIDFILE" 2>/dev/null; then
            echo "containerd is running"
            exit 0
        else
            echo "containerd is not running"
            exit 3
        fi
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status}" >&2
        exit 1
        ;;
esac
exit 0
EOF
    chmod 755 "${CHROOT_DIR}/etc/init.d/containerd"
fi

# 5c. Docker daemon config for SysVinit (cgroupfs driver + log rotation)
mkdir -p "${CHROOT_DIR}/etc/docker"
cat > "${CHROOT_DIR}/etc/docker/daemon.json" <<'EOF'
{
  "exec-opts": ["native.cgroupdriver=cgroupfs"],
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  },
  "storage-driver": "overlay2"
}
EOF

# Point Debian's /etc/init.d/docker at our running containerd socket
mkdir -p "${CHROOT_DIR}/etc/default"
cat > "${CHROOT_DIR}/etc/default/docker" <<'EOF'
DOCKER_OPTS="--containerd=/run/containerd/containerd.sock"
EOF

# Ensure docker SysVinit script exists (fallback if not shipped by package)
if [[ ! -f "${CHROOT_DIR}/etc/init.d/docker" ]]; then
    cat > "${CHROOT_DIR}/etc/init.d/docker" <<'EOF'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          docker
# Required-Start:    $local_fs $network cgroup2-mount containerd
# Required-Stop:     $local_fs $network
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Docker Application Container Engine
### END INIT INFO

PATH=/sbin:/bin:/usr/sbin:/usr/bin
DAEMON=/usr/bin/dockerd
PIDFILE=/run/docker.pid
LOGFILE=/var/log/docker.log

test -x "$DAEMON" || exit 0

case "$1" in
    start)
        echo -n "Starting Docker daemon: "
        ulimit -n 1048576 2>/dev/null || true
        start-stop-daemon --start --background --make-pidfile --pidfile "$PIDFILE" \
            --no-close --exec "$DAEMON" -- --containerd=/run/containerd/containerd.sock >> "$LOGFILE" 2>&1
        echo "done."
        ;;
    stop)
        echo -n "Stopping Docker daemon: "
        start-stop-daemon --stop --quiet --oknodo --pidfile "$PIDFILE" --retry=TERM/20/KILL/5
        rm -f "$PIDFILE"
        echo "done."
        ;;
    restart|force-reload)
        "$0" stop
        sleep 1
        "$0" start
        ;;
    status)
        if start-stop-daemon --status --pidfile "$PIDFILE" 2>/dev/null; then
            echo "dockerd is running"
            exit 0
        else
            echo "dockerd is not running"
            exit 3
        fi
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status}" >&2
        exit 1
        ;;
esac
exit 0
EOF
    chmod 755 "${CHROOT_DIR}/etc/init.d/docker"
fi

# 5d. Automatic DHCP on all wired interfaces via SysVinit so SSH works out-of-the-box
cat > "${CHROOT_DIR}/etc/network/interfaces" <<'EOF'
auto lo
iface lo inet loopback
EOF

cat > "${CHROOT_DIR}/etc/init.d/dhcp-auto" <<'EOF'
#!/bin/sh
### BEGIN INIT INFO
# Provides:          dhcp-auto
# Required-Start:    $local_fs $network
# Required-Stop:     $local_fs
# X-Start-Before:    ssh docker
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Start dhcpcd for automatic wired networking
### END INIT INFO

PATH=/sbin:/bin:/usr/sbin:/usr/bin

case "$1" in
    start)
        echo -n "Starting dhcpcd: "
        /usr/sbin/dhcpcd -b -q || true
        echo "done."
        ;;
    stop)
        echo -n "Stopping dhcpcd: "
        /usr/sbin/dhcpcd -x || true
        echo "done."
        ;;
    restart|force-reload)
        "$0" stop
        "$0" start
        ;;
    *)
        echo "Usage: $0 {start|stop|restart}" >&2
        exit 1
        ;;
esac
exit 0
EOF
chmod 755 "${CHROOT_DIR}/etc/init.d/dhcp-auto"

# 5e. SSH configuration (enable password auth for live user; generate host keys on boot if missing)
mkdir -p "${CHROOT_DIR}/etc/ssh/sshd_config.d"
cat > "${CHROOT_DIR}/etc/ssh/sshd_config.d/99-mx-minimal.conf" <<'EOF'
PermitRootLogin no
PasswordAuthentication yes
PubkeyAuthentication yes
EOF

# Install TUI disk installer (mx-installer + installer alias)
mkdir -p "${CHROOT_DIR}/usr/local/sbin"
cp "${SCRIPT_DIR}/mx-installer.sh" "${CHROOT_DIR}/usr/local/sbin/mx-installer"
chmod 755 "${CHROOT_DIR}/usr/local/sbin/mx-installer"
ln -sf /usr/local/sbin/mx-installer "${CHROOT_DIR}/usr/local/sbin/installer"

# Minimal login banner (MOTD)
cat > "${CHROOT_DIR}/etc/motd" <<EOF

MX Linux ${MX_VERSION} (${MX_CODENAME}) Minimal
Run 'sudo mx-installer' (or 'sudo installer') to install to disk.

EOF

# Configure users, locales, services, and cleanup inside chroot
chroot "${CHROOT_DIR}" /bin/bash -euo pipefail <<CHROOT_EOF
# Locale
sed -i 's/^# *en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
update-locale LANG=en_US.UTF-8

# Users
echo "root:${ROOT_PASSWORD}" | chpasswd
if ! id -u "${LIVE_USER}" >/dev/null 2>&1; then
    useradd -m -s /bin/bash -G sudo,docker "${LIVE_USER}"
fi
echo "${LIVE_USER}:${LIVE_PASSWORD}" | chpasswd

# Passwordless sudo for live user (convenient for headless setup)
echo "${LIVE_USER} ALL=(ALL) NOPASSWD: ALL" > "/etc/sudoers.d/90-${LIVE_USER}"
chmod 440 "/etc/sudoers.d/90-${LIVE_USER}"

# Optional SSH public key
if [[ -n "${SSH_PUBKEY}" ]]; then
    mkdir -p "/home/${LIVE_USER}/.ssh"
    echo "${SSH_PUBKEY}" > "/home/${LIVE_USER}/.ssh/authorized_keys"
    chmod 700 "/home/${LIVE_USER}/.ssh"
    chmod 600 "/home/${LIVE_USER}/.ssh/authorized_keys"
    chown -R "${LIVE_USER}:${LIVE_USER}" "/home/${LIVE_USER}/.ssh"
fi

# Register SysVinit services
update-rc.d cgroup2-mount defaults
update-rc.d dhcp-auto defaults
update-rc.d ssh defaults
update-rc.d containerd defaults
update-rc.d docker defaults
if [[ -f /etc/init.d/chrony ]]; then
    update-rc.d chrony defaults
fi

# Regenerate initramfs so live-boot hooks are included
update-initramfs -u

# Clean up APT cache and temporary files
rm -f /usr/sbin/policy-rc.d
apt-get autoremove --purge -y
apt-get clean
rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*
CHROOT_EOF

log "Step 6/7: Extracting kernel/initrd and compressing rootfs into SquashFS..."
KERNEL_FILE="$(ls -1 "${CHROOT_DIR}"/boot/vmlinuz-* | sort -V | tail -n 1)"
INITRD_FILE="$(ls -1 "${CHROOT_DIR}"/boot/initrd.img-* | sort -V | tail -n 1)"

cp "${KERNEL_FILE}" "${ISO_DIR}/live/vmlinuz"
cp "${INITRD_FILE}" "${ISO_DIR}/live/initrd"

# Unmount virtual filesystems before mksquashfs
cleanup

mksquashfs "${CHROOT_DIR}" "${ISO_DIR}/live/filesystem.squashfs" \
    -comp xz \
    -b 1M \
    -Xdict-size 100% \
    -noappend \
    -wildcards \
    -e 'boot/initrd.img-*' \
    -e 'dev/*' \
    -e 'proc/*' \
    -e 'sys/*' \
    -e 'run/*'

log "Step 7/7: Creating bootable BIOS + UEFI hybrid ISO (Debian-live layout, Ventoy-friendly)..."
# NOTE: we deliberately do NOT use grub-mkrescue. Its embedded GRUB locates its
# config by searching devices, and the ISO's grub.cfg never pinned $root, so under
# Ventoy (where the ISO is a virtual/hooked device) GRUB could pick up the wrong
# device/menu and auto-boot whatever was first. Instead we use the same layout as
# official Debian live ISOs: ISOLINUX for BIOS, a standalone GRUB EFI image that
# searches for a marker file unique to THIS build, and an explicit xorriso layout.

BOOT_ID="mx-minimal-${MX_POINT_VERSION}-${BUILD_DATE}-$(head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
mkdir -p "${ISO_DIR}/.disk" "${ISO_DIR}/isolinux" "${ISO_DIR}/EFI/boot"
echo "MX Linux ${MX_POINT_VERSION} Minimal ${ARCH} ${BUILD_DATE}" > "${ISO_DIR}/.disk/info"
echo "${BOOT_ID}" > "${ISO_DIR}/.disk/${BOOT_ID}"

KERNEL_PARAMS="boot=live components quiet loglevel=3"

# --- UEFI: GRUB config on the ISO (re-pins $root to this ISO before anything else) ---
cat > "${ISO_DIR}/boot/grub/grub.cfg" <<EOF
search --no-floppy --set=root --file /.disk/${BOOT_ID}
set prefix=(\$root)/boot/grub

insmod all_video
insmod gfxterm
terminal_output console

set default=0
set timeout=10

menuentry "MX Linux ${MX_VERSION} (Minimal)" {
    linux (\$root)/live/vmlinuz ${KERNEL_PARAMS}
    initrd (\$root)/live/initrd
}

menuentry "MX Linux ${MX_VERSION} (Minimal - Boot to RAM)" {
    linux (\$root)/live/vmlinuz ${KERNEL_PARAMS} toram
    initrd (\$root)/live/initrd
}

menuentry "MX Linux ${MX_VERSION} (Minimal - Serial Console)" {
    linux (\$root)/live/vmlinuz boot=live components console=tty0 console=ttyS0,115200n8
    initrd (\$root)/live/initrd
}
EOF

# Tiny embedded config for the standalone EFI binary: find THIS iso, then hand off.
cat > "${BUILD_DIR}/grub-embed.cfg" <<EOF
search --no-floppy --set=root --file /.disk/${BOOT_ID}
set prefix=(\$root)/boot/grub
configfile (\$root)/boot/grub/grub.cfg
EOF

grub-mkstandalone \
    --format=x86_64-efi \
    --output="${ISO_DIR}/EFI/boot/bootx64.efi" \
    --locales="" \
    --fonts="" \
    --modules="part_gpt part_msdos fat iso9660 search search_fs_file linux normal configfile all_video gfxterm echo test" \
    "boot/grub/grub.cfg=${BUILD_DIR}/grub-embed.cfg"

# FAT image used as the El Torito UEFI boot image and as the appended ESP
EFI_IMG="${ISO_DIR}/boot/grub/efi.img"
EFI_SIZE_KB=$(( $(du -k "${ISO_DIR}/EFI/boot/bootx64.efi" | cut -f1) + 1024 ))
rm -f "${EFI_IMG}"
mkfs.vfat -C "${EFI_IMG}" "${EFI_SIZE_KB}" >/dev/null
mmd -i "${EFI_IMG}" ::/EFI ::/EFI/boot
mcopy -i "${EFI_IMG}" "${ISO_DIR}/EFI/boot/bootx64.efi" ::/EFI/boot/bootx64.efi

# --- BIOS: ISOLINUX ---
cp /usr/lib/ISOLINUX/isolinux.bin "${ISO_DIR}/isolinux/"
for c32 in ldlinux.c32 libcom32.c32 libutil.c32 menu.c32; do
    cp "/usr/lib/syslinux/modules/bios/${c32}" "${ISO_DIR}/isolinux/"
done

cat > "${ISO_DIR}/isolinux/isolinux.cfg" <<EOF
UI menu.c32
PROMPT 0
TIMEOUT 100
DEFAULT live
MENU TITLE MX Linux ${MX_VERSION} (${MX_CODENAME}) Minimal

LABEL live
    MENU LABEL MX Linux ${MX_VERSION} (Minimal)
    KERNEL /live/vmlinuz
    APPEND initrd=/live/initrd ${KERNEL_PARAMS}

LABEL toram
    MENU LABEL MX Linux ${MX_VERSION} (Minimal - Boot to RAM)
    KERNEL /live/vmlinuz
    APPEND initrd=/live/initrd ${KERNEL_PARAMS} toram

LABEL serial
    MENU LABEL MX Linux ${MX_VERSION} (Minimal - Serial Console)
    KERNEL /live/vmlinuz
    APPEND initrd=/live/initrd boot=live components console=tty0 console=ttyS0,115200n8
EOF

# --- Assemble hybrid ISO (same xorriso recipe Debian live images use) ---
rm -f "${ISO_FILE}"
xorriso -as mkisofs \
    -iso-level 3 \
    -full-iso9660-filenames \
    -joliet -joliet-long \
    -rational-rock \
    -volid "${ISO_VOLUME_ID}" \
    -appid "MX Linux ${MX_POINT_VERSION} Minimal" \
    -isohybrid-mbr /usr/lib/ISOLINUX/isohdpfx.bin \
    -eltorito-boot isolinux/isolinux.bin \
    -eltorito-catalog isolinux/boot.cat \
    -no-emul-boot -boot-load-size 4 -boot-info-table \
    -eltorito-alt-boot \
    -e boot/grub/efi.img \
    -no-emul-boot \
    -isohybrid-gpt-basdat \
    -append_partition 2 0xef "${EFI_IMG}" \
    -output "${ISO_FILE}" \
    "${ISO_DIR}"

(cd "${OUT_DIR}" && sha256sum "$(basename "${ISO_FILE}")" > "$(basename "${ISO_FILE}").sha256")

log "Build complete!"
ls -lh "${ISO_FILE}" "${ISO_FILE}.sha256"
