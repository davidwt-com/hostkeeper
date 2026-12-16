#!/usr/bin/env bash
# Tests for the apt phase of remote/restore-runner.sh: the package filter, the
# codename rewrite, the apt-get/dpkg call sequence, cross-release mode (the
# host's distribution sources kept, third-party sources rewritten, a failing
# rewritten repository rolled back on its own), the done check, and the
# missing package list. Same harness as test-runner-etc.sh: fakeroot, --root
# and --backup-root in a temp dir, stubs first on PATH, answers on stdin.
# Every run names its phase explicitly.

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
SETSEL="$STATE/dpkg-set-selections.stdin"
MERGE="$STATE/dpkg-merge-avail.stdin"
stubs_install "$BIN" "$STATE"
ALL="$T_TMP/all-output.txt"   # every run's stdout+stderr, for the leak check
: > "$ALL"
STEM="${FX_NAME%.tar.gz}"
A=etc/apt
N=0

# new_env <name> [fx_root flags]: fresh target root R and backup root B.
new_env() {
  local name=$1; shift
  E="$T_TMP/$name"
  R="$E/root"
  B="$E/broot"
  fx_root "$R" --apt "$@"
}

# rr <answers> <runner args...>: run the runner as (fake) root with a fresh
# calls.log and fresh stdin captures. STUB_* settings come from the caller's
# environment. Sets RC, OUT.
rr() {
  local answers=$1 frs="$E/fakeroot.state"
  local -a fri=()
  shift
  N=$((N + 1))
  OUT="$T_TMP/out.$N.txt"
  : > "$CALLS"
  rm -f "$SETSEL" "$MERGE"
  if [[ -f "$frs" ]]; then fri=(-i "$frs"); fi
  printf '%b' "$answers" \
    | ROOT="$R" PATH="$BIN:$PATH" fakeroot "${fri[@]}" -s "$frs" -- \
        bash "$RUNNER" --root "$R" --backup-root "$B" "$@" > "$OUT" 2>&1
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

# section <header> <file>: the indented lines that follow <header> in <file>.
section() {
  awk -v h="$1" 'index($0, h) { on = 1; next } on && /^    / { print; next } on { exit }' "$2"
}

# calls_seq: the apt/dpkg calls of the last run that can change something,
# one per line (the preview's read-only simulation calls, apt-get -s and
# apt-cache policy, are left out; tests of their own check them).
calls_seq() { grep -E '^(apt-get|apt-cache|dpkg) ' "$CALLS" | grep -v -E '^(apt-get -s |apt-cache policy( |$))'; }

# installed <name>...: a STUB_INSTALLED file for this env.
installed() { if [[ $# -gt 0 ]]; then printf '%s\n' "$@" > "$E/installed.txt"; else : > "$E/installed.txt"; fi; }

# --- rr_pkg_filter ---------------------------------------------------------------

got="$(
  source "$RUNNER"
  printf '%s\n' 'linux-image-amd64	install' 'grub-pc	install' 'cloud-init	install' \
    'vim	deinstall' 'curl	install' 'docker-ce	install' | rr_pkg_filter
)"
t_eq "$got" "curl install
docker-ce install" "filter: only install lines, minus kernel, bootloader and cloud packages"

got="$(
  source "$RUNNER"
  printf '%s\n' 'linux-headers-amd64 install' 'linux-modules-6.1 install' 'grub-efi-amd64-signed:amd64 install' \
    'shim-signed:amd64 install' 'netplan.io install' 'ifupdown2 install' 'network-manager install' \
    'qemu-guest-agent install' 'open-vm-tools install' 'qemu-utils install' 'libc6:amd64 install' \
    'tmux purge' 'htop hold' '# comment install' '' 'cloudflared install' | rr_pkg_filter
)"
t_eq "$got" "qemu-utils install
libc6:amd64 install
cloudflared install" "filter: every glob, :arch names, only exact qemu-guest-agent, no hold/purge/comment lines"

# --- rr_rewrite_codename ------------------------------------------------------------

printf '%s\n' 'deb http://x.example/debian trixie-security main' \
  'deb https://x.example/apt/trixie-backports/ ./' \
  'deb http://x.example/debian trixieish main' > "$T_TMP/cases.list"
got="$( source "$RUNNER"; rr_rewrite_codename "$T_TMP/cases.list" trixie forky )"
t_eq "$(sed -n 1p <<< "$got")" "deb http://x.example/debian forky-security main" "rewrite: trixie-security becomes forky-security"
t_eq "$(sed -n 2p <<< "$got")" "deb https://x.example/apt/forky-backports/ ./" "rewrite: /trixie-backports/ becomes /forky-backports/"
t_eq "$(sed -n 3p <<< "$got")" "deb http://x.example/debian trixieish main" "rewrite: trixieish unchanged"

printf '%s\n' 'Suites: "trixie" trixie:x' 'Signed-By: /etc/apt/keyrings/trixie/k.gpg' ' trixie key line' \
  'Suites: xtrixie trixie' > "$T_TMP/cases.sources"
got="$( source "$RUNNER"; rr_rewrite_codename "$T_TMP/cases.sources" trixie forky )"
t_eq "$got" 'Suites: "forky" forky:x
Signed-By: /etc/apt/keyrings/trixie/k.gpg
 trixie key line
Suites: xtrixie forky' "rewrite: deb822 \" and : boundaries; Signed-By and continuation (key) lines untouched"

got="$( source "$RUNNER"; printf 'deb http://x/ a.b main\n' > "$T_TMP/dot.list"; rr_rewrite_codename "$T_TMP/dot.list" a.b c )"
t_eq "$got" "deb http://x/ c main" "rewrite: the old name is literal text, not a pattern"
got="$( source "$RUNNER"; printf 'deb http://x/ axb main\n' > "$T_TMP/dot.list"; rr_rewrite_codename "$T_TMP/dot.list" a.b c )"
t_eq "$got" "deb http://x/ axb main" "rewrite: a . in the old name matches only a ."

# A folded deb822 field is rewritten whole; only Signed-By (and its
# continuation lines) is left alone, and a blank line ends a field.
printf '%s\n' 'Types: deb' 'URIs: https://x.example/apt' 'Suites: trixie' ' trixie-updates' \
  'Signed-By:' ' -----BEGIN PGP PUBLIC KEY BLOCK-----' ' trixie key line' '' \
  'Suites:' ' trixie-security' > "$T_TMP/fold.sources"
got="$( source "$RUNNER"; rr_rewrite_codename "$T_TMP/fold.sources" trixie forky )"
t_eq "$got" 'Types: deb
URIs: https://x.example/apt
Suites: forky
 forky-updates
Signed-By:
 -----BEGIN PGP PUBLIC KEY BLOCK-----
 trixie key line

Suites:
 forky-security' "rewrite: folded Suites lines rewritten; Signed-By block untouched"

# One-line entries: the [options] block (a keyring path) is never touched.
printf '%s\n' 'deb [signed-by=/etc/apt/keyrings/trixie-repo.gpg arch=amd64] https://x.example/trixie/ trixie main' \
  'deb-src [ signed-by=/k/trixie.gpg ] https://x.example/ trixie-security main' > "$T_TMP/opts.list"
got="$( source "$RUNNER"; rr_rewrite_codename "$T_TMP/opts.list" trixie forky )"
t_eq "$got" 'deb [signed-by=/etc/apt/keyrings/trixie-repo.gpg arch=amd64] https://x.example/forky/ forky main
deb-src [ signed-by=/k/trixie.gpg ] https://x.example/ forky-security main' \
  "rewrite: one-line [signed-by=...] path untouched, the rest rewritten"

# --- rr_apt_uris / distribution detection: folded URIs ------------------------------

printf '%s\n' '# x' 'Types: deb' 'URIs:' ' https://repo.example.net/apt' ' http://deb.debian.org/debian' \
  'Suites: trixie' > "$T_TMP/fold-uris.sources"
got="$( source "$RUNNER"; rr_apt_uris "$T_TMP/fold-uris.sources" )"
t_eq "$got" "https://repo.example.net/apt
http://deb.debian.org/debian" "uris: a folded URIs field is read in full"
mkdir -p "$T_TMP/st/etc/apt/sources.list.d"
cp "$T_TMP/fold-uris.sources" "$T_TMP/st/etc/apt/sources.list.d/mixed.sources"
got="$( source "$RUNNER"; STAGE="$T_TMP/st"; if rr_apt_distro_source etc/apt/sources.list.d/mixed.sources; then echo distro; else echo third; fi )"
t_eq "$got" "distro" "distribution detection: a debian.org host on a folded URIs line counts"

# --- normal mode, yes ----------------------------------------------------------------

new_env normal
installed curl bash
ARC="$(fx_archive "$E/a" --apt)"
STUB_INSTALLED="$E/installed.txt" rr "yes\n" "$ARC" apt
t_eq "$RC" "0" "normal: exit 0"
t_grep 'apt: check ok' "$OUT" "normal: check passes"
t_grep 'DOCKER' "$R/$A/keyrings/docker.gpg" "normal: keyrings/docker.gpg restored"
t_grep "$FX_APT_DOCKER_URL trixie stable" "$R/$A/sources.list.d/docker.list" "normal: sources.list.d/docker.list restored as archived"
t_grep '^deb ' "$R/$A/sources.list" "normal: sources.list restored (same release)"
t_file "$R/$A/trusted.gpg.d/debian-archive-trixie-automatic.asc" "normal: trusted.gpg.d restored"
t_grep 'archive' "$R/$A/apt.conf.d/50unattended-upgrades" "normal: apt.conf.d restored (same release)"
t_file "$R/$A/preferences.d/docker-pin" "normal: preferences.d restored"

t_eq "$(calls_seq | sed -E 's/^(apt-get -y dselect-upgrade).*/\1/')" "dpkg --get-selections
apt-get update
apt-cache dumpavail
dpkg --merge-avail
dpkg --set-selections
apt-get -y dselect-upgrade
dpkg --get-selections" "normal: update, dumpavail, merge-avail, set-selections, dselect-upgrade, in order"
t_nogrep 'clear-selections' "$CALLS" "normal: dpkg --clear-selections never run"
t_eq "$(cat "$SETSEL")" "docker-ce install" \
  "normal: set-selections input is the filtered list minus what the host already has"
t_grep '^apt-get -y dselect-upgrade --no-remove( |$)' "$CALLS" "normal: dselect-upgrade never removes (--no-remove)"
t_grep '^Package: stub-package$' "$MERGE" "normal: merge-avail fed apt-cache dumpavail's output"

pre="$(awk '/apply this phase/ { exit } { print }' "$OUT")"
t_grep '^  .* etc/apt/sources.list.d/docker.list$' <(printf '%s\n' "$pre") "preview: lists the apt config paths"
t_eq "$(section 'packages to install' <(printf '%s\n' "$pre"))" "    docker-ce" \
  "preview: packages to install = filtered list minus installed"
t_eq "$(section 'unavailable:' "$OUT")" "    docker-ce" "done check: a package still not installed is listed as unavailable"
t_grep 'apt: done' "$OUT" "done check: unavailable packages are not a failure"

# Again, with everything in place: nothing to do.
installed curl docker-ce
ARC="$(fx_archive "$E/a2" --apt)"
STUB_INSTALLED="$E/installed.txt" rr "yes\n" "$ARC" apt
t_eq "$RC" "0" "normal again: exit 0"
t_grep 'apt: already done' "$OUT" "normal again: already done"
t_nogrep 'apply this phase' "$OUT" "normal again: no prompt"
t_nogrep '^apt-get' "$CALLS" "normal again: apt-get not run"

# Nothing installed on the host: every filtered package is previewed.
new_env empty
installed
ARC="$(fx_archive "$E/a" --apt)"
STUB_INSTALLED="$E/installed.txt" rr "no\n" "$ARC" apt
t_eq "$(section 'packages to install' "$OUT")" "    curl
    docker-ce" "preview, nothing installed: the whole filtered list"

# A host package on hold that the archive lists as install keeps its hold:
# no selection line is fed for it (nor for one the host removed).
new_env hold
printf '%s\n' 'curl hold' 'docker-ce deinstall' > "$E/installed.txt"
ARC="$(fx_archive "$E/a" --apt)"
STUB_INSTALLED="$E/installed.txt" rr "yes\n" "$ARC" apt
t_eq "$RC" "0" "hold: exit 0"
t_grep 'apt: no packages to install' "$OUT" "hold: nothing to install"
t_nofile "$SETSEL" "hold: no selection fed at all (curl stays on hold)"
t_nogrep 'dselect-upgrade' "$CALLS" "hold: dselect-upgrade not run"
t_eq "$(section 'packages to install' "$OUT")" "" "hold: preview lists neither"
t_eq "$(section 'unavailable:' "$OUT")" "" "hold: the held package is not unavailable"
t_eq "$(section 'left as this host has it' "$OUT")" "    docker-ce" "hold: the host-removed package is listed as left alone"

new_env hold2
printf '%s\n' 'curl hold' > "$E/installed.txt"
ARC="$(fx_archive "$E/a" --apt)"
STUB_INSTALLED="$E/installed.txt" rr "yes\n" "$ARC" apt
t_eq "$(cat "$SETSEL")" "docker-ce install" "hold: only the absent package is fed; the held one is not"

# --- dselect-upgrade would remove a host package: abort, roll back ----------------
#
# Only once apt-get update has brought new lists: the preview's simulation,
# on the old ones, saw nothing to remove (see "simulation" below otherwise).

new_env remove
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --apt)"
STUB_APT_NEEDS_REMOVE_AFTER_UPDATE=host-mta rr "yes\n" "$ARC" apt
t_eq "$RC" "2" "removal needed: exit 2"
t_nogrep 'Removing host-mta' "$OUT" "removal needed: nothing removed"
t_grep 'never removes a package' "$OUT" "removal needed: says why"
t_grep 'rolled back' "$OUT" "removal needed: rolled back"
t_nogrep 'the target is as it was' "$OUT" "removal needed: does not claim the target is as it was"
t_grep 'apt: .*packages this run installed stay installed' "$OUT" "removal needed: says what stays"
t_eq "$(tree_state "$R")" "$before" "removal needed: target identical to before"

# --- the preview lists what the apply would also upgrade or pull in -------------------
#
# dselect-upgrade also upgrades installed packages and installs dependencies
# (seen in the container test: 1 package to install, 18 upgraded). The
# preview lists them, by name, from read-only simulations.

printf '%s\n' 'Inst libc6 [2.41-1] (2.41-2 Debian:13 [amd64])' 'Inst login [1:4.17-1] (1:4.17-2 Debian:13 [amd64])' \
  'Conf libc6 (2.41-2 Debian:13 [amd64])' > "$T_TMP/sim-upgrade.txt"
printf '%s\n' 'Inst libfoo1 (1.0-1 Debian:13 [amd64])' 'Inst docker-ce (5:27.0-1 Docker [amd64])' \
  'Inst libc6 [2.41-1] (2.41-2 Debian:13 [amd64])' > "$T_TMP/sim-install.txt"

new_env sim
installed curl bash
ARC="$(fx_archive "$E/a" --apt)"
STUB_INSTALLED="$E/installed.txt" rr "no\n" "$ARC" apt
base="$(grep -o -E '^apt: [0-9]+ change' "$OUT" | grep -o -E '[0-9]+')"
ARC="$B/host/$FX_NAME"   # where the runner moved it
STUB_INSTALLED="$E/installed.txt" STUB_APT_SIM_UPGRADE="$T_TMP/sim-upgrade.txt" \
  STUB_APT_SIM_INSTALL="$T_TMP/sim-install.txt" rr "no\n" "$ARC" apt
t_eq "$RC" "0" "simulation: exit 0"
t_eq "$(section 'also upgraded by the apply (2)' "$OUT")" "    upgrade libc6
    upgrade login" "simulation: the upgrades are listed by name, once each"
t_eq "$(section 'also installed as dependencies (1)' "$OUT")" "    depends + libfoo1" \
  "simulation: a new dependency is listed; the package to install itself is not"
t_eq "$(grep -o -E '^apt: [0-9]+ change' "$OUT" | grep -o -E '[0-9]+')" "$((base + 3))" \
  "simulation: the upgrades and dependencies are counted as changes"
t_grep '^apt-get -s dselect-upgrade --no-remove$' "$CALLS" "simulation: dselect-upgrade simulated, never removing"
t_grep '^apt-get -s install --no-remove docker-ce$' "$CALLS" "simulation: the packages to install simulated"
t_nogrep '^apt-get (update|-y)|^dpkg --(merge|set)' "$CALLS" "simulation, answered no: nothing but the read-only calls"
t_nogrep 'Debian:13|2\.41' "$OUT" "simulation: names only, no versions or origins"

t_grep '^  simulated with apt-get -s on apt.s current package lists\. The apply runs apt-get$' "$OUT" \
  "simulation: the preview says it used apt's current lists"

# A package apt does not know yet (its source comes with this phase, or the
# lists are stale) is not simulated, and says so. With nothing found at all,
# the caveat about apt-get update is still printed.
STUB_INSTALLED="$E/installed.txt" STUB_APT_UNKNOWN=docker-ce rr "no\n" "$ARC" apt
t_eq "$(section 'not simulated (1;' "$OUT")" "    docker-ce" "simulation: an unknown package is listed as not simulated"
t_grep 'not simulated \(1; not in apt.s current lists: their source may come with this phase, or the lists are stale\)' \
  "$OUT" "simulation: the not-simulated reason names both causes"
t_nogrep '^apt-get -s install' "$CALLS" "simulation: an unknown package is not passed to apt-get -s install"
t_grep 'update first, which can upgrade or pull in more than is listed here' "$OUT" \
  "simulation, nothing found: the apt-get update caveat is still printed"
t_nogrep 'also upgraded|depends \+' "$OUT" "simulation, nothing found: no upgrade or dependency lines"

# apt's package lists are empty (apt-get update never ran): said plainly.
STUB_INSTALLED="$E/installed.txt" STUB_APT_NOLISTS=1 rr "no\n" "$ARC" apt
t_grep "warn: apt's package lists are empty \(apt-get update has not run on this host\)" "$OUT" \
  "simulation, empty lists: the preview says the lists are empty"
t_grep "upgrade or pull in packages that are not listed here" "$OUT" "simulation, empty lists: and what that means"
t_eq "$(section "not simulated (1; apt's package lists are empty)" "$OUT")" "    docker-ce" \
  "simulation, empty lists: not simulated, for that reason"
t_nogrep 'their source may come' "$OUT" "simulation, empty lists: not blamed on the package's source"

# apt translates its labels; sudo keeps LANG and LC_*. The stub prints a
# translated "Candidate:" under any locale but LC_ALL=C (C.UTF-8 here: it
# exists everywhere), so only a pinned locale finds it.
STUB_INSTALLED="$E/installed.txt" LC_ALL=C.UTF-8 rr "no\n" "$ARC" apt
t_grep '^apt-get -s install --no-remove docker-ce$' "$CALLS" "simulation, translated locale: apt-cache policy is still read (LC_ALL=C)"
t_nogrep 'not simulated' "$OUT" "simulation, translated locale: nothing wrongly listed as not simulated"

# apt-cache policy itself fails: said so, and refused on yes.
new_env polfail
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --apt)"
STUB_APT_POLICY_RC=100 rr "yes\n" "$ARC" apt
t_eq "$RC" "1" "policy fails: exit 1 (refused, nothing written)"
t_grep 'warn: apt-cache policy FAILED' "$OUT" "policy fails: the preview names apt-cache policy"
t_nogrep 'apt-get -s FAILED' "$OUT" "policy fails: not blamed on apt-get -s"
t_grep '^    E: stub policy failure$' "$OUT" "policy fails: apt's error line shown"
t_eq "$(tree_state "$R")" "$before" "policy fails: target identical to before"

# The simulation fails: listed in the preview, refused on yes, nothing written.
new_env simfail
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --apt)"
STUB_APT_SIM_RC=100 rr "yes\n" "$ARC" apt
t_eq "$RC" "1" "simulation fails: exit 1 (refused, nothing written)"
t_grep 'warn: apt-get -s FAILED' "$OUT" "simulation fails: the preview says so"
t_grep '^    E: stub simulation failure$' "$OUT" "simulation fails: apt's error line shown"
t_grep 'nothing written' "$OUT" "simulation fails: nothing written"
t_nogrep '^apt-get (update|-y)|^dpkg --(merge|set)' "$CALLS" "simulation fails: no apt-get update, no install"
t_eq "$(tree_state "$R")" "$before" "simulation fails: target identical to before"

# dselect-upgrade would remove a host package already on the current lists:
# the simulation catches it before anything is written.
new_env simremove
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --apt)"
STUB_APT_NEEDS_REMOVE=host-mta rr "yes\n" "$ARC" apt
t_eq "$RC" "1" "simulated removal: exit 1 (refused, nothing written)"
t_grep 'Packages need to be removed but remove is disabled' "$OUT" "simulated removal: apt's reason shown"
t_nogrep 'Removing host-mta' "$OUT" "simulated removal: nothing removed"
t_eq "$(tree_state "$R")" "$before" "simulated removal: target identical to before"

# --- answered no: nothing runs ---------------------------------------------------------

new_env no
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --apt)"
rr "no\n" "$ARC" apt
t_eq "$RC" "0" "no: exit 0"
t_grep 'apt: skipped' "$OUT" "no: skipped"
t_eq "$(tree_state "$R")" "$before" "no: target unchanged"
t_nogrep '^(apt-get (update|-y)|apt-cache dumpavail|dpkg --(merge|set))' "$CALLS" "no: no apt-get, dumpavail or selection calls"

# --- normal mode, apt-get update fails: the whole phase rolls back ---------------------

new_env normalfail
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --apt)"
STUB_APT_FAIL_URL="$FX_APT_DOCKER_URL" rr "yes\n" "$ARC" apt
t_eq "$RC" "2" "normal, update fails: exit 2"
t_grep 'apt-get update FAILED' "$OUT" "normal, update fails: says so"
t_eq "$(tree_state "$R")" "$before" "normal, update fails: target identical to before"
t_nogrep '^apt-get -y .*dselect-upgrade|set-selections' "$CALLS" "normal, update fails: nothing installed"
# Nothing reached dpkg, so the rollback is complete; the lists are refreshed
# (the rolledback hook) before that is said.
t_grep 'apt: rolled back; the target is as it was before this phase' "$OUT" "normal, update fails: as it was"
t_eq "$(grep -E '^apt: apt-get update$|the target is as it was' "$OUT" | tail -2 | sed -E 's/.*(update|as it was).*/\1/' | tr '\n' ,)" \
  "update,as it was," "normal, update fails: the refresh runs before the summary line"

# --- a failed check rolls back, and apt's lists are refreshed for the old sources ------

new_env failcheck
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --apt)"
RR_TEST_FAIL_CHECK=apt rr "yes\n" "$ARC" apt
t_eq "$RC" "2" "forced check failure: exit 2"
t_eq "$(tree_state "$R")" "$before" "forced check failure: target identical to before"
t_eq "$(calls_seq | tail -1)" "apt-get update" "forced check failure: apt-get update after the rollback"

# --- cross-release mode ------------------------------------------------------------------

new_env cross --codename forky
printf '%s\n' /etc/apt/apt.conf.d/50unattended-upgrades > "$E/owned.txt"
installed curl docker-ce
debsrc_before="$(sha256sum < "$R/$A/sources.list.d/debian.sources")"
key_before="$(sha256sum < "$R/$A/trusted.gpg.d/debian-archive-forky-automatic.asc")"
ARC="$(fx_archive "$E/a" --apt --codename trixie)"
STUB_OWNED="$E/owned.txt" STUB_INSTALLED="$E/installed.txt" rr "yes\n" "$ARC" apt
t_eq "$RC" "0" "cross: exit 0"
t_grep '^mode: cross;' "$OUT" "cross: cross mode"
t_eq "$(sha256sum < "$R/$A/sources.list.d/debian.sources")" "$debsrc_before" "cross: host's debian.sources byte-identical"
t_eq "$(sha256sum < "$R/$A/trusted.gpg.d/debian-archive-forky-automatic.asc")" "$key_before" "cross: host's distribution keyring unchanged"
t_nofile "$R/$A/sources.list" "cross: archived sources.list not restored"
t_nofile "$R/$A/sources.list.d/backports.sources" "cross: a *.sources on a debian.org host not restored"
t_nofile "$R/$A/sources.list.d/security.list" "cross: a *.list on a debian.org host not restored"
t_nofile "$R/$A/trusted.gpg.d/debian-archive-trixie-automatic.asc" "cross: debian-archive-* keyring not restored"
t_grep 'forky' "$R/$A/sources.list.d/docker.list" "cross: docker.list has the new codename"
t_nogrep 'trixie' "$R/$A/sources.list.d/docker.list" "cross: docker.list has no old codename"
t_grep '^URIs: https://repo.example.net/apt/forky-backports/$' "$R/$A/sources.list.d/extra.sources" "cross: codename in a URL path segment rewritten"
t_grep '^Suites: forky-security trixieish$' "$R/$A/sources.list.d/extra.sources" "cross: -security suffix rewritten, a longer word not"
t_grep "^ mQINB-$FX_SENTINEL trixie key-body$" "$R/$A/sources.list.d/extra.sources" "cross: inline Signed-By key block untouched"
t_eq "$(stat -c %Y "$R/$A/sources.list.d/docker.list")" "$(date -d "$FX_MTIME" +%s)" "cross: rewritten file keeps the archived mtime"
t_grep 'DOCKER' "$R/$A/keyrings/docker.gpg" "cross: third-party keyring restored as-is"
t_grep 'host' "$R/$A/apt.conf.d/50unattended-upgrades" "cross: package-owned apt.conf.d file unchanged"
t_file "$R/$A/apt.conf.d/99local" "cross: operator's apt.conf.d file restored"
t_file "$R/$A/preferences.d/docker-pin" "cross: operator's preferences.d file restored"
t_eq "$(section 'review by hand:' "$OUT")" "    etc/apt/apt.conf.d/50unattended-upgrades" \
  "cross: package-owned apt.conf.d file listed for review (path only)"
pre="$(awk '/apply this phase/ { exit } { print }' "$OUT")"
rw="$(section 'rewritten for forky' <(printf '%s\n' "$pre"))"
t_grep "^    sources.list.d/docker.list: deb \[arch=amd64 signed-by=/etc/apt/keyrings/docker.gpg\] $FX_APT_DOCKER_URL forky stable$" \
  <(printf '%s\n' "$rw") "cross preview: shows the rewritten docker line"
t_grep '^    sources.list.d/extra.sources: Suites: forky-security trixieish$' <(printf '%s\n' "$rw") \
  "cross preview: shows the rewritten Suites line"
t_nogrep '#|key-body|PGP' <(printf '%s\n' "$rw") "cross preview: no comment or key lines among the rewritten lines"
t_grep '^  .* etc/apt/sources.list.d/docker.list$' <(printf '%s\n' "$pre") "cross preview: rewritten file in the itemized list"
t_nogrep '^  \S+ etc/apt/sources.list.d/debian.sources$' <(printf '%s\n' "$pre") "cross preview: debian.sources not itemized"
kept="$(section 'kept:' <(printf '%s\n' "$pre"))"
t_eq "$kept" "    etc/apt/sources.list
    etc/apt/sources.list.d/backports.sources
    etc/apt/sources.list.d/debian.sources
    etc/apt/sources.list.d/security.list
    etc/apt/trusted.gpg.d/debian-archive-trixie-automatic.asc" "cross preview: the archive's distribution sources and keyring listed as kept"
t_grep 'apt: no packages to install' "$OUT" "cross: everything already installed: nothing fed to dpkg"
t_nogrep 'dselect-upgrade' "$CALLS" "cross: everything already installed: dselect-upgrade not run"

# Again: the rewritten copies compare equal, so nothing is left to do.
ARC="$(fx_archive "$E/a2" --apt --codename trixie)"
STUB_OWNED="$E/owned.txt" STUB_INSTALLED="$E/installed.txt" rr "yes\n" "$ARC" apt
t_eq "$RC" "0" "cross again: exit 0"
t_grep 'apt: already done' "$OUT" "cross again: already done"
t_nogrep 'apply this phase' "$OUT" "cross again: no prompt"

# --- cross mode, a rewritten repository fails apt-get update -----------------------------

# docker.list is new on this host: rolled back = removed.
new_env crossfail --codename forky
installed curl
ARC="$(fx_archive "$E/a" --apt --codename trixie)"
STUB_APT_FAIL_URL="$FX_APT_DOCKER_URL" STUB_INSTALLED="$E/installed.txt" rr "yes\n" "$ARC" apt
t_eq "$RC" "0" "cross, repo fails: the phase still exits 0"
t_nofile "$R/$A/sources.list.d/docker.list" "cross, repo fails: docker.list absent from the target"
t_grep 'rolled back: sources.list.d/docker.list' "$OUT" "cross, repo fails: listed as rolled back"
t_grep 'forky-security' "$R/$A/sources.list.d/extra.sources" "cross, repo fails: the other rewritten source stays"
t_file "$R/$A/keyrings/docker.gpg" "cross, repo fails: keyrings stay"
t_eq "$(grep -c '^apt-get update$' "$CALLS")" "2" "cross, repo fails: apt-get update run again after the rollback"
t_grep '^apt-get -y .*dselect-upgrade' "$CALLS" "cross, repo fails: the rest is still installed"
t_eq "$(section 'unavailable:' "$OUT")" "    docker-ce" "cross, repo fails: its package listed as unavailable"
t_grep 'apt: done' "$OUT" "cross, repo fails: phase done"

# docker.list already on this host (pointing at another mirror): the
# overwritten file is put back from the phase's backup.
new_env crossfail2 --codename forky
printf 'deb https://mirror.example.org/docker forky stable\n' > "$R/$A/sources.list.d/docker.list"
host_docker="$(stat -c '%a %s %Y' "$R/$A/sources.list.d/docker.list") $(sha256sum < "$R/$A/sources.list.d/docker.list")"
ARC="$(fx_archive "$E/a" --apt --codename trixie)"
STUB_APT_FAIL_URL="$FX_APT_DOCKER_URL" rr "yes\n" "$ARC" apt
t_eq "$RC" "0" "cross, repo fails over a host file: exit 0"
t_grep 'rolled back: sources.list.d/docker.list' "$OUT" "cross, repo fails over a host file: listed as rolled back"
t_eq "$(stat -c '%a %s %Y' "$R/$A/sources.list.d/docker.list") $(sha256sum < "$R/$A/sources.list.d/docker.list")" \
  "$host_docker" "cross, repo fails over a host file: the host's docker.list put back as it was"

# An update error no rewritten source explains (here: in normal mode there
# are none) is a failure; covered by "normal, update fails" above. In cross
# mode, an error for a repository the phase did not rewrite fails too.
new_env crossother --codename forky
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --apt --codename trixie)"
STUB_APT_FAIL_URL="http://deb.debian.org/debian" rr "yes\n" "$ARC" apt
t_eq "$RC" "2" "cross, a distribution repo fails: exit 2"
t_eq "$(tree_state "$R")" "$before" "cross, a distribution repo fails: target identical to before"

# --- cross mode, dpkg cannot answer: refuse before any write ------------------------------

new_env crossdpkg --codename forky
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --apt --codename trixie)"
STUB_DPKG_S_RC=2 rr "yes\n" "$ARC" apt
t_eq "$RC" "1" "cross, dpkg fails: exit 1 (refused, nothing written)"
t_grep 'package-owned' "$OUT" "cross, dpkg fails: says ownership could not be checked"
t_nogrep 'apply this phase' "$OUT" "cross, dpkg fails: refused before the prompt"
t_eq "$(tree_state "$R")" "$before" "cross, dpkg fails: target unchanged"

# --- missing package list -------------------------------------------------------------------

new_env nolist
before="$(tree_state "$R")"
ARC="$(fx_archive "$E/a" --apt --no-pkg-list)"
rr "yes\n" "$ARC" sbin apt
t_eq "$RC" "1" "no package list: exit 1 (refused, nothing written)"
t_grep 'no package list in archive' "$OUT" "no package list: says so"
t_nogrep 'apply this phase' "$OUT" "no package list: refused before the prompt"
t_eq "$(tree_state "$R")" "$before" "no package list: target unchanged"
t_eq "$(ls -d "$B"/pre-restore/* 2>/dev/null | wc -l)" "0" "no package list: nothing written"
t_nofile "$B/restore/$STEM" "no package list: staging tree removed"
# Refused before staging, in the archive's name scan, so no earlier phase
# (sbin here) ran and the archive was not moved.
t_nogrep '^== sbin' "$OUT" "no package list: refused before any phase ran"
t_file "$ARC" "no package list: the archive was not moved (refused before staging)"
t_nofile "$B/host" "no package list: nothing staged"
# Without apt among the phases, the missing list does not matter.
rr "" "$ARC" sbin
t_eq "$RC" "0" "no package list, apt not named: exit 0"

# --- no content leaks ------------------------------------------------------------------------

t_nogrep "$FX_SENTINEL" "$ALL" "no run printed file contents or key bodies"
t_nogrep 'KEYRING BODY|KEY BODY' "$ALL" "no run printed a keyring"

t_done
