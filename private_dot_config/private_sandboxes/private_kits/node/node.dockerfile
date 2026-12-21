# syntax=docker/dockerfile:1
# Overlay for the node kit: Node.js with npm and npx in /usr/local, and the one
# system library node needs and the sandbox image lacks, libatomic. It runs once
# when the kit is built, and sbx caches the result, so a new sandbox does not
# download Node.js again.
#
# The build stage is a plain Debian with curl, pinned by digest. Nothing from it
# reaches the overlay except the Node.js tree and libatomic. The download and
# the SHA-256 check are the ones the install hook used. The tarball is unpacked
# in a temporary folder first, and only bin, include, lib and share are shipped,
# so its LICENSE, README.md and CHANGELOG.md do not land in /usr/local.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS build
ARG TARGETARCH
ARG NODE_VERSION

# libatomic1 is installed here for two reasons: node does not start without it,
# so the checks below need it, and its library files are what is shipped. The
# Docker Hardened Debian sandbox image has no libatomic. The Debian package comes
# from the same release (trixie) as the sandbox image.
RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl libatomic1 \
 && rm -rf /var/lib/apt/lists/*

RUN set -eu; \
    case "$TARGETARCH" in \
      amd64) arch=x64 ;; \
      arm64) arch=arm64 ;; \
      *) echo "node: unsupported architecture $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    asset="node-v${NODE_VERSION}-linux-${arch}.tar.gz"; \
    url="https://nodejs.org/dist/v${NODE_VERSION}"; \
    tmp=$(mktemp -d); \
    curl -fsSL -o "$tmp/$asset" "$url/$asset"; \
    curl -fsSL -o "$tmp/SHASUMS256.txt" "$url/SHASUMS256.txt"; \
    want=$(awk -v a="$asset" '$2 == a { print $1 }' "$tmp/SHASUMS256.txt"); \
    have=$(sha256sum "$tmp/$asset" | cut -d' ' -f1); \
    if [ -z "$want" ] || [ "$want" != "$have" ]; then \
      echo "node: checksum of $asset is missing or does not match SHASUMS256.txt" >&2; \
      exit 1; \
    fi; \
    mkdir "$tmp/x" /out; \
    tar -xzf "$tmp/$asset" -C "$tmp/x" --strip-components=1 --no-same-owner; \
    mkdir -p /out/usr/local; \
    cp -a "$tmp/x/bin" "$tmp/x/include" "$tmp/x/lib" "$tmp/x/share" /out/usr/local/; \
    for f in $(dpkg -L libatomic1 | grep -E '/libatomic\.so\.1(\.[0-9.]+)?$'); do \
      cp -a --parents "$f" /out/; \
    done; \
    ls /out/usr/lib/*/libatomic.so.1 >/dev/null; \
    if [ "$(dpkg --print-architecture)" = "$TARGETARCH" ]; then \
      PATH="/out/usr/local/bin:$PATH"; \
      node --version; \
      npm --version; \
    fi

# The overlay. A mixin's directory entries replace the base's, owner included.
# Everything here is root-owned, like the directories it lands in.
FROM scratch
COPY --from=build /out/ /
