#!/usr/bin/env bash
set -euo pipefail
# Verifies the application release that product/application-release.json pins, and downloads its resources. It is the one
# verification of the application: product.sh application runs it against GHCR, and check-package.sh runs it against the
# package. It fails closed: the first check that does not hold stops the run, with its reason on stderr.
# Usage: verify-application.sh REPO OUT_DIR [KEY]
#   REPO     the OCM repository that holds the application: oci::HOST/PATH, or ctf::DIR
#   OUT_DIR  receives release.json (the verified facts and the verified OCI reference), the OCM configs and resources/
#   KEY      the PEM public key of the application signature (default: trust/application-release-key.pem)
#   PLAIN_HTTP_HOST  optional host:port of a registry reached over plain HTTP (the target's local registry)
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

REPO="${1:?usage: verify-application.sh REPO OUT_DIR [KEY]}"
OUT="${2:?usage: verify-application.sh REPO OUT_DIR [KEY]}"
KEY="${3:-$APPLICATION_KEY}"
SIGNATURE=default
COMMIT_LABEL="git.lioramilbaum.github.com/commit"

require "$OCM" jq openssl diff
require_ocm
[[ -f "$KEY" ]] || die "application key not found: $KEY"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd -P)"
# Only resources/ and release.json are replaced, and only in a folder that is neither a root nor a repository folder
ROOT_REAL="$(cd "$PRODUCT_ROOT" && pwd -P)"
case "$OUT" in
  / | "${HOME:-/nonexistent}" | "$ROOT_REAL" | "$ROOT_REAL/product" | "$ROOT_REAL/scripts") die "OUT_DIR must not be a root or repository folder: $OUT" ;;
esac
rm -rf "$OUT/resources"
rm -f "$OUT/release.json"
mkdir -p "$OUT/resources"
_empty_config "$OUT/empty.ocmconfig"
_verify_config "$KEY" "$OUT/verify.ocmconfig"
# PLAIN_HTTP_HOST (host:port) is the registry of a target without TLS: both configs then reach it over plain HTTP
if [[ -n "${PLAIN_HTTP_HOST:-}" ]]; then
  { printf 'type: generic.config.ocm.software/v1\nconfigurations:\n'; plain_http_entry "$PLAIN_HTTP_HOST"; } > "$OUT/empty.ocmconfig"
  { cat "$OUT/verify.ocmconfig"; plain_http_entry "$PLAIN_HTTP_HOST"; } > "$OUT/verify.plain.ocmconfig"
  mv "$OUT/verify.plain.ocmconfig" "$OUT/verify.ocmconfig"
fi

# The key is checked against its pin before it verifies anything, so a different key stops here
der="$OUT/public-key.der"
openssl pkey -pubin -in "$KEY" -outform DER -out "$der" 2>/dev/null || die "cannot read the application key: $KEY"
[[ "$(sha256 "$der")" == "$APPLICATION_KEY_SHA256" ]] \
  || die "the application key does not match publicKeySHA256 in product/application-release.json"
rm -f "$der"

# The signature is verified against the pinned normalised digest, so the signature and the content are checked together
pinned="$REPO//$APPLICATION_COMPONENT:$APPLICATION_VERSION@jsonNormalisation.v4alpha3+sha256:$APPLICATION_DIGEST"
if ! log="$("$OCM" verify cv "$pinned" --signature "$SIGNATURE" --logformat json --config "$OUT/verify.ocmconfig" </dev/null 2>&1)"; then
  echo "$log" >&2
  die "signature verification failed for $pinned"
fi
# Every later read uses the OCI digest the verifier reports, and that reference is verified again
reference="$(jq -rR 'fromjson? | select(type == "object" and .msg == "SIGNATURE VERIFICATION SUCCESSFUL") | .reference' <<< "$log")" \
  || die "cannot read the verifier log"
[[ "$reference" =~ ^[^[:space:]]+@sha256:[0-9a-f]{64}$ ]] \
  || die "the verifier log has no verified reference with an OCI digest: '$reference'"
"$OCM" verify cv "$reference" --signature "$SIGNATURE" --config "$OUT/verify.ocmconfig" </dev/null >/dev/null \
  || die "signature verification failed for $reference"
cv_json="$("$OCM" get cv "$reference" -o json --config "$OUT/empty.ocmconfig" </dev/null)" || die "cannot read $reference"

jq -e --arg n "$SIGNATURE" --arg v "$APPLICATION_DIGEST" '
  [.[0].signatures[]? | select(.name == $n) | .digest
    | select(.hashAlgorithm == "SHA-256" and .normalisationAlgorithm == "jsonNormalisation/v4alpha3" and .value == $v)] | length == 1' \
  <<< "$cv_json" >/dev/null \
  || die "the $SIGNATURE signature of $reference does not cover SHA-256 jsonNormalisation/v4alpha3 of $APPLICATION_DIGEST"

# The source is read from the verified content. The commit label is signed, so it binds the commit that access.commit names.
jq -e '[.[0].component.sources[]? | select(.name == "application-source")] | length == 1' <<< "$cv_json" >/dev/null \
  || die "$reference does not have exactly one application-source"
src="$(jq -c '.[0].component.sources[] | select(.name == "application-source")' <<< "$cv_json")"
commit="$(jq -r '.access.commit' <<< "$src")"
repo="$(jq -r '.access.repoUrl' <<< "$src")"
label="$(jq -r --arg n "$COMMIT_LABEL" '[.labels[]? | select(.name == $n and .signing == true) | .value] | if length == 1 then .[0] else "" end' <<< "$src")"
[[ "$label" =~ ^[0-9a-f]{40}$ ]] || die "signed commit label is missing or not a 40-character commit: '$label'"
[[ "$label" == "$commit" ]] || die "signed commit label ($label) differs from access.commit ($commit)"
[[ "$label" == "$APPLICATION_SOURCE_COMMIT" ]] \
  || die "signed commit label ($label) differs from source.commit in product/application-release.json ($APPLICATION_SOURCE_COMMIT)"
[[ "$repo" == "$APPLICATION_SOURCE_REPO" ]] || die "source repository $repo differs from product/application-release.json"

# The facts that identify the release. The access is not compared: a CTF holds the images as local blobs, GHCR does not.
facts="$(jq -c --arg repo "$repo" --arg commit "$commit" --arg key "$APPLICATION_KEY_SHA256" '{
    component: .[0].component.name,
    version: .[0].component.version,
    componentDigest: ([.[0].signatures[]? | select(.name == "default") | .digest][0]),
    publicKeySHA256: $key,
    signatures: [.[0].signatures[]?.name],
    source: {repository: $repo, commit: $commit},
    resources: [.[0].component.resources[] | {identity: ({name: .name} + (.extraIdentity // {})), type, digest}]
  }' <<< "$cv_json")" || die "cannot read the facts of $reference"
jq -e '.resources | length > 0' <<< "$facts" >/dev/null || die "$reference has no resources"
want="$(jq -S '{component, version, componentDigest, publicKeySHA256, signatures, source,
  resources: [.resources[] | {identity, type, digest}]}' "$RELEASE_JSON")" || die "cannot read $RELEASE_JSON"
got="$(jq -S . <<< "$facts")"
if [[ "$got" != "$want" ]]; then
  diff <(echo "$want") <(echo "$got") >&2 || true
  die "the verified facts differ from product/application-release.json"
fi

# Every resource is downloaded. ocm checks a resource's digest on download, and a plain blob's bytes are checked here too.
lines="$(jq -r '.resources[] | [(.identity | to_entries | map("\(.key)=\(.value)") | join(",")), .digest.normalisationAlgorithm, .digest.value] | join("|")' <<< "$facts")" \
  || die "cannot list the resources of $reference"
while IFS='|' read -r identity norm value; do
  [[ "$identity" =~ ^[A-Za-z0-9._=,-]+$ ]] || die "unsupported resource identity: $identity"
  file="$OUT/resources/${identity//[=,]/_}"
  "$OCM" download resource "$reference" --identity "$identity" --extraction-policy disable --output "$file" \
    --config "$OUT/empty.ocmconfig" </dev/null >/dev/null || die "cannot download resource $identity from $reference"
  if [[ "$norm" == genericBlobDigest/v1 && "$(sha256 "$file")" != "$value" ]]; then
    die "resource $identity does not match its digest $value"
  fi
done <<< "$lines"

# The verified reference is recorded with the facts, so product.sh transfers exactly what was verified
jq -S --arg r "$reference" '. + {ociReference: $r}' <<< "$facts" > "$OUT/release.json"
echo "verified $pinned: $(jq -r '.resources | length' "$OUT/release.json") resources in $OUT/resources"
