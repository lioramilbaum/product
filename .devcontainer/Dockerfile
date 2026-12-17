FROM mcr.microsoft.com/devcontainers/base:3.0.14-ubuntu24.04
RUN apt-get update && export DEBIAN_FRONTEND=noninteractive \
    && apt-get install -y --no-install-recommends make shellcheck jq curl openssl ca-certificates git python3 python3-yaml \
    && rm -rf /var/lib/apt/lists/*

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# OCM_CLI_VERSION and its two *_SHA256_* ARGs must change together. Each "# renovate: ocm-linux-<arch> <version>" marker
# must sit directly above its ARG and equal OCM_CLI_VERSION.
ARG OCM_CLI_VERSION=v0.26.0
# renovate: ocm-linux-amd64 v0.26.0
ARG OCM_SHA256_LINUX_AMD64=8c163a8d3e047eedffa915440a3d1423166dd33edca650e82d1dfe8df25a83ac
# renovate: ocm-linux-arm64 v0.26.0
ARG OCM_SHA256_LINUX_ARM64=70feeb1934a20502fa388fdd1a0f44e132770ad29622b8364e4c5a454423f0a7

RUN set -eux; arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) ocm_sha="$OCM_SHA256_LINUX_AMD64" ;; \
      arm64) ocm_sha="$OCM_SHA256_LINUX_ARM64" ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL -o /tmp/ocm "https://github.com/open-component-model/open-component-model/releases/download/${OCM_CLI_VERSION}/ocm-linux-${arch}"; \
    echo "${ocm_sha}  /tmp/ocm" | sha256sum -c -; \
    install -m 0755 /tmp/ocm /usr/local/bin/ocm; \
    rm -f /tmp/ocm; \
    ocm version
