#!/usr/bin/env bash
# The pass-or-fail decisions of the Day 1 scripts, as functions over recorded files and values. Each returns 1 when its
# check fails and prints nothing on success (or the reason on stderr); the caller stops with its own message. Sourced by
# day1.sh, environment.sh, isolation.sh, isolated.sh and fixture.sh, and tested by test/run.sh on small fixtures.
# Needs jq for the JSON checks and openssl for trust_key_matches.

# The patterns that must never reach the evidence: key material, kubeconfig credentials, tokens and docker auth
SECRET_PATTERN='PRIVATE KEY|client-key-data|client-certificate-data|certificate-authority-data|token:|"token"|[Bb]earer |[Pp]assword|dockerconfigjson|"auth"|_auth|Authorization:|ghp_|glpat-'

# node_pulled_manifest REGISTRY_LOG DIGEST: the node (containerd) fetched the manifest by its digest. Only containerd's
# access-log lines count. The import is a different client (OCM), so its lines do not show that the node pulled.
node_pulled_manifest() {
  grep -Eq "\"(GET|HEAD) /v2/[^\" ]*/manifests/sha256:$2 HTTP/[0-9.]+\" 200 [0-9]+ \"[^\"]*\" \"containerd/" "$1"
}

# controller_verified LOG: the controller logged a verified signature for the application Component and for the
# hello-world-rgd Resource. Other log lines are not read.
controller_verified() {
  local lines
  lines="$(grep '"msg":"verified signature"' "$1")" || return 1
  grep -q '"Component":{"name":"application"' <<< "$lines" || return 1
  grep -q '"Resource":{"name":"hello-world-rgd"' <<< "$lines"
}

# pod_image PODS_JSON REGISTRY DIGEST: prints the image that a container of the workload runs, from REGISTRY and pinned to
# DIGEST, when that container's imageID reports the same digest. Fails when no container does.
pod_image() {
  local img
  img="$(jq -r --arg r "$2/" --arg d "sha256:$3" \
    '[.items[].spec.containers[].image | select(startswith($r) and endswith("@" + $d))][0] // ""' "$1")" || return 1
  [[ -n "$img" ]] || return 1
  jq -e --arg d "sha256:$3" '[.items[].status.containerStatuses[]?.imageID | select(contains("@" + $d))] | length > 0' \
    "$1" >/dev/null || return 1
  echo "$img"
}

# pods_projection: reads a PodList on stdin and prints the evidence copy: the names, images, phase and container statuses
# that the image check reads, and nothing else (no volumes, no service account tokens)
pods_projection() {
  jq '{items: [.items[] | {metadata: {name: .metadata.name}, spec: {containers: [.spec.containers[] | {name, image}]},
    status: {phase: .status.phase, containerStatuses: [(.status.containerStatuses // [])[] | {name, image, imageID, ready}]}}]}'
}

# product_digest_matches SIGNED EXPECTED: the digest the registry's Product is signed with is the release record's
product_digest_matches() {
  [[ -n "$1" && "$1" == "$2" ]]
}

# trust_key_matches KEY PINNED_SHA256: the DER public key hashes to the pinned publicKeySHA256 (verify-application.sh uses
# the same derivation)
trust_key_matches() {
  local h
  h="$(openssl pkey -pubin -in "$1" -outform DER 2>/dev/null | if command -v sha256sum >/dev/null 2>&1; then sha256sum;
    else shasum -a 256; fi | cut -d' ' -f1)" || return 1
  [[ -n "$h" && "$h" == "$2" ]]
}

# refusal_matches LOG STEP REASON: check-package refused at STEP, and the refusal line carries REASON
refusal_matches() {
  grep -F "check-package: $2 failed:" "$1" | grep -qF "$3"
}

# egress_blocked CURL_RC: a probe of a blocked address times out (curl 28). Any other failure says nothing about the
# block: a name lookup failure (6), a TLS failure (35) or a missing curl (127)
egress_blocked() {
  [[ "$1" -eq 28 ]]
}

# capture_readable PCAP: the capture file has at least its 24-byte global header
capture_readable() {
  [[ -f "$1" && "$(wc -c < "$1" | tr -d ' ')" -ge 24 ]]
}

# no_external_packets TEXT: the Day 1 capture, read as text, has no packet line
no_external_packets() {
  [[ ! -s "$1" ]]
}

# disjoint_ok COMPARED KNOWN: at least one manifest or config was compared (a layout the check cannot read compares
# nothing), and the known application digest is named in the package (the comparison can see an image it should see)
disjoint_ok() {
  [[ "$1" -ge 1 && "$2" -ge 1 ]]
}

# absent_resource_error STDERR_FILE: the API said that the group version or the resource is not served. Any other error
# is a failure, not an absence.
absent_resource_error() {
  grep -qE "the server doesn't have a resource type|could not find the requested resource|NotFound" "$1"
}

# scan_dir DIR: DIR exists, holds a file, and no file in it holds secret material (SECRET_PATTERN)
scan_dir() {
  local hits rc=0
  [[ -d "$1" ]] || { echo "no evidence folder to scan: $1" >&2; return 1; }
  [[ -n "$(find "$1" -type f -print -quit)" ]] || { echo "the evidence folder is empty: $1" >&2; return 1; }
  hits="$(grep -rlE "$SECRET_PATTERN" "$1")" || rc=$?
  [[ "$rc" -ne 2 ]] || { echo "cannot read $1" >&2; return 1; }
  if [[ -n "$hits" ]]; then
    echo "secret material in the evidence: $hits" >&2
    return 1
  fi
}
