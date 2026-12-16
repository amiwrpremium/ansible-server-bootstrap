# Contributing

Thanks for considering contributing to ansible-server-bootstrap.

## Code of Conduct

This project adheres to the [Contributor Covenant](https://www.contributor-covenant.org/) code of conduct. By participating — opening issues, submitting PRs, commenting, or otherwise interacting with the project — you agree to uphold it. Read the full text in [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).

## Getting Started

1. Fork the repository
2. Clone your fork:
   ```bash
   git clone https://github.com/<your-username>/ansible-server-bootstrap.git
   cd ansible-server-bootstrap
   ```
3. Create a branch:
   ```bash
   git checkout -b my-feature
   ```
4. Install [uv](https://docs.astral.sh/uv/getting-started/installation/), then set up the pinned toolchain:
   ```bash
   make setup
   ```
   This builds `.venv` (Python 3.13) from `uv.lock` with the exact `ansible-core`, `ansible-lint`, `yamllint` and `shellcheck` versions CI uses, installs the collections pinned in `requirements.yml` into `.ansible/collections`, and enables the commit-message hook.

## Making Changes

- Keep changes focused and minimal. One feature or fix per PR.
- Follow existing code patterns and Ansible best practices.
- Use fully qualified collection names (e.g., `ansible.builtin.apt`, not `apt`).
- Add new variables to `group_vars/example.all.yml` (and the README configuration table) if your change introduces new configuration. Your own `group_vars/all.yml` is gitignored.
- Test your changes with `make dry-run` and `make run` against a throwaway Ubuntu 24.04+ server if possible.
- Toolchain changes: edit `pyproject.toml` and run `uv lock`; collection changes: edit the exact pins in `requirements.yml` (including transitive dependencies) and run `make collections`. Commit `uv.lock` together with `pyproject.toml`.

## Before Submitting

Run the same checks CI runs:

```bash
make lint
```

This runs `yamllint --strict`, `ansible-lint` (production profile), a syntax check of every playbook, `shellcheck`, `actionlint` and a `zizmor` audit of the workflows. It needs no server. Fix any errors before submitting.

### End-to-end test

CI runs `make e2e` on every pull request that touches more than docs: it boots fresh Ubuntu 24.04 (noble) and 26.04 (resolute) cloud images under KVM, one job each, and runs the real bootstrap against them (see `tests/e2e/run.sh` for exactly what is checked). If one fails, download that release's `e2e-diagnostics-<release>` artifact from the run: it has the VM console log, every Ansible log, and the guest's sshd/UFW/fail2ban/guard journal.

To run it yourself you need Linux with `/dev/kvm` and `qemu-system-x86 qemu-utils cloud-image-utils sshpass gpgv ubuntu-cloudimage-keyring`:

```bash
make e2e                       # Ubuntu 24.04; E2E_KEEP=1 leaves the VM running for inspection
E2E_RELEASE=resolute make e2e  # Ubuntu 26.04
```

## Commit Messages

This project uses [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/). A git hook enforces this automatically after `make setup`.

Format: `<type>[optional scope]: <description>`

| Type       | Description                          |
| ---------- | ------------------------------------ |
| `feat`     | New feature                          |
| `fix`      | Bug fix                              |
| `docs`     | Documentation only                   |
| `style`    | Formatting, no logic change          |
| `refactor` | Code change, no feature or fix       |
| `perf`     | Performance improvement              |
| `test`     | Adding or fixing tests               |
| `build`    | Build system or dependencies         |
| `ci`       | CI configuration                     |
| `chore`    | Maintenance tasks                    |
| `revert`   | Reverting a previous commit          |

Examples:

```
feat: add swap file configuration
fix(security): correct sysctl ip_forward value
docs: update README with troubleshooting section
feat!: drop Ubuntu 22.04 support
```

## Pull Requests

- Target the `master` branch.
- Write a clear description of what your change does and why.
- Use conventional commit messages, and a Conventional Commit **PR title**: PRs are squash-merged, so the title becomes the commit subject on `master` (CI checks it).
- If your PR adds a new feature, update the README accordingly.

## Reporting Issues

- Use the issue templates provided.
- Include your Ansible version (`uv run ansible --version`) and target OS version.
- For playbook failures, include the full error output.

## Code Style

- Use fully qualified names: `ansible.builtin.*`, `ansible.posix.*`, `community.general.*` modules, and the `devsec.hardening.*` roles.
- Use `'0644'` style for file modes (quoted, with leading zero).
- Use `true`/`false` for booleans, not `yes`/`no`.
- Use 2-space indentation in YAML.
- Add `changed_when` to `command`/`shell` tasks where appropriate.
- Handlers: give each a unique, readable name ending in its role (`Restart Docker (docker)`) and a `listen:` topic named `<role>_<verb>_<object>` (`docker_restart_docker`). Tasks `notify:` the topic, never a handler name, so names can't collide with dev-sec's handlers and can change without touching callers.
- Every role has a `meta/main.yml`; ordering between roles belongs in `playbook.yml`, so `dependencies:` stays empty.
