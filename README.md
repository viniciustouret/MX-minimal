# MX-Linux Minimal (SysVinit + SSH + Docker)

A minimal, headless, bootable BIOS + UEFI hybrid ISO built from scratch using **Debian 13 (`trixie`)** and the **MX Linux 25 (`Infinity`)** repository—running **SysVinit** (no `systemd`, no desktop environment) with **OpenSSH**, **Docker**, and a TUI disk installer working out of the box.

> [!WARNING]
> **Homelab Use Only — Work in Progress**
> This is an **unofficial, personal project** and is still a **work in progress**. It is intended **only for homelab and testing environments**, not production servers:
> - The user created during installation is **automatically added to the `docker` group** (which grants root-equivalent privileges on the host).
> - The live ISO ships with default credentials (`mx` / `mx`) and passwordless `sudo` for convenience during setup.
> - This project is not affiliated with or endorsed by the official MX Linux team.

## Why This Exists
Finding a modern server distribution without `systemd` is tough since `systemd` has become the industry standard. I built this project for my own homelab needs to get:
- **Debian's stability**
- **No `systemd`** (pure SysVinit)
- **Docker + SSH working out of the box**

While there is already a community **MX_CLI** edition, it is not up to date with the current MX Linux release—so I decided to build and maintain my own minimal image from scratch.

**Contributions are very welcome!** Feel free to open issues, suggest improvements, or submit pull requests.

## Downloads
Pre-built ISOs (e.g., `MX-Linux-25.3-minimal-amd64.iso`) and SHA256 checksums are published on the **GitHub Releases** page.

## What's Included
- **Base:** Minimal Debian 13 (`trixie`) + MX Linux 25 repository (`mx25-archive-keyring`)
- **Init:** `sysvinit-core` (`systemd-sysv` blocked via APT pinning)
- **Docker:** Debian's `docker.io`, `containerd`, `runc`, `docker-compose`, and `docker-buildx`, pre-configured for SysVinit (`cgroup2` mount + `native.cgroupdriver=cgroupfs` + `overlay2`) and started automatically on boot
- **Networking & Time:** `openssh-server`, automatic DHCP (`dhcpcd`), and `chrony` NTP time sync
- **Keyboard Support:** `kbd`, `console-data`, `console-setup`, and `keyboard-configuration` (includes `br-abnt2` and standard international layouts)
- **TUI Installer (`mx-installer` / `installer`):** Text-based installer with keyboard selection, automatic (BIOS/UEFI) or manual (`cfdisk`) partitioning, user/password setup, timezone, DHCP/static IP, fresh SSH host keys, and offline GRUB installation
- **System Info:** `fastfetch` pre-installed

## Live ISO Quick Start
- **Default Live Login:** `mx` / `mx` (root SSH login is disabled)
- **Install to Disk:** Run `sudo mx-installer` (or `sudo installer`)

## Building Locally
Requires `podman` or `docker` (uses a Debian Trixie builder container so it builds identically on any Linux host):

```bash
chmod +x build.sh scripts/*.sh
./build.sh
```

Build settings (MX version, Debian suite, default credentials, optional `SSH_PUBKEY`) can be customized in `config.env`. Output files are written to `out/`.

## Following MX Linux Releases (GitHub Actions)
`.github/workflows/build-iso.yml` checks the MX Linux release feed weekly (or on manual dispatch), rebuilds the ISO against the latest Debian + MX repositories, and publishes a new GitHub Release.

For major MX Linux releases (e.g., MX-25 → MX-27), update `MX_VERSION`, `MX_POINT_VERSION`, `MX_CODENAME`, `DEBIAN_SUITE`, and `MX_KEYRING_PKG` in `config.env` along with the base image in `Dockerfile`.
