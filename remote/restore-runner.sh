#!/usr/bin/env bash
# Restore a host-backup archive onto this host, phase by phase.
#
#   sudo bash restore-runner.sh [--root DIR] [--backup-root DIR] ARCHIVE [PHASE...]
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
# Exit codes: 0 finished; 1 refused before any write (bad arguments, not root,
# bad archive, other distribution, no os-release); 2 a phase failed its check
# (or its apply) and was rolled back; 130 interrupted (129 on hangup, 143 on
# TERM). The staging tree is removed on every one of these.
#
# --root exists for the tests (every path is written under it); the local
# script never passes it. The file is sourceable: rr_main runs only when it is
# executed.
#
# Engine contract for phases (see rr_run_phase): a phase rr_phase_<name> that
# restores files from the staging tree calls `rr_run_phase <name>`, which uses
# these hooks when they are defined:
#
#   rr_<name>_list      required: print NUL-separated paths relative to $STAGE
#   rr_<name>_preview   extra preview lines; add their count to PREVIEW_COUNT
#   rr_<name>_precheck  validate staged files; nonzero = exit 2, nothing written
#   rr_<name>_apply     extra writes after the rsync apply; must record what it
#                       overwrites/creates in $PRE_DIR so rr_rollback undoes it
#   rr_<name>_check     the done check; nonzero = rollback + exit 2
#   rr_<name>_after     post-apply actions, run only once the check passed
#
# Hooks are called as conditions, so errexit does not apply inside them: they
# must return nonzero themselves on failure. The current list is in $RR_LIST.

RR_PHASES=(apt accounts sbin etc home root cron projects services)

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

rr_usage() {
  echo "usage: restore-runner.sh [--root DIR] [--backup-root DIR] YYYYMMDD-HHMMSS.tar.gz [phase ...]" >&2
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
  tar -tzf "$ARCHIVE" > /dev/null 2>&1 || rr_refuse "archive is not a readable tar.gz: $ARCHIVE"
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

# rr_release_check: compare the archive's os-release with the host's. Reads
# the archive as a stream, so a refusal here has written nothing. Like
# os-release(5), etc/os-release wins and usr/lib/os-release is the fallback.
rr_release_check() {
  local arc_txt host_txt
  arc_txt="$(tar -xzOf "$ARCHIVE" etc/os-release 2> /dev/null || true)"
  if [[ -z "$arc_txt" ]]; then
    arc_txt="$(tar -xzOf "$ARCHIVE" usr/lib/os-release 2> /dev/null || true)"
  fi
  if [[ -z "$arc_txt" ]]; then
    if tar -tvzf "$ARCHIVE" etc/os-release 2> /dev/null | grep -q -- ' -> '; then
      rr_refuse "etc/os-release in the archive is a symlink and its target is not in the archive; cannot tell which release the archive came from"
    fi
    rr_refuse "the archive has no etc/os-release; cannot tell which release it came from"
  fi
  host_txt="$(cat "$ROOT/etc/os-release" 2> /dev/null || cat "$ROOT/usr/lib/os-release" 2> /dev/null || true)"
  [[ -n "$host_txt" ]] || rr_refuse "this host has no os-release"

  OLD_ID="$(rr_os_field ID "$arc_txt")"
  NEW_ID="$(rr_os_field ID "$host_txt")"
  OLD_CODENAME="$(rr_os_field VERSION_CODENAME "$arc_txt")"
  NEW_CODENAME="$(rr_os_field VERSION_CODENAME "$host_txt")"
  [[ -n "$OLD_ID" ]] || rr_refuse "the archive's os-release has no ID"
  [[ -n "$NEW_ID" ]] || rr_refuse "this host's os-release has no ID"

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

# rr_stage: move the archive into BACKUP_ROOT/host/ (0700 dir, 0600 file, the
# same place host-backup writes) and extract it into $STAGE (0700). The first
# write of the run; everything before it only reads.
rr_stage() {
  local dest="$BACKUP_ROOT/host/$ARC_NAME"
  mkdir -p "$BACKUP_ROOT/host" "$BACKUP_ROOT/restore"   # umask 077: new dirs are 0700
  trap rr_cleanup EXIT
  trap rr_interrupted INT
  # A dropped ssh session arrives as HUP.
  trap 'exit 129' HUP
  trap 'exit 143' TERM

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

# rr_preview <phase> <list0> <src> <dst>: itemized changes (paths and change
# flags only) of copying the listed paths from src to dst. Sets PREVIEW_COUNT.
# -O: directory times are not restored, so a later write into a directory
# (the key merge) does not make the next run see a change.
rr_preview() {
  local phase=$1 list=$2 src=$3 dst=$4 rel out
  rel="$(rr_rel "$dst")" || return 1
  out="$(mktemp "$WORK/$phase.preview.XXXXXX")"
  rsync -a -n -O --checksum --from0 --files-from="$list" \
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

# rr_apply <phase> <list0> <src> <dst>: copy for real. Overwritten files go to
# $PRE_DIR/<phase>/ (ROOT-relative); the itemized log is appended to
# $PRE_DIR/<phase>.log. A path must be written by at most one rr_apply per
# phase, or its first backup is lost.
rr_apply() {
  local phase=$1 list=$2 src=$3 dst=$4 rel
  rel="$(rr_rel "$dst")" || return 1
  mkdir -p -- "$PRE_DIR/$phase" || return 1
  rr_snapshot "$list" "$rel" >> "$PRE_DIR/$phase.meta"
  rsync -a -O --checksum --from0 --files-from="$list" \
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

# rr_rollback <phase>: undo the phase: delete what it created, put back what
# it overwrote, then restore the attributes it changed.
rr_rollback() {
  local phase=$1 base="${ROOT%/}" log="$PRE_DIR/$phase.log" bak="$PRE_DIR/$phase"
  local meta="$PRE_DIR/$phase.meta" rec p t i m u g mtime rc=0
  local -a files=() dirs=() mp=() mm=() mu=() mg=() mt=()

  if [[ -f "$log" ]]; then
    while IFS= read -r -d '' rec; do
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
  if ! "rr_${phase}_list" > "$RR_LIST"; then
    echo "$phase: could not list the archive's paths; nothing written" >&2
    exit 2
  fi

  PREVIEW_COUNT=0
  if [[ -s "$RR_LIST" ]] && ! rr_preview "$phase" "$RR_LIST" "$STAGE" "$ROOT"; then
    echo "$phase: preview failed; nothing written" >&2
    exit 2
  fi
  if rr_has_hook "$phase" preview && ! "rr_${phase}_preview"; then
    echo "$phase: preview failed; nothing written" >&2
    exit 2
  fi
  if (( PREVIEW_COUNT == 0 )); then
    echo "$phase: already done"
    return 0
  fi
  echo "$phase: $PREVIEW_COUNT change(s)"
  if ! rr_confirm "$phase"; then
    echo "$phase: skipped"
    return 0
  fi

  if rr_has_hook "$phase" precheck && ! "rr_${phase}_precheck"; then
    echo "$phase: the staged files failed their check; nothing written" >&2
    exit 2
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
  if (( rc != 0 )); then
    if (( rc == 1 )); then echo "$phase: apply FAILED; rolling back" >&2
    else echo "$phase: check FAILED; rolling back" >&2; fi
    if rr_rollback "$phase"; then
      echo "$phase: rolled back; the target is as it was before this phase" >&2
    else
      echo "$phase: rollback INCOMPLETE; compare by hand against $PRE_DIR/$phase/" >&2
    fi
    echo "stopping: later phases were not offered" >&2
    exit 2
  fi
  echo "$phase: check ok"

  if rr_has_hook "$phase" after && ! "rr_${phase}_after"; then
    echo "$phase: a post-apply step failed (the files stay applied); stopping" >&2
    exit 2
  fi
  echo "$phase: done (overwritten files kept under $PRE_DIR/$phase/)"
}

# rr_is_pkg_owned <host-abs-path>: 0 when the HOST's dpkg database lists the
# path as a package's file or conffile. The path has no ROOT prefix: it is
# what dpkg knows it as. Files the operator created are not package-owned.
rr_is_pkg_owned() {
  if dpkg-query -S "$1" > /dev/null 2>&1; then return 0; fi
  dpkg-query -W -f='${Conffiles}\n' 2> /dev/null \
    | RR_P="$1" awk '$1 == ENVIRON["RR_P"] { found = 1 } END { exit !found }'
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
            (cd "$STAGE" && find home -mindepth 1 -maxdepth 1 -type d -print0 | sort -z)
          fi ;;
    root) if [[ -d "$STAGE/root" && ! -L "$STAGE/root" ]]; then printf 'root\0'; fi ;;
  esac
  return 0
}

# rr_keys_refusal <home>: sets RR_REFUSED to the first of the home, its .ssh
# and its login-keys file that is a symlink (or not the expected type) on the
# target, or "" when none is. The merge never follows such a path.
rr_keys_refusal() {
  local h=$1 b="${ROOT%/}"
  RR_REFUSED="" RR_REFUSED_WHY=""
  local -a paths=("$h" "$h/.ssh" "$h/.ssh/authorized_keys")
  local p
  for p in "${paths[@]}"; do
    if [[ -L "$b/$p" ]]; then RR_REFUSED=$p; RR_REFUSED_WHY="is a symlink"; return 0; fi
  done
  if [[ -e "$b/$h/.ssh" && ! -d "$b/$h/.ssh" ]]; then
    RR_REFUSED="$h/.ssh"; RR_REFUSED_WHY="is not a directory"
  elif [[ -e "$b/$h/.ssh/authorized_keys" && ! -f "$b/$h/.ssh/authorized_keys" ]]; then
    RR_REFUSED="$h/.ssh/authorized_keys"; RR_REFUSED_WHY="is not a regular file"
  fi
  return 0
}

# rr_account_list <top> <phase>: every path under <top> except login-keys
# files (merged instead, see rr_merge_keys) and anything below an account
# home or .ssh that is a symlink on the target (never written through).
rr_account_list() {
  local top=$1 phase=$2 h p s
  local -a skip=()
  [[ -d "$STAGE/$top" ]] || return 0
  while IFS= read -r -d '' h; do
    rr_keys_refusal "$h"
    if [[ "$RR_REFUSED" == "$h" || "$RR_REFUSED" == "$h/.ssh" ]]; then skip+=("$RR_REFUSED"); fi
  done < <(rr_key_accounts "$phase")

  if [[ ${#skip[@]} -eq 0 ]]; then
    (cd "$STAGE" && find "$top" -path '*/.ssh/authorized_keys' -prune -o -print0)
    return 0
  fi
  while IFS= read -r -d '' p; do
    for s in "${skip[@]}"; do
      if [[ "$p" == "$s" || "$p" == "$s"/* ]]; then continue 2; fi
    done
    printf '%s\0' "$p"
  done < <(cd "$STAGE" && find "$top" -path '*/.ssh/authorized_keys' -prune -o -print0)
}

# --- login-key merge ---------------------------------------------------------

# rr_new_keys <host-file|/dev/null> <staged-file> <summary|lines>: archived key
# lines whose key is not already on the host (compared by key body; blank and
# comment lines skipped). "summary" prints "type<TAB>comment" per key, never
# the body; "lines" prints the lines to append.
rr_new_keys() {
  awk -v mode="$3" '
    # The type is found by its exact OpenSSH name followed by a base64 body
    # (always "AAAA..."), not by a prefix: a quoted option such as
    # command="exec ssh-agent" holds tokens that look like a type, and taking
    # one would print the real body as the "comment". With no match, the
    # summary is "?" and nothing from the line.
    function parse(s,   n, f, i) {
      ktype = "?"; kbody = s; kcomment = ""
      n = split(s, f, /[ \t]+/)
      for (i = 1; i < n; i++) {
        if (f[i] ~ /^((ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521))(-cert-v01@openssh\.com)?|sk-(ssh-ed25519|ecdsa-sha2-nistp256)(@openssh\.com|-cert-v01@openssh\.com))$/ \
            && f[i + 1] ~ /^AAAA/) {
          ktype = f[i]; kbody = f[i + 1]
          for (i += 2; i <= n; i++) kcomment = kcomment (kcomment == "" ? "" : " ") f[i]
          return
        }
      }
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

# rr_merge_keys <phase> <preview|apply>: login keys are merged, never
# replaced: archived keys missing on the host are appended; host lines are
# never removed or reordered. Preview lists "key + <account> <type> <comment>"
# and adds to PREVIEW_COUNT. Apply backs the file up into $PRE_DIR and logs a
# created file, so rr_rollback covers the merge too.
rr_merge_keys() {
  local phase=$1 mode=$2 b="${ROOT%/}" h acct src dst sshdir hostf new owner ktype kcomment
  while IFS= read -r -d '' h; do
    acct="${h##*/}"
    rr_keys_refusal "$h"
    if [[ -n "$RR_REFUSED" ]]; then
      if [[ "$mode" == preview ]]; then
        echo "  refused: $RR_REFUSED $RR_REFUSED_WHY; left untouched, keys for $acct not merged"
      fi
      continue
    fi
    src="$STAGE/$h/.ssh/authorized_keys"
    [[ -f "$src" && ! -L "$src" ]] || continue
    sshdir="$b/$h/.ssh"
    dst="$sshdir/authorized_keys"
    hostf=/dev/null
    if [[ -f "$dst" ]]; then hostf="$dst"; fi

    if [[ "$mode" == preview ]]; then
      while IFS=$'\t' read -r ktype kcomment; do
        echo "  key + $acct $ktype${kcomment:+ $kcomment}"
        PREVIEW_COUNT=$((PREVIEW_COUNT + 1))
      done < <(rr_new_keys "$hostf" "$src" summary)
      continue
    fi

    new="$(rr_new_keys "$hostf" "$src" lines)" || return 1
    [[ -n "$new" ]] || continue
    owner="$(stat -c '%u:%g' -- "$b/$h")" || return 1
    if [[ ! -d "$sshdir" ]]; then
      mkdir -m 700 -- "$sshdir" || return 1
      printf 'cd+++++++++ %s/\n' "$(rr_log_name "$h/.ssh")" >> "$PRE_DIR/$phase.log"
    fi
    if [[ -e "$dst" ]]; then
      mkdir -p -- "$PRE_DIR/$phase/$h/.ssh" || return 1
      cp -a -- "$dst" "$PRE_DIR/$phase/$h/.ssh/" || return 1
      if [[ -s "$dst" && -n "$(tail -c 1 -- "$dst")" ]]; then echo >> "$dst"; fi
    else
      : > "$dst" || return 1
      printf '>f+++++++++ %s\n' "$(rr_log_name "$h/.ssh/authorized_keys")" >> "$PRE_DIR/$phase.log"
    fi
    printf '%s\n' "$new" >> "$dst" || return 1
    chown -- "$owner" "$sshdir" "$dst" || return 1
    chmod 700 -- "$sshdir" || return 1
    chmod 600 -- "$dst" || return 1
    echo "  keys: $acct +$(printf '%s\n' "$new" | wc -l)"
  done < <(rr_key_accounts "$phase")
  return 0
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

rr_home_list() { rr_account_list home home; }
rr_home_preview() { rr_merge_keys home preview; }
rr_home_apply() { rr_merge_keys home apply; }
rr_phase_home() { rr_run_phase home; }

rr_root_list() { rr_account_list root root; }
rr_root_preview() { rr_merge_keys root preview; }
rr_root_apply() { rr_merge_keys root apply; }
rr_phase_root() { rr_run_phase root; }

rr_cron_list() { rr_find_list var/spool/cron; }
rr_phase_cron() { rr_run_phase cron; }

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
  rr_stage

  echo "mode: $MODE; phases: ${PHASES[*]}"
  for p in "${PHASES[@]}"; do
    echo
    echo "== $p"
    if declare -F "rr_phase_$p" > /dev/null; then
      "rr_phase_$p"
    else
      echo "$p: not implemented yet (skipped)"
    fi
  done
  echo
  echo "restore run finished. The archive stays at $ARCHIVE."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  rr_main "$@"
fi
