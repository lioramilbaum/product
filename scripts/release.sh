#!/usr/bin/env bash
set -euo pipefail
# The decisions of the release workflow (.github/workflows/release.yaml), kept here so that test/run.sh can run them
# without GitHub:
#   release.sh version [VERSION]  the version e2e.yaml builds: an empty VERSION is product/VERSION with -dev (a pull request
#                                 or push); otherwise VERSION must be product/VERSION, which a release passes
#   release.sh check              the first job of a release: stops unless the tag, the commit, the signing key and the
#                                 release are all as a release needs. A release is a push of a v<VERSION> tag; a rehearsal is
#                                 a manual run from main, which skips only the tag checks and publishes nothing.
#   release.sh publish-check      the publish job, just before the release is created: stops unless the remote tag, peeled
#                                 through an annotated tag, is the commit this run was built from.
#   release.sh assemble OUT       checks the package again, with the committed key and the recorded digest, and writes the
#                                 release assets into OUT: the package as a tar of ctf/, the key, release.json, the evidence
#                                 archive and SHA256SUMS. The evidence's trace.json must name the same signed digest.
# check reads RELEASE_REF (github.ref), RELEASE_EVENT (github.event_name), RELEASE_SHA (github.sha), RELEASE_REPO
# (github.repository), OCM_SIGNING_KEY (the secret; it is only read, never printed) and RELEASE_GH (the gh command, default
# gh). publish-check reads RELEASE_TAG (github.ref_name), RELEASE_SHA, RELEASE_REPO and RELEASE_GH.
# assemble reads PACKAGE_DIR (the package), RELEASE_DIR (PRODUCT_DIGEST, PRODUCT_VERSION and product-public-key.pem of the
# run) and EVIDENCE_DIR (the evidence of the run, with run/trace.json). PRODUCT_RELEASE_KEY is the committed public key (a
# test may point it at another key).
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

PRODUCT_RELEASE_KEY="${PRODUCT_RELEASE_KEY:-$PRODUCT_ROOT/trust/product-release-key.pem}"
RELEASE_GH="${RELEASE_GH:-gh}"
RELEASE_COMMIT_LABEL="git.lioramilbaum.github.com/commit"

# release_version: product/VERSION, which must be a release version X.Y.Z. A development build is never a release.
release_version() {
  local v
  v="$(tr -d '[:space:]' < "$PRODUCT_DIR/VERSION")"
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "product/VERSION must be X.Y.Z for a release, found: $v"
  printf '%s\n' "$v"
}

# e2e_version INPUT: the version a run builds. An empty INPUT is the development build of product/VERSION. Any other INPUT
# must be the release version, so a release builds exactly the version it is tagged with.
e2e_version() {
  local release
  release="$(release_version)"
  if [[ -z "$1" ]]; then
    printf '%s-dev\n' "$release"
    return 0
  fi
  [[ "$1" == "$release" ]] || die "version $1 is not product/VERSION ($release)"
  printf '%s\n' "$1"
}

# der_hash_public KEY: the SHA-256 of the DER public key of the PEM public key KEY (the form publicKeySHA256 uses)
der_hash_public() {
  local h
  h="$(openssl pkey -pubin -in "$1" -outform DER 2>/dev/null | openssl dgst -sha256 | awk '{print $NF}')" || true
  [[ "$h" =~ ^[0-9a-f]{64}$ ]] || die "cannot read the public key: $1"
  printf '%s\n' "$h"
}

# secret_der_hash: the SHA-256 of the DER public key of the private key in OCM_SIGNING_KEY. The key is written to a
# private folder for the one call and removed; nothing is printed from it.
secret_der_hash() {
  local dir h=""
  dir="$(mktemp -d)"
  (umask 077 && printf '%s\n' "$OCM_SIGNING_KEY" > "$dir/private.pem")
  h="$(openssl pkey -in "$dir/private.pem" -pubout -outform DER 2>/dev/null | openssl dgst -sha256 | awk '{print $NF}')" || true
  rm -rf "$dir"
  [[ "$h" =~ ^[0-9a-f]{64}$ ]] || die "OCM_SIGNING_KEY is not a readable private key"
  printf '%s\n' "$h"
}

# tag_commit TAG: the commit that TAG names on RELEASE_REPO. An annotated tag is peeled to the commit it points at.
tag_commit() {
  local tag="$1" type sha res n=0
  res="$("$RELEASE_GH" api "repos/$RELEASE_REPO/git/ref/tags/$tag" --jq '.object.type + " " + .object.sha')" \
    || die "cannot read tag $tag on $RELEASE_REPO"
  read -r type sha <<< "$res"
  while [[ "$type" == tag ]]; do
    n=$((n + 1))
    [[ "$n" -le 5 ]] || die "tag $tag chains through more than 5 annotated tags"
    res="$("$RELEASE_GH" api "repos/$RELEASE_REPO/git/tags/$sha" --jq '.object.type + " " + .object.sha')" \
      || die "cannot read annotated tag $tag on $RELEASE_REPO"
    read -r type sha <<< "$res"
  done
  printf '%s\n' "$sha"
}

check() {
  local ref="${RELEASE_REF:?RELEASE_REF (github.ref) must be set}" sha="${RELEASE_SHA:?RELEASE_SHA (github.sha) must be set}"
  local repo="${RELEASE_REPO:?RELEASE_REPO (github.repository) must be set}" event="${RELEASE_EVENT:?RELEASE_EVENT (github.event_name) must be set}"
  local version tag="" out rc=0 secret_hash
  require openssl
  version="$(release_version)"

  # The tag checks. A release is a push of its tag. A rehearsal is a manual run from main and has no tag, so it skips them.
  if [[ "$ref" == refs/tags/v* ]]; then
    [[ "$event" == push ]] || die "a release is a push of its tag; this run is a $event of $ref"
    tag="${ref#refs/tags/}"
    [[ "$tag" == "v$version" ]] || die "tag $tag does not match product/VERSION: a release is tagged v$version"
    git -C "$PRODUCT_ROOT" merge-base --is-ancestor "$sha" refs/remotes/origin/main 2>/dev/null \
      || die "the tagged commit $sha is not on main"
  elif [[ "$ref" == refs/heads/main ]]; then
    [[ "$event" == workflow_dispatch ]] || die "a rehearsal is a manual run from main; this run is a $event of main"
    echo "rehearsal from main: the tag checks are skipped and nothing is published"
  else
    die "a release is a v$version tag, and a rehearsal runs from main; not $ref"
  fi

  # The signing key: the secret must be set, and its public half must be the committed key
  [[ -n "${OCM_SIGNING_KEY:-}" ]] || die "OCM_SIGNING_KEY secret is not set"
  [[ -f "$PRODUCT_RELEASE_KEY" ]] || die "the committed release key is missing: $PRODUCT_RELEASE_KEY"
  secret_hash="$(secret_der_hash)"
  [[ "$secret_hash" == "$(der_hash_public "$PRODUCT_RELEASE_KEY")" ]] \
    || die "OCM_SIGNING_KEY does not match trust/product-release-key.pem"

  # A release is never changed: a release that already exists for the tag stops the run. Only gh's exact "not found" answer
  # (exit 1) lets it go on. Anything else, including a missing gh, stops it.
  if [[ -n "$tag" ]]; then
    out="$("$RELEASE_GH" release view "$tag" --repo "$repo" 2>&1)" || rc=$?
    if [[ "$rc" -eq 0 ]]; then
      die "release $tag already exists: releases are immutable, so it is not changed"
    fi
    [[ "$rc" -eq 1 && "$out" == "release not found" ]] || die "cannot check for release $tag (exit $rc): $out"
    echo "release check passed: $tag, product $version, signed with the committed key"
  else
    echo "rehearsal check passed: product $version, signed with the committed key"
  fi
}

# publish_check: stops unless the remote tag still names the commit this run was built from. A tag moved after the check
# would pair the assets with another commit.
publish_check() {
  local tag="${RELEASE_TAG:?RELEASE_TAG (github.ref_name) must be set}" sha="${RELEASE_SHA:?RELEASE_SHA (github.sha) must be set}"
  local repo="${RELEASE_REPO:?RELEASE_REPO (github.repository) must be set}" remote
  remote="$(tag_commit "$tag")"
  [[ "$remote" == "$sha" ]] || die "tag $tag is at $remote on $repo, not the commit this run was built from ($sha)"
  echo "tag $tag is at $sha: the release is that commit"
}

# _tar_tree SRC PREFIX OUT: a tar of the regular files under SRC, each named PREFIX/<path>. The entries are sorted, and
# their owner, group and times are fixed, so the same files always give the same bytes.
_tar_tree() {
  python3 -I - "$1" "$2" "$3" <<'PY'
import os, sys, tarfile
src, prefix, out = sys.argv[1:4]
files = []
for root, _dirs, names in os.walk(src):
    for name in names:
        path = os.path.join(root, name)
        if os.path.islink(path) or not os.path.isfile(path):
            raise SystemExit("not a regular file: " + path)
        rel = os.path.relpath(path, src).replace(os.sep, "/")
        files.append((prefix + "/" + rel, path))
files.sort()
with tarfile.open(out, "w", format=tarfile.PAX_FORMAT) as tar:
    for arcname, path in files:
        info = tarfile.TarInfo(arcname)
        info.size = os.path.getsize(path)
        info.mode = 0o644
        info.mtime = 0
        info.uid = info.gid = 0
        info.uname = info.gname = ""
        with open(path, "rb") as f:
            tar.addfile(info, f)
PY
}

assemble() {
  local out="${1:?usage: release.sh assemble OUT}" version digest signed source_commit key_hash work name
  local -a assets
  : "${PACKAGE_DIR:?PACKAGE_DIR must be the package}" "${RELEASE_DIR:?RELEASE_DIR must be the release record}" \
    "${EVIDENCE_DIR:?EVIDENCE_DIR must be the evidence of the run}"
  require openssl python3 jq
  version="$(release_version)"
  [[ ! -e "$out" || -z "$(ls -A "$out" 2>/dev/null)" ]] || die "OUT must be empty or new: $out"
  mkdir -p "$out"
  out="$(cd "$out" && pwd)"

  # The release record: the digest and the version it holds, and the key it was signed with, which must be the committed key
  digest="$(tr -d '[:space:]' < "$RELEASE_DIR/PRODUCT_DIGEST")"
  [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || die "PRODUCT_DIGEST in the release record is not a SHA-256 hex digest"
  [[ "$(tr -d '[:space:]' < "$RELEASE_DIR/PRODUCT_VERSION")" == "$version" ]] \
    || die "the release record is not for product $version"
  cmp -s "$RELEASE_DIR/product-public-key.pem" "$PRODUCT_RELEASE_KEY" \
    || die "the release record's public key is not trust/product-release-key.pem"
  key_hash="$(der_hash_public "$PRODUCT_RELEASE_KEY")"

  # The evidence is this run's own: its trace names the same signed Product digest as the package
  traced="$(jq -r '.signed.productComponent.signedDigest // ""' "$EVIDENCE_DIR/run/trace.json" 2>/dev/null || true)"
  [[ "$traced" == "$digest" ]] || die "the evidence's run/trace.json does not name the signed Product digest of this release"

  # The package is checked again, with the committed key and the recorded digest, as the target checks it
  work="$(mktemp -d)"
  PACKAGE_DIR="$PACKAGE_DIR" PRODUCT_KEY="$(abs_path "$PRODUCT_RELEASE_KEY")" PRODUCT_VERSION="$version" \
    PRODUCT_DIGEST="$digest" CHECK_OUT="$work/check" bash "$PRODUCT_ROOT/scripts/check-package.sh" \
    || { rm -rf "$work"; die "the package does not pass check-package.sh"; }
  signed="$(tr -d '[:space:]' < "$work/check/product-digest")"
  [[ "$signed" == "$digest" ]] || die "the signed digest is not the recorded digest"

  # release.json: every value comes from the verified Product or from the release record
  source_commit="$(jq -r --arg n "$RELEASE_COMMIT_LABEL" '[.component.labels[]? | select(.name == $n and .signing == true) | .value][0] // ""' "$work/check/product.json")"
  [[ "$source_commit" =~ ^[0-9a-f]{40}$ ]] || die "the signed commit label is missing or not a commit: '$source_commit'"
  jq -S -n --arg key "$key_hash" --arg signed "$signed" --arg commit "$source_commit" --slurpfile p "$work/check/product.json" '
    $p[0].component as $c
    | {
        component: $c.name,
        version: $c.version,
        signedDigest: {algorithm: "SHA-256", normalisationAlgorithm: "jsonNormalisation/v4alpha3", value: $signed},
        sourceCommit: $commit,
        publicKeySHA256: $key,
        application: ([$c.componentReferences[] | select(.name == "application")][0]
          | {name: .componentName, version: .version, digest: .digest.value})
      }' > "$out/release.json"

  # The assets: the package as a tar of ctf/ only, the key, release.json, the evidence and the checksums
  name="product-$version"
  _tar_tree "$PACKAGE_DIR/ctf" ctf "$out/$name-day1.tar" || { rm -rf "$work"; die "cannot archive the package"; }
  _tar_tree "$EVIDENCE_DIR" evidence "$out/$name-evidence.tar" || { rm -rf "$work"; die "cannot archive the evidence"; }
  cp "$PRODUCT_RELEASE_KEY" "$out/product-release-key.pem"
  assets=("$name-day1.tar" "$name-evidence.tar" product-release-key.pem release.json)
  : > "$out/SHA256SUMS"
  for name in $(printf '%s\n' "${assets[@]}" | LC_ALL=C sort); do
    printf '%s  %s\n' "$(sha256 "$out/$name")" "$name" >> "$out/SHA256SUMS"
  done
  rm -rf "$work"
  echo "assembled $version in $out: $(find "$out" -mindepth 1 -maxdepth 1 -exec basename {} \; | LC_ALL=C sort | tr '\n' ' ')"
}

case "${1:-}" in
  version)       e2e_version "${2:-}" ;;
  check)         check ;;
  publish-check) publish_check ;;
  assemble)      assemble "${2:-}" ;;
  *)             die "usage: release.sh version [VERSION] | check | publish-check | assemble OUT" ;;
esac
