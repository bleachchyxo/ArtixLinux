#!/bin/bash
set -euo pipefail

REPO_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
MOUNT_ROOT=/mnt

die()            { printf 'Error: %s\n' "$*" >&2; exit 1; }
step()           { printf '\033[32m[+]\033[0m %s\n' "$*"; }
warn()           { printf '\033[33m[!]\033[0m %s\n' "$*" >&2; }
prompt_default() { local ans; read -rp "$1 [$2]: " ans; printf '%s\n' "${ans:-$2}"; }
confirm_wipe()   { local ans; read -rp "$1 [y/N]: " ans; [[ ${ans,,} == y* ]] || die "Aborted."; }

list_profiles() {
  local dir
  printf 'minimal\n'
  [[ -d $REPO_ROOT/profiles ]] || return 0
  for dir in "$REPO_ROOT/profiles"/*; do
    [[ -f $dir/install.sh ]] && basename "$dir"
  done
}

select_profile() {
  local profiles choice
  mapfile -t profiles < <(list_profiles)
  printf 'Profiles: %s\n' "${profiles[*]}"
  choice=$(prompt_default "Profile" "minimal")
  [[ " ${profiles[*]} " == *" $choice "* ]] || die "Unknown profile: $choice"
  PROFILE=$choice
}

select_disk() {
  local live_src live_disks="" rows names choice
  live_src=$(findmnt -rno SOURCE /run/artix/bootmnt 2>/dev/null || true)
  if [[ -n $live_src ]]; then
    live_disks=" $(lsblk -nsro NAME,TYPE "$live_src" 2>/dev/null | awk '$2=="disk" {printf "%s ", $1}' || true)"
  fi

  mapfile -t rows < <(lsblk -dno NAME,SIZE,PTTYPE,MODEL,TYPE |
    awk -v live="$live_disks" '$NF=="disk" && $1!~/^(loop|ram|zram)/ && (!length(live) || !index(live, " " $1 " ")) {$NF=""; print}')
  ((${#rows[@]})) || die "No disks detected."
  printf 'Available disks:\n'; printf '  %s\n' "${rows[@]}"

  names=("${rows[@]%% *}")
  choice=$(prompt_default "Disk" "${names[0]}")
  [[ " ${names[*]} " == *" $choice "* ]] || die "Invalid disk: $choice"
  DISK=/dev/$choice
  [[ -n ${live_disks// /} ]] || confirm_wipe "Live USB undetected. Confirm $DISK is not the installer?"
}

read_password() {
  local -n target=$1
  local label=$2 confirm
  while true; do
    read -rsp "$label: " target; echo
    read -rsp "Confirm $label: " confirm; echo
    [[ -n $target && $target == "$confirm" ]] && return
    echo "Empty or mismatched, retry."
  done
}

compute_layout_sizes() {
  local disk_gb=$(( $(blockdev --getsize64 "$DISK") >> 30 ))
  BOOT_SIZE=1G
  ROOT_GB=30
  ((disk_gb < 100)) && ROOT_GB=20
  ((disk_gb < 40))  && ROOT_GB=8
  ((disk_gb < 20))  && { BOOT_SIZE=512M; ROOT_GB=4; }
  if [[ $PROFILE != minimal ]] && ((ROOT_GB < 20)); then
    warn "Profile '$PROFILE' on a ${disk_gb}G disk (${ROOT_GB}G root) may run out of space."
  fi
}

partition_and_mount() {
  local table_type boot_type boot_flag="" prefix=""
  if [[ $FIRMWARE == UEFI ]]; then table_type=gpt boot_type=U; else table_type=dos boot_type=L boot_flag=",*"; fi

  umount -R "$MOUNT_ROOT" 2>/dev/null || true
  wipefs -af "$DISK" >/dev/null
  sfdisk --quiet --wipe always --wipe-partitions always "$DISK" <<EOF
label: $table_type
,$BOOT_SIZE,$boot_type$boot_flag
,${ROOT_GB}G,L
,,L
EOF
  udevadm settle

  [[ $DISK =~ ^/dev/(nvme[0-9]+n|mmcblk|loop|nbd)[0-9]+ ]] && prefix=p
  BOOT_PART=${DISK}${prefix}1 ROOT_PART=${DISK}${prefix}2 HOME_PART=${DISK}${prefix}3
  for part in "$BOOT_PART" "$ROOT_PART" "$HOME_PART"; do
    for _ in {1..30}; do [[ -b $part ]] && break; sleep 0.5; done
    [[ -b $part ]] || die "Partition $part missing."
  done

  if [[ $FIRMWARE == UEFI ]]; then
    mkfs.fat -F32 "$BOOT_PART" >/dev/null
  else
    mkfs.ext4 -qF "$BOOT_PART"
  fi
  mkfs.ext4 -qF "$ROOT_PART"
  mkfs.ext4 -qF "$HOME_PART"

  mount "$ROOT_PART" "$MOUNT_ROOT"
  mkdir -p "$MOUNT_ROOT/boot" "$MOUNT_ROOT/home"
  mount "$BOOT_PART" "$MOUNT_ROOT/boot"
  mount "$HOME_PART" "$MOUNT_ROOT/home"
}

install_base_system() {
  local pkgs=(base base-devel runit elogind-runit dbus-runit linux linux-firmware neovim sudo
              networkmanager networkmanager-runit grub git)
  [[ $FIRMWARE == UEFI ]] && pkgs+=(efibootmgr)
  case $(grep -m1 vendor_id /proc/cpuinfo) in
    *Intel*) pkgs+=(intel-ucode) ;;
    *AMD*)   pkgs+=(amd-ucode) ;;
  esac
  basestrap "$MOUNT_ROOT" "${pkgs[@]}"
  fstabgen -U "$MOUNT_ROOT" > "$MOUNT_ROOT/etc/fstab"
}

configure_base_system() {
  artix-chroot "$MOUNT_ROOT" /bin/bash -s -- "$FIRMWARE" "$NEW_HOSTNAME" "$NEW_USERNAME" "$DISK" <<'EOF'
set -euo pipefail
firmware=$1 hostname=$2 username=$3 disk=$4

ln -sf /usr/share/zoneinfo/UTC /etc/localtime
hwclock --systohc || true
sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
printf 'LANG=en_US.UTF-8\n' > /etc/locale.conf

printf '%s\n' "$hostname" > /etc/hostname
printf '127.0.0.1 localhost\n::1 localhost\n127.0.1.1 %s.localdomain %s\n' "$hostname" "$hostname" > /etc/hosts

useradd -m -G wheel "$username"
printf '%%wheel ALL=(ALL:ALL) ALL\n' > /etc/sudoers.d/10-wheel
chmod 440 /etc/sudoers.d/10-wheel
visudo -cf /etc/sudoers.d/10-wheel

for svc in dbus elogind NetworkManager; do
  [[ -d /etc/runit/sv/$svc ]] || { printf 'Missing service: %s\n' "$svc" >&2; exit 1; }
  ln -sfn "/etc/runit/sv/$svc" "/etc/runit/runsvdir/default/$svc"
done

if [[ $firmware == UEFI ]]; then
  grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB --removable
  grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB || true
else
  grub-install --target=i386-pc "$disk"
fi
grub-mkconfig -o /boot/grub/grub.cfg
EOF
  printf 'root:%s\n%s:%s\n' "$ROOT_PASS" "$NEW_USERNAME" "$USER_PASS" | artix-chroot "$MOUNT_ROOT" chpasswd
  unset ROOT_PASS USER_PASS
}

apply_selected_profile() {
  [[ $PROFILE == minimal ]] && return 0
  local script=$REPO_ROOT/profiles/$PROFILE/install.sh
  [[ -f $script ]] || die "Profile script missing: $script"
  step "Applying profile: $PROFILE"
  bash "$script" "$MOUNT_ROOT" "$NEW_USERNAME"
}

verify_bootable() {
  [[ -s "$MOUNT_ROOT/boot/vmlinuz-linux" && -s "$MOUNT_ROOT/boot/initramfs-linux.img" ]] || die "Missing kernel/initramfs."
  grep -q menuentry "$MOUNT_ROOT/boot/grub/grub.cfg" || die "Empty grub.cfg."
  if [[ $FIRMWARE == UEFI ]]; then
    [[ -f "$MOUNT_ROOT/boot/EFI/BOOT/BOOTX64.EFI" ]] || die "Missing UEFI fallback loader."
  else
    [[ $(od -An -tx1 -j510 -N2 "$DISK" | tr -d ' \n') == 55aa ]] || die "Missing MBR boot signature."
  fi
}

main() {
  [[ $EUID -eq 0 ]] || die "Run as root."
  [[ -d /sys/firmware/efi ]] && FIRMWARE=UEFI || FIRMWARE=BIOS

  select_disk
  confirm_wipe "Erase all data on $DISK?"
  select_profile
  NEW_HOSTNAME=$(prompt_default "Hostname" "artix")
  NEW_USERNAME=$(prompt_default "Username" "user")
  read_password ROOT_PASS "Root password"
  read_password USER_PASS "Password for $NEW_USERNAME"

  compute_layout_sizes
  step "Partitioning $DISK"
  partition_and_mount
  step "Installing base system"
  install_base_system
  step "Configuring base system"
  configure_base_system
  apply_selected_profile
  step "Verifying boot setup"
  verify_bootable
  umount -R "$MOUNT_ROOT" || warn "Could not unmount $MOUNT_ROOT cleanly."
  step "Done. Reboot and remove install media."
}

main "$@"
