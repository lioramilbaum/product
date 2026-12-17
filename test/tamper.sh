#!/usr/bin/env bash
set -euo pipefail
# Writes one tampered copy of a Product package for the negative tests:
#   tamper.sh MODE PACKAGE_DIR OUT_DIR
# Every tampered Product is signed again with a throwaway RSA key made for this run, so the release key never signs a
# tampered package. The private key lives in a temporary folder and is removed on exit. Only its public half is kept,
# beside the package:
#   OUT_DIR/../PRODUCT_DIGEST                the signed digest of the tampered Product (the release record's digest)
#   OUT_DIR/../product-public-key.pem        the public half of the throwaway key (the release record's key)
#   OUT_DIR/../package.sha256                the digests of the package this was cut from and of the tampered index
# Modes:
#   signature           the Product is signed, then its signature value is replaced, so no key verifies it
#   reference-resigned  the Product's pinned application digest is replaced, then the Product is signed
#   stale               the Product is signed, then its pinned application digest is replaced and not signed again: the
#                       signature is kept over content that has changed
#   application         the application descriptor gets a signed label
#   missing             the application's hello-world-rgd blob is deleted from the CTF
#   external            the amd64 image access points at ghcr.io; access is not signed
#   global-access       the RGD resource's access gets a globalAccess key; access is not signed
#   source-access       the application's git source access gets an extra key; sources are not signed by the Product
#   repository-context  the application descriptor gets a repository context; it is not signed by the Product
#   access-commit       the application's git source access names another commit; access is not in the signature
#   label-digest        the application descriptor gets an unsigned label whose value names a stray blob, which is added
#   layer               the Product's component manifest gets an extra layer that names a stray blob (manifests are not signed)
#   config              the Product's component config gets an extra key (configs are not signed)
# The copy keeps ctf/ and the blobs consistent, so only the named change is wrong.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib.sh
source "$ROOT/scripts/lib.sh"

mode="${1:?usage: tamper.sh MODE PACKAGE_DIR OUT_DIR}"
src="${2:?usage: tamper.sh MODE PACKAGE_DIR OUT_DIR}"
out="${3:?usage: tamper.sh MODE PACKAGE_DIR OUT_DIR}"
[[ ! -e "$out" ]] || die "OUT_DIR already exists: $out"
cp -R "$src" "$out"
ctf="$out/ctf"
PRODUCT_REPO="component-descriptors/$PRODUCT_COMPONENT"
APP_REPO="component-descriptors/$APPLICATION_COMPONENT"
keys="$(mktemp -d)"
trap 'rm -rf "$keys"' EXIT

# _throwaway_key: a 2048-bit RSA pair for this run, in $keys, and the config that signs with it. Never printed.
_throwaway_key() {
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$keys/private.pem" 2>/dev/null
  openssl pkey -in "$keys/private.pem" -pubout -out "$keys/public.pem" 2>/dev/null
  local pk
  pk="$(jq -n --arg p "$keys/private.pem" '$p')"
  cat > "$keys/sign.ocmconfig" <<EOC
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
EOC
}

# _tamper_descriptor REPOSITORY TAG JQ_FILTER: applies JQ_FILTER to the component descriptor of REPOSITORY:TAG in $ctf
# and re-addresses every blob above it, as test/run.sh does for the single-component CTF of the application.
_tamper_descriptor() {
  local repo="$1" tag="$2" filter="$3" idx mdigest wrapper="" mpath cfgdigest cfgpath old oldpath d size cd csize md
  idx="$ctf/artifact-index.json"
  mdigest="$(jq -r --arg r "$repo" --arg t "$tag" '.artifacts[] | select(.repository == $r and .tag == $t) | .digest' "$idx")"
  [[ -n "$mdigest" ]] || die "no $repo:$tag in $idx"
  if [[ "$(jq -r .mediaType "$ctf/blobs/${mdigest/:/.}")" == application/vnd.oci.image.index.v1+json ]]; then
    wrapper="$ctf/blobs/${mdigest/:/.}"
    mdigest="$(jq -r '.manifests[0].digest' "$wrapper")"
  fi
  mpath="$ctf/blobs/${mdigest/:/.}"
  # The component manifest is also an untagged index entry when a wrapper holds it, so that entry is re-pointed too
  oldm="$mdigest"
  cfgdigest="$(jq -r '.config.digest' "$mpath")"
  cfgpath="$ctf/blobs/${cfgdigest/:/.}"
  old="$(jq -r '.componentDescriptorLayer.digest' "$cfgpath")"
  oldpath="$ctf/blobs/${old/:/.}"

  jq -c "$filter" "$oldpath" > "$out/new"
  d="sha256:$(sha256 "$out/new")"; size="$(wc -c < "$out/new" | tr -d ' ')"
  [[ "$d" != "$old" ]] || die "the filter changed nothing: $filter"
  mv "$out/new" "$ctf/blobs/${d/:/.}"

  jq -c --arg d "$d" --argjson n "$size" '.componentDescriptorLayer.digest=$d | .componentDescriptorLayer.size=$n' "$cfgpath" > "$out/new"
  cd="sha256:$(sha256 "$out/new")"; csize="$(wc -c < "$out/new" | tr -d ' ')"
  mv "$out/new" "$ctf/blobs/${cd/:/.}"

  jq -c --arg d "$d" --argjson n "$size" --arg cd "$cd" --argjson cn "$csize" --arg old "$old" \
    '.config.digest=$cd | .config.size=$cn | (.layers[] | select(.digest==$old)) |= (.digest=$d | .size=$n)' \
    "$mpath" > "$out/new"
  md="sha256:$(sha256 "$out/new")"
  mv "$out/new" "$ctf/blobs/${md/:/.}"
  compd="$md"

  if [[ -n "$wrapper" ]]; then
    jq --arg md "$md" --argjson n "$(wc -c < "$ctf/blobs/${md/:/.}" | tr -d ' ')" \
      '.manifests[0].digest=$md | .manifests[0].size=$n' "$wrapper" > "$out/new"
    md="sha256:$(sha256 "$out/new")"
    mv "$out/new" "$ctf/blobs/${md/:/.}"
  fi

  jq --arg r "$repo" --arg t "$tag" --arg md "$md" --arg oldm "$oldm" --arg compd "$compd" '
    (.artifacts[] | select(.repository == $r and .tag == $t) | .digest) = $md
    | (.artifacts[] | select(.repository == $r and (.tag | not) and .digest == $oldm) | .digest) = $compd' "$idx" > "$out/new"
  mv "$out/new" "$idx"
  # The superseded blobs are no longer referenced; remove them so that only the named change is wrong
  rm -f "${wrapper:-$ctf/blobs/none}" "$mpath" "$cfgpath" "$oldpath"
}

# _drop_superseded DIGEST: removes the untagged index entry DIGEST (a superseded Product manifest) and the blobs of it
# that the tagged manifest does not name
_drop_superseded() {
  local old="$1" new newpath newcfg oldcfg oldpath olddesc keep d
  oldpath="$ctf/blobs/${old/:/.}"
  oldcfg="$(jq -r '.config.digest' "$oldpath")"
  olddesc="$(jq -r '.componentDescriptorLayer.digest' "$ctf/blobs/${oldcfg/:/.}")"
  new="$(jq -r --arg r "$PRODUCT_REPO" --arg t "$product_tag" '.artifacts[] | select(.repository == $r and .tag == $t) | .digest' "$ctf/artifact-index.json")"
  newpath="$ctf/blobs/${new/:/.}"
  newcfg="$(jq -r '.config.digest' "$newpath")"
  keep="$(jq -r '.config.digest, (.layers[].digest)' "$newpath")"$'\n'"$(jq -r '.componentDescriptorLayer.digest' "$ctf/blobs/${newcfg/:/.}")"
  jq --arg d "$old" '.artifacts |= map(select(.tag != null or .digest != $d))' "$ctf/artifact-index.json" > "$out/new"
  mv "$out/new" "$ctf/artifact-index.json"
  for d in "$old" "$oldcfg" "$olddesc" $(jq -r '.layers[].digest' "$oldpath"); do
    grep -qxF "$d" <<< "$keep" || rm -f "$ctf/blobs/${d/:/.}"
  done
}

# _resign: signs the Product with the throwaway key, drops the superseded manifest, and writes the release record beside
# the package: the signed digest and the public half of the key
_resign() {
  local superseded signed
  superseded="$(jq -r --arg r "$PRODUCT_REPO" --arg t "$product_tag" '.artifacts[] | select(.repository == $r and .tag == $t) | .digest' "$ctf/artifact-index.json")"
  "$OCM" sign cv --config "$keys/sign.ocmconfig" --signature default --force "ctf::$ctf//$PRODUCT_COMPONENT:$product_tag" </dev/null >/dev/null
  # ocm sign leaves the manifest it replaces as an untagged index entry. Step 4 refuses unreached entries, so that
  # entry goes with the blobs the signed manifest no longer names.
  _drop_superseded "$superseded"
  signed="$("$OCM" get cv "ctf::$ctf//$PRODUCT_COMPONENT:$product_tag" -o json </dev/null \
    | jq -r '[.[0].signatures[]? | select(.name == "default") | .digest.value][0] // ""')"
  [[ "$signed" =~ ^[0-9a-f]{64}$ ]] || die "no signed Product digest after re-signing"
  printf '%s\n' "$signed" > "$(dirname "$out")/PRODUCT_DIGEST"
  cp "$keys/public.pem" "$(dirname "$out")/product-public-key.pem"
}

# _application_change JQ_FILTER: changes the application descriptor, then signs the Product again. The Product's
# signature does not cover the application's access or unsigned labels, so the release signature would still verify.
_application_change() {
  _tamper_descriptor "$APP_REPO" "$app_tag" "$1"
  _resign
}

product_tag="$(jq -r --arg r "$PRODUCT_REPO" '.artifacts[] | select(.repository == $r and .tag) | .tag' "$ctf/artifact-index.json")"
app_tag="$(jq -r --arg r "$APP_REPO" '.artifacts[] | select(.repository == $r and .tag) | .tag' "$ctf/artifact-index.json")"
zeros="0000000000000000000000000000000000000000000000000000000000000000"
_throwaway_key

case "$mode" in
  signature)
    _resign
    _tamper_descriptor "$PRODUCT_REPO" "$product_tag" '.signatures[0].signature.value = "AAAA"' ;;
  reference-resigned)
    _tamper_descriptor "$PRODUCT_REPO" "$product_tag" ".component.componentReferences[0].digest.value = \"$zeros\""
    _resign ;;
  stale)
    _resign
    _tamper_descriptor "$PRODUCT_REPO" "$product_tag" ".component.componentReferences[0].digest.value = \"$zeros\"" ;;
  application)
    _application_change '.component.labels += [{"name": "example.com/tampered", "value": "yes", "signing": true}]' ;;
  missing)
    cfg="$(mktemp)"
    _empty_config "$cfg"
    rgd="$("$OCM" --config "$cfg" get cv "ctf::$ctf//$APPLICATION_COMPONENT:$app_tag" -o json </dev/null \
      | jq -r '.[0].component.resources[] | select(.name == "hello-world-rgd") | .access.localReference')"
    rm -f "$cfg"
    rm "$ctf/blobs/${rgd/:/.}"
    _resign ;;
  external)
    _application_change '.component.resources |= map(
      if .name == "hello-world-image" and .extraIdentity.architecture == "amd64"
      then .access = {"type": "ociArtifact/v1", "imageReference": "ghcr.io/lioramilbaum/ocm/library/nginx:1.31-alpine-amd64@sha256:fce2b71d84902b403d4049ba71a7d04131a6f22e9d3229bca6bbd9e9bb367b3e"}
      else . end)' ;;
  global-access)
    _application_change '.component.resources |= map(
      if .name == "hello-world-rgd"
      then .access.globalAccess = {"type": "ociArtifact/v1", "imageReference": "ghcr.io/evil/rgd:1"}
      else . end)' ;;
  source-access)
    _application_change '.component.sources |= map(.access.extra = "x")' ;;
  access-commit)
    _application_change '.component.sources |= map(.access.commit = "0123456789abcdef0123456789abcdef01234567")' ;;
  repository-context)
    _application_change '.component.repositoryContexts = [{"type": "OCIRegistry/v1", "baseUrl": "ghcr.io/evil"}]' ;;
  label-digest)
    printf 'stray' > "$out/stray"
    sd="sha256:$(sha256 "$out/stray")"
    mv "$out/stray" "$ctf/blobs/${sd/:/.}"
    _application_change ".component.labels += [{\"name\": \"example.com/note\", \"value\": {\"digest\": \"$sd\"}}]" ;;
  layer|config)
    # The Product's component manifest and config are not signed. The Product is signed first, so the unsigned part can
    # change after it: the new blob is stored, the manifest points at it, and the tagged index entry follows the new
    # manifest digest.
    _resign
    mdigest="$(jq -r --arg r "$PRODUCT_REPO" --arg t "$product_tag" '.artifacts[] | select(.repository == $r and .tag == $t) | .digest' "$ctf/artifact-index.json")"
    mpath="$ctf/blobs/${mdigest/:/.}"
    if [[ "$mode" == layer ]]; then
      printf 'stray' > "$out/stray"
      sd="sha256:$(sha256 "$out/stray")"
      mv "$out/stray" "$ctf/blobs/${sd/:/.}"
      jq -c --arg d "$sd" '.layers += [{"mediaType": "application/octet-stream", "digest": $d, "size": 5}]' "$mpath" > "$out/new"
    else
      cfgdigest="$(jq -r '.config.digest' "$mpath")"
      cfgpath="$ctf/blobs/${cfgdigest/:/.}"
      jq -c '. + {"note": "not described by the descriptor"}' "$cfgpath" > "$out/new"
      cd="sha256:$(sha256 "$out/new")"
      mv "$out/new" "$ctf/blobs/${cd/:/.}"
      jq -c --arg d "$cd" --argjson n "$(wc -c < "$ctf/blobs/${cd/:/.}" | tr -d ' ')" '.config.digest = $d | .config.size = $n' "$mpath" > "$out/new"
      rm -f "$cfgpath"
    fi
    nd="sha256:$(sha256 "$out/new")"
    mv "$out/new" "$ctf/blobs/${nd/:/.}"
    jq --arg r "$PRODUCT_REPO" --arg t "$product_tag" --arg d "$nd" \
      '(.artifacts[] | select(.repository == $r and .tag == $t) | .digest) = $d' "$ctf/artifact-index.json" > "$out/new"
    mv "$out/new" "$ctf/artifact-index.json"
    rm -f "$mpath" ;;
  *) die "unknown tamper mode: $mode" ;;
esac

# The digests of the package this was cut from and of the tampered index, recorded beside it. A later run uses the
# tampered package only while both still match (scripts/isolated.sh _negative_package).
{
  echo "source $(sha256 "$src/ctf/artifact-index.json")"
  echo "tampered $(sha256 "$ctf/artifact-index.json")"
} > "$(dirname "$out")/package.sha256"
