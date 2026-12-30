# A "server" for the end-to-end tests: Ubuntu with systemd and sshd in a container, and a user that has sudo.
# DOCKER=no leaves Docker out, for the test in which `flint setup` installs it.
FROM ubuntu:24.04
ARG DOCKER=yes
RUN apt-get update -q \
 && if [ "$DOCKER" = yes ]; then docker="docker.io curl"; fi \
 && DEBIAN_FRONTEND=noninteractive apt-get install -yq systemd systemd-sysv dbus openssh-server sudo socat iproute2 ${docker:-} \
 && apt-get clean \
 && useradd --create-home --shell /bin/bash deploy \
 && echo 'deploy ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/deploy \
 && install -d -o deploy -m 700 /home/deploy/.ssh \
 && systemctl enable ssh
COPY registry.service /etc/systemd/system/
RUN systemctl enable registry
COPY daemon.json /etc/docker/daemon.json
STOPSIGNAL SIGRTMIN+3
VOLUME /var/lib/docker /var/lib/containerd
CMD ["/sbin/init"]
