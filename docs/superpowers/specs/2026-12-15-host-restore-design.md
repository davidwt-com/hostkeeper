# Host restore — design

Status: approved 2026-12-15 (cross-release mode added at the operator's request). Project: full design.

## Intent

`host-backup` (see `2026-12-15-host-backup-design.md`) captures everything
needed to rebuild a host, and `fetch-host-backup.sh` gets the archive off
it. Nothing yet puts a host back together from that archive. Recreating
it by hand, under pressure, after a provider moves or loses the machine,
is exactly when mistakes lock people out.

This is insurance. The motivating move is a full-disk migration that
should need no restore at all. But the path should exist, be tested, and
be *guided*: the agent works out what state the host is in and tells the
operator which restore steps to run. The operator runs them with their own
sudo password.

## Goals

- **A read-only survey (`restore-survey.sh`)** that the agent may run.
  - It reports what state the host is in: same disk, partially restored,
    fresh install, or unreachable.
  - It compares that against a baseline captured before a move.
  - It ends with the recommended restore phases.
- **A human-run restore script (`restore-host-backup.sh`).**
  - It uploads a local host-backup archive and verifies it.
  - It then walks through restore phases in dependency order.
  - Each phase previews by default and applies only on an explicit yes.
  - Each phase keeps a copy of every file it overwrites.
- **Agent-guided use.** `CLAUDE.md` says how the agent reads the survey
  and which phase commands it hands the operator.

## Non-goals

- **Restoring to a different distribution.** The runner compares the
  host's `/etc/os-release` `ID` with the archive's, and refuses if they
  differ (Debian onto Ubuntu, say): package names, paths and default
  configs diverge too far to trust automatically. A *different release of
  the same distribution* is supported, in cross-release mode (below).
- **Creating the first login on a blank host.** A fresh VPS usually offers
  only root plus a password. Creating the operator's sudo user, installing
  their SSH key, and pointing `SSH_ALIAS`'s `HostName` at the new address
  are a documented manual prerequisite. They are not a phase, because the
  project rule is no auth changes without specific approval each time.
- **Restoring container images.** `compose-up` re-pulls them.
- **Bare-metal or disk-image recovery.**
- **Running unattended or on a schedule.**

## Anti-goals

- **Any restore capability in the NOPASSWD grant.** A passwordless action
  that writes `/etc` amounts to full root. Every write in this design runs
  under the operator's password-prompted `sudo`.
- **The agent seeing secrets.** The agent never runs the restore script
  and never opens archive contents. Previews list paths and change flags
  only, never content diffs, so the operator can paste one into the session
  safely.
- **Overwriting a host's identity.** Restoring `fstab`, network or netplan
  config, cloud-init state, `machine-id`, `hostname`, or the bootloader onto
  a provider-built machine can make it unbootable or unreachable.
- **Silent partial success.** If a phase fails, the runner stops and says
  where it stopped.

## Approaches

| Option                                  | Who writes           | Trade-off                                                               |
| --------------------------------------- | -------------------- | ----------------------------------------------------------------------- |
| **1. Human-run script + agent survey**  | Operator, passworded | Matches `fetch-host-backup.sh`; the grant stays read-and-maintain only  |
| 2. Wrapper actions (`host-restore ...`) | Agent, NOPASSWD      | Agent could run it, but the grant becomes root; useless on a blank host |
| 3. Runbook + survey only                | Operator, by paste   | Cheapest; no preview, no checksum, easiest to get wrong under pressure  |

**Chosen: 1.** The operator picked it.

## Design

### Prerequisites (manual, documented in README)

On a blank host, before anything here runs:

1. Create the operator's sudo user with the **old username and old UID**
   (the survey baseline records both), and install their SSH key.
2. Point the local `~/.ssh/config` `HostName` for `SSH_ALIAS` at the new
   address, and clear its stale `known_hosts` entry.
3. Install `rsync`: `apt-get install rsync`. The runner needs it to
   preview and apply changes.

The wrapper is *not* a prerequisite. The phases restore it.

### Baseline capture

The survey cannot read the archive, because the agent never opens archive
contents. So it needs something non-secret to compare against.

- `./restore-survey.sh --baseline` saves its own output, taken while the
  host is healthy, to `archive/<YYYY-MM-DD>/survey-baseline.txt`. The
  `archive/` directory is gitignored.
- Run it before a planned move, and whenever a host backup is fetched.
  `fetch-host-backup.sh` prints a reminder line; it does not run the survey
  itself.
- A later run compares against the newest baseline, or against one named
  with `--against FILE`.

### `restore-survey.sh` (agent may run)

- Tracked and generic. It sources `ssh-lib.sh` and runs plain,
  non-privileged commands over `hostkeeper_ssh`. When the wrapper is present
  and its grant works (`sudo -n "$REMOTE_MAINT_PATH" disk` succeeds), it
  also runs the wrapper's read-only actions: `docker-ps`, `ufw-status`,
  `fail2ban-status`. No new wrapper actions are added (builder's call: see
  "PARTIAL" below for why none are needed).
- It collects `key: value` lines:
  - OS: `ID`, `PRETTY_NAME`, `VERSION_CODENAME`, kernel.
  - Host: hostname, primary IPv4 and IPv6, uptime.
  - Install age: the mtime of `/etc/machine-id`.
  - Wrapper: present at `REMOTE_MAINT_PATH`, and whether the grant works.
  - Tools present: `docker`, `docker compose`, `ufw`, `fail2ban-client`,
    `rsync`.
  - Package count: the number of `dpkg --get-selections` lines in state
    `install`.
  - Accounts: `name:uid` for UID 1000–59999, from `getent passwd`.
  - Containers: running container names, when the wrapper works.
- **No secrets, and no file contents beyond these values.**
- If the connection fails, that is reported as a result, `reachable: no`,
  not as a script error. The result also gives the prerequisite steps.
- **Verdict**, compared against the baseline:
  - **SAME DISK:** the codename, `machine-id` mtime and accounts match, and
    the wrapper works. Restore nothing; run the post-move checklist (DNS,
    IP-bound config, status).
  - **FRESH:** the `machine-id` mtime differs and is newer, the wrapper is
    absent, and the package count is far below the baseline. Recommend
    every phase in order.
  - **PARTIAL:** anything in between. The survey says which facts
    differ, and recommends running the restore with every phase offered.
    The fine-grained "what is left" comes from the runner itself: a phase
    whose preview shows nothing to change is reported `already done` and
    skipped without a prompt. So the survey needs no root-only checks.
  - **CROSS-RELEASE:** same distribution `ID`, different
    `VERSION_CODENAME` from the baseline. Recommend every phase in order,
    and say the runner will use cross-release mode.
  - **OTHER DISTRIBUTION:** the `ID` differs from the baseline. Restore is
    refused, per the non-goals; the archive is reference for a manual
    rebuild.
  - **UNREACHABLE:** the connection failed. Show the prerequisites.
- Without a baseline, it prints the facts and the verdict `UNKNOWN`, and
  says to compare by hand.

### `restore-host-backup.sh <archive> [phase ...]` (human-run only)

Local side, mirroring `fetch-host-backup.sh`:

1. Validate the archive path. It must name an existing file whose name is
   `YYYYMMDD-HHMMSS.tar.gz`. Validation happens before `ssh-lib.sh` is
   sourced.
2. Upload the archive and the runner (`remote/restore-runner.sh`, tracked)
   to the remote home as `.part` files, check both sha256 sums against the
   local copies, then rename them. The runner travels with the archive,
   so a blank host needs nothing installed beforehand except `rsync`.
3. Start **one** `hostkeeper_ssh_tty` session:
   `sudo bash ~/restore-runner.sh <archive> [phase ...]`. That gives one
   password prompt for the whole run. The runner prompts for each phase
   inside the same tty.
4. An EXIT trap warns if the uploaded archive or the runner is still in
   the remote home. It prints the `rm` line to remove them, as fetch does.

### `remote/restore-runner.sh` (runs as root on the host)

Setup:

- The runner refuses to run unless it is root.
- It moves the archive into `BACKUP_ROOT/host/`: a root-only directory with
  mode 0700, archive file 0600. That is the same place `host-backup` writes,
  so the archive also shows up in `host-backup-ls`. The copy in the home is
  removed.
- It extracts the archive into the staging directory
  `BACKUP_ROOT/restore/<archive-stem>/` (mode 0700).
- A trap removes the staging tree on every exit, because it holds the
  secrets in plain form. The archive stays.
- **Release check**, before any phase, comparing `etc/os-release` in the
  staging tree with the host's:
  - different `ID`: refuse.
  - same `ID`, different `VERSION_CODENAME`: **cross-release mode**. The
    runner says so in a banner, with both release names, and the phases
    marked below change behaviour. Every other phase runs unchanged.
  - same both: normal mode.
- **"Package-owned"** below means a path the *host's* dpkg database lists
  as a package's file or conffile (`dpkg-query -S`, plus the `Conffiles`
  field). Files the operator created are not package-owned.
- **Target root:** `--root DIR`, default `/`. Every path is written under
  it. This exists for testing; the local script never passes it.

Each phase:

- The **preview** is `rsync -ain --checksum` from staging to the target. It
  prints itemized path lines and a count, and never the file contents.
- The runner then asks `apply this phase? [yes/N]`. Only the exact word
  `yes` applies the phase.
- **Apply** is `rsync -a` with `--backup` and `--backup-dir` set to
  `BACKUP_ROOT/pre-restore/<timestamp>/<phase>/`, so every overwritten file
  is kept.
- A preview with nothing to change prints `already done` and moves on.
- Phases that have one validate the **staged** files before writing
  anything (see `etc`).
- After a phase, the runner prints its check result. **A failing check
  rolls the phase back** — every file in its `--backup-dir` is put back,
  and every file the phase newly created (from the apply's itemize log) is
  removed — and then stops the run, with the root shell still open.
- When run with no phases named, the runner offers every phase in order,
  and the operator can skip each one. When phases are named, only those run,
  in table order regardless of the order given.

Phases, in this order:

1. **`apt`**
   - Restores: `/etc/apt/` sources (`sources.list*`, `sources.list.d/`),
     keyrings (`keyrings/`, `trusted.gpg.d/`), `preferences.d/` and
     `apt.conf.d/`.
   - Then runs `apt-get update` and `apt-cache dumpavail | dpkg
     --merge-avail` (without it, `--set-selections` silently drops packages
     the fresh system has never seen).
   - The archived selection list is **filtered** before use: only `install`
     lines, and never these, which belong to the provider-built machine:
     `linux-image-*`, `linux-headers-*`, `linux-modules-*`, `grub*`,
     `shim*`, `cloud-*`, `netplan*`, `ifupdown*`, `network-manager*`,
     `qemu-guest-agent`, `open-vm-tools*`. `deinstall`/`purge` lines are
     dropped, and `dpkg --clear-selections` is never run, so the phase only
     ever installs.
   - The filtered list goes to `dpkg --set-selections`, then
     `apt-get -y dselect-upgrade`.
   - The preview for this phase lists the apt config paths and the
     packages that would be installed.
   - Done when: every filtered package is installed, or is listed by name
     as unavailable from apt.
   - **Cross-release mode:**
     - The host's own distribution sources are kept: `sources.list`,
       `sources.list.d/debian.sources` (or the distribution's equivalent)
       and the distribution keyrings are not restored.
     - Third-party entries in `sources.list.d/` are restored with the
       archive's codename replaced by the host's, as whole words, including
       suffixed forms such as `<codename>-security`. The preview shows each
       rewritten line (repository lines carry no secrets).
     - Their keyrings (`keyrings/`, `trusted.gpg.d/`) are restored as-is.
     - `preferences.d/` and `apt.conf.d/` follow the `etc` rule below:
       only files that are not package-owned.
     - If `apt-get update` reports an error for a rewritten repository
       (it does not publish the new release yet), that one file is rolled
       back and listed; its packages then appear as unavailable, not as a
       failure.
2. **`accounts`**
   - Restores: the human accounts (UID 1000–59999) from the archived
     `passwd`, `group` and `shadow` that are missing on the host. Each is
     created with the same UID, GID, home, shell and password hash, and
     added to the supplementary groups that exist on the host.
   - Accounts that already exist keep their UID, password and shell. One
     that exists with a different UID than the archive is a warning, not a
     failure (the `home` phase maps ownership by name).
   - **Group membership (operator's decision):** existing accounts are
     added to their archived supplementary groups that exist on the host
     (for example `sudo`, `docker`). The preview lists each
     `account +group` line; they are added only on yes. Groups are only
     ever added, never removed.
   - Done when: every archived human account exists.
3. **`sbin`**
   - Restores: `/usr/local/sbin/`, which brings the wrapper back.
   - Done when: the files are present.
4. **`etc`**
   - Restores: the allowlist below, and nothing else.
   - Before writing: each staged `sudoers.d` file passes `visudo -cf`, and
     the staged `sshd_config` passes `sshd -t -f`. A failure refuses the
     phase before any write.
   - After writing: `sshd -t` and `visudo -c` pass, or the phase rolls back.
   - After writing, when anything under `ssh/` changed: the `services`
     phase's ssh gate runs on the configuration as written (every
     `ListenAddress` is one of this host's, the operator could still log
     in from `--client-addr`, and an active ufw, by the rules on disk
     after this phase, admits every port sshd would use). A reboot or a package upgrade could
     restart sshd on it before `services` runs. If the gate refuses, or
     `--client-addr` is missing, this run's `ssh/` paths are put back as
     they were before the phase and listed as refused, and the phase is
     `incomplete`; the rest stays restored.
   - Firewall: `ufw/before.rules`, `after.rules`, `before6.rules`,
     `after6.rules`, `before.init` and `after.init` are restored only when
     byte-identical to the host's own copies. ufw loads the rules files
     around the user rules, and runs the init scripts (when executable) at
     every start; either can shut ssh out without naming its port. One
     that differs, or that the host lacks, is not written; it is listed
     for review by hand and the phase is `incomplete`. The ufw gate then
     reads the host's own copies with the archive's user rules.
   - Files only the host has: for `ssh/sshd_config.d/`, `sudoers.d/`,
     `ufw/`, `fail2ban/` and `cron.d/`, the paths that exist on the host
     but not in the archive are listed under "on this host only, not in
     the archive (review by hand)", in the preview and after the apply,
     paths only. They stay in force and are never deleted. While any exist
     under `ssh/sshd_config.d/` or `sudoers.d/` (a cloud image's drop-in
     can undo the old host's hardening), the phase is `incomplete`, naming
     them.
   - Restored unpackaged systemd units: `systemctl daemon-reload`, and the
     ones that had a `*.wants/` link in the archive are enabled.
   - If `docker/daemon.json` changed, docker is restarted here, so the
     `projects` phase creates volumes under the right data root.
   - **Cross-release mode:** an allowlisted path is restored only if it is
     not package-owned on the host: drop-ins (`*.d/` contents),
     `*.local` files, rules files, `sudoers.d/`, `cron.d/`, unpackaged
     units, the SSH host keys. A package-owned file that differs from the
     archived copy is **not** copied; it is listed under "review by hand"
     (path only), for the agent to advise on. The pre-write and post-write
     checks and the rollback apply exactly as in normal mode.
5. **`home`**
   - Restores: `/home/`, except login-key files (see below).
   - Ownership is matched by account name, which is why `accounts` runs
     first.
6. **`root`**
   - Restores: `/root/`. On hosts whose compose projects live there, this
     brings back their compose files; `projects` covers them wherever they
     live. Login-key files as for `home`.
   - **Login keys (operator's decision): merged, never replaced.** For
     every `.ssh/authorized_keys` under `/home/*` and `/root`, rsync
     excludes the file; instead, archived key lines not already present
     are appended, and existing lines are never removed or reordered. The
     preview lists each added key by account, type and comment only (not
     the key body). The file keeps the existing file's owner and mode
     (0600), or gets the account's ownership and 0600 if it is new, with
     `.ssh` at 0700.
7. **`cron`**
   - Restores: `/var/spool/cron/`.
8. **`projects`**
   - For each project archive inside the host archive (the newest of each
     project, as `host-backup` took them):
     - **Volumes:** each path matching `*/volumes/<name>/_data/` names a
       volume, whatever data root the old host used. The phase runs
       `docker volume create <name>` and restores that `_data` into the
       mountpoint docker reports. It never creates volume directories by
       hand, and refuses a volume that a running container is using.
     - **Files:** every other path in the project archive (compose file,
       env files, bind-mounted config) is restored to its original
       absolute path, through the same preview and apply.
   - Done when: each volume exists and is non-empty, and each project
     directory holds a compose file.
9. **`services`**
   - Re-enables and restarts `ssh`, `ufw`, `fail2ban`, `docker` and `cron`.
     It restarts `ufw` only if the restored rules allow the SSH port in use.
   - Restarts any restored unpackaged units that `etc` enabled.
   - Then it prints `compose-up <project> confirm`, through the wrapper,
     for the agent to propose. It does not run it.
   - Done when: those units are active.

**The `etc` phase allowlist** (paths under `/etc`; each restored only if
present in the archive):

| Group          | Paths                                                                                      |
| -------------- | ------------------------------------------------------------------------------------------ |
| SSH            | `ssh/sshd_config`, `ssh/sshd_config.d/`, `ssh/ssh_host_*` (keeps clients' host keys valid) |
| Privilege      | `sudoers.d/` (checked with `visudo -c` before the phase reports success)                   |
| Firewall       | `ufw/`, `default/ufw`                                                                      |
| Intrusion      | `fail2ban/`                                                                                |
| Docker         | `docker/daemon.json`                                                                       |
| Scheduling     | `cron.d/`, `crontab`                                                                       |
| Mail / reports | `aliases`, `msmtprc`, `postfix/`, `logwatch/`, `mailname`                                  |
| Updates        | `apt/apt.conf.d/50unattended-upgrades`, `apt/apt.conf.d/20auto-upgrades`                   |
| Logs           | `logrotate.d/`                                                                             |
| Services       | `systemd/system/*.service`, `*.timer`, `*.d/` that no package owns (`dpkg -S` misses)      |
| Hardening      | `sysctl.d/`, `security/limits.d/`, `modprobe.d/`, `apparmor.d/local/`                      |

**Everything else under `/etc` is not restored.** The preview ends with a
"differs, not restored" path list (paths only) so the agent can advise on
anything there by hand.

**Never restored:**

- `fstab`, `crypttab`
- `network/`, `netplan/`, `cloud/`
- `hostname`, `hosts`, `resolv.conf`
- `machine-id`
- `default/grub`, `kernel/`, `initramfs-tools/`
- `passwd`, `group`, `shadow`, `gshadow` as whole files. The `accounts`
  phase merges accounts from them instead.

**SSH safety.** After `etc` writes anything under `ssh/`:

- `sshd -t` must pass before `services` restarts sshd.
- The `etc` phase runs the ssh gate on the written configuration and puts
  `ssh/` back when it refuses (see `etc` above). When `ssh/` stays
  restored, it tells the operator not to reboot or restart ssh until
  `services` has run.
- The runner tells the operator to open a **second** session and test it
  before closing the current one.
- Restoring the old host keys means the `known_hosts` entry the operator
  accepted for the fresh box will now mismatch. The runner prints
  `ssh-keygen -R <host>` as an instruction for the operator to run locally.
  The runner never runs it.

### Agent's role (CLAUDE.md additions)

- The agent may run `restore-survey.sh`, including `--baseline`.
- The agent never runs `restore-host-backup.sh` or the runner. It
  hands the operator the exact phase commands the survey recommends, one or
  a few at a time, and re-runs the survey or status between them.
- After `services`, the agent proposes `compose-up <project> confirm`, with
  the usual confirmation. Then it runs the post-move checklist and the
  per-app status script.
- The agent never asks for, or reads, the runner's output beyond path
  lists and check lines.

### Testing

Tests are **tracked**, under `tests/`, so the restore path can be
re-proved whenever the backup format changes (builder's call: insurance
that cannot be re-tested decays). Nothing here needs docker on the
workstation.

- **Runner:** run under `fakeroot` with `--root` pointing at a temp tree,
  against a synthetic fixture archive the test builds. The fixture has fake
  `/etc` with allowlisted and never-restore paths, a fake `passwd`/`shadow`
  with one human account, `/home`, `/root`, a package list, and one nested
  project archive with a volume and a compose file. Every system command
  the runner calls (`apt-get`, `apt-cache`, `dpkg`, `useradd`, `usermod`,
  `systemctl`, `sshd`, `visudo`, `docker`) is a stub on `PATH` that records
  its arguments and exits as the test sets.
- **Must prove:**
  - Never-restore paths are untouched.
  - Previews contain no file contents.
  - `--backup-dir` holds every overwritten file.
  - A different distribution `ID` refuses before any write.
  - Cross-release mode: distribution sources are untouched; a third-party
    source has its codename rewritten (including `-security` style
    suffixes); a rewritten repo that fails `apt-get update` is rolled back
    and listed; a package-owned `/etc` file is listed for review, not
    copied, while an operator-created file beside it is restored.
  - The staging tree is gone after a normal exit and after an interrupt.
  - Existing accounts are unchanged.
  - A failing post-write check rolls the phase back, leaving the target
    tree identical to before the phase.
  - A failing staged-file check refuses before any write.
  - The apt filter drops kernel, bootloader, cloud and network packages
    and every `deinstall` line.
  - A phase with nothing to change is skipped without a prompt.
  - Login keys merge: a key present only on the host survives, an
    archive-only key is appended once (re-running adds nothing), and the
    preview shows no key body.
  - Group additions to an existing account appear in the preview and are
    applied only on yes; its UID, password and shell are unchanged.
- **Local scripts:** the fake ssh/scp harness, as for fetch. It covers name
  validation, checksum mismatch, the EXIT warning, and the survey's
  verdicts from canned baseline and current outputs, including
  unreachable.

- **Container integration (opt-in, added 2026-12-15):** when docker is
  reachable, `tests/integration/run.sh` runs the real runner as real root
  in throwaway `debian:trixie` and `debian:bookworm` containers. It never
  mounts the host docker socket, and never uses `--privileged`. Real
  `sshd -t`, real sudoers checks, real account creation, real ownership
  and modes, and a real `apt` install; docker inside stays stubbed.
- **On the live host (operator-run, acceptance):** run the restore with
  every phase offered and answer no to each. On a healthy host every
  preview should be empty or near-empty; anything else is a bug in the
  path mapping. This is the only real-system proof short of a spare VPS.
- **Command wording:** the project's agent deny rules match on strings such
  as `visudo`, `useradd`, `passwd` and `authorized_keys` in a shell
  command. Tests are invoked by script name, so those strings live only in
  file contents, never in the command line.

### Delivery order

1. `restore-survey.sh` first, so a baseline can be captured right away.
2. The runner and `restore-host-backup.sh`.
3. Docs (README prerequisites, CLAUDE.md rules).

### Left to the builder

- Exact flag spelling, output wording, and how the survey finds the
  primary IP.
- Whether the survey's comparison lives in shell or awk.
- The concrete threshold for "package count far below baseline". A
  suggestion: below 60% of the baseline.
