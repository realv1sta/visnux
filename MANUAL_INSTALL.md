# Visnux Linux manual installation (quick guide)

This is the manual installation guide for Visnux Linux. It uses the published
`vimusl` repositories and is the manual equivalent of the bundled
`visnuxinstall` installer.

## Quickest way: use `leafstrap`

The live ISO includes `leafstrap`, a manual-install bootstrapper that
does almost everything for you: partitioning, formatting, mounting, `pacstrap`,
system configuration, init services, initramfs, bootloader, and Visnux KDE
branding (green color scheme, look-and-feel, icons, SDDM logo, Fastfetch).
GRUB is configured with clean `Visnux Linux` and `Visnux Linux (fallback
initramfs)` menu entries instead of Alpine's default entries.

It intentionally does **not** create your user account, set passwords, or set
the hostname — those stay manual.

Boot the ISO, connect to the network, then run:

```bash
leafstrap
```

It asks only which disk to erase, then uses these defaults:

- ext4 root filesystem
- VSX kernel (Arch kernel automatically for filesystems VSX cannot boot)
- OpenRC init
- KDE Plasma with Visnux branding
- GRUB bootloader (BIOS or UEFI auto-detected)
- Automatic GPU package selection

You can customize with flags without prompts:

```bash
leafstrap --disk /dev/sda --desktop kde --fs ext4 --init openrc --kernel auto
leafstrap --disk /dev/nvme0n1 --desktop xfce --fs btrfs --init dinit --yes
```

Other supported desktops: `gnome`, `cinnamon`, `mate`, `lxqt`, `lxde`, `base`
(Base/TTY). Other filesystems: `xfs`, `btrfs`, `f2fs`, `jfs`, `nilfs2`.
Bootloader option: `--bootloader limine` (UEFI only).

When it finishes, `/mnt` is still mounted and it prints the remaining manual
commands:

```bash
arch-chroot /mnt
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/lib/vimusl/bin
passwd
useradd -m -s /bin/bash -G wheel,audio,video,plugdev YOUR_USER
passwd YOUR_USER
printf 'YOUR_HOSTNAME\n' > /etc/hostname
printf '127.0.1.1   YOUR_HOSTNAME.localdomain YOUR_HOSTNAME\n' >> /etc/hosts
exit
umount -R /mnt
reboot
```

Use `leafstrap --help` for all options.

## Fully step-by-step manual method

If you prefer to do every command yourself (or want to understand what the
bootstrap tool does), follow the rest of this guide.

For other filesystems, init systems, desktops, Limine, or extra configuration,
see [MANUAL_INSTALL_ADVANCED.md](MANUAL_INSTALL_ADVANCED.md).

This guide assumes:

- UEFI boot (a BIOS section is included below)
- ext4 root filesystem
- OpenRC init
- GRUB bootloader
- KDE Plasma, Xfce, or Base/TTY desktop

> **Warning:** partitioning and formatting erase the selected disk. Replace
> `/dev/sda` with your actual disk (`lsblk` shows the available disks).

## 1. Boot the live ISO and connect to the network

Boot the Visnux ISO and open a root shell. Check networking:

```bash
curl -I https://github.com
```

For Wi-Fi, use `iwctl`:

```bash
iwctl
station list
station wlan0 scan
station wlan0 get-networks
station wlan0 connect "YOUR-SSID"
exit
```

## 2. Set your install choices (edit these)

Set these variables once in the live shell. Use `ROOT=${DISK}1` and leave
`ESP` empty for BIOS/Legacy installs.

```bash
# --- edit these values ---
DISK=/dev/sda
ESP=${DISK}1
ROOT=${DISK}2
BOOTMODE=uefi          # uefi or bios
HOSTNAME=visnux
USERNAME=visnux
PASSWORD=changeme
ROOT_PASSWORD=changeme
TIMEZONE=UTC
BOOT_DISK=$DISK

# desktop: kde, xfce, or base
DESKTOP=kde
# --- end edit ---
```

## 3. Partition, format, and mount

### UEFI (GPT)

```bash
wipefs -a "$DISK"
parted -s "$DISK" mklabel gpt
parted -s "$DISK" mkpart ESP fat32 1MiB 1025MiB
parted -s "$DISK" set 1 esp on
parted -s "$DISK" mkpart root ext4 1025MiB 100%
partprobe "$DISK" || true
udevadm settle

mkfs.fat -F 32 -n EFI "$ESP"
mkfs.ext4 -F -L Visnux "$ROOT"

mount "$ROOT" /mnt
mkdir -p /mnt/boot/efi
mount "$ESP" /mnt/boot/efi
```

### BIOS / Legacy (MBR)

If you are booting in BIOS mode, use `ROOT=${DISK}1`, `ESP=""`, and
`BOOTMODE=bios`, then run:

```bash
wipefs -a "$DISK"
parted -s "$DISK" mklabel msdos
parted -s "$DISK" mkpart primary ext4 1MiB 100%
parted -s "$DISK" set 1 boot on
partprobe "$DISK" || true
udevadm settle

mkfs.ext4 -F -L Visnux "$ROOT"
mount "$ROOT" /mnt
```

## 4. Create the vimusl pacman configuration

```bash
cat > /tmp/vimusl-pacman.conf <<'EOF'
[options]
Architecture = x86_64
CheckSpace
Color
ParallelDownloads = 5
SigLevel = Never
LocalFileSigLevel = Never

[vimusl]
Server = https://github.com/realv1sta/vimusl/releases/latest/download

[vimusl-extra]
Server = https://github.com/realv1sta/vimusl/releases/download/v1-extra

[vimusl-extra2]
Server = https://github.com/realv1sta/vimusl/releases/download/v1-extra2

[vimusl-multilib]
Server = https://github.com/realv1sta/vimusl/releases/download/v1-multilib
EOF
```

## 5. Install packages with pacstrap

This installs the VSX kernel, firmware, GRUB, OpenRC, the desktop base and the
desktop you selected in `DESKTOP`.

- `DESKTOP=kde` → `vimusl-desktop-kde`
- `DESKTOP=xfce` → `vimusl-desktop-xfce`
- `DESKTOP=base` → Base/TTY (no desktop environment)

```bash
if [ "$DESKTOP" = "kde" ]; then
    DESKTOP_PKGS="vimusl-desktop-kde"
elif [ "$DESKTOP" = "xfce" ]; then
    DESKTOP_PKGS="vimusl-desktop-xfce"
else
    DESKTOP_PKGS=""
fi

# Generic / VM graphics:
GPU_PKGS="mesa"
# AMD:   GPU_PKGS="mesa vulkan-radeon"
# Intel: GPU_PKGS="mesa vulkan-intel intel-media-driver"
# NVIDIA Nouveau: GPU_PKGS="mesa vulkan-nouveau"

if [ -n "$DESKTOP_PKGS" ]; then
    pacstrap -C /tmp/vimusl-pacman.conf -G -M /mnt \
      base base-devel \
      vsx-kernel vsx-kernel-headers \
      linux-firmware sof-firmware \
      vimusl-bootloaders \
      vimusl-init-openrc \
      vimusl-desktop-base $GPU_PKGS \
      $DESKTOP_PKGS
else
    pacstrap -C /tmp/vimusl-pacman.conf -G -M /mnt \
      base \
      vsx-kernel vsx-kernel-headers \
      linux-firmware sof-firmware \
      vimusl-bootloaders \
      vimusl-init-openrc \
      vimusl-desktop-base $GPU_PKGS
fi
```

## 6. Configure the installed system

Run this block as-is after editing the values at the top of the block. It
configures locale, keymap, hostname, timezone, users, OpenRC services,
initramfs filesystem support, GRUB, and the tty1/display-manager handoff.

```bash
genfstab -U /mnt > /mnt/etc/fstab
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /mnt/etc/resolv.conf

HAS_DESKTOP=1
[ "$DESKTOP" = "base" ] && HAS_DESKTOP=0

arch-chroot /mnt env \
    HOSTNAME="$HOSTNAME" USERNAME="$USERNAME" PASSWORD="$PASSWORD" \
    ROOT_PASSWORD="$ROOT_PASSWORD" TIMEZONE="$TIMEZONE" \
    BOOTMODE="$BOOTMODE" BOOT_DISK="$BOOT_DISK" DESKTOP="$HAS_DESKTOP" \
    /bin/bash <<'CHROOT'
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/lib/vimusl/bin

# Locale and console keymap (musl has C.UTF-8 built in; no locale-gen needed)
printf 'LANG=C.UTF-8\nLC_ALL=\n' > /etc/locale.conf


cat > /etc/conf.d/loadkmap <<'EOF'
KEYMAP="/usr/share/bkeymaps/us/us.bmap.gz"
EOF

# Hostname and hosts
printf '%s\n' "$HOSTNAME" > /etc/hostname
cat > /etc/hosts <<EOF
127.0.0.1   localhost
::1         localhost
127.0.1.1   $HOSTNAME.localdomain $HOSTNAME
EOF

# Timezone
if [ -e "/usr/share/zoneinfo/$TIMEZONE" ]; then
    ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
    printf '%s\n' "$TIMEZONE" > /etc/timezone
fi
hwclock --systohc 2>/dev/null || true

# Root, user, and sudo
printf 'root:%s\n' "$ROOT_PASSWORD" | chpasswd
GROUP_LIST="wheel,audio,video"
getent group plugdev >/dev/null 2>&1 && GROUP_LIST="$GROUP_LIST,plugdev"
useradd -m -s /bin/bash -G "$GROUP_LIST" "$USERNAME"
printf '%s:%s\n' "$USERNAME" "$PASSWORD" | chpasswd
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers
usermod -s /bin/bash root

# Init selection
printf 'openrc\n' > /etc/vimusl-init

# Initramfs: include every local filesystem driver the kernel provides
mkdir -p /etc/mkinitfs/features.d
cat > /etc/mkinitfs/features.d/visnux-root.modules <<'EOF'
kernel/fs/ext4
kernel/fs/ext2
kernel/fs/xfs
kernel/fs/btrfs
kernel/fs/f2fs
kernel/fs/jfs
kernel/fs/nilfs2
kernel/fs/ntfs3
kernel/fs/ntfs
kernel/fs/exfat
kernel/fs/udf
kernel/fs/isofs
kernel/fs/squashfs
kernel/fs/gfs2
kernel/fs/ocfs2
kernel/fs/fat
kernel/fs/nls
EOF

cat > /etc/mkinitfs/mkinitfs.conf <<'EOF'
features="ata base cdrom ext4 keymap kms mmc nvme raid scsi usb virtio ext2 ext3 xfs btrfs f2fs jfs vfat gfs2 ocfs2 squashfs visnux-root"
EOF

mkinitcpio -P

# Keep a fallback copy of each initramfs and refresh it on kernel updates
cat > /usr/local/bin/visnux-fallback-initramfs <<'EOF'
#!/bin/sh
for img in /boot/initramfs-*; do
    [ -s "$img" ] || continue
    case "$img" in
        *-fallback) continue ;;
    esac
    cp -f "$img" "${img}-fallback"
done
EOF
chmod 0755 /usr/local/bin/visnux-fallback-initramfs
mkdir -p /usr/share/libalpm/hooks
cat > /usr/share/libalpm/hooks/91-visnux-fallback-initramfs.hook <<'EOF'
[Trigger]
Operation = Install
Operation = Upgrade
Operation = Remove
Type = Path
Target = lib/modules/*
Target = etc/mkinitfs/*
Target = lib/firmware/*

[Action]
Description = Updating Visnux fallback initramfs images...
When = PostTransaction
Exec = /usr/local/bin/visnux-fallback-initramfs
EOF
/usr/local/bin/visnux-fallback-initramfs

# OpenRC services
rc-update add sysfs sysinit
rc-update add devfs sysinit
rc-update add dmesg sysinit
rc-update add udev sysinit
rc-update add udev-trigger sysinit
rc-update add udev-settle sysinit
rc-update del mdev sysinit 2>/dev/null || true
rc-update del hwdrivers sysinit 2>/dev/null || true
rm -f /etc/runlevels/sysinit/mdev /etc/runlevels/sysinit/hwdrivers

for svc in localmount machine-id loadkmap; do
    rc-update add "$svc" boot
done

for svc in udev-postmount cgroups dbus elogind seatd lightdm networkmanager sddm power-profiles-daemon alsa; do
    rc-update add "$svc" default 2>/dev/null || true
done

if [ "$DESKTOP" = "1" ]; then
    sed -i 's|^tty1::respawn:/sbin/getty|#tty1::respawn:/sbin/getty|' /etc/inittab 2>/dev/null || true
fi

if command -v dbus-uuidgen >/dev/null 2>&1; then
    dbus-uuidgen --ensure=/etc/machine-id
fi

# Xfce LightDM configuration
if [ -f /usr/bin/startxfce4 ]; then
    mkdir -p /etc/lightdm/lightdm.conf.d
    cat > /etc/lightdm/lightdm.conf.d/10-visnux.conf <<'EOF'
[LightDM]
logind-check-graphical=false

[Seat:*]
greeter-session=lightdm-gtk-greeter
user-session=xfce
EOF
fi

# GRUB configuration
# Write grub.cfg directly instead of running grub-mkconfig, so the menu shows
# clean Visnux entries rather than Alpine's defaults.
mkdir -p /etc/default /boot/grub
cat > /etc/default/grub <<'EOF'
GRUB_DISTRIBUTOR="Visnux Linux"
GRUB_DISABLE_OS_PROBER=false
GRUB_DISABLE_SUBMENU=true
GRUB_DISABLE_RECOVERY=true
GRUB_CMDLINE_LINUX_DEFAULT="loglevel=4"
EOF

ROOT_UUID=$(findmnt -no UUID /)

if [ "$BOOTMODE" = "uefi" ]; then
    if ! grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=Visnux; then
        grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=Visnux --removable
    fi
    mkdir -p /boot/efi/EFI/BOOT
    if [ -f /boot/efi/EFI/Visnux/grubx64.efi ]; then
        cp -f /boot/efi/EFI/Visnux/grubx64.efi /boot/efi/EFI/BOOT/BOOTX64.EFI || true
    fi
else
    grub-install --recheck "$BOOT_DISK"
fi

cat > /boot/grub/grub.cfg <<EOF
# Generated for Visnux Linux
set default="0"
set timeout="5"
set timeout_style="menu"

insmod serial
if serial --unit=0 --speed=115200; then
    terminal_input --append serial
    terminal_output --append serial
fi

menuentry 'Visnux Linux' --class visnux --class gnu-linux --class gnu --class os {
    insmod all_video
    set gfxpayload=keep
    insmod gzio
    insmod part_gpt
    insmod part_msdos
    insmod ext2
    insmod fat
    insmod xfs
    insmod btrfs
    insmod f2fs
    insmod jfs
    insmod nilfs2
    insmod search
    insmod search_fs_uuid
    search --no-floppy --fs-uuid --set=root $ROOT_UUID
    linux /boot/vmlinuz-vsx root=UUID=$ROOT_UUID rw loglevel=4
    initrd /boot/initramfs-vsx
}

menuentry 'Visnux Linux (fallback initramfs)' --class visnux --class gnu-linux --class gnu --class os {
    insmod all_video
    set gfxpayload=keep
    insmod gzio
    insmod part_gpt
    insmod part_msdos
    insmod ext2
    insmod fat
    insmod xfs
    insmod btrfs
    insmod f2fs
    insmod jfs
    insmod nilfs2
    insmod search
    insmod search_fs_uuid
    search --no-floppy --fs-uuid --set=root $ROOT_UUID
    linux /boot/vmlinuz-vsx root=UUID=$ROOT_UUID rw loglevel=4
    initrd /boot/initramfs-vsx-fallback
}
EOF
CHROOT

# arch-chroot mounts a temporary tmpfs on /tmp, so create the shared X11
# socket directory on the target root filesystem outside the chroot.
mkdir -p /mnt/tmp/.X11-unix
chown root:root /mnt/tmp/.X11-unix
chmod 1777 /mnt/tmp/.X11-unix
```

## 7. Unmount and reboot

```bash
umount -R /mnt
reboot
```

Remove the installation medium when the machine restarts.

## Next steps

After reboot, log in and connect to the network with NetworkManager (`nmtui`
or your desktop's network settings). To install extra packages inside the
installed system:

```bash
sudo pacman -Syu
sudo pacman -S firefox neovim fastfetch
```

See [MANUAL_INSTALL_ADVANCED.md](MANUAL_INSTALL_ADVANCED.md) for filesystem
choices, dinit/runit, Limine, other desktops, optional Visnux branding, and
troubleshooting.
