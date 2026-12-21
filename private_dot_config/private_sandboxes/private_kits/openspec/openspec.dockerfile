# syntax=docker/dockerfile:1
# Overlay for the openspec kit: the OpenSpec CLI binary in /usr/local/bin. It
# runs once when the kit is built, and sbx caches the result, so a new sandbox
# does not download it again.
#
# The overlay ships to /usr/local/bin, not to ~/.local/bin: a mixin must not
# ship /home/agent with another owner than uid 1000, and its directory entries
# replace the base's. /usr/local/bin is on the PATH of the v3 workloads.
#
# The build stage is a plain Debian with curl, pinned by digest. Nothing from it
# reaches the overlay except the openspec binary. The glibc build is used, as in
# the old install hook: the musl build needs the musl loader and libstdc++,
# which the sandbox image lacks.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS build
ARG TARGETARCH
ARG OPENSPEC_VERSION

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*

# The tarball is searched for an executable named openspec at its top or one
# folder down, and the build fails with a clear message if there is none.
RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) arch=x64 ;; \
      arm64) arch=arm64 ;; \
      *) echo "openspec: unsupported architecture $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    v="$OPENSPEC_VERSION"; \
    asset="openspec-linux-$arch.tar.gz"; \
    url="https://github.com/Fission-AI/OpenSpec/releases/download/v$v"; \
    tmp=$(mktemp -d); \
    curl -fsSL -o "$tmp/$asset" "$url/$asset"; \
    curl -fsSL -o "$tmp/SHA256SUMS" "$url/SHA256SUMS"; \
    want=$(grep -F "$asset" "$tmp/SHA256SUMS" | cut -d' ' -f1); \
    have=$(sha256sum "$tmp/$asset" | cut -d' ' -f1); \
    if [ -z "$want" ] || [ "$want" != "$have" ]; then \
      echo "openspec: checksum of $asset is missing or does not match SHA256SUMS" >&2; \
      exit 1; \
    fi; \
    mkdir "$tmp/x"; \
    tar -xzf "$tmp/$asset" -C "$tmp/x" --no-same-owner; \
    bin=; \
    for f in "$tmp/x/openspec" "$tmp/x"/*/openspec; do \
      if [ -f "$f" ]; then \
        bin=$f; \
        break; \
      fi; \
    done; \
    if [ -z "$bin" ]; then \
      echo "openspec: no file named openspec in $asset" >&2; \
      exit 1; \
    fi; \
    mkdir -p /out/usr/local/bin; \
    cp "$bin" /out/usr/local/bin/openspec; \
    chmod 755 /out/usr/local/bin/openspec; \
    if [ "$(dpkg --print-architecture)" = "$TARGETARCH" ]; then \
      /out/usr/local/bin/openspec --version; \
    fi

# The overlay. Everything here is root-owned, like the directories it lands in.
FROM scratch
COPY --from=build /out/ /
