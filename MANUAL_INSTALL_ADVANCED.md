# Visnux Linux manual installation — advanced options

> When manually entering the chroot, export the vimusl PATH first:
> `export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/lib/vimusl/bin`
> (commands such as `useradd`, `chpasswd`, and `rc-update` live in `/usr/sbin` or `/sbin`).

Read [MANUAL_INSTALL.md](MANUAL_INSTALL.md) first. This file covers the
non-default choices.

## Filesystems and kernels

The VSX kernel supports:

- ext2, ext3, ext4 (ext4 driver)
- XFS
- Btrfs
- VFAT, FAT, MSDOS
- ISO9660 and SquashFS

The Arch Linux kernel (`linux-arch`) supports those plus:

- F2FS, JFS, NILFS2, exFAT, NTFS3, UDF, GFS2, OCFS2

The live ISO includes mkfs tools for every supported filesystem. ReiserFS was
removed from current kernels, and Bcachefs/ZFS are not included in these
kernel packages.

To install on a filesystem other than ext4:

1. In the quick guide's partition step, replace `mkfs.ext4 -F -L Visnux "$ROOT"`
   with the matching command:

   | Filesystem | Command | Kernel |
   | --- | --- | --- |
   | ext4 | `mkfs.ext4 -F -L Visnux "$ROOT"` | VSX or Arch |
   | XFS | `mkfs.xfs -f -L Visnux "$ROOT"` | VSX or Arch |
   | Btrfs | `mkfs.btrfs -f -L Visnux "$ROOT"` | VSX or Arch |
   | F2FS | `mkfs.f2fs -f -l Visnux "$ROOT"` | Arch only |
   | JFS | `yes \| mkfs.jfs -q "$ROOT"` | Arch only |
   | NILFS2 | `mkfs.nilfs2 -f -L Visnux "$ROOT"` | Arch only |

2. For F2FS, JFS, or NILFS2, replace the kernel packages in the `pacstrap`
   command with:

   ```bash
   linux-arch linux-arch-headers
   ```

   and change the kernel/initramfs names in the GRUB entries from
   `/boot/vmlinuz-vsx` / `/boot/initramfs-vsx` / `/boot/initramfs-vsx-fallback`
   to `/boot/vmlinuz-arch` / `/boot/initramfs-arch` /
   `/boot/initramfs-arch-fallback`.

The quick guide's mkinitfs configuration already includes drivers for all of
these filesystems, so the initramfs will boot any kernel-supported root
filesystem.

The quick guide formats the ESP as FAT32 and root as ext4 with GRUB. If you
choose Btrfs subvolumes or LUKS/LVM, mount them at `/mnt` manually before
running `pacstrap`; the rest of the guide works the same way.

## Other desktop environments

The quick guide's variable check installs KDE, Xfce, or Base/TTY. Other
desktop metas can be installed directly:

| Desktop | Meta package | Display manager |
| --- | --- | --- |
| GNOME | `vimusl-desktop-gnome` | GDM |
| Cinnamon | `vimusl-desktop-cinnamon` | LightDM |
| MATE | `vimusl-desktop-mate` | LightDM |
| LXQt | `vimusl-desktop-lxqt` | LightDM |
| LXDE | `vimusl-desktop-lxde` | LightDM (LXDM optional) |

Add desktop application sets with:

```bash
sudo pacman -S vimusl-desktop-apps-common
sudo pacman -S vimusl-desktop-kde-apps    # or -xfce-apps, -gnome-apps, etc.
```

For GNOME, enable `gdm` (and `elogind`, `seatd`) in your init's service
directory. For the other desktops include `elogind`, `seatd` where needed, and
`lightdm`.

LightDM-based desktops also need the matching session set in
`/etc/lightdm/lightdm.conf.d/10-visnux.conf`: `user-session=xfce` for Xfce,
`cinnamon` for Cinnamon, `mate` for MATE, `lxqt` for LXQt, or `LXDE` for LXDE.
`leafstrap` configures this automatically.

## Other init systems

The quick guide uses OpenRC. For dinit or runit, install the matching init
package in the `pacstrap` step:

- `vimusl-init-dinit` instead of `vimusl-init-openrc`
- `vimusl-init-runit` instead of `vimusl-init-openrc`

Inside the chroot write the selected init name:

```bash
printf 'dinit\n' > /etc/vimusl-init   # or: printf 'runit\n'
```

### runit services

Inside the chroot:

```bash
mkdir -p /etc/runit/runsvdir/default
for svc in dbus elogind seatd lightdm networkmanager power-profiles-daemon sddm alsa; do
    [ -d "/etc/runit/sv/$svc" ] || continue
    ln -sfn "/etc/runit/sv/$svc" "/etc/runit/runsvdir/default/$svc"
done
for tty in 1 2 3 4 5 6 S0; do
    [ -d "/etc/runit/sv/getty-tty$tty" ] || continue
    ln -sfn "/etc/runit/sv/getty-tty$tty" "/etc/runit/runsvdir/default/getty-tty$tty"
done
```

For KDE or Xfce also remove the tty1 getty:

```bash
rm -f /etc/runit/runsvdir/default/getty-tty1
```

### dinit services

Inside the chroot:

```bash
mkdir -p /etc/dinit.d/boot.d /etc/dinit.d/desktop.d
ln -sfn ../desktop /etc/dinit.d/boot.d/desktop

for svc in dbus networkmanager power-profiles-daemon alsa; do
    [ -e "/etc/dinit.d/$svc" ] && ln -sfn "../$svc" "/etc/dinit.d/desktop.d/$svc"
done

# KDE:
for svc in elogind sddm; do
    [ -e "/etc/dinit.d/$svc" ] && ln -sfn "../$svc" "/etc/dinit.d/desktop.d/$svc"
done

# Xfce:
for svc in elogind seatd lightdm; do
    [ -e "/etc/dinit.d/$svc" ] && ln -sfn "../$svc" "/etc/dinit.d/desktop.d/$svc"
done
```

For KDE or Xfce also remove the tty1 dependency:

```bash
sed -i '/^depends-on[[:space:]]*=[[:space:]]*getty@tty1$/d' /etc/dinit.d/gettys
```

## Limine (UEFI only)

Limine needs the EFI System Partition mounted at `/mnt/boot` (inside the
chroot, `/boot`), not `/mnt/boot/efi`. Mount it there instead of the GRUB
layout:

```bash
mount "$ROOT" /mnt
mkdir -p /mnt/boot
mount "$ESP" /mnt/boot
```

Make sure the fallback initramfs block from the quick guide ran first so
`/boot/initramfs-vsx-fallback` exists. Replace the GRUB install part in the
quick guide's chroot block with:

```bash
ROOT_UUID=$(findmnt -no UUID /)
mkdir -p /boot/EFI/limine /boot/EFI/BOOT
cp -f /usr/share/limine/BOOTX64.EFI /boot/EFI/limine/BOOTX64.EFI

cat > /boot/EFI/limine/limine.conf <<EOF
timeout: 5

/Visnux Linux
    protocol: linux
    path: boot():/vmlinuz-vsx
    cmdline: root=UUID=$ROOT_UUID rw
    module_path: boot():/initramfs-vsx

/Visnux Linux (fallback initramfs)
    protocol: linux
    path: boot():/vmlinuz-vsx
    cmdline: root=UUID=$ROOT_UUID rw
    module_path: boot():/initramfs-vsx-fallback
EOF

cp -f /boot/EFI/limine/BOOTX64.EFI /boot/EFI/BOOT/BOOTX64.EFI
cp -f /boot/EFI/limine/limine.conf /boot/EFI/BOOT/limine.conf

# Find the ESP disk and partition number from lsblk, then register it:
efibootmgr --create --disk /dev/sdX --part 1 \
  --label "Visnux (Limine)" --loader '\EFI\limine\BOOTX64.EFI' --unicode
```

Replace `vmlinuz-vsx`/`initramfs-vsx` with the Arch kernel filenames if you
installed `linux-arch`.

## Optional Visnux branding and audio

To install the Visnux icon and Fastfetch config:

```bash
pacman -S --needed fastfetch vimusl-fastfetch-image pfetch

git clone --depth 1 https://github.com/realv1sta/visnux /tmp/visnux-assets
mkdir -p /etc/skel/.config/fastfetch /etc/fastfetch
mkdir -p /usr/share/icons/hicolor/scalable/apps /usr/share/pixmaps
cp -f /tmp/visnux-assets/visnux.svg /usr/share/icons/hicolor/scalable/apps/visnux.svg
cp -f /tmp/visnux-assets/visnux.png /usr/share/pixmaps/visnux.png
cp -f /tmp/visnux-assets/airootfs/etc/fastfetch/config.jsonc /etc/fastfetch/config.jsonc
cp -f /tmp/visnux-assets/airootfs/etc/fastfetch/visnux-ascii.txt /etc/fastfetch/visnux-ascii.txt
cp -f /tmp/visnux-assets/airootfs/etc/fastfetch/config.jsonc /etc/skel/.config/fastfetch/config.jsonc
cp -f /tmp/visnux-assets/airootfs/etc/fastfetch/visnux-ascii.txt /etc/skel/.config/fastfetch/visnux-ascii.txt
sed -i 's/"2": "38;2;65;45;15"/"2": "33"/' \
  /etc/fastfetch/config.jsonc /etc/skel/.config/fastfetch/config.jsonc
rm -rf /tmp/visnux-assets
```

The automated installer also creates a `visnux-audio-start` helper in
`/usr/local/bin/` and `/etc/xdg/autostart/visnux-audio.desktop` to start
PipeWire/WirePlumber/PipeWire-Pulse in non-systemd desktop sessions. You can
copy that block from `visnuxinstall.sh` if your desktop session does not start
audio automatically.

## Troubleshooting

- **`pacstrap` signature errors:** make sure `SigLevel = Never` is in
  `/tmp/vimusl-pacman.conf` and pass `-C /tmp/vimusl-pacman.conf`.
- **Kernel cannot find the root filesystem:** install `linux-arch` for
  F2FS/JFS/NILFS2/exFAT/NTFS3/UDF/GFS2/OCFS2, and make sure the mkinitfs
  `features` and `visnux-root.modules` steps from the quick guide ran before
  `mkinitcpio -P`.
- **No network after reboot:** NetworkManager is included by
  `vimusl-desktop-base`; enable `networkmanager` for your init system and
  connect with `nmtui` or your desktop's network settings.
- **UEFI boot entry not shown:** rerun `grub-install` with `--removable` and
  ensure the ESP is mounted at `/boot/efi` inside the chroot.
- **GRUB does not list the right kernel:** verify `/boot/grub/grub.cfg`
  references `/boot/vmlinuz-vsx` or `/boot/vmlinuz-arch` and the matching
  initramfs plus its `-fallback` copy.
- **GRUB menu looks like Alpine's or is missing the fallback entry:** the
  quick guide writes `/boot/grub/grub.cfg` directly with clean `Visnux Linux`
  and `Visnux Linux (fallback initramfs)` entries. Do not replace it with a
  plain `grub-mkconfig` run; regenerate the fallback image with
  `/usr/local/bin/visnux-fallback-initramfs` and rewrite `grub.cfg` from the
  quick guide block.
- **GNOME logs in and immediately returns to the login screen:** ensure
  `/tmp/.X11-unix` exists and is owned by `root:root` with mode `1777`:
  `mkdir -p /tmp/.X11-unix && chown root:root /tmp/.X11-unix && chmod 1777 /tmp/.X11-unix`.
  Without systemd-tmpfiles the GDM greeter can create that directory as
  `gdm`, causing user sessions to abort with
  `Failed to start X Wayland: Wrong ownership for directory "/tmp/.X11-unix"`.
  Reboot after fixing it. If doing this from the live ISO after mounting the
  installed root at `/mnt`, create `/mnt/tmp/.X11-unix` instead, outside
  `arch-chroot`.
