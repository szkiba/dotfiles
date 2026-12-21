# syntax=docker/dockerfile:1
# Overlay for the go kit: the Go toolchain in /usr/local/go and an empty /go
# (bin and pkg/mod) owned by the agent, uid 1000. It runs once when the kit is
# built, and sbx caches the result, so a new sandbox does not download Go again.
#
# The build stage is a plain Debian with curl, pinned by digest. Nothing from it
# reaches the overlay, the last stage is scratch and copies only the Go tree and
# /go. The download and the SHA-256 check are the ones the install hook used.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS build
ARG TARGETARCH
ARG GO_VERSION

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*

RUN set -eu; \
    case "$TARGETARCH" in \
      amd64 | arm64) ;; \
      *) echo "go: unsupported architecture $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    asset="go${GO_VERSION}.linux-${TARGETARCH}.tar.gz"; \
    url="https://dl.google.com/go/${asset}"; \
    tmp=$(mktemp -d); \
    curl -fsSL -o "$tmp/$asset" "$url"; \
    want=$(curl -fsSL "${url}.sha256"); \
    have=$(sha256sum "$tmp/$asset" | cut -d' ' -f1); \
    if [ -z "$want" ] || [ "$want" != "$have" ]; then \
      echo "go: checksum of ${asset} is missing or does not match ${url}.sha256" >&2; \
      exit 1; \
    fi; \
    mkdir -p /out/usr/local; \
    tar -xzf "$tmp/$asset" -C /out/usr/local --no-same-owner; \
    test -x /out/usr/local/go/bin/go; \
    mkdir -p /out/go/bin /out/go/pkg/mod

# The overlay. A mixin's directory entries replace the base's, owner included,
# so /go is shipped with its owner set here.
FROM scratch
COPY --from=build /out/usr/local/go /usr/local/go
COPY --from=build --chown=1000:1000 /out/go /go
ENV GOPATH=/go
