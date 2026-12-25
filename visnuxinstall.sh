#!/bin/bash
# =============================================================================
# visnuxinstall.sh - the Visnux Linux installer
# =============================================================================
# This is a single-file, menu-driven (dialog) installer. It runs from a live
# Arch-based environment and installs a full Visnux system into whatever
# filesystem the user has already mounted at /mnt.
#
# Big picture flow:
#   1. Sanity-check the live session (network, clock).
#   2. Ask the user a bunch of questions in a loop (user, host, init, DE, ...).
#   3. On "Install": detect boot mode / EFI layout / target disks.
#   4. pacstrap a base system (Arch, or Artix for non-systemd inits).
#   5. chroot in and configure locale, users, desktop, GPU drivers, audio, ...
#   6. Build the initramfs, install the bootloader, verify, and report.
#
# NOTE: nothing in this file partitions or formats anything. The user is
# expected to have partitioned and mounted the target at /mnt beforehand.
# =============================================================================

# -u          : treat an unset variable as an error instead of expanding to ""
#               (catches typos like $HOTS instead of $HOST)
# -o pipefail : a pipeline fails if ANY command in it fails, not just the last
#               one (important because almost every command is piped to tee)
set -u
set -o pipefail

# -----------------------------------------------------------------------------
# Global state. Everything the dialogs collect is stored here so the install
# phase can use it later. Empty string means "not chosen yet".
# -----------------------------------------------------------------------------
USER_=""            # regular user's login name
PASSWORD=""         # regular user's password (plaintext, only in RAM)
HOST=""             # hostname for the new system
ROOT=""             # root password (plaintext, only in RAM)
INIT=""             # init system: 1=systemd, 2=openrc, 3=runit, 4=dinit
DE=""               # desktop: 1=KDE Plasma, 2=XFCE
WIFI_SSID=""        # optional Wi-Fi SSID to pre-seed into NetworkManager
WIFI_PASS=""        # optional Wi-Fi password ("" means open network)
BOOTMODE_CHOICE=""  # "" = auto-detect, "uefi" = force UEFI, "bios" = force BIOS
GPU_CHOICE=""       # "" = auto-detect, or amd/intel/nvidia/nouveau/none
GPU_PKGS=""         # resolved list of GPU driver packages to install
GPU_LABEL=""        # human-readable GPU description shown back to the user

# Bootloader defaults (the user can change these in the menu)
BOOTLOADER="grub"   # grub | limine | refind
# Kernel defaults: Visnux ships its own "vsx" kernel; "arch" selects linux.
KERNEL_CHOICE="vsx"
KERNEL_PKGS="vsx-kernel vsx-kernel-headers"
KERNEL_IMAGE="vmlinuz-vsx"
INITRAMFS_IMAGE="initramfs-vsx.img"
FALLBACK_IMAGE="initramfs-vsx-fallback.img"
BL_PKGS=""          # bootloader packages, filled in by resolve_bootloader_packages
# Every command's output is appended here, so a failure can be diagnosed later
# (show_error_log displays this file when an install step goes wrong).
LOGFILE="/tmp/visnux_install.log"

# -----------------------------------------------------------------------------
# append_elov_repo <pacman.conf>
# Adds the "ELOV" package repository (v1sta's personal repo, which carries the
# vsx kernel, fetch, etc.) to a pacman config, but only once - the grep makes
# the function idempotent so calling it twice will not duplicate the stanza.
# Returns 1 if the config file does not exist / is unreadable.
# -----------------------------------------------------------------------------
append_elov_repo() {
    local conf="$1"
    # Refuse to touch a config that isn't there (a failed pacstrap, for example)
    [ -f "$conf" ] || return 1
    # Only append if an exact "[ELOV]" section header isn't already present
    if ! grep -q '^\[ELOV\]$' "$conf"; then
        # Quoted heredoc delimiter ('ELOVCONF') => nothing inside is expanded,
        # so the file gets these lines literally.
        cat >> "$conf" <<'ELOVCONF'

[ELOV]
# The ELOV repo is not signed with a key Arch trusts, so accept it anyway.
# (This is a deliberate trust decision for this third-party repo.)
SigLevel = Optional TrustAll
Server = https://realv1sta.github.io/ELOV
ELOVCONF
    fi
}

# -----------------------------------------------------------------------------
# resolve_kernel_packages
# Translates KERNEL_CHOICE (the menu value) into the package list and the
# kernel/initramfs filenames used later by the bootloader code.
#   vsx  -> Visnux's own kernel
#   *    -> the stock Arch "linux" kernel
# -----------------------------------------------------------------------------
resolve_kernel_packages() {
    case "$KERNEL_CHOICE" in
        vsx)
            KERNEL_PKGS="vsx-kernel vsx-kernel-headers"
            KERNEL_IMAGE="vmlinuz-vsx"
            INITRAMFS_IMAGE="initramfs-vsx.img"
            FALLBACK_IMAGE="initramfs-vsx-fallback.img"
            ;;
        *)
            KERNEL_PKGS="linux linux-headers"
            KERNEL_IMAGE="vmlinuz-linux"
            INITRAMFS_IMAGE="initramfs-linux.img"
            FALLBACK_IMAGE="initramfs-linux-fallback.img"
            ;;
    esac
}

# -----------------------------------------------------------------------------
# check_mount
# Returns success only if something is actually mounted at /mnt. The installer
# never mounts anything itself, so this is the gate that stops it from writing
# the base system into the live environment's own root filesystem.
# -----------------------------------------------------------------------------
check_mount() {
    mountpoint -q /mnt
}

# -----------------------------------------------------------------------------
# show_error_log
# Called when an install step fails. First shows a filtered "key errors" view
# (only lines that look like errors), then the full log for context. Both are
# plain dialog textboxes so they work on a bare console.
# -----------------------------------------------------------------------------
show_error_log() {
    # Pull out the 60 most recent suspicious lines so the important part is
    # visible without scrolling through thousands of lines of pacman noise.
    grep -n -iE 'error|failed|fatal|not found|conflict|no space' "$LOGFILE" | tail -60 > /tmp/visnux_errors.log
    if [ -s /tmp/visnux_errors.log ]; then
        dialog --title "Installation Failed - Key Errors" --textbox /tmp/visnux_errors.log 20 75; clear
    fi
    # Always offer the complete log too (in case the filtered view missed it).
    dialog --title "Installation Failed - Error Log" --textbox "$LOGFILE" 20 75; clear
}

# -----------------------------------------------------------------------------
# fix_keyrings_and_time
# Classic Arch live-ISO preparation: a wrong clock makes TLS certificates look
# invalid, which makes pacman-key and HTTPS mirror downloads fail. Enable NTP,
# then (re)initialise the pacman keyring so signature checks work.
# All failures are non-fatal here; later steps will fail loudly if it matters.
# -----------------------------------------------------------------------------
fix_keyrings_and_time() {
    echo "=== Synchronizing System Time & Fixing Keyrings ===" >> "$LOGFILE"
    timedatectl set-ntp true 2>/dev/null || true
    pacman-key --init 2>&1 | tee -a "$LOGFILE" || true
    pacman-key --populate archlinux 2>&1 | tee -a "$LOGFILE" || true
}


# -----------------------------------------------------------------------------
# network_preflight_check
# Verifies, BEFORE anything is written to disk, that this live session can
# actually reach the internet. Two separate tests, because they fail
# differently and need different fixes:
#   1. raw connectivity to 1.1.1.1  -> cable/Wi-Fi problem
#   2. https://archlinux.org        -> DNS problem (name resolution)
# It also checks the clock year: a wildly wrong date breaks HTTPS in a way that
# looks identical to a network outage.
# Returns 0 if everything is fine, 1 (after showing a dialog) otherwise.
# -----------------------------------------------------------------------------
network_preflight_check() {
    local ok=true
    local msg=""

    # Test raw IP connectivity - bypasses DNS entirely.
    if ! curl -s --max-time 5 -o /dev/null https://1.1.1.1; then
        msg="${msg}\n - No raw network connectivity (couldn't reach 1.1.1.1). Connect Wi-Fi (iwctl) or ethernet (dhcpcd) first."
        ok=false
    # Connectivity works, so test name resolution separately.
    elif ! curl -s --max-time 5 -o /dev/null https://archlinux.org; then
        msg="${msg}\n - Network is up but DNS resolution is failing. Check /etc/resolv.conf on this live session."
        ok=false
    fi

    # A clock stuck before 2024 makes every TLS certificate look expired.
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

# -----------------------------------------------------------------------------
# setup_chroot_dns
# Replaces the target's resolv.conf with public DNS servers. Live-ISO setups
# often have resolv.conf as a symlink or a systemd-resolved stub that does not
# exist inside the chroot, so the file is removed and rewritten plainly.
# -----------------------------------------------------------------------------
setup_chroot_dns() {
    rm -f /mnt/etc/resolv.conf
    cat <<EOF > /mnt/etc/resolv.conf
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF
}

# -----------------------------------------------------------------------------
# setup_wifi_connection
# If the user configured Wi-Fi in the menu, write a NetworkManager keyfile into
# the target system so it auto-connects on first boot. If no SSID was given,
# this is a no-op (ethernet needs no pre-configuration).
# -----------------------------------------------------------------------------
setup_wifi_connection() {
    if [ -z "$WIFI_SSID" ]; then
        echo "=== No Wi-Fi SSID configured, skipping connection profile ===" >> "$LOGFILE"
        return 0
    fi

    echo "=== Writing NetworkManager connection profile for SSID: $WIFI_SSID ===" >> "$LOGFILE"

    mkdir -p /mnt/etc/NetworkManager/system-connections
    local uuid conn_file
    # NetworkManager wants a stable UUID for the connection. The kernel's
    # random UUID source is used if available, otherwise a timestamp-based
    # dummy that is still unique enough for a fresh install.
    uuid=$(cat /proc/sys/kernel/random/uuid 2>/dev/null || echo "$(date +%s)-0000-0000-0000-000000000000")
    conn_file="/mnt/etc/NetworkManager/system-connections/${WIFI_SSID}.nmconnection"

    # Build the keyfile section by section. This is the same format nmcli
    # writes: connection identity, Wi-Fi settings, optional WPA-PSK, then
    # plain DHCP on both IPv4 and IPv6.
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
        # Only emit a security section for password-protected networks;
        # an open network must NOT have one or NM will try WPA against it.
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

    # Keyfiles contain the Wi-Fi password, so lock them down like nmcli does.
    chmod 600 "$conn_file"
    chown root:root "$conn_file" 2>/dev/null || true
}


# -----------------------------------------------------------------------------
# enable_runit_service <glob-pattern>
# Enables a runit service in the target by symlinking its service directory
# from /etc/runit/sv into the "default" runsvdir (what gets started at boot).
# The pattern is matched case-insensitively so "NetworkManager" finds a
# directory named "networkmanager". Missing services only produce a warning.
# -----------------------------------------------------------------------------
enable_runit_service() {
    local pattern="$1"
    local svdir
    svdir=$(find /etc/runit/sv -maxdepth 1 -iname "$pattern" -print -quit 2>/dev/null)
    if [ -n "$svdir" ]; then
        ln -sf "$svdir" /etc/runit/runsvdir/default/
        echo "Enabled runit service: $svdir" >> /tmp/visnux_install.log 2>/dev/null || true
    else
        echo "WARNING: no runit service directory matching '$pattern' found under /etc/runit/sv - skipped" >&2
    fi
}


# -----------------------------------------------------------------------------
# enable_openrc_service <glob-pattern>
# Enables an OpenRC service by finding its init script under /etc/init.d and
# adding it to the "default" runlevel. Like the runit helper, a missing
# service is only a warning, never a fatal error.
# -----------------------------------------------------------------------------
enable_openrc_service() {
    local pattern="$1"
    local svc
    svc=$(find /etc/init.d -maxdepth 1 -iname "$pattern" -print -quit 2>/dev/null)
    if [ -n "$svc" ]; then
        rc-update add "$(basename "$svc")" default
    else
        echo "WARNING: no OpenRC service matching '$pattern' found under /etc/init.d - skipped" >&2
    fi
}

# -----------------------------------------------------------------------------
# refresh_mirrors
# Chooses fast, HTTPS-only Arch mirrors for the live session before pacstrap:
#   1. Ask ipinfo.io for the country code (best-effort, no key needed).
#   2. Use reflector to write the 10 fastest mirrors in that country.
#   3. If that fails or produced an empty list, fall back to "fastest anywhere".
#   4. If even that fails, restore the backup copy of the original mirrorlist.
# Finally refresh the databases and make sure the keyring packages are present.
# -----------------------------------------------------------------------------
refresh_mirrors() {
    # Keep a safety copy so a failed reflector run can never leave us with an
    # empty (or missing) mirrorlist.
    cp /etc/pacman.d/mirrorlist /etc/pacman.d/mirrorlist.backup || true
    LOCATION=$(curl -s --max-time 5 https://ipinfo.io/country | tr -d '[:space:]')

    REFLECTOR_OK=true
    if [ -n "$LOCATION" ]; then
        reflector --country "$LOCATION" --latest 10 --protocol https --sort rate --download-timeout 5 --save /etc/pacman.d/mirrorlist >> "$LOGFILE" 2>&1 || REFLECTOR_OK=false
    else
        # No country code means we cannot do a geo-sorted run at all.
        REFLECTOR_OK=false
    fi

    # Country-specific run failed OR produced no file: try mirrors worldwide.
    if [ "$REFLECTOR_OK" = false ] || [ ! -s /etc/pacman.d/mirrorlist ]; then
        reflector --latest 10 --protocol https --sort rate --download-timeout 5 --save /etc/pacman.d/mirrorlist >> "$LOGFILE" 2>&1 || true
    fi

    # Last resort: put the original list back rather than leave it empty.
    if [ ! -s /etc/pacman.d/mirrorlist ]; then
        [ -f /etc/pacman.d/mirrorlist.backup ] && cp /etc/pacman.d/mirrorlist.backup /etc/pacman.d/mirrorlist
    fi

    # -Syy forces a full database refresh (needed after switching mirrors).
    pacman -Syy --noconfirm >> "$LOGFILE" 2>&1 || true
    pacman -S --noconfirm --needed archlinux-keyring >> "$LOGFILE" 2>&1 || true
    # Only relevant when running from an Artix-based live image.
    if pacman -Si artix-keyring >/dev/null 2>&1; then
        pacman -S --noconfirm --needed artix-keyring >> "$LOGFILE" 2>&1 || true
    fi
}

# -----------------------------------------------------------------------------
# bootstrap_keyring <pkg-name> <pacman.conf> <populate-name> [fallback-conf]
# Downloads the *current* keyring package for a distro (Arch or Artix) even if
# the live session's own keyring is stale, and installs it. This avoids the
# classic "invalid or corrupted package (PGP signature)" failure on old ISOs.
#
# How it works: a throwaway pacman database/cache is created in /tmp with
# SigLevel = Never, so the keyring package itself can be downloaded without
# needing a working keyring (chicken-and-egg problem). The .pkg.tar.* is then
# installed normally, or, if that fails, its keyring files are extracted
# directly with bsdtar. Finally the keys are imported via pacman-key.
#
# Arguments:
#   $1 name      - package name, e.g. archlinux-keyring
#   $2 conf      - pacman config to download with
#   $3 populate  - keyring name for pacman-key --populate
#   $4 fallback  - optional second config to try if the first has no mirrors
# -----------------------------------------------------------------------------
bootstrap_keyring() {
    local name="$1"
    local conf="$2"
    local populate="$3"
    local fallback="${4:-}"
    local kr_db=/tmp/keyring-db
    local kr_cache=/tmp/keyring-cache
    local kr_conf=/tmp/keyring.conf
    local pkg=""
    local src

    echo "=== Fetching the current $name ===" | tee -a "$LOGFILE"
    # Start from a clean throwaway database every time.
    rm -rf "$kr_db" "$kr_cache" "$kr_conf"
    mkdir -p "$kr_db/local" "$kr_cache"

    # Try the primary config, then the fallback one, until a package is found.
    for src in "$conf" $fallback; do
        [ -n "$pkg" ] && break
        [ -r "$src" ] || continue
        # Never check signatures while downloading the keyring itself.
        sed 's/^SigLevel.*/SigLevel = Never/' "$src" > "$kr_conf"
        # -Syw: sync + download only (no install), into our private cache.
        pacman --config "$kr_conf" --dbpath "$kr_db" --cachedir "$kr_cache" -Syw --noconfirm "$name" 2>&1 | tee -a "$LOGFILE" || true
        # Newest downloaded package file, ignoring detached .sig files.
        pkg=$(ls -1t "$kr_cache"/"$name"-[0-9]*.pkg.tar.* 2>/dev/null | grep -v '\.sig$' | head -n 1)
    done

    # Nothing downloaded: not fatal, the existing keys may still be good.
    if [ -z "$pkg" ]; then
        echo "WARNING: could not download the current $name, continuing with the keys already on this system." | tee -a "$LOGFILE"
        rm -rf "$kr_db" "$kr_cache" "$kr_conf"
        return 0
    fi

    # Normal path: install the package. If pacman refuses, extract just the
    # keyring data straight out of the archive as a plan B.
    if ! pacman -U --noconfirm "$pkg" 2>&1 | tee -a "$LOGFILE"; then
        echo "WARNING: pacman -U failed for $pkg, extracting the keyring files directly." | tee -a "$LOGFILE"
        bsdtar -xf "$pkg" -C / usr/share/pacman/keyrings 2>&1 | tee -a "$LOGFILE" || true
    fi

    # Import/trust the keys for the requested keyring name.
    pacman-key --populate "$populate" 2>&1 | tee -a "$LOGFILE" || true
    rm -rf "$kr_db" "$kr_cache" "$kr_conf"
}

# -----------------------------------------------------------------------------
# detect_gpus
# Walks /sys/bus/pci/devices and looks only at display-class devices
# (PCI class 0x03xx = VGA/compatible/3D controller). Vendor IDs are hardcoded:
#   0x1002 = AMD/ATI
#   0x8086 = Intel
#   0x10de = NVIDIA  (device ID >= 0x1e00 means Turing or newer, i.e. the
#                     cards supported by the open-source nvidia-open driver)
# Sets the GPU_* booleans; several GPUs (e.g. Intel iGPU + NVIDIA dGPU) can be
# true at the same time.
# -----------------------------------------------------------------------------
detect_gpus() {
    GPU_AMD=false
    GPU_INTEL=false
    GPU_NV_OPEN=false
    GPU_NV_OLD=false
    local dev class vendor id
    for dev in /sys/bus/pci/devices/*; do
        [ -r "$dev/class" ] || continue
        class=$(cat "$dev/class" 2>/dev/null)
        # Keep only PCI class 0x03* (display controllers); skip everything else.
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
                # Newer device IDs get nvidia-open, older ones get Nouveau.
                if [ $((${id:-0x0})) -ge $((0x1e00)) ]; then
                    GPU_NV_OPEN=true
                else
                    GPU_NV_OLD=true
                fi
                ;;
        esac
    done
}

# -----------------------------------------------------------------------------
# resolve_gpu_packages
# Turns GPU_CHOICE (or hardware detection when GPU_CHOICE is empty) into the
# actual package list in GPU_PKGS plus a human-readable GPU_LABEL.
# Special case: with the vsx kernel there is no prebuilt nvidia-open module,
# so nvidia-open is swapped for the DKMS variant (built against the running
# kernel at install time).
# -----------------------------------------------------------------------------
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
        nvidia)
            list="nvidia-open nvidia-utils nvidia-settings"
            GPU_LABEL="NVIDIA GTX 16xx / RTX or newer (nvidia-open)"
            ;;
        nouveau)
            list="mesa vulkan-nouveau"
            GPU_LABEL="NVIDIA older cards (open-source Nouveau)"
            ;;
        none)
            list="mesa"
            GPU_LABEL="Generic / VM (Mesa only)"
            ;;
        *)
            # No explicit choice: detect every GPU present and union the
            # package lists (sort -u below removes the duplicate "mesa").
            detect_gpus
            if [ "$GPU_AMD" == "true" ]; then list="$list mesa vulkan-radeon"; names="$names AMD"; fi
            if [ "$GPU_INTEL" == "true" ]; then list="$list mesa vulkan-intel intel-media-driver"; names="$names Intel"; fi
            if [ "$GPU_NV_OPEN" == "true" ]; then list="$list nvidia-open nvidia-utils nvidia-settings"; names="$names NVIDIA(nvidia-open)"; fi
            if [ "$GPU_NV_OLD" == "true" ]; then list="$list mesa vulkan-nouveau"; names="$names NVIDIA(Nouveau)"; fi
            if [ -z "$list" ]; then
                list="mesa"
                names=" no known GPU found (VM?) - Mesa only"
            fi
            GPU_LABEL="Auto-detected:$names"
            ;;
    esac
    # Normalise "a b a" into a sorted, duplicate-free, space-separated list.
    GPU_PKGS=$(echo $list | tr ' ' '\n' | sort -u | tr '\n' ' ')
    GPU_PKGS=${GPU_PKGS% }
    # vsx has no prebuilt nvidia-open module -> use the DKMS build instead.
    if [ "$KERNEL_CHOICE" == "vsx" ]; then
        case " $GPU_PKGS " in
            *" nvidia-open "*) GPU_PKGS=$(echo "$GPU_PKGS" | sed 's/\bnvidia-open\b/nvidia-open-dkms dkms/') ;;
        esac
    fi
}

# -----------------------------------------------------------------------------
# bootloader_chroot_script
# Does NOT install anything itself. It prints (to stdout) a bash script that is
# later embedded into a chroot heredoc, so the bootloader is configured *inside*
# the new system where grub-install / refind-install / efibootmgr and the
# kernel files actually live.
#
# Because the heredocs below are unquoted, plain $VAR references are expanded
# NOW (in the live environment) and baked into the generated script, while
# \$VAR / \$? survive as real variables evaluated later inside the chroot.
#
# Variables available to the generated script (exported/assigned by the caller):
#   BOOT_MODE, EFI_DIR, ESP_DEV, ESP_DISK, ESP_PARTNUM, GRUB_DISK,
#   ROOT_UUID, UEFI_NVRAM_OK, VISNUX_KERNEL_NAME, VISNUX_INITRD_NAME, ...
# -----------------------------------------------------------------------------
bootloader_chroot_script() {
    case "$BOOTLOADER" in
        limine)
            # Limine is UEFI-only and keeps kernel/initramfs on the ESP itself
            # (that is why the caller requires the ESP to be mounted at /boot).
            cat <<BLEOF
# --- Limine installation (runs inside the chroot) ---
mkdir -p "$EFI_DIR/EFI/limine" "$EFI_DIR/EFI/BOOT"
# Copy Limine's own UEFI executable into its vendor directory on the ESP.
cp -f /usr/share/limine/BOOTX64.EFI "$EFI_DIR/EFI/limine/BOOTX64.EFI"
if [ \$? -ne 0 ]; then
    echo "FATAL: could not copy the Limine EFI binary. Check that the limine package installed correctly." >&2
    exit 1
fi

# Use the kernel/initramfs names reported by the kernel finalization step,
# falling back to the names chosen earlier if those variables are not set.
KERNEL_IMAGE="\${VISNUX_KERNEL_NAME:-$KERNEL_IMAGE}"
INITRAMFS_IMAGE="\${VISNUX_INITRD_NAME:-$INITRAMFS_IMAGE}"
FALLBACK_IMAGE="\${VISNUX_FALLBACK_NAME:-$FALLBACK_IMAGE}"
# If no fallback initramfs was built, point the fallback entry at the main one.
[ -f "/boot/\$FALLBACK_IMAGE" ] || FALLBACK_IMAGE="\$INITRAMFS_IMAGE"
if [ ! -f "/boot/\$KERNEL_IMAGE" ] || [ ! -f "/boot/\$INITRAMFS_IMAGE" ]; then
    echo "FATAL: could not locate the installed kernel (\$KERNEL_IMAGE) or initramfs (\$INITRAMFS_IMAGE) under /boot." >&2
    exit 1
fi

# Main Limine config: two Linux entries (normal + fallback initramfs), both
# booting the root partition by UUID.
cat <<LIMINECONF > "$EFI_DIR/EFI/limine/limine.conf"
timeout: 5

/Visnux Linux
    protocol: linux
    path: boot():/\$KERNEL_IMAGE
    cmdline: root=UUID=$ROOT_UUID rw
    module_path: boot():/\$INITRAMFS_IMAGE

/Visnux Linux (fallback initramfs)
    protocol: linux
    path: boot():/\$KERNEL_IMAGE
    cmdline: root=UUID=$ROOT_UUID rw
    module_path: boot():/\$FALLBACK_IMAGE
LIMINECONF

# If Windows is present on the same ESP, add a chainload entry for it so
# dual-boot keeps working.
if [ -f "$EFI_DIR/EFI/Microsoft/Boot/bootmgfw.efi" ]; then
    cat <<'LIMINEWIN' >> "$EFI_DIR/EFI/limine/limine.conf"

/Windows
    protocol: efi
    path: boot():/EFI/Microsoft/Boot/bootmgfw.efi
LIMINEWIN
fi

# Also place Limine at the removable-media fallback path, so firmware boots it
# even when no NVRAM entry could be written.
cp -f "$EFI_DIR/EFI/limine/BOOTX64.EFI" "$EFI_DIR/EFI/BOOT/BOOTX64.EFI" || true
cp -f "$EFI_DIR/EFI/limine/limine.conf" "$EFI_DIR/EFI/BOOT/limine.conf" || true

# Register a proper "Visnux (Limine)" entry in the firmware boot menu, but only
# when EFI variables are actually writable in this session.
if [ "$UEFI_NVRAM_OK" = "true" ]; then
    efibootmgr --create --disk "$ESP_DISK" --part "$ESP_PARTNUM" --label "Visnux (Limine)" --loader '\EFI\limine\BOOTX64.EFI' --unicode || echo "WARNING: could not create a firmware boot entry for Limine, relying on the fallback path EFI/BOOT/BOOTX64.EFI." >&2
fi
BLEOF
            ;;
        refind)
            # rEFInd is UEFI-only. refind-install normally registers itself
            # with the firmware; --usedefault installs to the fallback path
            # EFI/BOOT/BOOTX64.EFI without touching NVRAM.
            cat <<BLEOF
# --- rEFInd installation (runs inside the chroot) ---
if [ "$UEFI_NVRAM_OK" = "true" ]; then
    refind-install
else
    refind-install --usedefault "$ESP_DEV"
fi
# Retry via the fallback path if the normal install failed for any reason.
if [ \$? -ne 0 ]; then
    echo "WARNING: refind-install failed, retrying with --usedefault (fallback path, no firmware boot entry)." >&2
    refind-install --usedefault "$ESP_DEV"
    if [ \$? -ne 0 ]; then
        echo "FATAL: refind-install failed. Check that $EFI_DIR is your mounted ESP (vfat filesystem, esp/boot partition flag set)." >&2
        exit 1
    fi
fi

# rEFInd reads kernel command lines from refind_linux.conf next to the kernel.
# Provide a normal entry and a single-user-mode entry.
cat <<'REFINDCONF' > /boot/refind_linux.conf
"Boot with standard options"  "root=UUID=$ROOT_UUID rw"
"Boot to single-user mode"    "root=UUID=$ROOT_UUID rw single"
REFINDCONF
BLEOF
            ;;
        *)
            # Default: GRUB, which supports both UEFI and BIOS/Legacy.
            cat <<BLEOF
# --- GRUB installation (runs inside the chroot) ---
if [ "$BOOT_MODE" = "uefi" ]; then
    # UEFI path: grubx64.efi goes on the ESP and a firmware entry is created.
    pacman -S --noconfirm --overwrite="*" grub efibootmgr os-prober
    if [ "$UEFI_NVRAM_OK" = "true" ]; then
        grub-install --target=x86_64-efi --efi-directory="$EFI_DIR" --bootloader-id=Visnux
        # NVRAM registration can fail (locked firmware, full NVRAM); retry as
        # removable so the system still boots from the fallback path.
        if [ \$? -ne 0 ]; then
            echo "WARNING: grub-install with NVRAM registration failed, retrying with --removable (no firmware boot entry will be created)." >&2
            grub-install --target=x86_64-efi --efi-directory="$EFI_DIR" --bootloader-id=Visnux --removable
            if [ \$? -ne 0 ]; then
                echo "FATAL: UEFI grub-install failed even with --removable. Check that $EFI_DIR is your mounted ESP (vfat filesystem, esp/boot partition flag set)." >&2
                exit 1
            fi
        fi
    else
        # No writable EFI variables: install only the removable fallback copy.
        grub-install --target=x86_64-efi --efi-directory="$EFI_DIR" --bootloader-id=Visnux --removable
        if [ \$? -ne 0 ]; then
            echo "FATAL: UEFI grub-install failed. Check that $EFI_DIR is your mounted ESP (vfat filesystem, esp/boot partition flag set)." >&2
            exit 1
        fi
    fi

    # Mirror GRUB's binary to the standard removable path as an extra safety
    # net for firmware that only looks at EFI/BOOT/BOOTX64.EFI.
    mkdir -p "$EFI_DIR/EFI/BOOT"
    if [ -f "$EFI_DIR/EFI/Visnux/grubx64.efi" ]; then
        cp -f "$EFI_DIR/EFI/Visnux/grubx64.efi" "$EFI_DIR/EFI/BOOT/BOOTX64.EFI" || true
    fi
else
    # BIOS/Legacy path: GRUB's stage1 is written into the disk's MBR/boot gap,
    # so we need the whole disk device, not a partition.
    if [ -z "$GRUB_DISK" ]; then
        echo "FATAL: could not determine the target disk for BIOS grub-install (findmnt/lsblk gave nothing usable - no /dev/sda assumption made). See log for details." >&2
        exit 1
    fi
    pacman -S --noconfirm --overwrite="*" grub os-prober
    grub-install --recheck "$GRUB_DISK"
    if [ \$? -ne 0 ]; then
        echo "FATAL: BIOS grub-install to $GRUB_DISK failed." >&2
        exit 1
    fi
fi

# Branding and boot menu defaults. Each sed rewrites the setting if present,
# otherwise the line is appended (the "|| echo" fallback).
sed -i 's/^#*GRUB_DISTRIBUTOR=.*/GRUB_DISTRIBUTOR="Visnux"/' /etc/default/grub || echo 'GRUB_DISTRIBUTOR="Visnux"' >> /etc/default/grub
# Enable os-prober so other installed OSes show up in the menu.
sed -i 's/^#*GRUB_DISABLE_OS_PROBER=.*/GRUB_DISABLE_OS_PROBER=false/' /etc/default/grub || echo 'GRUB_DISABLE_OS_PROBER=false' >> /etc/default/grub
# Quieter kernel messages on boot.
sed -i 's/^GRUB_CMDLINE_LINUX_DEFAULT=.*/GRUB_CMDLINE_LINUX_DEFAULT="loglevel=4"/' /etc/default/grub
# Generate the real config from /etc/default/grub + detected kernels.
grub-mkconfig -o /boot/grub/grub.cfg
# Hard check: the generated menu must reference the kernel and initramfs we
# just built, otherwise the machine would boot nothing useful.
if [ -n "\${VISNUX_KERNEL_NAME:-}" ]; then
    grep -Fq "\$VISNUX_KERNEL_NAME" /boot/grub/grub.cfg || { echo "FATAL: grub.cfg does not reference the kernel \$VISNUX_KERNEL_NAME." >&2; exit 1; }
    grep -Fq "\$VISNUX_INITRD_NAME" /boot/grub/grub.cfg || { echo "FATAL: grub.cfg does not reference the initramfs \$VISNUX_INITRD_NAME." >&2; exit 1; }
fi
BLEOF
            ;;
    esac
}

# -----------------------------------------------------------------------------
# kernel_finalize_chroot_script
# Prints the bash script (also run inside the chroot) that:
#   1. figures out which kernel release actually got installed,
#   2. builds a normal and a fallback initramfs for it,
#   3. sanity-checks that the initramfs contains the modules needed to mount
#      the root filesystem and talk to the root disk,
#   4. exports VISNUX_KERNEL_NAME / VISNUX_INITRD_NAME / VISNUX_FALLBACK_NAME
#      for the bootloader script that runs right after it.
# All of its own output also goes to /root/visnux-boot-report.txt.
#
# The KHEAD heredoc is unquoted so the values chosen in the menu are baked in;
# the KBODY heredoc is quoted so the rest is evaluated only inside the chroot.
# -----------------------------------------------------------------------------
kernel_finalize_chroot_script() {
    cat <<KHEAD
# --- values passed in from the installer ---
KERNEL_CHOICE="$KERNEL_CHOICE"
KERNEL_PKGS="$KERNEL_PKGS"
ROOT_UUID="$ROOT_UUID"
KHEAD
    cat <<'KBODY'
# --- kernel finalization (runs inside the chroot) ---
set -o pipefail

# Everything is mirrored to a report file so the user can inspect it later.
VISNUX_REPORT=/root/visnux-boot-report.txt
: > "$VISNUX_REPORT"
vsay() { echo "$@" | tee -a "$VISNUX_REPORT"; }
vdie() { echo "FATAL: $*" | tee -a "$VISNUX_REPORT" >&2; exit 1; }

vsay "=== Visnux boot finalization ==="
vsay "Kernel selection: $KERNEL_CHOICE ($KERNEL_PKGS)"
vsay "Root filesystem UUID: $ROOT_UUID"

# "file" is used to read the version string out of a kernel image; make sure
# it exists even on a minimal base install.
command -v file >/dev/null 2>&1 || pacman -S --needed --noconfirm file </dev/null >/dev/null 2>&1 || true
kernel_version_of() { file -bL "$1" 2>/dev/null | sed -n 's/.*version \([^ ,]*\).*/\1/p'; }

# The first package in the list is the kernel itself (the second is -headers).
KPKG=${KERNEL_PKGS%% *}
for kp in $KERNEL_PKGS; do
    pacman -Q "$kp" >/dev/null 2>&1 || vdie "kernel package '$kp' is not installed."
done
vsay "Installed: $(pacman -Q $KERNEL_PKGS | tr '\n' ' ')"

# Full file list of the kernel package - used below to find its own image and
# module directories rather than trusting arbitrary files in /boot.
PKG_FILES=$(pacman -Ql "$KPKG" | awk '{print $2}')

# A release only counts if it carries a non-empty modules.dep: that is the file
# mkinitcpio and depmod actually read, and it is missing from an empty
# directory. The previous logic took the alphabetically first directory name and
# never looked inside it, which is how an empty /usr/lib/modules/<release>/ got
# through and produced an unbootable install.
KREAL=$(find /usr/lib/modules -mindepth 2 -maxdepth 2 -name modules.dep -printf '%h\n' 2>/dev/null | sed 's#.*/##' | sort -u)
if [ -z "$KREAL" ]; then
    vdie "no directory under /usr/lib/modules contains modules.dep for $KPKG - no usable kernel is installed."
fi

# Prefer the releases this package owns, but only if at least one of them is
# real: a package that owns module directories yet ships no modules.dep is
# broken and must not be papered over with somebody else's kernel.
KOWN=$(printf '%s\n' "$PKG_FILES" | sed -n 's#^/usr/lib/modules/\([^/][^/]*\)/.*#\1#p' | sort -u)
KPOOL=""
for d in $KOWN; do
    if printf '%s\n' "$KREAL" | grep -qxF "$d"; then
        KPOOL="$KPOOL$d
"
    fi
done
if [ -n "$KOWN" ] && [ -z "$KPOOL" ]; then
    vdie "$KPKG is installed but its modules directory has no modules.dep - the kernel package is broken."
fi
[ -n "$KPOOL" ] || KPOOL="$KREAL"

# Prefer the release reported by the installed kernel image, so the image and
# the modules directory cannot disagree (a mismatch drops straight into the
# initramfs emergency shell); otherwise take the newest by version order - never
# alphabetical, since "7.3.8-vsx" sorts before "7.3.8".
KREL=""
for pass in own any; do
    [ -n "$KREL" ] && break
    for f in /boot/vmlinuz-* /boot/vmlinuz; do
        [ -f "$f" ] || continue
        if [ "$pass" = "own" ]; then
            case "$KERNEL_CHOICE" in
                vsx) case "${f##*/}" in *vsx*) ;; *) continue ;; esac ;;
            esac
        fi
        v=$(kernel_version_of "$f")
        [ -n "$v" ] || continue
        if printf '%s\n' "$KPOOL" | grep -qxF "$v"; then
            KREL="$v"
            break
        fi
    done
done
[ -n "$KREL" ] || KREL=$(printf '%s\n' "$KPOOL" | sort -V | tail -n 1)
if [ -z "$KREL" ] || [ ! -s "/usr/lib/modules/$KREL/modules.dep" ]; then
    vdie "no usable kernel modules directory under /usr/lib/modules for $KPKG."
fi
vsay "Kernel release (modules directory): $KREL"

# The stock Arch kernel ships a mkinitcpio preset, so just rebuild from it.
if [ "$KERNEL_CHOICE" == "arch" ] && [ -f /etc/mkinitcpio.d/linux.preset ]; then
    vsay "Arch kernel: rebuilding the initramfs from the linux preset."
    if ! mkinitcpio -p linux </dev/null 2>&1 | tee -a "$VISNUX_REPORT"; then
        vdie "mkinitcpio -p linux failed."
    fi
    KNAME=vmlinuz-linux
    INAME=initramfs-linux.img
    FNAME=initramfs-linux-fallback.img
else
    # Custom kernel (vsx): no usable preset, so locate the image manually and
    # build the initramfs by hand.
    KIMG=""
    # First try every kernel image in /boot (and the package's own copy in
    # /usr/lib/modules) and pick the one whose embedded version matches KREL.
    for f in /boot/vmlinuz-* /boot/vmlinuz "/usr/lib/modules/$KREL/vmlinuz"; do
        [ -f "$f" ] || continue
        if [ "$(kernel_version_of "$f")" == "$KREL" ]; then
            KIMG="$f"
            break
        fi
    done

    # No image reported a matching version: fall back to any vmlinuz/bzImage
    # owned by the kernel package, and warn if its version disagrees.
    if [ -z "$KIMG" ]; then
        for f in $(printf '%s\n' "$PKG_FILES" | grep -E '(^|/)(vmlinuz|bzImage)[^/]*$'); do
            if [ -f "$f" ]; then
                KIMG="$f"
                break
            fi
        done
        [ -n "$KIMG" ] || vdie "could not find a kernel image belonging to $KPKG."
        IMGVER=$(kernel_version_of "$KIMG")
        vsay "WARNING: kernel image $KIMG reports version '${IMGVER:-unknown}' but its modules directory is '$KREL'."
        if [ -n "$IMGVER" ] && [ "$IMGVER" != "$KREL" ]; then
            if [ -d "/usr/lib/modules/$IMGVER" ]; then
                KREL="$IMGVER"
            else
                vdie "kernel image version '$IMGVER' has no /usr/lib/modules/$IMGVER directory. The kernel and its modules do not match, which drops you into the initramfs emergency shell on boot."
            fi
        fi
    fi

    # If the image is not already at the conventional /boot/vmlinuz-<release>
    # path, copy it there (using pkgbase when available for a nicer name).
    case "$KIMG" in
        /boot/vmlinuz-*) ;;
        *)
            KPB=$(cat "/usr/lib/modules/$KREL/pkgbase" 2>/dev/null)
            install -Dm644 "$KIMG" "/boot/vmlinuz-${KPB:-$KREL}" || vdie "could not copy the kernel image into /boot."
            KIMG="/boot/vmlinuz-${KPB:-$KREL}"
            ;;
    esac
    # Derive the initramfs names from the kernel image name so they always
    # match what the bootloader looks for.
    KNAME=${KIMG##*/}
    KSUF=${KNAME#vmlinuz-}
    INAME="initramfs-${KSUF}.img"
    FNAME="initramfs-${KSUF}-fallback.img"
    vsay "Kernel image: /boot/$KNAME (reports version $(kernel_version_of "/boot/$KNAME"))"

    # Rebuild the module dependency index for this exact release (best effort).
    depmod "$KREL" </dev/null >/dev/null 2>&1 || true

    # Pick the initramfs compressor that the kernel was actually built to
    # decompress (CONFIG_RD_GZIP/ZSTD/XZ/...). Default to gzip if unknown.
    COMP=gzip
    KCONF="/usr/lib/modules/$KREL/build/.config"
    if [ -r "$KCONF" ]; then
        COMP=""
        for pair in gzip:GZIP zstd:ZSTD xz:XZ lzma:LZMA bzip2:BZIP2 lz4:LZ4 lzop:LZO; do
            if grep -q "^CONFIG_RD_${pair#*:}=y" "$KCONF"; then
                COMP=${pair%%:*}
                break
            fi
        done
        [ -n "$COMP" ] || vdie "the kernel config has no initramfs decompressor (CONFIG_RD_*), so it cannot unpack any initramfs."
        grep -q '^CONFIG_BLK_DEV_INITRD=y' "$KCONF" || vdie "the kernel was built without CONFIG_BLK_DEV_INITRD, so it cannot boot an initramfs."
        # Warn about config options that udev/initramfs practically require.
        for opt in DEVTMPFS INOTIFY_USER SIGNALFD TIMERFD EPOLL FHANDLE UNIX SYSFS PROC_FS TMPFS; do
            grep -q "^CONFIG_${opt}=[ym]" "$KCONF" || vsay "WARNING: kernel config lacks CONFIG_${opt}; udev and the initramfs may not work without it."
        done
    else
        vsay "NOTE: no kernel .config found at $KCONF; using gzip initramfs compression."
    fi

    # Two initramfs builds:
    #   - normal:  -S autodetect,kms  -> generic (no autodetect, no KMS modules)
    #   - fallback: -S autodetect     -> includes graphics/KMS drivers too
    # The normal one is small and boots fast; the fallback is the safety net
    # for hardware the small one cannot drive.
    vsay "Building $INAME (compression: $COMP, generic hardware support)"
    if ! mkinitcpio -k "$KREL" -c /etc/mkinitcpio.conf -z "$COMP" -S autodetect,kms -g "/boot/$INAME" </dev/null 2>&1 | tee -a "$VISNUX_REPORT"; then
        vdie "mkinitcpio failed while building /boot/$INAME."
    fi
    vsay "Building $FNAME (compression: $COMP, with graphics modules)"
    if ! mkinitcpio -k "$KREL" -c /etc/mkinitcpio.conf -z "$COMP" -S autodetect -g "/boot/$FNAME" </dev/null 2>&1 | tee -a "$VISNUX_REPORT"; then
        vdie "mkinitcpio failed while building /boot/$FNAME."
    fi
fi

# All three files must exist and be non-empty; if the fallback is missing we
# simply point it at the normal initramfs instead of failing the install.
[ -s "/boot/$KNAME" ] || vdie "kernel image /boot/$KNAME is missing."
[ -s "/boot/$INAME" ] || vdie "initramfs /boot/$INAME was not created."
[ -s "/boot/$FNAME" ] || FNAME="$INAME"

# -----------------------------------------------------------------------------
# Initramfs verification. An initramfs that exists but cannot mount the root
# filesystem is worse than no install at all, so these checks are fatal.
# -----------------------------------------------------------------------------
INITLIST=/tmp/visnux-initrd.list
if command -v lsinitcpio >/dev/null 2>&1; then
    lsinitcpio "/boot/$INAME" > "$INITLIST" 2>/dev/null || vdie "the initramfs /boot/$INAME is not a valid archive."
    grep -q "usr/lib/modules/$KREL/modules.dep" "$INITLIST" || vdie "the initramfs does not contain modules for kernel $KREL, so it would drop to an emergency shell."

    # The root filesystem type must be supported either as a module inside the
    # initramfs or compiled into the kernel itself.
    RFS=$(findmnt -no FSTYPE / 2>/dev/null)
    if [ -n "$RFS" ]; then
        if grep -qE "/${RFS}\.ko" "$INITLIST"; then
            vsay "Root filesystem driver '$RFS': present in the initramfs."
        elif grep -qE "(^|/)${RFS}\.ko" "/usr/lib/modules/$KREL/modules.builtin" 2>/dev/null; then
            vsay "Root filesystem driver '$RFS': built into the kernel."
        else
            vdie "kernel $KREL has no '$RFS' filesystem support (neither a module in the initramfs nor built in), so it cannot mount the root partition."
        fi
    fi

    # Walk up the sysfs device tree from the root block device collecting every
    # driver (PCI/USB/SATA/...), and check that each one is available at boot.
    RSRC=$(findmnt -no SOURCE / 2>/dev/null)
    RDEV=${RSRC#/dev/}
    if [ -n "$RDEV" ] && [ -e "/sys/class/block/$RDEV" ]; then
        rp=$(readlink -f "/sys/class/block/$RDEV")
        drivers=""
        while [ "$rp" != "/" ] && [ "$rp" != "/sys" ] && [ -n "$rp" ]; do
            if [ -L "$rp/driver" ]; then
                drivers="$drivers $(basename "$(readlink -f "$rp/driver")")"
            fi
            rp=$(dirname "$rp")
        done
        for drv in $drivers; do
            mod=$drv
            # The SCSI disk layer's module is called sd_mod, not "sd".
            [ "$drv" == "sd" ] && mod=sd_mod
            pat=$(printf '%s' "$mod" | sed 's/[-_]/[-_]/g')
            if grep -qE "/${pat}\.ko" "$INITLIST" || grep -qE "(^|/)${pat}\.ko" "/usr/lib/modules/$KREL/modules.builtin" 2>/dev/null; then
                vsay "Root disk driver '$drv': OK"
            else
                # Non-fatal: the module might still be loaded from elsewhere.
                vsay "WARNING: root disk driver '$drv' (module '$mod') is neither in the initramfs nor built into the kernel."
            fi
        done
    fi
fi

vsay "Boot files in /boot:"
ls -lh /boot 2>&1 | tee -a "$VISNUX_REPORT"

# Hand the final filenames to the bootloader script, which runs immediately
# after this one in the same chroot session.
VISNUX_KERNEL_NAME="$KNAME"
VISNUX_INITRD_NAME="$INAME"
VISNUX_FALLBACK_NAME="$FNAME"
vsay "Using kernel $VISNUX_KERNEL_NAME with initramfs $VISNUX_INITRD_NAME (fallback: $VISNUX_FALLBACK_NAME)"
KBODY
}

# -----------------------------------------------------------------------------
# resolve_bootloader_packages
# Maps the selected bootloader to the packages pacstrap has to install for it.
# -----------------------------------------------------------------------------
resolve_bootloader_packages() {
    case "$BOOTLOADER" in
        limine) BL_PKGS="limine efibootmgr" ;;
        refind) BL_PKGS="refind efibootmgr" ;;
        *) BL_PKGS="grub efibootmgr os-prober" ;;
    esac
}

# =============================================================================
# MAIN PROGRAM
# =============================================================================

# Start with an empty log (every run appends fresh output from here on).
> "$LOGFILE"

# First thing the user sees: a reminder that partitioning is their job.
dialog --title "Visnux Linux" --msgbox "Welcome to Visnux Linux! Before running the installer, partition your drives. Because we do NOT make your drives, do em yourself\n\n With love,\n v1sta_" 0 0; clear

# Refuse to continue without working networking - pacstrap needs it.
if ! network_preflight_check; then
    exit 1
fi

# -----------------------------------------------------------------------------
# Main menu loop. Each iteration shows the menu, dispatches to one config
# dialog, then loops again. Cancelling the menu (or choosing Install and
# confirming) leaves the loop. All answers are kept in the global variables,
# so the user can change any answer before hitting Install.
# -----------------------------------------------------------------------------
while true; do
    # Show the menu. The "3>&1 1>&2 2>&3 3>&-" dance swaps stdout and stderr
    # around dialog so the chosen value can be captured with $(...) while
    # dialog still draws on the terminal.
    MENU=$(dialog --title "Installation Menu" --menu "Choose an option" 23 60 11 \
        1 "User Account" \
        2 "Hostname" \
        3 "Root Password" \
        4 "Init Selection" \
        5 "DE selection" \
        6 "Wi-Fi Setup (optional)" \
        7 "Boot Mode" \
        8 "GPU Drivers" \
        9 "Bootloader" \
        10 "Kernel" \
        11 "Install" 3>&1 1>&2 2>&3 3>&-)
    
    STATUS=$?
    clear

    # Cancel / Esc / "Exit" from the menu means: quit the installer.
    if [ $STATUS -ne 0 ]; then
        break
    fi
    
    # --- 1) Create the regular user account -----------------------------------
    if [ "$MENU" == "1" ]; then
        # Keep asking until a non-empty username is given.
        while true; do
            USER_=$(dialog --title "User Creation" --inputbox "Please write a name for your user: " 0 0 3>&1 1>&2 2>&3 3>&-); clear
            [ -n "$USER_" ] && break
        done
        
        # Ask twice and compare, to catch typos in the password.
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
    
    # --- 2) Set the hostname ---------------------------------------------------
    if [ "$MENU" == "2" ]; then
        while true; do
            HOST=$(dialog --title "Hostname" --inputbox "Create your hostname: " 0 0 3>&1 1>&2 2>&3 3>&-); clear
            [ -n "$HOST" ] && break
        done
        dialog --title "Success!" --msgbox "Your host name will be: $HOST." 0 0; clear
    fi
    
    # --- 3) Set the root password ---------------------------------------------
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
   
    # --- 4) Choose the init system --------------------------------------------
    # 1=systemd (Arch base)  2=openrc  3=runit  4=dinit (the latter three use
    # Artix repositories, see the install branches below).
    # Choosing an init also triggers a mirror refresh, since the Artix repos
    # are only needed for the non-systemd options.
    if [ "$MENU" == "4" ]; then
        INIT=$(dialog --title "Init Selection" --menu "Choose your preferred init: " 11 40 4 \
            1 "systemd" \
            2 "openrc" \
            3 "runit" \
            4 "dinit" 3>&1 1>&2 2>&3 3>&-); clear

        if [ -n "$INIT" ]; then
            dialog --title "Mirrors" --infobox "Finding fast mirrors for your location, hang on..." 0 0
            refresh_mirrors
            dialog --title "Mirrors" --msgbox "Mirrors updated!" 0 0; clear
        fi
    fi
   
    # --- 5) Choose the desktop environment ------------------------------------
    # 1=KDE Plasma  2=XFCE4 (the actual package lists live in the install phase)
    if [ "$MENU" == "5" ]; then
        DE=$(dialog --title "DE Selection" --menu "Choose your preferred DE: " 10 40 2 \
            1 "KDE Plasma" \
            2 "XFCE4" 3>&1 1>&2 2>&3 3>&-); clear
    fi

    # --- 6) Optional Wi-Fi pre-configuration ----------------------------------
    # Stores SSID/password so setup_wifi_connection can write a NetworkManager
    # keyfile into the target. Ethernet users can skip this entirely.
    if [ "$MENU" == "6" ]; then
        dialog --title "Wi-Fi Setup" --yesno "Do you want to pre-configure a Wi-Fi network?\n\nOn ethernet? Choose No - NetworkManager handles wired connections automatically, no setup needed." 0 0
        if [ $? -eq 0 ]; then
            # SSID must not be empty.
            while true; do
                WIFI_SSID=$(dialog --title "Wi-Fi Setup" --inputbox "Enter the Wi-Fi network name (SSID): " 0 0 3>&1 1>&2 2>&3 3>&-); clear
                [ -n "$WIFI_SSID" ] && break
                dialog --title "Error" --msgbox "SSID cannot be empty." 0 0; clear
            done

            # Open network => no password section in the keyfile.
            dialog --title "Wi-Fi Setup" --yesno "Is this an open network (no password)?" 0 0
            if [ $? -eq 0 ]; then
                WIFI_PASS=""
            else
                # WPA-PSK: ask twice, must match and be non-empty.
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
            # Answer was "no": forget any previously configured network.
            WIFI_SSID=""
            WIFI_PASS=""
            clear
        fi
    fi

    # --- 7) Boot mode: auto / force UEFI / force BIOS --------------------------
    # Auto-detect is resolved later by checking whether /sys/firmware/efi/efivars
    # exists; forcing is useful on quirky firmware.
    if [ "$MENU" == "7" ]; then
        CHOICE=$(dialog --title "Boot Mode" --menu "Choose your bios down below:" 11 55 3 \
            1 "Auto-detect (recommended)" \
            2 "Force UEFI" \
            3 "Force BIOS / Legacy" 3>&1 1>&2 2>&3 3>&-); clear

        case "$CHOICE" in
            1) BOOTMODE_CHOICE="" ;;
            2) BOOTMODE_CHOICE="uefi" ;;
            3) BOOTMODE_CHOICE="bios" ;;
        esac

        # Show what was selected (dialog cancelled => CHOICE is empty).
        if [ -n "$CHOICE" ]; then
            LABEL="Auto-detect"
            [ "$BOOTMODE_CHOICE" == "uefi" ] && LABEL="Force UEFI"
            [ "$BOOTMODE_CHOICE" == "bios" ] && LABEL="Force BIOS/Legacy"
            dialog --title "Boot Mode Set" --msgbox "Boot mode set to: $LABEL" 0 0; clear
        fi
    fi

    # --- 8) GPU driver selection ----------------------------------------------
    # Any explicit choice here is turned into packages immediately and shown
    # back to the user; auto-detect runs detect_gpus.
    if [ "$MENU" == "8" ]; then
        CHOICE=$(dialog --title "GPU Drivers" --menu "Choose your GPU driver setup:" 15 70 6 \
            1 "Auto-detect (recommended)" \
            2 "AMD (Mesa + Vulkan)" \
            3 "Intel (Mesa + Vulkan + VA-API)" \
            4 "NVIDIA GTX 16xx / RTX or newer (nvidia-open)" \
            5 "NVIDIA older cards (open-source Nouveau)" \
            6 "Skip / VM (Mesa only)" 3>&1 1>&2 2>&3 3>&-); clear

        case "$CHOICE" in
            1) GPU_CHOICE="" ;;
            2) GPU_CHOICE="amd" ;;
            3) GPU_CHOICE="intel" ;;
            4) GPU_CHOICE="nvidia" ;;
            5) GPU_CHOICE="nouveau" ;;
            6) GPU_CHOICE="none" ;;
        esac

        if [ -n "$CHOICE" ]; then
            resolve_gpu_packages
            dialog --title "GPU Drivers Set" --msgbox "$GPU_LABEL\n\nPackages: $GPU_PKGS" 0 0; clear
        fi
    fi

    # --- 9) Bootloader selection ----------------------------------------------
    # GRUB works on both firmware types; Limine and rEFInd are UEFI-only and
    # are validated against the detected boot mode at install time.
    if [ "$MENU" == "9" ]; then
        CHOICE=$(dialog --title "Bootloader" --menu "Choose your bootloader:" 12 70 3 \
            1 "GRUB (BIOS + UEFI, dual-boot via os-prober)" \
            2 "Limine (UEFI only)" \
            3 "rEFInd (UEFI only)" 3>&1 1>&2 2>&3 3>&-); clear

        case "$CHOICE" in
            1) BOOTLOADER="grub" ;;
            2) BOOTLOADER="limine" ;;
            3) BOOTLOADER="refind" ;;
        esac

        if [ -n "$CHOICE" ]; then
            # Extra hint shown depending on the selected bootloader.
            BL_NOTE=""
            [ "$BOOTLOADER" == "limine" ] && BL_NOTE="\n\nLimine needs your EFI partition mounted at /mnt/boot."
            [ "$BOOTLOADER" == "refind" ] && BL_NOTE="\n\nrEFInd needs a UEFI system."
            dialog --title "Bootloader Set" --msgbox "Bootloader set to: $BOOTLOADER$BL_NOTE" 0 0; clear
        fi
    fi

    # --- 10) Kernel selection --------------------------------------------------
    # The menu item's tag itself ("vsx" / "arch") becomes KERNEL_CHOICE, and
    # resolve_kernel_packages sets the matching package and image names.
    if [ "$MENU" == "10" ]; then
        CHOICE=$(dialog --title "Kernel Selection" --menu "Choose the kernel for your Visnux installation:" 12 78 2 \
            vsx "VSX kernel (vsx-kernel + vsx-kernel-headers) [DEFAULT]" \
            arch "Arch Linux kernel (linux + linux-headers)" 3>&1 1>&2 2>&3 3>&-); clear
        if [ -n "$CHOICE" ]; then
            KERNEL_CHOICE="$CHOICE"
            resolve_kernel_packages
            dialog --title "Kernel Set" --msgbox "Selected: $KERNEL_CHOICE\nPackages: $KERNEL_PKGS" 0 0; clear
        fi
    fi

    # --- 11) Install -----------------------------------------------------------
    # Everything below runs only after the user picks "Install" in the menu.
    if [ "$MENU" == "11" ]; then

        # Basic required answers: refuse to install until all are set.
        MISSING=""
        [ -z "$USER_" ] && MISSING="${MISSING}\n - User Account"
        [ -z "$HOST" ] && MISSING="${MISSING}\n - Hostname"
        [ -z "$ROOT" ] && MISSING="${MISSING}\n - Root Password"
        [ -z "$INIT" ] && MISSING="${MISSING}\n - Init Selection"
        [ -z "$DE" ] && MISSING="${MISSING}\n - DE Selection"

        if [ -n "$MISSING" ]; then
            dialog --title "Missing Fields" --msgbox "Please configure the following options first:\n$MISSING" 0 0; clear
            continue
        fi

        # /mnt must have something mounted, otherwise the install would land
        # in the live environment's RAM filesystem.
        if ! check_mount; then
            dialog --title "Mount Error" --msgbox "Nothing is mounted at /mnt! Please partition and mount your target drive before installing." 0 0; clear
            continue
        fi


        # Detect whether this machine was booted in UEFI mode with writable
        # EFI variables (needed to create a firmware boot entry).
        EFIVARS_PRESENT=false
        if [ -d /sys/firmware/efi/efivars ] && [ -n "$(ls -A /sys/firmware/efi/efivars 2>/dev/null)" ]; then
            EFIVARS_PRESENT=true
        fi

        # Resolve the final boot mode: honour the user's force choice, or pick
        # UEFI when EFI variables exist, BIOS otherwise.
        case "$BOOTMODE_CHOICE" in
            uefi) BOOT_MODE="uefi" ;;
            bios) BOOT_MODE="bios" ;;
            *)
                if [ "$EFIVARS_PRESENT" == "true" ]; then
                    BOOT_MODE="uefi"
                else
                    BOOT_MODE="bios"
                fi
                ;;
        esac

        # Find the ESP: the conventional /mnt/boot/efi first, then /mnt/boot
        # (some people mount the ESP directly at /boot, which Limine requires).
        EFI_DIR=""
        if mountpoint -q /mnt/boot/efi 2>/dev/null; then
            EFI_DIR="/boot/efi"
        elif mountpoint -q /mnt/boot 2>/dev/null; then
            EFI_DIR="/boot"
        fi

        # UEFI without any ESP mounted is a hard stop - nothing to boot from.
        if [ "$BOOT_MODE" == "uefi" ] && [ -z "$EFI_DIR" ]; then
            dialog --title "EFI Partition Not Found" --msgbox "You're installing for UEFI, but no EFI System Partition is mounted at /mnt/boot or /mnt/boot/efi.\n\nMount your FAT32 ESP at one of those paths (e.g. mount /dev/sda1 /mnt/boot/efi) and try again." 0 0; clear
            continue
        fi

        # The ESP must be FAT32/vfat. Warn (but let the user override) because
        # grub-install will almost certainly fail otherwise.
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

        # A dedicated firmware entry can only be written when efivars are
        # available; otherwise only the removable fallback path can be used.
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

        # Limine/rEFInd are UEFI-only and need a root UUID for their entries.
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

        # Limine puts kernel + initramfs on the ESP, so the ESP has to be the
        # same filesystem as /boot (mounted at /mnt/boot, not /mnt/boot/efi).
        if [ "$BOOTLOADER" == "limine" ] && [ "$EFI_DIR" != "/boot" ]; then
            dialog --title "Bootloader Error" --msgbox "$BOOTLOADER keeps the kernel and initramfs on the EFI partition, so it must be mounted at /mnt/boot (not /mnt/boot/efi).\n\nRemount it there, or choose GRUB or rEFInd." 0 0; clear
            continue
        fi

        # Warn if the ESP is too small to hold kernel + initramfs images.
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

        # Last chance to back out before anything is written to disk.
        dialog --title "Warning!" --yesno "If you click confirm, Visnux Linux will install on your disk/partition at /mnt. THIS ACTION CANNOT BE REVERSED!\n\nSO do it at your own risk!!" 0 0
        
        STATUS=$?
        clear
      
        if [ $STATUS -ne 0 ]; then
            # "No" on the warning: leave the installer entirely.
            break
        else
            # -----------------------------------------------------------------
            # Gather the remaining facts about the target system before the
            # long install begins.
            # -----------------------------------------------------------------
            # Best-effort timezone from ipinfo.io; fall back to UTC if the
            # lookup fails or the zoneinfo file does not exist.
            TIMEZONE=$(curl -s --max-time 5 https://ipinfo.io/timezone)
            if [ -z "$TIMEZONE" ] || [ ! -e "/usr/share/zoneinfo/$TIMEZONE" ]; then
                TIMEZONE="UTC"
            fi

            # Identify the device mounted at /mnt and, for BIOS installs, the
            # whole disk that contains it (GRUB needs the disk, not the
            # partition). If this cannot be determined the BIOS install is
            # aborted later rather than guessing /dev/sda.
            ROOT_PART=$(findmnt -no SOURCE /mnt 2>/dev/null)
            GRUB_DISK=""
            if [ -n "$ROOT_PART" ]; then
                PKNAME=$(lsblk -no pkname "$ROOT_PART" 2>/dev/null)
                [ -n "$PKNAME" ] && GRUB_DISK="/dev/$PKNAME"
            fi
            if [ "$BOOT_MODE" == "bios" ] && [ -z "$GRUB_DISK" ]; then
                echo "WARNING: could not auto-detect the target disk from /mnt (findmnt/lsblk gave nothing usable)." >> "$LOGFILE"
            fi

            # Root partition UUID (used in kernel command lines), with blkid as
            # a fallback for filesystems findmnt cannot report.
            ROOT_UUID=$(findmnt -no UUID /mnt 2>/dev/null)
            [ -z "$ROOT_UUID" ] && ROOT_UUID=$(blkid -s UUID -o value "$ROOT_PART" 2>/dev/null)
            # ESP device, its parent disk and partition number are needed by
            # efibootmgr to register a firmware boot entry.
            ESP_DEV=""
            ESP_DISK=""
            ESP_PARTNUM=""
            if [ -n "$EFI_DIR" ]; then
                ESP_DEV=$(findmnt -no SOURCE "/mnt${EFI_DIR}" 2>/dev/null)
                ESP_PKNAME=$(lsblk -no pkname "$ESP_DEV" 2>/dev/null)
                [ -n "$ESP_PKNAME" ] && ESP_DISK="/dev/$ESP_PKNAME"
                ESP_PARTNUM=$(cat "/sys/class/block/$(basename "$ESP_DEV")/partition" 2>/dev/null)
            fi

            # Freeze all selections into concrete package lists before installing.
            resolve_bootloader_packages
            resolve_gpu_packages

            # INIT_OK is the "everything still fine" flag. Any step that sets
            # it to false stops the chain (each block is guarded by it) and
            # finally shows the error log instead of a success dialog.
            INIT_OK=true
            echo "=== Installing Visnux - be a tree <3 ==="
            fix_keyrings_and_time
            append_elov_repo /etc/pacman.conf || INIT_OK=false
            # ELOV's package database must be refreshed after adding its stanza
            # and BEFORE pacstrap tries to resolve visnux packages.
            if [ "$INIT_OK" == "true" ]; then
                pacman -Sy --noconfirm 2>&1 | tee -a "$LOGFILE" || INIT_OK=false
            fi
            resolve_kernel_packages

#systemd
            # -----------------------------------------------------------------
            # INIT == 1: systemd, using the stock Arch repositories.
            # This is the simplest path: pacstrap an Arch base and configure
            # it with arch-chroot + systemctl.
            # -----------------------------------------------------------------
            if [ "$INIT" == "1" ]; then
                # More parallel downloads = faster pacman on a good connection.
                sed -i 's/^#*ParallelDownloads = .*/ParallelDownloads = 12/' /etc/pacman.conf
                
                # Make sure the live session has a current Arch keyring before
                # pacstrap starts verifying package signatures.
                bootstrap_keyring archlinux-keyring /etc/pacman.conf archlinux

                # -C  : use this pacman.conf (it now contains the ELOV repo)
                # -K  : start with an empty target keyring (pacstrap inits it)
                # base/base-devel + kernel + firmware + bootloader + sudo.
                if [ "$INIT_OK" == "true" ]; then
                    pacstrap -C /etc/pacman.conf -K /mnt base base-devel $KERNEL_PKGS linux-firmware sof-firmware $BL_PKGS sudo --overwrite="*" 2>&1 | tee -a "$LOGFILE" || INIT_OK=false
                fi
                
                if [ "$INIT_OK" == "true" ]; then
                    # fstab: -U writes UUIDs (stable across device renames).
                    genfstab -U /mnt > /mnt/etc/fstab
                    # Working DNS + optional Wi-Fi profile inside the target.
                    setup_chroot_dns
                    setup_wifi_connection

                    # Same pacman cosmetics in the installed system, plus the
                    # ELOV repo so the user can install vsx packages later.
                    sed -i 's/^#*ParallelDownloads = .*/ParallelDownloads = 12/' /mnt/etc/pacman.conf
                    sed -i '/^ParallelDownloads = 12/a Color\nILoveCandy' /mnt/etc/pacman.conf
                    append_elov_repo /mnt/etc/pacman.conf || INIT_OK=false

                    # The big configuration heredoc. It is unquoted, so the
                    # variables the installer collected (hostname, timezone,
                    # passwords, DE, ...) are expanded into the script now,
                    # while \$var stays a variable evaluated inside the chroot.
                    if [ "$INIT_OK" == "true" ]; then
                    arch-chroot /mnt /bin/bash 2>&1 <<EOF | tee -a "$LOGFILE"
# Refresh the target keyring once more, now that we are inside the chroot.
pacman -Sy --noconfirm archlinux-keyring || true


echo -e "nameserver 1.1.1.1\nnameserver 8.8.8.8" > /etc/resolv.conf

# Locale: enable en_US.UTF-8, generate it, and make it the default.
sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf
# Console keyboard layout and hostname.
echo "KEYMAP=us" > /etc/vconsole.conf
echo "$HOST" > /etc/hostname

# Timezone symlink + write the hardware clock from the system clock.
ln -sf /usr/share/zoneinfo/$TIMEZONE /etc/localtime
hwclock --systohc

# Minimal /etc/hosts; the last line maps the hostname to localhost.
cat <<HOSTSEOF > /etc/hosts
127.0.0.1   localhost
::1         localhost
127.0.1.1   $HOST.localdomain $HOST
HOSTSEOF

# Rebuild the initramfs if the kernel package provided a preset; otherwise the
# kernel finalization step later builds it by hand.
if compgen -G "/etc/mkinitcpio.d/*.preset" >/dev/null; then mkinitcpio -P; else echo "No mkinitcpio preset supplied by kernel package; deferring initramfs generation."; fi

# Branding: make the installed system identify itself as Visnux.
cat <<OSSEOF > /etc/os-release
NAME="Visnux"
PRETTY_NAME="Visnux Linux"
ID=visnux
BUILD_ID=rolling
ANSI_COLOR="38;2;85;255;85"
HOME_URL="https://github.com/realv1sta/visnux"
DOCUMENTATION_URL="https://github.com/realv1sta/visnux/wiki"
LOGO=visnux
OSSEOF

# Create the skeleton directories used by the branding/assets below.
mkdir -p /etc/skel/.config
mkdir -p /usr/share/icons/hicolor/scalable/apps
mkdir -p /usr/share/pixmaps

# git is needed to fetch the dotfiles and artwork from GitHub.
pacman -S --noconfirm --overwrite="*" git || true

# Seed the fastfetch config into /etc/skel so every new user gets it.
if git clone https://github.com/beamyyl/fastfetch /tmp/fastfetch-skel; then
    cp -r /tmp/fastfetch-skel/* /etc/skel/.config/ 2>/dev/null || true
    rm -rf /tmp/fastfetch-skel
else
    echo "WARNING: could not clone beamyyl/fastfetch, /etc/skel/.config/fastfetch not seeded" >&2
fi
mkdir -p /etc/skel/.config/fastfetch

# Same for the kitty terminal config.
if git clone https://github.com/beamyyl/kitty /tmp/kitty-skel; then
    cp -r /tmp/kitty-skel/* /etc/skel/.config/ 2>/dev/null || true
    rm -rf /tmp/kitty-skel
else
    echo "WARNING: could not clone beamyyl/kitty, /etc/skel/.config/kitty not seeded" >&2
fi

# Visnux artwork + the fastfetch ASCII logo generator.
if git clone https://github.com/realv1sta/visnux.git /tmp/visnux-assets; then
    [ -f /tmp/visnux-assets/visnux.svg ] && cp /tmp/visnux-assets/visnux.svg /usr/share/icons/hicolor/scalable/apps/visnux.svg
    [ -f /tmp/visnux-assets/visnux.png ] && cp /tmp/visnux-assets/visnux.png /usr/share/pixmaps/visnux.png
    if [ -f /tmp/visnux-assets/colorlogo.sh ]; then
        chmod +x /tmp/visnux-assets/colorlogo.sh
        (cd /tmp/visnux-assets && ./colorlogo.sh > /etc/skel/.config/fastfetch/logo.txt) || echo "WARNING: colorlogo.sh failed, keeping empty logo.txt" >&2
    else
        echo "WARNING: colorlogo.sh not found in visnux repo, keeping logo.txt empty" >&2
    fi
    rm -rf /tmp/visnux-assets
else
    echo "WARNING: could not clone visnux repo, icons/logo not installed" >&2
fi

# Set passwords (chpasswd takes user:password on stdin) and create the user.
# Adding the user to the wheel group + enabling the sudoers rule below gives
# them sudo access.
echo "root:$ROOT" | chpasswd
useradd -m -G wheel "$USER_"
echo "$USER_:$PASSWORD" | chpasswd
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

# Build the package list for the chosen desktop environment.
# 1 = KDE Plasma, 2 = XFCE (on systemd everything comes from Arch repos).
DE_PKGS=""
if [ "$DE" == "1" ]; then
    DE_PKGS="plasma konsole dolphin wl-clipboard kitty fastfetch sddm networkmanager nano sudo power-profiles-daemon"
elif [ "$DE" == "2" ]; then
    DE_PKGS="xorg-server xorg-xinit xorg-xrandr xf86-input-libinput mesa xfce4-session xfce4-panel xfce4-settings xfdesktop xfwm4 thunar thunar-volman tumbler xfconf exo garcon xfce4-appfinder xfce4-terminal xfce4-power-manager xfce4-whiskermenu-plugin xclip maim xfce4-pulseaudio-plugin kitty fastfetch sddm networkmanager nano sudo power-profiles-daemon"
fi

# Install the desktop with up to 3 attempts (network hiccups happen);
# give up loudly after the third failure.
for attempt in 1 2 3; do
    pacman -Syu \$DE_PKGS --overwrite="*" --noconfirm && break
    echo "WARNING: desktop package install failed (attempt \$attempt of 3)." >&2
    if [ "\$attempt" -eq 3 ]; then
        echo "FATAL: desktop packages failed to install after 3 attempts - see the pacman errors above." >&2
        exit 1
    fi
    sleep 5
done

# Extra sanity check for XFCE: make sure the critical packages, the session
# launcher and the X11 session file really exist before declaring success.
if [ "$DE" == "2" ]; then
    echo "=== Verifying Xorg and XFCE desktop installation ===" >&2
    for desktop_pkg in xorg-server xorg-xinit xf86-input-libinput mesa xfce4-session xfce4-panel xfce4-settings xfdesktop xfwm4 thunar sddm; do
        pacman -Q "\$desktop_pkg" >/dev/null 2>&1 || { echo "FATAL: required XFCE/Xorg package missing: \$desktop_pkg" >&2; exit 1; }
    done
    command -v startxfce4 >/dev/null 2>&1 || { echo "FATAL: startxfce4 was not installed; XFCE session cannot start." >&2; exit 1; }
    [ -f /usr/share/xsessions/xfce.desktop ] || { echo "FATAL: XFCE X11 session file is missing." >&2; exit 1; }
fi

# Install GPU drivers if a list was resolved. Failure is non-fatal (the system
# still boots with basic framebuffer/software rendering).
if [ -n "$GPU_PKGS" ]; then
    pacman -S --noconfirm --needed --overwrite="*" $GPU_PKGS || echo "WARNING: GPU driver install failed ($GPU_PKGS), continuing without it." >&2
    # The NVIDIA module must be inside the initramfs to show the boot process,
    # so rebuild it when nvidia-open was installed and a preset exists.
    case " $GPU_PKGS " in
        *" nvidia-open "*) if compgen -G "/etc/mkinitcpio.d/*.preset" >/dev/null; then mkinitcpio -P; else echo "No mkinitcpio preset supplied by kernel package; deferring initramfs generation."; fi ;;
    esac
fi

# Enable the services the desktop needs on every boot.
# (--force for sddm in case a symlink already exists from the package.)
systemctl enable NetworkManager
systemctl enable sddm --force
EOF
                    [ $? -ne 0 ] && INIT_OK=false
                    fi
                fi
            fi

#openrc
            # -----------------------------------------------------------------
            # INIT == 2: OpenRC (via Artix Linux repositories).
            # Arch itself only supports systemd, so the non-systemd init
            # options install a hybrid: Artix's repos provide the init and
            # *-openrc service packages, while the rest (kernel, desktop, ...)
            # comes from the same repos as on Arch.
            # -----------------------------------------------------------------
            if [ "$INIT" == "2" ]; then
                # Throwaway pacman.conf pointing at Artix mirrors. It is used
                # for the live-side pacstrap step and later copied into the
                # target system so future updates keep working.
                ARTIX_CONF="/tmp/visnux-artix.conf"
                cat > "$ARTIX_CONF" <<EOF
[options]
Architecture = auto
ParallelDownloads = 12
Color
CheckSpace
# DatabaseOptional is an Artix/pacman fork option; removed again inside the
# target in case the installed pacman does not recognise it.
DatabaseOptional
SigLevel = Optional TrustAll

[system]
Server = https://mirrors.rit.edu/artixlinux/\$repo/os/\$arch
Server = https://ftp.crifo.org/artix/repos/\$repo/os/\$arch
Server = https://mirrors.dotsrc.org/artix-linux/repos/\$repo/os/\$arch
Server = https://artix.unixpeople.org/repos/\$repo/os/\$arch
Server = https://artixlinux.mirror.garr.it/\$repo/os/\$arch
Server = https://mirror.freedif.org/artix/\$repo/os/\$arch

[world]
Server = https://mirrors.rit.edu/artixlinux/\$repo/os/\$arch
Server = https://ftp.crifo.org/artix/repos/\$repo/os/\$arch
Server = https://mirrors.dotsrc.org/artix-linux/repos/\$repo/os/\$arch
Server = https://artix.unixpeople.org/repos/\$repo/os/\$arch
Server = https://artixlinux.mirror.garr.it/\$repo/os/\$arch
Server = https://mirror.freedif.org/artix/\$repo/os/\$arch

[galaxy]
Server = https://mirrors.rit.edu/artixlinux/\$repo/os/\$arch
Server = https://ftp.crifo.org/artix/repos/\$repo/os/\$arch
Server = https://mirrors.dotsrc.org/artix-linux/repos/\$repo/os/\$arch
Server = https://artix.unixpeople.org/repos/\$repo/os/\$arch
Server = https://artixlinux.mirror.garr.it/\$repo/os/\$arch
Server = https://mirror.freedif.org/artix/\$repo/os/\$arch
EOF

                # Add ELOV to the Artix config and refresh its database,
                # then fetch both Artix and Arch keyrings (the kernel and DE
                # still live in Arch/ELOV repos).
                append_elov_repo "$ARTIX_CONF" || INIT_OK=false
                if [ "$INIT_OK" == "true" ]; then
                    pacman --config "$ARTIX_CONF" -Sy --noconfirm 2>&1 | tee -a "$LOGFILE" || INIT_OK=false
                fi
                bootstrap_keyring artix-keyring "$ARTIX_CONF" artix
                bootstrap_keyring archlinux-keyring "$ARTIX_CONF" archlinux /etc/pacman.conf

                # Base system with OpenRC + elogind (login/session manager)
                # plus PipeWire audio and the keyring/mirrorlist packages.
                if [ "$INIT_OK" == "true" ]; then
                    pacstrap -C "$ARTIX_CONF" /mnt base base-devel openrc elogind-openrc $KERNEL_PKGS linux-firmware sof-firmware $BL_PKGS pipewire pipewire-pulse wireplumber artix-keyring archlinux-keyring artix-mirrorlist sudo git --overwrite="*" 2>&1 | tee -a "$LOGFILE" || INIT_OK=false
                fi

                if [ "$INIT_OK" == "true" ]; then
                    # Install the Artix config into the target, cleaning up
                    # the Artix-only option and adding the pacman candy.
                    cp "$ARTIX_CONF" /mnt/etc/pacman.conf
                    sed -i '/^DatabaseOptional/d' /mnt/etc/pacman.conf
                    grep -q '^ILoveCandy' /mnt/etc/pacman.conf || sed -i '/^Color/a ILoveCandy' /mnt/etc/pacman.conf

                    genfstab -U /mnt > /mnt/etc/fstab
                    setup_chroot_dns
                    setup_wifi_connection

                    arch-chroot /mnt /bin/bash 2>&1 <<EOF | tee -a "$LOGFILE"
echo -e "nameserver 1.1.1.1\nnameserver 8.8.8.8" > /etc/resolv.conf

# Inside the target: initialise both keyrings, then pull Artix's mirror list
# and archlinux-support (which lets pacman use Arch repos alongside Artix).
pacman-key --init
pacman-key --populate artix archlinux
pacman -Sy --noconfirm artix-mirrorlist artix-keyring archlinux-keyring artix-archlinux-support || true

sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf
echo "KEYMAP=us" > /etc/vconsole.conf
echo "$HOST" > /etc/hostname

ln -sf /usr/share/zoneinfo/$TIMEZONE /etc/localtime
hwclock --systohc

cat <<HOSTSEOF > /etc/hosts
127.0.0.1   localhost
::1         localhost
127.0.1.1   $HOST.localdomain $HOST
HOSTSEOF

cat <<OSSEOF > /etc/os-release
NAME="Visnux"
PRETTY_NAME="Visnux Linux"
ID=visnux
BUILD_ID=rolling
ANSI_COLOR="38;2;85;255;85"
HOME_URL="https://github.com/realv1sta/visnux"
DOCUMENTATION_URL="https://github.com/realv1sta/visnux/wiki"
LOGO=visnux
OSSEOF

# Create the skeleton directories used by the branding/assets below.
mkdir -p /etc/skel/.config
mkdir -p /usr/share/icons/hicolor/scalable/apps
mkdir -p /usr/share/pixmaps

# git is needed to fetch the dotfiles and artwork from GitHub.
pacman -S --noconfirm --overwrite="*" git || true

# Seed the fastfetch config into /etc/skel so every new user gets it.
if git clone https://github.com/beamyyl/fastfetch /tmp/fastfetch-skel; then
    cp -r /tmp/fastfetch-skel/* /etc/skel/.config/ 2>/dev/null || true
    rm -rf /tmp/fastfetch-skel
else
    echo "WARNING: could not clone beamyyl/fastfetch, /etc/skel/.config/fastfetch not seeded" >&2
fi
mkdir -p /etc/skel/.config/fastfetch

# Same for the kitty terminal config.
if git clone https://github.com/beamyyl/kitty /tmp/kitty-skel; then
    cp -r /tmp/kitty-skel/* /etc/skel/.config/ 2>/dev/null || true
    rm -rf /tmp/kitty-skel
else
    echo "WARNING: could not clone beamyyl/kitty, /etc/skel/.config/kitty not seeded" >&2
fi

# Visnux artwork + the fastfetch ASCII logo generator.
if git clone https://github.com/realv1sta/visnux.git /tmp/visnux-assets; then
    [ -f /tmp/visnux-assets/visnux.svg ] && cp /tmp/visnux-assets/visnux.svg /usr/share/icons/hicolor/scalable/apps/visnux.svg
    [ -f /tmp/visnux-assets/visnux.png ] && cp /tmp/visnux-assets/visnux.png /usr/share/pixmaps/visnux.png
    if [ -f /tmp/visnux-assets/colorlogo.sh ]; then
        chmod +x /tmp/visnux-assets/colorlogo.sh
        (cd /tmp/visnux-assets && ./colorlogo.sh > /etc/skel/.config/fastfetch/logo.txt) || echo "WARNING: colorlogo.sh failed, keeping empty logo.txt" >&2
    else
        echo "WARNING: colorlogo.sh not found in visnux repo, keeping logo.txt empty" >&2
    fi
    rm -rf /tmp/visnux-assets
else
    echo "WARNING: could not clone visnux repo, icons/logo not installed" >&2
fi

# Set passwords, create the user with extra audio/video groups (needed on
# non-systemd setups where those devices are not managed by logind), and
# allow wheel members to sudo.
echo "root:$ROOT" | chpasswd
useradd -m -G wheel,audio,video "$USER_"
echo "$USER_:$PASSWORD" | chpasswd
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

if compgen -G "/etc/mkinitcpio.d/*.preset" >/dev/null; then mkinitcpio -P; else echo "No mkinitcpio preset supplied by kernel package; deferring initramfs generation."; fi

# -----------------------------------------------------------------------------
# Audio startup helper.
# On non-systemd setups PipeWire is not socket-activated by the init system,
# so a small script starts pipewire/wireplumber/pipewire-pulse once the desktop
# session starts, and is launched by an XDG autostart .desktop file.
# -----------------------------------------------------------------------------
mkdir -p /usr/local/bin /etc/xdg/autostart

cat <<'AUDIOEOF' > /usr/local/bin/visnux-audio-start
#!/bin/sh
# Only run inside a real graphical user session.
[ -n "\$XDG_RUNTIME_DIR" ] || exit 0
LOG="\$HOME/.visnux-audio.log"
UIDN="\$(id -u)"
# True once ALSA has registered at least one sound card.
has_card() { grep -q '[0-9]' /proc/asound/cards 2>/dev/null; }
# Wait up to 30 seconds for the sound card to appear (slow USB/PCI probes).
i=0
while [ "\$i" -lt 30 ] && ! has_card; do sleep 1; i=\$((i+1)); done
echo "--- visnux-audio-start \$(date) cards-ready=\$(has_card && echo yes || echo no) ---" >> "\$LOG"
# Start each daemon only if it is not already running for this user.
pgrep -u "\$UIDN" -x pipewire >/dev/null 2>&1 || pipewire >> "\$LOG" 2>&1 &
sleep 1
pgrep -u "\$UIDN" -x wireplumber >/dev/null 2>&1 || wireplumber >> "\$LOG" 2>&1 &
sleep 1
pgrep -u "\$UIDN" -x pipewire-pulse >/dev/null 2>&1 || pipewire-pulse >> "\$LOG" 2>&1 &
sleep 4
# If a card exists but WirePlumber only exposes the dummy auto_null sink,
# restart WirePlumber once so it re-probes the hardware.
if has_card && ! pactl list short sinks 2>/dev/null | grep -qv auto_null; then
    echo "no real sink found, restarting wireplumber" >> "\$LOG"
    pkill -u "\$UIDN" -x wireplumber
    sleep 1
    wireplumber >> "\$LOG" 2>&1 &
fi
AUDIOEOF
chmod +x /usr/local/bin/visnux-audio-start

# Register the script as a hidden autostart entry for every desktop session.
cat <<'AUDIODESKEOF' > /etc/xdg/autostart/visnux-audio.desktop
[Desktop Entry]
Type=Application
Name=Visnux Audio
Comment=Starts PipeWire, WirePlumber and PipeWire-Pulse
Exec=/usr/local/bin/visnux-audio-start
Terminal=false
NoDisplay=true
AUDIODESKEOF

# Desktop packages. DE_PKGS = the desktop itself (from Arch repos);
# DESKTOP_PKGS = helper apps + the *-openrc variants of services, since on
# OpenRC every daemon (sddm, NetworkManager, dbus, ...) needs its own init
# script package.
DE_PKGS=""
DESKTOP_PKGS=""

if [ "$DE" == "1" ]; then
    DE_PKGS="plasma konsole dolphin"
    DESKTOP_PKGS="kitty fastfetch wl-clipboard sddm sddm-openrc power-profiles-daemon power-profiles-daemon-openrc pipewire pipewire-openrc pipewire-pulse pipewire-pulse-openrc wireplumber wireplumber-openrc pipewire-alsa alsa-utils alsa-utils-openrc"
elif [ "$DE" == "2" ]; then
    DE_PKGS="xorg-server xorg-xinit xorg-xrandr xf86-input-libinput mesa xfce4-session xfce4-panel xfce4-settings xfdesktop xfwm4 thunar thunar-volman tumbler xfconf exo garcon xfce4-appfinder xfce4-terminal xfce4-power-manager xfce4-whiskermenu-plugin xfce4-pulseaudio-plugin"
    DESKTOP_PKGS="kitty fastfetch sddm xclip maim sddm-openrc power-profiles-daemon power-profiles-daemon-openrc pipewire pipewire-openrc pipewire-pulse pipewire-pulse-openrc wireplumber wireplumber-openrc pipewire-alsa alsa-utils alsa-utils-openrc pavucontrol"
fi

# Retry loop: 3 attempts with a 5 second pause between them.
for attempt in 1 2 3; do
    pacman -Syu \
        \$DE_PKGS \
        \$DESKTOP_PKGS \
        turnstile turnstile-openrc \
        networkmanager networkmanager-openrc \
        dbus dbus-openrc \
        nano sudo \
        --overwrite="*" --noconfirm && break
    echo "WARNING: desktop package install failed (attempt \$attempt of 3)." >&2
    if [ "\$attempt" -eq 3 ]; then
        echo "FATAL: desktop packages failed to install after 3 attempts - see the pacman errors above." >&2
        exit 1
    fi
    sleep 5
done

# Extra sanity check for XFCE: make sure the critical packages, the session
# launcher and the X11 session file really exist before declaring success.
if [ "$DE" == "2" ]; then
    echo "=== Verifying Xorg and XFCE desktop installation ===" >&2
    for desktop_pkg in xorg-server xorg-xinit xf86-input-libinput mesa xfce4-session xfce4-panel xfce4-settings xfdesktop xfwm4 thunar sddm; do
        pacman -Q "\$desktop_pkg" >/dev/null 2>&1 || { echo "FATAL: required XFCE/Xorg package missing: \$desktop_pkg" >&2; exit 1; }
    done
    command -v startxfce4 >/dev/null 2>&1 || { echo "FATAL: startxfce4 was not installed; XFCE session cannot start." >&2; exit 1; }
    [ -f /usr/share/xsessions/xfce.desktop ] || { echo "FATAL: XFCE X11 session file is missing." >&2; exit 1; }
fi

# Install GPU drivers if a list was resolved. Failure is non-fatal (the system
# still boots with basic framebuffer/software rendering).
if [ -n "$GPU_PKGS" ]; then
    pacman -S --noconfirm --needed --overwrite="*" $GPU_PKGS || echo "WARNING: GPU driver install failed ($GPU_PKGS), continuing without it." >&2
    # The NVIDIA module must be inside the initramfs to show the boot process,
    # so rebuild it when nvidia-open was installed and a preset exists.
    case " $GPU_PKGS " in
        *" nvidia-open "*) if compgen -G "/etc/mkinitcpio.d/*.preset" >/dev/null; then mkinitcpio -P; else echo "No mkinitcpio preset supplied by kernel package; deferring initramfs generation."; fi ;;
    esac
fi
EOF
                    [ $? -ne 0 ] && INIT_OK=false

                    # Second chroot pass: enable services now that all init
                    # scripts are installed. Runs the same helper we defined
                    # above, embedded in a quoted heredoc so nothing is expanded.
                    if [ "$INIT_OK" == "true" ]; then
                        echo "=== Enabling OpenRC services (self-detecting) ===" >> "$LOGFILE"
                        arch-chroot /mnt /bin/bash 2>&1 <<'SVCEOF' | tee -a "$LOGFILE"
enable_openrc_service() {
    local pattern="$1"
    local svc
    svc=$(find /etc/init.d -maxdepth 1 -iname "$pattern" -print -quit 2>/dev/null)
    if [ -n "$svc" ]; then
        rc-update add "$(basename "$svc")" default
        echo "Enabled OpenRC service: $(basename "$svc")"
    else
        echo "WARNING: no OpenRC service matching '$pattern' found under /etc/init.d - skipped" >&2
    fi
}

# Core services for a graphical boot. Patterns are case-insensitive;
# "alsa*" adds the ALSA state/restore service(s) if present.
for svc in dbus elogind NetworkManager turnstile sddm power-profiles-daemon "alsa*"; do
    enable_openrc_service "$svc"
done
SVCEOF
                        [ $? -ne 0 ] && INIT_OK=false
                    fi
                fi
                rm -f "$ARTIX_CONF"
            fi

#runit
            # -----------------------------------------------------------------
            # INIT == 3: runit (via Artix repos). Services are directories in
            # /etc/runit/sv, enabled by symlinking them into runsvdir/default.
            # -----------------------------------------------------------------
            if [ "$INIT" == "3" ]; then
                # Artix pacman config (same layout as the OpenRC branch).
                ARTIX_CONF="/tmp/visnux-artix.conf"
                cat > "$ARTIX_CONF" <<EOF
[options]
Architecture = auto
ParallelDownloads = 12
Color
CheckSpace
DatabaseOptional
SigLevel = Optional TrustAll

[system]
Server = https://mirrors.rit.edu/artixlinux/\$repo/os/\$arch
Server = https://ftp.crifo.org/artix/repos/\$repo/os/\$arch
Server = https://mirrors.dotsrc.org/artix-linux/repos/\$repo/os/\$arch
Server = https://artix.unixpeople.org/repos/\$repo/os/\$arch
Server = https://artixlinux.mirror.garr.it/\$repo/os/\$arch
Server = https://mirror.freedif.org/artix/\$repo/os/\$arch

[world]
Server = https://mirrors.rit.edu/artixlinux/\$repo/os/\$arch
Server = https://ftp.crifo.org/artix/repos/\$repo/os/\$arch
Server = https://mirrors.dotsrc.org/artix-linux/repos/\$repo/os/\$arch
Server = https://artix.unixpeople.org/repos/\$repo/os/\$arch
Server = https://artixlinux.mirror.garr.it/\$repo/os/\$arch
Server = https://mirror.freedif.org/artix/\$repo/os/\$arch

[galaxy]
Server = https://mirrors.rit.edu/artixlinux/\$repo/os/\$arch
Server = https://ftp.crifo.org/artix/repos/\$repo/os/\$arch
Server = https://mirrors.dotsrc.org/artix-linux/repos/\$repo/os/\$arch
Server = https://artix.unixpeople.org/repos/\$repo/os/\$arch
Server = https://artixlinux.mirror.garr.it/\$repo/os/\$arch
Server = https://mirror.freedif.org/artix/\$repo/os/\$arch
EOF

                append_elov_repo "$ARTIX_CONF" || INIT_OK=false
                if [ "$INIT_OK" == "true" ]; then
                    pacman --config "$ARTIX_CONF" -Sy --noconfirm 2>&1 | tee -a "$LOGFILE" || INIT_OK=false
                fi
                bootstrap_keyring artix-keyring "$ARTIX_CONF" artix
                bootstrap_keyring archlinux-keyring "$ARTIX_CONF" archlinux /etc/pacman.conf

                # Base system with runit + runit-rc (service scripts) and
                # elogind-runit; everything else as in the OpenRC branch.
                if [ "$INIT_OK" == "true" ]; then
                    pacstrap -C "$ARTIX_CONF" /mnt base base-devel runit runit-rc elogind-runit $KERNEL_PKGS linux-firmware sof-firmware $BL_PKGS artix-keyring archlinux-keyring artix-mirrorlist sudo git --overwrite="*" 2>&1 | tee -a "$LOGFILE" || INIT_OK=false
                fi

                if [ "$INIT_OK" == "true" ]; then
                    cp "$ARTIX_CONF" /mnt/etc/pacman.conf
                    sed -i '/^DatabaseOptional/d' /mnt/etc/pacman.conf
                    grep -q '^ILoveCandy' /mnt/etc/pacman.conf || sed -i '/^Color/a ILoveCandy' /mnt/etc/pacman.conf

                    genfstab -U /mnt > /mnt/etc/fstab
                    setup_chroot_dns
                    setup_wifi_connection

                    arch-chroot /mnt /bin/bash 2>&1 <<EOF | tee -a "$LOGFILE"
# Rewrite resolv.conf from scratch (an inherited symlink would be dangling).
rm -f /etc/resolv.conf
cat <<RESOLVEOF > /etc/resolv.conf
nameserver 1.1.1.1
nameserver 8.8.8.8
RESOLVEOF

# Initialise both keyrings inside the target and add Artix's mirror list
# plus archlinux-support so Arch repos also work in the installed system.
pacman-key --init
pacman-key --populate artix archlinux
pacman -Sy --noconfirm artix-mirrorlist artix-keyring archlinux-keyring artix-archlinux-support || true

sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf
echo "KEYMAP=us" > /etc/vconsole.conf
echo "$HOST" > /etc/hostname

ln -sf /usr/share/zoneinfo/$TIMEZONE /etc/localtime
hwclock --systohc

cat <<HOSTSEOF > /etc/hosts
127.0.0.1   localhost
::1         localhost
127.0.1.1   $HOST.localdomain $HOST
HOSTSEOF

cat <<OSSEOF > /etc/os-release
NAME="Visnux"
PRETTY_NAME="Visnux Linux"
ID=visnux
BUILD_ID=rolling
ANSI_COLOR="38;2;85;255;85"
HOME_URL="https://github.com/realv1sta/visnux"
DOCUMENTATION_URL="https://github.com/realv1sta/visnux/wiki"
LOGO=visnux
OSSEOF

# Create the skeleton directories used by the branding/assets below.
mkdir -p /etc/skel/.config
mkdir -p /usr/share/icons/hicolor/scalable/apps
mkdir -p /usr/share/pixmaps

# git is needed to fetch the dotfiles and artwork from GitHub.
pacman -S --noconfirm --overwrite="*" git || true

# Seed the fastfetch config into /etc/skel so every new user gets it.
if git clone https://github.com/beamyyl/fastfetch /tmp/fastfetch-skel; then
    cp -r /tmp/fastfetch-skel/* /etc/skel/.config/ 2>/dev/null || true
    rm -rf /tmp/fastfetch-skel
else
    echo "WARNING: could not clone beamyyl/fastfetch, /etc/skel/.config/fastfetch not seeded" >&2
fi
mkdir -p /etc/skel/.config/fastfetch

# Same for the kitty terminal config.
if git clone https://github.com/beamyyl/kitty /tmp/kitty-skel; then
    cp -r /tmp/kitty-skel/* /etc/skel/.config/ 2>/dev/null || true
    rm -rf /tmp/kitty-skel
else
    echo "WARNING: could not clone beamyyl/kitty, /etc/skel/.config/kitty not seeded" >&2
fi

# Visnux artwork + the fastfetch ASCII logo generator.
if git clone https://github.com/realv1sta/visnux.git /tmp/visnux-assets; then
    [ -f /tmp/visnux-assets/visnux.svg ] && cp /tmp/visnux-assets/visnux.svg /usr/share/icons/hicolor/scalable/apps/visnux.svg
    [ -f /tmp/visnux-assets/visnux.png ] && cp /tmp/visnux-assets/visnux.png /usr/share/pixmaps/visnux.png
    if [ -f /tmp/visnux-assets/colorlogo.sh ]; then
        chmod +x /tmp/visnux-assets/colorlogo.sh
        (cd /tmp/visnux-assets && ./colorlogo.sh > /etc/skel/.config/fastfetch/logo.txt) || echo "WARNING: colorlogo.sh failed, keeping empty logo.txt" >&2
    else
        echo "WARNING: colorlogo.sh not found in visnux repo, keeping logo.txt empty" >&2
    fi
    rm -rf /tmp/visnux-assets
else
    echo "WARNING: could not clone visnux repo, icons/logo not installed" >&2
fi

# Set passwords, create the user with extra audio/video groups (needed on
# non-systemd setups where those devices are not managed by logind), and
# allow wheel members to sudo.
echo "root:$ROOT" | chpasswd
useradd -m -G wheel,audio,video "$USER_"
echo "$USER_:$PASSWORD" | chpasswd
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

if compgen -G "/etc/mkinitcpio.d/*.preset" >/dev/null; then mkinitcpio -P; else echo "No mkinitcpio preset supplied by kernel package; deferring initramfs generation."; fi

# -----------------------------------------------------------------------------
# Audio startup helper.
# On non-systemd setups PipeWire is not socket-activated by the init system,
# so a small script starts pipewire/wireplumber/pipewire-pulse once the desktop
# session starts, and is launched by an XDG autostart .desktop file.
# -----------------------------------------------------------------------------
mkdir -p /usr/local/bin /etc/xdg/autostart

cat <<'AUDIOEOF' > /usr/local/bin/visnux-audio-start
#!/bin/sh
# Only run inside a real graphical user session.
[ -n "\$XDG_RUNTIME_DIR" ] || exit 0
LOG="\$HOME/.visnux-audio.log"
UIDN="\$(id -u)"
# True once ALSA has registered at least one sound card.
has_card() { grep -q '[0-9]' /proc/asound/cards 2>/dev/null; }
# Wait up to 30 seconds for the sound card to appear (slow USB/PCI probes).
i=0
while [ "\$i" -lt 30 ] && ! has_card; do sleep 1; i=\$((i+1)); done
echo "--- visnux-audio-start \$(date) cards-ready=\$(has_card && echo yes || echo no) ---" >> "\$LOG"
# Start each daemon only if it is not already running for this user.
pgrep -u "\$UIDN" -x pipewire >/dev/null 2>&1 || pipewire >> "\$LOG" 2>&1 &
sleep 1
pgrep -u "\$UIDN" -x wireplumber >/dev/null 2>&1 || wireplumber >> "\$LOG" 2>&1 &
sleep 1
pgrep -u "\$UIDN" -x pipewire-pulse >/dev/null 2>&1 || pipewire-pulse >> "\$LOG" 2>&1 &
sleep 4
# If a card exists but WirePlumber only exposes the dummy auto_null sink,
# restart WirePlumber once so it re-probes the hardware.
if has_card && ! pactl list short sinks 2>/dev/null | grep -qv auto_null; then
    echo "no real sink found, restarting wireplumber" >> "\$LOG"
    pkill -u "\$UIDN" -x wireplumber
    sleep 1
    wireplumber >> "\$LOG" 2>&1 &
fi
AUDIOEOF
chmod +x /usr/local/bin/visnux-audio-start

# Register the script as a hidden autostart entry for every desktop session.
cat <<'AUDIODESKEOF' > /etc/xdg/autostart/visnux-audio.desktop
[Desktop Entry]
Type=Application
Name=Visnux Audio
Comment=Starts PipeWire, WirePlumber and PipeWire-Pulse
Exec=/usr/local/bin/visnux-audio-start
Terminal=false
NoDisplay=true
AUDIODESKEOF

# Desktop packages for runit: same split as OpenRC, but with the
# *-runit variants of sddm / power-profiles-daemon / alsa-utils.
DE_PKGS=""
DESKTOP_PKGS=""

if [ "$DE" == "1" ]; then
    DE_PKGS="plasma konsole dolphin"
    DESKTOP_PKGS="kitty fastfetch wl-clipboard sddm sddm-runit power-profiles-daemon power-profiles-daemon-runit pipewire pipewire-pulse wireplumber pipewire-alsa alsa-utils alsa-utils-runit"
elif [ "$DE" == "2" ]; then
    DE_PKGS="xorg-server xorg-xinit xorg-xrandr xf86-input-libinput mesa xfce4-session xfce4-panel xfce4-settings xfdesktop xfwm4 thunar thunar-volman tumbler xfconf exo garcon xfce4-appfinder xfce4-terminal xfce4-power-manager xfce4-whiskermenu-plugin xfce4-pulseaudio-plugin"
    DESKTOP_PKGS="kitty fastfetch sddm xclip maim sddm-runit power-profiles-daemon power-profiles-daemon-runit pipewire pipewire-pulse wireplumber pipewire-alsa alsa-utils alsa-utils-runit pavucontrol"
fi

# Retry loop (3 attempts, 5s apart).
for attempt in 1 2 3; do
    pacman -Syu \
        \$DE_PKGS \
        \$DESKTOP_PKGS \
        networkmanager networkmanager-runit \
        dbus dbus-runit \
        nano sudo \
        --overwrite="*" --noconfirm && break
    echo "WARNING: desktop package install failed (attempt \$attempt of 3)." >&2
    if [ "\$attempt" -eq 3 ]; then
        echo "FATAL: desktop packages failed to install after 3 attempts - see the pacman errors above." >&2
        exit 1
    fi
    sleep 5
done

# Extra sanity check for XFCE: make sure the critical packages, the session
# launcher and the X11 session file really exist before declaring success.
if [ "$DE" == "2" ]; then
    echo "=== Verifying Xorg and XFCE desktop installation ===" >&2
    for desktop_pkg in xorg-server xorg-xinit xf86-input-libinput mesa xfce4-session xfce4-panel xfce4-settings xfdesktop xfwm4 thunar sddm; do
        pacman -Q "\$desktop_pkg" >/dev/null 2>&1 || { echo "FATAL: required XFCE/Xorg package missing: \$desktop_pkg" >&2; exit 1; }
    done
    command -v startxfce4 >/dev/null 2>&1 || { echo "FATAL: startxfce4 was not installed; XFCE session cannot start." >&2; exit 1; }
    [ -f /usr/share/xsessions/xfce.desktop ] || { echo "FATAL: XFCE X11 session file is missing." >&2; exit 1; }
fi

# Install GPU drivers if a list was resolved. Failure is non-fatal (the system
# still boots with basic framebuffer/software rendering).
if [ -n "$GPU_PKGS" ]; then
    pacman -S --noconfirm --needed --overwrite="*" $GPU_PKGS || echo "WARNING: GPU driver install failed ($GPU_PKGS), continuing without it." >&2
    # The NVIDIA module must be inside the initramfs to show the boot process,
    # so rebuild it when nvidia-open was installed and a preset exists.
    case " $GPU_PKGS " in
        *" nvidia-open "*) if compgen -G "/etc/mkinitcpio.d/*.preset" >/dev/null; then mkinitcpio -P; else echo "No mkinitcpio preset supplied by kernel package; deferring initramfs generation."; fi ;;
    esac
fi
EOF
                    [ $? -ne 0 ] && INIT_OK=false

                    # Enable runit services by symlinking their service dirs
                    # into the boot-time runsvdir. The ls output helps debug
                    # naming differences between Artix releases.
                    if [ "$INIT_OK" == "true" ]; then
                        echo "=== Enabling runit services (self-detecting) ===" >> "$LOGFILE"
                        arch-chroot /mnt /bin/bash 2>&1 <<'SVCEOF' | tee -a "$LOGFILE"
mkdir -p /etc/runit/runsvdir/default

enable_runit_service() {
    local pattern="$1"
    local svdir
    svdir=$(find /etc/runit/sv -maxdepth 1 -iname "$pattern" -print -quit 2>/dev/null)
    if [ -n "$svdir" ]; then
        ln -sf "$svdir" /etc/runit/runsvdir/default/
        echo "Enabled runit service: $svdir"
    else
        echo "WARNING: no runit service directory matching '$pattern' found under /etc/runit/sv - skipped" >&2
    fi
}

echo "--- contents of /etc/runit/sv for reference ---"
ls /etc/runit/sv 2>&1

for svc in dbus elogind NetworkManager sddm power-profiles-daemon "alsa*"; do
    enable_runit_service "$svc"
done
SVCEOF
                        [ $? -ne 0 ] && INIT_OK=false
                    fi
                fi
                rm -f "$ARTIX_CONF"
            fi

#dinit
            # -----------------------------------------------------------------
            # INIT == 4: dinit (via Artix repos). Services live in /etc/dinit.d
            # and are enabled by relative symlinks in /etc/dinit.d/boot.d.
            # -----------------------------------------------------------------
            if [ "$INIT" == "4" ]; then
                # Artix pacman config (same layout as the OpenRC branch).
                ARTIX_CONF="/tmp/visnux-artix.conf"
                cat > "$ARTIX_CONF" <<EOF
[options]
Architecture = auto
ParallelDownloads = 12
Color
CheckSpace
DatabaseOptional
SigLevel = Optional TrustAll

[system]
Server = https://mirrors.rit.edu/artixlinux/\$repo/os/\$arch
Server = https://ftp.crifo.org/artix/repos/\$repo/os/\$arch
Server = https://mirrors.dotsrc.org/artix-linux/repos/\$repo/os/\$arch
Server = https://artix.unixpeople.org/repos/\$repo/os/\$arch
Server = https://artixlinux.mirror.garr.it/\$repo/os/\$arch
Server = https://mirror.freedif.org/artix/\$repo/os/\$arch

[world]
Server = https://mirrors.rit.edu/artixlinux/\$repo/os/\$arch
Server = https://ftp.crifo.org/artix/repos/\$repo/os/\$arch
Server = https://mirrors.dotsrc.org/artix-linux/repos/\$repo/os/\$arch
Server = https://artix.unixpeople.org/repos/\$repo/os/\$arch
Server = https://artixlinux.mirror.garr.it/\$repo/os/\$arch
Server = https://mirror.freedif.org/artix/\$repo/os/\$arch

[galaxy]
Server = https://mirrors.rit.edu/artixlinux/\$repo/os/\$arch
Server = https://ftp.crifo.org/artix/repos/\$repo/os/\$arch
Server = https://mirrors.dotsrc.org/artix-linux/repos/\$repo/os/\$arch
Server = https://artix.unixpeople.org/repos/\$repo/os/\$arch
Server = https://artixlinux.mirror.garr.it/\$repo/os/\$arch
Server = https://mirror.freedif.org/artix/\$repo/os/\$arch
EOF

                append_elov_repo "$ARTIX_CONF" || INIT_OK=false
                if [ "$INIT_OK" == "true" ]; then
                    pacman --config "$ARTIX_CONF" -Sy --noconfirm 2>&1 | tee -a "$LOGFILE" || INIT_OK=false
                fi
                bootstrap_keyring artix-keyring "$ARTIX_CONF" artix
                bootstrap_keyring archlinux-keyring "$ARTIX_CONF" archlinux /etc/pacman.conf

                # Base system with dinit + elogind-dinit; everything else as
                # in the OpenRC branch.
                if [ "$INIT_OK" == "true" ]; then
                    pacstrap -C "$ARTIX_CONF" /mnt base base-devel dinit elogind-dinit $KERNEL_PKGS linux-firmware sof-firmware $BL_PKGS artix-keyring archlinux-keyring artix-mirrorlist sudo git --overwrite="*" 2>&1 | tee -a "$LOGFILE" || INIT_OK=false
                fi

                if [ "$INIT_OK" == "true" ]; then
                    cp "$ARTIX_CONF" /mnt/etc/pacman.conf
                    sed -i '/^DatabaseOptional/d' /mnt/etc/pacman.conf
                    grep -q '^ILoveCandy' /mnt/etc/pacman.conf || sed -i '/^Color/a ILoveCandy' /mnt/etc/pacman.conf

                    genfstab -U /mnt > /mnt/etc/fstab
                    setup_chroot_dns
                    setup_wifi_connection

                    arch-chroot /mnt /bin/bash 2>&1 <<EOF | tee -a "$LOGFILE"
# Rewrite resolv.conf from scratch (an inherited symlink would be dangling).
rm -f /etc/resolv.conf
cat <<RESOLVEOF > /etc/resolv.conf
nameserver 1.1.1.1
nameserver 8.8.8.8
RESOLVEOF

# Initialise both keyrings inside the target and add Artix's mirror list
# plus archlinux-support so Arch repos also work in the installed system.
pacman-key --init
pacman-key --populate artix archlinux
pacman -Sy --noconfirm artix-mirrorlist artix-keyring archlinux-keyring artix-archlinux-support || true

sed -i 's/^#en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
locale-gen
echo "LANG=en_US.UTF-8" > /etc/locale.conf
echo "KEYMAP=us" > /etc/vconsole.conf
echo "$HOST" > /etc/hostname

ln -sf /usr/share/zoneinfo/$TIMEZONE /etc/localtime
hwclock --systohc

cat <<HOSTSEOF > /etc/hosts
127.0.0.1   localhost
::1         localhost
127.0.1.1   $HOST.localdomain $HOST
HOSTSEOF

cat <<OSSEOF > /etc/os-release
NAME="Visnux"
PRETTY_NAME="Visnux Linux"
ID=visnux
BUILD_ID=rolling
ANSI_COLOR="38;2;85;255;85"
HOME_URL="https://github.com/realv1sta/visnux"
DOCUMENTATION_URL="https://github.com/realv1sta/visnux/wiki"
LOGO=visnux
OSSEOF

# Create the skeleton directories used by the branding/assets below.
mkdir -p /etc/skel/.config
mkdir -p /usr/share/icons/hicolor/scalable/apps
mkdir -p /usr/share/pixmaps

# git is needed to fetch the dotfiles and artwork from GitHub.
pacman -S --noconfirm --overwrite="*" git || true

# Seed the fastfetch config into /etc/skel so every new user gets it.
if git clone https://github.com/beamyyl/fastfetch /tmp/fastfetch-skel; then
    cp -r /tmp/fastfetch-skel/* /etc/skel/.config/ 2>/dev/null || true
    rm -rf /tmp/fastfetch-skel
else
    echo "WARNING: could not clone beamyyl/fastfetch, /etc/skel/.config/fastfetch not seeded" >&2
fi
mkdir -p /etc/skel/.config/fastfetch

# Same for the kitty terminal config.
if git clone https://github.com/beamyyl/kitty /tmp/kitty-skel; then
    cp -r /tmp/kitty-skel/* /etc/skel/.config/ 2>/dev/null || true
    rm -rf /tmp/kitty-skel
else
    echo "WARNING: could not clone beamyyl/kitty, /etc/skel/.config/kitty not seeded" >&2
fi

# Visnux artwork + the fastfetch ASCII logo generator.
if git clone https://github.com/realv1sta/visnux.git /tmp/visnux-assets; then
    [ -f /tmp/visnux-assets/visnux.svg ] && cp /tmp/visnux-assets/visnux.svg /usr/share/icons/hicolor/scalable/apps/visnux.svg
    [ -f /tmp/visnux-assets/visnux.png ] && cp /tmp/visnux-assets/visnux.png /usr/share/pixmaps/visnux.png
    if [ -f /tmp/visnux-assets/colorlogo.sh ]; then
        chmod +x /tmp/visnux-assets/colorlogo.sh
        (cd /tmp/visnux-assets && ./colorlogo.sh > /etc/skel/.config/fastfetch/logo.txt) || echo "WARNING: colorlogo.sh failed, keeping empty logo.txt" >&2
    else
        echo "WARNING: colorlogo.sh not found in visnux repo, keeping logo.txt empty" >&2
    fi
    rm -rf /tmp/visnux-assets
else
    echo "WARNING: could not clone visnux repo, icons/logo not installed" >&2
fi

# Set passwords, create the user with extra audio/video groups (needed on
# non-systemd setups where those devices are not managed by logind), and
# allow wheel members to sudo.
echo "root:$ROOT" | chpasswd
useradd -m -G wheel,audio,video "$USER_"
echo "$USER_:$PASSWORD" | chpasswd
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

if compgen -G "/etc/mkinitcpio.d/*.preset" >/dev/null; then mkinitcpio -P; else echo "No mkinitcpio preset supplied by kernel package; deferring initramfs generation."; fi

# -----------------------------------------------------------------------------
# Audio startup helper.
# On non-systemd setups PipeWire is not socket-activated by the init system,
# so a small script starts pipewire/wireplumber/pipewire-pulse once the desktop
# session starts, and is launched by an XDG autostart .desktop file.
# -----------------------------------------------------------------------------
mkdir -p /usr/local/bin /etc/xdg/autostart

cat <<'AUDIOEOF' > /usr/local/bin/visnux-audio-start
#!/bin/sh
# Only run inside a real graphical user session.
[ -n "\$XDG_RUNTIME_DIR" ] || exit 0
LOG="\$HOME/.visnux-audio.log"
UIDN="\$(id -u)"
# True once ALSA has registered at least one sound card.
has_card() { grep -q '[0-9]' /proc/asound/cards 2>/dev/null; }
# Wait up to 30 seconds for the sound card to appear (slow USB/PCI probes).
i=0
while [ "\$i" -lt 30 ] && ! has_card; do sleep 1; i=\$((i+1)); done
echo "--- visnux-audio-start \$(date) cards-ready=\$(has_card && echo yes || echo no) ---" >> "\$LOG"
# Start each daemon only if it is not already running for this user.
pgrep -u "\$UIDN" -x pipewire >/dev/null 2>&1 || pipewire >> "\$LOG" 2>&1 &
sleep 1
pgrep -u "\$UIDN" -x wireplumber >/dev/null 2>&1 || wireplumber >> "\$LOG" 2>&1 &
sleep 1
pgrep -u "\$UIDN" -x pipewire-pulse >/dev/null 2>&1 || pipewire-pulse >> "\$LOG" 2>&1 &
sleep 4
# If a card exists but WirePlumber only exposes the dummy auto_null sink,
# restart WirePlumber once so it re-probes the hardware.
if has_card && ! pactl list short sinks 2>/dev/null | grep -qv auto_null; then
    echo "no real sink found, restarting wireplumber" >> "\$LOG"
    pkill -u "\$UIDN" -x wireplumber
    sleep 1
    wireplumber >> "\$LOG" 2>&1 &
fi
AUDIOEOF
chmod +x /usr/local/bin/visnux-audio-start

# Register the script as a hidden autostart entry for every desktop session.
cat <<'AUDIODESKEOF' > /etc/xdg/autostart/visnux-audio.desktop
[Desktop Entry]
Type=Application
Name=Visnux Audio
Comment=Starts PipeWire, WirePlumber and PipeWire-Pulse
Exec=/usr/local/bin/visnux-audio-start
Terminal=false
NoDisplay=true
AUDIODESKEOF

# Desktop packages for dinit: same split as OpenRC/runit, but with the
# *-dinit variants of sddm / power-profiles-daemon / alsa-utils.
DE_PKGS=""
DESKTOP_PKGS=""

if [ "$DE" == "1" ]; then
    DE_PKGS="plasma konsole dolphin"
    DESKTOP_PKGS="kitty fastfetch wl-clipboard sddm sddm-dinit power-profiles-daemon power-profiles-daemon-dinit pipewire pipewire-pulse wireplumber pipewire-alsa alsa-utils alsa-utils-dinit"
elif [ "$DE" == "2" ]; then
    DE_PKGS="xorg-server xorg-xinit xorg-xrandr xf86-input-libinput mesa xfce4-session xfce4-panel xfce4-settings xfdesktop xfwm4 thunar thunar-volman tumbler xfconf exo garcon xfce4-appfinder xfce4-terminal xfce4-power-manager xfce4-whiskermenu-plugin xfce4-pulseaudio-plugin"
    DESKTOP_PKGS="kitty fastfetch sddm xclip maim sddm-dinit power-profiles-daemon power-profiles-daemon-dinit pipewire pipewire-pulse wireplumber pipewire-alsa alsa-utils alsa-utils-dinit pavucontrol"
fi

# Retry loop (3 attempts, 5s apart).
for attempt in 1 2 3; do
    pacman -Syu \
        \$DE_PKGS \
        \$DESKTOP_PKGS \
        networkmanager networkmanager-dinit \
        dbus dbus-dinit \
        nano sudo \
        --overwrite="*" --noconfirm && break
    echo "WARNING: desktop package install failed (attempt \$attempt of 3)." >&2
    if [ "\$attempt" -eq 3 ]; then
        echo "FATAL: desktop packages failed to install after 3 attempts - see the pacman errors above." >&2
        exit 1
    fi
    sleep 5
done

# Extra sanity check for XFCE: make sure the critical packages, the session
# launcher and the X11 session file really exist before declaring success.
if [ "$DE" == "2" ]; then
    echo "=== Verifying Xorg and XFCE desktop installation ===" >&2
    for desktop_pkg in xorg-server xorg-xinit xf86-input-libinput mesa xfce4-session xfce4-panel xfce4-settings xfdesktop xfwm4 thunar sddm; do
        pacman -Q "\$desktop_pkg" >/dev/null 2>&1 || { echo "FATAL: required XFCE/Xorg package missing: \$desktop_pkg" >&2; exit 1; }
    done
    command -v startxfce4 >/dev/null 2>&1 || { echo "FATAL: startxfce4 was not installed; XFCE session cannot start." >&2; exit 1; }
    [ -f /usr/share/xsessions/xfce.desktop ] || { echo "FATAL: XFCE X11 session file is missing." >&2; exit 1; }
fi

# Install GPU drivers if a list was resolved. Failure is non-fatal (the system
# still boots with basic framebuffer/software rendering).
if [ -n "$GPU_PKGS" ]; then
    pacman -S --noconfirm --needed --overwrite="*" $GPU_PKGS || echo "WARNING: GPU driver install failed ($GPU_PKGS), continuing without it." >&2
    # The NVIDIA module must be inside the initramfs to show the boot process,
    # so rebuild it when nvidia-open was installed and a preset exists.
    case " $GPU_PKGS " in
        *" nvidia-open "*) if compgen -G "/etc/mkinitcpio.d/*.preset" >/dev/null; then mkinitcpio -P; else echo "No mkinitcpio preset supplied by kernel package; deferring initramfs generation."; fi ;;
    esac
fi
EOF
                    [ $? -ne 0 ] && INIT_OK=false

                    # Enable dinit services with relative symlinks (so the
                    # links stay valid inside the chroot and after boot).
                    if [ "$INIT_OK" == "true" ]; then
                        echo "=== Enabling dinit services (self-detecting) ===" >> "$LOGFILE"
                        arch-chroot /mnt /bin/bash 2>&1 <<'SVCEOF' | tee -a "$LOGFILE"
mkdir -p /etc/dinit.d/boot.d

enable_dinit_service() {
    local pattern="$1"
    local svc
    svc=$(find /etc/dinit.d -maxdepth 1 -iname "$pattern" -print -quit 2>/dev/null)
    if [ -n "$svc" ]; then
        ln -sf "../$(basename "$svc")" "/etc/dinit.d/boot.d/$(basename "$svc")"
        echo "Enabled dinit service: $(basename "$svc")"
    else
        echo "WARNING: no dinit service matching '$pattern' found under /etc/dinit.d - skipped" >&2
    fi
}

echo "--- contents of /etc/dinit.d for reference ---"
ls /etc/dinit.d 2>&1

for svc in dbus elogind logind NetworkManager sddm power-profiles-daemon "alsa*"; do
    enable_dinit_service "$svc"
done
SVCEOF
                        [ $? -ne 0 ] && INIT_OK=false
                    fi
                fi
                rm -f "$ARTIX_CONF"
            fi

            # Hard verification: never report a successful install unless the selected
            # kernel AND its matching headers are installed in the target system.
            if [ "$INIT_OK" == "true" ]; then
                echo "=== Verifying selected kernel and matching headers ===" | tee -a "$LOGFILE"
                append_elov_repo /mnt/etc/pacman.conf || INIT_OK=false
                if [ "$INIT_OK" == "true" ]; then
                    arch-chroot /mnt pacman -Sy --noconfirm 2>&1 | tee -a "$LOGFILE" || INIT_OK=false
                fi
                if [ "$INIT_OK" == "true" ]; then
                    # Explicitly request both packages again; --needed leaves already
                    # installed packages untouched and repairs any missing selection.
                    arch-chroot /mnt pacman -S --needed --noconfirm $KERNEL_PKGS 2>&1 | tee -a "$LOGFILE" || INIT_OK=false
                fi
                if [ "$INIT_OK" == "true" ]; then
                    for kernel_pkg in $KERNEL_PKGS; do
                        if ! arch-chroot /mnt pacman -Q "$kernel_pkg" >> "$LOGFILE" 2>&1; then
                            echo "FATAL: required kernel package '$kernel_pkg' is not installed." | tee -a "$LOGFILE"
                            INIT_OK=false
                        fi
                    done
                fi
                if [ "$INIT_OK" != "true" ]; then
                    echo "FATAL: selected kernel package set ($KERNEL_PKGS) could not be installed and verified. Refusing to report success." | tee -a "$LOGFILE"
                fi
            fi

            # Build the initramfs and install the bootloader. The two $(...)
            # calls expand to complete bash scripts that get prepended to the
            # chroot heredoc, so kernel finalization runs first and exports
            # VISNUX_KERNEL_NAME / VISNUX_INITRD_NAME for the bootloader part.
            if [ "$INIT_OK" == "true" ]; then
                echo "=== Building initramfs and installing the bootloader ===" | tee -a "$LOGFILE"
                arch-chroot /mnt /bin/bash 2>&1 <<BOOTFINALEOF | tee -a "$LOGFILE" || INIT_OK=false
$(kernel_finalize_chroot_script)

$(bootloader_chroot_script)
BOOTFINALEOF
            fi

            # Install the "fetch" system-info tool from source and wire it up
            # for the user we created (binary aliased as fetch, logo shared
            # with the fastfetch config).
            if [ "$INIT_OK" == "true" ]; then
                echo "=== Installing ELOV fetch utility ===" >> "$LOGFILE"
                arch-chroot /mnt /bin/bash 2>&1 <<FETCHEOF | tee -a "$LOGFILE"
# Build dependencies for fetch (git to clone, base-devel for make/gcc).
pacman -S --needed --noconfirm git base-devel || echo "WARNING: could not install fetch build dependencies." >&2
FETCH_TMP=\$(mktemp -d /tmp/visnux-fetch.XXXXXX)
if command -v git >/dev/null 2>&1 && command -v make >/dev/null 2>&1 && git clone --depth 1 https://github.com/areofyl/fetch.git "\$FETCH_TMP/fetch"; then
    make -C "\$FETCH_TMP/fetch" clean install || echo "WARNING: fetch build/install failed." >&2
else
    echo "WARNING: fetch could not be cloned or build tools are unavailable." >&2
fi
rm -rf "\$FETCH_TMP"
# Per-user config dir owned by the user; copy the generated logo over if any.
install -d -o "$USER_" -g "$USER_" "/home/$USER_/.config/fetch"
if [ -s "/home/$USER_/.config/fastfetch/logo.txt" ]; then
    install -m 644 -o "$USER_" -g "$USER_" "/home/$USER_/.config/fastfetch/logo.txt" "/home/$USER_/.config/fetch/logo.txt"
fi
# "command fetch" bypasses the alias so the real binary still runs (alias
# mainly exists so the config/logo are picked up as intended).
if ! grep -Fqx "alias fetch='command fetch'" "/home/$USER_/.bashrc" 2>/dev/null; then
    printf '%s\n' "alias fetch='command fetch'" >> "/home/$USER_/.bashrc"
fi
chown "$USER_:$USER_" "/home/$USER_/.bashrc"
FETCHEOF
                [ $? -ne 0 ] && INIT_OK=false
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
