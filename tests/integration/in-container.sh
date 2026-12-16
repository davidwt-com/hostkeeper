#!/usr/bin/env bash
# The container side of tests/integration/run.sh: runs remote/restore-runner.sh
# as REAL root on a real Debian userland, to prove what the fakeroot and stub
# tests cannot: real account tools, ownership by name, modes, sshd -t, the
# sudoers check, dpkg's file database and a real apt install.
#
#   bash /repo/tests/integration/in-container.sh CASE
#
# CASE is one of: ufw main sudoers-bad sshd-bad apt projects cross. Each runs
# in a fresh container (run.sh starts one per case), because the runner
# writes to this container's live / (no --root): the account tools act on the
# live /etc whatever --root says, and the container is thrown away after.
#
# Every command is the real one except two stubs from tests/stubs.sh, put
# first on PATH: docker (no docker daemon in here, and the host's socket is
# never mounted) and systemctl (no systemd PID 1 in a container, so
# daemon-reload and enable would fail for reasons that are not the runner's).
# The services phase is not run: with systemctl, ss, ufw and the ssh restart
# all stubbed, there is nothing real left for it to prove.
#
# Answers go to the runner on stdin; one phase per run (or phases that all
# have changes), since a phase with nothing to do reads no answer.

set -uo pipefail

# This script rewrites the live /etc, /home and /root. It runs only where
# run.sh puts it: as root, in a container, with run.sh's marker set.
if [[ "${HK_IT_CONTAINER:-}" != 1 || $EUID -ne 0 ]] \
   || [[ ! -f /.dockerenv && ! -f /run/.containerenv ]]; then
  echo "in-container.sh: refusing: runs only as root inside the throwaway container run.sh starts" >&2
  exit 1
fi
CASE=${1:-}
[[ -n "$CASE" ]] || { echo "usage: in-container.sh CASE" >&2; exit 1; }

cd /repo || exit 1
# shellcheck source=tests/lib.sh
source tests/lib.sh
# shellcheck source=tests/fixture.sh
source tests/fixture.sh
# shellcheck source=tests/stubs.sh
source tests/stubs.sh

RUNNER=/repo/remote/restore-runner.sh
B=/var/backups/hostkeeper
STORED="$B/host/$FX_NAME"     # where the runner moves the archive
ALL="$T_TMP/all-output.txt"   # every run's output, for the leak check
: > "$ALL"
N=0

# Only the docker and systemctl stubs go on PATH.
stubs_install "$T_TMP/stubs" "$T_TMP/state"
BIN="$T_TMP/bin"
mkdir -p "$BIN"
for n in docker systemctl; do ln -s "$T_TMP/stubs/.hk-stub" "$BIN/$n"; done

# rr <answers> <runner args...>: run the runner as root. Sets RC and OUT; a
# re-run names the archive where the runner moved it (ARC).
rr() {
  local answers=$1
  shift
  N=$((N + 1))
  OUT="$T_TMP/out.$N.txt"
  printf '%b' "$answers" | PATH="$BIN:$PATH" bash "$RUNNER" "$@" > "$OUT" 2>&1
  RC=$?
  cat "$OUT" >> "$ALL"
  if [[ -n "${HK_IT_VERBOSE:-}" ]]; then sed "s/^/    [run $N] /" "$OUT"; fi
  if [[ -f "$STORED" ]]; then ARC=$STORED; fi
}

# t_rc <want> <label>: the last run's exit code; on a mismatch, its output
# (paths and check lines only: the runner never prints file contents).
t_rc() {
  t_eq "$RC" "$1" "$2"
  if [[ "$RC" != "$1" ]]; then sed 's/^/      | /' "$OUT" >&2; fi
}

# manifest <path>...: every entry's path, type, mode, owner, size and link
# target, then a checksum of every regular file. Not mtimes: the comparison
# is about what the host holds, not when a directory last changed.
manifest() {
  find "$@" -xdev -printf '%p|%y|%m|%U|%G|%s|%l\n' | LC_ALL=C sort
  find "$@" -xdev -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
}

# sum_of <file>: sha256 of a file ("absent" if there is none).
sum_of() { if [[ -f "$1" ]]; then sha256sum < "$1" | cut -d' ' -f1; else echo absent; fi; }

# member_sum <archive-member>: sha256 of a member of the archive.
member_sum() { tar -xzOf "$ARC" "$1" | sha256sum | cut -d' ' -f1; }

# The account databases the account tools rewrite (their "-" backups and
# the rest of /etc are not compared: the tools rewrite those on any change).
ACCT_DBS=(/etc/passwd /etc/group /etc/shadow /etc/gshadow /etc/subuid /etc/subgid)
acct_sums() { local f; for f in "${ACCT_DBS[@]}"; do echo "$f $(sum_of "$f")"; done; }

# shadow_field_sum <shadow-file|-> <name>: sha256 of <name>'s hash field and
# its length, so a comparison never prints the hash itself.
shadow_field_sum() {
  awk -F: -v n="$2" '$1 == n { print $2 }' "$1" | sha256sum | cut -d' ' -f1
}
shadow_field_len() { awk -F: -v n="$2" '$1 == n { print length($2) }' "$1"; }

# uid_of / shell_of <name>: from the live account file (read by awk, so the
# test needs no account tool of its own for it).
uid_of() { awk -F: -v n="$1" '$1 == n { print $3 }' /etc/passwd; }
shell_of() { awk -F: -v n="$1" '$1 == n { print $7 }' /etc/passwd; }
# in_group <user> <group>: 0 when the live group file lists <user> in <group>.
in_group() { awk -F: -v u="$1" -v g="$2" '$1 == g { n = split($4, m, ","); for (i = 1; i <= n; i++) if (m[i] == u) f = 1 } END { exit !f }' /etc/group; }

# sampler_start / sampler_stop: every distinct process command line seen
# while sampling (what ps would show), in $SNAP; $SAMPLES counts the passes.
sampler_start() {
  SNAP="$T_TMP/cmdlines.txt"
  perl -e '
    my ($out, $cnt) = @ARGV; my (%seen, $n);
    $SIG{TERM} = sub {
      open(my $c, ">", $cnt) or exit 1; print $c "$n\n"; close $c;
      open(my $o, ">", $out) or exit 1; print $o "$_\n" for sort keys %seen; exit 0;
    };
    while (1) {
      for my $f (glob "/proc/[0-9]*/cmdline") {
        open(my $h, "<", $f) or next; local $/; my $s = <$h>; close $h;
        next unless defined $s && length $s;
        $s =~ tr/\0/ /; $seen{$s} = 1;
      }
      $n++;
    }' "$SNAP" "$T_TMP/samples" &
  SAMPLER=$!
}
sampler_stop() {
  kill -TERM "$SAMPLER"
  wait "$SAMPLER" 2> /dev/null
  SAMPLES="$(cat "$T_TMP/samples" 2> /dev/null || echo 0)"
}

# leak_check: no run printed fixture file contents (every fixture file and
# key body carries the sentinel), and the staging tree is gone.
leak_check() {
  t_nogrep "$FX_SENTINEL" "$ALL" "no run's output carries file contents or key bodies"
  t_nofile "$B/restore/${FX_NAME%.tar.gz}" "the staging tree is gone after the runs"
}

# --- ufw: the chain names the services phase reads ----------------------------
#
# rr_ufw_allows reads <prefix>-user-input, <prefix>-user-limit and
# <prefix>-user-limit-accept, with prefix ufw for user.rules and ufw6 for
# user6.rules. This checks those names against the files the ufw package
# installs and the rules ufw itself writes.
case_ufw() {
  local f c v out="$T_TMP/ufw-dry-run.txt"
  for f in /etc/ufw/user.rules /etc/ufw/user6.rules; do
    t_file "$f" "ufw: $f exists"
    echo "info: chains the packaged $f declares: $(grep -o -E '^:[A-Za-z0-9-]+' "$f" | tr -d : | tr '\n' ' ')"
  done
  # What ufw itself writes for an allow and a limit rule (--dry-run prints
  # the rules files it would write and changes nothing).
  ufw --dry-run allow 2222/tcp > "$out" 2>&1
  ufw --dry-run limit 22/tcp >> "$out" 2>&1
  grep -E '^(:|-A )ufw6?-user-(input|limit)' "$out" | LC_ALL=C sort -u | sed 's/^/info: ufw --dry-run: /'
  grep -v -E '^(:|-A |#|\*|COMMIT|$)' "$out" | LC_ALL=C sort -u | sed 's/^/info: ufw --dry-run says: /'
  for v in ufw ufw6; do
    t_grep "^:$v-user-input " "$out" "ufw: ufw's own rules files declare $v-user-input"
    t_grep "^-A $v-user-input -p tcp --dport 2222 -j ACCEPT$" "$out" "ufw: an allow rule is an ACCEPT in $v-user-input"
  done
  for c in user-limit user-limit-accept; do
    t_grep "^:ufw-$c " "$out" "ufw: ufw's own user.rules declares ufw-$c"
  done
  t_grep "^-A ufw-user-input -p tcp --dport 22 .*-j ufw-user-limit$" "$out" "ufw: a limit rule jumps to ufw-user-limit"
  t_grep "^-A ufw-user-input -p tcp --dport 22 -j ufw-user-limit-accept$" "$out" "ufw: ...then to ufw-user-limit-accept"
  # This ufw writes no IPv6 limit rule at all, so the runner's ufw6-user-limit
  # and ufw6-user-limit-accept names never meet a rule: a port that is only
  # limited is not admitted over IPv6, which is what ufw enforces too.
  t_grep "^Skipping unsupported IPv6 'limit' rule$" "$out" "ufw: ufw skips an IPv6 limit rule"
  t_nogrep '^(:|-A )ufw6-user-limit' "$out" "ufw: no ufw6-user-limit chain or rule is written"
  # The IPv6-only allow the runner's warning suggests for a limited port.
  ufw --dry-run allow from ::/0 to any port 22 proto tcp > "$T_TMP/ufw-v6only.txt" 2>&1
  t_grep '^-A ufw6-user-input -p tcp --dport 22 -j ACCEPT$' "$T_TMP/ufw-v6only.txt" \
    "ufw: the suggested 'allow from ::/0' writes an IPv6 ACCEPT for the port"
  t_nogrep '^-A ufw-user-input .*--dport 22 ' "$T_TMP/ufw-v6only.txt" \
    "ufw: ...and no IPv4 rule, so an IPv4 limit stays as it is"
}

# --- main: accounts, sbin, cron, etc, home, root as real root -----------------
case_main() {
  local f before after m uid s
  local -A mode0=()

  # The fresh host: alice already exists, with uid 1100 (the archive has
  # 1000), a home from skel, and two login keys (one shared with the archive).
  groupadd -g 1100 alice
  useradd -u 1100 -g 1100 -s /bin/bash -m alice
  install -d -m 700 -o 1100 -g 1100 /home/alice/.ssh
  printf '%s\n' "$FX_KEY_SHARED" "$FX_KEY_HOSTONLY" > /home/alice/.ssh/authorized_keys
  chown 1100:1100 /home/alice/.ssh/authorized_keys
  chmod 600 /home/alice/.ssh/authorized_keys

  ARC="$(fx_archive "$T_TMP/a" --etc --accounts \
           --home-owner alice alice:1000 alice:1000 --home-owner bob bob:1001 bob:1001 \
           --home-owner carol carol:1002 carol:1002 --home-owner dave dave:1003 dave:1003)"

  # accounts, check forced to fail: everything the real tools did is undone.
  before="$(acct_sums)"
  RR_TEST_FAIL_CHECK=accounts rr "yes\n" "$ARC" accounts
  t_rc 2 "accounts rollback: exit 2"
  t_grep 'accounts: undone' "$OUT" "accounts rollback: the undo ran"
  t_eq "$(acct_sums)" "$before" "accounts rollback: passwd, group, shadow, gshadow, subuid, subgid identical"
  t_eq "$(uid_of bob)" "" "accounts rollback: bob is gone"

  # accounts for real, with a process sampler running throughout.
  sampler_start
  rr "yes\n" "$ARC" accounts
  sampler_stop
  t_rc 0 "accounts: exit 0"
  t_grep '^accounts: incomplete: 2 account\(s\) not restored' "$OUT" "accounts: the two refused accounts make it incomplete"
  t_eq "$(uid_of bob)" "1001" "accounts: bob created with the archived uid"
  t_eq "$(shell_of bob)" "/bin/zsh" "accounts: bob created with the archived shell"
  t_eq "$(uid_of dave)" "1003" "accounts: dave created with the archived uid"
  t_eq "$(uid_of carol)" "1002" "accounts: carol created with the archived uid"
  t_eq "$(uid_of alice)" "1100" "accounts: the existing alice keeps her uid"
  t_eq "$(uid_of frank)" "" "accounts: frank (foreign primary gid) is not created"
  t_eq "$(awk -F: '$1 == "bob" { print $3 }' /etc/group)" "1001" "accounts: bob's primary group made with the archived gid"
  if in_group bob sudo; then _t_ok; else _t_fail "accounts: bob is in sudo"; fi
  if in_group alice sudo; then _t_ok; else _t_fail "accounts: the existing alice gained sudo"; fi
  tar -xzOf "$ARC" etc/shadow > "$T_TMP/arch.shadow"
  for u in bob dave; do
    t_eq "$(shadow_field_sum /etc/shadow "$u")" "$(shadow_field_sum "$T_TMP/arch.shadow" "$u")" \
      "accounts: $u's shadow hash field equals the archived one"
    s="$(shadow_field_len /etc/shadow "$u")"
    if [[ "${s:-0}" -gt 1 ]]; then _t_ok; else _t_fail "accounts: $u's shadow hash field is set"; fi
  done
  t_eq "$(awk -F: '$1 == "carol" { print substr($2, 1, 1) }' /etc/shadow)" "!" \
    "accounts: carol (no archived hash) stays locked"
  # No process command line seen during the apply holds a hash. The patterns
  # come from a file, so the hashes never reach this grep's own argv.
  awk -F: '$2 != "" && $1 != "root" { print $2 }' "$T_TMP/arch.shadow" > "$T_TMP/hashes"
  t_eq "$(wc -l < "$T_TMP/hashes")" "3" "accounts: three archived hashes to look for"
  t_eq "$(grep -c -F -f "$T_TMP/hashes" "$SNAP")" "0" "accounts: no process snapshot during apply shows a hash"
  echo "info: process sampler: $SAMPLES passes, $(wc -l < "$SNAP") distinct command lines;" \
       "account tools seen: $(grep -o -E '^(chpasswd|useradd|groupadd|usermod)\b' "$SNAP" | sort -u | tr '\n' ' ')"
  rr "" "$ARC" accounts
  t_rc 0 "accounts re-run: exit 0"
  t_grep '^accounts: incomplete: 2 account\(s\) not restored \(refused above\); nothing else to change$' "$OUT" \
    "accounts re-run: nothing else to change"

  # sbin and cron: the archive's parents (usr/, usr/local/, var/, var/spool/)
  # are not members, and the host's modes on them stay as they were.
  for f in /usr /usr/local /var /var/spool; do mode0[$f]="$(stat -c '%a %U:%G' "$f")"; done
  rr "yes\nyes\n" "$ARC" sbin cron
  t_rc 0 "sbin cron: exit 0"
  t_grep '^sbin: done' "$OUT" "sbin: done"
  t_grep '^cron: done' "$OUT" "cron: done"
  for f in /usr /usr/local /var /var/spool; do
    t_eq "$(stat -c '%a %U:%G' "$f")" "${mode0[$f]}" "sbin cron: $f keeps its mode and owner"
  done
  t_eq "$(stat -c '%a' /usr/local/sbin/hk-tool)" "755" "sbin: hk-tool restored executable"
  t_file /usr/local/sbin/odd$'\n'name "sbin: a newline-named file restored"
  t_eq "$(stat -c '%a %u' /var/spool/cron/crontabs/alice)" "600 0" "cron: the crontab keeps mode 600"
  rr "" "$ARC" sbin cron
  t_grep '^sbin: already done$' "$OUT" "sbin re-run: already done"
  t_grep '^cron: already done$' "$OUT" "cron re-run: already done"

  # etc with a valid configuration: real sshd -t and sudoers checks pass.
  # No sshd listens in this container, so the ssh ports cannot be told and
  # the ufw gate fails closed: the archive's ufw config is refused, the
  # container's own stays, and the phase is incomplete (the real-root proof
  # of the refusal path; the pass path is unit-tested).
  # The run comes as alice (SUDO_USER) from a client address (built at run
  # time), so the real sshd -T -C behind the etc phase's ssh gate admits her
  # (her keys are in place above) and /etc/ssh stays restored. ufw is
  # installed but not running here (no systemd), which the systemctl stub is
  # told, so the gate's firewall half has nothing that could drop sshd.
  m="$(sum_of /etc/fstab) $(sum_of /etc/passwd) $(sum_of /etc/group)"
  ufw0="$(manifest /etc/ufw)"
  SUDO_USER=alice STUB_SYSTEMCTL_INACTIVE=ufw rr "yes\n" --client-addr "$(printf '2001:db8::%d' 7)" "$ARC" etc
  t_nogrep '^  refused: etc/ssh/' "$OUT" "etc: the real ssh gate admits the restored configuration"
  t_rc 0 "etc: exit 0"
  t_grep '^etc: check ok$' "$OUT" "etc: the real post-write checks pass"
  t_grep '^etc: incomplete: ufw config not restored' "$OUT" "etc: incomplete, the ufw config refused (no sshd port to admit)"
  t_grep '^  refused: etc/ufw/user\.rules ' "$OUT" "etc: user.rules listed as refused"
  t_eq "$(manifest /etc/ufw)" "$ufw0" "etc: /etc/ufw identical (paths, modes, owners, checksums)"
  sshd -t > /dev/null 2>&1
  t_eq "$?" "0" "etc: sshd -t passes on the restored config"
  visudo -c > /dev/null 2>&1
  t_eq "$?" "0" "etc: the sudoers check passes on the restored drop-in"
  for f in ssh/sshd_config.d/x.conf:644 ssh/ssh_host_ed25519_key:600 ssh/ssh_host_ed25519_key.pub:644 \
           sudoers.d/90-test:440; do
    t_eq "$(stat -c '%a %u' "/etc/${f%:*}" 2> /dev/null)" "${f#*:} 0" "etc: /etc/${f%:*} restored with the archived mode"
    t_eq "$(sum_of "/etc/${f%:*}")" "$(member_sum "etc/${f%:*}")" "etc: /etc/${f%:*} holds the archived content"
  done
  t_eq "$(sum_of /etc/fstab) $(sum_of /etc/passwd) $(sum_of /etc/group)" "$m" \
    "etc: fstab and the account files are not restored as files"
  rr "" "$ARC" etc
  t_grep '^etc: incomplete: ufw config not restored .*nothing else to change$' "$OUT" "etc re-run: nothing else to change, still incomplete"

  # home, check forced to fail: /home is exactly as before.
  before="$(manifest /home)"
  RR_TEST_FAIL_CHECK=home rr "yes\n" "$ARC" home
  t_rc 2 "home rollback: exit 2"
  t_eq "$(manifest /home)" "$before" "home rollback: /home identical (paths, modes, owners, checksums)"

  # home for real. alice's files were archived as uid 1000; here alice is
  # 1100, and ownership follows the name.
  rr "yes\n" "$ARC" home
  t_rc 0 "home: exit 0"
  t_grep '^home: done' "$OUT" "home: done"
  t_eq "$(stat -c '%u:%g' /home/alice/notes.txt)" "1100:1100" "home: alice's file owned by her uid here, not the archived 1000"
  t_eq "$(stat -c '%u:%g' /home/alice)" "1100:1100" "home: alice's home dir owned by her uid here"
  t_eq "$(stat -c '%u:%g' /home/bob/bob.txt)" "1001:1001" "home: bob's file owned by bob"
  t_eq "$(head -1 /home/alice/notes.txt)" "notes v2" "home: the changed file restored"
  f=/home/alice/.ssh/authorized_keys
  t_eq "$(grep -c . "$f")" "7" "home: alice's login keys: 2 host + 5 archive-only lines"
  t_eq "$(sort "$f" | uniq -d | wc -l)" "0" "home: alice's login keys: no duplicate line"
  t_eq "$(grep -c -F -- "$FX_KEY_HOSTONLY" "$f")" "1" "home: the host-only key survives"
  t_eq "$(stat -c '%a %u:%g' "$f")" "600 1100:1100" "home: alice's keys file keeps mode and owner"
  t_eq "$(stat -c '%a %u:%g %s' /home/alice/.ssh/authorized_keys2)" \
       "600 1100:1100 $(printf '%s\n' "$FX_KEY_K2ARCH" | wc -c)" "home: the second keys file made for alice"
  t_eq "$(stat -c '%a %u:%g' /home/bob/.ssh/authorized_keys)" "600 1001:1001" "home: bob's new keys file owned by bob"
  rr "" "$ARC" home
  t_grep '^home: already done$' "$OUT" "home re-run: already done"
  t_eq "$(grep -c . "$f")" "7" "home re-run: no key appended again"

  # root.
  rr "yes\n" "$ARC" root
  t_rc 0 "root: exit 0"
  t_eq "$(stat -c '%a %u' /root)" "700 0" "root: /root keeps 0700"
  t_eq "$(head -1 /root/.bashrc)" "export PS1=old" "root: .bashrc restored"
  t_eq "$(grep -c . /root/.ssh/authorized_keys)" "1" "root: root's login key merged"
  t_eq "$(stat -c '%a %u' /root/.ssh/authorized_keys)" "600 0" "root: the keys file is 0600 root"
  rr "" "$ARC" root
  t_grep '^root: already done$' "$OUT" "root re-run: already done"

  leak_check
}

# --- etc with a broken sudoers drop-in: refused before any write -------------
case_sudoers_bad() {
  local ov="$T_TMP/ov" before
  mkdir -p "$ov/etc/sudoers.d"
  chmod 750 "$ov/etc/sudoers.d"
  printf 'alice ALL=(ALL ALL\n' > "$ov/etc/sudoers.d/91-broken"
  chmod 440 "$ov/etc/sudoers.d/91-broken"
  ARC="$(fx_archive "$T_TMP/a" --etc --overlay "$ov")"
  before="$(manifest /etc)"
  rr "yes\n" "$ARC" etc
  t_rc 1 "sudoers-bad: exit 1 (refused, nothing written)"
  t_grep '^etc: staged etc/sudoers\.d/91-broken fails visudo -cf$' "$OUT" "sudoers-bad: the real check refuses the staged file"
  t_grep 'failed their check; refused, nothing written' "$OUT" "sudoers-bad: nothing written"
  t_nofile /etc/sudoers.d/91-broken "sudoers-bad: the drop-in is not in /etc"
  t_eq "$(manifest /etc)" "$before" "sudoers-bad: /etc identical (paths, modes, owners, checksums)"
  leak_check
}

# --- etc with an sshd drop-in that real sshd -t rejects: rolled back -----------
#
# The staged sshd_config Includes the LIVE sshd_config.d, so the bad drop-in
# passes the staged check and is caught by the post-write sshd -t.
case_sshd_bad() {
  local ov="$T_TMP/ov" before
  mkdir -p "$ov/etc/ssh/sshd_config.d"
  printf 'NoSuchKeywordAtAll yes\n' > "$ov/etc/ssh/sshd_config.d/99-bad.conf"
  chmod 644 "$ov/etc/ssh/sshd_config.d/99-bad.conf"
  ARC="$(fx_archive "$T_TMP/a" --etc --overlay "$ov")"
  before="$(manifest /etc)"
  rr "yes\n" "$ARC" etc
  t_rc 2 "sshd-bad: exit 2"
  t_grep '^etc: check FAILED: sshd -t$' "$OUT" "sshd-bad: the real post-write sshd -t fails"
  t_grep '^etc: rolled back' "$OUT" "sshd-bad: rolled back"
  t_nofile /etc/ssh/sshd_config.d/99-bad.conf "sshd-bad: the drop-in is gone"
  t_eq "$(manifest /etc)" "$before" "sshd-bad: /etc identical (paths, modes, owners, checksums)"
  sshd -t > /dev/null 2>&1
  t_eq "$?" "0" "sshd-bad: sshd -t passes again"
  leak_check
}

# pkg_versions: "<name> <version>" of every installed package.
pkg_versions() { dpkg-query -W -f='${db:Status-Abbrev} ${Package} ${Version}\n' | awk '$1 == "ii" { print $2, $3 }' | LC_ALL=C sort; }

# t_preview_covers <versions-before> <label>: every package the apply
# installed or upgraded, other than the ones it was asked to install
# (tree), was listed by the preview as "upgrade <name>" or
# "depends + <name>".
t_preview_covers() {
  local n missing=()
  while read -r n _; do
    [[ "$n" == tree ]] && continue
    grep -q -x -F -e "    upgrade $n" -e "    depends + $n" "$OUT" || missing+=("$n")
  done < <(LC_ALL=C comm -13 <(printf '%s\n' "$1") <(pkg_versions))
  t_eq "${missing[*]}" "" "$2"
  echo "info: the preview listed $(grep -c -E '^    upgrade ' "$OUT") upgrade(s) and $(grep -c -E '^    depends \+ ' "$OUT") dependenc(ies)"
}

# net_ok: apt can reach the distribution's mirrors.
net_ok() { timeout 180 apt-get update -qq > /dev/null 2>&1; }

# --- apt: a real install from the archived selections --------------------------
case_apt() {
  local ov="$T_TMP/ov" v0
  mkdir -p "$ov"
  printf 'tree\t\t\t\t\tinstall\nbash\t\t\t\t\tinstall\nlinux-image-amd64\t\tinstall\n' > "$ov/pkg-selections.txt"
  ARC="$(fx_archive "$T_TMP/a" --overlay "$ov")"
  # The image ships with empty package lists, as a host where apt-get update
  # never ran: the preview (answered no) must say so, read from real apt.
  rr "no\n" "$ARC" apt
  t_rc 0 "apt, empty lists: exit 0"
  t_grep "^  warn: apt's package lists are empty" "$OUT" "apt, empty lists: the preview says the lists are empty"
  t_grep "^  not simulated \\(1; apt's package lists are empty\\):$" "$OUT" "apt, empty lists: tree not simulated, for that reason"
  if ! net_ok; then
    echo "skipped: no network"
    t_done
    exit 0
  fi
  v0="$(pkg_versions)"
  rr "yes\n" "$ARC" apt
  t_rc 0 "apt: exit 0"
  t_grep "^  simulated with apt-get -s on apt's current package lists" "$OUT" "apt: the preview says which lists it simulated on"
  t_nogrep 'not simulated' "$OUT" "apt: with current lists, tree is simulated"
  t_preview_covers "$v0" "apt: every package the apply also upgraded or pulled in was in the preview"
  t_grep '^    tree$' "$OUT" "apt: tree is listed to install"
  t_nogrep '^    linux-image-amd64$' "$OUT" "apt: the kernel package is filtered out"
  t_eq "$(dpkg-query -W -f='${db:Status-Abbrev}' tree 2> /dev/null)" "ii " "apt: tree is installed for real"
  dpkg-query -W linux-image-amd64 > /dev/null 2>&1
  t_eq "$?" "1" "apt: the kernel package is not installed"
  rr "" "$ARC" apt
  t_grep '^apt: already done$' "$OUT" "apt re-run: already done"
  leak_check
}

# --- projects: project files and volume data as real root, on the live / -----
#
# Like every other case, no --root: project files go to the live /root/app.
# Volumes are where the docker stub says they are, which the runner asks it
# for. The stub keeps them under $ROOT and refuses ROOT unset or /, so the
# docker on PATH here is a wrapper that hands the stub ROOT=/target (only
# the stub sees it; the runner's ROOT stays /).
case_projects() {
  local t=/target vols=/target/var/lib/docker/volumes before
  mkdir -p "$vols"
  rm -f "$BIN/docker"
  printf '#!/bin/sh\nexec env ROOT=%s %s "$@"\n' "$t" "$T_TMP/stubs/docker" > "$BIN/docker"
  chmod 755 "$BIN/docker"
  ARC="$(fx_archive "$T_TMP/a" --project-volume p_data)"

  # check forced to fail: the project files and the new volume are undone.
  before="$(manifest /root "$t")"
  RR_TEST_FAIL_CHECK=projects rr "yes\n" "$ARC" projects
  t_rc 2 "projects rollback: exit 2"
  t_grep '^projects: rolled back' "$OUT" "projects rollback: rolled back"
  t_eq "$(manifest /root "$t")" "$before" "projects rollback: /root and the volume tree identical"

  rr "yes\n" "$ARC" projects
  t_rc 0 "projects: exit 0"
  t_grep '^projects: done' "$OUT" "projects: done"
  t_eq "$(head -1 /root/app/docker-compose.yml 2> /dev/null)" "services: {}" "projects: the compose file restored to the live /root/app"
  t_eq "$(stat -c '%a %u' /root/app/conf)" "750 0" "projects: the bind-mounted dir gets its archived mode"
  t_eq "$(stat -c '%a %u' /root)" "700 0" "projects: /root keeps 0700"
  t_eq "$(stat -c '%a' "$vols/p_data/_data")" "700" "projects: the volume root gets the archived mode"
  t_eq "$(stat -c '%u:%g' "$vols/p_data/_data/db.dat")" "999:999" "projects: volume data keeps the archived numeric owner"
  t_eq "$(head -1 "$vols/p_data/_data/data.txt" 2> /dev/null)" "volume p_data data" "projects: the volume's file restored"
  t_nofile "$B/app" "projects: the nested project archive is not restored into the live backup root"
  rr "" "$ARC" projects
  t_grep '^projects: already done$' "$OUT" "projects re-run: already done"
  leak_check
}

# --- cross: a trixie archive on a bookworm host ---------------------------------
#
# The archive says trixie (the fixture's os-release); this container runs
# bookworm. Built here with the same fixture code as the trixie cases.
case_cross() {
  local ov="$T_TMP/ov" owned=/etc/logrotate.d/dpkg src0 own0 v0 net=1
  dpkg-query -S "$owned" > /dev/null 2>&1
  t_eq "$?" "0" "cross: precondition: $owned is package-owned here"
  # sshd_config is package configuration that dpkg does not list: ucf holds it.
  dpkg-query -S /etc/ssh/sshd_config > /dev/null 2>&1
  t_eq "$?" "1" "cross: precondition: dpkg does not list /etc/ssh/sshd_config"
  t_grep '^openssh-server[[:space:]]+/etc/ssh/sshd_config$' /var/lib/ucf/registry \
    "cross: precondition: ucf has /etc/ssh/sshd_config registered"
  mkdir -p "$ov/etc/logrotate.d"
  printf '/var/log/dpkg.log {\n\tmonthly\n}\n# %s\n' "$FX_SENTINEL" > "$ov$owned"
  printf '/var/log/hk.log {\n\tweekly\n}\n# %s\n' "$FX_SENTINEL" > "$ov/etc/logrotate.d/hk-local"
  chmod 644 "$ov$owned" "$ov/etc/logrotate.d/hk-local"
  printf 'tree\t\t\t\t\tinstall\nbash\t\t\t\t\tinstall\n' > "$ov/pkg-selections.txt"
  ARC="$(fx_archive "$T_TMP/a" --etc --debian-sources --overlay "$ov")"
  src0="$(sum_of /etc/apt/sources.list.d/debian.sources) $(sum_of /etc/apt/sources.list)"
  own0="$(sum_of "$owned") $(sum_of /etc/ssh/sshd_config)"

  if net_ok; then
    v0="$(pkg_versions)"
    rr "yes\n" "$ARC" apt
    t_preview_covers "$v0" "cross apt: every package the apply also upgraded or pulled in was in the preview"
  else
    echo "skipped: no network (cross apt is previewed only)"
    net=0
    rr "no\n" "$ARC" apt
  fi
  t_rc 0 "cross apt: exit 0"
  t_grep '^CROSS-RELEASE MODE: the archive is from debian trixie, this host runs debian bookworm\.$' "$OUT" \
    "cross: the banner names both releases"
  t_grep '^    etc/apt/sources\.list\.d/debian\.sources$' "$OUT" "cross apt: the archive's debian.sources is listed as kept"
  t_eq "$(sum_of /etc/apt/sources.list.d/debian.sources) $(sum_of /etc/apt/sources.list)" "$src0" \
    "cross apt: this host's distribution sources are unchanged"
  if [[ $net -eq 1 ]]; then
    t_eq "$(dpkg-query -W -f='${db:Status-Abbrev}' tree 2> /dev/null)" "ii " "cross apt: tree installed from bookworm"
  fi

  rr "yes\n" "$ARC" etc
  t_rc 0 "cross etc: exit 0"
  awk '/^  review by hand:/ { f = 1; next } f && /^    / { print; next } { f = 0 }' "$OUT" > "$T_TMP/review"
  t_grep '^    etc/logrotate\.d/dpkg$' "$T_TMP/review" "cross etc: the package-owned file is listed under review by hand"
  t_grep '^    etc/ssh/sshd_config$' "$T_TMP/review" "cross etc: the ucf-managed sshd_config is listed under review by hand"
  t_eq "$(sum_of "$owned") $(sum_of /etc/ssh/sshd_config)" "$own0" \
    "cross etc: neither the dpkg-owned file nor the ucf-managed sshd_config is copied"
  t_eq "$(sum_of /etc/logrotate.d/hk-local)" "$(member_sum etc/logrotate.d/hk-local)" \
    "cross etc: the operator's file beside it is restored"
  leak_check
}

case "$CASE" in
  ufw) case_ufw ;;
  main) case_main ;;
  sudoers-bad) case_sudoers_bad ;;
  sshd-bad) case_sshd_bad ;;
  apt) case_apt ;;
  projects) case_projects ;;
  cross) case_cross ;;
  *) echo "in-container.sh: unknown case '$CASE'" >&2; exit 1 ;;
esac
t_done
