# Releases

A release is a signed version of the Product, published as a GitHub release of `lioramilbaum/product` under the tag `v<version>`. The release workflow (`.github/workflows/release.yaml`) cuts it. The release is built by the same end-to-end run that tests every change (`.github/workflows/e2e.yaml`), so the package that the release publishes is the package that passed E2E.

Releases are immutable: an existing release is never changed or overwritten. A fix is a new version.

## Prerequisites

- The repository secret `OCM_SIGNING_KEY` is the private key whose public half is `trust/product-release-key.pem`. The release check compares the two before anything is built.
- `trust/product-release-key.pem` is committed on `main`: an RSA public key of at least 3072 bits, with no private material.
- Immutable releases are turned on for `lioramilbaum/product` in the repository settings. The workflow cannot check this setting, so the owner must confirm it before the first tag.
- The secret is a repository secret, not an environment secret. Anyone with write access can read it by adding a workflow to a branch. Today only the owner has write access. Before you give anyone else write access, move the secret to a protected environment.

## Cut a release

1. Merge a change that sets `product/VERSION` to the release version (`X.Y.Z`, never `-dev`) on `main`.
2. Rehearse on `main`: in Actions, run **Release** with **Run workflow** on `main`. A rehearsal runs the same checks as a release, except the tag checks, and it publishes nothing. Its assembled assets are the workflow artifact `release-assets`, kept for 7 days. They carry a real release signature, so treat them as release output: do not share them.
3. Tag the commit on `main` and push the tag to the upstream repository, not to a fork:

   ```sh
   git tag v1.0.0 <commit on main>
   git push upstream v1.0.0
   ```

The push of the tag starts the release run. Its first job (`check`) stops the run unless all of these hold:

| Check | Stops with |
|---|---|
| The run is a push of a `v<VERSION>` tag, or a manual run from `main` (a rehearsal) | `a release is a push of its tag` or `a rehearsal is a manual run from main` |
| The tag is exactly `v` plus `product/VERSION` | `tag ... does not match product/VERSION` |
| The tagged commit is on `main` | `the tagged commit ... is not on main` |
| The secret `OCM_SIGNING_KEY` is set | `OCM_SIGNING_KEY secret is not set` |
| The secret's public key equals `trust/product-release-key.pem` (DER) | `OCM_SIGNING_KEY does not match trust/product-release-key.pem` |
| GitHub answers `release not found` (exit 1) for the tag | `release ... already exists`, or `cannot check for release ...` for any other answer |

Then the run builds and signs the package with the release key, removes the key, tests the package and the tampered packages, assembles the assets and checks the package again with the committed key and the recorded digest. Only the last job, `publish`, can write to the repository, and only for a tag push. It checks, just before the release is created, that the remote tag still names the commit this run was built from (peeled through an annotated tag), then creates the release with every asset in one call (`gh release create --verify-tag`).

### What a rehearsal cannot cover

A rehearsal from `main` runs the build, the signing, the tests and the assembly, and the key match. It does not cover:

- the tag checks (the tag is not there), and the tagged commit being on `main`;
- the existing-release check against GitHub for a tag;
- the publish check, the creation of the release, `--verify-tag`, and the `publish` job's token;
- immutability, and the release page the consumer sees.

These are first exercised by the first real tag push. They were run only against a local stand-in for GitHub (see Testing below).

## The assets

| Asset | What it is | How to check it |
|---|---|---|
| `product-<version>-day1.tar` | The package: a tar of `ctf/` alone. It holds the Product and the application it references, every resource as a local blob. | `check-package.sh` on the extracted package (step 5 below) |
| `product-<version>-evidence.tar` | The evidence of the run that built the package: the Day 1 and E2E records. It is not signed. Its `run/trace.json` names the same signed digest as the package, and the release is refused if it does not. | Compare with the run's `product-evidence` artifact if needed |
| `product-release-key.pem` | The public key that signs the Product (a copy of `trust/product-release-key.pem`). | Step 3 below |
| `release.json` | The release facts. Each value is checked below. | Step 6 below |
| `SHA256SUMS` | SHA-256 of every other asset. | Step 1 below |

## Verify a release

Put the release's assets in one folder (`release/`), next to where you run the commands. You need `git`, `jq`, `openssl`, `tar`, `python3`, `bash` 4 or later (macOS ships bash 3.2 as `/bin/bash`, which does not run these scripts; use a newer bash, for example from Homebrew), and OCM CLI 0.24.0 or later. Set `OCM_DISABLE_VERSION_CHECK=1` if the CLI prints a version warning.

The commands below use the release `1.0.0`. Run them in order, from the folder that holds `release/`. Step 2 moves into the checkout (`verify/`), and the later steps run there and read `../release`.

```sh
# 1. The assets are the ones the release published (on macOS: shasum -a 256 -c SHA256SUMS)
(cd release && sha256sum -c SHA256SUMS)

# 2. The checkout is the tag
git clone --branch v1.0.0 https://github.com/lioramilbaum/product.git verify && cd verify

# 3. The key in the release is the committed key at the tag, and its DER SHA-256 is the one release.json names
cmp trust/product-release-key.pem ../release/product-release-key.pem
openssl pkey -pubin -in trust/product-release-key.pem -outform DER | openssl dgst -sha256 | awk '{print $NF}'
jq -r .publicKeySHA256 ../release/release.json

# 4. The package is the tar of ctf/ alone, extracted to its own folder
mkdir -p ../release/package && tar -xf ../release/product-1.0.0-day1.tar -C ../release/package

# 5. The package passes the gate with the committed key and the digest that release.json names
PACKAGE_DIR="$PWD/../release/package" PRODUCT_KEY="$PWD/trust/product-release-key.pem" PRODUCT_VERSION=1.0.0 \
  PRODUCT_DIGEST="$(jq -r .signedDigest.value ../release/release.json)" CHECK_OUT="$PWD/../release/check" \
  bash scripts/check-package.sh

# 6. Every value of release.json is the one the verified Product holds, and the signed commit is the tag's commit
TAG_COMMIT="$(git rev-parse 'v1.0.0^{commit}')"
jq -e --slurpfile r ../release/release.json --arg signed "$(cat ../release/check/product-digest)" --arg tag "$TAG_COMMIT" '
  .component as $c
  | ([$c.componentReferences[] | select(.name == "application")][0]) as $a
  | ([$c.labels[]? | select(.name == "git.lioramilbaum.github.com/commit" and .signing == true) | .value][0] // "") as $commit
  | $r[0].component == $c.name
    and $r[0].version == $c.version
    and $r[0].signedDigest.value == $signed
    and $r[0].sourceCommit == $commit
    and $commit == $tag
    and $r[0].application.name == $a.componentName
    and $r[0].application.version == $a.version
    and $r[0].application.digest == $a.digest.value' ../release/check/product.json
```

Step 6 prints `true` when every check holds. Its values are: `component` and `version` (the Product's name and version), `signedDigest` (the digest step 5 verified), `sourceCommit` (the signed `git.lioramilbaum.github.com/commit` label, which must also be the tag's commit), and `application` (the name, version and digest of the application reference). Step 3 checks `publicKeySHA256`. Step 5 checks the package itself. `release.json` is not signed, so nothing in it counts until step 5 and step 6 agree with the verified package.

Step 5 runs every check of the gate (`scripts/check-package.sh`): only `ctf/` is present, the Product signature verifies with the committed key over the recorded digest, the components are the Product and its one reference, every resource is a local blob, the application verifies against its pinned release, the contract matches its signed digest, and no blob is unreferenced. It writes the verified facts to `CHECK_OUT`. It needs no network.

Each of these is refused, with its own step and reason:

- A changed package: a stray file in `ctf/` fails at step 1; a changed application blob fails at step 5 (`the application in the package does not verify`); a changed Product blob fails at step 2.
- The wrong key: any other public key fails at step 2 (`the Product signature does not verify with PRODUCT_KEY`).
- The wrong digest: a `PRODUCT_DIGEST` that is not the signed digest fails at step 2 (`the signed digest is not PRODUCT_DIGEST`).

## Testing

The commands above were run on a locally built release at `1.0.0`, with a throwaway release key in a copy of the repository, and a local clone in place of the GitHub URL in step 2. The steps were run on macOS and in a Linux container, where `sha256sum` is used in step 1. The release workflow itself has not run on GitHub yet.

## What the signature proves

- The Product's content was signed by the holder of the key whose DER SHA-256 is `publicKeySHA256`: the application reference (name, version and digest), the capability contract and the commit label.
- The package holds exactly that content. Step 4 and step 7 of the gate refuse any other blob or structure.
- The application that the Product references verifies with the committed application key (step 5).

## What it does not prove

- That the build used the source commit. The commit label is signed by the key holder, and the signature does not show how the package was built. The build itself is in the evidence and in the workflow run.
- Who holds the key, or that only one person does. The signature shows one key, not one owner.
- Anything the access fields say. Access is outside the signature. The gate refuses any access that is not a local blob, so a resource cannot point outside the package.
- The evidence archive, the release notes or the GitHub release page. They are not signed.

## Recovery

These steps are not tested on GitHub.

- If the `publish` job fails before the release is created, nothing was published. Re-run the failed job after the cause is fixed.
- If `gh release create` fails part way, a draft release for the tag may remain. Look for a draft release for the tag, delete it, then re-run the failed `publish` job. The job's `publish-check` step stops the re-run if the tag has moved.
- Never move or reuse a tag that has been published. A new release is a new version with a new tag.
- If the tag is wrong, do not fix it in place: tag a new version.

## Demo trust limits

- One owner controls both repositories, both keys (the Product's and the application's) and CI.
- The same workflow publishes the key and the release. Compare the key with the committed key at the tag, as step 3 does, rather than trusting the release page alone.
- Keys have no rotation, expiry or revocation. A compromised key stays valid for every release it signed.
- Immutable releases lock the release's assets. They do not make the key independent of the publisher.
- Pull requests and pushes use a throwaway key. Only a tag push or a rehearsal from `main` signs with the release key, and only the release call passes the secret to the workflow. The secret is a repository secret: a workflow that anyone with write access adds to a branch can read it. Today that is the owner alone.
