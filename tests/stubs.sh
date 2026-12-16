#!/usr/bin/env bash
# Stub system commands for the restore-runner tests. Source it and call
#
#   stubs_install <bindir> <statedir>
#
# then put <bindir> first on PATH. Every stub appends "<name> <args>" to
# <statedir>/calls.log and behaves as the STUB_* variables below say.
#
# The stubs are generated here at test time rather than tracked as files:
# several of their names are strings the agent's command deny rules match on,
# so they must never appear on a command line (see tests/run-all.sh).
#
#   STUB_SSHD_PRE_RC      exit code of `sshd -t -f <file>` (staged check), default 0
#   STUB_SSHD_POST_RC     exit code of `sshd -t` (post-write check), default 0
#   STUB_SSHD_T_FAIL_WHEN `sshd -t` exits 1 while $ROOT/etc/ssh/sshd_config
#                         contains this text (a check that follows the files)
#   STUB_SSHD_PORT        port printed by `sshd -T` as "port N", default 22
#   STUB_SSHD_PORT_WHEN   "TEXT PORT": `sshd -T` prints "port PORT" instead
#                         while $ROOT/etc/ssh/sshd_config contains TEXT (a
#                         port that follows the configuration on disk)
#   STUB_SSHD_LISTEN      whitespace-separated "host:port" values `sshd -T`
#                         also prints as "listenaddress <value>" lines
#                         (default: none)
#   STUB_SSHD_TFAIL       when set, `sshd -T` prints nothing and exits 255
#   STUB_SSHD_CFAIL       the same, only for `sshd -T -C <spec>`
#   STUB_SSHD_PUBKEY      `sshd -T` prints "pubkeyauthentication <this>",
#                         default yes
#   STUB_SSHD_AKF         `sshd -T` prints "authorizedkeysfile <this>",
#                         default sshd's own (.ssh/authorized_keys
#                         .ssh/authorized_keys2)
#   STUB_SSHD_EXTRA       file whose lines `sshd -T` also prints (e.g.
#                         "allowgroups sshlogin")
#   STUB_SSHD_FROM_FILES  when set, `sshd -T` also prints the ListenAddress,
#                         AllowUsers, DenyUsers, AllowGroups and DenyGroups
#                         lines of $ROOT/etc/ssh/sshd_config and
#                         sshd_config.d/*.conf, keyword lowercased, as sshd
#                         reads them from disk (no Match, no Include logic)
#   STUB_SSHD_MATCH_ADDR  with STUB_SSHD_MATCH_FILE: `sshd -T -C <spec>` whose
#                         spec holds addr=<this> also prints that file's lines
#                         (what a Match Address block gives that client)
#   STUB_SUDOCHK_PRE_RC   exit code of `visudo -cf <file>` (staged check), default 0
#   STUB_SUDOCHK_POST_RC  exit code of `visudo -c` (post-write check), default 0
#   STUB_OWNED            file of package-owned absolute paths, one per line,
#                         for `dpkg-query -S` and `dpkg-query -W` (Conffiles).
#                         `-S` matches its pattern the way dpkg does: a
#                         pattern holding * ? [ or \ is a glob (so it can match
#                         paths other than itself), one not starting with / is
#                         a substring, any other is a literal path lookup
#   STUB_OWNED_MULTI      when set, `dpkg-query -S` names two packages per
#                         path ("stubpkg-a, stubpkg-b: <path>"), as dpkg does
#                         for a path several packages share
#   STUB_DPKG_S_RC        when set, `dpkg-query -S` prints nothing and exits
#                         with this code (2 = dpkg's fatal error)
#   STUB_DPKG_W_RC        the same for `dpkg-query -W`
#   STUB_SYSTEMCTL_INACTIVE  whitespace-separated units that
#                         `systemctl is-active [--quiet] <unit>` reports as not
#                         active (exit 3), e.g. a host without docker; every
#                         other unit is active
#   STUB_SYSTEMCTL_KILL   "SIG ARGS": every `systemctl ARGS` (exactly) first
#                         sends SIG to its parent, the runner, and to itself,
#                         as a Ctrl-C or hangup reaches the whole foreground
#                         process group (e.g. "INT restart ssh"). Unless it
#                         inherited the signal as ignored, the stub dies of it
#   STUB_SYSTEMCTL_FAIL   `systemctl <args>` exits 1 when <args> equals this
#                         string exactly (e.g. "restart docker")
#   STUB_SYSTEMCTL_FAIL_ONCE  "restart <unit>": only the run's first such call
#                         fails (calls.log), and it leaves the unit down until
#                         the next one: `systemctl is-active <unit>` reports it
#                         inactive and, for ssh, `ss` shows no sshd listener
#   STUB_SYSTEMCTL_LINKS  when set, `systemctl enable <unit>` creates the
#                         link $ROOT/etc/systemd/system/multi-user.target.wants/<unit>
#                         as the real one would
#   STUB_APT_FAIL_URL     `apt-get update` prints an E: line naming this URL and
#                         exits 100 -- with ROOT set, only while the URL is
#                         still named in $ROOT/etc/apt/sources.list or a file
#                         in sources.list.d/ (as real apt: removing the source
#                         removes the error)
#   STUB_APT_NEEDS_REMOVE  a package name: `apt-get ... dselect-upgrade` must
#                         remove it to proceed. With --no-remove it aborts as
#                         real apt does (E: line, exit 100); without, it
#                         prints "Removing <name> ..." and succeeds
#   STUB_APT_NEEDS_REMOVE_AFTER_UPDATE  the same, but only once `apt-get
#                         update` has run in this run (calls.log): new lists
#                         that bring a conflict the preview's simulation, run
#                         on the old lists, could not see
#   STUB_APT_SIM_UPGRADE  file whose lines `apt-get -s dselect-upgrade` prints
#                         (apt's "Inst <name> [<old>] (<new> ...)" lines)
#   STUB_APT_SIM_INSTALL  file whose lines `apt-get -s install ...` prints
#   STUB_APT_SIM_RC       when set, `apt-get -s ...` prints an E: line and
#                         exits with this code
#   STUB_APT_UNKNOWN      whitespace-separated packages `apt-cache policy`
#                         does not know (no output for them); it reports every
#                         other one with a candidate. Like apt, it translates
#                         its labels: "Candidate:" only with LC_ALL=C, the
#                         German "Kandidat:" otherwise. With no names, it lists
#                         dpkg's status file and one repository's Packages
#   STUB_APT_NOLISTS      when set, `apt-cache policy` knows no package and
#                         lists no repository (apt-get update never ran)
#   STUB_APT_POLICY_RC    when set, `apt-cache policy` prints an E: line and
#                         exits with this code
#   STUB_INSTALLED        file of package names (or "name state" lines) that
#                         `dpkg --get-selections` reports
#   STUB_DOCKER_INUSE     whitespace-separated volume names that
#                         `docker ps --filter volume=<name>` reports as in use
#   STUB_SYSTEMCTL_NOUNIT    whitespace-separated units that `systemctl cat
#                         <unit>` reports as unknown (exit 1): not installed
#   STUB_SYSTEMCTL_DISABLED  whitespace-separated units that `systemctl
#                         is-enabled [--quiet] <unit>` reports as disabled
#                         (exit 1); every other unit is enabled
#   STUB_SYSTEMCTL_SINCE  whitespace-separated "unit=EPOCH" pairs: the start
#                         time `systemctl show -p ActiveEnterTimestamp --value`
#                         reports (as systemd's us+utc format). Every other
#                         unit started at 2100-01-01, after anything a test
#                         writes. "unit=" (empty) reports no time
#   STUB_SS_PORTS         ports `ss -Hltnp` shows sshd listening on (all
#                         addresses), default "22"; "none" shows no listener;
#                         STUB_SS_FAIL set makes ss exit 1
#   STUB_SS_LATER         "N PORTS": from the run's N-th `ss` call on, show
#                         PORTS instead (a listener that changes mid-run)
#   STUB_IP_ADDRS         whitespace-separated addresses `ip -o addr` lists
#                         (besides loopback); STUB_IP_FAIL set makes ip exit 1
#
# Docker volumes live where the stub keeps them, under $ROOT: a volume exists
# when $ROOT/var/lib/docker/volumes/<name>/_data does. `docker volume create`
# makes that directory, `docker volume ls -q` lists the names that have one,
# `docker volume rm` deletes it, and `docker volume inspect` prints it (and,
# as before, makes it if it is missing).
#
# Stubs that read stdin save it to <statedir>/<name>[-<subcommand>].stdin, so a
# test can check what was fed in without it ever appearing in argv.
#
# The useradd and `docker volume inspect` stubs write under $ROOT, taken from
# the environment (run the runner with ROOT=<target> exported). They refuse to
# run if ROOT is unset or "/", so a stub can never touch the real system.
#
# The other account tools edit $ROOT/etc's account files the same way, so a
# second run sees what the first one did: groupadd -g GID NAME appends a group
# line; `usermod -aG GROUP USER` adds USER to GROUP's member list; userdel
# NAME and groupdel NAME delete the line; `gpasswd -d USER GROUP` drops USER
# from GROUP's member list. Any other usermod call is only recorded.
#
#   STUB_ACCOUNT_FAIL     `<tool> <args>` exits 1 (writing nothing) when
#                         "<tool> <args>" equals this string exactly, for the
#                         account tools (e.g. "usermod -aG docker bob")
#   STUB_USERGROUPS       when set, userdel NAME also deletes the group NAME
#                         when it is NAME's primary group and has no members,
#                         as the real one does with USERGROUPS_ENAB yes

stubs_install() {
  local bin=$1 state=$2 n
  mkdir -p "$bin" "$state"
  : > "$state/calls.log"

  {
    echo '#!/usr/bin/env bash'
    printf 'STUB_STATE=%q\n' "$state"
    cat <<'STUB'
name="${0##*/}"
printf '%s\n' "$name $*" >> "$STUB_STATE/calls.log"

# safe_root: the target root from the environment, never the real "/".
safe_root() {
  if [[ -z "${ROOT:-}" || "${ROOT%/}" == "" ]]; then
    echo "$name stub: ROOT is unset or /, refusing to write" >&2
    exit 1
  fi
  printf '%s' "${ROOT%/}"
}

in_owned() { [[ -n "${STUB_OWNED:-}" && -f "$STUB_OWNED" ]] && grep -qxF -- "$1" "$STUB_OWNED"; }

# unit_down <unit>: 0 while STUB_SYSTEMCTL_FAIL_ONCE's failed restart of the
# unit is the only one in this run so far (no later restart brought it up).
unit_down() {
  [[ "${STUB_SYSTEMCTL_FAIL_ONCE:-}" == "restart $1" ]] \
    && (( $(grep -cxF -- "systemctl restart $1" "$STUB_STATE/calls.log") == 1 ))
}

# acct_fail: honour STUB_ACCOUNT_FAIL for the account tools.
acct_fail() { if [[ -n "${STUB_ACCOUNT_FAIL:-}" && "$name $*" == "$STUB_ACCOUNT_FAIL" ]]; then exit 1; fi; }

# acct_drop <file> <name>: delete the line for <name> from an account file.
acct_drop() {
  awk -F: -v n="$2" '$1 != n' "$1" > "$1.stub-tmp" && cat "$1.stub-tmp" > "$1" && rm -f "$1.stub-tmp"
}

# acct_members <group-file> <group> <user> <add|del>: edit a member list.
acct_members() {
  awk -F: -v OFS=: -v g="$2" -v u="$3" -v op="$4" '
    $1 == g {
      n = split($4, m, ","); out = ""; have = 0
      for (i = 1; i <= n; i++) {
        if (m[i] == "") continue
        if (m[i] == u) { have = 1; if (op == "del") continue }
        out = out (out == "" ? "" : ",") m[i]
      }
      if (op == "add" && !have) out = out (out == "" ? "" : ",") u
      $4 = out
    }
    { print }' "$1" > "$1.stub-tmp" && cat "$1.stub-tmp" > "$1" && rm -f "$1.stub-tmp"
}

case "$name" in
  sshd)
    case "$*" in
      *-T*)
        if [[ -n "${STUB_SSHD_TFAIL:-}" ]]; then exit 255; fi
        if [[ -n "${STUB_SSHD_CFAIL:-}" && "$*" == *-C* ]]; then exit 255; fi
        port="${STUB_SSHD_PORT:-22}"
        if [[ -n "${STUB_SSHD_PORT_WHEN:-}" && -n "${ROOT:-}" ]] \
           && grep -qF -- "${STUB_SSHD_PORT_WHEN% *}" "${ROOT%/}/etc/ssh/sshd_config" 2> /dev/null; then
          port="${STUB_SSHD_PORT_WHEN##* }"
        fi
        echo "port $port"
        for a in ${STUB_SSHD_LISTEN:-}; do echo "listenaddress $a"; done
        echo "pubkeyauthentication ${STUB_SSHD_PUBKEY:-yes}"
        echo "authorizedkeysfile ${STUB_SSHD_AKF:-.ssh/authorized_keys .ssh/authorized_keys2}"
        if [[ -n "${STUB_SSHD_EXTRA:-}" && -f "$STUB_SSHD_EXTRA" ]]; then cat "$STUB_SSHD_EXTRA"; fi
        if [[ -n "${STUB_SSHD_FROM_FILES:-}" && -n "${ROOT:-}" ]]; then
          cat "${ROOT%/}/etc/ssh/sshd_config" "${ROOT%/}"/etc/ssh/sshd_config.d/*.conf 2> /dev/null \
            | awk 'tolower($1) ~ /^(listenaddress|allowusers|denyusers|allowgroups|denygroups)$/ {
                     $1 = tolower($1); print }'
        fi
        if [[ -n "${STUB_SSHD_MATCH_ADDR:-}" && -f "${STUB_SSHD_MATCH_FILE:-}" \
              && ",$*," == *",addr=$STUB_SSHD_MATCH_ADDR,"* ]]; then
          cat "$STUB_SSHD_MATCH_FILE"
        fi
        exit 0 ;;
      *-t*-f*|*-f*-t*) exit "${STUB_SSHD_PRE_RC:-0}" ;;
      *-t*)
        if [[ -n "${STUB_SSHD_T_FAIL_WHEN:-}" && -n "${ROOT:-}" ]] \
           && grep -qF -- "$STUB_SSHD_T_FAIL_WHEN" "${ROOT%/}/etc/ssh/sshd_config" 2> /dev/null; then
          exit 1
        fi
        exit "${STUB_SSHD_POST_RC:-0}" ;;
    esac
    exit 0
    ;;
  visudo)
    case "$*" in
      *-cf*|*-c*-f*|*-f*-c*) exit "${STUB_SUDOCHK_PRE_RC:-0}" ;;
      *-c*) exit "${STUB_SUDOCHK_POST_RC:-0}" ;;
    esac
    exit 0
    ;;
  dpkg-query)
    case "${1:-}" in
      -S)
        if [[ -n "${STUB_DPKG_S_RC:-}" ]]; then echo "dpkg-query: error: stub failure" >&2; exit "$STUB_DPKG_S_RC"; fi
        p="${2:-}"; [[ "$p" == "--" ]] && p="${3:-}"
        pkgs=stubpkg
        if [[ -n "${STUB_OWNED_MULTI:-}" ]]; then pkgs="stubpkg-a, stubpkg-b"; fi
        found=0
        if [[ -n "${STUB_OWNED:-}" && -f "$STUB_OWNED" ]]; then
          while IFS= read -r o; do
            [[ -n "$o" ]] || continue
            case "$p" in
              *[*?[\\]*) [[ "$o" == $p ]] || continue ;;      # glob (bash's matches like fnmatch)
              /*) [[ "$o" == "${p%/}" ]] || continue ;;      # literal lookup
              *) [[ "$o" == *"$p"* ]] || continue ;;        # substring
            esac
            echo "$pkgs: $o"
            found=1
          done < "$STUB_OWNED"
        fi
        if [[ $found -eq 1 ]]; then exit 0; fi
        echo "dpkg-query: no path found matching pattern $p" >&2
        exit 1
        ;;
      -W)
        if [[ -n "${STUB_DPKG_W_RC:-}" ]]; then echo "dpkg-query: error: stub failure" >&2; exit "$STUB_DPKG_W_RC"; fi
        # Answers any -W query with a Conffiles-shaped listing of STUB_OWNED.
        if [[ -n "${STUB_OWNED:-}" && -f "$STUB_OWNED" ]]; then
          while IFS= read -r p; do
            [[ -n "$p" ]] && echo " $p 00000000000000000000000000000000"
          done < "$STUB_OWNED"
        fi
        exit 0
        ;;
    esac
    exit 0
    ;;
  dpkg)
    case "${1:-}" in
      --get-selections)
        if [[ -n "${STUB_INSTALLED:-}" && -f "$STUB_INSTALLED" ]]; then
          awk 'NF == 1 { print $1 "\tinstall"; next } NF > 1 { print }' "$STUB_INSTALLED"
        fi
        ;;
      --set-selections) cat >> "$STUB_STATE/dpkg-set-selections.stdin" ;;
      --merge-avail) cat >> "$STUB_STATE/dpkg-merge-avail.stdin" ;;
    esac
    exit 0
    ;;
  apt-get)
    if [[ "${1:-}" == "update" && -n "${STUB_APT_FAIL_URL:-}" ]] \
       && { [[ -z "${ROOT:-}" || "${ROOT%/}" == "" ]] \
            || cat "${ROOT%/}/etc/apt/sources.list" "${ROOT%/}"/etc/apt/sources.list.d/* 2> /dev/null \
                 | grep -qF -- "$STUB_APT_FAIL_URL"; }; then
      echo "E: The repository '${STUB_APT_FAIL_URL} stub Release' does not have a Release file." >&2
      exit 100
    fi
    need="${STUB_APT_NEEDS_REMOVE:-}"
    if [[ -z "$need" && -n "${STUB_APT_NEEDS_REMOVE_AFTER_UPDATE:-}" ]] \
       && grep -qx 'apt-get update' "$STUB_STATE/calls.log"; then
      need=$STUB_APT_NEEDS_REMOVE_AFTER_UPDATE
    fi
    if [[ " $* " == *" dselect-upgrade "* && -n "$need" ]]; then
      if [[ " $* " == *" --no-remove "* ]]; then
        echo "E: Packages need to be removed but remove is disabled." >&2
        exit 100
      fi
      echo "Removing ${need} ..."
    fi
    if [[ " $* " == *" -s "* ]]; then
      if [[ -n "${STUB_APT_SIM_RC:-}" ]]; then echo "E: stub simulation failure" >&2; exit "$STUB_APT_SIM_RC"; fi
      if [[ " $* " == *" dselect-upgrade "* && -n "${STUB_APT_SIM_UPGRADE:-}" ]]; then cat "$STUB_APT_SIM_UPGRADE"; fi
      if [[ " $* " == *" install "* && -n "${STUB_APT_SIM_INSTALL:-}" ]]; then cat "$STUB_APT_SIM_INSTALL"; fi
    fi
    exit 0
    ;;
  apt-cache)
    if [[ "${1:-}" == "dumpavail" ]]; then printf 'Package: stub-package\nVersion: 1.0\n\n'; fi
    if [[ "${1:-}" == "policy" ]]; then
      shift
      if [[ -n "${STUB_APT_POLICY_RC:-}" ]]; then echo "E: stub policy failure" >&2; exit "$STUB_APT_POLICY_RC"; fi
      cand="Kandidat:"
      if [[ "${LC_ALL:-}" == C ]]; then cand="Candidate:"; fi
      if [[ $# -eq 0 ]]; then
        printf 'Package files:\n 100 /var/lib/dpkg/status\n     release a=now\n'
        if [[ -z "${STUB_APT_NOLISTS:-}" ]]; then
          printf ' 500 http://deb.debian.org/debian trixie/main amd64 Packages\n     release o=Debian,n=trixie\n'
        fi
        printf 'Pinned packages:\n'
      fi
      for a in "$@"; do
        [[ "$a" == -* || -n "${STUB_APT_NOLISTS:-}" ]] && continue
        for u in ${STUB_APT_UNKNOWN:-}; do [[ "$u" == "$a" ]] && continue 2; done
        printf '%s:\n  Installed: (none)\n  %s 1.0-1\n  Version table:\n' "$a" "$cand"
      done
    fi
    exit 0
    ;;
  chpasswd)
    acct_fail "$@"
    cat >> "$STUB_STATE/chpasswd.stdin"
    exit 0
    ;;
  useradd)
    # useradd [-u UID] [-g GID] [-d HOME] [-s SHELL] [-M] ... NAME
    acct_fail "$@"
    uid="" gid="" home="" shell="" user=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -u) uid=$2; shift 2 ;;
        -g) gid=$2; shift 2 ;;
        -d) home=$2; shift 2 ;;
        -s) shell=$2; shift 2 ;;
        -G|-c|-p|-K) shift 2 ;;
        -*) shift ;;
        *) user=$1; shift ;;
      esac
    done
    r="$(safe_root)" || exit 1
    echo "${user}:x:${uid}:${gid}::${home}:${shell}" >> "$r/etc/passwd"
    exit 0
    ;;
  groupadd)
    # groupadd -g GID NAME
    acct_fail "$@"
    gid="" grp=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -g) gid=$2; shift 2 ;;
        -*) shift ;;
        *) grp=$1; shift ;;
      esac
    done
    r="$(safe_root)" || exit 1
    echo "${grp}:x:${gid}:" >> "$r/etc/group"
    exit 0
    ;;
  usermod)
    acct_fail "$@"
    if [[ "${1:-}" == "-aG" && $# -eq 3 ]]; then
      r="$(safe_root)" || exit 1
      acct_members "$r/etc/group" "$2" "$3" add
    fi
    exit 0
    ;;
  userdel)
    acct_fail "$@"
    r="$(safe_root)" || exit 1
    u="${*: -1}"
    if [[ -n "${STUB_USERGROUPS:-}" ]]; then
      # As the real one with USERGROUPS_ENAB: the user's same-named primary
      # group goes too, unless it has members.
      ug="$(awk -F: -v n="$u" '$1 == n { print $4; exit }' "$r/etc/passwd")"
      if awk -F: -v n="$u" -v g="$ug" '$1 == n && $3 == g && $4 == "" { f = 1 } END { exit !f }' "$r/etc/group"; then
        acct_drop "$r/etc/group" "$u"
      fi
    fi
    acct_drop "$r/etc/passwd" "$u"
    exit 0
    ;;
  groupdel)
    acct_fail "$@"
    r="$(safe_root)" || exit 1
    acct_drop "$r/etc/group" "${*: -1}"
    exit 0
    ;;
  gpasswd)
    acct_fail "$@"
    if [[ "${1:-}" == "-d" && $# -eq 3 ]]; then
      r="$(safe_root)" || exit 1
      acct_members "$r/etc/group" "$3" "$2" del
    fi
    exit 0
    ;;
  docker)
    case "${1:-} ${2:-}" in
      "volume create")
        v="${*: -1}"
        r="$(safe_root)" || exit 1
        # 0755 whatever the caller's umask, as docker makes it.
        (umask 022 && mkdir -p "$r/var/lib/docker/volumes/$v/_data")
        echo "$v"
        exit 0
        ;;
      "volume ls")
        if [[ -n "${ROOT:-}" && "${ROOT%/}" != "" && -d "${ROOT%/}/var/lib/docker/volumes" ]]; then
          for d in "${ROOT%/}"/var/lib/docker/volumes/*/_data; do
            [[ -d "$d" ]] || continue
            d="${d%/_data}"
            echo "${d##*/}"
          done
        fi
        exit 0
        ;;
      "volume rm")
        v="${*: -1}"
        r="$(safe_root)" || exit 1
        rm -rf -- "$r/var/lib/docker/volumes/$v"
        exit 0
        ;;
      "volume inspect")
        v="${*: -1}"
        r="$(safe_root)" || exit 1
        (umask 022 && mkdir -p "$r/var/lib/docker/volumes/$v/_data")
        echo "$r/var/lib/docker/volumes/$v/_data"
        exit 0
        ;;
    esac
    if [[ "${1:-}" == "ps" ]]; then
      for a in "$@"; do
        if [[ "$a" == volume=* ]]; then
          v="${a#volume=}"
          for u in ${STUB_DOCKER_INUSE:-}; do
            if [[ "$u" == "$v" ]]; then echo "0123456789ab"; fi
          done
        fi
      done
    fi
    exit 0
    ;;
  systemctl)
    if [[ -n "${STUB_SYSTEMCTL_KILL:-}" && "$*" == "${STUB_SYSTEMCTL_KILL#* }" ]]; then
      kill -s "${STUB_SYSTEMCTL_KILL%% *}" "$PPID" "$$"
    fi
    if [[ -n "${STUB_SYSTEMCTL_FAIL:-}" && "$*" == "$STUB_SYSTEMCTL_FAIL" ]]; then exit 1; fi
    if [[ "$*" == "${STUB_SYSTEMCTL_FAIL_ONCE:-}" ]] && unit_down "${*: -1}"; then exit 1; fi
    if [[ "${1:-}" == "is-active" ]]; then
      if unit_down "${*: -1}"; then exit 3; fi
      for u in ${STUB_SYSTEMCTL_INACTIVE:-}; do
        if [[ "$u" == "${*: -1}" ]]; then exit 3; fi
      done
      exit 0
    fi
    if [[ "${1:-}" == "cat" ]]; then
      for u in ${STUB_SYSTEMCTL_NOUNIT:-}; do
        if [[ "$u" == "${*: -1}" ]]; then echo "No files found for ${*: -1}." >&2; exit 1; fi
      done
      exit 0
    fi
    if [[ "${1:-}" == "show" ]]; then
      e=4102444800
      for u in ${STUB_SYSTEMCTL_SINCE:-}; do
        if [[ "${u%%=*}" == "${*: -1}" ]]; then e="${u#*=}"; fi
      done
      if [[ -n "$e" ]]; then date -u -d "@$e" '+%a %Y-%m-%d %H:%M:%S.000000 UTC'; else echo; fi
      exit 0
    fi
    if [[ "${1:-}" == "is-enabled" ]]; then
      for u in ${STUB_SYSTEMCTL_DISABLED:-}; do
        if [[ "$u" == "${*: -1}" ]]; then exit 1; fi
      done
      exit 0
    fi
    if [[ -n "${STUB_SYSTEMCTL_LINKS:-}" && "${1:-}" == "enable" ]]; then
      r="$(safe_root)" || exit 1
      mkdir -p "$r/etc/systemd/system/multi-user.target.wants"
      ln -sfn "/etc/systemd/system/${*: -1}" "$r/etc/systemd/system/multi-user.target.wants/${*: -1}"
    fi
    exit 0
    ;;
  ss)
    if [[ -n "${STUB_SS_FAIL:-}" ]]; then exit 1; fi
    ports="${STUB_SS_PORTS:-22}"
    if [[ -n "${STUB_SS_LATER:-}" ]] \
       && (( $(grep -c '^ss ' "$STUB_STATE/calls.log") >= ${STUB_SS_LATER%% *} )); then
      ports="${STUB_SS_LATER#* }"
    fi
    if unit_down ssh; then ports=none; fi
    for p in $ports; do
      [[ "$p" == none ]] && continue
      echo "LISTEN 0      128             [::]:$p             [::]:*    users:((\"sshd\",pid=100,fd=3))"
    done
    echo "LISTEN 0      4096           [::1]:53             [::]:*    users:((\"systemd-resolve\",pid=90,fd=14))"
    exit 0
    ;;
  ip)
    if [[ -n "${STUB_IP_FAIL:-}" ]]; then exit 1; fi
    echo "1: lo    inet6 ::1/128 scope host noprefixroute"
    for a in ${STUB_IP_ADDRS:-}; do
      if [[ "$a" == *:* ]]; then echo "2: eth0    inet6 $a/64 scope global"; else echo "2: eth0    inet $a/24 brd + scope global eth0"; fi
    done
    exit 0
    ;;
esac
# ufw and anything else: record the call, succeed.
exit 0
STUB
  } > "$bin/.hk-stub"
  chmod 755 "$bin/.hk-stub"

  # ssh-keygen is stubbed only so that a call to it would show in calls.log:
  # the runner must print `ssh-keygen -R <host>` as an instruction, never run it.
  for n in apt-get apt-cache dpkg dpkg-query useradd usermod chpasswd systemctl sshd visudo docker ufw ssh-keygen \
           groupadd userdel groupdel gpasswd ss ip; do
    ln -sf .hk-stub "$bin/$n"
  done
}
