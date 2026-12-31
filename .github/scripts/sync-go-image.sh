#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 OpenSerbia
# SPDX-License-Identifier: MIT
set -euo pipefail

go_version=$(jq -er '
  [.packages | keys[] | capture("^github:openserbia/go-flake#go_(?<pin>[0-9]+_[0-9]+_[0-9]+)$").pin]
  | if length == 1 then .[0] | gsub("_"; ".") else error("expected one Go pin in devbox.json") end
' devbox.json)
docker_version=$(sed -n 's/^ARG GO_VERSION=//p' Dockerfile)
if [[ ! $docker_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Expected one ARG GO_VERSION in Dockerfile" >&2
  exit 1
fi

case ${1:---check} in
  --check)
    if [[ $docker_version != "$go_version" ]]; then
      echo "Dockerfile Go $docker_version differs from Devbox Go $go_version" >&2
      exit 1
    fi
    ;;
  --write)
    if [[ $docker_version != "$go_version" ]]; then
      # The flake can have a patch before both Docker Hub images are available.
      if ! docker buildx imagetools inspect "docker.io/library/golang:$go_version" --raw \
        | jq -e '[.manifests[].platform | select(.os == "linux") | .architecture]
                 | (index("amd64") != null and index("arm64") != null)' >/dev/null; then
        echo "Could not verify golang:$go_version for Linux amd64 and arm64" >&2
        exit 1
      fi
      sed -i -E "s/^ARG GO_VERSION=.*/ARG GO_VERSION=$go_version/" Dockerfile
    fi
    ;;
  *)
    echo "Usage: $0 [--check|--write]" >&2
    exit 2
    ;;
esac
