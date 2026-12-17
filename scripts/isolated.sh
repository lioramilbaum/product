#!/usr/bin/env bash
set -euo pipefail
# Runs Day 1 in the tools image on the kind network, with no Docker socket, no host network and no capabilities. The
# container sees the Product's scripts, product/ and trust/ (read-only), the package, the release record, the target's
# kubeconfig and two writable folders: build/day1 (state) and the evidence folder of the step. It never sees the fixture's
# application checkout. The host runs this script (make day1); the Docker daemon is the host's.
#   image      builds the tools image from tools/Dockerfile and checks that it is tagged locally
#   run        clears build/day1 and build/evidence/run, then verify, import, deploy, accept; then the node's pull of the
#              signed image and the pull events; then the evidence scan
#   negative   a control (the untampered package passes check-package with the same release record), then four tampered
#              packages: each stops at verify with its own step and reason, and the target stays clean
#   wrongkey   on a fresh target only: deploy with a public key the application was not signed with. The Component must not
#              become ready, and the controller must name the signature failure
#   scan-evidence   scans every file under build/evidence for secret material; fails when the folder is missing or empty
# Egress isolation (iptables, tcpdump) is scripts/isolation.sh, run by CI on the Linux runner. This script does not do it.
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
# shellcheck source=scripts/checks.sh
source "$(dirname "$0")/checks.sh"

DOCKER="${DOCKER:-docker}"
TOOLS_IMAGE="${TOOLS_IMAGE:-product-day1-tools:local}"
FIX_CLUSTER="$BUILD_DIR/fixture/cluster"
DAY1="$BUILD_DIR/day1"
EVID="$BUILD_DIR/evidence"
NEG="$BUILD_DIR/day1-negative"
PACKAGE="$BUILD_DIR/package"
RELEASE="$BUILD_DIR/release"

# _tools NAME MOUNT... -- COMMAND...: runs COMMAND in the tools image on the kind network. MOUNT is HOST:CONTAINER[:ro].
# The trust key is fixed here. Only the wrong-key run replaces it, inside its own command.
_tools() {
  local name="$1"
  local -a mounts=() args
  shift
  while [[ "${1:-}" != "--" ]]; do
    mounts+=(-v "$1")
    shift
  done
  shift
  args=(run --rm --name "ocm-product-day1-$name-$$" --network kind --pull never --cap-drop ALL
    --security-opt no-new-privileges --user "$(id -u):$(id -g)" --tmpfs /tmp -e HOME=/tmp
    -e KUBECONFIG=/work/cluster/kubeconfig -e REGISTRY="$(cat "$FIX_CLUSTER/registry")"
    -e PACKAGE_DIR=/work/package -e RELEASE_DIR=/work/release -e EVIDENCE=/work/evidence -e BUILD_DIR=/work/build
    -e TRUST_PUBLIC_KEY=/work/repo/trust/application-release-key.pem -e WAIT_TIMEOUT="${WAIT_TIMEOUT:-5m}"
    "${mounts[@]}" "$TOOLS_IMAGE")
  "$DOCKER" "${args[@]}" "$@"
}

# _day1 STEP PACKAGE: one Day 1 step in its container. The caller sets RUN_EVID (the evidence folder of the step) and,
# for a re-signed Product, DAY1_RELEASE (its release record). Both folders are created here.
_day1() {
  local step="$1" pkg="$2"
  mkdir -p "$DAY1" "$RUN_EVID"
  _tools "$step" \
    "$PRODUCT_ROOT/scripts:/work/repo/scripts:ro" "$PRODUCT_ROOT/product:/work/repo/product:ro" \
    "$PRODUCT_ROOT/trust:/work/repo/trust:ro" "$pkg:/work/package:ro" "${DAY1_RELEASE:-$RELEASE}:/work/release:ro" \
    "$FIX_CLUSTER/kubeconfig.internal:/work/cluster/kubeconfig:ro" "$DAY1:/work/build" "$RUN_EVID:/work/evidence" \
    -- bash /work/repo/scripts/day1.sh "$step"
}

# _check_fixture: the target the Day 1 run deploys into must be the fixture's
_check_fixture() {
  [[ -f "$FIX_CLUSTER/kubeconfig.internal" && -f "$FIX_CLUSTER/registry" ]] || die "no target: run make fixture first"
  [[ -f "$RELEASE/PRODUCT_DIGEST" ]] || die "no release record: run make package first"
  [[ -f "$PACKAGE/ctf/artifact-index.json" ]] || die "no package: run make package first"
}

image() {
  require "$DOCKER"
  "$DOCKER" build -f "$PRODUCT_ROOT/tools/Dockerfile" -t "$TOOLS_IMAGE" "$PRODUCT_ROOT/tools"
  "$DOCKER" image inspect -f '{{.Id}}' "$TOOLS_IMAGE" >/dev/null
  echo "tools image tagged locally: $TOOLS_IMAGE"
}

# _tamper MODE OUT: a tampered copy of the package in OUT/package, with OUT/package.sha256 (made by tamper.sh in the tools
# image; ocm signs the re-signed mode)
_tamper() {
  local mode="$1" out="$2" rc=0
  _tools "tamper-$mode" \
    "$PRODUCT_ROOT/test:/work/repo/test:ro" "$PRODUCT_ROOT/scripts:/work/repo/scripts:ro" \
    "$PRODUCT_ROOT/product:/work/repo/product:ro" "$PRODUCT_ROOT/trust:/work/repo/trust:ro" \
    "$PACKAGE:/work/src:ro" "$out:/work/out" "$BUILD_DIR/keys/private.pem:/work/sign/private.pem:ro" \
    -- env REFERENCE_SIGNING_KEY=/work/sign/private.pem bash /work/repo/test/tamper.sh "$mode" /work/src /work/out/package \
    > "$out/tamper.log" 2>&1 || rc=$?
  [[ "$rc" -eq 0 ]] || { cat "$out/tamper.log" >&2; die "tamper.sh $mode failed"; }
}

# _negative_package MODE OUT: the tampered package of MODE. A tampered package is reused only when the package it was cut
# from and its own index still match the digests recorded when it was made (the CI day1 job has no signing key, so it
# reuses the packages of the package job). Otherwise it is made again here, which needs the signing key.
_negative_package() {
  local mode="$1" out="$2" recorded
  recorded="source $(sha256 "$PACKAGE/ctf/artifact-index.json")
tampered $(sha256 "$out/package/ctf/artifact-index.json" 2>/dev/null || echo none)"
  if [[ -d "$out/package" && -f "$out/package.sha256" ]]; then
    if [[ "$(cat "$out/package.sha256")" == "$recorded" ]]; then
      return 0
    fi
    echo "$mode: the tampered package was cut from another package or does not match: making it again" >&2
  fi
  [[ -f "$BUILD_DIR/keys/private.pem" ]] || die "$mode: no tampered package, and no signing key to make one (CI makes them in the package job)"
  rm -rf "$out"
  mkdir -p "$out"
  _tamper "$mode" "$out"
}

# The four refusals: MODE, the check-package step that must refuse, and the reason its line must carry
NEGATIVE_CASES=(
  "signature|step 2|does not verify with PRODUCT_KEY"
  "reference-resigned|step 5|the pinned release is"
  "missing|step 5|the application in the package does not verify"
  "external|step 4|resources are not local blobs"
)

negative() {
  _check_fixture
  local case mode step reason out evid rel rc
  # The control: the untampered package passes the same gate with the same release record. Without it a refusal below
  # could come from the record or the key, not from the tampering.
  RUN_EVID="$EVID/negative/control"
  rm -rf "$RUN_EVID"
  mkdir -p "$RUN_EVID"
  _day1 check "$PACKAGE" 2>&1 | tee "$RUN_EVID/check.log"
  for case in "${NEGATIVE_CASES[@]}"; do
    IFS='|' read -r mode step reason <<< "$case"
    out="$NEG/$mode"
    evid="$EVID/negative/$mode"
    _negative_package "$mode" "$out"
    # A re-signed Product comes with the release record its build would have written (tamper.sh)
    rel="$RELEASE"
    [[ ! -f "$out/PRODUCT_DIGEST" ]] || rel="$out/release"
    if [[ "$rel" != "$RELEASE" ]]; then
      mkdir -p "$rel"
      cp "$RELEASE/PRODUCT_VERSION" "$RELEASE/product-public-key.pem" "$rel/"
      cp "$out/PRODUCT_DIGEST" "$rel/PRODUCT_DIGEST"
    fi
    rm -rf "$evid"
    mkdir -p "$evid"
    rc=0
    RUN_EVID="$evid" DAY1_RELEASE="$rel" _day1 verify "$out/package" > "$evid/verify.log" 2>&1 || rc=$?
    [[ "$rc" -ne 0 ]] || die "$mode: verify accepted a tampered package"
    refusal_matches "$evid/verify.log" "$step" "$reason" \
      || { cat "$evid/verify.log" >&2; die "$mode: refused, but not at '$step' with '$reason'"; }
    RUN_EVID="$evid" _day1 assert-clean "$PACKAGE" > "$evid/clean.log" 2>&1 \
      || { cat "$evid/clean.log" >&2; die "$mode: the target is not clean after the refusal"; }
    echo "refused $mode at '$step': $reason; target clean"
  done
  echo "negative: the control passed and four tampered packages were refused before anything was imported"
}

# wrongkey: a key that did not sign the application. The Component must not become ready. This runs on a fresh target
# (make down, then make fixture), because the Day 1 run deploys the application.
wrongkey() {
  _check_fixture
  local out="$NEG/wrongkey" evid="$EVID/wrongkey" rc=0 status
  rm -rf "$out" "$evid" "$DAY1"
  mkdir -p "$out" "$evid"
  date -u +%Y-%m-%dT%H:%M:%SZ > "$evid/started-at"
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$out/private.pem" 2>/dev/null
  openssl pkey -in "$out/private.pem" -pubout -out "$out/public.pem" 2>/dev/null
  RUN_EVID="$evid" _day1 verify "$PACKAGE" 2>&1 | tee "$evid/verify.log"
  RUN_EVID="$evid" _day1 import "$PACKAGE" 2>&1 | tee "$evid/import.log"
  _tools wrongkey-deploy "$PRODUCT_ROOT/scripts:/work/repo/scripts:ro" "$PRODUCT_ROOT/product:/work/repo/product:ro" \
    "$PRODUCT_ROOT/trust:/work/repo/trust:ro" "$PACKAGE:/work/package:ro" "$RELEASE:/work/release:ro" \
    "$FIX_CLUSTER/kubeconfig.internal:/work/cluster/kubeconfig:ro" "$DAY1:/work/build" "$evid:/work/evidence" \
    "$out:/work/wrong:ro" -- env ALLOW_OTHER_TRUST_KEY=1 TRUST_PUBLIC_KEY=/work/wrong/public.pem WAIT_TIMEOUT=90s \
    bash /work/repo/scripts/day1.sh deploy > "$evid/deploy.log" 2>&1 || rc=$?
  [[ "$rc" -ne 0 ]] || die "deploy succeeded with a key that did not sign the application"
  # The controller's own status names the failed verification, read with the host kubectl (the kubeconfig is explicit)
  status="$(kubectl --kubeconfig "$BUILD_DIR/fixture/cluster/kubeconfig" get component application \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status} {.status.conditions[?(@.type=="Ready")].message}')"
  echo "$status" > "$evid/component-status.txt"
  [[ "$status" == False* ]] || die "component/application is not False with the wrong key: $status"
  grep -qi 'signature' <<< "$status" || die "component/application does not name the signature failure: $status"
  echo "wrongkey: component/application stays not ready: $status"
}

run() {
  _check_fixture
  local evid="$EVID/run" rec digest arch step
  rm -rf "$DAY1" "$evid" "$BUILD_DIR/fixture/record"
  mkdir -p "$evid"
  date -u +%Y-%m-%dT%H:%M:%SZ > "$evid/started-at"
  RUN_EVID="$evid"
  for step in verify import deploy accept; do
    _day1 "$step" "$PACKAGE" 2>&1 | tee "$evid/$step.log"
  done
  arch="$(jq -r .nodeArchitecture "$DAY1/state/deploy.json")"
  digest="$(jq -r --arg a "$arch" '.component.resources[] | select(.name == "hello-world-image" and .extraIdentity.architecture == $a)
    | .digest.value' "$DAY1/check/application.json")"
  [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || die "no signed hello-world-image digest for $arch"
  bash "$PRODUCT_ROOT/scripts/fixture.sh" record "$(cat "$evid/started-at")"
  rec="$evid/fixture-record"
  mkdir -p "$rec"
  cp -R "$BUILD_DIR/fixture/record/." "$rec/"
  check_run_record "$evid" "$rec" "$digest"
  echo "run complete: evidence in $evid"
}

# check_run_record EVID REC DIGEST: the node pulled the signed digest from the registry (containerd, not OCM), no Docker pull
# happened during Day 1, and the evidence holds no secret material
check_run_record() {
  local evid="$1" rec="$2" digest="$3"
  node_pulled_manifest "$rec/registry.log" "$digest" \
    || die "the node did not pull sha256:$digest: no containerd GET or HEAD for it in the registry log"
  [[ ! -s "$rec/docker-pulls.txt" ]] || die "Docker pull events during Day 1: $(cat "$rec/docker-pulls.txt")"
  scan_dir "$evid" || die "the evidence of the run is not clean"
}

scan_evidence() {
  scan_dir "$EVID" || die "the evidence scan failed"
  echo "scan: no key material, kubeconfig credentials, tokens or docker auth in $EVID"
}

require "$DOCKER" jq openssl
case "${1:-}" in
  image)         image ;;
  run)           run ;;
  negative)      negative ;;
  wrongkey)      wrongkey ;;
  scan-evidence) scan_evidence ;;
  check-run-record) check_run_record "${2:?usage: isolated.sh check-run-record EVID REC DIGEST}" "${3:?}" "${4:?}" ;;
  *) die "usage: isolated.sh image|run|negative|wrongkey|scan-evidence|check-run-record EVID REC DIGEST" ;;
esac
