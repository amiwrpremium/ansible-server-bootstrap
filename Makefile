# Optional machine-specific overrides (gitignored), e.g. ANSIBLE_FORKS or extra
# env vars for a local workaround, without touching the repo.
-include Makefile.local

# Every tool runs from the project venv that `uv` builds from uv.lock, so local
# runs use exactly the versions CI uses. `make <target> RUN=` falls back to
# whatever ansible/ansible-lint/... is on your PATH instead.
UV  ?= uv
RUN ?= $(UV) run --locked

# User the provider gives you on a fresh box (root on most VPS; some clouds give a
# sudo user like `ubuntu`/`ec2-user`). For a non-root initial user, also pass
# BECOME='--ask-become-pass'  e.g.  make bootstrap BOOTSTRAP_USER=ubuntu BECOME='--ask-become-pass'
BOOTSTRAP_USER ?= root
BECOME ?=

PLAYBOOKS := playbook.yml create-user.yml healthcheck.yml rollback.yml
SCRIPTS   := .githooks/commit-msg
WORKFLOWS := .github/
COLL_DIR  := .ansible/collections

ifeq ($(ANSIBLE_TRANSPORT),paramiko)
$(warning ANSIBLE_TRANSPORT=paramiko is set (shell or Makefile.local). paramiko was removed in ansible-core 2.21 and is not needed with the project venv (Python 3.13); remove it.)
endif

.PHONY: setup setup-ci install venv hooks collections \
	lint yamllint ansible-lint syntax shellcheck actionlint zizmor check \
	bootstrap run dry-run ping create-user base security docker tools monitoring \
	changelog audit healthcheck rollback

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
	$(RUN) shellcheck $(SCRIPTS)

# actionlint also shellchecks every `run:` block in the workflows.
actionlint:
	$(RUN) actionlint

# Security audit of the workflows. With GH_TOKEN set (CI passes a read-only
# token) zizmor also runs its online audits against the pinned action SHAs.
zizmor:
	$(RUN) zizmor --min-severity low $(WORKFLOWS)

check: lint

# ---------------------------------------------------------------------------
# Server operations
# ---------------------------------------------------------------------------

bootstrap:
	$(RUN) ansible-playbook playbook.yml --ask-pass $(BECOME) -e ansible_user=$(BOOTSTRAP_USER) -e ansible_port=22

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

changelog:
	$(RUN) git-cliff --output CHANGELOG.md

audit:
	$(RUN) ansible all -b -a "lynis audit system --quick --no-colors"

healthcheck:
	$(RUN) ansible-playbook healthcheck.yml

rollback:
	$(RUN) ansible-playbook rollback.yml
