#!/usr/bin/env bash
# Synthetic host-backup archive and target tree for the restore-runner tests.
# Source it, then:
#
#   fx_archive <dir> [--id ID] [--codename C] [--no-os-release]
#              [--os-release-symlink] [--usr-lib-os-release] [--lsb-release]
#              [--debian-version] [--debian-sources] [--sources-list]
#       builds <dir>/YYYYMMDD-HHMMSS.tar.gz shaped like a host-backup archive
#       and prints its path. Like host-backup, it archives only these paths,
#       so parents such as usr/ and var/spool/ are NOT members: etc, root,
#       usr/local/sbin, var/spool/cron, home, the nested per-project archive
#       var/backups/hostkeeper/<proj>/<name>.tar.gz, and pkg-selections.txt.
#       Release-detection shapes:
#         --os-release-symlink  etc/os-release as a real Debian host has it: a
#                               symlink to ../usr/lib/os-release, whose target
#                               host-backup does not archive
#         --usr-lib-os-release  adds that target (as a member of its own)
#         --lsb-release         etc/lsb-release (DISTRIB_ID capitalised)
#         --debian-version      etc/debian_version
#         --debian-sources      etc/apt/sources.list.d/debian.sources with
#                               "Suites: C C-updates"
#         --debian-sources-nospace   the same, written "Suites:C C-updates"
#         --debian-sources-nosuite   a debian.sources with no Suites line
#         --sources-list        etc/apt/sources.list whose first deb line has
#                               an options block and suite C-updates
#       A real Debian archive is --os-release-symlink --debian-version
#       --debian-sources.
#         --etc                 adds the /etc content the etc phase works on
#                               (see _fx_etc_archive): allowlisted files,
#                               never-restore files, systemd units with
#                               .wants links, an alias unit link, and a
#                               copy of the packaged ssh.service
#         --apt                 adds the /etc/apt content the apt phase works
#                               on (see _fx_apt_archive) and replaces
#                               pkg-selections.txt with FX_APT_SELECTIONS
#         --no-pkg-list         leaves pkg-selections.txt out
#         --accounts            adds the account files the accounts phase
#                               reads (see _fx_accounts_archive); applied
#                               after --etc, whose passwd it replaces
#         --accounts-clean      the same without the accounts that are
#                               refused (nothing for the phase to refuse)
#         --home-owner X OWNER:UID GROUP:GID  (repeatable)
#                               records home/X (created, with one file, if
#                               the fixture has none) under those owner and
#                               group NAMES and ids, as host-backup's plain
#                               tar does. With any --home-owner, every other
#                               top-level home dir is recorded as root:0
#                               root:0 by name; without, all members are
#                               numeric 0/0 as before
#         --project-volume NAME (repeatable)
#                               builds the nested app project archive the
#                               way the wrapper's compose-backup does
#                               (absolute paths, leading / stripped, only
#                               the paths it names): root/app's compose
#                               file (so root/ and root/app/ are NOT
#                               members), the bind-mounted dir root/app/conf
#                               (0750), and for each NAME the volume dir
#                               var/lib/docker/volumes/NAME/_data (0700, a
#                               file, a subdir, and db.dat whose header
#                               records owner and group NAME root with
#                               id 999, as a container's uid does)
#         --wrapper             adds usr/local/sbin/claude-maint
#         --projects-root DIR   (repeatable) puts the nested app archive under
#                               DIR/app/ instead of var/backups/hostkeeper/app/
#                               (each DIR gets a copy)
#         --project-dir DIR     the compose file's directory in the nested
#                               archive (default root/app); like the next
#                               three, it builds the archive as
#                               --project-volume does
#         --project-file PATH   (repeatable) one more file member at PATH
#         --project-owned-file PATH NAME:ID  (repeatable) a file member whose
#                               header records owner and group NAME with id ID
#         --no-compose          leaves the compose file out
#         --overlay DIR         copies DIR's contents over the archive's tree
#                               last (cp -a, so modes are kept), before the
#                               mtimes are pinned: a file there adds to or
#                               replaces the fixture's (pkg-selections.txt, an
#                               etc/ drop-in). Only the paths host-backup
#                               archives (see above) end up in the archive
#
#   fx_root <dir> [--codename C] [--etc] [--apt] [--accounts]
#       builds a target tree (the "fresh host") to restore into. --etc adds
#       the host's side of the same /etc paths (see _fx_etc_root); --apt the
#       host's /etc/apt (see _fx_apt_root); --accounts the host's account
#       files (see _fx_accounts_root).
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
# Options whose quoted values hold a whole "type AAAA..." pair (one with an
# escaped quote): only sshd-style quote-aware skipping of the options finds
# the real type and body. Both must be appended; neither body may print.
FX_KEY_FAKEOPT1="command=\"echo ssh-ed25519 AAAAfake\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5-FAKEOPT1-${FX_SENTINEL} alice@fake1"
# One (odd) escaped quote: a parser that toggles on every quote character
# ends the option early and takes AAAAfake for the body, leaking the real one.
FX_KEY_FAKEOPT2="command=\"echo \\\" ssh-ed25519 AAAAfake\" ssh-ed25519 AAAAC3NzaC1lZDI1NTE5-FAKEOPT2-${FX_SENTINEL} alice@fake2"
# The second login-keys file sshd reads by default.
FX_KEY_K2HOST="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5-K2HOST-${FX_SENTINEL} alice@k2new"
FX_KEY_K2ARCH="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5-K2ARCH-${FX_SENTINEL} alice@k2old"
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

# The never-restore paths the etc fixture holds on both sides, with different
# contents: the etc phase must leave every one of them byte-identical.
FX_ETC_NEVER=(etc/fstab etc/hostname etc/hosts etc/machine-id etc/network/interfaces
              etc/passwd etc/default/grub)
# The archive's daemon.json line (a test writes the same file on the host to
# get "daemon.json unchanged").
FX_ETC_DAEMON_JSON='{ "data-root": "/srv/docker" }'

# _fx_etc_archive <src>: the archive side of /etc.
_fx_etc_archive() {
  local s=$1
  # never restored
  _fx_file "$s/etc/fstab" 644 'UUID=archive-disk / ext4 defaults 0 1'
  _fx_file "$s/etc/hostname" 644 'oldbox'
  _fx_file "$s/etc/hosts" 644 'oldbox localhost-alias'
  _fx_file "$s/etc/machine-id" 444 'archive-machine-id'
  _fx_file "$s/etc/network/interfaces" 644 'iface eth0 inet dhcp # archive'
  printf 'root:x:0:0:root:/root:/bin/bash\nalice:x:1000:1000:%s:/home/alice:/bin/bash\n' \
    "$FX_SENTINEL" > "$s/etc/passwd"
  chmod 644 "$s/etc/passwd"
  _fx_file "$s/etc/default/grub" 644 'GRUB_CMDLINE_LINUX="archive"'
  # allowlisted
  _fx_file "$s/etc/ssh/sshd_config" 644 'Include /etc/ssh/sshd_config.d/*.conf # archive'
  _fx_file "$s/etc/ssh/sshd_config.d/x.conf" 644 'PasswordAuthentication no'
  _fx_file "$s/etc/ssh/ssh_host_ed25519_key" 600 'ARCHIVE HOST PRIVATE KEY'
  _fx_file "$s/etc/ssh/ssh_host_ed25519_key.pub" 644 'ssh-ed25519 ARCHIVEHOSTKEY root@oldbox'
  _fx_file "$s/etc/ufw/user.rules" 640 '-A ufw-user-input -p tcp --dport 22 -j ACCEPT'
  _fx_file "$s/etc/ufw/user6.rules" 640 '-A ufw6-user-input -p tcp --dport 22 -j ACCEPT'
  _fx_file "$s/etc/fail2ban/jail.local" 644 '[sshd] enabled = true'
  _fx_file "$s/etc/fail2ban/jail.conf" 644 'packaged jail.conf, archive release'
  _fx_file "$s/etc/sudoers.d/90-test" 440 'alice ALL=(ALL) ALL'
  chmod 750 "$s/etc/sudoers.d"
  _fx_file "$s/etc/docker/daemon.json" 644 "$FX_ETC_DAEMON_JSON"
  # foo.service: an operator unit, enabled. bar.service: enabled too, and
  # package-owned when a test lists it in STUB_OWNED. sshd.service: an alias
  # link that enabling a packaged unit leaves behind; not a unit file.
  _fx_file "$s/etc/systemd/system/foo.service" 644 '[Service]
ExecStart=/usr/local/sbin/foo'
  _fx_file "$s/etc/systemd/system/bar.service" 644 '[Service]
ExecStart=/usr/local/sbin/bar'
  mkdir -p "$s/etc/systemd/system/multi-user.target.wants"
  ln -s /etc/systemd/system/foo.service "$s/etc/systemd/system/multi-user.target.wants/foo.service"
  ln -s /etc/systemd/system/bar.service "$s/etc/systemd/system/multi-user.target.wants/bar.service"
  ln -s /lib/systemd/system/ssh.service "$s/etc/systemd/system/sshd.service"
  # A full copy of a packaged unit placed in /etc (dpkg does not list it):
  # the host ships ssh.service under usr/lib/systemd/system (_fx_etc_root).
  _fx_file "$s/etc/systemd/system/ssh.service" 644 '[Service]
ExecStart=/usr/sbin/sshd -D # archive release copy'
}

# _fx_etc_root <dir>: the host's side: every never-restore file differs from
# the archive; sshd_config, the host key and jail.conf differ; sudoers.d and
# sshd_config.d exist (empty but for a README); ufw/ and docker/ are absent,
# as on a fresh host where those packages come later.
_fx_etc_root() {
  local d=$1
  _fx_file "$d/etc/fstab" 644 'UUID=fresh-disk / ext4 defaults 0 1'
  _fx_file "$d/etc/hostname" 644 'freshbox'
  _fx_file "$d/etc/hosts" 644 'freshbox localhost-alias'
  _fx_file "$d/etc/machine-id" 444 'fresh-machine-id'
  _fx_file "$d/etc/network/interfaces" 644 'iface ens3 inet dhcp # fresh'
  printf 'root:x:0:0:root:/root:/bin/bash\n' > "$d/etc/passwd"
  chmod 644 "$d/etc/passwd"
  _fx_file "$d/etc/default/grub" 644 'GRUB_CMDLINE_LINUX="fresh"'
  _fx_file "$d/etc/ssh/sshd_config" 644 'Include /etc/ssh/sshd_config.d/*.conf # fresh'
  mkdir -p "$d/etc/ssh/sshd_config.d"
  _fx_file "$d/etc/ssh/ssh_host_ed25519_key" 600 'FRESH HOST PRIVATE KEY'
  _fx_file "$d/etc/fail2ban/jail.conf" 644 'packaged jail.conf, new release'
  _fx_file "$d/etc/sudoers.d/README" 440 'readme'
  chmod 750 "$d/etc/sudoers.d"
  mkdir -p "$d/etc/systemd/system"
  _fx_file "$d/usr/lib/systemd/system/ssh.service" 644 '[Service]
ExecStart=/usr/sbin/sshd -D # packaged, new release'
}

# The apt fixture. The docker repository URL (what STUB_APT_FAIL_URL names to
# make its update fail), and the archived package list: four kinds of
# packages the filter must drop, and the two it keeps.
FX_APT_DOCKER_URL=https://download.docker.com/linux/debian
FX_APT_SELECTIONS='linux-image-amd64			install
grub-pc					install
cloud-init				install
vim					deinstall
curl					install
docker-ce				install'

# _fx_apt_archive <src> <codename>: the archive side of /etc/apt. Sources:
# the distribution's (sources.list, debian.sources, a deb.debian.org
# backports.sources, a security.debian.org security.list) and two
# third-party ones: docker.list, and a deb822
# extra.sources holding the codename in a URL path segment, with a -security
# suffix, inside a longer word, and in an inline Signed-By key block (which
# must never be rewritten or printed). Keyrings: docker's, and the
# distribution's debian-archive-* one. Config: a packaged
# 50unattended-upgrades and an operator's 99local and pin. Only comment and
# key lines carry the sentinel: repository lines may be printed.
_fx_apt_archive() {
  local s=$1 c=$2
  mkdir -p "$s/etc/apt/sources.list.d"
  printf '# %s\ndeb http://deb.debian.org/debian %s main\n' "$FX_SENTINEL" "$c" > "$s/etc/apt/sources.list"
  printf '# %s\nTypes: deb\nURIs: http://deb.debian.org/debian\nSuites: %s %s-updates\nComponents: main\n' \
    "$FX_SENTINEL" "$c" "$c" > "$s/etc/apt/sources.list.d/debian.sources"
  printf '# %s\nTypes: deb\nURIs: http://deb.debian.org/debian\nSuites: %s-backports\nComponents: main\n' \
    "$FX_SENTINEL" "$c" > "$s/etc/apt/sources.list.d/backports.sources"
  printf '# %s\ndeb http://security.debian.org/debian-security %s-security main\n' \
    "$FX_SENTINEL" "$c" > "$s/etc/apt/sources.list.d/security.list"
  printf '# %s %s\ndeb [arch=amd64 signed-by=/etc/apt/keyrings/docker.gpg] %s %s stable\n' \
    "$FX_SENTINEL" "$c" "$FX_APT_DOCKER_URL" "$c" > "$s/etc/apt/sources.list.d/docker.list"
  printf '# %s\nTypes: deb\nURIs: https://repo.example.net/apt/%s-backports/\nSuites: %s-security %sish\nComponents: main\nSigned-By:\n -----BEGIN PGP PUBLIC KEY BLOCK-----\n .\n mQINB-%s %s key-body\n -----END PGP PUBLIC KEY BLOCK-----\n' \
    "$FX_SENTINEL" "$c" "$c" "$c" "$FX_SENTINEL" "$c" > "$s/etc/apt/sources.list.d/extra.sources"
  chmod 644 "$s"/etc/apt/sources.list "$s"/etc/apt/sources.list.d/*
  _fx_file "$s/etc/apt/keyrings/docker.gpg" 644 'DOCKER KEYRING BODY'
  _fx_file "$s/etc/apt/trusted.gpg.d/debian-archive-$c-automatic.asc" 644 'DEBIAN ARCHIVE KEY BODY'
  _fx_file "$s/etc/apt/apt.conf.d/50unattended-upgrades" 644 'Unattended-Upgrade::Origins-Pattern { "archive"; };'
  _fx_file "$s/etc/apt/apt.conf.d/99local" 644 'APT::Install-Recommends "false";'
  _fx_file "$s/etc/apt/preferences.d/docker-pin" 644 'Package: docker-ce'
}

# _fx_apt_root <dir> <codename>: the host's /etc/apt as a fresh install has
# it: its own debian.sources and distribution keyring, a packaged
# 50unattended-upgrades that differs from the archive's, empty keyrings/ and
# preferences.d/.
_fx_apt_root() {
  local d=$1 c=$2
  mkdir -p "$d/etc/apt/sources.list.d" "$d/etc/apt/keyrings" "$d/etc/apt/preferences.d"
  printf '# %s\nTypes: deb\nURIs: http://deb.debian.org/debian\nSuites: %s %s-updates\nComponents: main\n' \
    "$FX_SENTINEL" "$c" "$c" > "$d/etc/apt/sources.list.d/debian.sources"
  chmod 644 "$d/etc/apt/sources.list.d/debian.sources"
  _fx_file "$d/etc/apt/trusted.gpg.d/debian-archive-$c-automatic.asc" 644 'HOST ARCHIVE KEY BODY'
  _fx_file "$d/etc/apt/apt.conf.d/50unattended-upgrades" 644 'Unattended-Upgrade::Origins-Pattern { "host"; };'
}

# The accounts fixture. Password hashes carry the sentinel, so the leak check
# covers them; tests also look for each whole hash string.
FX_HASH_ALICE="\$6\$fxsalt1\$ALICEHASH-${FX_SENTINEL}"
FX_HASH_BOB="\$6\$fxsalt2\$BOBHASH-${FX_SENTINEL}"
FX_HASH_DAVE="\$6\$fxsalt3\$DAVEHASH-${FX_SENTINEL}"

# _fx_accounts_archive <src>: the archive's account files.
#   alice  uid 1000: exists on the host with another uid (the warning); in
#          sudo and docker
#   bob    uid 1001, /bin/zsh: missing on the host, and so is his primary
#          group; in sudo, docker and media (media is not on the host)
#   carol  uid 1002: missing; her shadow hash is empty (left locked)
#   dave   uid 1003: missing, but the host gives uid 1003 to zed (refused);
#          the archive holds /home/dave with a file and a login key
#   -oops  uid 1004: an invalid name (refused, never passed to a tool)
#   frank  uid 1005: primary gid 4242, which the archive's group file lacks
#          (refused; a test gives the host a gid 4242 group)
#   daemon and nobody: outside the human range (ignored)
# A group with an invalid name lists bob; it must never reach a tool.
# With "clean" as <mode>, dave, -oops, frank and the invalid group are left
# out, so nothing is refused.
FX_KEY_DAVE="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5-DAVE-${FX_SENTINEL} dave@oldbox"
_fx_accounts_archive() {
  local s=$1 mode=${2:-}
  mkdir -p "$s/etc"
  _fx_file "$s/home/dave/dave.txt" 644 'dave file'
  _fx_keys "$s/home/dave/.ssh/authorized_keys" "$FX_KEY_DAVE"
  cat > "$s/etc/passwd" <<EOF
root:x:0:0:root ${FX_SENTINEL}:/root:/bin/bash
daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin
alice:x:1000:1000:Alice ${FX_SENTINEL}:/home/alice:/bin/bash
bob:x:1001:1001:Bob ${FX_SENTINEL}:/home/bob:/bin/zsh
carol:x:1002:1002:Carol ${FX_SENTINEL}:/home/carol:/bin/bash
dave:x:1003:1003:Dave ${FX_SENTINEL}:/home/dave:/bin/bash
-oops:x:1004:1004:Oops ${FX_SENTINEL}:/home/oops:/bin/sh
frank:x:1005:4242:Frank ${FX_SENTINEL}:/home/frank:/bin/bash
nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin
EOF
  cat > "$s/etc/group" <<EOF
root:x:0:
sudo:x:27:alice,bob
docker:x:999:alice,bob
media:x:1500:bob
-grp:x:1600:bob
alice:x:1000:
bob:x:1001:
carol:x:1002:
dave:x:1003:
nogroup:x:65534:
EOF
  cat > "$s/etc/shadow" <<EOF
root:\$6\$fxsalt0\$ROOTHASH-${FX_SENTINEL}:20000:0:99999:7:::
alice:${FX_HASH_ALICE}:20000:0:99999:7:::
bob:${FX_HASH_BOB}:20000:0:99999:7:::
carol::20000:0:99999:7:::
dave:${FX_HASH_DAVE}:20000:0:99999:7:::
EOF
  if [[ "$mode" == clean ]]; then
    sed -i -E '/^(dave|-oops|frank):/d' "$s/etc/passwd"
    sed -i '/^-grp:/d' "$s/etc/group"
    rm -rf "$s/home/dave"
  fi
  chmod 644 "$s/etc/passwd" "$s/etc/group"
  chmod 640 "$s/etc/shadow"
}

# _fx_accounts_root <dir>: the host's account files: alice with uid 1100,
# zed holding uid 1003, sudo and docker with no members.
_fx_accounts_root() {
  local d=$1
  mkdir -p "$d/etc"
  printf '%s\n' 'root:x:0:0:root:/root:/bin/bash' \
    'alice:x:1100:1100::/home/alice:/bin/bash' \
    'zed:x:1003:1003::/home/zed:/bin/bash' > "$d/etc/passwd"
  printf '%s\n' 'root:x:0:' 'sudo:x:27:' 'docker:x:999:' 'alice:x:1100:' 'zed:x:1003:' > "$d/etc/group"
  chmod 644 "$d/etc/passwd" "$d/etc/group"
}

fx_archive() {
  local dir=$1 id=debian codename=trixie osr=file usrlib=0 lsb=0 debver=0 debsrc=0 srclist=0 etc=0
  local apt=0 pkglist=1 accounts=0 wrapper=0
  local src nest m x own grp
  local -a homeown=() pvols=() proots=() pfiles=() pghosts=() ms=()
  local pdir="" nocompose=0 overlay=""
  local -a members=()
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --id) id=$2; shift 2 ;;
      --codename) codename=$2; shift 2 ;;
      --no-os-release) osr=none; shift ;;
      --os-release-symlink) osr=symlink; shift ;;
      --usr-lib-os-release) usrlib=1; shift ;;
      --lsb-release) lsb=1; shift ;;
      --debian-version) debver=1; shift ;;
      --debian-sources) debsrc=1; shift ;;
      --debian-sources-nospace) debsrc=2; shift ;;
      --debian-sources-nosuite) debsrc=3; shift ;;
      --sources-list) srclist=1; shift ;;
      --etc) etc=1; shift ;;
      --apt) apt=1; shift ;;
      --no-pkg-list) pkglist=0; shift ;;
      --accounts) accounts=1; shift ;;
      --accounts-clean) accounts=2; shift ;;
      --home-owner) homeown+=("$2 $3 $4"); shift 4 ;;
      --project-volume) pvols+=("$2"); shift 2 ;;
      --wrapper) wrapper=1; shift ;;
      --projects-root) proots+=("$2"); shift 2 ;;
      --project-dir) pdir=$2; shift 2 ;;
      --project-file) pfiles+=("$2"); shift 2 ;;
      --project-owned-file) pghosts+=("$2 $3"); shift 3 ;;
      --no-compose) nocompose=1; shift ;;
      --overlay) overlay=$2; shift 2 ;;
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
  if [[ $lsb -eq 1 ]]; then
    mkdir -p "$src/etc"
    printf '# %s\nDISTRIB_ID=%s\nDISTRIB_CODENAME=%s\n' "$FX_SENTINEL" "${id^}" "$codename" > "$src/etc/lsb-release"
  fi
  if [[ $debver -eq 1 ]]; then _fx_file "$src/etc/debian_version" 644 '13.2'; fi
  if [[ $debsrc -ne 0 ]]; then
    mkdir -p "$src/etc/apt/sources.list.d"
    {
      printf '# %s\nTypes: deb\nURIs: http://mirror.example/debian\n' "$FX_SENTINEL"
      case $debsrc in
        1) printf 'Suites: %s %s-updates\n' "$codename" "$codename" ;;
        2) printf 'Suites:%s %s-updates\n' "$codename" "$codename" ;;
      esac
      printf 'Components: main\n'
    } > "$src/etc/apt/sources.list.d/debian.sources"
  fi
  if [[ $srclist -eq 1 ]]; then
    mkdir -p "$src/etc/apt"
    printf '# %s\n# deb http://mirror.example/debian oldname main\ndeb [arch=amd64] http://mirror.example/debian %s-updates main\ndeb http://mirror.example/debian %s main\n' \
      "$FX_SENTINEL" "$codename" "$codename" > "$src/etc/apt/sources.list"
  fi

  if [[ $etc -eq 1 ]]; then _fx_etc_archive "$src"; fi
  if [[ $accounts -eq 1 ]]; then _fx_accounts_archive "$src"; fi
  if [[ $accounts -eq 2 ]]; then _fx_accounts_archive "$src" clean; fi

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
  if [[ $wrapper -eq 1 ]]; then _fx_file "$src/usr/local/sbin/claude-maint" 755 'wrapper'; fi

  # home: odd names, a changed file, keys to merge.
  _fx_file "$src/home/alice/notes.txt" 644 'notes v2'
  _fx_file "$src/home/alice/a b" 644 'space name'
  _fx_file "$src/home/alice/-x" 644 'dash name'
  _fx_file "$src/home/alice/nl"$'\n'"name" 644 'newline name'
  _fx_file "$src/home/alice/.ssh/config" 600 'Host example'
  _fx_keys "$src/home/alice/.ssh/authorized_keys" \
    "# ${FX_SENTINEL} archived keys" "$FX_KEY_SHARED" "$FX_KEY_ARCHONLY" "$FX_KEY_OPTS" "$FX_KEY_AGENTOPT" \
    "$FX_KEY_FAKEOPT1" "$FX_KEY_FAKEOPT2" ""
  _fx_keys "$src/home/alice/.ssh/authorized_keys2" "$FX_KEY_K2ARCH"
  _fx_file "$src/home/alice/media/photo.txt" 644 'photo'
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

  # The newest archive of one compose project, nested as host-backup takes it,
  # placed under each projects root (default var/backups/hostkeeper).
  nest="$(mktemp -d "$dir/.nest.XXXXXX")"
  if [[ ${#proots[@]} -eq 0 ]]; then proots=(var/backups/hostkeeper); fi
  if [[ ${#pvols[@]} -eq 0 && ${#pfiles[@]} -eq 0 && ${#pghosts[@]} -eq 0 && -z "$pdir" && $nocompose -eq 0 ]]; then
    _fx_file "$nest/root/app/docker-compose.yml" 644 'services: {}'
    _fx_settle "$nest"
    tar -czf "$dir/.nest.tar.gz" --sort=name --owner=0 --group=0 --numeric-owner -C "$nest" root
  else
    pdir=${pdir:-root/app}
    ms=()
    if [[ $nocompose -eq 0 ]]; then
      _fx_file "$nest/$pdir/docker-compose.yml" 644 'services: {}'
      ms+=("$pdir/docker-compose.yml")
    fi
    _fx_file "$nest/$pdir/conf/app.conf" 640 'listen 8080'
    chmod 750 "$nest/$pdir/conf"
    ms+=("$pdir/conf")
    for x in "${pfiles[@]}"; do
      _fx_file "$nest/$x" 644 "project file $x"
      ms+=("$x")
    done
    for x in "${pghosts[@]}"; do _fx_file "$nest/${x% *}" 644 "owned file ${x% *}"; done
    for x in "${pvols[@]}"; do
      _fx_file "$nest/var/lib/docker/volumes/$x/_data/data.txt" 644 "volume $x data"
      _fx_file "$nest/var/lib/docker/volumes/$x/_data/sub/more.txt" 644 "volume $x more"
      _fx_file "$nest/var/lib/docker/volumes/$x/_data/db.dat" 600 "volume $x db"
      chmod 700 "$nest/var/lib/docker/volumes/$x/_data"
      ms+=("var/lib/docker/volumes/$x/_data")
    done
    _fx_settle "$nest"
    (
      cd "$nest" || exit 1
      tar -cf "$dir/.nest.tar" --sort=name --owner=0 --group=0 --numeric-owner \
        --exclude='var/lib/docker/volumes/*/_data/db.dat' -- "${ms[@]}"
      for x in "${pvols[@]}"; do
        tar -rf "$dir/.nest.tar" --owner=root:999 --group=root:999 -- "var/lib/docker/volumes/$x/_data/db.dat"
      done
      for x in "${pghosts[@]}"; do
        tar -rf "$dir/.nest.tar" --owner="${x#* }" --group="${x#* }" -- "${x% *}"
      done
    ) || return 1
    gzip -n -c "$dir/.nest.tar" > "$dir/.nest.tar.gz"
    rm -f "$dir/.nest.tar"
  fi
  rm -rf "$nest"
  for x in "${proots[@]}"; do
    mkdir -p "$src/$x/app"
    cp "$dir/.nest.tar.gz" "$src/$x/app/20261130-020000.tar.gz"
  done
  rm -f "$dir/.nest.tar.gz"

  if [[ $apt -eq 1 ]]; then
    _fx_apt_archive "$src" "$codename"
    printf '%s\n# %s\n' "$FX_APT_SELECTIONS" "$FX_SENTINEL" > "$src/pkg-selections.txt"
  else
    printf 'bash\t\t\t\t\t\tinstall\ncurl\t\t\t\t\t\tinstall\n# %s\n' "$FX_SENTINEL" > "$src/pkg-selections.txt"
  fi
  if [[ $pkglist -eq 0 ]]; then rm -f "$src/pkg-selections.txt"; fi
  for m in "${homeown[@]}"; do
    x="${m%% *}"
    if [[ ! -d "$src/home/$x" ]]; then _fx_file "$src/home/$x/$x.txt" 644 "file of $x"; fi
  done
  if [[ -n "$overlay" ]]; then cp -a -- "$overlay/." "$src/" || return 1; fi

  _fx_settle "$src"
  # Only the paths host-backup names, so (as there) usr/, usr/local/, var/
  # and var/spool/ are not members and get whatever mode extraction gives them.
  for m in etc root usr/local/sbin var/spool/cron home pkg-selections.txt usr/lib/os-release; do
    if [[ -e "$src/$m" || -L "$src/$m" ]]; then members+=("$m"); fi
  done
  for x in "${proots[@]}"; do members+=("$x/app/20261130-020000.tar.gz"); done
  if [[ ${#homeown[@]} -eq 0 ]]; then
    (cd "$src" && tar -czf "$dir/$FX_NAME" --sort=name --owner=0 --group=0 --numeric-owner -- "${members[@]}")
  else
    # Everything but home/ numeric as above; then home/ itself and each
    # top-level home dir appended with its recorded names.
    (
      cd "$src" || exit 1
      ms=()
      for m in "${members[@]}"; do [[ "$m" == home ]] || ms+=("$m"); done
      tar -cf "$dir/.fx.tar" --sort=name --owner=0 --group=0 --numeric-owner -- "${ms[@]}"
      tar -rf "$dir/.fx.tar" --no-recursion --owner=root:0 --group=root:0 -- home
      for x in $(cd home && ls -A | LC_ALL=C sort); do
        own=root:0 grp=root:0
        for m in "${homeown[@]}"; do
          if [[ "${m%% *}" == "$x" ]]; then read -r _ own grp <<< "$m"; fi
        done
        tar -rf "$dir/.fx.tar" --sort=name --owner="$own" --group="$grp" -- "home/$x"
      done
    )
    gzip -n -c "$dir/.fx.tar" > "$dir/$FX_NAME"
    rm -f "$dir/.fx.tar"
  fi
  rm -rf "$src"
  echo "$dir/$FX_NAME"
}

fx_root() {
  local dir=$1 codename=trixie etc=0 apt=0 accounts=0
  shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --codename) codename=$2; shift 2 ;;
      --etc) etc=1; shift ;;
      --apt) apt=1; shift ;;
      --accounts) accounts=1; shift ;;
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
  _fx_keys "$dir/home/alice/.ssh/authorized_keys2" "$FX_KEY_K2HOST"
  mkdir -p "$dir/home/bob/.ssh" "$dir/home/carol"
  chmod 700 "$dir/home/bob/.ssh"

  mkdir -p "$dir/root" "$dir/var/spool/cron/crontabs"
  chmod 700 "$dir/root"
  if [[ $etc -eq 1 ]]; then _fx_etc_root "$dir"; fi
  if [[ $apt -eq 1 ]]; then _fx_apt_root "$dir" "$codename"; fi
  if [[ $accounts -eq 1 ]]; then _fx_accounts_root "$dir"; fi

  _fx_settle "$dir"
}
