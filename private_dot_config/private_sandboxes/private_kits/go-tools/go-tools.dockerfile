# syntax=docker/dockerfile:1
# Overlay for the go-tools kit: golangci-lint, gosec and govulncheck in /go/bin,
# owned by the agent (uid 1000). It runs once when the kit is built, and sbx
# caches the result, so a new sandbox does not download or build them again.
#
# The build stage is a plain Debian with curl, pinned by digest. It gets its own
# Go toolchain from the same download and SHA-256 check as the go kit (the kit
# order does not put that toolchain into this build), only to build
# govulncheck. Nothing from the build stage reaches the overlay except the three
# binaries. golangci-lint and gosec are static release binaries. govulncheck is
# built with cgo off: this stage may have a C compiler, the sandbox has none.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0 AS build
ARG TARGETARCH
ARG GO_VERSION
ARG GOLANGCI_LINT_VERSION
ARG GOSEC_VERSION
ARG GOVULNCHECK_VERSION

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl \
 && rm -rf /var/lib/apt/lists/*

RUN set -eu; \
    case "$TARGETARCH" in \
      amd64 | arm64) ;; \
      *) echo "go-tools: unsupported architecture $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    mkdir -p /out/go/bin

# golangci-lint, from its GitHub release, checked against the release checksums file.
RUN set -eu; \
    v="$GOLANGCI_LINT_VERSION"; \
    dir="golangci-lint-$v-linux-$TARGETARCH"; \
    asset="$dir.tar.gz"; \
    url="https://github.com/golangci/golangci-lint/releases/download/v$v"; \
    tmp=$(mktemp -d); \
    curl -fsSL -o "$tmp/$asset" "$url/$asset"; \
    curl -fsSL -o "$tmp/checksums.txt" "$url/golangci-lint-$v-checksums.txt"; \
    want=$(awk -v a="$asset" '$2 == a { print $1 }' "$tmp/checksums.txt"); \
    have=$(sha256sum "$tmp/$asset" | cut -d' ' -f1); \
    if [ -z "$want" ] || [ "$want" != "$have" ]; then \
      echo "golangci-lint: checksum of $asset is missing or does not match the checksums file" >&2; \
      exit 1; \
    fi; \
    tar -xzf "$tmp/$asset" -C "$tmp" "$dir/golangci-lint"; \
    install -m 0755 "$tmp/$dir/golangci-lint" /out/go/bin/golangci-lint

# gosec, from its GitHub release, checked against the release checksums file.
RUN set -eu; \
    v="$GOSEC_VERSION"; \
    asset="gosec_${v}_linux_${TARGETARCH}.tar.gz"; \
    url="https://github.com/securego/gosec/releases/download/v$v"; \
    tmp=$(mktemp -d); \
    curl -fsSL -o "$tmp/$asset" "$url/$asset"; \
    curl -fsSL -o "$tmp/checksums.txt" "$url/gosec_${v}_checksums.txt"; \
    want=$(awk -v a="$asset" '$2 == a { print $1 }' "$tmp/checksums.txt"); \
    have=$(sha256sum "$tmp/$asset" | cut -d' ' -f1); \
    if [ -z "$want" ] || [ "$want" != "$have" ]; then \
      echo "gosec: checksum of $asset is missing or does not match the checksums file" >&2; \
      exit 1; \
    fi; \
    tar -xzf "$tmp/$asset" -C "$tmp" gosec; \
    install -m 0755 "$tmp/gosec" /out/go/bin/gosec

# A Go toolchain for the govulncheck build only, same download and check as the go kit.
RUN set -eu; \
    asset="go${GO_VERSION}.linux-${TARGETARCH}.tar.gz"; \
    url="https://dl.google.com/go/${asset}"; \
    tmp=$(mktemp -d); \
    curl -fsSL -o "$tmp/$asset" "$url"; \
    want=$(curl -fsSL "${url}.sha256"); \
    have=$(sha256sum "$tmp/$asset" | cut -d' ' -f1); \
    if [ -z "$want" ] || [ "$want" != "$have" ]; then \
      echo "go-tools: checksum of ${asset} is missing or does not match ${url}.sha256" >&2; \
      exit 1; \
    fi; \
    tar -xzf "$tmp/$asset" -C /usr/local --no-same-owner

# govulncheck publishes no release binaries, so it is built from source. The
# module proxy and checksum database verify what is built.
RUN set -eu; \
    export PATH="/usr/local/go/bin:$PATH" CGO_ENABLED=0 GOBIN=/out/go/bin \
           GOPATH=/tmp/gopath GOCACHE=/tmp/gocache; \
    go install "golang.org/x/vuln/cmd/govulncheck@v${GOVULNCHECK_VERSION}"; \
    test -x /out/go/bin/govulncheck

# The overlay. A mixin's directory entries replace the base's, owner included,
# so /go and /go/bin are shipped with their owner set here, the same as the go kit.
FROM scratch
COPY --from=build --chown=1000:1000 /out/go /go
