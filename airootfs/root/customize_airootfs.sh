#!/bin/bash
set -euo pipefail

# The live medium ships with Arch's archiso runtime (glibc/systemd), but its
# package repositories and release identity are vimusl's.  Point pacman at the
# published vimusl releases instead of Arch mirrors.
cat > /etc/pacman.d/mirrorlist <<'MIRROR'
# vimusl repository server list.
# Served as GitHub Release assets for realv1sta/vimusl.
Server = https://github.com/realv1sta/vimusl/releases/latest/download
MIRROR

cat > /etc/pacman.d/mirrorlist-extra <<'MIRROR'
# vimusl optional package repository.
Server = https://github.com/realv1sta/vimusl/releases/download/v1-extra
MIRROR

cat > /etc/pacman.d/mirrorlist-extra2 <<'MIRROR'
# vimusl overflow optional package repository.
Server = https://github.com/realv1sta/vimusl/releases/download/v1-extra2
MIRROR

cat > /etc/pacman.d/mirrorlist-multilib <<'MIRROR'
# vimusl 32-bit multilib compatibility repository.
Server = https://github.com/realv1sta/vimusl/releases/download/v1-multilib
MIRROR

cat > /etc/pacman.conf <<'PACMAN'
#
# /etc/pacman.conf for Visnux Linux (vimusl)
#
# vimusl enables its own musl repositories. Packages are currently unsigned;
# verify release assets out-of-band if you need cryptographic provenance.
#

[options]
Architecture = x86_64
CheckSpace
Color
ParallelDownloads = 5
SigLevel = Optional TrustAll
LocalFileSigLevel = Optional TrustAll

[vimusl]
Include = /etc/pacman.d/mirrorlist

[vimusl-extra]
Include = /etc/pacman.d/mirrorlist-extra

[vimusl-extra2]
Include = /etc/pacman.d/mirrorlist-extra2

[vimusl-multilib]
Include = /etc/pacman.d/mirrorlist-multilib
PACMAN

chmod 0755 /usr/local/bin/visnuxinstall
