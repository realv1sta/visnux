#!/bin/bash
# leafstrap.sh - manual-install bootstrapper for Visnux Linux
#
# Does the full manual installation automatically (disk partitioning,
# formatting, mounting, pacstrap, system config, initramfs, bootloader,
# KDE/Visnux branding) and intentionally stops BEFORE:
#   - creating the regular user account
#   - setting user/root passwords
#   - setting the hostname
# Those are left for you to finish manually in the chroot at the end.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MNT=/mnt
LOG=/tmp/leafstrap.log
VIMUSL_CONF=/tmp/vimusl-pacman.conf
VIMUSL_BASE_URL="https://github.com/realv1sta/vimusl/releases/latest/download"
VIMUSL_EXTRA_URL="https://github.com/realv1sta/vimusl/releases/download/v1-extra"
VIMUSL_EXTRA2_URL="https://github.com/realv1sta/vimusl/releases/download/v1-extra2"
VIMUSL_MULTILIB_URL="https://github.com/realv1sta/vimusl/releases/download/v1-multilib"

DISK=""
FS="ext4"
DESKTOP="kde"
INIT_NAME="openrc"
KERNEL_CHOICE="auto"
GPU_CHOICE="auto"
BOOTLOADER="grub"
TIMEZONE=""
ASSUME_YES=0

BOOT_MODE=""
ROOT_PART=""
ESP_PART=""
KERNEL_PKGS=""
KERNEL_IMAGE=""
INITRAMFS_IMAGE=""
GPU_PKGS=""
DESKTOP_PKGS=""
IS_KDE=0
ASSET_DIR=""

usage() {
    cat <<'EOF'
Usage: leafstrap [options]

Automates the Visnux manual installation except user account/passwords and
hostname. Run as root from the Visnux live ISO.

Options:
  --disk DEVICE        Target whole disk (e.g. /dev/sda). Prompts if omitted.
  --fs FS              Root filesystem: ext4 (default), btrfs, xfs, f2fs,
                       jfs, nilfs2.
  --desktop DESKTOP    Desktop: kde (default), xfce, base, gnome, cinnamon,
                       mate, lxqt, lxde.
  --init INIT          Init system: openrc (default), dinit, runit.
  --kernel KERNEL      Kernel: auto (default), vsx, arch.
  --gpu GPU            GPU drivers: auto (default), amd, intel, nouveau, none.
  --bootloader LOADER  grub (default) or limine (UEFI only).
  --timezone TZ        Timezone, e.g. Europe/Bucharest (default: auto/UTC).
  --yes, -y            Skip the final "erase disk and install" confirmation.
  --help, -h           Show this help.

The installer leaves /mnt mounted and prints the exact remaining manual
commands for account, password, and hostname setup.
EOF
}

log() { printf '[leafstrap] %s\n' "$*"; }
die() { printf '[leafstrap] ERROR: %s\n' "$*" >&2; exit 1; }

trap 'rc=$?; printf "[leafstrap] FAILED at line %s (exit %s). Log: %s\n" "$LINENO" "$rc" "$LOG" >&2' ERR

part_path() {
    case "$1" in
        *[0-9]) printf '%sp%s\n' "$1" "$2" ;;
        *) printf '%s%s\n' "$1" "$2" ;;
    esac
}

parse_args() {
    while (($#)); do
        case "$1" in
            --disk)
                [ $# -ge 2 ] || die "--disk requires a device"
                DISK=$2; shift 2 ;;
            --disk=*) DISK=${1#*=}; shift ;;
            --fs)
                [ $# -ge 2 ] || die "--fs requires a value"
                FS=$2; shift 2 ;;
            --fs=*) FS=${1#*=}; shift ;;
            --desktop)
                [ $# -ge 2 ] || die "--desktop requires a value"
                DESKTOP=$2; shift 2 ;;
            --desktop=*) DESKTOP=${1#*=}; shift ;;
            --init)
                [ $# -ge 2 ] || die "--init requires a value"
                INIT_NAME=$2; shift 2 ;;
            --init=*) INIT_NAME=${1#*=}; shift ;;
            --kernel)
                [ $# -ge 2 ] || die "--kernel requires a value"
                KERNEL_CHOICE=$2; shift 2 ;;
            --kernel=*) KERNEL_CHOICE=${1#*=}; shift ;;
            --gpu)
                [ $# -ge 2 ] || die "--gpu requires a value"
                GPU_CHOICE=$2; shift 2 ;;
            --gpu=*) GPU_CHOICE=${1#*=}; shift ;;
            --bootloader)
                [ $# -ge 2 ] || die "--bootloader requires a value"
                BOOTLOADER=$2; shift 2 ;;
            --bootloader=*) BOOTLOADER=${1#*=}; shift ;;
            --timezone)
                [ $# -ge 2 ] || die "--timezone requires a value"
                TIMEZONE=$2; shift 2 ;;
            --timezone=*) TIMEZONE=${1#*=}; shift ;;
            --yes|-y) ASSUME_YES=1; shift ;;
            --help|-h) usage; exit 0 ;;
            *) die "Unknown option: $1 (see --help)" ;;
        esac
    done

    case "$FS" in
        ext4|xfs|btrfs|f2fs|jfs|nilfs2) ;;
        *) die "Unsupported root filesystem '$FS'. Choose: ext4, xfs, btrfs, f2fs, jfs, nilfs2." ;;
    esac
    case "$DESKTOP" in
        kde|xfce|base|gnome|cinnamon|mate|lxqt|lxde) ;;
        *) die "Unsupported desktop '$DESKTOP'. Choose: kde, xfce, base, gnome, cinnamon, mate, lxqt, lxde." ;;
    esac
    case "$INIT_NAME" in
        openrc|dinit|runit) ;;
        *) die "Unsupported init '$INIT_NAME'. Choose: openrc, dinit, runit." ;;
    esac
    case "$KERNEL_CHOICE" in
        auto|vsx|arch) ;;
        *) die "Unsupported kernel '$KERNEL_CHOICE'. Choose: auto, vsx, arch." ;;
    esac
    case "$GPU_CHOICE" in
        auto|amd|intel|nouveau|none) ;;
        *) die "Unsupported GPU '$GPU_CHOICE'. Choose: auto, amd, intel, nouveau, none." ;;
    esac
    case "$BOOTLOADER" in
        grub|limine) ;;
        *) die "Unsupported bootloader '$BOOTLOADER'. Choose: grub, limine." ;;
    esac
}

check_environment() {
    [ "${EUID:-$(id -u)}" -eq 0 ] || die "Run this script as root."
    if mountpoint -q "$MNT" 2>/dev/null; then
        die "Something is already mounted at $MNT. Unmount it first."
    fi
    for cmd in pacstrap genfstab arch-chroot parted partprobe wipefs mkfs.fat lsblk blkid curl; do
        command -v "$cmd" >/dev/null 2>&1 || die "Required command '$cmd' is missing. Use the Visnux live ISO."
    done
    if ! curl -fsS --max-time 8 -o /dev/null https://1.1.1.1; then
        die "No network connectivity. Connect to the internet first."
    fi
    if ! curl -fsS --max-time 8 -o /dev/null https://github.com; then
        die "DNS/HTTPS to github.com failed. Check /etc/resolv.conf and network, then retry."
    fi
    if [ -d "$SCRIPT_DIR/branding" ]; then
        ASSET_DIR="$SCRIPT_DIR/branding"
    elif [ -d /usr/share/visnux/branding ]; then
        ASSET_DIR=/usr/share/visnux/branding
    fi
    if [ -d /sys/firmware/efi ]; then
        BOOT_MODE="uefi"
    else
        BOOT_MODE="bios"
    fi
    if [ "$BOOTLOADER" = "limine" ] && [ "$BOOT_MODE" != "uefi" ]; then
        die "Limine is UEFI-only, but this system booted in BIOS mode. Use --bootloader grub."
    fi
}

select_disk() {
    local -a names=() descs=()
    local dname dsize dtype dmodel
    if [ -n "$DISK" ]; then
        [ -b "$DISK" ] || die "Disk '$DISK' does not exist."
        [ "$(lsblk -dno TYPE "$DISK" 2>/dev/null)" = "disk" ] || die "'$DISK' is not a whole disk."
    else
        while read -r dname dsize dtype dmodel; do
            [ "$dtype" = "disk" ] || continue
            case "$dname" in
                /dev/loop*|/dev/ram*|/dev/zram*|/dev/sr*|/dev/fd*) continue ;;
            esac
            names+=("$dname")
            descs+=("$dsize  ${dmodel:-disk}")
        done < <(lsblk -dpno NAME,SIZE,TYPE,MODEL 2>/dev/null)
        [ "${#names[@]}" -gt 0 ] || die "No usable whole disks found."
        printf '\nAvailable disks:\n'
        local i
        for i in "${!names[@]}"; do
            printf '  %2d) %-14s %s\n' "$((i+1))" "${names[$i]}" "${descs[$i]}"
        done
        local choice
        while true; do
            if [ "${#names[@]}" -eq 1 ]; then
                read -r -p "Select target disk [1]: " choice
                choice=${choice:-1}
            else
                read -r -p "Select target disk [1-${#names[@]}]: " choice
            fi
            if [[ "$choice" =~ ^[0-9]+$ ]] && [ "$choice" -ge 1 ] && [ "$choice" -le "${#names[@]}" ]; then
                DISK=${names[$((choice-1))]}
                break
            fi
            echo "Invalid selection."
        done
    fi

    [ -b "$DISK" ] || die "Disk '$DISK' does not exist."
    if lsblk -nrpo MOUNTPOINT "$DISK" 2>/dev/null | grep -q .; then
        die "$DISK or one of its partitions is mounted. Unmount it first."
    fi
    local size_bytes
    size_bytes=$(lsblk -bdno SIZE "$DISK" 2>/dev/null || echo 0)
    size_bytes=${size_bytes:-0}
    [ "$size_bytes" -ge $((5 * 1024 * 1024 * 1024)) ] || die "Disk '$DISK' is smaller than 5 GiB."
}

resolve_gpu() {
    local list=""
    if [ "$GPU_CHOICE" = "auto" ]; then
        local amd=false intel=false nv=false
        local dev class vendor id
        for dev in /sys/bus/pci/devices/*; do
            [ -r "$dev/class" ] || continue
            class=$(cat "$dev/class" 2>/dev/null || true)
            case "$class" in 0x03*) ;; *) continue ;; esac
            vendor=$(cat "$dev/vendor" 2>/dev/null || true)
            id=$(cat "$dev/device" 2>/dev/null || echo 0x0)
            case "$vendor" in
                0x1002) amd=true ;;
                0x8086) intel=true ;;
                0x10de)
                    if [ $((id)) -ge $((0x1e00)) ]; then
                        nv=true
                    else
                        nv=true
                    fi
                    ;;
            esac
        done
        $amd && list="$list mesa vulkan-radeon"
        $intel && list="$list mesa vulkan-intel intel-media-driver"
        $nv && list="$list mesa vulkan-nouveau"
        [ -n "$list" ] || list="mesa"
    else
        case "$GPU_CHOICE" in
            amd) list="mesa vulkan-radeon" ;;
            intel) list="mesa vulkan-intel intel-media-driver" ;;
            nouveau) list="mesa vulkan-nouveau" ;;
            none) list="mesa" ;;
        esac
    fi
    GPU_PKGS=$(printf '%s\n' $list | awk '!seen[$0]++' | tr '\n' ' ')
    GPU_PKGS=${GPU_PKGS% }
}

resolve_kernel_and_desktop() {
    case "$KERNEL_CHOICE" in
        auto)
            case "$FS" in
                ext4|xfs|btrfs) KERNEL_CHOICE="vsx" ;;
                *) KERNEL_CHOICE="arch" ;;
            esac
            ;;
    esac
    case "$KERNEL_CHOICE" in
        vsx)
            case "$FS" in
                ext4|xfs|btrfs) ;;
                *) die "The VSX kernel has no $FS support. Use --kernel auto or --kernel arch." ;;
            esac
            KERNEL_PKGS="vsx-kernel vsx-kernel-headers"
            KERNEL_IMAGE="vmlinuz-vsx"
            INITRAMFS_IMAGE="initramfs-vsx"
            ;;
        arch)
            KERNEL_PKGS="linux-arch linux-arch-headers"
            KERNEL_IMAGE="vmlinuz-arch"
            INITRAMFS_IMAGE="initramfs-arch"
            ;;
    esac

    IS_KDE=0
    DESKTOP_PKGS=""
    if [ "$DESKTOP" = "kde" ]; then
        IS_KDE=1
    fi
    if [ "$DESKTOP" != "base" ]; then
        DESKTOP_PKGS="vimusl-desktop-$DESKTOP"
    fi
    return 0
}

resolve_timezone() {
    if [ -z "$TIMEZONE" ]; then
        local tz=""
        if [ -L /etc/localtime ]; then
            tz=$(readlink -f /etc/localtime 2>/dev/null | sed 's#^.*/zoneinfo/##')
        fi
        if [ -z "$tz" ] || [ ! -e "/usr/share/zoneinfo/$tz" ]; then
            tz=$(curl -fsS --max-time 4 https://ipinfo.io/timezone 2>/dev/null | tr -d '[:space:]' || true)
        fi
        if [ -n "$tz" ] && [ -e "/usr/share/zoneinfo/$tz" ]; then
            TIMEZONE="$tz"
        else
            TIMEZONE="UTC"
        fi
    else
        [ -e "/usr/share/zoneinfo/$TIMEZONE" ] || die "Unknown timezone '$TIMEZONE'."
    fi
}

confirm_plan() {
    local size model
    size=$(lsblk -dno SIZE "$DISK" 2>/dev/null | tr -d ' ')
    model=$(lsblk -dno MODEL "$DISK" 2>/dev/null | sed 's/^ *//')
    local desktop_label
    case "$DESKTOP" in
        kde) desktop_label="KDE Plasma (Visnux branded)" ;;
        xfce) desktop_label="Xfce" ;;
        base) desktop_label="Base/TTY (no desktop)" ;;
        *) desktop_label="$DESKTOP" ;;
    esac
    printf '\nInstallation plan:\n'
    printf '  Disk:        %s (%s %s)\n' "$DISK" "$size" "$model"
    printf '  Firmware:    %s\n' "$BOOT_MODE"
    printf '  Filesystem:  %s\n' "$FS"
    printf '  Kernel:      %s\n' "$KERNEL_CHOICE"
    printf '  Init:        %s\n' "$INIT_NAME"
    printf '  Desktop:     %s\n' "$desktop_label"
    printf '  GPU packages:%s\n' " $GPU_PKGS"
    printf '  Bootloader:  %s\n' "$BOOTLOADER"
    printf '  Timezone:    %s\n' "$TIMEZONE"
    printf '\nUser account, passwords and hostname will be left for manual setup.\n'
    printf 'ALL DATA ON %s WILL BE ERASED.\n' "$DISK"

    if [ "$ASSUME_YES" -ne 1 ]; then
        local answer
        read -r -p "Proceed? [y/N]: " answer
        case "$answer" in
            y|Y|yes|YES) ;;
            *) die "Aborted by user." ;;
        esac
    fi
}

prepare_disk() {
    if [ "$BOOT_MODE" = "uefi" ]; then
        ESP_PART=$(part_path "$DISK" 1)
        ROOT_PART=$(part_path "$DISK" 2)
    else
        ROOT_PART=$(part_path "$DISK" 1)
    fi

    log "Partitioning $DISK ($BOOT_MODE)..."
    wipefs -a "$DISK" >/dev/null 2>&1 || true
    if [ "$BOOT_MODE" = "uefi" ]; then
        parted -s "$DISK" mklabel gpt
        parted -s "$DISK" mkpart ESP fat32 1MiB 1025MiB
        parted -s "$DISK" set 1 esp on
        parted -s "$DISK" mkpart root ext4 1025MiB 100%
    else
        parted -s "$DISK" mklabel msdos
        parted -s "$DISK" mkpart primary ext4 1MiB 100%
        parted -s "$DISK" set 1 boot on
    fi
    partprobe "$DISK" >/dev/null 2>&1 || true
    udevadm settle >/dev/null 2>&1 || true
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        if [ -b "$ROOT_PART" ] && { [ "$BOOT_MODE" != "uefi" ] || [ -b "$ESP_PART" ]; }; then
            break
        fi
        sleep 1
    done
    [ -b "$ROOT_PART" ] || die "Root partition $ROOT_PART did not appear."
    if [ "$BOOT_MODE" = "uefi" ]; then
        [ -b "$ESP_PART" ] || die "EFI partition $ESP_PART did not appear."
        wipefs -a "$ESP_PART" >/dev/null 2>&1 || true
        mkfs.fat -F 32 -n EFI "$ESP_PART"
    fi
    wipefs -a "$ROOT_PART" >/dev/null 2>&1 || true

    log "Formatting $ROOT_PART as $FS..."
    case "$FS" in
        ext4) mkfs.ext4 -F -L Visnux "$ROOT_PART" ;;
        xfs) mkfs.xfs -f -L Visnux "$ROOT_PART" ;;
        btrfs) mkfs.btrfs -f -L Visnux "$ROOT_PART" ;;
        f2fs) mkfs.f2fs -f -l Visnux "$ROOT_PART" ;;
        jfs)
            set +o pipefail
            printf 'y\n' | mkfs.jfs -q "$ROOT_PART"
            local jfs_rc=$?
            set -o pipefail
            [ "$jfs_rc" -eq 0 ] || die "mkfs.jfs failed"
            ;;
        nilfs2) mkfs.nilfs2 -f -L Visnux "$ROOT_PART" ;;
    esac

    mkdir -p "$MNT"
    mount "$ROOT_PART" "$MNT"
    if [ "$BOOT_MODE" = "uefi" ]; then
        if [ "$BOOTLOADER" = "limine" ]; then
            mkdir -p "$MNT/boot"
            mount "$ESP_PART" "$MNT/boot"
        else
            mkdir -p "$MNT/boot/efi"
            mount "$ESP_PART" "$MNT/boot/efi"
        fi
    fi
}

write_pacman_conf() {
    cat > "$VIMUSL_CONF" <<EOF
[options]
Architecture = x86_64
CheckSpace
Color
ParallelDownloads = 5
SigLevel = Never
LocalFileSigLevel = Never

[vimusl]
Server = $VIMUSL_BASE_URL

[vimusl-extra]
Server = $VIMUSL_EXTRA_URL

[vimusl-extra2]
Server = $VIMUSL_EXTRA2_URL

[vimusl-multilib]
Server = $VIMUSL_MULTILIB_URL
EOF
}

install_packages() {
    local -a pkgs=(base "vimusl-init-$INIT_NAME" linux-firmware sof-firmware vimusl-bootloaders vimusl-desktop-base)
    local p
    for p in $GPU_PKGS; do pkgs+=("$p"); done
    if [ "$DESKTOP" != "base" ]; then
        pkgs+=(base-devel "$DESKTOP_PKGS")
    fi
    for p in $KERNEL_PKGS; do pkgs+=("$p"); done

    log "Installing packages with pacstrap..."
    local attempt ok=0
    for attempt in 1 2 3; do
        rm -f /mnt/var/lib/pacman/sync/vimusl*.db* \
              /mnt/var/lib/pacman/sync/vimusl*.files* 2>/dev/null || true
        if pacstrap -C "$VIMUSL_CONF" -G -M "$MNT" "${pkgs[@]}"; then
            ok=1
            break
        fi
        log "pacstrap failed (attempt $attempt/3); retrying..."
        sleep $((attempt * 5))
    done
    [ "$ok" -eq 1 ] || die "pacstrap failed. See $LOG."
}

install_branding_files() {
    [ -n "$ASSET_DIR" ] || { log "WARNING: branding assets not found; skipping branding."; return 0; }
    log "Installing Visnux branding files..."
    install -Dm0644 "$ASSET_DIR/visnux.png" "$MNT/usr/share/pixmaps/visnux.png"
    install -Dm0644 "$ASSET_DIR/visnux.png" \
        "$MNT/usr/share/icons/hicolor/256x256/apps/visnux.png"
    install -Dm0644 "$ASSET_DIR/visnux.svg" \
        "$MNT/usr/share/icons/hicolor/scalable/apps/visnux.svg"
    install -Dm0644 "$ASSET_DIR/visnux.svg" "$MNT/usr/share/visnux/visnux.svg"
    install -Dm0644 "$ASSET_DIR/visnux.png" "$MNT/usr/share/visnux/visnux.png"

    # Fastfetch branding for new users
    if [ -f "$ASSET_DIR/fastfetch-config.jsonc" ] && [ -f "$ASSET_DIR/fastfetch-visnux-ascii.txt" ]; then
        install -Dm0644 "$ASSET_DIR/fastfetch-config.jsonc" "$MNT/etc/fastfetch/config.jsonc"
        install -Dm0644 "$ASSET_DIR/fastfetch-visnux-ascii.txt" "$MNT/etc/fastfetch/visnux-ascii.txt"
        install -Dm0644 "$ASSET_DIR/fastfetch-config.jsonc" "$MNT/etc/skel/.config/fastfetch/config.jsonc"
        install -Dm0644 "$ASSET_DIR/fastfetch-visnux-ascii.txt" "$MNT/etc/skel/.config/fastfetch/visnux-ascii.txt"
        sed -i 's/"2": "38;2;65;45;15"/"2": "33"/' \
            "$MNT/etc/fastfetch/config.jsonc" "$MNT/etc/skel/.config/fastfetch/config.jsonc" 2>/dev/null || true
    fi

    if [ "$IS_KDE" -eq 1 ]; then
        install -Dm0644 "$ASSET_DIR/VisnuxGreen.colors" \
            "$MNT/usr/share/color-schemes/VisnuxGreen.colors"
        local lf_src="" lf_candidate
        for lf_candidate in org.kde.breezedark.desktop org.kde.breeze.desktop org.kde.breezetwilight.desktop; do
            if [ -d "$MNT/usr/share/plasma/look-and-feel/$lf_candidate" ]; then
                lf_src="$MNT/usr/share/plasma/look-and-feel/$lf_candidate"
                break
            fi
        done
        if [ -n "$lf_src" ]; then
            rm -rf "$MNT/usr/share/plasma/look-and-feel/org.visnux.desktop"
            mkdir -p "$MNT/usr/share/plasma/look-and-feel/org.visnux.desktop"
            cp -a "$lf_src/." "$MNT/usr/share/plasma/look-and-feel/org.visnux.desktop/"
            install -Dm0644 "$ASSET_DIR/look-and-feel/defaults" \
                "$MNT/usr/share/plasma/look-and-feel/org.visnux.desktop/contents/defaults"
            install -Dm0644 "$ASSET_DIR/look-and-feel/metadata.json" \
                "$MNT/usr/share/plasma/look-and-feel/org.visnux.desktop/metadata.json"
        fi

        mkdir -p "$MNT/etc/skel/.config" "$MNT/etc/xdg"
        if [ -n "$lf_src" ]; then
            cat > "$MNT/etc/skel/.config/kdeglobals" <<'EOF'
[General]
ColorScheme=VisnuxGreen

[Icons]
Theme=breeze-dark

[KDE]
LookAndFeelPackage=org.visnux.desktop
widgetStyle=Breeze
EOF
        else
            cat > "$MNT/etc/skel/.config/kdeglobals" <<'EOF'
[General]
ColorScheme=VisnuxGreen

[Icons]
Theme=breeze-dark
EOF
        fi
        cp -f "$MNT/etc/skel/.config/kdeglobals" "$MNT/etc/xdg/kdeglobals"

        # SDDM: Visnux logo + green accent
        mkdir -p "$MNT/etc/sddm.conf.d"
        cat > "$MNT/etc/sddm.conf.d/10-visnux.conf" <<'EOF'
[Theme]
Current=breeze
EOF
        if [ -f "$MNT/usr/share/sddm/themes/breeze/theme.conf" ]; then
            sed -i \
                -e 's|^logo=.*|logo=/usr/share/visnux/visnux.svg|' \
                -e 's|^showlogo=.*|showlogo=shown|' \
                -e 's|^color=.*|color=#55ff55|' \
                "$MNT/usr/share/sddm/themes/breeze/theme.conf"
        fi
    fi
}

write_chroot_script() {
    cat > "$MNT/root/.visnux-chroot-setup.sh" <<'CHROOT'
#!/bin/bash
set -Eeuo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/lib/vimusl/bin

TIMEZONE="${VISNUX_TIMEZONE:-UTC}"
INIT_NAME="${VISNUX_INIT:-openrc}"
DESKTOP="${VISNUX_DESKTOP:-base}"
BOOTMODE="${VISNUX_BOOTMODE:-uefi}"
BOOTLOADER="${VISNUX_BOOTLOADER:-grub}"
BOOT_DISK="${VISNUX_BOOT_DISK:-}"
IS_KDE="${VISNUX_IS_KDE:-0}"
GPU_PKGS="${VISNUX_GPU_PKGS:-mesa}"
KERNEL_IMAGE="${VISNUX_KERNEL_IMAGE:-vmlinuz-vsx}"
INITRAMFS_IMAGE="${VISNUX_INITRAMFS_IMAGE:-initramfs-vsx}"
FALLBACK_IMAGE="${INITRAMFS_IMAGE}-fallback"
ROOT_UUID="${VISNUX_ROOT_UUID:-}"

# Clean temporary resolver config; users set hostname/network after boot.
printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf

printf 'LANG=C.UTF-8\nLC_ALL=\n' > /etc/locale.conf


cat > /etc/conf.d/loadkmap <<'EOF'
KEYMAP="/usr/share/bkeymaps/us/us.bmap.gz"
EOF

# Hostname is intentionally left for the user. Keep only localhost entries.
rm -f /etc/hostname
cat > /etc/hosts <<'EOF'
127.0.0.1   localhost
::1         localhost
EOF

if [ -e "/usr/share/zoneinfo/$TIMEZONE" ]; then
    ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
    printf '%s\n' "$TIMEZONE" > /etc/timezone
fi
hwclock --systohc 2>/dev/null || true

# Allow sudo for wheel members; the account itself is created manually.
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

printf '%s\n' "$INIT_NAME" > /etc/vimusl-init

# Filesystem-agnostic initramfs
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

# Display manager names
DM=""
case "$DESKTOP" in
    kde) DM="sddm" ;;
    xfce|cinnamon|mate|lxqt|lxde) DM="lightdm" ;;
    gnome) DM="gdm" ;;
esac

enable_services() {
    local svc
    case "$INIT_NAME" in
        openrc)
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
                rc-update add "$svc" boot >/dev/null 2>&1 || true
            done
            for svc in udev-postmount cgroups dbus elogind seatd networkmanager power-profiles-daemon alsa; do
                rc-update add "$svc" default >/dev/null 2>&1 || true
            done
            if [ -n "$DM" ]; then
                rc-update add "$DM" default >/dev/null 2>&1 || true
                sed -i 's|^tty1::respawn:/sbin/getty|#tty1::respawn:/sbin/getty|' /etc/inittab 2>/dev/null || true
            fi
            ;;
        runit)
            mkdir -p /etc/runit/runsvdir/default
            for svc in dbus elogind seatd networkmanager power-profiles-daemon alsa; do
                [ -d "/etc/runit/sv/$svc" ] || continue
                if [ "$svc" = "seatd" ] && [ ! -x /usr/bin/seatd ]; then
                    continue
                fi
                if [ "$svc" = "elogind" ] && [ ! -x /usr/libexec/elogind/elogind ] && [ ! -x /usr/lib/elogind/elogind ]; then
                    continue
                fi
                ln -sfn "/etc/runit/sv/$svc" "/etc/runit/runsvdir/default/$svc"
            done
            if [ -n "$DM" ] && [ -d "/etc/runit/sv/$DM" ]; then
                ln -sfn "/etc/runit/sv/$DM" "/etc/runit/runsvdir/default/$DM"
                rm -f /etc/runit/runsvdir/default/getty-tty1
            fi
            for tty in 1 2 3 4 5 6 S0; do
                [ -d "/etc/runit/sv/getty-tty$tty" ] || continue
                ln -sfn "/etc/runit/sv/getty-tty$tty" "/etc/runit/runsvdir/default/getty-tty$tty"
            done
            [ -n "$DM" ] && rm -f /etc/runit/runsvdir/default/getty-tty1
            ;;
        dinit)
            mkdir -p /etc/dinit.d/boot.d /etc/dinit.d/desktop.d
            ln -sfn ../desktop /etc/dinit.d/boot.d/desktop
            for svc in dbus networkmanager power-profiles-daemon alsa; do
                [ -e "/etc/dinit.d/$svc" ] && ln -sfn "../$svc" "/etc/dinit.d/desktop.d/$svc"
            done
            if [ -n "$DM" ]; then
                for svc in elogind seatd "$DM"; do
                    [ -e "/etc/dinit.d/$svc" ] || continue
                    if [ "$svc" = "seatd" ] && [ ! -x /usr/bin/seatd ]; then
                        continue
                    fi
                    ln -sfn "../$svc" "/etc/dinit.d/desktop.d/$svc"
                done
                sed -i '/^depends-on[[:space:]]*=[[:space:]]*getty@tty1$/d' /etc/dinit.d/gettys 2>/dev/null || true
            fi
            ;;
    esac
    if command -v dbus-uuidgen >/dev/null 2>&1; then
        dbus-uuidgen --ensure=/etc/machine-id >/dev/null 2>&1 || true
    fi
}

case "$DESKTOP" in
    xfce) LIGHTDM_SESSION="xfce" ;;
    cinnamon) LIGHTDM_SESSION="cinnamon" ;;
    mate) LIGHTDM_SESSION="mate" ;;
    lxqt) LIGHTDM_SESSION="lxqt" ;;
    lxde) LIGHTDM_SESSION="LXDE" ;;
    *) LIGHTDM_SESSION="" ;;
esac
if [ -n "$LIGHTDM_SESSION" ]; then
    mkdir -p /etc/lightdm/lightdm.conf.d
    cat > /etc/lightdm/lightdm.conf.d/10-visnux.conf <<EOF
[LightDM]
logind-check-graphical=false

[Seat:*]
greeter-session=lightdm-gtk-greeter
user-session=$LIGHTDM_SESSION
EOF
fi

enable_services
mkinitcpio -P

# Keep a fallback copy of each initramfs and refresh it on kernel updates.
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

# PipeWire autostart for non-systemd desktop sessions
mkdir -p /usr/local/bin /etc/xdg/autostart
cat > /usr/local/bin/visnux-audio-start <<'EOF'
#!/bin/sh
[ -n "$XDG_RUNTIME_DIR" ] || exit 0
LOG="$HOME/.visnux-audio.log"
UIDN="$(id -u)"
has_card() { grep -q '[0-9]' /proc/asound/cards 2>/dev/null; }
i=0
while [ "$i" -lt 30 ] && ! has_card; do sleep 1; i=$((i+1)); done
echo "--- visnux-audio-start $(date) cards-ready=$(has_card && echo yes || echo no) ---" >> "$LOG"
pgrep -u "$UIDN" -x pipewire >/dev/null 2>&1 || pipewire >> "$LOG" 2>&1 &
sleep 1
pgrep -u "$UIDN" -x wireplumber >/dev/null 2>&1 || wireplumber >> "$LOG" 2>&1 &
sleep 1
pgrep -u "$UIDN" -x pipewire-pulse >/dev/null 2>&1 || pipewire-pulse >> "$LOG" 2>&1 &
sleep 4
if has_card && ! pactl list short sinks 2>/dev/null | grep -qv auto_null; then
    pkill -u "$UIDN" -x wireplumber
    sleep 1
    wireplumber >> "$LOG" 2>&1 &
fi
EOF
chmod 0755 /usr/local/bin/visnux-audio-start
cat > /etc/xdg/autostart/visnux-audio.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=Visnux Audio
Comment=Starts PipeWire, WirePlumber and PipeWire-Pulse
Exec=/usr/local/bin/visnux-audio-start
Terminal=false
NoDisplay=true
EOF

# KDE first-login branding fallback (also sets look-and-feel defaults above)
if [ "$IS_KDE" = "1" ]; then
    mkdir -p /etc/xdg/autostart
    cat > /usr/local/bin/visnux-kde-branding <<'EOF'
#!/bin/sh
[ -f "$HOME/.config/visnux-kde-branded" ] && exit 0
for i in 1 2 3 4 5; do
    if command -v plasma-apply-colorscheme >/dev/null 2>&1; then
        plasma-apply-colorscheme VisnuxGreen >/dev/null 2>&1 && break
    fi
    sleep 2
done
mkdir -p "$HOME/.config"
touch "$HOME/.config/visnux-kde-branded"
EOF
    chmod 0755 /usr/local/bin/visnux-kde-branding
    cat > /etc/xdg/autostart/visnux-kde-branding.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=Visnux KDE Branding
Comment=Applies Visnux color scheme on first login
Exec=/usr/local/bin/visnux-kde-branding
Terminal=false
NoDisplay=true
OnlyShowIn=KDE;
X-KDE-autostart-after=panel
EOF
fi

# Bootloader
[ -n "$ROOT_UUID" ] || ROOT_UUID=$(findmnt -no UUID / 2>/dev/null || true)
[ -n "$ROOT_UUID" ] || ROOT_UUID=$(blkid -s UUID -o value /dev/disk/by-label/Visnux 2>/dev/null || true)
[ -n "$ROOT_UUID" ] || { echo "FATAL: could not determine root UUID"; exit 1; }
[ -s "/boot/$INITRAMFS_IMAGE" ] || { echo "FATAL: missing /boot/$INITRAMFS_IMAGE"; exit 1; }
[ -s "/boot/$FALLBACK_IMAGE" ] || cp -f "/boot/$INITRAMFS_IMAGE" "/boot/$FALLBACK_IMAGE"

if [ "$BOOTLOADER" = "limine" ]; then
    mkdir -p /boot/EFI/limine /boot/EFI/BOOT
    cp -f /usr/share/limine/BOOTX64.EFI /boot/EFI/limine/BOOTX64.EFI
    cat > /boot/EFI/limine/limine.conf <<EOF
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
EOF
    cp -f /boot/EFI/limine/BOOTX64.EFI /boot/EFI/BOOT/BOOTX64.EFI
    cp -f /boot/EFI/limine/limine.conf /boot/EFI/BOOT/limine.conf
    # find ESP disk/partition numbers
    ESP_SRC=$(findmnt -no SOURCE /boot 2>/dev/null || true)
    if [ -n "$ESP_SRC" ]; then
        ESP_PK=$(lsblk -no pkname "$ESP_SRC" 2>/dev/null || true)
        ESP_NUM=$(cat "/sys/class/block/$(basename "$ESP_SRC")/partition" 2>/dev/null || true)
        [ -n "$ESP_PK" ] && [ -n "$ESP_NUM" ] && efibootmgr --create --disk "/dev/$ESP_PK" --part "$ESP_NUM" \
            --label "Visnux (Limine)" --loader '\EFI\limine\BOOTX64.EFI' --unicode >/dev/null 2>&1 || true
    fi
else
    mkdir -p /etc/default /boot/grub
    cat > /etc/default/grub <<'EOF'
GRUB_DISTRIBUTOR="Visnux Linux"
GRUB_DISABLE_OS_PROBER=false
GRUB_DISABLE_SUBMENU=true
GRUB_DISABLE_RECOVERY=true
GRUB_CMDLINE_LINUX_DEFAULT="loglevel=4"
EOF
    if [ "$BOOTMODE" = "uefi" ]; then
        if ! grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=Visnux; then
            grub-install --target=x86_64-efi --efi-directory=/boot/efi --bootloader-id=Visnux --removable
        fi
        mkdir -p /boot/efi/EFI/BOOT
        [ -f /boot/efi/EFI/Visnux/grubx64.efi ] && \
            cp -f /boot/efi/EFI/Visnux/grubx64.efi /boot/efi/EFI/BOOT/BOOTX64.EFI || true
    else
        [ -n "$BOOT_DISK" ] || { echo "FATAL: BOOT_DISK is empty"; exit 1; }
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
    linux /boot/$KERNEL_IMAGE root=UUID=$ROOT_UUID rw loglevel=4
    initrd /boot/$INITRAMFS_IMAGE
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
    linux /boot/$KERNEL_IMAGE root=UUID=$ROOT_UUID rw loglevel=4
    initrd /boot/$FALLBACK_IMAGE
}
EOF
fi
CHROOT
    chmod 0755 "$MNT/root/.visnux-chroot-setup.sh"
}

run_chroot_setup() {
    log "Configuring installed system..."
    arch-chroot "$MNT" env \
        VISNUX_TIMEZONE="$TIMEZONE" \
        VISNUX_INIT="$INIT_NAME" \
        VISNUX_DESKTOP="$DESKTOP" \
        VISNUX_BOOTMODE="$BOOT_MODE" \
        VISNUX_BOOTLOADER="$BOOTLOADER" \
        VISNUX_BOOT_DISK="$DISK" \
        VISNUX_IS_KDE="$IS_KDE" \
        VISNUX_GPU_PKGS="$GPU_PKGS" \
        VISNUX_KERNEL_IMAGE="$KERNEL_IMAGE" \
        VISNUX_INITRAMFS_IMAGE="$INITRAMFS_IMAGE" \
        VISNUX_ROOT_UUID="${ROOT_UUID:-}" \
        /bin/bash /root/.visnux-chroot-setup.sh
    rm -f "$MNT/root/.visnux-chroot-setup.sh"
}

print_finish_instructions() {
    cat <<EOF

============================================================================
leafstrap finished successfully.
============================================================================

The target system is installed at $MNT and STILL MOUNTED.

Finish the remaining manual setup now with:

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

(If the plugdev group does not exist, omit it from the useradd command.)
Full bootstrap log: $LOG
EOF
}

main() {
    parse_args "$@"
    exec > >(tee -a "$LOG") 2>&1
    log "Visnux manual bootstrap started."
    check_environment
    resolve_timezone
    select_disk
    resolve_gpu
    resolve_kernel_and_desktop
    confirm_plan

    prepare_disk
    write_pacman_conf
    install_packages
    genfstab -U "$MNT" > "$MNT/etc/fstab"
    printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > "$MNT/etc/resolv.conf"
    install_branding_files
    ROOT_UUID=$(findmnt -no UUID "$MNT" 2>/dev/null || true)
    write_chroot_script
    run_chroot_setup
    # arch-chroot mounts an ephemeral tmpfs on /tmp, so create the shared X11
    # socket directory on the target root filesystem outside the chroot.
    mkdir -p "$MNT/tmp/.X11-unix"
    chown root:root "$MNT/tmp/.X11-unix"
    chmod 1777 "$MNT/tmp/.X11-unix"
    sync
    print_finish_instructions
}

main "$@"
