#!/usr/bin/env bash
set -euo pipefail
# The live target, read and compared. It uses kubectl, curl and jq only, so it runs in the tools image on Day 1.
#   observe OUT CONTRACT   writes what the platform reports: facts (for the ones the contract names), identity (node and
#                          platform UIDs, images, Helm revisions) and application state (objects, registry catalog).
#                          A read that fails stops it; only an absent kind (not served yet) counts as an empty list
#   check STATE CONTRACT   compares every observed fact of the contract with STATE. Every fact the contract names must be
#                          reported by the platform. The layer versions are the only declared facts. Exits 1 on any
#                          mismatch or missing fact
#   compare BASE FINAL     facts and identity must be equal: the deployment left the platform unchanged
# Env: KUBECONFIG, REGISTRY (host:port of the target registry).
# shellcheck source=scripts/checks.sh
source "$(dirname "$0")/checks.sh"
KUBECTL="${KUBECTL:-kubectl}"
CURL="${CURL:-curl}"
JQ="${JQ:-jq}"
CONTROLLER_NS="ocm-k8s-toolkit-system"
CONTROLLER_SA="system:serviceaccount:$CONTROLLER_NS:ocm-k8s-toolkit-controller-manager"
PLATFORM_NAMESPACES='["ocm-k8s-toolkit-system","kro-system","flux-system","kube-system"]'
# The facts the contract names that are read from the platform. The layer versions are not among them.
OBSERVED_FACTS=8
ERR_FILE=""

die() {
  echo "ERROR: $*" >&2
  exit 1
}

# _helm_release NAMESPACE NAME: the deployed revision and chart version of a Helm release, read from its release Secret.
# Helm stores the release as base64 text of a gzipped JSON document, and Kubernetes base64-encodes the Secret data.
_helm_release() {
  local data
  data="$("$KUBECTL" -n "$1" get secrets -l "owner=helm,name=$2" -o json \
    | "$JQ" -r '[.items[] | select(.metadata.labels.status == "deployed")] | sort_by(.metadata.labels.version | tonumber) | last | .data.release')"
  # shellcheck disable=SC2016
  base64 -d <<< "$data" | base64 -d | gzip -dc | "$JQ" -c '{revision: .version, chart: .chart.metadata.version}'
}

# _served_resource GROUP/VERSION FIELD VALUE: true when the group version serves a resource whose FIELD (kind or name)
# is VALUE. An absent group version is false; any other error stops, so a wrong kubeconfig is never read as absence.
_served_resource() {
  local body
  if ! body="$("$KUBECTL" get --raw "/apis/$1" 2>"$ERR_FILE")"; then
    absent_resource_error "$ERR_FILE" && return 1
    cat "$ERR_FILE" >&2
    die "cannot read the served resources of $1"
  fi
  # shellcheck disable=SC2016
  "$JQ" -e --arg f "$2" --arg v "$3" '.resources[]? | select(.[$f] == $v)' <<< "$body" >/dev/null
}

# _rbac RULE: RULE is "group/resource:verb,verb". Prints the same rule with only the verbs the controller may use.
# kubectl answers yes or no on stdout (no exits 1). Any other output is an error, not a no.
_rbac() {
  local name="${1%%:*}" verbs="${1#*:}" allowed="" v resource ans
  # kubectl auth can-i takes RESOURCE.GROUP, and the contract names it GROUP/RESOURCE
  resource="${name#*/}.${name%%/*}"
  for v in ${verbs//,/ }; do
    ans="$("$KUBECTL" auth can-i "$v" "$resource" --as="$CONTROLLER_SA" 2>"$ERR_FILE" || true)"
    case "$ans" in
      yes) allowed="${allowed:+$allowed,}$v" ;;
      no) ;;
      *) cat "$ERR_FILE" >&2; die "kubectl auth can-i $v $resource gave no answer" ;;
    esac
  done
  echo "$name:$allowed"
}

# _objects: one line per Repository, Component, Resource, NamespacedDeployer, ResourceGraphDefinition and HelloWorld that
# exists. A kind the API does not serve has no objects; a list that fails stops.
_objects() {
  local pair gv plural
  for pair in delivery.ocm.software/v1alpha1:repositories delivery.ocm.software/v1alpha1:components \
    delivery.ocm.software/v1alpha1:resources delivery.ocm.software/v1alpha1:namespaceddeployers \
    kro.run/v1alpha1:resourcegraphdefinitions kro.run/v1alpha1:helloworlds; do
    gv="${pair%%:*}"
    plural="${pair#*:}"
    _served_resource "$gv" name "$plural" || continue
    if ! "$KUBECTL" get "$plural.${gv%%/*}" -A -o json >"$ERR_FILE.json" 2>"$ERR_FILE"; then
      cat "$ERR_FILE" >&2
      die "cannot list $plural"
    fi
    "$JQ" -r '.items[] | "\(.kind)/\(.metadata.namespace // "")/\(.metadata.name)"' "$ERR_FILE.json"
  done
}

observe() {
  local out="$1" contract="$2" kind gv served="[]" rbac objects kinds
  local version archs uids flux ocm kro regapi deploys catalog hello
  ERR_FILE="$(mktemp)"
  trap 'rm -f "$ERR_FILE" "$ERR_FILE.json"' EXIT
  [[ -s "$contract" ]] || die "no capability contract at $contract (or it is empty)"
  "$JQ" -e '.layers.platform.facts.servedKinds | length > 0' "$contract" >/dev/null \
    || die "the capability contract at $contract names no served kinds"
  version="$("$KUBECTL" version -o json | "$JQ" -r '.serverVersion.gitVersion')"
  archs="$("$KUBECTL" get nodes -o json | "$JQ" -c '[.items[].status.nodeInfo.architecture] | unique')"
  uids="$("$KUBECTL" get nodes -o json | "$JQ" -c '[.items[] | {key: .metadata.name, value: .metadata.uid}] | from_entries')"
  flux="$("$KUBECTL" -n flux-system get deployment source-controller -o json | "$JQ" -r '.metadata.labels["app.kubernetes.io/version"] // ""')"
  ocm="$(_helm_release "$CONTROLLER_NS" ocm-k8s-toolkit)"
  kro="$(_helm_release kro-system kro)"
  regapi="$("$CURL" -sS -o /dev/null -D - --noproxy '*' "http://$REGISTRY/v2/" | tr -d '\r' \
    | awk -F': ' 'tolower($1) == "docker-distribution-api-version" { print $2 }' | sed 's#^registry/2\.0$#v2#')"
  # Each kind the contract names is looked up in its group version; only the kinds served are kept
  kinds="$("$JQ" -r '.layers.platform.facts.servedKinds[]' "$contract")"
  while IFS= read -r kind; do
    [[ -n "$kind" ]] || continue
    gv="${kind% *}"
    # shellcheck disable=SC2016
    if _served_resource "$gv" kind "${kind##* }"; then served="$("$JQ" -c --arg k "$kind" '. + [$k]' <<< "$served")"; fi
  done <<< "$kinds"
  rbac="$(_rbac "$("$JQ" -r '.layers.platform.facts.rgdReaderRBAC' "$contract")")"
  # shellcheck disable=SC2016
  deploys="$("$KUBECTL" get deployments -A -o json | "$JQ" -c --argjson ns "$PLATFORM_NAMESPACES" '
    [.items[] | select(.metadata.namespace as $n | $ns | index($n)) | {key: (.metadata.namespace + "/" + .metadata.name),
      value: {uid: .metadata.uid, images: [.spec.template.spec.containers[].image]}}] | from_entries')"
  # An error body (no repositories array) stops the observation; it is never read as an empty registry
  catalog="$("$CURL" -sSf --noproxy '*' "http://$REGISTRY/v2/_catalog" | "$JQ" -c 'if (.repositories | type) == "array" then .repositories else error("no repositories array") end')" \
    || die "cannot read the registry catalog at $REGISTRY"
  objects="$(_objects | sort | "$JQ" -R . | "$JQ" -sc .)"
  hello=""
  if ! "$KUBECTL" get namespace hello-world -o name >/dev/null 2>"$ERR_FILE"; then
    absent_resource_error "$ERR_FILE" || { cat "$ERR_FILE" >&2; die "cannot read namespace hello-world"; }
  else
    hello="hello-world"
  fi
  [[ -z "$hello" ]] || objects="$("$JQ" -c '. + ["namespace/hello-world"]' <<< "$objects")"
  # shellcheck disable=SC2016
  "$JQ" -n --arg version "$version" --argjson archs "$archs" --argjson uids "$uids" --arg flux "$flux" \
    --argjson ocm "$ocm" --argjson kro "$kro" --arg regapi "$regapi" --argjson served "$served" --arg rbac "$rbac" \
    --argjson deploys "$deploys" --argjson catalog "$catalog" --argjson objects "$objects" '
    {
      facts: {
        kubernetes: $version,
        nodeArchitectures: $archs,
        registryAPI: $regapi,
        ocmControllerChart: ($ocm.chart // ""),
        kro: (if $kro.chart then ($kro.chart | if startswith("v") then . else "v" + . end) else "" end),
        flux: $flux,
        servedKinds: $served,
        rgdReaderRBAC: $rbac
      },
      identity: {
        nodes: $uids,
        platformDeployments: $deploys,
        helmRevisions: {ocmK8sToolkit: $ocm, kro: $kro}
      },
      application: {objects: $objects},
      registry: {repositories: $catalog}
    }' > "$out"
}

# check STATE CONTRACT: one line per fact. The layer versions are the only declared facts; every other fact the contract
# names must be reported by the platform and match it.
check() {
  local state="$1" contract="$2" rows failed=0 name status declared observed passed=0 total=0
  [[ -s "$contract" ]] || die "no capability contract at $contract (or it is empty)"
  rows="$(
    # shellcheck disable=SC2016
    "$JQ" -r --slurpfile s "$state" --slurpfile c "$contract" '
      def row($n; $d; $o; $ok):
        if $o == null or $o == "" or $o == [] then "\($n)\tfailed\t\($d | tojson)\tnot reported"
        elif $ok then "\($n)\tpassed\t\($d | tojson)\t\($o | tojson)"
        else "\($n)\tfailed\t\($d | tojson)\t\($o | tojson)" end;
      $c[0].layers.platform.facts as $p | $s[0].facts as $f |
      row("infrastructure.nodeArchitectures"; $c[0].layers.infrastructure.facts.nodeArchitectures; $f.nodeArchitectures;
          ($f.nodeArchitectures | length) > 0 and all($f.nodeArchitectures[]; . as $a | $c[0].layers.infrastructure.facts.nodeArchitectures | index($a) != null)),
      row("platform.kubernetes"; $p.kubernetes; $f.kubernetes; $f.kubernetes == $p.kubernetes),
      row("platform.registryAPI"; $p.registryAPI; $f.registryAPI; $f.registryAPI == $p.registryAPI),
      row("platform.ocmControllerChart"; $p.ocmControllerChart; $f.ocmControllerChart; $f.ocmControllerChart == $p.ocmControllerChart),
      row("platform.kro"; $p.kro; $f.kro; $f.kro == $p.kro),
      row("platform.flux"; $p.flux; $f.flux; $f.flux == $p.flux),
      row("platform.servedKinds"; $p.servedKinds; $f.servedKinds; all($p.servedKinds[]; . as $k | $f.servedKinds | index($k) != null)),
      row("platform.rgdReaderRBAC"; $p.rgdReaderRBAC; $f.rgdReaderRBAC; $f.rgdReaderRBAC == $p.rgdReaderRBAC),
      ($c[0].layers | to_entries[] | "layers.\(.key).version\tdeclared\t\(.value.version | tojson)\tdeclared by the Product, not observable")
    ' "$contract"
  )"
  while IFS=$'\t' read -r name status declared observed; do
    printf '%-36s %-9s declared=%s observed=%s\n' "$name" "$status" "$declared" "$observed"
    case "$name" in
      layers.*) ;;
      *) total=$((total + 1)); [[ "$status" != passed ]] || passed=$((passed + 1)) ;;
    esac
    [[ "$status" != failed ]] || failed=$((failed + 1))
  done <<< "$rows"
  [[ "$total" -eq "$OBSERVED_FACTS" ]] || die "the contract names $total observed facts, expected $OBSERVED_FACTS"
  [[ "$failed" -eq 0 ]] || die "$failed contract fact(s) do not match the live platform or are not reported"
  echo "contract check: $passed of $total observed facts match the live platform; the layer versions are declared"
}

compare() {
  local base="$1" final="$2"
  # shellcheck disable=SC2016
  if ! "$JQ" -e -n --slurpfile a "$base" --slurpfile b "$final" \
    '$a[0].facts == $b[0].facts and $a[0].identity == $b[0].identity' >/dev/null; then
    diff <("$JQ" -S '{facts, identity}' "$base") <("$JQ" -S '{facts, identity}' "$final") >&2 || true
    die "the platform changed: facts or identity differ between $base and $final"
  fi
  echo "platform unchanged: facts and identity equal"
}

case "${1:-}" in
  observe) observe "${2:?usage: environment.sh observe OUT CONTRACT}" "${3:?usage: environment.sh observe OUT CONTRACT}" ;;
  check)   check "${2:?usage: environment.sh check STATE CONTRACT}" "${3:?usage: environment.sh check STATE CONTRACT}" ;;
  compare) compare "${2:?usage: environment.sh compare BASE FINAL}" "${3:?usage: environment.sh compare BASE FINAL}" ;;
  *) die "usage: environment.sh observe OUT CONTRACT|check STATE CONTRACT|compare BASE FINAL" ;;
esac
