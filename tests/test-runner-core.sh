#!/usr/bin/env bash
# Tests for remote/restore-runner.sh: setup, the phase engine, and the sbin,
# home, root and cron phases. The runner runs under fakeroot with --root and
# --backup-root pointing into a temp dir and the stubs first on PATH; answers
# come on stdin. Every test names its phases explicitly, so later tasks that
# implement more phases never change what these tests exercise.

set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=tests/lib.sh
source tests/lib.sh
# shellcheck source=tests/fixture.sh
source tests/fixture.sh
# shellcheck source=tests/stubs.sh
source tests/stubs.sh

RUNNER="$PWD/remote/restore-runner.sh"
BIN="$T_TMP/bin"
STATE="$T_TMP/state"
stubs_install "$BIN" "$STATE"
ALL="$T_TMP/all-output.txt"   # every run's stdout+stderr, for the leak check
: > "$ALL"
STEM="${FX_NAME%.tar.gz}"
N=0

# new_env <name> [fx_root flags]: fresh target root R and backup root B.
new_env() {
  local name=$1; shift
  E="$T_TMP/$name"
  R="$E/root"
  B="$E/broot"
  fx_root "$R" "$@"
}

# rr <answers> <runner args...>: run the runner as (fake) root. <answers> is a
# printf %b string fed on stdin ("" = EOF at the first prompt). Sets RC, OUT.
rr() {
  local answers=$1; shift
  N=$((N + 1))
  OUT="$T_TMP/out.$N.txt"
  printf '%b' "$answers" \
    | ROOT="$R" PATH="$BIN:$PATH" fakeroot -- bash "$RUNNER" --root "$R" --backup-root "$B" "$@" > "$OUT" 2>&1
  RC=$?
  cat "$OUT" >> "$ALL"
}

# tree_state <dir>: every entry's path, type, mode, size, mtime and link
# target, plus a checksum of every regular file.
tree_state() {
  (
    cd "$1" || exit 1
    find . -printf '%P|%y|%m|%s|%T@|%l\n' | LC_ALL=C sort
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
  )
}

pre_dir() { ls -d "$B"/pre-restore/*/ 2>/dev/null | tail -1; }

# --- sourcing --------------------------------------------------------------

got="$( source "$RUNNER"; rr_parse_args 20261201-030405.tar.gz; echo "${PHASES[*]}" )"
t_eq "$got" "apt accounts sbin etc home root cron projects services" "no phases named: all nine, in order"
got="$( source "$RUNNER"; rr_parse_args 20261201-030405.tar.gz cron apt home; echo "${PHASES[*]}" )"
t_eq "$got" "apt home cron" "named phases run in table order"
got="$( source "$RUNNER"; declare -F rr_main >/dev/null && echo defined )"
t_eq "$got" "defined" "sourcing defines functions and does not run rr_main"

printf '/etc/fail2ban/jail.conf\n' > "$T_TMP/owned.txt"
got="$(
  export PATH="$BIN:$PATH" STUB_OWNED="$T_TMP/owned.txt"
  source "$RUNNER"
  if rr_is_pkg_owned /etc/fail2ban/jail.conf; then echo -n owned; fi
  if ! rr_is_pkg_owned /etc/fail2ban/jail.local; then echo -n ,free; fi
)"
t_eq "$got" "owned,free" "rr_is_pkg_owned: owned path yes, operator file no"

# --- refusals before any write ---------------------------------------------

new_env refuse
ARC="$(fx_archive "$E/a")"

# refused <label>: exit 1, nothing under the backup root, archive untouched.
refused() {
  t_eq "$RC" "1" "$1: exit 1"
  t_nofile "$B/restore" "$1: no staging dir"
  t_nofile "$B" "$1: backup root not even created"
}

if [[ $EUID -ne 0 ]]; then
  N=$((N + 1)); OUT="$T_TMP/out.$N.txt"
  ROOT="$R" PATH="$BIN:$PATH" bash "$RUNNER" --root "$R" --backup-root "$B" "$ARC" home < /dev/null > "$OUT" 2>&1
  RC=$?; cat "$OUT" >> "$ALL"
  refused "not root"
  t_grep 'root' "$OUT" "not root: says why"
  t_file "$ARC" "not root: archive left in place"
else
  echo "skip: not-root refusal (tests are running as root)"
fi

cp "$ARC" "$E/backup.tar.gz"
rr "" "$E/backup.tar.gz" home
refused "bad archive name"
t_grep 'archive name' "$OUT" "bad archive name: says why"

rr "" "$ARC" home home
refused "phase named twice"
t_grep "twice" "$OUT" "phase named twice: says why"

rr "" "$ARC" homes
refused "unknown phase"
t_grep "unknown phase 'homes'" "$OUT" "unknown phase: says why"

ARC_U="$(fx_archive "$E/u" --id ubuntu)"
rr "" "$ARC_U" home
refused "other distribution"
t_grep 'other distribution' "$OUT" "other distribution: says why"
t_file "$ARC_U" "other distribution: archive left in place"

ARC_N="$(fx_archive "$E/n" --no-os-release)"
rr "" "$ARC_N" home
refused "no os-release"
t_grep 'os-release' "$OUT" "no os-release: says why"

# A real Debian host archives etc/os-release as a symlink into usr/lib, which
# host-backup does not include: refuse with that reason, not a crash.
ARC_S="$(fx_archive "$E/s" --os-release-symlink)"
rr "" "$ARC_S" home
refused "os-release symlink"
t_grep 'symlink' "$OUT" "os-release symlink: says why"

# With usr/lib/os-release present too, the release is read from there.
new_env usrlib
ARC="$(fx_archive "$E/a" --os-release-symlink --usr-lib-os-release)"
rr "" "$ARC" cron
t_eq "$RC" "0" "os-release via usr/lib: accepted"

# --- staging + home with yes -----------------------------------------------

new_env home
# bob's host keys file and carol's whole .ssh are symlinks to elsewhere: the
# merge must refuse both and leave them, and their targets, untouched.
mkdir -p "$E/outside-carol-ssh"
echo "carol outside" > "$E/outside-carol-ssh/untouched"
echo "bob outside" > "$E/outside-bob-keys"
ln -s "$E/outside-bob-keys" "$R/home/bob/.ssh/authorized_keys"
ln -s "$E/outside-carol-ssh" "$R/home/carol/.ssh"
outside_before="$(tree_state "$E/outside-carol-ssh"; sha256sum < "$E/outside-bob-keys")"

ARC="$(fx_archive "$E/a")"
rr "yes\n" "$ARC" home
t_eq "$RC" "0" "home: exit 0"
t_file "$B/host/$FX_NAME" "staging: archive moved into host/"
t_eq "$(stat -c %a "$B/host/$FX_NAME" 2>/dev/null)" "600" "staging: archive mode 600"
t_eq "$(stat -c %a "$B/host" 2>/dev/null)" "700" "staging: host/ mode 700"
t_nofile "$ARC" "staging: original archive removed"
t_nofile "$B/restore/$STEM" "staging: staging tree removed after a normal run"
PRE="$(pre_dir)"

t_grep 'host only' "$R/home/alice/host-only.txt" "home: host-only file survives"
t_grep 'notes v2' "$R/home/alice/notes.txt" "home: differing file overwritten"
t_grep 'notes v1' "${PRE}home/home/alice/notes.txt" "home: old version kept in PRE_DIR/home/"
t_file "$R/home/alice/a b" "home: 'a b' restored"
t_file "$R/home/alice/-x" "home: '-x' restored"
t_file "$R/home/alice/nl"$'\n'"name" "home: newline name restored"
t_file "$R/home/alice/.ssh/config" "home: other .ssh files restored"
t_file "$R/home/bob/bob.txt" "home: second account restored"
t_grep '^ *[>c]f\+{9} home/alice/' "$OUT" "home: preview shows itemized paths"

KEYS="$R/home/alice/.ssh/authorized_keys"
t_eq "$(grep -c HOSTONLY "$KEYS")" "1" "keys: host-only key kept"
t_eq "$(grep -c SHARED "$KEYS")" "1" "keys: shared key not duplicated"
t_eq "$(grep -c ARCHONLY "$KEYS")" "1" "keys: archive-only key appended once"
t_eq "$(grep -c 'OPTS' "$KEYS")" "1" "keys: key with options appended"
t_eq "$(sed -n 1p "$KEYS" | grep -c SHARED)" "1" "keys: existing lines keep their order"
t_nogrep '^#' "$KEYS" "keys: archived comment lines not appended"
t_eq "$(stat -c %a "$KEYS")" "600" "keys: file mode 600"
t_eq "$(stat -c %a "$R/home/alice/.ssh")" "700" "keys: .ssh mode 700"
t_grep '^ *key \+ alice ssh-ed25519 alice@oldbox$' "$OUT" "keys: preview shows account, type, comment"
t_grep '^ *key \+ alice ssh-rsa deploy key$' "$OUT" "keys: preview skips the options prefix"
t_eq "$(grep -c AGENTOPT "$KEYS")" "1" "keys: key whose option holds an ssh- token appended once"
t_grep '^ *key \+ alice ssh-ed25519 alice@agent$' "$OUT" "keys: an ssh- token inside an option is not taken as the type"
t_nogrep 'key \+ alice ssh-ed25519 alice@laptop' "$OUT" "keys: shared key not previewed"
t_nogrep 'AAAA' "$OUT" "keys: preview shows no key body"

t_eq "$(readlink "$R/home/bob/.ssh/authorized_keys")" "$E/outside-bob-keys" "symlinked keys file: still the same symlink"
t_eq "$(readlink "$R/home/carol/.ssh")" "$E/outside-carol-ssh" "symlinked .ssh: still the same symlink"
t_eq "$(tree_state "$E/outside-carol-ssh"; sha256sum < "$E/outside-bob-keys")" "$outside_before" \
  "symlink targets untouched"
t_grep 'refused: home/bob/\.ssh/authorized_keys is a symlink' "$OUT" "symlinked keys file: refused and listed"
t_grep 'refused: home/carol/\.ssh is a symlink' "$OUT" "symlinked .ssh: refused and listed"

# Running home again: nothing to change, so no prompt and no stdin read.
ARC="$(fx_archive "$E/a2")"
N=$((N + 1)); OUT="$T_TMP/out.$N.txt"
printf 'yes\n' > "$E/answers"
{
  ROOT="$R" PATH="$BIN:$PATH" fakeroot -- bash "$RUNNER" --root "$R" --backup-root "$B" "$ARC" home > "$OUT" 2>&1
  RC=$?
  cat > "$E/leftover"
} < "$E/answers"
cat "$OUT" >> "$ALL"
t_eq "$RC" "0" "home again: exit 0"
t_grep 'home: already done' "$OUT" "home again: already done"
t_nogrep 'apply this phase' "$OUT" "home again: no prompt"
t_eq "$(cat "$E/leftover")" "yes" "home again: stdin not read"
t_eq "$(grep -c ARCHONLY "$KEYS")" "1" "keys again: nothing appended"

# --- answering no ----------------------------------------------------------

new_env no
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a")"
rr "no\n" "$ARC" home
t_eq "$RC" "0" "no: exit 0"
t_grep 'home: skipped' "$OUT" "no: phase skipped"
t_eq "$(tree_state "$R")" "$before" "no: target unchanged"
t_nofile "$B/restore/$STEM" "no: staging tree removed"
ARC="$(fx_archive "$E/a2")"
rr "" "$ARC" home
t_grep 'home: skipped' "$OUT" "EOF: phase skipped"
t_eq "$(tree_state "$R")" "$before" "EOF: target unchanged"

# --- root and cron, named out of order --------------------------------------

new_env rc
ARC="$(fx_archive "$E/a")"
rr "yes\nyes\n" "$ARC" cron root
t_eq "$RC" "0" "root+cron: exit 0"
t_eq "$(grep -n -E '^== (root|cron)' "$OUT" | cut -d: -f2 | tr '\n' ' ')" "== root == cron " \
  "root+cron: run in table order"
t_grep 'old' "$R/root/.bashrc" "root: file restored"
t_eq "$(grep -c ROOT- "$R/root/.ssh/authorized_keys" 2>/dev/null)" "1" "root: archived key merged into a new file"
t_eq "$(stat -c %a "$R/root/.ssh/authorized_keys" 2>/dev/null)" "600" "root: new keys file mode 600"
t_grep '^ *key \+ root ssh-ed25519 root@oldbox$' "$OUT" "root: key preview"
t_file "$R/var/spool/cron/crontabs/alice" "cron: crontab restored"

# --- cross-release banner ---------------------------------------------------

new_env cross --codename forky
ARC="$(fx_archive "$E/a" --codename trixie)"
rr "" "$ARC" cron
t_eq "$RC" "0" "cross: exit 0"
t_grep 'CROSS-RELEASE.*trixie.*forky' "$OUT" "cross: banner names both releases"

# --- sbin, and rollback of a failing check -----------------------------------

new_env sbin
ARC="$(fx_archive "$E/a")"
rr "yes\n" "$ARC" sbin
t_eq "$RC" "0" "sbin: exit 0"
t_grep 'sbin: check ok' "$OUT" "sbin: check passes"
t_grep 'tool v2' "$R/usr/local/sbin/hk-tool" "sbin: wrapper restored"
t_file "$R/usr/local/sbin/host-only" "sbin: host-only file survives"

new_env rollback
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a")"
N=$((N + 1)); OUT="$T_TMP/out.$N.txt"
printf 'yes\n' | RR_TEST_FAIL_CHECK=sbin ROOT="$R" PATH="$BIN:$PATH" \
  fakeroot -- bash "$RUNNER" --root "$R" --backup-root "$B" "$ARC" sbin > "$OUT" 2>&1
RC=$?; cat "$OUT" >> "$ALL"
PRE="$(pre_dir)"
t_eq "$RC" "2" "rollback: exit 2"
t_grep 'hk-new' "${PRE}sbin.log" "rollback: the apply really happened"
t_grep 'rolled back' "$OUT" "rollback: says so"
t_eq "$(tree_state "$R")" "$before" "rollback: target identical to before the phase"
t_nofile "$B/restore/$STEM" "rollback: staging tree removed"

# --- interrupt or hangup at the first prompt -----------------------------------

# signal_test <SIGNAL> <expected exit>: start the runner with stdin from a
# FIFO, wait for its first prompt, send the signal to the runner itself (not
# the fakeroot wrapper), and check the exit code and that staging is gone.
signal_test() {
  local sig=$1 want=$2 bg
  new_env "sig-$sig"
  ARC="$(fx_archive "$E/a")"
  mkfifo "$E/fifo"
  exec 3<> "$E/fifo"   # a writer that never writes: the runner blocks at its prompt
  # Job control gives the background job default signal handling; without it a
  # non-interactive shell starts it with SIGINT ignored.
  set -m
  ROOT="$R" PATH="$BIN:$PATH" fakeroot -- bash -c 'echo $$ > "$0"; exec bash "$@"' "$E/pid" \
    "$RUNNER" --root "$R" --backup-root "$B" "$ARC" home < "$E/fifo" > "$E/out" 2>&1 &
  bg=$!
  set +m
  for _ in $(seq 1 100); do
    grep -q 'apply this phase' "$E/out" 2>/dev/null && break
    sleep 0.1
  done
  t_grep 'apply this phase' "$E/out" "$sig: runner reached its first prompt"
  t_file "$B/restore/$STEM" "$sig: staging tree exists while waiting"
  kill "-$sig" "$(cat "$E/pid")" 2>/dev/null
  for _ in $(seq 1 100); do kill -0 "$bg" 2>/dev/null || break; sleep 0.1; done
  kill -KILL "$(cat "$E/pid")" 2>/dev/null   # only if it hung
  wait "$bg"; RC=$?
  exec 3>&-
  cat "$E/out" >> "$ALL"
  t_eq "$RC" "$want" "$sig: exit $want"
  t_nofile "$B/restore/$STEM" "$sig: staging tree removed"
}

signal_test INT 130
# A dropped ssh session sends HUP: the staged secrets must go then too.
signal_test HUP 129

# --- no content leaks -------------------------------------------------------

t_nogrep "$FX_SENTINEL" "$ALL" "no run printed file contents or key bodies"

t_done
