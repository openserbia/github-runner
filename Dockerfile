# SPDX-FileCopyrightText: 2026 OpenSerbia
# SPDX-License-Identifier: MIT
# github-runner — a GitHub Actions self-hosted runner on Chainguard Wolfi (glibc,
# daily-patched, minimal) + devbox, docker (CLI + buildx), git/git-lfs and gh,
# and a Go JIT-registration entrypoint (cmd/runner-entrypoint). Published
# multi-arch (amd64 + arm64).
#
# No Go, go-task, yq or docker compose, and no separate Node: every openserbia
# workflow on these runners gets its toolchain from the repo's devbox.json
# (`devbox run -- task ...`), so image copies were dead weight (~280 MiB).
# `node` on PATH is the runner's own bundled node24.
#
# The actions/runner agent bundles its OWN trimmed .NET runtime + node24 (node20 pruned below);
# we add only the native libs it loads (icu/krb5/openssl/zlib/lttng-ust/...).
# Because the Go entrypoint replaced myoung34's bash registration, we don't need
# the myoung34/Ubuntu base at all — Wolfi drops the linux-libc-dev kernel-header
# CVE noise, the `apt upgrade` step, AND the git-lfs recompile (Wolfi's git-lfs
# is already built against a patched Go).
#
# The weekly rebuild pulls fresh Wolfi packages from the rolling base image.

# Keep both builders on the same patch as the Devbox Go toolchain.
ARG GO_VERSION=1.27.5

# ---- entrypoint builder ----------------------------------------------------
# Compiles the Go registration entrypoint to a static, dependency-free binary
# (`go test`/`go vet` run here too, so a failure fails the image build).
# Cache mounts keep the module and build caches across builds without baking
# them into a layer (GOPATH is /go in the golang image, HOME is /root).
FROM golang:${GO_VERSION} AS entrypoint-build
WORKDIR /src
ENV GOTOOLCHAIN=local
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod \
    go mod download
COPY cmd ./cmd
COPY internal ./internal
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 go vet ./... \
 && CGO_ENABLED=0 go test ./... \
 && CGO_ENABLED=0 go build -trimpath -tags netgo,osusergo -ldflags="-s -w" \
    -o /runner-entrypoint ./cmd/runner-entrypoint

# ---- devbox builder --------------------------------------------------------
# Build devbox from its pinned source with the same patched Go as the entrypoint.
# The clone is checked against the tag's commit, and devbox's go.sum verifies deps.
# Telemetry/Sentry keys from upstream's goreleaser config are deliberately unset.
FROM golang:${GO_VERSION} AS devbox-build
ARG DEVBOX_VERSION=0.23.3
ARG DEVBOX_COMMIT=7b9438b734469fe2d80ed0f47875cd88f70fc705
RUN git -c advice.detachedHead=false clone -q --depth 1 --branch "${DEVBOX_VERSION}" \
      https://github.com/jetify-com/devbox /src \
 && test "$(git -C /src rev-parse HEAD)" = "${DEVBOX_COMMIT}"
WORKDIR /src
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    GOTOOLCHAIN=local CGO_ENABLED=0 go build -mod=readonly -trimpath \
      -ldflags="-s -w -X go.jetify.com/devbox/internal/build.Version=${DEVBOX_VERSION}" \
      -o /devbox ./cmd/devbox

# ---- runtime ---------------------------------------------------------------
# hadolint ignore=DL3007
FROM cgr.dev/chainguard/wolfi-base:latest

# Pinned (deliberate-bump) versions for the bits NOT delivered via Wolfi's repo.
# Each download below is SHA-256 checked (devbox: commit-pinned, above).
# CI supplies the latest stable runner and digests for published images.
# Direct Docker builds use these fallback pins.
ARG RUNNER_VERSION=2.339.1
ARG RUNNER_SHA256_X64=54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f
ARG RUNNER_SHA256_ARM64=e281e58381a03c67a5f4387b0323ac57c879e24872a46e14570b1ef0690f49d0
LABEL org.opencontainers.image.version="${RUNNER_VERSION}"
# Node 24 that runs every JS action, replacing the runner's bundled node24 (see
# the runner RUN below). Stays on 24: the runner has no node26 handler.
ARG NODE_VERSION=24.24.0
# The Node 24 archive still ships npm with tar 7. The bundled tar 8 port can
# be removed once the official Node distribution ships a patched npm bundle.
ARG NPM_TAR_VERSION=8.2.3
ARG NPM_TAR_SHA256=6daf1985a393659648aa9a3a7d845fb5157f88cb511437a943008ccecae65ea8

# Runtime deps, installed first with the default /bin/sh (wolfi-base has no bash):
#  - native libs the bundled .NET runner loads (krb5/libssl3/zlib/lttng-ust/
#    libstdc++/libgcc/libicu78). libicu78 is Wolfi's current ICU; the generic
#    icu-libs package lags at ICU 75. .NET probes for any libicuuc.so.N, and
#    Runner.Listener aborts without ICU, which the smoke test catches.
#    libssl3 is explicit because .NET 8 loads libssl.so.3, and openssl now
#    resolves to openssl-4.0 (libssl.so.4); today only libldap pulls libssl3.
#  - tools workflows call outside devbox (git, git-lfs, docker-cli + buildx for
#    BuildKit `docker build`, gh, jq)
#  - bash/curl/xz/dumb-init/ca-certs for the entrypoint, downloads, devbox/Nix, TLS
# Wolfi's rolling repo IS the patch-delivery channel, so versions are unpinned.
# gnutar (GNU tar, overrides busybox tar) + zstd: actions/cache invokes
# `tar --posix` / zstd, which busybox tar can't do — without these, cache
# save/restore fails on every job.
# mount: the Nix installer devbox runs on first use calls `mount -f` when /nix
# is a mount point. Hosts persist /nix as a per-runner volume (so the store
# survives container recreates); without mount every devbox job fails there.
# No openssl-config: Wolfi's openssl now resolves to openssl-4.0, which ships
# /etc/ssl/openssl.cnf itself, and the separate openssl-config (3.3) package
# conflicts with its files, failing every build since 2026-10-09.
# apk upgrade first: packages already in the wolfi-base layer (e.g.
# ca-certificates-bundle) otherwise keep the base image's build, even when the
# repo already ships a fix.
# hadolint ignore=DL3017,DL3018
RUN apk upgrade --no-cache \
 && apk add --no-cache \
      bash curl xz git jq gh gnutar zstd dumb-init ca-certificates-bundle \
      krb5-libs openssl libssl3 zlib libstdc++ libgcc lttng-ust libicu78 \
      git-lfs docker-cli docker-cli-buildx mount

# bash now exists → use it with pipefail so the curl|… downloads below fail fast.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# devbox (built above; Nix provisions on the first `devbox run` in a workflow,
# into the persistent /nix volume).
COPY --from=devbox-build /devbox /usr/local/bin/devbox

# actions/runner agent (arch-aware: x64 / arm64). Bundles its own .NET + nodes.
# Pruned in the same layer (a later RUN rm would not shrink the image):
#  - node20: past its 2026-09-23 removal date; FORCE_JAVASCRIPT_ACTIONS_TO_NODE24
#    below runs `using: node20` actions on node24 instead.
#  - node*_alpine: only used for JS actions inside Alpine `container:` jobs. The
#    agent bind-mounts its externals into job containers through the HOST
#    daemon, where /actions-runner does not exist, so they are unreachable here.
#  - node24: swapped for the official NODE_VERSION build (SHA-256 checked
#    against nodejs.org's SHASUMS256). Runner releases lag Node security
#    releases by weeks, so bump.yml tracks the newest 24.x. Patch npm's tar and
#    migrate its archive callers in the same layer, so only the patched copy
#    ships in the image.
#  - node24/include + docs: C headers for native addons, never used at runtime.
#  - node24 is linked onto PATH as node/npm/npx for ad-hoc `run:` steps.
RUN --mount=type=bind,source=patches/npm-tar-8.patch,target=/tmp/npm-tar-8.patch \
    case "$(uname -m)" in \
      x86_64) rarch=x64 rsum="${RUNNER_SHA256_X64}" ;; \
      aarch64) rarch=arm64 rsum="${RUNNER_SHA256_ARM64}" ;; \
      *) echo "unsupported arch: $(uname -m)" >&2; exit 1 ;; \
    esac \
 && mkdir -p /actions-runner \
 && runner_tgz="actions-runner-linux-${rarch}-${RUNNER_VERSION}.tar.gz" \
 && curl -fsSLO "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/${runner_tgz}" \
 && echo "${rsum}  ${runner_tgz}" | sha256sum -c - \
 && tar -C /actions-runner -xzf "${runner_tgz}" \
 && rm "${runner_tgz}" \
 && rm -rf \
      /actions-runner/externals/node20 \
      /actions-runner/externals/node20_alpine \
      /actions-runner/externals/node24_alpine \
      /actions-runner/externals/node24 \
 && node_tar="node-v${NODE_VERSION}-linux-${rarch}.tar.xz" \
 && curl -fsSLO "https://nodejs.org/dist/v${NODE_VERSION}/${node_tar}" \
 && curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/SHASUMS256.txt" \
    | grep " ${node_tar}\$" | sha256sum -c - \
 && mkdir /actions-runner/externals/node24 \
 && tar -C /actions-runner/externals/node24 --strip-components=1 --wildcards \
      -xJf "${node_tar}" "${node_tar%.tar.xz}/*" \
 && npm_dir=/actions-runner/externals/node24/lib/node_modules/npm \
 && if ! /actions-runner/externals/node24/bin/node -e '\
      const [npm, min] = process.argv.slice(1); \
      const requireFromNpm = require("node:module").createRequire(npm + "/package.json"); \
      process.exitCode = requireFromNpm("semver").gte(requireFromNpm("tar/package.json").version, min) ? 0 : 1; \
    ' "$npm_dir" "$NPM_TAR_VERSION"; then \
      git -C "$npm_dir" apply --whitespace=error /tmp/npm-tar-8.patch \
      && tar_tgz="tar-${NPM_TAR_VERSION}.tgz" \
      && curl -fsSLO "https://registry.npmjs.org/tar/-/${tar_tgz}" \
      && echo "${NPM_TAR_SHA256}  ${tar_tgz}" | sha256sum -c - \
      && tar_dir="$npm_dir/node_modules/tar" \
      && rm -rf "$tar_dir" \
      && mkdir "$tar_dir" \
      && tar -C "$tar_dir" --strip-components=1 -xzf "$tar_tgz" \
      && rm "$tar_tgz"; \
    fi \
 && rm -rf "${node_tar}" \
      /actions-runner/externals/node24/include \
      /actions-runner/externals/node24/share \
      /actions-runner/externals/node24/CHANGELOG.md \
      /actions-runner/externals/node24/README.md \
 && ln -s /actions-runner/externals/node24/bin/node /usr/local/bin/node \
 && ln -s /actions-runner/externals/node24/bin/npm /usr/local/bin/npm \
 && ln -s /actions-runner/externals/node24/bin/npx /usr/local/bin/npx
ENV FORCE_JAVASCRIPT_ACTIONS_TO_NODE24=true

# Go JIT-registration entrypoint — replaces myoung34's bash registration: sets up
# git/registry/Go-module auth, JIT-registers an ephemeral runner (replacing a
# stale same-named one on conflict), then execs the agent. dumb-init stays PID 1
# to reap job subprocess zombies + forward signals. See cmd/runner-entrypoint.
COPY --from=entrypoint-build /runner-entrypoint /usr/local/bin/runner-entrypoint

WORKDIR /actions-runner
ENTRYPOINT ["/usr/bin/dumb-init", "/usr/local/bin/runner-entrypoint"]
