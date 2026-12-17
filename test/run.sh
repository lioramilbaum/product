#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib.sh
source "$ROOT/scripts/lib.sh"
# The Product version that the tests build and check, as product.sh defaults it
PRODUCT_VERSION="${PRODUCT_VERSION:-$PRODUCT_DEV_VERSION}"
export PRODUCT_VERSION

# The golden build is composed once from the online application release, then copied by each test.
GOLDEN_DIR="${GOLDEN_DIR:-$ROOT/build/test-golden}"
ZEROS="0000000000000000000000000000000000000000000000000000000000000000"

PASS=0
FAIL=0
SKIP=0

# A test exits 77 to report SKIP. Each test runs in a subshell with its own BUILD_DIR. TEST_ONLY=TEXT runs the tests
# whose name contains TEXT.
run_test() {
  local name="$1" rc=0
  local tmp
  if [[ -n "${TEST_ONLY:-}" && "$name" != *"$TEST_ONLY"* ]]; then
    return 0
  fi
  # Under build/, so that the throwaway keys a test makes never land outside the repository's ignored output
  mkdir -p "$ROOT/build/test-tmp"
  tmp=$(mktemp -d "$ROOT/build/test-tmp/t.XXXXXX")
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" EXIT
  set +e
  # shellcheck disable=SC2030
  (set -euo pipefail; export BUILD_DIR="$tmp"; "$2" "$tmp")
  rc=$?
  set -e
  if [[ $rc -eq 0 ]]; then
    echo "PASS: $name"
    PASS=$((PASS + 1))
  elif [[ $rc -eq 77 ]]; then
    echo "  SKIP: $name"
    SKIP=$((SKIP + 1))
  else
    echo "FAIL: $name"
    FAIL=$((FAIL + 1))
  fi
  trap - EXIT
  rm -rf "$tmp"
}

assert_eq() {
  local got="$1" expected="$2" msg="${3:-}"
  if [[ "$got" != "$expected" ]]; then
    echo "  assert_eq failed${msg:+ ($msg)}: got '$got', expected '$expected'" >&2
    return 1
  fi
}

# Bash pattern match, not grep: a needle with newlines must match as one block.
assert_contains() {
  local haystack="$1" needle="$2" msg="${3:-}"
  if [[ "$haystack" != *"$needle"* ]]; then
    echo "  assert_contains failed${msg:+ ($msg)}: '$needle' not found in output" >&2
    return 1
  fi
}

# capture CMD...: runs CMD and keeps its combined output in CAPTURE_OUT and its status in CAPTURE_RC
capture() {
  local out
  CAPTURE_RC=0
  out="$("$@" 2>&1)" || CAPTURE_RC=$?
  CAPTURE_OUT="$out"
}

# expect_pass: the captured command succeeded
expect_pass() {
  [[ $CAPTURE_RC -eq 0 ]] || { echo "  expected success, exit $CAPTURE_RC:" >&2; echo "$CAPTURE_OUT" >&2; return 1; }
}

# expect_failure MESSAGE...: the captured command failed, and its output names each MESSAGE (the specific reason)
expect_failure() {
  [[ $CAPTURE_RC -ne 0 ]] || { echo "  expected failure, but it succeeded" >&2; return 1; }
  local m
  for m in "$@"; do
    assert_contains "$CAPTURE_OUT" "$m" "failure reason" || return 1
  done
}

# _golden_stamp: a digest of what the golden build reads from the repository, so that an edit rebuilds the golden package
_golden_stamp() {
  (cd "$ROOT" && find scripts product trust test -type f | LC_ALL=C sort | while IFS= read -r f; do
    printf '%s\n' "$f"
    cat "$f"
  done; printf '%s\n' "$APPLICATION_SOURCE_COMMIT") | openssl dgst -sha256 | awk '{print $NF}'
}

# _golden: composes the Product once under GOLDEN_DIR: application, build, sign, package (which runs check-package)
_golden() {
  local stamp step
  stamp="$(_golden_stamp)"
  if [[ -f "$GOLDEN_DIR/stamp" && "$(cat "$GOLDEN_DIR/stamp")" == "$stamp" ]]; then
    return 0
  fi
  rm -rf "$GOLDEN_DIR"
  mkdir -p "$GOLDEN_DIR"
  for step in application build sign package; do
    BUILD_DIR="$GOLDEN_DIR" bash "$ROOT/scripts/product.sh" "$step" > "$GOLDEN_DIR/$step.log" 2>&1 \
      || { cat "$GOLDEN_DIR/$step.log" >&2; echo "golden build failed at $step" >&2; return 1; }
  done
  printf '%s\n' "$stamp" > "$GOLDEN_DIR/stamp"
}

# _copy_app_ctf TMP: the golden application CTF, as build/application-ctf of a test
_copy_app_ctf() {
  mkdir -p "$1"
  cp -R "$GOLDEN_DIR/application-ctf" "$1/application-ctf"
}

# _copy_product DIR: a copy of product/ that a test can change; the golden package is not touched
_copy_product() {
  cp -R "$PRODUCT_DIR" "$1"
}

# _check PACKAGE KEY [OUT]: runs check-package.sh on PACKAGE with PRODUCT_KEY KEY, into a fresh CHECK_OUT
_check() {
  capture env PACKAGE_DIR="$1" PRODUCT_KEY="$2" CHECK_OUT="${3:-$1.check}" bash "$ROOT/scripts/check-package.sh"
}

# _verify PACKAGE KEY REF: ocm verify of REF in the CTF of PACKAGE with KEY, the component's own signature only
_verify() {
  local cfg="$1.verify.ocmconfig"
  _verify_config "$2" "$cfg"
  capture "$OCM" verify cv --signature default --config "$cfg" "ctf::$1/ctf//$3"
}

# _stray_digest: the digest of the bytes "stray", which tests add to a package as an unreferenced blob
_stray_digest() {
  printf 'stray' | openssl dgst -sha256 | awk '{print "sha256:" $NF}'
}

# The served kinds that the application's published resources use: the delivery kinds from hello-world-deploy, and the
# kro and Flux kinds from hello-world-rgd, which the RGD's templates name.
KINDS_PY='
import sys, yaml
kinds = set()
for d in yaml.safe_load_all(open(sys.argv[1])):
    if d and d.get("apiVersion", "").startswith("delivery.ocm.software/"):
        kinds.add(d["apiVersion"] + " " + d["kind"])
for d in yaml.safe_load_all(open(sys.argv[2])):
    if not d:
        continue
    if d.get("kind") == "ResourceGraphDefinition":
        kinds.add(d["apiVersion"] + " " + d["kind"])
    for r in d.get("spec", {}).get("resources", []):
        t = r.get("template", {})
        if t.get("apiVersion", "").startswith(("source.toolkit.fluxcd.io/", "kustomize.toolkit.fluxcd.io/", "delivery.ocm.software/")):
            kinds.add(t["apiVersion"] + " " + t["kind"])
print("\n".join(sorted(kinds)))
'

test_t1_versions_differ_and_reference_pinned() {
  _golden
  local product_version app_version digest
  product_version="$(jq -r .component.version "$GOLDEN_DIR/check/product.json")"
  app_version="$(jq -r .component.version "$GOLDEN_DIR/check/application.json")"
  [[ "$product_version" != "$app_version" ]] || { echo "  product and application both $app_version" >&2; return 1; }
  digest="$(jq -r '.component.componentReferences[0].digest.value' "$GOLDEN_DIR/check/product.json")"
  assert_eq "$digest" "$APPLICATION_DIGEST" "reference digest is the release digest" || return 1
  assert_eq "$(jq -r '.component.componentReferences[0].version' "$GOLDEN_DIR/check/product.json")" \
    "$APPLICATION_VERSION" "reference version" || return 1
}
run_test "T1 product and application versions differ, reference is the release digest" test_t1_versions_differ_and_reference_pinned

test_t2_contract_matches_published_release() {
  _golden
  local c="$PRODUCT_DIR/capability-contract.json" res="$GOLDEN_DIR/application-release/resources" key v
  # The served kinds come from the published deploy and RGD resources of the verified release
  assert_eq "$(jq -r '.layers.platform.facts.servedKinds | sort | .[]' "$c")" \
    "$(python3 -I -c "$KINDS_PY" "$res/name_hello-world-deploy" "$res/name_hello-world-rgd")" "served kinds" || return 1
  # The other platform facts are declared: the release does not carry them, so only their form is checked here
  for key in ocmControllerChart kro flux kubernetes; do
    v="$(jq -r --arg k "$key" '.layers.platform.facts[$k]' "$c")"
    [[ "$v" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "  $key is not a version: $v" >&2; return 1; }
  done
  v="$(jq -r .layers.platform.facts.registryAPI "$c")"
  [[ "$v" =~ ^v[0-9]+$ ]] || { echo "  registryAPI is not an API version: $v" >&2; return 1; }
  v="$(jq -r .layers.platform.facts.rgdReaderRBAC "$c")"
  [[ "$v" =~ ^kro\.run/resourcegraphdefinitions:(get|list|watch)(,(get|list|watch))*$ ]] \
    || { echo "  rgdReaderRBAC is not a rule: $v" >&2; return 1; }
  assert_eq "$(jq -r .layers.infrastructure.facts.nodeArchitectures[] "$c" | tr '\n' ' ')" "amd64 arm64 " "node architectures" || return 1
}
run_test "T2 served kinds equal the published release, and the declared platform facts have the right form" test_t2_contract_matches_published_release

test_t3_wrong_application_digest_fails_build() {
  _golden
  local d="$1/product"
  _copy_product "$d"
  _copy_app_ctf "$1"
  jq --arg z "$ZEROS" '.componentDigest.value = $z' "$d/application-release.json" > "$d/x.json" && mv "$d/x.json" "$d/application-release.json"
  capture env PRODUCT_DIR="$d" BUILD_DIR="$1" bash "$ROOT/scripts/product.sh" build
  expect_failure "digest mismatch" || return 1
}
run_test "T3 wrong application digest makes build fail" test_t3_wrong_application_digest_fails_build

test_t4_wrong_key_and_changed_descriptor_fail() {
  _golden
  local other="$1/other"
  mkdir -p "$other"
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$other/private.pem" 2>/dev/null
  openssl pkey -in "$other/private.pem" -pubout -out "$other/public.pem" 2>/dev/null
  _check "$GOLDEN_DIR/package" "$other/public.pem" "$1/check-wrong-key"
  expect_failure "step 2 failed" "does not verify with PRODUCT_KEY" || return 1
  bash "$ROOT/test/tamper.sh" reference "$GOLDEN_DIR/package" "$1/tampered" >/dev/null
  _check "$1/tampered" "$GOLDEN_DIR/keys/public.pem" "$1/check-tampered"
  expect_failure "step 2 failed" "digest mismatch" || return 1
}
run_test "T4 wrong key and a changed Product descriptor fail the signature step" test_t4_wrong_key_and_changed_descriptor_fail

test_t5_altered_application_passes_verify_and_fails_gate() {
  _golden
  bash "$ROOT/test/tamper.sh" application "$GOLDEN_DIR/package" "$1/app" >/dev/null
  _verify "$1/app" "$GOLDEN_DIR/keys/public.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
  expect_pass || return 1
  _check "$1/app" "$GOLDEN_DIR/keys/public.pem" "$1/check-app"
  expect_failure "step 5 failed" "the application in the package does not verify" "does not match pinned digest" || return 1
  _empty_config "$1/empty.ocmconfig"
  capture "$OCM" --config "$1/empty.ocmconfig" transfer cv "ctf::$1/app/ctf//$PRODUCT_COMPONENT:$PRODUCT_VERSION" \
    "ctf::$1/xfer" --recursive </dev/null
  expect_failure "digest mismatch" || return 1
}
run_test "T5 altered application: Product verify passes, gate fails at step 5, recursive transfer reports digest mismatch" test_t5_altered_application_passes_verify_and_fails_gate

test_t6_deleted_blob_passes_verify_and_fails_gate() {
  _golden
  local rgd
  rgd="$(jq -r '.component.resources[] | select(.name == "hello-world-rgd") | .access.localReference' "$GOLDEN_DIR/check/application.json")"
  bash "$ROOT/test/tamper.sh" missing "$GOLDEN_DIR/package" "$1/missing" >/dev/null
  _verify "$1/missing" "$GOLDEN_DIR/keys/public.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
  expect_pass || return 1
  _check "$1/missing" "$GOLDEN_DIR/keys/public.pem" "$1/check-missing"
  expect_failure "step 5 failed" "the application in the package does not verify" "${rgd#sha256:}" || return 1
}
run_test "T6 deleted blob: Product verify passes, gate fails at step 5 on the named blob" test_t6_deleted_blob_passes_verify_and_fails_gate

test_t7_external_access_fails_step4_before_download() {
  _golden
  bash "$ROOT/test/tamper.sh" external "$GOLDEN_DIR/package" "$1/external" >/dev/null
  # The access is not signed: the application's own signature still verifies
  _verify "$1/external" "$APPLICATION_KEY" "github.com/lioramilbaum/application:$APPLICATION_VERSION"
  expect_pass || return 1
  # Every ocm call the gate makes goes through this wrapper, so a download would be in the log
  local log="$1/ocm.log" wrap="$1/ocm-logged"
  printf '#!/usr/bin/env bash\necho "$*" >> %q\nexec ocm "$@"\n' "$log" > "$wrap"
  chmod +x "$wrap"
  capture env OCM="$wrap" PACKAGE_DIR="$1/external" PRODUCT_KEY="$GOLDEN_DIR/keys/public.pem" CHECK_OUT="$1/check-external" \
    bash "$ROOT/scripts/check-package.sh"
  expect_failure "step 4 failed" "resources are not local blobs" "hello-world-image ociArtifact/v1" || return 1
  assert_contains "$CAPTURE_OUT" "step 2 ok" "signatures checked before the access" || return 1
  [[ -s "$log" ]] || { echo "  the wrapper was not used" >&2; return 1; }
  # A download is any call whose first argument is download, wherever the call sits in the logged line
  if grep -Eq '(^| )download( |$)' "$log"; then
    echo "  a download ran before step 4 failed:" >&2; grep -E '(^| )download( |$)' "$log" >&2; return 1
  fi
  # No call may reach a reference outside the package
  if grep -Eq 'oci::|ghcr\.io|https?://' "$log"; then
    echo "  a call reached a reference outside the package:" >&2; grep -E 'oci::|ghcr\.io|https?://' "$log" >&2; return 1
  fi
}
run_test "T7 external image access: signature passes, gate fails at step 4 with no download" test_t7_external_access_fails_step4_before_download

test_t8_extra_component_chart_or_blob_fails() {
  _golden
  # An extra component version in the index, which the Product does not reference
  cp -R "$GOLDEN_DIR/package" "$1/extra"
  printf 'name: github.com/lioramilbaum/extra\nversion: 1.0.0\nprovider:\n  name: github.com/lioramilbaum\n' > "$1/extra.yaml"
  "$OCM" add cv --repository "ctf::$1/extra/ctf" --constructor "$1/extra.yaml" </dev/null >/dev/null 2>&1
  _check "$1/extra" "$GOLDEN_DIR/keys/public.pem" "$1/check-extra"
  expect_failure "step 3 failed" "the index holds repositories" || return 1
  # A Helm chart in the Product: the Product is rebuilt and signed with its own key, so only step 7 can fail
  _copy_product "$1/product"
  printf '{"chart": true}\n' > "$1/product/chart.json"
  cat >> "$1/product/component-constructor.yaml" <<'EOC'
  - name: chart
    type: helmChart
    version: ${PRODUCT_VERSION}
    input:
      type: File/v1
      path: ./chart.json
      mediaType: application/json
EOC
  local out="$1/helm"
  mkdir -p "$out"
  cp -R "$GOLDEN_DIR/application-ctf" "$out/application-ctf"
  env BUILD_DIR="$out" PRODUCT_DIR="$1/product" bash "$ROOT/scripts/product.sh" build >/dev/null
  env BUILD_DIR="$out" PRODUCT_DIR="$1/product" bash "$ROOT/scripts/product.sh" sign >/dev/null
  capture env BUILD_DIR="$out" PRODUCT_DIR="$1/product" bash "$ROOT/scripts/product.sh" package
  expect_failure "step 7 failed" "helmChart resources are present" || return 1
}
run_test "T8 extra component or Helm chart fails the gate" test_t8_extra_component_chart_or_blob_fails

test_t9_unresolvable_dependency_fails_build() {
  _golden
  _copy_product "$1/product"
  _copy_app_ctf "$1"
  jq '.dependencies += [{"name": "hello-world-missing", "resolution": "package"}]' "$1/product/capability-contract.json" > "$1/c.json"
  mv "$1/c.json" "$1/product/capability-contract.json"
  capture env PRODUCT_DIR="$1/product" BUILD_DIR="$1" bash "$ROOT/scripts/product.sh" build
  expect_failure "unresolved contract dependency: hello-world-missing" || return 1
}
run_test "T9 unresolvable contract dependency fails build" test_t9_unresolvable_dependency_fails_build

test_t10_no_reference_to_application_checkout() {
  local hits
  hits="$(grep -rnE 'vendor/|APP_DIR|submodule|gitmodules|recurse-submodules|application/scripts|application/\.devcontainer|release\.sh|keys\.sh|bootstrap-bundle|scripts/build\.sh|make build\b|bash [^ ]*build\.sh' \
    "$ROOT/scripts" "$ROOT/Makefile" "$ROOT/.github" "$ROOT/.devcontainer" || true)"
  assert_eq "$hits" "" "no reference to an application source checkout or its scripts" || return 1
}
run_test "T10 no script, workflow, Makefile target or devcontainer file refers to an application checkout" test_t10_no_reference_to_application_checkout

test_check_package_fails_closed_on_layout_and_keys() {
  _golden
  cp -R "$GOLDEN_DIR/package" "$1/symlink"
  ln -s blobs "$1/symlink/ctf/alias"
  _check "$1/symlink" "$GOLDEN_DIR/keys/public.pem" "$1/c1"
  expect_failure "step 1 failed" "symlink" || return 1
  cp -R "$GOLDEN_DIR/package" "$1/private"
  echo "-----BEGIN PRIVATE KEY-----" > "$1/private/ctf/notes.txt"
  _check "$1/private" "$GOLDEN_DIR/keys/public.pem" "$1/c2"
  expect_failure "step 1 failed" "private key material" || return 1
  _check "$GOLDEN_DIR/package" "$1/missing-key.pem" "$1/c3"
  expect_failure "step 1 failed" "key not found" || return 1
  _check "$GOLDEN_DIR/package" "$GOLDEN_DIR/keys/public.pem" "$1/c4"
  expect_pass || return 1
  assert_contains "$CAPTURE_OUT" "check-package: passed" || return 1
}
run_test "check-package fails closed on layout, private key material and missing key" test_check_package_fails_closed_on_layout_and_keys

test_check_package_pinned_product_digest() {
  _golden
  capture env PACKAGE_DIR="$GOLDEN_DIR/package" PRODUCT_KEY="$GOLDEN_DIR/keys/public.pem" PRODUCT_DIGEST="$ZEROS" \
    CHECK_OUT="$1/check-pinned" bash "$ROOT/scripts/check-package.sh"
  expect_failure "step 2 failed" "PRODUCT_DIGEST" || return 1
}
run_test "check-package rejects a Product digest that is not pinned" test_check_package_pinned_product_digest

test_check_package_requires_digest_for_release_version() {
  _golden
  capture env PACKAGE_DIR="$GOLDEN_DIR/package" PRODUCT_KEY="$GOLDEN_DIR/keys/public.pem" PRODUCT_VERSION=1.0.0 \
    CHECK_OUT="$1/check-release" bash "$ROOT/scripts/check-package.sh"
  expect_failure "step 2 failed" "PRODUCT_DIGEST is required for PRODUCT_VERSION 1.0.0" || return 1
}
run_test "check-package requires PRODUCT_DIGEST for a release version" test_check_package_requires_digest_for_release_version

test_check_package_version_rule() {
  _golden
  local v
  capture env -u PRODUCT_VERSION PACKAGE_DIR="$GOLDEN_DIR/package" PRODUCT_KEY="$GOLDEN_DIR/keys/public.pem" \
    CHECK_OUT="$1/check-unset" bash "$ROOT/scripts/check-package.sh"
  expect_failure "PRODUCT_VERSION must be set" || return 1
  # Only X.Y.Z-dev is a dev build. Every other version needs PRODUCT_DIGEST, including an empty one.
  for v in "" 1.0.0 1.0.0+x-dev 1.0.0-devel -dev; do
    capture env PRODUCT_VERSION="$v" PACKAGE_DIR="$GOLDEN_DIR/package" PRODUCT_KEY="$GOLDEN_DIR/keys/public.pem" \
      CHECK_OUT="$1/check-version" bash "$ROOT/scripts/check-package.sh"
    if [[ -z "$v" ]]; then
      expect_failure "PRODUCT_VERSION must be set" || return 1
    else
      expect_failure "step 2 failed" "PRODUCT_DIGEST is required for PRODUCT_VERSION $v" || return 1
    fi
  done
}
run_test "check-package takes PRODUCT_VERSION with no default and needs a digest unless it is X.Y.Z-dev" test_check_package_version_rule

test_dev_version_needs_no_digest() {
  _golden
  mkdir -p "$1/dev"
  _copy_app_ctf "$1/dev"
  env BUILD_DIR="$1/dev" PRODUCT_VERSION=1.0.0-dev bash "$ROOT/scripts/product.sh" build >/dev/null
  env BUILD_DIR="$1/dev" PRODUCT_VERSION=1.0.0-dev bash "$ROOT/scripts/product.sh" sign >/dev/null
  capture env -u PRODUCT_DIGEST BUILD_DIR="$1/dev" PRODUCT_VERSION=1.0.0-dev bash "$ROOT/scripts/product.sh" package
  expect_pass || return 1
  assert_contains "$CAPTURE_OUT" "check-package: passed" || return 1
}
run_test "a 1.0.0-dev package passes the gate with no PRODUCT_DIGEST" test_dev_version_needs_no_digest

test_sign_refuses_missing_signing_key() {
  _golden
  cp -R "$GOLDEN_DIR/product-ctf" "$1/product-ctf"
  capture env BUILD_DIR="$1" SIGNING_KEY="$1/absent.pem" bash "$ROOT/scripts/product.sh" sign
  expect_failure "SIGNING_KEY not found" || return 1
  [[ ! -e "$1/absent.pem" ]] || { echo "  a key was created at SIGNING_KEY" >&2; return 1; }
}
run_test "sign refuses a missing SIGNING_KEY and creates no key there" test_sign_refuses_missing_signing_key

test_sign_refuses_throwaway_key_for_release_version() {
  _golden
  cp -R "$GOLDEN_DIR/product-ctf" "$1/product-ctf"
  local v
  for v in 1.0.0 1.0.0-devel 1.0.0+x-dev; do
    capture env BUILD_DIR="$1" PRODUCT_VERSION="$v" bash "$ROOT/scripts/product.sh" sign
    expect_failure "refusing a throwaway key for PRODUCT_VERSION $v" || return 1
  done
  [[ ! -e "$1/keys" ]] || { echo "  a throwaway key was created" >&2; return 1; }
}
run_test "sign refuses a throwaway key for a release version" test_sign_refuses_throwaway_key_for_release_version

test_sign_warns_when_throwaway_key_is_used() {
  _golden
  assert_contains "$(cat "$GOLDEN_DIR/sign.log")" "WARNING: signing with a throwaway development key" || return 1
}
run_test "sign warns when a throwaway development key is used" test_sign_warns_when_throwaway_key_is_used

test_package_refuses_directory_outside_build() {
  _golden
  cp -R "$GOLDEN_DIR/product-ctf" "$1/product-ctf"
  mkdir -p "$1/keep"
  echo keep > "$1/keep/file"
  capture env BUILD_DIR="$1" PACKAGE_DIR="$1/../escape" bash "$ROOT/scripts/product.sh" package
  expect_failure "PACKAGE_DIR must be a path inside BUILD_DIR" || return 1
  capture env BUILD_DIR="$1" PACKAGE_DIR="$1" bash "$ROOT/scripts/product.sh" package
  expect_failure "PACKAGE_DIR must be a path inside BUILD_DIR" || return 1
  [[ -f "$1/keep/file" && -d "$1/product-ctf" ]] || { echo "  a path outside BUILD_DIR was removed" >&2; return 1; }
}
run_test "package refuses a PACKAGE_DIR outside BUILD_DIR" test_package_refuses_directory_outside_build


test_closed_world_extra_file_fails_step1() {
  _golden
  cp -R "$GOLDEN_DIR/package" "$1/extra-file"
  printf 'chart' > "$1/extra-file/ctf/chart.tgz"
  _verify "$1/extra-file" "$GOLDEN_DIR/keys/public.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
  expect_pass || return 1
  _check "$1/extra-file" "$GOLDEN_DIR/keys/public.pem" "$1/check-extra-file"
  expect_failure "step 1 failed" "unexpected entry in ctf/: chart.tgz" || return 1
}
run_test "A extra file in ctf/ passes ocm verify and fails step 1" test_closed_world_extra_file_fails_step1

test_closed_world_unlisted_blobs_fail_step1() {
  _golden
  cp -R "$GOLDEN_DIR/package" "$1/payload"
  printf 'payload' > "$1/payload/ctf/blobs/payload.bin"
  _verify "$1/payload" "$GOLDEN_DIR/keys/public.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
  expect_pass || return 1
  _check "$1/payload" "$GOLDEN_DIR/keys/public.pem" "$1/check-payload"
  expect_failure "step 1 failed" "unexpected entry in ctf/: blobs/payload.bin" || return 1
  cp -R "$GOLDEN_DIR/package" "$1/sha512"
  printf 'payload' > "$1/sha512/ctf/blobs/sha512.$(printf payload | openssl dgst -sha512 | awk '{print $NF}')"
  _check "$1/sha512" "$GOLDEN_DIR/keys/public.pem" "$1/check-sha512"
  expect_failure "step 1 failed" "unexpected entry in ctf/: blobs/sha512." || return 1
}
run_test "B blobs the walk never lists, with other names, fail step 1" test_closed_world_unlisted_blobs_fail_step1

test_closed_world_untagged_index_entry_fails_step4() {
  _golden
  cp -R "$GOLDEN_DIR/package" "$1/index"
  local stray
  stray="$(_stray_digest)"
  printf 'stray' > "$1/index/ctf/blobs/sha256.${stray#sha256:}"
  jq --arg d "$stray" '.artifacts += [{"repository": "component-descriptors/github.com/lioramilbaum/application",
    "digest": $d, "mediaType": "application/vnd.oci.image.manifest.v1+json"}]' "$1/index/ctf/artifact-index.json" > "$1/x.json"
  mv "$1/x.json" "$1/index/ctf/artifact-index.json"
  _verify "$1/index" "$GOLDEN_DIR/keys/public.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
  expect_pass || return 1
  _check "$1/index" "$GOLDEN_DIR/keys/public.pem" "$1/check-index"
  expect_failure "step 4 failed" "index entry $stray is not reached from a tagged artifact" || return 1
}
run_test "C untagged index entry that nothing reaches fails step 4" test_closed_world_untagged_index_entry_fails_step4

test_closed_world_unsigned_label_digest_fails_step7() {
  _golden
  local stray
  stray="$(_stray_digest)"
  bash "$ROOT/test/tamper.sh" label-digest "$GOLDEN_DIR/package" "$1/label" >/dev/null
  _verify "$1/label" "$GOLDEN_DIR/keys/public.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
  expect_pass || return 1
  _check "$1/label" "$GOLDEN_DIR/keys/public.pem" "$1/check-label"
  expect_failure "step 7 failed" "unreferenced blobs: $stray" || return 1
}
run_test "H unsigned label whose value names a stray blob fails step 7 as unreferenced" test_closed_world_unsigned_label_digest_fails_step7

test_closed_world_unreadable_entry_fails_step1() {
  _golden
  # The entry holds a symlink and a key file, which the gate would also refuse, but it can't be read: the listing fails
  cp -R "$GOLDEN_DIR/package" "$1/unreadable"
  mkdir -p "$1/unreadable/ctf/unread"
  ln -s blobs "$1/unreadable/ctf/unread/alias"
  echo key > "$1/unreadable/ctf/unread/x.pem"
  chmod 000 "$1/unreadable/ctf/unread"
  # shellcheck disable=SC2064
  trap "chmod -R u+rwx '$1/unreadable' 2>/dev/null || true" EXIT
  _verify "$1/unreadable" "$GOLDEN_DIR/keys/public.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
  expect_pass || return 1
  _check "$1/unreadable" "$GOLDEN_DIR/keys/public.pem" "$1/check-unreadable"
  expect_failure "step 1 failed" "cannot list the package" || return 1
  # A blobs directory that cannot be read fails the listing with its own reason
  cp -R "$GOLDEN_DIR/package" "$1/blobs-locked"
  chmod 000 "$1/blobs-locked/ctf/blobs"
  _check "$1/blobs-locked" "$GOLDEN_DIR/keys/public.pem" "$1/check-blobs-locked"
  expect_failure "step 1 failed" "cannot list" "blobs" || return 1
  chmod -R u+rwx "$1/blobs-locked" "$1/unreadable"
}
run_test "J unreadable entry in ctf/ fails step 1 with its own reason" test_closed_world_unreadable_entry_fails_step1

test_json_blob_with_two_documents_fails_step4() {
  _golden
  cp -R "$GOLDEN_DIR/package" "$1/two"
  local d
  d="$(jq -r '[.artifacts[] | select(.tag | not) | .digest] | first' "$1/two/ctf/artifact-index.json")"
  # ocm writes blobs read-only
  chmod u+w "$1/two/ctf/blobs/${d/:/.}"
  printf '{}\n{}\n' >> "$1/two/ctf/blobs/${d/:/.}"
  _check "$1/two" "$GOLDEN_DIR/keys/public.pem" "$1/check-two"
  expect_failure "step 4 failed" "is not exactly one JSON document" || return 1
}
run_test "a JSON blob with two documents fails step 4" test_json_blob_with_two_documents_fails_step4

test_closed_world_extra_layer_in_unsigned_manifest_fails_step4() {
  _golden
  bash "$ROOT/test/tamper.sh" layer "$GOLDEN_DIR/package" "$1/layer" >/dev/null
  _verify "$1/layer" "$GOLDEN_DIR/keys/public.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
  expect_pass || return 1
  _check "$1/layer" "$GOLDEN_DIR/keys/public.pem" "$1/check-layer"
  expect_failure "step 4 failed" "has layers its descriptor and resources do not name" "unexpected: $(_stray_digest)" || return 1
}
run_test "extra layer in an unsigned component manifest fails step 4" test_closed_world_extra_layer_in_unsigned_manifest_fails_step4

test_closed_world_extra_key_in_unsigned_config_fails_step4() {
  _golden
  bash "$ROOT/test/tamper.sh" config "$GOLDEN_DIR/package" "$1/config" >/dev/null
  _verify "$1/config" "$GOLDEN_DIR/keys/public.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
  expect_pass || return 1
  _check "$1/config" "$GOLDEN_DIR/keys/public.pem" "$1/check-config"
  expect_failure "step 4 failed" "component config holds content its descriptor does not name" || return 1
}
run_test "extra key in an unsigned component config fails step 4" test_closed_world_extra_key_in_unsigned_config_fails_step4

test_access_refuses_global_access_key() {
  _golden
  bash "$ROOT/test/tamper.sh" global-access "$GOLDEN_DIR/package" "$1/global" >/dev/null
  _verify "$1/global" "$APPLICATION_KEY" "github.com/lioramilbaum/application:$APPLICATION_VERSION"
  expect_pass || return 1
  _check "$1/global" "$GOLDEN_DIR/keys/public.pem" "$1/check-global"
  expect_failure "step 4 failed" "unexpected access keys [globalAccess]" || return 1
}
run_test "LocalBlob access with globalAccess fails step 4 on its keys" test_access_refuses_global_access_key

test_application_sources_and_repository_contexts_are_written_form() {
  _golden
  local mode
  for mode in source-access repository-context; do
    bash "$ROOT/test/tamper.sh" "$mode" "$GOLDEN_DIR/package" "$1/$mode" >/dev/null
    _verify "$1/$mode" "$GOLDEN_DIR/keys/public.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
    expect_pass || return 1
    _check "$1/$mode" "$GOLDEN_DIR/keys/public.pem" "$1/check-$mode"
    expect_failure "step 4 failed" "the application's sources and repositoryContexts are not the ones OCM writes" || return 1
  done
}
run_test "application sources have only the git access keys and no repository contexts" test_application_sources_and_repository_contexts_are_written_form

# _verify_app REPO OUT [KEY]: verify-application.sh, run in the current shell's environment
_verify_app() {
  capture bash "$ROOT/scripts/verify-application.sh" "$@"
}

test_verify_application_accepts_the_release() {
  _golden
  _verify_app "ctf::$GOLDEN_DIR/application-ctf" "$1/verify"
  expect_pass || return 1
  [[ -f "$1/verify/resources/name_hello-world-rgd" && -f "$1/verify/release.json" ]] \
    || { echo "  the resources or the release facts were not written" >&2; return 1; }
  assert_eq "$(jq -S -c '.resources | map(.identity.name) | sort' "$1/verify/release.json")" \
    "$(jq -S -c '.resources | map(.identity.name) | sort' "$PRODUCT_DIR/application-release.json")" "resource names" || return 1
}
run_test "verify-application accepts the golden release and writes its resources" test_verify_application_accepts_the_release

test_verify_application_wrong_key_fails() {
  _golden
  mkdir -p "$1/other"
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$1/other/private.pem" 2>/dev/null
  openssl pkey -in "$1/other/private.pem" -pubout -out "$1/other/public.pem" 2>/dev/null
  _verify_app "ctf::$GOLDEN_DIR/application-ctf" "$1/wrong" "$1/other/public.pem"
  expect_failure "the application key does not match publicKeySHA256" || return 1
}
run_test "verify-application refuses a key that is not the pinned key" test_verify_application_wrong_key_fails

test_verify_application_key_hash_mismatch_fails() {
  _golden
  local d="$1/product"
  _copy_product "$d"
  jq --arg z "$ZEROS" '.publicKeySHA256 = $z' "$d/application-release.json" > "$1/x.json" && mv "$1/x.json" "$d/application-release.json"
  capture env PRODUCT_DIR="$d" bash "$ROOT/scripts/verify-application.sh" "ctf::$GOLDEN_DIR/application-ctf" "$1/hash"
  expect_failure "the application key does not match publicKeySHA256" || return 1
}
run_test "verify-application refuses a key whose hash is not the pinned publicKeySHA256" test_verify_application_key_hash_mismatch_fails

test_verify_application_pinned_digest_fails_signature() {
  _golden
  local d="$1/product"
  _copy_product "$d"
  jq --arg z "$ZEROS" '.componentDigest.value = $z' "$d/application-release.json" > "$1/x.json" && mv "$1/x.json" "$d/application-release.json"
  capture env PRODUCT_DIR="$d" bash "$ROOT/scripts/verify-application.sh" "ctf::$GOLDEN_DIR/application-ctf" "$1/digest"
  expect_failure "signature verification failed for" "does not match pinned digest" || return 1
}
run_test "verify-application refuses a pinned digest that the signature does not cover" test_verify_application_pinned_digest_fails_signature

test_verify_application_wrong_commit_fails() {
  _golden
  local d="$1/product"
  _copy_product "$d"
  jq --arg z "$ZEROS" '.source.commit = $z' "$d/application-release.json" > "$1/x.json" && mv "$1/x.json" "$d/application-release.json"
  capture env PRODUCT_DIR="$d" bash "$ROOT/scripts/verify-application.sh" "ctf::$GOLDEN_DIR/application-ctf" "$1/commit"
  expect_failure "signed commit label" "differs from source.commit in product/application-release.json" || return 1
}
run_test "verify-application refuses a signed commit that is not the pinned source.commit" test_verify_application_wrong_commit_fails

test_verify_application_changed_resource_list_fails() {
  _golden
  local d="$1/product"
  _copy_product "$d"
  jq '.resources |= map(select(.identity.name != "hello-world-rgd"))' "$d/application-release.json" > "$1/x.json" && mv "$1/x.json" "$d/application-release.json"
  capture env PRODUCT_DIR="$d" bash "$ROOT/scripts/verify-application.sh" "ctf::$GOLDEN_DIR/application-ctf" "$1/resources"
  expect_failure "the verified facts differ from product/application-release.json" || return 1
}
run_test "verify-application refuses a resource list that differs from the pinned one" test_verify_application_changed_resource_list_fails

test_verify_application_missing_artifact_fails() {
  _golden
  _copy_app_ctf "$1"
  local rgd
  rgd="$(jq -r '.resources[] | select(.identity.name == "hello-world-rgd") | .digest.value' "$PRODUCT_DIR/application-release.json")"
  rm "$1/application-ctf/blobs/sha256.$rgd"
  _verify_app "ctf::$1/application-ctf" "$1/missing"
  expect_failure "cannot download resource name=hello-world-rgd" || return 1
}
run_test "verify-application refuses a release with a missing resource blob" test_verify_application_missing_artifact_fails

test_verify_application_label_differs_from_access_fails() {
  _golden
  # The access is not in the signature, so the signature still verifies; the signed label then disagrees with access.commit
  bash "$ROOT/test/tamper.sh" access-commit "$GOLDEN_DIR/package" "$1/access" >/dev/null
  _verify_app "ctf::$1/access/ctf" "$1/access-out"
  expect_failure "signed commit label (a3498061435f66afc5943d63d24e0dd5805708a7) differs from access.commit (0123456789abcdef0123456789abcdef01234567)" || return 1
}
run_test "verify-application refuses a signed commit label that differs from access.commit" test_verify_application_label_differs_from_access_fails

test_verify_application_source_repo_differs_from_pin_fails() {
  _golden
  local d="$1/product"
  _copy_product "$d"
  jq '.source.repository = "https://github.com/example/other"' "$d/application-release.json" > "$1/x.json" && mv "$1/x.json" "$d/application-release.json"
  capture env PRODUCT_DIR="$d" bash "$ROOT/scripts/verify-application.sh" "ctf::$GOLDEN_DIR/application-ctf" "$1/repo"
  expect_failure "source repository https://github.com/lioramilbaum/application differs from product/application-release.json" || return 1
}
run_test "verify-application refuses a source repository that differs from the pin" test_verify_application_source_repo_differs_from_pin_fails

test_verify_application_replaces_only_its_outputs() {
  _golden
  local out="$1/out"
  mkdir -p "$out/resources" && echo stale > "$out/resources/old" && echo stale > "$out/release.json" && echo keep > "$out/other.txt"
  _verify_app "ctf::$GOLDEN_DIR/application-ctf" "$out"
  expect_pass || return 1
  [[ ! -e "$out/resources/old" ]] || { echo "  a stale resource was kept" >&2; return 1; }
  jq -e '.ociReference | test("@sha256:[0-9a-f]{64}$")' "$out/release.json" >/dev/null \
    || { echo "  release.json was not replaced by the verified facts" >&2; return 1; }
  [[ "$(cat "$out/other.txt")" == keep ]] || { echo "  a file outside the outputs was changed" >&2; return 1; }
}
run_test "verify-application replaces only its resources and release.json" test_verify_application_replaces_only_its_outputs

test_verify_application_refuses_repository_folder() {
  _golden
  capture bash "$ROOT/scripts/verify-application.sh" "ctf::$GOLDEN_DIR/application-ctf" "$ROOT"
  expect_failure "OUT_DIR must not be a root or repository folder" || return 1
  [[ -f "$ROOT/scripts/lib.sh" && -d "$ROOT/product" ]] || { echo "  a repository folder was changed" >&2; return 1; }
}
run_test "verify-application refuses a repository folder as its output" test_verify_application_refuses_repository_folder

test_product_application_refuses_unpinned_reference() {
  _golden
  # Needs the network, like the golden build: the verified reference is compared with the pinned ociReference
  local d="$1/product"
  _copy_product "$d"
  jq --arg z "$ZEROS" '.ociReference = (.ociReference | sub("@sha256:[0-9a-f]{64}$"; "@sha256:" + $z))' "$d/application-release.json" > "$1/x.json" && mv "$1/x.json" "$d/application-release.json"
  capture env PRODUCT_DIR="$d" BUILD_DIR="$1/build" bash "$ROOT/scripts/product.sh" application
  expect_failure "differs from ociReference in product/application-release.json" || return 1
  [[ ! -e "$1/build/application-ctf" ]] || { echo "  the application was transferred" >&2; return 1; }
}
run_test "product.sh application refuses a verified reference that is not the pinned ociReference" test_product_application_refuses_unpinned_reference

test_workflows_pin_actions_and_minimal_permissions() {
  local f uses
  for f in "$ROOT"/.github/workflows/*.y*ml; do
    while IFS= read -r uses; do
      [[ "$uses" =~ @[0-9a-f]{40}([[:space:]]|$) ]] || { echo "  not pinned by SHA in $f: $uses" >&2; return 1; }
    done < <(grep -E '^\s*-?\s*uses:' "$f" | sed -E 's/^\s*-?\s*uses:\s*//')
    grep -qE '^permissions:' "$f" || { echo "  no top-level permissions in $f" >&2; return 1; }
    ! grep -qE 'pull_request_target|secrets\.' "$f" || { echo "  $f uses secrets or pull_request_target" >&2; return 1; }
  done
}
run_test "workflows pin actions by SHA, set permissions and use no secrets" test_workflows_pin_actions_and_minimal_permissions

if [[ $((PASS + FAIL + SKIP)) -eq 0 ]]; then
  echo "no test ran${TEST_ONLY:+: TEST_ONLY=$TEST_ONLY matches no test name}" >&2
  exit 1
fi
echo ""
echo "Results: $PASS passed, $FAIL failed, $SKIP skipped"
[[ $FAIL -eq 0 ]]
