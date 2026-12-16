#!/usr/bin/env bash
# Restore a host-backup archive onto this host, phase by phase.
#
#   sudo bash restore-runner.sh [--root DIR] [--backup-root DIR] [--client-addr ADDR]
#                               ARCHIVE [PHASE...]
#
# Runs as root ON THE HOST, started by the human-run restore-host-backup.sh,
# which uploads this file next to the archive. Phases, always in this order:
#
#   apt accounts sbin etc home root cron projects services
#
# With no phases named, every phase is offered. Each phase previews what it
# would change (paths and rsync change flags only, never file contents, never
# key bodies), asks "apply this phase? [yes/N]", and only the exact answer
# "yes" applies it. Anything overwritten is kept under
# BACKUP_ROOT/pre-restore/<run>/<phase>/. A phase whose check fails after
# writing is rolled back and the run stops.
#
# Exit codes: 0 finished; 1 refused before writing: the whole run (bad
# arguments, not root, bad archive, other distribution, no os-release, no
# package list for apt) or one phase, before it wrote anything (its paths
# could not be listed or previewed, its staged files failed their check, it
# lacks what it needs); phases that ran before it keep their changes; 2 a
# phase failed after writing (its apply, its check, or a post-apply step
# such as a service restart) and was rolled back as far as it can be: file
# phases completely, while apt, accounts, projects and services say what
# stays; 130 interrupted (129 on hangup, 143 on TERM). The staging tree is
# removed on every one of these.
#
# --root exists for the tests (every path is written under it); the local
# script never passes it. --client-addr is the address the operator's ssh
# session comes from (restore-host-backup.sh passes the first word of
# SSH_CONNECTION, expanded by the remote shell before sudo, which drops that
# variable); the etc phase evaluates the restored sshd configuration for a
# login from there once it is written (and puts /etc/ssh back if it fails),
# and the services phase again before it restarts ssh. Empty means unknown:
# etc then keeps /etc/ssh as it was, and ssh is not restarted. The file is
# sourceable: rr_main runs only when it is executed.
#
# Engine contract for phases (see rr_run_phase): a phase rr_phase_<name> that
# restores files from the staging tree calls `rr_run_phase <name>`, which uses
# these hooks when they are defined:
#
#   rr_<name>_list      print NUL-separated paths relative to $STAGE (none
#                       defined = an empty list, for phases with no rsync work)
#   rr_<name>_preview   extra preview lines; add their count to PREVIEW_COUNT
#   rr_<name>_precheck  validate staged files; nonzero = exit 1, nothing written
#   rr_<name>_apply     extra writes after the rsync apply; must record what it
#                       overwrites/creates in $PRE_DIR so rr_rollback undoes it
#   rr_<name>_check     the done check; nonzero = rollback + exit 2
#   rr_<name>_after     post-apply actions, run only once the check passed;
#                       nonzero = rollback + exit 2, like a failed check (so
#                       it too must record in $PRE_DIR anything it creates)
#   rr_<name>_rolledback  runs after a rollback, before it is reported, to
#                       undo what is not a file (accounts, volumes) and bring
#                       running services back in line with the restored files
#                       (a reload, a restart); a failure here is reported, the
#                       exit stays 2
#   rr_<name>_stays     after a rollback: prints what the rollback could not
#                       undo (installed packages, started services) and
#                       returns 0, or returns 1 when nothing stays. Without
#                       it, or when it returns 1, the phase is reported as
#                       "the target is as it was" (only if the rollback and
#                       the rolledback hook both succeeded)
#
# A failure before anything is written (list, preview, precheck, or a phase's
# own refusal) exits 1, "refused, nothing written"; one after exits 2.
#
# Hooks are called as conditions, so errexit does not apply inside them: they
# must return nonzero themselves on failure. The current list is in $RR_LIST.
#
# A hook (list or preview) that refuses part of what the archive holds sets
# RR_INCOMPLETE to a short reason ("2 account(s) not restored"). The phase
# then ends "<phase>: incomplete: <reason>" instead of "done" or "already
# done", so a re-run keeps saying so; it is not a failure (no rollback).

RR_PHASES=(apt accounts sbin etc home root cron projects services)
# Archive members release detection may read (see rr_archive_release).
RR_RELEASE_FILES=(etc/os-release usr/lib/os-release etc/lsb-release etc/debian_version
                  etc/apt/sources.list.d/debian.sources etc/apt/sources.list)
# The login-keys files sshd reads by default (AuthorizedKeysFile): merged,
# never replaced.
RR_KEY_FILES=(authorized_keys authorized_keys2)
RR_MEMBERS=""
RR_RELEASE_FROM=""
RR_PRUNED=()
RR_INCOMPLETE=""

ROOT=/
BACKUP_ROOT=/var/backups/hostkeeper
ARCHIVE=""
ARC_NAME=""
STAGE=""
WORK=""
RUN_TS=""
PRE_DIR=""
MODE=normal
OLD_ID="" NEW_ID=""
OLD_CODENAME="" NEW_CODENAME=""
PREVIEW_COUNT=0
RR_LIST=""
PHASES=()
RR_CLIENT_ADDR=""

rr_usage() {
  echo "usage: restore-runner.sh [--root DIR] [--backup-root DIR] [--client-addr ADDR] YYYYMMDD-HHMMSS.tar.gz [phase ...]" >&2
  echo "phases: ${RR_PHASES[*]}" >&2
  exit 1
}

rr_refuse() { echo "refused: $*" >&2; exit 1; }

# --- setup -------------------------------------------------------------------

# rr_parse_args: options, archive path, and phase names. Touches nothing on
# disk. Named phases are put back into table order.
rr_parse_args() {
  local p q known
  local -A seen=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --root) [[ $# -ge 2 ]] || rr_usage; ROOT=$2; shift 2 ;;
      --backup-root) [[ $# -ge 2 ]] || rr_usage; BACKUP_ROOT=$2; shift 2 ;;
      --client-addr) [[ $# -ge 2 ]] || rr_usage; RR_CLIENT_ADDR=$2; shift 2 ;;
      -h|--help) rr_usage ;;
      --) shift; break ;;
      -*) rr_refuse "unknown option '$1'" ;;
      *) break ;;
    esac
  done
  [[ $# -ge 1 ]] || rr_usage
  ARCHIVE=$1
  shift

  for p in "$@"; do
    known=0
    for q in "${RR_PHASES[@]}"; do [[ "$p" == "$q" ]] && known=1; done
    [[ $known -eq 1 ]] || rr_refuse "unknown phase '$p' (phases: ${RR_PHASES[*]})"
    [[ -z "${seen[$p]:-}" ]] || rr_refuse "phase '$p' named twice"
    seen[$p]=1
  done
  PHASES=()
  for q in "${RR_PHASES[@]}"; do
    if [[ $# -eq 0 || -n "${seen[$q]:-}" ]]; then PHASES+=("$q"); fi
  done

  # An IPv4 or IPv6 address: hex digits, dots and colons only (it reaches
  # sshd -T -C). Empty is allowed and means unknown.
  if [[ -n "$RR_CLIENT_ADDR" ]] && ! [[ "$RR_CLIENT_ADDR" =~ ^[0-9A-Fa-f.:]+$ && "$RR_CLIENT_ADDR" == *[.:]* \
                                      && ${#RR_CLIENT_ADDR} -le 45 ]]; then
    rr_refuse "--client-addr '$RR_CLIENT_ADDR' is not an IP address"
  fi
  [[ -d "$ROOT" ]] || rr_refuse "--root '$ROOT' is not a directory"
  ROOT="$(cd "$ROOT" && pwd -P)"
  [[ -n "$BACKUP_ROOT" ]] || rr_refuse "--backup-root is empty"
  BACKUP_ROOT="$(realpath -m -- "$BACKUP_ROOT")"
}

# rr_check_name: the archive must be an existing, readable file with the
# exact host-backup name shape. Sets ARC_NAME, STAGE, RUN_TS, PRE_DIR.
rr_check_name() {
  ARC_NAME="${ARCHIVE##*/}"
  [[ "$ARC_NAME" =~ ^[0-9]{8}-[0-9]{6}\.tar\.gz$ ]] \
    || rr_refuse "bad archive name '$ARC_NAME' (expected YYYYMMDD-HHMMSS.tar.gz)"
  [[ -f "$ARCHIVE" ]] || rr_refuse "no such archive: $ARCHIVE"
  # One full read proves the archive is readable and notes the type ("-" =
  # regular file) of the members release detection may need and of the apt
  # phase's package list (rr_main refuses before staging without it), and, as
  # "o home/<x>/ <owner>/<group>", the recorded owner of each top-level home
  # directory (for rr_home_refusals).
  RR_MEMBERS="$(
    set -o pipefail
    LC_ALL=C tar -tvzf "$ARCHIVE" 2> /dev/null \
      | awk -v want="${RR_RELEASE_FILES[*]} pkg-selections.txt" '
          BEGIN { n = split(want, w, " "); for (i = 1; i <= n; i++) c[w[i]] = 1 }
          ($6 in c) { print substr($1, 1, 1) " " $6 }
          NF == 6 && substr($1, 1, 1) == "d" && $6 ~ /^home\/[^\/]+\/$/ { print "o " $6 " " $2 }'
  )" || rr_refuse "archive is not a readable tar.gz: $ARCHIVE"
  STAGE="$BACKUP_ROOT/restore/${ARC_NAME%.tar.gz}"
  # The pid keeps two runs started in the same second apart.
  RUN_TS="$(date +%Y%m%d-%H%M%S)-$$"
  PRE_DIR="$BACKUP_ROOT/pre-restore/$RUN_TS"
}

# rr_os_field <key> <os-release text>: the value, unquoted. The file is parsed,
# never sourced: it comes from the archive and this runs as root.
rr_os_field() {
  local line v
  while IFS= read -r line; do
    if [[ "$line" == "$1="* ]]; then
      v="${line#*=}"
      if [[ "$v" == \"*\" || "$v" == \'*\' ]]; then v="${v:1:${#v}-2}"; fi
      printf '%s' "$v"
      return 0
    fi
  done <<< "$2"
}

# rr_member_file <name>: 0 when the archive holds <name> as a regular file.
rr_member_file() { [[ $'\n'"$RR_MEMBERS"$'\n' == *$'\n'"- $1"$'\n'* ]]; }

# rr_member_text <name>: the member's contents (read from the archive stream;
# nothing is written).
rr_member_text() { tar -xzOf "$ARCHIVE" "$1" 2> /dev/null || true; }

# rr_archive_release: sets OLD_ID, OLD_CODENAME and RR_RELEASE_FROM from the
# archive, trying in order (controller ruling):
#   1. etc/os-release, if a regular file. A real Debian host's is a symlink
#      into usr/lib, which host-backup does not archive.
#   2. usr/lib/os-release
#   3. etc/lsb-release (DISTRIB_ID lowercased, DISTRIB_CODENAME)
#   4. etc/debian_version => debian; the codename is the first suite in
#      etc/apt/sources.list.d/debian.sources, else the suite of the first
#      "deb " line in etc/apt/sources.list, minus -updates/-security/-backports
# and refuses when none applies. The archive is read as a stream, so a
# refusal here has written nothing.
rr_archive_release() {
  local f txt suite
  for f in etc/os-release usr/lib/os-release; do
    if rr_member_file "$f"; then
      txt="$(rr_member_text "$f")"
      OLD_ID="$(rr_os_field ID "$txt")"
      OLD_CODENAME="$(rr_os_field VERSION_CODENAME "$txt")"
      RR_RELEASE_FROM=$f
      return 0
    fi
  done
  if rr_member_file etc/lsb-release; then
    txt="$(rr_member_text etc/lsb-release)"
    OLD_ID="$(rr_os_field DISTRIB_ID "$txt")"
    OLD_ID="${OLD_ID,,}"
    OLD_CODENAME="$(rr_os_field DISTRIB_CODENAME "$txt")"
    RR_RELEASE_FROM=etc/lsb-release
    return 0
  fi
  if rr_member_file etc/debian_version; then
    OLD_ID=debian
    suite=""
    # deb822 field: "Suites:" with or without a space, any case. A file that
    # names no suite falls through to sources.list.
    if rr_member_file etc/apt/sources.list.d/debian.sources; then
      suite="$(rr_member_text etc/apt/sources.list.d/debian.sources | awk '
        tolower($0) ~ /^suites:/ { sub(/^[^:]*:[ \t]*/, ""); split($0, s, /[ \t]+/); print s[1]; exit }')"
      RR_RELEASE_FROM="etc/debian_version + etc/apt/sources.list.d/debian.sources"
    fi
    if [[ -z "$suite" ]] && rr_member_file etc/apt/sources.list; then
      # deb [options] URI suite components; the options block may span tokens.
      suite="$(rr_member_text etc/apt/sources.list | awk '
        $1 == "deb" {
          i = 2
          if ($2 ~ /^\[/) { while (i <= NF && $i !~ /\]$/) i++; i++ }
          print $(i + 1); exit
        }')"
      RR_RELEASE_FROM="etc/debian_version + etc/apt/sources.list"
    fi
    suite="$(sed -E 's/-(updates|security|backports)$//' <<< "$suite")"
    [[ -n "$suite" ]] || rr_refuse "the archive has etc/debian_version but no apt source naming a suite (etc/apt/sources.list.d/debian.sources, etc/apt/sources.list); cannot tell which release it came from"
    OLD_CODENAME=$suite
    return 0
  fi
  local why="no etc/os-release"
  if [[ $'\n'"$RR_MEMBERS"$'\n' == *$'\n'"l etc/os-release"$'\n'* ]]; then
    why="etc/os-release is a symlink whose target is not in the archive"
  fi
  rr_refuse "cannot tell which release the archive came from: $why, and no usr/lib/os-release, etc/lsb-release or etc/debian_version"
}

# rr_release_check: compare the archive's release with the host's. The host
# reads its own os-release normally (following the symlink: it is the live
# host's file under ROOT).
rr_release_check() {
  local host_txt
  rr_archive_release
  host_txt="$(cat "$ROOT/etc/os-release" 2> /dev/null || cat "$ROOT/usr/lib/os-release" 2> /dev/null || true)"
  [[ -n "$host_txt" ]] || rr_refuse "this host has no os-release"
  NEW_ID="$(rr_os_field ID "$host_txt")"
  NEW_CODENAME="$(rr_os_field VERSION_CODENAME "$host_txt")"
  [[ -n "$OLD_ID" ]] || rr_refuse "the archive's $RR_RELEASE_FROM has no distribution ID"
  [[ -n "$NEW_ID" ]] || rr_refuse "this host's os-release has no ID"
  echo "release: archive $OLD_ID ${OLD_CODENAME:-?} (from $RR_RELEASE_FROM); host $NEW_ID ${NEW_CODENAME:-?}"

  if [[ "$OLD_ID" != "$NEW_ID" ]]; then
    rr_refuse "other distribution: the archive is from '$OLD_ID', this host runs '$NEW_ID'. Restore is not supported across distributions; use the archive as reference for a manual rebuild."
  fi
  if [[ "$OLD_CODENAME" != "$NEW_CODENAME" ]]; then
    MODE=cross
    echo "=================================================================="
    echo "CROSS-RELEASE MODE: the archive is from $OLD_ID ${OLD_CODENAME:-?}, this host runs $NEW_ID ${NEW_CODENAME:-?}."
    echo "The apt and etc phases restore only what the new release does not own."
    echo "=================================================================="
  else
    MODE=normal
  fi
}

rr_cleanup() {
  # The staging tree holds the archive's secrets in plain form: never leave it.
  if [[ -n "$STAGE" && -d "$STAGE" ]]; then rm -rf -- "$STAGE"; fi
  return 0
}

rr_interrupted() {
  echo >&2
  echo "interrupted." >&2
  if [[ -n "$PRE_DIR" && -d "$PRE_DIR" ]]; then
    echo "anything already overwritten is kept under $PRE_DIR/" >&2
  fi
  exit 130
}

# rr_run_traps: the run's signal handling, set by rr_stage and set again
# after the services hold (which catches these for a while): an interrupt
# ends the run (rr_interrupted), and so do a hangup and a TERM.
rr_run_traps() {
  trap rr_interrupted INT
  # A dropped ssh session arrives as HUP.
  trap 'exit 129' HUP
  trap 'exit 143' TERM
}

# rr_stage: move the archive into BACKUP_ROOT/host/ (0700 dir, 0600 file, the
# same place host-backup writes) and extract it into $STAGE (0700). The first
# write of the run; everything before it only reads.
rr_stage() {
  local dest="$BACKUP_ROOT/host/$ARC_NAME"
  mkdir -p "$BACKUP_ROOT/host" "$BACKUP_ROOT/restore"   # umask 077: new dirs are 0700
  trap rr_cleanup EXIT
  rr_run_traps

  # A re-run may name the copy that is already in place.
  if [[ ! "$ARCHIVE" -ef "$dest" ]]; then
    install -D -m 600 "$ARCHIVE" "$dest"
    rm -f -- "$ARCHIVE"
  fi
  chmod 600 "$dest"
  ARCHIVE="$dest"
  echo "archive: $ARCHIVE"

  rm -rf -- "$STAGE"
  mkdir -m 700 -- "$STAGE"
  if ! tar -xzf "$ARCHIVE" -C "$STAGE"; then
    echo "error: could not extract $ARCHIVE" >&2
    exit 1
  fi
  chmod 700 "$STAGE"
  WORK="$STAGE/.work"
  mkdir -m 700 -- "$WORK"
}

# --- engine ------------------------------------------------------------------

rr_has_hook() { declare -F "rr_${1}_$2" > /dev/null; }

# rr_rel <dir>: <dir> relative to ROOT with a trailing slash ("" for ROOT).
# Logs, backups and snapshots all use ROOT-relative names, so one rollback
# serves every destination a phase writes to.
rr_rel() {
  local d r="${ROOT%/}"
  d="$(realpath -m -- "$1")"
  if [[ "$d" == "${r:-/}" ]]; then
    printf ''
  elif [[ "$d" == "$r"/* ]]; then
    printf '%s/' "${d#"$r"/}"
  else
    echo "error: $d is outside the target root $ROOT" >&2
    return 1
  fi
}

# rr_rsync <args...>: rsync as every phase uses it.
# -O: directory times are not restored, so a later write into a directory
#     (the key merge) does not make the next run see a change.
# --no-implied-dirs: only listed paths carry attributes to the target. The
#     parents of a listed path (usr/, usr/local/, var/spool/ ... which
#     host-backup does not archive) exist in staging only as extraction made
#     them, at this runner's private 0700; without this, rsync would push
#     that mode onto the host's /usr, /var and the rest.
# umask 022: should a parent be missing on the target after all, rsync
#     creates it 0755, not with the runner's 0700.
rr_rsync() { (umask 022 && rsync -a -O --checksum --no-implied-dirs --from0 "$@"); }

# rr_prune_symlinked_dirs <list0> <src> <dst>: drop every listed directory
# that is a symlink at the target, with everything under it, and print it as
# refused. rsync would otherwise delete the link and put a real directory in
# its place, hiding the host's data behind it; following it instead (-K)
# would write wherever it points. Neither is acceptable. Each refused path is
# also added (ROOT-relative) to RR_PRUNED, which rr_run_phase resets per
# phase, so later steps of the phase (the key merge) stay out of it too.
rr_prune_symlinked_dirs() {
  local list=$1 src="${2%/}" dst="${3%/}" p r tmp rel
  local -a refused=()
  # dst is "" for ROOT=/ (the host's case): "$dst/$p" is then right, but
  # rr_rel must be given "/".
  rel="$(rr_rel "${dst:-/}")" || return 1
  while IFS= read -r -d '' p; do
    if [[ -d "$src/$p" && ! -L "$src/$p" && -L "$dst/$p" ]]; then refused+=("$p"); fi
  done < "$list"
  [[ ${#refused[@]} -gt 0 ]] || return 0
  for r in "${refused[@]}"; do
    RR_PRUNED+=("$rel$r")
    echo "  refused: $(rr_log_name "$r") is a symlink on this host; left untouched, nothing restored under it"
  done
  tmp="$(mktemp "$WORK/prune.XXXXXX")" || return 1
  while IFS= read -r -d '' p; do
    for r in "${refused[@]}"; do
      if [[ "$p" == "$r" || "$p" == "$r"/* ]]; then continue 2; fi
    done
    printf '%s\0' "$p"
  done < "$list" > "$tmp" || return 1
  mv -f -- "$tmp" "$list"
}

# rr_preview <phase> <list0> <src> <dst>: itemized changes (paths and change
# flags only) of copying the listed paths from src to dst. Sets PREVIEW_COUNT.
rr_preview() {
  local phase=$1 list=$2 src=$3 dst=$4 rel out
  rel="$(rr_rel "$dst")" || return 1
  out="$(mktemp "$WORK/$phase.preview.XXXXXX")"
  rr_rsync -n --files-from="$list" \
    --out-format="%i ${rel//%/%%}%n" -- "${src%/}/" "${dst%/}/" > "$out" || return 1
  PREVIEW_COUNT=$(( $(wc -l < "$out") ))
  sed 's/^/  /' "$out"
}

# rr_confirm <phase>: one line from stdin; 0 only for the exact word "yes".
rr_confirm() {
  local ans=""
  printf '%s: apply this phase? [yes/N] ' "$1"
  IFS= read -r ans || true
  [[ -t 0 ]] || echo
  [[ "$ans" == "yes" ]]
}

# rr_snapshot <list0> <rel>: NUL records "path mode uid gid mtime" for every
# listed path and its ancestors that exist now. rsync sets the attributes of
# existing directories (and of files whose content is unchanged) without
# backing anything up, so rollback needs these to restore them.
rr_snapshot() {
  local list=$1 rel=$2
  RR_REL="$rel" perl -0ne '
    chomp;
    my @c = split m{/};
    for my $i (0 .. $#c) {
      my $p = $ENV{RR_REL} . join("/", @c[0 .. $i]);
      print "$p\0" unless $seen{$p}++;
    }' "$list" \
    | (cd "${ROOT%/}/" && xargs -0 -r stat --printf '%n\0%a\0%u\0%g\0%.9Y\0' -- 2> /dev/null) || true
}

# rr_pre_dir [<sub>]: make $PRE_DIR (and $PRE_DIR/<sub>) before a phase first
# writes into it, and record there, once, which archive this run restores:
# $PRE_DIR/archive, the bare archive name (0600; the directory is root-only
# too). rr_ssh_revert takes only the records of runs for the same archive, so
# a run for an older archive cannot hand it an older /etc/ssh.
rr_pre_dir() {
  mkdir -p -- "$PRE_DIR${1:+/$1}" || return 1
  if [[ ! -f "$PRE_DIR/archive" ]]; then
    printf '%s\n' "$ARC_NAME" > "$PRE_DIR/archive" || return 1
    chmod 600 -- "$PRE_DIR/archive" || return 1
  fi
}

# rr_apply <phase> <list0> <src> <dst>: copy for real. Overwritten files go to
# $PRE_DIR/<phase>/ (ROOT-relative); the itemized log is appended to
# $PRE_DIR/<phase>.log. A path must be written by at most one rr_apply per
# phase, or its first backup is lost.
rr_apply() {
  local phase=$1 list=$2 src=$3 dst=$4 rel
  rel="$(rr_rel "$dst")" || return 1
  rr_pre_dir "$phase" || return 1
  rr_snapshot "$list" "$rel" >> "$PRE_DIR/$phase.meta"
  rr_rsync --files-from="$list" \
    --backup --backup-dir="$PRE_DIR/$phase/$rel" \
    --out-format="%i ${rel//%/%%}%n" -- "${src%/}/" "${dst%/}/" >> "$PRE_DIR/$phase.log" || return 1
}

# rr_log_name <path>: a name escaped the way rsync's itemize output escapes
# it (control characters and backslashes as \#ooo), for hooks that add their
# own lines to a phase log.
rr_log_name() { perl -e '$_ = shift; s/([\x00-\x1f\\])/sprintf("\\#%03o", ord $1)/ge; print' -- "$1"; }

# rr_log_created <log>: the entries a log records as newly created, as NUL
# records "<d|f><path>". rsync escapes odd bytes as \#ooo; decoded here.
rr_log_created() {
  perl -ne '
    chomp;
    next unless /^(\S+) (.*)$/s;
    my ($f, $n) = ($1, $2);
    next unless $f =~ /^..\+{9}$/;
    $n =~ s/\\#([0-7]{3})/chr oct $1/ge;
    $n =~ s{/$}{};
    print((substr($f, 1, 1) eq "d" ? "d" : "f"), $n, "\0");' -- "$1"
}

# rr_under <path> <prefix>: 0 when <prefix> is empty, or <path> is <prefix>
# or lies under it (ROOT-relative names, no trailing slash).
rr_under() { [[ -z "$2" || "$1" == "$2" || "$1" == "$2"/* ]]; }

# rr_rollback <phase> [<prefix>]: undo the phase: delete what it created, put
# back what it overwrote, then restore the attributes it changed. With
# <prefix> (ROOT-relative, e.g. etc/ssh), only that path and what lies under
# it are undone, from the same records; the rest of the phase stays.
rr_rollback() {
  local phase=$1 only=${2:-} base="${ROOT%/}" log="$PRE_DIR/$phase.log" bak="$PRE_DIR/$phase"
  local meta="$PRE_DIR/$phase.meta" rec p t i m u g mtime rc=0
  local -a files=() dirs=() mp=() mm=() mu=() mg=() mt=()

  if [[ -f "$log" ]]; then
    while IFS= read -r -d '' rec; do
      rr_under "${rec:1}" "$only" || continue
      if [[ "${rec:0:1}" == d ]]; then dirs+=("${rec:1}"); else files+=("${rec:1}"); fi
    done < <(rr_log_created "$log")
  fi
  for p in "${files[@]}"; do
    t="$base/$p"
    if [[ -L "$t" || ( -e "$t" && ! -d "$t" ) ]]; then rm -f -- "$t" || rc=1; fi
  done
  # Parents are logged before their children, so reverse order is deepest first.
  for (( i = ${#dirs[@]} - 1; i >= 0; i-- )); do
    t="$base/${dirs[i]}"
    if [[ -d "$t" && ! -L "$t" ]]; then rmdir -- "$t" 2> /dev/null || true; fi
  done

  if [[ -d "$bak" ]]; then
    while IFS= read -r -d '' p; do
      rr_under "$p" "$only" || continue
      t="$base/$p"
      if [[ -L "$t" || ( -e "$t" && ! -d "$t" ) ]]; then rm -f -- "$t" || rc=1; fi
      if [[ -d "$t" ]]; then
        echo "rollback: cannot put back $p (a directory is in the way)" >&2
        rc=1
        continue
      fi
      cp -a -- "$bak/$p" "$t" || rc=1
    done < <(find "$bak" -mindepth 1 ! -type d -printf '%P\0')
  fi

  if [[ -f "$meta" ]]; then
    while IFS= read -r -d '' p && IFS= read -r -d '' m && IFS= read -r -d '' u \
          && IFS= read -r -d '' g && IFS= read -r -d '' mtime; do
      rr_under "$p" "$only" || continue
      mp+=("$p"); mm+=("$m"); mu+=("$u"); mg+=("$g"); mt+=("$mtime")
    done < "$meta"
    # Newest snapshot first, so the oldest (the true original) wins.
    for (( i = ${#mp[@]} - 1; i >= 0; i-- )); do
      t="$base/${mp[i]}"
      [[ -e "$t" || -L "$t" ]] || continue
      chown -h "${mu[i]}:${mg[i]}" -- "$t" || rc=1
      if [[ ! -L "$t" ]]; then chmod "${mm[i]}" -- "$t" || rc=1; fi
      touch -h -d "@${mt[i]}" -- "$t" || rc=1
    done
  fi
  return $rc
}

# rr_run_phase <phase>: list, preview, "already done" when nothing would
# change, confirm, precheck, apply, check, then rollback + exit 2 on failure.
rr_run_phase() {
  local phase=$1 rc=0
  RR_LIST="$WORK/$phase.list0"
  RR_INCOMPLETE=""
  : > "$RR_LIST"
  if rr_has_hook "$phase" list && ! "rr_${phase}_list" > "$RR_LIST"; then
    echo "$phase: could not list the archive's paths; refused, nothing written" >&2
    exit 1
  fi
  RR_PRUNED=()
  if ! rr_prune_symlinked_dirs "$RR_LIST" "$STAGE" "$ROOT"; then
    echo "$phase: could not filter the path list; refused, nothing written" >&2
    exit 1
  fi

  PREVIEW_COUNT=0
  if [[ -s "$RR_LIST" ]] && ! rr_preview "$phase" "$RR_LIST" "$STAGE" "$ROOT"; then
    echo "$phase: preview failed; refused, nothing written" >&2
    exit 1
  fi
  if rr_has_hook "$phase" preview && ! "rr_${phase}_preview"; then
    echo "$phase: preview failed; refused, nothing written" >&2
    exit 1
  fi
  if (( PREVIEW_COUNT == 0 )); then
    if [[ -n "$RR_INCOMPLETE" ]]; then
      echo "$phase: incomplete: $RR_INCOMPLETE (refused above); nothing else to change"
    else
      echo "$phase: already done"
    fi
    return 0
  fi
  echo "$phase: $PREVIEW_COUNT change(s)"
  if ! rr_confirm "$phase"; then
    echo "$phase: skipped"
    return 0
  fi

  if rr_has_hook "$phase" precheck && ! "rr_${phase}_precheck"; then
    echo "$phase: the staged files failed their check; refused, nothing written" >&2
    exit 1
  fi

  if [[ -s "$RR_LIST" ]] && ! rr_apply "$phase" "$RR_LIST" "$STAGE" "$ROOT"; then rc=1; fi
  if (( rc == 0 )) && rr_has_hook "$phase" apply && ! "rr_${phase}_apply"; then rc=1; fi
  if (( rc == 0 )); then
    if rr_has_hook "$phase" check && ! "rr_${phase}_check"; then rc=2; fi
    # Test-only seam (inert unless set; sudo does not pass it through).
    if [[ "${RR_TEST_FAIL_CHECK:-}" == "$phase" ]]; then
      echo "$phase: check forced to fail (RR_TEST_FAIL_CHECK)"
      rc=2
    fi
  fi
  if (( rc == 0 )); then
    echo "$phase: check ok"
    # A failed post-apply step (a service that will not restart on the
    # restored config) counts as a failed check: the files go back too.
    if rr_has_hook "$phase" after && ! "rr_${phase}_after"; then rc=3; fi
  fi
  if (( rc != 0 )); then
    case $rc in
      1) echo "$phase: apply FAILED; rolling back" >&2 ;;
      2) echo "$phase: check FAILED; rolling back" >&2 ;;
      *) echo "$phase: a post-apply step FAILED; rolling back" >&2 ;;
    esac
    # Files first, then the phase's own undo (accounts, volumes, a reload),
    # and only then is the result reported: "as it was" is said only when
    # both succeeded and the phase reports nothing that stays.
    local rb=0 hk=0
    rr_rollback "$phase" || rb=1
    if rr_has_hook "$phase" rolledback && ! "rr_${phase}_rolledback"; then hk=1; fi
    if (( rb == 1 )); then
      echo "$phase: rollback INCOMPLETE; compare by hand against $PRE_DIR/$phase/" >&2
    fi
    if (( hk == 1 )); then
      if (( rb == 0 )); then
        echo "$phase: rolled back the files, but the step after them FAILED (above); check by hand" >&2
      else
        echo "$phase: the step after the rollback FAILED too (above); check by hand" >&2
      fi
    fi
    if rr_has_hook "$phase" stays && "rr_${phase}_stays" >&2; then
      :
    elif (( rb == 0 && hk == 0 )); then
      echo "$phase: rolled back; the target is as it was before this phase" >&2
    fi
    echo "stopping: later phases were not offered" >&2
    exit 2
  fi
  # A phase that wrote no files (services) has no backup directory to name.
  local kept=""
  if [[ -d "$PRE_DIR/$phase" ]]; then kept=" (overwritten files kept under $PRE_DIR/$phase/)"; fi
  if [[ -n "$RR_INCOMPLETE" ]]; then
    echo "$phase: incomplete: $RR_INCOMPLETE (refused above); the rest applied$kept"
  else
    echo "$phase: done$kept"
  fi
}

# rr_is_pkg_owned <host-abs-path>: 0 when the HOST's dpkg database lists the
# path as a package's file or conffile, 1 when it does not, 2 when dpkg could
# not answer (dpkg-query -S exit >= 2, or the Conffiles listing failed).
# Callers must treat 2 as "unknown" and refuse: reading it as "not owned"
# would let an old release's package file overwrite the new one. The path
# has no ROOT prefix: it is what dpkg knows it as. Files the operator
# created are not package-owned.
#
# dpkg-query -S takes a pattern, not a path: a name holding * ? [ or \ is a
# glob that can match other files. So those characters are escaped (which
# still makes dpkg glob, but only the name itself can match), and the answer
# counts only when an output line names exactly this path, as
# "<pkg>[, <pkg>...]: <path>" ("diversion by ..." lines are not ownership).
# The Conffiles listing is read once per run (cached in $WORK) and matched
# exactly too: " <path> <md5>[ obsolete|remove-on-upgrade]".
rr_is_pkg_owned() {
  local p=$1 pat out cf rc=0
  pat=${p//\\/\\\\}
  pat=${pat//\*/\\*}
  pat=${pat//\?/\\?}
  pat=${pat//\[/\\[}
  out="$(dpkg-query -S "$pat" 2> /dev/null)" || rc=$?
  # 1 is "no path found"; anything higher is dpkg failing.
  if (( rc > 1 )); then return 2; fi
  if [[ -n "$out" ]] && RR_P="$p" awk '
      {
        p = ENVIRON["RR_P"]; n = length($0) - length(p) - 2
        if (n > 0 && substr($0, n + 1) == ": " p) {
          pkgs = substr($0, 1, n)
          if (pkgs !~ /^diversion by / && pkgs ~ /^[^ ,]+(, [^ ,]+)*$/) found = 1
        }
      }
      END { exit !found }' <<< "$out"; then
    return 0
  fi
  if [[ -n "$WORK" && -d "$WORK" ]]; then
    cf="$WORK/conffiles"
    # Cached only when the listing succeeded, so a failure is never
    # remembered as "no conffiles".
    if [[ ! -f "$cf" ]]; then
      if ! dpkg-query -W -f='${Conffiles}\n' > "$cf.part" 2> /dev/null; then
        rm -f -- "$cf.part"
        return 2
      fi
      mv -f -- "$cf.part" "$cf"
    fi
    rr_conffile_match "$p" < "$cf"
  else
    out="$(dpkg-query -W -f='${Conffiles}\n' 2> /dev/null)" || return 2
    rr_conffile_match "$p" <<< "$out"
  fi
}

# rr_conffile_match <path> < Conffiles listing: 0 when a line is exactly that
# path followed by its md5 (or "newconffile") and only known flags.
rr_conffile_match() {
  RR_P="$1" awk '
    {
      p = ENVIRON["RR_P"]; l = $0; sub(/^ /, "", l)
      if (substr(l, 1, length(p) + 1) != p " ") next
      k = split(substr(l, length(p) + 2), t, " ")
      if (!(length(t[1]) == 32 && t[1] ~ /^[0-9a-f]+$/) && t[1] != "newconffile") next
      for (i = 2; i <= k; i++) if (t[i] != "obsolete" && t[i] != "remove-on-upgrade") next
      found = 1
    }
    END { exit !found }'
}

# rr_ucf_registered <host-abs-path>: 0 when ucf's registry on the target
# (var/lib/ucf/registry, "<package> <path>" per line) lists the path, 1 when
# it does not or there is no registry, 2 when a registry is there but cannot
# be read (callers refuse, as for a dpkg failure). ucf-managed files, such as
# openssh-server's sshd_config, are package configuration that dpkg-query
# does not know about. The file is read directly, not through ucfq.
rr_ucf_registered() {
  local reg="${ROOT%/}/var/lib/ucf/registry" rc=0
  [[ -e "$reg" || -L "$reg" ]] || return 1
  [[ -f "$reg" && -r "$reg" ]] || return 2
  RR_P="$1" awk '
    { l = $0; sub(/^[^ \t]+[ \t]+/, "", l); sub(/[ \t]+$/, "", l); if (l == ENVIRON["RR_P"]) found = 1 }
    END { exit !found }' "$reg" || rc=$?
  if (( rc > 1 )); then return 2; fi
  return $rc
}

# rr_is_pkg_config <host-abs-path>: cross-mode ownership, for the etc and apt
# phases' review routing: 0 when dpkg owns the path (rr_is_pkg_owned) or ucf
# has it registered, 1 when neither, 2 when either could not answer.
rr_is_pkg_config() {
  local rc=0
  rr_is_pkg_owned "$1" || rc=$?
  if (( rc != 1 )); then return $rc; fi
  rr_ucf_registered "$1"
}

# --- lists -------------------------------------------------------------------

# rr_find_list <top>: every path under <top> in the staging tree.
rr_find_list() {
  [[ -e "$STAGE/$1" || -L "$STAGE/$1" ]] || return 0
  (cd "$STAGE" && find "$1" -print0)
}

# rr_key_accounts <phase>: NUL list of the account homes (ROOT-relative) the
# archive holds, for the key merge.
rr_key_accounts() {
  case "$1" in
    home) if [[ -d "$STAGE/home" && ! -L "$STAGE/home" ]]; then
            (cd "$STAGE" && find home -mindepth 1 -maxdepth 1 -type d -print0 | sort -z) \
              | rr_home_drop_refused
          fi ;;
    root) if [[ -d "$STAGE/root" && ! -L "$STAGE/root" ]]; then printf 'root\0'; fi ;;
  esac
  return 0
}

# rr_keys_refusal <home> [<keys-file>]: sets RR_REFUSED to the first path
# that rules the account out, or "" when none does:
#   - the home at or under a directory the engine pruned (RR_PRUNED);
#   - ANY component from ROOT down to the home, its .ssh and (when named)
#     that keys file, that is a symlink on the target (so /home itself
#     being a link counts, not just the account's own directory);
#   - a .ssh that is not a directory, a keys file that is not a regular file.
# The merge never writes through such a path.
rr_keys_refusal() {
  local h=$1 kf=${2:-} b="${ROOT%/}" p r acc=""
  local -a paths=()
  RR_REFUSED="" RR_REFUSED_WHY=""
  for r in "${RR_PRUNED[@]}"; do
    if [[ "$h" == "$r" || "$h" == "$r"/* ]]; then
      RR_REFUSED=$r; RR_REFUSED_WHY="is a symlink"; return 0
    fi
  done
  IFS=/ read -r -a paths <<< "$h"
  for p in "${paths[@]}" .ssh ${kf:+"$kf"}; do
    acc="${acc:+$acc/}$p"
    if [[ -L "$b/$acc" ]]; then RR_REFUSED=$acc; RR_REFUSED_WHY="is a symlink"; return 0; fi
  done
  if [[ -e "$b/$h/.ssh" && ! -d "$b/$h/.ssh" ]]; then
    RR_REFUSED="$h/.ssh"; RR_REFUSED_WHY="is not a directory"
  elif [[ -n "$kf" && -e "$b/$h/.ssh/$kf" && ! -f "$b/$h/.ssh/$kf" ]]; then
    RR_REFUSED="$h/.ssh/$kf"; RR_REFUSED_WHY="is not a regular file"
  fi
  return 0
}

# rr_account_list <top>: every path under <top> except the login-keys files
# (merged instead, see rr_merge_keys). A symlinked home or .ssh on the target
# is pruned by the engine (rr_prune_symlinked_dirs), like any other directory.
rr_account_list() {
  [[ -d "$STAGE/$1" && ! -L "$STAGE/$1" ]] || return 0
  (cd "$STAGE" && find "$1" \( -path '*/.ssh/authorized_keys' -o -path '*/.ssh/authorized_keys2' \) \
    -prune -o -print0)
}

# --- login-key merge ---------------------------------------------------------

# rr_new_keys <host-file|/dev/null> <staged-file> <summary|lines>: archived key
# lines whose key is not already on the host (compared by key body; blank and
# comment lines skipped). "summary" prints "type<TAB>comment" per key, never
# the body; "lines" prints the lines to append.
rr_new_keys() {
  awk -v mode="$3" '
    # A line is [options] type body [comment], parsed the way sshd does: try
    # the line as a key; if that fails, skip one options token (up to the
    # first blank outside "..." quotes, where \" is an escaped quote) and try
    # once more. Scanning tokens instead would let a quoted option such as
    # command="echo ssh-ed25519 AAAA..." pass for the key, print the real body
    # as the "comment", and make keys sharing that option dedupe each other.
    # A type is an exact OpenSSH name and its body starts "AAAA". With no
    # match the summary is "?" (nothing from the line) and the whole line is
    # its own dedup key.
    BEGIN {
      typere = "^((ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521))(-cert-v01@openssh\\.com)?" \
               "|sk-(ssh-ed25519|ecdsa-sha2-nistp256)(@openssh\\.com|-cert-v01@openssh\\.com))$"
    }
    function tryparse(s,   n, f, i) {
      n = split(s, f, /[ \t]+/)
      if (n < 2 || f[1] !~ typere || f[2] !~ /^AAAA/) return 0
      ktype = f[1]; kbody = f[2]; kcomment = ""
      for (i = 3; i <= n; i++) kcomment = kcomment (kcomment == "" ? "" : " ") f[i]
      return 1
    }
    function parse(line,   s, n, i, c, q) {
      s = line
      sub(/^[ \t]+/, "", s)
      if (tryparse(s)) return
      n = length(s); q = 0
      for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (!q && (c == " " || c == "\t")) break
        if (c == "\\" && substr(s, i + 1, 1) == "\"") { i++; continue }
        if (c == "\"") q = !q
      }
      s = substr(s, i)
      sub(/^[ \t]+/, "", s)
      if (tryparse(s)) return
      ktype = "?"; kbody = line; kcomment = ""
    }
    { sub(/\r$/, "") }
    /^[ \t]*(#|$)/ { next }
    FILENAME == ARGV[1] { parse($0); have[kbody] = 1; next }
    {
      parse($0)
      if (kbody in have) next
      have[kbody] = 1
      if (mode == "summary") print ktype "\t" kcomment; else print
    }' "$1" "$2"
}

# rr_merge_keys <phase> <preview|apply>: login keys (every file in
# RR_KEY_FILES) are merged, never replaced: archived keys missing on the host
# are appended; host lines are never removed or reordered. Preview lists
# "key + <account> <type> <comment>" (plus "(<file>)" for any file but the
# first) and adds to PREVIEW_COUNT; refusals are listed but not counted.
rr_merge_keys() {
  local phase=$1 mode=$2 b="${ROOT%/}" h acct kf tag src hostf ktype kcomment
  while IFS= read -r -d '' h; do
    acct="${h##*/}"
    rr_keys_refusal "$h"
    if [[ -n "$RR_REFUSED" ]]; then
      if [[ "$mode" == preview ]]; then
        echo "  refused: $RR_REFUSED $RR_REFUSED_WHY; left untouched, keys for $acct not merged"
      fi
      continue
    fi
    for kf in "${RR_KEY_FILES[@]}"; do
      src="$STAGE/$h/.ssh/$kf"
      [[ -f "$src" && ! -L "$src" ]] || continue
      rr_keys_refusal "$h" "$kf"
      if [[ -n "$RR_REFUSED" ]]; then
        if [[ "$mode" == preview ]]; then
          echo "  refused: $RR_REFUSED $RR_REFUSED_WHY; left untouched, keys for $acct not merged"
        fi
        continue
      fi
      if [[ "$mode" == apply ]]; then
        rr_append_keys "$phase" "$h" "$kf" || return 1
        continue
      fi
      tag=""
      if [[ "$kf" != "${RR_KEY_FILES[0]}" ]]; then tag=" ($kf)"; fi
      hostf=/dev/null
      if [[ -f "$b/$h/.ssh/$kf" ]]; then hostf="$b/$h/.ssh/$kf"; fi
      while IFS=$'\t' read -r ktype kcomment; do
        echo "  key + $acct $ktype${kcomment:+ $kcomment}$tag"
        PREVIEW_COUNT=$((PREVIEW_COUNT + 1))
      done < <(rr_new_keys "$hostf" "$src" summary)
    done
  done < <(rr_key_accounts "$phase")
  return 0
}

# rr_append_keys <phase> <home> <keys-file>: append the archived keys the
# host's file lacks. Writes never follow a symlink:
#   - the refusal checks (every path component from ROOT down) are repeated
#     immediately before writing;
#   - the work happens from inside the home and then .ssh, each entered with
#     cd -P and verified against the PHYSICAL ROOT plus the account's
#     relative path (ROOT is resolved at startup), so a link anywhere from
#     ROOT down, swapped in at any time, makes the check fail;
#   - a missing .ssh is created relative to that verified home;
#   - an existing keys file is first backed up with cp -a (which never
#     follows a link), and only the backup is read and used as the owner/mode
#     reference, so a link swapped in after the check can neither be read
#     through nor lend its attributes;
#   - the new content is built in a temp file in .ssh and renamed over the
#     keys file; a rename replaces a link at the destination, never writes
#     through it.
# An existing file keeps its owner and mode. Only what the merge creates (the
# file, or .ssh) gets the account's ownership, taken from the home, at 0600
# (.ssh 0700). Backups and a log of created entries let rr_rollback undo it.
rr_append_keys() {
  local phase=$1 h=$2 kf=$3 b="${ROOT%/}" hostf=/dev/null
  local src="$STAGE/$h/.ssh/$kf" bakdir="$PRE_DIR/$phase/$h/.ssh"
  rr_keys_refusal "$h" "$kf"
  if [[ -n "$RR_REFUSED" ]]; then
    echo "  refused: $RR_REFUSED $RR_REFUSED_WHY (changed during the run)" >&2
    return 1
  fi
  # Only decides whether there is anything to do; the lines written are
  # computed again below, from the backup.
  if [[ -f "$b/$h/.ssh/$kf" ]]; then hostf="$b/$h/.ssh/$kf"; fi
  [[ -n "$(rr_new_keys "$hostf" "$src" lines)" ]] || return 0
  # The phase log below may be the run's first write.
  rr_pre_dir || return 1
  (
    tmp="" new="" owner="" bak=/dev/null tag=""
    trap 'if [[ -n "$tmp" ]]; then rm -f -- "$tmp"; fi' EXIT
    if ! cd -P -- "$b/$h" 2> /dev/null || [[ "$(pwd -P)" != "$b/$h" ]]; then
      echo "  refused: $h is not where it was checked (a symlink on the way?)" >&2
      exit 1
    fi
    owner="$(stat -c '%u:%g' .)" || exit 1
    if [[ ! -e .ssh && ! -L .ssh ]]; then
      mkdir -m 700 .ssh || exit 1
      chown -h -- "$owner" .ssh || exit 1
      printf 'cd+++++++++ %s/\n' "$(rr_log_name "$h/.ssh")" >> "$PRE_DIR/$phase.log"
    fi
    if ! cd -P .ssh 2> /dev/null || [[ "$(pwd -P)" != "$b/$h/.ssh" ]]; then
      echo "  refused: $h/.ssh is not where it was checked (a symlink?)" >&2
      exit 1
    fi
    if [[ -L "$kf" || ( -e "$kf" && ! -f "$kf" ) ]]; then
      echo "  refused: $h/.ssh/$kf changed during the run" >&2
      exit 1
    fi
    if [[ -e "$kf" ]]; then
      mkdir -p -- "$bakdir" || exit 1
      cp -a -- "$kf" "$bakdir/" || exit 1
      bak="$bakdir/$kf"
      if [[ -L "$bak" || ! -f "$bak" ]]; then
        echo "  refused: $h/.ssh/$kf changed during the run" >&2
        exit 1
      fi
    fi
    new="$(rr_new_keys "$bak" "$src" lines)" || exit 1
    [[ -n "$new" ]] || exit 0
    tmp="$(mktemp ".$kf.restore.XXXXXX")" || exit 1
    if [[ "$bak" != /dev/null ]]; then
      cat -- "$bak" > "$tmp" || exit 1
      if [[ -s "$tmp" && -n "$(tail -c 1 -- "$tmp")" ]]; then echo >> "$tmp"; fi
      chown -h --reference="$bak" -- "$tmp" || exit 1
      chmod --reference="$bak" -- "$tmp" || exit 1
    else
      chown -h -- "$owner" "$tmp" || exit 1
      chmod 600 -- "$tmp" || exit 1
      printf '>f+++++++++ %s\n' "$(rr_log_name "$h/.ssh/$kf")" >> "$PRE_DIR/$phase.log"
    fi
    printf '%s\n' "$new" >> "$tmp" || exit 1
    mv -f -T -- "$tmp" "$kf" || exit 1
    tmp=""
    if [[ "$kf" != "${RR_KEY_FILES[0]}" ]]; then tag=" ($kf)"; fi
    echo "  keys: ${h##*/} +$(printf '%s\n' "$new" | wc -l)$tag"
  ) || return 1
}

# --- phases ------------------------------------------------------------------

rr_sbin_list() { rr_find_list usr/local/sbin; }
# Done when every listed file is present at the target.
rr_sbin_check() {
  local p ok=0
  while IFS= read -r -d '' p; do
    if [[ ! -e "${ROOT%/}/$p" && ! -L "${ROOT%/}/$p" ]]; then
      echo "sbin: missing after apply: $(rr_log_name "$p")"
      ok=1
    fi
  done < "$RR_LIST"
  return $ok
}
rr_phase_sbin() { rr_run_phase sbin; }

# Homes whose owner is not on this host. Extraction (tar as root) gives each
# entry the owner and group NAMES its header records when this host has them,
# and otherwise the header's numeric UID/GID, which here may belong to someone
# else (an account the accounts phase refused because its UID is taken). So
# the decision keys on what tar uses, the header of home/<x>/:
#   - owner: fine if the header's owner name exists on this host (tar maps by
#     name: root-owned lost+found passes), or if the numeric UID is 0;
#   - group: the same, with the group name and the numeric GID;
#   - in addition, an archived human account (UID in RR_ACC_UID_MIN..MAX)
#     whose home is /home/<x> must be on this host with a human UID (the
#     accounts phase refuses or has not yet created it otherwise);
#   - no header found for it: refused.
# A refused home is left out entirely (its files and its key merge), listed
# with its reason, and makes the phase "incomplete".
RR_HOME_REFUSED=()
RR_HOME_WHY=()

# rr_home_refusals: sets RR_HOME_REFUSED, RR_HOME_WHY (and RR_INCOMPLETE).
# Header names come from the setup listing (RR_MEMBERS "o" lines); the
# numeric ids need a second, --numeric-owner, listing, since tar -tv prints
# one or the other. Prints nothing: it runs inside the list hook, whose
# stdout is the list.
rr_home_refusals() {
  local h hn hi un gn ui gi claim cu nums why
  RR_HOME_REFUSED=() RR_HOME_WHY=()
  [[ -d "$STAGE/home" && ! -L "$STAGE/home" ]] || return 0
  rr_accounts_host
  nums="$(
    set -o pipefail
    LC_ALL=C tar -tvzf "$ARCHIVE" --numeric-owner 2> /dev/null \
      | awk 'NF == 6 && substr($1, 1, 1) == "d" && $6 ~ /^home\/[^\/]+\/$/ { print $6 " " $2 }'
  )" || return 1
  # The homes to judge, listed with their status checked: a home this loop
  # never saw would not be refused, yet rr_account_list would still list it.
  (
    set -o pipefail
    cd "$STAGE" && find home -mindepth 1 -maxdepth 1 -type d -print0 | sort -z
  ) > "$WORK/home.tops" || return 1
  while IFS= read -r -d '' h; do
    why=""
    hn="$(printf '%s\n' "$RR_MEMBERS" | RR_H="$h/" awk '$1 == "o" && $2 == ENVIRON["RR_H"] { print $3; exit }')"
    hi="$(printf '%s\n' "$nums" | RR_H="$h/" awk '$1 == ENVIRON["RR_H"] { print $2; exit }')"
    un="${hn%%/*}" gn="${hn#*/}" ui="${hi%%/*}" gi="${hi#*/}"
    claim=""
    if [[ -f "$STAGE/etc/passwd" && ! -L "$STAGE/etc/passwd" ]]; then
      claim="$(RR_H="/$h" awk -F: -v lo="$RR_ACC_UID_MIN" -v hi="$RR_ACC_UID_MAX" '
                 ($6 == ENVIRON["RR_H"] || $6 == ENVIRON["RR_H"] "/") && $3 ~ /^[0-9]+$/ \
                   && $3 + 0 >= lo && $3 + 0 <= hi { print $1; exit }' "$STAGE/etc/passwd")" || return 1
    fi
    cu=""
    if [[ -n "$claim" ]]; then cu="${RR_HU[$claim]:-}"; fi
    if [[ -z "$hn" || -z "$hi" || "$hn" != */* || "$hi" != */* ]]; then
      why="its owner is not recorded in the archive"
    elif [[ -n "$claim" ]] && ! { [[ "$cu" =~ $RR_ACC_NUM_RE ]] \
           && (( cu >= RR_ACC_UID_MIN && cu <= RR_ACC_UID_MAX )); }; then
      why="its account is not on this host"
    elif ! { [[ ! "$un" =~ ^[0-9]*$ && -n "${RR_HU[$un]:-}" ]] || [[ "$ui" == 0 ]]; }; then
      why="its account is not on this host"
    elif ! { [[ ! "$gn" =~ ^[0-9]*$ && -n "${RR_HG[$gn]:-}" ]] || [[ "$gi" == 0 ]]; }; then
      why="its group is not on this host"
    fi
    if [[ -n "$why" ]]; then RR_HOME_REFUSED+=("$h") RR_HOME_WHY+=("$why"); fi
  done < "$WORK/home.tops"
  if (( ${#RR_HOME_REFUSED[@]} > 0 )); then
    RR_INCOMPLETE="${#RR_HOME_REFUSED[@]} home(s) not restored"
  fi
  return 0
}

# rr_home_drop_refused: filter a NUL list, dropping every path at or under a
# refused home.
rr_home_drop_refused() {
  perl -0ne '
    BEGIN { %r = map { $_ => 1 } splice @ARGV }
    chomp;
    print "$_\0" unless m{^(home/[^/]+)} && $r{$1};' -- "${RR_HOME_REFUSED[@]}"
}

# A failed refusal pass must fail the list hook (exit 1, nothing written):
# otherwise nothing would be refused and every staged home restored.
rr_home_list() {
  rr_home_refusals || return 1
  rr_account_list home | rr_home_drop_refused
}
rr_home_preview() {
  local i
  for (( i = 0; i < ${#RR_HOME_REFUSED[@]}; i++ )); do
    echo "  refused: $(rr_log_name "${RR_HOME_REFUSED[i]}"): ${RR_HOME_WHY[i]}; nothing under it restored"
  done
  rr_merge_keys home preview
}
rr_home_apply() { rr_merge_keys home apply; }
rr_phase_home() { rr_run_phase home; }

rr_root_list() { rr_account_list root; }
rr_root_preview() { rr_merge_keys root preview; }
rr_root_apply() { rr_merge_keys root apply; }
rr_phase_root() { rr_run_phase root; }

rr_cron_list() { rr_find_list var/spool/cron; }
rr_phase_cron() { rr_run_phase cron; }

# --- apt ---------------------------------------------------------------------

# Packages that belong to the provider-built machine (kernel, bootloader,
# cloud and network setup): never installed from the archive's list.
RR_APT_NEVER=('linux-image-*' 'linux-headers-*' 'linux-modules-*' 'grub*' 'shim*' 'cloud-*'
              'netplan*' 'ifupdown*' 'network-manager*' 'qemu-guest-agent' 'open-vm-tools*')
RR_APT_RW=""        # cross mode: rewritten copies of the third-party sources, under $WORK
RR_APT_RWLIST=""    # NUL list of those copies (paths relative to RR_APT_RW)
RR_APT_SEL=""       # the filtered selection list
RR_APT_TODO=()      # filtered packages the host does not have in any state: the
                    # only ones fed to dpkg --set-selections
RR_APT_KEPT=()      # cross mode: the archive's distribution sources/keyrings, not restored
RR_APT_REVIEW=()    # cross mode: package-owned config that differs: not copied, listed
RR_APT_DPKG=0       # the apply reached dpkg (a rollback leaves its changes)

# rr_pkg_filter < dpkg --get-selections output: "<name> install" for every
# install line, minus RR_APT_NEVER (matched against the name without its
# :arch qualifier). deinstall, purge and hold lines, comments, and anything
# that is not a package name are dropped: the phase only asks for installs
# (and dselect-upgrade runs with --no-remove; see rr_apt_apply).
rr_pkg_filter() {
  local name state rest g
  while read -r name state rest || [[ -n "$name" ]]; do
    [[ "$state" == install && -z "$rest" ]] || continue
    [[ "$name" =~ ^[a-z0-9][a-z0-9+.-]*(:[a-z0-9-]+)?$ ]] || continue
    for g in "${RR_APT_NEVER[@]}"; do
      # shellcheck disable=SC2053  # $g is a glob on purpose
      if [[ "${name%%:*}" == $g ]]; then continue 2; fi
    done
    printf '%s install\n' "$name"
  done
}

# rr_rewrite_codename <file> <old> <new>: print <file> with <old> replaced by
# <new> wherever it is a whole token, bounded by the start or end of the
# line, whitespace, / - : or ". So "trixie-security" and ".../trixie-backports/"
# are rewritten and "trixieish" is not. Keyring paths are never touched (a
# renamed path names a file that does not exist):
#   - deb822 *.sources: the Signed-By field, with all its continuation lines
#     (a path, or an inline key block whose body must not be altered), is
#     left alone; every other field is rewritten, folded continuation lines
#     included (a "Suites: trixie" folded onto " trixie-updates" must not
#     keep half the old release);
#   - one-line entries: the [options] block (signed-by=...) is left alone.
# The names reach perl through the environment and are matched as literal
# text, never as code or as a pattern.
rr_rewrite_codename() {
  local deb822=""
  if [[ "$1" == *.sources ]]; then deb822=1; fi
  RR_OLD=$2 RR_NEW=$3 RR_DEB822=$deb822 perl -pe '
    BEGIN { $o = $ENV{RR_OLD}; $n = $ENV{RR_NEW}; $d = $ENV{RR_DEB822}; $f = "" }
    next if $o eq "";
    if ($d) {
      if (/^\s*$/) { $f = "" }                       # paragraph break
      elsif (/^[ \t]/) { next if $f eq "signed-by" } # continuation of field $f
      elsif (/^([^\s#:][^:]*):/) { $f = lc $1; next if $f eq "signed-by" }
    } elsif (/^(\s*deb(?:-src)?\s+\[[^\]]*\])(.*)$/s) {
      my ($opt, $rest) = ($1, $2);
      $rest =~ s{(?<![^\s/:"-])\Q$o\E(?![^\s/:"-])}{$n}g;
      $_ = $opt . $rest;
      next;
    }
    s{(?<![^\s/:"-])\Q$o\E(?![^\s/:"-])}{$n}g;' -- "$1"
}

# rr_apt_uris <file>: the repository URIs a sources file names: the URI of
# each deb/deb-src line (after any [options] block), or every word of a
# deb822 URIs field, folded continuation lines included.
rr_apt_uris() {
  if [[ "$1" == *.sources ]]; then
    awk '
      /^[ \t]*$/ { f = ""; next }
      /^#/ { next }
      /^[ \t]/ { if (f == "uris") for (i = 1; i <= NF; i++) print $i; next }
      {
        f = ""
        if (match($0, /^[^:]+:/)) {
          f = tolower(substr($0, 1, RLENGTH - 1))
          if (f == "uris") {
            s = substr($0, RLENGTH + 1)
            k = split(s, w, /[ \t]+/)
            for (i = 1; i <= k; i++) if (w[i] != "") print w[i]
          }
        }
      }' "$1"
  else
    awk '$1 == "deb" || $1 == "deb-src" {
           i = 2
           if ($2 ~ /^\[/) { while (i <= NF && $i !~ /\]$/) i++; i++ }
           if (i <= NF) print $i
         }' "$1"
  fi
}

# rr_apt_distro_source <rel>: 0 for a sources.list.d file that is the
# distribution's own: debian.sources, or any *.sources or *.list file naming
# a debian.org host (the format must not decide: a backports repository
# written one way or the other is still the distribution's). In cross mode
# the host's own copies of these stay.
rr_apt_distro_source() {
  local u h
  [[ "$1" == etc/apt/sources.list.d/debian.sources ]] && return 0
  [[ ( "$1" == *.sources || "$1" == *.list ) && -f "$STAGE/$1" && ! -L "$STAGE/$1" ]] || return 1
  while IFS= read -r u; do
    [[ "$u" == *://* ]] || continue
    h=${u#*://}; h=${h%%/*}; h=${h##*@}; h=${h%%:*}; h=${h,,}
    if [[ "$h" == debian.org || "$h" == *.debian.org ]]; then return 0; fi
  done < <(rr_apt_uris "$STAGE/$1")
  return 1
}

# rr_apt_candidates: NUL list of every staged path the spec's apt paths
# cover: sources.list*, and sources.list.d/, keyrings/, trusted.gpg.d/,
# preferences.d/ and apt.conf.d/ with their contents. Never etc/apt itself
# (its attributes are the host's), and nothing when etc or etc/apt is a
# symlink in the archive.
rr_apt_candidates() {
  [[ -d "$STAGE/etc/apt" && ! -L "$STAGE/etc" && ! -L "$STAGE/etc/apt" ]] || return 0
  (
    cd "$STAGE" || exit 1
    shopt -s nullglob
    for p in etc/apt/sources.list*; do
      if [[ "$p" != etc/apt/sources.list.d && ( -f "$p" || -L "$p" ) ]]; then printf '%s\0' "$p"; fi
    done
    for d in sources.list.d keyrings trusted.gpg.d preferences.d apt.conf.d; do
      p=etc/apt/$d
      if [[ -d "$p" && ! -L "$p" ]]; then find "$p" -print0; fi
    done
  )
}

# rr_apt_rewrite_copy <rel>: cross mode: a copy of the staged third-party
# source under RR_APT_RW, with the codename rewritten. The staged file is
# never modified. The copy keeps the staged file's owner, mode and mtime, so
# a re-run compares equal once it is in place.
rr_apt_rewrite_copy() {
  local p=$1 dst="$RR_APT_RW/$1"
  mkdir -p -- "${dst%/*}" || return 1
  cp -a -- "$STAGE/$p" "$dst" || return 1
  rr_rewrite_codename "$STAGE/$p" "$OLD_CODENAME" "$NEW_CODENAME" > "$dst" || return 1
  touch -r "$STAGE/$p" -- "$dst" || return 1
  printf '%s\0' "$p" >> "$RR_APT_RWLIST"
}

# rr_apt_host_sel: "<name> <state>" for every package the host's dpkg knows
# (names without :arch). Without a pattern, --get-selections leaves out
# packages that are not installed.
rr_apt_host_sel() {
  dpkg --get-selections < /dev/null | awk 'NF >= 2 { n = $1; sub(/:.*/, "", n); print n, $2 }'
}

# rr_apt_missing <host-sel-file> <absent|deselected>: filtered packages that
# the host does not have in any state (absent), or has in a state other than
# install or hold (deselected: removed with its config left). (Keyed on
# FILENAME, not NR == FNR: an empty host file must not swallow the list.)
rr_apt_missing() {
  awk -v m="$2" '
    FILENAME == ARGV[1] { st[$1] = $2; next }
    {
      n = $1; sub(/:.*/, "", n)
      if (m == "absent" && !(n in st)) print $1
      if (m == "deselected" && (n in st) && st[n] != "install" && st[n] != "hold") print $1
    }' "$1" "$RR_APT_SEL"
}

# rr_apt_list: the apt config paths to restore, through rsync from staging.
#   - Normal mode: every candidate.
#   - Cross mode: the archive's distribution sources (sources.list*, see
#     rr_apt_distro_source) and debian-archive-* keyrings are dropped and
#     listed as kept; third-party sources.list.d files (*.list, *.sources) are
#     dropped here too, and restored instead from rewritten copies (see
#     rr_apt_apply); an apt.conf.d/ or preferences.d/ file that differs and
#     is package-owned on this host is dropped and listed for review, as the
#     etc phase does. If dpkg cannot answer, the phase is refused.
# Also computes the filtered selection list and, from it, the packages to
# install: those the host does not have in any state. A package the host
# already has (installed, on hold, or removed) keeps the host's selection.
# Messages go to stderr: stdout is the list.
rr_apt_list() {
  local p own
  RR_APT_RW="$WORK/apt-rw" RR_APT_RWLIST="$WORK/apt-rw.list0" RR_APT_SEL="$WORK/apt.selections"
  RR_APT_KEPT=() RR_APT_REVIEW=() RR_APT_TODO=()
  rm -rf -- "$RR_APT_RW"
  : > "$RR_APT_RWLIST"
  if [[ "$MODE" == cross && ( -z "$OLD_CODENAME" || -z "$NEW_CODENAME" ) ]]; then
    echo "apt: cross-release mode needs both release names to rewrite third-party sources (archive '$OLD_CODENAME', host '$NEW_CODENAME'); refusing the phase (nothing written)" >&2
    return 1
  fi

  rr_pkg_filter < "$STAGE/pkg-selections.txt" > "$RR_APT_SEL" || return 1
  if ! rr_apt_host_sel > "$WORK/apt.host"; then
    echo "apt: dpkg --get-selections FAILED; refusing the phase (nothing written)" >&2
    return 1
  fi
  mapfile -t RR_APT_TODO < <(rr_apt_missing "$WORK/apt.host" absent)

  while IFS= read -r -d '' p; do
    if [[ "$MODE" == cross && ! ( -d "$STAGE/$p" && ! -L "$STAGE/$p" ) ]]; then
      case "$p" in
        etc/apt/sources.list.d/*)
          if rr_apt_distro_source "$p"; then RR_APT_KEPT+=("$p"); continue; fi
          if [[ -f "$STAGE/$p" && ! -L "$STAGE/$p" && "${p#etc/apt/sources.list.d/}" != */* \
                && ( "$p" == *.list || "$p" == *.sources ) ]]; then
            rr_apt_rewrite_copy "$p" || return 1
            continue
          fi ;;
        etc/apt/sources.list*)
          RR_APT_KEPT+=("$p"); continue ;;
        etc/apt/keyrings/*|etc/apt/trusted.gpg.d/*)
          if [[ "${p##*/}" == debian-archive-* ]]; then RR_APT_KEPT+=("$p"); continue; fi ;;
        etc/apt/apt.conf.d/*|etc/apt/preferences.d/*)
          if ! rr_etc_same "$p"; then
            own=0
            rr_is_pkg_config "/$p" || own=$?
            if (( own == 2 )); then
              echo "apt: dpkg or ucf could not say whether /$(rr_log_name "$p") is package-owned; refusing the phase (nothing written)" >&2
              return 1
            fi
            if (( own == 0 )); then RR_APT_REVIEW+=("$p"); continue; fi
          fi ;;
      esac
    fi
    printf '%s\0' "$p"
  done < <(rr_apt_candidates | LC_ALL=C sort -zu)
}

# rr_apt_show_rewritten: each repository line the rewrite changed, as it will
# be written. Comment lines are never shown, and the rewrite never touches
# key lines, so no key material can appear. A user:password@ in a URL is
# masked all the same.
rr_apt_show_rewritten() {
  local p out
  out="$(
    while IFS= read -r -d '' p; do
      RR_NAME="${p#etc/apt/}" perl -e '
        sub esc { my $s = shift; $s =~ s/([\x00-\x1f\\])/sprintf("\\#%03o", ord $1)/ge; $s }
        open(my $a, "<", $ARGV[0]) or exit 1;
        open(my $b, "<", $ARGV[1]) or exit 1;
        while (defined(my $x = <$a>)) {
          my $y = <$b>;
          last unless defined $y;
          next if $x eq $y || $x =~ /^\s*#/;
          chomp $y;
          $y =~ s{://[^/\s\@]*\@}{://***@}g;
          print "    ", esc($ENV{RR_NAME}), ": ", esc($y), "\n";
        }' -- "$STAGE/$p" "$RR_APT_RW/$p" || exit 1
    done < "$RR_APT_RWLIST"
  )" || return 1
  [[ -n "$out" ]] || return 0
  echo "  rewritten for $NEW_CODENAME: (each changed repository line, as it will be written)"
  printf '%s\n' "$out"
}

# rr_apt_preview: after the itemized config changes: the rewritten
# third-party sources (itemized, then their changed lines), the kept and
# review-by-hand paths (not counted), and the packages that would be
# installed (each one counted).
rr_apt_preview() {
  local n=$PREVIEW_COUNT p r
  local -a rw=()
  # The rewritten copies stay out of any directory the engine refused (a
  # symlinked sources.list.d on this host): rsync would write through it.
  while IFS= read -r -d '' p; do
    for r in "${RR_PRUNED[@]}"; do
      if [[ "$p" == "$r"/* ]]; then continue 2; fi
    done
    rw+=("$p")
  done < "$RR_APT_RWLIST"
  : > "$RR_APT_RWLIST"
  if [[ ${#rw[@]} -gt 0 ]]; then printf '%s\0' "${rw[@]}" > "$RR_APT_RWLIST"; fi
  if [[ -s "$RR_APT_RWLIST" ]]; then
    rr_preview apt "$RR_APT_RWLIST" "$RR_APT_RW" "$ROOT" || return 1
    n=$((n + PREVIEW_COUNT))
    rr_apt_show_rewritten || return 1
  fi
  PREVIEW_COUNT=$n

  if [[ ${#RR_APT_KEPT[@]} -gt 0 ]]; then
    echo "  kept: this host's own distribution sources and keyrings stay; the archive's are not restored"
    for p in "${RR_APT_KEPT[@]}"; do echo "    $(rr_log_name "$p")"; done
  fi
  if [[ ${#RR_APT_REVIEW[@]} -gt 0 ]]; then
    echo "  review by hand: package-owned on this host and different in the archive; not copied"
    for p in "${RR_APT_REVIEW[@]}"; do echo "    $(rr_log_name "$p")"; done
  fi
  if [[ ${#RR_APT_TODO[@]} -gt 0 ]]; then
    echo "  packages to install (${#RR_APT_TODO[@]}; kernel, bootloader, cloud and network packages left out):"
    printf '    %s\n' "${RR_APT_TODO[@]}"
    PREVIEW_COUNT=$((PREVIEW_COUNT + ${#RR_APT_TODO[@]}))
    rr_apt_simulate || return 1
  fi
  return 0
}

# rr_apt_simulate: what else the apply's dselect-upgrade would change, listed
# by name and counted: every installed package it would upgrade, and every
# package it would pull in as a dependency. Found with read-only simulations
# (apt-get -s writes nothing, dpkg state included), since the apply's own
# selections cannot be set before the operator says yes:
#   - apt-get -s dselect-upgrade --no-remove: the host's own selections,
#     which is what the apply upgrades;
#   - apt-get -s install --no-remove <packages to install>: those packages
#     and their dependencies.
# Both use apt's package lists as they are now; the apply runs apt-get
# update first, which can add to this, and the preview always says so (and
# says so louder when the lists are empty). A package to install that apt
# shows no candidate for (apt-cache policy) is listed as not simulated. A
# failed step (apt-cache policy, or a simulation, including one where apt
# would have to remove a package) sets RR_APT_SIM_FAILED, and
# rr_apt_precheck then refuses the phase before anything is written. apt
# translates its labels, and sudo keeps LANG and LC_*: every call whose
# output is parsed runs with LC_ALL=C.
RR_APT_SIM_FAILED=0
rr_apt_simulate() {
  local out="$WORK/apt-sim.out" pol="$WORK/apt-sim.policy" known="$WORK/apt-sim.known"
  local p n k failed="" nolists=0
  local -a kn=() unk=() up=() dep=()
  local -A todo=()
  RR_APT_SIM_FAILED=0
  for p in "${RR_APT_TODO[@]}"; do todo[$p]=1 todo[${p%%:*}]=1; done
  : > "$out"
  # With no names, policy lists the package files apt has: only dpkg's own
  # status file (no repository line) means apt-get update has never run.
  if LC_ALL=C apt-cache policy < /dev/null > "$pol" 2>> "$out"; then
    if ! grep -q -E '^ *-?[0-9]+ [a-z][a-z0-9+.-]*:' "$pol"; then nolists=1; fi
  else
    failed="apt-cache policy"
  fi
  # Names apt prints as "<name>:" with a "Candidate:" line under them.
  if [[ -z "$failed" ]]; then
    if LC_ALL=C apt-cache policy "${RR_APT_TODO[@]}" < /dev/null > "$pol" 2>> "$out"; then
      awk '/^[^ \t].*:$/ { n = substr($0, 1, length($0) - 1); next }
           n != "" && $1 == "Candidate:" { if ($2 != "(none)") print n; n = "" }' "$pol" > "$known"
    else
      failed="apt-cache policy"
    fi
  fi
  if [[ -z "$failed" ]]; then
    for p in "${RR_APT_TODO[@]}"; do
      if grep -qxF -e "$p" -e "${p%%:*}" "$known"; then kn+=("$p"); else unk+=("$p"); fi
    done
    LC_ALL=C apt-get -s dselect-upgrade --no-remove < /dev/null >> "$out" 2>&1 || failed="apt-get -s"
  fi
  if [[ -z "$failed" && ${#kn[@]} -gt 0 ]]; then
    LC_ALL=C apt-get -s install --no-remove "${kn[@]}" < /dev/null >> "$out" 2>&1 || failed="apt-get -s"
  fi
  if [[ -z "$failed" ]] && grep -q '^E:' "$out"; then failed="apt-get -s"; fi
  if [[ -n "$failed" ]]; then
    RR_APT_SIM_FAILED=1
    echo "  warn: $failed FAILED: the packages the apply would also change cannot be listed;"
    echo "        answering yes refuses the phase (nothing written)."
    if grep -q '^E:' "$out"; then
      echo "        apt said:"
      grep '^E:' "$out" | sed -E 's#://[^/[:space:]@]*@#://***@#g; s/^/    /'
    fi
    return 0
  fi
  # "Inst <name> [<old>] (<new> ...)" is an upgrade; without [<old>], new.
  while read -r n k; do
    if [[ "$k" == u ]]; then up+=("$n")
    elif [[ -z "${todo[$n]:-}" && -z "${todo[${n%%:*}]:-}" ]]; then dep+=("$n")
    fi
  done < <(awk '$1 == "Inst" { print $2, ($3 ~ /^\[/ ? "u" : "n") }' "$out" | LC_ALL=C sort -u)
  if (( nolists == 1 )); then
    echo "  warn: apt's package lists are empty (apt-get update has not run on this host), so"
    echo "        nothing could be simulated. The apply runs apt-get update first and may then"
    echo "        upgrade or pull in packages that are not listed here."
  else
    echo "  simulated with apt-get -s on apt's current package lists. The apply runs apt-get"
    echo "  update first, which can upgrade or pull in more than is listed here."
  fi
  if [[ ${#up[@]} -gt 0 ]]; then
    echo "  also upgraded by the apply (${#up[@]}):"
    printf '    upgrade %s\n' "${up[@]}"
  fi
  if [[ ${#dep[@]} -gt 0 ]]; then
    echo "  also installed as dependencies (${#dep[@]}):"
    printf '    depends + %s\n' "${dep[@]}"
  fi
  if [[ ${#unk[@]} -gt 0 ]]; then
    if (( nolists == 1 )); then
      echo "  not simulated (${#unk[@]}; apt's package lists are empty):"
    else
      echo "  not simulated (${#unk[@]}; not in apt's current lists: their source may come with this phase, or the lists are stale):"
    fi
    printf '    %s\n' "${unk[@]}"
  fi
  PREVIEW_COUNT=$((PREVIEW_COUNT + ${#up[@]} + ${#dep[@]}))
  return 0
}

# rr_apt_precheck: refuse, before anything is written, when the preview's
# simulation failed (see rr_apt_simulate).
rr_apt_precheck() {
  if (( RR_APT_SIM_FAILED == 1 )); then
    echo "apt: the simulation (apt-get -s) failed above; refusing the phase" >&2
    return 1
  fi
  return 0
}

# rr_apt_update <out>: apt-get update, its output kept in <out> and shown
# indented (a user:password@ in a URL masked). 0 only when it exited 0 and
# printed no E: line.
rr_apt_update() {
  local rc=0
  echo "apt: apt-get update"
  apt-get update < /dev/null > "$1" 2>&1 || rc=$?
  sed -E 's#://[^/[:space:]@]*@#://***@#g; s/^/    /' "$1"
  (( rc == 0 )) && ! grep -q '^E:' "$1"
}

# rr_apt_undo_file <rel>: put back one file this phase wrote: the host's
# copy from the phase's backup, or nothing (the file removed) when the
# phase created it. Fails when the phase only changed its attributes, as
# then the content apt read was the host's own.
rr_apt_undo_file() {
  local p=$1 t="${ROOT%/}/$1" bak="$PRE_DIR/apt/$1"
  if [[ -f "$bak" || -L "$bak" ]]; then
    rm -f -- "$t" && cp -a -- "$bak" "$t"
  elif rr_log_created "$PRE_DIR/apt.log" | grep -qzxF -- "f$p"; then
    rm -f -- "$t"
  else
    return 1
  fi
}

# rr_apt_drop_failed <update-output>: cross mode. Every apt-get update error
# that names a URL ("E: ..." and "W: Failed to fetch ...") must name a
# repository of a third-party source this phase rewrote (its content
# changed). Each such file alone is put back as it was and listed; the
# packages from it then show as unavailable. An error no rewritten source
# explains returns 1, and the whole phase fails.
rr_apt_drop_failed() {
  local line url p u i hit any=0
  local -a files=() uris=()
  local -A drop=()
  while IFS= read -r -d '' p; do
    cmp -s -- "$STAGE/$p" "$RR_APT_RW/$p" && continue
    while IFS= read -r u; do
      [[ "$u" == *://* ]] || continue
      files+=("$p"); uris+=("${u%/}")
    done < <(rr_apt_uris "$RR_APT_RW/$p")
  done < "$RR_APT_RWLIST"
  while IFS= read -r line; do
    [[ "$line" == E:* || "$line" == "W: Failed to fetch"* ]] || continue
    while IFS= read -r url; do
      hit=0
      for i in "${!uris[@]}"; do
        u=${uris[i]}
        if [[ "$url" == "$u" || "$url" == "$u"/* ]]; then drop[${files[i]}]=1; hit=1; fi
      done
      if (( hit == 0 )); then return 1; fi
      any=1
    done < <(grep -oE "[a-z][a-z0-9+.-]*://[^][:space:]'\"]+" <<< "$line")
  done < "$1"
  (( any == 1 )) || return 1
  for p in "${!drop[@]}"; do
    if ! rr_apt_undo_file "$p"; then
      echo "apt: could not take back $(rr_log_name "$p")" >&2
      return 1
    fi
    echo "  rolled back: $(rr_log_name "${p#etc/apt/}") (apt-get update failed for its repository; its packages are left out)"
  done
}

# rr_apt_apply: after the engine restored the config files: the rewritten
# third-party sources (cross mode, into the same backup dir and log, so a
# rollback covers them), then apt-get update (in cross mode a rewritten
# repository that fails is taken back on its own and update runs again),
# apt's package list merged into dpkg's (without it --set-selections drops
# packages this fresh system has never seen), an install selection for each
# package the host does not have yet (RR_APT_TODO; a host package's
# selection, a hold included, is never touched), and dselect-upgrade.
# dpkg --clear-selections is never run. dselect-upgrade would remove a host
# package that conflicts with an archived one (another MTA, resolvconf vs
# systemd-resolved, a renamed package across releases), and -y would let it:
# --no-remove makes apt abort instead, so the phase fails and rolls back
# rather than remove anything. Nothing reads the operator's stdin. A
# conffile the phase restored before its package was installed
# (apt.conf.d/50unattended-upgrades) would make dpkg prompt: confold keeps
# the restored one, confdef takes the default where there is one.
rr_apt_apply() {
  local out="$WORK/apt-update.out" todo="$WORK/apt.todo"
  if [[ -s "$RR_APT_RWLIST" ]]; then rr_apply apt "$RR_APT_RWLIST" "$RR_APT_RW" "$ROOT" || return 1; fi
  if ! rr_apt_update "$out"; then
    if [[ "$MODE" != cross ]] || ! rr_apt_drop_failed "$out" || ! rr_apt_update "$out"; then
      echo "apt: apt-get update FAILED; nothing was installed" >&2
      return 1
    fi
  fi
  if [[ ${#RR_APT_TODO[@]} -eq 0 ]]; then
    echo "apt: no packages to install"
    return 0
  fi
  echo "apt: apt-cache dumpavail | dpkg --merge-avail"
  # From here on dpkg's own state changes, which a rollback cannot undo.
  RR_APT_DPKG=1
  if ! apt-cache dumpavail < /dev/null > "$WORK/apt.avail"; then
    echo "apt: apt-cache dumpavail FAILED; nothing was installed" >&2
    return 1
  fi
  if ! dpkg --merge-avail < "$WORK/apt.avail"; then
    echo "apt: dpkg --merge-avail FAILED; nothing was installed" >&2
    return 1
  fi
  rm -f -- "$WORK/apt.avail"
  printf '%s install\n' "${RR_APT_TODO[@]}" > "$todo" || return 1
  if ! dpkg --set-selections < "$todo"; then
    echo "apt: dpkg --set-selections FAILED; nothing was installed" >&2
    return 1
  fi
  echo "apt: apt-get -y dselect-upgrade --no-remove"
  if ! DEBIAN_FRONTEND=noninteractive apt-get -y dselect-upgrade --no-remove \
         -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold < /dev/null; then
    echo "apt: apt-get dselect-upgrade FAILED; packages it installed stay installed." >&2
    echo "     It never removes a package (--no-remove): if apt said packages would have" >&2
    echo "     to be removed, an archived package conflicts with one on this host;" >&2
    echo "     settle that by hand, then run the apt phase again." >&2
    return 1
  fi
}

# rr_apt_check: done when every filtered package is installed, or is listed
# by name as unavailable (no candidate on this release, or its repository
# was rolled back). Unavailable packages are reported, not a failure.
rr_apt_check() {
  local -a missing=() kept=()
  if ! rr_apt_host_sel > "$WORK/apt.host"; then
    echo "apt: check FAILED: dpkg --get-selections" >&2
    return 1
  fi
  mapfile -t missing < <(rr_apt_missing "$WORK/apt.host" absent)
  mapfile -t kept < <(rr_apt_missing "$WORK/apt.host" deselected)
  if [[ ${#missing[@]} -gt 0 ]]; then
    echo "  unavailable: (from the archive's list, not installed: apt has no candidate for them here)"
    printf '    %s\n' "${missing[@]}"
  fi
  if [[ ${#kept[@]} -gt 0 ]]; then
    echo "  left as this host has it: (in the archive's list, deselected on this host; not changed)"
    printf '    %s\n' "${kept[@]}"
  fi
  return 0
}

# rr_apt_rolledback: after a rollback, apt's lists are refreshed so they
# match the sources that are back.
rr_apt_rolledback() {
  rr_apt_update "$WORK/apt-update.out" && return 0
  echo "apt: apt-get update after the rollback FAILED" >&2
  return 1
}

# rr_apt_stays: after a rollback, what it left: once dpkg was reached, the
# packages installed and dpkg's selections and available list.
rr_apt_stays() {
  (( RR_APT_DPKG == 1 )) || return 1
  echo "apt: rolled back the apt sources and config only: packages this run installed stay installed,"
  echo "     and dpkg's selections and available list keep this run's changes. Remove packages by hand"
  echo "     if they must go (apt.log under $PRE_DIR/ lists what the phase wrote)."
}

# rr_phase_apt: refuses, before anything is shown or written, an archive
# without the package list.
rr_phase_apt() {
  if [[ ! -f "$STAGE/pkg-selections.txt" || -L "$STAGE/pkg-selections.txt" ]]; then
    echo "apt: no package list in archive (pkg-selections.txt); refusing the phase, nothing written" >&2
    exit 1
  fi
  rr_run_phase apt
}

# --- accounts ----------------------------------------------------------------
#
# The archive's passwd/group/shadow are never restored as files: missing human
# accounts are created through the account tools, and existing accounts only
# gain their archived supplementary groups. Both sides are read from files
# ($STAGE/etc and $ROOT/etc), never through getent. The tools themselves
# always act on this host's own databases: --root is a test seam (the tests
# put stubs that write under ROOT first on PATH), not a way to aim the real
# tools elsewhere.
#
# Rollback: the engine's rr_rollback only undoes files, so this phase keeps
# its own record, $PRE_DIR/accounts.undo ("group G", "user U", "member U G",
# names only), written after each step succeeds. rr_accounts_rolledback
# replays it newest first: gpasswd -d, userdel, groupdel.

# Human accounts: the UIDs Debian's adduser gives people (FIRST_UID to
# LAST_UID). System accounts and nobody (65534) are never touched.
RR_ACC_UID_MIN=1000
RR_ACC_UID_MAX=59999
# Names from the archive are untrusted input: only names matching this reach
# an account tool. No leading "-" (it would read as an option), no ":",
# blank, glob or control character.
RR_ACC_NAME_RE='^[a-z_][a-z0-9_-]{0,31}$'
RR_ACC_NUM_RE='^(0|[1-9][0-9]{0,9})$'
RR_ACC_PATH_RE='^/[A-Za-z0-9._+/-]*$'

# The plan rr_accounts_preview builds and apply and check carry out (the
# fields are validated, so blank-separated is safe):
RR_ACC_NEW=()       # "name uid gid home shell newgroup" (newgroup "-": none)
RR_ACC_ADD=()       # "user group": a supplementary membership to add
RR_ACC_REFUSED=0    # archived human accounts refused with a listed reason

# rr_accounts_host: the host's accounts and groups from ROOT's files:
# RR_HU[name]=uid, RR_HUN[uid]=name, RR_HPG[name]=primary gid,
# RR_HG[group]=gid, RR_HGN[gid]=group, RR_HGM[group]=",member,...,".
rr_accounts_host() {
  local b="${ROOT%/}" n p u g r
  declare -gA RR_HU=() RR_HUN=() RR_HPG=() RR_HG=() RR_HGN=() RR_HGM=()
  if [[ -f "$b/etc/passwd" ]]; then
    while IFS=: read -r n p u g r || [[ -n "$n" ]]; do
      [[ -n "$n" && -n "$u" ]] || continue
      RR_HU[$n]=$u RR_HPG[$n]=$g
      if [[ -z "${RR_HUN[$u]:-}" ]]; then RR_HUN[$u]=$n; fi
    done < "$b/etc/passwd"
  fi
  if [[ -f "$b/etc/group" ]]; then
    while IFS=: read -r n p g r || [[ -n "$n" ]]; do
      [[ -n "$n" && -n "$g" ]] || continue
      RR_HG[$n]=$g RR_HGM[$n]=",$r,"
      if [[ -z "${RR_HGN[$g]:-}" ]]; then RR_HGN[$g]=$n; fi
    done < "$b/etc/group"
  fi
  return 0
}

# rr_accounts_member <user> <group>: 0 when the host has <user> in <group>,
# listed as a member or through its primary group.
rr_accounts_member() {
  [[ "${RR_HGM[$2]:-}" == *",$1,"* ]] && return 0
  [[ -n "${RR_HPG[$1]:-}" && "${RR_HPG[$1]}" == "${RR_HG[$2]:-}" ]]
}

# rr_accounts_path_ok <path>: an absolute path of plain characters with no
# ".." component (home and shell go to useradd as given).
rr_accounts_path_ok() {
  [[ "$1" =~ $RR_ACC_PATH_RE && "/$1/" != */../* ]]
}

# rr_accounts_has_hash <name>: 0 when the archived shadow holds a non-empty
# hash for <name>. Only the answer leaves awk; the hash itself is never read
# into the shell.
rr_accounts_has_hash() {
  local s="$STAGE/etc/shadow"
  [[ -f "$s" && ! -L "$s" ]] || return 1
  awk -F: -v n="$1" '$1 == n { f = ($2 != ""); exit } END { exit !f }' "$s"
}

# rr_accounts_sethash <name>: the archived hash goes from awk straight into
# `chpasswd -e` on stdin, as "name:hash": never into argv, a shell variable,
# the output or a file. No usable hash: nothing to do (useradd left the
# account locked).
rr_accounts_sethash() {
  rr_accounts_has_hash "$1" || return 0
  awk -F: -v n="$1" '$1 == n { print $1 ":" $2; exit }' "$STAGE/etc/shadow" | chpasswd -e
}

# rr_accounts_group_line <group>: the host's line for <group>; 1 if none.
rr_accounts_group_line() {
  awk -F: -v n="$1" '$1 == n { print; f = 1; exit } END { exit !f }' "${ROOT%/}/etc/group" 2> /dev/null
}

# rr_accounts_preview: plan and list the changes. Counted (PREVIEW_COUNT):
#   group + <g> gid=<gid>        a missing primary group, created first
#   account + <name> uid=<uid> gid=<gid>(<group>)   a missing account
#   account <name> +group <g>    a supplementary group the host has
# Listed, not counted: warnings (an existing account with another UID),
# skipped groups (not on this host), notes (no hash: the account stays
# locked) and refusals. An invalid name is refused by its line number and
# never printed. Every refused human account (RR_ACC_REFUSED) makes the
# phase "incomplete".
rr_accounts_preview() {
  local pf="$STAGE/etc/passwd" gf="$STAGE/etc/group"
  local line ln c n p u g gecos home shell pg newg
  local -a names=() mem=()
  local -A seen=()
  RR_ACC_NEW=() RR_ACC_ADD=() RR_ACC_REFUSED=0
  rr_accounts_host
  # The archive's groups: RR_AGN[gid]=name, RR_AMEM[user]="group group ...".
  declare -gA RR_AGN=() RR_AMEM=()
  ln=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    ln=$((ln + 1))
    IFS=: read -r n p g c <<< "$line"
    [[ "$g" =~ $RR_ACC_NUM_RE ]] || continue
    if [[ ! "$n" =~ $RR_ACC_NAME_RE ]]; then
      if [[ -n "${c//,/}" ]]; then
        echo "  refused: archived group line $ln: invalid group name; its memberships are not restored"
      fi
      continue
    fi
    if [[ -z "${RR_AGN[$g]:-}" ]]; then RR_AGN[$g]=$n; fi
    IFS=, read -r -a mem <<< "$c"
    for u in "${mem[@]}"; do
      if [[ -n "$u" ]]; then RR_AMEM[$u]+="$n "; fi
    done
  done < "$gf"

  ln=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    ln=$((ln + 1))
    IFS=: read -r n p u g gecos home shell <<< "$line"
    [[ "$u" =~ $RR_ACC_NUM_RE ]] || continue
    (( u >= RR_ACC_UID_MIN && u <= RR_ACC_UID_MAX )) || continue
    if [[ ! "$n" =~ $RR_ACC_NAME_RE ]]; then
      echo "  refused: archived account line $ln: invalid account name; not restored"
      RR_ACC_REFUSED=$((RR_ACC_REFUSED + 1))
      continue
    fi
    c="${line//[^:]/}"
    if (( ${#c} != 6 )) || [[ ! "$g" =~ $RR_ACC_NUM_RE ]] \
       || ! rr_accounts_path_ok "$home" || ! rr_accounts_path_ok "$shell"; then
      echo "  refused: $n: archived account line $ln is malformed (fields, gid, home or shell); not restored"
      RR_ACC_REFUSED=$((RR_ACC_REFUSED + 1))
      continue
    fi
    if [[ -n "${seen[$n]:-}" ]]; then
      echo "  refused: $n: archived account line $ln repeats the name; that line is not restored"
      RR_ACC_REFUSED=$((RR_ACC_REFUSED + 1))
      continue
    fi
    seen[$n]=1

    # Existing: UID, password and shell stay as they are; groups only. A
    # name the host gives to a system account (www-data, root ...) is not the
    # archive's person: it gets nothing.
    if [[ -n "${RR_HU[$n]:-}" ]]; then
      if [[ ! "${RR_HU[$n]}" =~ $RR_ACC_NUM_RE ]] \
         || (( RR_HU[$n] < RR_ACC_UID_MIN || RR_HU[$n] > RR_ACC_UID_MAX )); then
        echo "  refused: $n: on this host it is a system account (uid ${RR_HU[$n]}); not restored, no groups added"
        RR_ACC_REFUSED=$((RR_ACC_REFUSED + 1))
        continue
      fi
      if [[ "${RR_HU[$n]}" != "$u" ]]; then
        echo "  warn: $n exists with uid ${RR_HU[$n]}, archive has $u"
      fi
      names+=("$n")
      continue
    fi

    if [[ -n "${RR_HUN[$u]:-}" ]]; then
      echo "  refused: $n: uid $u is taken by ${RR_HUN[$u]} on this host; not created"
      RR_ACC_REFUSED=$((RR_ACC_REFUSED + 1))
      continue
    fi
    # The primary group: the host's group at that GID only when the archive
    # names it the same (else it is some other, possibly privileged, group
    # here, such as sudo); created first with the archive's name and GID
    # when the host has neither.
    pg="${RR_AGN[$g]:-}" newg=-
    if [[ -n "${RR_HGN[$g]:-}" ]]; then
      if [[ -z "$pg" ]]; then
        echo "  refused: $n: primary gid $g is group ${RR_HGN[$g]} on this host and has no valid group in the archive; not created"
        RR_ACC_REFUSED=$((RR_ACC_REFUSED + 1))
        continue
      elif [[ "${RR_HGN[$g]}" != "$pg" ]]; then
        echo "  refused: $n: primary gid $g is group ${RR_HGN[$g]} on this host, archive has $pg; not created"
        RR_ACC_REFUSED=$((RR_ACC_REFUSED + 1))
        continue
      fi
    elif [[ -z "$pg" ]]; then
      echo "  refused: $n: primary gid $g has no valid group in the archive; not created"
      RR_ACC_REFUSED=$((RR_ACC_REFUSED + 1))
      continue
    elif [[ -n "${RR_HG[$pg]:-}" ]]; then
      echo "  refused: $n: primary group $pg exists here with gid ${RR_HG[$pg]}, archive has $g; not created"
      RR_ACC_REFUSED=$((RR_ACC_REFUSED + 1))
      continue
    else
      newg=$pg
      echo "  group + $pg gid=$g"
      PREVIEW_COUNT=$((PREVIEW_COUNT + 1))
      RR_HG[$pg]=$g RR_HGN[$g]=$pg RR_HGM[$pg]=",,"
    fi
    echo "  account + $n uid=$u gid=$g($pg)"
    PREVIEW_COUNT=$((PREVIEW_COUNT + 1))
    if ! rr_accounts_has_hash "$n"; then
      echo "  note: $n has no password hash in the archive; the account stays locked"
    fi
    RR_ACC_NEW+=("$n $u $g $home $shell $newg")
    RR_HU[$n]=$u RR_HUN[$u]=$n RR_HPG[$n]=$g
    names+=("$n")
  done < "$pf"

  # Memberships last, so a group this phase creates counts as present.
  # Group names in RR_AMEM were validated (no blank or glob character).
  for n in "${names[@]}"; do
    for g in ${RR_AMEM[$n]:-}; do
      if [[ -z "${RR_HG[$g]:-}" ]]; then
        echo "  skip: $n +group $g (no such group on this host)"
        continue
      fi
      rr_accounts_member "$n" "$g" && continue
      echo "  account $n +group $g"
      PREVIEW_COUNT=$((PREVIEW_COUNT + 1))
      RR_ACC_ADD+=("$n $g")
      RR_HGM[$g]+="$n,"
    done
  done
  if (( RR_ACC_REFUSED > 0 )); then RR_INCOMPLETE="$RR_ACC_REFUSED account(s) not restored"; fi
  return 0
}

# rr_accounts_apply: carry out the plan. Every step is recorded for the undo
# only once it has succeeded. No tool reads the operator's stdin.
rr_accounts_apply() {
  local undo="$PRE_DIR/accounts.undo" rec n u g home shell newg
  rr_pre_dir || return 1
  : >> "$undo" || return 1
  for rec in "${RR_ACC_NEW[@]}"; do
    read -r n u g home shell newg <<< "$rec"
    if [[ "$newg" != - ]]; then
      if ! groupadd -g "$g" "$newg" < /dev/null; then
        echo "accounts: groupadd $newg FAILED" >&2
        return 1
      fi
      echo "group $newg" >> "$undo"
      echo "  group created: $newg gid=$g"
    fi
    if ! useradd -u "$u" -g "$g" -d "$home" -s "$shell" -M "$n" < /dev/null; then
      echo "accounts: creating $n FAILED" >&2
      return 1
    fi
    echo "user $n" >> "$undo"
    echo "  account created: $n uid=$u"
    if ! rr_accounts_sethash "$n"; then
      echo "accounts: setting $n's password hash FAILED" >&2
      return 1
    fi
  done
  for rec in "${RR_ACC_ADD[@]}"; do
    read -r n g <<< "$rec"
    if ! usermod -aG "$g" "$n" < /dev/null; then
      echo "accounts: adding $n to $g FAILED" >&2
      return 1
    fi
    echo "member $n $g" >> "$undo"
    echo "  group added: $n +$g"
  done
}

# rr_accounts_check: every account this run created is on the host with the
# archived UID, and every planned membership is in place. Accounts refused in
# the preview (with their reason) are not counted against the check: one bad
# archive line must not roll back every good account. They make the phase end
# "incomplete" instead of "done" (RR_INCOMPLETE), on this run and every re-run.
rr_accounts_check() {
  local rec n u g home shell newg ok=0
  rr_accounts_host
  for rec in "${RR_ACC_NEW[@]}"; do
    read -r n u g home shell newg <<< "$rec"
    if [[ "${RR_HU[$n]:-}" != "$u" ]]; then
      echo "accounts: check: $n is not on this host with uid $u" >&2
      ok=1
    fi
  done
  for rec in "${RR_ACC_ADD[@]}"; do
    read -r n g <<< "$rec"
    if ! rr_accounts_member "$n" "$g"; then
      echo "accounts: check: $n is not in group $g" >&2
      ok=1
    fi
  done
  return $ok
}

# rr_accounts_undo_user <name> <created-group>: userdel <name>. With
# USERGROUPS_ENAB (Debian's default) userdel also deletes the account's
# same-named primary group when it has no members, even one that was on the
# host before this run; such a group is put back with its GID. <created-group>
# is non-empty when this run created that group (its own record removes it).
rr_accounts_undo_user() {
  local n=$1 made=$2 line="" x gid
  if [[ -z "$made" ]]; then line="$(rr_accounts_group_line "$n")" || line=""; fi
  if ! userdel "$n" < /dev/null; then
    echo "accounts: undo FAILED: userdel $n" >&2
    return 1
  fi
  if [[ -n "$line" ]] && ! rr_accounts_group_line "$n" > /dev/null; then
    IFS=: read -r x x gid x <<< "$line"
    echo "accounts: userdel also removed group $n, which was here before this run; putting it back (gid $gid)"
    if ! groupadd -g "$gid" "$n" < /dev/null; then
      echo "accounts: undo FAILED: groupadd -g $gid $n" >&2
      return 1
    fi
  fi
}

# rr_accounts_rolledback: undo exactly what this run's records say, newest
# first, so memberships go before accounts and accounts before their groups.
rr_accounts_rolledback() {
  local undo="$PRE_DIR/accounts.undo" kind a c i ok=0
  local -a recs=()
  local -A made=()
  [[ -s "$undo" ]] || return 0
  mapfile -t recs < "$undo"
  for (( i = 0; i < ${#recs[@]}; i++ )); do
    read -r kind a c <<< "${recs[i]}"
    if [[ "$kind" == group ]]; then made[$a]=1; fi
  done
  for (( i = ${#recs[@]} - 1; i >= 0; i-- )); do
    read -r kind a c <<< "${recs[i]}"
    case "$kind" in
      member)
        if ! gpasswd -d "$a" "$c" < /dev/null > /dev/null; then
          echo "accounts: undo FAILED: gpasswd -d $a $c" >&2
          ok=1
        fi ;;
      user) rr_accounts_undo_user "$a" "${made[$a]:-}" || ok=1 ;;
      group)
        # userdel may already have taken it (see rr_accounts_undo_user).
        if rr_accounts_group_line "$a" > /dev/null && ! groupdel "$a" < /dev/null; then
          echo "accounts: undo FAILED: groupdel $a" >&2
          ok=1
        fi ;;
    esac
  done
  if (( ok == 0 )); then
    echo "accounts: undone: the accounts, groups and memberships this run added are removed"
  else
    echo "accounts: undo INCOMPLETE; compare by hand against $undo" >&2
  fi
  return $ok
}

# rr_accounts_stays: accounts writes no file the engine could put back; its
# rollback is the step-by-step undo above (rr_accounts_rolledback).
rr_accounts_stays() {
  echo "accounts: rolled back step by step (the undo lines above), not from a copy of the"
  echo "          account files: what an undo step could not do is named above"
}

# rr_phase_accounts: refuses, before anything is shown or written, an archive
# without the account files.
rr_phase_accounts() {
  local f
  for f in passwd group; do
    if [[ ! -f "$STAGE/etc/$f" || -L "$STAGE/etc/$f" ]]; then
      echo "accounts: no account files in archive (etc/passwd, etc/group); refusing the phase, nothing written" >&2
      exit 1
    fi
  done
  rr_run_phase accounts
}

# --- etc ---------------------------------------------------------------------

# The spec's /etc allowlist, relative to etc/. A trailing "/" means the
# directory and everything in it. Nothing else under /etc is ever written by
# this phase: fstab, network/, hostname, hosts, machine-id, passwd and the
# rest of the never-restore list are simply not on it (and show up under
# "differs, not restored" instead).
RR_ETC_ALLOW=(
  ssh/sshd_config ssh/sshd_config.d/ 'ssh/ssh_host_*'
  sudoers.d/
  ufw/ default/ufw
  fail2ban/
  docker/daemon.json
  cron.d/ crontab
  aliases msmtprc postfix/ logwatch/ mailname
  apt/apt.conf.d/50unattended-upgrades apt/apt.conf.d/20auto-upgrades
  logrotate.d/
  'systemd/system/*.service' 'systemd/system/*.timer' 'systemd/system/*.d/'
  sysctl.d/ security/limits.d/ modprobe.d/ apparmor.d/local/
)
RR_ETC_REVIEW=()     # package-owned paths that differ: not copied, listed
RR_ETC_UFW_REFUSED=()  # ufw paths not restored: their rules would not admit ssh
RR_ETC_UFW_MSG=()    # the ufw gate's warning lines, for the preview
RR_ETC_UFW_AROUND=() # ufw before/after rules and init scripts not restored: they differ from the host's
RR_ETC_HOSTONLY=()   # files in RR_ETC_HOSTONLY_DIRS the host has and the archive lacks
# Allowlisted directories (relative to etc/) whose host-only files are listed;
# in the first two, a host-only file also leaves the phase incomplete.
RR_ETC_HOSTONLY_DIRS=(ssh/sshd_config.d sudoers.d ufw fail2ban cron.d)
RR_ETC_HOSTONLY_STRICT=(ssh/sshd_config.d sudoers.d)
RR_ETC_UNITS=()      # units this run's after step enabled (for rr_etc_rolledback;
                     # services recomputes its own list, as it may run later)
RR_ETC_RELOADED=0    # the after step ran daemon-reload
RR_ETC_DOCKER=0      # the after step restarted docker
RR_ETC_SSH_REFUSED=()  # etc/ssh paths this run wrote, then put back (rr_etc_apply)
RR_ETC_SSH_WHY=""    # why rr_etc_apply put them back

# rr_etc_candidates: NUL list of every staged path the allowlist covers.
# Directory entries must be real directories in the archive (a symlink there
# would replace the host's directory). Units are regular files only: a
# symlink named *.service is an alias or a mask left by enabling a packaged
# unit, not an operator's unit, and dpkg does not list it.
rr_etc_candidates() {
  (
    cd "$STAGE" || exit 1
    shopt -s nullglob
    for g in "${RR_ETC_ALLOW[@]}"; do
      if [[ "$g" == */ ]]; then
        for p in etc/${g%/}; do
          if [[ -d "$p" && ! -L "$p" ]]; then find "$p" -print0; fi
        done
      else
        for p in etc/$g; do
          case "$p" in
            etc/systemd/system/*) [[ -f "$p" && ! -L "$p" ]] || continue ;;
            *) [[ -f "$p" || -L "$p" ]] || continue ;;
          esac
          printf '%s\0' "$p"
        done
      fi
    done
  )
}

# rr_etc_same <rel>: 0 when copying <rel> would change nothing that matters:
# staging and target are both regular files with equal bytes, or both
# symlinks to the same place, with the same mode and owner. (An mtime-only
# difference does not count: rsync would touch the time, nothing else.)
rr_etc_same() {
  local s="$STAGE/$1" t="${ROOT%/}/$1"
  if [[ -L "$s" || -L "$t" ]]; then
    [[ -L "$s" && -L "$t" && "$(readlink -- "$s")" == "$(readlink -- "$t")" ]] || return 1
  else
    [[ -f "$s" && -f "$t" ]] && cmp -s -- "$s" "$t" || return 1
  fi
  [[ "$(stat -c '%a %u %g' -- "$s")" == "$(stat -c '%a %u %g' -- "$t")" ]]
}

# rr_etc_list: the allowlisted paths to restore.
#   - Units under systemd/system/ are dropped when a package owns them on
#     this host (in both modes; dpkg -S misses operator units).
#   - Cross mode: a unit file under systemd/system/ whose name the host also
#     ships under lib/ or usr/lib/systemd/system/ is a full copy of a
#     packaged unit (dpkg does not list it). It would override the new
#     release's unit with the old release's (for ssh.service, a lockout
#     risk), so it is dropped and listed for review.
#   - Cross mode: any other allowlisted non-directory is dropped when it
#     differs (content, mode or owner; see rr_etc_same) and a package owns it
#     here: dpkg lists it, or ucf has it registered (rr_is_pkg_config; ucf
#     holds sshd_config, which dpkg does not list). Ownership is asked only
#     for paths that differ: copying an
#     identical file changes nothing, and asking dpkg about every file of
#     fail2ban/ would take minutes. Directories are never
#     asked about (dpkg owns /etc/fail2ban itself; that must not drop it).
#   - Dropped paths that differ go to RR_ETC_REVIEW, listed by the preview.
#   - If dpkg cannot answer (rr_is_pkg_owned status 2), the list fails and
#     the engine refuses the phase before anything is written.
#   - Each missing ancestor of a kept path (below etc/) is listed too: rsync
#     creates a missing parent without itemizing it, so rollback could not
#     remove it. Listed, it is logged as created, and gets the archive's
#     mode. Parents that exist are never listed (their modes stay as they
#     are), and neither is etc itself.
rr_etc_list() {
  local p a n own b="${ROOT%/}"
  local -a keep=()
  local -A seen=()
  RR_ETC_REVIEW=()
  while IFS= read -r -d '' p; do
    if [[ -d "$STAGE/$p" && ! -L "$STAGE/$p" ]]; then
      keep+=("$p")
      continue
    fi
    own=1
    if [[ "$p" == etc/systemd/system/* ]]; then
      n="${p#etc/systemd/system/}"
      if [[ "$MODE" == cross && "$n" != */* ]] \
         && [[ -e "$b/lib/systemd/system/$n" || -L "$b/lib/systemd/system/$n" \
               || -e "$b/usr/lib/systemd/system/$n" || -L "$b/usr/lib/systemd/system/$n" ]]; then
        own=0
      else
        rr_is_pkg_owned "/$p"; own=$?
      fi
    elif [[ "$MODE" == cross ]] && ! rr_etc_same "$p"; then
      rr_is_pkg_config "/$p"; own=$?
    fi
    if (( own == 2 )); then
      echo "etc: dpkg or ucf could not say whether /$(rr_log_name "$p") is package-owned; refusing the phase (nothing written)" >&2
      return 1
    fi
    if (( own == 0 )); then
      if ! rr_etc_same "$p"; then RR_ETC_REVIEW+=("$p"); fi
      continue
    fi
    keep+=("$p")
  done < <(rr_etc_candidates | LC_ALL=C sort -zu)

  # Firewall config is loaded by a reboot or a ufw reload, long before the
  # services phase gates ufw's restart: so when this phase would change it,
  # the same gate is run here first, against the rules as they would be
  # after the apply (rr_etc_ufw_ok). If it fails, every ufw path is left out
  # (listed by rr_etc_preview), and the phase is incomplete; nothing of ufw
  # is written. Unchanged ufw files are not gated: copying them changes
  # nothing, and a host whose own rules the gate cannot vouch for (a source-
  # restricted ssh rule) would otherwise never finish this phase.
  #
  # The rules ufw loads around user.rules come first, though: before.rules
  # runs ahead of the user chains and decides first, and a drop or a jump
  # there can shut ssh out without naming its port (a drop for all but one
  # source, a port-less drop, a jump to another chain). The gate cannot tell
  # those from the stock rules (ufw-not-local itself ends in a plain DROP),
  # so the archive's before.rules, after.rules, before6.rules and
  # after6.rules are kept only when byte-identical to this host's (rr_same;
  # copying them then changes at most mode and owner). The same holds for
  # before.init and after.init: ufw-init runs them, when executable, at every
  # ufw start and boot (ufw_start in ufw-init-functions), and as shell
  # scripts they can add any rule. One that differs, or that this host
  # lacks, is left out (RR_ETC_UFW_AROUND, listed by rr_etc_preview) and the
  # phase is incomplete; the gate then reads this host's own copies with the
  # archive's user rules.
  RR_ETC_UFW_REFUSED=() RR_ETC_UFW_MSG=() RR_ETC_UFW_AROUND=()
  local ufwchg=0
  local -a rest=()
  for p in "${keep[@]}"; do
    case "$p" in
      etc/ufw/before.rules|etc/ufw/after.rules|etc/ufw/before6.rules|etc/ufw/after6.rules \
      | etc/ufw/before.init|etc/ufw/after.init)
        if ! rr_same "$STAGE/$p" "$b/$p"; then RR_ETC_UFW_AROUND+=("$p"); continue; fi ;;
    esac
    rest+=("$p")
  done
  keep=("${rest[@]}")
  rest=()
  if [[ ${#RR_ETC_UFW_AROUND[@]} -gt 0 ]]; then
    RR_INCOMPLETE="${RR_INCOMPLETE:+$RR_INCOMPLETE, }ufw before/after files not restored (they differ from this host's)"
  fi
  for p in "${keep[@]}"; do
    if [[ "$p" == etc/ufw || "$p" == etc/ufw/* || "$p" == etc/default/ufw ]] \
       && [[ ! -d "$STAGE/$p" || -L "$STAGE/$p" ]] && ! rr_etc_same "$p"; then
      ufwchg=1
    fi
  done
  if (( ufwchg == 1 )) && ! rr_etc_ufw_ok "${keep[@]}"; then
    for p in "${keep[@]}"; do
      if [[ "$p" == etc/ufw || "$p" == etc/ufw/* || "$p" == etc/default/ufw ]]; then
        RR_ETC_UFW_REFUSED+=("$p")
      else
        rest+=("$p")
      fi
    done
    keep=("${rest[@]}")
    RR_INCOMPLETE="${RR_INCOMPLETE:+$RR_INCOMPLETE, }ufw config not restored (its rules would not admit ssh)"
  fi
  rr_etc_hostonly

  for p in "${keep[@]}"; do
    seen[$p]=1
    a="${p%/*}"
    while [[ "$a" == etc/* ]]; do
      if [[ -z "${seen[$a]:-}" && ! -e "$b/$a" && ! -L "$b/$a" && -d "$STAGE/$a" && ! -L "$STAGE/$a" ]]; then
        seen[$a]=1
      fi
      a="${a%/*}"
    done
  done
  [[ ${#seen[@]} -gt 0 ]] || return 0
  printf '%s\0' "${!seen[@]}" | LC_ALL=C sort -z
}

# rr_etc_hostonly: fill RR_ETC_HOSTONLY with the files (anything but a
# directory) under each RR_ETC_HOSTONLY_DIRS directory of the host that the
# archive does not hold. rsync never deletes, so these stay in force next to
# what is restored, and nothing else would show them: sshd keeps the first
# value it reads and sshd_config Includes sshd_config.d/*.conf first, so a
# cloud image's drop-in there (PasswordAuthentication yes) overrides the
# restored sshd_config; a sudoers.d file can grant the image's default user
# NOPASSWD. So they are listed (paths only, by rr_etc_preview and
# rr_etc_after) and never deleted, which stays a decision by hand; while any
# is in RR_ETC_HOSTONLY_STRICT, the phase is incomplete, naming them. Listed
# whether or not the archive holds the directory at all. A directory that is
# a symlink on the host is not looked into.
rr_etc_hostonly() {
  local d p b="${ROOT%/}"
  local -a strict=()
  RR_ETC_HOSTONLY=()
  for d in "${RR_ETC_HOSTONLY_DIRS[@]}"; do
    [[ -d "$b/etc/$d" && ! -L "$b/etc/$d" ]] || continue
    while IFS= read -r -d '' p; do
      p="etc/$d/$p"
      if [[ -e "$STAGE/$p" || -L "$STAGE/$p" ]]; then continue; fi
      RR_ETC_HOSTONLY+=("$p")
      if [[ " ${RR_ETC_HOSTONLY_STRICT[*]} " == *" $d "* ]]; then strict+=("$(rr_log_name "$p")"); fi
    done < <(find "$b/etc/$d" -mindepth 1 ! -type d -printf '%P\0' | LC_ALL=C sort -z)
  done
  if [[ ${#strict[@]} -gt 0 ]]; then
    RR_INCOMPLETE="${RR_INCOMPLETE:+$RR_INCOMPLETE, }on this host only and still in force: ${strict[*]}"
  fi
  return 0
}

# rr_etc_hostonly_show: RR_ETC_HOSTONLY under its heading, paths only.
rr_etc_hostonly_show() {
  local p
  [[ ${#RR_ETC_HOSTONLY[@]} -gt 0 ]] || return 0
  echo "  on this host only, not in the archive (review by hand):"
  for p in "${RR_ETC_HOSTONLY[@]}"; do echo "    $(rr_log_name "$p")"; done
}

# rr_etc_staged_ports <rel>...: the ports the staged sshd configuration among
# these paths names (Port, and the port of a ListenAddress), one per line. It
# is not live until sshd restarts, so `sshd -T` cannot see it; read here
# (never printed) so the ufw gate also covers where sshd listens after the
# next restart or reboot.
rr_etc_staged_ports() {
  local p
  local -a files=()
  for p in "$@"; do
    case "$p" in
      etc/ssh/sshd_config|etc/ssh/sshd_config.d/*.conf)
        if [[ -f "$STAGE/$p" && ! -L "$STAGE/$p" ]]; then files+=("$STAGE/$p"); fi ;;
    esac
  done
  [[ ${#files[@]} -gt 0 ]] || return 0
  awk '
    { sub(/#.*/, ""); n = split($0, w, /[ \t=]+/); i = (w[1] == "") ? 2 : 1 }
    tolower(w[i]) == "port" && w[i + 1] ~ /^[0-9]+$/ { print w[i + 1] }
    tolower(w[i]) == "listenaddress" && (w[i + 1] ~ /^\[.*\]:[0-9]+$/ || w[i + 1] ~ /^[^:]*:[0-9]+$/) {
      k = split(w[i + 1], a, ":"); print a[k] }' "${files[@]}"
}

# rr_etc_ufw_ok <rel>...: 0 when rr_ufw_gate passes on the ufw rules as they
# would be once these paths are restored: a view under $WORK holding, for
# each file the gate reads, the staged copy when it is among the paths, else
# the host's own (if any). The ssh ports are those rr_ssh_ports finds plus
# the staged configuration's (rr_etc_staged_ports). The gate's warning lines
# go to RR_ETC_UFW_MSG.
rr_etc_ufw_ok() {
  local view="$WORK/ufw-view" p n src out extra rc=0
  local -A k=()
  for p in "$@"; do k[$p]=1; done
  rm -rf -- "$view"
  mkdir -p -- "$view/etc/ufw" "$view/etc/default" || return 1
  for n in etc/ufw/user.rules etc/ufw/user6.rules etc/ufw/before.rules etc/ufw/after.rules \
           etc/ufw/before6.rules etc/ufw/after6.rules etc/default/ufw; do
    if [[ -n "${k[$n]:-}" ]]; then src="$STAGE/$n"; else src="${ROOT%/}/$n"; fi
    if [[ -e "$src" || -L "$src" ]]; then cp -a -- "$src" "$view/$n" || return 1; fi
  done
  extra="$(rr_etc_staged_ports "$@")"
  out="$(RR_UFW_BASE="$view" RR_SSH_EXTRA_PORTS="$extra" rr_ufw_gate)" || rc=1
  mapfile -t RR_ETC_UFW_MSG < <(printf '%s\n' "$out" | grep -E '^  warn:' || true)
  rm -rf -- "$view"
  return $rc
}

# rr_etc_preview: after the itemized changes, path lists that are not
# changes (not counted): ufw paths refused (by the gate, or before/after
# rules that differ from the host's), package-owned files left for review by
# hand, files only this host has in the directories rr_etc_hostonly looks
# at, and every other staged /etc path that differs from the host and is not
# restored. Paths only; rsync escapes odd names, and so does rr_log_name.
rr_etc_preview() {
  local p excl all rest
  if [[ ${#RR_ETC_UFW_REFUSED[@]} -gt 0 ]]; then
    for p in "${RR_ETC_UFW_MSG[@]}"; do echo "$p"; done
    echo "  ufw: the archive's firewall config would not admit every ssh port (above). On disk,"
    echo "       a reboot or a ufw reload would load it before the services phase checks it, so"
    echo "       none of it is restored and this host's own stays. Restore it by hand once it"
    echo "       admits every ssh port:"
    for p in "${RR_ETC_UFW_REFUSED[@]}"; do
      echo "  refused: $(rr_log_name "$p") (its ufw rules would not admit ssh)"
    done
  fi
  if [[ ${#RR_ETC_UFW_AROUND[@]} -gt 0 ]]; then
    echo "  ufw: the archive's before/after rules or init scripts differ from this host's. ufw loads"
    echo "       them around its user rules (and runs before.init/after.init, when executable, at"
    echo "       every start), and they can shut ssh out without naming its port, so they are"
    echo "       restored only when identical; this host's own stay. Compare by hand:"
    for p in "${RR_ETC_UFW_AROUND[@]}"; do
      echo "  refused: $(rr_log_name "$p") (differs from this host's copy; review by hand)"
    done
  fi
  if [[ ${#RR_ETC_REVIEW[@]} -gt 0 ]]; then
    echo "  review by hand: package-owned on this host and different in the archive; not copied"
    for p in "${RR_ETC_REVIEW[@]}"; do echo "    $(rr_log_name "$p")"; done
  fi
  rr_etc_hostonly_show
  [[ -d "$STAGE/etc" && ! -L "$STAGE/etc" ]] || return 0
  excl="$(mktemp "$WORK/etc.excl.XXXXXX")" || return 1
  all="$(mktemp "$WORK/etc.all.XXXXXX")" || return 1
  rest="$(mktemp "$WORK/etc.rest.XXXXXX")" || return 1
  { cat -- "$RR_LIST"; if [[ ${#RR_ETC_REVIEW[@]} -gt 0 ]]; then printf '%s\0' "${RR_ETC_REVIEW[@]}"; fi
    if [[ ${#RR_ETC_UFW_REFUSED[@]} -gt 0 ]]; then printf '%s\0' "${RR_ETC_UFW_REFUSED[@]}"; fi
    if [[ ${#RR_ETC_UFW_AROUND[@]} -gt 0 ]]; then printf '%s\0' "${RR_ETC_UFW_AROUND[@]}"; fi; } \
    | LC_ALL=C sort -zu > "$excl" || return 1
  (cd "$STAGE" && find etc -print0) | LC_ALL=C sort -zu > "$all" || return 1
  LC_ALL=C comm -z -23 -- "$all" "$excl" > "$rest" || return 1
  [[ -s "$rest" ]] || return 0
  rr_rsync -n --files-from="$rest" --out-format='%n' -- "$STAGE/" "${ROOT%/}/" > "$all" || return 1
  [[ -s "$all" ]] || return 0
  echo "  differs, not restored: (outside the etc allowlist; advise by hand)"
  sed 's/^/    /' "$all"
}

# rr_etc_precheck: the staged files must pass the same checks the host
# applies, before anything is written: visudo -cf on each staged sudoers.d
# file and sshd -t -f on the staged sshd_config, when they are being
# restored. The tools' own output can quote file lines, so it is not shown.
rr_etc_precheck() {
  local p ok=0
  while IFS= read -r -d '' p; do
    case "$p" in
      etc/sudoers.d/*)
        [[ -f "$STAGE/$p" && ! -L "$STAGE/$p" ]] || continue
        if ! visudo -cf "$STAGE/$p" > /dev/null 2>&1; then
          echo "etc: staged $(rr_log_name "$p") fails visudo -cf" >&2
          ok=1
        fi ;;
      etc/ssh/sshd_config)
        if ! sshd -t -f "$STAGE/$p" > /dev/null 2>&1; then
          echo "etc: staged $p fails sshd -t -f" >&2
          ok=1
        fi ;;
    esac
  done < "$RR_LIST"
  return $ok
}

# rr_etc_apply: the services phase's ssh gate, on the sshd configuration as
# this run wrote it. sshd reads /etc/ssh again at its next start, and that
# can come before the services phase gates it: a reboot (apt may have pulled
# in a kernel), or a package upgrade restarting ssh. So when this run's log
# shows anything written under etc/ssh, rr_ssh_gate runs here on the files
# now on disk (sshd -T reads them, a drop-in only this host has included):
# every ListenAddress is one of this host's, and the operator could still log
# in from the client address (rr_ssh_access; without --client-addr that
# cannot be checked, which counts as a refusal); then, as services also
# requires, rr_ssh_fw_ok: an active ufw must admit every port sshd would use
# (those it listens on now and those the written config names), by the ufw
# rules on disk, which are what this phase wrote or, where it refused the
# archive's, this host's own. If either refuses, this run's
# etc/ssh paths are put back as they were before the phase (rr_rollback etc
# etc/ssh: this run's records only), listed as refused, and the phase ends
# incomplete; the rest of etc stays. A failing `sshd -t` is left to
# rr_etc_check, which rolls the whole phase back, as before. Status 1 only
# when the put-back itself fails: the engine then rolls everything back.
rr_etc_apply() {
  local why p pw
  RR_ETC_SSH_REFUSED=() RR_ETC_SSH_WHY=""
  grep -q -E '^\S+ etc/ssh(/|$)' "$PRE_DIR/etc.log" 2> /dev/null || return 0
  sshd -t > /dev/null 2>&1 || return 0
  if ! why="$(rr_ssh_gate)"; then
    :
  elif rr_ssh_fw_ok; then
    return 0
  elif [[ "$RR_UFW_FAIL" == ports ]]; then
    why="ufw is active and the ports sshd would use could not be determined (ss -Hltnp, sshd -T)"
  else
    pw=port
    if [[ "$RR_UFW_BAD" == *" "* ]]; then pw=ports; fi
    why="ufw is active and its rules on disk do not admit $pw $RR_UFW_BAD, which sshd would listen on"
  fi
  mapfile -t RR_ETC_SSH_REFUSED < <(sed -n -E 's#^\S+ (etc/ssh(/.*)?)$#\1#p' "$PRE_DIR/etc.log" | LC_ALL=C sort -u)
  echo "etc: the restored ssh configuration fails the ssh gate the services phase applies: $why."
  echo "     A reboot or an ssh restart would start sshd on it, so this run's /etc/ssh files are"
  echo "     put back as they were before this phase; the rest of /etc stays restored."
  if ! rr_rollback etc etc/ssh; then
    echo "etc: could NOT put /etc/ssh back as it was; rolling the whole phase back" >&2
    return 1
  fi
  for p in "${RR_ETC_SSH_REFUSED[@]}"; do
    echo "  refused: $p (put back; review by hand)"
  done
  RR_ETC_SSH_WHY=$why
  RR_INCOMPLETE="${RR_INCOMPLETE:+$RR_INCOMPLETE, }ssh config not restored: $why"
  return 0
}

# rr_etc_check: the live configuration as the host now has it.
rr_etc_check() {
  local ok=0
  if ! sshd -t > /dev/null 2>&1; then echo "etc: check FAILED: sshd -t" >&2; ok=1; fi
  if ! visudo -c > /dev/null 2>&1; then echo "etc: check FAILED: visudo -c" >&2; ok=1; fi
  return $ok
}

# rr_etc_links: NUL records "<type><path>" for every entry under the target's
# etc/systemd/system, to see what systemctl enable created.
rr_etc_links() {
  local d="${ROOT%/}/etc/systemd/system"
  [[ -d "$d" ]] || return 0
  find "$d" -mindepth 1 -printf '%y%P\0' | LC_ALL=C sort -z
}

# RR_UNIT_RE: a plain unit name as the etc and services phases accept it.
RR_UNIT_RE='^[A-Za-z0-9_:.\\@][A-Za-z0-9_:.\\@-]*\.(service|timer)$'

# rr_units_wanted <unit-file>...: the units among these restored unit files
# that the archive had a *.wants/ link for, one name per line. A wants link
# names the unit to enable: the unit itself, or an instance (name@inst.service)
# of a restored template (name@.service).
rr_units_wanted() {
  local w n u
  local -a out=()
  for w in "$STAGE"/etc/systemd/system/*.wants/*; do
    [[ -e "$w" || -L "$w" ]] || continue
    n="${w##*/}"
    [[ "$n" =~ $RR_UNIT_RE ]] || continue
    for u in "$@"; do
      if [[ "$n" == "$u" || ( "$u" == *@.* && "$n" == "${u%%@*}@"?*".${u##*.}" ) ]]; then
        if [[ " ${out[*]} " != *" $n "* ]]; then out+=("$n"); fi
        break
      fi
    done
  done
  if [[ ${#out[@]} -gt 0 ]]; then printf '%s\n' "${out[@]}"; fi
  return 0
}

# rr_etc_log_new <before-file>: log every entry systemctl enable created since
# the snapshot as created, so rr_rollback removes it.
rr_etc_log_new() {
  local rec t p
  while IFS= read -r -d '' rec; do
    t="${rec:0:1}" p="etc/systemd/system/${rec:1}"
    case "$t" in
      d) printf 'cd+++++++++ %s/\n' "$(rr_log_name "$p")" ;;
      l) printf 'cL+++++++++ %s\n' "$(rr_log_name "$p")" ;;
      *) printf '>f+++++++++ %s\n' "$(rr_log_name "$p")" ;;
    esac
  done < <(LC_ALL=C comm -z -13 -- "$1" <(rr_etc_links)) >> "$PRE_DIR/etc.log"
}

# rr_etc_after: reload systemd if units were restored, enable the restored
# units the archive had a *.wants/ link for, restart docker if daemon.json
# changed and docker is running, then tell the operator about SSH (the login
# check itself comes when services restarts sshd: rr_services_hold): when
# /etc/ssh stays restored, not to reboot or restart ssh before services;
# when rr_etc_apply put it back, that it is left for review.
# "Changed" and "written" are read from the apply log, not the preview. A
# failure makes the engine roll
# the phase back (the links enable created are logged, so they go too).
rr_etc_after() {
  local log="$PRE_DIR/etc.log" p n snap rc=0
  local -a units=() enable=()
  RR_ETC_UNITS=() RR_ETC_RELOADED=0 RR_ETC_DOCKER=0
  while IFS= read -r -d '' p; do
    if [[ "$p" =~ ^etc/systemd/system/[^/]+\.(service|timer)$ ]]; then units+=("${p##*/}"); fi
  done < "$RR_LIST"

  if grep -q -E '^\S+ etc/systemd/system/' "$log" 2> /dev/null; then
    RR_ETC_RELOADED=1
    if ! systemctl daemon-reload; then
      echo "etc: systemctl daemon-reload FAILED" >&2
      return 1
    fi
  fi

  if [[ ${#units[@]} -gt 0 ]]; then mapfile -t enable < <(rr_units_wanted "${units[@]}"); fi
  if [[ ${#enable[@]} -gt 0 ]]; then
    snap="$(mktemp "$WORK/etc.links.XXXXXX")" || return 1
    rr_etc_links > "$snap"
    for n in "${enable[@]}"; do
      if systemctl enable "$n"; then
        RR_ETC_UNITS+=("$n")
      else
        echo "etc: systemctl enable $n FAILED" >&2
        rc=1
        break
      fi
    done
    rr_etc_log_new "$snap"
    [[ $rc -eq 0 ]] || return 1
    echo "etc: enabled ${RR_ETC_UNITS[*]}"
  fi

  # So that the projects phase creates volumes under the right data root.
  # Only a running docker is restarted. On a host where docker is not
  # installed or not running yet (apt skipped, or its repository has no
  # build for the new release), a restart would fail and roll back the
  # whole phase, sshd and firewall config included, for a file docker reads
  # anyway when it starts.
  if grep -q -x -E '>f\S* etc/docker/daemon\.json' "$log" 2> /dev/null; then
    if systemctl is-active --quiet docker; then
      RR_ETC_DOCKER=1
      if ! systemctl restart docker; then
        echo "etc: systemctl restart docker FAILED with the restored daemon.json" >&2
        return 1
      fi
      echo "etc: docker restarted (daemon.json changed)"
    else
      echo "etc: daemon.json changed; docker is not running, so not restarted. It"
      echo "     reads the restored daemon.json when it starts (the services phase)."
    fi
  fi

  # After a put-back (rr_etc_apply) /etc/ssh is as it was: nothing to say
  # about a restart or the host keys, only that it is left for review.
  if [[ ${#RR_ETC_SSH_REFUSED[@]} -gt 0 ]]; then
    echo "etc: /etc/ssh is as it was before this phase (the restored configuration failed the"
    echo "     ssh gate, above). Review those files by hand: once what the gate names is settled"
    echo "     (this host's addresses, your access), run etc again."
    # The keys file the restored configuration names may be one the home or
    # root phase restores (they run after etc).
    if [[ "$RR_ETC_SSH_WHY" == *"AuthorizedKeysFile"* ]]; then
      echo "etc: your keys file may be one the home or root phase restores (they run after etc):"
      echo "     run the home and root phases first, then run etc again. Until etc restores"
      echo "     /etc/ssh, the services phase keeps sshd on this host's own configuration."
    fi
  elif grep -q -E '^\S+ etc/ssh/' "$log" 2> /dev/null; then
    echo "etc: files under /etc/ssh changed (sshd -t passed). sshd is not restarted here:"
    echo "     the services phase restarts sshd, then waits until you have logged in anew."
    echo "etc: do NOT reboot or restart ssh until the services phase has run: sshd would start"
    echo "     on the restored configuration with no one waiting to prove a new login, and"
    echo "     nothing to put it back if that login fails."
    if grep -q -E '^>f\S* etc/ssh/ssh_host_' "$log" 2> /dev/null; then
      echo "etc: the old SSH host keys are back, so the known_hosts entry your"
      echo "     workstation accepted for the fresh box no longer matches. Run this on"
      echo "     your workstation (this runner never runs it):"
    else
      echo "etc: this run did not change the SSH host keys. Only if your workstation"
      echo "     reports a host key mismatch, run this on it (this runner never runs it):"
    fi
    rr_known_hosts_cmd
  fi
  # Again after the apply: these stay in force, unlike what was refused.
  rr_etc_hostonly_show
  return 0
}

# rr_known_hosts_cmd: the command that drops a host's known_hosts entry on the
# operator's workstation, as a line to print. Never run here.
rr_known_hosts_cmd() { echo "    ssh-keygen -R <host>"; }

# rr_etc_rolledback: after a rollback, put running services back on the
# restored files: reload systemd if the after step had, and restart docker
# if it had restarted it on the archive's daemon.json.
rr_etc_rolledback() {
  local ok=0
  if [[ $RR_ETC_RELOADED -eq 1 || ${#RR_ETC_UNITS[@]} -gt 0 ]]; then
    systemctl daemon-reload || { echo "etc: systemctl daemon-reload FAILED after the rollback" >&2; ok=1; }
  fi
  if [[ $RR_ETC_DOCKER -eq 1 ]]; then
    systemctl restart docker || { echo "etc: docker did not restart on the old daemon.json" >&2; ok=1; }
  fi
  return $ok
}

rr_phase_etc() { rr_run_phase etc; }

# --- projects ----------------------------------------------------------------
#
# Each compose project's newest archive, nested in the host archive by
# host-backup, holds what the wrapper's compose-backup took: each named
# volume's mountpoint (.../volumes/<name>/_data) and the project's files
# (compose and env files, bind-mounted config under the project directory),
# all as absolute paths with the leading / stripped. Project files are
# confined to the project directory and owned by name; volume data keeps its
# numbers (see rr_projects_sort). A volume is restored
# into the mountpoint docker reports for a volume of that name, made with
# docker volume create (never by hand); every other path goes back where it
# was. The engine's own list copies from the staging root, which these are
# not under, so the preview and apply hooks call rr_preview and rr_apply once
# per destination (the project files, then each volume): backups, the log and
# the rollback are the engine's own. Rollback also removes the volumes this
# run created ($PRE_DIR/projects.volumes, see rr_projects_rolledback).

# Names from the archive are untrusted: only a project name matching this
# becomes a file name here, and only a volume name matching docker's own rule
# for volume names reaches docker.
RR_PROJ_NAME_RE='^[A-Za-z0-9][A-Za-z0-9_.-]*$'
RR_VOL_NAME_RE='^[a-zA-Z0-9][a-zA-Z0-9_.-]+$'
# The wrapper's own directories beside the projects: never a project.
RR_PROJ_RESERVED=(host restore pre-restore)
RR_COMPOSE_FILES=(docker-compose.yml docker-compose.yaml compose.yml compose.yaml)

RR_PROJ_DIR=""      # where the nested archives are, relative to $STAGE ("": none)
RR_PROJ=()          # valid project names with an archive, in order
RR_PROJ_NOTES=()    # refusal and note lines for the preview
RR_PROJ_REFUSED=0   # projects not restored
RR_PROJ_PATHS=0     # paths refused inside restored projects
RR_PROJ_PLACES=0    # >1: archives in that many places, so none restored
RR_VOL=()           # volumes to restore (valid names, each once), in order
RR_VOL_OK=()        # those the preview did not refuse
RR_VOL_DONE=()      # those the apply restored
RR_VOL_REFUSED=0    # volumes not restored
RR_DOCKER=""        # "" (no volumes), active, or inactive (started on yes)
RR_PROJ_STARTED=0   # the apply started docker (a rollback leaves it running)

# rr_projects_find: where the nested project archives are, and which. The
# place is found, not assumed: the old host's wrapper may have had another
# BACKUP_ROOT than this run's. Every archive-shaped file, <dir>/<proj>/
# YYYYMMDD-HHMMSS.tar.gz with a valid <proj>, outside the trees the other
# phases restore (etc, home, root, usr/local/sbin, var/spool/cron) is one;
# when all of them share one <dir>, that is RR_PROJ_DIR. Several different
# ones are listed and refused, as which was the old backup root is not clear
# (RR_PROJ_PLACES); none means the archive holds no project. Then RR_PROJ and
# RR_PROJ_ARC[<proj>] (the newest archive, by its timestamp name) for each
# <proj> there; an invalid name, or a directory with no archive, is noted and
# counted as refused.
rr_projects_find() {
  local base a pd proj d r newest
  local -A dirs=()
  declare -gA RR_PROJ_ARC=()
  RR_PROJ=() RR_PROJ_NOTES=() RR_PROJ_REFUSED=0 RR_PROJ_PLACES=0 RR_PROJ_DIR=""
  [[ -d "$STAGE" ]] || return 0
  while IFS= read -r -d '' a; do
    pd="${a%/*}"
    [[ "$pd" == */* ]] || continue
    proj="${pd##*/}" d="${pd%/*}"
    [[ "$proj" =~ $RR_PROJ_NAME_RE ]] || continue
    for r in "${RR_PROJ_RESERVED[@]}"; do
      if [[ "$proj" == "$r" ]]; then continue 2; fi
    done
    dirs[$d]=1
  done < <(cd "$STAGE" && find . \( -path ./etc -o -path ./home -o -path ./root -o -path ./usr/local/sbin \
             -o -path ./var/spool/cron -o -path ./.work -o -path ./.projects \) -prune \
             -o -type f -regextype posix-extended -regex '.*/[0-9]{8}-[0-9]{6}\.tar\.gz' -printf '%P\0')
  (( ${#dirs[@]} > 0 )) || return 0
  if (( ${#dirs[@]} > 1 )); then
    RR_PROJ_PLACES=${#dirs[@]}
    RR_PROJ_NOTES+=("  refused: project archives in ${#dirs[@]} places; which was the old host's backup root is not clear, so no project is restored:")
    while IFS= read -r -d '' d; do RR_PROJ_NOTES+=("    /$(rr_log_name "$d")/"); done \
      < <(printf '%s\0' "${!dirs[@]}" | LC_ALL=C sort -z)
    return 0
  fi
  for d in "${!dirs[@]}"; do RR_PROJ_DIR=$d; done
  base="$STAGE/$RR_PROJ_DIR"
  [[ -d "$base" && ! -L "$base" ]] || return 0
  while IFS= read -r -d '' proj; do
    for r in "${RR_PROJ_RESERVED[@]}"; do
      if [[ "$proj" == "$r" ]]; then continue 2; fi
    done
    if [[ ! "$proj" =~ $RR_PROJ_NAME_RE ]]; then
      RR_PROJ_NOTES+=("  refused: project directory $(rr_log_name "$proj"): not a valid project name; not restored")
      RR_PROJ_REFUSED=$((RR_PROJ_REFUSED + 1))
      continue
    fi
    newest=""
    for a in "$base/$proj"/*.tar.gz; do
      if [[ "${a##*/}" =~ ^[0-9]{8}-[0-9]{6}\.tar\.gz$ && -f "$a" && ! -L "$a" ]]; then newest=$a; fi
    done
    if [[ -z "$newest" ]]; then
      RR_PROJ_NOTES+=("  refused: project $proj: no archive for it in the host archive; not restored")
      RR_PROJ_REFUSED=$((RR_PROJ_REFUSED + 1))
      continue
    fi
    RR_PROJ+=("$proj")
    RR_PROJ_ARC[$proj]=$newest
  done < <(cd "$base" && find . -mindepth 1 -maxdepth 1 -type d -printf '%P\0' | LC_ALL=C sort -z)
}

# rr_projects_members <archive>: one NUL record per member,
# "<name>\0<owner>\0<group>\0<uid>\0<gid>\0": the exact name (tar escapes odd
# bytes in its listing; decoded here, without a trailing / or leading ./,
# never "." itself), the owner and group NAMES the header records (tar shows
# the number when it records none) and the numeric ids. Three listings, read
# in step: each has one line per member.
rr_projects_members() {
  local arc=$1 out=$2
  LC_ALL=C tar -tzf "$arc" --quoting-style=escape > "$out.n" || return 1
  LC_ALL=C tar -tvzf "$arc" --quoting-style=escape > "$out.v" || return 1
  LC_ALL=C tar -tvzf "$arc" --quoting-style=escape --numeric-owner > "$out.i" || return 1
  perl -e '
    my %m = (n => "\n", t => "\t", r => "\r", a => "\a", b => "\b", f => "\f", v => "\013");
    open(my $n, "<", $ARGV[0]) or exit 1;
    open(my $v, "<", $ARGV[1]) or exit 1;
    open(my $i, "<", $ARGV[2]) or exit 1;
    while (defined(my $name = <$n>)) {
      my ($lv, $li) = (scalar <$v>, scalar <$i>);
      exit 1 unless defined $lv && defined $li;
      chomp $name;
      $name =~ s{\\([0-7]{3}|.)}{ length($1) == 3 ? chr(oct $1) : exists $m{$1} ? $m{$1} : $1 }ge;
      $name =~ s{/+$}{}; $name =~ s{^(\./)+}{};
      next if $name eq "" || $name eq ".";
      my ($on, $gn) = split m{/}, (split " ", $lv)[1] // "", 2;
      my ($ui, $gi) = split m{/}, (split " ", $li)[1] // "", 2;
      print join("\0", $name, $on // "", $gn // "", $ui // "", $gi // ""), "\0";
    }
    exit 1 if defined <$v> || defined <$i>;' -- "$out.n" "$out.v" "$out.i" > "$out" || return 1
  rm -f -- "$out.n" "$out.v" "$out.i"
}

# rr_projects_sort <proj>: sort the extracted project's members into
#   $WORK/proj.<proj>.vols   NUL records "<dir>\0<name>\0": every directory
#                            matching .../volumes/<name>/_data (the leftmost
#                            match, so volume data that itself holds such a
#                            path stays data), whatever data root it had;
#   $WORK/proj.<proj>.vol.<i>  the members under the i-th one, relative to it
#                            ("." for the directory itself, so the volume
#                            root gets its archived owner and mode);
#   $WORK/proj.<proj>.files  the project's own members, restored to $ROOT;
#   $WORK/proj.<proj>.refused  NUL records "<path>\0<reason>\0", members not
#                            restored (with everything under them, unlisted);
#   $WORK/proj.<proj>.left   NUL list of members the host archive itself holds
#                            as a file or symlink (in $STAGE): the home/root
#                            phase restores those, from the newer host backup,
#                            so the project's older copy must not overwrite
#                            them (a re-run of projects after root would);
#   $WORK/proj.<proj>.void   the reason, when the whole project is refused.
# The project directory is the directory of the archive's compose file(s)
# (compose-backup takes them from there). With none, with compose files in
# several directories, or one at the top, the whole project is refused. Every
# other member that is not volume data must be inside the project directory
# (its ancestors are parents, below; those of a volume are docker's, and
# skipped), must not have a .ssh component (login keys are merged by the
# keys phase, never replaced), must not be under etc/ (only the etc phase
# writes there, by its allowlist, with its checks; this covers the spec's
# never-restore list), and its header's owner and group must each be a NAME
# this host has, or id 0: the rule the home phase applies, as both are
# extracted by name, and a name missing here would get the header's number,
# which may be someone else's on this host (RR_UN, RR_GN: this host's names,
# from rr_accounts_host). Volume data is exempt (numeric; rr_projects_stage).
# Parents of kept members that are not members inside the project (root/,
# root/app/ ...) are added only when missing on the target, or a symlink
# there (so the engine's check refuses it): listed, the one rsync creates is
# logged and so removed by a rollback, and it gets the mode extraction gave
# it (0755, or its archived one). One that exists keeps its mode. Only members
# that exist in staging are listed (tar skips unsafe names), and a path an
# earlier project already lists is left to that one ($WORK/proj.claimed), so
# that no path is written twice in a phase.
rr_projects_sort() {
  local p=$1
  RR_X="$STAGE/.projects/$p" RR_T="${ROOT%/}" RR_W="$WORK/proj.$p" RR_C="$WORK/proj.claimed" RR_S="$STAGE" \
  RR_UN="$(printf '%s\n' "${!RR_HU[@]}")" RR_GN="$(printf '%s\n' "${!RR_HG[@]}")" \
  RR_CF="$(printf '%s\n' "${RR_COMPOSE_FILES[@]}")" perl -e '
    my ($x, $t, $w, $cf, $s) = @ENV{qw(RR_X RR_T RR_W RR_C RR_S)};
    my %hu = map { $_ => 1 } grep { length } split /\n/, $ENV{RR_UN};
    my %hg = map { $_ => 1 } grep { length } split /\n/, $ENV{RR_GN};
    my %compose = map { $_ => 1 } split /\n/, $ENV{RR_CF};
    my (@m, %mem, %own, %vol, @vols, %claimed);
    { local $/ = "\0";
      while (1) {
        my @r;
        for (1 .. 5) { my $f = <STDIN>; last unless defined $f; chomp $f; push @r, $f }
        last unless @r == 5;
        my $n = shift @r;
        next if $mem{$n}++;
        push @m, $n; $own{$n} = [@r];
      }
      if (open(my $c, "<", $cf)) { while (my $n = <$c>) { chomp $n; $claimed{$n} = 1 } }
    }
    my $write = sub { my $f = shift; open(my $o, ">", $f) or die; print $o map { "$_\0" } @_; close $o or die };
    my $ancestors = sub { my @c = split m{/}, $_[0]; map { join "/", @c[0 .. $_] } 0 .. $#c - 1 };
    for my $n (@m) {
      next unless $n =~ m{^((?:.*?/)??volumes/([^/]+)/_data)(?:/|$)}s;
      my ($d, $name) = ($1, $2);
      next if exists $vol{$d};
      next unless -d "$x/$d" && !-l "$x/$d";
      $vol{$d} = { name => $name, top => ($d =~ s{/_data$}{}r), list => [] };
      push @vols, $d;
    }
    my @files;
    MEMBER: for my $n (@m) {
      next unless -e "$x/$n" || -l "$x/$n";
      for my $d (@vols) {
        if ($n eq $d) { push @{$vol{$d}{list}}, "."; next MEMBER }
        if (index($n, "$d/") == 0) { push @{$vol{$d}{list}}, substr($n, length($d) + 1); next MEMBER }
        my $top = $vol{$d}{top};
        next MEMBER if $n eq $top || index($n, "$top/") == 0;
      }
      push @files, $n;
    }
    my %pd;
    for my $n (@files) {
      next unless $n =~ m{(?:^|/)([^/]+)$} && $compose{$1} && -f "$x/$n" && !-l "$x/$n";
      $pd{$n =~ m{^(.*)/[^/]+$}s ? $1 : ""} = 1;
    }
    my $void = !%pd ? "no compose file in its archive"
             : keys(%pd) > 1 ? "compose files in more than one directory"
             : exists $pd{""} ? "its compose file is not in a directory" : "";
    if ($void ne "") {
      open(my $o, ">", "$w.void") or die; print $o $void; close $o or die;
      $write->("$w.files"); $write->("$w.refused"); $write->("$w.vols"); $write->("$w.left");
      exit 0;
    }
    my ($pd) = keys %pd;
    my %anc = map { $_ => 1 } $ancestors->($pd);
    my %vanc = map { $_ => 1 } map { $ancestors->($vol{$_}{top}) } @vols;
    my (%bad, @refused);
    for my $n (@files) {
      next if $vanc{$n} && !$anc{$n};
      my ($on, $gn, $ui, $gi) = @{$own{$n}};
      my $why;
      if (!$anc{$n} && $n ne $pd && index($n, "$pd/") != 0) {
        $why = "outside the project directory /$pd";
      } elsif (grep { $_ eq ".ssh" } split m{/}, $n) {
        $why = "ssh files are never restored from a project";
      } elsif ($n eq "etc" || index($n, "etc/") == 0) {
        $why = "under /etc, which only the etc phase restores";
      } elsif (!(($on !~ /^[0-9]*$/ && $hu{$on}) || $ui eq "0")) {
        $why = "its owner ($on) is not on this host";
      } elsif (!(($gn !~ /^[0-9]*$/ && $hg{$gn}) || $gi eq "0")) {
        $why = "its group ($gn) is not on this host";
      }
      next unless defined $why;
      $bad{$n} = 1;
      push @refused, [$n, $why];
    }
    my (%keep, @left);
    FILE: for my $n (@files) {
      next if $claimed{$n} || $anc{$n} || $vanc{$n};
      for my $a ($ancestors->($n), $n) { next FILE if $bad{$a} }
      if (-l "$s/$n" || -f "$s/$n") { push @left, $n; next FILE }
      $keep{$n} = 1;
      for my $a ($ancestors->($n)) {
        next if $keep{$a} || $claimed{$a};
        next if $mem{$a} && !$anc{$a};
        next unless -d "$x/$a" && !-l "$x/$a";
        $keep{$a} = 1 if -l "$t/$a" || !-e "$t/$a";
      }
    }
    # Only the topmost refusal is listed: what is under it goes with it.
    my @top = grep { my $r = $_; !grep { $bad{$_} } $ancestors->($r->[0]) } @refused;
    $write->("$w.refused", map { @$_ } @top);
    $write->("$w.files", sort keys %keep);
    $write->("$w.left", sort @left);
    open(my $o, ">>", $cf) or die; print $o map { "$_\0" } sort keys %keep; close $o or die;
    open(my $v, ">", "$w.vols") or die;
    for my $i (0 .. $#vols) {
      my $d = $vols[$i];
      print $v "$d\0$vol{$d}{name}\0";
      $write->("$w.vol.$i", sort @{$vol{$d}{list}});
    }
    close $v or die;' < "$WORK/proj.$p.members"
}

# rr_projects_stage: extract each project's archive into $STAGE/.projects/
# <proj>/, sort its members (rr_projects_sort), and pick the volumes to
# restore: RR_VOL, RR_VOL_SRC[<name>] (the staged _data), RR_VOL_LIST[<name>]
# (its list), RR_VOL_PROJ[<name>]. A refused project is dropped from RR_PROJ
# and counted; each path refused inside a kept one is listed and counted
# (RR_PROJ_PATHS). A volume name docker would not accept is refused here and
# never reaches docker; a name already taken from an earlier project is
# restored once, from the first.
rr_projects_stage() {
  local p x d v i why
  local -a kept=()
  declare -gA RR_VOL_SRC=() RR_VOL_LIST=() RR_VOL_PROJ=() RR_VOL_MP=()
  RR_VOL=() RR_VOL_REFUSED=0 RR_PROJ_PATHS=0
  rm -rf -- "$STAGE/.projects" "$WORK/proj.claimed"
  mkdir -m 700 -- "$STAGE/.projects" || return 1
  rr_accounts_host
  for p in "${RR_PROJ[@]}"; do
    x="$STAGE/.projects/$p"
    mkdir -m 700 -- "$x" || return 1
    # umask 022: the parents tar makes for members (root/, root/app/, var/
    # ...; not members themselves) are 0755, not this runner's 0700, should
    # one be created on the target. Members keep their archived modes, and
    # their owners by NAME, as the home phase has them (rr_projects_sort
    # refuses a name this host lacks).
    if ! (umask 022 && tar -xzf "${RR_PROJ_ARC[$p]}" -C "$x"); then
      echo "projects: could not extract the archive of project $p; nothing written" >&2
      return 1
    fi
    rr_projects_members "${RR_PROJ_ARC[$p]}" "$WORK/proj.$p.members" || return 1
    rm -f -- "$WORK/proj.$p.void"
    rr_projects_sort "$p" || return 1
    if [[ -f "$WORK/proj.$p.void" ]]; then
      RR_PROJ_NOTES+=("  refused: project $p: $(< "$WORK/proj.$p.void"); not restored")
      RR_PROJ_REFUSED=$((RR_PROJ_REFUSED + 1))
      continue
    fi
    kept+=("$p")
    while IFS= read -r -d '' d && IFS= read -r -d '' why; do
      RR_PROJ_NOTES+=("  refused: $(rr_log_name "$d") (project $p): $why; not restored")
      RR_PROJ_PATHS=$((RR_PROJ_PATHS + 1))
    done < "$WORK/proj.$p.refused"
    while IFS= read -r -d '' d; do
      case "$d" in
        home/*) why=home ;; root/*) why=root ;; usr/local/sbin/*) why=sbin ;;
        var/spool/cron/*) why=cron ;; *) why=other ;;
      esac
      RR_PROJ_NOTES+=("  left to the $why phase: /$(rr_log_name "$d") (project $p)")
    done < "$WORK/proj.$p.left"
    i=0
    while IFS= read -r -d '' d && IFS= read -r -d '' v; do
      if [[ ! "$v" =~ $RR_VOL_NAME_RE ]]; then
        RR_PROJ_NOTES+=("  refused: volume $(rr_log_name "$v"): not a valid volume name (project $p); not restored")
        RR_VOL_REFUSED=$((RR_VOL_REFUSED + 1))
      elif [[ -n "${RR_VOL_SRC[$v]:-}" ]]; then
        RR_PROJ_NOTES+=("  note: volume $v is also in project $p ($(rr_log_name "$d")); restored once, from project ${RR_VOL_PROJ[$v]}")
      else
        # Volume data belongs to the containers' uids, which need not be
        # accounts here: mapped by the recorded name it could go to whoever
        # has that name on this host. So the volume's subtree is extracted
        # again over the first, with the archived numbers.
        if ! (umask 022 && tar -xzf "${RR_PROJ_ARC[$p]}" -C "$x" --numeric-owner --no-wildcards -- "$d"); then
          echo "projects: could not extract volume $v of project $p; nothing written" >&2
          return 1
        fi
        RR_VOL+=("$v")
        RR_VOL_SRC[$v]="$x/$d"
        RR_VOL_LIST[$v]="$WORK/proj.$p.vol.$i"
        RR_VOL_PROJ[$v]=$p
      fi
      i=$((i + 1))
    done < "$WORK/proj.$p.vols"
  done
  RR_PROJ=("${kept[@]}")
}

# rr_vol_inuse <name>: 0 when a running container uses the volume, 1 when
# none does, 2 when docker could not answer.
rr_vol_inuse() {
  local out
  out="$(docker ps -q --filter "volume=$1" < /dev/null)" || return 2
  [[ -n "$out" ]]
}

# rr_vol_exists <name>: 0 when the last `docker volume ls` ($WORK/proj.vols)
# lists the volume.
rr_vol_exists() { grep -qxF -- "$1" "$WORK/proj.vols"; }

# rr_vol_mountpoint <name>: the mountpoint docker reports, used as given (no
# ROOT prefix). It must be an existing directory, not a symlink, below the
# target root (rr_rel: everything the phase writes is ROOT-relative). Prints
# the reason and returns 1 otherwise.
rr_vol_mountpoint() {
  local mp rel
  mp="$(docker volume inspect -f '{{.Mountpoint}}' "$1" < /dev/null)" || {
    echo "docker volume inspect $1 FAILED"; return 1; }
  if [[ "$mp" != /* || "$mp" == *$'\n'* || ! -d "$mp" || -L "$mp" ]]; then
    echo "docker reports a mountpoint for $1 that is not a directory here"
    return 1
  fi
  rel="$(rr_rel "$mp" 2> /dev/null)" || rel=""
  if [[ -z "$rel" ]]; then
    echo "docker reports a mountpoint for $1 outside the target root"
    return 1
  fi
  printf '%s' "$mp"
}

# rr_projects_incomplete: RR_INCOMPLETE from the refusal counts, including the
# paths rr_prune_symlinked_dirs refused (RR_PRUNED, reset by the engine each
# phase): a project file left out that way is one the done check never sees.
rr_projects_incomplete() {
  local -a why=()
  if (( RR_VOL_REFUSED > 0 )); then why+=("$RR_VOL_REFUSED volume(s)"); fi
  if (( RR_PROJ_PLACES > 1 )); then why+=("the projects (archives in $RR_PROJ_PLACES places)"); fi
  if (( RR_PROJ_REFUSED > 0 )); then why+=("$RR_PROJ_REFUSED project(s)"); fi
  if (( RR_PROJ_PATHS > 0 )); then why+=("$RR_PROJ_PATHS path(s) in projects"); fi
  if (( ${#RR_PRUNED[@]} > 0 )); then why+=("${#RR_PRUNED[@]} path(s) under a symlink"); fi
  if (( ${#why[@]} > 0 )); then
    RR_INCOMPLETE="$(IFS=,; printf '%s' "${why[*]}" | sed 's/,/, /g') not restored"
  fi
}

# rr_projects_preview: per project its archive, its files (itemized against
# the target), then each volume: refused when a running container uses it;
# itemized against its mountpoint when it exists; otherwise "volume + <name>"
# and its files against an empty directory (it is created on yes). With
# docker not running, no volume can be looked up yet: each is shown as new.
rr_projects_preview() {
  local n=0 p v l list mp why c
  local -a fresh=()
  RR_VOL_OK=()
  for l in "${RR_PROJ_NOTES[@]}"; do echo "$l"; done
  for p in "${RR_PROJ[@]}"; do
    echo "  project $p: ${RR_PROJ_ARC[$p]##*/}"
    list="$WORK/proj.$p.files"
    rr_prune_symlinked_dirs "$list" "$STAGE/.projects/$p" "$ROOT" || return 1
    if [[ -s "$list" ]]; then
      rr_preview projects "$list" "$STAGE/.projects/$p" "$ROOT" || return 1
      n=$((n + PREVIEW_COUNT))
    fi
    c=0
    for l in "${RR_COMPOSE_FILES[@]}"; do
      if perl -0ne 'BEGIN { $f = shift } chomp; if (m{(?:^|/)\Q$f\E$}) { $hit = 1; last } END { exit !$hit }' \
           "$l" "$list" "$WORK/proj.$p.left"; then c=1; fi
    done
    if (( c == 0 )); then echo "  warn: project $p: no compose file restored from its archive"; fi
  done

  if [[ "$RR_DOCKER" == inactive ]]; then
    echo "  docker is not running: it is started on yes (systemctl start docker). Until"
    echo "  then no volume can be looked up, so each is shown as new; one that exists"
    echo "  after all has every file it overwrites kept, as always."
  elif [[ "$RR_DOCKER" == active ]]; then
    if ! docker volume ls -q < /dev/null > "$WORK/proj.vols"; then
      echo "projects: docker volume ls FAILED" >&2
      return 1
    fi
  fi
  for v in "${RR_VOL[@]}"; do
    list="${RR_VOL_LIST[$v]}"
    if [[ "$RR_DOCKER" == active ]]; then
      rr_vol_inuse "$v"
      case $? in
        0) echo "  refused: volume $v is in use by a running container; not restored (stop it, then run projects again)"
           RR_VOL_REFUSED=$((RR_VOL_REFUSED + 1))
           continue ;;
        2) echo "projects: docker ps FAILED" >&2
           return 1 ;;
      esac
      if rr_vol_exists "$v"; then
        if ! mp="$(rr_vol_mountpoint "$v")"; then
          echo "  refused: volume $v: $mp; not restored"
          RR_VOL_REFUSED=$((RR_VOL_REFUSED + 1))
          continue
        fi
        echo "  volume $v (exists; project ${RR_VOL_PROJ[$v]}):"
        rr_prune_symlinked_dirs "$list" "${RR_VOL_SRC[$v]}" "$mp" || return 1
        if [[ -s "$list" ]]; then
          rr_preview projects "$list" "${RR_VOL_SRC[$v]}" "$mp" || return 1
          n=$((n + PREVIEW_COUNT))
        fi
        RR_VOL_OK+=("$v")
        continue
      fi
    fi
    echo "  volume + $v (project ${RR_VOL_PROJ[$v]}; created on yes, by docker volume create)"
    n=$((n + 1))
    fresh=()
    mapfile -d '' -t fresh < "$list"
    if (( ${#fresh[@]} > 0 )); then
      # Its files against an empty directory: what a new volume receives.
      # The volume root itself (".") is not shown: docker makes it.
      mkdir -p -m 700 -- "$WORK/empty" || return 1
      printf '%s\0' "${fresh[@]}" | perl -0ne 'print unless $_ eq ".\0"' > "$WORK/proj.fresh" || return 1
      if [[ -s "$WORK/proj.fresh" ]]; then
        rr_rsync -n --files-from="$WORK/proj.fresh" --out-format="%i volume:$v/%n" \
          -- "${RR_VOL_SRC[$v]}/" "$WORK/empty/" > "$WORK/proj.fresh.out" || return 1
        n=$((n + $(wc -l < "$WORK/proj.fresh.out")))
        sed 's/^/  /' "$WORK/proj.fresh.out"
      fi
    fi
    RR_VOL_OK+=("$v")
  done
  PREVIEW_COUNT=$n
  rr_projects_incomplete
  return 0
}

# rr_projects_apply: the project files, then the volumes. Docker, if it was
# not running, is started first (only now, after yes). Each volume is checked
# again for a running container (one may have started since the preview,
# with docker itself); one that is in use now is refused and skipped. A
# missing volume is created with docker volume create, and recorded so a
# rollback removes it again.
rr_projects_apply() {
  local p v mp list undo="$PRE_DIR/projects.volumes"
  RR_VOL_DONE=()
  rr_pre_dir || return 1
  : >> "$undo" || return 1
  for p in "${RR_PROJ[@]}"; do
    list="$WORK/proj.$p.files"
    if [[ -s "$list" ]]; then rr_apply projects "$list" "$STAGE/.projects/$p" "$ROOT" || return 1; fi
  done
  (( ${#RR_VOL_OK[@]} > 0 )) || return 0

  if [[ "$RR_DOCKER" == inactive ]]; then
    echo "projects: systemctl start docker"
    RR_PROJ_STARTED=1
    if ! systemctl start docker; then
      echo "projects: systemctl start docker FAILED" >&2
      return 1
    fi
  fi
  if ! docker volume ls -q < /dev/null > "$WORK/proj.vols"; then
    echo "projects: docker volume ls FAILED" >&2
    return 1
  fi
  for v in "${RR_VOL_OK[@]}"; do
    rr_vol_inuse "$v"
    case $? in
      0) echo "  refused: volume $v is in use by a running container now; not restored (stop it, then run projects again)"
         RR_VOL_REFUSED=$((RR_VOL_REFUSED + 1))
         continue ;;
      2) echo "projects: docker ps FAILED" >&2
         return 1 ;;
    esac
    if ! rr_vol_exists "$v"; then
      if ! docker volume create "$v" < /dev/null > /dev/null; then
        echo "projects: docker volume create $v FAILED" >&2
        return 1
      fi
      echo "$v" >> "$undo"
      echo "  volume created: $v"
    fi
    if ! mp="$(rr_vol_mountpoint "$v")"; then
      echo "projects: volume $v: $mp" >&2
      return 1
    fi
    RR_VOL_MP[$v]=$mp
    list="${RR_VOL_LIST[$v]}"
    rr_prune_symlinked_dirs "$list" "${RR_VOL_SRC[$v]}" "$mp" || return 1
    if [[ -s "$list" ]]; then rr_apply projects "$list" "${RR_VOL_SRC[$v]}" "$mp" || return 1; fi
    RR_VOL_DONE+=("$v")
  done
  rr_projects_incomplete
  return 0
}

# rr_projects_check: done when each restored volume exists (and holds files,
# when its archived data did), and each compose file the archive holds is in
# place.
rr_projects_check() {
  local v p l ok=0
  if (( ${#RR_VOL_DONE[@]} > 0 )); then
    if ! docker volume ls -q < /dev/null > "$WORK/proj.vols"; then
      echo "projects: check FAILED: docker volume ls" >&2
      return 1
    fi
  fi
  for v in "${RR_VOL_DONE[@]}"; do
    if ! rr_vol_exists "$v"; then
      echo "projects: check: volume $v does not exist" >&2
      ok=1
    elif [[ -n "$(find "${RR_VOL_SRC[$v]}" -mindepth 1 -print -quit)" \
            && -z "$(find "${RR_VOL_MP[$v]}" -mindepth 1 -print -quit)" ]]; then
      echo "projects: check: volume $v is empty" >&2
      ok=1
    fi
  done
  for p in "${RR_PROJ[@]}"; do
    while IFS= read -r -d '' l; do
      if [[ ! -f "${ROOT%/}/$l" ]]; then
        echo "projects: check: $(rr_log_name "$l") is missing" >&2
        ok=1
      fi
    done < <(perl -0ne '
      BEGIN { %c = map { $_ => 1 } splice @ARGV, 1 }
      chomp; print "$_\0" if m{([^/]+)$} && $c{$1};' "$WORK/proj.$p.files" "${RR_COMPOSE_FILES[@]}")
  done
  return $ok
}

# rr_projects_rolledback: after the engine put the files back, remove the
# volumes this run created (newest first); they hold nothing of the host's.
rr_projects_rolledback() {
  local undo="$PRE_DIR/projects.volumes" i ok=0
  local -a vs=()
  [[ -s "$undo" ]] || return 0
  mapfile -t vs < "$undo"
  for (( i = ${#vs[@]} - 1; i >= 0; i-- )); do
    if docker volume rm "${vs[i]}" < /dev/null > /dev/null; then
      echo "projects: removed volume ${vs[i]} (created by this run)"
    else
      echo "projects: docker volume rm ${vs[i]} FAILED" >&2
      ok=1
    fi
  done
  return $ok
}

# rr_projects_stays: after a rollback, docker this run started stays running.
rr_projects_stays() {
  (( RR_PROJ_STARTED == 1 )) || return 1
  echo "projects: rolled back the files and removed the volumes this run created, but"
  echo "          docker, started by this run, stays running (stop it by hand if it must not run yet)"
}

# rr_phase_projects: find and stage the project archives, then refuse, before
# anything is shown or written, when there are volumes to restore and docker
# is not installed (the apt phase installs it). Docker that is installed but
# not running is started by the apply, after yes.
rr_phase_projects() {
  rr_projects_find
  if ! rr_projects_stage; then
    echo "projects: could not stage the project archives; refused, nothing written" >&2
    exit 1
  fi
  RR_DOCKER=""
  if (( ${#RR_VOL[@]} > 0 )); then
    if ! command -v docker > /dev/null || ! systemctl cat docker > /dev/null 2>&1; then
      echo "projects: the archive holds docker volumes, but docker is not installed on this host" >&2
      echo "          (the apt phase installs it); refusing the phase, nothing written" >&2
      exit 1
    fi
    if systemctl is-active --quiet docker; then RR_DOCKER=active; else RR_DOCKER=inactive; fi
  fi
  rr_run_phase projects
}

# --- services ----------------------------------------------------------------
#
# Brings the restored host's services up: cron, docker and fail2ban, the
# restored units the etc phase enables, ufw (guarded), and ssh last (guarded).
# A unit that is not enabled, or not active, gets `systemctl enable --now`; one
# that is active but whose restored configuration changed after it started
# (rr_svc_stale) gets `systemctl restart`. A unit that is enabled, active and
# started after its configuration last changed is left alone, so a re-run has
# nothing to do. Then it prints, for each compose project, the compose-up
# command for the operator's agent to propose; it never runs compose.
#
# This host is reachable only over SSH, so both guards fail closed: when the
# runner cannot tell that the restored firewall admits sshd, or that the
# restored sshd configuration will come up, it leaves that service as it is,
# says why, and the phase is "incomplete".

RR_SVC_CORE=(cron docker fail2ban)
RR_SVC_PLAN=()      # "<unit> <action>" for the units but ufw and ssh, in order
RR_SVC_CHECK=()     # units that must be active for the phase to be done
RR_SVC_UFW=0        # ufw is enabled (RR_SVC_UFW_EN) and restarted
RR_SVC_UFW_EN=0
RR_SVC_SSH=""       # ssh's action (rr_svc_state), "" when ssh is left alone
RR_SVC_PORTS=""     # the ssh ports rr_ufw_gate found admitted
RR_UFW_FAIL=""      # why rr_ufw_gate last failed: ports or rules
RR_UFW_BAD=""       # the ssh ports rr_ufw_gate last found not admitted
RR_SVC_DID=()       # ssh and ufw, once the apply acted on them (the hold)
RR_HOLD_HUP=0       # the session hung up, from the ssh/ufw restart through the hold
RR_HOLD_SIG=""      # INT or TERM, caught over the same span (rr_hold_traps)
RR_SSH_REVERT_WHY="" # why rr_ssh_revert did not put ssh back, for the reason
RR_SSH_BLOCKED=""   # "port N"/"ports N M": the pre-restore config's, the firewall drops them

# rr_svc_conf <unit>: the unit's configuration, as ROOT-relative paths (that
# may not exist): what the etc phase restores for it.
rr_svc_conf() {
  local u=$1 b="${ROOT%/}" c
  case "$u" in
    ssh) echo etc/ssh ;;
    fail2ban) echo etc/fail2ban ;;
    ufw) printf '%s\n' etc/ufw etc/default/ufw ;;
    docker) echo etc/docker ;;
    cron)
      for c in "$b"/etc/cron*; do
        if [[ -e "$c" || -L "$c" ]]; then echo "etc/${c##*/}"; fi
      done
      echo var/spool/cron ;;
    *)
      printf '%s\n' "etc/systemd/system/$u" "etc/systemd/system/$u.d"
      if [[ "$u" == *@?*.* ]]; then
        printf '%s\n' "etc/systemd/system/${u%%@*}@.${u##*.}" "etc/systemd/system/${u%%@*}@.${u##*.}.d"
      fi ;;
  esac
}

# rr_svc_stale <unit>: 0 when a file of the unit's configuration (rr_svc_conf)
# changed (its ctime: a restore sets it, whatever mtime it gives) after the
# unit last became active, or when that time cannot be read; 1 when none did,
# or the unit has no configuration here.
rr_svc_stale() {
  local u=$1 b="${ROOT%/}" c since start newest
  local -a paths=()
  while IFS= read -r c; do
    if [[ -e "$b/$c" || -L "$b/$c" ]]; then paths+=("$b/$c"); fi
  done < <(rr_svc_conf "$u")
  (( ${#paths[@]} > 0 )) || return 1
  since="$(systemctl show -p ActiveEnterTimestamp --value --timestamp=us+utc "$u" 2> /dev/null)" || return 0
  [[ -n "$since" ]] || return 0
  start="$(date -u -d "$since" +%s.%N 2> /dev/null)" || return 0
  newest="$(find "${paths[@]}" -printf '%C@\n' 2> /dev/null | sort -g | tail -n 1)"
  [[ -n "$newest" ]] || return 0
  awk -v a="$newest" -v b="$start" 'BEGIN { exit !(a + 0 > b + 0) }'
}

# rr_svc_state <unit>: "missing" (systemd does not know it: not installed),
# "ok" (enabled, active, and started after its configuration changed),
# "enable" (not enabled or not active: enable --now), "restart" (enabled and
# active, its configuration newer) or "enable+restart" (active but not
# enabled, its configuration newer).
rr_svc_state() {
  local en=0 rs=0
  if ! systemctl cat "$1" > /dev/null 2>&1; then echo missing; return 0; fi
  if systemctl is-active --quiet "$1"; then
    systemctl is-enabled --quiet "$1" || en=1
    if rr_svc_stale "$1"; then rs=1; fi
  else
    en=1
  fi
  case "$en$rs" in
    00) echo ok ;;
    10) echo enable ;;
    01) echo restart ;;
    11) echo enable+restart ;;
  esac
}

# rr_svc_words <action>: the commands an action runs, for the preview.
rr_svc_words() {
  case "$1" in
    enable) echo "systemctl enable --now" ;;
    restart) echo "systemctl restart (its configuration changed after it started)" ;;
    enable+restart) echo "systemctl enable --now, then restart (its configuration changed after it started)" ;;
  esac
}

# rr_svc_do <unit> <action>: run it. ssh and ufw, once in RR_SVC_DID (the
# hold's span), through rr_unbroken.
rr_svc_do() {
  local u=$1 a=$2
  local -a run=(command)
  if [[ " ${RR_SVC_DID[*]} " == *" $u "* ]]; then run=(rr_unbroken); fi
  if [[ "$a" == enable || "$a" == enable+restart ]]; then
    echo "services: systemctl enable --now $u"
    if ! "${run[@]}" systemctl enable --now "$u"; then echo "services: systemctl enable --now $u FAILED" >&2; return 1; fi
  fi
  if [[ "$a" == restart || "$a" == enable+restart ]]; then
    echo "services: systemctl restart $u"
    if ! "${run[@]}" systemctl restart "$u"; then echo "services: systemctl restart $u FAILED" >&2; return 1; fi
  fi
  return 0
}

# rr_unbroken <command...>: run it with HUP, INT and TERM ignored. A Ctrl-C
# or a hangup reaches the whole foreground process group, and a command does
# not inherit the runner's traps (rr_hold_traps), only an ignored signal: so
# the ssh and ufw restarts are not cut short (and reported FAILED) while the
# runner itself only notes the signal for the hold.
rr_unbroken() { ( trap '' HUP INT TERM; exec "$@" ); }

# rr_svc_units: the restored units the etc phase enables, recomputed from the
# staged archive (services may run in a later invocation than etc): staged
# unit files (regular files with a plain unit name) that are on this host
# under etc/systemd/system, that no package owns, and that are not copies of
# a unit the host ships under lib/ or usr/lib/ (a cross-release etc leaves
# those for review); then those the archive had a *.wants/ link for. Status 1
# when dpkg cannot answer.
rr_svc_units() {
  local f n b="${ROOT%/}" own
  local -a units=()
  for f in "$STAGE"/etc/systemd/system/*.service "$STAGE"/etc/systemd/system/*.timer; do
    [[ -f "$f" && ! -L "$f" ]] || continue
    n="${f##*/}"
    [[ "$n" =~ $RR_UNIT_RE ]] || continue
    [[ -f "$b/etc/systemd/system/$n" && ! -L "$b/etc/systemd/system/$n" ]] || continue
    if [[ -e "$b/lib/systemd/system/$n" || -L "$b/lib/systemd/system/$n" \
          || -e "$b/usr/lib/systemd/system/$n" || -L "$b/usr/lib/systemd/system/$n" ]]; then
      continue
    fi
    own=0
    rr_is_pkg_owned "/etc/systemd/system/$n" || own=$?
    if (( own == 2 )); then
      echo "services: dpkg could not say whether /etc/systemd/system/$n is package-owned; refusing the phase (nothing done)" >&2
      return 1
    fi
    if (( own == 0 )); then continue; fi
    units+=("$n")
  done
  if [[ ${#units[@]} -gt 0 ]]; then rr_units_wanted "${units[@]}"; fi
  return 0
}

# rr_ssh_ports: the ports ufw must admit for ssh, one per line: the union of
# those sshd listens on now (`ss -Hltnp`, the sshd lines) and those its
# restored configuration names (`sshd -T`: the port lines, and the port of
# each listenaddress line, which overrides Port). Status 1, with nothing
# printed, when either set cannot be determined (a command fails, or names
# no port): the caller then must not touch the firewall. RR_SSH_EXTRA_PORTS
# (one per line) adds ports to the union: the etc phase's, from the staged
# sshd configuration that is not live yet. With "conf", the configured ports
# only (no listener needed): those sshd will have once (re)started on the
# files now on disk, whether or not it runs now (rr_ssh_revert).
rr_ssh_ports() {
  local now="" conf mode="${1:-}"
  if [[ "$mode" != conf ]]; then now="$(ss -Hltnp 2> /dev/null)" || return 1; fi
  conf="$(sshd -T 2> /dev/null)" || return 1
  now="$(printf '%s\n' "$now" | awk '/users:\(\("sshd"/ { n = split($4, a, ":"); if (a[n] ~ /^[0-9]+$/) print a[n] }')"
  conf="$(printf '%s\n' "$conf" | awk '
    $1 == "port" && $2 ~ /^[0-9]+$/ { print $2 }
    $1 == "listenaddress" && ($2 ~ /^\[.*\]:[0-9]+$/ || $2 ~ /^[^:]*:[0-9]+$/) { n = split($2, a, ":"); print a[n] }')"
  [[ ( -n "$now" || "$mode" == conf ) && -n "$conf" ]] || return 1
  printf '%s\n%s\n%s\n' "$now" "$conf" "${RR_SSH_EXTRA_PORTS:-}" | grep -E '^[0-9]+$' | sort -un
}

# RR_UFW_BASE: where rr_ufw_v6, rr_ufw_allows and rr_ufw_limited read etc/ufw
# and etc/default/ufw from: unset, the target (ROOT); the etc phase points it
# at a view of the rules as they would be after its apply (rr_etc_ufw_ok).

# rr_ufw_v6: 0 when ufw also loads IPv6 rules: unless the host's (restored)
# etc/default/ufw says IPV6=no, as ufw's own default is yes.
rr_ufw_v6() {
  local f="${RR_UFW_BASE:-${ROOT%/}}/etc/default/ufw" v
  [[ -f "$f" ]] || return 0
  v="$(awk -F= '/^[[:space:]]*IPV6[[:space:]]*=/ { v = $2 } END { print v }' "$f" | tr -d "\"' \t" | tr 'A-Z' 'a-z')"
  [[ "$v" != no ]]
}

# rr_ufw_allows <rules file> <chain prefix> <port>: 0 when the host's
# (restored) ufw rules let TCP to <port> in for everyone: user.rules with
# chains ufw-*, user6.rules with ufw6-*. Fails closed throughout.
#
# The <prefix>-user-input rules are read (-A/--append, and -I/--insert); a
# rule that cannot match the port is passed over: one naming other
# destination ports only (--dport, or a --dports list or range; whole
# numbers, so 22 is not 2222), or one for a known protocol other than tcp
# (RR_UFW_NOT_TCP; an unknown name or number counts as tcp). A negated match
# (!) can match anything, so it is never passed over. Of the rest:
#   - an ACCEPT, or <prefix>-user-limit-accept (ufw limit), allows only when
#     it names the port as a destination port and carries nothing else but
#     -p, -m tcp/multiport and a comment (-m comment --comment <one word>,
#     which ufw adds for app profiles): no source or destination address,
#     interface, source port, state or other match (after a migration the
#     operator's address, the host's and its interface names may all
#     differ). Any other ACCEPT decides nothing;
#   - a rule with no target, or with <prefix>-user-limit (the rate-limit rule
#     ufw writes before its limit-accept), decides nothing;
#   - any other target, by -j or -g (DROP, REJECT, RETURN, a custom chain,
#     LOG ...), blocks, restricted or not: a drop for one source may be the
#     operator's own.
# The appended rules are read in order, and the first that decides, decides.
# An inserted rule may land anywhere in front of them, so one that would
# block blocks, and an inserted accept never counts. (ufw itself writes only
# -A here.)
# The rules ufw loads around these, before.rules and after.rules (before6 and
# after6 for user6.rules), block when any DROP or REJECT in them names the
# port as a destination port, but for a known protocol other than tcp; one
# that is a symlink blocks too. A port-less drop or a jump there is not
# judged (the stock files have both): the etc phase never writes an
# archive's copy of these files that differs from the host's own
# (rr_etc_list), so what this reads is the host's.
RR_UFW_NOT_TCP="udp udplite icmp ipv6-icmp icmpv6 sctp dccp esp ah gre 17 1 58 132 33 50 51 47 136"
rr_ufw_allows() {
  local d="${RR_UFW_BASE:-${ROOT%/}}/etc/ufw" f="${RR_UFW_BASE:-${ROOT%/}}/etc/ufw/$1" v="" x
  [[ -f "$f" && ! -L "$f" ]] || return 1
  if [[ "$1" == user6.rules ]]; then v=6; fi
  local -a around=()
  for x in "before$v.rules" "after$v.rules"; do
    if [[ -L "$d/$x" ]]; then return 1; fi
    if [[ -f "$d/$x" ]]; then around+=("$d/$x"); fi
  done
  if (( ${#around[@]} > 0 )) && ! awk -v port="$3" -v nottcp="$RR_UFW_NOT_TCP" '
      function inlist(s, p,   n, a, i, r) {
        n = split(s, a, ",")
        for (i = 1; i <= n; i++) {
          if (a[i] ~ /^[0-9]+$/ && a[i] + 0 == p + 0) return 1
          if (a[i] ~ /^[0-9]+:[0-9]+$/) {
            split(a[i], r, ":")
            if (p + 0 >= r[1] + 0 && p + 0 <= r[2] + 0) return 1
          }
        }
        return 0
      }
      BEGIN { n = split(nottcp, a, " "); for (i = 1; i <= n; i++) other[a[i]] = 1 }
      $1 == "-A" || $1 == "-I" || $1 == "--append" || $1 == "--insert" {
        tgt = ""; hit = 0; neg = 0; proto = ""
        for (i = 2; i <= NF; i++) {
          if ($i == "!") neg = 1
          if ($i == "-j" || $i == "--jump") tgt = $(i + 1)
          if ($i == "-p" || $i == "--protocol") proto = tolower($(i + 1))
          if ($i == "--dport" || $i == "--dports" || $i == "--destination-port" || $i == "--destination-ports")
            if (inlist($(i + 1), port)) hit = 1
        }
        if (!neg && (proto in other)) next
        if (hit && (tgt == "DROP" || tgt == "REJECT")) { bad = 1; exit }
      }
      END { exit bad }' "${around[@]}"; then
    return 1
  fi
  awk -v chain="$2-user-input" -v lacc="$2-user-limit-accept" -v lim="$2-user-limit" -v port="$3" \
      -v nottcp="$RR_UFW_NOT_TCP" '
    function inlist(s, p,   n, a, i, r) {
      n = split(s, a, ",")
      for (i = 1; i <= n; i++) {
        if (a[i] ~ /^[0-9]+$/ && a[i] + 0 == p + 0) return 1
        if (a[i] ~ /^[0-9]+:[0-9]+$/) {
          split(a[i], r, ":")
          if (p + 0 >= r[1] + 0 && p + 0 <= r[2] + 0) return 1
        }
      }
      return 0
    }
    # verdict(): "allow", "block" or "" (decides nothing) for the rule in $0.
    function verdict(   i, tgt, neg, proto, hit, plain) {
      tgt = ""; neg = 0; proto = ""; hit = -1; plain = 1
      for (i = 3; i <= NF; i++) {
        if ($i == "!") { neg = 1; plain = 0; continue }
        if ($i == "-j" || $i == "--jump" || $i == "-g" || $i == "--goto") { tgt = $(i + 1); i++; continue }
        if ($i == "-p" || $i == "--protocol") { proto = tolower($(i + 1)); i++; continue }
        if ($i == "-m" || $i == "--match") {
          if ($(i + 1) != "tcp" && $(i + 1) != "multiport" && $(i + 1) != "comment") plain = 0
          i++; continue
        }
        if ($i == "--comment") { i++; continue }
        if ($i == "--dport" || $i == "--dports" || $i == "--destination-port" || $i == "--destination-ports") {
          hit = inlist($(i + 1), port) ? 1 : (hit == 1 ? 1 : 0)
          i++; continue
        }
        plain = 0
      }
      if (!neg && hit == 0) return ""
      if (!neg && (proto in other)) return ""
      if (tgt == "ACCEPT" || tgt == lacc) return (plain && hit == 1) ? "allow" : ""
      if (tgt == "" || tgt == lim) return ""
      return "block"
    }
    BEGIN { n = split(nottcp, a, " "); for (i = 1; i <= n; i++) other[a[i]] = 1 }
    ($1 == "-I" || $1 == "--insert") && $2 == chain {
      if (verdict() == "block") inserted_block = 1
      next
    }
    ($1 == "-A" || $1 == "--append") && $2 == chain {
      if (inserted_block || decided) next
      v = verdict()
      if (v != "") decided = v
    }
    END { exit !(!inserted_block && decided == "allow") }' "$f"
}

# rr_ufw_limited <rules file> <chain prefix> <port>: 0 when the file holds
# ufw's limit rule for the port (a jump to <prefix>-user-limit-accept). Only
# chooses the wording of rr_ufw_gate's warning; it admits nothing.
rr_ufw_limited() {
  local f="${RR_UFW_BASE:-${ROOT%/}}/etc/ufw/$1"
  [[ -f "$f" && ! -L "$f" ]] || return 1
  awk -v chain="$2-user-input" -v lacc="$2-user-limit-accept" -v port="$3" '
    ($1 == "-A" || $1 == "--append") && $2 == chain {
      tgt = ""; hit = 0
      for (i = 3; i <= NF; i++) {
        if ($i == "-j" || $i == "--jump") tgt = $(i + 1)
        if ($i == "--dport" || $i == "--dports") {
          n = split($(i + 1), a, ",")
          for (k = 1; k <= n; k++) if (a[k] == port) hit = 1
        }
      }
      if (hit && tgt == lacc) found = 1
    }
    END { exit !found }' "$f"
}

# rr_ufw_gate: 0 when the host's restored ufw rules admit every ssh port
# (rr_ssh_ports) by rr_ufw_allows, in user.rules and, unless IPV6=no, in
# user6.rules. Otherwise prints the warning lines and returns 1; ports that
# cannot be determined fail it. RR_UFW_FAIL says why it failed: "ports" (not
# determined) or "rules" (not admitted); RR_UFW_BAD the ports not admitted
# (IPv4 or IPv6), space-separated. "conf" is passed on to rr_ssh_ports.
rr_ufw_gate() {
  local out p
  local -a ports=() bad=() bad6=()
  RR_UFW_FAIL=ports RR_UFW_BAD=""
  if ! out="$(rr_ssh_ports "${1:-}")"; then
    echo "  warn: could not tell which ports sshd uses (listening now: ss -Hltnp; configured:"
    echo "        sshd -T); ufw not restarted, as its rules may not admit them"
    return 1
  fi
  mapfile -t ports <<< "$out"
  for p in "${ports[@]}"; do
    if ! rr_ufw_allows user.rules ufw "$p"; then bad+=("$p"); fi
    if rr_ufw_v6 && ! rr_ufw_allows user6.rules ufw6 "$p"; then bad6+=("$p"); fi
  done
  if [[ ${#bad[@]} -eq 0 && ${#bad6[@]} -eq 0 ]]; then
    RR_SVC_PORTS="${ports[*]}" RR_UFW_FAIL=""
    return 0
  fi
  RR_UFW_FAIL=rules
  RR_UFW_BAD="$(printf '%s\n' "${bad[@]}" "${bad6[@]}" | grep -E '^[0-9]+$' | sort -un | tr '\n' ' ')"
  RR_UFW_BAD="${RR_UFW_BAD% }"
  if [[ ${#bad[@]} -gt 0 ]]; then echo "  warn: ufw rules do not allow ssh port ${bad[*]}"; fi
  if [[ ${#bad6[@]} -gt 0 ]]; then
    echo "  warn: ufw IPv6 rules do not allow ssh port ${bad6[*]}"
    # ufw writes no IPv6 rule for `ufw limit` ("Skipping unsupported IPv6
    # 'limit' rule"), so a port that is only limited is closed over IPv6.
    for p in "${bad6[@]}"; do
      [[ " ${bad[*]} " != *" $p "* ]] && rr_ufw_limited user.rules ufw "$p" || continue
      echo "        port $p is only rate-limited (ufw limit), and ufw writes no IPv6 rule for a limit,"
      echo "        so over IPv6 the port stays closed. Either allow it for IPv6 too (for example:"
      echo "        ufw allow from ::/0 to any port $p proto tcp), or set IPV6=no in /etc/default/ufw"
      echo "        if this host does not use IPv6."
    done
  fi
  echo "        ufw not restarted. Allow each port in /etc/ufw/user.rules (and"
  echo "        user6.rules, with IPV6=yes): tcp, from anywhere, a plain rule, and no"
  echo "        drop, reject or other target for it before that, nor a drop or reject"
  echo "        for it in before.rules or after.rules. Then run services again; until"
  echo "        then, a reload or reboot that loads these rules could shut SSH out."
  return 1
}

# rr_ssh_fw_why: the warning when rr_ssh_fw_ok refuses ssh, by RR_UFW_FAIL.
rr_ssh_fw_why() {
  if [[ "$RR_UFW_FAIL" == ports ]]; then
    echo "  warn: ssh left as it is: ufw is active and the ssh ports could not be determined (above)"
  else
    echo "  warn: ssh left as it is: ufw is active and its restored rules do not admit every ssh port"
  fi
}

# rr_ssh_fw_ok: 0 when (re)starting ssh cannot put it behind a firewall that
# drops it: the restored ufw rules pass rr_ufw_gate, or ufw is not installed
# or not active (and then, its gate having failed, this phase does not start
# it either). Sets RR_UFW_FAIL, through rr_ufw_gate.
rr_ssh_fw_ok() {
  if rr_ufw_gate > /dev/null; then return 0; fi
  if ! systemctl cat ufw > /dev/null 2>&1; then return 0; fi
  ! systemctl is-active --quiet ufw
}

# rr_ssh_pat <pattern> <name>: 0 when an Allow/Deny pattern matches the name,
# 1 when it does not, 2 when it cannot be evaluated here (anything but
# letters, digits, _ . - and the wildcards * ?: a user@host form, a negation,
# a character class), which callers treat as "would refuse the login".
rr_ssh_pat() {
  [[ "$1" =~ ^[A-Za-z0-9_.*?-]+$ ]] || return 2
  # shellcheck disable=SC2053  # the pattern is meant to glob
  [[ "$2" == $1 ]]
}

# RR_KEY_RE: a login-key line sshd would read (a key type, then base64); a
# comment does not count. Only matched, never printed.
RR_KEY_RE='^[^#]*(ssh-(rsa|dss|ed25519)|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+[A-Za-z0-9+/]'

# rr_ssh_access: 0 when the restored sshd configuration, as sshd evaluates it
# for this operator's login from the client address (`sshd -T -C`, so Match
# blocks apply), would still let them in with a key: pubkeyauthentication is
# yes; DenyUsers does not name them, AllowUsers (when set) does, DenyGroups
# names none of their groups and AllowGroups (when set) names one (their
# groups from this host's account files: the primary and every group listing
# them); and one AuthorizedKeysFile, expanded for them (%h %u %U %%;
# relative to the home), is a regular file here with a key line in it. The
# operator is SUDO_USER. Conservative throughout: an unknown client address
# or operator, a pattern it cannot evaluate, an unknown % token, or a
# failing command counts as a refusal. Prints why and returns 1.
rr_ssh_access() {
  local u="${SUDO_USER:-}" b="${ROOT%/}" addr=$RR_CLIENT_ADDR conf pw x uid gid home
  local k t f r out tok hit any=0
  local -a groups=() pats=()
  if [[ -z "$addr" ]]; then
    echo "no client address (restore-host-backup.sh passes it as --client-addr), so the restored configuration cannot be checked for your login"
    return 1
  fi
  if [[ -z "$u" || "$u" == root || ! "$u" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]]; then
    echo "cannot tell which account you log in as (SUDO_USER is '${u}'), so the restored configuration cannot be checked for your login"
    return 1
  fi
  pw="$(awk -F: -v u="$u" '$1 == u { print; exit }' "$b/etc/passwd" 2> /dev/null)"
  IFS=: read -r x x uid gid x home x <<< "$pw"
  if [[ -z "$pw" || ! "$uid" =~ ^[0-9]+$ || "$home" != /* ]]; then
    echo "your account $u has no usable line in /etc/passwd"
    return 1
  fi
  mapfile -t groups < <(awk -F: -v u="$u" -v g="$gid" '
    $3 == g { print $1 }
    { n = split($4, m, ","); for (i = 1; i <= n; i++) if (m[i] == u) print $1 }' "$b/etc/group" 2> /dev/null | sort -u)
  if ! conf="$(sshd -T -C "user=$u,host=$addr,addr=$addr" 2> /dev/null)"; then
    echo "could not read its configuration for your login (sshd -T -C user=$u,host=$addr,addr=$addr)"
    return 1
  fi
  if [[ "$(awk '$1 == "pubkeyauthentication" { print $2 }' <<< "$conf")" != yes ]]; then
    echo "it would not accept a key login (pubkeyauthentication is not yes for $u from $addr)"
    return 1
  fi
  for k in denyusers allowusers denygroups allowgroups; do
    mapfile -t pats < <(awk -v k="$k" '$1 == k { for (i = 2; i <= NF; i++) print $i }' <<< "$conf")
    [[ ${#pats[@]} -gt 0 ]] || continue
    hit=0
    for t in "${pats[@]}"; do
      if [[ "$k" == *users ]]; then
        r=0; rr_ssh_pat "$t" "$u" || r=$?
        if (( r == 2 )); then echo "$k entry '$t' cannot be checked here, so it may refuse $u"; return 1; fi
        if (( r == 0 )); then hit=1; fi
      else
        for x in "${groups[@]}"; do
          r=0; rr_ssh_pat "$t" "$x" || r=$?
          if (( r == 2 )); then echo "$k entry '$t' cannot be checked here, so it may refuse $u"; return 1; fi
          if (( r == 0 )); then hit=1; fi
        done
      fi
    done
    if [[ "$k" == deny* && $hit -eq 1 ]]; then echo "$k refuses $u"; return 1; fi
    if [[ "$k" == allow* && $hit -eq 0 ]]; then echo "$k does not admit $u"; return 1; fi
  done
  while read -r tok; do
    [[ -n "$tok" && "$tok" != none ]] || continue
    out="" t=$tok
    while [[ -n "$t" ]]; do
      case "$t" in
        %%*) out+=%; t=${t:2} ;;
        %h*) out+=$home; t=${t:2} ;;
        %u*) out+=$u; t=${t:2} ;;
        %U*) out+=$uid; t=${t:2} ;;
        %*) out=""; break ;;
        *) out+=${t:0:1}; t=${t:1} ;;
      esac
    done
    [[ -n "$out" ]] || continue
    if [[ "$out" != /* ]]; then out="$home/$out"; fi
    f="$b$out"
    if [[ -f "$f" && ! -L "$f" ]] && grep -q -E -- "$RR_KEY_RE" "$f" 2> /dev/null; then any=1; break; fi
  done < <(awk '$1 == "authorizedkeysfile" { for (i = 2; i <= NF; i++) print $i }' <<< "$conf")
  if (( any == 0 )); then
    echo "no AuthorizedKeysFile it names for $u holds a key here"
    return 1
  fi
  return 0
}

# rr_ssh_gate: 0 when ssh may be (re)started on its restored configuration:
# `sshd -t` passes, every address it is told to listen on (`sshd -T`
# listenaddress, but the wildcards) is one of this host's (`ip -o addr`):
# sshd does not come up on an address the host lacks, and the operator could
# still log in under it (rr_ssh_access). Otherwise prints why and returns 1;
# a failing command counts as a failure.
rr_ssh_gate() {
  local conf have h a
  local -A mine=()
  if ! sshd -t > /dev/null 2>&1; then echo "sshd -t FAILED on the restored configuration"; return 1; fi
  if ! conf="$(sshd -T 2> /dev/null)"; then echo "could not read its configuration (sshd -T)"; return 1; fi
  if ! have="$(ip -o addr show 2> /dev/null)"; then echo "could not list this host's addresses (ip -o addr)"; return 1; fi
  while read -r a; do
    a="${a%%/*}"
    [[ -n "$a" ]] && mine[${a,,}]=1
  done < <(printf '%s\n' "$have" | awk '{ for (i = 1; i < NF; i++) if ($i == "inet" || $i == "inet6") print $(i + 1) }')
  while read -r h; do
    [[ -n "$h" ]] || continue
    if [[ "$h" =~ ^\[(.*)\]:[0-9]+$ ]]; then h=${BASH_REMATCH[1]}
    elif [[ "$h" =~ ^([^:]*):[0-9]+$ ]]; then h=${BASH_REMATCH[1]}
    fi
    h="${h%%%*}"
    if [[ -z "$h" || "$h" == "::" || "$h" =~ ^0(\.0){3}$ ]]; then continue; fi
    if [[ -z "${mine[${h,,}]:-}" ]]; then
      echo "ListenAddress $h is not an address of this host"
      return 1
    fi
  done < <(printf '%s\n' "$conf" | awk '$1 == "listenaddress" { print $2 }')
  rr_ssh_access
}

# rr_services_preview: the plan, one counted line per unit to act on. Not
# counted: units that are not installed, ufw when its restored rules do not
# admit every ssh port (rr_ssh_ports, rr_ufw_allows; IPv6 too unless
# IPV6=no), and ssh when rr_ssh_gate refuses. Each is left alone, with a
# warning, and the phase is "incomplete" until it is fixed.
rr_services_preview() {
  local u st n=0 missing=0 p ufwbad=0 sshbad=0 out
  local -a extra=() why=()
  RR_SVC_PLAN=() RR_SVC_CHECK=() RR_SVC_UFW=0 RR_SVC_UFW_EN=0 RR_SVC_SSH="" RR_SVC_DID=()
  RR_HOLD_HUP=0 RR_HOLD_SIG=""
  rr_svc_units > "$WORK/svc.units" || return 1
  mapfile -t extra < "$WORK/svc.units"

  for u in "${RR_SVC_CORE[@]}" "${extra[@]}" ufw ssh; do
    st="$(rr_svc_state "$u")"
    if [[ "$st" == missing ]]; then
      echo "  note: $u is not installed; not started"
      missing=$((missing + 1))
      continue
    fi
    if [[ "$u" == ufw ]]; then
      if ! rr_ufw_gate; then
        ufwbad=1
        continue
      fi
      RR_SVC_CHECK+=(ufw)
      if [[ "$st" != ok ]]; then
        RR_SVC_UFW=1
        p="systemctl restart"
        if ! systemctl is-enabled --quiet ufw; then RR_SVC_UFW_EN=1 p="systemctl enable, then restart"; fi
        echo "  service ufw: $p (its rules allow ssh port $RR_SVC_PORTS)"
        n=$((n + 1))
      fi
      continue
    fi
    if [[ "$u" == ssh && "$st" != ok ]]; then
      if ! out="$(rr_ssh_gate)"; then
        echo "  warn: ssh left as it is: $out"
        echo "        Fix the configuration and run services again."
        sshbad=1
        continue
      fi
      if ! rr_ssh_fw_ok; then
        rr_ssh_fw_why
        echo "        sshd could come up where the firewall drops it."
        sshbad=1
        continue
      fi
      RR_SVC_SSH=$st
    fi
    RR_SVC_CHECK+=("$u")
    if [[ "$st" != ok ]]; then
      echo "  service $u: $(rr_svc_words "$st")"
      if [[ "$u" != ssh ]]; then RR_SVC_PLAN+=("$u $st"); fi
      n=$((n + 1))
    fi
  done
  PREVIEW_COUNT=$n
  if (( sshbad > 0 )); then why+=("ssh not restarted"); fi
  if (( ufwbad > 0 )); then why+=("ufw not restarted"); fi
  if (( missing > 0 )); then why+=("$missing unit(s) not installed"); fi
  if (( ${#why[@]} > 0 )); then RR_INCOMPLETE="$(IFS=,; printf '%s' "${why[*]}" | sed 's/,/, /g')"; fi
  return 0
}

# rr_services_steps: the plan, in order: the units, then ufw, then ssh, whose
# guard is checked once more right before (a refusal then leaves ssh alone,
# and the phase incomplete). From the ufw or ssh restart on, signals are
# caught (rr_hold_traps); one caught after the ufw restart leaves ssh alone
# too, as the operator asked the run to stop.
rr_services_steps() {
  local u out
  for u in "${RR_SVC_PLAN[@]}"; do
    rr_svc_do "${u% *}" "${u##* }" || return 1
  done
  if (( RR_SVC_UFW == 1 )); then
    if (( RR_SVC_UFW_EN == 1 )); then
      echo "services: systemctl enable ufw"
      if ! systemctl enable ufw; then echo "services: systemctl enable ufw FAILED" >&2; return 1; fi
    fi
    echo "services: systemctl restart ufw"
    rr_hold_traps
    RR_SVC_DID+=(ufw)
    if ! rr_unbroken systemctl restart ufw; then echo "services: systemctl restart ufw FAILED" >&2; return 1; fi
  fi
  if [[ -n "$RR_SVC_SSH" ]]; then
    if [[ $RR_HOLD_HUP -eq 1 || -n "$RR_HOLD_SIG" ]]; then
      echo "services: interrupted after the ufw restart; ssh not restarted"
      RR_INCOMPLETE="${RR_INCOMPLETE:+$RR_INCOMPLETE, }ssh not restarted"
      return 0
    fi
    if ! out="$(rr_ssh_gate)"; then
      echo "  warn: ssh left as it is: $out"
      RR_INCOMPLETE="${RR_INCOMPLETE:+$RR_INCOMPLETE, }ssh not restarted"
      return 0
    fi
    if ! rr_ssh_fw_ok; then
      rr_ssh_fw_why
      RR_INCOMPLETE="${RR_INCOMPLETE:+$RR_INCOMPLETE, }ssh not restarted"
      return 0
    fi
    rr_hold_traps
    RR_SVC_DID+=(ssh)
    rr_svc_do ssh "$RR_SVC_SSH" || return 1
  fi
  return 0
}

# rr_hold_traps: from the moment ssh or ufw is about to be restarted until the
# hold (rr_services_hold) and its revert are over, a hangup, an interrupt or a
# TERM must not end the run on a configuration nobody has logged in under:
# each only sets a flag (RR_HOLD_HUP, RR_HOLD_SIG; the first INT/TERM is kept),
# and the hold, seeing it, puts back what was restarted instead of waiting.
# rr_run_traps puts the run's own handling back after the hold.
rr_hold_traps() {
  trap 'RR_HOLD_HUP=1' HUP
  trap 'RR_HOLD_SIG=${RR_HOLD_SIG:-INT}' INT
  trap 'RR_HOLD_SIG=${RR_HOLD_SIG:-TERM}' TERM
}

# rr_ssh_revert: put the etc/ssh files the etc phase changed back as they were
# before this archive was first restored, then `sshd -t` and restart ssh. The
# pre-restore state of each path is its first record across the etc phases of
# every run for this archive under BACKUP_ROOT/pre-restore (the runs whose
# archive file, rr_pre_dir, holds exactly $ARC_NAME; the etc phase may have
# run in an earlier invocation; oldest run first, so the state before this
# archive's first etc run wins). Runs for another archive, and older runs that
# recorded none, are passed over: their copies may be months old. A path the
# apply log records as created is removed (and a directory it created, once
# empty), one with a backup copy gets that copy back, and the attributes the
# run snapshotted (.meta: mode, owner, mtime) are set again. A host key put
# back or removed is said so (once it is certain they stay): the
# workstation's known_hosts entry changes again.
#
# Before writing, /etc/ssh as sshd runs it now is copied (rr_ssh_snap). ssh
# is then restarted only when `sshd -t` passes on the put-back files and,
# if sshd is running, an active ufw's rules admit every port the put-back
# configuration names (rr_ufw_gate conf: sshd -T on the files now on disk,
# no listener needed). A stopped sshd (its restart in the steps failed, say)
# is started without the firewall check: it can only gain. When a check
# refuses, the copy is put back (rr_ssh_unsnap), so the files match the
# running sshd again and a reboot or a by-hand restart keeps the restored
# configuration. When no record exists, or a check refuses, nothing is
# restarted and the recovery steps are printed instead; RR_SSH_REVERT_WHY
# says why. Returns 1 then.
rr_ssh_revert() {
  local base="${ROOT%/}" run log rec p t m u g mt n=0 keys=0 a why="" pw
  local -A orig=() attr=()
  local -a dirs=() paths=()
  RR_SSH_REVERT_WHY="" RR_SSH_BLOCKED=""
  for log in "$BACKUP_ROOT"/pre-restore/*/etc.log; do
    [[ -f "$log" ]] || continue
    run="${log%/etc.log}"
    a=""
    if [[ -f "$run/archive" && ! -L "$run/archive" ]]; then a="$(cat -- "$run/archive" 2> /dev/null)" || a=""; fi
    [[ "$a" == "$ARC_NAME" ]] || continue
    while IFS= read -r -d '' rec; do
      p="${rec:1}"
      [[ "$p" == etc/ssh/* ]] || continue
      if [[ "${rec:0:1}" == d ]]; then dirs+=("$p"); continue; fi
      if [[ -z "${orig[$p]+x}" ]]; then orig[$p]=absent paths+=("$p"); fi
    done < <(rr_log_created "$log")
    if [[ -d "$run/etc/etc/ssh" ]]; then
      while IFS= read -r -d '' p; do
        p="etc/ssh/$p"
        if [[ -z "${orig[$p]+x}" ]]; then orig[$p]="$run/etc/$p" paths+=("$p"); fi
      done < <(find "$run/etc/etc/ssh" -mindepth 1 ! -type d -printf '%P\0')
    fi
    if [[ -f "$run/etc.meta" ]]; then
      while IFS= read -r -d '' p && IFS= read -r -d '' m && IFS= read -r -d '' u \
            && IFS= read -r -d '' g && IFS= read -r -d '' mt; do
        [[ "$p" == etc/ssh || "$p" == etc/ssh/* ]] || continue
        if [[ -z "${attr[$p]+x}" ]]; then attr[$p]="$m $u $g $mt"; fi
      done < "$run/etc.meta"
    fi
  done
  if [[ ${#paths[@]} -eq 0 && ${#attr[@]} -eq 0 ]]; then
    echo "services: no pre-restore copy of /etc/ssh was found under $BACKUP_ROOT/pre-restore/ for $ARC_NAME"
    echo "     (no etc phase restoring this archive changed it), so there is nothing to put back."
    RR_SSH_REVERT_WHY="no pre-restore copy for this archive"
    rr_ssh_recovery
    return 1
  fi
  if ! rr_ssh_snap; then
    echo "services: could not copy /etc/ssh to $PRE_DIR/hold-ssh/ first, so nothing was put back"
    RR_SSH_REVERT_WHY="could not copy /etc/ssh first"
    rr_ssh_recovery
    return 1
  fi
  for p in "${paths[@]}"; do
    t="$base/$p"
    if [[ "${orig[$p]}" == absent ]]; then
      if [[ -L "$t" || ( -e "$t" && ! -d "$t" ) ]]; then
        rm -f -- "$t" && echo "  removed: $(rr_log_name "$p") (the restore created it)" && n=$((n + 1)) \
          && if [[ "$p" == etc/ssh/ssh_host_* ]]; then keys=1; fi
      fi
    elif [[ ! -d "$t" || -L "$t" ]]; then
      rm -f -- "$t" && cp -a -- "${orig[$p]}" "$t" && echo "  put back: $(rr_log_name "$p")" && n=$((n + 1)) \
        && if [[ "$p" == etc/ssh/ssh_host_* ]]; then keys=1; fi
    fi
  done
  for (( m = ${#dirs[@]} - 1; m >= 0; m-- )); do
    t="$base/${dirs[m]}"
    if [[ -d "$t" && ! -L "$t" ]] && rmdir -- "$t" 2> /dev/null; then
      echo "  removed: $(rr_log_name "${dirs[m]}")/ (the restore created it)"
    fi
  done
  for p in "${!attr[@]}"; do
    t="$base/$p"
    [[ -e "$t" || -L "$t" ]] || continue
    read -r m u g mt <<< "${attr[$p]}"
    chown -h "$u:$g" -- "$t" 2> /dev/null || true
    if [[ ! -L "$t" ]]; then chmod "$m" -- "$t" 2> /dev/null || true; fi
    touch -h -d "@$mt" -- "$t" 2> /dev/null || true
  done
  echo "services: /etc/ssh is as it was before the restore ($n file(s) put back or removed)"
  if ! sshd -t > /dev/null 2>&1; then
    echo "services: sshd -t FAILED on the pre-restore configuration; ssh not restarted"
    why="pre-restore config fails sshd -t"
  elif ! systemctl is-active --quiet ssh; then
    echo "services: ssh is not running, so it is started on the pre-restore configuration without"
    echo "     a firewall check (a stopped sshd can only gain)"
  # The firewall check reads the rules on disk: when the etc phase wrote ufw
  # files but ufw was not restarted, those are not the running ones (the etc
  # phase's own ufw gate made sure the restored rules admit ssh).
  elif systemctl cat ufw > /dev/null 2>&1 && systemctl is-active --quiet ufw \
       && ! rr_ufw_gate conf > /dev/null; then
    if [[ "$RR_UFW_FAIL" == ports ]]; then
      echo "services: ufw is active and the ports the pre-restore configuration names could not be"
      echo "     determined (sshd -T); ssh not restarted"
      why="its ports could not be checked against the firewall"
    else
      pw=port
      if [[ "$RR_UFW_BAD" == *" "* ]]; then pw=ports; fi
      echo "services: ufw is active and its rules do not admit $pw $RR_UFW_BAD, which the pre-restore"
      echo "     configuration listens on; ssh not restarted"
      RR_SSH_BLOCKED="$pw $RR_UFW_BAD"
      why="firewall does not admit $pw $RR_UFW_BAD"
    fi
  fi
  if [[ -n "$why" ]]; then
    RR_SSH_REVERT_WHY=$why
    if rr_ssh_unsnap; then
      if systemctl is-active --quiet ssh; then
        echo "services: /etc/ssh left as it runs now (the restored configuration), from $PRE_DIR/hold-ssh/."
      else
        echo "services: /etc/ssh left as the restore wrote it (the restored configuration; sshd is not"
        echo "     running), from $PRE_DIR/hold-ssh/."
      fi
      echo "     The restored configuration stays in effect across a reboot."
    else
      echo "services: could NOT put /etc/ssh back as sshd runs it now; the copy is under $PRE_DIR/hold-ssh/ssh/."
      echo "     Until it is, a reboot or a restart starts sshd on the pre-restore files."
    fi
    rr_ssh_recovery
    return 1
  fi
  if (( keys == 1 )); then
    # They are put back all the same: a mismatch may be what failed the login.
    echo "services: the SSH host keys are back to the fresh host's, so the known_hosts entry"
    echo "     your workstation holds for this host may need refreshing again. Run this on"
    echo "     your workstation (this runner never runs it):"
    rr_known_hosts_cmd
  fi
  echo "services: systemctl restart ssh"
  if ! systemctl restart ssh; then
    echo "services: systemctl restart ssh FAILED"
    RR_SSH_REVERT_WHY="its restart failed"
    rr_ssh_recovery
    return 1
  fi
  echo "services: ssh restarted on its pre-restore configuration"
}

# rr_ssh_snap: before rr_ssh_revert writes, copy /etc/ssh as sshd runs it now
# (the restored configuration) to $PRE_DIR/hold-ssh/ssh (root-only; cp -a
# keeps contents, links, mode, owner and mtime). Status 1 when it cannot.
rr_ssh_snap() {
  local snap="$PRE_DIR/hold-ssh"
  rr_pre_dir hold-ssh || return 1
  rm -rf -- "${snap:?}/ssh" || return 1
  cp -a -- "${ROOT%/}/etc/ssh" "$snap/ssh"
}

# rr_same <a> <b>: 0 when both are regular files with the same contents, or
# both symlinks with the same target.
rr_same() {
  if [[ -L "$1" || -L "$2" ]]; then
    [[ -L "$1" && -L "$2" && "$(readlink -- "$1")" == "$(readlink -- "$2")" ]]
  else
    [[ -f "$1" && -f "$2" ]] && cmp -s -- "$1" "$2"
  fi
}

# rr_ssh_unsnap: put /etc/ssh back exactly as rr_ssh_snap copied it: what is
# not in the copy goes, what is missing or differs comes back from it (a
# directory is made, anything else copied with cp -a), then every entry's
# owner, mode and mtime are set from the copy, deepest first and /etc/ssh
# itself last, so no later change moves a directory's mtime. Status 1 when a
# step failed.
rr_ssh_unsnap() {
  local s="$PRE_DIR/hold-ssh/ssh" d="${ROOT%/}/etc/ssh" p rc=0
  [[ -d "$s" && ! -L "$s" && -d "$d" && ! -L "$d" ]] || return 1
  while IFS= read -r -d '' p; do
    if [[ -e "$s/$p" || -L "$s/$p" ]]; then continue; fi
    rm -rf -- "${d:?}/${p:?}" || rc=1
  done < <(find "$d" -mindepth 1 -depth -printf '%P\0')
  while IFS= read -r -d '' p; do
    if [[ -d "$s/$p" && ! -L "$s/$p" ]]; then
      if [[ -L "$d/$p" || ( -e "$d/$p" && ! -d "$d/$p" ) ]]; then rm -f -- "${d:?}/${p:?}" || rc=1; fi
      if [[ ! -d "$d/$p" ]]; then mkdir -- "$d/$p" || rc=1; fi
    elif ! rr_same "$s/$p" "$d/$p"; then
      if ! { rm -rf -- "${d:?}/${p:?}" && cp -a -- "$s/$p" "$d/$p"; }; then rc=1; fi
    fi
  done < <(find "$s" -mindepth 1 -printf '%P\0')
  while IFS= read -r -d '' p; do
    chown -h --reference="$s/$p" -- "$d/$p" || rc=1
    if [[ ! -L "$s/$p" ]]; then chmod --reference="$s/$p" -- "$d/$p" || rc=1; fi
    touch -h -r "$s/$p" -- "$d/$p" || rc=1
  done < <(find "$s" -depth -printf '%P\0')
  return $rc
}

# rr_ssh_recovery: what the operator can do by hand (from the provider's
# console, or a login still open) when the runner could not put ssh back.
rr_ssh_recovery() {
  echo "services: recovery, by hand (from the provider's console, or a login still open):"
  if (( RR_HOLD_HUP == 1 )); then
    echo "     - what this run did after the session hung up: $PRE_DIR/hold.log"
  fi
  echo "     - compare /etc/ssh with the copies under $BACKUP_ROOT/pre-restore/<run>/etc/etc/ssh/"
  echo "       of the runs whose archive file names $ARC_NAME (the oldest holds the state before"
  echo "       this restore) and put back what refuses your login"
  echo "     - see how sshd treats your login: sshd -T -C user=<you>,host=<your address>,addr=<your address>"
  echo "       (pubkeyauthentication, allowusers/allowgroups, denyusers/denygroups, authorizedkeysfile)"
  if [[ -n "$RR_SSH_BLOCKED" ]]; then
    echo "     - then, only after admitting $RR_SSH_BLOCKED in ufw: sshd -t && systemctl restart ssh"
  else
    echo "     - then: sshd -t && systemctl restart ssh"
  fi
  if [[ " ${RR_SVC_DID[*]} " == *" ufw "* ]]; then
    echo "     - ufw was restarted on the restored rules: if they drop ssh, ufw disable (and fix the"
    echo "       rules before enabling it again)"
  fi
}

# rr_services_hold: after ssh or ufw was restarted on the restored
# configuration, keep this session open until the operator has proved, from
# another terminal, that a NEW login works: not one that rides this session's
# multiplexed connection (connect.sh, check.sh), which proves nothing. Only
# the exact word "ok" ends the hold; anything else, EOF, a hangup (the
# session dropped: very likely the lockout itself), or a Ctrl-C or TERM
# (rr_hold_traps catches all three from the restart on) is "not ok". Then,
# when ssh was restarted, /etc/ssh goes back on its pre-restore configuration
# (rr_ssh_revert); when only ufw was, ssh is left alone and the ufw recovery
# is printed. Either way the phase is incomplete and the run goes on to its
# normal end. A signal caught during the steps skips the question. The
# answer is read in 2-second slices: a trapped signal need not end a read,
# and a terminal behind sudo's own pty need not report end-of-file when the
# ssh session drops, so a caught signal is noticed at the next slice. After a
# hangup the terminal is gone, so the rest of the run's output goes to a
# root-only log, $PRE_DIR/hold.log (named by the recovery steps), and the run
# can still reach its end; after an INT or TERM it stays on the terminal.
rr_services_hold() {
  local what ans="" rc ssh=0 asked=0 when="during the hold" why
  if [[ " ${RR_SVC_DID[*]} " == *" ssh "* ]]; then ssh=1; fi
  if [[ $RR_HOLD_HUP -eq 1 || -n "$RR_HOLD_SIG" ]]; then
    when="before the hold"
  else
    asked=1
    what="$(printf '%s and ' "${RR_SVC_DID[@]}")"
    echo "services: ${what% and } restarted on the restored configuration. Do NOT close this session."
    echo "     Open a NEW login now from another terminal, with its own connection (./connect.sh"
    echo "     and ./check.sh reuse this session's connection and prove nothing):"
    echo "       ssh -o ControlMaster=no -o ControlPath=none <your ssh alias>"
    if (( ssh == 1 )); then
      printf 'services: type ok once that login works (anything else puts ssh back): '
    else
      printf 'services: type ok once that login works: '
    fi
    while :; do
      rc=0
      IFS= read -r -t 2 ans || rc=$?
      if (( rc == 0 )); then break; fi
      # Over 128: the slice timed out (or a signal came). Anything else: end
      # of input or an error.
      if (( rc > 128 && RR_HOLD_HUP == 0 )) && [[ -z "$RR_HOLD_SIG" ]]; then continue; fi
      ans=""
      break
    done
  fi
  if (( RR_HOLD_HUP == 1 )); then
    rr_pre_dir 2> /dev/null || true
    exec >> "$PRE_DIR/hold.log" 2>&1
  fi
  if (( asked == 1 )) && [[ ! -t 0 ]]; then echo; fi
  if [[ "$ans" == ok && $RR_HOLD_HUP -eq 0 && -z "$RR_HOLD_SIG" ]]; then
    rr_run_traps
    echo "services: new login confirmed"
    return 0
  fi
  # From here to the end of the revert a further Ctrl-C, TERM or hangup is
  # ignored, not merely caught (where the output goes is settled above): a
  # Ctrl-C or hangup reaches the whole foreground process group, and the
  # commands the revert runs (cp, sshd, systemctl) inherit an ignored signal
  # but not a trap, so none of them is cut short halfway (rr_unbroken).
  trap '' HUP INT TERM
  if (( RR_HOLD_HUP == 1 )); then
    why="the session hung up $when"
  elif [[ -n "$RR_HOLD_SIG" ]]; then
    why="interrupted ($RR_HOLD_SIG) $when"
  else
    why="no ok"
  fi
  if (( ssh == 0 )); then
    # Only ufw was restarted: /etc/ssh and the running sshd are as they were.
    echo "services: $why; ssh was not restarted, so /etc/ssh is left as it is"
    echo "services: ufw was restarted on the restored rules and stays so. If a new login fails,"
    echo "     they may drop ssh: ufw disable (from the provider's console), then fix the rules"
    echo "     before enabling it again."
    RR_INCOMPLETE="${RR_INCOMPLETE:+$RR_INCOMPLETE, }new login not confirmed, ufw left on the restored rules"
  else
    echo "services: $why; putting ssh back on its pre-restore configuration"
    if rr_ssh_revert; then
      RR_INCOMPLETE="${RR_INCOMPLETE:+$RR_INCOMPLETE, }new login not confirmed, ssh put back"
      # Putting ssh back does nothing about the firewall.
      if [[ " ${RR_SVC_DID[*]} " == *" ufw "* ]]; then
        echo "services: ufw was restarted on the restored rules too, and stays so. If a new login"
        echo "     still fails, they may drop ssh: ufw disable (from the provider's console), then fix"
        echo "     the rules before enabling it again."
      fi
    else
      RR_INCOMPLETE="${RR_INCOMPLETE:+$RR_INCOMPLETE, }new login not confirmed, ssh NOT put back${RR_SSH_REVERT_WHY:+ ($RR_SSH_REVERT_WHY)}"
    fi
  fi
  rr_run_traps
  return 0
}

# rr_services_apply: the steps, then the hold (rr_services_hold) whenever ssh
# or ufw was acted on, whether or not the steps succeeded.
rr_services_apply() {
  local rc=0
  rr_services_steps || rc=1
  if (( ${#RR_SVC_DID[@]} > 0 )); then rr_services_hold || true; fi
  return $rc
}

# rr_services_check: done when every installed unit of the plan is active.
rr_services_check() {
  local u ok=0
  for u in "${RR_SVC_CHECK[@]}"; do
    if ! systemctl is-active --quiet "$u"; then
      echo "services: check: $u is not active" >&2
      ok=1
    fi
  done
  return $ok
}

# rr_services_stays: services has no files to put back; what it started
# stays started.
rr_services_stays() {
  echo "services: nothing to put back: units started or restarted above stay as they are; check them by hand"
}

# rr_services_next: one line per compose project in the archive: the command
# the operator's agent proposes next. Never run here. The wrapper's path is
# its usual one when the archive holds it (the sbin phase restores it there),
# else a placeholder.
rr_services_next() {
  local w='<REMOTE_MAINT_PATH>' p
  if [[ -f "$STAGE/usr/local/sbin/claude-maint" && ! -L "$STAGE/usr/local/sbin/claude-maint" ]]; then
    w=/usr/local/sbin/claude-maint
  fi
  rr_projects_find
  [[ ${#RR_PROJ[@]} -gt 0 ]] || return 0
  echo "services: start each compose project through the wrapper (this runner never does):"
  for p in "${RR_PROJ[@]}"; do echo "next: sudo $w compose-up $p confirm"; done
}

rr_phase_services() {
  rr_run_phase services
  rr_services_next
}

# --- main --------------------------------------------------------------------

rr_main() {
  set -euo pipefail
  umask 077
  local p

  # Order matters: arguments and phase names, then root, then the archive
  # name, then the release. Nothing is written before rr_stage.
  rr_parse_args "$@"
  [[ $EUID -eq 0 ]] || rr_refuse "must run as root (sudo bash restore-runner.sh ...)"
  rr_check_name
  command -v rsync > /dev/null || rr_refuse "rsync is not installed on this host"
  command -v perl > /dev/null || rr_refuse "perl is not installed on this host"
  rr_release_check
  # The apt phase cannot run without the package list: refuse now, before
  # staging, rather than after earlier work (as for os-release).
  if [[ " ${PHASES[*]} " == *" apt "* ]] && ! rr_member_file pkg-selections.txt; then
    rr_refuse "no package list in archive (pkg-selections.txt), which the apt phase needs; name the other phases to run without it"
  fi
  rr_stage

  echo "mode: $MODE; phases: ${PHASES[*]}"
  for p in "${PHASES[@]}"; do
    echo
    echo "== $p"
    "rr_phase_$p"
  done
  echo
  echo "restore run finished. The archive stays at $ARCHIVE."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  rr_main "$@"
fi
