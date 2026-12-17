# Product

The Product is an independently versioned OCM component. It references one released application by name, version and normalised digest, and it carries one resource: the target environment capability contract. It is signed with the Product's own key and packaged as one directory, `build/package/ctf`, that can cross an air gap.

## Versions

- The Product version is `product/VERSION` (`1.0.0`). Development builds add `-dev`. A release tag must equal `product/VERSION`.
- The application version and digest are pinned in one place, `product/application-release.json`: the copy of the application's `release.json` for 0.1.0. It also records the signed commit and the SHA-256 of the application's public key.
- The application is consumed only as its published release: the component in its OCI repository, pinned by digest, with the committed key and `product/application-release.json`. The source is pinned by `source.commit` in that file, and the Product never reads it.

## Commands

| Command | What it does | Network |
|---|---|---|
| `make application` | Runs `scripts/verify-application.sh` on `oci::ghcr.io/lioramilbaum/ocm` with the pinned digest and the committed key. The verified facts must equal `product/application-release.json`. Copies the release into `build/application-ctf` with its images as local blobs. | Yes |
| `make build` | Checks that every contract dependency resolves, then adds the Product, unsigned, with the reference digest from the constructor. | No |
| `make sign` | Signs the Product. `SIGNING_KEY` (with `PRODUCT_VERIFY_KEY`) signs with a given key. Without it, `openssl` makes a throwaway pair under `build/keys` and the command prints a warning. A throwaway key is refused for any version that is not `X.Y.Z-dev`. | No |
| `make package` | Recursive transfer into `build/package/ctf`, then `scripts/check-package.sh`. Refuses a `PACKAGE_DIR` outside `build/`. | No |
| `make lint test` | Shell lint and `test/run.sh`. The first test run builds the golden package from GHCR. | Yes, once |

The Product has no checkout of the application repository and runs none of its code. Its own scripts, its own verification and its own devcontainer (`.devcontainer/`) are the only tooling. Test T10 fails if any script, workflow, Makefile target or devcontainer file refers to an application checkout or to its scripts.

### Inputs from outside the package

The gate reads two values that the package does not supply, and the target takes both from the release, not from the package:

- `PRODUCT_VERSION`: the version the target expects. The gate has no default: it fails when the value is unset or empty. A target takes it from the release tag (PR 3). `product.sh` defaults it to `product/VERSION` with `-dev`, and `product.sh package` passes it to the gate, so a release package must be gated with `PRODUCT_VERSION` set to its release version.
- `PRODUCT_DIGEST`: the digest of the signed Product that the release record holds. It is required unless `PRODUCT_VERSION` is a dev build, which is exactly `X.Y.Z-dev`. A target takes it from the release record published next to the package (PR 3), never from the package itself. Without it, a package signed by the same key with the same version but different content would pass.
- `PRODUCT_KEY`: the public key of the Product signature. The caller supplies it. No Product key is committed yet; that comes in PR 3.

## Target environment capability contract

`product/capability-contract.json` is the contract the Product needs from the target. It has two parts:

- `layers`: facts that the target provides, each with a `version` and `versionSource: "declared"`. A declared version is a name the Product gives to a set of facts. Nothing is released under it. Infrastructure holds the node architectures. Platform holds Kubernetes, the local registry, the controllers (OCM controller, kro, Flux), the kinds they serve and the RBAC rule that lets the OCM controller read ResourceGraphDefinitions. Article 8 gives a controller as an example of the Platform Layer, but does not assign Kubernetes or the registry. That part of the split is this Product's decision (see the map below).
- `dependencies`: each application dependency. `resolution: "package"` names a resource of the application. `resolution: "capability"` names a fact of a layer. The dependencies cover the five application resources, the two node architectures, Kubernetes, the registry, the three controllers, each kind the application uses (`delivery.ocm.software` Repository, Component, Resource and NamespacedDeployer; kro's ResourceGraphDefinition; Flux's OCIRepository and Kustomization) and the RGD reader RBAC. `make build` fails on any dependency that does not resolve.

Test T2 checks the served kinds against the published application resources of the verified release: the delivery kinds in `hello-world-deploy`, and the kro and Flux kinds that `hello-world-rgd` uses. The other platform facts (the controller chart, kro, Flux and Kubernetes versions, the registry API and the RGD reader RBAC rule) are declared. The release does not carry them, so T2 checks only their form. They are not checked against a running environment; PR 2 checks the live facts.

## Article 8 map

This section maps the concepts of Article 8 of the Edge Appliance series ([evolving the Edge Appliance model](https://lmilbaum.substack.com/p/evolving-the-edge-appliance-model)) to the parts of this repository that implement them. Quoted text is the article's own. Text marked as a paraphrase is a paraphrase of the article, not a quotation. Anything not in the article is marked as this Product's decision.

| Article 8 concept | What implements it here | Status |
|---|---|---|
| Layer, Layer Version | The article names three layers, Infrastructure, Platform and Application. The application's Layer Version is `0.1.0`, released and verified (`product/application-release.json`). The Infrastructure and Platform Layer Versions are `1.0.0`, marked `declared` in the contract: names for facts that nothing releases. | Application: implemented. Infrastructure and Platform: declared only |
| Product Version | `github.com/lioramilbaum/product` `1.0.0` (`product/VERSION`), which composes application Layer Version `0.1.0`. The article gives the example "Product Version 7.2, which includes Application Layer Version 7.2". | Implemented |
| Product Package | `build/package/ctf` from `product.sh package`. It carries the Product and its application Layer Package. | Implemented (PR 1) |
| Layer Package and Layer Payload | The application component inside the package. Its image and deployment manifests are local blobs of its Layer Payload. The article says "The Application Layer Package carries the image and its expected digest." The Product's own payload is the `capability-contract` resource. | Implemented (PR 1) |
| Product Package Transfer | `product.sh package` runs a recursive transfer into the package. Moving the package across the air gap, and checking the transfer on the target, is PR 2. The article says "transferring the Product Package does not automatically make those artifacts available for deployment". | Packaging: implemented. Transfer to the target: PR 2 |
| Product Package Import | The article describes the import into the Edge Appliance's Artifact Stores. Here the import is a recursive transfer into the local registry, with a plain-HTTP entry. | PR 2 |
| Artifact Identity | The reference to the application is by digest (`componentReferences[].digest`), signed in the Product. The resource digests are signed in the application. The article says identity "ties the image selected for release to a specific manifest digest." The gate checks that the reference equals `APPLICATION_DIGEST`, and checks each LocalBlob's `localReference` against its signed digest (step 4). | Implemented (PR 1). The image digest in the running cluster: PR 2 |
| Artifact Integrity | The gate checks that every reached blob matches its digest (step 7), that `capability-contract` matches its signed digest (step 6), and that the application in the package passes the application verification (step 5). The article says integrity "is not the same as Product trust". | Implemented (PR 1) |
| Artifact Access | The gate requires every resource to be a `LocalBlob` with exactly the keys OCM writes, with no `globalAccess` (step 4). The access of a resource is not signed, so this check is the only protection against it. The application's `sources[].access` has exactly the keys `type`, `repoUrl` and `commit`, and it has no repository contexts (step 4). It names GitHub; it is recorded and never fetched. | Implemented (PR 1). Access on the target: PR 2 |
| Dependency resolution | The article says "Each Layer owns the declaration of the dependencies", and that the evaluation "must account for transitive dependencies". Here the application declares none; the Product records them in `capability-contract.json`, and `make build` checks them. See the limit below. | Package dependencies: implemented. Capability dependencies: declared, checked on the target in PR 2 |
| Completeness | The article says "If a required dependency is missing, unresolved, incompatible, or inaccessible, the delivery cannot be accepted as complete." The build fails on an unresolved dependency (T9). The gate fails on a missing or external blob (T5, T6, T7, T8). The article also says (paraphrased) that completeness does not show that the Application Layer is operationally healthy. | Package side: implemented (PR 1). Live completeness: PR 2 |
| Target Environment | The Day 1 target, a kind cluster with the platform already running, reached over an air gap. | PR 2 |
| Target Environment Capability Contract | `product/capability-contract.json`, signed as the resource `capability-contract`. The article says the contract "defines which capabilities the Product can rely on, including the relevant compatibility requirements." The article does not say who declares or validates it. Here the Product declares it, and the served kinds are checked against the published release (T2). The other platform facts are declared, and T2 checks their form. | Declared and signed (PR 1). Validation against a live environment: PR 2 |
| Trust, as a separate decision | The article says "Delivering an artifact does not establish that it should be trusted or accepted for deployment." Acceptance is "a separate Product policy decision". Here the gate accepts only a package signed by the key the caller supplies as `PRODUCT_KEY`, and `PRODUCT_DIGEST` pins a release. No Product key is committed yet. The acceptance policy itself is not implemented. | Signature check: implemented (PR 1). Release key and policy: PR 3 and not implemented |
| Lifecycle | The article says "Making Application Layer artifacts available within the Target Environment is not the same as successfully deploying and operating the Application Layer." Deploy and accept are the Day 1 steps. | PR 2 |
| Readiness | The article says "Each Layer owns how its operations are carried out and how it determines operational readiness." The article defines no readiness criteria, and this Product defines none. The accept step of PR 2 reads the pod state that the application reports. | Not implemented as a Product concept; PR 2 reads the application's state |
| Connected Environment | The build and signing side: this repository's CI and the build directory. | Implemented (PR 1) |
| Tag and digest | The article says "The same tag can point to different manifests in different registries." Here the Product refers to the application by digest, and the gate reads the content by the OCI digest the verifier reports. The article's "explicit, traceable transformation" of a manifest is not implemented: the import in PR 2 keeps the bytes. | References by digest: implemented. Import without rewrite: PR 2 |

### Layer ownership and the platform decision

The article names the Infrastructure, Platform and Application Layers. It says that the Application Layer requires "A container image containing the application.", "Deployment manifests describing the required Kubernetes resources." and "A Kubernetes controller that supports a particular custom resource API." It places a controller in the Platform Layer as an example: the controller "may already be installed as part of the Platform Layer". It does not assign Kubernetes itself or the container registry to any layer.

This Product decides: **Platform** holds Kubernetes, the local registry, and the controllers with their served kinds and RBAC. **Infrastructure** holds the nodes and their architectures. This is a decision of this Product, not of the article. The article describes the import of a container image from the Application Layer Payload into the Edge Appliance's internal container registry. That describes the import, not the owner of the registry.

### The article's dependency resolutions

Article 8 gives three ways to resolve a dependency (paraphrased): the artifact is included in the Product Package as part of a Layer Payload; it is satisfied by another selected Layer Version; or the validated Target Environment Capability Contract explicitly guarantees it. The article requires that a dependency "ultimately resolve to an available artifact or a validated environment capability".

Here, the first way is used for the five application resources. The second is not used: the Product selects one released layer, the application, so there is no other selected Layer Version. Infrastructure and Platform are pre-existing, and the contract guarantees them, which is the third way. The gate does not check the contract against a live target; PR 2 does.

### A limit of this Product

The article has each Layer declare its own dependencies: "Each Layer owns the declaration of the dependencies." Here the Product records the application's dependencies in its contract, because this repository does not own the application's declarations. The application should declare them itself. Until it does, the Product's record is the only declaration of those dependencies.

## Stand-alone design

The Product consumes an independently released application. The application's release is the only input from its repository: the component in the OCI repository, its pinned digest, its committed public key and `product/application-release.json`. The Product has no checkout of the application repository and no shared scripts. Its helpers (`scripts/lib.sh`), its verification (`scripts/verify-application.sh`), its uploaders (`product/uploaders.ocmconfig`), its resolver and key handling, and its devcontainer are its own. Some code is duplicated from the application. That is accepted, so that each repository is released and verified on its own.

The air-gapped target receives the package and, separately from it, a checkout of this repository with the gate and the public keys. Nothing from the application's source reaches it. PR 2's test cluster setup is the one place that will use the application repository.

## The packaging gate

`scripts/check-package.sh` runs on the package before anything is imported. It runs in this order, and any failure, including an error that no check names, stops it. Each message starts with its step number. Every read of the package is local, and nothing is fetched from outside the package.

1. Layout: the package holds only `ctf/`, with no symlinks, key files or private key material, and the keys are outside it. `ctf/` holds only `artifact-index.json` and `blobs/`, and `blobs/` holds only `sha256.<hex>` regular files. Every entry must be listed and readable.
2. Signature: the Product signature verifies with `PRODUCT_KEY`, covers SHA-256 `jsonNormalisation/v4alpha3`, and matches `PRODUCT_DIGEST` when it is set. `PRODUCT_DIGEST` is required unless `PRODUCT_VERSION` is a dev build (`X.Y.Z-dev`). Later reads use the OCI digest that the verifier reports. Step 1 prints the application pin that the rest of the gate checks.
3. Components: without any resolver, the components are the Product and its one reference. The index holds only the two repositories, and only the two tagged versions.
4. Access and structure: every resource is a `LocalBlob` with exactly the keys `type`, `localReference`, `mediaType` and optionally `referenceName`, and its signed digest equals its `localReference`. The application's `sources[].access` has exactly `type`, `repoUrl` and `commit`, and its `repositoryContexts` is absent or empty. Then the walk. It reads the tagged artifacts, the component manifests and configs, and the image manifests that the application's index wrapper names. It follows only the standard OCI fields: a wrapper's `manifests`, a manifest's `config` and `layers`, and a component config's `componentDescriptorLayer`. It never reads `digest`, `localReference`, annotation or label values as references. The component manifest's layers must be exactly its descriptor and its resources, and its config must hold only `componentDescriptorLayer`. Each entry of the index must be reached.
5. Application: the reference's version and digest equal the pinned release, and the application in the package passes `scripts/verify-application.sh`: the key is the pinned key, the signature covers the pinned digest, the signed commit is the pinned `source.commit`, the verified facts equal `product/application-release.json`, and every resource is downloaded and its digest checked.
6. Contract: `capability-contract` downloads and its bytes match the signed digest.
7. Inventory: the only `ociImage` resources are the two `hello-world-image` variants, and there is no `helmChart`. Every blob the walk reaches is present and matches its digest, and no blob outside the walk is present.

The gate writes `inventory.json`, `product.json`, `application.json`, and the verified release to `CHECK_OUT` (default `build/check`). It needs `BUILD_DIR` and `CHECK_OUT` to be writable; the package itself is never written.

## Trust and its limits

- `ocm verify` on the Product checks only the Product. It does not check the referenced application, so the gate does (step 5).
- `access` is not signed, so a resource can point outside the package without breaking a signature. Step 4 refuses any access that is not a `LocalBlob` with the expected keys.
- Component manifests and configs are not signed. Step 4 checks their layers and config content against what the signed descriptor names.
- The application's public key is `trust/application-release-key.pem`, committed. It is the key of the application release, and a copy of the release asset. Its DER SHA-256 must equal `publicKeySHA256` in `product/application-release.json`, which is checked before any signature is verified. A different key stops the verification there.
- Limits of this demo: one owner controls both repositories, both keys and CI. The application key was published by the same workflow as the component. Keys have no rotation, expiry or revocation. Pull requests use a throwaway Product key, which `make sign` prints a warning about, and which it refuses for a release version.

## Moving to a new application release

1. Check the new release with its public key and its Sigstore signature, from the release assets.
2. Replace `product/application-release.json` and `trust/application-release-key.pem` with the new release's assets.
3. Update the declared platform facts in the contract if the new release needs them. T2 fails if the served kinds differ from the release's published resources.
4. Bump `product/VERSION` if the Product changes. Run `make application build sign package` and `make lint test`.
