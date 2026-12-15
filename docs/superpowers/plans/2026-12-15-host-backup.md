# Host Backup Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add a `host-backup` wrapper action, plus a read-only listing for
it, and a human-run `fetch-host-backup.sh` that copies an archive to the
local machine.

**Architecture:**
- Two new cases in the root wrapper.
  - `host-backup` writes a root-only archive and prints how to retrieve it.
  - `host-backup-ls` lists the archives.
- Neither action can read an archive back out.
- Retrieval goes through a local script that the operator runs. It
  prompts once for their sudo password.

**Tech Stack:** bash, GNU tar, ssh/scp over the existing ControlMaster
helpers in `ssh-lib.sh`. The repo has no test framework, so tests are
`bash -n`, offline argument checks, and a live run on the host.

**Spec:** `docs/superpowers/specs/2026-12-15-host-backup-design.md`

## Global Constraints

- **Archive location and permissions:** `${BACKUP_ROOT}/host/<YYYYMMDD-HHMMSS>.tar.gz`.
  The directory is root:root 0700 and the file is 0600.
- **Retention:** keep the newest `BACKUP_KEEP` host archives.
- **Contents:**
  - Archive `/etc`, `/root`, `/usr/local/sbin`, `/var/spool/cron` and `/home`.
  - Exclude `/home/*/.cache`.
  - Add a `dpkg --get-selections` list generated at run time.
  - Add the newest archive of each `COMPOSE_PROJECTS` project, and never
    anything from `host/`.
- **Error handling:**
  - Skip missing paths rather than failing.
  - tar exit 1 is tolerated. Any higher exit fails and removes the
    partial file.
- **Gating:**
  - No arguments and no `confirm`.
  - Never stop a stack. The output says to run `compose-backup` first.
- **No export:** no action may print or stream archive contents.
- **Archive name validation:** `^[0-9]{8}-[0-9]{6}\.tar\.gz$`, the same
  regex `compose-backup-rm` uses.
- **Tracked files carry no host specifics:** no hostnames, usernames,
  IPs, or whitelist entries. Only `remote/claude-maint` (gitignored) holds
  real values.
- **Who runs what:** the agent never runs the install step or
  `fetch-host-backup.sh`. Both need the operator's password.

## Review Focus

1. **A staged copy left in a home directory by an interrupted fetch.**
   The next `host-backup` must not nest it, or archives would roughly
   double each run. Exclude `/home/*/[0-9]*-[0-9]*.tar.gz`. Task 1's live
   check covers this.
2. **`fetch-host-backup.sh` given a path or glob** (`../x`, `*.tar.gz`,
   `/etc/shadow`). It must refuse before any SSH or sudo call. Task 2
   step 1 covers this.
3. **The local destination already holds an archive with that name.**
   The script must refuse rather than overwrite a known-good copy. Task 2
   step 1 covers this.
4. **Checksum mismatch after scp.** Keep the staged remote copy, keep the
   local file for inspection, and exit non-zero. Task 2, verified by
   reading the code.
5. **No host archives yet.** `host-backup-ls` prints a "no backups"
   line, and `fetch-host-backup.sh` with no argument stops with a clear
   message. Task 1 and Task 2 step 1 cover this.

---

### Task 1: Wrapper actions `host-backup` and `host-backup-ls`

**Files:**
- Modify: `remote/claude-maint.sample`. Add a helper next to
  `do_compose_backup` (lines 100–206) and two cases after
  `compose-backup-rm` (around line 520). Update the usage line, around
  line 667.
- Modify: `remote/claude-maint` (gitignored). Make the same edits. The
  only remaining diff against the sample must be the pre-existing
  host-specific lines.
- Modify: `CLAUDE.md`. Add both actions to the action list after
  `compose-backup-rm` (around line 82), plus one short paragraph:
  - `host-backup` is non-destructive and stops nothing.
  - Its archive holds root-only secrets.
  - Retrieval is human-run through `fetch-host-backup.sh`.
  - `host-backup-ls` is read-only.

**Interfaces:**
- Produces:
  - `claude-maint host-backup` takes no arguments. stdout lists the
    archived paths, then `wrote: <path> (<size>)`, then the retrieval
    block, which contains the literal line
    `./fetch-host-backup.sh <archive-basename>`.
  - `claude-maint host-backup-ls` takes no arguments. It prints the
    header `ARCHIVE SIZE MODIFIED`, then one row per archive, newest
    first, with the basename in column 1. A blank line and a count line
    follow. With no archives it prints `no host backups (<dir>)`.
  - Task 2 parses `host-backup-ls`. It reads the first data row (line 2)
    and takes column 1.
- Internal:
  - Factor the retention code out of `do_compose_backup` (lines 201–205)
    into `prune_archives <dir>`, and call it from both backups.
  - `do_host_backup` builds the archive.

- [ ] **Step 1: Create the branch.** Run
  `git switch -c host-backup`.
- [ ] **Step 2: Implement `prune_archives` and `do_host_backup` in
  `remote/claude-maint.sample`.**
  - Staging: write the dpkg list into a `mktemp -d` directory. Clean it
    up with a `trap ... RETURN`.
  - Collect the newest project archives with
    `ls -1t "${BACKUP_ROOT}/${proj}"/*.tar.gz 2>/dev/null | head -1`
    over `"${!COMPOSE_PROJECTS[@]}"`.
  - Run a single tar:
    `tar -czf "$out" --exclude='/home/*/.cache' --exclude='/home/*/[0-9]*-[0-9]*.tar.gz' "${paths[@]}" -C "$tmp" pkg-selections.txt`.
  - Use the same rc handling as `do_compose_backup`.
  - Retrieval block printed after `wrote:`:
    1. `Retrieve it (run these yourself; step 1 asks for your password):`
    2. `  ./fetch-host-backup.sh <basename>`
    3. A manual equivalent using `${CALLER}`, the archive's date as
       `archive/YYYY-MM-DD/`, and the literal placeholder `<ssh-alias>`.
  - Also print a line telling the operator to run `compose-backup` first
    if they want a fresh project backup.
- [ ] **Step 3: Add the `host-backup` and `host-backup-ls` cases.**
  - Each calls `log` like its neighbours.
  - `host-backup-ls` mirrors `compose-backup-ls` (lines 458–485), with
    the directory set to `${BACKUP_ROOT}/host`.
  - Add both names to the usage line.
- [ ] **Step 4: Syntax check.** Run
  `bash -n remote/claude-maint.sample && echo OK`. Expected output: `OK`.
- [ ] **Step 5: Port to the real wrapper.**
  - Apply the identical edits to `remote/claude-maint`.
  - Run `bash -n remote/claude-maint && diff remote/claude-maint.sample remote/claude-maint`.
  - The diff must show only the hunks it showed before this task:
    header wording, `ALLOWED_SERVICES`, `ALLOWED_CONTAINERS`,
    `COMPOSE_PROJECTS`, and the auth-log comment.
- [ ] **Step 6: Leak check.** The host-specific tokens live in an untracked
  file, `.superpowers/leak-tokens.txt`, one extended regex per line: your
  hostnames, domains, usernames, and an IPv4 pattern. Never write them into
  a tracked file, this plan included. Run it over every added line on the
  branch, not selected files:
  `git diff <base>..HEAD | grep '^+' | grep -iEf .superpowers/leak-tokens.txt`.
  Expected output: nothing.
- [ ] **Step 7: Commit.**
  ```bash
  git add remote/claude-maint.sample CLAUDE.md docs/superpowers/specs/2026-12-15-host-backup-design.md docs/superpowers/plans/2026-12-15-host-backup.md
  git commit -m "Add host-backup and host-backup-ls wrapper actions"
  ```

### Task 2: `fetch-host-backup.sh`

**Files:**
- Create: `fetch-host-backup.sh` (tracked, mode 755).
- Modify: `README.md`.
  - Add a file-table row after `mark-mail-read.sh` (line 59).
  - Add a "Day-to-day usage" bullet (around line 92) saying the script is
    human-run, needs the sudo password, and writes to `archive/`, which
    is gitignored.

**Interfaces:**
- Consumes:
  - From `ssh-lib.sh`: `hostkeeper_ssh`, `hostkeeper_ssh_tty`,
    `HOSTKEEPER_SSH_OPTS`, `SSH_ALIAS`.
  - `REMOTE_MAINT_PATH` from `.env`.
  - `host-backup-ls` output, as defined in Task 1.
- Produces: `./fetch-host-backup.sh [archive]` exits 0 only when the
  local copy's sha256 matches the staged copy and the staged copy has
  been removed.

- [ ] **Step 1: Write the offline checks, then run them. They must fail
  before the script exists and pass after.**
  ```bash
  for a in '../x' '*.tar.gz' '/etc/shadow' '20261215-1200.tar.gz'; do
    ./fetch-host-backup.sh "$a" >/dev/null 2>&1; echo "$a -> $?"   # each: 1
  done
  ./fetch-host-backup.sh a b >/dev/null 2>&1; echo "two args -> $?"   # 1
  ```
  - Validation must run before `ssh-lib.sh` opens any connection.
    Validate first, then `source ./ssh-lib.sh`.
  - An existing destination file means refuse. The check runs after the
    archive name is known and before staging.
- [ ] **Step 2: Implement the script.**
  - Start with `set -euo pipefail` and `cd` to the script's own
    directory.
  - Read the archive from `$1`. If it's absent, run
    `sudo '$REMOTE_MAINT_PATH' host-backup-ls` through `hostkeeper_ssh`
    and take line 2, column 1. If no archives exist, exit 1 with a
    message.
  - `dest=archive/${arc:0:4}-${arc:4:2}-${arc:6:2}`, created with
    `mkdir -p`.
  - Stage the archive with `hostkeeper_ssh_tty`, running
    `sudo install -m 600 -o "$(id -un)" -g "$(id -gn)" /var/backups/hostkeeper/host/<arc> ~/<arc>`.
    - The path is hardcoded and must match `BACKUP_ROOT`; add a comment
      saying so.
    - This is the only password prompt.
  - Download with
    `scp "${HOSTKEEPER_SSH_OPTS[@]}" "$SSH_ALIAS:<arc>" "$dest/"`, then
    `chmod 600` the local file.
  - Compare the remote `sha256sum ~/<arc>` with the local `sha256sum`.
    - On a match, run `rm -f ~/<arc>` remotely and print the local path
      and checksum.
    - On a mismatch, print both checksums, leave both files in place,
      and exit 1.
  - Header comment: human-run only, and the archive holds root secrets,
    so keep it out of git and off shared drives.
- [ ] **Step 3: Rerun the step 1 checks.** Expected: every line ends in
  `1`. Also run `bash -n fetch-host-backup.sh`.
- [ ] **Step 4: Leak check.** Rerun the Task 1 step 6 command over the
  whole branch. Expected output: nothing.
- [ ] **Step 5: Commit.**
  ```bash
  git add fetch-host-backup.sh README.md
  git commit -m "Add fetch-host-backup.sh to retrieve host backups"
  ```

### Task 3: Deploy and verify live

No code changes, so nothing to commit. The operator does the
password-gated steps.

- [ ] **Step 1: Agent stages the wrapper.** Use the README "Updating the
  wrapper" staging command, which writes `~/claude-maint.new`.
- [ ] **Step 2: Operator installs it** with the README install command.
  Then the agent compares checksums using the README verify commands.
  They must match.
- [ ] **Step 3: Agent runs `host-backup-ls`.** Expected:
  `no host backups (...)`.
- [ ] **Step 4: Agent runs `host-backup`.** Expected:
  - the path list
  - `wrote: .../host/<ts>.tar.gz` at roughly 100–250M
  - the retrieval block
  - `host-backup-ls` now shows one row
- [ ] **Step 5: Operator runs `./fetch-host-backup.sh`** with no
  argument. Expected:
  - one password prompt
  - the checksum matches
  - the file lands under `archive/YYYY-MM-DD/`
  - the staged copy is gone, which `hostkeeper_ssh 'ls ~/*.tar.gz'`
    confirms
- [ ] **Step 6: Agent checks the archive using names only, never file
  contents.** Expected counts:
  - `home/*/.cache` entries: 0
  - `pkg-selections.txt`: 1
  - `var/backups/hostkeeper/host` entries: 0
  - at least 1 `var/backups/hostkeeper/<project>/` archive

  ```bash
  tar -tzf archive/<date>/<arc> | grep -cE '^home/[^/]+/\.cache/'
  tar -tzf archive/<date>/<arc> | grep -c '^pkg-selections.txt$'
  tar -tzf archive/<date>/<arc> | grep -c '^var/backups/hostkeeper/host/'
  ```
- [ ] **Step 7: Open a PR** from `host-backup`, following the repo's
  usual flow.
