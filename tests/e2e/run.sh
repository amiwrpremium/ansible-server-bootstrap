#!/usr/bin/env bash
# End-to-end test: boot a real Ubuntu cloud image under KVM, bootstrap it
# exactly as a user would (`make bootstrap` with a root password on port 22),
# then check the result from the outside:
#
#   admin key login + passwordless sudo on 2222, root and passwords refused,
#   provider sshd drop-ins neutralised, port 22 closed, Docker works, the box
#   survives a reboot, `make healthcheck` passes, and a second `make run` as the
#   admin user changes nothing.
#
# Linux + KVM only (GitHub's ubuntu-24.04 runners qualify). Needs: qemu-system-x86,
# qemu-utils, cloud-image-utils, sshpass, gpgv + ubuntu-cloudimage-keyring, curl.
#
# Env: E2E_RELEASE (Ubuntu codename: noble = 24.04 (default), resolute = 26.04),
# E2E_WORK (default: a temp dir), E2E_CACHE (image cache, default
# ~/.cache/asb-e2e), E2E_IMAGE_SERIAL (default: current), E2E_KEEP=1 (leave the VM
# running for inspection).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
# shellcheck source=tests/e2e/lib.sh
. "$HERE/lib.sh"

WORK=${E2E_WORK:-$(mktemp -d "${RUNNER_TEMP:-/tmp}/asb-e2e.XXXXXX")}
CACHE=${E2E_CACHE:-$HOME/.cache/asb-e2e}
DIAG=$WORK/diag
SRC=$WORK/src
ADMIN_USER=ubuntu
mkdir -p "$WORK" "$CACHE" "$DIAG"
export WORK CACHE DIAG ADMIN_USER HERE

need qemu-system-x86_64 qemu-img cloud-localds sshpass ssh ssh-keygen curl sha256sum git make uv

finish() {
  local rc=$?
  if [ "$rc" -ne 0 ]; then collect_diagnostics; fi
  if [ "${E2E_KEEP:-0}" = 1 ]; then
    log "E2E_KEEP=1: VM left running (pid $(cat "$WORK/qemu.pid" 2>/dev/null)); work dir $WORK"
  else
    stop_vm
  fi
  exit "$rc"
}
trap finish EXIT

# --- Hermetic copy of the repo ----------------------------------------------
# Tracked + new (not ignored) files only: a developer's group_vars/all.yml,
# inventory/hosts.yml and Makefile.local never leak into the test.
log "staging the repository in $SRC"
mkdir -p "$SRC"
(cd "$REPO" && git ls-files -z --cached --others --exclude-standard) \
  | (cd "$REPO" && xargs -0 tar -cf - --) | tar -xf - -C "$SRC"

unset ANSIBLE_TRANSPORT ANSIBLE_INVENTORY ANSIBLE_CONFIG ANSIBLE_REMOTE_USER ANSIBLE_REMOTE_PORT
export ANSIBLE_FORCE_COLOR=0
# Reuse the repo's venv and pinned collections instead of rebuilding them.
export UV_PROJECT_ENVIRONMENT="$REPO/.venv"
export ANSIBLE_COLLECTIONS_PATH="$REPO/.ansible/collections"
# Per-run known_hosts: host keys are trusted on first use within this test only.
export ANSIBLE_SSH_COMMON_ARGS="-o UserKnownHostsFile=$WORK/known_hosts"

# --- Credentials (generated per run, never leave the work dir) ---------------
umask 077
openssl rand -base64 18 | tr -d '/+=' > "$WORK/root.pw"
ssh-keygen -q -t ed25519 -N '' -C asb-e2e -f "$WORK/id_ed25519"
if [ -n "${GITHUB_ACTIONS:-}" ]; then echo "::add-mask::$(cat "$WORK/root.pw")"; fi
umask 022

# --- Configuration: the documented user steps, with test values --------------
# Under TCG emulation everything is several times slower: give the lockout guard
# (default 600 s) and the boot waits more room so slowness is not a false failure.
if [ -w /dev/kvm ]; then GUARD_TIMEOUT=600; BOOT_TRIES=150; else GUARD_TIMEOUT=2400; BOOT_TRIES=600; fi
"$REPO/.venv/bin/python" - "$SRC" "$WORK/id_ed25519.pub" "$GUARD_TIMEOUT" <<'PY'
import sys, yaml
src, pub, guard = sys.argv[1], open(sys.argv[2]).read().strip(), int(sys.argv[3])
with open(f"{src}/group_vars/example.all.yml") as f:
    cfg = yaml.safe_load(f)
# A hostname that differs from cloud-init's local-hostname, so a reset at boot shows.
cfg.update({"ssh_public_keys": [pub], "hostname": "asb-e2e-host", "swap_size": "512M",
            "ssh_access_guard_timeout": guard})
with open(f"{src}/group_vars/all.yml", "w") as f:
    yaml.safe_dump(cfg, f, sort_keys=False)
PY
cat > "$SRC/inventory/hosts.yml" <<EOF
---
all:
  hosts:
    e2e:
      ansible_host: 127.0.0.1
      ansible_user: $ADMIN_USER
      ansible_port: 2222
      ansible_ssh_private_key_file: $WORK/id_ed25519
EOF

# --- VM ----------------------------------------------------------------------
release=${E2E_RELEASE:-noble}
[[ $release =~ ^[a-z]+$ ]] || die "E2E_RELEASE must be an Ubuntu codename (got '$release')"
serial=${E2E_IMAGE_SERIAL:-$(curl -fsSL "https://cloud-images.ubuntu.com/$release/current/unpacked/build-info.txt" | sed -n 's/^serial=//p')}
[[ $serial =~ ^[0-9]{8}(\.[0-9]+)?$ ]] || die "could not resolve the cloud image serial (got '$serial')"
log "image $release/$serial"
image=$(fetch_image "$release" "$serial")
log "booting the VM"
boot_vm "$image"
wait_banner 2022 "$BOOT_TRIES" || die "the VM never offered SSH on port 22"

log "preconditions: fresh VPS state"
root_password_ssh 2022 'cloud-init status --wait >/dev/null; ! getent passwd ubuntu' \
  || die "unexpected starting state (cloud-init failed or an 'ubuntu' user already exists)"

# --- Bootstrap, exactly as documented ------------------------------------------
log "make bootstrap (root password on port 22)"
make -C "$SRC" bootstrap BOOTSTRAP_PORT=2022 "ASK_PASS=--connection-password-file=$WORK/root.pw" \
  2>&1 | tee "$DIAG/bootstrap.log"

# --- Idempotency: run again right away, before anything else touches the box --
# (A reboot in between would mix in one-time boot effects, e.g. autoremove of the
# previous kernel, that are not idempotency failures.) Diffs show what changed.
log "second run as the admin user is idempotent"
ANSIBLE_DIFF_ALWAYS=1 make -C "$SRC" run 2>&1 | tee "$DIAG/run2.log"
assert_idempotent "$DIAG/run2.log"

# --- Checks from the outside ---------------------------------------------------
log "admin key login and passwordless sudo on 2222"
admin_ssh 'sudo -n true' || die "admin key login or passwordless sudo failed on 2222"

log "effective sshd policy beats the provider drop-ins"
admin_ssh 'sudo sshd -T' > "$DIAG/sshd-T.txt"
for want in 'port 2222' 'permitrootlogin no' 'passwordauthentication no' 'kbdinteractiveauthentication no'; do
  grep -qx "$want" "$DIAG/sshd-T.txt" || die "sshd -T does not show '$want'"
done

log "port 22 is closed"
listeners=$(admin_ssh "ss -Htln 'sport = :22'") || die "could not list the guest's listening sockets"
[ -z "$listeners" ] || die "something still listens on port 22 in the guest: $listeners"
[ "$(ssh_banner 2022)" != "SSH-" ] || die "port 22 still answers with an SSH banner"

log "the lockout guard is disarmed"
admin_ssh '! systemctl is-active --quiet ssh-access-guard.timer && sudo test -f /var/lib/ansible-server-bootstrap/sshd_config.prev' \
  || die "the guard is still armed, or no rollback point was kept"

log "docker works"
ok=0
for _ in 1 2 3; do
  if admin_ssh 'sudo docker run --rm hello-world' >"$DIAG/docker.log" 2>&1; then ok=1; break; fi
  sleep 10
done
[ "$ok" = 1 ] || die "docker run hello-world failed (see $DIAG/docker.log)"

log "node_exporter serves metrics on localhost"
admin_ssh 'curl -fsS http://127.0.0.1:9100/metrics | grep -q "^node_exporter_build_info"' \
  || die "node_exporter is not serving metrics on 127.0.0.1:9100"

log "reboot survival"
admin_ssh 'sudo systemctl reboot' || true
admin_ssh_close
sleep 15
wait_banner 2222 "$BOOT_TRIES" || die "SSH did not come back on 2222 after a reboot"
# The polling above hit port 2222 repeatedly while the firewall was already up;
# let `ufw limit`'s 30 s window clear before logging in again, as a person would.
sleep 35
admin_ssh 'sudo -n true && swapon --show --noheadings | grep -q . && sudo ufw status | grep -q "Status: active"' \
  || die "after reboot: admin login, swap or UFW is not as expected"
[ "$(admin_ssh hostname)" = asb-e2e-host ] || die "after reboot the hostname is '$(admin_ssh hostname)', not asb-e2e-host"

log "make healthcheck"
make -C "$SRC" healthcheck 2>&1 | tee "$DIAG/healthcheck.log"

log "create-user.yml adds a working sudo user"
# JSON extra vars: a key=value -e would split the public key at its spaces.
"$REPO/.venv/bin/python" - "$WORK/id_ed25519.pub" "$WORK/create-user.json" <<'PY'
import json, sys
key = open(sys.argv[1]).read().strip()
json.dump({"username": "deploy", "user_ssh_public_key": key, "user_shell": "/bin/bash"}, open(sys.argv[2], "w"))
PY
(cd "$SRC" && uv run --locked ansible-playbook create-user.yml -e "@$WORK/create-user.json") 2>&1 | tee "$DIAG/create-user.log"
mapfile -t opts < <(fresh_opts)
ssh "${opts[@]}" -o IdentitiesOnly=yes -i "$WORK/id_ed25519" -p 2222 deploy@127.0.0.1 \
  'sudo -n true && LC_ALL=C sudo chage -l deploy | grep -Eq "^Password expires[[:space:]]*: never$"' \
  || die "the user from create-user.yml cannot log in, has no passwordless sudo, or will expire"

# --- Negatives last: failed logins feed fail2ban ---------------------------------
log "root login is refused even with an authorized key"
admin_ssh 'sudo install -d -m 700 /root/.ssh && sudo cp ~/.ssh/authorized_keys /root/.ssh/authorized_keys'
if ssh "${opts[@]}" -o IdentitiesOnly=yes -i "$WORK/id_ed25519" -p 2222 root@127.0.0.1 true 2>/dev/null; then
  die "root logged in over SSH"
fi

log "password login is refused"
if sshpass -f "$WORK/root.pw" ssh "${opts[@]/BatchMode=yes/BatchMode=no}" -o PreferredAuthentications=password \
  -o PubkeyAuthentication=no -p 2222 "$ADMIN_USER@127.0.0.1" true 2>/dev/null; then
  die "password authentication succeeded"
fi

log "PASS"
