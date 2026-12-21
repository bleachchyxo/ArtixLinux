#!/bin/bash
set -euo pipefail

# ---------- helpers ----------
print_step()     { printf '\033[32m[+]\033[0m %s\n' "$*"; }
warn()           { printf '\033[33m[!]\033[0m %s\n' "$*" >&2; }
die()            { echo "Error: $*" >&2; exit 1; }
prompt_default() { local answer; read -rp "$1 [$2]: " answer; echo "${answer:-$2}"; }
confirm_or_die() { local answer; read -rp "$1 [y/N]: " answer; [[ ${answer,,} == y* ]] || die "Aborted."; }
require_match()  { [[ $2 =~ $1 ]] || die "Invalid $3: $2"; }   # $1=regex $2=value $3=label

read_confirmed_password() {   # $1=variable to fill, $2=label
  local -n password_target=$1; local confirmation
  while true; do
    read -rsp "$2: " password_target; echo
    read -rsp "Confirm $2: " confirmation; echo
    [[ -n $password_target && $password_target == "$confirmation" ]] && return
    echo "Empty or mismatched, try again."
  done
}

# ---------- questions (each one fills a global) ----------
select_disk() {
  local live_source live_disks disks names choice
  live_source=$(findmnt -rno SOURCE /run/artix/bootmnt || true)
  # every physical disk in the live medium's parent chain (partition, dm or loop -> disk)
  live_disks=" $(lsblk -nsro NAME,TYPE "$live_source" 2>/dev/null | awk '$2=="disk" {printf "%s ", $1}' || true)"

  mapfile -t disks < <(lsblk -dno NAME,SIZE,PTTYPE,MODEL,TYPE |
    awk -v live="$live_disks" '$NF=="disk" && $1!~/^(loop|ram|zram)/ && !index(live, " " $1 " ") {$NF=""; print}')
  ((${#disks[@]})) || die "No disks detected."
  echo "Available disks:"; printf '  %s\n' "${disks[@]}"

  names=("${disks[@]%% *}")
  choice=$(prompt_default "Choose a disk" "${names[0]}")
  [[ " ${names[*]} " == *" $choice "* ]] || die "Invalid disk: $choice"
  DISK=/dev/$choice
  [[ $live_disks != " " ]] || confirm_or_die "Live medium not identified. Is $DISK definitely NOT the installer USB?"
}

match_entry() {   # $1=directory $2=label $3=default -> prints the real (case-corrected) entry name
  local typed; typed=$(prompt_default "$2" "$3")
  find "$1" -mindepth 1 -maxdepth 1 -iname "$typed" -printf '%f\n' -quit | grep . || die "Invalid $2: $typed"
}

select_timezone() {   # continents only at the top level, then walks nested zones (America/Argentina/Buenos_Aires)
  local zone_root=/usr/share/zoneinfo regions=() region current entry
  for region in Africa America Antarctica Arctic Asia Atlantic Australia Europe Indian Pacific; do
    if [[ -d $zone_root/$region ]]; then regions+=("$region"); fi
  done
  echo "Available regions:"; printf '%s\n' "${regions[@]}" | column

  region=$(match_entry "$zone_root" Region America)
  [[ " ${regions[*]} " == *" $region "* ]] || die "Invalid region: $region"
  current=$zone_root/$region
  while true; do
    ls "$current" | column
    entry=$(match_entry "$current" City "$(find "$current" -mindepth 1 -maxdepth 1 ! -type d -printf '%f\n' | shuf -n1)")
    current+=/$entry
    [[ -d $current ]] || break
  done
  [[ $(head -c4 "$current") == TZif ]] || die "Not a timezone: ${current#"$zone_root"/}"
  TIMEZONE=${current#"$zone_root"/}
}

# ---------- disk ----------
prepare_disk() {   # partitions, formats and mounts $DISK; sets *_PARTITION
  local disk_gb boot_size=1G root_gb=30 table_type boot_type boot_flag="" prefix=""
  disk_gb=$(( $(blockdev --getsize64 "$DISK") >> 30 ))
  ((disk_gb < 100)) && root_gb=20
  ((disk_gb < 40))  && root_gb=8
  ((disk_gb < 20))  && boot_size=512M root_gb=4
  ((root_gb < 20))  && warn "Small disk: root will only be ${root_gb}G; expect to run low on space."
  if [[ $FIRMWARE == UEFI ]]; then table_type=gpt boot_type=U; else table_type=dos boot_type=L boot_flag=",*"; fi

  umount -R /mnt 2>/dev/null || true
  for device_path in $(lsblk -lnpo PATH "$DISK"); do
    umount "$device_path" 2>/dev/null || swapoff "$device_path" 2>/dev/null || true
  done
  [[ -z $(lsblk -nlo MOUNTPOINTS "$DISK") ]] || die "$DISK is still in use (mounted or swap); release it first."
  wipefs -af "$DISK" >/dev/null

  # sfdisk types: U=EFI System, L=Linux (83 on dos, Linux filesystem on gpt); "*"=bootable (BIOS only)
  sfdisk --quiet --wipe always --wipe-partitions always "$DISK" <<EOF
label: $table_type
,$boot_size,$boot_type$boot_flag
,${root_gb}G,L
,,L
EOF
  blockdev --rereadpt "$DISK" 2>/dev/null || true
  udevadm settle

  [[ $DISK == *[0-9] ]] && prefix=p   # nvme0n1p1, mmcblk0p1
  BOOT_PARTITION=${DISK}${prefix}1 ROOT_PARTITION=${DISK}${prefix}2 HOME_PARTITION=${DISK}${prefix}3
  for partition in "$BOOT_PARTITION" "$ROOT_PARTITION" "$HOME_PARTITION"; do
    for _ in {1..30}; do [[ -b $partition ]] && continue 2; sleep 0.5; done
    die "Partition $partition never appeared."
  done

  if [[ $FIRMWARE == UEFI ]]; then mkfs.fat -F32 "$BOOT_PARTITION" >/dev/null; else mkfs.ext4 -qF "$BOOT_PARTITION"; fi
  mkfs.ext4 -qF "$ROOT_PARTITION"
  mkfs.ext4 -qF "$HOME_PARTITION"

  mount "$ROOT_PARTITION" /mnt
  mkdir -p /mnt/boot /mnt/home
  mount "$BOOT_PARTITION" /mnt/boot
  mount "$HOME_PARTITION" /mnt/home
}

# ---------- system ----------
install_base_packages() {
  local packages=(base base-devel runit elogind-runit dbus-runit linux linux-firmware neovim sudo
                  networkmanager networkmanager-runit grub git)
  [[ $FIRMWARE == UEFI ]] && packages+=(efibootmgr)
  case $(grep -m1 vendor_id /proc/cpuinfo) in
    *Intel*) packages+=(intel-ucode) ;;
    *AMD*)   packages+=(amd-ucode) ;;
  esac
  basestrap /mnt "${packages[@]}"
  fstabgen -U /mnt > /mnt/etc/fstab
}

configure_system() {   # runs inside the new system; values arrive as arguments, never interpolated
  artix-chroot /mnt /bin/bash -s -- "$FIRMWARE" "$TIMEZONE" "$NEW_HOSTNAME" "$NEW_USERNAME" "$DISK" <<'EOF'
set -euo pipefail
firmware=$1 timezone=$2 hostname=$3 username=$4 disk=$5

ln -sf "/usr/share/zoneinfo/$timezone" /etc/localtime
hwclock --systohc || true
sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf

echo "$hostname" > /etc/hostname
printf '127.0.0.1 localhost\n::1 localhost\n127.0.1.1 %s.localdomain %s\n' "$hostname" "$hostname" > /etc/hosts

useradd -m -G wheel "$username"
echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/10-wheel
chmod 440 /etc/sudoers.d/10-wheel
visudo -cf /etc/sudoers.d/10-wheel

for service in dbus elogind NetworkManager; do
  [[ -d /etc/runit/sv/$service ]] || { echo "Missing runit service: $service" >&2; exit 1; }
  ln -sfn "/etc/runit/sv/$service" "/etc/runit/runsvdir/default/$service"
done

if [[ $firmware == UEFI ]]; then
  grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB --removable   # must work: firmware fallback path
  grub-install --target=x86_64-efi --efi-directory=/boot --bootloader-id=GRUB \
    || echo "Warning: NVRAM boot entry not created; the fallback loader will be used." >&2
else
  grub-install --target=i386-pc "$disk"
fi
grub-mkconfig -o /boot/grub/grub.cfg
EOF
  printf 'root:%s\n%s:%s\n' "$ROOT_PASSWORD" "$NEW_USERNAME" "$USER_PASSWORD" | artix-chroot /mnt chpasswd
  unset ROOT_PASSWORD USER_PASSWORD
}

verify_bootable() {   # refuse to say "success" for a system that cannot boot
  [[ -s /mnt/boot/vmlinuz-linux && -s /mnt/boot/initramfs-linux.img ]] || die "Kernel or initramfs missing in /boot."
  grep -q menuentry /mnt/boot/grub/grub.cfg                            || die "grub.cfg has no boot entries."
  if [[ $FIRMWARE == UEFI ]]; then
    [[ -f /mnt/boot/EFI/BOOT/BOOTX64.EFI ]]                            || die "UEFI fallback loader missing."
  else
    grep -aq GRUB < <(head -c 512 "$DISK")                             || die "GRUB not found in the MBR."
  fi
}

# ---------- main ----------
main() {
  [[ $EUID -eq 0 ]] || die "Please run as root."
  [[ -d /sys/firmware/efi ]] && FIRMWARE=UEFI || FIRMWARE=BIOS
  echo "DarkArtix Installer v0.4"
  echo "Firmware: $FIRMWARE"

  print_step "Choosing a disk"
  select_disk
  confirm_or_die "This will erase all data on $DISK. Continue?"

  print_step "Setting the region"
  select_timezone

  print_step "Hostname and username"
  NEW_HOSTNAME=$(prompt_default "Hostname" "artix")
  NEW_USERNAME=$(prompt_default "Username" "user")
  require_match '^[A-Za-z0-9][A-Za-z0-9-]{0,62}$' "$NEW_HOSTNAME" hostname
  require_match '^[a-z_][a-z0-9_-]{0,31}$'        "$NEW_USERNAME" username

  print_step "Passwords"
  read_confirmed_password ROOT_PASSWORD "Root password"
  read_confirmed_password USER_PASSWORD "Password for $NEW_USERNAME"

  print_step "Partitioning $DISK"
  prepare_disk

  print_step "Installing base system"
  install_base_packages

  print_step "Configuring system"
  configure_system

  print_step "Verifying boot setup"
  verify_bootable
  umount -R /mnt
  print_step "Installation complete. Please reboot and remove the installation media."
}

main "$@"
