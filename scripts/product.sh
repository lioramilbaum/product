#!/usr/bin/env bash
set -euo pipefail
# Composes the Product from the pinned application release. Subcommands run in this order:
#   application  online: verify the release from GHCR (verify-application.sh), then copy it into build/application-ctf
#   build        check the contract dependencies, then add the Product (unsigned) to build/product-ctf
#   sign         sign the Product; SIGNING_KEY signs with a given key, otherwise a throwaway key is made under build/keys
#   package      recursive transfer into build/package/ctf, then check-package.sh
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

PRODUCT_VERSION="${PRODUCT_VERSION:-$PRODUCT_DEV_VERSION}"
export PRODUCT_VERSION

require "$OCM" jq openssl
require_ocm

application() {
  local verified
  bash "$PRODUCT_ROOT/scripts/verify-application.sh" "$APPLICATION_REPOSITORY" "$BUILD_DIR/application-release"
  # The transfer copies the reference that was verified, and that reference must be the pinned ociReference
  verified="$(jq -r .ociReference "$BUILD_DIR/application-release/release.json")"
  [[ "$verified" == "$APPLICATION_OCI_REF" ]] \
    || die "the verified reference ($verified) differs from ociReference in product/application-release.json ($APPLICATION_OCI_REF)"
  rm -rf "$APP_CTF"
  "$OCM" --config "$UPLOADERS_CONFIG" transfer cv "$verified" "ctf::$APP_CTF" --recursive </dev/null
}

build() {
  [[ -d "$APP_CTF" ]] || die "application CTF not found: $APP_CTF (run product.sh application first)"
  # The application is resolved from build/application-ctf only
  cat > "$RESOLVERS_CONFIG" <<YAML
type: generic.config.ocm.software/v1
configurations:
  - type: resolvers.config.ocm.software/v1alpha1
    resolvers:
      - repository:
          type: CommonTransportFormat/v1
          filePath: "$APP_CTF"
          accessMode: readonly
        componentNamePattern: "$APPLICATION_COMPONENT"
YAML
  # Every dependency in the contract must be a resource of the application, or a fact the platform layer declares
  local resources unresolved digest
  resources="$("$OCM" get cv "ctf::$APP_CTF//$APPLICATION_COMPONENT:$APPLICATION_VERSION" -o json </dev/null \
    | jq -c '[.[0].component.resources[].name]')"
  unresolved="$(jq -r --argjson res "$resources" '
    .layers as $l | .dependencies[] | . as $d
    | (if $d.resolution == "package" then ($res | index($d.name)) != null
       elif $d.resolution == "capability" then
         ($l[$d.layer].facts[$d.fact]) as $v
         | ($v == $d.value) or (($v | type) == "array" and ($v | index($d.value)) != null)
       else false end)
    | select(. | not) | $d.name' "$PRODUCT_DIR/capability-contract.json")"
  [[ -z "$unresolved" ]] || die "unresolved contract dependency: $(tr '\n' ' ' <<< "$unresolved")"

  # The Product's label is the commit of this repository, which the build runs from
  require git
  rm -rf "$PRODUCT_CTF"
  SOURCE_COMMIT="$(git -c "safe.directory=$PRODUCT_ROOT" -C "$PRODUCT_ROOT" rev-parse HEAD)" \
    APPLICATION_VERSION="$APPLICATION_VERSION" APPLICATION_DIGEST="$APPLICATION_DIGEST" \
    "$OCM" add cv \
    --repository "ctf::$PRODUCT_CTF" \
    --constructor "$PRODUCT_DIR/component-constructor.yaml" \
    --config "$RESOLVERS_CONFIG" \
    --external-component-version-copy-policy skip </dev/null
  digest="$("$OCM" get cv "ctf::$PRODUCT_CTF//$PRODUCT_COMPONENT:$PRODUCT_VERSION" -o json </dev/null \
    | jq -r '.[0].component.componentReferences[0].digest.value // ""')"
  [[ "$digest" == "$APPLICATION_DIGEST" ]] || die "reference digest ($digest) is not the pinned release digest"
}

sign() {
  [[ -d "$PRODUCT_CTF" ]] || die "Product CTF not found: $PRODUCT_CTF (run product.sh build first)"
  local private public pk pub
  if [[ -n "${SIGNING_KEY:-}" ]]; then
    # A given key is only read: it is never created or overwritten
    [[ -f "$SIGNING_KEY" ]] || die "SIGNING_KEY not found: $SIGNING_KEY"
    [[ -f "$PRODUCT_VERIFY_KEY" ]] || die "PRODUCT_VERIFY_KEY must be the public key of SIGNING_KEY"
    private="$(abs_path "$SIGNING_KEY")"
    public="$(abs_path "$PRODUCT_VERIFY_KEY")"
  else
    # Development only: any version that is not X.Y.Z-dev is a release, and a release is signed with its own key
    is_dev_version "$PRODUCT_VERSION" \
      || die "refusing a throwaway key for PRODUCT_VERSION $PRODUCT_VERSION: set SIGNING_KEY to the release key"
    echo "WARNING: signing with a throwaway development key in $BUILD_DIR/keys; this is not a release key" >&2
    private="$BUILD_DIR/keys/private.pem"
    public="$BUILD_DIR/keys/public.pem"
    if [[ ! -f "$private" || ! -f "$public" ]]; then
      mkdir -p "$BUILD_DIR/keys"
      openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$private" 2>/dev/null
      openssl rsa -pubout -in "$private" -out "$public" 2>/dev/null
    fi
  fi
  pk="$(jq -n --arg p "$private" '$p')"
  pub="$(jq -n --arg p "$public" '$p')"
  cat > "$BUILD_DIR/product-sign.ocmconfig" <<EOC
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
            privateKeyPEMFile: $pk
            publicKeyPEMFile: $pub
EOC
  "$OCM" sign cv --config "$BUILD_DIR/product-sign.ocmconfig" --signature default \
    "ctf::$PRODUCT_CTF//$PRODUCT_COMPONENT:$PRODUCT_VERSION" </dev/null
}

package() {
  [[ -d "$PRODUCT_CTF" ]] || die "Product CTF not found: $PRODUCT_CTF (run product.sh sign first)"
  # rm -rf runs only on a path strictly inside BUILD_DIR, with no . or .. parts
  local rel="${PACKAGE_DIR#"$BUILD_DIR"/}"
  [[ -n "$rel" && "$rel" != "$PACKAGE_DIR" && "/$rel/" != *"/../"* && "/$rel/" != *"/./"* ]] \
    || die "PACKAGE_DIR must be a path inside BUILD_DIR ($BUILD_DIR): $PACKAGE_DIR"
  rm -rf "$PACKAGE_DIR"
  mkdir -p "$PACKAGE_DIR"
  "$OCM" transfer cv "ctf::$PRODUCT_CTF//$PRODUCT_COMPONENT:$PRODUCT_VERSION" "ctf::$PACKAGE_DIR/ctf" \
    --recursive --config "$RESOLVERS_CONFIG" </dev/null
  # A release version must be gated with its digest. Here that is the digest the package was just signed with, which the
  # gate checks against the signature; the release record then carries the same value to the target.
  local digest=""
  if ! is_dev_version "$PRODUCT_VERSION"; then
    digest="$("$OCM" get cv "ctf::$PRODUCT_CTF//$PRODUCT_COMPONENT:$PRODUCT_VERSION" -o json </dev/null \
      | jq -r '[.[0].signatures[]? | select(.name == "default") | .digest.value][0] // ""')"
    [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || die "the Product has no signed digest: run product.sh sign first"
  fi
  [[ -f "$PRODUCT_VERIFY_KEY" ]] || die "Product public key not found: $PRODUCT_VERIFY_KEY"
  PACKAGE_DIR="$PACKAGE_DIR" PRODUCT_KEY="$(abs_path "$PRODUCT_VERIFY_KEY")" PRODUCT_VERSION="$PRODUCT_VERSION" PRODUCT_DIGEST="$digest" \
    CHECK_OUT="$BUILD_DIR/check" bash "$PRODUCT_ROOT/scripts/check-package.sh"
  # The release record travels as its own artifact, never inside the package: the signed digest and the public key
  rm -rf "$BUILD_DIR/release"
  mkdir -p "$BUILD_DIR/release"
  cp "$BUILD_DIR/check/product-digest" "$BUILD_DIR/release/PRODUCT_DIGEST"
  printf '%s\n' "$PRODUCT_VERSION" > "$BUILD_DIR/release/PRODUCT_VERSION"
  cp "$PRODUCT_VERIFY_KEY" "$BUILD_DIR/release/product-public-key.pem"
}

case "${1:-}" in
  application) application ;;
  build)       build ;;
  sign)        sign ;;
  package)     package ;;
  *)           die "usage: product.sh application|build|sign|package" ;;
esac
