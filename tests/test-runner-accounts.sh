#!/usr/bin/env bash
# Tests for the accounts phase of remote/restore-runner.sh: missing human
# accounts are created from the archived account files (same UID, GID, home,
# shell; the hash set through stdin), existing accounts only gain their
# archived supplementary groups that exist on the host, invalid names never
# reach a tool, and a failed check or apply undoes exactly what the run did.
# Same harness as test-runner-apt.sh: fakeroot, --root and --backup-root in a
# temp dir, stubs first on PATH, answers on stdin. Every run names its phase.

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
CALLS="$STATE/calls.log"
PWIN="$STATE/chpasswd.stdin"
stubs_install "$BIN" "$STATE"
ALL="$T_TMP/all-output.txt"   # every run's stdout+stderr, for the leak check
: > "$ALL"
N=0

# new_env <name> [fx_root flags]: fresh target root R and backup root B, and
# an archive with the account files.
new_env() {
  local name=$1; shift
  E="$T_TMP/$name"
  R="$E/root"
  B="$E/broot"
  fx_root "$R" --accounts "$@"
  ARC="$(fx_archive "$E/a" --accounts)"
}

# rr <answers> <runner args...>: run the runner as (fake) root with a fresh
# calls.log and stdin capture. STUB_* settings come from the caller's
# environment. Sets RC, OUT.
rr() {
  local answers=$1 frs="$E/fakeroot.state"
  local -a fri=()
  shift
  N=$((N + 1))
  OUT="$T_TMP/out.$N.txt"
  : > "$CALLS"
  rm -f "$PWIN"
  if [[ -f "$frs" ]]; then fri=(-i "$frs"); fi
  printf '%b' "$answers" \
    | ROOT="$R" PATH="$BIN:$PATH" fakeroot "${fri[@]}" -s "$frs" -- \
        bash "$RUNNER" --root "$R" --backup-root "$B" "$@" > "$OUT" 2>&1
  RC=$?
  cat "$OUT" >> "$ALL"
}

# acct_calls: the account-tool calls of the last run, one per line.
acct_calls() { grep -E '^(useradd|usermod|chpasswd|groupadd|userdel|groupdel|gpasswd) ' "$CALLS"; }

# snap <tag>: copy the host's account files aside, to compare later.
snap() { cp "$R/etc/passwd" "$E/passwd.$1"; cp "$R/etc/group" "$E/group.$1"; }

# same_as <tag> <label>: the host's account files are byte-identical to <tag>.
same_as() {
  t_eq "$(cat "$R/etc/passwd")" "$(cat "$E/passwd.$1")" "$2: account list identical"
  t_eq "$(cat "$R/etc/group")" "$(cat "$E/group.$1")" "$2: group file identical"
}

# --- preview, answered no ---------------------------------------------------

new_env no
snap before
rr "no\n" "$ARC" accounts
t_eq "$RC" "0" "no: exit 0"
t_grep '^  account \+ bob uid=1001 gid=1001\(bob\)$' "$OUT" "no: preview lists the missing account and its primary group"
t_grep '^  account \+ carol uid=1002 gid=1002\(carol\)$' "$OUT" "no: preview lists the second missing account"
t_grep '^  group \+ bob gid=1001$' "$OUT" "no: preview lists the missing primary group"
t_grep '^  warn: alice exists with uid 1100, archive has 1000$' "$OUT" "no: uid mismatch is a warning"
t_grep '^  account alice \+group sudo$' "$OUT" "no: existing account's group addition previewed"
t_grep '^  account alice \+group docker$' "$OUT" "no: docker addition previewed when the host has docker"
t_grep '^  account bob \+group sudo$' "$OUT" "no: new account's group addition previewed"
t_nogrep 'account [a-z]+ \+group media' "$OUT" "no: a group missing on the host is not offered"
t_grep 'bob \+group media.*no such group' "$OUT" "no: ...but is listed as skipped"
t_nogrep 'account \+ alice' "$OUT" "no: an existing account is never created"
t_grep 'refused: dave: uid 1003 is taken by zed' "$OUT" "no: a taken uid refuses that account"
t_nogrep 'account \+ dave' "$OUT" "no: ...and it is not offered"
t_grep 'refused: .*line 7: invalid account name' "$OUT" "no: invalid account name refused by line"
t_grep 'refused: .*line 5: invalid group name' "$OUT" "no: invalid group name refused by line"
t_nogrep 'oops|-grp' "$OUT" "no: invalid names are not printed"
t_grep 'carol has no password hash in the archive' "$OUT" "no: empty hash noted"
t_nogrep 'nobody|daemon' "$OUT" "no: accounts outside the human range ignored"
t_grep '^accounts: 8 change\(s\)$' "$OUT" "no: change count (warnings, skips, refusals not counted)"
t_grep 'refused: frank: primary gid 4242 has no valid group in the archive' "$OUT" "no: primary gid missing on both sides refused"
t_grep 'accounts: skipped' "$OUT" "no: skipped"
t_eq "$(acct_calls)" "" "no: no account tool called"
same_as before "no"

# --- answered yes, host has docker ------------------------------------------

new_env yes
snap before
rr "yes\n" "$ARC" accounts
t_eq "$RC" "0" "yes: exit 0"
t_grep 'accounts: check ok' "$OUT" "yes: check ok"
t_grep '^accounts: incomplete: 3 account\(s\) not restored' "$OUT" "yes: refusals make the phase incomplete, not done"
t_nogrep '^accounts: done' "$OUT" "yes: ...and it never says done"
want="groupadd -g 1001 bob
useradd -u 1001 -g 1001 -d /home/bob -s /bin/zsh -M bob
chpasswd -e
groupadd -g 1002 carol
useradd -u 1002 -g 1002 -d /home/carol -s /bin/bash -M carol
usermod -aG sudo alice
usermod -aG docker alice
usermod -aG sudo bob
usermod -aG docker bob"
t_eq "$(acct_calls)" "$want" "yes: account tool calls, in order"
t_eq "$(cat "$PWIN")" "bob:$FX_HASH_BOB" "yes: hash went in on stdin as name:hash (bob only)"
t_nogrep 'HASH' "$CALLS" "yes: no hash in any argv"
t_nogrep '^useradd .*(alice|dave)' "$CALLS" "yes: no useradd for existing or refused accounts"
t_nogrep 'oops|-grp' "$CALLS" "yes: invalid names never reach a tool"
t_nogrep '^usermod .*(-u|-s|-p|-g|-l|-d|-L|-U|-e)( |$)' "$CALLS" "yes: no usermod changing uid, shell, password"
t_eq "$(grep -c '^usermod ' "$CALLS" | tr -d ' ')" "4" "yes: usermod only for the four additions"
t_eq "$(grep -cvE '^usermod -aG [a-z]+ [a-z]+$' <(grep '^usermod ' "$CALLS") | tr -d ' ')" "0" \
  "yes: every usermod is -aG <group> <user>"
t_grep '^alice:x:1100:1100::/home/alice:/bin/bash$' "$R/etc/passwd" "yes: existing account unchanged"
t_grep '^bob:x:1001:1001::/home/bob:/bin/zsh$' "$R/etc/passwd" "yes: bob created with archived uid/gid/home/shell"
t_grep '^sudo:x:27:alice,bob$' "$R/etc/group" "yes: sudo memberships added"
t_grep '^docker:x:999:alice,bob$' "$R/etc/group" "yes: docker memberships added"
t_nogrep '^media:' "$R/etc/group" "yes: a group missing on the host is not created"
UNDO="$(ls -d "$B"/pre-restore/*/ | tail -1)accounts.undo"
t_file "$UNDO" "yes: undo record kept"
t_nogrep 'HASH' "$UNDO" "yes: undo record holds no hash"

# --- running again ----------------------------------------------------------

# The first run moved its archive into the backup root: build it again.
ARC="$(fx_archive "$E/a2" --accounts)"
rr "" "$ARC" accounts
t_eq "$RC" "0" "again: exit 0"
t_grep '^accounts: incomplete: 3 account\(s\) not restored' "$OUT" "again: still incomplete, not already done"
t_nogrep 'already done' "$OUT" "again: never already done while refusals remain"
t_grep 'refused: dave: uid 1003 is taken by zed' "$OUT" "again: the refusals still show"
t_nogrep 'apply this phase' "$OUT" "again: no prompt"
t_eq "$(acct_calls)" "" "again: no account tool called"
t_grep 'warn: alice exists with uid 1100' "$OUT" "again: the warning still shows"

# With nothing refused: done, and a re-run is already done.
new_env clean
ARC="$(fx_archive "$E/a" --accounts-clean)"
rr "yes\n" "$ARC" accounts
t_eq "$RC" "0" "clean: exit 0"
t_grep '^accounts: done' "$OUT" "clean: done"
t_nogrep 'refused|incomplete' "$OUT" "clean: nothing refused"
ARC="$(fx_archive "$E/a2" --accounts-clean)"
rr "" "$ARC" accounts
t_grep '^accounts: already done$' "$OUT" "clean again: already done"
t_nogrep 'apply this phase' "$OUT" "clean again: no prompt"
t_eq "$(acct_calls)" "" "clean again: no account tool called"

# --- answered yes, host has no docker group ---------------------------------

new_env nodocker
sed -i '/^docker:/d' "$R/etc/group"
rr "yes\n" "$ARC" accounts
t_eq "$RC" "0" "nodocker: exit 0"
t_nogrep 'account [a-z]+ \+group docker' "$OUT" "nodocker: docker addition not offered"
t_nogrep '^usermod -aG docker' "$CALLS" "nodocker: no usermod -aG docker"
t_grep '^usermod -aG sudo alice$' "$CALLS" "nodocker: other groups still added"
t_nogrep '^docker:' "$R/etc/group" "nodocker: docker group not created"

# --- a failed check undoes exactly this run ---------------------------------

new_env failcheck
snap before
RR_TEST_FAIL_CHECK=accounts rr "yes\n" "$ARC" accounts
t_eq "$RC" "2" "failcheck: exit 2"
t_grep 'accounts: check FAILED; rolling back' "$OUT" "failcheck: says it rolls back"
want="gpasswd -d bob docker
gpasswd -d bob sudo
gpasswd -d alice docker
gpasswd -d alice sudo
userdel carol
groupdel carol
userdel bob
groupdel bob"
t_eq "$(grep -E '^(userdel|groupdel|gpasswd) ' "$CALLS")" "$want" "failcheck: undo calls, newest first"
t_grep 'accounts: undone' "$OUT" "failcheck: reports the undo"
t_nogrep 'the target is as it was' "$OUT" "failcheck: no file-rollback claim"
t_eq "$(grep -E 'accounts: undone|accounts: rolled back' "$OUT" | sed -E 's/^accounts: (undone|rolled back).*/\1/' | tr '\n' ,)" \
  "undone,rolled back," "failcheck: the undo runs before the rollback is reported"
same_as before "failcheck"

# --- a failed apply step undoes what had been done --------------------------

new_env failapply
snap before
STUB_ACCOUNT_FAIL="usermod -aG sudo bob" rr "yes\n" "$ARC" accounts
t_eq "$RC" "2" "failapply: exit 2"
t_grep 'accounts: apply FAILED; rolling back' "$OUT" "failapply: says it rolls back"
t_nogrep '^usermod -aG docker bob' "$CALLS" "failapply: stops at the failed step"
t_nogrep '^gpasswd -d bob sudo' "$CALLS" "failapply: the failed addition is not undone"
t_grep '^gpasswd -d alice docker$' "$CALLS" "failapply: earlier additions undone"
t_grep '^userdel bob$' "$CALLS" "failapply: created account removed"
same_as before "failapply"

# --- userdel's own group removal (USERGROUPS_ENAB) during the undo ----------

# A group this run created and userdel already took: no groupdel for it.
new_env usergroups
snap before
STUB_USERGROUPS=1 RR_TEST_FAIL_CHECK=accounts rr "yes\n" "$ARC" accounts
t_eq "$RC" "2" "usergroups: exit 2"
t_nogrep '^groupdel ' "$CALLS" "usergroups: no groupdel for groups userdel already removed"
same_as before "usergroups"

# A same-named primary group that was on the host before the run: used, not
# created; if userdel takes it during the undo, it is put back (same gid).
new_env pregroup
printf 'bob:x:1001:\n' >> "$R/etc/group"
snap before
STUB_USERGROUPS=1 RR_TEST_FAIL_CHECK=accounts rr "yes\n" "$ARC" accounts
t_eq "$RC" "2" "pregroup: exit 2"
t_nogrep 'group \+ bob' "$OUT" "pregroup: an existing primary group is not created"
t_grep '^  account \+ bob uid=1001 gid=1001\(bob\)$' "$OUT" "pregroup: account still offered, on the same-named group"
t_nogrep '^groupadd -g 1001 bob' <(sed -n '1,/^userdel /p' "$CALLS") "pregroup: apply did not create bob's group"
t_grep '^groupadd -g 1001 bob$' "$CALLS" "pregroup: undo put back the group userdel took"
t_grep 'userdel also removed group bob' "$OUT" "pregroup: says so"
t_eq "$(sort "$R/etc/group")" "$(sort "$E/group.before")" "pregroup: same groups as before (order aside)"
t_eq "$(cat "$R/etc/passwd")" "$(cat "$E/passwd.before")" "pregroup: account list identical"

# --- refusals before any change ---------------------------------------------

new_env nofiles
ARC="$(fx_archive "$E/b")"
rr "yes\n" "$ARC" accounts
t_eq "$RC" "1" "nofiles: an archive without account files refuses the phase (exit 1, nothing written)"
t_grep 'no account files' "$OUT" "nofiles: says why"
t_eq "$(acct_calls)" "" "nofiles: no account tool called"

new_env gidclash
printf 'bob:x:1200:\n' >> "$R/etc/group"
rr "no\n" "$ARC" accounts
t_grep 'refused: bob: primary group bob exists here with gid 1200, archive has 1001' "$OUT" \
  "gidclash: primary group name on another gid refuses the account"
t_nogrep 'account \+ bob' "$OUT" "gidclash: bob not offered"

# The archived primary GID is another group on this host: refused, never
# created in that group (it could be sudo).
new_env gidother
printf 'ops:x:1001:\nops2:x:4242:\n' >> "$R/etc/group"
rr "yes\n" "$ARC" accounts
t_grep 'refused: bob: primary gid 1001 is group ops on this host, archive has bob; not created' "$OUT" \
  "gidother: archive names the gid differently: refused"
t_grep 'refused: frank: primary gid 4242 is group ops2 on this host and has no valid group in the archive' "$OUT" \
  "gidother: archive does not name the gid: refused"
t_nogrep 'account \+ (bob|frank)' "$OUT" "gidother: neither offered"
t_nogrep '^useradd .*(bob|frank)' "$CALLS" "gidother: neither created"
t_nogrep '^usermod -aG [a-z]+ (bob|frank)$' "$CALLS" "gidother: no groups for them either"
t_grep '^useradd -u 1002 -g 1002 .* carol$' "$CALLS" "gidother: the other accounts still created"
t_grep '^accounts: incomplete: 4 account\(s\) not restored' "$OUT" "gidother: counted as not restored"

# A name the host gives to a system account is not the archive's person.
new_env sysname
sed -i 's/^alice:x:1100:1100:/alice:x:33:33:/' "$R/etc/passwd"
rr "yes\n" "$ARC" accounts
t_grep 'refused: alice: on this host it is a system account \(uid 33\); not restored, no groups added' "$OUT" \
  "sysname: refused with the reason"
t_nogrep 'account alice \+group' "$OUT" "sysname: no group additions offered"
t_nogrep '^usermod .*alice' "$CALLS" "sysname: no usermod for it"
t_grep '^alice:x:33:33::/home/alice:/bin/bash$' "$R/etc/passwd" "sysname: account unchanged"

# --- no content leaks -------------------------------------------------------

t_nogrep "$FX_SENTINEL" "$ALL" "no run printed file contents (sentinel)"
# The hashes hold "$", so they are matched as fixed strings.
for h in "$FX_HASH_ALICE" "$FX_HASH_BOB" "$FX_HASH_DAVE"; do
  got=absent
  if grep -qF -- "$h" "$ALL" "$CALLS"; then got=present; fi
  t_eq "$got" "absent" "an archived password hash never appears in output or argv"
done

t_done
