#!/usr/bin/env bash
set -euo pipefail
# Day 1 at the air-gapped target. It runs in the tools image on the kind network (scripts/isolated.sh), with the package,
# the release record, the public keys and this repository's scripts mounted read-only. It uses this repository and the
# published application release only. Nothing from the application's source is read here.
#   check         check-package.sh on the package, and nothing else (the control of the negative cases)
#   verify        check-package.sh on the package; the target holds no application and an empty registry; the contract
#   import        the verified Product, recursively, into the target registry; both registry copies are verified
#   derive ARCH   the derived manifests alone (offline; used by the tests)
#   deploy        the application's signed deploy and instance resources, derived to the exact version and trust
#   accept        the workload's image, the component digest, the controller's verified signatures, the platform unchanged;
#                 trace.json and trace.md
#   assert-clean  no application and an empty registry (after a refused package)
#   scan [DIR]    no secret material in DIR (default: EVIDENCE; fails when DIR is missing or empty)
# Each step re-runs the gate and checks the content of what the step before it recorded. Usage: day1.sh STEP
# Env: PACKAGE_DIR, RELEASE_DIR (PRODUCT_DIGEST, PRODUCT_VERSION, product-public-key.pem), KUBECONFIG, REGISTRY (host:port),
# EVIDENCE (receives the evidence), BUILD_DIR (scratch and state). TRUST_PUBLIC_KEY is replaced only by the wrong-key run,
# which sets ALLOW_OTHER_TRUST_KEY=1 as well. WAIT_TIMEOUT bounds the waits.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
# shellcheck source=scripts/checks.sh
source "$(dirname "$0")/checks.sh"

KUBECTL="${KUBECTL:-kubectl}"
PACKAGE_DIR="${PACKAGE_DIR:?PACKAGE_DIR must be the package}"
RELEASE_DIR="${RELEASE_DIR:?RELEASE_DIR must be the release record}"
PRODUCT_KEY="${PRODUCT_KEY:-$RELEASE_DIR/product-public-key.pem}"
REGISTRY="${REGISTRY:?REGISTRY must be host:port of the target registry}"
EVIDENCE="${EVIDENCE:?EVIDENCE must be the evidence folder}"
TRUST_PUBLIC_KEY="${TRUST_PUBLIC_KEY:-$APPLICATION_KEY}"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-5m}"
export KUBECONFIG KUBECTL
STATE="$BUILD_DIR/state"
CHECK_OUT="$BUILD_DIR/check"
CONTRACT="$CHECK_OUT/capability-contract.json"
REG_OCM="oci::$REGISTRY/ocm"
REG_CFG="$STATE/registry.ocmconfig"
PRODUCT_VERIFY_CFG="$STATE/product-verify.ocmconfig"
APP_REG="$STATE/application-registry"
DERIVED="$STATE/derived"
STEP="${1:-}"
LABEL_COMMIT="git.lioramilbaum.github.com/commit"

# _release: the release record, read from its own artifact. The digest is the signed digest of the Product.
_release() {
  PRODUCT_DIGEST="$(tr -d '[:space:]' < "$RELEASE_DIR/PRODUCT_DIGEST")"
  PRODUCT_VERSION="$(tr -d '[:space:]' < "$RELEASE_DIR/PRODUCT_VERSION")"
  [[ "$PRODUCT_DIGEST" =~ ^[0-9a-f]{64}$ ]] || die "PRODUCT_DIGEST in the release record is not a SHA-256 hex digest"
  [[ -n "$PRODUCT_VERSION" ]] || die "the release record has no PRODUCT_VERSION"
  [[ -f "$PRODUCT_KEY" ]] || die "the Product public key is missing: $PRODUCT_KEY"
}

# _check_package: the gate, run again by every step that relies on the package
_check_package() {
  _release
  mkdir -p "$CHECK_OUT"
  PACKAGE_DIR="$PACKAGE_DIR" PRODUCT_KEY="$PRODUCT_KEY" PRODUCT_VERSION="$PRODUCT_VERSION" \
    PRODUCT_DIGEST="$PRODUCT_DIGEST" CHECK_OUT="$CHECK_OUT" bash "$PRODUCT_ROOT/scripts/check-package.sh"
}

# _require_state FILE FILTER MESSAGE: the earlier step recorded its result in FILE (checked by content, not by existence)
_require_state() {
  if [[ -f "$1" ]] && jq -e "$2" "$1" >/dev/null 2>&1; then :; else die "$3"; fi
}

# _observe NAME: the live platform, kept in the state folder and copied to the evidence
_observe() {
  mkdir -p "$STATE"
  bash "$PRODUCT_ROOT/scripts/environment.sh" observe "$STATE/$1.json" "$CONTRACT"
  cp "$STATE/$1.json" "$EVIDENCE/$1.json"
}

# _require_clean FILE: no application object and no registry content before anything is imported
_require_clean() {
  jq -e '.application.objects == [] and .registry.repositories == []' "$1" >/dev/null \
    || die "the target is not clean: application $(jq -c .application.objects "$1"), registry $(jq -c .registry.repositories "$1")"
}

_require_no_application() {
  jq -e '.application.objects == []' "$1" >/dev/null \
    || die "the application is already present: $(jq -c .application.objects "$1")"
}

_registry_config() {
  mkdir -p "$STATE"
  { printf 'type: generic.config.ocm.software/v1\nconfigurations:\n'; plain_http_entry "$REGISTRY"; } > "$REG_CFG"
  _verify_config "$PRODUCT_KEY" "$PRODUCT_VERIFY_CFG"
}

# _access_on_registry REF: every resource of the component is a local blob or lives on the registry
_access_on_registry() {
  local bad
  bad="$("$OCM" get cv --config "$REG_CFG" "$1" --recursive -o json \
    | jq -r --arg r "$REGISTRY" '[.[].component.resources[]? | .access
      | select((.type == "localBlob" or .type == "LocalBlob/v1") | not)
      | select((.imageReference // "") | startswith($r + "/") | not)
      | .type // "none"] | unique | join(" ")')"
  [[ -z "$bad" ]] || die "resources of the imported component are not local or on $REGISTRY: $bad"
}

# _verify_registry: both registry copies, verified again. The Product's signed digest must be the release record's.
_verify_registry() {
  local product="$REG_OCM//github.com/lioramilbaum/product:$PRODUCT_VERSION" signed
  _registry_config
  "$OCM" verify cv --config "$PRODUCT_VERIFY_CFG" --config "$REG_CFG" --signature default "$product" </dev/null >/dev/null \
    || die "the Product in the registry does not verify with the Product public key"
  signed="$("$OCM" get cv --config "$REG_CFG" "$product" -o json </dev/null \
    | jq -r '[.[0].signatures[]? | select(.name == "default") | .digest.value][0] // ""')"
  product_digest_matches "$signed" "$PRODUCT_DIGEST" \
    || die "the registry Product's signed digest ($signed) is not the release digest $PRODUCT_DIGEST"
  _access_on_registry "$product"
  PLAIN_HTTP_HOST="$REGISTRY" bash "$PRODUCT_ROOT/scripts/verify-application.sh" "$REG_OCM" "$APP_REG" "$APPLICATION_KEY" >/dev/null \
    || die "the application in the registry does not verify against the pinned release"
  _access_on_registry "$REG_OCM//$APPLICATION_COMPONENT:$APPLICATION_VERSION"
}

# _require_trust_key: the key the controller verifies the application with hashes to the pinned publicKeySHA256. Only the
# wrong-key experiment may use another key, and it says so in the log.
_require_trust_key() {
  if [[ "${ALLOW_OTHER_TRUST_KEY:-0}" == 1 ]]; then
    echo "WARNING: the trust key is replaced for the wrong-key experiment: $TRUST_PUBLIC_KEY" >&2
    return 0
  fi
  trust_key_matches "$TRUST_PUBLIC_KEY" "$APPLICATION_KEY_SHA256" \
    || die "the trust key $TRUST_PUBLIC_KEY does not hash to publicKeySHA256 in product/application-release.json"
}

verify() {
  _check_package
  _observe baseline
  _require_clean "$STATE/baseline.json"
  bash "$PRODUCT_ROOT/scripts/environment.sh" check "$STATE/baseline.json" "$CONTRACT" | tee "$EVIDENCE/contract-check.txt"
  echo "verify passed: package verified, target clean, contract matches the live platform"
}

import() {
  _require_state "$STATE/baseline.json" '.facts.kubernetes != null and .application.objects != null' \
    "no verified target: run verify first"
  _check_package
  _observe pre-import
  _require_clean "$STATE/pre-import.json"
  _registry_config
  # The verified reference is transferred, so the Product is the one whose digest the gate checked. Recursive transfer
  # checks each reference digest before upload (ocm transfer --recursive).
  "$OCM" transfer cv --config "$PRODUCT_ROOT/product/uploaders.ocmconfig" --config "$REG_CFG" \
    "$(cat "$CHECK_OUT/product-ref")" "$REG_OCM" --recursive </dev/null
  _verify_registry
  jq -n --arg d "$PRODUCT_DIGEST" --arg v "$PRODUCT_VERSION" --arg r "$REGISTRY" \
    '{productDigest: $d, productVersion: $v, registry: $r, verified: true}' > "$STATE/import.json"
  cp "$STATE/import.json" "$EVIDENCE/import.json"
  echo "import verified: both registry copies match the release record"
}

# _trust_configmap PEM: the ConfigMap the Component verifies its signature with. The controller reads .ocmconfig from it.
_trust_configmap() {
  local pem="$1"
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: application-trust\n  namespace: default\ndata:\n  .ocmconfig: |\n'
  {
    printf 'type: generic.config.ocm.software/v1\nconfigurations:\n'
    printf '  - type: signing.config.ocm.software/v1alpha1\n    signature: default\n    verifier:\n      type: RSASigningConfiguration/v1alpha1\n'
    printf '  - type: credentials.config.ocm.software\n    consumers:\n      - identity:\n          type: RSA/v1alpha1\n'
    printf '          algorithm: RSASSA-PSS\n          signature: default\n        credentials:\n          - type: Credentials/v1\n'
    printf '            properties:\n              publicKeyPEM: |\n'
    sed 's/^/                /' "$pem"
  } | sed 's/^/    /'
}

# _plain_http_configmap: the ConfigMap the Repository reads for the plain-HTTP registry
_plain_http_configmap() {
  printf 'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: ocm-plain-http\n  namespace: default\ndata:\n  .ocmconfig: |\n'
  { printf 'type: generic.config.ocm.software/v1\nconfigurations:\n'; plain_http_entry "$REGISTRY"; } | sed 's/^/    /'
}

# _assert_line FILE LINE: exactly one line of FILE equals LINE (the derived manifest carries the value)
_assert_line() {
  [[ "$(grep -cxF -- "$2" "$1")" -eq 1 ]] || die "the derived manifest $1 does not carry exactly one line: '$2'"
}

# _derive NODE_ARCH: the deploy and instance manifests of the verified release, derived for this target. Offline: only
# kubectl kustomize runs. Each derived file is checked for the exact version, the registry and the trust configuration.
_derive() {
  local node_arch="$1" repo_host
  repo_host="${APPLICATION_REPOSITORY#oci::}"

  rm -rf "$DERIVED"
  mkdir -p "$DERIVED/deploy" "$DERIVED/instance"
  cp "$APP_REG/resources/name_hello-world-deploy" "$DERIVED/deploy/hello-world-deploy.yaml"
  cp "$APP_REG/resources/name_hello-world-instance" "$DERIVED/instance/hello-world-instance.yaml"
  # The derived Component pins the exact version and reads the signature from the trust ConfigMap. Its ocmConfig also lists
  # the Repository, so the plain-HTTP setting is inherited (the controller takes a referenced object's config only when
  # the reference is listed). Patch values are YAML block strings: kustomize fails the '>=' test when it is JSON-escaped.
  cat > "$DERIVED/deploy/kustomization.yaml" <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - hello-world-deploy.yaml
patches:
  - target: {kind: Repository, name: application-repository}
    patch: |-
      - op: test
        path: /spec/repositorySpec/baseUrl
        value: $repo_host
      - op: replace
        path: /spec/repositorySpec/baseUrl
        value: $REGISTRY/ocm
      - op: add
        path: /spec/ocmConfig
        value: [{apiVersion: v1, kind: ConfigMap, name: ocm-plain-http}]
  - target: {kind: Component, name: application}
    patch: |-
      - op: test
        path: /spec/semver
        value: ">=$APPLICATION_VERSION"
      - op: replace
        path: /spec/semver
        value: "$APPLICATION_VERSION"
      - op: add
        path: /spec/ocmConfig
        value: [{apiVersion: delivery.ocm.software/v1alpha1, kind: Repository, name: application-repository}, {apiVersion: v1, kind: ConfigMap, name: application-trust}]
EOF
  cat > "$DERIVED/instance/kustomization.yaml" <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - hello-world-instance.yaml
patches:
  - target: {kind: HelloWorld, name: hello-world}
    patch: |-
      - op: test
        path: /spec/architecture
        value: amd64
      - op: replace
        path: /spec/architecture
        value: $node_arch
      - op: add
        path: /spec/insecure
        value: true
EOF
  "$KUBECTL" kustomize "$DERIVED/deploy" > "$DERIVED/deploy.yaml"
  "$KUBECTL" kustomize "$DERIVED/instance" > "$DERIVED/instance.yaml"
  _assert_line "$DERIVED/deploy.yaml" "  semver: $APPLICATION_VERSION"
  _assert_line "$DERIVED/deploy.yaml" "    baseUrl: $REGISTRY/ocm"
  _assert_line "$DERIVED/instance.yaml" "  architecture: $node_arch"
  _assert_line "$DERIVED/instance.yaml" "  insecure: true"
  grep -qE '^ +name: application-trust$' "$DERIVED/deploy.yaml" || die "the derived Component does not read application-trust"
  cp "$DERIVED/deploy.yaml" "$EVIDENCE/derived-deploy.yaml"
  cp "$DERIVED/instance.yaml" "$EVIDENCE/derived-instance.yaml"
}

deploy() {
  _release
  if [[ -f "$STATE/import.json" ]] && jq -e --arg d "$PRODUCT_DIGEST" '.productDigest == $d and .verified == true' "$STATE/import.json" >/dev/null; then :; else
    die "no verified import of this Product: run import first"
  fi
  _require_state "$STATE/baseline.json" '.facts.kubernetes != null' "no verified target: run verify first"
  _require_trust_key
  _check_package
  _verify_registry
  _observe pre-deploy
  _require_no_application "$STATE/pre-deploy.json"
  [[ -f "$APP_REG/resources/name_hello-world-deploy" && -f "$APP_REG/resources/name_hello-world-instance" ]] \
    || die "the verified release resources are missing"
  local node_arch
  [[ "$(jq -r '.facts.nodeArchitectures | length' "$STATE/pre-deploy.json")" == 1 ]] \
    || die "the nodes have more than one architecture; Day 1 deploys one architecture"
  node_arch="$(jq -r '.facts.nodeArchitectures[0]' "$STATE/pre-deploy.json")"
  [[ "$node_arch" =~ ^(amd64|arm64)$ ]] || die "node architecture $node_arch is not in the contract"
  _derive "$node_arch"

  { _trust_configmap "$TRUST_PUBLIC_KEY"; echo '---'; _plain_http_configmap; } | "$KUBECTL" apply -f -
  "$KUBECTL" apply -f "$DERIVED/deploy.yaml"
  "$KUBECTL" wait --for=condition=Ready repository/application-repository component/application resource/hello-world-rgd --timeout="$WAIT_TIMEOUT"
  "$KUBECTL" wait --for=condition=Ready namespaceddeployer/hello-world --timeout="$WAIT_TIMEOUT"
  "$KUBECTL" wait --for=jsonpath='{.status.state}'=Active resourcegraphdefinition/hello-world --timeout="$WAIT_TIMEOUT"
  "$KUBECTL" wait --for=condition=Established "crd/helloworlds.kro.run" --timeout="$WAIT_TIMEOUT"
  "$KUBECTL" apply -f "$DERIVED/instance.yaml"
  "$KUBECTL" wait --for=jsonpath='{.status.state}'=ACTIVE helloworld/hello-world --timeout=10m
  "$KUBECTL" -n hello-world wait --for=create deployment/hello-world --timeout=5m
  "$KUBECTL" -n hello-world rollout status deployment/hello-world --timeout=5m
  "$KUBECTL" -n hello-world wait pod --for=condition=Ready --selector=app.kubernetes.io/name=hello-world --timeout=2m
  "$KUBECTL" -n hello-world exec deploy/hello-world -- wget -qO- http://localhost/ \
    | cmp -s - <(printf 'Hello, World!\n') \
    || die "expected HTTP body 'Hello, World!' followed by a single newline"
  jq -n --arg arch "$node_arch" '{deployed: true, nodeArchitecture: $arch}' > "$STATE/deploy.json"
  cp "$STATE/deploy.json" "$EVIDENCE/deploy.json"
  echo "deploy verified: application ready from $REGISTRY"
}

accept() {
  _require_state "$STATE/deploy.json" '.deployed == true' "no deployment: run deploy first"
  _check_package
  _observe final
  bash "$PRODUCT_ROOT/scripts/environment.sh" compare "$STATE/baseline.json" "$STATE/final.json" | tee "$EVIDENCE/compare.txt"
  local arch digest pods_json component_digest image sig_count
  arch="$(jq -r '.nodeArchitecture' "$STATE/deploy.json")"
  # The digest the release signs for this node's architecture (the application's own image resource)
  digest="$(jq -r --arg a "$arch" '.component.resources[] | select(.name == "hello-world-image" and .extraIdentity.architecture == $a)
    | .digest.value' "$CHECK_OUT/application.json")"
  [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || die "the release signs no hello-world-image digest for $arch"
  pods_json="$("$KUBECTL" -n hello-world get pods -l app.kubernetes.io/name=hello-world -o json | pods_projection)"
  echo "$pods_json" > "$EVIDENCE/pods.json"
  [[ "$(jq -r '.items | length' <<< "$pods_json")" -ge 1 ]] || die "no hello-world pod is running"
  # The image is the one a running pod reports, from this registry, pinned to the signed digest and with that imageID
  image="$(pod_image "$EVIDENCE/pods.json" "$REGISTRY" "$digest")" \
    || die "no pod runs sha256:$digest from $REGISTRY with that imageID (the signed digest for $arch)"
  component_digest="$("$KUBECTL" get component application -o jsonpath='{.status.component.digest.value}')"
  [[ "$component_digest" == "$APPLICATION_DIGEST" ]] \
    || die "component/application reports $component_digest, not the release digest $APPLICATION_DIGEST"
  # The whole log: a truncated one could hide the verification
  "$KUBECTL" -n ocm-k8s-toolkit-system logs deploy/ocm-k8s-toolkit-controller-manager > "$EVIDENCE/controller.log" \
    || die "cannot read the controller log"
  controller_verified "$EVIDENCE/controller.log" \
    || die "the controller logged no verified signature for the application Component and the hello-world-rgd Resource"
  sig_count="$(grep -c '"msg":"verified signature"' "$EVIDENCE/controller.log")"
  _write_trace "$arch" "$digest" "$component_digest" "$sig_count" "$image"
  echo "accept passed: $image runs at sha256:$digest; the controller verified the signatures"
}

# _write_trace ARCH DIGEST COMPONENT_DIGEST SIG_LINES IMAGE: separates what the release signs from what is only recorded
_write_trace() {
  local arch="$1" digest="$2" component_digest="$3" sig_lines="$4" image="$5" product_json app_json commit
  product_json="$CHECK_OUT/product.json"
  app_json="$CHECK_OUT/application.json"
  commit="$(jq -r --arg n "$LABEL_COMMIT" '[.component.labels[]? | select(.name == $n) | .value][0] // ""' "$product_json")"
  jq -n --slurpfile p "$product_json" --slurpfile a "$app_json" \
    --arg commit "$commit" --arg pd "$PRODUCT_DIGEST" --arg ad "$APPLICATION_DIGEST" --arg asc "$APPLICATION_SOURCE_COMMIT" \
    --arg arch "$arch" --arg digest "$digest" --arg registry "$REGISTRY" --arg image "$image" \
    --arg comp "$component_digest" --argjson sig "$sig_lines" \
    --slurpfile imp "$STATE/import.json" --slurpfile base "$STATE/baseline.json" --slurpfile fin "$STATE/final.json" '{
      signed: {
        gitCommit: $commit,
        productComponent: {name: $p[0].component.name, version: $p[0].component.version, signedDigest: $pd},
        applicationReference: {name: $a[0].component.name, version: $a[0].component.version, digest: $ad},
        applicationComponent: {version: $a[0].component.version, digest: $ad, sourceCommit: $asc},
        applicationArtifacts: [$a[0].component.resources[] | {name, type, digest: .digest.value}],
        contract: [$p[0].component.resources[] | select(.name == "capability-contract") | {name, digest: .digest.value}][0]
      },
      recorded: {
        importedInto: $registry,
        importRecord: $imp[0],
        workload: {image: $image, architecture: $arch, signedDigestForArchitecture: $digest},
        componentStatusDigest: $comp,
        controllerVerifiedSignatureLines: $sig,
        platformUnchangedSinceVerify: ($base[0].facts == $fin[0].facts and $base[0].identity == $fin[0].identity)
      }
    }' > "$EVIDENCE/trace.json"
  {
    echo "# Trace: Git commit to running workload"
    echo
    echo "## Signed (what the release signs)"
    echo
    echo "| Item | Value |"
    echo "|---|---|"
    echo "| Git commit of the Product (signed label) | \`$commit\` |"
    echo "| Product $PRODUCT_VERSION signed digest | \`$PRODUCT_DIGEST\` |"
    echo "| Application reference (signed in the Product) | \`$APPLICATION_VERSION\` \`$APPLICATION_DIGEST\` |"
    echo "| Application source commit (signed label) | \`$APPLICATION_SOURCE_COMMIT\` |"
    echo "| Signed image digest for $arch | \`sha256:$digest\` |"
    echo
    echo "## Recorded (observed on the target, not signed)"
    echo
    echo "| Item | Value |"
    echo "|---|---|"
    echo "| Registry the artifacts were imported into | \`$REGISTRY\` |"
    echo "| Workload image (from the running pod) | \`$image\` |"
    echo "| component/application status digest | \`$component_digest\` |"
    echo "| Controller log lines with \"verified signature\" | $sig_lines |"
    echo "| Platform unchanged since verify | $(jq -r '.recorded.platformUnchangedSinceVerify' "$EVIDENCE/trace.json") |"
  } > "$EVIDENCE/trace.md"
}

assert_clean() {
  _observe clean
  _require_clean "$EVIDENCE/clean.json"
  echo "target clean: no application, empty registry"
}

# scan DIR: no secret material in DIR, and DIR must exist and hold a file
scan() {
  local dir="${1:?usage: day1.sh scan DIR}"
  scan_dir "$dir" || die "the scan of $dir failed"
  echo "scan: no key material, kubeconfig credentials, tokens or docker auth in $dir"
}

case "$STEP" in
  check)        _check_package ;;
  verify)       verify ;;
  import)       import ;;
  deploy)       deploy ;;
  derive)       _derive "${2:?usage: day1.sh derive ARCH}" ;;
  accept)       accept ;;
  assert-clean) assert_clean ;;
  scan)         scan "${2:-$EVIDENCE}" ;;
  *) die "usage: day1.sh check|verify|import|deploy|accept|assert-clean|scan DIR" ;;
esac
