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
  # A tampered Product is signed with its own throwaway key: the gate passes that key's signature and refuses the pinned
  # reference at step 5, and the Product key refuses the same package at step 2
  bash "$ROOT/test/tamper.sh" reference-resigned "$GOLDEN_DIR/package" "$1/tampered" >/dev/null
  _check "$1/tampered" "$1/product-public-key.pem" "$1/check-tampered"
  expect_failure "step 5 failed" "the pinned release is" || return 1
  _check "$1/tampered" "$GOLDEN_DIR/keys/public.pem" "$1/check-tampered-golden"
  expect_failure "step 2 failed" "does not verify with PRODUCT_KEY" || return 1
}
run_test "T4 wrong key refuses at step 2; a tampered Product is refused at step 5 under its own key and at step 2 under the Product key" test_t4_wrong_key_and_changed_descriptor_fail

test_t5_altered_application_passes_verify_and_fails_gate() {
  _golden
  bash "$ROOT/test/tamper.sh" application "$GOLDEN_DIR/package" "$1/app" >/dev/null
  _verify "$1/app" "$1/product-public-key.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
  expect_pass || return 1
  _check "$1/app" "$1/product-public-key.pem" "$1/check-app"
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
  _verify "$1/missing" "$1/product-public-key.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
  expect_pass || return 1
  _check "$1/missing" "$1/product-public-key.pem" "$1/check-missing"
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
  capture env OCM="$wrap" PACKAGE_DIR="$1/external" PRODUCT_KEY="$1/product-public-key.pem" CHECK_OUT="$1/check-external" \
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
  # Only fixture.sh, and the fixture steps of the e2e workflow (lines naming fixture), may refer to an application checkout
  local hits
  hits="$(grep -rnE 'vendor/|APP_DIR|submodule|gitmodules|recurse-submodules|application/scripts|application/\.devcontainer|release\.sh verify|keys\.sh|bootstrap-bundle|scripts/build\.sh|make build\b|bash [^ ]*build\.sh|fixture/source|sourcectl|targetctl|controller\.sh|publish\.sh|application\.git' \
    "$ROOT/scripts" "$ROOT/Makefile" "$ROOT/.github" "$ROOT/.devcontainer" "$ROOT/tools" "$ROOT/test/tamper.sh" \
    | grep -v '^[^:]*/scripts/fixture\.sh:' | grep -v '^[^:]*/e2e\.yaml:.*fixture' || true)"
  assert_eq "$hits" "" "no reference to an application source checkout or its scripts, except fixture.sh and the e2e fixture steps" || return 1
  # The checkout is fetched only by fixture.sh
  hits="$(grep -rlE 'git .*(clone|fetch)|fixture/source' "$ROOT/scripts" "$ROOT/Makefile" "$ROOT/.github" | grep -v 'scripts/fixture.sh$' || true)"
  assert_eq "$hits" "" "only fixture.sh fetches the application" || return 1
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
  _verify "$1/label" "$1/product-public-key.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
  expect_pass || return 1
  _check "$1/label" "$1/product-public-key.pem" "$1/check-label"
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
  _verify "$1/layer" "$1/product-public-key.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
  expect_pass || return 1
  _check "$1/layer" "$1/product-public-key.pem" "$1/check-layer"
  expect_failure "step 4 failed" "has layers its descriptor and resources do not name" "unexpected: $(_stray_digest)" || return 1
}
run_test "extra layer in an unsigned component manifest fails step 4" test_closed_world_extra_layer_in_unsigned_manifest_fails_step4

test_closed_world_extra_key_in_unsigned_config_fails_step4() {
  _golden
  bash "$ROOT/test/tamper.sh" config "$GOLDEN_DIR/package" "$1/config" >/dev/null
  _verify "$1/config" "$1/product-public-key.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
  expect_pass || return 1
  _check "$1/config" "$1/product-public-key.pem" "$1/check-config"
  expect_failure "step 4 failed" "component config holds content its descriptor does not name" || return 1
}
run_test "extra key in an unsigned component config fails step 4" test_closed_world_extra_key_in_unsigned_config_fails_step4

test_access_refuses_global_access_key() {
  _golden
  bash "$ROOT/test/tamper.sh" global-access "$GOLDEN_DIR/package" "$1/global" >/dev/null
  _verify "$1/global" "$APPLICATION_KEY" "github.com/lioramilbaum/application:$APPLICATION_VERSION"
  expect_pass || return 1
  _check "$1/global" "$1/product-public-key.pem" "$1/check-global"
  expect_failure "step 4 failed" "unexpected access keys [globalAccess]" || return 1
}
run_test "LocalBlob access with globalAccess fails step 4 on its keys" test_access_refuses_global_access_key

test_application_sources_and_repository_contexts_are_written_form() {
  _golden
  local mode
  for mode in source-access repository-context; do
    bash "$ROOT/test/tamper.sh" "$mode" "$GOLDEN_DIR/package" "$1/$mode" >/dev/null
    _verify "$1/$mode" "$1/product-public-key.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
    expect_pass || return 1
    _check "$1/$mode" "$1/product-public-key.pem" "$1/check-$mode"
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
      # a reusable workflow of this repository is pinned by the commit that runs it, not by a SHA
      [[ "$uses" == ./* ]] && continue
      [[ "$uses" =~ @[0-9a-f]{40}([[:space:]]|$) ]] || { echo "  not pinned by SHA in $f: $uses" >&2; return 1; }
    done < <(grep -E '^[[:space:]]*-?[[:space:]]*uses:' "$f" | sed -E 's/^[[:space:]]*-?[[:space:]]*uses:[[:space:]]*//')
    grep -qE '^permissions:' "$f" || { echo "  no top-level permissions in $f" >&2; return 1; }
    ! grep -q 'pull_request_target' "$f" || { echo "  $f uses pull_request_target" >&2; return 1; }
  done
}
run_test "workflows pin actions by SHA, set top-level permissions and never use pull_request_target" test_workflows_pin_actions_and_minimal_permissions


# _good_state CONTRACT OUT: a state that observes every fact the contract declares, as the live platform would report it
_good_state() {
  jq '{facts: {
      kubernetes: .layers.platform.facts.kubernetes,
      nodeArchitectures: .layers.infrastructure.facts.nodeArchitectures,
      registryAPI: .layers.platform.facts.registryAPI,
      ocmControllerChart: .layers.platform.facts.ocmControllerChart,
      kro: .layers.platform.facts.kro,
      flux: .layers.platform.facts.flux,
      servedKinds: .layers.platform.facts.servedKinds,
      rgdReaderRBAC: .layers.platform.facts.rgdReaderRBAC}}' "$1" > "$2"
}

test_t11_each_wrong_contract_fact_fails_check() {
  local c="$PRODUCT_DIR/capability-contract.json" st="$1/state.json" fact
  _good_state "$c" "$st"
  capture bash "$ROOT/scripts/environment.sh" check "$st" "$c"
  expect_pass || return 1
  assert_contains "$CAPTURE_OUT" "declared" "layer versions are reported as declared" || return 1
  for fact in kubernetes registryAPI ocmControllerChart kro flux rgdReaderRBAC; do
    jq --arg f "$fact" '.facts[$f] = "wrong"' "$st" > "$1/bad.json"
    capture bash "$ROOT/scripts/environment.sh" check "$1/bad.json" "$c"
    expect_failure "platform.$fact" "failed" || return 1
  done
  jq '.facts.servedKinds = .facts.servedKinds[1:]' "$st" > "$1/bad.json"
  capture bash "$ROOT/scripts/environment.sh" check "$1/bad.json" "$c"
  expect_failure "platform.servedKinds" "failed" || return 1
  jq '.facts.nodeArchitectures = ["s390x"]' "$st" > "$1/bad.json"
  capture bash "$ROOT/scripts/environment.sh" check "$1/bad.json" "$c"
  expect_failure "infrastructure.nodeArchitectures" "failed" || return 1
  # A fact the platform does not report fails: only the layer versions are declared, never observed facts
  jq '.facts.flux = null' "$st" > "$1/bad.json"
  capture bash "$ROOT/scripts/environment.sh" check "$1/bad.json" "$c"
  expect_failure "platform.flux" "not reported" || return 1
  # With no observed facts at all the check fails rather than passing on zero
  jq '.facts = {}' "$st" > "$1/bad.json"
  capture bash "$ROOT/scripts/environment.sh" check "$1/bad.json" "$c"
  expect_failure "contract fact(s) do not match" || return 1
}
run_test "T11 each wrong or unreported contract fact fails check; zero observed facts fails" test_t11_each_wrong_contract_fact_fails_check

test_t12_changed_helm_revision_fails_compare() {
  local base="$1/base.json" final="$1/final.json"
  jq -n '{facts: {kubernetes: "v1.37.0"}, identity: {helmRevisions: {ocmK8sToolkit: {revision: 1, chart: "0.26.0"}}, nodes: {n: "u1"}}}' > "$base"
  jq '.identity.helmRevisions.ocmK8sToolkit.revision = 2' "$base" > "$final"
  capture bash "$ROOT/scripts/environment.sh" compare "$base" "$base"
  expect_pass || return 1
  capture bash "$ROOT/scripts/environment.sh" compare "$base" "$final"
  expect_failure "the platform changed" || return 1
  assert_contains "$CAPTURE_OUT" '"revision": 2' "the diff names the Helm revision" || return 1
}
run_test "T12 compare detects a changed Helm revision and passes an unchanged platform" test_t12_changed_helm_revision_fails_compare

_assert_one_line() {
  [[ "$(grep -cxF -- "$2" "$1" 2>/dev/null)" -eq 1 ]] || { echo "  $1 does not carry exactly one line: '$2'" >&2; return 1; }
}
test_t13_derived_manifest_has_exact_version_and_trust() {
  _golden
  local d="$1/state" ev="$1/evidence"
  mkdir -p "$d/application-registry" "$ev"
  cp -R "$GOLDEN_DIR/application-release/resources" "$d/application-registry/resources"
  capture env BUILD_DIR="$1" EVIDENCE="$ev" PACKAGE_DIR="$1" RELEASE_DIR="$1" REGISTRY="10.0.0.5:5000" \
    bash "$ROOT/scripts/day1.sh" derive arm64
  expect_pass || return 1
  local deploy="$d/derived/deploy.yaml" inst="$d/derived/instance.yaml"
  _assert_one_line "$deploy" "  semver: $APPLICATION_VERSION" || return 1
  _assert_one_line "$deploy" "    baseUrl: 10.0.0.5:5000/ocm" || return 1
  grep -qE '^ +name: application-trust$' "$deploy" || { echo "  Component does not read application-trust" >&2; return 1; }
  grep -qE '^ +name: ocm-plain-http$' "$deploy" || { echo "  Repository does not read ocm-plain-http" >&2; return 1; }
  grep -qF -- '>=' "$deploy" && { echo "  a range is still in the derived Component" >&2; return 1; }
  _assert_one_line "$inst" "  architecture: arm64" || return 1
  _assert_one_line "$inst" "  insecure: true" || return 1
  assert_contains "$(cat "$ev/derived-deploy.yaml")" "semver: $APPLICATION_VERSION" "evidence copy" || return 1
}
run_test "T13 derived manifest carries the exact version, the registry, the trust and the plain-HTTP config" test_t13_derived_manifest_has_exact_version_and_trust

test_t14_isolated_run_has_no_socket_or_host_network() {
  # A stub docker records the arguments of the Day 1 container. The fixture state is faked: only the run's arguments matter.
  local fix="$1/fixture/cluster" stub="$1/docker" log="$1/docker.args"
  mkdir -p "$fix" "$1/release" "$1/package/ctf"
  printf 'apiVersion: v1\n' > "$fix/kubeconfig.internal"
  printf '10.0.0.5:5000\n' > "$fix/registry"
  printf 'x\n' > "$1/release/PRODUCT_DIGEST"
  printf '{}\n' > "$1/package/ctf/artifact-index.json"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexit 1\n' "$log" > "$stub"
  chmod +x "$stub"
  capture env DOCKER="$stub" BUILD_DIR="$1" bash "$ROOT/scripts/isolated.sh" run
  [[ -f "$log" ]] || { echo "  the stub was never called" >&2; return 1; }
  local args
  args="$(cat "$log")"
  assert_contains "$args" "--network kind" "the Day 1 container joins the kind network only" || return 1
  assert_contains "$args" "--cap-drop ALL" "no capabilities" || return 1
  assert_contains "$args" "--pull never" "no pulls" || return 1
  for bad in docker.sock "--network host" "--network=host" "--privileged" "fixture/source" "build/fixture:" ; do
    [[ "$args" != *"$bad"* ]] || { echo "  the Day 1 container has '$bad'" >&2; return 1; }
  done
  assert_contains "$args" "/cluster/kubeconfig" "only the kubeconfig of the target is mounted from the fixture" || return 1
}
run_test "T14 isolated.sh: no Docker socket, no host network, no capabilities, and no application checkout mounted" test_t14_isolated_run_has_no_socket_or_host_network

test_t15_deploy_refuses_without_verified_import() {
  local env_=(env BUILD_DIR="$1" EVIDENCE="$1/ev" PACKAGE_DIR="$1" RELEASE_DIR="$1/release" REGISTRY="10.0.0.5:5000")
  mkdir -p "$1/ev" "$1/state" "$1/release"
  printf '%s\n' "$ZEROS" > "$1/release/PRODUCT_DIGEST"
  printf '1.0.0-dev\n' > "$1/release/PRODUCT_VERSION"
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$1/k.pem" 2>/dev/null
  openssl pkey -in "$1/k.pem" -pubout -out "$1/release/product-public-key.pem" 2>/dev/null
  # No import record: deploy refuses before anything is applied
  capture "${env_[@]}" bash "$ROOT/scripts/day1.sh" deploy
  expect_failure "no verified import of this Product: run import first" || return 1
  # An import record for another Product digest is refused by the same check, not by an unbound variable
  printf '{"productDigest":"%s","verified":true}\n' "$(printf 'a%.0s' {1..64})" > "$1/state/import.json"
  capture "${env_[@]}" bash "$ROOT/scripts/day1.sh" deploy
  expect_failure "no verified import of this Product: run import first" || return 1
  [[ "$CAPTURE_OUT" != *unbound* ]] || { echo "  deploy read an unset variable" >&2; return 1; }
  capture "${env_[@]}" bash "$ROOT/scripts/day1.sh" import
  expect_failure "no verified target" || return 1
}
run_test "T15 deploy refuses without a verified import, and import refuses without a verified target" test_t15_deploy_refuses_without_verified_import

test_scan_refuses_key_material_in_evidence() {
  mkdir -p "$1/ev"
  printf 'ok\n' > "$1/ev/trace.json"
  capture env BUILD_DIR="$1" EVIDENCE="$1/ev" PACKAGE_DIR="$1" RELEASE_DIR="$1" REGISTRY=x:5000 bash "$ROOT/scripts/day1.sh" scan
  expect_pass || return 1
  printf -- '-----BEGIN PRIVATE KEY-----\n' > "$1/ev/key.txt"
  capture env BUILD_DIR="$1" EVIDENCE="$1/ev" PACKAGE_DIR="$1" RELEASE_DIR="$1" REGISTRY=x:5000 bash "$ROOT/scripts/day1.sh" scan
  expect_failure "secret material in the evidence" || return 1
}
run_test "scan passes clean evidence and refuses a private key in it" test_scan_refuses_key_material_in_evidence

# ---- The decision functions of scripts/checks.sh, each on small recorded inputs. A removed check fails its test. ----

# _fn NAME ARGS...: one checks.sh function in its own shell; _libfn does the same for lib.sh
_fn() {
  bash -c 'source "$1/scripts/checks.sh"; shift; "$@"' _ "$ROOT" "$@"
}
_libfn() {
  bash -c 'source "$1/scripts/lib.sh"; shift; "$@"' _ "$ROOT" "$@"
}

# _want pass|fail NAME ARGS...: the function returns as wanted
_want() {
  local want="$1" rc=0
  shift
  _fn "$@" >/dev/null 2>&1 || rc=$?
  if [[ "$want" == pass && $rc -ne 0 ]]; then echo "  $1 refused, expected pass (args: ${*:2})" >&2; return 1; fi
  if [[ "$want" == fail && $rc -eq 0 ]]; then echo "  $1 passed, expected refusal (args: ${*:2})" >&2; return 1; fi
}

DG=a8fb18930226142341addf4d27fec1a9960d21391d1240e3ece1a2b694624ec8
OTHER_DG=0000000000000000000000000000000000000000000000000000000000000000

# _reglog METHOD DIGEST STATUS AGENT: one access-log line of the target registry
_reglog() {
  printf '10.0.0.9 - - [17/Dec/2026:10:00:00 +0000] "%s /v2/ocm/hello-world/manifests/sha256:%s HTTP/1.1" %s 512 "" "%s"\n' \
    "$1" "$2" "$3" "$4"
}

test_checks_node_pulled_manifest() {
  local log="$1/registry.log"
  _reglog GET "$DG" 200 "containerd/2.3.4" > "$log"
  _want pass node_pulled_manifest "$log" "$DG" || return 1
  _reglog HEAD "$DG" 200 "containerd/2.3.4" > "$log"
  _want pass node_pulled_manifest "$log" "$DG" || return 1
  # The import is OCM's client, not the node: its lines alone do not show a containerd pull
  _reglog GET "$DG" 200 "OCM/0.26.0" > "$log"
  _want fail node_pulled_manifest "$log" "$DG" || return 1
  { _reglog GET "$DG" 200 "OCM/0.26.0"; _reglog GET "$DG" 404 "containerd/2.3.4"; } > "$log"
  _want fail node_pulled_manifest "$log" "$DG" || return 1
  _reglog GET "$DG" 200 "containerd/2.3.4" > "$log"
  _want fail node_pulled_manifest "$log" "$OTHER_DG" || return 1
}
run_test "checks: node_pulled_manifest needs a containerd 200 for the digest; import lines do not count" test_checks_node_pulled_manifest

# _ctl LINE_BODY: one controller log line
_ctl() {
  printf '{"level":"info","ts":"2026-12-17T10:00:00Z","msg":"%s",%s}\n' "$1" "$2"
}
COMP='"Component":{"name":"application","version":"0.1.0"}'
RGD='"Resource":{"name":"hello-world-rgd","version":"0.1.0"}'

test_checks_controller_verified() {
  local log="$1/controller.log"
  { _ctl "verified signature" "$COMP"; _ctl "verified signature" "$RGD"; } > "$log"
  _want pass controller_verified "$log" || return 1
  _ctl "verified signature" "$COMP" > "$log"
  _want fail controller_verified "$log" || return 1
  _ctl "verified signature" "$RGD" > "$log"
  _want fail controller_verified "$log" || return 1
  { _ctl "reconciled" "$COMP"; _ctl "reconciled" "$RGD"; } > "$log"
  _want fail controller_verified "$log" || return 1
}
run_test "checks: controller_verified needs a verified signature for both the application Component and the RGD" test_checks_controller_verified

test_checks_pod_image() {
  local reg=10.0.0.5:5000 pods="$1/pods.json" img
  printf '{"items":[{"spec":{"containers":[{"image":"%s/ocm/hello-world@sha256:%s"}]},"status":{"containerStatuses":[{"imageID":"%s/ocm/hello-world@sha256:%s"}]}}]}\n' \
    "$reg" "$DG" "$reg" "$DG" > "$pods"
  img="$(_fn pod_image "$pods" "$reg" "$DG")" || { echo "  pod_image refused the running pod" >&2; return 1; }
  assert_eq "$img" "$reg/ocm/hello-world@sha256:$DG" "the image comes from the pod" || return 1
  _want fail pod_image "$pods" "$reg" "$OTHER_DG" || return 1
  _want fail pod_image "$pods" "other:5000" "$DG" || return 1
  printf '{"items":[{"spec":{"containers":[{"image":"%s/ocm/hello-world@sha256:%s"}]},"status":{"containerStatuses":[{"imageID":"%s/ocm/hello-world@sha256:%s"}]}}]}\n' \
    "$reg" "$DG" "$reg" "$OTHER_DG" > "$pods"
  _want fail pod_image "$pods" "$reg" "$DG" || return 1
}
run_test "checks: pod_image takes the image from a pod pinned to the signed digest, with a matching imageID" test_checks_pod_image

test_checks_product_digest_matches() {
  _want pass product_digest_matches "$DG" "$DG" || return 1
  _want fail product_digest_matches "$DG" "$OTHER_DG" || return 1
  _want fail product_digest_matches "" "" || return 1
}
run_test "checks: product_digest_matches refuses a different or empty signed digest" test_checks_product_digest_matches

test_checks_trust_key_matches() {
  local key="$1/key.pem" pub="$1/public.pem" der pem
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$key" 2>/dev/null
  openssl pkey -in "$key" -pubout -out "$pub" 2>/dev/null
  der="$(openssl pkey -pubin -in "$pub" -outform DER | _sha)"
  pem="$(_sha < "$pub")"
  _want pass trust_key_matches "$pub" "$der" || return 1
  # publicKeySHA256 is the DER hash, not the PEM file's hash
  _want fail trust_key_matches "$pub" "$pem" || return 1
  _want fail trust_key_matches "$pub" "$OTHER_DG" || return 1
}
_sha() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi
}
run_test "checks: trust_key_matches hashes the DER public key, not the PEM file" test_checks_trust_key_matches

test_checks_pods_projection() {
  local pods="$1/pods.json" out="$1/projected.json"
  cat > "$pods" <<'JSON'
{"items":[{"metadata":{"name":"hello-world-1"},"spec":{"containers":[{"name":"app","image":"10.0.0.5:5000/ocm@sha256:x"}],
  "volumes":[{"name":"kube-api-access","projected":{"sources":[{"serviceAccountToken":{"path":"token"}}]}}]},
  "status":{"phase":"Running","containerStatuses":[{"name":"app","image":"10.0.0.5:5000/ocm@sha256:x","imageID":"10.0.0.5:5000/ocm@sha256:x","ready":true,"restartCount":0,"state":{}}]}}]}
JSON
  _fn pods_projection < "$pods" > "$out" || { echo "  pods_projection refused the PodList" >&2; return 1; }
  jq -e '.items[0].spec.containers[0].image and .items[0].status.containerStatuses[0].imageID' "$out" >/dev/null \
    || { echo "  the projection lost the image fields" >&2; return 1; }
  ! grep -q 'serviceAccountToken\|volumes' "$out" || { echo "  the projection keeps volume or token fields" >&2; return 1; }
}
run_test "checks: pods_projection keeps the image fields and drops volumes and service account tokens" test_checks_pods_projection

test_checks_refusal_matches() {
  local log="$1/verify.log"
  echo "check-package: step 2 failed: signature does not verify with PRODUCT_KEY" > "$log"
  _want pass refusal_matches "$log" "step 2" "does not verify with PRODUCT_KEY" || return 1
  _want fail refusal_matches "$log" "step 4" "does not verify with PRODUCT_KEY" || return 1
  _want fail refusal_matches "$log" "step 2" "digest mismatch" || return 1
}
run_test "checks: refusal_matches needs the named step and the named reason" test_checks_refusal_matches

test_checks_egress_blocked() {
  _want pass egress_blocked 28 || return 1
  _want fail egress_blocked 6 || return 1
  _want fail egress_blocked 35 || return 1
  _want fail egress_blocked 127 || return 1
  _want fail egress_blocked 0 || return 1
}
run_test "checks: egress_blocked accepts only a timeout (curl 28)" test_checks_egress_blocked

test_checks_capture_readable() {
  local f="$1/cap.pcap"
  _want fail capture_readable "$f" || return 1
  head -c 23 /dev/zero > "$f"
  _want fail capture_readable "$f" || return 1
  head -c 24 /dev/zero > "$f"
  _want pass capture_readable "$f" || return 1
}
run_test "checks: capture_readable needs the 24-byte pcap header, and a missing file fails" test_checks_capture_readable

test_checks_no_external_packets() {
  : > "$1/day1.txt"
  _want pass no_external_packets "$1/day1.txt" || return 1
  echo "IP 10.0.0.2 > 8.8.8.8" > "$1/day1.txt"
  _want fail no_external_packets "$1/day1.txt" || return 1
}
run_test "checks: no_external_packets fails on any packet line in the text capture" test_checks_no_external_packets

test_checks_disjoint_ok() {
  _want pass disjoint_ok 1 1 || return 1
  _want fail disjoint_ok 0 1 || return 1
  _want fail disjoint_ok 1 0 || return 1
}
run_test "checks: disjoint_ok needs a compared manifest and a control digest" test_checks_disjoint_ok

test_checks_absent_resource_error() {
  local e="$1/err"
  echo 'Error from server (NotFound): the server doesn'"'"'t have a resource type "x"' > "$e"
  _want pass absent_resource_error "$e" || return 1
  echo 'Error from server (NotFound): the server could not find the requested resource' > "$e"
  _want pass absent_resource_error "$e" || return 1
  echo 'Error from server (Forbidden): forbidden' > "$e"
  _want fail absent_resource_error "$e" || return 1
  echo 'dial tcp 127.0.0.1:6443: connect: connection refused' > "$e"
  _want fail absent_resource_error "$e" || return 1
}
run_test "checks: absent_resource_error is true only for an unserved kind, never for another error" test_checks_absent_resource_error

test_checks_scan_dir() {
  local d="$1/scan" s
  _want fail scan_dir "$d" || return 1
  mkdir -p "$d"
  _want fail scan_dir "$d" || return 1
  echo "ok" > "$d/trace.json"
  _want pass scan_dir "$d" || return 1
  for s in "-----BEGIN PRIVATE KEY-----" "client-key-data: abc" "client-certificate-data: abc" \
    "certificate-authority-data: abc" "token: abc" '"token": "abc"' "Bearer abc" "password=abc" \
    "dockerconfigjson" '"auth": "abc"' "_auth: abc" "Authorization: abc" "ghp_abcdef" "glpat-abcdef"; do
    rm -rf "$d"; mkdir -p "$d"
    printf '%s\n' "$s" > "$d/f.txt"
    _want fail scan_dir "$d" || { echo "  not caught: $s" >&2; return 1; }
  done
}
run_test "checks: scan_dir refuses a missing or empty folder and each secret pattern" test_checks_scan_dir

test_versions_minimum_checks() {
  _want_lib() { local w="$1"; shift; local rc=0; _libfn "$@" >/dev/null 2>&1 || rc=$?; if [[ "$w" == pass ]]; then [[ $rc -eq 0 ]]; else [[ $rc -ne 0 ]]; fi; }
  _want_lib pass version_at_least 0.100.0 0.33.0 || return 1
  _want_lib fail version_at_least 0.9.0 0.33.0 || return 1
  _want_lib pass require_tool_version kind 0.33.0 "kind v0.33.0 go1.27.1 darwin/arm64" || return 1
  _want_lib pass require_tool_version helm 4.3.0 "v4.3.3+g1234abc" || return 1
  _want_lib pass require_tool_version kubectl 1.37.0 "Client Version: v1.37.4" || return 1
  _want_lib fail require_tool_version kind 0.33.0 "kind v0.32.0 go1.27.1 linux/amd64" || return 1
  _want_lib fail require_tool_version kubectl 1.37.0 "Client Version: v1.36.9" || return 1
  _want_lib fail require_tool_version kind 0.33.0 "no version here" || return 1
  capture _libfn require_tool_version kind 0.33.0 "kind v0.32.0 go1.27.1 linux/amd64"
  expect_failure "kind 0.33.0 or later is needed (found 0.32.0)" || return 1
}
run_test "versions: the minimum-version checks pass at the minimum and refuse an older tool" test_versions_minimum_checks

# _tool_stubs DIR KIND_VERSION OCM_VERSION: stand-ins for the tools that fixture.sh tools checks, on PATH ahead of the real ones
_tool_stubs() {
  mkdir -p "$1/bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$1/bin/docker"
  printf '#!/usr/bin/env bash\necho "kind v%s go1.27.1 linux/amd64"\n' "$2" > "$1/bin/kind"
  printf '#!/usr/bin/env bash\necho "v4.3.3+g1234abc"\n' > "$1/bin/helm"
  printf '#!/usr/bin/env bash\necho "Client Version: v1.37.4"\n' > "$1/bin/kubectl"
  printf '#!/usr/bin/env bash\nprintf "CLI\\n  Version:  %%s\\n" "%s"\n' "$3" > "$1/bin/ocm"
  chmod +x "$1/bin/"*
}

test_fixture_tools_refuses_old_kind_and_ocm() {
  _tool_stubs "$1" 0.32.0 0.26.0
  capture env PATH="$1/bin:$PATH" BUILD_DIR="$1" bash "$ROOT/scripts/fixture.sh" tools
  expect_failure "kind 0.33.0 or later is needed (found 0.32.0)" || return 1
  _tool_stubs "$1" 0.33.0 0.19.1
  capture env PATH="$1/bin:$PATH" BUILD_DIR="$1" bash "$ROOT/scripts/fixture.sh" tools
  expect_failure "the Product requires OCM CLI >= 0.24.0 (found: 0.19.1)" || return 1
  _tool_stubs "$1" 0.33.0 0.26.0
  capture env PATH="$1/bin:$PATH" BUILD_DIR="$1" bash "$ROOT/scripts/fixture.sh" tools
  expect_pass || return 1
}
run_test "fixture.sh tools refuses a too-old kind or OCM CLI through PATH stubs, and passes at the minimum" test_fixture_tools_refuses_old_kind_and_ocm

# _env_stubs DIR: kubectl and curl stand-ins for environment.sh observe. RAW_MODE sets what a served-resource read returns.
_env_stubs() {
  local rel inner
  mkdir -p "$1/bin"
  inner="$(printf '{"version":1,"chart":{"metadata":{"version":"0.26.0"}}}' | gzip -c | base64 | tr -d '\n')"
  rel="$(printf '%s' "$inner" | base64 | tr -d '\n')"
  cat > "$1/bin/kubectl" <<EOF
#!/usr/bin/env bash
case "\$*" in
  "version -o json") echo '{"serverVersion":{"gitVersion":"v1.37.0"}}' ;;
  "get nodes -o json") echo '{"items":[{"metadata":{"name":"n1","uid":"u1"},"status":{"nodeInfo":{"architecture":"arm64"}}}]}' ;;
  *"auth can-i"*) echo yes ;;
  *"get secrets"*) echo '{"items":[{"metadata":{"labels":{"status":"deployed","version":"1"}},"data":{"release":"$rel"}}]}' ;;
  *"get --raw"*)
    case "\$RAW_MODE" in
      absent) echo 'Error from server (NotFound): the server doesn'"'"'t have a resource type "x"' >&2; exit 1 ;;
      *) echo 'Error from server (Forbidden): forbidden' >&2; exit 1 ;;
    esac ;;
  *"get namespace hello-world"*) echo 'Error from server (NotFound): namespaces "hello-world" not found' >&2; exit 1 ;;
  *) echo '{"items":[]}' ;;
esac
EOF
  cat > "$1/bin/curl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *-D*) printf 'docker-distribution-api-version: registry/2.0\r\n' ;;
  *) echo '{"repositories":[]}' ;;
esac
EOF
  chmod +x "$1/bin/"*
}

test_environment_observe_reads_the_catalog_or_stops() {
  local c="$PRODUCT_DIR/capability-contract.json" out="$1/state.json"
  _env_stubs "$1"
  # a registry that answers the catalog with an error body is not an empty registry
  printf '#!/usr/bin/env bash\ncase "$*" in *-D*) printf "docker-distribution-api-version: registry/2.0\\r\\n" ;; *) echo %s ;; esac\n' \
    "'{\"errors\":[{\"code\":\"UNAUTHORIZED\"}]}'" > "$1/bin/curl"
  capture env PATH="$1/bin:$PATH" REGISTRY=127.0.0.1:5000 RAW_MODE=absent bash "$ROOT/scripts/environment.sh" observe "$out" "$c"
  expect_failure "cannot read the registry catalog at 127.0.0.1:5000" || return 1
}
run_test "environment observe: an error body from the registry catalog stops, it is not read as an empty registry" test_environment_observe_reads_the_catalog_or_stops

test_environment_observe_separates_absence_from_error() {
  local c="$PRODUCT_DIR/capability-contract.json" out="$1/state.json"
  _env_stubs "$1"
  capture env PATH="$1/bin:$PATH" REGISTRY=127.0.0.1:5000 RAW_MODE=absent bash "$ROOT/scripts/environment.sh" observe "$out" "$c"
  expect_pass || return 1
  assert_eq "$(jq -c '.facts.servedKinds' "$out")" "[]" "an unserved kind is absent, not an error" || return 1
  capture env PATH="$1/bin:$PATH" REGISTRY=127.0.0.1:5000 RAW_MODE=other bash "$ROOT/scripts/environment.sh" observe "$1/other.json" "$c"
  expect_failure "cannot read the served resources" || return 1
  capture env PATH="$1/bin:$PATH" REGISTRY=127.0.0.1:5000 RAW_MODE=absent bash "$ROOT/scripts/environment.sh" observe "$1/x.json" "$1/missing.json"
  expect_failure "no capability contract" || return 1
  jq '.layers.platform.facts.servedKinds = []' "$c" > "$1/empty-kinds.json"
  capture env PATH="$1/bin:$PATH" REGISTRY=127.0.0.1:5000 RAW_MODE=absent bash "$ROOT/scripts/environment.sh" observe "$1/y.json" "$1/empty-kinds.json"
  expect_failure "names no served kinds" || return 1
}
run_test "environment observe: an unserved kind is absent, any other API error stops, a missing contract stops" test_environment_observe_separates_absence_from_error

# _iso_stubs DIR: sudo runs the command as this user; iptables keeps its rule in DIR/bin/rule; docker answers the network
# lookup and the probe exit code (CURL_RC); tcpdump writes a pcap header and runs until SIGTERM, or reads the capture
_iso_stubs() {
  local s="$1/bin"
  mkdir -p "$s"
  printf '#!/usr/bin/env bash\nexec "$@"\n' > "$s/sudo"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$s/ip"
  printf '#!/usr/bin/env bash\necho "10.9.9.9 STREAM ghcr.io"\n' > "$s/getent"
  printf '#!/usr/bin/env bash\nexec "$@"\n' > "$s/setsid"
  cat > "$s/docker" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  network) echo br-test ;;
  run) exit "${CURL_RC:-0}" ;;
esac
exit 0
EOF
  cat > "$s/iptables" <<'EOF'
#!/usr/bin/env bash
rule="$(dirname "$0")/rule"
case " $* " in
  *" -C "*) [[ -f "$rule" ]]; exit $? ;;
  *" -D "*) [[ -n "${IPT_STICKY:-}" ]] || rm -f "$rule" ;;
  *" -I "*) : > "$rule" ;;
esac
exit 0
EOF
  cat > "$s/tcpdump" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" -r "*)
    [[ -z "${TCPDUMP_READ_FAIL:-}" ]] || { echo "tcpdump: cannot read the capture" >&2; exit 1; }
    if [[ "$*" == *canary* && -z "${CANARY_EMPTY:-}" ]]; then echo "${CANARY_LINE:-IP 10.0.0.2.40000 > 1.1.1.1.443: Flags [S]}"; fi
    if [[ "$*" == *day1* && -n "${DAY1_PACKETS:-}" ]]; then echo "IP 10.0.0.2.40000 > 8.8.8.8.443: Flags [S]"; fi
    exit 0 ;;
esac
w=""; prev=""
for a in "$@"; do [[ "$prev" == -w ]] && w="$a"; prev="$a"; done
if [[ -z "${NO_PCAP_HEADER:-}" ]]; then
  printf '\324\303\262\241\002\000\004\000\000\000\000\000\000\000\000\000\377\377\000\000\001\000\000\000' > "$w"
else
  : > "$w"
fi
[[ -n "${NO_LISTEN:-}" ]] || echo "tcpdump: listening on br-test, link-type EN10MB (Ethernet)" >&2
trap 'exit 0' TERM INT
while :; do sleep 0.1; done
EOF
  chmod +x "$s/"*
}

# _iso_isolation DIR ENV... -- SUBCOMMAND: isolation.sh with the stubs first on PATH
_iso_isolation() {
  local d="$1"; shift
  env PATH="$d/bin:$PATH" BUILD_DIR="$d" "$@"
}

# _iso_capture_running DIR NAME [ENV]: a tcpdump stub is running for capture NAME, as the start step leaves it
_iso_capture_running() {
  mkdir -p "$1/egress"
  # shellcheck disable=SC2086 # ${3:-} is zero or more VAR=value words
  env ${3:-} bash "$1/bin/tcpdump" -w "$1/egress/$2.pcap" >/dev/null 2>&1 &
  echo $! > "$1/egress/$2.pid"
  sleep 0.3
}

# _iso_day1_stop_setup DIR [ENV]: the state that canary leaves for stop: the bridge, the canary text, and a Day 1 capture running
_iso_day1_stop_setup() {
  local e="$1/egress"
  mkdir -p "$e" "$1/bin"
  echo br-test > "$e/egress-bridge.txt"
  echo "IP 10.0.0.2.40000 > 1.1.1.1.443: Flags [S]" > "$e/canary.txt"
  : > "$e/canary.tcpdump.log"
  : > "$e/day1.tcpdump.log"
  : > "$1/bin/rule"
  _iso_capture_running "$1" day1 "${2:-}"
}

test_isolation_stop_refuses_an_incomplete_capture() {
  local d="$1" e="$1/egress"
  _iso_stubs "$d"
  _iso_day1_stop_setup "$d"
  capture _iso_isolation "$d" bash "$ROOT/scripts/isolation.sh" stop
  expect_pass || return 1
  assert_contains "$CAPTURE_OUT" "no external packets captured during Day 1" || return 1
  [[ -s "$d/evidence/egress/canary.txt" && -f "$d/evidence/egress/day1.txt" ]] || { echo "  the evidence copy is missing" >&2; return 1; }

  _iso_day1_stop_setup "$d"; kill -TERM "$(cat "$e/day1.pid")"; wait "$(cat "$e/day1.pid")" 2>/dev/null || true
  capture _iso_isolation "$d" bash "$ROOT/scripts/isolation.sh" stop
  expect_failure "stopped before the stop" || return 1

  rm -rf "$d/egress" "$d/bin/rule"; _iso_day1_stop_setup "$d" NO_PCAP_HEADER=1
  capture _iso_isolation "$d" bash "$ROOT/scripts/isolation.sh" stop
  expect_failure "missing or has no pcap header" || return 1

  rm -rf "$d/egress" "$d/bin/rule"; _iso_day1_stop_setup "$d"
  capture _iso_isolation "$d" TCPDUMP_READ_FAIL=1 bash "$ROOT/scripts/isolation.sh" stop
  expect_failure "cannot read the day1 capture as text" || return 1

  rm -rf "$d/egress" "$d/bin/rule"; _iso_day1_stop_setup "$d"
  capture _iso_isolation "$d" DAY1_PACKETS=1 bash "$ROOT/scripts/isolation.sh" stop
  expect_failure "public traffic from the kind network during Day 1" || return 1

  rm -rf "$d/egress" "$d/bin/rule"; _iso_day1_stop_setup "$d"
  capture _iso_isolation "$d" IPT_STICKY=1 bash "$ROOT/scripts/isolation.sh" stop
  expect_failure "the egress DROP rule is still in place" || return 1
  kill -TERM "$(cat "$e/day1.pid")" 2>/dev/null || true
}
run_test "isolation stop: a stopped, unreadable, empty-header, unreadable-as-text, packet-bearing or unremoved capture fails" test_isolation_stop_refuses_an_incomplete_capture

test_isolation_canary_and_start_need_the_control_and_the_block() {
  local d="$1"
  _iso_stubs "$d"
  mkdir -p "$d/egress"; echo br-test > "$d/egress/egress-bridge.txt"
  # start: the control must reach both hosts before the block
  capture _iso_isolation "$d" CURL_RC=28 bash "$ROOT/scripts/isolation.sh" start
  expect_failure "control: https://ghcr.io/v2/ is not reachable before the block" || return 1
  [[ ! -f "$d/bin/rule" ]] || { echo "  the block was installed after a failed control" >&2; return 1; }
  # start with a reachable control installs the rule and starts the canary capture
  capture _iso_isolation "$d" CURL_RC=0 bash "$ROOT/scripts/isolation.sh" start
  expect_pass || return 1
  [[ -f "$d/bin/rule" ]] || { echo "  no DROP rule after start" >&2; return 1; }
  kill -TERM "$(cat "$d/egress/canary.pid")" 2>/dev/null || true
  # canary: a lookup or TLS failure (6) does not prove the block; a timeout (28) does. Each case runs its own canary capture.
  _iso_capture_running "$d" canary
  capture _iso_isolation "$d" CURL_RC=6 bash "$ROOT/scripts/isolation.sh" canary
  expect_failure "expected a timeout (28)" || return 1
  kill -TERM "$(cat "$d/egress/canary.pid")" 2>/dev/null || true
  _iso_capture_running "$d" canary CANARY_EMPTY=1
  capture _iso_isolation "$d" CURL_RC=28 CANARY_EMPTY=1 bash "$ROOT/scripts/isolation.sh" canary
  expect_failure "does not show 1.1.1.1" || return 1
  _iso_capture_running "$d" canary
  capture _iso_isolation "$d" CURL_RC=28 bash "$ROOT/scripts/isolation.sh" canary
  expect_pass || return 1
  assert_contains "$CAPTURE_OUT" "canary: both blocked, and 1.1.1.1 is in the capture" || return 1
  kill -TERM "$(cat "$d/egress/day1.pid")" 2>/dev/null || true
}
run_test "isolation start and canary: the control must answer before the block; the canary must time out and show 1.1.1.1" test_isolation_canary_and_start_need_the_control_and_the_block

test_isolation_start_waits_for_the_listener_and_resolves_ghcr_once() {
  local d="$1"
  _iso_stubs "$d"
  mkdir -p "$d/egress"; echo br-test > "$d/egress/egress-bridge.txt"
  # a capture that never says it listens fails start, and the log says why
  capture _iso_isolation "$d" CURL_RC=0 NO_LISTEN=1 bash "$ROOT/scripts/isolation.sh" start
  kill -TERM "$(cat "$d/egress/canary.pid")" 2>/dev/null || true
  expect_failure "capture canary is not listening" || return 1
  rm -f "$d/bin/rule" "$d/egress/canary.pid"
  capture _iso_isolation "$d" CURL_RC=0 bash "$ROOT/scripts/isolation.sh" start
  expect_pass || return 1
  assert_eq "$(cat "$d/egress/ghcr-ip.txt")" "10.9.9.9" "ghcr.io is resolved once, before the block" || return 1
  kill -TERM "$(cat "$d/egress/canary.pid")" 2>/dev/null || true
}
run_test "isolation start: the capture must say it listens, and ghcr.io is resolved once before the block" test_isolation_start_waits_for_the_listener_and_resolves_ghcr_once

test_isolation_canary_needs_1111_as_the_destination() {
  local d="$1"
  _iso_stubs "$d"
  mkdir -p "$d/egress"; echo br-test > "$d/egress/egress-bridge.txt"
  # 11.1.1.1 contains 1.1.1.1 as text; only the destination 1.1.1.1 proves the canary reached the public resolver
  _iso_capture_running "$d" canary
  capture _iso_isolation "$d" CURL_RC=28 CANARY_LINE="IP 10.0.0.2.40000 > 11.1.1.1.443: Flags [S]" bash "$ROOT/scripts/isolation.sh" canary
  expect_failure "does not show 1.1.1.1" || return 1
  kill -TERM "$(cat "$d/egress/day1.pid" 2>/dev/null)" 2>/dev/null || true
}
run_test "isolation canary: the capture must show the destination 1.1.1.1, not a longer address that contains it" test_isolation_canary_needs_1111_as_the_destination

test_isolation_stop_keeps_the_canary_text_when_day1_never_started() {
  local d="$1" e="$1/egress"
  _iso_stubs "$d"
  mkdir -p "$e"; echo br-test > "$e/egress-bridge.txt"
  echo "IP 10.0.0.2.40000 > 1.1.1.1.443: Flags [S]" > "$e/canary.txt"; : > "$e/canary.tcpdump.log"
  : > "$d/bin/rule"
  capture _iso_isolation "$d" bash "$ROOT/scripts/isolation.sh" stop
  expect_failure "no capture day1 was started" || return 1
  [[ -s "$d/evidence/egress/canary.txt" ]] || { echo "  the canary text was not kept as evidence" >&2; return 1; }
  [[ ! -f "$d/bin/rule" ]] || { echo "  the DROP rule is still in place" >&2; return 1; }
}
run_test "isolation stop: the canary text is kept as evidence even when the Day 1 capture never started" test_isolation_stop_keeps_the_canary_text_when_day1_never_started

test_isolation_sums_covers_the_evidence() {
  local ev="$1/evidence"
  capture env BUILD_DIR="$1" bash "$ROOT/scripts/isolation.sh" sums
  expect_failure "no evidence to sum" || return 1
  mkdir -p "$ev/egress"; echo a > "$ev/a.txt"; echo b > "$ev/egress/b.txt"
  capture env BUILD_DIR="$1" bash "$ROOT/scripts/isolation.sh" sums
  expect_pass || return 1
  grep -q '  ./a.txt$' "$ev/SHA256SUMS" || { echo "  a.txt is not summed" >&2; return 1; }
  grep -q '  ./egress/b.txt$' "$ev/SHA256SUMS" || { echo "  egress/b.txt is not summed" >&2; return 1; }
  ! grep -q 'SHA256SUMS$' "$ev/SHA256SUMS" || { echo "  SHA256SUMS sums itself" >&2; return 1; }
}
run_test "isolation sums: SHA256SUMS covers every evidence file and refuses an empty folder" test_isolation_sums_covers_the_evidence

test_fixture_disjoint_needs_a_compared_manifest() {
  local d="$1" tmp="$1/tmp"
  mkdir -p "$d/package/ctf/blobs" "$d/check" "$d/fixture/bootstrap-bundle/images" "$tmp/blobs/sha256"
  echo "$DG" > "$d/package/ctf/blobs/sha256.control"
  printf '{"component":{"resources":[{"name":"hello-world-image","digest":{"value":"%s"}}]}}\n' "$DG" > "$d/check/application.json"
  echo "not a manifest" > "$tmp/blobs/sha256/x"
  tar -cf "$d/fixture/bootstrap-bundle/images/x.tar" -C "$tmp" blobs
  capture env BUILD_DIR="$d" bash "$ROOT/scripts/fixture.sh" disjoint
  expect_failure "cannot be trusted: 0 manifests and configs compared" || return 1
  printf '{"mediaType":"application/vnd.oci.image.manifest.v1+json"}\n' > "$tmp/blobs/sha256/m"
  tar -cf "$d/fixture/bootstrap-bundle/images/x.tar" -C "$tmp" blobs
  capture env BUILD_DIR="$d" bash "$ROOT/scripts/fixture.sh" disjoint
  expect_pass || return 1
  assert_contains "$CAPTURE_OUT" "control: 1 application digest(s) found" || return 1
}
run_test "fixture disjoint: zero compared manifests fails; a compared manifest and the control pass" test_fixture_disjoint_needs_a_compared_manifest

# ---- day1.sh accept and import on a copied tree, with canned cluster answers (STUB_* files), a gate stub that writes the
# application the release signs, and an ocm stub that answers the signed digest of the registry Product.
DAY1_APP_DIGEST="a8fb18930226142341addf4d27fec1a9960d21391d1240e3ece1a2b694624ec8"
DAY1_PRODUCT_DIGEST="a382b7d6f8fa685f162aded4457d05a118ab32c6fb479f7ed90e5afae62fd943"

# _day1_setup DIR: the copied tree under DIR/root, the release record, and the stubs on PATH. Exports the day1 environment.
_day1_setup() {
  local d="$1" root="$1/root"
  mkdir -p "$root" "$d/state" "$d/evidence" "$d/package" "$d/release" "$d/check"
  cp -R "$ROOT/scripts" "$ROOT/product" "$ROOT/trust" "$root/"
  printf '%s\n' "$DAY1_PRODUCT_DIGEST" > "$d/release/PRODUCT_DIGEST"
  printf '1.0.0-dev\n' > "$d/release/PRODUCT_VERSION"
  printf 'not a key: the stubs do not read it\n' > "$d/release/product-public-key.pem"
  printf '{"deployed":true,"nodeArchitecture":"arm64"}\n' > "$d/state/deploy.json"
  printf '{}\n' > "$d/state/import.json"
  printf '[{"signatures":[{"name":"default","digest":{"value":"%s"}}]}]\n' "$DAY1_PRODUCT_DIGEST" > "$d/signed-ok.json"
  cat > "$root/scripts/check-package.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
mkdir -p "\$CHECK_OUT"
cp "$root/product/capability-contract.json" "\$CHECK_OUT/capability-contract.json"
echo '{"component":{"name":"github.com/lioramilbaum/product","version":"1.0.0-dev","labels":[],"resources":[]}}' > "\$CHECK_OUT/product.json"
echo '{"component":{"name":"github.com/lioramilbaum/application","version":"0.1.0","resources":[{"name":"hello-world-image","type":"ociImage","extraIdentity":{"architecture":"arm64"},"digest":{"value":"$DAY1_APP_DIGEST"}}]}}' > "\$CHECK_OUT/application.json"
echo 'ctf::/none' > "\$CHECK_OUT/product-ref"
echo "$DAY1_PRODUCT_DIGEST" > "\$CHECK_OUT/product-digest"
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' > "$root/scripts/verify-application.sh"
  _env_stubs "$d"
  mv "$d/bin/kubectl" "$d/bin/kubectl-base"
  cat > "$d/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"-n hello-world get pods"*) cat "$STUB_PODS" ;;
  *"get component application"*) printf '%s' "$STUB_COMPONENT" ;;
  *"-n ocm-k8s-toolkit-system logs"*) cat "$STUB_CTRL" ;;
  *) exec "$(dirname "$0")/kubectl-base" "$@" ;;
esac
EOF
  cat > "$d/bin/ocm" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"version"*) printf 'CLI\n  Version:  0.26.0\n' ;;
  *"verify cv"*|*"transfer cv"*) exit 0 ;;
  *"--recursive"*) echo '[]' ;;
  *"get cv"*) cat "$STUB_SIGNED" ;;
esac
EOF
  chmod +x "$d/bin/"*
  # shellcheck disable=SC2031 # BUILD_DIR is this test's own folder, set by run_test in the subshell that runs the test
  export PATH="$d/bin:$PATH" BUILD_DIR="$d" REGISTRY=127.0.0.1:5000 EVIDENCE="$d/evidence" PACKAGE_DIR="$d/package"
  export RELEASE_DIR="$d/release" RAW_MODE=absent STUB_SIGNED="$d/signed-ok.json" KUBECONFIG="$d/kubeconfig"
  export STUB_PODS="$d/pods-ok.json" STUB_COMPONENT="$APPLICATION_DIGEST" STUB_CTRL="$d/ctrl-ok.log"
  printf '%s\n' '{"msg":"verified signature","Component":{"name":"application"}}' \
    '{"msg":"verified signature","Resource":{"name":"hello-world-rgd"}}' > "$d/ctrl-ok.log"
  _day1_pods "$d/pods-ok.json" "127.0.0.1:5000/ocm/hello@sha256:$DAY1_APP_DIGEST" "127.0.0.1:5000/ocm/hello@sha256:$DAY1_APP_DIGEST"
  bash "$root/scripts/environment.sh" observe "$d/state/baseline.json" "$root/product/capability-contract.json" >/dev/null
}

# _day1_pods FILE IMAGE IMAGE_ID: a pod list with one hello-world container, with the volumes a real pod has
_day1_pods() {
  printf '%s\n' "{\"items\":[{\"metadata\":{\"name\":\"hello-1\"},\"spec\":{\"containers\":[{\"name\":\"app\",\"image\":\"$2\"}],
    \"volumes\":[{\"name\":\"kube-api-access\",\"projected\":{\"sources\":[{\"serviceAccountToken\":{\"path\":\"token\"}}]}}]},
    \"status\":{\"phase\":\"Running\",\"containerStatuses\":[{\"name\":\"app\",\"image\":\"$2\",\"imageID\":\"$3\",\"ready\":true}]}}]}" > "$1"
}

test_accept_checks_pod_image_component_and_controller() {
  _day1_setup "$1"
  local d="$1" ctrl_missing="$1/ctrl-missing.log"
  local bad_registry="$1/pods-registry.json" bad_id="$1/pods-id.json" no_pods="$1/pods-none.json"
  _day1_pods "$bad_registry" "other.example:5000/ocm/hello@sha256:$DAY1_APP_DIGEST" "127.0.0.1:5000/ocm/hello@sha256:$DAY1_APP_DIGEST"
  _day1_pods "$bad_id" "127.0.0.1:5000/ocm/hello@sha256:$DAY1_APP_DIGEST" "127.0.0.1:5000/ocm/hello@sha256:$ZEROS"
  printf '{"items":[]}\n' > "$no_pods"
  head -n 1 "$d/ctrl-ok.log" > "$ctrl_missing"
  capture bash "$d/root/scripts/day1.sh" accept
  expect_pass || return 1
  assert_contains "$CAPTURE_OUT" "accept passed: 127.0.0.1:5000/ocm/hello@sha256:$DAY1_APP_DIGEST" || return 1
  export STUB_PODS="$bad_registry"
  capture bash "$d/root/scripts/day1.sh" accept
  expect_failure "no pod runs sha256:$DAY1_APP_DIGEST from 127.0.0.1:5000 with that imageID" || return 1
  export STUB_PODS="$bad_id"
  capture bash "$d/root/scripts/day1.sh" accept
  expect_failure "no pod runs sha256:$DAY1_APP_DIGEST from 127.0.0.1:5000 with that imageID" || return 1
  export STUB_PODS="$no_pods"
  capture bash "$d/root/scripts/day1.sh" accept
  expect_failure "no hello-world pod is running" || return 1
  export STUB_PODS="$d/pods-ok.json" STUB_COMPONENT="$ZEROS"
  capture bash "$d/root/scripts/day1.sh" accept
  expect_failure "component/application reports $ZEROS" || return 1
  export STUB_COMPONENT="$APPLICATION_DIGEST" STUB_CTRL="$ctrl_missing"
  capture bash "$d/root/scripts/day1.sh" accept
  expect_failure "the controller logged no verified signature for the application Component and the hello-world-rgd Resource" || return 1
}
run_test "accept: the pod image must come from this registry at the signed digest with that imageID; the component and the controller log must agree" test_accept_checks_pod_image_component_and_controller

test_import_checks_the_registry_product_digest() {
  _day1_setup "$1"
  printf '[{"signatures":[{"name":"default","digest":{"value":"%s"}}]}]\n' "$ZEROS" > "$1/signed-wrong.json"
  export STUB_SIGNED="$1/signed-wrong.json"
  capture bash "$1/root/scripts/day1.sh" import
  expect_failure "the registry Product's signed digest ($ZEROS) is not the release digest $DAY1_PRODUCT_DIGEST" || return 1
  export STUB_SIGNED="$1/signed-ok.json"
  capture bash "$1/root/scripts/day1.sh" import
  expect_pass || return 1
  assert_contains "$CAPTURE_OUT" "import verified" || return 1
}
run_test "import: the registry Product's signed digest must equal the release digest" test_import_checks_the_registry_product_digest

# _neg_setup DIR: the fixture target, the release record and the package that the negative run reads, a docker stand-in that
# answers each day1 step from canned text (REFUSAL_DIR/<case>; the control passes), and tampered packages whose recorded
# digests match, so that none is cut again. Each tampered case has its own release record (PRODUCT_DIGEST and key).
_neg_setup() {
  local d="$1" m src tam
  mkdir -p "$d/bin" "$d/fixture/cluster" "$d/release" "$d/package/ctf" "$d/refusal"
  printf 'x\n' > "$d/fixture/cluster/kubeconfig.internal"
  printf '127.0.0.1:5000\n' > "$d/fixture/cluster/registry"
  printf '%s\n' "$DAY1_PRODUCT_DIGEST" > "$d/release/PRODUCT_DIGEST"
  printf '1.0.0\n' > "$d/release/PRODUCT_VERSION"
  printf '{"source":"index"}\n' > "$d/package/ctf/artifact-index.json"
  cat > "$d/bin/docker" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == run ]] || exit 0
args="$*"
printf '%s\n' "$args" >> "$REFUSAL_DIR/calls"
mode="$(printf '%s' "$args" | grep -o 'negative/[a-z-]*:/work/evidence' | sed 's#^negative/##; s#:/work/evidence$##')"
if [[ "$mode" == control ]]; then echo "check-package: gate passed"; exit 0; fi
if [[ "$args" == *" assert-clean"* ]]; then echo "target clean"; exit "${CLEAN_RC:-0}"; fi
cat "$REFUSAL_DIR/$mode"
exit 1
EOF
  chmod +x "$d/bin/docker"
  printf 'check-package: step 2 failed: does not verify with PRODUCT_KEY\n' > "$d/refusal/signature"
  printf 'check-package: step 5 failed: the pinned release is not the one signed\n' > "$d/refusal/reference-resigned"
  printf 'check-package: step 5 failed: the application in the package does not verify\n' > "$d/refusal/missing"
  printf 'check-package: step 4 failed: resources are not local blobs\n' > "$d/refusal/external"
  src="$(sha256 "$d/package/ctf/artifact-index.json")"
  for m in signature reference-resigned missing external; do
    mkdir -p "$d/day1-negative/$m/package/ctf"
    printf '{"tampered":"%s"}\n' "$m" > "$d/day1-negative/$m/package/ctf/artifact-index.json"
    tam="$(sha256 "$d/day1-negative/$m/package/ctf/artifact-index.json")"
    printf 'source %s\ntampered %s\n' "$src" "$tam" > "$d/day1-negative/$m/package.sha256"
    printf '%s\n' "$DAY1_PRODUCT_DIGEST" > "$d/day1-negative/$m/PRODUCT_DIGEST"
    printf 'key %s\n' "$m" > "$d/day1-negative/$m/product-public-key.pem"
  done
}

# _neg_run DIR: isolated.sh negative against the stand-in, the refusals of DIR/refusal
_neg_run() {
  capture env PATH="$1/bin:$PATH" BUILD_DIR="$1" REFUSAL_DIR="$1/refusal" bash "$ROOT/scripts/isolated.sh" negative
}

test_negative_names_each_refusal_and_its_step() {
  _neg_setup "$1"
  _neg_run "$1"
  expect_pass || return 1
  assert_contains "$CAPTURE_OUT" "four tampered packages were refused" || return 1
  # a refusal at another step, or with another reason, is not the case's refusal
  printf 'check-package: step 4 failed: does not verify with PRODUCT_KEY\n' > "$1/refusal/signature"
  _neg_run "$1"
  expect_failure "signature: refused, but not at 'step 2' with 'does not verify with PRODUCT_KEY'" || return 1
  printf 'check-package: step 2 failed: does not verify with PRODUCT_KEY\n' > "$1/refusal/signature"
  printf 'check-package: step 5 failed: something else\n' > "$1/refusal/missing"
  _neg_run "$1"
  expect_failure "missing: refused, but not at 'step 5' with 'the application in the package does not verify'" || return 1
  printf 'check-package: step 5 failed: the application in the package does not verify\n' > "$1/refusal/missing"
  # the target must be clean after each refusal
  capture env PATH="$1/bin:$PATH" BUILD_DIR="$1" REFUSAL_DIR="$1/refusal" CLEAN_RC=1 bash "$ROOT/scripts/isolated.sh" negative
  expect_failure "the target is not clean after the refusal" || return 1
  # a tampered package that no longer matches its recorded digests is cut again, with no signing key (tamper.sh has its own)
  printf 'changed\n' >> "$1/day1-negative/external/package/ctf/artifact-index.json"
  _neg_run "$1"
  expect_failure "external: the tampered package was cut from another package or does not match: making it again" \
    "tamper.sh external failed" || return 1
}
run_test "isolated negative: each case is refused at its step with its reason, the target stays clean, and a stale package is not reused" test_negative_names_each_refusal_and_its_step

# _record_setup DIR: an evidence folder of a run with its fixture record, as run leaves it
_record_setup() {
  local d="$1" evid="$1/evidence/run"
  mkdir -p "$evid/fixture-record" "$d/fixture/cluster"
  printf 'x\n' > "$d/fixture/cluster/kubeconfig.internal"
  printf '127.0.0.1:5000\n' > "$d/fixture/cluster/registry"
  printf 'verified\n' > "$evid/verify.log"
  printf '%s\n' "127.0.0.1:5000 172.20.0.5 - - \"GET /v2/ocm/hello/manifests/sha256:$DAY1_APP_DIGEST HTTP/1.1\" 200 1234 \"\" \"containerd/2.0.4\"" \
    > "$evid/fixture-record/registry.log"
}

test_negative_checks_each_case_with_its_own_record() {
  _neg_setup "$1"
  _neg_run "$1"
  expect_pass || return 1
  local m
  for m in signature reference-resigned missing external; do
    grep -qF "$1/day1-negative/$m/release:/work/release" "$1/refusal/calls" \
      || { echo "  $m was not checked with its own release record" >&2; return 1; }
    # the record holds that case's key, not the release's (the stand-in key of each case names it)
    assert_eq "$(cat "$1/day1-negative/$m/release/product-public-key.pem")" "key $m" "the key of the $m record" || return 1
  done
}
run_test "isolated negative: each tampered case is checked with its own release record (its key and digest)" test_negative_checks_each_case_with_its_own_record

test_check_run_record_needs_the_node_pull_and_no_docker_pull_or_secret() {
  _record_setup "$1"
  local evid="$1/evidence/run" rec="$1/evidence/run/fixture-record"
  _check_record() { capture env BUILD_DIR="$1" bash "$ROOT/scripts/isolated.sh" check-run-record "$evid" "$rec" "$2"; }
  _check_record "$1" "$DAY1_APP_DIGEST"
  expect_pass || return 1
  # the node's pull is the containerd GET of the digest; a registry write by the import does not count
  printf '%s\n' "127.0.0.1:5000 - - \"PUT /v2/ocm/hello/manifests/sha256:$DAY1_APP_DIGEST HTTP/1.1\" 201 0 \"\" \"ocm/0.26.0\"" \
    > "$rec/registry.log"
  _check_record "$1" "$DAY1_APP_DIGEST"
  expect_failure "the node did not pull sha256:$DAY1_APP_DIGEST" || return 1
  printf '%s\n' "127.0.0.1:5000 - - \"GET /v2/ocm/hello/manifests/sha256:$DAY1_APP_DIGEST HTTP/1.1\" 200 1234 \"\" \"containerd/2.0.4\"" \
    > "$rec/registry.log"
  _check_record "$1" "$ZEROS"
  expect_failure "the node did not pull sha256:$ZEROS" || return 1
  # a Docker pull during Day 1 fails the run
  printf 'pull of ocm/hello\n' > "$rec/docker-pulls.txt"
  _check_record "$1" "$DAY1_APP_DIGEST"
  expect_failure "Docker pull events during Day 1" || return 1
  rm -f "$rec/docker-pulls.txt"
  # a private key in the evidence fails the run
  printf -- '-----BEGIN PRIVATE KEY-----\n' > "$evid/leak.txt"
  _check_record "$1" "$DAY1_APP_DIGEST"
  expect_failure "the evidence of the run is not clean" || return 1
}
run_test "isolated check-run-record: the node pull by digest passes; an import write, another digest, a Docker pull or a key in the evidence fail" test_check_run_record_needs_the_node_pull_and_no_docker_pull_or_secret

# _key_pair DIR: a 3072-bit RSA pair for the release tests, DIR/private.pem and DIR/public.pem. Never printed.
_key_pair() {
  mkdir -p "$1"
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$1/private.pem" 2>/dev/null
  openssl pkey -in "$1/private.pem" -pubout -out "$1/public.pem" 2>/dev/null
}

# _release_golden: a 1.0.0 Product built, signed and packaged as a release is, with a test key that stands for the release
# key. It is GOLDEN_DIR/release-test, and the tests read it in place.
_release_golden() {
  _golden
  local d="$GOLDEN_DIR/release-test" step
  [[ -f "$d/package/ctf/artifact-index.json" ]] && return 0
  rm -rf "$d"
  mkdir -p "$d"
  _key_pair "$d/keys"
  cp -R "$GOLDEN_DIR/application-ctf" "$d/application-ctf"
  for step in build sign package; do
    env BUILD_DIR="$d" PRODUCT_VERSION=1.0.0 SIGNING_KEY="$d/keys/private.pem" PRODUCT_VERIFY_KEY="$d/keys/public.pem" \
      bash "$ROOT/scripts/product.sh" "$step" > "$d/$step.log" 2>&1 \
      || { cat "$d/$step.log" >&2; echo "release build failed at $step" >&2; return 1; }
  done
}

# _evidence DIR: a small evidence folder for assemble
_evidence() {
  mkdir -p "$1/run"
  echo '{"run":1}' > "$1/run/a.json"
  _release_golden
  jq -n --arg d "$(tr -d '[:space:]' < "$GOLDEN_DIR/release-test/release/PRODUCT_DIGEST")" \
    '{signed: {productComponent: {signedDigest: $d}}}' > "$1/run/trace.json"
}

# _assemble OUT EVIDENCE [ENV...]: release.sh assemble with the release test's package, record and key
_assemble() {
  local out="$1" ev="$2" d="$GOLDEN_DIR/release-test"
  shift 2
  capture env PACKAGE_DIR="$d/package" RELEASE_DIR="$d/release" PRODUCT_RELEASE_KEY="$d/keys/public.pem" \
    EVIDENCE_DIR="$ev" "$@" bash "$ROOT/scripts/release.sh" assemble "$out"
}

test_assemble_writes_the_five_assets() {
  _release_golden
  local d="$GOLDEN_DIR/release-test" out="$1/out" h f tar_names want
  _evidence "$1/evidence"
  _assemble "$out" "$1/evidence"
  expect_pass || return 1
  # sorted in the C locale, where the upper-case SHA256SUMS comes first
  want="SHA256SUMS
product-1.0.0-day1.tar
product-1.0.0-evidence.tar
product-release-key.pem
release.json"
  assert_eq "$(find "$out" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort)" "$want" "the assets" || return 1
  # the package is a tar of ctf/ alone, and it holds the index
  tar_names="$(tar -tf "$out/product-1.0.0-day1.tar")"
  assert_eq "$(grep -cv '^ctf/' <<< "$tar_names" || true)" "0" "entries outside ctf/" || return 1
  grep -qx 'ctf/artifact-index.json' <<< "$tar_names" || { echo "  the tar holds no index" >&2; return 1; }
  # SHA256SUMS covers each other asset, and each checksum matches the file
  while read -r h f; do
    [[ "$(sha256 "$out/$f")" == "$h" ]] || { echo "  checksum of $f does not match SHA256SUMS" >&2; return 1; }
  done < "$out/SHA256SUMS"
  assert_eq "$(awk '{print $2}' "$out/SHA256SUMS" | LC_ALL=C sort | tr '\n' ' ')" \
    "product-1.0.0-day1.tar product-1.0.0-evidence.tar product-release-key.pem release.json " "SHA256SUMS names" || return 1
  # the same inputs give the same bytes
  _assemble "$1/out2" "$1/evidence"
  expect_pass || return 1
  cmp -s "$out/product-1.0.0-day1.tar" "$1/out2/product-1.0.0-day1.tar" || { echo "  the package tar is not reproducible" >&2; return 1; }
  cmp -s "$out/product-1.0.0-evidence.tar" "$1/out2/product-1.0.0-evidence.tar" || { echo "  the evidence tar is not reproducible" >&2; return 1; }
  cmp -s "$out/product-release-key.pem" "$d/keys/public.pem" || { echo "  the key asset is not the committed key" >&2; return 1; }
  # the tar does not depend on file times: a copy whose index is touched gives the same bytes
  cp -R "$d/package" "$1/touched"
  touch -t 201001010000 "$1/touched/ctf/artifact-index.json"
  capture env PACKAGE_DIR="$1/touched" RELEASE_DIR="$d/release" PRODUCT_RELEASE_KEY="$d/keys/public.pem" EVIDENCE_DIR="$1/evidence" \
    bash "$ROOT/scripts/release.sh" assemble "$1/out3"
  expect_pass || return 1
  cmp -s "$out/product-1.0.0-day1.tar" "$1/out3/product-1.0.0-day1.tar" || { echo "  the tar depends on the file times" >&2; return 1; }
}
run_test "assemble writes the five assets, a tar of ctf/ alone, checksums that match, and the same bytes twice" test_assemble_writes_the_five_assets

test_release_json_values_come_from_the_package_and_record() {
  _release_golden
  local out="$1/out" d="$GOLDEN_DIR/release-test" want_key
  _evidence "$1/evidence"
  _assemble "$out" "$1/evidence"
  expect_pass || return 1
  want_key="$(openssl pkey -pubin -in "$d/keys/public.pem" -outform DER 2>/dev/null | openssl dgst -sha256 | awk '{print $NF}')"
  assert_eq "$(jq -r .component "$out/release.json")" "$PRODUCT_COMPONENT" "component" || return 1
  assert_eq "$(jq -r .version "$out/release.json")" "1.0.0" "version" || return 1
  assert_eq "$(jq -r .signedDigest.value "$out/release.json")" "$(cat "$d/release/PRODUCT_DIGEST")" "signed digest" || return 1
  assert_eq "$(jq -r .signedDigest.normalisationAlgorithm "$out/release.json")" "jsonNormalisation/v4alpha3" "normalisation" || return 1
  assert_eq "$(jq -r .sourceCommit "$out/release.json")" "$(git -C "$ROOT" rev-parse HEAD)" "source commit" || return 1
  assert_eq "$(jq -r .publicKeySHA256 "$out/release.json")" "$want_key" "public key DER SHA-256" || return 1
  assert_eq "$(jq -r .application.name "$out/release.json")" "$APPLICATION_COMPONENT" "application name" || return 1
  assert_eq "$(jq -r .application.version "$out/release.json")" "$APPLICATION_VERSION" "application version" || return 1
  assert_eq "$(jq -r .application.digest "$out/release.json")" "$APPLICATION_DIGEST" "application digest" || return 1
}
run_test "release.json holds the component, version, signed digest, source commit, key hash and application reference" test_release_json_values_come_from_the_package_and_record

test_assemble_refuses_a_bad_record_package_or_version() {
  _release_golden
  local d="$GOLDEN_DIR/release-test" rec="$1/rec" other="$1/other"
  _evidence "$1/evidence"
  # a record signed with another key than the committed one
  _key_pair "$other"
  mkdir -p "$rec"
  cp "$d/release"/* "$rec/"
  cp "$other/public.pem" "$rec/product-public-key.pem"
  capture env PACKAGE_DIR="$d/package" RELEASE_DIR="$rec" PRODUCT_RELEASE_KEY="$d/keys/public.pem" EVIDENCE_DIR="$1/evidence" \
    bash "$ROOT/scripts/release.sh" assemble "$1/o1"
  expect_failure "the release record's public key is not trust/product-release-key.pem" || return 1
  # a record with another digest: the package fails the gate with that digest
  cp "$d/release"/* "$rec/"
  printf '%s\n' "$ZEROS" > "$rec/PRODUCT_DIGEST"
  # the evidence names that same digest, so the trace check passes and the gate is the one that refuses
  jq -n --arg z "$ZEROS" '{signed: {productComponent: {signedDigest: $z}}}' > "$1/evidence/run/trace.json"
  capture env PACKAGE_DIR="$d/package" RELEASE_DIR="$rec" PRODUCT_RELEASE_KEY="$d/keys/public.pem" EVIDENCE_DIR="$1/evidence" \
    bash "$ROOT/scripts/release.sh" assemble "$1/o2"
  expect_failure "does not pass check-package.sh" "step 2 failed: the signed digest is not PRODUCT_DIGEST" || return 1
  _evidence "$1/evidence"
  # a changed package: a stray blob is refused at step 1
  cp -R "$d/package" "$1/changed"
  printf 'stray' > "$1/changed/ctf/blobs/stray.bin"
  capture env PACKAGE_DIR="$1/changed" RELEASE_DIR="$d/release" PRODUCT_RELEASE_KEY="$d/keys/public.pem" EVIDENCE_DIR="$1/evidence" \
    bash "$ROOT/scripts/release.sh" assemble "$1/o3"
  expect_failure "does not pass check-package.sh" "step 1 failed" || return 1
  # a development version is never a release
  _copy_product "$1/prod"
  printf '1.0.0-dev\n' > "$1/prod/VERSION"
  capture env PRODUCT_DIR="$1/prod" PACKAGE_DIR="$d/package" RELEASE_DIR="$d/release" PRODUCT_RELEASE_KEY="$d/keys/public.pem" \
    EVIDENCE_DIR="$1/evidence" bash "$ROOT/scripts/release.sh" assemble "$1/o4"
  expect_failure "product/VERSION must be X.Y.Z for a release, found: 1.0.0-dev" || return 1
  # the output folder must be empty or new
  mkdir -p "$1/o5"
  touch "$1/o5/keep"
  capture env PACKAGE_DIR="$d/package" RELEASE_DIR="$d/release" PRODUCT_RELEASE_KEY="$d/keys/public.pem" EVIDENCE_DIR="$1/evidence" \
    bash "$ROOT/scripts/release.sh" assemble "$1/o5"
  expect_failure "OUT must be empty or new" || return 1
  [[ -f "$1/o5/keep" ]] || { echo "  the output folder was changed" >&2; return 1; }
}
run_test "assemble refuses a record with another key, another digest, a changed package, a -dev version or a used output folder" test_assemble_refuses_a_bad_record_package_or_version

test_assemble_refuses_evidence_that_names_another_digest() {
  _release_golden
  local ev="$1/evidence"
  _evidence "$ev"
  jq -n --arg z "$ZEROS" '{signed: {productComponent: {signedDigest: $z}}}' > "$ev/run/trace.json"
  _assemble "$1/o1" "$ev"
  expect_failure "does not name the signed Product digest of this release" || return 1
  rm -f "$ev/run/trace.json"
  _assemble "$1/o2" "$ev"
  expect_failure "does not name the signed Product digest of this release" || return 1
}
run_test "assemble refuses evidence whose run/trace.json names another signed digest, or has none" test_assemble_refuses_evidence_that_names_another_digest

# _release_repo DIR: a git repository with this Product's release script, product/, trust/ and a test release key
# (DIR/keys). main is at HEAD and feature is one commit that is not on main. DIR/bin/gh answers release view from GH_MODE.
_release_repo() {
  local d="$1"
  mkdir -p "$d/scripts" "$d/trust" "$d/bin"
  cp "$ROOT/scripts/lib.sh" "$ROOT/scripts/release.sh" "$d/scripts/"
  _copy_product "$d/product"
  cp "$ROOT/trust/application-release-key.pem" "$d/trust/"
  _key_pair "$d/keys"
  cp "$d/keys/public.pem" "$d/trust/product-release-key.pem"
  # the stub's ${GH_MODE} is for the stub itself, not for this shell
  # shellcheck disable=SC2016
  printf '%s\n' '#!/usr/bin/env bash' 'case "$1" in' '  release) case "${GH_MODE:-notfound}" in' \
    '    exists) echo "title: exists"; exit 0 ;;' '    notfound) echo "release not found" >&2; exit 1 ;;' \
    '    notfound2) echo "release not found" >&2; exit 2 ;;' '    http404) echo "HTTP 404: Not Found" >&2; exit 1 ;;' \
    '    *) echo "HTTP 401: Bad credentials" >&2; exit 1 ;;' '  esac ;;' '  api) case "$2" in' \
    '    *git/ref/tags/*) echo "${GH_REF_TYPE:-commit} ${GH_REF_SHA:?no GH_REF_SHA}" ;;' \
    '    *git/tags/*) echo "${GH_TAGOBJ_TYPE:-commit} ${GH_TAGOBJ_SHA:?no GH_TAGOBJ_SHA}" ;;' '  esac ;;' 'esac' > "$d/bin/gh"
  chmod +x "$d/bin/gh"
  (
    cd "$d" && git init -q && git checkout -q -b main && git config user.email test@example.com && git config user.name test
    git add -A && git commit -q -m main && git update-ref refs/remotes/origin/main HEAD
    git checkout -q -b feature && echo x > x && git add x && git commit -q -m feature
  )
}

# _rel_check DIR REF SHA KEYFILE MODE: release.sh check in the repository DIR. KEYFILE holds the secret ("" for none).
_rel_check() {
  local d="$1" key="" ev
  [[ -z "$4" ]] || key="$(cat "$4")"
  # the event a run of this ref has: a tag is pushed, main is run by hand. REL_EVENT overrides it.
  case "$2" in refs/tags/*) ev=push ;; *) ev=workflow_dispatch ;; esac
  capture env RELEASE_REF="$2" RELEASE_EVENT="${REL_EVENT:-$ev}" RELEASE_SHA="$3" RELEASE_REPO=lioramilbaum/product \
    RELEASE_GH="${REL_GH:-$d/bin/gh}" GH_MODE="$5" OCM_SIGNING_KEY="$key" bash "$d/scripts/release.sh" check
}

test_release_check_passes_correct_input_and_names_each_stop() {
  local d="$1/repo" main feature
  _release_repo "$d"
  main="$(git -C "$d" rev-parse main)"
  feature="$(git -C "$d" rev-parse feature)"
  # correct input: a tag on main, the matching key, and no release yet
  _rel_check "$d" refs/tags/v1.0.0 "$main" "$d/keys/private.pem" notfound
  expect_pass || return 1
  assert_contains "$CAPTURE_OUT" "release check passed: v1.0.0" || return 1
  # a wrong tag
  _rel_check "$d" refs/tags/v1.0.1 "$main" "$d/keys/private.pem" notfound
  expect_failure "tag v1.0.1 does not match product/VERSION: a release is tagged v1.0.0" || return 1
  # a commit that is not on main
  _rel_check "$d" refs/tags/v1.0.0 "$feature" "$d/keys/private.pem" notfound
  expect_failure "the tagged commit $feature is not on main" || return 1
  # a missing secret
  _rel_check "$d" refs/tags/v1.0.0 "$main" "" notfound
  expect_failure "OCM_SIGNING_KEY secret is not set" || return 1
  # a wrong key: another private key, whose public half is not the committed one
  _key_pair "$1/other"
  _rel_check "$d" refs/tags/v1.0.0 "$main" "$1/other/private.pem" notfound
  expect_failure "OCM_SIGNING_KEY does not match trust/product-release-key.pem" || return 1
  # an existing release for the tag
  _rel_check "$d" refs/tags/v1.0.0 "$main" "$d/keys/private.pem" exists
  expect_failure "release v1.0.0 already exists" || return 1
  # a release check that cannot tell whether the release exists stops too
  _rel_check "$d" refs/tags/v1.0.0 "$main" "$d/keys/private.pem" error
  expect_failure "cannot check for release v1.0.0" || return 1
}
run_test "release check: correct input passes; a wrong tag, a commit off main, a missing or wrong key, and an existing release each stop with their own message" test_release_check_passes_correct_input_and_names_each_stop

test_release_check_rehearsal_skips_only_the_tag_checks() {
  local d="$1/repo" main feature
  _release_repo "$d"
  main="$(git -C "$d" rev-parse main)"
  feature="$(git -C "$d" rev-parse feature)"
  # a rehearsal from main passes with a commit that is not a tag, and never asks GitHub about a release
  _rel_check "$d" refs/heads/main "$feature" "$d/keys/private.pem" error
  expect_pass || return 1
  assert_contains "$CAPTURE_OUT" "rehearsal check passed" || return 1
  # the key is still checked on a rehearsal
  _rel_check "$d" refs/heads/main "$main" "" error
  expect_failure "OCM_SIGNING_KEY secret is not set" || return 1
  # a rehearsal from another branch is refused
  _rel_check "$d" refs/heads/feature "$feature" "$d/keys/private.pem" notfound
  expect_failure "a rehearsal runs from main; not refs/heads/feature" || return 1
  # a -dev product/VERSION is never released
  printf '1.0.0-dev\n' > "$d/product/VERSION"
  _rel_check "$d" refs/heads/main "$main" "$d/keys/private.pem" notfound
  expect_failure "product/VERSION must be X.Y.Z for a release, found: 1.0.0-dev" || return 1
}
run_test "release check: a rehearsal from main skips only the tag checks, and a -dev version is refused" test_release_check_rehearsal_skips_only_the_tag_checks

test_release_check_existing_release_answer_must_be_exactly_not_found() {
  local d="$1/repo" main
  _release_repo "$d"
  main="$(git -C "$d" rev-parse main)"
  # gh's own "release not found" with exit 1 is the only answer that lets a release go on
  _rel_check "$d" refs/tags/v1.0.0 "$main" "$d/keys/private.pem" notfound
  expect_pass || return 1
  # a 404 that is not "release not found" stops the release
  _rel_check "$d" refs/tags/v1.0.0 "$main" "$d/keys/private.pem" http404
  expect_failure "cannot check for release v1.0.0 (exit 1): HTTP 404: Not Found" || return 1
  # "release not found" with another exit code stops it too
  _rel_check "$d" refs/tags/v1.0.0 "$main" "$d/keys/private.pem" notfound2
  expect_failure "cannot check for release v1.0.0 (exit 2): release not found" || return 1
  # no gh at all stops the release
  REL_GH="$d/bin/no-such-gh" _rel_check "$d" refs/tags/v1.0.0 "$main" "$d/keys/private.pem" notfound
  expect_failure "cannot check for release v1.0.0 (exit 127)" || return 1
}
run_test "release check: only gh's exact 'release not found' with exit 1 lets a release go on; a 404, another exit code or a missing gh stops it" test_release_check_existing_release_answer_must_be_exactly_not_found

test_release_check_refuses_a_tag_from_a_dispatch_and_main_from_a_push() {
  local d="$1/repo" main
  _release_repo "$d"
  main="$(git -C "$d" rev-parse main)"
  REL_EVENT=workflow_dispatch _rel_check "$d" refs/tags/v1.0.0 "$main" "$d/keys/private.pem" notfound
  expect_failure "a release is a push of its tag; this run is a workflow_dispatch of refs/tags/v1.0.0" || return 1
  REL_EVENT=push _rel_check "$d" refs/heads/main "$main" "$d/keys/private.pem" notfound
  expect_failure "a rehearsal is a manual run from main; this run is a push of main" || return 1
}
run_test "release check: a tag must come from a push, and a rehearsal from a manual run of main" test_release_check_refuses_a_tag_from_a_dispatch_and_main_from_a_push

# _pub_check DIR SHA [ENV...]: release.sh publish-check in the repository DIR, with the gh stub's answers in ENV
_pub_check() {
  local d="$1" sha="$2"
  shift 2
  capture env RELEASE_TAG=v1.0.0 RELEASE_SHA="$sha" RELEASE_REPO=lioramilbaum/product RELEASE_GH="$d/bin/gh" "$@" \
    bash "$d/scripts/release.sh" publish-check
}

test_publish_check_stops_unless_the_remote_tag_is_the_commit_of_the_run() {
  local d="$1/repo" main feature tagobj="1111111111111111111111111111111111111111"
  _release_repo "$d"
  main="$(git -C "$d" rev-parse main)"
  feature="$(git -C "$d" rev-parse feature)"
  # a lightweight tag on the commit of this run
  _pub_check "$d" "$main" GH_REF_TYPE=commit GH_REF_SHA="$main"
  expect_pass || return 1
  assert_contains "$CAPTURE_OUT" "is at $main: the release is that commit" || return 1
  # a tag moved to another commit after the check
  _pub_check "$d" "$main" GH_REF_TYPE=commit GH_REF_SHA="$feature"
  expect_failure "tag v1.0.0 is at $feature on lioramilbaum/product, not the commit this run was built from ($main)" || return 1
  # an annotated tag is peeled to its commit before the comparison
  _pub_check "$d" "$main" GH_REF_TYPE=tag GH_REF_SHA="$tagobj" GH_TAGOBJ_TYPE=commit GH_TAGOBJ_SHA="$main"
  expect_pass || return 1
  _pub_check "$d" "$main" GH_REF_TYPE=tag GH_REF_SHA="$tagobj" GH_TAGOBJ_TYPE=commit GH_TAGOBJ_SHA="$feature"
  expect_failure "is at $feature on lioramilbaum/product" || return 1
  # a tag that cannot be read stops the release
  _pub_check "$d" "$main"
  expect_failure "cannot read tag v1.0.0 on lioramilbaum/product" || return 1
}
run_test "publish check: the remote tag, peeled through an annotated tag, must be the commit this run was built from" test_publish_check_stops_unless_the_remote_tag_is_the_commit_of_the_run

test_e2e_version_is_dev_for_a_pull_request_and_exact_for_a_release() {
  local release
  release="$(tr -d '[:space:]' < "$ROOT/product/VERSION")"
  capture bash "$ROOT/scripts/release.sh" version ""
  expect_pass || return 1
  assert_eq "$CAPTURE_OUT" "$release-dev" "a pull request builds the -dev version" || return 1
  capture bash "$ROOT/scripts/release.sh" version "$release"
  expect_pass || return 1
  assert_eq "$CAPTURE_OUT" "$release" "a release builds its own version" || return 1
  capture bash "$ROOT/scripts/release.sh" version 1.0.1
  expect_failure "version 1.0.1 is not product/VERSION" || return 1
  capture bash "$ROOT/scripts/release.sh" version "$release-dev"
  expect_failure "is not product/VERSION" || return 1
}
run_test "e2e version: an empty input is the -dev build, a release input must equal product/VERSION" test_e2e_version_is_dev_for_a_pull_request_and_exact_for_a_release

test_stale_package_is_refused_at_step_2() {
  local d="$1/stale"
  mkdir -p "$d"
  bash "$ROOT/test/tamper.sh" stale "$GOLDEN_DIR/package" "$d/package" >/dev/null
  capture env PACKAGE_DIR="$d/package" PRODUCT_KEY="$d/product-public-key.pem" PRODUCT_VERSION="$PRODUCT_VERSION" \
    PRODUCT_DIGEST="$(cat "$d/PRODUCT_DIGEST")" CHECK_OUT="$d/check" bash "$ROOT/scripts/check-package.sh"
  expect_failure "step 2 failed" || return 1
}
run_test "stale: a Product changed after signing keeps its signature and is refused at step 2 under its own key" test_stale_package_is_refused_at_step_2

# _rsa_at_least_3072 FILE: FILE is an RSA public key of at least 3072 bits
_rsa_at_least_3072() {
  local bits
  bits="$(openssl rsa -pubin -in "$1" -noout -text 2>/dev/null | sed -n 's/.*Public-Key: (\([0-9]*\) bit).*/\1/p')"
  [[ -n "$bits" && "$bits" -ge 3072 ]]
}

test_committed_release_key_is_rsa_at_least_3072_public() {
  local f="$ROOT/trust/product-release-key.pem" weak="$1/weak.pem"
  [[ -f "$f" ]] || { echo "  trust/product-release-key.pem is not committed yet (the owner adds the public key)" >&2; return 1; }
  if grep -q 'PRIVATE KEY' "$f"; then echo "  the release key file holds private key material" >&2; return 1; fi
  _rsa_at_least_3072 "$f" || { echo "  the release key is not an RSA public key of at least 3072 bits" >&2; return 1; }
  # the rule itself: a 2048-bit RSA public key is refused
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$1/weak.priv" 2>/dev/null
  openssl pkey -in "$1/weak.priv" -pubout -out "$weak" 2>/dev/null
  if _rsa_at_least_3072 "$weak"; then echo "  a 2048-bit RSA public key passes the 3072-bit rule" >&2; return 1; fi
}
run_test "trust/product-release-key.pem is an RSA public key of at least 3072 bits with no private material" test_committed_release_key_is_rsa_at_least_3072_public

test_tampered_packages_never_verify_with_the_product_key() {
  _golden
  local mode d
  for mode in signature reference-resigned application missing external global-access source-access repository-context access-commit label-digest layer config; do
    d="$1/$mode"
    mkdir -p "$d"
    bash "$ROOT/test/tamper.sh" "$mode" "$GOLDEN_DIR/package" "$d/package" >/dev/null
    # Every case but signature verifies with its own throwaway key: that key signed the case. The signature case has a
    # broken signature on purpose, so no key verifies it.
    _verify "$d/package" "$d/product-public-key.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
    if [[ "$mode" == signature ]]; then
      [[ $CAPTURE_RC -ne 0 ]] || { echo "  signature: a broken signature verifies" >&2; return 1; }
    else
      expect_pass || { echo "  $mode: not signed by its own key" >&2; return 1; }
    fi
    # and it never verifies with the Product key that signed the golden package
    _verify "$d/package" "$GOLDEN_DIR/keys/public.pem" "github.com/lioramilbaum/product:$PRODUCT_VERSION"
    [[ $CAPTURE_RC -ne 0 ]] || { echo "  $mode: a tampered package verifies with the Product key" >&2; return 1; }
  done
}
run_test "every tampered package is signed by its own key and never verifies with the Product key" test_tampered_packages_never_verify_with_the_product_key

test_only_the_release_passes_the_signing_key_and_the_release_is_locked() {
  python3 -I - "$ROOT/.github/workflows" <<'PY' || return 1
import glob, json, os, sys
import yaml
bad = []
for path in sorted(glob.glob(os.path.join(sys.argv[1], "*.y*ml"))):
    name = os.path.basename(path)
    wf = yaml.safe_load(open(path))
    for jn, job in (wf.get("jobs") or {}).items():
        rest = {k: v for k, v in job.items() if k not in ("steps", "secrets")}
        if "secrets.OCM_SIGNING_KEY" in json.dumps(rest):
            bad.append(f"{name} {jn}: the signing key is read outside a step")
        if isinstance(job.get("secrets"), dict) and "OCM_SIGNING_KEY" in job["secrets"] and (name, jn) != ("release.yaml", "e2e"):
            bad.append(f"{name} {jn}: passes the signing key")
        for step in job.get("steps") or []:
            if "secrets.OCM_SIGNING_KEY" in json.dumps(step):
                allowed = (name, jn) == ("release.yaml", "check") or (
                    name == "e2e.yaml" and "inputs.version" in str(step.get("if", "")))
                if not allowed:
                    bad.append(f"{name} {jn}: the signing key is read in a step that a pull request or push can run")
if bad:
    print("\n".join(bad), file=sys.stderr)
    sys.exit(1)
PY
  # release.yaml: one job writes contents, that job is publish, and it reads no secret but the signing key
  python3 -I - "$ROOT/.github/workflows" <<'PY' || return 1
import os, re, sys
import yaml
d = sys.argv[1]
rel = yaml.safe_load(open(os.path.join(d, "release.yaml")))
writers = [jn for jn, j in rel["jobs"].items() if (j.get("permissions") or {}).get("contents") == "write"]
assert writers == ["publish"], f"contents: write in {writers}"
text = open(os.path.join(d, "release.yaml")).read()
assert set(re.findall(r"secrets\.(\w+)", text)) <= {"OCM_SIGNING_KEY"}, "release.yaml reads another secret"
assert not re.search(r"packages|id-token|ghcr", text), "release.yaml names GHCR, packages or id-token"
assert text.count("gh release create") == 1 and not re.search(r"gh release (edit|upload|delete)", text), "release changes"
for jn, j in rel["jobs"].items():
    assert "lioramilbaum/product" in str(j.get("if", "")), f"release.yaml {jn} runs in another repository"
pub = rel["jobs"]["publish"]
assert "refs/tags/v" in pub["if"] and "push" in pub["if"], "publish is not limited to a tag push"
for name in ("e2e.yaml", "ci.yaml"):
    wf = yaml.safe_load(open(os.path.join(d, name)))
    assert (wf.get("permissions") or {}).get("contents") == "read", f"{name} top-level permissions do not read contents only"
    for jn, j in wf["jobs"].items():
        assert (j.get("permissions") or {}).get("contents") != "write", f"{name} {jn} writes contents"
e2e = yaml.safe_load(open(os.path.join(d, "e2e.yaml")))
group = e2e["concurrency"]["group"]
assert "github.event_name" in group and "github.ref" in group, "e2e concurrency group does not separate the callers"
PY
}
run_test "only release.yaml passes the signing key; the publish job alone writes contents, once, from a tag push" test_only_the_release_passes_the_signing_key_and_the_release_is_locked

test_release_workflow_wiring_is_as_the_release_needs() {
  python3 -I - "$ROOT/.github/workflows" <<'PY' || return 1
import os, re, sys
import yaml
d = sys.argv[1]
def load(name):
    return yaml.safe_load(open(os.path.join(d, name)))
def steps_of(job):
    return job.get("steps") or []
def indexes(steps, pred):
    return [i for i, s in enumerate(steps) if pred(s)]
def secrets_in(text):
    return set(re.findall(r"secrets\.(\w+)", text))
def needs(job):
    n = job.get("needs") or []
    return sorted([n] if isinstance(n, str) else n)
def run_of(step):
    return str(step.get("run", "")).strip()
def step_running(job, command):
    hits = [s for s in steps_of(job) if run_of(s) == command]
    assert len(hits) == 1, f"{len(hits)} steps run {command!r}, expected one"
    return hits[0]

# release.yaml: the job graph. check first; e2e after check; assemble after check and e2e; publish after assemble
rel = load("release.yaml")
jobs = rel["jobs"]
assert needs(jobs["check"]) == [], f"check needs {needs(jobs['check'])}"
assert needs(jobs["e2e"]) == ["check"], f"e2e needs {needs(jobs['e2e'])}"
assert needs(jobs["assemble"]) == ["check", "e2e"], f"assemble needs {needs(jobs['assemble'])}"
assert needs(jobs["publish"]) == ["assemble"], f"publish needs {needs(jobs['publish'])}"
assert jobs["e2e"].get("uses") == "./.github/workflows/e2e.yaml", "e2e does not call e2e.yaml"
assert jobs["e2e"]["with"]["version"] == "${{ needs.check.outputs.version }}", "e2e does not pass the checked version"
assert set(jobs["e2e"]["secrets"]) == {"OCM_SIGNING_KEY"}, "e2e passes other secrets than the signing key"
assert secrets_in(open(os.path.join(d, "release.yaml")).read()) <= {"OCM_SIGNING_KEY"}, "release.yaml reads another secret"

# the RELEASE_* mappings of the check and of the publish check
want = {"RELEASE_REF": "${{ github.ref }}", "RELEASE_EVENT": "${{ github.event_name }}",
        "RELEASE_SHA": "${{ github.sha }}", "RELEASE_REPO": "${{ github.repository }}"}
env = step_running(jobs["check"], "bash scripts/release.sh check").get("env") or {}
for k, v in want.items():
    assert env.get(k) == v, f"check: {k} is {env.get(k)!r}, not {v!r}"
want = {"RELEASE_TAG": "${{ github.ref_name }}", "RELEASE_SHA": "${{ github.sha }}", "RELEASE_REPO": "${{ github.repository }}"}
pub_steps = steps_of(jobs["publish"])
pub_check = step_running(jobs["publish"], "bash scripts/release.sh publish-check")
env = pub_check.get("env") or {}
for k, v in want.items():
    assert env.get(k) == v, f"publish-check: {k} is {env.get(k)!r}, not {v!r}"

# publish: a checkout first, the tag checked just before the release is created, then sha256sum -c and --verify-tag
checkout = indexes(pub_steps, lambda s: str(s.get("uses", "")).startswith("actions/checkout"))
create = indexes(pub_steps, lambda s: "gh release create" in str(s.get("run", "")))
assert len(create) == 1, "publish does not create one release"
assert checkout and checkout[0] < pub_steps.index(pub_check), "publish-check runs before the checkout it needs"
assert pub_steps.index(pub_check) < create[0], "the tag is not checked before the release is created"
run = pub_steps[create[0]]["run"]
assert "--verify-tag" in run, "the release is created without --verify-tag"
assert "sha256sum -c SHA256SUMS" in run, "the assets are not checked against SHA256SUMS before the release"
assert run.index("sha256sum -c SHA256SUMS") < run.index("gh release create"), "SHA256SUMS is checked after the release"

# e2e.yaml: the signing key is written and removed in the package job; the removal always runs, before the bundle and every upload
e2e = load("e2e.yaml")
pkg = steps_of(e2e["jobs"]["package"])
key = indexes(pkg, lambda s: s.get("name") == "Write the release signing key (release call only)")
assert len(key) == 1, "the release key is not written in one step"
assert secrets_in(str(pkg[key[0]])) <= {"OCM_SIGNING_KEY"}, "the e2e key step reads another secret"
signing = indexes(pkg, lambda s: "SIGNING_KEY=${{ env.SIGNING_KEY }}" in str((s.get("with") or {}).get("env", "")))
assert len(signing) == 1, "the sign step does not get the key"
removal = indexes(pkg, lambda s: run_of(s) == "rm -f build/keys/release-private.pem")
assert len(removal) == 1, "the release key is not removed in one step"
rm = pkg[removal[0]]
assert "always()" in str(rm.get("if", "")) and "inputs.version" in str(rm.get("if", "")), "the key removal is not always() on a release call"
assert signing[0] < removal[0], "the key is removed before the sign step"
bundle = indexes(pkg, lambda s: "fixture.sh bundle" in str((s.get("with") or {}).get("runCmd", "")))
assert len(bundle) == 1 and bundle[0] > removal[0], "the bundle does not run after the key is removed"
assert "SIGNING_KEY=" not in str((pkg[bundle[0]].get("with") or {}).get("env", "")), "the bundle step gets the signing key"
uploads = indexes(pkg, lambda s: str(s.get("uses", "")).startswith("actions/upload-artifact"))
assert uploads and all(u > removal[0] for u in uploads), "an upload runs before the key is removed"
for jn, j in e2e["jobs"].items():
    assert "SIGNING_KEY" not in str(j.get("env", "")), f"e2e {jn} sets the signing key at job level"
print("wiring ok")
PY
}
run_test "release workflows: the job graph, the publish checks, the key removal, the uploads and the RELEASE_* mappings are as the release needs" test_release_workflow_wiring_is_as_the_release_needs

# _body FILE NAME: the body of a shell function in FILE, without its comment lines, for the structure checks below
_body() {
  awk -v n="$2" '$0 ~ "^"n"\\(\\) \\{" {p=1} p {print} p && /^}/ {exit}' "$1" | grep -v '^[[:space:]]*#' || true
}
_calls() {
  local body
  body="$(_body "$ROOT/scripts/$1" "$2")"
  [[ -n "$body" ]] || { echo "  $1 has no function $2" >&2; return 1; }
  grep -qF -- "$3" <<< "$body" || { echo "  $2 in $1 does not make the decision '$3'" >&2; return 1; }
}
# _decides FILE FUNCTION PATTERN: the call PATTERN in FUNCTION stops on failure, a die within the next two lines
_decides() {
  local body
  body="$(_body "$ROOT/scripts/$1" "$2")"
  [[ -n "$body" ]] || { echo "  $1 has no function $2" >&2; return 1; }
  local ctx
  ctx="$(grep -A2 -F -- "$3" <<< "$body" || true)"
  [[ "$ctx" == *die* ]] || { echo "  $2 in $1 does not stop when '$3' fails" >&2; return 1; }
}
# shellcheck disable=SC2016 # the patterns are source text that is searched for, not expanded
test_call_sites_make_the_decisions() {
  # accept, negative, run's evidence checks and the pod and log checks are behaviour tests now; the run tail is not run here
  _decides day1.sh _verify_registry 'product_digest_matches "$signed" "$PRODUCT_DIGEST"' || return 1
  _decides day1.sh _require_trust_key 'trust_key_matches "$TRUST_PUBLIC_KEY" "$APPLICATION_KEY_SHA256"' || return 1
  _calls day1.sh deploy 'productDigest' || return 1
  _calls isolated.sh run 'check_run_record "$evid" "$rec" "$digest"' || return 1
  _decides isolation.sh canary 'egress_blocked "$rc"' || return 1
  _decides isolation.sh _stop_capture 'capture_readable "$EGRESS/$name.pcap"' || return 1
  _decides isolation.sh stop 'no_external_packets "$EGRESS/day1.txt"' || return 1
  _calls environment.sh _served_resource absent_resource_error || return 1
  _calls environment.sh check OBSERVED_FACTS || return 1
  _decides fixture.sh disjoint 'disjoint_ok "$compared" "$known"' || return 1
  _calls fixture.sh tools 'require_tool_version kind' || return 1
}
run_test "call sites: each deciding function is called where the decision is made" test_call_sites_make_the_decisions

if [[ $((PASS + FAIL + SKIP)) -eq 0 ]]; then
  echo "no test ran${TEST_ONLY:+: TEST_ONLY=$TEST_ONLY matches no test name}" >&2
  exit 1
fi
echo ""
echo "Results: $PASS passed, $FAIL failed, $SKIP skipped"
[[ $FAIL -eq 0 ]]
