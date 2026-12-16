# Optional machine-specific overrides (gitignored), e.g. ANSIBLE_FORKS or extra
# env vars for a local workaround, without touching the repo.
-include Makefile.local

# Every tool runs from the project venv that `uv` builds from uv.lock, so local
# runs use exactly the versions CI uses. `make <target> RUN=` falls back to
# whatever ansible/ansible-lint/... is on your PATH instead.
UV  ?= uv
RUN ?= $(UV) run --locked

# First-run endpoint: the account and port your provider hands you (root on most
# VPS; some clouds give a sudo user like `ubuntu`). They are passed as
# bootstrap_user/bootstrap_port, never as -e ansible_user/-e ansible_port: extra
# vars outrank set_fact and would stop the play from following sshd to its new
# port and user mid-run.
#   make bootstrap                                   root@22, password prompt
#   make bootstrap ASK_PASS=                         root@22, your key already installed
#   make bootstrap BOOTSTRAP_USER=ubuntu BECOME=--ask-become-pass ASK_PASS=
BOOTSTRAP_USER ?= root
BOOTSTRAP_PORT ?= 22
ASK_PASS       ?= --ask-pass
BECOME         ?=

PLAYBOOKS := playbook.yml create-user.yml healthcheck.yml rollback.yml
SCRIPTS   := .githooks/commit-msg roles/ssh_access/files/ssh-access-guard tests/preflight.sh \
             tests/e2e/run.sh tests/e2e/lib.sh
WORKFLOWS := .github/
COLL_DIR  := .ansible/collections

ifeq ($(ANSIBLE_TRANSPORT),paramiko)
$(warning ANSIBLE_TRANSPORT=paramiko is set (shell or Makefile.local). paramiko was removed in ansible-core 2.21 and is not needed with the project venv (Python 3.13); remove it.)
endif

.PHONY: setup setup-ci install venv hooks collections \
	lint yamllint ansible-lint syntax shellcheck actionlint zizmor check test-preflight e2e \
	bootstrap migrate forget-host run dry-run ping create-user base security docker tools monitoring \
	changelog release-prep audit healthcheck rollback

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------

# setup: create the venv, install the pinned collections, enable the commit hook
setup: venv collections hooks

# setup-ci: like setup, without touching git config
setup-ci: venv collections

# install: alias for setup (kept for existing docs and muscle memory)
install: setup

venv:
	$(UV) sync --locked

hooks:
	git config core.hooksPath .githooks

# Reinstalls only when requirements.yml changed since the last install. The
# comparison is by content (not mtime), so it also works after a CI cache restore.
# ANSIBLE_COLLECTIONS_PATH limits the install to the project dir, so a copy in
# ~/.ansible/collections cannot satisfy a requirement and leave it uninstalled here.
collections:
	@if cmp -s requirements.yml $(COLL_DIR)/.requirements.yml; then \
	  echo "collections up to date ($(COLL_DIR))"; \
	else \
	  rm -rf $(COLL_DIR)/ansible_collections && \
	  ANSIBLE_COLLECTIONS_PATH=$(COLL_DIR) $(RUN) ansible-galaxy collection install -r requirements.yml -p $(COLL_DIR) && \
	  cp requirements.yml $(COLL_DIR)/.requirements.yml; \
	fi

# ---------------------------------------------------------------------------
# Quality gates (no server needed); CI runs `make lint`
# ---------------------------------------------------------------------------

lint: yamllint ansible-lint syntax shellcheck actionlint zizmor

yamllint:
	$(RUN) yamllint --strict .

ansible-lint:
	$(RUN) ansible-lint

syntax:
	@set -e; for p in $(PLAYBOOKS); do \
	  echo "syntax-check $$p"; \
	  $(RUN) ansible-playbook -i localhost, --syntax-check $$p; \
	done

shellcheck:
	$(RUN) shellcheck -x $(SCRIPTS)

# actionlint also shellchecks every `run:` block in the workflows.
actionlint:
	$(RUN) actionlint

# Security audit of the workflows. With GH_TOKEN set (CI passes a read-only
# token) zizmor also runs its online audits against the pinned action SHAs.
zizmor:
	$(RUN) zizmor --min-severity low $(WORKFLOWS)

# Static checks of preflight.yml's refusals (no server needed).
test-preflight: venv
	tests/preflight.sh

check: lint test-preflight

# Boot a real Ubuntu 24.04 cloud image under KVM (Linux only) and run the actual
# bootstrap against it; see tests/e2e/run.sh. CI runs this on every PR.
e2e: setup-ci
	tests/e2e/run.sh

# ---------------------------------------------------------------------------
# Server operations
# ---------------------------------------------------------------------------

bootstrap:
	$(RUN) ansible-playbook playbook.yml $(ASK_PASS) $(BECOME) -e bootstrap_user=$(BOOTSTRAP_USER) -e bootstrap_port=$(BOOTSTRAP_PORT)

# One-time move of a server bootstrapped by a root-model release (root@ssh_port,
# key auth) to the admin-user model. Uses the inventory port.
migrate:
	$(RUN) ansible-playbook playbook.yml $(BECOME) -e bootstrap_user=root

# Forget a rebuilt server's old host keys (known_hosts), e.g. same IP, new box.
forget-host:
	@test -n "$(HOST)" || { echo "usage: make forget-host HOST=<ip-or-name> [PORTS='22 2222']"; exit 2; }
	@for p in $(or $(PORTS),22 2222); do \
	  if [ "$$p" = 22 ]; then ssh-keygen -R "$(HOST)"; else ssh-keygen -R "[$(HOST)]:$$p"; fi; \
	done

run:
	$(RUN) ansible-playbook playbook.yml

dry-run:
	$(RUN) ansible-playbook playbook.yml --check --diff

ping:
	$(RUN) ansible all -m ping

create-user:
	$(RUN) ansible-playbook create-user.yml

base:
	$(RUN) ansible-playbook playbook.yml --tags base

security:
	$(RUN) ansible-playbook playbook.yml --tags security

docker:
	$(RUN) ansible-playbook playbook.yml --tags docker

tools:
	$(RUN) ansible-playbook playbook.yml --tags tools

monitoring:
	$(RUN) ansible-playbook playbook.yml --tags monitoring

# Preview the changelog including unreleased changes. CHANGELOG.md is committed
# only in a release PR (see release-prep).
changelog:
	$(RUN) git-cliff --output CHANGELOG.md

# Start a release PR: work out the next version from the Conventional Commits
# since the last tag (a breaking change bumps the major) and write CHANGELOG.md
# for it. Then commit as `chore(release): vX.Y.Z`, open a PR, and after it is
# merged tag the merge commit: git tag -a vX.Y.Z -m vX.Y.Z <sha> && git push origin vX.Y.Z
release-prep:
	@version=$$($(RUN) git-cliff --bumped-version) && \
	  echo "Preparing $$version" && \
	  $(RUN) git-cliff --tag "$$version" --output CHANGELOG.md

audit:
	$(RUN) ansible all -b -a "lynis audit system --quick --no-colors"

healthcheck:
	$(RUN) ansible-playbook healthcheck.yml

rollback:
	$(RUN) ansible-playbook rollback.yml
