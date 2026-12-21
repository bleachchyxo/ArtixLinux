# ArtixLinux

An opinionated, automated installer for deploying a minimal **Artix Linux** system built around **runit**, directly from the live ISO.

ArtixLinux automates the installation and configuration of a personal Artix Linux environment, from disk partitioning and base-system deployment to bootloader configuration and an optional graphical environment.

The installation is designed around a single live-ISO session, with a minimal base system and an optional graphical setup.

## Architecture

The installation consists of two stages:

| Stage | Script | Execution | Purpose |
|---|---|---|---|
| 1. Base System | `install.sh` | Live ISO | Prepares the disk, installs Artix Linux, configures the system and installs GRUB. |
| 2. Graphical Environment (optional) | `graphical.sh` | Live ISO, targeting the installed system through `artix-chroot` | Installs Xorg, builds suckless utilities and applies graphical and shell configuration. |

### Installation Profiles

- **Base System** — A minimal, bootable Artix Linux installation using runit.
- **Base System + Graphical Environment** — The base installation followed by the optional graphical setup before the first reboot.

## Features

- **Artix Linux** — A lightweight, systemd-free Linux distribution.
- **runit** — Init system and service supervision.
- **Automated installation** — Disk partitioning, filesystem creation and base-system deployment.
- **UEFI / BIOS support** — Automatic firmware detection and GRUB configuration.
- **System configuration** — Timezone, hostname, user accounts and passwords.
- **Networking** — NetworkManager with runit service integration.
- **Time synchronization** — OpenNTPD.
- **Graphical environment (optional)** — Xorg and a minimal suckless-based desktop.
- **Source builds** — Clones and builds dwm, st and dmenu.
- **Custom configuration** — X initialization, automatic X startup and shell configuration.

## Requirements

- An Artix Linux live ISO using **runit**.
- An active internet connection.
- Git available in the live environment.
- A target disk with at least **8 GB** of capacity.

The graphical installation is more comfortable with a larger disk. On smaller disks, the automatically allocated root partition may have limited space for additional packages.

## Installation

### 1. Boot the live ISO

Boot into the Artix Linux live environment and establish an internet connection.

### 2. Clone the repository

```bash
git clone https://github.com/bleachchyxo/ArtixLinux.git
cd ArtixLinux
```

### 3. Run the installer

```bash
sudo ./install.sh
```

### 4. Configure the installation

Follow the interactive prompts to configure:

- Target disk and installation confirmation.
- Installation profile.
- Timezone.
- Hostname.
- Username.
- Root and user passwords.

The installer handles the remaining installation process automatically.

### 5. Reboot

Once installation and boot verification are complete, reboot and remove the installation media.

## Disk Layout

The installer automatically partitions the selected disk into three partitions:

| Partition | Filesystem | Mount point |
|---|---|---|
| Boot | FAT32 (UEFI) / ext4 (BIOS) | `/boot` |
| Root | ext4 | `/` |
| Home | ext4 | `/home` |

Partition sizes are calculated according to disk capacity. The remaining available space is allocated to `/home`.

UEFI systems use a GPT partition table, while legacy BIOS systems use an MBR partition table.

## Graphical Environment

The optional graphical setup is handled by `graphical.sh`.

It installs the required packages into the target system, clones the suckless repositories, builds the software from source and deploys the included configuration files.

### Components

| Component | Purpose |
|---|---|
| Xorg | Display server |
| dwm | Window manager |
| st | Terminal emulator |
| dmenu | Application launcher |
| ALSA | Audio |
| dunst | Notifications |
| xcompmgr | Compositing |
| Xinit | X session initialization |

### Configuration

The graphical setup also:

- Clones dwm, st and dmenu into `~/.config/`.
- Builds and installs each utility from source.
- Installs the included `.xinitrc`.
- Configures automatic X startup on the first virtual terminal.
- Configures a custom Bash prompt.
- Enables the ALSA runit service.

After installation, logging in on the first virtual terminal automatically starts the graphical session.

## Installation Flow

```text
       Artix Linux Live ISO
                |
                v
         Clone Repository
                |
                v
            install.sh
                |
                v
        Firmware Detection
                |
                v
         Disk Partitioning
                |
                v
         Base Installation
                |
                v
        System Configuration
                |
                v
      +---------+----------+
      |                    |
      v                    v
   Base Only        graphical.sh
                           |
                           v
                     artix-chroot
                           |
                           v
                    Package Setup
                           |
                           v
                   Suckless Builds
                           |
                           v
                    Configuration
      |                    |
      +---------+----------+
                |
                v
          Boot Verification
                |
                v
             Unmount
                |
                v
              Reboot
```

## Repository Structure

```text
ArtixLinux/
├── Files/
│   └── xinitrc
├── install.sh
├── graphical.sh
└── README.md
```

## Troubleshooting

### Cannot identify installation media

The installer checks `/run/artix/bootmnt` to identify the live installation media and prevent it from being selected as the installation target.

If this check fails, the installer refuses to continue.

Verify that the live media is mounted correctly:

```bash
findmnt /run/artix/bootmnt
```

### Insufficient disk space

The installer calculates partition sizes automatically. On disks smaller than 20 GB, the root partition is particularly limited.

Consider using a larger target disk, especially when installing the graphical environment.

## Warning

**Installation is destructive.**

The selected target disk is wiped, repartitioned and formatted. All existing data on that disk will be permanently lost.

The installer excludes the detected live installation media from disk selection, but always verify the target device before confirming.

## License

No license specified.
