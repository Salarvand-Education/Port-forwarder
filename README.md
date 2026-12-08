## Port Forwarder

Forward ports on your server with Xray's tunnel (dokodemo-door) inbound.
Interactive menu for daily use, plus scriptable commands for automation.

## Installation

```bash
bash <(curl -s https://raw.githubusercontent.com/Salarvand-Education/Port-forwarder/main/install.sh)
```

The script opens a menu. Option 1 installs the Xray core if it is not already installed.

Requirements: bash 4+, `jq`, `curl` (core install only), root for config changes.

## Features

- **Install / update / uninstall the Xray core** from the official installer.
- **Add, edit, copy, remove forwards** - each forward is a Xray tunnel inbound with its own name (tag).
- **Port ranges** - forward `1000-1010` or `80,443,8000-8010` with a single command. Xray listens on the whole range from one inbound (`"port": "1000-1010"`), which keeps memory and listener count low.
- **TCP / UDP / both** per forward.
- **Safe config edits** - the config is written atomically, validated with `xray run -test` before being applied, and backed up automatically. The service is restarted only when something changed, and rolled back automatically if it fails to start.
- **Port conflict detection** - refuses listen ports already used by another inbound or by another process on the machine.
- **Backups** - list and restore previous configs, export/import JSON.
- **Interactive menu** with colored output, plus a full command-line interface for scripting.
- **Dry run** - `--dry-run` shows the resulting config without changing anything.

## Menu

```
  1) Install / update Xray core      7) Remove all forwards
  2) Uninstall Xray core             8) Forward a port range
  3) Add a forward                   9) Copy a forward
  4) Edit a forward                 10) Backups: list / restore
  5) Remove a forward               11) Export config
  6) List forwards                  12) Service status / restart
  0) Exit
```

## Command line

Every menu action is also a command, so the tool can be scripted:

```bash
# add a forward: listen on 8080, send to 10.0.0.5:80 (TCP)
install.sh add --name web --dest 10.0.0.5 --dport 80 --port 8080 --network tcp

# forward a range, keeping the same port number on the destination
install.sh range --ports 1000-1010 --dest 10.0.0.5

# forward a range to one fixed destination port (single inbound)
install.sh range --ports 8000-8010 --dest 10.0.0.5 --dport 80

install.sh list                 # table of forwards
install.sh list --json          # machine-readable
install.sh edit --name web --dport 8080
install.sh copy --from web --name web2 --port 8081
install.sh remove --name web
install.sh remove-all

install.sh backup               # manual backup
install.sh backups              # list backups
install.sh restore              # restore the latest backup
install.sh export my-config.json
install.sh import my-config.json

install.sh status               # service + xray version + backups
install.sh restart
install.sh test                 # validate the config

install.sh --dry-run add --name t --dest 1.2.3.4 --dport 80 --port 9090
install.sh --help
```

Run the script as root (or with `sudo`) for anything that changes the config.

## Where things live

| What | Path |
|------|------|
| Xray config | `/usr/local/etc/xray/config.json` (override with `--config` or `$XRAY_CONFIG`) |
| Backups | `/usr/local/etc/xray/backups/` (newest 50 kept) |
| Service | `xray.service` (systemd) |

Each forward looks like this in the config:

```json
{
  "listen": null,
  "port": "1000-1010",
  "protocol": "dokodemo-door",
  "settings": {
    "address": "10.0.0.5",
    "port": 1000,
    "network": "tcp,udp",
    "followRedirect": false
  },
  "tag": "web"
}
```

Note: Xray warns that listening on close to a thousand ports can make the
core unstable. For very large ranges, prefer iptables/nftables DNAT
redirection instead.
