# ansible-server-bootstrap

[![CI](https://github.com/amiwrpremium/ansible-server-bootstrap/actions/workflows/ci.yml/badge.svg)](https://github.com/amiwrpremium/ansible-server-bootstrap/actions/workflows/ci.yml)
[![Release](https://github.com/amiwrpremium/ansible-server-bootstrap/actions/workflows/release.yml/badge.svg)](https://github.com/amiwrpremium/ansible-server-bootstrap/actions/workflows/release.yml)
[![Codacy Badge](https://app.codacy.com/project/badge/Grade/b06f39bab2b6443192dc03fde0ca53cc)](https://app.codacy.com/gh/amiwrpremium/ansible-server-bootstrap/dashboard?utm_source=gh&utm_medium=referral&utm_content=&utm_campaign=Badge_grade)
[![Latest Release](https://img.shields.io/github/v/release/amiwrpremium/ansible-server-bootstrap)](https://github.com/amiwrpremium/ansible-server-bootstrap/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Ubuntu](https://img.shields.io/badge/Ubuntu-24.04+-orange.svg)](https://ubuntu.com/)
[![ansible-core](https://img.shields.io/badge/ansible--core-2.21-red.svg)](https://docs.ansible.com/)
[![Conventional Commits](https://img.shields.io/badge/Conventional%20Commits-1.0.0-yellow.svg)](https://conventionalcommits.org)
[![Keep a Changelog](https://img.shields.io/badge/Changelog-Keep%20a%20Changelog-blueviolet)](https://keepachangelog.com/en/1.1.0/)
[![Hardened with Lynis](https://img.shields.io/badge/Hardened%20with-Lynis-blue)](https://cisofy.com/lynis/)

Ansible playbook for provisioning and hardening a fresh Ubuntu 24.04+ VPS. One command to go from a bare server to a fully configured, secured, production-ready machine.

## TL;DR

```bash
# Install the pinned toolchain (needs uv)
make setup

# Copy and edit config files
cp inventory/example.hosts.yml inventory/hosts.yml    # set your server IP
cp group_vars/example.all.yml group_vars/all.yml      # set your SSH public key

# First run (fresh server, port 22, password auth)
make bootstrap

# All future runs (admin user, port 2222, key auth)
make run

# Server bootstrapped by an older, root-based release? Once:
make migrate

# Run a single role
make security

# Create a new sudo user
make create-user
```

## Disclaimer

This software is provided "as is", without warranty of any kind. Use at your own risk. The author is not responsible for any damages, data loss, security breaches, or other issues that may arise from using this software.

## Threat Model

This playbook hardens an Ubuntu 24.04+ VPS against common, opportunistic attack vectors. Know what it does and doesn't cover before you rely on it.

It operates on a key-only access model — user accounts are password-locked, sudo is NOPASSWD, and no password is ever checked for SSH or privilege escalation. SSH and OS hardening are delegated to the [dev-sec hardening collection](https://github.com/dev-sec/ansible-collection-hardening), which also configures PAM `pwquality` and installs `auditd`; since access is key-only, the password policies are a safety net rather than a primary control.

**It helps against:**

- Automated SSH brute-force attempts (port 2222, key-only auth, fail2ban + recidive escalation)
- Basic port/service scanning (UFW default deny-in, limited allowed ports)
- Script-kiddie probing for default credentials and known misconfigurations
- Unpatched CVEs in system packages (unattended-upgrades runs daily)
- Common kernel-level exploit primitives (ASLR, rp_filter, module blacklist, `/dev/shm` hardening, disabled core dumps for SUID)
- Log tampering after compromise (when `remote_syslog_host` is configured — logs are pushed off-host)

**It does not protect against:**

- Targeted attacks by a capable adversary
- Insider threats — anyone in `ssh_public_keys` has full root (via the admin user's passwordless sudo)
- Physical access to the server (console, disk extraction, cold boot)
- Supply-chain compromise (malicious Ansible collection, apt repo, or GitHub Action pinned here)
- Zero-day exploits in installed services (SSH, Docker, node_exporter, etc.)
- Compromise of the Ansible control machine — the operator's laptop holds the private key
- Application-level vulnerabilities in anything you deploy *on top* (web apps, Docker workloads, custom daemons)
- Data-at-rest encryption — no full-disk encryption is configured

**What's still on you:**

- Use ed25519 (or stronger) SSH keys and protect your private key
- Keep your control machine patched
- Back up your data — this playbook does not handle backups
- Review `make audit` output periodically and act on the findings
- Monitor your logs (remote forwarding only helps if someone reads them)
- Rotate admin keys when team members leave

## What This Does

### Base (`roles/base`)

- Sets hostname (kept across reboots on cloud images: cloud-init's `preserve_hostname`), timezone, and locale (`en_US.UTF-8`)
- Upgrades installed packages on every run (`base_apt_upgrade`: `safe` by default, never removes packages) with autoremove and autoclean
- Installs essential packages: `htop`, `tmux`, `vim`, `jq`, `curl`, `wget`, `unzip`, `ncdu`, `tree`, `net-tools`, `dnsutils`, `iotop`, `sysstat`, `logrotate`, and more
- Manages a 1G swap file (swappiness 10) that heals itself after an interrupted run and is resized when `swap_size` changes
- Configures journald log limits (500M total, 50M per file) via a drop-in
- Enables NTP time sync via `systemd-timesyncd`
- Raises the file descriptor soft limit to 65535 for logins and services (configurable, validated between 1024-1048576) via drop-ins
- Purges snapd and pins it out of apt (`base_remove_snapd`)
- Configures bash history: 10k entries, timestamps, deduplication, immediate append
- Disables noisy Ubuntu MOTD scripts (Ubuntu Pro ads, ESM nags, release upgrade prompts)
- Removes `snapd` completely
- Creates `/etc/apt/keyrings` directory for GPG keys

### Security (`roles/security`)

> **SSH and OS hardening are delegated to the [dev-sec hardening collection](https://github.com/dev-sec/ansible-collection-hardening)** (`ssh_hardening` + `os_hardening`) — battle-tested, CIS-informed, and maintained upstream. This adds **PAM `pwquality`** and **`auditd`** on top of what the role used to do. The role keeps ownership of everything below the SSH/kernel lines (UFW, fail2ban, BBR, unattended-upgrades, needrestart, Lynis, remote syslog) and the anti-lockout sequencing.

- **Lockout-safe SSH cutover** (via the `ssh_access` helper role):
  - The firewall admits the new SSH port *before* sshd moves to it
  - An on-host guard (a transient systemd timer) restores the previous `sshd_config` and reopens the old port unless the run proves access on the new endpoint within 10 minutes, whatever happens to the control machine
  - The connection follows sshd: after each change the play reconnects as `admin_user` on the new port and proves a fresh key-only login plus passwordless `sudo` (four gates: after the admin user exists, after sshd restarts, after UFW is enabled, at the end of the run)
  - Root's password is locked only after access is proven
- **SSH hardening** (via dev-sec `ssh_hardening`):
  - Moves SSH to port 2222 (configurable)
  - Key-only authentication, password auth disabled
  - Modern ciphers, MACs, and key-exchange algorithms (dev-sec's regularly-updated allow-list)
  - Disables agent forwarding, TCP forwarding, X11 forwarding, tunneling
  - Login grace time: 30 seconds; max auth tries via `ssh_max_auth_tries` (default 3)
  - Client alive interval: 300 seconds (idle sessions dropped)
  - Serves an unauthorized-access warning banner
  - **Disables root SSH entirely** (`PermitRootLogin no`) — you log in as the non-root `admin_user`; the root password is also locked (break-glass via the provider console)
  - Restricts SSH login to the `sudo` group (where the admin user lives) via `AllowGroups`
- **UFW firewall**:
  - Default deny incoming, allow outgoing
  - Rate-limited SSH on the configured port (complements fail2ban)
  - Additional allow rules via `ufw_allow_ports` (e.g., HTTP/HTTPS for web hosts)
- **Fail2ban**:
  - SSH jail enabled with configurable ban time (default: 1 hour), find time (10 min), and max retries (3)
  - Recidive jail enabled by default: escalates to a 1-week ban after 5 bans within 24 hours
  - Uses UFW as the ban action
- **Kernel & OS hardening** (via dev-sec `os_hardening`: sysctls, `/dev/shm`, module blacklist, `login.defs`, PAM `pwquality`, `auditd`, umask/SUID):
  - IP forwarding enabled (required for Docker)
  - Disables source routing, ICMP redirects, send redirects
  - Enables SYN cookies, martian logging, broadcast ICMP ignore
  - Enables reverse path filtering
  - Disables core dumps for SUID binaries
  - Full ASLR (randomize_va_space = 2)
  - Restricts dmesg and kernel pointer access
  - Protects hardlinks and symlinks
- **apport disabled**: Ubuntu's crash reporter resets `fs.suid_dumpable` to 2 at every boot, which would undo the hardening after a reboot (CIS also recommends turning automatic error reporting off on servers)
- **TCP BBR**: Enables Google's BBR congestion control algorithm with `fq` queueing discipline for better network throughput
- **Shared memory hardening**: Mounts `/dev/shm` with `noexec,nosuid,nodev`
- **Kernel module blacklist**: Disables unused filesystem modules (`cramfs`, `freevxfs`, `jffs2`, `hfs`, `hfsplus`, `udf`) and network protocols (`dccp`, `sctp`, `rds`, `tipc`)
- **Unattended upgrades**: Daily security and standard updates, auto-removes unused kernels and dependencies, configurable email notifications and auto-reboot
- **Needrestart**: Automatically restarts services after package updates
- **Reboot check**: Warns at the end of each run if a reboot is pending (e.g., after kernel updates)
- **Lynis**: Installs [Lynis](https://cisofy.com/lynis/) for on-demand security auditing (run via `make audit`)
- **Remote syslog forwarding** (optional): Forwards `auth.*`, `authpriv.*`, `kern.*` to a remote collector when `remote_syslog_host` is set

### Docker (`roles/docker`)

- Removes conflicting packages (`docker.io`, `podman-docker`, etc.)
- Installs Docker CE, CLI, containerd, buildx, and compose plugin from the official Docker repository, added as a deb822 source for the host's architecture (amd64 or arm64) with a **checksum-pinned signing key** (`docker_apt_key_checksum`)
- Configures Docker daemon (`docker_daemon_options`, validated with `dockerd --validate` before it is written):
  - JSON file log driver with rotation (10MB max, 3 files)
  - `overlay2` storage driver
  - Live restore enabled (containers survive daemon restarts)

> **Published container ports bypass UFW.** Docker inserts its own iptables rules ahead of UFW's, so `docker run -p 8080:80 ...` is reachable from the internet even though UFW denies incoming traffic. Publish only what you mean to expose: bind to localhost explicitly (`-p 127.0.0.1:8080:80`), or set `docker_default_bind_ip: "127.0.0.1"` so a bare `-p` binds to localhost and public ports need an explicit `-p 0.0.0.0:80:80`.

### Tools (`roles/tools`)

- Installs Git; optional system-wide settings for every user via `tools_git_system_config` (written to `/etc/gitconfig`)
- Installs GitHub CLI (`gh`) from GitHub's apt repository (deb822 source, checksum-pinned key `tools_gh_apt_key_checksum`); `tools_gh_enabled: false` skips it

### Monitoring (`roles/monitoring`)

- Installs Prometheus node_exporter v1.11.1 (configurable; changing the version upgrades it), checksum-verified
- Runs as a dedicated `node_exporter` system user
- Listens on `127.0.0.1:9100` (localhost only, not exposed to the internet)
- Enables the systemd collector (configurable)
- Hardened systemd service: `NoNewPrivileges`, `ProtectHome`, `ProtectSystem=strict`

## Prerequisites

- A fresh Ubuntu 24.04+ VPS with initial SSH access (root or a sudo user — whatever your provider gives)
- [`uv`](https://docs.astral.sh/uv/) and `make` on your local machine (Ansible itself is installed for you)
- An SSH key pair (ed25519 recommended)

### Install uv

You don't install Ansible globally. `make setup` builds a project-local virtualenv (`.venv`, Python 3.13) from `uv.lock`, so you run exactly the `ansible-core`, `ansible-lint` and collection versions that CI tested. See the [uv installation guide](https://docs.astral.sh/uv/getting-started/installation/) for other options.

```bash
# macOS
brew install uv

# Linux / macOS (official installer)
curl -LsSf https://astral.sh/uv/install.sh | sh
```

Every `make` target runs its tools through `uv run --locked`. To use tools from your `PATH` instead, pass `RUN=` (e.g. `make lint RUN=`).

## Quick Start

### Step 1: Clone the repo

```bash
git clone https://github.com/amiwrpremium/ansible-server-bootstrap.git
cd ansible-server-bootstrap
```

### Step 2: Set up the toolchain

```bash
make setup
```

This creates `.venv` from `uv.lock`, installs the exact collection versions pinned in `requirements.yml` (`ansible.posix`, `community.general`, `devsec.hardening` and their dependencies) into `.ansible/collections`, and enables the commit-message hook. Re-run it after pulling changes; it only reinstalls what changed. (`make install` still works as an alias.)

### Step 3: Copy the example config files

```bash
cp inventory/example.hosts.yml inventory/hosts.yml
cp group_vars/example.all.yml group_vars/all.yml
```

These files are gitignored so your credentials are never committed.

### Step 4: Configure your server IP

Edit `inventory/hosts.yml` and set your server's IP address:

```yaml
all:
  hosts:
    vps:
      ansible_host: "203.0.113.50"    # <-- your server IP
      ansible_user: ubuntu
      ansible_ssh_private_key_file: ~/.ssh/id_ed25519
      ansible_port: 2222
```

> **Note:** The inventory uses port 2222 because that's what the server will use after the playbook runs. For the first run, `make bootstrap` automatically overrides this to port 22.

### Step 5: Configure your SSH public keys

Edit `group_vars/all.yml` and set at least one SSH public key. This is a list — add an entry per admin who should have root access:

```yaml
ssh_public_keys:
  - "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA... alice@example.com"
  - "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA... bob@example.com"
```

To get your public key:

```bash
cat ~/.ssh/id_ed25519.pub
```

If you don't have an SSH key yet:

```bash
ssh-keygen -t ed25519 -C "your-email@example.com"
```

### Step 6: Install sshpass (password bootstrap only)

If your provider gives you a **password** for the first login, `make bootstrap` uses `--ask-pass`, which requires [`sshpass`](https://sourceforge.net/projects/sshpass/) on your local machine (not needed if the provider installed your key):

```bash
# macOS
brew install hudochenkov/sshpass/sshpass

# Ubuntu/Debian
sudo apt install sshpass
```

### Step 7: Bootstrap the server (first run only)

The first time you run the playbook, your server is still on the default SSH port (22) and may require a password. Use:

```bash
make bootstrap
```

This connects as the provider's initial user (root by default) with `--ask-pass` on port 22. It will:

- Run preflight checks on your machine (config, keys, connection variables) before touching the server
- Prompt you for the initial user's password
- Create (or adopt) the non-root `admin_user` (default `ubuntu`) with your key + passwordless sudo, then **switch the connection to it**
- Configure everything, move SSH to port 2222 inside the lockout guard, disable password auth, and **disable root SSH**
- Follow sshd to `admin_user@2222` and prove access before locking root's password

Variants:

```bash
make bootstrap ASK_PASS=                                   # provider installed your key for root
make bootstrap BOOTSTRAP_USER=ubuntu ASK_PASS= BECOME=--ask-become-pass   # cloud image: sudo user, key login
make bootstrap BOOTSTRAP_PORT=2200                         # provider's sshd is not on 22
```

> **Never pass `-e ansible_user=...` or `-e ansible_port=...`.** Extra vars outrank everything, so the play could not follow sshd to its new port and user and would lose the server mid-run. Preflight refuses them; `make bootstrap` passes `bootstrap_user`/`bootstrap_port` instead.

### Upgrading a server bootstrapped by an older release

Releases before the admin-user model logged in as `root` on `ssh_port` with your key. Set `admin_user` in `group_vars/all.yml`, set `ansible_user: <admin_user>` in `inventory/hosts.yml`, then run once:

```bash
make migrate
```

This starts as `root` on the inventory port, creates the admin user, switches to it, and only then disables root SSH. `make run` and `make security` refuse an inventory that still says `ansible_user: root`.

### Step 8: Subsequent runs

For all future runs (the server is now on port 2222, key auth, as `admin_user`):

```bash
make run
```

### Step 9: Verify connectivity

```bash
ssh -p 2222 ubuntu@YOUR_SERVER_IP
```

## Post-Bootstrap Verification

After your first `make bootstrap`, run through this checklist to confirm the server is in the expected state. Most of it is automated via `make healthcheck`; a few items need a human at a workstation.

### 1. Run the automated health check

```bash
make healthcheck
```

All asserts should pass. If any fail, fix the flagged issue before relying on the server.

### 2. Confirm you can still SSH in

From your workstation:

```bash
ssh -p 2222 ubuntu@YOUR_SERVER_IP
```

Should log you in without prompting for a password.

### 3. Confirm password auth is actually disabled

```bash
ssh -o PasswordAuthentication=yes -o PreferredAuthentications=password -p 2222 ubuntu@YOUR_SERVER_IP
```

Should reject with `Permission denied (publickey)`. If it prompts for a password, `PasswordAuthentication no` didn't take — stop and fix before relying on the server.

### 4. Confirm the old port is closed

```bash
nc -zv YOUR_SERVER_IP 22
```

Should fail to connect or time out. sshd should only be listening on the new port.

### 5. If you added a non-sudo user, confirm AllowGroups blocks them

If you created a user outside of `create-user.yml` and didn't add them to `sudo`, SSH as them:

```bash
ssh -p 2222 someuser@YOUR_SERVER_IP
```

Should reject. `/var/log/auth.log` on the server shows `not allowed because none of user's groups are listed in AllowGroups`.

### 6. Quick on-server sanity check

SSH in and run:

```bash
sudo ufw status verbose                       # Status: active, deny (incoming)
sudo fail2ban-client status                   # Jail list: sshd, recidive
systemctl is-active unattended-upgrades       # active
```

### 7. (Optional) Baseline hardening score

```bash
make audit
```

Lynis prints a Hardening index. Save the number — future runs let you trend it.

## Creating Additional Users

The primary admin user (`admin_user`, default `ubuntu`) is created automatically during bootstrap. Use `create-user.yml` to add *more* sudo users later.

The `create-user.yml` playbook creates a new sudo user with SSH key authentication and passwordless sudo.

### Interactive mode (prompts for input)

```bash
make create-user
```

You will be prompted for:

1. **Username** - the new user's login name
2. **SSH public key** - the user's public key for authentication
3. **Shell** - defaults to `/bin/bash`, can be changed to `/bin/zsh` etc.

### Non-interactive mode (pass parameters on CLI)

```bash
ansible-playbook create-user.yml \
  -e "username=deploy" \
  -e "user_ssh_public_key='ssh-ed25519 AAAA...'" \
  -e "user_shell=/bin/bash"
```

### What it does

It runs the same validation and recipe as the admin user (`roles/admin_user/tasks/account.yml`):

- Refuses invalid or system-reserved names, refuses to adopt an existing system account (UID below 1000), and validates the key format
- Creates the user with a home directory and adds them to the `sudo` group
- Sets the password and account to never expire (dev-sec's `PASS_MAX_DAYS 60` would otherwise lock key-only users out of `sudo` after 60 days)
- Configures passwordless sudo via `/etc/sudoers.d/` (validated with `visudo`)
- Adds their SSH public key to `~/.ssh/authorized_keys`, keeping any other keys

### Connect as the new user

```bash
ssh -p 2222 deploy@YOUR_SERVER_IP
```

## Managing Admin Keys

SSH access (as `admin_user`, with passwordless sudo) is controlled by `ssh_public_keys` in `group_vars/all.yml`. Each key is a separate admin. The key Ansible itself logs in with (`ansible_ssh_private_key_file`) must stay in the list: preflight refuses a run that would revoke it.

### Add an admin

```yaml
ssh_public_keys:
  - "ssh-ed25519 AAAA... alice@example.com"
  - "ssh-ed25519 AAAA... bob@example.com"   # <-- new admin
```

```bash
make run
```

### Revoke an admin

Remove the line, then rerun. The playbook will remove the key from the admin user's `~/.ssh/authorized_keys`:

```yaml
ssh_public_keys:
  - "ssh-ed25519 AAAA... alice@example.com"
  # bob removed
```

```bash
make run
```

This revocation only works because `ssh_authorized_keys_exclusive` defaults to `true` — the playbook treats `ssh_public_keys` as the complete authoritative list. Any key present on the server but not in the list gets removed on each run, including keys added manually via `ssh-copy-id`.

### Preserving ad-hoc keys

If you need to keep keys that aren't managed by the playbook (e.g., emergency access), set:

```yaml
ssh_authorized_keys_exclusive: false
```

In that mode, the playbook only adds keys; it never removes them. You'll have to revoke keys manually.

## Configuration Reference

All variables are in `group_vars/all.yml` (start from `group_vars/example.all.yml`, which sets every one of them).

| Variable | Default | Description |
|----------|---------|-------------|
| `ssh_port` | `2222` | SSH listen port |
| `admin_user` | `ubuntu` | Non-root sudo user you log in as after bootstrap (created or adopted; root SSH is then disabled) |
| `admin_user_shell` | `/bin/bash` | Login shell for the admin user |
| `ssh_public_keys` | `["CHANGE_ME"]` | List of SSH public keys authorized for the admin user (required, at least one) |
| `ssh_authorized_keys_exclusive` | `true` | When `true`, any keys in the admin user's `authorized_keys` not in `ssh_public_keys` are removed on each run. Set `false` to preserve ad-hoc keys. |
| `hostname` | `server` | Server hostname |
| `timezone` | `UTC` | Server timezone |
| `system_locale` | `en_US.UTF-8` | System locale |
| `nofile_limit` | `65535` | Soft limit for open file descriptors (1024-1048576), for login sessions and services; the hard limit is never lowered below 524288 |
| `swap_size` | `1G` | Swap file size; changing it resizes the file on the next run |
| `base_swap_enabled` | `true` | Manage a swap file; `false` removes it (skipped in containers) |
| `base_swap_file` | `/swapfile` | Swap file path |
| `base_apt_upgrade` | `safe` | Package upgrades on every run: `safe` (never removes packages), `dist`, or `none` |
| `base_remove_snapd` | `true` | Purge snapd and pin it out of apt |
| `swap_swappiness` | `10` | Swap aggressiveness (0-100, lower = less swap) |
| `ssh_max_auth_tries` | `3` | Max SSH authentication attempts |
| `ssh_allow_groups` | `["sudo", "root"]` | Groups allowed to SSH in. Must include `sudo` (the admin user's group); empty list disables the restriction. |
| `security_permit_root_login` | `"no"` | sshd `PermitRootLogin`. Keep `no`; `prohibit-password` re-enables root key logins. |
| `ssh_access_guard_timeout` | `600` | Seconds the on-host lockout guard waits for the run to prove access before restoring the previous `sshd_config` |
| `ufw_allow_ports` | `[]` | Additional UFW allow rules. List of `{port, proto, from}` dicts; `proto` defaults to `tcp`, `from` (source IP/CIDR) to any. |
| `ufw_ssh_allow_from` | `[]` | Trusted source IPs/CIDRs allowed to reach SSH without rate limiting (e.g. control machine, office). Bypasses the `ufw limit` rule and is never banned by fail2ban. |
| `fail2ban_bantime` | `3600` | Ban duration in seconds (1 hour) |
| `fail2ban_findtime` | `600` | Time window for counting failures (10 min) |
| `fail2ban_maxretry` | `3` | Max failures before ban |
| `fail2ban_recidive_enabled` | `true` | Enable the `[recidive]` jail that escalates bans for repeat offenders |
| `fail2ban_recidive_bantime` | `604800` | Recidive ban duration in seconds (1 week) |
| `fail2ban_recidive_findtime` | `86400` | Recidive lookback window in seconds (1 day) |
| `fail2ban_recidive_maxretry` | `5` | Previous bans within `findtime` that trigger recidive escalation |
| `docker_daemon_options` | log rotation, overlay2, live-restore | Contents of `/etc/docker/daemon.json` |
| `docker_default_bind_ip` | `""` | Default bind address for published ports; `"127.0.0.1"` keeps a bare `-p` off the internet (see the Docker section) |
| `docker_apt_key_checksum` | pinned `sha256:` | Checksum of Docker's apt signing key; a rotated key fails the run until updated |
| `tools_gh_enabled` | `true` | Install the GitHub CLI |
| `tools_git_system_config` | `{}` | System-wide git settings, e.g. `{init.defaultBranch: main}` |
| `node_exporter_version` | `1.11.1` | Prometheus node_exporter version |
| `node_exporter_listen_address` | `127.0.0.1:9100` | node_exporter listen address |
| `monitoring_node_exporter_collectors_enabled` | `["systemd"]` | Extra collectors to enable |
| `monitoring_node_exporter_collectors_disabled` | `[]` | Default collectors to disable |
| `monitoring_node_exporter_extra_args` | `[]` | Extra node_exporter flags |
| `unattended_upgrades_mail` | `""` | Email for upgrade notifications (empty = disabled) |
| `unattended_upgrades_auto_reboot` | `false` | Auto-reboot after kernel updates |
| `unattended_upgrades_auto_reboot_time` | `02:00` | Auto-reboot time (if enabled) |
| `remote_syslog_host` | `""` | Remote syslog collector hostname/IP. Empty = disabled. |
| `remote_syslog_port` | `514` | Remote syslog port |
| `remote_syslog_protocol` | `tcp` | `tcp` or `udp` |
| `remote_syslog_facilities` | `auth.*;authpriv.*;kern.*` | rsyslog selector for what to forward |
| `lynis_skip_tests` | `{}` | Dict of Lynis test IDs to skip (reason becomes an inline comment in `/etc/lynis/custom.prf`). |

### Overriding variables at runtime

You can override any variable without editing files:

```bash
uv run ansible-playbook playbook.yml -e "hostname=web-prod" -e "swap_size=2G" -e "ssh_port=2200"
```

Changing `ssh_port` this way is safe: the firewall opens the new port first, the play follows sshd there, the old port's rules are removed, and the run reminds you to update `ansible_port` in the inventory. Do not override `ansible_user`/`ansible_port` with `-e` (see Step 7).

## Available Make Commands

| Command | Description |
|---------|-------------|
| `make setup` | Create the pinned venv, install pinned collections, enable the commit hook (`make install` is an alias) |
| `make bootstrap` | First run: connects as `BOOTSTRAP_USER` (root) on `BOOTSTRAP_PORT` (22) with password auth |
| `make migrate` | One-time move of a root-model server (older release) to the admin-user model |
| `make forget-host HOST=<ip>` | Forget a rebuilt server's old host keys (ports 22 and 2222) |
| `make run` | Run the full playbook (all roles) |
| `make base` | Run only the base role |
| `make security` | Run only the security role |
| `make docker` | Run only the docker role |
| `make tools` | Run only the tools role |
| `make monitoring` | Run only the monitoring role |
| `make dry-run` | Preview changes without applying (check mode with diff) |
| `make syntax` | Syntax-check all four playbooks |
| `make lint` | yamllint, ansible-lint, syntax checks and shellcheck (what CI runs) |
| `make check` | `make lint` plus the preflight test matrix (needs no server; use `make dry-run` to preview against a host) |
| `make ping` | Test connectivity to all hosts |
| `make create-user` | Create a new sudo user (interactive) |
| `make changelog` | Generate CHANGELOG.md from commit history |
| `make audit` | Run a Lynis security audit and show the hardening score |
| `make healthcheck` | Verify the server is in the expected state (read-only) |
| `make rollback` | Restore critical config files from their most recent backup |

### Targeting subsystems inside the security role

The security role is further tagged so you can run just one subsystem without touching the others:

| Tag | Scope |
|-----|-------|
| `ssh` | SSH port firewall rules, banner, lockout guard, dev-sec sshd hardening, reconnect checks, root password lock |
| `firewall` | UFW install, rules, policies, enable, inside the lockout guard |
| `fail2ban` | fail2ban install, jail config, service enable |
| `kernel` | dev-sec OS hardening (sysctls, `/dev/shm`, module blacklist, PAM, auditd), TCP BBR |
| `updates` | unattended-upgrades, needrestart |
| `audit` | Lynis install and profile |
| `syslog` | rsyslog and remote forwarding |
| `reboot` | Detect and warn if a reboot is pending |

Usage:

```bash
ansible-playbook playbook.yml --tags ssh
ansible-playbook playbook.yml --tags kernel
```

`--tags security` still runs the entire security role. Whatever tags you pass, the preflight checks and the `admin_user` role (which creates the admin login and switches the connection to it) always run, so no tag combination can disable root before the admin user exists. Use `uv run ansible-playbook playbook.yml --list-tags` to see all available tags.

## Health Check

`make healthcheck` runs `healthcheck.yml`, a read-only playbook that verifies a bootstrapped server is still in the expected state. It asserts:

- sshd is running, listening on the configured port, and nothing is left on port 22
- sshd's *effective* settings for an admin login (`sshd -T`): port, `PermitRootLogin`, no password or keyboard-interactive auth, public keys on, every `ssh_allow_groups` entry in `AllowGroups`
- Every key in `ssh_public_keys` is in the admin user's `authorized_keys`, and passwordless `sudo` works
- The admin user's password and account never expire, and root's password is locked
- UFW is active, denies incoming by default and has a rule for the SSH port; fail2ban is running
- A time-sync service is running (chrony or systemd-timesyncd)
- Swap is active, ASLR is fully enabled, TCP BBR is active (where the kernel offers it)
- Docker and node_exporter are running (if installed)
- Warns if a reboot is pending

The playbook never mutates state — it only reports. Run it periodically, after a playbook run, or when you suspect drift. Use `--tags` (`ssh`, `firewall`, `fail2ban`, `kernel`, `base`, `docker`, `monitoring`, `updates`) to check one subsystem at a time:

```bash
ansible-playbook healthcheck.yml --tags ssh
```

## Remote Syslog

When `remote_syslog_host` is set, rsyslog is configured to forward `auth.*`, `authpriv.*`, and `kern.*` to the remote collector. This preserves forensic evidence (SSH logins, sudo, fail2ban bans, kernel messages) off-host in case the server is compromised and its local logs wiped.

```yaml
remote_syslog_host: "10.0.0.5"
remote_syslog_port: 514
remote_syslog_protocol: "tcp"   # or "udp"
remote_syslog_facilities: "auth.*;authpriv.*;kern.*"
```

Empty `remote_syslog_host` disables the feature; the playbook removes the config file on next run.

**Testing the forward:** on the collector, run a listener and trigger a login on the target:

```bash
# on the collector (TCP)
sudo nc -l 514

# on the target — any sudo command or SSH login fires auth events
ssh -p 2222 ubuntu@TARGET_IP 'true'
```

**Limitations:**

- **Plaintext on the wire.** Logs are not encrypted; deploy the collector on a private/VPN network. TLS (RFC 5425) is a future enhancement.
- **Collector outage buffering.** If the remote is unreachable, rsyslog queues messages in memory (default small queue, may drop old entries). Tune with additional rsyslog config if you need reliable delivery.
- **No apply-time reachability check.** A typo in `remote_syslog_host` won't fail the playbook — logs quietly pile up locally. Verify manually after changing the var.

## Security Audit

`make audit` runs [Lynis](https://cisofy.com/lynis/) against the target(s) and streams the output. The report ends with a **Hardening index** (0-100), a list of **Warnings** (things to fix) and **Suggestions** (potential improvements).

```bash
make audit
```

Lynis complements this playbook — it flags gaps we don't address (PAM hardening, auditd rules, banner wording, package integrity, etc.) and gives a measurable score you can trend over time.

The full log lives at `/var/log/lynis.log` on the target, with a machine-readable report at `/var/log/lynis-report.dat`. To scan only a specific test group (e.g., malware, authentication), SSH in and run `lynis audit system --tests-from-group authentication`.

### Suppressing tests that don't apply

Some Lynis tests don't match how this playbook operates (e.g., GRUB password on a VPS with no physical console, password-aging rules in a key-only access model). Skip them via `lynis_skip_tests` in `group_vars/all.yml`:

```yaml
lynis_skip_tests:
  BOOT-5122: "GRUB password irrelevant on a VPS with no console"
  HRDN-7220: "Compilers required for docker buildx"
  AUTH-9283: "Password aging irrelevant — key-only access model"
```

Keys are Lynis test IDs (like `BOOT-5122`); values are reasons preserved as inline comments in the generated `/etc/lynis/custom.prf`. Skipped tests don't run, don't appear in warnings/suggestions, and don't contribute to the hardening index denominator.

Find the exact test ID for any finding by checking `/var/log/lynis.log` after a run, or at <https://cisofy.com/lynis/controls/>.

## Rollback

`make rollback` restores the previous version of each of these files, and restarts the affected services:

| File | Tag | Restored from | Service restarted |
|------|-----|---------------|-------------------|
| `/etc/ssh/sshd_config` | `ssh` | `/var/lib/ansible-server-bootstrap/sshd_config.prev` | `ssh` |
| `/etc/fail2ban/jail.local` | `fail2ban` | latest `jail.local.*~` | `fail2ban` |
| `/etc/docker/daemon.json` | `docker` | latest `daemon.json.*~` | `docker` |
| `/etc/fstab` | `base` | latest `fstab.*~` | (none — takes effect on next mount/boot) |

**SSH is rolled back like any other SSH change: inside the lockout guard.** The rollback point is the `sshd_config` a run last replaced (the guard keeps it when it is disarmed). Before restoring it, the playbook checks with `sshd -T` that the admin user could log in with it, opens its port in UFW, arms the guard, restores and restarts sshd, then reconnects and proves access. Older `/etc/ssh/sshd_config.*~` backups predate the dev-sec hardening and are deliberately ignored: restoring one can put sshd on a port the firewall blocks.

Each restore is validated where possible (`sshd -t` on sshd_config). Scope to a single file via tags:

```bash
ansible-playbook rollback.yml --tags ssh
```

If no backup exists (e.g., the file has never been changed by the playbook), the task reports "No backup found, skipping." The backup itself is left in place after a restore so you can inspect or re-rollback.

**Limitations:**

- Restores the *most recent* backup only. If that backup is also broken, you'll need to pick an older one manually (they're next to the original with `.NNNN.TIMESTAMP~` suffix).
- fstab rollback doesn't run `mount -a` — run it manually if you need the changes to take effect immediately.
- The rollback runs over SSH, so if SSH itself is broken you'll need to connect via your VPS provider's web console (see **Lockout Recovery**).
- After an SSH rollback, the next `make run` applies `group_vars` (and `ssh_port`) again.

## Node Exporter

Node exporter listens on `127.0.0.1:9100` by default (not exposed to the internet). Note that dev-sec's SSH hardening disables TCP forwarding (`AllowTcpForwarding no`), so `ssh -L` tunnels are refused.

### Read metrics over SSH

```bash
ssh -p 2222 ubuntu@YOUR_SERVER_IP 'curl -s 127.0.0.1:9100/metrics' | less
```

### From a remote Prometheus server

Bind node_exporter to the server's private address and allow only the Prometheus server through UFW:

```yaml
node_exporter_listen_address: "10.0.0.5:9100"     # this server's private IP
ufw_allow_ports:
  - { port: 9100, proto: tcp, from: "10.0.0.2" }   # the Prometheus server
```

### Upgrading and collectors

Change `node_exporter_version` and run `make monitoring`: the installed version is checked on every run, and the new release is downloaded, verified against its checksum (pinned for the default version, otherwise the release's `sha256sums.txt`), installed and restarted. Collectors are set with `monitoring_node_exporter_collectors_enabled` (default `[systemd]`) and `monitoring_node_exporter_collectors_disabled`. The `processes` collector is off by default: dev-sec mounts `/proc` with `hidepid=2`, so it would only see node_exporter's own process.

## Multiple Servers

To manage multiple servers, add more hosts to `inventory/hosts.yml`:

```yaml
all:
  hosts:
    web-1:
      ansible_host: "203.0.113.50"
      ansible_user: ubuntu
      ansible_ssh_private_key_file: ~/.ssh/id_ed25519
      ansible_port: 2222
    web-2:
      ansible_host: "203.0.113.51"
      ansible_user: ubuntu
      ansible_ssh_private_key_file: ~/.ssh/id_ed25519
      ansible_port: 2222
```

You can target a specific host:

```bash
ansible-playbook playbook.yml --limit web-1
```

## Multi-role Inventories

When your fleet has hosts with different jobs (web servers, DB servers, monitoring), organize them into groups and apply per-group overrides via `group_vars/<group>.yml`.

### Example

`inventory/hosts.yml`:

```yaml
all:
  children:
    web:
      hosts:
        web-1:
          ansible_host: "203.0.113.50"
          ansible_user: ubuntu
          ansible_ssh_private_key_file: ~/.ssh/id_ed25519
          ansible_port: 2222
    db:
      hosts:
        db-1:
          ansible_host: "203.0.113.51"
          ansible_user: ubuntu
          ansible_ssh_private_key_file: ~/.ssh/id_ed25519
          ansible_port: 2222
```

`group_vars/web.yml` (per-group override — copy from `group_vars/example.web.yml`):

```yaml
ufw_allow_ports:
  - { port: 80, proto: tcp }
  - { port: 443, proto: tcp }
```

Variables resolve in precedence order: `group_vars/all.yml` (global) → `group_vars/<group>.yml` (per-group) → `host_vars/<host>.yml` (per-host) → `-e` extra-vars. Per-group values override global.

### Targeting

Run everything against the whole fleet:

```bash
ansible-playbook playbook.yml
```

Target just one group:

```bash
ansible-playbook playbook.yml --limit web
```

### Gitignore

Any file you create as `group_vars/<anything>.yml` is gitignored automatically (so custom group_vars with IPs/keys never commit). The only tracked group_vars files are the shipped `group_vars/example.*.yml` references.

### Known limit: `ufw_allow_ports` is additive

UFW rules added via `ufw_allow_ports` stay in place if you remove them from the list. To revoke, delete the rule manually on the target: `ufw delete allow 80/tcp`.

## Project Structure

```
.
├── ansible.cfg                 # Ansible configuration
├── playbook.yml                # Main playbook (preflight, then all roles)
├── preflight.yml               # Control-machine checks + starting endpoint (imported by playbook/rollback)
├── create-user.yml             # Standalone playbook to create sudo users
├── healthcheck.yml             # Read-only drift check (make healthcheck)
├── rollback.yml                # Restore previous configs (make rollback)
├── Makefile                    # Convenience commands
├── pyproject.toml              # Pinned Python toolchain (ansible-core, linters)
├── uv.lock                     # Locked versions + hashes for the toolchain
├── .python-version             # Python version for the venv (3.13)
├── requirements.yml            # Exact-pinned Ansible Galaxy collections
├── cliff.toml                  # git-cliff changelog configuration
├── CHANGELOG.md                # Auto-generated changelog
├── CONTRIBUTING.md             # Contribution guidelines
├── LICENSE                     # MIT license
├── .ansible-lint               # ansible-lint configuration (production profile)
├── .yamllint                   # yamllint configuration
├── .githooks/
│   └── commit-msg              # Conventional commit validation hook
├── .github/
│   ├── workflows/
│   │   ├── ci.yml              # CI: `make lint` + the `required` aggregator check
│   │   ├── pr-meta.yml         # CI: Conventional Commit PR title and commit subjects
│   │   └── release.yml         # CI: create release on semver tags
│   ├── dependabot.yml          # Weekly grouped updates: Actions + uv toolchain
│   ├── ISSUE_TEMPLATE/
│   │   ├── bug_report.yml      # Bug report template
│   │   └── feature_request.yml # Feature request template
│   └── pull_request_template.md
├── tests/
│   └── preflight.sh            # Preflight refusal matrix (make test-preflight)
├── inventory/
│   ├── example.hosts.yml       # Example inventory (copy to hosts.yml)
│   └── hosts.yml               # Your inventory (gitignored)
├── group_vars/
│   ├── example.all.yml         # Example variables (copy to all.yml)
│   └── all.yml                 # Your variables (gitignored)
└── roles/
    ├── admin_user/
    │   ├── meta/argument_specs.yml  # Input validation for both entry points
    │   ├── tasks/main.yml      # The admin user: account.yml, then switch the connection to it
    │   └── tasks/account.yml   # One sudo account (also used by create-user.yml)
    ├── ssh_access/             # Helper role (no main entry point)
    │   ├── tasks/connect.yml   # Re-point the connection + prove key login and sudo
    │   ├── tasks/guard_arm.yml / guard_disarm.yml
    │   └── files/ssh-access-guard  # On-host auto-revert (transient systemd timer)
    ├── base/
    │   ├── tasks/main.yml      # System setup, packages, swap, locale, history
    │   └── handlers/main.yml   # Restart journald, re-exec systemd (listen topics)
    ├── security/
    │   ├── tasks/main.yml      # Guarded SSH/UFW cutover, fail2ban, dev-sec OS hardening, BBR, upgrades
    │   ├── handlers/main.yml   # Restart fail2ban, restart rsyslog
    │   └── templates/
    │       ├── jail.local.j2            # Fail2ban jail configuration
    │       ├── 50unattended-upgrades.j2 # Unattended upgrades configuration
    │       ├── lynis-custom.prf.j2      # Lynis audit profile
    │       └── rsyslog-remote.conf.j2   # Remote syslog forwarding
    ├── docker/
    │   ├── defaults/main.yml   # Packages, pinned apt key, daemon.json options, bind address
    │   ├── tasks/main.yml      # Docker CE installation and configuration
    │   └── handlers/main.yml   # Restart Docker
    ├── tools/
    │   ├── defaults/main.yml   # GitHub CLI toggle + pinned key, system git settings
    │   └── tasks/main.yml      # Git and GitHub CLI installation
    ├── apt_source/             # Helper role: deb822 source + checksum-pinned key + arch mapping
    └── monitoring/
        ├── defaults/main.yml   # Collectors, extra args, checksum override
        ├── vars/main.yml       # Pinned release checksums, architecture map
        ├── templates/node_exporter.service.j2
        ├── tasks/main.yml      # node_exporter install/upgrade
        └── handlers/main.yml   # Restart node_exporter (with daemon-reload)
```

## Troubleshooting

### "ssh_public_keys is not configured"

You forgot to create your config file or set your SSH public key. Make sure you copied the example:

```bash
cp group_vars/example.all.yml group_vars/all.yml
```

Then edit `group_vars/all.yml` and set at least one real key:

```yaml
ssh_public_keys:
  - "ssh-ed25519 AAAA... you@example.com"
```

### "ssh_public_key (scalar) has been replaced by ssh_public_keys (list)"

The variable name and type changed. Update `group_vars/all.yml`:

```diff
-ssh_public_key: "ssh-ed25519 AAAA... you@example.com"
+ssh_public_keys:
+  - "ssh-ed25519 AAAA... you@example.com"
```

### "ansible_host is not configured"

You forgot to create your inventory file or set your server IP. Make sure you copied the example:

```bash
cp inventory/example.hosts.yml inventory/hosts.yml
```

Then edit `inventory/hosts.yml` and set your IP:

```yaml
ansible_host: "203.0.113.50"
```

### Can't connect after first run

After `make bootstrap`, SSH moves to port 2222 and password auth is disabled. Connect with:

```bash
ssh -p 2222 ubuntu@YOUR_SERVER_IP
```

If you're locked out, see **Lockout Recovery** below for the full walkthrough.

### "WARNING: A system reboot is required"

The playbook detected `/var/run/reboot-required` on the server. This usually means a kernel update was installed. Reboot the server:

```bash
ssh -p 2222 ubuntu@YOUR_SERVER_IP 'sudo reboot'
```

### Playbook fails on a non-Ubuntu system

This playbook only supports Ubuntu 24.04 and later. It validates the OS version before running and will fail with a clear error message on unsupported systems.

### Changing `ssh_port` on a running server

Set the new `ssh_port` in `group_vars/all.yml` and run `make run`. The firewall admits the new port before sshd moves, the play follows sshd there (inside the lockout guard), and the old port's `limit`/`allow` rules are removed. Afterwards set `ansible_port` in `inventory/hosts.yml` to the new port; the run prints a reminder.

### "ansible_user/ansible_port were passed with -e"

Preflight refuses connection variables passed as extra vars (and the `ansible_ssh_user`/`ansible_ssh_port` aliases in the inventory): they outrank the play's own reconnects, so it could not follow sshd to its new port and user. Use `make bootstrap` (`BOOTSTRAP_USER`, `BOOTSTRAP_PORT`) for the first run, and plain `ansible_user`/`ansible_port` in the inventory.

### Testing changes before applying

Always preview changes first with:

```bash
make dry-run
```

This runs the playbook in check mode with diff output, showing what would change without actually changing anything.

### "A worker was found in a dead state" (control machine on Python 3.14 / macOS)

On **macOS with Python 3.14**, Ansible's OpenSSH connection plugin can crash its forked workers with `A worker was found in a dead state`. The project venv avoids this: `make setup` pins Python 3.13 (see `.python-version`), so run everything through `make` (or `uv run ...`) instead of a system-wide Ansible.

If you previously worked around it with `ANSIBLE_TRANSPORT=paramiko` (in your shell profile or `Makefile.local`), remove that: paramiko was removed in ansible-core 2.21, and `make` prints a warning while it is still set.

### "REMOTE HOST IDENTIFICATION HAS CHANGED" after rebuilding a server

Host keys are trusted on first use (`StrictHostKeyChecking=accept-new` in `ansible.cfg`): a new server's key is recorded in `~/.ssh/known_hosts`, and a *changed* key is refused, because that is exactly what a man-in-the-middle looks like. If you rebuilt the server on the same IP, forget the old keys and run again:

```bash
ssh-keygen -R YOUR_SERVER_IP
ssh-keygen -R "[YOUR_SERVER_IP]:2222"
```

### "Error reading SSH protocol banner" / dropped connections on repeated runs

SSH on the configured port is rate-limited with `ufw limit` (6 connections / 30s per source). When you run the playbook **repeatedly from the same control machine**, or on a flaky link that reconnects often, you can trip that limit and see `Error reading SSH protocol banner` or `UNREACHABLE`. Whitelist your control machine's IP so it bypasses the rate limiter — set `ufw_ssh_allow_from` in `group_vars/all.yml`:

```yaml
ufw_ssh_allow_from:
  - "203.0.113.10"      # your control machine / office IP
```

That inserts an `allow` rule ahead of the `limit` rule, so trusted sources are never throttled.

## Lockout Recovery

If you can't SSH in after a playbook run, you're not stuck.

**First, wait ten minutes.** If the run broke SSH access while changing sshd or the firewall, the on-host lockout guard restores the previous `sshd_config`, reopens the previous port in UFW and restarts sshd on its own (`ssh_access_guard_timeout`, default 600 s). Try the old endpoint again. Once you're back in, `journalctl -t ssh-access-guard` shows what happened.

If that doesn't help, your VPS provider's web console gives you a shell even when sshd is broken. Walk through this in order.

### 1. Access the provider's web console

Every VPS provider offers a browser-based console. Common entry points:

| Provider | Entry point |
|----------|-------------|
| DigitalOcean | Droplet page → Access → Launch Droplet Console |
| Linode | Dashboard → the host → Launch LISH Console |
| Hetzner Cloud | Server page → noVNC Console |
| AWS EC2 | Connect → Serial Console (or EC2 Instance Connect) |
| Vultr | Instance page → View Console |

Root's password is locked and the admin user usually has none, so first set or reset the root password from the provider's UI (every provider above offers this), then log in as root.

### 2. Triage — identify the failure mode

```bash
systemctl status ssh                          # is sshd running?
ss -tlnp | grep sshd                          # what port is it bound to?
ufw status verbose                            # firewall blocking something?
fail2ban-client status sshd                   # is your IP banned?
tail -30 /var/log/auth.log                    # why are connections failing?
journalctl -t ssh-access-guard                # did the lockout guard fire?
grep -E "^(Port|AllowGroups|ListenAddress)" /etc/ssh/sshd_config
```

### 3. Common fixes

| Symptom | Fix |
|---------|-----|
| Your IP is in fail2ban's banlist | `fail2ban-client set sshd unbanip YOUR_IP` |
| UFW blocks the SSH port | `ufw allow 2222/tcp && ufw reload` |
| sshd bound to the wrong address | Edit `ListenAddress` in `/etc/ssh/sshd_config`, then `systemctl restart ssh` |
| `AllowGroups` locks you out | Edit or comment out the line, then `systemctl restart ssh` |
| sshd refuses key auth | Check the admin user's `authorized_keys` perms: `chmod 600 /home/ubuntu/.ssh/authorized_keys` |

### 4. Full config rollback from backup

The previous `sshd_config` is kept at `/var/lib/ansible-server-bootstrap/sshd_config.prev`, and timestamped backups (`backup: true`) sit next to `jail.local`, `daemon.json` and `fstab`. When Ansible can't reach the host, use them manually:

```bash
sshd -t -f /var/lib/ansible-server-bootstrap/sshd_config.prev     # validate first
sshd -T -f /var/lib/ansible-server-bootstrap/sshd_config.prev | grep ^port
ufw allow <that-port>/tcp                     # make sure the firewall admits it
cp /var/lib/ansible-server-bootstrap/sshd_config.prev /etc/ssh/sshd_config
systemctl restart ssh
```

Repeat the copy pattern for `/etc/fail2ban/jail.local.*~`, `/etc/docker/daemon.json.*~`, or `/etc/fstab.*~` as needed. This is the manual equivalent of `make rollback`.

### 5. Verify access is restored

From your workstation:

```bash
ssh -p 2222 ubuntu@YOUR_SERVER_IP
```

### 6. Fix the source of truth before re-running

Don't just rerun `make run` — whatever broke the server is still in your `group_vars/all.yml`, `inventory/hosts.yml`, or a role template. Identify and fix the bad change, run `make dry-run` first, then `make run`.

## CI

Two GitHub Actions workflows gate every pull request to `master`:

- **CI** (`.github/workflows/ci.yml`) runs `make lint` (yamllint, ansible-lint, syntax checks of all playbooks, shellcheck, actionlint, and a [zizmor](https://docs.zizmor.sh/) security audit of the workflows) with the same pinned venv and collections as your machine. Its **e2e** job boots real Ubuntu 24.04 and 26.04 cloud images under KVM (one job per release), plants provider-style sshd drop-ins that allow root and password logins, runs `make bootstrap` against it with a root password on port 22, and verifies from the outside: admin key login and passwordless sudo on 2222, root and passwords refused, port 22 closed, Docker working, a reboot survived, `make healthcheck` passing, and a second `make run` with `changed=0` (`tests/e2e/run.sh`; skipped for docs-only changes). Its `required` job aggregates every other job and is the single check branch protection needs.
- **PR metadata** (`.github/workflows/pr-meta.yml`) checks that the PR title (which becomes the squash-commit subject) and every commit subject follow Conventional Commits.

Every workflow starts from `permissions: {}`, grants each job only what it needs, never persists the checkout token, and pins actions to full commit SHAs. To run the same checks locally:

```bash
make setup   # once
make lint
```

## License

MIT - See [LICENSE](LICENSE) for details.
