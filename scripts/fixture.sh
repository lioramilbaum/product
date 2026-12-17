#!/usr/bin/env bash
set -euo pipefail
# TEST SETUP, NOT THE PRODUCT. This script simulates the platform that already runs at the air-gapped site: a kind
# cluster with the controller stack and the registry, and no application. It is the only script that reads the
# application repository. It fetches source.commit (product/application-release.json) over https into build/fixture,
# and the application's own scripts build that platform. Nothing from that checkout reaches the package or Day 1.
# Host command (make fixture): it needs docker, kind, helm, kubectl, jq, curl, tar and OCM 0.24 or later on the PATH, and
# flux for bundle only. The tool check runs first and says what is missing.
# Subcommands:
#   tools           the tools and their minimum versions (checked by every subcommand that needs them)
#   fetch           clone source.commit into build/fixture/source; the commit must be HEAD and the tree clean
#   bundle          fetch, verify the release CTF, then sourcectl.sh bundle; the bundle's ctf/ is then emptied
#   up              targetctl.sh cluster and bootstrap from the bundle (made by bundle, or downloaded as the artifact: an
#                   artifact keeps no empty folder, so ctf/ is recreated), CoreDNS without an upstream, the cluster files
#   record SINCE    registry log, node images and Docker pull events since SINCE (RFC 3339), into build/fixture/record
#   disjoint        no platform image manifest or config digest is in build/package (CI check), with a control
#   down            targetctl.sh down: the kind cluster and the registry
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
# shellcheck source=scripts/checks.sh
source "$(dirname "$0")/checks.sh"

FIX_DIR="$BUILD_DIR/fixture"
SRC="$FIX_DIR/source"
BUNDLE="$FIX_DIR/bootstrap-bundle"
CLUSTER="$FIX_DIR/cluster"
KIND="${KIND:-kind}"
HELM="${HELM:-helm}"
FLUX="${FLUX:-flux}"
KUBECTL="${KUBECTL:-kubectl}"
KIND_CLUSTER="ocm-bootstrap"
REGISTRY_NAME="ocm-bootstrap-registry"
PACKAGE_CTF="$BUILD_DIR/package/ctf"

# tools: the host needs these, at these versions or later (the application pins kind v0.33.0, helm 4.3.3, kubectl 1.37)
tools() {
  require docker "$KIND" "$HELM" "$KUBECTL" jq curl tar
  require_tool_version kind 0.33.0 "$("$KIND" version)"
  require_tool_version helm 4.3.0 "$("$HELM" version --short)"
  require_tool_version kubectl 1.37.0 "$("$KUBECTL" version --client)"
  require_ocm
}

fetch() {
  require git
  [[ "$APPLICATION_SOURCE_REPO" == https://github.com/* ]] || die "source repository must be an https GitHub URL: $APPLICATION_SOURCE_REPO"
  local head=""
  if [[ -d "$SRC/.git" ]]; then head="$(git -C "$SRC" rev-parse HEAD 2>/dev/null || true)"; fi
  if [[ "$head" != "$APPLICATION_SOURCE_COMMIT" ]]; then
    rm -rf "$SRC"
    mkdir -p "$SRC"
    git -C "$SRC" init -q
    git -C "$SRC" fetch -q --depth 1 "$APPLICATION_SOURCE_REPO" "$APPLICATION_SOURCE_COMMIT"
    git -C "$SRC" -c advice.detachedHead=false checkout -q --detach FETCH_HEAD
  fi
  head="$(git -C "$SRC" rev-parse HEAD)"
  [[ "$head" == "$APPLICATION_SOURCE_COMMIT" ]] || die "fetched HEAD $head is not source.commit $APPLICATION_SOURCE_COMMIT"
  [[ -z "$(git -C "$SRC" status --porcelain)" ]] || die "the fetched application tree is not clean"
  [[ -f "$SRC/scripts/sourcectl.sh" && -f "$SRC/scripts/targetctl.sh" ]] || die "the fetched checkout has no sourcectl.sh or targetctl.sh"
  echo "application source at $APPLICATION_SOURCE_COMMIT in $SRC"
}

bundle() {
  tools
  require_tool_version flux 2.10.0 "$("$FLUX" version --client)"
  fetch
  [[ -d "$APP_CTF" ]] || die "application CTF not found: $APP_CTF (run product.sh application first)"
  # The CTF is the verified release. It is verified again with the pinned key before the platform is written from it.
  bash "$PRODUCT_ROOT/scripts/verify-application.sh" "ctf::$APP_CTF" "$FIX_DIR/release" >/dev/null
  env BUILD_DIR="$FIX_DIR" CTF="$APP_CTF" VERIFY_KEY="$APPLICATION_KEY" VERSION="$APPLICATION_VERSION" \
    BOOTSTRAP_BUNDLE_DIR="$BUNDLE" OCM="$OCM" HELM="$HELM" FLUX="$FLUX" \
    bash "$SRC/scripts/sourcectl.sh" bundle </dev/null
  # The site receives the platform only. An empty ctf/ keeps the bundle layout that targetctl.sh checks.
  rm -rf "$BUNDLE/ctf"
  mkdir -p "$BUNDLE/ctf"
}

# _target SUBCOMMAND: the application's targetctl.sh, run against this fixture's cluster
_target() {
  env BUILD_DIR="$FIX_DIR" BOOTSTRAP_BUNDLE_DIR="$BUNDLE" E2E_KUBECONFIG="$CLUSTER/kubeconfig" \
    KIND="$KIND" HELM="$HELM" OCM="$OCM" KIND_CLUSTER="$KIND_CLUSTER" BOOTSTRAP_REGISTRY_NAME="$REGISTRY_NAME" \
    bash "$SRC/scripts/targetctl.sh" "$1" </dev/null
}

# _coredns: a site has no upstream resolver, so CoreDNS drops forward and loop, and logs what it is asked
_coredns() {
  local kc="$CLUSTER/kubeconfig" cf="$FIX_DIR/Corefile"
  "$KUBECTL" --kubeconfig "$kc" -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}' > "$cf"
  awk '
    /^[[:space:]]*forward[[:space:]]/ { print "    log"; skip = ($0 ~ /\{[[:space:]]*$/); next }
    skip { if ($0 ~ /^[[:space:]]*\}[[:space:]]*$/) skip = 0; next }
    /^[[:space:]]*loop[[:space:]]*$/ { next }
    { print }' "$cf" > "$cf.new"
  mv "$cf.new" "$cf"
  "$KUBECTL" --kubeconfig "$kc" -n kube-system create configmap coredns --from-file=Corefile="$cf" \
    --dry-run=client -o yaml | "$KUBECTL" --kubeconfig "$kc" apply -f - >/dev/null
  "$KUBECTL" --kubeconfig "$kc" -n kube-system rollout restart deployment/coredns >/dev/null
  "$KUBECTL" --kubeconfig "$kc" -n kube-system rollout status deployment/coredns --timeout=2m >/dev/null
}

up() {
  tools
  # The bundle is the artifact (or the output of bundle). An artifact has no empty folders, so ctf/ is recreated here.
  [[ -f "$BUNDLE/public.pem" ]] || die "no fixture bundle in $BUNDLE: run bundle, or download the fixture-platform-bundle artifact"
  fetch
  mkdir -p "$BUNDLE/ctf" "$CLUSTER"
  _target cluster
  _target bootstrap
  _coredns
  "$KIND" get kubeconfig --internal --name "$KIND_CLUSTER" > "$CLUSTER/kubeconfig.internal"
  local ip
  ip="$(docker inspect -f '{{with index .NetworkSettings.Networks "kind"}}{{.IPAddress}}{{end}}' "$REGISTRY_NAME")"
  [[ -n "$ip" ]] || die "$REGISTRY_NAME has no address on the kind network"
  printf '%s:5000\n' "$ip" > "$CLUSTER/registry"
  echo "fixture up: platform without application; registry $(cat "$CLUSTER/registry")"
}

# record SINCE: what the target's registry and nodes did since SINCE. Each file is written by a command that must succeed.
record() {
  local since="${1:?usage: fixture.sh record SINCE}" out="$FIX_DIR/record" node
  require docker
  rm -rf "$out"
  mkdir -p "$out"
  docker logs "$REGISTRY_NAME" > "$out/registry.log" 2>&1
  [[ -s "$out/registry.log" ]] || die "the registry log of $REGISTRY_NAME is empty"
  while read -r node; do
    docker exec "$node" crictl images > "$out/images-$node.txt" 2>&1
  done < <(docker ps --filter "label=io.x-k8s.kind.cluster=$KIND_CLUSTER" --format '{{.Names}}' | sort)
  docker events --since "$since" --until "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --filter type=image --filter event=pull \
    > "$out/docker-pulls.txt" 2>&1
  echo "recorded in $out"
}

# disjoint: the package holds no manifest or config of a platform image. Base layers may be shared, so only manifests and
# configs are compared, as the bundle's archives name them. The control: each application image digest of this release is
# named inside the package (the check can see an image the package holds), and at least one comparison was made.
disjoint() {
  local archive tmp f digest compared=0 known=0 bad=0 archives=0
  [[ -d "$PACKAGE_CTF/blobs" ]] || die "no package at $PACKAGE_CTF (run make package first)"
  [[ -f "$BUILD_DIR/check/application.json" ]] || die "no application check record (run make package first)"
  while read -r digest; do
    if grep -rlq "$digest" "$PACKAGE_CTF/blobs"; then known=$((known + 1)); fi
  done < <(jq -r '.component.resources[] | select(.name == "hello-world-image") | .digest.value' "$BUILD_DIR/check/application.json")
  for archive in "$BUNDLE"/images/*.tar; do
    [[ -f "$archive" ]] || die "no image archive in $BUNDLE/images"
    archives=$((archives + 1))
    tmp="$(mktemp -d "$BUILD_DIR/disjoint.XXXXXX")"
    tar -xf "$archive" -C "$tmp" || die "cannot read $archive"
    for f in "$tmp"/blobs/sha256/*; do
      [[ -f "$f" ]] || continue
      if jq -e '((.mediaType // "") | test("manifest|index")) or has("rootfs")' "$f" >/dev/null 2>&1; then
        compared=$((compared + 1))
        if [[ -e "$PACKAGE_CTF/blobs/sha256.$(sha256 "$f")" ]]; then
          echo "platform image digest sha256:$(sha256 "$f") from $(basename "$archive") is in the package"
          bad=1
        fi
      fi
    done
    rm -rf "$tmp"
  done
  disjoint_ok "$compared" "$known" \
    || die "the disjoint check cannot be trusted: $compared manifests and configs compared, $known application digest(s) found in the package"
  [[ "$bad" -eq 0 ]] || die "the package holds platform image content"
  echo "package holds no platform image manifest or config: $compared manifests and configs from $archives archives; control: $known application digest(s) found"
}

down() {
  require docker "$KIND"
  fetch
  _target down
}

case "${1:-}" in
  tools)    tools ;;
  fetch)    fetch ;;
  bundle)   bundle ;;
  up)       up ;;
  record)   record "${2:-}" ;;
  disjoint) disjoint ;;
  down)     down ;;
  *) die "usage: fixture.sh tools|fetch|bundle|up|record SINCE|disjoint|down" ;;
esac
