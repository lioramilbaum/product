#!/usr/bin/env bash
set -Eeuo pipefail
# Offline gate for a Product package (PACKAGE_DIR/ctf). It runs on the build side after packaging, and again on the
# target before anything is imported. The steps run in order and the first failure stops the gate. Any error that is
# not a named check also fails it, through the ERR trap.
# Inputs: PACKAGE_DIR, PRODUCT_KEY (public key of the Product signature), PRODUCT_VERSION (the version the target
# expects, with no default here), and PRODUCT_DIGEST (the Product digest that the release record holds, from outside the
# package). PRODUCT_DIGEST is required unless PRODUCT_VERSION is a dev build (X.Y.Z-dev).
# Outputs, in CHECK_OUT: inventory.json, product.json, application.json, capability-contract.json, application/,
# product-ref (the verified Product reference) and product-digest (its signed digest).
# Nothing under PACKAGE_DIR is written. Every read of the package is local.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

require "$OCM" jq openssl
require_ocm
PRODUCT_KEY="${PRODUCT_KEY:?PRODUCT_KEY must be the public key of the Product signature}"
PRODUCT_VERSION="${PRODUCT_VERSION:?PRODUCT_VERSION must be set to the version the target expects}"
CHECK_OUT="${CHECK_OUT:-$BUILD_DIR/check}"
CTF_DIR="$PACKAGE_DIR/ctf"
MANIFEST_TYPE="application/vnd.oci.image.manifest.v1+json"
INDEX_TYPE="application/vnd.oci.image.index.v1+json"
COMPONENT_CONFIG_TYPE="application/vnd.ocm.software.component.config.v1+json"
STEP=0

fail() {
  echo "check-package: step $STEP failed: $*" >&2
  exit 1
}
trap 'echo "check-package: step $STEP failed: unexpected error at line $LINENO" >&2' ERR

ok() {
  echo "check-package: step $STEP ok: $*"
}

# The reachability walk. It reads only the CTF, and it follows only the standard OCI fields: an index's manifests, a
# manifest's config and layers, and the componentDescriptorLayer of a component config. Digest, localReference,
# annotation and label values are never read as references. The walk runs inside $(...) with errexit off, so every
# call in it is checked by hand, and each failure prints its reason on stderr and returns 1.
declare -A REACHED=() UNTAGGED=()
ALL_CV=""

_digest_ok() {
  [[ "$1" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "not a sha256 digest: $1" >&2; return 1; }
}
_path() {
  printf '%s/blobs/%s' "$CTF_DIR" "${1/:/.}"
}
# _mark DIGEST: the digest is reached. Whether its file exists and matches is checked in step 7.
_mark() {
  _digest_ok "$1" || return 1
  REACHED["$1"]=1
}
# _json DIGEST: prints the JSON content of a blob, which must exist and parse
_json() {
  _digest_ok "$1" || return 1
  local f docs
  f="$(_path "$1")"
  if [[ ! -f "$f" ]] || ! docs="$(jq -ce . "$f" 2>/dev/null)"; then
    echo "cannot read the JSON blob $1" >&2
    return 1
  fi
  [[ -n "$docs" && "$(wc -l <<< "$docs" | tr -d ' ')" == 1 ]] \
    || { echo "the JSON blob $1 is not exactly one JSON document" >&2; return 1; }
  printf '%s\n' "$docs"
}
# _reach_image DIGEST: an image manifest that a wrapper index names. Its config and layers are reached.
_reach_image() {
  local d="$1" m refs r
  m="$(_json "$d")" || return 1
  jq -e --arg t "$MANIFEST_TYPE" '.mediaType == $t' <<< "$m" >/dev/null \
    || { echo "$d is named as an image but is not an OCI image manifest" >&2; return 1; }
  _mark "$d" || return 1
  refs="$(jq -r '.config.digest, .layers[].digest' <<< "$m")" || return 1
  while IFS= read -r r; do
    _mark "$r" || return 1
  done <<< "$refs"
}
# _reach_component NAME MANIFEST CHILD...: the component manifest and its config, the descriptor, and each layer.
# The layers must be exactly the descriptor and the LocalBlob resources that are not index children. The config must
# hold only componentDescriptorLayer. Each CHILD (an entry of the wrapper index) must be a LocalBlob resource.
_reach_component() {
  local name="$1" m="$2" mj c cj d res got exp extra missing L k
  shift 2
  local -a children=("$@") want=()
  mj="$(_json "$m")" || return 1
  jq -e --arg t "$MANIFEST_TYPE" --arg c "$COMPONENT_CONFIG_TYPE" '.mediaType == $t and .config.mediaType == $c' <<< "$mj" >/dev/null \
    || { echo "$name: the component manifest is not an OCI manifest with an OCM component config" >&2; return 1; }
  _mark "$m" || return 1
  c="$(jq -r .config.digest <<< "$mj")" || return 1
  _mark "$c" || return 1
  cj="$(_json "$c")" || return 1
  jq -e '(keys == ["componentDescriptorLayer"]) and (.componentDescriptorLayer | keys == ["digest", "mediaType", "size"])' \
    <<< "$cj" >/dev/null || { echo "$name: the component config holds content its descriptor does not name: $(jq -c . <<< "$cj")" >&2; return 1; }
  d="$(jq -r .componentDescriptorLayer.digest <<< "$cj")" || return 1
  _digest_ok "$d" || return 1
  want=("$d")
  res="$(jq -r --arg n "$name" '.[] | select(.component.name == $n) | .component.resources[]?
    | select(.access.type == "LocalBlob/v1") | .access.localReference' <<< "$ALL_CV")" || return 1
  while IFS= read -r L; do
    [[ -n "$L" ]] || continue
    _digest_ok "$L" || return 1
    grep -qFx -- "$L" <<< "$(printf '%s\n' "${children[@]}")" || want+=("$L")
  done <<< "$res"
  got="$(jq -r '.layers[].digest' <<< "$mj" | LC_ALL=C sort)" || return 1
  exp="$(printf '%s\n' "${want[@]}" | LC_ALL=C sort -u)" || return 1
  if [[ "$got" != "$exp" ]]; then
    extra="$(comm -23 <(printf '%s\n' "$got") <(printf '%s\n' "$exp") | tr '\n' ' ')"
    missing="$(comm -13 <(printf '%s\n' "$got") <(printf '%s\n' "$exp") | tr '\n' ' ')"
    echo "$name: the component manifest has layers its descriptor and resources do not name (unexpected: $extra; missing: $missing)" >&2
    return 1
  fi
  while IFS= read -r L; do
    _mark "$L" || return 1
  done <<< "$got"
  for k in "${children[@]}"; do
    grep -qFx -- "$k" <<< "$res" || { echo "$name: index entry $k is not a LocalBlob resource" >&2; return 1; }
    _reach_image "$k" || return 1
  done
}
# _reach: the digests that the signed content reaches, sorted, one per line. The tagged entries are the roots. An
# untagged index entry is accepted only when the walk reaches it.
_reach() {
  local idx="$CTF_DIR/artifact-index.json" tsv repo digest tag mt name kids k kj m wj n
  local -a children=() comps=()
  REACHED=()
  UNTAGGED=()
  tsv="$(jq -r '.artifacts[] | [.repository, .digest, (.tag // ""), .mediaType] | join("|")' "$idx")" \
    || { echo "cannot read the index" >&2; return 1; }
  while IFS='|' read -r repo digest tag mt; do
    [[ -n "$tag" ]] || UNTAGGED["$digest"]="$repo"
  done <<< "$tsv"
  while IFS='|' read -r repo digest tag mt; do
    [[ -n "$tag" ]] || continue
    [[ "$repo" == component-descriptors/* ]] || { echo "unexpected repository $repo" >&2; return 1; }
    name="${repo#component-descriptors/}"
    children=()
    m="$digest"
    if [[ "$mt" == "$INDEX_TYPE" ]]; then
      _mark "$digest" || return 1
      wj="$(_json "$digest")" || return 1
      jq -e --arg t "$MANIFEST_TYPE" '.manifests | all(.mediaType == $t)' <<< "$wj" >/dev/null \
        || { echo "$name: the index wrapper names an entry that is not an OCI manifest" >&2; return 1; }
      kids="$(jq -r '.manifests[].digest' <<< "$wj")" || return 1
      comps=()
      while IFS= read -r k; do
        _digest_ok "$k" || return 1
        kj="$(_json "$k")" || return 1
        if jq -e --arg c "$COMPONENT_CONFIG_TYPE" '.config.mediaType == $c' <<< "$kj" >/dev/null; then
          comps+=("$k")
        else
          children+=("$k")
        fi
      done <<< "$kids"
      n="${#comps[@]}"
      [[ "$n" -eq 1 ]] || { echo "$name: the index wrapper holds $n component manifests, expected one" >&2; return 1; }
      m="${comps[0]}"
    elif [[ "$mt" != "$MANIFEST_TYPE" ]]; then
      echo "$name: tagged entry $digest has media type $mt" >&2
      return 1
    fi
    _reach_component "$name" "$m" "${children[@]}" || return 1
  done <<< "$tsv"
  for digest in "${!UNTAGGED[@]}"; do
    [[ -n "${REACHED[$digest]:-}" ]] || { echo "index entry $digest is not reached from a tagged artifact" >&2; return 1; }
  done
  printf '%s\n' "${!REACHED[@]}" | LC_ALL=C sort
}

# 1. The package is ctf/ alone, with no symlinks, key files or private key material, and the keys live outside it.
# ctf/ then holds only the index and the blobs. Step 4 and step 7 check what they hold. Every entry must be listed and
# readable, so an entry that cannot be read fails the gate.
STEP=1
[[ -d "$PACKAGE_DIR" && ! -L "$PACKAGE_DIR" ]] || fail "$PACKAGE_DIR is not a directory"
[[ -d "$CTF_DIR" && ! -L "$CTF_DIR" ]] || fail "$CTF_DIR is not a directory (a symlink is refused)"
if ! entries="$(find "$PACKAGE_DIR" -mindepth 1 -maxdepth 1 2>&1)"; then fail "cannot list the package: $entries"; fi
entries="$(LC_ALL=C sort <<< "$entries")"
[[ "$entries" == "$PACKAGE_DIR/ctf" ]] || fail "the package must hold only ctf/, found: $(tr '\n' ' ' <<< "$entries")"
if ! links="$(find "$PACKAGE_DIR" -type l 2>&1)"; then fail "cannot list the package: $links"; fi
[[ -z "$links" ]] || fail "the package contains a symlink: $(tr '\n' ' ' <<< "$links")"
if ! keyfiles="$(find "$PACKAGE_DIR" \( -name '*.pem' -o -name '*.key' \) 2>&1)"; then fail "cannot list the package: $keyfiles"; fi
[[ -z "$keyfiles" ]] || fail "the package contains a key file: $(tr '\n' ' ' <<< "$keyfiles")"
rc=0
hits="$(grep -rl -- 'PRIVATE KEY' "$PACKAGE_DIR" 2>&1)" || rc=$?
case "$rc" in
  0) fail "the package contains private key material: $(tr '\n' ' ' <<< "$hits")" ;;
  1) ;;
  *) fail "cannot search the package: $hits" ;;
esac
PACKAGE_REAL="$(readlink -f "$PACKAGE_DIR")"
for key in "$PRODUCT_KEY" "$APPLICATION_KEY"; do
  [[ -f "$key" ]] || fail "key not found: $key"
  key_real="$(readlink -f "$key")" || fail "cannot resolve key: $key"
  [[ "$key_real" != "$PACKAGE_REAL"/* ]] || fail "key is inside the package: $key"
done
if ! listing="$(find "$CTF_DIR" -mindepth 1 2>&1)"; then fail "cannot list $CTF_DIR: $listing"; fi
while IFS= read -r entry; do
  [[ -n "$entry" ]] || continue
  rel="${entry#"$CTF_DIR"/}"
  if [[ "$rel" =~ ^(artifact-index\.json|blobs)$ ]]; then
    :
  elif [[ "$rel" =~ ^blobs/sha256\.[0-9a-f]{64}$ ]]; then
    [[ -f "$entry" ]] || fail "$rel is not a regular file"
  else
    fail "unexpected entry in ctf/: $rel"
  fi
  [[ -r "$entry" ]] || fail "$rel cannot be read"
done <<< "$listing"
[[ -f "$CTF_DIR/artifact-index.json" && -d "$CTF_DIR/blobs" ]] || fail "$CTF_DIR is not a CTF (it needs artifact-index.json and blobs/)"
ok "package holds only ctf/ with the index and blobs, with no symlinks, key files or private keys, and the keys are outside it"
ok "application pin $APPLICATION_VERSION $APPLICATION_DIGEST (from product/application-release.json)"

# 2. The Product signature verifies with PRODUCT_KEY and covers jsonNormalisation/v4alpha3 with SHA-256.
STEP=2
if ! is_dev_version "$PRODUCT_VERSION" && [[ -z "${PRODUCT_DIGEST:-}" ]]; then
  fail "PRODUCT_DIGEST is required for PRODUCT_VERSION $PRODUCT_VERSION: pin the digest that the release records"
fi
mkdir -p "$CHECK_OUT"
EMPTY="$CHECK_OUT/empty.ocmconfig"
_empty_config "$EMPTY"
_verify_config "$PRODUCT_KEY" "$CHECK_OUT/product-verify.ocmconfig"
if ! log="$("$OCM" verify cv "ctf::$CTF_DIR//$PRODUCT_COMPONENT:$PRODUCT_VERSION" --signature default \
  --logformat json --config "$CHECK_OUT/product-verify.ocmconfig" </dev/null 2>&1)"; then
  echo "$log" >&2
  fail "the Product signature does not verify with PRODUCT_KEY"
fi
# Later reads use the OCI digest the verifier reports, so the content read is the content verified
ref="$(jq -rR 'fromjson? | select(type == "object" and .msg == "SIGNATURE VERIFICATION SUCCESSFUL") | .reference' <<< "$log")" \
  || fail "cannot read the verifier log"
[[ "$ref" =~ ^[^[:space:]]+@sha256:[0-9a-f]{64}$ ]] || fail "no verified reference with an OCI digest in the verifier log"
PRODUCT_REF="$ref"
if ! signed_cv="$("$OCM" get cv "$PRODUCT_REF" -o json --config "$EMPTY" </dev/null 2>&1)"; then
  fail "cannot read the verified Product: $signed_cv"
fi
signed="$(jq -c --arg n default '[.[0].signatures[]? | select(.name == $n) | .digest]' <<< "$signed_cv")" \
  || fail "cannot read the signatures of the Product"
jq -e 'length == 1 and .[0].hashAlgorithm == "SHA-256" and .[0].normalisationAlgorithm == "jsonNormalisation/v4alpha3"' \
  <<< "$signed" >/dev/null || fail "the Product signature does not cover SHA-256 jsonNormalisation/v4alpha3: $signed"
if [[ -n "${PRODUCT_DIGEST:-}" ]]; then
  [[ "$(jq -r '.[0].value' <<< "$signed")" == "$PRODUCT_DIGEST" ]] || fail "the signed digest is not PRODUCT_DIGEST"
fi
# The verified reference and the signed digest are written for the target: the import transfers this reference, and the
# release record carries the digest outside the package
jq -r '.[0].value' <<< "$signed" > "$CHECK_OUT/product-digest"
printf '%s\n' "$PRODUCT_REF" > "$CHECK_OUT/product-ref"
ok "signature verifies with PRODUCT_KEY"

# 3. Without any resolver, the components are exactly the Product and its one reference, and the index holds only the
# two repositories, with the two tagged versions.
STEP=3
if ! all="$("$OCM" get cv "$PRODUCT_REF" --recursive -o json --config "$EMPTY" </dev/null 2>&1)"; then
  fail "cannot read the components: $all"
fi
ALL_CV="$all"
names="$(jq -r '[.[].component.name] | unique | sort | join(" ")' <<< "$all")" || fail "cannot read the component names"
[[ "$names" == "$APPLICATION_COMPONENT $PRODUCT_COMPONENT" ]] || fail "components are [$names], expected the application and the Product"
jq -e '(keys == ["artifacts", "schemaVersion"]) and all(.artifacts[]; ((keys - ["digest", "mediaType", "repository", "tag"]) == [])
  and (.digest | test("^sha256:[0-9a-f]{64}$")))' "$CTF_DIR/artifact-index.json" >/dev/null \
  || fail "the index holds keys or entries that the index format does not allow"
repos="$(jq -r '[.artifacts[].repository] | unique | sort | join(" ")' "$CTF_DIR/artifact-index.json")" || fail "cannot read the index"
[[ "$repos" == "component-descriptors/$APPLICATION_COMPONENT component-descriptors/$PRODUCT_COMPONENT" ]] \
  || fail "the index holds repositories [$repos]"
tags="$(jq -r '[.artifacts[] | select(.tag) | "\(.repository):\(.tag)"] | sort | join(" ")' "$CTF_DIR/artifact-index.json")" \
  || fail "cannot read the index tags"
[[ "$tags" == "component-descriptors/$APPLICATION_COMPONENT:$APPLICATION_VERSION component-descriptors/$PRODUCT_COMPONENT:$PRODUCT_VERSION" ]] \
  || fail "the index holds versions [$tags]"
jq -e --arg p "$PRODUCT_COMPONENT" --arg a "$APPLICATION_COMPONENT" '
  ([.[] | select(.component.name == $p) | .component.componentReferences[]] | length == 1)
  and ([.[] | select(.component.name == $p) | .component.componentReferences[] | select(.name == "application" and .componentName == $a)] | length == 1)
  and ([.[] | select(.component.name == $a) | .component.componentReferences[]?] | length == 0)' <<< "$all" >/dev/null \
  || fail "the Product must reference only the application, and the application must reference nothing"
jq -c --arg p "$PRODUCT_COMPONENT" '[.[] | select(.component.name == $p)][0]' <<< "$all" > "$CHECK_OUT/product.json" \
  || fail "cannot write the Product descriptor"
ok "components are the Product and its one reference, and the index holds only the two tagged versions and their untagged entries"

# 4. Access and structure, all read locally. Every resource is a LocalBlob with exactly the keys OCM writes, and the
# signed digest of each resource is its localReference. The application's sources have exactly the access keys OCM
# writes for a git source, and no repository contexts. The walk then checks the component manifests, configs and index
# entries. Nothing has been downloaded yet, and this step stays before any download.
STEP=4
external="$(jq -r '.[].component | .name as $c | .resources[]? | select(.access.type != "LocalBlob/v1")
  | "\($c) \(.name) \(.access.type // "none")"' <<< "$all")" || fail "cannot read the resources"
[[ -z "$external" ]] || fail "resources are not local blobs: $(tr '\n' ';' <<< "$external")"
keys_bad="$(jq -r '.[].component | .name as $c | .resources[]? | select(.access.type == "LocalBlob/v1")
  | (.access | keys) as $k
  | (($k - ["localReference", "mediaType", "referenceName", "type"]) as $extra
     | (["localReference", "mediaType", "type"] - $k) as $missing
     | select(($extra | length) > 0 or ($missing | length) > 0)
     | "\($c) \(.name): unexpected access keys [\($extra | join(", "))] missing [\($missing | join(", "))]")' <<< "$all")" \
  || fail "cannot read the access keys"
[[ -z "$keys_bad" ]] || fail "LocalBlob access has keys the OCM format does not write: $(tr '\n' ';' <<< "$keys_bad")"
digest_bad="$(jq -r '.[].component | .name as $c | .resources[]? | select(.access.type == "LocalBlob/v1")
  | select((.digest.hashAlgorithm != "SHA-256") or ((.access.localReference // "") | test("^sha256:[0-9a-f]{64}$") | not)
      or (("sha256:" + (.digest.value // "")) != (.access.localReference // "")))
  | "\($c) \(.name)"' <<< "$all")" || fail "cannot read the resource digests"
[[ -z "$digest_bad" ]] || fail "the signed digest of a resource is not its localReference: $(tr '\n' ';' <<< "$digest_bad")"
# The good package's source is git access with type, repoUrl and commit, and its repositoryContexts is null
src_bad="$(jq -r --arg a "$APPLICATION_COMPONENT" '.[] | select(.component.name == $a) | .component
  | (.sources[]? | select((.access | keys | sort) != ["commit", "repoUrl", "type"])
      | "source \(.name) has access keys [\(.access | keys | join(", "))]"),
    (select((.repositoryContexts // []) != []) | "repositoryContexts is not empty")' <<< "$all")" \
  || fail "cannot read the application's sources"
[[ -z "$src_bad" ]] || fail "the application's sources and repositoryContexts are not the ones OCM writes: $(tr '\n' ';' <<< "$src_bad")"
if ! reached_list="$(_reach 2>&1)"; then fail "$reached_list"; fi
ok "every resource is a LocalBlob with the OCM keys, and the component manifests, configs and index entries are the ones the signed content names"

# 5. The application in the package passes verify-application.sh, the same check that product.sh application runs online.
# The reference must name the pinned release first.
STEP=5
read -r app_version app_digest app_alg app_norm < <(jq -r --arg a "$APPLICATION_COMPONENT" \
  '.component.componentReferences[] | select(.name == "application")
   | [.version, .digest.value, .digest.hashAlgorithm, .digest.normalisationAlgorithm] | join(" ")' \
  "$CHECK_OUT/product.json")
[[ "$app_alg $app_norm" == "SHA-256 jsonNormalisation/v4alpha3" ]] || fail "the reference digest is not SHA-256 jsonNormalisation/v4alpha3"
[[ "$app_version" == "$APPLICATION_VERSION" && "$app_digest" == "$APPLICATION_DIGEST" ]] \
  || fail "the reference is $app_version@$app_digest, the pinned release is $APPLICATION_VERSION@$APPLICATION_DIGEST"
if ! vlog="$(bash "$PRODUCT_ROOT/scripts/verify-application.sh" "ctf::$CTF_DIR" "$CHECK_OUT/application" 2>&1)"; then
  echo "$vlog" >&2
  fail "the application in the package does not verify"
fi
ok "the application in the package verifies (version $app_version, digest $app_digest)"

# 6. The contract downloads, and its bytes match the digest the signed Product records.
STEP=6
contract="$CHECK_OUT/capability-contract.json"
"$OCM" download resource "$PRODUCT_REF" --identity name=capability-contract --extraction-policy disable \
  --output "$contract" --config "$EMPTY" </dev/null >/dev/null
contract_want="$(jq -r '.component.resources[] | select(.name == "capability-contract") | .digest | select(.hashAlgorithm == "SHA-256") | .value' "$CHECK_OUT/product.json")" \
  || fail "cannot read the signed digest of capability-contract"
[[ -n "$contract_want" ]] || fail "the signed Product records no SHA-256 digest for capability-contract"
[[ "$(sha256 "$contract")" == "$contract_want" ]] || fail "capability-contract does not match its signed digest"
ok "capability-contract matches its signed digest"

# 7. Inventory: the only ociImage resources are the two hello-world-image variants, there is no helmChart, every
# reached blob is present and matches its digest, and no blob is unreferenced.
STEP=7
images="$(jq -r '.[] | .component.name as $c | .component.resources[] | select(.type == "ociImage")
  | "\($c) \(.name) \(.extraIdentity.architecture // "")"' <<< "$all" | LC_ALL=C sort)" || fail "cannot read the images"
expected_images="$APPLICATION_COMPONENT hello-world-image amd64
$APPLICATION_COMPONENT hello-world-image arm64"
[[ "$images" == "$expected_images" ]] || fail "ociImage resources are [$(tr '\n' ';' <<< "$images")]"
charts="$(jq -r '.[].component.resources[]? | select(.type == "helmChart") | .name' <<< "$all")" || fail "cannot read the charts"
[[ -z "$charts" ]] || fail "helmChart resources are present: $(tr '\n' ' ' <<< "$charts")"
declare -A reached_set=()
while IFS= read -r d; do reached_set["$d"]=1; done <<< "$reached_list"
missing=()
for d in "${!reached_set[@]}"; do
  [[ -f "$(_path "$d")" ]] || missing+=("$d")
done
[[ ${#missing[@]} -eq 0 ]] || fail "blobs the signed content names are missing: ${missing[*]}"
if ! files="$(find "$CTF_DIR/blobs" -mindepth 1 -maxdepth 1 -type f 2>&1)"; then fail "cannot list the blobs: $files"; fi
unref=()
while IFS= read -r f; do
  [[ -n "$f" ]] || continue
  d="sha256:${f##*/sha256.}"
  [[ -n "${reached_set[$d]:-}" ]] || unref+=("$d")
done <<< "$files"
[[ ${#unref[@]} -eq 0 ]] || fail "unreferenced blobs: ${unref[*]}"
while IFS= read -r f; do
  [[ -n "$f" ]] || continue
  d="sha256:${f##*/sha256.}"
  got="$(sha256 "$f")" || fail "cannot hash $d"
  [[ "$got" == "${d#sha256:}" ]] || fail "blob $d does not match its digest"
done <<< "$files"
if ! sizes="$(find "$PACKAGE_DIR" -type f -exec wc -c {} + 2>&1)"; then fail "cannot size the package: $sizes"; fi
bytes="$(awk '$NF != "total" { s += $1 } END { print s + 0 }' <<< "$sizes")"
jq -n --argjson cv "$all" --argjson bytes "$bytes" '{
    packageBytes: $bytes,
    components: [$cv[] | {name: .component.name, version: .component.version,
      resources: [.component.resources[]? | {name, type, access: .access.type, digest: .digest.value}]}]
  }' > "$CHECK_OUT/inventory.json" || fail "cannot write the inventory"
jq -c --arg a "$APPLICATION_COMPONENT" '[.[] | select(.component.name == $a)][0]' <<< "$all" > "$CHECK_OUT/application.json" \
  || fail "cannot write the application descriptor"
ok "inventory written to $CHECK_OUT/inventory.json ($bytes bytes; ${#reached_set[@]} reached blobs, none unreferenced)"

echo "check-package: passed"
