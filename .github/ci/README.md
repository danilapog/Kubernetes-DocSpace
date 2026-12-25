# Chart e2e tests

Workflow: `.github/workflows/chart-e2e.yaml`, runs on GitHub (github.com/ONLYOFFICE/Kubernetes-DocSpace, a mirror of
git.onlyoffice.com/ONLYOFFICE/Kubernetes-DocSpace). Manual trigger only: Actions → Chart e2e → Run workflow.

PRs into `main` from `release/v*` and `hotfix/v*` on Gitea start it automatically: `.gitea/workflows/chart-e2e.yaml`
(`.gitea/scripts/github-e2e.sh`) waits until the PR commit is mirrored, starts the GitHub run on the PR branch at
that commit, follows it and reports back as the Gitea job result and the `chart-e2e / github` commit status with a
link to the run.

| Job | Cluster | What is checked |
|---|---|---|
| `k8s (install)` | kind | clean install, `helm test`, smoke |
| `k8s (upgrade)` | kind | install from the base branch with its own images, create a portal → upgrade to the PR chart, the owner and a file created before the upgrade are still there, `helm test`, smoke |
| `k8s (chaos)` | kind | clean install, `helm test`, smoke, then resilience scenarios (see below) |
| `OpenShift (scc-docspace-components)` | MicroShift (OKD) | install as in `docs/OPENSHIFT.md`, Route, `helm test`, smoke, SCC check |

## What comes from the documentation

- Versions of cert-manager, the RabbitMQ Cluster Operator and the Valkey operator: `docs/DEPENDENCIES.md`.
- Connection parameters: "Parameters for ONLYOFFICE Apps" in `docs/DEPENDENCIES.md`.
- OpenShift: the RabbitMQ override from `docs/DEPENDENCIES.md` and every `--set` of "Example install command" in `docs/OPENSHIFT.md`.
- MySQL, RabbitMQ and Valkey manifests: `tests/smoke/deps`, copies of the documented ones scaled down for one node.

Everything is installed into the namespace `docspace`, the sizes come from `tests/smoke/values/minimal.yaml` (OpenSearch is off).

## Which images are tested

CI does not build images. `appVersion` of `Chart.yaml` (`4.1.0`) selects the version, the newest build `4.1.0.<N>` that exists
for **every** `onlyoffice/apps-*` image is used. Images of Docs, OpenSearch and the MCP server are the ones pinned in the chart.

| source | images |
|---|---|
| `release` | `onlyoffice/apps-*:<tag>` |
| `4testing` | `onlyoffice/4testing-apps-*:<tag>`, private |
| `4testing-latest` (default for PRs into `release/*` and `hotfix/*`) | newest `4testing` build of `appVersion`, falls back to `auto` when it is the default |
| `auto` (default for other PRs) | newest `release` build of `appVersion`, otherwise the newest `4testing` one, otherwise the run fails |

Override in the PR description (re-run the Gitea job after editing it):

```
ci-images-source: 4testing
ci-images-tag: 4.1.0.12938
```

## Chaos scenarios

`chaos/chaos.sh`, runs after `deploy-test.sh` in the `k8s (chaos)` job. Each scenario injects a fault, removes it and requires
the portal to recover **by itself** within `RECOVERY_TIMEOUT`, then repeats a quick smoke subset (login, file round-trip,
conversion, Socket.IO) until it passes, within the same limit. The job summary has a table with the outage and the
recovery times; `works` is the time the portal answers but does not work yet.

| group | scenarios | tool |
|---|---|---|
| services | `router-kill`, `files-kill`, `api-kill`, `studio-kill`, `docservice-kill`, `converter-kill` | kubectl |
| dependencies | `mysql-kill`, `rabbitmq-kill`, `valkey-kill`, `nfs-server-kill` | kubectl |
| network | `net-partition-mysql`, `net-partition-rabbitmq`, `net-delay-mysql` (smoke during the fault) | Chaos Mesh (`chaos/mesh/*.yaml`) |
| everything | `all-kill`: all pods of the namespace, dependencies included | kubectl |

Env: `CHAOS_ONLY` / `CHAOS_SKIP` (regex), `CHAOS_MESH=1`, `FAULT_DURATION`, `RECOVERY_TIMEOUT`,
thresholds (report only when unset): `MAX_DOWNTIME`, `MAX_APPS_LAG`, `MAX_WORKS`.
Add a scenario: a function that injects and removes the fault, plus `run <name> <function> [args]`.

## Setup

- GitHub secrets `DOCKERHUB_USERNAME`, `DOCKERHUB_TOKEN`: read access to the private `4testing` images. Without them only
  public images can be tested.
- GitHub secret `DOCSPACE_LICENSE_B64` (optional): `license.lic` encoded with `base64`. With it the `ENTERPRISE` edition is
  tested, without it `COMMUNITY`, which needs no license.
- Gitea secret `E2E_GITHUB_TOKEN`: GitHub fine-grained token for the mirror repo, "Actions: Read and write", "Contents: Read".
- Gitea variable `E2E_GITHUB_REPO` (optional, default `ONLYOFFICE/Kubernetes-DocSpace`).
