# Tools image for Day 1 (scripts/isolated.sh). It holds only what the target's delivery uses: ocm, kubectl, curl, jq,
# openssl. The Product's scripts are mounted at run time, and the image holds no application code and no credentials.
FROM mcr.microsoft.com/devcontainers/base:3.0.14-ubuntu24.04@sha256:88171bb581e19bbb45db77a16a3a5475e2f9ddce025b044c2e5a69a6a1e24fa1
RUN apt-get update && export DEBIAN_FRONTEND=noninteractive \
    && apt-get install -y --no-install-recommends jq curl openssl ca-certificates \
    && rm -rf /var/lib/apt/lists/*

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# OCM_CLI_VERSION and its two *_SHA256_* ARGs must change together, as in .devcontainer/Dockerfile
ARG OCM_CLI_VERSION=v0.26.0
# renovate: ocm-linux-amd64 v0.26.0
ARG OCM_SHA256_LINUX_AMD64=8c163a8d3e047eedffa915440a3d1423166dd33edca650e82d1dfe8df25a83ac
# renovate: ocm-linux-arm64 v0.26.0
ARG OCM_SHA256_LINUX_ARM64=70feeb1934a20502fa388fdd1a0f44e132770ad29622b8364e4c5a454423f0a7
# The kubectl minor version matches the target's Kubernetes (product/capability-contract.json)
ARG KUBECTL_VERSION=v1.37.0
ARG KUBECTL_SHA256_LINUX_AMD64=6129359f4e1f3848a5572ccb0b26cf28b8ca08cef38c95a765b2f64a2c961a2f
ARG KUBECTL_SHA256_LINUX_ARM64=922df28df248cc00a9e025f947704f1d1482de64ece54cfe57e61f19eaf1eef3

RUN set -eux; arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      amd64) ocm_sha="$OCM_SHA256_LINUX_AMD64"; kubectl_sha="$KUBECTL_SHA256_LINUX_AMD64" ;; \
      arm64) ocm_sha="$OCM_SHA256_LINUX_ARM64"; kubectl_sha="$KUBECTL_SHA256_LINUX_ARM64" ;; \
      *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL -o /tmp/ocm "https://github.com/open-component-model/open-component-model/releases/download/${OCM_CLI_VERSION}/ocm-linux-${arch}"; \
    curl -fsSL -o /tmp/kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${arch}/kubectl"; \
    echo "${ocm_sha}  /tmp/ocm" | sha256sum -c -; \
    echo "${kubectl_sha}  /tmp/kubectl" | sha256sum -c -; \
    install -m 0755 /tmp/ocm /usr/local/bin/ocm; \
    install -m 0755 /tmp/kubectl /usr/local/bin/kubectl; \
    rm -f /tmp/ocm /tmp/kubectl; \
    ocm version; \
    kubectl version --client
