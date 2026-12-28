#!/bin/sh
# nori: install a minimal Debian 13 (or with --alpine, Alpine) over this machine, from a rescue system in RAM.
#   sh nori.sh [--alpine] [--ssh-key KEY] [--password PASS] [--ssh-port PORT] [--ifname NAME] [--net dhcp|static] [--tz ZONE] [--btrfs] [--sid] [--zram SIZE | --zswap [SIZE]] [--cn]
set -eu

SUITE=trixie
MIRROR=http://deb.debian.org/debian
ALPINE=https://dl-cdn.alpinelinux.org/alpine/latest-stable

usage() {
    echo "Usage: $0 [--alpine] [--ssh-key <public-key>] [--password <password>] [--ssh-port PORT] [--ifname NAME] [--net dhcp|static] [--tz ZONE] [--btrfs] [--sid] [--zram SIZE | --zswap [SIZE]] [--cn]" >&2
    exit 1
}
die() { echo "nori: $*" >&2; exit 1; }
step() {
    _t=$(date +%T); [ "$RESUME" = 0 ] || _t="$_t +$(cut -d' ' -f1 /proc/uptime)s"
    echo "nori: $_t $*"; [ "$RESUME" = 0 ] || echo "nori: $*" > /dev/console 2>/dev/null || true
}

SSH_KEY= PASSWORD= PW_HASH= SSH_PORT= SSH_PORTS= IFNAME= NET_MODE= TZ_NAME= RESUME=0 CN=0 BTRFS=0 SID=0 ZRAM= ZSWAP= DISK= USE_UEFI= OS=debian
while [ $# -gt 0 ]; do
    case $1 in
        --resume) RESUME=1; shift; continue ;;  # in the rescue
        --alpine) OS=alpine; shift; continue ;;
        --cn) CN=1; shift; continue ;;
        --btrfs) BTRFS=1 SID=1; shift; continue ;;  # sid's kernel too
        --sid) SID=1; shift; continue ;;
        --zswap) case ${2:--} in -*) ZSWAP=150% SID=1; shift; continue ;; esac ;;  # no SIZE: 1.5x the RAM; sid's kernel too
    esac
    [ $# -ge 2 ] || usage
    case $1:$2 in
        --ssh-key:?*) SSH_KEY=$2 ;;
        --password:?*) PASSWORD=$2 ;;
        --ssh-port:?*) SSH_PORT=$2 ;;
        --ifname:?*) IFNAME=$2 ;;
        --net:dhcp) NET_MODE=1 ;; --net:static) NET_MODE=2 ;;
        --tz:*) TZ_NAME=$2 ;;
        --zram:?*) ZRAM=$2 SID=1 ;; --zswap:?*) ZSWAP=$2 SID=1 ;;  # sid's kernel too
        *) usage ;;
    esac
    shift 2
done
[ "$RESUME" = 0 ] || . /root/nori.env
# --ssh-port: 1 to 65535. --ifname: up to 15 of a-z A-Z 0-9 . _ -, not all digits (systemd's rule, a bit stricter).
# The characters are spelled out: ranges like a-z follow the locale in some shells.
_num=0123456789 _ifc=abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-
case $SSH_PORT in
    "") ;;
    0*|*[!$_num]*|??????*) die "invalid --ssh-port: $SSH_PORT" ;;
    *) [ "$SSH_PORT" -le 65535 ] || die "invalid --ssh-port: $SSH_PORT" ;;
esac
case $IFNAME in
    [.-]*|lo|all|default|*[!$_ifc]*|????????????????*) die "invalid --ifname: $IFNAME" ;;
    ""|*[!$_num]*) ;;
    *) die "invalid --ifname: $IFNAME" ;;
esac
# --cn: mainland China mirrors, as dl-cdn.alpinelinux.org and deb.debian.org are often cut off from there
[ "$CN" = 0 ] || { MIRROR=http://mirrors.aliyun.com/debian; ALPINE=https://mirrors.aliyun.com/alpine/latest-stable; }
# Debian's arch, GRUB's EFI target, the kexec_file_load and reboot syscalls, the serial console (arm64: PL011 if there)
ARCH=$(uname -m) TTY=ttyS0
case $ARCH in
    x86_64) DARCH=amd64 EFI_T=x86_64-efi NR_KF=320 NR_RB=169 ;;
    aarch64) DARCH=arm64 EFI_T=arm64-efi NR_KF=294 NR_RB=142; [ ! -e /sys/class/tty/ttyAMA0 ] || TTY=ttyAMA0 ;;
    *) die "x86_64 or arm64 only" ;;
esac

# SIZE: 512, 512M, 1.5G or 200% of the RAM, in MB; with % as $2, a percentage stays one (zram's follows the RAM).
# The RAM as sold: MemTotal (short of it by what the kernel keeps) rounded up to 2^n or 1.5 x 2^n MB, so 150% is
# 1536 on 1 GB, 3072 on 2 GB, 4608 on 3 GB
size() {
    _n=$(printf '%s\n' "$1" | awk -v pct="${2:-}" -v ram="$(awk '/^MemTotal:/ {print $2 / 1024}' /proc/meminfo 2>/dev/null)" '
        BEGIN { if (ram > 0) { r = 1; while (r * 1.5 < ram) r *= 2; ram = r < ram ? r * 1.5 : r } }
        /^[0-9]*\.?[0-9]+[MmGg%]?$/ {
            n = $0 + 0
            if (/%$/) { if (pct) { n = int(n); if (n > 0) print n "%"; exit } n = n * ram / 100 }
            else if (/[Gg]$/) n *= 1024
            n = int(n); if (n > 0) print n }')
    [ -n "$_n" ] || die "invalid size: $1 (e.g. 512M, 1.5G or 200%)"
    echo "$_n"
}
[ -z "$ZRAM" ] || [ -z "$ZSWAP" ] || die "--zram or --zswap, not both"
[ -z "$ZRAM" ] || ZRAM=$(size "$ZRAM" %) || exit 1
[ -z "$ZSWAP" ] || ZSWAP=$(size "$ZSWAP") || exit 1
[ "$OS" = debian ] || [ "$SID$ZRAM$ZSWAP" = 0 ] || die "--alpine has no --btrfs, --sid, --zram or --zswap"
# --alpine: the rescue's tools to install it with
ATOOLS="parted e2fsprogs dosfstools wipefs blkid curl"

# SHA-512 crypt: only the hash is kept
hash_pw() {
    _s=$(tr -dc 'A-Za-z0-9./' < /dev/urandom | head -c 16)
    for _m in perl mkpasswd; do
        case $_m in
            perl) _h=$(printf '%s' "$1" | perl -e 'local $/; print crypt(<STDIN>, "\$6\$$ARGV[0]\$")' "$_s" 2>/dev/null) ;;
            mkpasswd) _h=$(printf '%s\n' "$1" | mkpasswd -m sha512 -S "$_s" -P 0 2>/dev/null) ;;
        esac || _h=
        case $_h in '$6$'?*) echo "$_h"; return ;; esac
    done
    die "can't hash the password (no perl or busybox mkpasswd)"
}
ASK=0; [ "$RESUME" = 1 ] || [ -n "$SSH_KEY$PASSWORD" ] || { [ -t 0 ] || usage; ASK=1; }
# with or without quotes alike: surrounding spaces and one pair of quotes come off
unq() {
    _v=$(printf '%s' "$1" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    case $_v in \"*\"|\'*\') _v=${_v#?}; _v=${_v%?} ;; esac
    printf '%s' "$_v"
}
[ "$ASK" = 0 ] || { printf 'New SSH key (e.g. ssh-ed25519 AAAA..., Enter to skip): '; IFS= read -r SSH_KEY || SSH_KEY=; }
SSH_KEY=$(unq "$SSH_KEY")
case $SSH_KEY in
    ""|ssh-*|ecdsa-*|sk-*) ;;
    *) die "that isn't an SSH public key (it starts like ssh-ed25519 AAAA...)" ;;
esac
[ "$ASK" = 0 ] || { printf 'New password (e.g. Xk9#mP2q, Enter to skip): '; IFS= read -r PASSWORD || PASSWORD=; }
PASSWORD=$(unq "$PASSWORD")
[ "$ASK" = 0 ] || [ -n "$SSH_KEY$PASSWORD" ] || die "give an SSH key, a password or both"
[ -z "$PASSWORD" ] || PW_HASH=$(hash_pw "$PASSWORD")
PASSWORD=
[ -n "$SSH_KEY$PW_HASH" ] || usage

[ -n "$USE_UEFI" ] || { [ -d /sys/firmware/efi/efivars ] && USE_UEFI=1 || USE_UEFI=0; }
[ "$DARCH" = amd64 ] || [ "$USE_UEFI" = 1 ] || die "arm64 needs UEFI"

# write barriers off while installing, back on before the final sync
if [ "$BTRFS" = 1 ]; then
    FSTYPE=btrfs FSCK_PASS=0 MOUNT_OPTS=compress=zstd,noatime,space_cache=v2,discard=async NOBARRIER=nobarrier BARRIER=barrier
else
    FSTYPE=ext4 FSCK_PASS=1 MOUNT_OPTS=noatime,errors=remount-ro NOBARRIER=barrier=0 BARRIER=barrier=1
fi
# --alpine: the inode tables zeroed by the new system, not alongside the install (ext4's lazy init)
[ "$OS" = debian ] || NOBARRIER="$NOBARRIER,noinit_itable"

[ "$NET_MODE" = 1 ] && USE_STATIC=0 || USE_STATIC=1

valid_tz() {
    case "$1" in ""|/*|*..*|*[!A-Za-z0-9/_+-]*) return 1 ;; esac
}
# --tz, else ipinfo.io's guess, else UTC
if [ -n "$TZ_NAME" ]; then
    valid_tz "$TZ_NAME" || die "invalid timezone: $TZ_NAME"
elif [ "$RESUME" = 0 ]; then
    TZ_NAME=$( (curl -fsS --max-time 5 https://ipinfo.io/timezone || wget -qO- -T 5 https://ipinfo.io/timezone) 2>/dev/null || true)
    valid_tz "$TZ_NAME" || TZ_NAME=
fi

# a live system (Finnix) may fail on packages nori never uses: go on if its tools are there
apt_install() {
    DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" && return 0
    for _c in debootstrap parted wipefs blkid mkfs.fat "mkfs.$FSTYPE" zstd; do
        command -v "$_c" >/dev/null 2>&1 || {
            echo "apt-get failed and $_c is missing. Nothing was changed." >&2
            exit 1
        }
    done
    echo "Warning: apt-get reported errors, but every tool needed is installed; continuing." >&2
}

prepare_host() {
    _fs=; [ "$BTRFS" = 0 ] || { _fs=btrfs-progs; modprobe btrfs 2>/dev/null || true; }
    . /etc/os-release 2>/dev/null || true
    HOST_OS=${ID:-}
    case "$HOST_OS" in
        alpine|debian|ubuntu) ;;
        *) case " ${ID_LIKE:-} " in *" debian "*|*" ubuntu "*) HOST_OS=debian ;; esac ;;
    esac
    case "$HOST_OS" in
        alpine)
            [ "$USE_UEFI" = 0 ] || mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null || true
            _nc=$([ "$RESUME" = 1 ] || echo --no-cache)
            if [ "$OS" = debian ]; then
                apk add -q $_nc util-linux debootstrap e2fsprogs $_fs parted e2fsprogs-extra zstd dosfstools curl gpgv
            else   # the rescue has them already
                for _c in parted mkfs.ext4 mkfs.fat wipefs curl; do
                    command -v "$_c" >/dev/null || { apk add -q $_nc $ATOOLS; break; }
                done
                command -v kexec >/dev/null || apk add -q $_nc kexec-tools 2>/dev/null || true
            fi ;;
        debian|ubuntu)
            apt-get update -q
            apt_install util-linux debootstrap parted e2fsprogs $_fs zstd dosfstools curl gpgv xz-utils ;;
        *)
            echo "Unsupported host OS: ${ID:-unknown}" >&2; exit 1 ;;
    esac
    umount -R /mnt 2>/dev/null || true
}

detect_disk() {
    if [ -z "$DISK" ] && [ "$LIVE" = 0 ]; then
        _n=$(readlink -f "$(awk '$2 == "/" {d = $1} END {print d}' /proc/mounts)" 2>/dev/null || true)
        _n=${_n##*/}
        [ ! -e "/sys/class/block/$_n/partition" ] || _n=$(basename "$(dirname "$(readlink -f "/sys/class/block/$_n")")")
        [ -z "$_n" ] || [ ! -b "/dev/$_n" ] || [ -n "$(ls "/sys/class/block/$_n/slaves" 2>/dev/null)" ] || DISK=/dev/$_n
    fi
    [ -n "$DISK" ] || for d in vda sda nvme0n1 xvda; do
        if [ -b "/dev/$d" ]; then DISK="/dev/$d"; break; fi
    done
    [ -n "$DISK" ] || { echo "No disk found" >&2; exit 1; }
    case $DISK in *[0-9]) _p=${DISK}p ;; *) _p=$DISK ;; esac
    if [ "$USE_UEFI" = 1 ]; then
        PART_EFI="${_p}1"
        PART_ROOT="${_p}2"
    else
        PART_ROOT="${_p}1"
    fi
}

detect_network() {
    ETH=$(ip -o link show | awk 'NR==2{gsub(/:$/,"",$2); print $2}')
    IPV4=$(ip -4 -o addr show dev "$ETH" | awk 'NR==1{print $4}')
    GW4=$(ip -4 route show default | awk '{print $3}')
    # a permanent IPv6 first
    IPV6=$(ip -6 -o addr show dev "$ETH" scope global | awk '!/ dynamic /{print $4; exit}')
    [ -n "$IPV6" ] || IPV6=$(ip -6 -o addr show dev "$ETH" scope global | awk '{print $4; exit}')
    GW6=$(ip -6 route show default | awk '$2 == "via" {print $3; exit}')
}

# --ifname: the MAC of the card with the default route, IPv4's else IPv6's
nic_mac() {
    _d=$({ ip -4 route show default; ip -6 route show default; } 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
    NIC_MAC=$(cat "/sys/class/net/${_d:-?}/address" 2>/dev/null) && [ -n "$NIC_MAC" ]
}

# then up to 3 s for the partitions to appear
settle() {
    udevadm settle 2>/dev/null || partprobe "$DISK" 2>/dev/null || true
    _i=0; while [ ! -b "$PART_ROOT" ] && [ $_i -lt 30 ]; do _i=$((_i + 1)); sleep 0.1; done
}

make_root_fs() {
    if [ "$BTRFS" = 1 ]; then
        mkfs.btrfs -f -L root -M "$PART_ROOT"
        btrfs device scan --forget 2>/dev/null || true
        btrfs device scan 2>/dev/null || true
    else
        # --alpine: no discard pass over the whole disk first (seconds on a big virtual disk), the journal not zeroed
        # (up to 1 GB on a big disk; its checksums tell old blocks from new), and on BIOS no 64bit feature, which
        # Alpine's syslinux can't read (as Alpine's setup-disk makes it)
        _o=; [ "$OS" = debian ] || { _o="-E nodiscard,lazy_journal_init=1"; [ "$USE_UEFI" = 1 ] || _o="$_o -O ^64bit"; }
        mkfs.ext4 -F -m 0 -i 8192 $_o -L root "$PART_ROOT"
    fi
    settle
}

# Mounts name the type: the kernel then loads its module, which the rescue may still be loading in the background
partition_and_mount() {
    # -f: no re-read of the partition table, which wipefs waits 0.25 s for; parted tells the kernel the new one
    wipefs -a -f "$DISK" 2>/dev/null || true
    [ "$BTRFS" = 0 ] || btrfs device scan --forget 2>/dev/null || true

    if [ "$USE_UEFI" = 1 ]; then
        parted -s "$DISK" mklabel gpt \
            mkpart ESP fat16 1MiB 9MiB set 1 esp on \
            mkpart primary "$FSTYPE" 9MiB 100%
        settle
        wipefs -a "$PART_EFI" "$PART_ROOT" 2>/dev/null || true
        mkfs.fat -n ESP "$PART_EFI"
        make_root_fs
        mount -t "$FSTYPE" -o "$MOUNT_OPTS,$NOBARRIER" "$PART_ROOT" /mnt
        mkdir -p /mnt/boot/efi
        mount -t vfat "$PART_EFI" /mnt/boot/efi
    else
        parted -s "$DISK" mklabel msdos mkpart primary "$FSTYPE" 1MiB 100% set 1 boot on
        settle
        wipefs -a "$PART_ROOT" 2>/dev/null || true
        make_root_fs
        mount -t "$FSTYPE" -o "$MOUNT_OPTS,$NOBARRIER" "$PART_ROOT" /mnt
    fi
}

# closure Packages OUTDIR "A seeds" "B seeds" [OVERRIDE]: the package set in one pass (debootstrap's resolver takes a
# minute). A: debootstrap's minbase choice; B: what apt adds. OVERRIDE: stanzas that replace the index's packages of
# the same name (--sid: sid's kernel). Writes OUTDIR/Packages and OUTDIR/list.
closure() {
    perl - "$@" << 'PL'
my ($pf, $out, $sa, $sb, $ov) = @ARGV;
my (%dep, %prov, %sel, @req, %from);
local $/ = "";
my @files = ((defined $ov && $ov ne '') ? ($ov) : (), $pf);
for my $file (@files) {
    open my $f, '<', $file or die "$file: $!\n";
    while (<$f>) {
        my ($p) = /^Package: (\S+)/m or next;
        next if exists $from{$p};
        $from{$p} = $file;
        $dep{$p} = join ', ', /^(?:Pre-)?Depends: (.*)$/mg;
        push @req, $p if /^Priority: required$/m;
        if (/^Provides: (.*)$/m) { for (split /\s*,\s*/, $1) { s/[\s(:].*//; push @{$prov{$_}}, $p } }
    }
}
sub met { my $a = shift; exists $sel{$a} || grep { exists $sel{$_} } @{$prov{$a} || []} }
sub walk {
    my ($cls, @q) = @_;
    while (@q) {
        my $p = shift @q;
        next if exists $sel{$p};
        $sel{$p} = $cls;
        for my $g (split /\s*,\s*/, $dep{$p}) {
            my @alt = map { (my $x = $_) =~ s/[\s(:].*//; $x } split /\s*\|\s*/, $g;
            if ($cls eq 'A') { push @q, $alt[0] if exists $dep{$alt[0]}; next }
            next if grep { met($_) } @alt;
            for (@alt) {
                my $c = exists $dep{$_} ? $_ : $prov{$_} ? $prov{$_}[0] : next;
                push @q, $c; last;
            }
        }
    }
}
sub real { my $a = shift; exists $dep{$a} ? $a : $prov{$a} ? $prov{$a}[0] : die "no package $a\n" }
walk('A', @req, map { real($_) } split ' ', $sa);
walk('B', map { real($_) } split ' ', $sb);
open my $o, '>', "$out/Packages" or die;
open my $l, '>', "$out/list" or die;
for my $file (@files) {
    open my $f, '<', $file or die "$file: $!\n";
    while (<$f>) {
        my ($p) = /^Package: (\S+)/m or next;
        exists $sel{$p} && $from{$p} eq $file or next;
        s/\n*$/\n\n/;
        print $o $_;
        my %v = map { /^(\S+): (.*)$/ ? ($1, $2) : () } split /\n/;
        print $l join(' ', $sel{$p}, $p, @v{qw(Version Architecture Filename SHA256)}), "\n";
    }
}
PL
}

# --sid: sid's index, fetched in the background alongside trixie's and cut down to its kernel packages. grep keeps
# up with xzcat, where awk over the whole index takes three times as long. Checked later, in sid_kernel.
sid_index() {
    _w=0
    until command -v xzcat >/dev/null && { command -v wget >/dev/null || command -v curl >/dev/null; }; do
        _w=$((_w + 1)); [ "$_w" -le 600 ] || return 1; sleep 0.2
    done
    if command -v wget >/dev/null; then _dl() { wget -q -O "$2" "$1"; }; else _dl() { curl -fsS -o "$2" "$1"; }; fi
    _dl "$MIRROR/dists/sid/InRelease" "$SI/InRelease" &&
        _dl "$MIRROR/dists/sid/main/binary-$DARCH/Packages.xz" "$SI/P.xz" || return 1
    # idle CPU only; grep's group separators become blank lines, so each stanza stays a paragraph of its own
    nice -n 19 xzcat "$SI/P.xz" | nice -n 19 grep -A60 -E '^Package: linux-(image|base|binary|modules)' | sed 's/^--$//' > "$SI/k"
}

# KOV: sid's kernel stanzas, once its index checks out against the signed InRelease; otherwise trixie's kernel
sid_kernel() {
    KOV=
    [ -n "$SPID" ] && wait "$SPID" && [ -s "$SI/k" ] &&
        gpgv -q --keyring /usr/share/keyrings/debian-archive-keyring.gpg --output - "$SI/InRelease" > "$SI/Release" 2>/dev/null &&
        _h=$(awk -v p="main/binary-$DARCH/Packages.xz" '/^SHA256:/ {f = 1; next} /^[^ ]/ {f = 0} f && $3 == p {print $1}' "$SI/Release") &&
        [ -n "$_h" ] && [ "$(sha256sum < "$SI/P.xz" | cut -c1-64)" = "$_h" ] &&
        perl -00 -ne 'print if /^Package: linux-(image|base|binary|modules)/ && /^SHA256: /m' "$SI/k" > "$F/sid" &&
        [ -s "$F/sid" ] && KOV=$F/sid ||
        echo "nori: sid's index failed: trixie's kernel for now, apt upgrade brings sid's" >&2
    rm -rf "$SI"
}

# debootstrap's packages fetched in parallel, checked against the signed index, served as a local mirror
fast_mirror() {
    command -v perl >/dev/null && command -v gpgv >/dev/null && command -v xzcat >/dev/null || return 1
    _l=/mnt/var/lib/apt/lists/$(echo "${MIRROR#*://}" | tr / _)_dists_${SUITE}
    _d=$F/dists/$SUITE/main/binary-$DARCH
    mkdir -p "$_d" /mnt/var/lib/apt/lists /mnt/var/cache/apt/archives
    [ -z "$IPID" ] || wait "$IPID" || true
    for _i in 1 2; do
        [ "$_i" = 1 ] && [ -s "$I/P.xz" ] && mv "$I/InRelease" "$I/P.xz" "$F/" || {
            curl -fsS -o "$F/InRelease" "$MIRROR/dists/$SUITE/InRelease" &&
                curl -fsS -o "$F/P.xz" "$MIRROR/dists/$SUITE/main/binary-$DARCH/Packages.xz" || return 1; }
        gpgv -q --keyring /usr/share/keyrings/debian-archive-keyring.gpg --output - "$F/InRelease" > "$F/Release" 2>/dev/null &&
            _h=$(awk -v p="main/binary-$DARCH/Packages.xz" '/^SHA256:/ {f = 1; next} /^[^ ]/ {f = 0} f && $3 == p {print $1}' "$F/Release") &&
            [ -n "$_h" ] && [ "$(sha256sum < "$F/P.xz" | cut -c1-64)" = "$_h" ] && break
        [ "$_i" = 1 ] || return 1
    done
    rm -rf "$I"
    xzcat "$F/P.xz" > "$F/Packages" || return 1
    [ "$SID" = 0 ] || sid_kernel
    closure "$F/Packages" "$_d" apt "$TARGET_PKGS" "$KOV" || return 1
    printf 'Suite: %s\nCodename: %s\nArchitectures: %s\nComponents: main\nSHA256:\n %s %s main/binary-%s/Packages\n' \
        "$SUITE" "$SUITE" "$DARCH" "$(sha256sum < "$_d/Packages" | cut -c1-64)" "$(wc -c < "$_d/Packages")" "$DARCH" > "$F/dists/$SUITE/Release"
    # A into the mirror, B into apt's cache
    awk -v m="$MIRROR" -v f="$F" '{
        o = $1 == "A" ? f "/" $5 : "/mnt/var/cache/apt/archives/" $2 "_" $3 "_" $4 ".deb"; sub(/:/, "%3a", o)
        print "url = \"" m "/" $5 "\"\noutput = \"" o "\"" > (f "/" $1 ".cfg")
        print $6 "  " o > (f "/" $1 ".sum") }' "$_d/list"
    _get() {
        curl -fsS --parallel --parallel-max 16 --create-dirs -K "$F/$1.cfg"
        sha256sum -c "$F/$1.sum" 2>/dev/null | awk -F': ' '$NF != "OK" {print $1}' > "$F/$1.bad"
        [ ! -s "$F/$1.bad" ]
    }
    _get A || return 1
    _get B > "$F/B.log" 2>&1 &
    BPID=$!
    # apt reads the cut-down index too (apt-get update if it falls short)
    cp "$_d/Packages" "${_l}_main_binary-${DARCH}_Packages" && cp "$F/InRelease" "${_l}_InRelease" && rm -f "$F/Packages"
}

# no fsync per file (until cleanup) and no docs
dpkg_cfg() {
    mkdir -p /mnt/etc/dpkg/dpkg.cfg.d
    echo force-unsafe-io > /mnt/etc/dpkg/dpkg.cfg.d/02nori-unsafe-io
    write_nodoc
}

bootstrap_debian() {
    dpkg_cfg
    F=/mnt/var/cache/nori BPID=
    if fast_mirror && debootstrap --no-check-gpg --arch="$DARCH" --variant=minbase "$SUITE" /mnt "file://$F"; then
        rm -f /mnt/var/lib/apt/lists/_mnt_*
    else   # plain debootstrap on a clean filesystem
        echo "nori: the fast path failed; starting over with plain debootstrap" >&2
        [ -z "$BPID" ] || wait "$BPID" || true
        BPID=
        for _m in $(awk '$2 ~ "^/mnt(/|$)" {print $2}' /proc/mounts | sort -r); do umount "$_m"; done
        partition_and_mount
        dpkg_cfg
        debootstrap --arch="$DARCH" --variant=minbase "$SUITE" /mnt "$MIRROR"
    fi
    # the old host keys, so the fingerprint stays
    [ "$RESUME" = 0 ] || { mkdir -p /mnt/etc/ssh; cp -p /etc/ssh/ssh_host_*key* /mnt/etc/ssh/ 2>/dev/null || true; }
    for d in /dev /dev/pts /proc /sys /run; do mkdir -p "/mnt$d"; mount -B "$d" "/mnt$d"; done
    [ "$USE_UEFI" = 1 ] && mount --bind /sys/firmware/efi/efivars \
        /mnt/sys/firmware/efi/efivars || true
}

write_nodoc() {
    cat > /mnt/etc/dpkg/dpkg.cfg.d/01_nodoc << 'EOF'
path-exclude=/usr/share/doc/*
path-exclude=/usr/share/man/*
path-exclude=/usr/share/locale/*
path-exclude=/usr/share/info/*
path-exclude=/usr/share/groff/*
path-exclude=/usr/share/lintian/*
path-include=/usr/share/locale/locale.alias
EOF
}

configure_apt() {
    mkdir -p /mnt/etc/apt/apt.conf.d/
    cat > /mnt/etc/apt/apt.conf.d/99minimal << 'EOF'
APT::Install-Recommends "false";
APT::Install-Suggests "false";
Acquire::GzipIndexes "true";
Acquire::CompressionTypes::Order:: "gz";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
Acquire::Languages "none";
EOF
    echo "deb $MIRROR $SUITE main" > /mnt/etc/apt/sources.list
    # --sid: the latest kernel, from sid, and nothing else from there
    [ "$SID" = 0 ] || {
        mkdir -p /mnt/etc/apt/sources.list.d /mnt/etc/apt/preferences.d
        echo "deb $MIRROR sid main" > /mnt/etc/apt/sources.list.d/sid-kernel.list
        printf 'Package: linux-base linux-base-* linux-image-* linux-modules-* linux-binary-*\nPin: release n=sid\nPin-Priority: 500\n\nPackage: *\nPin: release n=sid\nPin-Priority: -10\n' \
            > /mnt/etc/apt/preferences.d/sid-kernel-only
    }
}

apt_get() { DEBIAN_FRONTEND=noninteractive chroot /mnt apt-get -q -y "$@"; }

set_target_pkgs() {
    if [ "$USE_UEFI" = 1 ]; then GRUB_PKGS="grub-efi-$DARCH-signed shim-signed efibootmgr"; else GRUB_PKGS=grub-pc; fi
    # the cloud kernel is built without zswap
    _k=linux-image-cloud-$DARCH; [ -z "$ZSWAP" ] || _k=linux-image-$DARCH
    # --sid: sid's kernel (sid_kernel), which names dracut before initramfs-tools
    [ "$SID" = 0 ] || _k="initramfs-tools $_k"
    _x=; [ "$BTRFS" = 0 ] || _x=btrfs-progs; [ -z "$ZRAM" ] || _x="$_x zram-tools"
    TARGET_PKGS="systemd systemd-sysv dbus iproute2 ca-certificates e2fsprogs nano vim-tiny curl wget nftables sudo
        $_k openssh-server cron iputils-ping zip unzip rsync fuse3 systemd-timesyncd $_x
        netbase xz-utils less logrotate libpam-systemd psmisc lsof traceroute bzip2 bash-completion
        bc jq patch tree netcat-openbsd time mtr-tiny tmux
        whois tcpdump iperf3 ripgrep
        bsdextrautils xxd sqlite3 uuid-runtime inotify-tools dmidecode lsb-release $GRUB_PKGS"
}

install_packages() {
    {
        echo 'debconf debconf/frontend select Noninteractive'
        # grub-install runs later, once
        [ "$USE_UEFI" = 1 ] || printf 'grub-pc grub-pc/install_devices string\ngrub-pc grub-pc/install_devices_empty boolean true\n'
    } | chroot /mnt debconf-set-selections
    [ -z "$BPID" ] || { wait "$BPID" || xargs rm -f < "$F/B.bad"; }
    rm -rf "$F"
    # no debconf preconfiguring and no initramfs yet (build_initramfs makes it once)
    echo '#clear DPkg::Pre-Install-Pkgs;' > /mnt/etc/apt/apt.conf.d/99zz-nori
    export INITRD=No
    apt_get install $TARGET_PKGS || { apt_get update && apt_get install $TARGET_PKGS; }
    unset INITRD
}

# after fstab: its fsck hook reads it
build_initramfs() {
    for _v in $(ls /mnt/lib/modules); do chroot /mnt update-initramfs -c -k "$_v" || return 1; done
}

fs_spec() {
    _dev=$1
    _label=$2
    _uuid=$(blkid -p -s UUID -o value "$_dev" 2>/dev/null || true)
    [ -n "$_uuid" ] || _uuid=$(blkid -s UUID -o value "$_dev" 2>/dev/null || true)
    if [ -n "$_uuid" ]; then
        printf "UUID=%s" "$_uuid"
    else
        echo "Note: no UUID for $_dev, using LABEL=$_label in fstab" >&2
        printf "LABEL=%s" "$_label"
    fi
}

# --btrfs: a crash can leave a log tree that fails to replay, and then the root fails to mount: the boot stops in
# the initramfs, or loops with panic=. The log tree holds only what was fsync'd since the last commit (30 s at
# most): the initramfs drops it, if the rest mounts without it, and the host boots. A clean boot costs one
# superblock read (5 ms); a log tree that replays, one more mount (30 ms).
btrfs_log_rescue() {
    mkdir -p /mnt/etc/initramfs-tools/scripts/local-premount
    cat > /mnt/etc/initramfs-tools/scripts/local-premount/nori-btrfs-log << 'HOOK'
#!/bin/sh
# nori --btrfs: a log tree that fails to replay is dropped (see nori.sh). Shell builtins and klibc only: no busybox.
PREREQ="btrfs"
prereqs() { echo "$PREREQ"; }
case $1 in prereqs) prereqs; exit 0 ;; esac

[ -x /bin/btrfs ] && [ -b "$ROOT" ] || exit 0
sb=$(/bin/btrfs inspect-internal dump-super "$ROOT" 2>/dev/null)
lr=0 ok=0
while read -r k v r; do
    case $k in
        magic) [ "$r" = "[match]" ] && ok=1 ;;
        log_root) lr=$v ;;
    esac
done << EOF
$sb
EOF
# not btrfs, or a clean shutdown: no log tree
[ "$ok" = 1 ] && [ "$lr" != 0 ] || exit 0

m=${rootmnt:-/root}
# a mount replays the log tree, a read-only one too: when that works, the real mount finds nothing to replay
if mount -r -t btrfs "$ROOT" "$m" 2>/dev/null; then umount "$m"; exit 0; fi
# the rest must mount without the log tree; if it doesn't, more than the log is broken: left as it is
mount -r -t btrfs -o rescue=nologreplay "$ROOT" "$m" 2>/dev/null || exit 0
umount "$m"
echo "<3>nori: the btrfs log tree on $ROOT (log_root $lr) fails to replay: dropped, losing what was fsync'd in the last seconds before the crash" > /dev/kmsg
/bin/btrfs rescue zero-log "$ROOT" 2>&1 | while read -r l; do echo "<3>nori: $l" > /dev/kmsg; done
# for after the boot (initramfs-tools moves /run to the new root): the superblock as it was
echo "$sb" > /run/nori-btrfs-log-dropped
exit 0
HOOK
    chmod 755 /mnt/etc/initramfs-tools/scripts/local-premount/nori-btrfs-log
}

configure_system() {
    ROOT_SPEC=$(fs_spec "$PART_ROOT" root)
    if [ "$USE_UEFI" = 1 ]; then
        EFI_SPEC=$(fs_spec "$PART_EFI" ESP)
        printf "%s\t/\t\t%s\t%s\t0 %s\n%s\t/boot/efi\tvfat\tdefaults,noatime\t0 2\n" \
            "$ROOT_SPEC" "$FSTYPE" "$MOUNT_OPTS" "$FSCK_PASS" "$EFI_SPEC" > /mnt/etc/fstab
    else
        printf "%s\t/\t%s\t%s\t0 %s\n" "$ROOT_SPEC" "$FSTYPE" "$MOUNT_OPTS" "$FSCK_PASS" > /mnt/etc/fstab
    fi
    [ "$OS" = debian ] || printf 'tmpfs\t/tmp\ttmpfs\tnosuid,nodev\t0 0\n' >> /mnt/etc/fstab

    # Google, then Cloudflare; IPv6 first without IPv4 (glibc reads three)
    _ns="8.8.8.8 1.1.1.1 2001:4860:4860::8888 2606:4700:4700::1111"
    ip -4 route show default 2>/dev/null | grep -q . || _ns="2001:4860:4860::8888 2606:4700:4700::1111 8.8.8.8 1.1.1.1"
    printf 'nameserver %s\n' $_ns > /mnt/etc/resolv.conf
    echo "localhost" > /mnt/etc/hostname
    printf "127.0.0.1\tlocalhost\n::1\t\tlocalhost ip6-localhost ip6-loopback\n" > /mnt/etc/hosts

    mkdir -p /mnt/etc/sysctl.d/
    cat >> /mnt/etc/sysctl.d/99-sysctl.conf << 'EOF'
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
    [ -z "$ZRAM$ZSWAP" ] || printf 'vm.swappiness=180\nvm.watermark_boost_factor=0\nvm.page-cluster=0\nvm.extfrag_threshold=0\n' \
        >> /mnt/etc/sysctl.d/99-sysctl.conf
    [ "$OS" = debian ] || return 0

    # LC_ALL: SSH clients can't override the locale
    printf "LANG=C.UTF-8\nLC_ALL=C.UTF-8\n" | tee /mnt/etc/default/locale > /mnt/etc/environment
    mkdir -p /mnt/etc/systemd/journald.conf.d/
    printf "[Journal]\nSystemMaxUse=32M\nRuntimeMaxUse=32M\n" \
        > /mnt/etc/systemd/journald.conf.d/size.conf

    # gzip: zstd would need the zstd tool
    mkdir -p /mnt/etc/initramfs-tools/conf.d
    echo COMPRESS=gzip > /mnt/etc/initramfs-tools/conf.d/compress
    [ "$BTRFS" = 0 ] || btrfs_log_rescue
    # vi out of compatible mode; vim runs it too until a full vim is installed
    sed -i 's/^set compatible$/set nocompatible backspace=indent,eol,start showmode/' /mnt/etc/vim/vimrc.tiny
    chroot /mnt update-alternatives --quiet --install /usr/bin/vim vim /usr/bin/vim.tiny 10
}

# no password: root stays locked
configure_ssh() {
    mkdir -p /mnt/root/.ssh/ && chmod 700 /mnt/root/.ssh
    [ -z "$SSH_KEY" ] || { echo "$SSH_KEY" > /mnt/root/.ssh/authorized_keys; chmod 600 /mnt/root/.ssh/authorized_keys; }
    if [ -n "$PW_HASH" ]; then
        printf 'root:%s\n' "$PW_HASH" | chroot /mnt chpasswd -e
        _l=yes _w=yes
    elif [ "$OS" = alpine ]; then   # '*', not '!': Alpine's sshd (no PAM) refuses keys for a locked account
        sed -i 's/^root:[^:]*:/root:*:/' /mnt/etc/shadow
        _l=prohibit-password _w=no
    else
        chroot /mnt passwd -l root
        _l=prohibit-password _w=no
    fi
    mkdir -p /mnt/etc/ssh/sshd_config.d/
    # the ports kept from the old system (or --ssh-port's), else --ssh-port's on a live system, else 22
    _sp=${SSH_PORTS:-${SSH_PORT:-22}}
    { [ "$_sp" = 22 ] || for p in $_sp; do printf 'Port %s\n' "$p"; done
      printf 'PermitRootLogin %s\nPasswordAuthentication %s\n' "$_l" "$_w"
      [ "$OS" = debian ] || echo 'AllowTcpForwarding yes'   # Alpine's default is no, Debian's yes
    } > /mnt/etc/ssh/sshd_config.d/99-local.conf
    mkdir -p /mnt/etc/ssh/ssh_config.d/
    cat > /mnt/etc/ssh/ssh_config.d/99-local.conf << 'EOF'
Host *
    User root
    StrictHostKeyChecking no
    UserKnownHostsFile /dev/null
    LogLevel ERROR
EOF
}

configure_network() {
    mkdir -p /mnt/etc/systemd/network
    # --ifname: the card renamed and configured by its MAC, so the network comes up whatever its name
    # (Type=ether: not the VLANs, bonds and bridges that share the MAC)
    # without it, en* or eth*: a card udev can't name (Hyper-V's netvsc) keeps the kernel's eth0
    _m='Name=en* eth*'
    [ -z "$IFNAME" ] || { _m=$(printf 'MACAddress=%s\nType=ether' "$NIC_MAC")
        printf '[Match]\n%s\n\n[Link]\nName=%s\n' "$_m" "$IFNAME" > /mnt/etc/systemd/network/10-nori.link; }
    if [ "$USE_STATIC" = 1 ]; then
        {
            printf '[Match]\n%s\n\n[Network]\n' "$_m"
            [ -z "${IPV4:-}" ] || [ -z "${GW4:-}" ] || printf "Address=%s\n" "$IPV4"
            [ -z "${IPV6:-}" ] || [ -z "${GW6:-}" ] || printf "IPv6AcceptRA=no\nAddress=%s\n" "$IPV6"
            # on-link gateways: also a /32 with a gateway outside it
            [ -z "${IPV4:-}" ] || [ -z "${GW4:-}" ] || printf "\n[Route]\nGateway=%s\nGatewayOnLink=yes\n" "$GW4"
            [ -z "${IPV6:-}" ] || [ -z "${GW6:-}" ] ||
                printf "\n[Route]\nDestination=%s/128\nScope=link\n\n[Route]\nGateway=%s\nGatewayOnLink=yes\n" "$GW6" "$GW6"
        } > /mnt/etc/systemd/network/20-wired.network
    else
        printf '[Match]\n%s\n\n[Network]\nDHCP=yes\n' "$_m" > /mnt/etc/systemd/network/20-wired.network
    fi
    chroot /mnt systemctl enable systemd-networkd
}

configure_time() {
    if [ -z "$TZ_NAME" ]; then
        :   # UTC
    elif [ -f "/mnt/usr/share/zoneinfo/$TZ_NAME" ]; then
        ln -sfn "/usr/share/zoneinfo/$TZ_NAME" /mnt/etc/localtime
    else
        echo "Unknown timezone $TZ_NAME, keeping UTC" >&2
    fi
}

configure_bootloader() {
    cat > /mnt/etc/default/grub << EOF
GRUB_DEFAULT=0
GRUB_TIMEOUT=1
GRUB_DISTRIBUTOR="Debian"
GRUB_CMDLINE_LINUX_DEFAULT="quiet transparent_hugepage=never"
GRUB_CMDLINE_LINUX="console=tty0 console=$TTY,115200"
EOF
    # arm64's GRUB has no COM port: the firmware's console, which the providers send to the serial one too
    if [ "$DARCH" = amd64 ]; then
        printf 'GRUB_TERMINAL="serial console"\nGRUB_SERIAL_COMMAND="serial --speed=115200 --unit=0 --word=8 --parity=no --stop=1"\n'
    else
        echo GRUB_TERMINAL=console
    fi >> /mnt/etc/default/grub
    if [ "$USE_UEFI" = 1 ]; then
        chroot /mnt grub-install --target="$EFI_T" --efi-directory=/boot/efi \
            --bootloader-id=debian --removable
    else
        chroot /mnt grub-install "$DISK"
        printf 'grub-pc grub-pc/install_devices string %s\ngrub-pc grub-pc/install_devices_empty boolean false\n' "$DISK" |
            chroot /mnt debconf-set-selections
    fi
    wait "$IRPID" || { echo "update-initramfs failed" >&2; exit 1; }
    chroot /mnt update-grub
}

# zram: a zstd device of --zram MB, or a percentage of the RAM
configure_zram() {
    case $ZRAM in
        *%) _s="s/^PERCENT=.*/PERCENT=${ZRAM%?}/" ;;
        *) _s="s/^PERCENT=/#PERCENT=/; s/^SIZE=.*/SIZE=$ZRAM/" ;;
    esac
    sed -i "s/^ALGO=.*/ALGO=zstd/; $_s" /mnt/etc/default/zramswap
}

# zswap compresses pages in RAM and needs a real swap device behind it, for the pages it can't keep. Every page
# zswap holds reserves a slot there, so the swap's size caps how much it can hold.
zswap_on() {
    mkdir -p /mnt/etc/default/grub.d /mnt/etc/tmpfiles.d /mnt/etc/initramfs-tools/conf.d
    # no zswap.zpool: sid's kernel has only zsmalloc, and no such parameter
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT zswap.enabled=1 zswap.max_pool_percent=25 zswap.shrinker_enabled=0"\n' \
        > /mnt/etc/default/grub.d/95-zswap.cfg
    # zstd is a module, not ready when zswap starts at boot: switched to once it is
    printf "w /sys/module/zswap/parameters/compressor - - - - zstd\n" > /mnt/etc/tmpfiles.d/zswap-compressor.conf
    # no resume from hibernation: update-initramfs would take the swap as the resume device, and the loop image's
    # initramfs would wait 30 s for it at every boot (only systemd sets the loop device up)
    echo RESUME=none > /mnt/etc/initramfs-tools/conf.d/resume
}

# a sparse image, /swap.img, on a loop device. Only the pages zswap writes out take disk space: the image is
# discarded once at swapon, and freed slots are not punched back out (punching holes during reclaim froze btrfs
# nodes), so it grows to its peak use until the next boot.
zswap_image() {
    # no copy-on-write (and so no compression) on btrfs; the flag only takes on an empty file
    : > /mnt/swap.img
    chmod 600 /mnt/swap.img
    [ "$BTRFS" = 0 ] || chroot /mnt chattr +C /swap.img || true
    truncate -s "${ZSWAP}M" /mnt/swap.img
    # mkswap warns that the image has holes: it's sparse on purpose
    chroot /mnt mkswap /swap.img > /dev/null 2>&1 || {
        echo "Warning: mkswap failed, skipping the swap image and zswap." >&2
        rm -f /mnt/swap.img
        return 0
    }
    mkdir -p /mnt/usr/local/sbin
    cat > /mnt/usr/local/sbin/loopswap << 'EOF'
#!/bin/sh
# Sparse, loop-backed swap device used as zswap backing store.
# Only pages zswap cannot keep in RAM consume disk space; the image is discarded once at swapon, and freed slots are not punched back out (punching holes during reclaim froze btrfs nodes).
IMG=/swap.img
PRIO=20
find_dev() { losetup --list --noheadings --output NAME --associated "$IMG" | head -n1; }
case "$1" in
start)
  dev=$(find_dev)
  [ -n "$dev" ] || dev=$(losetup --find --show --direct-io=on "$IMG") || exit 1
  swapon --show=NAME --noheadings | grep -qx "$dev" || swapon --discard=once -p "$PRIO" "$dev"
  ;;
stop)
  for dev in $(losetup --list --noheadings --output NAME --associated "$IMG"); do
    swapoff "$dev" 2>/dev/null
    losetup -d "$dev" 2>/dev/null
  done
  exit 0
  ;;
*) echo "usage: $0 start|stop" >&2; exit 2 ;;
esac
EOF
    chmod 755 /mnt/usr/local/sbin/loopswap
    # only / read-write and the loop module: ordered after local-fs.target it would make a cycle (tmp.mount is
    # ordered after swap.target) and systemd would drop it at every boot
    cat > /mnt/etc/systemd/system/loopswap.service << 'EOF'
[Unit]
Description=Sparse loop-backed swap (zswap backing store)
DefaultDependencies=no
RequiresMountsFor=/swap.img
Wants=modprobe@loop.service
After=systemd-remount-fs.service modprobe@loop.service
Before=swap.target shutdown.target
Conflicts=shutdown.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/loopswap start
ExecStop=/usr/local/sbin/loopswap stop

[Install]
WantedBy=swap.target
EOF
    chroot /mnt systemctl enable loopswap.service
    zswap_on
}

configure_swap() {
    if [ -n "$ZRAM" ]; then configure_zram; elif [ -n "$ZSWAP" ]; then zswap_image; fi
}

# --- --alpine: the stable release with its latest kernel (linux-virt), OpenRC and busybox, booted by syslinux (BIOS)
# or GRUB (UEFI). No --btrfs, --sid, --zram or --zswap.
set_alpine_pkgs() {
    if [ "$USE_UEFI" = 1 ]; then _b="grub grub-efi"; else _b=syslinux; fi
    # nori's Debian set, less what busybox does (cron, NTP, syslog, vi); vim runs busybox's vi. The kernel,
    # linux-virt, is added on its own (bootstrap_alpine)
    APKG="alpine-base mkinitfs openssh iproute2 ca-certificates e2fsprogs nano curl wget nftables sudo
        iputils-ping zip unzip rsync fuse3 xz less logrotate psmisc lsof traceroute bzip2 bash bash-completion
        bc jq patch tree netcat-openbsd time mtr tmux whois tcpdump iperf3 ripgrep util-linux-misc lsblk findmnt
        xxd sqlite uuidgen inotify-tools dmidecode lsb-release-minimal $_b $([ -z "$TZ_NAME" ] || echo tzdata)"
}

# In the background while the disk is partitioned, into a local repository in RAM: the indexes; the kernel, by far
# the biggest, in 8 ranges as soon as the main index names it; apk's plan (install_if packages too), then the rest
# all at once. Plain HTTP: apk checks the indexes' signatures and each package against its index. Any failure:
# bootstrap_alpine installs from the mirror.
apk_fetch() {
    _h=http://${ALPINE#*://} _m=$AI/main/$ARCH
    mkdir -p "$_m" "$AI/community/$ARCH" "$AI/r/etc/apk" "$AI/r/lib/apk/db"
    wget -q -O "$AI/community/$ARCH/APKINDEX.tar.gz" "$_h/community/$ARCH/APKINDEX.tar.gz" & _c=$!
    wget -q -O "$_m/APKINDEX.tar.gz" "$_h/main/$ARCH/APKINDEX.tar.gz" || return 1
    # curl's config: a block per transfer, "next" between them (else options like range apply to every URL);
    # with 1, files over 8 MB in 8 ranges each (listed in split)
    _cfg() { awk -v r="$1" -v s="$AI/split" '
        function b(o, u, g) {printf "%surl = \"%s\"\noutput = \"%s\"\n%sfail\nretry = 3\nhttp1.1\nconnect-timeout = 10\n",
            (n++ ? "next\n" : ""), u, o, (g == "" ? "" : "range = \"" g "\"\n")}
        r && $3 > 8388608 {c = int($3 / 8) + 1; print $1 >> s
            for (j = 0; j < 8; j++) b($1 "." j, $2, (j * c) "-" (j < 7 ? j * c + c - 1 : "")); next}
        {b($1, $2, "")}' "$2"; }
    _get() { [ ! -s "$1" ] || curl -sS --parallel --parallel-max 16 -K "$1"; }
    _w=0; until command -v curl >/dev/null; do _w=$((_w + 1)); [ "$_w" -le 600 ] || return 1; sleep 0.2; done
    # FILE URL SIZE
    tar -xzOf "$_m/APKINDEX.tar.gz" APKINDEX | grep -x -A3 P:linux-virt | awk -v m="$_m" -v h="$_h/main/$ARCH" '
        /^V:/ {v = substr($0, 3)} /^S:/ {print m "/linux-virt-" v ".apk", h "/linux-virt-" v ".apk", substr($0, 3); exit}' > "$AI/kernel"
    _cfg 1 "$AI/kernel" > "$AI/kcurl"; _get "$AI/kcurl" & _k=$!
    wait "$_c" || return 1
    printf '%s\n' "$AI/main" "$AI/community" > "$AI/repos"
    # an empty database to plan against: apk's solver picks the packages, as apk add would
    cp -rL /etc/apk/keys "$AI/r/etc/apk/"; : > "$AI/r/etc/apk/world"; echo "$ARCH" > "$AI/r/etc/apk/arch"
    apk --root "$AI/r" --repositories-file "$AI/repos" query --recursive --fields download-url,file-size $APKG linux-virt |
        awk -v d="$AI" -v h="$_h" '/^File-Size:/ {s = $2} /^Download-URL:/ {u = $2}
            /^$/ {if (u != "") print u, h substr(u, length(d) + 1), s; u = ""} END {if (u != "") print u, h substr(u, length(d) + 1), s}' > "$AI/files"
    [ -s "$AI/files" ] || return 1
    grep -v -x -F -f "$AI/kernel" "$AI/files" | _cfg 1 - > "$AI/curl"
    _get "$AI/curl" || true
    wait "$_k" || true
    [ ! -s "$AI/split" ] || while read -r _f; do cat "$_f".[0-7] > "$_f" 2>/dev/null; rm -f "$_f".[0-7]; done < "$AI/split"
    # what came short (a CDN may refuse ranges of a file it hasn't cached yet), once more whole
    stat -c '%n %s' $(cut -d' ' -f1 "$AI/files") 2>/dev/null | awk 'NR == FNR {got[$1] = $2; next} got[$1] != $3' - "$AI/files" > "$AI/short"
    [ ! -s "$AI/short" ] || { echo "nori: once more, whole: $(wc -l < "$AI/short") package(s)"; _cfg 0 "$AI/short" > "$AI/retry" && _get "$AI/retry"; }
}

bootstrap_alpine() {
    ROOT_SPEC=$(fs_spec "$PART_ROOT" root)
    KCMD="root=$ROOT_SPEC modules=sd-mod,ext4 rootfstype=ext4 quiet transparent_hugepage=never console=tty0 console=$TTY,115200"
    _f=/mnt/etc/mkinitfs/features.d
    mkdir -p /mnt/etc/apk "$_f"
    cp -rL /etc/apk/keys /mnt/etc/apk/
    printf '%s/main\n%s/community\n' "$ALPINE" "$ALPINE" > /mnt/etc/apk/repositories
    # Written before the packages, which leave their own copies as .apk-new. The initramfs: the disk drivers a
    # virtual machine boots from (AHCI, PIIX, Xen and VMware PVSCSI are built in) and ext4; Alpine's base less apk
    # (no diskless boot here) and less the screen's driver but on UEFI; uncompressed (its modules are gzipped
    # already). The bootloader's trigger off: bootloader_alpine writes its config once, and upgrades keep the
    # kernel's file names.
    printf '%s\n' /bin/busybox /bin/sh /sbin/modprobe /lib/mdev /sbin/nlplug-findfs '/etc/modprobe.d/*.conf' > "$_f/nori-base.files"
    [ "$USE_UEFI" != 1 ] || echo 'kernel/drivers/gpu/drm/tiny/simpledrm.ko*' > "$_f/nori-base.modules"
    for _m in block/virtio_blk nvme/host/nvme 'ata/*' scsi/sd_mod scsi/virtio_scsi scsi/hv_storvsc scsi/xen-scsifront \
        message/fusion/mptspi message/fusion/mptsas; do echo "kernel/drivers/$_m.ko*"; done > "$_f/nori-disk.modules"
    printf 'features="nori-base nori-disk ext4"\ninitfscomp=none\n' > /mnt/etc/mkinitfs/mkinitfs.conf
    # hwdrivers loads every driver the hardware asks for: not these, which a server has no use for and which cost
    # 0.03 to 0.2 s of each boot (the VGA framebuffer most); modprobe NAME still loads one
    mkdir -p /mnt/etc/modprobe.d
    { echo '# nori: hardware a server has no use for, left out at boot; modprobe NAME still loads it'
      for _m in floppy psmouse sr_mod i2c_piix4 qemu_fw_cfg bochs cirrus_qemu qxl virtio_gpu vmwgfx hyperv_drm; do
          echo "blacklist $_m"; done; } > /mnt/etc/modprobe.d/nori.conf
    echo disable_trigger=1 > "/mnt/etc/update-$([ "$USE_UEFI" = 1 ] && echo grub || echo extlinux).conf"
    for d in /dev /dev/pts /proc /sys; do mkdir -p "/mnt$d"; mount -o bind "$d" "/mnt$d"; done   # busybox: no -B
    # the disk written while apk unpacks, rather than all of it at cleanup's sync
    echo $((16 << 20)) > /proc/sys/vm/dirty_background_bytes 2>/dev/null || true
    # The kernel last, alone and without scripts: its triggers would only remake the modules.dep it ships (depmod,
    # about 1 s) and the initramfs, which mkinitfs makes below while the system is configured. From its file, with
    # no index to load (0.4 s).
    _a() { apk --root /mnt --no-progress "$@"; }
    if ! { wait "$APID" && _a --repositories-file "$AI/repos" add --initdb $APKG &&
           _a --repositories-file /dev/null --no-scripts add "$(cut -d' ' -f1 "$AI/kernel")"; }; then
        echo "nori: the fast path failed ($(tail -n 2 "$AI.log" 2>/dev/null | tr '\n' ' ')); apk from the mirror" >&2
        { _a add --initdb $APKG && _a --no-scripts add linux-virt; } || die "apk could not install the system"
    fi
    # added from its file, world holds the kernel to that file: by name instead, so apk upgrade moves it on
    sed -i 's/^linux-virt[<>=~].*/linux-virt/' /mnt/etc/apk/world
    rm -rf "$AI" "$AI.log"
    _k=$(ls /mnt/lib/modules)
    cp "/mnt/lib/modules/$_k/kernel-suffix" "/mnt/lib/modules/$_k/initramfs-suffix"   # as the trigger leaves it
    ln -sf . /mnt/boot/boot
    chroot /mnt mkinitfs -o /boot/initramfs-virt "$_k" > /dev/null & IRPID=$!
    # the release installed, not latest-stable, so apk upgrade stays on it
    _v=$(cut -d. -f1,2 /mnt/etc/alpine-release 2>/dev/null || true)
    [ -z "$_v" ] || sed -i "s#/latest-stable/#/v$_v/#" /mnt/etc/apk/repositories
    # the old host keys, so the fingerprint stays
    [ "$RESUME" = 0 ] || cp -p /etc/ssh/ssh_host_*key* /mnt/etc/ssh/ 2>/dev/null || true
}

# ifupdown-ng; the card by its kernel name (eth0), or with --ifname renamed by its MAC (busybox nameif) at boot
configure_network_alpine() {
    _d=$({ ip -4 route show default; ip -6 route show default; } 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
    _d=${IFNAME:-${_d:-eth0}}
    if [ -n "$IFNAME" ]; then
        printf '%s %s\n' "$IFNAME" "$NIC_MAC" > /mnt/etc/mactab
        printf '#!/sbin/openrc-run\ndescription="Names network cards by MAC (/etc/mactab)"\ndepend() { need dev; after hwdrivers modules; before net; }\nstart() { ebegin "Naming network cards"; nameif; eend $?; }\n' \
            > /mnt/etc/init.d/nameif
        chmod 755 /mnt/etc/init.d/nameif
        mkdir -p /mnt/etc/runlevels/boot; ln -sf /etc/init.d/nameif /mnt/etc/runlevels/boot/nameif
    fi
    mkdir -p /mnt/etc/network
    {
        printf 'auto lo\niface lo inet loopback\n\nauto %s\n' "$_d"
        if [ "$USE_STATIC" = 1 ]; then
            # no RA, and the addresses usable at once: no DAD, and no random wait before the kernel calls it done
            # (router_solicitation_delay), which busybox's if-up.d/dad would sit out (1 to 3 s); gateways on-link
            # (ifupdown-ng adds them so)
            printf 'iface %s\n\tpre-up sysctl -q -w net.ipv6.conf.%s.accept_ra=0 net.ipv6.conf.%s.dad_transmits=0 net.ipv6.conf.%s.router_solicitation_delay=0 2>/dev/null; true\n' "$_d" "$_d" "$_d" "$_d"
            [ -z "${IPV4:-}" ] || [ -z "${GW4:-}" ] || printf '\taddress %s\n\tgateway %s\n' "$IPV4" "$GW4"
            [ -z "${IPV6:-}" ] || [ -z "${GW6:-}" ] || printf '\taddress %s\n\tgateway %s\n' "$IPV6" "$GW6"
        else
            printf 'iface %s inet dhcp\n\tpre-up sysctl -q -w net.ipv6.conf.%s.dad_transmits=0 net.ipv6.conf.%s.router_solicitation_delay=0 2>/dev/null; true\n' "$_d" "$_d" "$_d"
        fi
    } > /mnt/etc/network/interfaces
}

configure_alpine() {
    # setup-alpine's services, less fsck (root needs it)
    for _s in sysinit:devfs sysinit:dmesg sysinit:mdev sysinit:hwdrivers boot:modules boot:sysctl boot:hostname \
        boot:bootmisc boot:syslog boot:networking boot:seedrng default:sshd default:crond default:ntpd default:acpid \
        shutdown:killprocs shutdown:mount-ro shutdown:savecache; do
        mkdir -p "/mnt/etc/runlevels/${_s%%:*}"; ln -sf "/etc/init.d/${_s#*:}" "/mnt/etc/runlevels/${_s%%:*}/${_s#*:}"
    done
    # syslog needs a clock service: hwclock, whose read of the RTC waits for its next second (up to 1 s). The kernel
    # set the clock from the RTC already, and writes it back while NTP keeps it (RTC_HCTOSYS, RTC_SYSTOHC).
    printf 'clock_hctosys="NO"\nclock_systohc="NO"\n' >> /mnt/etc/conf.d/hwclock
    # sshd first of the default runlevel
    echo 'rc_before="acpid crond ntpd"' >> /mnt/etc/conf.d/sshd
    # getty on tty1 and the serial console only
    sed -i -e '/^tty[2-9]::/d' -e "/^#*$TTY::/d" /mnt/etc/inittab
    printf '%s::respawn:/sbin/getty -L 115200 %s vt100\n' "$TTY" "$TTY" >> /mnt/etc/inittab
    # bash for root, as on Debian; vim is busybox's vi
    sed -i 's#^\(root:[^:]*:0:0:[^:]*:[^:]*:\)/bin/sh$#\1/bin/bash#' /mnt/etc/passwd
    mkdir -p /mnt/usr/local/bin
    printf '#!/bin/sh\nexec vi "$@"\n' > /mnt/usr/local/bin/vim
    chmod 755 /mnt/usr/local/bin/vim
}

# no menu, no wait: syslinux on BIOS, GRUB on UEFI
bootloader_alpine() {
    if [ "$USE_UEFI" = 1 ]; then
        echo '# nori: update-grub runs by hand; kernel upgrades keep the names in grub.cfg' > /mnt/etc/update-grub.conf
        echo disable_trigger=1 >> /mnt/etc/update-grub.conf
        { printf 'GRUB_DISTRIBUTOR="Alpine"\nGRUB_TIMEOUT=0\nGRUB_DISABLE_SUBMENU=true\nGRUB_DISABLE_RECOVERY=true\n'
          printf 'GRUB_CMDLINE_LINUX_DEFAULT="%s"\nGRUB_CMDLINE_LINUX="%s"\n' "${KCMD#* }" ""
          if [ "$DARCH" = amd64 ]; then
              printf 'GRUB_TERMINAL="serial console"\nGRUB_SERIAL_COMMAND="serial --speed=115200 --unit=0 --word=8 --parity=no --stop=1"\n'
          else echo GRUB_TERMINAL=console; fi; } > /mnt/etc/default/grub
        chroot /mnt grub-install --target="$EFI_T" --efi-directory=/boot/efi --bootloader-id=alpine --removable
        wait "$IRPID" || die "mkinitfs failed"
        chroot /mnt update-grub
    else   # Alpine's settings file back, its trigger still off
        [ ! -f /mnt/etc/update-extlinux.conf.apk-new ] || mv /mnt/etc/update-extlinux.conf.apk-new /mnt/etc/update-extlinux.conf
        sed -i 's/^disable_trigger=.*/disable_trigger=1/' /mnt/etc/update-extlinux.conf
        printf 'DEFAULT virt\nPROMPT 0\nLABEL virt\n  LINUX vmlinuz-virt\n  INITRD initramfs-virt\n  APPEND %s\n' "$KCMD" \
            > /mnt/boot/extlinux.conf
        chroot /mnt extlinux --install /boot
        dd if=/mnt/usr/share/syslinux/mbr.bin of="$DISK" bs=440 count=1 conv=notrunc 2>/dev/null
        wait "$IRPID" || die "mkinitfs failed"
    fi
}

cleanup() {
    if [ "$OS" = alpine ]; then
        find /mnt/etc -name '*.apk-new' -delete
    else
        DEBIAN_FRONTEND=noninteractive chroot /mnt apt-get clean
        for d in locale doc man info; do rm -rf "/mnt/usr/share/$d"/*; done
        rm -rf /mnt/var/lib/apt/lists/* /mnt/etc/dpkg/dpkg.cfg.d/02nori-unsafe-io /mnt/etc/apt/apt.conf.d/99zz-nori
    fi
    mount -o "remount,$BARRIER" /mnt
    sync
}

# end the ssh sessions at once: kill sshd and give its FINs up to 1 s (a jump needs no shutdown)
stop_all() {
    exec </dev/null >/dev/null 2>&1
    trap '' HUP INT TERM PIPE
    sync
    _s= _p=
    for _d in /proc/[0-9]*; do
        case $(cat "$_d/comm" 2>/dev/null) in sshd|sshd-session|sshd-auth|dropbear)
            _p="$_p ${_d#/proc/}"
            _s="$_s $(ls -l "$_d/fd" 2>/dev/null | sed -n 's/.*socket:\[\([0-9]*\)\]$/\1/p' | tr '\n' ' ')" ;;
        esac
    done
    _c=$(cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk -v s=" $_s " '$4 == "01" && index(s, " " $10 " ") {printf "%s-%s ", $2, $3}')
    [ -z "$_p" ] || kill -KILL $_p 2>/dev/null || true
    _i=0
    while [ -n "$_c" ] && [ $_i -lt 20 ] && cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk -v c=" $_c " '
        ($4 == "01" || $4 == "04" || $4 == "0B") && index(c, " " $2 "-" $3 " ") {f = 1} END {exit !f}'; do
        sleep 0.05; _i=$((_i + 1))
    done
    sync
}

# kexec into the new system (perl, or kexec-tools on Alpine's kernel, on arm64 and with --alpine), else reboot
start_new_system() {
    if [ "$OS" = alpine ]; then
        _k=/boot/vmlinuz-virt _i=/boot/initramfs-virt _c=$KCMD
    else
        _k=$(cd /mnt/boot && ls vmlinuz-* 2>/dev/null | tail -n1)
        _i=/boot/initrd.img-${_k#vmlinuz-} _k=/boot/$_k
        _c=$(awk '$1 == "linux" {for (i = 3; i <= NF; i++) printf "%s ", $i; exit}' /mnt/boot/grub/grub.cfg 2>/dev/null || true)
    fi
    if [ -f "/mnt$_k" ] && [ -n "$_c" ] &&
        [ "$(cat /proc/sys/kernel/kexec_load_disabled 2>/dev/null || echo 1)" = 0 ] &&
        { { [ "$OS" = debian ] && chroot /mnt perl -e '$n = shift; open(K, "<", $ARGV[0]) && open(I, "<", $ARGV[1]) or die "$!\n";
            syscall($n, fileno(K), fileno(I), length($ARGV[2]) + 1, $ARGV[2], 0) == 0 or die "kexec: $!\n"' \
            "$NR_KF" "$_k" "$_i" "$_c"; } ||
          { command -v kexec >/dev/null && kexec -l "/mnt$_k" --initrd="/mnt$_i" --command-line="$_c"; }; }; then
        step "done: starting the new system (kexec)"
        [ "$RESUME" = 0 ] || cp /var/log/nori.log /mnt/var/log/nori.log 2>/dev/null || true
        for m in /mnt/sys/firmware/efi/efivars /mnt/boot/efi /mnt/run /mnt/sys /mnt/proc /mnt/dev/pts /mnt/dev; do
            umount "$m" 2>/dev/null || true
        done
        mount -o remount,ro /mnt 2>/dev/null || true
        stop_all
        { [ "$OS" = debian ] && chroot /mnt perl -e 'syscall(shift, 0xfee1dead, 672274793, 0x45584543, 0)' "$NR_RB"; } ||
            kexec -e || true
    fi
    step "done: rebooting"
    [ "$RESUME" = 0 ] || cp /var/log/nori.log /mnt/var/log/nori.log 2>/dev/null || true
    umount -R /mnt 2>/dev/null || true
    # the rescue skips busybox's 2 s shutdown wait
    [ "$RESUME" = 0 ] || { stop_all; echo b > /proc/sysrq-trigger; }
    sync
    reboot
}

# --- On a running system: build a rescue in RAM (this kernel and its modules, Alpine's userland, the same network,
# login and host keys) and switch to it with kexec, or through GRUB, extlinux or Limine where kexec is off (Alpine).
q() { printf "'"; printf '%s' "$1" | sed "s/'/'\\\\''/g"; printf "'"; }
takeover() {
    [ "$(id -u)" = 0 ] || die "run it as root"
    [ -f "$0" ] || die "run it from a file: sh nori.sh ..."
    W=/var/tmp/nori B=/boot/nori KR=$(uname -r) FLAVOR= KX=1 KT=0
    S=$W/root
    G=; for d in /boot/grub /boot/grub2; do [ -f "$d/grub.cfg" ] && { G=$d; break; }; done
    X=; [ -n "$G" ] || for f in /boot/extlinux.conf /boot/extlinux/extlinux.conf; do [ -f "$f" ] && { X=$f; break; }; done
    L=; [ -n "$G$X" ] || for f in /boot/limine/limine.conf /boot/limine.conf /boot/EFI/BOOT/limine.conf /boot/efi/limine/limine.conf \
        /boot/efi/limine.conf /boot/efi/EFI/BOOT/limine.conf; do [ -f "$f" ] && { L=$f; break; }; done
    # Limine reads files from its own partition
    [ -z "$L" ] || B=$(df -P "$L" | awk 'NR == 2 {m = $6; sub(/\/$/, "", m); print m "/nori"}')
    unstage() { umount "$S/proc" 2>/dev/null || true; umount "$W" 2>/dev/null || true; rm -rf "$W"; }
    unstage; rm -rf "$B"
    mkdir -p "$W" && mount -t tmpfs -o mode=700 nori "$W" 2>/dev/null || true
    KI= MD=/lib/modules/$KR
    [ ! -f "$MD/modules.dep" ] || for f in "/boot/vmlinuz-$KR" "/boot/vmlinuz-${KR##*-}"; do
        [ -f "$f" ] && grep -qaF "$KR (" "$f" && { KI=$f; break; }; done
    [ -n "$KI" ] || FLAVOR=virt
    [ "$(cat /proc/sys/kernel/kexec_load_disabled 2>/dev/null || echo 1)" = 0 ] || KX=0
    # kexec-tools unless perl and kexec_file_load can do both jumps; always on arm64 (Debian's and Alpine's have none)
    { [ "$DARCH" = amd64 ] && [ -z "$FLAVOR" ] && command -v perl >/dev/null &&
        cat "/boot/config-$KR" "/boot/config-${KR##*-}" 2>/dev/null | grep -q '^CONFIG_KEXEC_FILE=y'; } || KT=1
    r=$(ip -4 route show default 2>/dev/null | head -n1); [ -n "$r" ] || r=$(ip -6 route show default 2>/dev/null | head -n1)
    D=$(echo "$r" | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
    [ -n "$D" ] && [ -e "/sys/class/net/$D/device" ] || die "the default route must leave by a real NIC (not a bridge, bond or VLAN)"
    via() { ip "$1" route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "via") {print $(i + 1); exit}}'; }
    MAC=$(cat "/sys/class/net/$D/address") MTU=$(cat "/sys/class/net/$D/mtu") V4=$(via -4) V6=$(via -6)
    A4=$(ip -4 addr show dev "$D" | awk '$1 == "inet" {printf "%s ", $2}')
    A6=$(ip -6 addr show dev "$D" | awk '$1 == "inet6" && / scope global/ && !/temporary/ {printf "%s ", $2}')
    NM= p=$(readlink -f "/sys/class/net/$D/device")   # the NIC's drivers, bus first
    while [ "${#p}" -gt 12 ]; do [ ! -e "$p/driver/module" ] || { m=$(readlink -f "$p/driver/module"); NM="${m##*/} $NM"; }; p=${p%/*}; done
    NS=$(awk '$1 == "nameserver" && $2 !~ /^(127\.|::1$)/ && !s[$2]++ {printf "%s ", $2}' /run/systemd/resolve/resolv.conf /etc/resolv.conf 2>/dev/null || true)
    # The SSH ports stay: all those sshd listens on beyond loopback, as ssh.socket has them when it starts sshd (sshd
    # then ignores sshd_config), else as sshd -T has them (sshd may be off the PATH, after su; OpenSSH 10.6 capitalizes
    # its keywords). This session's port joins them if something listens there (sshd -p) or nothing else is known;
    # a shell in tmux may carry an old one. --ssh-port replaces them on the new system; the rescue listens on both.
    PORTS=$( { if systemctl -q is-active ssh.socket; then systemctl show -p Listen --value ssh.socket | awk '$2 == "(Stream)"'
        else (PATH=$PATH:/usr/sbin:/sbin; sshd -T) | awk 'tolower($1) == "listenaddress" {print $2}'; fi; } 2>/dev/null |
        awk '$1 !~ /^(127\.|\[::1\])/ {p = $1; sub(/.*:/, "", p); if (p ~ /^[0-9]+$/ && !s[p]++) printf "%s ", p}' || true)
    _cp=${SSH_CONNECTION:-}; _cp=${_cp##* }; case $_cp in *[!$_num]*) _cp= ;; esac
    [ -z "$_cp" ] || case " $PORTS" in
        *" $_cp "*) ;;
        " ") PORTS=$_cp ;;
        *) cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | awk -v p=":$(printf %04X "$_cp")" \
            '$4 == "0A" && substr($2, length($2) - 4) == p {f = 1} END {exit !f}' && PORTS="$PORTS$_cp" || true ;;
    esac
    PORTS=${PORTS% }
    [ -n "$PORTS" ] || { PORTS=22; echo "nori: can't tell the SSH port, so 22 (else give --ssh-port)" >&2; }
    SSH_PORTS=${SSH_PORT:-$PORTS}
    RPORTS=$(printf '%s\n' $PORTS $SSH_PORTS | awk '!s[$0]++' | tr '\n' ' '); RPORTS=${RPORTS% }
    get() {
        if command -v curl >/dev/null; then curl -fsSL --retry 3 -o "$2" "$1"
        elif command -v wget >/dev/null; then wget -q -O "$2" "$1"; else die "install curl or wget first"; fi || die "could not fetch $1"
    }

    step "building the rescue system"
    mkdir -p "$S"
    trap unstage EXIT
    get "$ALPINE/releases/$ARCH/latest-releases.yaml" "$W/rel"
    R=$(awk '$1 == "-" {if (f == "alpine-minirootfs") print n, h; f = n = h = ""} $1 == "flavor:" {f = $2} $1 == "file:" {n = $2}
        $1 == "sha256:" {h = $2} END {if (f == "alpine-minirootfs") print n, h}' "$W/rel" | head -n1)
    [ -n "$R" ] || die "no Alpine minirootfs at $ALPINE"
    get "$ALPINE/releases/$ARCH/${R% *}" "$W/root.tgz"
    [ "$(sha256sum "$W/root.tgz" | cut -d' ' -f1)" = "${R#* }" ] || die "${R% *}: bad checksum"
    tar -xzf "$W/root.tgz" -C "$S"; rm -f "$W/root.tgz" "$W/rel"
    # kexec-tools for the jump here; with --alpine also for the jump to it, with the tools to install it
    RT=; [ "$KT" = 0 ] || RT=kexec-tools; [ "$OS" = debian ] || RT="kexec-tools $ATOOLS"
    printf '%s/main\n' "$ALPINE" > "$S/etc/apk/repositories"
    [ -z "$RT" ] || printf '%s/community\n' "$ALPINE" >> "$S/etc/apk/repositories"
    printf 'nameserver %s\n' ${NS:-1.1.1.1 8.8.8.8} > "$S/etc/resolv.conf"
    mount -t proc proc "$S/proc"
    chroot "$S" apk add -q --no-progress openssh-server kmod iproute2-minimal $RT || echo "nori: apk reported errors (checked below)" >&2
    mkdir -p "$S/lib/modules"
    if [ -n "$FLAVOR" ]; then
        chroot "$S" apk fetch -q --no-progress -o /tmp "linux-$FLAVOR" || die "could not fetch linux-$FLAVOR"
        mkdir -p "$W/k"; tar -xzf "$S/tmp/linux-$FLAVOR"-*.apk -C "$W/k" 2>/dev/null || true; rm -f "$S"/tmp/*.apk
        KI=$W/vmlinuz; mv "$W/k/boot/vmlinuz-$FLAVOR" "$KI" 2>/dev/null || die "linux-$FLAVOR has no kernel"
        MD=$(ls -d "$W"/k/lib/modules/* "$W"/k/usr/lib/modules/* 2>/dev/null | head -n1); KR=${MD##*/}; rm -f "$MD/vmlinuz"
        (cd "$MD/kernel" && rm -rf sound drivers/gpu drivers/media drivers/infiniband drivers/bluetooth net/bluetooth net/wireless drivers/net/wireless)
        mv "$MD" "$S/lib/modules/"
    else
        (cd "$MD" && awk -v w=" $(cut -d' ' -f1 /proc/modules | tr '\n' ' ') ext4 vfat af_packet loop efivarfs $([ "$BTRFS" = 0 ] || echo btrfs) " '
            {n = $1; sub(/:$/, "", n); sub(/.*\//, "", n); sub(/\.ko.*/, "", n); gsub(/-/, "_", n)}
            index(w, " " n " ") || $1 ~ /^kernel\/(crypto|lib|fs\/nls|arch\/[^\/]*\/crypto)\// {for (i = 1; i <= NF; i++) {sub(/:$/, "", $i); print $i}}' modules.dep
            ls modules.order modules.builtin modules.builtin.modinfo 2>/dev/null) | sort -u |
        while read -r f; do t=$S/lib/modules/$KR/$f; mkdir -p "${t%/*}"; cp "$MD/$f" "$t"; done
    fi
    chroot "$S" depmod -a "$KR"
    umount "$S/proc"
    chroot "$S" /bin/sh -c 'for c in sshd ip modprobe; do command -v $c >/dev/null || { echo "nori: the rescue lacks $c" >&2; exit 1; }; done' || exit 1

    printf '#!/bin/busybox sh\n/bin/busybox mount -t proc proc /proc\n/bin/busybox --install -s\nexec /bin/busybox init\n' > "$S/init"
    printf '::sysinit:/etc/rescue.rc\n::respawn:/usr/sbin/sshd -D\ntty1::respawn:/sbin/getty 38400 tty1\n%s::respawn:/sbin/getty -L 115200 %s vt100\n::ctrlaltdel:/sbin/reboot\n::shutdown:/bin/sync\n' "$TTY" "$TTY" > "$S/etc/inittab"
    printf "MAC='%s' MTU='%s' A4='%s' V4='%s' A6='%s' V6='%s' NM='%s' FSM='%s'\n" "$MAC" "$MTU" "$A4" "$V4" "$A6" "$V6" "$NM" \
        "$([ "$BTRFS" = 0 ] || echo btrfs)" > "$S/etc/rescue.net"
    cat > "$S/etc/rescue.rc" <<'RC'
#!/bin/sh
mount -t sysfs sysfs /sys; mount -t devtmpfs devtmpfs /dev 2>/dev/null
mkdir -p /dev/pts /dev/shm /run /tmp /var/empty; mount -t devpts devpts /dev/pts; mount -t tmpfs tmpfs /run
hostname -F /etc/hostname
. /etc/rescue.net
coldplug() { find /sys/devices -name modalias -exec cat {} + 2>/dev/null | sort -u | xargs -r modprobe -abq 2>/dev/null; }
nic() { for d in /sys/class/net/*; do [ "$(cat "$d/address")" != "$MAC" ] || D=${d##*/}; done; [ -n "$D" ]; }
modprobe -aq $NM ipv6 2>/dev/null       # the NIC first
D=; nic || {                            # else all drivers, and the MAC: 3 s, 0.5 s once a NIC is up
  coldplug; coldplug; t=30
  until nic; do [ "$(ls /sys/class/net | wc -l)" -lt 2 ] || [ $t -le 5 ] || t=5; t=$((t - 1)); [ $t -gt 0 ] || break; sleep 0.1; done
}
(coldplug; coldplug; modprobe -aq ext4 vfat $FSM) &   # the rest in the background
ip link set lo up
if [ -n "$D" ]; then
  ip link set "$D" mtu "$MTU" up
  for a in $A4; do ip addr add "$a" dev "$D"; done
  for a in $A6; do ip addr add "$a" dev "$D" nodad; done
  [ -z "$V4" ] || ip route add default via "$V4" dev "$D" onlink
  [ -z "$V6" ] || ip -6 route add default via "$V6" dev "$D" onlink
else
  for d in /sys/class/net/*; do d=${d##*/}; [ "$d" = lo ] || { ip link set "$d" up; udhcpc -b -q -i "$d" >/dev/null 2>&1 & }; done
fi
echo "nori: rescue up ($D $A4$A6); installing, see /var/log/nori.log" > /dev/console
sh /root/nori.sh --resume > /var/log/nori.log 2>&1 &
RC
    chmod 755 "$S/init" "$S/etc/rescue.rc"
    echo nori > "$S/etc/hostname"
    printf 'nori is installing %s: tail -f /var/log/nori.log\n' "$([ "$OS" = debian ] && echo Debian || echo Alpine)" > "$S/etc/motd"
    mkdir -p "$S/root/.ssh"; chmod 700 "$S/root/.ssh"
    [ -z "$SSH_KEY" ] || { printf '%s\n' "$SSH_KEY" > "$S/root/.ssh/authorized_keys"; chmod 600 "$S/root/.ssh/authorized_keys"; }
    cp -p /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_key.pub "$S/etc/ssh/" 2>/dev/null || true
    ls "$S"/etc/ssh/ssh_host_*_key >/dev/null 2>&1 || chroot "$S" ssh-keygen -q -t ed25519 -N '' -f /etc/ssh/ssh_host_ed25519_key
    # '*', not '!': sshd refuses keys for a locked account
    awk -F: -v OFS=: -v h="${PW_HASH:-*}" '$1 == "root" {$2 = h} 1' "$S/etc/shadow" > "$W/shadow" && cat "$W/shadow" > "$S/etc/shadow"
    rm -f "$W/shadow"
    [ -n "$PW_HASH" ] && _l=yes _w=yes || _l=prohibit-password _w=no
    { for p in $RPORTS; do printf 'Port %s\n' "$p"; done
      printf 'PermitRootLogin %s\nPasswordAuthentication %s\nKbdInteractiveAuthentication no\nSubsystem sftp internal-sftp\n' "$_l" "$_w"
    } > "$S/etc/ssh/sshd_config"
    rm -f "$S/dev/console"; mknod -m 600 "$S/dev/console" c 5 1
    cp "$0" "$S/root/nori.sh"
    for v in SSH_KEY PW_HASH SSH_PORT SSH_PORTS IFNAME NET_MODE TZ_NAME CN BTRFS SID ZRAM ZSWAP DISK USE_UEFI OS; do
        eval "_v=\${$v:-}"; printf '%s=%s\n' "$v" "$(q "$_v")"
    done > "$S/root/nori.env"

    _need=$(( $(du -sk "$S" | cut -f1) / 512 + 250 )) _have=$(awk '/^MemTotal/ {print int($2 / 1024)}' /proc/meminfo)
    [ "$_have" -ge "$_need" ] || die "the rescue and the install need about $_need MB of RAM, this machine has $_have"
    (cd "$S" && find . -path ./boot -prune -o -print |
        if command -v cpio >/dev/null; then cpio -o -H newc 2>/dev/null; else chroot "$S" /bin/busybox cpio -o -H newc; fi) |
        gzip -1 > "$W/initrd"
    CMD="rdinit=/init console=$TTY,115200 console=tty0 panic=10 quiet"   # tty0 last: the provider's web console
    [ "$KT" = 0 ] || CMD="$CMD kexec_load_disabled=0"   # Alpine's kernel: kexec on
    # the rescue's kexec-tools, run by its musl loader
    kx() { "$S/lib/ld-musl-$ARCH.so.1" --library-path "$S/lib:$S/usr/lib" "$(ls "$S/usr/sbin/kexec" "$S/sbin/kexec" 2>/dev/null | head -n1)" "$@"; }
    if [ "$KX" = 1 ]; then
        if [ "$KT" = 0 ]; then
            perl -e '$n = shift; open(K, "<", $ARGV[0]) && open(I, "<", $ARGV[1]) or die "$!\n";
                syscall($n, fileno(K), fileno(I), length($ARGV[2]) + 1, $ARGV[2], 0) == 0 or die "$!\n"' "$NR_KF" "$KI" "$W/initrd" "$CMD"
        else kx -l "$KI" --initrd="$W/initrd" --command-line="$CMD"; fi ||
            { KX=0; echo "nori: kexec could not load the rescue; going through the firmware" >&2; }
    fi
    if [ "$KX" = 0 ]; then   # the bootloader boots it once, no menu wait
        mkdir -p "$B"; cp "$KI" "$B/vmlinuz"; mv "$W/initrd" "$B/initrd"
        R=$(grub-mkrelpath "$B" 2>/dev/null || df -P "$B" | awk -v b="$B" 'NR == 2 {m = $6; sub(/\/$/, "", m); print substr(b, length(m) + 1)}')
        if [ -n "$G" ]; then
            f=$G/custom.cfg; grep -q custom.cfg "$G/grub.cfg" || f=$G/grub.cfg
            # once: GRUB clears the flag as it boots the entry
            if grub-editenv "$B/env" set nori=1 2>/dev/null; then
                printf 'search --no-floppy --file --set=nori_d %s/env\nload_env -f ($nori_d)%s/env nori\nif [ "$nori" = 1 ]; then set nori=0; save_env -f ($nori_d)%s/env nori; set timeout=0; set default=nori; fi\n' "$R" "$R" "$R"
            else printf 'set timeout=0\nset default=nori\n'; fi >> "$f"
            printf 'menuentry nori --id nori {\n\tsearch --no-floppy --file --set=root %s/vmlinuz\n\tlinux %s/vmlinuz %s\n\tinitrd %s/initrd\n}\n' "$R" "$R" "$CMD" "$R" >> "$f"
        elif [ -n "$L" ]; then   # first entry, no wait (Limine has no one-time boot)
            awk -v e="/nori\n    protocol: linux\n    path: boot():$R/vmlinuz\n    module_path: boot():$R/initrd\n    cmdline: $CMD\n" '
                NR == 1 {print "timeout: 0"} /^(timeout|default_entry):/ {next} !d && /^\// {print e; d = 1} {print}
                END {if (!d) print e}' "$L" > "$W/l" && cat "$W/l" > "$L"
        elif [ -n "$X" ]; then
            printf 'LABEL nori\n  LINUX %s/vmlinuz\n  INITRD %s/initrd\n  APPEND %s\n' "$R" "$R" "$CMD" >> "$X"
            extlinux --once=nori "${X%/*}" >/dev/null 2>&1 || sed -i 's/^DEFAULT .*/DEFAULT nori/' "$X"
        else
            rm -rf "$B"; die "no kexec, GRUB, extlinux or Limine to boot the rescue with"
        fi
    fi
    trap - EXIT
    [ "$RPORTS" = "$SSH_PORTS" ] && step "SSH port: $SSH_PORTS" || step "SSH port: $SSH_PORTS on the new system, $RPORTS on the rescue"
    step "switching to the rescue: ssh in again in a few seconds and tail -f /var/log/nori.log"
    stop_all
    [ "$KX" = 0 ] || if [ "$KT" = 0 ]; then perl -e 'syscall(shift, 0xfee1dead, 672274793, 0x45584543, 0)' "$NR_RB"; else kx -e; fi || true
    unstage
    echo b > /proc/sysrq-trigger || reboot -f
}

case $(awk '$2 == "/" {t = $3} END {print t}' /proc/mounts) in
    rootfs|tmpfs|ramfs|overlay|squashfs|aufs|iso9660|nfs|nfs4) LIVE=1 ;;
    *) LIVE=0 ;;
esac
[ "$LIVE" = 0 ] || [ "$OS" = debian ] || command -v apk >/dev/null || die "--alpine: from a live system, an Alpine one only"
detect_disk
[ "$LIVE" = 1 ] || takeover
if [ "$RESUME" = 1 ]; then
    trap '[ $? = 0 ] || echo "nori: FAILED, see /var/log/nori.log; sh /root/nori.sh --resume tries again" > /dev/console' EXIT
    i=0; until [ -b "$DISK" ]; do i=$((i + 1)); [ $i -le 100 ] || die "no $DISK"; sleep 0.1; done
fi
step "installing to $DISK"
if [ "$OS" = alpine ]; then
    # the packages download while the disk is prepared
    AI=/tmp/nori-apk; rm -rf "$AI"; mkdir -p "$AI"; set_alpine_pkgs
    apk_fetch > "$AI.log" 2>&1 & APID=$!
else
    # the rescue fetches the index while the tools install
    I=/tmp/nori-index IPID=
    [ "$RESUME" = 0 ] || { rm -rf "$I"; mkdir -p "$I"; { wget -q -O "$I/InRelease" "$MIRROR/dists/$SUITE/InRelease" &&
        wget -q -O "$I/P.xz" "$MIRROR/dists/$SUITE/main/binary-$DARCH/Packages.xz"; } >/dev/null 2>&1 & IPID=$!; }
    # --sid: sid's index too, for its kernel
    SI=/tmp/nori-sid SPID= KOV=
    [ "$SID" = 0 ] || { rm -rf "$SI"; mkdir -p "$SI"; sid_index > /dev/null 2>&1 & SPID=$!; }
fi
prepare_host
[ "$USE_STATIC" = 1 ] && detect_network || true
[ -z "$IFNAME" ] || nic_mac || die "--ifname: no network card with a default route"
step "partitioning $DISK"; partition_and_mount
if [ "$OS" = alpine ]; then
    step "installing Alpine"; bootstrap_alpine
    step "configuring"
    configure_system
    configure_ssh
    configure_network_alpine
    configure_time
    configure_alpine
    bootloader_alpine
else
    step "debootstrap"; set_target_pkgs; bootstrap_debian
    configure_apt
    step "installing packages"; install_packages
    step "configuring"
    configure_system
    configure_ssh
    configure_network
    configure_time
    configure_swap
    build_initramfs & IRPID=$!
    configure_bootloader
fi
cleanup
start_new_system
