# Product

The Product is an independently versioned OCM component. It references one released application by name, version and normalised digest, and it carries one resource: the target environment capability contract. It is signed with the Product's own key and packaged as one directory, `build/package/ctf`, that can cross an air gap.

## Versions

- The Product version is `product/VERSION` (`1.0.0`). Development builds add `-dev`. A release tag must equal `product/VERSION`. A release is cut and published by `.github/workflows/release.yaml`, and [docs/releases.md](releases.md) says how to cut it and how to verify it.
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
| `make bundle` | Online, devcontainer. Fetches the fixture bundle with flux 2.10.0 or later. Not the Product. | Yes |
| `make fixture` | Host, Linux only. Test setup: checks the tools' minimum versions, fetches the application at `source.commit`, and brings up a kind target with no application from the bundle that `make bundle` made. Not the Product (see `docs/day1.md` for Docker Desktop). | Yes |
| `make day1` | Host. Day 1 in the tools image on the kind network: verify, import, deploy, accept, then the node pull check and the evidence scan. See `docs/day1.md`. | No (kind network) |
| `make day1-negative` | Host. A control, then four tampered packages, each refused at verify with its own reason, and the target left clean. | No (kind network) |
| `make day1-wrongkey` | Host. The wrong-key experiment on a fresh target: the Component must not become ready. | No (kind network) |
| `make down` | Host. Deletes the fixture's kind cluster and registry. | No |

The `package`, `lint test` and `sign` targets run on the host or in the devcontainer. The `fixture`, `day1`, `day1-negative`, `day1-wrongkey` and `down` targets are host commands that need a kind cluster and Docker. Only CI runs the egress block (`scripts/isolation.sh`), and only on its Linux runner. `docs/day1.md` has the full split.

The Product has no checkout of the application repository and runs none of its code. Its own scripts, its own verification and its own devcontainer (`.devcontainer/`) are the only tooling. Test T10 fails if any script, workflow, Makefile target or devcontainer file refers to an application checkout or to its scripts, except `scripts/fixture.sh` and the fixture steps of `.github/workflows/e2e.yaml`.

### Inputs from outside the package

The gate reads two values that the package does not supply, and the target takes both from the release, not from the package:

- `PRODUCT_VERSION`: the version the target expects. The gate has no default: it fails when the value is unset or empty. A target takes it from the release tag. `product.sh` defaults it to `product/VERSION` with `-dev`, and `product.sh package` passes it to the gate, so a release package must be gated with `PRODUCT_VERSION` set to its release version.
- `PRODUCT_DIGEST`: the digest of the signed Product that the release record holds. It is required unless `PRODUCT_VERSION` is a dev build, which is exactly `X.Y.Z-dev`. A target takes it from the release record published next to the package, never from the package itself. Without it, a package signed by the same key with the same version but different content would pass.
- `PRODUCT_KEY`: the public key of the Product signature. The package does not carry it. A release is verified with `trust/product-release-key.pem`, the committed release key, which the release workflow checks against its signing secret before it publishes anything. A development build is signed with a throwaway key that `make sign` makes under `build/keys`.

## Target environment capability contract

`product/capability-contract.json` is the contract the Product needs from the target. It has two parts:

- `layers`: facts that the target provides, each with a `version` and `versionSource: "declared"`. A declared version is a name the Product gives to a set of facts. Nothing is released under it. Infrastructure holds the node architectures. Platform holds Kubernetes, the local registry, the controllers (OCM controller, kro, Flux), the kinds they serve and the RBAC rule that lets the OCM controller read ResourceGraphDefinitions. Article 8 gives a controller as an example of the Platform Layer, but does not assign Kubernetes or the registry. That part of the split is this Product's decision (see the map below).
- `dependencies`: each application dependency. `resolution: "package"` names a resource of the application. `resolution: "capability"` names a fact of a layer. The dependencies cover the five application resources, the two node architectures, Kubernetes, the registry, the three controllers, each kind the application uses (`delivery.ocm.software` Repository, Component, Resource and NamespacedDeployer; kro's ResourceGraphDefinition; Flux's OCIRepository and Kustomization) and the RGD reader RBAC. `make build` fails on any dependency that does not resolve.

Test T2 checks the served kinds against the published application resources of the verified release: the delivery kinds in `hello-world-deploy`, and the kro and Flux kinds that `hello-world-rgd` uses. The other platform facts (the controller chart, kro, Flux and Kubernetes versions, the registry API and the RGD reader RBAC rule) are declared. The release does not carry them, so T2 checks only their form. The live facts are checked against the running platform (see Live checks).

## Article 8 map

This section maps the concepts of Article 8 of the Edge Appliance series ([evolving the Edge Appliance model](https://lmilbaum.substack.com/p/evolving-the-edge-appliance-model)) to the parts of this repository that implement them. Quoted text is the article's own. Text marked as a paraphrase is a paraphrase of the article, not a quotation. Anything not in the article is marked as this Product's decision.

| Article 8 concept | What implements it here | Status |
|---|---|---|
| Layer, Layer Version | The article names three layers, Infrastructure, Platform and Application. The application's Layer Version is `0.1.0`, released and verified (`product/application-release.json`). The Infrastructure and Platform Layer Versions are `1.0.0`, marked `declared` in the contract: names for facts that nothing releases. | Application: implemented. Infrastructure and Platform: declared only |
| Product Version | `github.com/lioramilbaum/product` `1.0.0` (`product/VERSION`), which composes application Layer Version `0.1.0`. The article gives the example "Product Version 7.2, which includes Application Layer Version 7.2". | Implemented |
| Product Package | `build/package/ctf` from `product.sh package`. It carries the Product and its application Layer Package. | Implemented |
| Layer Package and Layer Payload | The application component inside the package. Its image and deployment manifests are local blobs of its Layer Payload. The article says "The Application Layer Package carries the image and its expected digest." The Product's own payload is the `capability-contract` resource. | Implemented |
| Product Package Transfer | `scripts/day1.sh import` copies the verified package reference into the target registry with a recursive transfer, which checks each reference digest before upload. The article says "transferring the Product Package does not automatically make those artifacts available for deployment", so the import is verified separately: both registry copies are verified and every resource must be local or on the target registry. | Implemented |
| Product Package Import | The article says the import "makes the artifacts contained in its Layer Payloads available" through the Edge Appliance's Artifact Stores. Here the Artifact Store is the target's local registry, reached over plain HTTP. The import keeps the bytes (no rewrite), so the digests the Product signs are the digests the registry holds. | Implemented |
| Artifact Identity | The reference to the application is by digest (`componentReferences[].digest`), signed in the Product. The article says identity "ties the image selected for release to a specific manifest digest." The gate checks the reference against `APPLICATION_DIGEST`, and each LocalBlob against its signed digest (step 4). On the target, the workload runs `<registry>/ocm/...@sha256:<signed digest for the node architecture>`, and `accept` checks the pod's image and image ID against it, and `component/application` `status.component.digest` against the application digest. | Implemented |
| Artifact Integrity | The gate checks that every reached blob matches its digest (step 7), that `capability-contract` matches its signed digest (step 6), and that the application in the package passes the application verification (step 5). The article says integrity "is not the same as Product trust". | Implemented |
| Artifact Access | The gate requires every resource to be a `LocalBlob` with exactly the keys OCM writes, with no `globalAccess` (step 4). The access of a resource is not signed, so this check is the only protection against it. The application's `sources[].access` has exactly the keys `type`, `repoUrl` and `commit` (step 4). It names GitHub; it is recorded and never fetched. On the target, `import` requires every resource of the imported components to be a local blob or to live on the target registry. | Implemented. Target access: checked live |
| Dependency resolution | The article says "Each Layer owns the declaration of the dependencies", and that the evaluation "must account for transitive dependencies". Here the application declares none; the Product records them in `capability-contract.json`, and `make build` checks them. See the limit below. | Package dependencies: implemented. Capability dependencies: declared, checked on the target |
| Completeness | The article says "If a required dependency is missing, unresolved, incompatible, or inaccessible, the delivery cannot be accepted as complete." The build fails on an unresolved dependency (T9). The gate fails on a missing or external blob (T5, T6, T7, T8). On the target, `verify` checks each contract fact against the live platform, and `accept` checks the workload and the component status. The article also says completeness does not show that the Application Layer is operationally healthy, so `accept` reads the pod state and does not define health. | Package and live: implemented |
| Target Environment | The Day 1 target: a kind cluster with the platform already running and no application. `make fixture` builds it from the application's own scripts, and it is test setup. Day 1 runs only against the target: it reads the platform and writes to the target registry and the cluster. | Implemented; the fixture is test setup |
| Target Environment Capability Contract | `product/capability-contract.json`, signed as the resource `capability-contract`. The article says the contract "defines which capabilities the Product can rely on, including the relevant compatibility requirements." The article does not say who declares or validates it. Here the Product declares it. `verify` validates every fact against the live platform (see "Live checks" below). Only the layer versions are `declared`; a fact the platform does not report fails `verify`. | Declared and signed. Validated live |
| Trust, as a separate decision | The article says "Delivering an artifact does not establish that it should be trusted or accepted for deployment." Acceptance is "a separate Product policy decision". Here the gate accepts only a package signed by the key the caller supplies as `PRODUCT_KEY`, and `PRODUCT_DIGEST` pins a release. The Product's release key is `trust/product-release-key.pem`, committed with the release. The acceptance policy beyond that check is not implemented. | Signature check: implemented. Release key: committed with the release. Policy: not implemented |
| Lifecycle | The article says "Making Application Layer artifacts available within the Target Environment is not the same as successfully deploying and operating the Application Layer." Here `import` makes the artifacts available, and `deploy` and `accept` are separate steps that each check what they rely on. | Implemented |
| Readiness | The article says "Each Layer owns how its operations are carried out and how it determines operational readiness." The article defines no readiness criteria, and this Product defines none. `deploy` waits for the application's own conditions (Repository, Component, Resource, NamespacedDeployer ready; the ResourceGraphDefinition active; the instance active; the pod answering). Each condition is the application's, read by the Product. | Read from the application |
| Connected Environment | The build and signing side: this repository's CI and the build directory. | Implemented |
| Tag and digest | The article says "The same tag can point to different manifests in different registries." The Product refers to the application by digest, and the registry copy keeps the bytes, so the digest is the same on the target. The article's "explicit, traceable transformation" is not used. The workload image is pinned by digest. | Implemented |

### Layer ownership and the platform decision

The article names the Infrastructure, Platform and Application Layers. It says that the Application Layer requires "A container image containing the application.", "Deployment manifests describing the required Kubernetes resources." and "A Kubernetes controller that supports a particular custom resource API." It places a controller in the Platform Layer as an example: the controller "may already be installed as part of the Platform Layer". It does not assign Kubernetes itself or the container registry to any layer.

This Product decides: **Platform** holds Kubernetes, the local registry, and the controllers with their served kinds and RBAC. **Infrastructure** holds the nodes and their architectures. This is a decision of this Product, not of the article. The article describes the import of a container image from the Application Layer Payload into the Edge Appliance's internal container registry. That describes the import, not the owner of the registry.

### The article's dependency resolutions

Article 8 gives three ways to resolve a dependency (paraphrased): the artifact is included in the Product Package as part of a Layer Payload; it is satisfied by another selected Layer Version; or the validated Target Environment Capability Contract explicitly guarantees it. The article requires that a dependency "ultimately resolve to an available artifact or a validated environment capability".

Here, the first way is used for the five application resources. The second is not used: the Product selects one released layer, the application, so there is no other selected Layer Version. Infrastructure and Platform are pre-existing, and the contract guarantees them, which is the third way. The gate does not check the contract against a live target; the day1 steps do.

### A limit of this Product

The article has each Layer declare its own dependencies: "Each Layer owns the declaration of the dependencies." Here the Product records the application's dependencies in its contract, because this repository does not own the application's declarations. The application should declare them itself. Until it does, the Product's record is the only declaration of those dependencies.

## Stand-alone design

The Product consumes an independently released application. The application's release is the only input from its repository: the component in the OCI repository, its pinned digest, its committed public key and `product/application-release.json`. The Product has no checkout of the application repository and no shared scripts. Its helpers (`scripts/lib.sh`), its verification (`scripts/verify-application.sh`), its uploaders (`product/uploaders.ocmconfig`), its resolver and key handling, and its devcontainer are its own. Some code is duplicated from the application. That is accepted, so that each repository is released and verified on its own.

The air-gapped target receives the package and, separately from it, the release record and the public keys. Nothing from the application's source reaches it.

### The delivery boundary

Everything that represents the Product's delivery uses only this repository, the package, the release record and the public keys: `scripts/day1.sh`, `scripts/environment.sh`, `scripts/isolated.sh`, `scripts/isolation.sh`, `tools/Dockerfile` and the Day 1 container. Day 1 has its own deploy logic (`_derive` and `deploy` in `day1.sh`) and does not run the application's `controller.sh`. The application's signed deploy and instance resources are the only application content it uses, and they come from the verified registry copy.

`scripts/fixture.sh` is the one exception. It simulates the platform that already exists at the site, so it fetches the application repository over https at `source.commit` from `product/application-release.json`, verifies the commit and a clean tree, and keeps the checkout in `build/fixture/source`. It then runs the application's `sourcectl.sh bundle` and `targetctl.sh` to build that platform. It is not part of the Product, and nothing from that checkout reaches the package or the Day 1 container. The Day 1 container mounts `scripts/`, `product/` and `trust/` only, so `build/fixture/source` is not visible to it (test T14).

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

## Live checks

`scripts/environment.sh observe` reads the live platform, and `check` compares each fact of the contract with it. Only the layer versions are declared: the Product names them and the platform does not report them, so the check does not count them. Every other fact must be reported, and a fact the platform does not report fails the check.

| Contract fact | How it is observed | Rule |
|---|---|---|
| `nodeArchitectures` | node `status.nodeInfo.architecture` | every node's architecture is in the contract's list, and there is at least one node |
| `kubernetes` | `kubectl version` server version | equal |
| `registryAPI` | `Docker-Distribution-Api-Version` header of the target registry's `/v2/` | equal (`registry/2.0` is `v2`) |
| `ocmControllerChart` | the deployed Helm release Secret of the OCM controller | equal to the chart version |
| `kro` | the deployed Helm release Secret of kro | equal, with the contract's `v` prefix |
| `flux` | the `app.kubernetes.io/version` label of `source-controller` | equal |
| `servedKinds` | `kubectl get --raw /apis/<group>/<version>` for each kind | every declared kind is served |
| `rgdReaderRBAC` | `kubectl auth can-i` for the controller's service account | every declared verb is allowed |
| layer `version` | none: the Product declares it | `declared` |

`verify` runs the check before anything is imported. The contract's layer versions are `declared` and are never shown as passed. `accept` runs `compare` against the baseline, so the Helm revisions, node and platform UIDs and platform images must be unchanged after the deployment (test T12).

## Trust and its limits

- `ocm verify` on the Product checks only the Product. It does not check the referenced application, so the gate does (step 5).
- `access` is not signed, so a resource can point outside the package without breaking a signature. Step 4 refuses any access that is not a `LocalBlob` with the expected keys.
- Component manifests and configs are not signed. Step 4 checks their layers and config content against what the signed descriptor names.
- The application's public key is `trust/application-release-key.pem`, committed. It is the key of the application release, and a copy of the release asset. Its DER SHA-256 must equal `publicKeySHA256` in `product/application-release.json`, which is checked before any signature is verified. A different key stops the verification there.
- The Product's release key is `trust/product-release-key.pem`, committed. Its DER SHA-256 is `publicKeySHA256` in each release's `release.json`. A tampered package is never signed with it: `test/tamper.sh` signs each tampered Product with a throwaway key of its own.
- Limits of this demo: one owner controls both repositories, both keys and CI. The application key was published by the same workflow as the component. Keys have no rotation, expiry or revocation. Pull requests use a throwaway Product key, which `make sign` prints a warning about, and which it refuses for a release version. The limits of the release itself are in [docs/releases.md](releases.md).

## Moving to a new application release

1. Check the new release with its public key and its Sigstore signature, from the release assets.
2. Replace `product/application-release.json` and `trust/application-release-key.pem` with the new release's assets.
3. Update the declared platform facts in the contract if the new release needs them. T2 fails if the served kinds differ from the release's published resources.
4. Bump `product/VERSION` if the Product changes. Run `make application build sign package` and `make lint test`.
