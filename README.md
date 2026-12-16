# hostkeeper

A template for Claude-Code-driven (or any agent-driven), SSH-multiplexed
maintenance of a remote host. One `.env` holds everything host-specific;
root access on the remote host goes through a single, explicit-whitelist
wrapper script — never a raw passwordless `sudo`.

## Prerequisites

**Local:** `bash`, `ssh`, `scp`, and an agent/terminal environment you
fully control.

**Remote:** `sudo`, `tmux`, a mail transport agent providing a mail
queue/mbox (only needed for the mail-related checks), `docker`/`docker
compose` (only if your own wrapper customization uses the docker-related
actions).

## ⚠️ Security warning — read before running anything

**Never run `install-local.sh`, `install-remote.sh`, or paste this
repository's contents into a public, shared, hosted, or multi-tenant
LLM/agent session.** These scripts configure SSH connectivity and
passwordless sudo access to a real server — treat that authority the same
as an SSH private key. Only run this from a private, locally authenticated
terminal or agent session you control, using your own SSH keys.

`.claude/settings.json` denies Claude Code from ever running
`install-remote.sh` or touching sudoers/`authorized_keys`/key-generation
commands, regardless of confirmation — but that only binds Claude Code.
There is no way for this repo to detect or block other agent frameworks or
hosted assistants from doing something unsafe with it. Outside Claude
Code, this warning is the entire control.

## Quickstart

1. `./install-local.sh` — creates `.env`, checks/prompts for the four
   required values, verifies (or helps you add) the SSH `Host` entry, and
   stages `remote/claude-maint` from the template if you don't have one
   yet.
2. Edit `remote/claude-maint`'s `ALLOWED_SERVICES` / `ALLOWED_CONTAINERS` /
   `COMPOSE_PROJECTS` for your host. This file is gitignored — it's yours,
   never committed.
3. `scp remote/claude-maint remote/install-remote.sh <your-alias>:~/`
4. `ssh <your-alias>`, then on the host: `sudo ./install-remote.sh
   <your-remote-username>` — one-time bootstrap, installs the wrapper and
   a narrowly-scoped sudoers drop-in.
5. Back on your machine: `./verify-install.sh` — read-only end-to-end
   check that everything above actually worked.
6. `./check.sh` for day-to-day use.

## File layout

| Path | Purpose |
|---|---|
| `.env` / `.env.sample` | Host-specific config (gitignored / template) |
| `ssh-lib.sh` | Shared multiplexed-SSH helpers |
| `connect.sh` | Attach to (or create) a persistent remote tmux session |
| `check.sh` / `check-detailed.sh` | Read-only health snapshots |
| `mark-mail-read.sh` | Mark the remote mailbox as read, non-interactively |
| `fetch-host-backup.sh` | Human-run: copy a `host-backup` archive to `archive/` (gitignored) and verify it |
| `restore-survey.sh` | Agent-safe, read-only: report the host's state against a baseline and recommend restore phases |
| `restore-host-backup.sh` | Human-run: upload a fetched archive plus the runner and walk the restore phases in one sudo session |
| `remote/restore-runner.sh` | Runs as root on the host: previews each phase, applies only on `yes`, keeps every overwritten file |
| `tests/` | Offline tests (`bash tests/run-all.sh`): fake ssh/scp and a fixture archive, no host or docker needed |
| `install-local.sh` | Local prep |
| `verify-install.sh` | Post-install, end-to-end validation |
| `remote/claude-maint` / `.sample` | The root wrapper (gitignored / template) |
| `remote/claude-maint.sudoers.sample` | Sudoers drop-in template |
| `remote/install-remote.sh` | One-time, human-run remote bootstrap |
| `*.local.sh` / `service-status.local.sh.sample` / `service-admin.local.sh.sample` | Your own personal, host/app-specific scripts (gitignored / templates) — e.g. a read-only status/inventory report for something you run, its write-side maintenance companion, or a `check.local.sh` hook `check.sh`/`check-detailed.sh` source if present |
| `netbird-*.local.sh.sample` | Worked, app-specific versions of the three templates above, for a self-hosted NetBird stack (status report, maintenance companion, summary-line hook) |
| `tests/integration/` | Opt-in container test: runs the restore runner as real root in throwaway Debian containers (`bash tests/integration/run.sh`; needs docker, skips without it; `DOCKER="sg docker -c docker"` if your session predates docker-group membership). Not run by `tests/run-all.sh` |
| `CLAUDE.md` | Ground rules for any Claude Code session in this repo |
| `.claude/settings.json` | Baseline permission allow/deny list |

## `.env` reference

| Var | Meaning |
|---|---|
| `SSH_ALIAS` | Host entry in `~/.ssh/config` to connect through |
| `MAIL_USER` | Remote unix user whose mailbox the mail-related scripts read |
| `TMUX_SESSION` | Remote tmux session name `connect.sh` attaches to/creates |
| `REMOTE_MAINT_PATH` | Absolute path to the installed wrapper on the host |

> `REMOTE_MAINT_PATH` must match `WRAPPER_DEST` in `remote/install-remote.sh`
> if you change it from the default (`/usr/local/sbin/claude-maint`) — that
> script and `remote/claude-maint.sudoers.sample` both hardcode the install
> path, so the two need to agree or `sudo` calls will fail non-interactively.

## Day-to-day usage

- `./check.sh` — quick snapshot (uptime, disk, memory, reboot-required,
  failed units, hardening service status, unread mail count).
- `./check-detailed.sh` — superset: adds pending updates, top processes,
  listening ports, and container/compose status.
- `./connect.sh` — attach to a persistent remote tmux session for
  multi-step or long-running work.
- `./mark-mail-read.sh` — mark the whole mailbox read without the
  interactive `mail` REPL.
- `./fetch-host-backup.sh [archive]` — copy a `host-backup` archive
  (newest by default) to `archive/YYYY-MM-DD/`, check its sha256, and
  remove the staged copy on the host. Run it yourself: it asks for your
  sudo password, and the archive holds root-only secrets, so keep it out
  of git and off shared drives.

## Restoring a host

For a host that was rebuilt, moved, or lost its disk. It restores from a
`host-backup` archive that `./fetch-host-backup.sh` already copied to
`archive/`. Everything that writes to the host is human-run, under your own
`sudo` password; the agent only surveys and advises.

**Manual prerequisites** (not a phase, because they change authentication):

1. Create your sudo user on the new host with the **old username and old
   UID** (the survey baseline records both) and install your SSH key.
2. Point the `HostName` of your `SSH_ALIAS` entry in `~/.ssh/config` at the
   new address, and remove its stale `known_hosts` entry.
3. Install `rsync` on the host (`apt-get install rsync`); the runner needs
   it to preview and apply changes.

**Flow**

1. **Baseline** (while the host is still healthy, before a planned move):
   `./restore-survey.sh --baseline` saves the facts to
   `archive/<date>/survey-baseline.txt`.
2. **Survey** on the new host: `./restore-survey.sh`. It compares against
   the newest baseline (or `--against FILE`) and gives a verdict:
   `SAME-DISK`, `FRESH`, `PARTIAL`, `CROSS-RELEASE`, `OTHER-DISTRIBUTION`,
   `UNREACHABLE` or `UNKNOWN`, then a `next:` block with the commands to run.
3. **Restore**, yourself, from a real terminal (the script refuses without
   one): `./restore-host-backup.sh archive/<date>/<archive> [phase ...]`.
   It uploads the archive and the runner, verifies both checksums, and
   starts one `sudo` session. Phases always run in this order: `apt
   accounts sbin etc home root cron projects services`; name some to run
   only those. Each phase shows a preview of paths and change flags (never
   file contents or key bodies) and applies only if you answer exactly
   `yes`. Overwritten files are kept under `pre-restore/` in the backup
   root. A phase with nothing to change reports `already done`; one that
   had to refuse part of the archive reports `incomplete` with the reason.
   A phase that refuses before writing (its staged files fail their check,
   or it lacks what it needs) stops the run with exit 1; phases before it
   keep their changes. A phase that fails after writing is rolled back and
   the run stops (exit 2): file phases (`sbin etc home root cron`) end as
   they were, while `apt` (installed packages), `accounts` (undone step by
   step), `projects` (docker, if it started it) and `services` (started
   units) say what stays.

   **SSH safety.** `services` restarts sshd only if the restored
   configuration passes `sshd -t`, listens on this host's addresses, and
   would still let *you* in: it asks `sshd -T -C` about a login as your
   user from the address your session comes from (so `Match` blocks
   count), and needs key login on, your user and groups admitted by
   `AllowUsers`/`AllowGroups`/`DenyUsers`/`DenyGroups`, and a key in the
   keys file it resolves for you. Anything it cannot evaluate leaves ssh
   alone and the phase `incomplete`. A reboot or an ssh restart would load
   what `etc` writes before `services` checks it, so `etc` runs the same
   ssh check on the configuration it wrote, and puts `/etc/ssh` back (the
   phase `incomplete`) when it fails (if your keys file is one `home` or
   `root` restores, run those, then `etc` again); when it passes, do not
   reboot or restart ssh until `services` has run. The etc phase likewise
   leaves the archive's ufw config out when its rules would not admit
   every ssh port, and restores ufw's `before*.rules`/`after*.rules` and
   `before.init`/`after.init` only when they match the host's own
   (anything else is listed for review by hand). Files the new host has
   in `sshd_config.d/`, `sudoers.d/`, `ufw/`, `fail2ban/` or `cron.d/`
   that the archive lacks stay in force and are listed as "on this host
   only" (never deleted); in the first two they leave the phase
   `incomplete`. After `services` restarts ssh or ufw it waits: open a
   **new** login from another terminal with its own connection, `ssh -o
   ControlMaster=no -o ControlPath=none <your SSH_ALIAS>` (not
   `./connect.sh` or `./check.sh`, which reuse the restore session's
   connection and prove nothing), then type `ok`. Anything else, or a
   dropped session, puts `/etc/ssh` back as it was before the restore and
   restarts sshd on it; if ufw was restarted too, the runner prints how to
   turn it off from the provider's console.
4. **Bring the containers up**: after `services`, the agent proposes
   `compose-up <project> confirm`, which you approve per run.
5. **Post-move checklist**: DNS, anything bound to the old IP, then
   `./check.sh` and your per-app status script.

**Releases.** Restoring the same distribution and release is the normal
mode. A different release of the same distribution is supported in
cross-release mode: package-owned config is not copied but listed under
"review by hand", and third-party apt sources get the host's codename. A
different distribution is refused before anything is written.

**Acceptance run on a healthy host:** offer every phase and answer `no` to
each. The previews should be empty or close to it; anything else is a bug
in the path mapping.

## Updating the wrapper

Edit `remote/claude-maint` locally, stage it in the remote home
directory, then install it yourself. Staging is safe to automate — the
copy lands in your own home as an ordinary file and is inert until
installed:

```bash
source ./ssh-lib.sh && hostkeeper_ssh "cat > ~/claude-maint.new" < remote/claude-maint
```

The install is not. Run it yourself, in your own terminal:

```bash
source .env && ssh -t "$SSH_ALIAS" \
  "sudo install -o root -g root -m 755 ~/claude-maint.new '$REMOTE_MAINT_PATH' \
   && rm -f ~/claude-maint.new"
```

Both commands are host-agnostic: `SSH_ALIAS` and `REMOTE_MAINT_PATH`
come from `.env`, and `~` expands to whatever the SSH user's home is.
The `.new` suffix keeps the inbound copy visibly distinct from the
installed wrapper, and the `rm` stops a stale one lingering in the home
directory looking authoritative.

Verify afterwards by comparing checksums — they must match:

```bash
sha256sum remote/claude-maint
source ./ssh-lib.sh && hostkeeper_ssh "sha256sum '$REMOTE_MAINT_PATH'"
```

The install step stays human-run and passworded on purpose — never
automated, and never granted NOPASSWD — so an agent session can never
silently change what the wrapper is allowed to do. Granting NOPASSWD on
the command that writes the wrapper would hand back exactly the
unrestricted root the whitelist exists to prevent.

## Security model

- No NOPASSWD passthrough: `claude-maint` is an explicit whitelist with no
  `eval` and no `sudo "$@"`. The NOPASSWD sudoers grant covers exactly one
  binary — every other `sudo` invocation on the host still needs a
  password an agent doesn't have.
- The install step is intentionally passworded and human-run, both for
  first bootstrap (`install-remote.sh`) and every later update.
- `.env` and the real `remote/claude-maint` are gitignored and never
  committed.
- Nothing in this workflow writes secrets, keys, or credentials to the
  remote host.

## Repo hygiene for forks

If you fork this, keep the same discipline: your own `.env` and
`remote/claude-maint` stay gitignored, and your real hostnames, usernames,
and service/container whitelists shouldn't end up in your fork's tracked
files, commit messages, or PR descriptions either.

`main` on the upstream repo is protected — pull request required,
squash-only merges, no force-push or deletion. How you get a branch in
front of a PR depends on whether you have write access: fork if you
don't, branch directly if you do. See `CONTRIBUTING.md` for both routes,
and for what to do if you cloned rather than forked.

## Claude Code

`.claude/settings.json` ships a small `allow` list for this repo's own
entry-point scripts (so routine commands like `./check.sh` don't prompt
every time) plus `deny` rules blocking `install-remote.sh` and anything
touching sudoers, `authorized_keys`, or key/user/password management,
regardless of confirmation. `CLAUDE.md` carries the full ground rules for
any Claude Code session working in this repo.

Once you've used the repo for a while, Claude Code's built-in
permission-prompt-reduction tooling can scan your own session transcripts
and propose further `allow` entries for commands that keep recurring — a
better long-term fit than hand-maintaining a large allowlist up front.

## License

MIT — see `LICENSE`.
