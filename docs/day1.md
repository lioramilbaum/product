# Day 1 at an air-gapped target

Day 1 delivers the Product to a target whose platform is already running and has no application. It takes a self-contained package across the air gap, verifies it, imports it into the target's local registry, deploys the application and accepts the result. The steps are `verify`, `import`, `deploy` and `accept`, in that order. Each step re-runs the checks it relies on, and refuses when an earlier step has not run.

## Where each command runs

Day 1 is tested in three places. Each covers a different part of the claim, and none of them is the whole claim.

| Command | Runs on | What it proves |
|---|---|---|
| `make package` | host or devcontainer | The package is self-contained and its signature verifies (offline gate, `check-package.sh`). |
| `make bundle`, `make fixture` | `bundle` in the devcontainer, `fixture` on a Linux host (see Local limits for Docker Desktop) | Brings up the kind target. Not part of the Product. |
| `make day1`, `make day1-negative`, `make day1-wrongkey` | host, with the Day 1 tools image on the kind network | The steps, the refusals and the wrong-key experiment, against the kind target. |
| `make down` | host | Deletes the kind target. |
| `scripts/isolation.sh start`, `canary`, `stop`, `sums` | Linux CI runner only | The egress block and its capture. They use `sudo`, `iptables` and `tcpdump` and change the firewall, so they never run on a developer's machine. |
| The `day1` and `wrongkey` jobs of `.github/workflows/e2e.yaml` | GitHub Actions, Linux amd64 | The whole path, with the egress block, from a clean runner. |

Local runs on a Mac use `arm64` images and nodes only. The CI runner is `amd64`, so the CI evidence and the local evidence cover different architectures. Neither covers the other's.

The host commands need docker, git (for `fixture.sh fetch`), kind 0.33.0, helm 4.3.0, kubectl 1.37.0, OCM CLI 0.24.0 or later, jq, curl and tar. `make bundle` needs flux 2.10.0 or later. `make day1` also needs openssl. `fixture.sh tools` checks the versions first and stops with the version it found. Nothing is installed or upgraded by these commands.

## Inputs

Day 1 reads only these. None of them is the application's source.

| Input | Where it comes from | Mounted as |
|---|---|---|
| The package, `build/package` (`ctf/` only) | `make package` | read-only `/work/package` |
| The release record: `PRODUCT_DIGEST`, `PRODUCT_VERSION`, `product-public-key.pem` | `product.sh package`, its own artifact (`product-keys`) | read-only `/work/release` |
| The application public key, `trust/application-release-key.pem` | the repository | read-only `/work/repo/trust` |
| This repository's scripts and `product/` (the pinned release and the contract) | the repository | read-only `/work/repo/scripts`, `/work/repo/product` |
| The target's kubeconfig file and registry address | the platform (`make fixture`) | the kubeconfig file alone, read-only, at `/work/cluster/kubeconfig`; the registry address is passed as `REGISTRY` |
| Scratch state | `build/day1` | writable `/work/build` |
| Evidence | `build/evidence/run` | writable `/work/evidence` |

`PRODUCT_DIGEST` is the Product's signed digest, from the build side. It never comes from the package. A package that carries its own digest would prove nothing, because a tampered package can carry any digest.

Every run starts from empty state and evidence folders. `isolated.sh run`, `negative` and `wrongkey` remove the folders they own under `build/` before they write, so a second run cannot pass on the first run's files.

## Steps

**verify.** `check-package.sh` runs on the package: the Product signature with the Product public key, the application reference, every resource's access, and the application's own verification with the pinned key. Then the target is observed. It must hold no application and an empty registry. Last, the contract is checked against the live platform (`environment.sh check`). Only the layer versions are declared, and the check does not count them. Every other fact must be observed and must match. A fact the platform does not report fails the check. A check with zero observed facts fails.

**import.** The gate runs again, and the target is observed again. `ocm transfer cv --recursive` then copies the verified reference into `oci::<registry>/ocm`. Recursive transfer checks each reference digest before upload. Both registry copies are then verified: the Product with the Product key and its signed digest equal to `PRODUCT_DIGEST`, and the application with the pinned key and digest, through `verify-application.sh`. Every resource must be a local blob or on the target registry.

**deploy.** The import is verified again, and the target must still have no application. The trust key that the controller will use must hash, as DER, to the pinned `publicKeySHA256`. Only the wrong-key experiment may use another key, and it sets `ALLOW_OTHER_TRUST_KEY=1`. The application's `hello-world-deploy` and `hello-world-instance` resources come from the verified registry copy, and each one's digest is checked. Then `day1.sh` derives two manifests with `kubectl kustomize`:

- The deploy manifest pins the Component to the exact version (`semver: 0.1.0`, not `>=0.1.0`). Its Repository points at the target registry over plain HTTP. Its `ocmConfig` lists the Repository and the ConfigMap `application-trust`, which holds the application public key and a `signing.config.ocm.software` entry. The controller then verifies the application signature in the cluster.
- The instance manifest uses the node's architecture and sets `insecure: true` for the plain-HTTP registry.

Each derived file is checked for those exact lines before it is applied. Then the Repository, Component, Resource and NamespacedDeployer are applied and must become ready, the ResourceGraphDefinition must become active, the instance must become active, and the HTTP response body from the pod must match `Hello, World!` followed by a single newline, exactly as configured in the [pinned application instance](https://github.com/lioramilbaum/application/blob/a3498061435f66afc5943d63d24e0dd5805708a7/k8s/controller/instance.yaml#L10).

**accept.** The platform is observed again. The workload's image is the one a running pod reports. A pod's container must run `<registry>/ocm/...@sha256:<signed digest for the node's architecture>`, and that container's `imageID` must carry the same digest. `day1.sh accept` takes the image from `pods.json` and fails when no pod does. `component/application` must report the application digest in `status.component.digest`. The controller log must hold a `verified signature` line for the application Component and another for the `hello-world-rgd` Resource. Without both lines, `accept` fails. The platform's facts and identity must equal the baseline taken at `verify`. Then `trace.json` and `trace.md` are written.

## Negative cases

`make day1-negative` (`isolated.sh negative`) first runs a control: the untampered package must pass the package gate. Then it takes four tampered packages made with `test/tamper.sh`, and runs `verify` on each. Each must stop at its named step, and its own message must appear in the log. `assert-clean` must then find no application and an empty registry.

| Case | Tamper | Refused at | Reason |
|---|---|---|---|
| bad signature | the Product signature value | step 2 | the signature does not verify with the Product key |
| mismatched reference digest | the reference is changed and the Product is re-signed with a throwaway key, so the signature is valid | step 5 | the reference is not the pinned release |
| missing artifact | the application's `hello-world-rgd` blob is deleted | step 5 | the application in the package does not verify (the log names the `hello-world-rgd` blob that cannot be read) |
| external reference | the image access points at `ghcr.io` | step 4 | resources are not local blobs, before any download |

Every tampered case is signed again with its own throwaway key, made in the package job and removed when `test/tamper.sh` exits. Only the public key and the signed digest are kept, beside the package, as that case's release record. The release key never signs a tampered package, and the private key is never an artifact.

`make day1-negative` needs packages made by `make package` first. Its tampered packages are written under `build/day1-negative/<case>/package`. Each one has a `package.sha256` over its artifact index, its own `PRODUCT_DIGEST` and its own `product-public-key.pem`. `isolated.sh` reuses a tampered package only when that hash matches and its release record is there, and regenerates it otherwise, with no signing key.

## Wrong key: the in-cluster check is active

`make day1-wrongkey` (`isolated.sh wrongkey`) runs on a fresh target, so run `make down` and then `make fixture` first. It makes a key pair that did not sign the application, imports the package, and deploys with that public key. The Component must stay `Ready=False`, and its message must name the signature failure. The controller refuses to apply a version whose signature does not verify. This is the proof that the in-cluster verification is active.

In CI this is the separate `wrongkey` job. It runs after the positive run, on its own fresh target, and shares no state with the `day1` job.

## Isolation

`scripts/isolated.sh` runs each step in the tools image (`tools/Dockerfile`) on the kind network, with `--cap-drop ALL`, `--security-opt no-new-privileges`, `--pull never`, and no Docker socket and no host network. Day 1 can reach the target's API server and registry and nothing else is intended.

`scripts/isolation.sh` adds an egress block on the Linux CI runner, with `iptables` and `tcpdump`. The runner user runs it and calls `sudo` for each command that needs root. Its steps:

- `start` installs `tcpdump` if it is missing. It then probes `https://ghcr.io/v2/` and `https://1.1.1.1` from the kind network. Both must answer before the block, or the block proves nothing. Then it inserts a DROP rule for new connections leaving the kind bridge and starts a canary capture.
- `canary` probes the same two addresses, and both must time out (curl exit 28). A DNS failure (6) or a TLS failure (35) does not count. Then the canary capture must show `1.1.1.1`, which proves the capture sees the traffic. A Day 1 capture then starts.
- `stop` removes the DROP rule, stops the Day 1 capture with SIGTERM, and reads the capture as text. The text must have no packet line.
- `sums` writes `SHA256SUMS` over the evidence folder. It runs last.

What the egress block covers, and what it does not:

- Covered: new connections from the kind bridge to any address outside the kind network are dropped, and every packet on the bridge outside the private ranges is captured. A canary proves the block and the capture work before Day 1 starts.
- Not covered: the Docker daemon runs on the host, outside the bridge. It is audited through `docker events` pull records, not blocked.
- Not covered: fixture steps and the runner agent run outside the block. The fixture is test setup, and it runs before the block starts.
- Not covered: private address ranges are not captured.
- Not covered: IPv6 is captured but not blocked.
- Not covered: lookups are not blocked by name. Name lookups that leave the kind network for a public resolver are dropped by the same rule as other traffic, and they appear in `day1.txt` as packets, so `day1.txt` must stay empty. `ghcr.io` is resolved once, before the block, and the probes pass that address to curl, so a DNS timeout cannot be taken for a blocked connection.
- Not covered: on a Mac, `isolation.sh` does not run at all. The Day 1 steps run there without the egress block.

## Local limits

- On Docker Desktop the Mac host cannot reach the kind network's address, so the target bootstrap (its `curl` to the registry at `172.20.0.3:5000`) hangs when `make fixture` runs on the host. The bootstrap step must run in a container on the host network. This was done with the devcontainer image, as root for the Docker socket, and the build folder was handed back to the user afterwards.
- The kind target is created from the devcontainer with host networking. On Docker Desktop for Mac, that cluster creation has failed at the control-plane taint step with the API server refused. On this Mac the cluster was created from a root container on the bridge network, and the rest of the bootstrap ran in the host-network devcontainer. This is a local workaround, not part of the Product, and CI does not use it.
- A bridge-network container cannot reach the kubeconfig's `127.0.0.1` port. Only the host-network devcontainer can read it. A bridge container must also join `--network kind` to reach the registry.
- A container on the bridge must run as root to use the Docker socket. The `vscode` user gets permission denied.

## Commands

| Command | Where it runs | What it does |
|---|---|---|
| `make bundle` | devcontainer, online | Fetches the fixture bundle with flux 2.10.0 or later into `build/fixture/bootstrap-bundle`. |
| `make fixture` | host, Linux only | Test setup. Checks the tools, fetches the application at `source.commit`, and brings up the kind target with no application from the bundle that `make bundle` made. |
| `make package` | host or devcontainer | Product build, signing and packaging (see `docs/product.md`). |
| `make day1` | host | Builds the tools image (online, before Day 1 starts), then runs Day 1 in it: verify, import, deploy, accept, then the registry and node pull checks, and the evidence scan. |
| `make day1-negative` | host | The control and the four refusals above. |
| `make day1-wrongkey` | host | The wrong-key experiment, on a fresh target. |
| `make down` | host | Deletes the fixture's kind cluster and registry. |

Run them in this order: `make bundle`, `make fixture`, `make day1` (or `make day1-negative` or `make day1-wrongkey`, each on a fresh target), then `make down`.

The fixture is supported on Linux only. On Docker Desktop for Mac it needs several steps (the bootstrap in the devcontainer as root with the host network and the Docker socket, and the kind cluster created on the bridge network), which this repository does not script. The end-to-end run is in CI.

CI runs `isolation.sh start`, `canary` and `stop`, then the record of `fixture.sh record`, `isolated.sh scan-evidence` and `isolation.sh sums`, around `make day1` and the wrong-key run. See `docs/evidence.md` for what is collected.
