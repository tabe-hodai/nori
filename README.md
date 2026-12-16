# nori.sh

Minimal Debian 13 (trixie) reinstall in one command.

- Fast and small: about 47 s from the command to SSH on the new Debian, 269 MB on disk (1 vCPU, 1 GB VPS); the new system boots in under 5 s
- Runs on a live Debian or Alpine, no console needed: a rescue system in RAM does the install and the new system starts with kexec
- Static IPv4/IPv6 network by default, or DHCP, via systemd-networkd
- UEFI (GPT) or BIOS (MBR), detected automatically
- BBR + FQ congestion control, NTP time sync, C.UTF-8 locale
- Common tools included: nano, vim, curl, wget, zip, unzip, jq, bc, tmux, mtr, nc, tree, patch, whois, tcpdump, iperf3, rg, sqlite3, xxd, column, uuidgen, inotifywait, dmidecode

## Requirements

Debian 9+, Alpine 3.6+, Ubuntu 22.04+, or a rescue/live system.

## Usage

```bash
curl -LO cdn.jsdelivr.net/gh/tabe-hodai/nori/nori.sh && sh nori.sh
```

Options: `--alpine` (Alpine instead, below) `--ssh-key KEY` `--password PASS` `--ssh-port PORT` (default: current) `--ifname NAME` (NIC name, e.g. `eth0`; default: auto) `--net dhcp|static` (default static) `--tz ZONE` (default: the IP's zone, else UTC) `--cn` (China mirrors). Given neither a key nor a password, nori asks for both.

nori moves the machine into a rescue system in RAM and installs from there: ssh in again a few seconds later and `tail -f /var/log/nori.log` to watch. The login and host key stay the same.

## Alpine

`sh nori.sh --alpine` installs the latest Alpine stable instead, with its newest kernel and the same tools: about 13 s from the command to SSH on the new system, 125 MB on disk.
