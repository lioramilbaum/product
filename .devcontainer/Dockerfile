FROM mcr.microsoft.com/devcontainers/base:3.0.14-ubuntu24.04@sha256:88171bb581e19bbb45db77a16a3a5475e2f9ddce025b044c2e5a69a6a1e24fa1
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

# kind and Flux run the fixture (make fixture), which stands in for the site's platform. Each "# renovate:" marker sits
# directly above its ARG, as for OCM. The values match the application's devcontainer, whose CI runs kind the same way.
ARG KIND_VERSION=v0.33.0
# renovate: kind-linux-amd64 v0.33.0
ARG KIND_SHA256_LINUX_AMD64=aee6151561422756b764a4ae28e7f44cda5af5a9eead3cc9985112b1de8d8e0d
# renovate: kind-linux-arm64 v0.33.0
ARG KIND_SHA256_LINUX_ARM64=20022bee6cfcd5086cb7234d218e3454e6090022f2a8f55d1fa7fcf42c3867a2
RUN set -eux; arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) kind_sha="$KIND_SHA256_LINUX_AMD64" ;; \
      arm64) kind_sha="$KIND_SHA256_LINUX_ARM64" ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL -o /tmp/kind "https://github.com/kubernetes-sigs/kind/releases/download/${KIND_VERSION}/kind-linux-${arch}"; \
    echo "${kind_sha}  /tmp/kind" | sha256sum -c -; \
    install -m 0755 /tmp/kind /usr/local/bin/kind; \
    rm -f /tmp/kind; \
    kind version

ARG FLUX_VERSION=v2.10.2
# renovate: flux-linux-amd64 v2.10.2
ARG FLUX_SHA256_LINUX_AMD64=bb8d4e122bbd22224ecbbd519e0ef65d74e2468410f4293ad56926d1db769544
# renovate: flux-linux-arm64 v2.10.2
ARG FLUX_SHA256_LINUX_ARM64=08465ab8689552fa14cf595e83ce643f2a8576eb8b01251d7d7e5604302a82c6
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) sha="$FLUX_SHA256_LINUX_AMD64" ;; \
      arm64) sha="$FLUX_SHA256_LINUX_ARM64" ;; \
      *) echo "unsupported architecture: $arch"; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/fluxcd/flux2/releases/download/${FLUX_VERSION}/flux_${FLUX_VERSION#v}_linux_${arch}.tar.gz" \
      -o /tmp/flux.tar.gz; \
    echo "${sha}  /tmp/flux.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/flux.tar.gz -C /usr/local/bin flux; \
    rm /tmp/flux.tar.gz; \
    flux version --client
