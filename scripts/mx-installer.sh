#!/usr/bin/env bash
# MX Linux Minimal TUI Disk Installer (SysVinit + SSH + Docker)
set -euo pipefail

TITLE="MX Linux Minimal Installer"
TARGET="/mnt/mx-target"

if [[ "$(id -u)" -ne 0 ]]; then
    exec sudo "$0" "$@"
fi

if ! command -v whiptail >/dev/null 2>&1; then
    echo "Error: whiptail is required." >&2
    exit 1
fi

cleanup() {
    set +e
    for mnt in \
        "${TARGET}/dev/pts" \
        "${TARGET}/dev" \
        "${TARGET}/proc" \
        "${TARGET}/sys" \
        "${TARGET}/run" \
        "${TARGET}/boot/efi" \
        "${TARGET}"; do
        if mountpoint -q "$mnt" 2>/dev/null; then
            umount -lf "$mnt" 2>/dev/null || true
        fi
    done
}
trap cleanup EXIT

msgbox() {
    whiptail --title "$TITLE" --msgbox "$1" 12 70
}

yesno() {
    whiptail --title "$TITLE" --yesno "$1" 12 70
}

inputbox() {
    whiptail --title "$TITLE" --inputbox "$1" 10 70 "${2:-}" 3>&1 1>&2 2>&3
}

passwordbox() {
    whiptail --title "$TITLE" --passwordbox "$1" 10 70 3>&1 1>&2 2>&3
}

# Detect boot mode (UEFI vs Legacy BIOS)
if [[ -d /sys/firmware/efi ]]; then
    BOOT_MODE="UEFI"
else
    BOOT_MODE="BIOS"
fi

# 1. Welcome
msgbox "Welcome to the MX Linux Minimal Installer.\n\nDetected boot mode: ${BOOT_MODE}\n\nThis wizard will configure your keyboard, disk partitions, user account, timezone, and network, then install MX Linux Minimal (SysVinit + SSH + Docker) to disk."

# 2. Keyboard Layout
KB_CHOICE="$(whiptail --title "$TITLE" --menu "Select your keyboard layout:" 18 70 10 \
    "br"    "Brazilian Portuguese (ABNT2)" \
    "us"    "English (US)" \
    "pt"    "Portuguese (Portugal)" \
    "es"    "Spanish" \
    "latam" "Latin American Spanish" \
    "gb"    "English (UK)" \
    "de"    "German" \
    "fr"    "French" \
    "it"    "Italian" \
    "custom" "Enter custom XKB layout code..." \
    3>&1 1>&2 2>&3)"

if [[ "$KB_CHOICE" == "custom" ]]; then
    KB_LAYOUT="$(inputbox "Enter XKB keyboard layout code (e.g., us, br, de, fr, es, pl):" "us")"
else
    KB_LAYOUT="$KB_CHOICE"
fi

KB_MODEL="pc105"
KB_VARIANT=""
if [[ "$KB_LAYOUT" == "br" ]]; then
    KB_MODEL="abnt2"
fi

# Apply immediately in live session
cat > /etc/default/keyboard <<EOF
XKBMODEL="${KB_MODEL}"
XKBLAYOUT="${KB_LAYOUT}"
XKBVARIANT="${KB_VARIANT}"
XKBOPTIONS=""
BACKSPACE="guess"
EOF
setupcon -k --force 2>/dev/null || {
    if [[ "$KB_LAYOUT" == "br" ]]; then
        loadkeys br-abnt2 2>/dev/null || true
    else
        loadkeys "${KB_LAYOUT}" 2>/dev/null || true
    fi
}

# 3. Target Disk Selection
DISK_MENU=()
while read -r name size model; do
    DISK_MENU+=("/dev/${name}" "${size}  ${model}")
done < <(lsblk -dn -o NAME,SIZE,MODEL -e 7,11,2 2>/dev/null | awk '{m=""; for(i=3;i<=NF;i++) m=m $i " "; print $1, $2, (m==""?"Disk":m)}')

if [[ ${#DISK_MENU[@]} -eq 0 ]]; then
    msgbox "No installable disks were detected! Please attach a disk and try again."
    exit 1
fi

TARGET_DISK="$(whiptail --title "$TITLE" --menu "Select the target disk for installation:" 16 74 8 \
    "${DISK_MENU[@]}" 3>&1 1>&2 2>&3)"

# 4. Partitioning Mode
PART_MODE="$(whiptail --title "$TITLE" --menu "Choose partitioning method for ${TARGET_DISK} (${BOOT_MODE}):" 14 74 4 \
    "auto"   "Automatic (wipe ${TARGET_DISK} and create partitions)" \
    "cfdisk" "Manual (launch cfdisk to partition ${TARGET_DISK})" \
    3>&1 1>&2 2>&3)"

EFI_PART=""
ROOT_PART=""
SWAP_PART=""

part_path() {
    local disk="$1"
    local num="$2"
    if [[ "$disk" =~ (nvme|mmcblk|loop) ]]; then
        echo "${disk}p${num}"
    else
        echo "${disk}${num}"
    fi
}

if [[ "$PART_MODE" == "auto" ]]; then
    if ! yesno "WARNING: ALL DATA ON ${TARGET_DISK} WILL BE ERASED!\n\nBoot mode: ${BOOT_MODE}\n\nProceed with automatic partitioning?"; then
        exit 1
    fi

    wipefs -a "${TARGET_DISK}"
    if [[ "$BOOT_MODE" == "UEFI" ]]; then
        parted -s "${TARGET_DISK}" mklabel gpt
        parted -s "${TARGET_DISK}" mkpart ESP fat32 1MiB 513MiB
        parted -s "${TARGET_DISK}" set 1 esp on
        parted -s "${TARGET_DISK}" mkpart primary ext4 513MiB 100%
        EFI_PART="$(part_path "${TARGET_DISK}" 1)"
        ROOT_PART="$(part_path "${TARGET_DISK}" 2)"
    else
        parted -s "${TARGET_DISK}" mklabel msdos
        parted -s "${TARGET_DISK}" mkpart primary ext4 1MiB 100%
        parted -s "${TARGET_DISK}" set 1 boot on
        ROOT_PART="$(part_path "${TARGET_DISK}" 1)"
    fi
    partprobe "${TARGET_DISK}" 2>/dev/null || true
    udevadm settle 2>/dev/null || sleep 2
else
    msgbox "Launching cfdisk on ${TARGET_DISK}.\n\nTips:\n- For UEFI: create a 512M EFI System partition + a Linux filesystem (/) partition.\n- For BIOS: create a bootable Linux filesystem (/) partition.\n- Write changes and Quit when done."
    cfdisk "${TARGET_DISK}"
    partprobe "${TARGET_DISK}" 2>/dev/null || true
    udevadm settle 2>/dev/null || sleep 2

    PART_MENU=()
    while read -r pname psize pfstype; do
        PART_MENU+=("/dev/${pname}" "${psize}  ${pfstype:-unformatted}")
    done < <(lsblk -ln -o NAME,SIZE,FSTYPE "${TARGET_DISK}" | tail -n +2)

    if [[ ${#PART_MENU[@]} -eq 0 ]]; then
        msgbox "No partitions found on ${TARGET_DISK}. Aborting."
        exit 1
    fi

    ROOT_PART="$(whiptail --title "$TITLE" --menu "Select the ROOT (/) partition (will be formatted as ext4):" 16 74 8 \
        "${PART_MENU[@]}" 3>&1 1>&2 2>&3)"

    if [[ "$BOOT_MODE" == "UEFI" ]]; then
        EFI_PART="$(whiptail --title "$TITLE" --menu "Select the EFI System Partition (/boot/efi, FAT32):" 16 74 8 \
            "${PART_MENU[@]}" 3>&1 1>&2 2>&3)"
    fi

    SWAP_CHOICE="$(whiptail --title "$TITLE" --menu "Select a SWAP partition (optional):" 16 74 8 \
        "none" "No swap partition (optional swapfile later)" \
        "${PART_MENU[@]}" 3>&1 1>&2 2>&3)"
    if [[ "$SWAP_CHOICE" != "none" ]]; then
        SWAP_PART="$SWAP_CHOICE"
    fi
fi

# 5. Hostname
NEW_HOSTNAME="$(inputbox "Enter hostname for this machine:" "mx-homelab")"
NEW_HOSTNAME="${NEW_HOSTNAME:-mx-homelab}"

# 6. User & Password
NEW_USER="$(inputbox "Enter username for the main administrator account:" "mx")"
NEW_USER="${NEW_USER:-mx}"

while true; do
    USER_PASS="$(passwordbox "Enter password for user '${NEW_USER}':")"
    USER_PASS2="$(passwordbox "Confirm password for user '${NEW_USER}':")"
    if [[ -n "$USER_PASS" && "$USER_PASS" == "$USER_PASS2" ]]; then
        break
    fi
    msgbox "Passwords did not match or were empty. Please try again."
done

if yesno "Use the same password for root? (Choose No to set a different root password)"; then
    ROOT_PASS="$USER_PASS"
else
    while true; do
        ROOT_PASS="$(passwordbox "Enter password for root:")"
        ROOT_PASS2="$(passwordbox "Confirm password for root:")"
        if [[ -n "$ROOT_PASS" && "$ROOT_PASS" == "$ROOT_PASS2" ]]; then
            break
        fi
        msgbox "Root passwords did not match or were empty. Please try again."
    done
fi

# 7. Timezone
TZ_CHOICE="$(whiptail --title "$TITLE" --menu "Select your timezone:" 18 70 10 \
    "America/Sao_Paulo"   "Brazil (Sao Paulo / BRT)" \
    "UTC"                 "UTC (Universal Time)" \
    "America/New_York"    "US Eastern (New York)" \
    "America/Chicago"     "US Central (Chicago)" \
    "America/Los_Angeles" "US Pacific (Los Angeles)" \
    "Europe/Lisbon"       "Portugal (Lisbon)" \
    "Europe/London"       "UK (London)" \
    "Europe/Berlin"       "Central Europe (Berlin)" \
    "Asia/Tokyo"          "Japan (Tokyo)" \
    "custom"              "Enter custom Region/City..." \
    3>&1 1>&2 2>&3)"

if [[ "$TZ_CHOICE" == "custom" ]]; then
    TIMEZONE="$(inputbox "Enter timezone (e.g. America/Manaus, Europe/Madrid):" "UTC")"
else
    TIMEZONE="$TZ_CHOICE"
fi
if [[ ! -f "/usr/share/zoneinfo/${TIMEZONE}" ]]; then
    TIMEZONE="UTC"
fi

# 8. Network configuration (DHCP or Static IP for Homelab)
NET_MODE="$(whiptail --title "$TITLE" --menu "Select network configuration:" 13 70 4 \
    "dhcp"   "Automatic (DHCP - recommended)" \
    "static" "Static IP (for homelab server)" \
    3>&1 1>&2 2>&3)"

STATIC_IFACE=""
STATIC_ADDR=""
STATIC_GW=""
STATIC_DNS=""
if [[ "$NET_MODE" == "static" ]]; then
    DEFAULT_IFACE="$(ip -o link show | awk -F': ' '$2 != "lo" && $2 !~ /^(docker|veth|br-)/ {print $2; exit}')"
    STATIC_IFACE="$(inputbox "Network interface name:" "${DEFAULT_IFACE:-eth0}")"
    STATIC_ADDR="$(inputbox "Static IP with CIDR (e.g., 192.168.1.50/24):" "192.168.1.50/24")"
    STATIC_GW="$(inputbox "Default gateway (e.g., 192.168.1.1):" "192.168.1.1")"
    STATIC_DNS="$(inputbox "DNS servers (space-separated):" "1.1.1.1 8.8.8.8")"
fi

# 9. Final Confirmation
SUMMARY="Ready to install MX Linux Minimal!\n\n"
SUMMARY+="  Target Disk : ${TARGET_DISK} (${BOOT_MODE})\n"
SUMMARY+="  Root (/)    : ${ROOT_PART} (ext4)\n"
[[ -n "$EFI_PART" ]] && SUMMARY+="  EFI (/boot/efi): ${EFI_PART} (FAT32)\n"
[[ -n "$SWAP_PART" ]] && SUMMARY+="  Swap        : ${SWAP_PART}\n"
SUMMARY+="  Hostname    : ${NEW_HOSTNAME}\n"
SUMMARY+="  User        : ${NEW_USER} (sudo, docker)\n"
SUMMARY+="  Keyboard    : ${KB_LAYOUT} (${KB_MODEL})\n"
SUMMARY+="  Timezone    : ${TIMEZONE}\n"
SUMMARY+="  Network     : ${NET_MODE}\n\n"
SUMMARY+="Proceed with formatting and installation?"

if ! yesno "$SUMMARY"; then
    exit 0
fi

clear
echo "============================================================"
echo " Installing MX Linux Minimal to ${TARGET_DISK} (${BOOT_MODE})"
echo "============================================================"

# Format partitions
echo "[1/6] Formatting partitions..."
mkfs.ext4 -F -L mx-root "${ROOT_PART}"
if [[ -n "$EFI_PART" ]]; then
    mkfs.fat -F 32 -n MXEFI "${EFI_PART}"
fi
if [[ -n "$SWAP_PART" ]]; then
    mkswap "${SWAP_PART}"
fi

# Mount target
echo "[2/6] Mounting target filesystem..."
mkdir -p "${TARGET}"
mount "${ROOT_PART}" "${TARGET}"
if [[ -n "$EFI_PART" ]]; then
    mkdir -p "${TARGET}/boot/efi"
    mount "${EFI_PART}" "${TARGET}/boot/efi"
fi

# Copy live system to disk
echo "[3/6] Copying system files to ${ROOT_PART}..."
rsync -aHAX --info=progress2 \
    --exclude='/dev/*' \
    --exclude='/proc/*' \
    --exclude='/sys/*' \
    --exclude='/tmp/*' \
    --exclude='/run/*' \
    --exclude='/mnt/*' \
    --exclude='/media/*' \
    --exclude='/lost+found' \
    --exclude='/var/lib/docker/*' \
    --exclude='/etc/ssh/ssh_host_*' \
    / "${TARGET}/"

mkdir -p "${TARGET}"/{dev,proc,sys,tmp,run,mnt,media,var/lib/docker}
chmod 1777 "${TARGET}/tmp"

# Generate /etc/fstab
echo "[4/6] Writing /etc/fstab and system configuration..."
ROOT_UUID="$(blkid -s UUID -o value "${ROOT_PART}")"
cat > "${TARGET}/etc/fstab" <<EOF
# /etc/fstab: static file system information.
UUID=${ROOT_UUID}  /               ext4     errors=remount-ro  0  1
cgroup2            /sys/fs/cgroup  cgroup2  defaults           0  0
EOF

if [[ -n "$EFI_PART" ]]; then
    EFI_UUID="$(blkid -s UUID -o value "${EFI_PART}")"
    echo "UUID=${EFI_UUID}  /boot/efi       vfat     umask=0077         0  1" >> "${TARGET}/etc/fstab"
fi
if [[ -n "$SWAP_PART" ]]; then
    SWAP_UUID="$(blkid -s UUID -o value "${SWAP_PART}")"
    echo "UUID=${SWAP_UUID}  none            swap     sw                 0  0" >> "${TARGET}/etc/fstab"
fi

# Remove live-only installer banner and installer scripts on target
cat > "${TARGET}/etc/motd" <<'EOF'
EOF
rm -f "${TARGET}/usr/local/sbin/mx-installer" "${TARGET}/usr/local/sbin/installer"

# Hostname & hosts
echo "${NEW_HOSTNAME}" > "${TARGET}/etc/hostname"
cat > "${TARGET}/etc/hosts" <<EOF
127.0.0.1       localhost
127.0.1.1       ${NEW_HOSTNAME}
::1             localhost ip6-localhost ip6-loopback
EOF

# Keyboard config
cat > "${TARGET}/etc/default/keyboard" <<EOF
XKBMODEL="${KB_MODEL}"
XKBLAYOUT="${KB_LAYOUT}"
XKBVARIANT="${KB_VARIANT}"
XKBOPTIONS=""
BACKSPACE="guess"
EOF

# Timezone
ln -sf "/usr/share/zoneinfo/${TIMEZONE}" "${TARGET}/etc/localtime"
echo "${TIMEZONE}" > "${TARGET}/etc/timezone"

# Network config
if [[ "$NET_MODE" == "static" ]]; then
    cat > "${TARGET}/etc/network/interfaces" <<EOF
auto lo
iface lo inet loopback

auto ${STATIC_IFACE}
iface ${STATIC_IFACE} inet static
    address ${STATIC_ADDR}
    gateway ${STATIC_GW}
EOF
    : > "${TARGET}/etc/resolv.conf"
    for ns in ${STATIC_DNS}; do
        echo "nameserver ${ns}" >> "${TARGET}/etc/resolv.conf"
    done
fi

# Configure target inside chroot
echo "[5/6] Configuring users, SSH keys, initramfs, and GRUB bootloader..."
mount --bind /dev "${TARGET}/dev"
mount --bind /dev/pts "${TARGET}/dev/pts"
mount -t proc proc "${TARGET}/proc"
mount --bind /sys "${TARGET}/sys"
mount -t tmpfs tmpfs "${TARGET}/run"

chroot "${TARGET}" /bin/bash -euo pipefail <<CHROOT_EOF
# Root password
echo "root:${ROOT_PASS}" | chpasswd

# Create/update main user
if ! id -u "${NEW_USER}" >/dev/null 2>&1; then
    useradd -m -s /bin/bash -G sudo,docker "${NEW_USER}"
else
    usermod -aG sudo,docker "${NEW_USER}"
fi
echo "${NEW_USER}:${USER_PASS}" | chpasswd

# Remove default live user 'mx' if a different user was chosen
if [[ "${NEW_USER}" != "mx" ]] && id -u mx >/dev/null 2>&1; then
    deluser --remove-home mx || true
    rm -f /etc/sudoers.d/90-mx
fi

# Generate unique SSH host keys for the installed machine
ssh-keygen -A

# Disable dhcp-auto if static IP was chosen
if [[ "${NET_MODE}" == "static" ]]; then
    update-rc.d dhcp-auto disable || true
fi

# Apply console keyboard setup
dpkg-reconfigure -f noninteractive keyboard-configuration || true

# Generate initramfs for installed kernel(s)
update-initramfs -c -k all

# Install GRUB bootloader
mkdir -p /etc/default/grub.d
cat > /etc/default/grub.d/99-mx-minimal.cfg <<'GRUBCFG'
GRUB_DISTRIBUTOR="MX Linux Minimal"
GRUB_TIMEOUT=3
GRUB_CMDLINE_LINUX_DEFAULT="quiet loglevel=3"
GRUBCFG

if [[ "${BOOT_MODE}" == "UEFI" ]]; then
    grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id="MX-Minimal" --recheck --removable
else
    grub-install --target=i386-pc --recheck "${TARGET_DISK}"
fi

update-grub
CHROOT_EOF

echo "[6/6] Syncing and unmounting..."
sync
cleanup

if yesno "Installation complete!\n\nRemove the installation media and reboot into your new MX Linux Minimal system now?"; then
    reboot
fi
