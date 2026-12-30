#!/bin/bash
set -u
set -o pipefail

USER_=""
PASSWORD=""
HOST=""
ROOT=""
INIT=""
DE=""
WIFI_SSID=""
WIFI_PASS=""
BOOTMODE_CHOICE="unset"
GPU_CHOICE=""
GPU_SET="false"
GPU_PKGS=""
GPU_LABEL=""
BOOTLOADER=""
ROOT_FSTYPE=""
ROOT_FS_PKGS=""
KERNEL_CHOICE=""
KERNEL_PKGS=""
KERNEL_IMAGE=""
INITRAMFS_IMAGE=""
FALLBACK_IMAGE=""
BL_PKGS=""
LOGFILE="/tmp/visnux_install.log"
VIMUSL_CONFIG="/tmp/visnux-vimusl.conf"
VIMUSL_SERVER="${VISNUX_VIMUSL_SERVER:-https://github.com/realv1sta/vimusl/releases/latest/download}"
VIMUSL_EXTRA_SERVER="${VISNUX_VIMUSL_EXTRA_SERVER:-https://github.com/realv1sta/vimusl/releases/download/v1-extra}"
VIMUSL_EXTRA2_SERVER="${VISNUX_VIMUSL_EXTRA2_SERVER:-https://github.com/realv1sta/vimusl/releases/download/v1-extra2}"
VIMUSL_MULTILIB_SERVER="${VISNUX_VIMUSL_MULTILIB_SERVER:-https://github.com/realv1sta/vimusl/releases/download/v1-multilib}"
VIMUSL_CACHE_BUNDLE_URL="${VISNUX_VIMUSL_CACHE_BUNDLE:-https://github.com/realv1sta/vimusl/releases/download/v1-extra/vimusl-packages.tar}"

resolve_kernel_packages() {
    case "$KERNEL_CHOICE" in
        arch)
            KERNEL_PKGS="linux-arch linux-arch-headers"
            KERNEL_IMAGE="vmlinuz-arch"
            INITRAMFS_IMAGE="initramfs-arch"
            FALLBACK_IMAGE="initramfs-arch"
            ;;
        vsx)
            KERNEL_PKGS="vsx-kernel vsx-kernel-headers"
            KERNEL_IMAGE="vmlinuz-vsx"
            INITRAMFS_IMAGE="initramfs-vsx"
            FALLBACK_IMAGE="initramfs-vsx"
            ;;
        *)
            return 1
            ;;
    esac
}

check_mount() {
    mountpoint -q /mnt
}

show_error_log() {
    grep -n -iE 'error|failed|fatal|not found|conflict|no space' "$LOGFILE" | tail -60 > /tmp/visnux_errors.log
    if [ -s /tmp/visnux_errors.log ]; then
        dialog --title "Installation Failed - Key Errors" --textbox /tmp/visnux_errors.log 20 75; clear
    fi
    dialog --title "Installation Failed - Error Log" --textbox "$LOGFILE" 20 75; clear
}

network_preflight_check() {
    local ok=true
    local msg=""

    if ! curl -s --max-time 5 -o /dev/null https://1.1.1.1; then
        msg="${msg}\n - No raw network connectivity (couldn't reach 1.1.1.1). Connect Wi-Fi (iwctl) or ethernet (dhcpcd) first."
        ok=false
    elif ! curl -s --max-time 5 -o /dev/null https://github.com; then
        msg="${msg}\n - Network is up but DNS resolution is failing. Check /etc/resolv.conf on this live session."
        ok=false
    fi

    local now_year
    now_year=$(date +%Y)
    if [ "$now_year" -lt 2024 ]; then
        msg="${msg}\n - System clock looks wrong (year $now_year). This breaks HTTPS certificate validation and can look exactly like a network failure. Run: timedatectl set-ntp true (or set-time manually)."
        ok=false
    fi

    if [ "$ok" == "false" ]; then
        dialog --title "Network Check Failed" --msgbox "Before installing, fix the following on THIS live session (not the target disk):$msg\n\nThen relaunch the installer." 0 0; clear
        return 1
    fi
    return 0
}

setup_chroot_dns() {
    rm -f /mnt/etc/resolv.conf
    cat <<EOF > /mnt/etc/resolv.conf
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF
}

setup_wifi_connection() {
    if [ -z "$WIFI_SSID" ]; then
        echo "=== No Wi-Fi SSID configured, skipping connection profile ===" >> "$LOGFILE"
        return 0
    fi

    echo "=== Writing NetworkManager connection profile for SSID: $WIFI_SSID ===" >> "$LOGFILE"

    mkdir -p /mnt/etc/NetworkManager/system-connections
    local uuid conn_file
    uuid=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || echo "$(date +%s)-0000-0000-0000-000000000000")
    conn_file="/mnt/etc/NetworkManager/system-connections/${WIFI_SSID}.nmconnection"

    {
        echo "[connection]"
        echo "id=$WIFI_SSID"
        echo "uuid=$uuid"
        echo "type=wifi"
        echo "autoconnect=true"
        echo ""
        echo "[wifi]"
        echo "mode=infrastructure"
        echo "ssid=$WIFI_SSID"
        echo ""
        if [ -n "$WIFI_PASS" ]; then
            echo "[wifi-security]"
            echo "key-mgmt=wpa-psk"
            echo "psk=$WIFI_PASS"
            echo ""
        fi
        echo "[ipv4]"
        echo "method=auto"
        echo ""
        echo "[ipv6]"
        echo "method=auto"
        echo "addr-gen-mode=default"
    } > "$conn_file"

    chmod 600 "$conn_file"
    chown root:root "$conn_file" 2>/dev/null || true
}


detect_gpus() {
    GPU_AMD=false
    GPU_INTEL=false
    GPU_NV_OPEN=false
    GPU_NV_OLD=false
    local dev class vendor id
    for dev in /sys/bus/pci/devices/*; do
        [ -r "$dev/class" ] || continue
        class=$(cat "$dev/class" 2>/dev/null)
        case "$class" in
            0x03*) ;;
            *) continue ;;
        esac
        vendor=$(cat "$dev/vendor" 2>/dev/null)
        id=$(cat "$dev/device" 2>/dev/null)
        case "$vendor" in
            0x1002) GPU_AMD=true ;;
            0x8086) GPU_INTEL=true ;;
            0x10de)
                if [ $((${id:-0x0})) -ge $((0x1e00)) ]; then
                    GPU_NV_OPEN=true
                else
                    GPU_NV_OLD=true
                fi
                ;;
        esac
    done
}

resolve_gpu_packages() {
    local list=""
    local names=""
    GPU_LABEL=""
    case "$GPU_CHOICE" in
        amd)
            list="mesa vulkan-radeon"
            GPU_LABEL="AMD (Mesa + Vulkan)"
            ;;
        intel)
            list="mesa vulkan-intel intel-media-driver"
            GPU_LABEL="Intel (Mesa + Vulkan + VA-API)"
            ;;
        nouveau)
            list="mesa vulkan-nouveau"
            GPU_LABEL="NVIDIA (open-source Nouveau)"
            ;;
        none)
            list="mesa"
            GPU_LABEL="Generic / VM (Mesa only)"
            ;;
        *)
            detect_gpus
            if [ "$GPU_AMD" == "true" ]; then list="$list mesa vulkan-radeon"; names="$names AMD"; fi
            if [ "$GPU_INTEL" == "true" ]; then list="$list mesa vulkan-intel intel-media-driver"; names="$names Intel"; fi
            if [ "$GPU_NV_OPEN" == "true" ] || [ "$GPU_NV_OLD" == "true" ]; then
                list="$list mesa vulkan-nouveau"
                names="$names NVIDIA(Nouveau)"
            fi
            if [ -z "$list" ]; then
                list="mesa"
                names=" no known GPU found (VM?) - Mesa only"
            fi
            GPU_LABEL="Auto-detected:$names"
            ;;
    esac
    GPU_PKGS=$(echo $list | tr ' ' '\n' | sort -u | tr '\n' ' ')
    GPU_PKGS=${GPU_PKGS% }
}

musl_bootloader_chroot_script() {
    case "$BOOTLOADER" in
        limine)
            cat <<BLEOF
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/lib/vimusl/bin
mkdir -p "$EFI_DIR/EFI/limine" "$EFI_DIR/EFI/BOOT"
if [ ! -f /usr/share/limine/BOOTX64.EFI ]; then
    echo "FATAL: /usr/share/limine/BOOTX64.EFI is missing; check that limine-efi-x86_64 is installed." >&2
    exit 1
fi
cp -f /usr/share/limine/BOOTX64.EFI "$EFI_DIR/EFI/limine/BOOTX64.EFI" || exit 1
if [ ! -s "/boot/$KERNEL_IMAGE" ] || [ ! -s "/boot/$INITRAMFS_IMAGE" ]; then
    echo "FATAL: could not locate /boot/$KERNEL_IMAGE or /boot/$INITRAMFS_IMAGE." >&2
    exit 1
fi
if [ ! -s "/boot/$FALLBACK_IMAGE" ]; then
    FALLBACK_IMAGE="$INITRAMFS_IMAGE"
fi

cat > "$EFI_DIR/EFI/limine/limine.conf" <<LIMINECONF
timeout: 5

/Visnux Linux
    protocol: linux
    path: boot():/$KERNEL_IMAGE
    cmdline: root=UUID=$ROOT_UUID rw
    module_path: boot():/$INITRAMFS_IMAGE

/Visnux Linux (fallback initramfs)
    protocol: linux
    path: boot():/$KERNEL_IMAGE
    cmdline: root=UUID=$ROOT_UUID rw
    module_path: boot():/$FALLBACK_IMAGE
LIMINECONF

if [ -f "$EFI_DIR/EFI/Microsoft/Boot/bootmgfw.efi" ]; then
    cat >> "$EFI_DIR/EFI/limine/limine.conf" <<'LIMINEWIN'

/Windows
    protocol: efi
    path: boot():/EFI/Microsoft/Boot/bootmgfw.efi
LIMINEWIN
fi

cp -f "$EFI_DIR/EFI/limine/BOOTX64.EFI" "$EFI_DIR/EFI/BOOT/BOOTX64.EFI" || exit 1
cp -f "$EFI_DIR/EFI/limine/limine.conf" "$EFI_DIR/EFI/BOOT/limine.conf" || exit 1

if [ "$UEFI_NVRAM_OK" = "true" ]; then
    efibootmgr --create --disk "$ESP_DISK" --part "$ESP_PARTNUM" --label "Visnux (Limine)" --loader '\EFI\limine\BOOTX64.EFI' --unicode || \
        echo "WARNING: could not create a firmware boot entry for Limine, relying on the fallback path EFI/BOOT/BOOTX64.EFI." >&2
fi
BLEOF
            ;;
        *)
            cat <<BLEOF
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/lib/vimusl/bin
if [ "$BOOT_MODE" = "uefi" ]; then
    if ! grub-install --target=x86_64-efi --efi-directory="$EFI_DIR" --bootloader-id=Visnux; then
        echo "WARNING: grub-install with NVRAM registration failed, retrying with --removable." >&2
        if ! grub-install --target=x86_64-efi --efi-directory="$EFI_DIR" --bootloader-id=Visnux --removable; then
            echo "FATAL: UEFI grub-install failed. Check that $EFI_DIR is your mounted FAT32 ESP." >&2
            exit 1
        fi
    fi

    mkdir -p "$EFI_DIR/EFI/BOOT"
    if [ -f "$EFI_DIR/EFI/Visnux/grubx64.efi" ]; then
        cp -f "$EFI_DIR/EFI/Visnux/grubx64.efi" "$EFI_DIR/EFI/BOOT/BOOTX64.EFI" || true
    elif [ -f "$EFI_DIR/EFI/BOOT/BOOTX64.EFI" ]; then
        :
    else
        echo "WARNING: no Visnux grubx64.efi was found under $EFI_DIR/EFI." >&2
    fi
else
    if [ -z "$GRUB_DISK" ]; then
        echo "FATAL: could not determine the target disk for BIOS grub-install." >&2
        exit 1
    fi
    if ! grub-install --recheck "$GRUB_DISK"; then
        echo "FATAL: BIOS grub-install to $GRUB_DISK failed." >&2
        exit 1
    fi
fi

mkdir -p /etc/default /boot/grub
touch /etc/default/grub
if grep -q '^#*GRUB_DISTRIBUTOR=' /etc/default/grub; then
    sed -i 's/^#*GRUB_DISTRIBUTOR=.*/GRUB_DISTRIBUTOR="Visnux Linux"/' /etc/default/grub
else
    echo 'GRUB_DISTRIBUTOR="Visnux Linux"' >> /etc/default/grub
fi
if grep -q '^#*GRUB_DISABLE_OS_PROBER=' /etc/default/grub; then
    sed -i 's/^#*GRUB_DISABLE_OS_PROBER=.*/GRUB_DISABLE_OS_PROBER=false/' /etc/default/grub
else
    echo 'GRUB_DISABLE_OS_PROBER=false' >> /etc/default/grub
fi
if grep -q '^#*GRUB_DISABLE_SUBMENU=' /etc/default/grub; then
    sed -i 's/^#*GRUB_DISABLE_SUBMENU=.*/GRUB_DISABLE_SUBMENU=true/' /etc/default/grub
else
    echo 'GRUB_DISABLE_SUBMENU=true' >> /etc/default/grub
fi
if grep -q '^#*GRUB_DISABLE_RECOVERY=' /etc/default/grub; then
    sed -i 's/^#*GRUB_DISABLE_RECOVERY=.*/GRUB_DISABLE_RECOVERY=true/' /etc/default/grub
else
    echo 'GRUB_DISABLE_RECOVERY=true' >> /etc/default/grub
fi
if grep -q '^#*GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub; then
    sed -i 's/^#*GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="loglevel=4"/' /etc/default/grub
else
    echo 'GRUB_CMDLINE_LINUX_DEFAULT="loglevel=4"' >> /etc/default/grub
fi
grub-mkconfig -o /boot/grub/grub.cfg || { echo "FATAL: grub-mkconfig failed." >&2; exit 1; }
sed -i "s/^\([[:space:]]*menuentry \)'[^']*, with Linux [^']*'/\1'Visnux Linux'/" /boot/grub/grub.cfg
grep -Fq "$KERNEL_IMAGE" /boot/grub/grub.cfg || { echo "FATAL: grub.cfg does not reference $KERNEL_IMAGE." >&2; exit 1; }
grep -Fq "$INITRAMFS_IMAGE" /boot/grub/grub.cfg || { echo "FATAL: grub.cfg does not reference $INITRAMFS_IMAGE." >&2; exit 1; }
BLEOF
            ;;
    esac
}

musl_kernel_finalize_chroot_script() {
    cat <<KHEAD
KERNEL_CHOICE="$KERNEL_CHOICE"
KERNEL_PKGS="$KERNEL_PKGS"
ROOT_UUID="$ROOT_UUID"
ROOT_FSTYPE="$ROOT_FSTYPE"
ROOT_FS_PKGS="$ROOT_FS_PKGS"
KERNEL_IMAGE="$KERNEL_IMAGE"
INITRAMFS_IMAGE="$INITRAMFS_IMAGE"
FALLBACK_IMAGE="$FALLBACK_IMAGE"
INIT="$INIT"
KHEAD
    cat <<'KBODY'
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/lib/vimusl/bin
set -o pipefail

VISNUX_REPORT=/root/visnux-boot-report.txt
: > "$VISNUX_REPORT"
vsay() { echo "$@" | tee -a "$VISNUX_REPORT"; }
vdie() { echo "FATAL: $*" | tee -a "$VISNUX_REPORT" >&2; exit 1; }

vsay "=== Visnux musl boot finalization ==="
vsay "Kernel selection: $KERNEL_CHOICE ($KERNEL_PKGS)"
vsay "Init selection: $INIT"
vsay "Root filesystem UUID: $ROOT_UUID"
vsay "Root filesystem type: ${ROOT_FSTYPE:-unknown}"

for fsp in $ROOT_FS_PKGS; do
    pacman -Q "$fsp" >/dev/null 2>&1 && continue
    if pacman -Si "$fsp" >/dev/null 2>&1; then
        vsay "Installing filesystem package: $fsp"
        pacman -S --needed --noconfirm "$fsp" 2>&1 | tee -a "$VISNUX_REPORT" || \
            vsay "WARNING: could not install optional filesystem package '$fsp'."
    else
        vsay "NOTE: filesystem package '$fsp' is not available in the vimusl repositories; skipping."
    fi
done

case "$INIT" in
    2) MUSL_INIT_PKG=vimusl-init-runit ;;
    3) MUSL_INIT_PKG=vimusl-init-dinit ;;
    *) MUSL_INIT_PKG=vimusl-init-openrc ;;
esac
for kp in $KERNEL_PKGS mkinitfs vimusl-initramfs vimusl-init "$MUSL_INIT_PKG"; do
    pacman -Q "$kp" >/dev/null 2>&1 || vdie "required package '$kp' is not installed."
done
vsay "Installed: $(pacman -Q $KERNEL_PKGS mkinitfs vimusl-initramfs vimusl-init "$MUSL_INIT_PKG" | tr '\n' ' ')"

[ -s "/boot/$KERNEL_IMAGE" ] || vdie "kernel image /boot/$KERNEL_IMAGE is missing."

want_suffix="-${KERNEL_IMAGE#vmlinuz}"
KREL=""
KREL_FALLBACK=""
for d in /lib/modules/* /usr/lib/modules/*; do
    [ -d "$d" ] || continue
    [ -s "$d/modules.dep" ] || continue
    [ -n "$KREL_FALLBACK" ] || KREL_FALLBACK=${d##*/}
    suffix=$(cat "$d/kernel-suffix" 2>/dev/null || true)
    if [ "$suffix" = "$want_suffix" ]; then
        KREL=${d##*/}
        break
    fi
done
[ -n "$KREL" ] || KREL="$KREL_FALLBACK"
[ -n "$KREL" ] || vdie "no usable kernel modules directory with modules.dep was found under /lib/modules."
KMODDIR="/lib/modules/$KREL"
[ -d "$KMODDIR" ] || KMODDIR="/usr/lib/modules/$KREL"
[ -s "$KMODDIR/modules.dep" ] || vdie "modules.dep for kernel $KREL is missing."
vsay "Kernel release (modules directory): $KREL"

KCONF="$KMODDIR/build/.config"
if [ -r "$KCONF" ]; then
    grep -q '^CONFIG_BLK_DEV_INITRD=y' "$KCONF" || vdie "kernel $KREL was built without CONFIG_BLK_DEV_INITRD."
    grep -qE '^CONFIG_RD_(GZIP|ZSTD|XZ|LZMA|BZIP2|LZ4|LZO)=y' "$KCONF" || vdie "kernel $KREL has no initramfs decompressor."
fi

# Make the initramfs filesystem-agnostic: enable every local filesystem
# feature shipped by mkinitfs, plus a custom feature covering kernel drivers
# such as exfat, ntfs3, nilfs2, udf and iso9660 that have no stock feature.
MKINITFS_CONF=/etc/mkinitfs/mkinitfs.conf
MKINITFS_FEATURES_DIR=/etc/mkinitfs/features.d
mkdir -p "$MKINITFS_FEATURES_DIR"
cat > "$MKINITFS_FEATURES_DIR/visnux-root.modules" <<'VFSMODS'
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
VFSMODS

current_features=""
if [ -f "$MKINITFS_CONF" ]; then
    current_features=$(sed -n 's/^features="\(.*\)"$/\1/p' "$MKINITFS_CONF" | tail -n 1)
fi
[ -n "$current_features" ] || current_features="ata base cdrom ext4 keymap kms mmc nvme raid scsi usb virtio"
for fsfeat in ext2 ext3 ext4 xfs btrfs f2fs jfs vfat gfs2 ocfs2 squashfs visnux-root; do
    case " $current_features " in
        *" $fsfeat "*) ;;
        *) current_features="$current_features $fsfeat" ;;
    esac
done
if [ -f "$MKINITFS_CONF" ]; then
    sed -i '/^features=/d' "$MKINITFS_CONF"
else
    : > "$MKINITFS_CONF"
fi
printf 'features="%s"\n' "$current_features" >> "$MKINITFS_CONF"
vsay "mkinitfs features: $current_features"

vsay "Rebuilding Alpine initramfs for $KERNEL_IMAGE -> $INITRAMFS_IMAGE"
if ! mkinitcpio -P </dev/null 2>&1 | tee -a "$VISNUX_REPORT"; then
    vdie "mkinitcpio -P failed while generating the Alpine initramfs."
fi
[ -s "/boot/$INITRAMFS_IMAGE" ] || vdie "initramfs /boot/$INITRAMFS_IMAGE was not created."

if gzip -t "/boot/$INITRAMFS_IMAGE" >/dev/null 2>&1; then
    INITLIST=/tmp/visnux-initrd.list
    if ! gzip -dc "/boot/$INITRAMFS_IMAGE" | cpio -t > "$INITLIST" 2>/dev/null; then
        vdie "the generated initramfs /boot/$INITRAMFS_IMAGE is not a valid gzip cpio archive."
    fi
    grep -q "modules/$KREL/modules.dep" "$INITLIST" || \
        vdie "the initramfs does not contain modules.dep for kernel $KREL."
    RFS="${ROOT_FSTYPE:-$(findmnt -no FSTYPE / 2>/dev/null || true)}"
    if [ -n "$RFS" ]; then
        case "$RFS" in
            ext2|ext3) RFS_DRIVERS="$RFS ext4" ;;
            vfat|msdos|fat) RFS_DRIVERS="$RFS vfat fat" ;;
            ntfs) RFS_DRIVERS="$RFS ntfs3 ntfs" ;;
            iso9660) RFS_DRIVERS="$RFS isofs" ;;
            fuse.*|fuseblk) RFS_DRIVERS="fuse" ;;
            *) RFS_DRIVERS="$RFS" ;;
        esac
        RFS_FOUND=false
        for rfs_drv in $RFS_DRIVERS; do
            if grep -Fq "/${rfs_drv}.ko" "$INITLIST" || grep -Fq "/${rfs_drv}.ko" "$KMODDIR/modules.builtin" 2>/dev/null; then
                RFS_FOUND=true
                break
            fi
        done
        if [ "$RFS_FOUND" == "true" ]; then
            vsay "Root filesystem driver '$RFS': present in the initramfs or built into the kernel."
        else
            vdie "kernel $KREL has no '$RFS' filesystem support in the initramfs or built in."
        fi
    fi
else
    vsay "NOTE: initramfs is not gzip-compressed; skipping cpio content check."
fi

vsay "Boot files in /boot:"
ls -lh /boot 2>&1 | tee -a "$VISNUX_REPORT"

vsay "Using kernel $KERNEL_IMAGE ($KERNEL_CHOICE) with initramfs $INITRAMFS_IMAGE"
KBODY
}

resolve_bootloader_packages() {
    case "$BOOTLOADER" in
        limine) BL_PKGS="limine efibootmgr" ;;
        *)
            BOOTLOADER="grub"
            if [ "${BOOT_MODE:-bios}" == "uefi" ]; then
                BL_PKGS="grub efibootmgr os-prober"
            else
                BL_PKGS="grub os-prober"
            fi
            ;;
    esac
}

write_vimusl_config() {
    cat > "$VIMUSL_CONFIG" <<EOF
[options]
Architecture = x86_64
CheckSpace
Color
ParallelDownloads = 5
# Packages are unsigned.  Disable signature-probing requests during pacstrap
# so already-cached packages need no network requests at all.
SigLevel = Never
LocalFileSigLevel = Never

[vimusl]
Server = $VIMUSL_SERVER
EOF
    if [ -n "$VIMUSL_EXTRA_SERVER" ]; then
        printf '\n[vimusl-extra]\nServer = %s\n' "$VIMUSL_EXTRA_SERVER" >> "$VIMUSL_CONFIG"
    fi
    if [ -n "$VIMUSL_EXTRA2_SERVER" ]; then
        printf '\n[vimusl-extra2]\nServer = %s\n' "$VIMUSL_EXTRA2_SERVER" >> "$VIMUSL_CONFIG"
    fi
    if [ -n "$VIMUSL_MULTILIB_SERVER" ]; then
        printf '\n[vimusl-multilib]\nServer = %s\n' "$VIMUSL_MULTILIB_SERVER" >> "$VIMUSL_CONFIG"
    fi
}

> "$LOGFILE"

dialog --title "Visnux Linux" --msgbox "Welcome to Visnux Linux! Before running the installer, partition your drives. Because we do NOT make your drives, do em yourself\n\n With love,\n v1sta_" 0 0; clear

if ! network_preflight_check; then
    exit 1
fi

while true; do
    case "$INIT" in
        1) INIT_LABEL="openrc" ;;
        2) INIT_LABEL="runit" ;;
        3) INIT_LABEL="dinit" ;;
        *) INIT_LABEL="" ;;
    esac
    case "$BOOTMODE_CHOICE" in
        auto) BOOTMODE_LABEL="Auto-detect" ;;
        uefi) BOOTMODE_LABEL="Force UEFI" ;;
        bios) BOOTMODE_LABEL="Force BIOS/Legacy" ;;
        *) BOOTMODE_LABEL="" ;;
    esac
    case "$DE" in
        1) DE_LABEL="KDE Plasma" ;;
        2) DE_LABEL="XFCE4" ;;
        3) DE_LABEL="Base/TTY (no desktop)" ;;
        *) DE_LABEL="" ;;
    esac
    MENU=$(dialog --title "Installation Menu" --menu "Choose an option" 24 78 12 \
        1 "User Account${USER_:+ [$USER_]}" \
        2 "Hostname${HOST:+ [$HOST]}" \
        3 "Root Password" \
        4 "Init System${INIT_LABEL:+ [$INIT_LABEL]}" \
        5 "Desktop Environment${DE_LABEL:+ [$DE_LABEL]}" \
        6 "Wi-Fi Setup (optional)" \
        7 "Boot Mode${BOOTMODE_LABEL:+ [$BOOTMODE_LABEL]}" \
        8 "GPU Drivers${GPU_LABEL:+ [$GPU_LABEL]}" \
        9 "Bootloader${BOOTLOADER:+ [$BOOTLOADER]}" \
        10 "Kernel${KERNEL_CHOICE:+ [$KERNEL_CHOICE]}" \
        11 "Install" 3>&1 1>&2 2>&3 3>&-)
    
    STATUS=$?
    clear

    if [ $STATUS -ne 0 ]; then
        break
    fi
    
    if [ "$MENU" == "1" ]; then
        while true; do
            USER_=$(dialog --title "User Creation" --inputbox "Please write a name for your user: " 0 0 3>&1 1>&2 2>&3 3>&-); clear
            [ -n "$USER_" ] && break
        done
        
        while true; do
            PASSWORD=$(dialog --title "Password" --insecure --passwordbox "Please make a password for: $USER_" 0 0 3>&1 1>&2 2>&3 3>&-); clear
            PASSWORD2=$(dialog --title "Password" --insecure --passwordbox "Please retype the password for: $USER_" 0 0 3>&1 1>&2 2>&3 3>&-); clear
            
            if [ -n "$PASSWORD" ] && [ "$PASSWORD" == "$PASSWORD2" ]; then
                dialog --title "Password Set!" --msgbox "Password has been set!" 0 0; clear
                break
            else
                dialog --title "Error" --msgbox "Passwords not match or were left empty. Try again." 0 0; clear
            fi
        done
    fi
    
    if [ "$MENU" == "2" ]; then
        while true; do
            HOST=$(dialog --title "Hostname" --inputbox "Create your hostname: " 0 0 3>&1 1>&2 2>&3 3>&-); clear
            [ -n "$HOST" ] && break
        done
        dialog --title "Success!" --msgbox "Your host name will be: $HOST." 0 0; clear
    fi
    
    if [ "$MENU" == "3" ]; then
        while true; do
            ROOT=$(dialog --title "Root password" --insecure --passwordbox "Please type in your root password: " 0 0 3>&1 1>&2 2>&3 3>&-); clear
            ROOT2=$(dialog --title "Root password" --insecure --passwordbox "Please retype your root password: " 0 0 3>&1 1>&2 2>&3 3>&-); clear
        
            if [ -n "$ROOT" ] && [ "$ROOT" == "$ROOT2" ]; then
                dialog --title "Root Password Set!" --msgbox "Your root password has been set!" 0 0; clear
                break
            else
                dialog --title "Error" --msgbox "Passwords not match or left empty. Try Again!" 0 0; clear
            fi
        done
    fi
   
    if [ "$MENU" == "4" ]; then
        CHOICE=$(dialog --title "Init System" --menu "Choose your init system:" 13 46 3 \
            1 "openrc" \
            2 "runit" \
            3 "dinit" 3>&1 1>&2 2>&3 3>&-); clear
        if [ -n "$CHOICE" ]; then
            INIT="$CHOICE"
        fi
    fi

    if [ "$MENU" == "5" ]; then
        CHOICE=$(dialog --title "Desktop Environment" --menu "Choose your desktop environment:" 12 52 3 \
            1 "KDE Plasma" \
            2 "XFCE4" \
            3 "Base/TTY (no desktop environment)" 3>&1 1>&2 2>&3 3>&-); clear
        if [ -n "$CHOICE" ]; then
            DE="$CHOICE"
        fi
    fi

    if [ "$MENU" == "6" ]; then
        dialog --title "Wi-Fi Setup" --yesno "Do you want to pre-configure a Wi-Fi network?\n\nOn ethernet? Choose No - NetworkManager handles wired connections automatically, no setup needed." 0 0
        if [ $? -eq 0 ]; then
            while true; do
                WIFI_SSID=$(dialog --title "Wi-Fi Setup" --inputbox "Enter the Wi-Fi network name (SSID): " 0 0 3>&1 1>&2 2>&3 3>&-); clear
                [ -n "$WIFI_SSID" ] && break
                dialog --title "Error" --msgbox "SSID cannot be empty." 0 0; clear
            done

            dialog --title "Wi-Fi Setup" --yesno "Is this an open network (no password)?" 0 0
            if [ $? -eq 0 ]; then
                WIFI_PASS=""
            else
                while true; do
                    WIFI_PASS=$(dialog --title "Wi-Fi Setup" --insecure --passwordbox "Enter the Wi-Fi password for: $WIFI_SSID" 0 0 3>&1 1>&2 2>&3 3>&-); clear
                    WIFI_PASS2=$(dialog --title "Wi-Fi Setup" --insecure --passwordbox "Retype the Wi-Fi password: " 0 0 3>&1 1>&2 2>&3 3>&-); clear
                    if [ -n "$WIFI_PASS" ] && [ "$WIFI_PASS" == "$WIFI_PASS2" ]; then
                        break
                    else
                        dialog --title "Error" --msgbox "Passwords do not match or were left empty. Try again." 0 0; clear
                    fi
                done
            fi
            dialog --title "Wi-Fi Set!" --msgbox "Wi-Fi network '$WIFI_SSID' will be pre-configured and auto-connect on first boot." 0 0; clear
        else
            WIFI_SSID=""
            WIFI_PASS=""
            clear
        fi
    fi

    if [ "$MENU" == "7" ]; then
        CHOICE=$(dialog --title "Boot Mode" --menu "Choose your bios down below:" 11 55 3 \
            1 "Auto-detect (recommended)" \
            2 "Force UEFI" \
            3 "Force BIOS / Legacy" 3>&1 1>&2 2>&3 3>&-); clear

        case "$CHOICE" in
            1) BOOTMODE_CHOICE="auto" ;;
            2) BOOTMODE_CHOICE="uefi" ;;
            3) BOOTMODE_CHOICE="bios" ;;
        esac

        if [ -n "$CHOICE" ]; then
            LABEL="Auto-detect"
            [ "$BOOTMODE_CHOICE" == "uefi" ] && LABEL="Force UEFI"
            [ "$BOOTMODE_CHOICE" == "bios" ] && LABEL="Force BIOS/Legacy"
            dialog --title "Boot Mode Set" --msgbox "Boot mode set to: $LABEL" 0 0; clear
        fi
    fi

    if [ "$MENU" == "8" ]; then
        CHOICE=$(dialog --title "GPU Drivers" --menu "Choose your GPU driver setup:" 14 74 5 \
            1 "Auto-detect (recommended)" \
            2 "AMD (Mesa + Vulkan)" \
            3 "Intel (Mesa + Vulkan + VA-API)" \
            4 "NVIDIA (open-source Nouveau)" \
            5 "Skip / VM (Mesa only)" 3>&1 1>&2 2>&3 3>&-); clear

        case "$CHOICE" in
            1) GPU_CHOICE="" ;;
            2) GPU_CHOICE="amd" ;;
            3) GPU_CHOICE="intel" ;;
            4) GPU_CHOICE="nouveau" ;;
            5) GPU_CHOICE="none" ;;
        esac

        if [ -n "$CHOICE" ]; then
            GPU_SET=true
            resolve_gpu_packages
            dialog --title "GPU Drivers Set" --msgbox "$GPU_LABEL\n\nPackages: $GPU_PKGS" 0 0; clear
        fi
    fi

    if [ "$MENU" == "9" ]; then
        CHOICE=$(dialog --title "Bootloader" --menu "Choose your bootloader:" 11 76 2 \
            1 "GRUB (BIOS + UEFI, dual-boot via os-prober)" \
            2 "Limine (UEFI only)" 3>&1 1>&2 2>&3 3>&-); clear

        case "$CHOICE" in
            1) BOOTLOADER="grub" ;;
            2) BOOTLOADER="limine" ;;
        esac

        if [ -n "$CHOICE" ]; then
            BL_NOTE=""
            [ "$BOOTLOADER" == "limine" ] && BL_NOTE="\n\nLimine needs your EFI partition mounted at /mnt/boot."
            dialog --title "Bootloader Set" --msgbox "Bootloader set to: $BOOTLOADER$BL_NOTE" 0 0; clear
        fi
    fi

    if [ "$MENU" == "10" ]; then
        CHOICE=$(dialog --title "Kernel Selection" --menu "Choose the kernel for your Visnux installation:" 11 74 2 \
            arch "Arch Linux kernel (linux-arch + linux-arch-headers)" \
            vsx "VSX kernel (vsx-kernel + vsx-kernel-headers)" 3>&1 1>&2 2>&3 3>&-); clear
        if [ -n "$CHOICE" ]; then
            KERNEL_CHOICE="$CHOICE"
            resolve_kernel_packages
            dialog --title "Kernel Set" --msgbox "Selected: $KERNEL_CHOICE\nPackages: $KERNEL_PKGS\nKernel image: /boot/$KERNEL_IMAGE\nInitramfs: /boot/$INITRAMFS_IMAGE" 0 0; clear
        fi
    fi

    if [ "$MENU" == "11" ]; then

        MISSING=""
        [ -z "$USER_" ] && MISSING="${MISSING}\n - User Account"
        [ -z "$HOST" ] && MISSING="${MISSING}\n - Hostname"
        [ -z "$ROOT" ] && MISSING="${MISSING}\n - Root Password"
        [ -z "$INIT" ] && MISSING="${MISSING}\n - Init System"
        [ -z "$DE" ] && MISSING="${MISSING}\n - Desktop Environment"
        [ "$BOOTMODE_CHOICE" == "unset" ] && MISSING="${MISSING}\n - Boot Mode"
        [ "$GPU_SET" != "true" ] && MISSING="${MISSING}\n - GPU Drivers"
        [ -z "$BOOTLOADER" ] && MISSING="${MISSING}\n - Bootloader"
        [ -z "$KERNEL_CHOICE" ] && MISSING="${MISSING}\n - Kernel"

        if [ -n "$MISSING" ]; then
            dialog --title "Missing Fields" --msgbox "Please configure the following options first:\n$MISSING" 0 0; clear
            continue
        fi

        if ! check_mount; then
            dialog --title "Mount Error" --msgbox "Nothing is mounted at /mnt! Please partition and mount your target drive before installing." 0 0; clear
            continue
        fi


        EFIVARS_PRESENT=false
        if [ -d /sys/firmware/efi/efivars ] && [ -n "$(ls -A /sys/firmware/efi/efivars 2>/dev/null)" ]; then
            EFIVARS_PRESENT=true
        fi

        case "$BOOTMODE_CHOICE" in
            uefi) BOOT_MODE="uefi" ;;
            bios) BOOT_MODE="bios" ;;
            auto|*)
                if [ "$EFIVARS_PRESENT" == "true" ]; then
                    BOOT_MODE="uefi"
                else
                    BOOT_MODE="bios"
                fi
                ;;
        esac

        EFI_DIR=""
        if mountpoint -q /mnt/boot/efi 2>/dev/null; then
            EFI_DIR="/boot/efi"
        elif mountpoint -q /mnt/boot 2>/dev/null; then
            EFI_DIR="/boot"
        fi

        if [ "$BOOT_MODE" == "uefi" ] && [ -z "$EFI_DIR" ]; then
            dialog --title "EFI Partition Not Found" --msgbox "You're installing for UEFI, but no EFI System Partition is mounted at /mnt/boot or /mnt/boot/efi.\n\nMount your FAT32 ESP at one of those paths (e.g. mount /dev/sda1 /mnt/boot/efi) and try again." 0 0; clear
            continue
        fi

        if [ "$BOOT_MODE" == "uefi" ] && [ -n "$EFI_DIR" ]; then
            ESP_FSTYPE=$(findmnt -no FSTYPE "/mnt${EFI_DIR}" 2>/dev/null)
            if [ "$ESP_FSTYPE" != "vfat" ]; then
                dialog --title "EFI Partition Warning" --yesno "The partition mounted at $EFI_DIR doesn't look like FAT32/vfat (detected: ${ESP_FSTYPE:-unknown}).\n\nA UEFI ESP must be formatted FAT32 or grub-install will fail. This is also required so an existing Windows/other-OS bootloader on the same ESP stays intact for dual-booting.\n\nContinue anyway?" 0 0
                if [ $? -ne 0 ]; then
                    clear
                    continue
                fi
                clear
            fi
        fi

        UEFI_NVRAM_OK=false
        if [ "$BOOT_MODE" == "uefi" ] && [ "$EFIVARS_PRESENT" == "true" ]; then
            UEFI_NVRAM_OK=true
        fi

        if [ "$BOOT_MODE" == "uefi" ] && [ "$EFIVARS_PRESENT" != "true" ]; then
            dialog --title "Warning: No EFI Variables" --yesno "You're installing for UEFI, but this live session doesn't have EFI variables available.\n\nGrub can still be installed, but no dedicated 'Visnux' entry can be registered in your firmware's boot menu - most firmwares will still boot it as the fallback, but not all.\n\nFor a proper boot entry, reboot the install media in UEFI mode instead.\n\nContinue anyway?" 0 0
            if [ $? -ne 0 ]; then
                clear
                continue
            fi
            clear
        fi

        if [ "$BOOTLOADER" != "grub" ]; then
            if [ "$BOOT_MODE" != "uefi" ]; then
                dialog --title "Bootloader Error" --msgbox "$BOOTLOADER only supports UEFI, but the installer is set to BIOS/Legacy.\n\nChoose GRUB in the Bootloader menu, or fix the Boot Mode." 0 0; clear
                continue
            fi
            if [ -z "$(findmnt -no UUID /mnt 2>/dev/null)" ]; then
                dialog --title "Bootloader Error" --msgbox "Could not read the UUID of the root partition mounted at /mnt, which $BOOTLOADER needs for its boot entry." 0 0; clear
                continue
            fi
        fi

        if [ "$BOOTLOADER" == "limine" ] && [ "$EFI_DIR" != "/boot" ]; then
            dialog --title "Bootloader Error" --msgbox "$BOOTLOADER keeps the kernel and initramfs on the EFI partition, so it must be mounted at /mnt/boot (not /mnt/boot/efi).\n\nRemount it there, or choose GRUB." 0 0; clear
            continue
        fi

        if [ "$BOOTLOADER" == "limine" ] && [ -n "$EFI_DIR" ]; then
            ESP_SIZE_MB=$(df -Pm "/mnt${EFI_DIR}" 2>/dev/null | awk 'NR==2 {print $2}')
            if [ -n "$ESP_SIZE_MB" ] && [ "$ESP_SIZE_MB" -lt 300 ]; then
                dialog --title "EFI Partition Small" --yesno "Your EFI partition is only ${ESP_SIZE_MB} MB. $BOOTLOADER stores the kernel and initramfs images on it, and they need roughly 200-300 MB (more with the fallback initramfs).\n\nContinue anyway?" 0 0
                if [ $? -ne 0 ]; then
                    clear
                    continue
                fi
                clear
            fi
        fi

        dialog --title "Warning!" --yesno "If you click confirm, Visnux Linux will install on your disk/partition at /mnt. THIS ACTION CANNOT BE REVERSED!\n\nSO do it at your own risk!!" 0 0
        
        STATUS=$?
        clear
      
        if [ $STATUS -ne 0 ]; then
            break
        else
            TIMEZONE=$(curl -s --max-time 5 https://ipinfo.io/timezone)
            if [ -z "$TIMEZONE" ] || [ ! -e "/usr/share/zoneinfo/$TIMEZONE" ]; then
                TIMEZONE="UTC"
            fi

            ROOT_PART=$(findmnt -no SOURCE /mnt 2>/dev/null)
            GRUB_DISK=""
            if [ -n "$ROOT_PART" ]; then
                PKNAME=$(lsblk -no pkname "$ROOT_PART" 2>/dev/null)
                [ -n "$PKNAME" ] && GRUB_DISK="/dev/$PKNAME"
            fi
            if [ "$BOOT_MODE" == "bios" ] && [ -z "$GRUB_DISK" ]; then
                echo "WARNING: could not auto-detect the target disk from /mnt (findmnt/lsblk gave nothing usable)." >> "$LOGFILE"
            fi

            ROOT_UUID=$(findmnt -no UUID /mnt 2>/dev/null)
            [ -z "$ROOT_UUID" ] && ROOT_UUID=$(blkid -s UUID -o value "$ROOT_PART" 2>/dev/null)
            ROOT_FSTYPE=$(findmnt -no FSTYPE /mnt 2>/dev/null | head -n 1 | tr -cd 'A-Za-z0-9._-')
            [ -n "$ROOT_FSTYPE" ] || ROOT_FSTYPE="ext4"
            ROOT_FS_PKGS=""
            case "$ROOT_FSTYPE" in
                ext2|ext3|ext4) ROOT_FS_PKGS="e2fsprogs" ;;
                vfat|msdos|fat) ROOT_FS_PKGS="dosfstools" ;;
                xfs) ROOT_FS_PKGS="xfsprogs" ;;
                btrfs) ROOT_FS_PKGS="btrfs-progs" ;;
                f2fs) ROOT_FS_PKGS="f2fs-tools" ;;
                jfs) ROOT_FS_PKGS="jfsutils" ;;
                reiserfs) ROOT_FS_PKGS="reiserfsprogs" ;;
                exfat) ROOT_FS_PKGS="exfatprogs" ;;
                ntfs|ntfs3) ROOT_FS_PKGS="ntfs-3g ntfsprogs" ;;
                nilfs2) ROOT_FS_PKGS="nilfs-utils" ;;
                bcachefs) ROOT_FS_PKGS="bcachefs-tools" ;;
                udf) ROOT_FS_PKGS="udftools" ;;
                *) ;;
            esac

            # The VSX kernel is intentionally slim and only ships ext4 (and
            # built-in ext2/3), btrfs, xfs, vfat/fat/msdos, iso9660 and squashfs.
            # For every other kernel-supported local filesystem, offer to use
            # the Arch Linux kernel, whose modules cover f2fs, jfs, nilfs2,
            # exfat, ntfs3, udf, gfs2 and ocfs2 as well.
            ARCH_KERNEL_FSTYPES="ext2 ext3 ext4 xfs btrfs f2fs jfs nilfs2 exfat ntfs ntfs3 udf iso9660 squashfs gfs2 ocfs2 vfat msdos fat"
            case " $ARCH_KERNEL_FSTYPES " in
                *" $ROOT_FSTYPE "*) FS_KERNEL_SUPPORTED=true ;;
                *) FS_KERNEL_SUPPORTED=false ;;
            esac
            if [ "$FS_KERNEL_SUPPORTED" != "true" ]; then
                dialog --title "Unsupported Filesystem" --msgbox "Neither the VSX kernel nor the Arch Linux kernel provides a root filesystem driver for '$ROOT_FSTYPE'.\n\nSupported filesystems: $ARCH_KERNEL_FSTYPES" 0 0
                clear
                continue
            fi
            if [ "$KERNEL_CHOICE" == "vsx" ]; then
                case " ext2 ext3 ext4 xfs btrfs vfat msdos fat iso9660 squashfs " in
                    *" $ROOT_FSTYPE "*)
                        VSX_SUPPORTS_FSTYPE=true
                        ;;
                    *)
                        VSX_SUPPORTS_FSTYPE=false
                        ;;
                esac
                if [ "$VSX_SUPPORTS_FSTYPE" != "true" ]; then
                    if dialog --title "Filesystem Kernel Support" --yesno "The selected VSX kernel does not include the '$ROOT_FSTYPE' filesystem driver.\n\nSwitch this installation to the Arch Linux kernel (linux-arch), which supports '$ROOT_FSTYPE'?" 0 0; then
                        KERNEL_CHOICE="arch"
                        resolve_kernel_packages
                        clear
                    else
                        dialog --title "Unsupported Filesystem" --msgbox "The VSX kernel cannot boot a '$ROOT_FSTYPE' root filesystem.\n\nChoose the Arch Linux kernel in the Kernel menu, or use a different filesystem." 0 0
                        clear
                        continue
                    fi
                fi
            fi

            echo "=== Root filesystem: $ROOT_FSTYPE (kernel: $KERNEL_CHOICE, packages: ${ROOT_FS_PKGS:-none}) ===" >> "$LOGFILE"
            ESP_DEV=""
            ESP_DISK=""
            ESP_PARTNUM=""
            if [ -n "$EFI_DIR" ]; then
                ESP_DEV=$(findmnt -no SOURCE "/mnt${EFI_DIR}" 2>/dev/null)
                ESP_PKNAME=$(lsblk -no pkname "$ESP_DEV" 2>/dev/null)
                [ -n "$ESP_PKNAME" ] && ESP_DISK="/dev/$ESP_PKNAME"
                ESP_PARTNUM=$(cat "/sys/class/block/$(basename "$ESP_DEV")/partition" 2>/dev/null)
            fi
            resolve_bootloader_packages
            resolve_gpu_packages
            INIT_OK=true
            echo "=== Installing Visnux - be a tree <3 ==="
            resolve_kernel_packages
            # musl installation
            write_vimusl_config
                # A reused target can retain an old vimusl sync database, which
                # makes pacstrap request package versions that were retired from
                # the rolling release.  Force a fresh database fetch.
                rm -f /mnt/var/lib/pacman/sync/vimusl.db \
                      /mnt/var/lib/pacman/sync/vimusl.files \
                      /mnt/var/lib/pacman/sync/vimusl.db.tar.gz \
                      /mnt/var/lib/pacman/sync/vimusl.files.tar.gz \
                      /mnt/var/lib/pacman/sync/vimusl-extra.db \
                      /mnt/var/lib/pacman/sync/vimusl-extra.files \
                      /mnt/var/lib/pacman/sync/vimusl-extra.db.tar.gz \
                      /mnt/var/lib/pacman/sync/vimusl-extra.files.tar.gz \
                      /mnt/var/lib/pacman/sync/vimusl-extra2.db \
                      /mnt/var/lib/pacman/sync/vimusl-extra2.files \
                      /mnt/var/lib/pacman/sync/vimusl-extra2.db.tar.gz \
                      /mnt/var/lib/pacman/sync/vimusl-extra2.files.tar.gz \
                      /mnt/var/lib/pacman/sync/vimusl-multilib.db \
                      /mnt/var/lib/pacman/sync/vimusl-multilib.files \
                      /mnt/var/lib/pacman/sync/vimusl-multilib.db.tar.gz \
                      /mnt/var/lib/pacman/sync/vimusl-multilib.files.tar.gz \
                      /mnt/var/cache/pacman/pkg/*.part 2>/dev/null || true
                case "$INIT" in
                    2) MUSL_INIT_NAME="runit"; MUSL_INIT_PKG="vimusl-init-runit" ;;
                    3) MUSL_INIT_NAME="dinit"; MUSL_INIT_PKG="vimusl-init-dinit" ;;
                    *) INIT="1"; MUSL_INIT_NAME="openrc"; MUSL_INIT_PKG="vimusl-init-openrc" ;;
                esac
                CORE_PKGS="eudev eudev-openrc udev-init-scripts-openrc dbus dbus-openrc polkit networkmanager networkmanager-openrc networkmanager-wifi networkmanager-cli"
                if [ "$DE" == "1" ] || [ "$DE" == "2" ]; then
                    MUSL_PKGS="base base-devel $KERNEL_PKGS linux-firmware sof-firmware $BL_PKGS vimusl-bootloaders vimusl-desktop-base $GPU_PKGS $MUSL_INIT_PKG"
                    if [ "$DE" == "1" ]; then
                        MUSL_PKGS="$MUSL_PKGS vimusl-desktop-kde"
                    else
                        MUSL_PKGS="$MUSL_PKGS vimusl-desktop-xfce"
                    fi
                else
                    # Base/TTY still gets the common desktop runtime (Xorg,
                    # PipeWire, NetworkManager, fonts, ncurses/clear) and the
                    # selected GPU drivers, so Cinnamon/MATE/LXQt can be
                    # installed later without a minimal-system dependency gap.
                    # No display manager or desktop environment is installed.
                    MUSL_PKGS="base $KERNEL_PKGS linux-firmware sof-firmware $BL_PKGS vimusl-desktop-base $GPU_PKGS $MUSL_INIT_PKG"
                    echo "=== base/TTY install: desktop base runtime + selected GPU drivers, no desktop environment packages ===" >> "$LOGFILE"
                fi
                echo "=== musl package set: $MUSL_PKGS ===" >> "$LOGFILE"
                if [ "$INIT_OK" == "true" ] && [ -n "$VIMUSL_CACHE_BUNDLE_URL" ] && [ "$VIMUSL_CACHE_BUNDLE_URL" != "none" ]; then
                    mkdir -p /mnt/var/cache/pacman/pkg
                    cache_part=/mnt/var/cache/pacman/pkg/vimusl-packages.tar.part
                    cache_ok=false
                    for cache_attempt in 1 2 3; do
                        echo "=== Downloading vimusl package cache bundle (attempt $cache_attempt/3) ===" | tee -a "$LOGFILE"
                        if [ -s "$cache_part" ]; then
                            curl_cache_args=(-fL --retry 5 --retry-delay 5 --connect-timeout 30 -C -)
                        else
                            curl_cache_args=(-fL --retry 5 --retry-delay 5 --connect-timeout 30)
                        fi
                        if curl "${curl_cache_args[@]}" -o "$cache_part" "$VIMUSL_CACHE_BUNDLE_URL" 2>&1 | tee -a "$LOGFILE"; then
                            if tar --no-same-owner -xf "$cache_part" -C /mnt/var/cache/pacman/pkg 2>&1 | tee -a "$LOGFILE"; then
                                cache_ok=true
                                rm -f "$cache_part"
                                break
                            fi
                            echo "WARNING: could not extract package cache bundle; retrying." | tee -a "$LOGFILE"
                            rm -f "$cache_part"
                        fi
                        echo "WARNING: package cache bundle download failed (attempt $cache_attempt/3)." | tee -a "$LOGFILE"
                        sleep $((cache_attempt * 5))
                    done
                    if [ "$cache_ok" != "true" ]; then
                        echo "WARNING: continuing without cache bundle; pacstrap will download packages individually." | tee -a "$LOGFILE"
                        rm -f "$cache_part"
                    fi
                fi
                if [ "$INIT_OK" == "true" ]; then
                    MUSL_PACSTRAP_OK=false
                    for pacstrap_attempt in 1 2 3 4 5 6 7 8; do
                        rm -f /mnt/var/cache/pacman/pkg/*.part 2>/dev/null || true
                        if [ "$pacstrap_attempt" -gt 1 ]; then
                            rm -f /mnt/var/lib/pacman/sync/vimusl*.db* \
                                  /mnt/var/lib/pacman/sync/vimusl*.files* 2>/dev/null || true
                        fi
                        if pacstrap -C "$VIMUSL_CONFIG" -G -M /mnt $MUSL_PKGS 2>&1 | tee -a "$LOGFILE"; then
                            MUSL_PACSTRAP_OK=true
                            break
                        fi
                        pacstrap_wait=$((pacstrap_attempt * 10))
                        echo "WARNING: musl pacstrap failed (attempt $pacstrap_attempt/8); refreshing databases and retrying in ${pacstrap_wait}s..." | tee -a "$LOGFILE"
                        sleep "$pacstrap_wait"
                    done
                    [ "$MUSL_PACSTRAP_OK" == "true" ] || INIT_OK=false
                fi

                if [ "$INIT_OK" == "true" ]; then
                    genfstab -U /mnt > /mnt/etc/fstab
                    setup_chroot_dns
                    setup_wifi_connection

                    arch-chroot /mnt /bin/bash 2>&1 <<EOF | tee -a "$LOGFILE"
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/lib/vimusl/bin
echo -e "nameserver 1.1.1.1\nnameserver 8.8.8.8" > /etc/resolv.conf

# musl provides C.UTF-8 natively; there is no locale-gen in this base.
printf 'LANG=C.UTF-8\nLC_ALL=\n' > /etc/locale.conf

cat <<'KEYMAPEOF' > /etc/conf.d/loadkmap
KEYMAP="/usr/share/bkeymaps/us/us.bmap.gz"
KEYMAPEOF

echo "$HOST" > /etc/hostname
cat <<HOSTSEOF > /etc/hosts
127.0.0.1   localhost
::1         localhost
127.0.1.1   $HOST.localdomain $HOST
HOSTSEOF

if [ -e "/usr/share/zoneinfo/$TIMEZONE" ]; then
    ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
    echo "$TIMEZONE" > /etc/timezone
fi
hwclock --systohc 2>/dev/null || true

cat <<OSSEOF > /usr/lib/os-release
NAME="Visnux"
PRETTY_NAME="Visnux Linux"
ID=visnux
ID_LIKE=alpine
BUILD_ID=rolling
ANSI_COLOR="38;2;85;255;85"
HOME_URL="https://github.com/realv1sta/visnux"
DOCUMENTATION_URL="https://github.com/realv1sta/visnux"
LOGO=visnux
LIBC=musl
OSSEOF
ln -sf ../usr/lib/os-release /etc/os-release

mkdir -p /etc/skel/.config
mkdir -p /usr/share/icons/hicolor/scalable/apps
mkdir -p /usr/share/pixmaps

mkdir -p /etc/skel/.config/fastfetch

if git clone https://github.com/beamyyl/kitty /tmp/kitty-skel; then
    cp -r /tmp/kitty-skel/* /etc/skel/.config/ 2>/dev/null || true
    rm -rf /tmp/kitty-skel
else
    echo "WARNING: could not clone beamyyl/kitty, /etc/skel/.config/kitty not seeded" >&2
fi

if git clone https://github.com/realv1sta/visnux.git /tmp/visnux-assets; then
    [ -f /tmp/visnux-assets/visnux.svg ] && cp /tmp/visnux-assets/visnux.svg /usr/share/icons/hicolor/scalable/apps/visnux.svg
    [ -f /tmp/visnux-assets/visnux.png ] && cp /tmp/visnux-assets/visnux.png /usr/share/pixmaps/visnux.png
    if [ -f /tmp/visnux-assets/colorlogo.sh ]; then
        chmod +x /tmp/visnux-assets/colorlogo.sh
        (cd /tmp/visnux-assets && ./colorlogo.sh > /etc/skel/.config/fastfetch/logo.txt) || echo "WARNING: colorlogo.sh failed, keeping empty logo.txt" >&2
    else
        echo "WARNING: colorlogo.sh not found in visnux repo, keeping logo.txt empty" >&2
    fi
    if [ -f /tmp/visnux-assets/airootfs/etc/fastfetch/config.jsonc ] && [ -f /tmp/visnux-assets/airootfs/etc/fastfetch/visnux-ascii.txt ]; then
        mkdir -p /etc/fastfetch /etc/skel/.config/fastfetch
        cp /tmp/visnux-assets/airootfs/etc/fastfetch/config.jsonc /etc/fastfetch/config.jsonc
        cp /tmp/visnux-assets/airootfs/etc/fastfetch/visnux-ascii.txt /etc/fastfetch/visnux-ascii.txt
        cp /tmp/visnux-assets/airootfs/etc/fastfetch/config.jsonc /etc/skel/.config/fastfetch/config.jsonc
        cp /tmp/visnux-assets/airootfs/etc/fastfetch/visnux-ascii.txt /etc/skel/.config/fastfetch/visnux-ascii.txt
        sed -i 's/"2": "38;2;65;45;15"/"2": "33"/' /etc/fastfetch/config.jsonc /etc/skel/.config/fastfetch/config.jsonc
    else
        echo "WARNING: visnux fastfetch config/ascii not found in visnux repo" >&2
    fi
    rm -rf /tmp/visnux-assets
else
    echo "WARNING: could not clone visnux repo, icons/logo not installed" >&2
fi

echo "root:$ROOT" | chpasswd
usermod -s /bin/bash root
EXTRA_GROUPS="wheel,audio,video"
if grep -q '^plugdev:' /etc/group; then EXTRA_GROUPS="\$EXTRA_GROUPS,plugdev"; fi
useradd -m -s /bin/bash -G "\$EXTRA_GROUPS" "$USER_"
echo "$USER_:$PASSWORD" | chpasswd
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

mkdir -p /usr/local/bin /etc/xdg/autostart

cat <<'AUDIOEOF' > /usr/local/bin/visnux-audio-start
#!/bin/sh
[ -n "\$XDG_RUNTIME_DIR" ] || exit 0
LOG="\$HOME/.visnux-audio.log"
UIDN="\$(id -u)"
has_card() { grep -q '[0-9]' /proc/asound/cards 2>/dev/null; }
i=0
while [ "\$i" -lt 30 ] && ! has_card; do sleep 1; i=\$((i+1)); done
echo "--- visnux-audio-start \$(date) cards-ready=\$(has_card && echo yes || echo no) ---" >> "\$LOG"
pgrep -u "\$UIDN" -x pipewire >/dev/null 2>&1 || pipewire >> "\$LOG" 2>&1 &
sleep 1
pgrep -u "\$UIDN" -x wireplumber >/dev/null 2>&1 || wireplumber >> "\$LOG" 2>&1 &
sleep 1
pgrep -u "\$UIDN" -x pipewire-pulse >/dev/null 2>&1 || pipewire-pulse >> "\$LOG" 2>&1 &
sleep 4
if has_card && ! pactl list short sinks 2>/dev/null | grep -qv auto_null; then
    echo "no real sink found, restarting wireplumber" >> "\$LOG"
    pkill -u "\$UIDN" -x wireplumber
    sleep 1
    wireplumber >> "\$LOG" 2>&1 &
fi
AUDIOEOF
chmod +x /usr/local/bin/visnux-audio-start

cat <<'AUDIODESKEOF' > /etc/xdg/autostart/visnux-audio.desktop
[Desktop Entry]
Type=Application
Name=Visnux Audio
Comment=Starts PipeWire, WirePlumber and PipeWire-Pulse
Exec=/usr/local/bin/visnux-audio-start
Terminal=false
NoDisplay=true
AUDIODESKEOF

if [ "$DE" == "1" ]; then
    for desktop_pkg in plasma plasma-workspace plasma-desktop kwin sddm konsole dolphin; do
        pacman -Q "\$desktop_pkg" >/dev/null 2>&1 || { echo "FATAL: required KDE package missing: \$desktop_pkg" >&2; exit 1; }
    done
    command -v startplasma-wayland >/dev/null 2>&1 || { echo "FATAL: startplasma-wayland was not installed; Plasma session cannot start." >&2; exit 1; }
    [ -f /usr/share/wayland-sessions/plasma.desktop ] || { echo "FATAL: Plasma Wayland session file is missing." >&2; exit 1; }
fi

if [ "$DE" == "2" ]; then
    for desktop_pkg in xorg-server xorg-xinit xorg-xrandr xf86-input-libinput mesa xfce4-session xfce4-panel xfce4-settings xfdesktop xfwm4 thunar lightdm lightdm-gtk-greeter gdk-pixbuf glycin-image-rs glycin-svg seatd; do
        pacman -Q "\$desktop_pkg" >/dev/null 2>&1 || { echo "FATAL: required XFCE/Xorg/LightDM package missing: \$desktop_pkg" >&2; exit 1; }
    done
    command -v startxfce4 >/dev/null 2>&1 || { echo "FATAL: startxfce4 was not installed; XFCE session cannot start." >&2; exit 1; }
    [ -f /usr/share/xsessions/xfce.desktop ] || { echo "FATAL: XFCE X11 session file is missing." >&2; exit 1; }

    mkdir -p /etc/lightdm/lightdm.conf.d
    cat <<'LIGHTDMEOF' > /etc/lightdm/lightdm.conf.d/10-visnux.conf
[LightDM]
logind-check-graphical=false

[Seat:*]
greeter-session=lightdm-gtk-greeter
user-session=xfce
LIGHTDMEOF
fi

if [ "$DE" == "3" ]; then
    for desktop_pkg in sddm lightdm xfce4-session plasma-workspace; do
        if pacman -Q "\$desktop_pkg" >/dev/null 2>&1; then
            echo "FATAL: base/TTY install unexpectedly contains desktop package: \$desktop_pkg" >&2
            exit 1
        fi
    done
fi

printf '%s\n' "$MUSL_INIT_NAME" > /etc/vimusl-init

if [ "$MUSL_INIT_NAME" = "openrc" ]; then
# Use udev instead of busybox mdev.
rc-update add sysfs sysinit >/dev/null 2>&1 || true
rc-update add devfs sysinit >/dev/null 2>&1 || true
rc-update add dmesg sysinit >/dev/null 2>&1 || true
rc-update add udev sysinit >/dev/null 2>&1 || true
rc-update add udev-trigger sysinit >/dev/null 2>&1 || true
rc-update add udev-settle sysinit >/dev/null 2>&1 || true
rc-update del mdev sysinit >/dev/null 2>&1 || true
rc-update del hwdrivers sysinit >/dev/null 2>&1 || true
rm -f /etc/runlevels/sysinit/mdev /etc/runlevels/sysinit/hwdrivers

for svc in localmount machine-id loadkmap; do
    rc-update add "\$svc" boot >/dev/null 2>&1 || true
done
for svc in udev-postmount cgroups dbus elogind seatd lightdm networkmanager sddm power-profiles-daemon alsa; do
    rc-update add "\$svc" default >/dev/null 2>&1 || true
done
fi

if [ "$MUSL_INIT_NAME" = "runit" ]; then
mkdir -p /etc/runit/runsvdir/default
for svc in dbus elogind seatd lightdm networkmanager power-profiles-daemon sddm alsa; do
    [ -d "/etc/runit/sv/\$svc" ] || continue
    case "\$svc" in
        dbus) [ -x /usr/bin/dbus-daemon ] || continue ;;
        elogind) { [ -x /usr/libexec/elogind/elogind ] || [ -x /usr/lib/elogind/elogind ]; } || continue ;;
        seatd) [ -x /usr/bin/seatd ] || continue ;;
        lightdm) [ -x /usr/bin/lightdm ] || continue ;;
        networkmanager) [ -x /usr/sbin/NetworkManager ] || continue ;;
        power-profiles-daemon) [ -x /usr/libexec/power-profiles-daemon ] || continue ;;
        sddm) [ -x /usr/bin/sddm ] || continue ;;
        alsa) command -v alsactl >/dev/null 2>&1 || continue ;;
    esac
    ln -sfn "/etc/runit/sv/\$svc" "/etc/runit/runsvdir/default/\$svc"
done
for tty in 1 2 3 4 5 6 S0; do
    [ -d "/etc/runit/sv/getty-tty\$tty" ] || continue
    [ -x /sbin/getty ] || continue
    ln -sfn "/etc/runit/sv/getty-tty\$tty" "/etc/runit/runsvdir/default/getty-tty\$tty"
done
fi

if [ "$MUSL_INIT_NAME" = "dinit" ]; then
mkdir -p /etc/dinit.d/boot.d /etc/dinit.d/desktop.d
ln -sfn ../desktop /etc/dinit.d/boot.d/desktop
for svc in dbus networkmanager power-profiles-daemon alsa; do
    [ -e "/etc/dinit.d/\$svc" ] && ln -sfn "../\$svc" "/etc/dinit.d/desktop.d/\$svc"
done
if [ "$DE" = "1" ]; then
    for svc in elogind sddm; do
        [ -e "/etc/dinit.d/\$svc" ] && ln -sfn "../\$svc" "/etc/dinit.d/desktop.d/\$svc"
    done
fi
if [ "$DE" = "2" ]; then
    for svc in elogind seatd lightdm; do
        [ -e "/etc/dinit.d/\$svc" ] && ln -sfn "../\$svc" "/etc/dinit.d/desktop.d/\$svc"
    done
fi
fi

# SDDM (Wayland) and LightDM need tty1 and a ready elogind.  Do not run a
# getty on tty1 when a desktop display manager is installed; keep tty2-6.
if [ "$DE" == "1" ] || [ "$DE" == "2" ]; then
    if [ -f /etc/inittab ]; then
        sed -i 's|^tty1::respawn:/sbin/getty|#tty1::respawn:/sbin/getty|' /etc/inittab
    fi
    rm -f /etc/runit/runsvdir/default/getty-tty1
    if [ -f /etc/dinit.d/gettys ]; then
        sed -i '/^depends-on[[:space:]]*=[[:space:]]*getty@tty1$/d' /etc/dinit.d/gettys
    fi
    if [ -f /etc/init.d/sddm ] && ! grep -q 'need .*elogind' /etc/init.d/sddm; then
        sed -i 's/need dbus localmount/need dbus localmount elogind/' /etc/init.d/sddm
    fi
fi

if command -v dbus-uuidgen >/dev/null 2>&1; then
    dbus-uuidgen --ensure=/etc/machine-id >/dev/null 2>&1 || true
fi

mkinitcpio -P
EOF
                    [ $? -ne 0 ] && INIT_OK=false
                fi

            # Hard verification: never report success unless the selected kernel
            # and init packages are present in the target.
            if [ "$INIT_OK" == "true" ]; then
                echo "=== Verifying selected kernel packages ===" | tee -a "$LOGFILE"
                for kernel_pkg in $KERNEL_PKGS mkinitfs vimusl-initramfs vimusl-init "$MUSL_INIT_PKG"; do
                    if ! arch-chroot /mnt pacman -Q "$kernel_pkg" >> "$LOGFILE" 2>&1; then
                        echo "FATAL: required package '$kernel_pkg' is not installed." | tee -a "$LOGFILE"
                        INIT_OK=false
                    fi
                done
                if [ "$INIT_OK" != "true" ]; then
                    echo "FATAL: selected kernel package set ($KERNEL_PKGS) could not be verified. Refusing to report success." | tee -a "$LOGFILE"
                fi
            fi

            if [ "$INIT_OK" == "true" ]; then
                echo "=== Building initramfs and installing the bootloader ===" | tee -a "$LOGFILE"
                arch-chroot /mnt /bin/bash 2>&1 <<BOOTFINALEOF | tee -a "$LOGFILE" || INIT_OK=false
$(musl_kernel_finalize_chroot_script)

$(musl_bootloader_chroot_script)
BOOTFINALEOF
            fi

            # Final verdict: success dialog + leave the menu loop, or show the
            # error log and stay in the menu (the user can retry).
            if [ "$INIT_OK" == "true" ]; then
                dialog --title "All done!" --msgbox "Installation complete! Reboot into Visnux Linux and Larp Better." 0 0; clear
                break
            else
                show_error_log
            fi
        fi
    fi
        
done
