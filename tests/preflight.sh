#!/usr/bin/env bash
# Static tests for preflight.yml: each case must be refused with the expected
# message, on the control machine, before any server is touched. The "reachable"
# cases target a closed local port, so they prove that preflight got as far as
# choosing the endpoint (and which one) without needing a server.
#
# Usage: tests/preflight.sh   (or `make test-preflight`)
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
AP=${ANSIBLE_PLAYBOOK:-$REPO/.venv/bin/ansible-playbook}
[ -x "$AP" ] || AP=$(command -v ansible-playbook)

# Hermetic: ignore the developer's environment and local (gitignored) config.
unset ANSIBLE_TRANSPORT ANSIBLE_INVENTORY ANSIBLE_CONFIG ANSIBLE_REMOTE_USER ANSIBLE_REMOTE_PORT
export ANSIBLE_NOCOLOR=1 ANSIBLE_FORCE_COLOR=0

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Tracked and new (not ignored) files only: no local group_vars/all.yml or inventory.
(cd "$REPO" && git ls-files -z --cached --others --exclude-standard) \
  | (cd "$REPO" && xargs -0 tar -cf - --) | tar -xf - -C "$WORK"
cp "$WORK/group_vars/example.all.yml" "$WORK/group_vars/all.yml"

ssh-keygen -q -t ed25519 -N '' -C login -f "$WORK/login_key"
ssh-keygen -q -t ed25519 -N '' -C other -f "$WORK/other_key"
LOGIN_PUB=$(cat "$WORK/login_key.pub")
OTHER_PUB=$(cat "$WORK/other_key.pub")

inventory() { # inventory <file> [extra host var lines...]
  local file=$1
  shift
  {
    echo "all:"
    echo "  hosts:"
    echo "    t1:"
    echo "      ansible_host: 127.0.0.1"
    echo "      ansible_port: 1"
    echo "      ansible_ssh_private_key_file: $WORK/login_key"
    if [ $# -eq 0 ]; then
      echo "      ansible_user: ubuntu"
    else
      printf '      %s\n' "$@"
    fi
  } > "$file"
}

vars() { # vars <file> <json-object-fragment>
  printf '{"ssh_public_keys": ["%s"], "preflight_connect_timeout": 3%s}\n' "$LOGIN_PUB" "${2:+, $2}" > "$1"
}

pass=0
fail=0
expect() { # expect <name> <expected text> <inventory> <vars> [extra ansible-playbook args...]
  local name=$1 want=$2 inv=$3 extra=$4
  shift 4
  local out rc=0
  out=$(cd "$WORK" && "$AP" preflight.yml -i "$inv" -e "@$extra" "$@" 2>&1) || rc=$?
  if [ "$rc" -ne 0 ] && grep -qF -- "$want" <<<"$out"; then
    echo "ok   - $name"
    pass=$((pass + 1))
  else
    echo "FAIL - $name (rc=$rc, expected: $want)"
    tail -n 25 <<<"$out" | while IFS= read -r line; do printf '       | %s\n' "$line"; done
    fail=$((fail + 1))
  fi
}

inventory "$WORK/ok.yml"
inventory "$WORK/root.yml" "ansible_user: root"
inventory "$WORK/alias.yml" "ansible_user: ubuntu" "ansible_ssh_port: 2222"
vars "$WORK/v-ok.json"
vars "$WORK/v-groups.json" '"ssh_allow_groups": ["admins"]'
vars "$WORK/v-adminroot.json" '"admin_user": "root"'
printf '{"ssh_public_keys": ["%s"], "preflight_connect_timeout": 3}\n' "$OTHER_PUB" > "$WORK/v-otherkey.json"
printf '{"ssh_public_keys": ["CHANGE_ME"]}\n' > "$WORK/v-changeme.json"

expect "valid config reaches the inventory endpoint" \
  "Cannot log in as ubuntu@127.0.0.1:1" "$WORK/ok.yml" "$WORK/v-ok.json"
expect "bootstrap uses bootstrap_user and bootstrap_port" \
  "Cannot log in as root@127.0.0.1:2" "$WORK/ok.yml" "$WORK/v-ok.json" -e bootstrap_user=root -e bootstrap_port=2
expect "migrate uses bootstrap_user on the inventory port" \
  "Cannot log in as root@127.0.0.1:1" "$WORK/ok.yml" "$WORK/v-ok.json" -e bootstrap_user=root
expect "refuses -e ansible_port" \
  "were passed with -e" "$WORK/ok.yml" "$WORK/v-ok.json" -e ansible_port=22
expect "refuses -e ansible_user" \
  "were passed with -e" "$WORK/ok.yml" "$WORK/v-ok.json" -e ansible_user=ubuntu
expect "refuses the ansible_ssh_port alias" \
  "ansible_ssh_port" "$WORK/alias.yml" "$WORK/v-ok.json"
expect "refuses root as the inventory login" \
  "sets ansible_user: root" "$WORK/root.yml" "$WORK/v-ok.json"
expect "refuses AllowGroups without sudo" \
  "does not include 'sudo'" "$WORK/ok.yml" "$WORK/v-groups.json"
expect "refuses revoking the login key" \
  "is not in ssh_public_keys" "$WORK/ok.yml" "$WORK/v-otherkey.json"
expect "refuses placeholder keys" \
  "ssh_public_keys is not configured" "$WORK/ok.yml" "$WORK/v-changeme.json"
expect "refuses root as admin_user" \
  "must be set to a non-root username" "$WORK/ok.yml" "$WORK/v-adminroot.json"

echo "preflight: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
