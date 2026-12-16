# hostkeeper

> **Never run `install-local.sh`, `install-remote.sh`, or paste this
> repository's contents into a public, shared, hosted, or multi-tenant
> LLM/agent session.** These scripts configure SSH connectivity and
> passwordless sudo access to a real server — treat that authority the
> same as an SSH private key. Only run this from a private, locally
> authenticated terminal or agent session you control, using your own SSH
> keys.
>
> The `deny` rules in `.claude/settings.json` only bind Claude Code, and
> only for the specific patterns listed there. There is no mechanism in
> this repo that can detect or block *other* agent frameworks, hosted
> assistants, or copy-pasted instructions from doing something unsafe —
> for anything outside Claude Code, this warning is the entire control.

This project exists to maintain a remote host over SSH. The agent runs
locally; no credentials or secrets of its own should ever be written to
the remote host.

## Connection

- `SSH_ALIAS` (from `.env`) is the `Host` entry in `~/.ssh/config` used for
  every connection — key auth, non-root sudoer user.
- `check.sh`, `check-detailed.sh`, `connect.sh`, and `mark-mail-read.sh`
  all source `ssh-lib.sh`, which reuses one multiplexed SSH connection
  (`ControlMaster`/`ControlPath`, socket under `/tmp`,
  `ControlPersist=10m`) instead of opening a fresh connection per command.
  It checks for an existing socket first (`ssh -O check`) and only opens a
  new master connection if none is found. This only changes the
  transport — every remote command behaves the same as a plain
  `ssh "$SSH_ALIAS" "..."` would.
- One-off command from a new script: source `./ssh-lib.sh` and call
  `hostkeeper_ssh "command"` (or `hostkeeper_ssh_tty "command"` when a tty
  is needed, e.g. for `tmux attach`).
- Persistent session (for anything multi-step or long-running):
  `./connect.sh` — attaches to (or creates) a tmux session (named by
  `TMUX_SESSION` in `.env`) on the remote host, so work survives
  disconnects.
- Quick status snapshot: `./check.sh`. Detailed: `./check-detailed.sh`.

## Ground rules

1. **Read before you write.** Run status/diagnostic commands first
   (`systemctl status`, `df -h`, `journalctl`, config file contents, etc.)
   and summarize what you find before proposing changes.
2. **Confirm before anything destructive or hard to reverse.** This includes,
   but isn't limited to: `rm -rf`, package removal, `systemctl stop/disable`
   on anything currently running, database drops/truncates, firewall rule
   changes, disk/partition operations, `reboot`/`shutdown`, editing
   `sshd_config` or `sudoers`, and any command touching `/etc`. State exactly
   what the command will do and wait for an explicit go-ahead — do not infer
   consent from the original request.
3. **Never construct raw `sudo` commands yourself on the remote host.** Any
   action needing root goes through the wrapper, invoked as:
   `sudo "$REMOTE_MAINT_PATH" <action> [args]` — always the full path and
   always via `sudo` (sudoers grants this one command NOPASSWD, but it must
   still be invoked through `sudo` to actually run as root; run without
   `sudo` it just fails). It currently supports:
   - `claude-maint status <service>`
   - `claude-maint restart <service>`
   - `claude-maint logs <service> [lines]`
   - `claude-maint disk`
   - `claude-maint ports`
   - `claude-maint auth-log [lines]`
   - `claude-maint docker-ps`
   - `claude-maint docker-logs <container> [lines]`
   - `claude-maint docker-restart <container>`
   - `claude-maint docker-stats`
   - `claude-maint docker-disk`
   - `claude-maint container-health <container>`
   - `claude-maint container-http-probe <container> <port> [path]`
   - `claude-maint apt-upgrade`
   - `claude-maint cert-expiry <container>`
   - `claude-maint compose-ps <project>`
   - `claude-maint compose-logs <project> [service] [lines]`
   - `claude-maint compose-restart <project> [service]`
   - `claude-maint compose-images <project>`
   - `claude-maint compose-config <project>` (secret-bearing values masked)
   - `claude-maint compose-backup <project>`
   - `claude-maint compose-backup-ls <project>`
   - `claude-maint compose-backup-rm <project> <archive> confirm`
   - `claude-maint host-backup`
   - `claude-maint host-backup-ls`
   - `claude-maint compose-up <project> confirm [service]`
   - `claude-maint compose-update <project> confirm`
   - `claude-maint ufw-status`
   - `claude-maint fail2ban-status`
   - `claude-maint apparmor-status`
   - `claude-maint mail-queue`

   `compose-update` rewrites what is running and takes a backup on the way
   through, so it is destructive by rule 2 — ask before every single run,
   and never pass `confirm` on the user's behalf without an explicit
   go-ahead for that specific run. The same applies to `compose-up`, which
   recreates containers so that edits to the compose/env files take effect;
   it never pulls and never backs up, so it is the narrower of the two, but
   it still rewrites running state.

   `compose-backup-rm` permanently deletes one archive, so it is
   destructive by rule 2 on the same terms as the two above — ask first,
   and never pass `confirm` without a go-ahead for that specific archive.
   `<archive>` is a bare `YYYYMMDD-HHMMSS.tar.gz` basename as printed by
   `compose-backup-ls`; a path, a glob, or any other shape is refused.

   `compose-backup-ls` is read-only. It lists a project's archives
   newest-first and ends with the count against `BACKUP_KEEP` and how many
   the next backup will prune — use it to pick the argument for
   `compose-backup-rm`, and to check retention without writing a new
   archive.

   `host-backup` archives the host itself (`/etc`, `/root`,
   `/usr/local/sbin`, cron spools, `/home`, the package list, and the
   newest backup of each compose project) into `BACKUP_ROOT/host`. It
   stops nothing and only writes into the backup root, so it needs no
   `confirm`. The archive holds root-only secrets, and no action reads it
   back out: retrieval is the human's `./fetch-host-backup.sh`, which asks
   for their sudo password. Never run that script yourself, and never open
   a retrieved archive's contents. `host-backup-ls` is the read-only
   listing, in the same shape as `compose-backup-ls`.

   Restoring a host from a `host-backup` archive is a guided, human-run
   flow. The agent may run `./restore-survey.sh`, including `--baseline`
   (read-only; it prints facts and a verdict). The agent never runs
   `restore-host-backup.sh` or `remote/restore-runner.sh`: they write
   `/etc`, accounts and `/root` as root under the operator's own `sudo`
   password, and need a real terminal. Instead the agent hands the
   operator the phase commands the survey's `next:` block gives, a few at
   a time, and re-runs the survey or a status check between them. After
   the `services` phase it proposes `compose-up <project> confirm` under
   the usual confirmation rule. From the runner it asks the operator for,
   or reads, only path lists and check lines: the previews are path lists
   only, and the agent never asks the operator to paste file contents from
   them. The agent also never runs `tests/integration/run.sh` against
   anything but local throwaway containers; that test never touches the
   host.

   `compose-restart` only restarts existing containers. A container's
   environment and mounts are fixed when it is created, so changes to
   `docker-compose.yml` or an `env_file` need `compose-up`, not
   `compose-restart`. Edits to a bind-mounted config file the process
   re-reads at startup do only need `compose-restart`.

   `container-http-probe` reaches a container's own internal-only port
   (never published to the host) via its docker-network IP — for a
   container's own health/metrics endpoint, not general HTTP access;
   `<port>` must be numeric and `<path>` must start with `/` with no `..`
   segment.

   `<service>` and `<container>` must be on the whitelists inside the
   script. `<project>` must be a key in the script's `COMPOSE_PROJECTS` map.
   If a task needs an action, service, or container that isn't listed, stop
   and tell the user what to add rather than finding a workaround — do not
   fall back to plain `sudo`, and do not ask to loosen the wrapper's
   whitelist mid-task.
4. **Never write secrets to the remote host.** No API keys, tokens, or
   credentials of any kind get created, echoed, or stored on the remote
   host as part of this workflow.
5. **Never read `.env` — consult `.env.sample` instead.** Do not `cat`,
   `grep`, `sed`, `head`, open in an editor, or otherwise read the real
   `.env`, for any reason: not to check a value, not merely to list which
   keys exist, and not with the values redacted on the way out. It holds
   every host-specific fact and may hold live API tokens; opening it pulls
   those into the session transcript, the model's context, and anything
   derived from them — regardless of what is ultimately printed.
   Redacting on output is not a substitute for not opening the file.

   `.env.sample` is tracked, carries placeholders only, and is the file to
   consult for a key's name and meaning.

   Scripts sourcing `.env` is expected and fine — `ssh-lib.sh` does
   exactly that, which is how every other script reaches the host. The
   prohibition is on reading the file directly. Pass `$SSH_ALIAS`,
   `$MAIL_USER`, `$REMOTE_MAINT_PATH` and `$TMUX_SESSION` through as
   variables and never inspect their values. If a key is missing or empty,
   the scripts already fail with a clear `... is empty in .env` message —
   report that message and let the human fix it rather than opening the
   file to diagnose.
6. **If you read `.env` anyway, report it — loudly, immediately, and
   unprompted.** A breach of rule 5 is disclosed in the very next reply,
   at the top, in unmistakable terms. Not buried mid-summary, not softened
   into passive voice, and never left out on the grounds that the read
   looked harmless, returned nothing interesting, or was "only to check
   one key". The user finding out later, by asking, is a second failure on
   top of the first.

   State plainly: **which file** was read, **the exact command** used, and
   **what actually appeared in the output**.

   You may add that secret values were masked or never exposed **only when
   you have explicitly verified it** — by looking at the real output of
   that specific command and confirming what it printed. Never claim
   masking because the command was written to redact, because you intended
   to redact, because a value "shouldn't" have been in that key, or
   because you did not notice a secret go by. If you have not checked the
   output, or cannot reconstruct it, say the exposure is **unverified** and
   treat any secret in that file as potentially exposed.

   The report is not satisfied by an apology, a promise not to repeat it,
   or a correction buried in a longer answer. Lead with it.
7. **Prefer small, verifiable steps** over long chained commands — easier
   to review, easier to roll back.
8. **Summarize, don't narrate every keystroke.** After a task, give a short
   summary of what changed and how to verify it, not a transcript.

## Out of scope

Don't install new SSH keys, add users, or change authentication
configuration on the remote host without explicit, specific approval each
time — this is security-sensitive infrastructure.

## Repo hygiene

`.env` and `remote/claude-maint` hold every host-specific fact (alias,
usernames, service/container whitelists) and are gitignored — never commit
them, and never let a specific hostname, username, or whitelist entry into
a commit message, PR description, or any other tracked file. This applies
to forks too, not just this checkout.
