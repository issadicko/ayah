#!/bin/bash
# Tests contre un vrai Linux, dans un conteneur Docker supprimé à la fin.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
name="ayah-test-$$"
trap 'docker rm -f "$name" >/dev/null 2>&1; rm -rf "$work"' EXIT
ssh-keygen -q -t ed25519 -N '' -f "$work/key"
cat > "$work/Dockerfile" <<'DOCKER'
FROM alpine:3.21
RUN apk add --no-cache openssh-server openssh-sftp-server tmux bash procps less \
 && ssh-keygen -A && adduser -D -s /bin/bash moi && passwd -u moi
# Les tests tuent des sessions : sans cette option, OpenSSH bannirait leur adresse 90 s.
CMD ["/usr/sbin/sshd", "-D", "-e", "-o", "PerSourcePenalties=no"]
DOCKER
docker build -q -t ayah-test "$work" >/dev/null
docker run -d --rm --name "$name" -p 127.0.0.1:0:22 ayah-test >/dev/null
docker exec -i "$name" sh -c 'mkdir -p /home/moi/.ssh; cat > /home/moi/.ssh/authorized_keys; chown -R moi /home/moi/.ssh; chmod 700 /home/moi/.ssh; chmod 600 /home/moi/.ssh/*' < "$work/key.pub"
port="$(docker port "$name" 22/tcp | head -1 | sed 's/.*://')"
until nc -z 127.0.0.1 "$port"; do sleep 0.1; done
cd app
AYAH_LINUX_PORT="$port" AYAH_LINUX_KEY="$work/key" MACOSX_DEPLOYMENT_TARGET=14.0 swift test --filter LinuxTests
