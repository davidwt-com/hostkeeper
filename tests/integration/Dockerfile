# A throwaway Debian userland for tests/integration/run.sh: the restore
# runner runs in it as real root, with the real account tools, rsync, tar,
# dpkg, apt, sshd and the sudoers checker. Built locally, never pushed.
#
#   docker build --build-arg RELEASE=trixie -f Dockerfile .
ARG RELEASE=trixie
FROM debian:${RELEASE}

# The packages the runner and its checks need (openssh-server for sshd -t,
# sudo for the sudoers check, iproute2 for the ssh gate's address list), plus
# ufw, whose shipped rule files the test reads to confirm the chain names the
# runner's services phase expects.
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      rsync openssh-server sudo perl ca-certificates ufw iproute2 \
 && rm -rf /var/lib/apt/lists/*

# sshd -t refuses to run without its privilege separation directory, which
# systemd's tmpfiles creates on a booted host.
RUN mkdir -p /run/sshd
