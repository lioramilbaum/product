#!/usr/bin/env bash
# Settings and helpers for the Product scripts. Source this file; it defines variables and functions only.
# shellcheck disable=SC2034 # the variables are read by the scripts that source this file
set -euo pipefail

die() {
  echo "ERROR: $*" >&2
  exit 1
}

require() {
  local bin
  for bin in "$@"; do
    command -v "$bin" >/dev/null 2>&1 || die "Required tool not found: $bin"
  done
}

require jq

PRODUCT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# PRODUCT_DIR is a test hook: a test points it at a copy of product/, which replaces every pin in one run
PRODUCT_DIR="${PRODUCT_DIR:-$PRODUCT_ROOT/product}"
export BUILD_DIR="${BUILD_DIR:-$PRODUCT_ROOT/build}"
export OCM="${OCM:-ocm}"
export OCM_DISABLE_VERSION_CHECK=1

PRODUCT_COMPONENT="github.com/lioramilbaum/product"
PRODUCT_DEV_VERSION="$(tr -d '[:space:]' < "$PRODUCT_DIR/VERSION")-dev"

# The application release this Product composes, pinned in one file. The Product reads the release from its OCI
# repository and checks it against these pins. It never reads the application's source.
RELEASE_JSON="$PRODUCT_DIR/application-release.json"
APPLICATION_COMPONENT="github.com/lioramilbaum/application"
APPLICATION_REPOSITORY="$(jq -r .repository "$RELEASE_JSON")"
APPLICATION_VERSION="$(jq -r .version "$RELEASE_JSON")"
APPLICATION_DIGEST="$(jq -r .componentDigest.value "$RELEASE_JSON")"
APPLICATION_OCI_REF="$(jq -r .ociReference "$RELEASE_JSON")"
APPLICATION_SOURCE_REPO="$(jq -r .source.repository "$RELEASE_JSON")"
APPLICATION_SOURCE_COMMIT="$(jq -r .source.commit "$RELEASE_JSON")"
APPLICATION_KEY_SHA256="$(jq -r .publicKeySHA256 "$RELEASE_JSON")"
APPLICATION_KEY="$PRODUCT_ROOT/trust/application-release-key.pem"

APP_CTF="$BUILD_DIR/application-ctf"
PRODUCT_CTF="$BUILD_DIR/product-ctf"
PACKAGE_DIR="${PACKAGE_DIR:-$BUILD_DIR/package}"
RESOLVERS_CONFIG="$BUILD_DIR/resolvers.ocmconfig"
UPLOADERS_CONFIG="$PRODUCT_DIR/uploaders.ocmconfig"
# Public key of the Product signature: a throwaway pair from sign unless the build signs with SIGNING_KEY
PRODUCT_VERIFY_KEY="${PRODUCT_VERIFY_KEY:-$BUILD_DIR/keys/public.pem}"

# require_ocm: the OCM CLI must be 0.24.0 or later, the first release with the jsonNormalisation/v4alpha3 digest pins.
# A source build reports (devel) and is accepted.
require_ocm() {
  local v major minor
  v="$("$OCM" version 2>/dev/null | sed -n 's/^[[:space:]]*Version:[[:space:]]*//p' | head -n1 || true)"
  v="${v#v}"
  v="${v%%-*}"
  [[ "$v" == *devel* ]] && return 0
  IFS=. read -r major minor _ <<< "$v"
  if ! [[ "${major:-}" =~ ^[0-9]+$ && "${minor:-}" =~ ^[0-9]+$ ]] || (( major == 0 && minor < 24 )); then
    die "the Product requires OCM CLI >= 0.24.0 (found: ${v:-unknown})"
  fi
}

sha256() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

# is_dev_version VERSION: a development build is X.Y.Z-dev. Only a development build may be signed with a throwaway key,
# and only a development build may be checked without PRODUCT_DIGEST. Every other version is a release.
is_dev_version() {
  [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+-dev$ ]]
}

# _empty_config OUT: an OCM config with no configurations, so ocm reads only the repository it is given
_empty_config() {
  printf 'type: generic.config.ocm.software/v1\nconfigurations: []\n' > "$1"
}

# _verify_config KEY OUT: an OCM config that verifies the default signature with the PEM public key KEY
_verify_config() {
  # A JSON string is also a valid double-quoted YAML scalar, so a path with a colon, a quote or a space stays one value
  local key_yaml
  key_yaml="$(jq -n --arg p "$1" '$p')"
  cat > "$2" <<EOF
type: generic.config.ocm.software/v1
configurations:
  - type: credentials.config.ocm.software
    consumers:
      - identity:
          type: RSA/v1alpha1
          algorithm: RSASSA-PSS
          signature: default
        credentials:
          - type: RSACredentials/v1
            publicKeyPEMFile: $key_yaml
EOF
}
