#!/usr/bin/env bash
# Synthetic host-backup archive and target tree for the restore-runner tests.
# Source it, then:
#
#   fx_archive <dir> [--id ID] [--codename C] [--no-os-release]
#              [--os-release-symlink] [--usr-lib-os-release]
#       builds <dir>/YYYYMMDD-HHMMSS.tar.gz shaped like a host-backup archive
#       (members are relative paths: etc/, home/, root/, usr/local/sbin/,
#       var/spool/cron/, the nested per-project archive under
#       var/backups/hostkeeper/<proj>/, and pkg-selections.txt) and prints its
#       path. --os-release-symlink stores etc/os-release the way a real Debian
#       host does: a symlink to ../usr/lib/os-release, whose target host-backup
#       does not archive. --usr-lib-os-release adds that target.
#
#   fx_root <dir> [--codename C]
#       builds a target tree (the "fresh host") to restore into.
#
# Every fixture file's contents include FX_SENTINEL, so a test can prove that
# no runner output ever carries file contents. Key bodies carry it too, so the
# same check proves no key body is printed. All mtimes are pinned, so two
# archives built from the same options are identical in content and times.

FX_SENTINEL=SENTINEL-CONTENT-7f3a
FX_NAME=20261201-030405.tar.gz
FX_MTIME='2026-12-01 03:04:05'

# Key lines. The shared key is on both sides; the host-only key only on the
# target; the archive-only ones only in the archive.
FX_KEY_SHARED="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5-SHARED-${FX_SENTINEL} alice@laptop"
FX_KEY_HOSTONLY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5-HOSTONLY-${FX_SENTINEL} alice@newbox"
FX_KEY_ARCHONLY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5-ARCHONLY-${FX_SENTINEL} alice@oldbox"
FX_KEY_OPTS="no-pty,command=\"/usr/bin/true\" ssh-rsa AAAAB3NzaC1yc2E-OPTS-${FX_SENTINEL} deploy key"
# An option whose quoted value holds an ssh- token: the type must still be
# found by the exact key-type names, or the body ends up in the preview.
FX_KEY_AGENTOPT="command=\"exec ssh-agent\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5-AGENTOPT-${FX_SENTINEL} alice@agent"
FX_KEY_BOB="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5-BOB-${FX_SENTINEL} bob@oldbox"
FX_KEY_CAROL="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5-CAROL-${FX_SENTINEL} carol@oldbox"
FX_KEY_ROOT="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5-ROOT-${FX_SENTINEL} root@oldbox"

# _fx_file <path> <mode> <line>: a file holding <line> and a sentinel line.
_fx_file() {
  mkdir -p "$(dirname "$1")"
  printf '%s\n# %s\n' "$3" "$FX_SENTINEL" > "$1"
  chmod "$2" "$1"
}

# _fx_keys <path> <line>...: an authorized-keys file, .ssh at 0700, file 0600.
_fx_keys() {
  local f=$1; shift
  mkdir -p "$(dirname "$f")"
  chmod 700 "$(dirname "$f")"
  printf '%s\n' "$@" > "$f"
  chmod 600 "$f"
}

# _fx_os_release <path> <id> <codename>
_fx_os_release() {
  mkdir -p "$(dirname "$1")"
  printf '# %s\nPRETTY_NAME="Fixture Linux (%s)"\nID=%s\nVERSION_CODENAME=%s\n' \
    "$FX_SENTINEL" "$3" "$2" "$3" > "$1"
  chmod 644 "$1"
}

# _fx_settle <dir>: pin every mtime so rebuilt trees compare equal.
_fx_settle() { find "$1" -exec touch -h -d "$FX_MTIME" {} +; }

fx_archive() {
  local dir=$1 id=debian codename=trixie osr=file usrlib=0 src nest
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --id) id=$2; shift 2 ;;
      --codename) codename=$2; shift 2 ;;
      --no-os-release) osr=none; shift ;;
      --os-release-symlink) osr=symlink; shift ;;
      --usr-lib-os-release) usrlib=1; shift ;;
      *) echo "fx_archive: unknown flag $1" >&2; return 1 ;;
    esac
  done
  mkdir -p "$dir"
  dir="$(cd "$dir" && pwd)"
  src="$(mktemp -d "$dir/.src.XXXXXX")"

  case "$osr" in
    file) _fx_os_release "$src/etc/os-release" "$id" "$codename" ;;
    symlink) mkdir -p "$src/etc"; ln -s ../usr/lib/os-release "$src/etc/os-release" ;;
  esac
  if [[ $usrlib -eq 1 ]]; then _fx_os_release "$src/usr/lib/os-release" "$id" "$codename"; fi

  # sbin: one of each change kind against fx_root (changed, new, new dir,
  # newline-named new file, dir with a different mode, file with the same
  # content and a different mode).
  _fx_file "$src/usr/local/sbin/hk-tool" 755 'tool v2'
  _fx_file "$src/usr/local/sbin/hk-new" 755 'new tool'
  _fx_file "$src/usr/local/sbin/newdir/inner" 644 'inner'
  _fx_file "$src/usr/local/sbin/odd"$'\n'"name" 755 'odd name'
  _fx_file "$src/usr/local/sbin/sub/keep" 644 'keep'
  chmod 750 "$src/usr/local/sbin/sub"
  _fx_file "$src/usr/local/sbin/same-content" 755 'same content'

  # home: odd names, a changed file, keys to merge.
  _fx_file "$src/home/alice/notes.txt" 644 'notes v2'
  _fx_file "$src/home/alice/a b" 644 'space name'
  _fx_file "$src/home/alice/-x" 644 'dash name'
  _fx_file "$src/home/alice/nl"$'\n'"name" 644 'newline name'
  _fx_file "$src/home/alice/.ssh/config" 600 'Host example'
  _fx_keys "$src/home/alice/.ssh/authorized_keys" \
    "# ${FX_SENTINEL} archived keys" "$FX_KEY_SHARED" "$FX_KEY_ARCHONLY" "$FX_KEY_OPTS" "$FX_KEY_AGENTOPT" ""
  _fx_file "$src/home/bob/bob.txt" 644 'bob file'
  _fx_keys "$src/home/bob/.ssh/authorized_keys" "$FX_KEY_BOB"
  _fx_file "$src/home/carol/.ssh/config" 600 'Host carol'
  _fx_keys "$src/home/carol/.ssh/authorized_keys" "$FX_KEY_CAROL"

  # root
  _fx_file "$src/root/.bashrc" 644 'export PS1=old'
  chmod 700 "$src/root"
  _fx_keys "$src/root/.ssh/authorized_keys" "$FX_KEY_ROOT"

  # cron
  _fx_file "$src/var/spool/cron/crontabs/alice" 600 '0 3 * * * true'

  # The newest archive of one compose project, nested as host-backup takes it.
  nest="$(mktemp -d "$dir/.nest.XXXXXX")"
  _fx_file "$nest/root/app/docker-compose.yml" 644 'services: {}'
  mkdir -p "$src/var/backups/hostkeeper/app"
  _fx_settle "$nest"
  tar -czf "$src/var/backups/hostkeeper/app/20261130-020000.tar.gz" --sort=name --owner=0 --group=0 --numeric-owner -C "$nest" root
  rm -rf "$nest"

  printf 'bash\t\t\t\t\t\tinstall\ncurl\t\t\t\t\t\tinstall\n# %s\n' "$FX_SENTINEL" > "$src/pkg-selections.txt"

  _fx_settle "$src"
  (cd "$src" && tar -czf "$dir/$FX_NAME" --sort=name --owner=0 --group=0 --numeric-owner -- *)
  rm -rf "$src"
  echo "$dir/$FX_NAME"
}

fx_root() {
  local dir=$1 codename=trixie
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --codename) codename=$2; shift 2 ;;
      *) echo "fx_root: unknown flag $1" >&2; return 1 ;;
    esac
  done
  mkdir -p "$dir"
  _fx_os_release "$dir/etc/os-release" debian "$codename"

  _fx_file "$dir/usr/local/sbin/hk-tool" 755 'tool v1'
  _fx_file "$dir/usr/local/sbin/host-only" 755 'host only tool'
  _fx_file "$dir/usr/local/sbin/sub/keep" 644 'keep'
  chmod 755 "$dir/usr/local/sbin/sub"
  _fx_file "$dir/usr/local/sbin/same-content" 644 'same content'

  _fx_file "$dir/home/alice/notes.txt" 644 'notes v1'
  _fx_file "$dir/home/alice/host-only.txt" 644 'host only'
  _fx_keys "$dir/home/alice/.ssh/authorized_keys" "$FX_KEY_SHARED" "$FX_KEY_HOSTONLY"
  mkdir -p "$dir/home/bob/.ssh" "$dir/home/carol"
  chmod 700 "$dir/home/bob/.ssh"

  mkdir -p "$dir/root" "$dir/var/spool/cron/crontabs"
  chmod 700 "$dir/root"

  _fx_settle "$dir"
}
