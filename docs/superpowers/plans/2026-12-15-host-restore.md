# Host Restore Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A read-only survey the agent runs, plus a human-run, phased,
previewed restore of a `host-backup` archive onto a same-disk, partial,
fresh or newer-release host.

**Architecture:** Three tracked scripts.

- **`restore-survey.sh`** (local, agent-safe) collects non-secret facts
  over SSH and compares them with a saved baseline to reach a verdict.
- **`restore-host-backup.sh`** (local, human-run) uploads the archive and
  the runner, verifies both, and opens one `sudo` tty session.
- **`remote/restore-runner.sh`** (runs as root on the host) stages the
  archive and runs nine phases. Each phase works out its file list, shows
  an rsync preview, applies only on the word `yes` with a backup kept,
  then checks the result and rolls back if the check fails.

The runner can be sourced, so tests can call its functions directly.

**Tech Stack:** bash 5, rsync, coreutils. Tests are plain bash under
`tests/`. The runner tests use `fakeroot`, a target tree in a temp
directory, and stub system commands on `PATH`. No docker is needed on the
workstation.

**Spec:** `docs/superpowers/specs/2026-12-15-host-restore-design.md`

## Global Constraints

- **No host-specific facts in any tracked file, commit message or PR**:
  hostname, usernames, IPs, domains, whitelist entries. Before pushing, run
  the leak check `grep -c -i -E -f .superpowers/leak-tokens.txt <files>`;
  it must report 0.
- **The agent must never run `restore-host-backup.sh`, the runner, or
  `fetch-host-backup.sh` against the real host.** The tests drive them only
  through stubs.
- **Agent shell commands must not contain** `visudo`, `useradd`, `passwd`,
  `authorized_keys`, `ssh-keygen`, `/etc/sudoers` or `install-remote.sh`
  (the deny rules in `.claude/settings.json`). This covers commit messages,
  grep patterns and `git add` paths. So stub executables are generated at
  test time by `tests/stubs.sh` and are never tracked as files, and the
  tests are run by script name only.
- `BACKUP_ROOT` defaults to `/var/backups/hostkeeper`, which matches
  `remote/claude-maint.sample` and `fetch-host-backup.sh`.
- Archive names match `^[0-9]{8}-[0-9]{6}\.tar\.gz$`.
- Previews print paths and rsync change flags only, never file contents
  and never key bodies.
- Only the exact answer `yes` applies a phase. Anything else, including
  EOF, skips it.
- The phase order is fixed: `apt accounts sbin etc home root cron projects
  services`.
- Markdown follows the user's plain-text rules. Run `align_md_tables.py`
  on any table you edit.
- The test command is `bash tests/run-all.sh`. It exits 0 only if every
  test file passes.

## Review Focus

1. **Odd paths** in `/home` or `/root` (spaces, newlines, leading dashes)
   must restore correctly. File lists are NUL-separated (`--from0`).
   *Test: Task 2.*
2. **A symlinked `.ssh/authorized_keys`**, or a symlinked `.ssh` directory,
   on the host must never be followed by the key merge. The merge refuses
   and lists that account. *Test: Task 2.*
3. **An unknown, duplicated or misspelt phase name** must be refused before
   anything is staged or written. *Test: Task 2.*
4. **An archive missing `etc/os-release` or `pkg-selections.txt`** must be
   refused cleanly before any write, with the reason. *Test: Task 2 for
   os-release, Task 4 for the package list.*
5. **The old codename appearing inside a URL path segment** in a
   third-party source (for example `.../trixie-backports/`, or `trixie`
   inside `trixie-security`) must be rewritten. A longer word that merely
   contains it (for example `trixieish`) must be left alone. *Test:
   Task 4.*

---

### Task 1: Survey script, offline verdict, and test harness

**Files:**
- Create: `restore-survey.sh` (mode 755)
- Create: `tests/lib.sh`
- Create: `tests/run-all.sh`
- Create: `tests/test-survey.sh`
- Modify: `fetch-host-backup.sh`: add one reminder line after `ok:`.

**Interfaces:**
- Produces, in `tests/lib.sh`:
  - `t_eq <got> <want> <label>`
  - `t_grep <pattern> <file> <label>`
  - `t_nogrep <pattern> <file> <label>`
  - `t_file <path> <label>`
  - `t_nofile <path> <label>`
  - `t_done`, which prints `N passed, M failed` and exits 1 if anything
    failed
  - `T_TMP`, a fresh temp directory removed on exit
- Produces, in `restore-survey.sh`:
  - `--baseline`: collect facts and write
    `archive/<YYYY-MM-DD>/survey-baseline.txt`.
  - No flag: collect facts and compare them with the newest
    `archive/*/survey-baseline.txt`.
  - `--against FILE`: compare with that file instead.
  - `--compare BASE CUR`: offline mode with no SSH, used by the tests.
    The function behind it is `survey_verdict <base-file> <cur-file>`.
- The facts file is `key: value` lines with exactly these keys:
  - Reachability and OS: `reachable`, `os_id`, `os_pretty`, `codename`,
    `kernel`.
  - Host: `hostname`, `ipv4`, `ipv6`, `uptime`, `machine_id_mtime` (epoch
    seconds).
  - Wrapper: `wrapper_present` (`yes` or `no`), `wrapper_grant` (`yes` or
    `no`).
  - Tools: `tool_docker`, `tool_compose`, `tool_ufw`, `tool_fail2ban`,
    `tool_rsync`, each `yes` or `no`.
  - `pkg_count`.
  - `accounts`: sorted `name:uid` pairs, comma-joined.
  - `containers`: sorted names, comma-joined, or `-`.
- The verdict output begins with `verdict: <WORD>`. WORD is one of
  `UNREACHABLE`, `UNKNOWN`, `OTHER-DISTRIBUTION`, `CROSS-RELEASE`,
  `SAME-DISK`, `FRESH`, `PARTIAL`. Then come `differs: <key>` lines, then a
  `next:` block.

- [ ] **Step 1: Write the harness and `tests/test-survey.sh`.**

  The test writes a canned `base.txt` (every key above, with
  `pkg_count: 500`) and derives `cur.txt` variants from it with `sed`.

| Test            | `cur.txt` differs from base by                                                | Assertion                                                      |
| --------------- | ----------------------------------------------------------------------------- | -------------------------------------------------------------- |
| same            | nothing                                                                       | `verdict: SAME-DISK`                                           |
| unreachable     | `reachable: no`                                                               | `verdict: UNREACHABLE`; output contains `prerequisite`         |
| no-baseline     | base file missing                                                             | `verdict: UNKNOWN`                                             |
| other-distro    | `os_id: ubuntu`                                                               | `verdict: OTHER-DISTRIBUTION`                                  |
| cross           | `codename: forky`                                                             | `verdict: CROSS-RELEASE`; output contains `cross-release mode` |
| fresh           | `machine_id_mtime` +1000, `wrapper_present: no`, `pkg_count: 290` (under 60%) | `verdict: FRESH`                                               |
| partial         | `wrapper_present: no` only                                                    | `verdict: PARTIAL` and `differs: wrapper_present`              |
| fresh-threshold | as fresh but `pkg_count: 300` (exactly 60%)                                   | `verdict: PARTIAL`                                             |

  Precedence, in this order: UNREACHABLE, UNKNOWN, OTHER-DISTRIBUTION,
  CROSS-RELEASE, SAME-DISK, FRESH, PARTIAL. FRESH requires
  `pkg_count < 0.6 * base`.

- [ ] **Step 2: Run `bash tests/run-all.sh`.** Expected: FAIL, because
  `restore-survey.sh` does not exist.

- [ ] **Step 3: Implement `restore-survey.sh`.**
  - Parse arguments and run `--compare` before sourcing `ssh-lib.sh`.
  - Collect everything in **one** `hostkeeper_ssh` call that prints
    `key: value` lines. The wrapper probe is
    `sudo -n "$REMOTE_MAINT_PATH" disk`, expanded locally as in
    `fetch-host-backup.sh`.
  - Get `ipv4` and `ipv6` as the first global address on the default
    route's device: `ip -o -4 route show default` gives the `dev`, then
    `ip -o -4 addr show dev <dev> scope global`, and the same with `-6`.
    Print `none` when there is none. Never put a literal IP in the
    script, because the leak check's IPv4 pattern would flag it.
  - When the SSH call fails, print only `reachable: no`.
  - `--baseline` refuses to overwrite an existing file for the same day
    unless given `--force`.
- [ ] **Step 4: Add the reminder to `fetch-host-backup.sh`.** After the
  final `ok:` lines, add:
  `echo "tip: capture a restore baseline too: ./restore-survey.sh --baseline"`.
- [ ] **Step 5: Run `bash tests/run-all.sh`.** Expected: `test-survey.sh`
  reports `8 passed, 0 failed`, and the script exits 0.
- [ ] **Step 6: Commit.** Message: "Add restore-survey.sh with baseline
  capture and offline verdicts, plus a test harness".

### Task 2: Runner core: setup, phase engine, `sbin`, `home`, `root`, `cron`

**Files:**
- Create: `remote/restore-runner.sh` (mode 755)
- Create: `tests/stubs.sh`
- Create: `tests/fixture.sh`
- Create: `tests/test-runner-core.sh`

**Interfaces:**
- **CLI:** `restore-runner.sh [--root DIR] [--backup-root DIR] ARCHIVE
  [PHASE...]`.
- **Exit codes:**
  - 0: finished.
  - 1: refused before any write (bad arguments, not root, bad archive,
    other distribution, missing `etc/os-release`).
  - 2: a check failed and the phase was rolled back.
  - 130: interrupted.
- **Sourceable.** `rr_main "$@"` runs only when the file is executed, not
  when it is sourced.
- **Globals:**
  - `ROOT` (default `/`) and `BACKUP_ROOT`.
  - `STAGE=$BACKUP_ROOT/restore/<stem>` and `RUN_TS`.
  - `PRE_DIR=$BACKUP_ROOT/pre-restore/$RUN_TS`.
  - `MODE` (`normal` or `cross`), `OLD_CODENAME` and `NEW_CODENAME`.
- **Functions** later tasks use:
  - `rr_preview <phase> <list0> <src> <dst>`: prints itemized lines and
    sets `PREVIEW_COUNT`.
  - `rr_confirm <phase>`: reads one stdin line; returns 0 only for `yes`.
  - `rr_apply <phase> <list0> <src> <dst>`: rsync with `--backup`, backups
    in `$PRE_DIR/<phase>/`, itemize log appended to `$PRE_DIR/<phase>.log`.
  - `rr_rollback <phase>`: puts backups back, deletes files the log
    records as created (`>f+++++++++`), and removes directories it created
    if they are left empty.
  - `rr_is_pkg_owned <host-abs-path>`: 0 when owned. The path has no
    `ROOT` prefix. It uses `dpkg-query -S` and the `Conffiles` field from
    `dpkg-query -W`.
  - `rr_run_phase <name>`: the generic flow of list, preview, `already
    done` when the count is 0, confirm, apply, check, then rollback and
    exit 2 if the check fails.
  - The phase functions themselves are `rr_phase_<name>`.
- **`tests/stubs.sh`:** `stubs_install <bindir> <statedir>` generates
  `apt-get`, `apt-cache`, `dpkg`, `dpkg-query`, `useradd`, `usermod`,
  `chpasswd`, `systemctl`, `sshd`, `visudo`, `docker` and `ufw`. Each
  appends `<name> <args>` to `<statedir>/calls.log` and behaves as these
  environment variables say:

| Variable               | Effect                                                          |
| ---------------------- | --------------------------------------------------------------- |
| `STUB_SSHD_PRE_RC`     | `sshd -t -f <file>` exit code (staged check), default 0         |
| `STUB_SSHD_POST_RC`    | `sshd -t` exit code (post-write check), default 0               |
| `STUB_SSHD_PORT`       | Port printed by `sshd -T` as `port N`, default 22               |
| `STUB_SUDOCHK_PRE_RC`  | `visudo -cf <file>` exit code (staged check), default 0         |
| `STUB_SUDOCHK_POST_RC` | `visudo -c` exit code (post-write check), default 0             |
| `STUB_OWNED`           | File of package-owned paths, for `dpkg-query`                   |
| `STUB_APT_FAIL_URL`    | `apt-get update` prints an `E:` line naming this URL, exits 100 |
| `STUB_INSTALLED`       | Package list that `dpkg --get-selections` reports               |
| `STUB_DOCKER_INUSE`    | Volume names that `docker ps --filter volume=` reports          |

  - The `docker volume inspect` stub creates and prints
    `$ROOT/var/lib/docker/volumes/<name>/_data`.
  - The `useradd` stub appends a line to `$ROOT/etc/passwd`.
- **`tests/fixture.sh`:**
  - `fx_archive <dir> [--id ID] [--codename C] [--no-os-release]` builds a
    host-backup-shaped `YYYYMMDD-HHMMSS.tar.gz` and prints its path.
  - `fx_root <dir> [--codename C]` builds a target tree.
  - Every fixture file's contents include the sentinel
    `SENTINEL-CONTENT-7f3a`.

- [ ] **Step 1: Write `tests/test-runner-core.sh`.** Run the runner under
  `fakeroot` with `--root`, `--backup-root` and the stubs first on `PATH`,
  feeding answers on stdin. Tests:
  - **Refusals before any write.** Each of these exits 1 and creates no
    `$BACKUP_ROOT/restore`: not root (run without `fakeroot`); bad archive
    name; a phase named twice; an unknown phase; `--id ubuntu`;
    `--no-os-release`.
  - **Staging.** After a normal run the archive sits at
    `$BACKUP_ROOT/host/<name>` with mode 600, the original is gone, and
    `$STAGE` does not exist.
  - **Interrupt.** Start the runner with stdin from a FIFO, wait for its
    first prompt, then `kill -INT`. Exit 130, and `$STAGE` is gone.
  - **`home` with a `yes` answer.**
    - A host-only file survives.
    - An archived file that differs is overwritten, and its old version is
      in `$PRE_DIR/home/`.
    - A file named `a b`, a file named `-x`, and a file whose name contains
      a newline are all restored.
  - **Running `home` again** prints `already done` and reads no stdin.
  - **Answering `no`** changes nothing.
  - **Key merge.**
    - A host key line is kept, and an archive-only key is appended once.
    - Running again appends nothing.
    - The preview shows the type and comment, not the key body.
    - A host `.ssh/authorized_keys` that is a symlink is refused, listed,
      and left untouched, and so is a symlinked `.ssh` directory.
  - **Rollback.** For `sbin`, force the check to fail by having the
    fixture's check hook return nonzero, which the runner allows through
    `RR_TEST_FAIL_CHECK=sbin`. The target tree must then match its pre-run
    state exactly (compare `find -printf` listings and checksums), and the
    exit code is 2.
  - **No content leaks.** Across every run in this file, the collected
    stdout and stderr never contain `SENTINEL-CONTENT-7f3a`.
- [ ] **Step 2: Run `bash tests/run-all.sh`.** Expected: FAIL, because the
  runner does not exist.
- [ ] **Step 3: Implement the runner core.**
  - **Setup.** Do argument and phase validation, then the root check
    (`EUID`), then the name check, and only then any filesystem change.
    - Install the archive with `install -D -m 600`, then remove the
      original.
    - Extract with `tar -xzf` into `$STAGE`, with the directory at mode
      700.
    - Use `trap` on EXIT, INT and TERM to remove `$STAGE`.
  - **Release check** (the shared helper):
    - Compare the staged `etc/os-release` with `$ROOT/etc/os-release`: a
      different `ID` exits 1; the same `ID` with a different
      `VERSION_CODENAME` sets `MODE=cross`.
    - Print a cross-release banner that names both releases.
  - **Phase lists:**
    - `sbin` restores `usr/local/sbin`.
    - `home` restores `home`, excluding every `*/.ssh/authorized_keys`.
    - `root` restores `root` with the same exclusion.
    - `cron` restores `var/spool/cron`.
    - Lists are built with `find -print0`.
  - **Done checks:** `sbin` checks that each listed file exists at the
    target. `home`, `root` and `cron` have none, and always pass.
  - **Key merge** (`rr_merge_keys`): runs as part of `home` and `root`.
    - Its preview prints `key + <account> <type> <comment>`.
    - It refuses `-L` paths.
    - It sets ownership from the parent home's owner, mode 600 on the file
      and 700 on `.ssh`.
  - **Order.** With no phases named, offer every phase in the fixed order.
    Phases not yet implemented print `not implemented` and are skipped;
    later tasks remove that.
- [ ] **Step 4: Run `bash tests/run-all.sh`.** Expected: PASS for all
  tests in `test-runner-core.sh`.
- [ ] **Step 5: Commit.** Message: "Add the restore runner core: staging,
  phase engine with preview, backup and rollback, and home/root/cron/sbin
  phases".

### Task 3: `etc` phase

**Files:**
- Modify: `remote/restore-runner.sh`: add `rr_phase_etc` and
  `rr_etc_list`.
- Modify: `tests/fixture.sh` if new fixture paths are needed.
- Create: `tests/test-runner-etc.sh`

**Interfaces:**
- Consumes the Task 2 engine.
- `rr_etc_list` prints NUL-separated paths under `etc/`, built from the
  spec's allowlist table, copied verbatim into a `RR_ETC_ALLOW` array of
  globs.
- Systemd units are included only when `rr_is_pkg_owned` says no.
- In cross mode, every package-owned path is dropped from the list and
  printed under `review by hand:`.

- [ ] **Step 1: Write the tests.**
  - **Never-restore paths are untouched.** The fixture archive holds
    different `etc/fstab`, `etc/hostname`, `etc/hosts`, `etc/machine-id`,
    `etc/network/interfaces`, `etc/passwd` and `etc/default/grub`. After
    `etc` is applied, each of these is byte-identical to the target's
    original.
  - **"Differs, not restored".** The output lists those paths under
    `differs, not restored:`, as paths only.
  - **Allowlisted files are restored:** `etc/ssh/sshd_config.d/x.conf`,
    `etc/ufw/user.rules`, `etc/fail2ban/jail.local`,
    `etc/sudoers.d/90-test` and `etc/ssh/ssh_host_ed25519_key`.
  - **Staged-file check fails** (`STUB_SUDOCHK_PRE_RC=1`): exit 2, and
    the target tree is identical to before the phase. Nothing was
    written, so `$PRE_DIR/etc/` is absent.
  - **Post-write check fails** (`STUB_SSHD_POST_RC=1`): exit 2, and the
    target tree is identical to before the phase.
  - **Unpackaged units.** An unpackaged `etc/systemd/system/foo.service`
    with a `multi-user.target.wants/foo.service` link in the archive is
    restored, and `calls.log` shows `systemctl daemon-reload` and
    `systemctl enable foo.service`. A unit listed in `STUB_OWNED` is not
    restored.
  - **Docker restart.** When `etc/docker/daemon.json` changes,
    `calls.log` shows `systemctl restart docker`. When it doesn't change,
    there is no restart.
  - **Cross mode** (the archive is `--codename trixie`, the root
    `--codename forky`, and `STUB_OWNED` lists `/etc/fail2ban/jail.conf`):
    `etc/fail2ban/jail.conf` is unchanged and listed under
    `review by hand:`, while `etc/fail2ban/jail.local` is restored.
  - **SSH reminder.** After writing anything under `etc/ssh/`, the output
    contains `open a second session` and the line
    `ssh-keygen -R <host>`, as an instruction. The stub `calls.log`
    contains no `ssh-keygen` call.
  - **No content leaks:** the sentinel check from Task 2.
- [ ] **Step 2: Run `bash tests/run-all.sh`.** Expected: the new tests
  FAIL with `not implemented`.
- [ ] **Step 3: Implement.**
  - The pre-write checks run `visudo -cf` on each staged `sudoers.d` file
    and `sshd -t -f` on the staged `sshd_config`.
  - The post-write checks are `sshd -t` and `visudo -c`.
  - The `wants` links come from the archive's `etc/systemd/system/*.wants/`
    entries that point at restored units.
- [ ] **Step 4: Run `bash tests/run-all.sh`.** Expected: PASS.
- [ ] **Step 5: Commit.** Message: "Add the etc restore phase: allowlist,
  pre- and post-write checks with rollback, unit enabling, cross-release
  review list".

### Task 4: `apt` phase

**Files:**
- Modify: `remote/restore-runner.sh`: add `rr_phase_apt`,
  `rr_pkg_filter`, and `rr_rewrite_codename <file> <old> <new>`.
- Create: `tests/test-runner-apt.sh`

**Interfaces:**
- `rr_pkg_filter < pkg-selections.txt` prints only `install` lines, minus
  these name globs:

  ```text
  linux-image-* linux-headers-* linux-modules-* grub* shim* cloud-*
  netplan* ifupdown* network-manager* qemu-guest-agent open-vm-tools*
  ```

- `rr_rewrite_codename <file> <old> <new>` replaces `old` with `new`
  wherever `old` is a whole token. Token boundaries are the start, the end,
  whitespace, `/`, `-`, `:` and `"`.
  - `trixie-security` becomes `forky-security`.
  - `/trixie-backports/` becomes `/forky-backports/`.
  - `trixieish` is left unchanged.

- [ ] **Step 1: Write the tests.**
  - **Filter.** The input holds `linux-image-amd64 install`,
    `grub-pc install`, `cloud-init install`, `vim deinstall`,
    `curl install` and `docker-ce install`. The output is exactly
    `curl install` and `docker-ce install`.
  - **Rewrite.** Feed the three cases from the Interfaces block, one per
    line, and check each result.
  - **Normal mode, `yes`.**
    - `sources.list.d/docker.list` and `keyrings/docker.gpg` are restored.
    - `calls.log` shows, in order: `apt-get update`, `apt-cache dumpavail`,
      `dpkg --merge-avail`, `dpkg --set-selections`, then
      `apt-get -y dselect-upgrade`.
    - `calls.log` never shows `dpkg --clear-selections`.
    - The set-selections input equals the filtered list.
  - **Cross mode.**
    - `$ROOT/etc/apt/sources.list.d/debian.sources` is byte-identical to
      before.
    - The restored `docker.list` contains `forky` and no `trixie`.
    - The preview shows the rewritten repository line.
  - **Cross mode, rewritten repo fails** (`STUB_APT_FAIL_URL` is the docker
    URL): `docker.list` is absent from the target, it is listed as
    `rolled back: sources.list.d/docker.list`, and the phase still exits 0.
  - **Done check.** Packages missing from `STUB_INSTALLED` after the
    upgrade are printed under `unavailable:`, and that is not a failure.
  - **Missing list.** An archive without `pkg-selections.txt` makes `apt`
    refuse with `no package list in archive`, and nothing is written.
- [ ] **Step 2: Run `bash tests/run-all.sh`.** Expected: FAIL.
- [ ] **Step 3: Implement.**
  - The apt config list is the spec's paths.
  - In cross mode, drop `sources.list`, `sources.list.d/debian.sources`
    (or any `*.sources` file whose `URIs` field is a debian.org host) and
    the `debian-archive-*` keyrings.
  - Copy third-party source files to a temporary staging copy and rewrite
    them there before the preview.
  - Map an `apt-get update` `E:` line to its file by matching the URL
    against the restored source files.
- [ ] **Step 4: Run `bash tests/run-all.sh`.** Expected: PASS.
- [ ] **Step 5: Commit.** Message: "Add the apt restore phase: filtered
  package selections and cross-release source rewriting".

### Task 5: `accounts` phase

**Files:**
- Modify: `remote/restore-runner.sh`: add `rr_phase_accounts`.
- Create: `tests/test-runner-accounts.sh`

**Interfaces:**
- Archived human accounts are those with UID 1000–59999 in the staged
  `etc/` account files.
- The preview lines are:
  - `account + <name> uid=<uid>` for a missing account.
  - `account <name> +group <g>` for a group addition.
  - `warn: <name> exists with uid <a>, archive has <b>`.
- A missing account is created with `useradd` using `-u`, `-g` (the
  primary group is created first with the archived GID if it is missing),
  `-d`, `-s` and `-M`.
- The password hash is set through `chpasswd -e` on **stdin**, never in
  argv.

- [ ] **Step 1: Write the tests.**
  - **Missing account, answered `yes`.**
    - `calls.log` has `useradd` with the archived UID and shell.
    - `chpasswd -e` is called, and the hash does not appear in any argv
      line.
    - The stub's stdin capture holds `name:hash`.
  - **Existing account, different UID.**
    - The output has the warning.
    - There is no `useradd`, and no `usermod` call changing UID, shell or
      password.
    - The account is added with `usermod -aG docker` only when the target
      has a `docker` group. A group missing on the target is not added.
  - **Answered `no`:** no `useradd`, `usermod` or `chpasswd` calls.
  - **Running again** after `yes` prints `already done`.
  - **No content leaks:** the sentinel check, plus the archived hash
    string, never appear in the output.
- [ ] **Step 2: Run `bash tests/run-all.sh`.** Expected: FAIL.
- [ ] **Step 3: Implement.** Read the account files from `$STAGE/etc/`
  and the target's from `$ROOT/etc/`. This phase does not use rsync, so it
  has its own preview, confirm and apply, using `rr_confirm`.
- [ ] **Step 4: Run `bash tests/run-all.sh`.** Expected: PASS.
- [ ] **Step 5: Commit.** Message: "Add the accounts restore phase: create
  missing human accounts, add archived group memberships".

### Task 6: `projects` and `services` phases

**Files:**
- Modify: `remote/restore-runner.sh`: add `rr_phase_projects` and
  `rr_phase_services`.
- Create: `tests/test-runner-projects.sh`

**Interfaces:**
- **Nested archives** are found at
  `$STAGE/${BACKUP_ROOT#/}/<proj>/*.tar.gz`, one per project. Each is
  extracted to `$STAGE/.projects/<proj>/`.
- **Volumes:**
  - Every directory matching `*/volumes/<name>/_data` is a volume, called
    `<name>`.
  - The phase runs `docker volume create <name>`, gets the mountpoint
    from `docker volume inspect -f '{{.Mountpoint}}' <name>`, and rsyncs
    into that mountpoint. The mountpoint is used as given, with no `ROOT`
    prefix.
  - A volume is refused if `docker ps -q --filter volume=<name>` is
    non-empty.
- **Files:** every other path in the project archive goes to `$ROOT`.
- **`services`:**
  - Runs `systemctl enable --now` for `ssh`, `fail2ban`, `docker` and
    `cron`, plus the units Task 3 enabled.
  - Restarts `ufw` only if `$ROOT/etc/ufw/user.rules` holds an ACCEPT rule
    for the port in `sshd -T`'s `port` line.
  - Then prints `next: sudo <wrapper> compose-up <proj> confirm` for each
    project. It never runs it.

- [ ] **Step 1: Write the tests.**
  - **One project with volume `p_data` and a compose file under
    `root/app/`.**
    - `calls.log` shows `docker volume create p_data`.
    - The volume's file lands in the stub mountpoint.
    - `root/app/docker-compose.yml` is restored.
  - **Volume in use** (`STUB_DOCKER_INUSE=p_data`): refused and listed;
    no write into the mountpoint.
  - **`services`, rules allow the port** (`STUB_SSHD_PORT=2222`, and
    `user.rules` allows 2222): `systemctl restart ufw` is called.
  - **`services`, rules don't allow it:** no ufw restart, and a
    `warn: ufw rules do not allow ssh port 2222` line.
  - **Output** has `compose-up <proj> confirm` and no `docker compose up`
    call.
  - **No content leaks:** the sentinel check.
- [ ] **Step 2: Run `bash tests/run-all.sh`.** Expected: FAIL.
- [ ] **Step 3: Implement.** Remove the `not implemented` fallback from
  the engine, now that every phase exists.
- [ ] **Step 4: Run `bash tests/run-all.sh`.** Expected: every test file
  passes.
- [ ] **Step 5: Commit.** Message: "Add the projects and services restore
  phases".

### Task 6b: Container integration test (real root, opt-in)

Added 2026-12-15 at the operator's request, once Docker Desktop's WSL
integration was enabled. It proves, as real root on a real Debian
userland, what the `fakeroot` and stub tests cannot.

**Files:**
- Create: `tests/integration/run.sh`, the opt-in entry point. It is not
  picked up by `run-all.sh`.
- Create: `tests/integration/in-container.sh`, which runs inside the
  container.
- Create: `tests/integration/Dockerfile`, based on `debian:${RELEASE}`,
  with `rsync`, `openssh-server`, `sudo`, `perl` and `ca-certificates`
  installed.
- Modify: `README.md` only if Task 8 has not run yet. Otherwise leave
  it for Task 8.

**Interfaces:**
- **Run with** `bash tests/integration/run.sh`.
  - If `docker info` fails, it prints `skipped: docker not reachable` and
    exits 0.
  - `DOCKER` overrides the command, for example
    `DOCKER="sg docker -c docker"`. That's needed when the session
    predates docker-group membership.
- **Consumes** `tests/fixture.sh` (`fx_archive`) and `tests/lib.sh`.
  Fixture options may be extended additively.
- **Container rules:**
  - Containers are `--rm`, never `--privileged`, and **never** have the
    host docker socket mounted.
  - The repo is mounted read-only.
  - Docker *inside* the container stays stubbed (`tests/stubs.sh` docker
    stub only). Every other command is real.

- [ ] **Step 1: Write the tests** (`in-container.sh`, using `tests/lib.sh`
  asserts). The container is `debian:trixie` and the archive is a trixie
  fixture.
  - **`accounts`:**
    - The archived account is created with the archived UID and shell.
    - Its `/etc/shadow` hash field equals the archived hash.
    - No `ps` snapshot taken during apply shows the hash.
  - **Ownership by name:** a `/home/<acct>` file whose archived UID
    differs from the container UID for that name ends up owned by the
    container's UID for that name.
  - **Ancestor modes:** after `sbin cron`, `/usr`, `/usr/local`, `/var`
    and `/var/spool` keep their pre-run modes.
  - **`etc`, valid config:** the real `sshd -t` passes, and the restored
    `sshd_config.d` drop-in and host keys are present with the archived
    modes.
  - **`etc`, broken sudoers drop-in in the archive:** the real sudoers
    check refuses the staged file, nothing is written, and the exit code
    is 2.
  - **`etc`, archived sshd drop-in that fails real `sshd -t`:**
    `etc` exits 2 and `/etc` is identical to before the run (find
    listing plus checksums).
  - **`apt`:** the archived selection `tree install` installs for real.
    If `apt-get update` fails because there is no network, print
    `skipped: no network` for this case only.
- [ ] **Step 2: Add the cross-release case.** Use the same trixie archive
  in a `debian:bookworm` container.
  - The banner names both releases.
  - The container's `debian.sources` or `sources.list` is unchanged.
  - A package-owned `/etc` file is listed under `review by hand:`,
    not copied.
- [ ] **Step 3: Run `DOCKER="sg docker -c docker" bash
  tests/integration/run.sh`.** Expected: FAIL first wherever the runner
  has a real-system gap. A case that passes immediately is fine, because
  this task tests existing code; record which cases passed on first run.
  Any real bug found is fixed in `remote/restore-runner.sh` under TDD,
  with the container case as the failing test.
- [ ] **Step 4: Run it again, and also run `bash tests/run-all.sh`.**
  Expected: both pass.
- [ ] **Step 5: Commit.** Message: "Add an opt-in container integration
  test that runs the restore phases as real root".

### Task 7: `restore-host-backup.sh` (local, human-run)

**Files:**
- Create: `restore-host-backup.sh` (mode 755)
- Create: `tests/test-restore-local.sh`

**Interfaces:**
- **CLI:** `restore-host-backup.sh <local-archive-path> [phase ...]`.
- **Remote names:** `~/<arc>`, `~/<arc>.part`, `~/restore-runner.sh` and
  `~/restore-runner.sh.part`.
- **Run line:** `hostkeeper_ssh_tty "sudo bash ~/restore-runner.sh ~/<arc>
  <phases>"`.
- **Phases** are checked locally against the fixed list before any
  connection.

- [ ] **Step 1: Write the test.**
  - **Setup.**
    - Copy `restore-host-backup.sh`, `ssh-lib.sh` and
      `remote/restore-runner.sh` into `$T_TMP/repo`.
    - Write a fake `.env` there with `SSH_ALIAS=fakehost`,
      `REMOTE_MAINT_PATH=/fake/claude-maint`, `TMUX_SESSION=t` and
      `MAIL_USER=u`. This is a test fixture, never the real file.
    - Put fake `ssh` and `scp` on `PATH`, backed by a fake remote home
      directory.
    - The fake `ssh` answers `-O check` with 0, runs `sha256sum` against
      the fake home, and records the `sudo bash` line instead of running
      it.
  - **Cases:**
    - A bad name, a missing file and an unknown phase each exit 1 before
      any ssh call. The fake `ssh` log stays empty.
    - **Happy path.** The fake home ends with `<arc>` and
      `restore-runner.sh`, with no `.part` left. The recorded line is
      `sudo bash ~/restore-runner.sh ~/<arc> etc home`.
    - **Checksum mismatch.** A fake `scp` that corrupts the copy makes the
      script exit 1 with `CHECKSUM MISMATCH`, and the recorded `sudo` line
      is absent.
    - **Interrupted after upload** (the fake `ssh` fails on the `sudo bash`
      line): the stderr warning names both remote files and prints
      `rm -f ~/<arc> ~/restore-runner.sh`.
- [ ] **Step 2: Run `bash tests/run-all.sh`.** Expected: FAIL.
- [ ] **Step 3: Implement.**
  - Mirror `fetch-host-backup.sh`: validate before sourcing `ssh-lib.sh`,
    upload with `.part` then sha256 then rename, and keep the EXIT-trap
    warning.
  - The header comment states HUMAN-RUN ONLY, with the same reasoning as
    fetch's.
  - The runner deletes the archive from the home when it stages it. So
    the local script's trap warns only if `~/<arc>` or the runner still
    exists after the session, which it checks with one `hostkeeper_ssh`
    `ls`.
- [ ] **Step 4: Run `bash tests/run-all.sh`.** Expected: PASS.
- [ ] **Step 5: Commit.** Message: "Add restore-host-backup.sh, the
  human-run uploader that starts the restore runner".

### Task 8: Docs

**Files:**
- Modify: `CLAUDE.md`, next to the `host-backup` paragraph.
- Modify: `README.md`: add file-table rows for the three scripts and
  `tests/`, and a "Restoring a host" section.

- [ ] **Step 1: Update `CLAUDE.md`.** Add one paragraph:
  - The agent may run `./restore-survey.sh`, including `--baseline`.
  - It never runs `restore-host-backup.sh` or `remote/restore-runner.sh`.
  - It hands the operator the phase commands the survey's `next:` block
    gives, a few at a time, and re-runs the survey or status between them.
  - After `services`, it proposes `compose-up <project> confirm` under the
    usual confirmation rule.
  - It asks the operator for, or reads, only path lists and check lines
    from the runner.
- [ ] **Step 2: Update `README.md`.**
  - The section lists the spec's three manual prerequisites verbatim in
    substance: user with the old name and UID, the ssh config `HostName`
    plus the stale `known_hosts` entry, and `rsync`.
  - Then the flow: survey, then restore with phases, then `compose-up`,
    then the post-move checklist.
  - Mention `bash tests/run-all.sh`.
  - Mention the acceptance run on a healthy host: offer every phase and
    answer no to each; the previews should be empty or close to it.
- [ ] **Step 3: Align and check.**
  - Run `python3 ~/.claude/scripts/align_md_tables.py README.md`.
  - Run the leak check over every file changed on the branch. Expected:
    0.
  - Run `bash tests/run-all.sh`. Expected: PASS.
- [ ] **Step 4: Commit.** Message: "Document the restore survey and the
  human-run restore".
