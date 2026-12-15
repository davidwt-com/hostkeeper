# Host backup action — design

Status: approved 2026-12-15. Small change: short design.

## Intent

A host is about to move data centers (or otherwise be rebuilt). The
existing `compose-backup` covers one compose project's volumes and config,
but not the rest of the system: `/etc`, users' home directories, cron
jobs, the wrapper itself, the package list. Recreating that by hand is
the expensive part of a rebuild. Add a wrapper action that captures it,
and make getting the archive off the host a short, repeatable sequence.

## Goals

- One wrapper action, `host-backup`, that writes a single archive holding
  everything needed to rebuild the host on a fresh install of the same
  distribution, apart from container images (they are re-pulled).
- The action's output ends with the exact retrieval steps, archive name
  filled in, so the operator never has to work them out.
- A tracked local helper, `fetch-host-backup.sh`, that runs those steps
  end to end, with the operator typing their sudo password once.

## Non-goals

- No export action: the passwordless grant must not be able to read an
  archive back out (see Approaches).
- No encryption, no automated restore, no scheduling.
- Not a disk image. Container images are not archived.

## Anti-goals

- Anything that lets the NOPASSWD grant read root-only data (password
  hashes, SSH host keys, application keys) without a password. That would
  turn "can run maintenance actions" into "can read every root secret".

## Approaches

| Option              | Off-host step                                               | Trade-off                                                    |
| ------------------- | ----------------------------------------------------------- | ------------------------------------------------------------ |
| **A. Create only**  | Operator copies the archive out with their password         | Security model unchanged; retrieval stays a manual step      |
| B. Plain export     | Wrapper streams the archive to stdout                       | Fully automatic, but the grant can read every root secret    |
| C. Encrypted export | Wrapper encrypts to an `age` public key, streams ciphertext | Automatic and safe, but adds `age` and a private key to keep |

**Chosen: A.** The operator picked it; the retrieval step is softened by
printing the commands and by the local helper instead.

## Design

### `claude-maint host-backup`

- No arguments; no `confirm` (like `compose-backup`, it only writes into
  the backup root).
- Archives, into `${BACKUP_ROOT}/host/<YYYYMMDD-HHMMSS>.tar.gz` (dir 0700,
  file 0600, root-owned):
  - `/etc`, `/root`, `/usr/local/sbin`, `/var/spool/cron`, `/home`
  - excluding `/home/*/.cache`
  - a package selection list (`dpkg --get-selections`) generated at run
    time, stored inside the archive
  - the newest archive of each `COMPOSE_PROJECTS` project under
    `${BACKUP_ROOT}/<project>/`, not all of them, and never `host/` itself
- Paths that do not exist are skipped, not fatal.
- tar exit 1 ("file changed while reading") is tolerated, as in
  `do_compose_backup`; higher exits fail and remove the partial file.
- Keeps the newest `BACKUP_KEEP` host archives.
- Does not stop any stack. Its output says to run `compose-backup` first
  for a fresh, consistent project backup.
- Ends by printing the retrieval steps with real values: the archive path,
  the calling user (`logname`, as the wrapper's `CALLER`), today's date
  folder. The SSH alias is unknown on the host, so it is a placeholder.

### `fetch-host-backup.sh [archive]`

- Tracked, generic; sources `ssh-lib.sh` for the alias and connection.
- With no argument, fetches the newest host archive.
- Steps:
  1. Stage: `sudo install -m 600` the archive into the caller's home on
     the host, through `hostkeeper_ssh_tty` so the operator types the
     sudo password.
  2. Download to `archive/<YYYY-MM-DD>/` (gitignored) with `scp`.
  3. Compare sha256 of the staged and local copies.
  4. Remove the staged copy on the host only if they match.
- Run by the operator, never by the agent: it needs a password and the
  archive holds secrets.

### Docs and deployment

- Add the action to `remote/claude-maint.sample`, the action list in
  `CLAUDE.md`, and the README.
- The real wrapper is updated locally and installed through the usual
  staging plus password-gated install.

## Left to the builder

- How the newest archive is found when `fetch-host-backup.sh` is given no
  argument (the wrapper has no `host-backup-ls`; a listing action or a
  name printed by `host-backup` are both acceptable).
- Exact output wording.
