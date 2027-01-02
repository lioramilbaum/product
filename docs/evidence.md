# Evidence of a Day 1 run

The CI jobs write their evidence to `build/evidence`. The `day1` job uploads that folder as the artifact `product-evidence`, kept for 90 days. The `wrongkey` job uploads its own folder as `product-wrongkey-evidence`, also for 90 days. The trace of the positive run is also added to the job summary.

Locally, `make day1` writes the positive run under `build/evidence/run`, `make day1-negative` writes under `build/evidence/negative`, and `make day1-wrongkey` writes under `build/evidence/wrongkey`. These are arm64 runs on the developer's machine. They have no egress block, so they carry no `egress/` folder.

Each run owns its folders: a new run removes the old files of the folders it writes before it starts.

## What is in it

Paths are relative to `build/evidence` (CI) or to the local run's folder.

| File | Written by | What it shows |
|---|---|---|
| `run/started-at` | `isolated.sh run` | The UTC time the run began. The registry record starts from it. |
| `run/verify.log`, `run/import.log`, `run/deploy.log`, `run/accept.log` | `isolated.sh run` | Each step's output, including the gate's step-by-step messages. |
| `run/baseline.json`, `run/pre-import.json`, `run/pre-deploy.json`, `run/final.json` | `day1.sh` | The live platform at each step: facts, identity (node and platform UIDs, images, Helm revisions), the application's state, and the registry. |
| `run/contract-check.txt` | `day1.sh verify` | Each fact of `product/capability-contract.json` against the live platform. Each line says `passed`, `failed`, or `declared` (the layer versions only). A `failed` line that says `not reported` is a fact the platform did not provide. |
| `run/import.json` | `day1.sh import` | The verified Product digest and version, and the registry it went to. |
| `run/derived-deploy.yaml`, `run/derived-instance.yaml` | `day1.sh deploy` | The manifests that were applied: exact version, registry, trust and plain-HTTP configuration. |
| `run/deploy.json` | `day1.sh deploy` | The node architecture the instance was deployed for. |
| `run/compare.txt` | `day1.sh accept` | Platform facts and identity compared with the baseline. It holds `platform unchanged: facts and identity equal` when they match. A changed platform fails `accept`, and the diff is in the step's log. |
| `run/pods.json` | `day1.sh accept` | The hello-world pods: images, image IDs and status. The workload image in the trace comes from here. |
| `run/controller.log` | `day1.sh accept` | The whole OCM controller log. The `verified signature` lines for the application Component and the `hello-world-rgd` Resource are required. |
| `run/trace.json`, `run/trace.md` | `day1.sh accept` | Git commit to running workload, with what is signed kept apart from what is only recorded. |
| `run/fixture-record/registry.log` | `fixture.sh record` (host) | The registry's own log. The run requires a containerd `GET` or `HEAD` of the node's manifest digest, with status 200. Lines from OCM alone do not count. |
| `run/fixture-record/images-*.txt` | `fixture.sh record` (host) | The images each node holds (`crictl images`). |
| `run/fixture-record/docker-pulls.txt` | `fixture.sh record` (host) | Docker image pulls on the host during Day 1. The run requires this file to be empty. |
| `negative/control/check.log` | `isolated.sh negative` | The untampered package passing `check-package` in the same run as the refusals. |
| `negative/<case>/verify.log`, `negative/<case>/clean.json`, `negative/<case>/clean.log` | `isolated.sh negative` | Each refusal, with its step and reason, and the observed target after it. |
| `wrongkey/started-at`, `wrongkey/verify.log`, `wrongkey/import.log`, `wrongkey/deploy.log` | `isolated.sh wrongkey` | The steps of the wrong-key run. |
| `wrongkey/component-status.txt` | `isolated.sh wrongkey` | The Component's `Ready` status and message, which must be `False` and name the signature. |
| `egress/canary.txt`, `egress/day1.txt` | `isolation.sh stop` (CI only) | The canary and the Day 1 captures, read as text. `day1.txt` must be empty. |
| `egress/canary.tcpdump.log`, `egress/day1.tcpdump.log`, `egress/egress-bridge.txt` | `isolation.sh stop` (CI only) | tcpdump's own output for each capture, and the bridge the block was on. |
| `record/` | the record step of CI | The same three files as `run/fixture-record`, taken after the run and for the wrong-key run. |
| `SHA256SUMS` | `isolation.sh sums` | SHA-256 of every other file in the folder, with relative paths. It is the last file written. |

The pcap files stay in `build/egress` on the runner. Only the text reads are uploaded.

`trace.json` keeps two groups apart. `signed` holds the values the Product or the application signs: the Product's Git commit label, the Product's signed digest, the application reference and its digest, the application's source commit label, and the digest of each application artifact. `recorded` holds what only the target reports: the import record, the workload image from `pods.json`, the component's status digest, the controller's signature log lines, and whether the platform is unchanged. A recorded value is never presented as signed.

## Not in it

- No kubeconfig. The target's kubeconfig holds a client key, so it stays in `build/fixture/cluster`, which CI does not upload.
- No private key. The Product's throwaway signing key lives only in `build/keys`. Each tampered package is signed with its own throwaway key, made in a temporary folder and removed when `test/tamper.sh` exits. Only the public half is kept, beside the package, as its release record's key. The release key never signs a tampered package. The wrong-key pair is made under `build/day1-negative/wrongkey` and is not uploaded.
- No token and no package contents. The package is its own artifact (`product-package`, one day).
- No fixture bundle. `fixture-platform-bundle` is its own artifact (one day), and it is test setup.

## Checks before upload

`scripts/isolated.sh scan-evidence` scans the whole folder. CI runs it after the record step and before the upload, and runs it even when Day 1 fails. It fails on any file that holds:

- key material: `PRIVATE KEY`;
- kubeconfig credentials: `client-key-data`, `client-certificate-data`, `certificate-authority-data`;
- tokens: `token:`, `"token"`, `Bearer `, `Authorization:`, and the GitHub and GitLab token prefixes `ghp_` and `glpat-`;
- passwords: `password` or `Password`;
- docker auth: `dockerconfigjson`, `"auth"`, `_auth`.

It also fails when the folder does not exist or holds no file, so an empty evidence folder cannot pass. `isolated.sh run` scans its own folder at its end too.

## Checksums

`scripts/isolation.sh sums` writes `SHA256SUMS` over every file in the folder except itself. It runs after the scan, and nothing is written after it. A reader can check each file with `sha256sum -c SHA256SUMS` in the folder.

## Retention

- `product-evidence`: 90 days.
- `product-wrongkey-evidence`: 90 days.
- `product-package`, `product-keys`, `product-negative-packages` and `fixture-platform-bundle`: 1 day. They are rebuilt on each run.

The logs of the runs that an article quotes are kept in [docs/runs](runs/README.md).

## Cleanup and failure

On failure the run still does what it can: CI stops the egress block, records the registry, runs the scan, deletes the fixture target, writes the checksums and uploads the evidence. A missing file means that step did not run, and the checksum list shows what was written.
