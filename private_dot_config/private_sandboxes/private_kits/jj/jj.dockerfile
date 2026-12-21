# syntax=docker/dockerfile:1
# Overlay for the jj kit: the jj binary in /usr/local/bin. It runs once when the
# kit is built, and sbx caches the result, so a new sandbox does not download jj
# again and does not call the GitHub API on every create.
#
# The overlay ships to /usr/local/bin, not to ~/.local/bin: a mixin must not
# ship /home/agent with another owner than uid 1000, and its directory entries
# replace the base's. /usr/local/bin is on the PATH of the v3 workloads.
#
# The build stage is a plain Debian with curl and jq, pinned by digest. Nothing
# from it reaches the overlay except the jj binary.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS build
ARG TARGETARCH
ARG JJ_VERSION

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl jq \
 && rm -rf /var/lib/apt/lists/*

# The release has no checksum file, so the digest field that the GitHub API gives
# for every asset is used. A release from before GitHub added digests has none,
# and the build fails here. The API allows 60 calls an hour without a token, one
# per build.
RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) arch=x86_64 ;; \
      arm64) arch=aarch64 ;; \
      *) echo "jj: unsupported architecture $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    v="$JJ_VERSION"; \
    asset="jj-v${v}-${arch}-unknown-linux-musl.tar.gz"; \
    tmp=$(mktemp -d); \
    curl -fsSL -o "$tmp/$asset" "https://github.com/jj-vcs/jj/releases/download/v${v}/${asset}"; \
    want=$(curl -fsSL "https://api.github.com/repos/jj-vcs/jj/releases/tags/v${v}" \
      | jq -r --arg a "$asset" '.assets[] | select(.name == $a) | .digest // empty'); \
    want=${want#sha256:}; \
    have=$(sha256sum "$tmp/$asset" | cut -d' ' -f1); \
    if [ -z "$want" ] || [ "$want" != "$have" ]; then \
      echo "jj: checksum of $asset is missing or does not match the GitHub release digest" >&2; \
      exit 1; \
    fi; \
    mkdir -p /out/usr/local/bin; \
    tar -xzf "$tmp/$asset" -C /out/usr/local/bin --no-same-owner ./jj; \
    test -x /out/usr/local/bin/jj; \
    if [ "$(dpkg --print-architecture)" = "$TARGETARCH" ]; then \
      /out/usr/local/bin/jj --version; \
    fi

# The overlay. Everything here is root-owned, like the directories it lands in.
FROM scratch
COPY --from=build /out/ /
