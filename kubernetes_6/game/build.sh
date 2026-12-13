#!/bin/bash
set -eu
cd "$(dirname "$0")"
if [ ! -d floppybird ]; then
  git clone https://github.com/nebez/floppybird.git floppybird
  git -C floppybird checkout --detach "$(cat revision.txt)"
fi
test "$(git -C floppybird rev-parse HEAD)" = "$(cat revision.txt)"
docker build -t game-floppy:v1 .
minikube image load game-floppy:v1
