#!/usr/bin/env bash
# Helpers for tests/e2e/run.sh. Sourced, not executed.
# shellcheck shell=bash

log() { printf '\n==> %s\n' "$*"; }
die() { printf '\nE2E FAILED: %s\n' "$*" >&2; exit 1; }

need() {
  local missing=()
  for cmd in "$@"; do command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd"); done
  [ ${#missing[@]} -eq 0 ] || die "missing tools: ${missing[*]}"
}

# Read the first 4 bytes the server sends on a port. Port forwards accept a TCP
# connection even when nothing listens behind them, so "port open" is never
# tested with a bare connect: only an SSH banner counts.
ssh_banner() {
  timeout 10 bash -c "exec 3<>/dev/tcp/127.0.0.1/$1 && head -c 4 <&3" 2>/dev/null || true
}

# Each probe is a new connection, which counts against the server's `ufw limit`
# once the firewall is up, so poll gently.
wait_banner() { # wait_banner <port> [tries]
  local tries=${2:-90}
  for _ in $(seq 1 "$tries"); do
    [ "$(ssh_banner "$1")" = "SSH-" ] && return 0
    sleep 5
  done
  return 1
}

# ssh options shared by every direct (non-Ansible) login in the test.
ssh_opts() {
  printf '%s\n' -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new \
    -o "UserKnownHostsFile=$WORK/known_hosts" -o LogLevel=ERROR
}

# A login that must be fresh (no connection reuse): negative tests, root.
fresh_opts() {
  ssh_opts
  printf '%s\n' -o ControlMaster=no -o ControlPath=none
}

# Run a command as the admin user (key-only). The test's own checks share one
# multiplexed connection: every new connection from the same source counts
# against the server's `ufw limit` (6 per 30 s), exactly as for a real user.
admin_ssh() { # admin_ssh <command...>
  local opts
  mapfile -t opts < <(ssh_opts)
  ssh "${opts[@]}" -o ControlMaster=auto -o "ControlPath=$WORK/cm-admin" -o ControlPersist=120 \
    -o PreferredAuthentications=publickey -o IdentitiesOnly=yes \
    -i "$WORK/id_ed25519" -p 2222 "$ADMIN_USER@127.0.0.1" "$@"
}

# Close the shared admin connection (before a reboot drops it).
admin_ssh_close() {
  ssh -o "ControlPath=$WORK/cm-admin" -O exit -p 2222 "$ADMIN_USER@127.0.0.1" >/dev/null 2>&1 || true
}

# Run a command as root over the provider's password login (before bootstrap).
root_password_ssh() { # root_password_ssh <port> <command...>
  local port=$1 opts
  shift
  mapfile -t opts < <(fresh_opts)
  sshpass -f "$WORK/root.pw" ssh "${opts[@]/BatchMode=yes/BatchMode=no}" \
    -o PreferredAuthentications=password -o PubkeyAuthentication=no \
    -p "$port" root@127.0.0.1 "$@"
}

# Fetch an Ubuntu cloud image (cached by release and serial) and verify it: the
# signature over SHA256SUMS when the keyring is available, then the checksum.
fetch_image() { # fetch_image <release> <serial> -> prints image path
  local release=$1 serial=$2
  local name="$release-server-cloudimg-amd64.img"
  local base="https://cloud-images.ubuntu.com/$release/$serial"
  local dir="$CACHE/$release/$serial"
  local img="$dir/$name"
  mkdir -p "$dir"
  if [ ! -s "$img" ]; then
    curl -fsSL --retry 3 -o "$dir/SHA256SUMS" "$base/SHA256SUMS"
    curl -fsSL --retry 3 -o "$dir/SHA256SUMS.gpg" "$base/SHA256SUMS.gpg"
    curl -fsSL --retry 3 -o "$img.part" "$base/$name"
    mv "$img.part" "$img"
  fi
  local keyring=/usr/share/keyrings/ubuntu-cloudimage-keyring.gpg
  if [ -r "$keyring" ] && command -v gpgv >/dev/null 2>&1; then
    gpgv --keyring "$keyring" "$dir/SHA256SUMS.gpg" "$dir/SHA256SUMS" >&2 \
      || die "SHA256SUMS signature does not verify"
  elif [ "${E2E_REQUIRE_SIGNATURE:-1}" = 1 ]; then
    die "cannot verify the image signature (install gpgv + ubuntu-cloudimage-keyring, or set E2E_REQUIRE_SIGNATURE=0)"
  fi
  (cd "$dir" && grep " \\*\\?$name\$" SHA256SUMS | sha256sum -c - >&2) \
    || { rm -f "$img"; die "image checksum mismatch"; }
  printf '%s\n' "$img"
}

boot_vm() { # boot_vm <base image>
  local base=$1 accel=kvm
  qemu-img create -q -f qcow2 -F qcow2 -b "$base" "$WORK/disk.qcow2" 20G
  sed "s|__ROOT_PASSWORD__|$(cat "$WORK/root.pw")|" "$HERE/cloud-init/root-password.yml" > "$WORK/user-data"
  printf 'instance-id: asb-e2e-%s\nlocal-hostname: asb-e2e\n' "$$" > "$WORK/meta-data"
  cloud-localds "$WORK/seed.iso" "$WORK/user-data" "$WORK/meta-data"
  if [ ! -w /dev/kvm ]; then
    [ "${E2E_ALLOW_TCG:-0}" = 1 ] || die "/dev/kvm is not available (set E2E_ALLOW_TCG=1 to emulate, very slowly)"
    accel=tcg
  fi
  # Multi-threaded TCG when emulating, so both vCPUs make progress.
  qemu-system-x86_64 -machine q35 -accel "$([ "$accel" = kvm ] && echo kvm || echo tcg,thread=multi)" \
    -cpu "$([ "$accel" = kvm ] && echo host || echo max)" \
    -smp 2 -m 4096 \
    -drive "if=virtio,format=qcow2,file=$WORK/disk.qcow2" \
    -drive "if=virtio,format=raw,file=$WORK/seed.iso" \
    -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:2022-:22,hostfwd=tcp:127.0.0.1:2222-:2222" \
    -device virtio-net-pci,netdev=n0 \
    -serial "file:$DIAG/console.log" -display none \
    -daemonize -pidfile "$WORK/qemu.pid"
}

stop_vm() {
  [ -s "$WORK/qemu.pid" ] && kill "$(cat "$WORK/qemu.pid")" 2>/dev/null || true
}

# Collect what helps debug a failure, from wherever the VM is still reachable.
collect_diagnostics() {
  log "collecting diagnostics into $DIAG"
  if [ "$(ssh_banner 2222)" = "SSH-" ]; then
    admin_ssh 'sudo journalctl -b --no-pager -u ssh -u ufw -u fail2ban -t ssh-access-guard; sudo sshd -T; sudo ufw status verbose' \
      > "$DIAG/guest-2222.log" 2>&1 || true
  fi
  if [ "$(ssh_banner 2022)" = "SSH-" ]; then
    root_password_ssh 2022 'journalctl -b --no-pager -u ssh -t ssh-access-guard; sshd -T; ufw status verbose' \
      > "$DIAG/guest-22.log" 2>&1 || true
  fi
}

# Assert an Ansible recap reports no changes, failures or unreachable hosts.
assert_idempotent() { # assert_idempotent <ansible log>
  grep -E '^[^ ]+ +: ok=' "$1" | tee "$DIAG/recap.txt"
  grep -Eq '^[^ ]+ +: ok=[0-9]+ +changed=0 +unreachable=0 +failed=0' "$1" \
    || die "second run was not idempotent (see the recap above and $1)"
}
