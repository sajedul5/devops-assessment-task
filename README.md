# DevOps Task: build, ship, deploy and monitor a small web service

This repo takes a small Python service all the way to production: a hardened container, CI/CD with security gates, AWS infrastructure in Terraform, Kubernetes with zero-downtime rollouts, a full metrics and logging stack, and a Linux health-check script.

| Step | What | Where |
|---|---|---|
| 1 | FastAPI app, tests, distroless Dockerfile, docker-compose | [`app/`](app), [`docker-compose.yml`](docker-compose.yml) |
| 2 | GitHub Actions: PR gates, multi-arch release, deploy with auto-rollback | [`.github/workflows/`](.github/workflows) |
| 3 | Terraform: EC2 + IAM + CloudWatch Logs, S3 state with locking | [`terraform/`](terraform) |
| 4 | Kubernetes (kind): Deployment, Service, Ingress, HPA, PDB | [`k8s/`](k8s) |
| 5 | Prometheus, Grafana, Loki, Alloy, Node Exporter, cAdvisor | [`monitoring/`](monitoring) |
| 6 | `system_health.sh` + systemd timer / cron | [`scripts/`](scripts) |
| Bonus | SBOM + provenance, Cosign signing, webhook alerts from the health script | release workflow, `system_health.sh` |

---

## Contents

- [Architecture](#architecture)
- [Quick start (local)](#quick-start-local)
- [Step 1: Application & container](#step-1--application--container)
- [Step 2: CI/CD](#step-2--cicd)
- [Step 3: Terraform on AWS](#step-3--terraform-on-aws)
- [Step 4: Kubernetes](#step-4--kubernetes)
- [Step 5: Observability](#step-5--observability)
- [Step 6: Linux automation script](#step-6--linux-automation-script)
- [Design decisions](#design-decisions)
- [Deployment & rollback strategy](#deployment--rollback-strategy)
- [Security considerations](#security-considerations)
- [AWS cost estimate](#aws-cost-estimate)
- [What I would improve with more time](#what-i-would-improve-with-more-time)
- [Use of AI tools](#use-of-ai-tools)

---

## Architecture

### Code to production

```mermaid
flowchart LR
  dev[Developer] -->|branch + PR| gh[(GitHub)]
  subgraph CI["CI (every PR, and again on main)"]
    lint[ruff lint<br/>pytest + coverage]
    infra[hadolint, shellcheck<br/>terraform validate<br/>kubeconform, promtool]
    scan[docker build<br/>smoke test<br/>Trivy: fail on CRITICAL]
  end
  gh --> CI
  CI -->|merge to main| rel[Build linux/amd64 + arm64<br/>GHA layer cache<br/>SBOM + provenance<br/>cosign sign]
  rel -->|tags: 1.2.3, sha-abc1234, latest| ghcr[(GHCR registry)]
  rel --> stg
  subgraph AWS["AWS ap-southeast-1"]
    stg[Staging EC2<br/>t3.micro]
    prod[Production EC2<br/>t3.small]
    cw[(CloudWatch Logs<br/>retention 7 / 30 days)]
  end
  rel -.->|GitHub OIDC -> IAM role<br/>SSM Run Command<br/>deploy-app.sh| stg
  stg -->|smoke test OK + manual approval| prod
  ghcr -->|docker pull| stg & prod
  stg & prod -->|awslogs driver| cw
```

### Kubernetes (local kind cluster)

```mermaid
flowchart LR
  user[curl / browser<br/>devops-task.localhost:8088] --> traefik[Traefik Ingress<br/>NodePort 30080]
  traefik --> svc[Service ClusterIP]
  svc --> p1[Pod 1] & p2[Pod 2]
  cm[ConfigMap] -.env.-> p1 & p2
  sec[Secret<br/>created out-of-band] -.env.-> p1 & p2
  ms[metrics-server] --> hpa[HPA 2-6 pods<br/>CPU 70%] --> dep[Deployment<br/>maxSurge 1, maxUnavailable 0]
  dep --> p1 & p2
  pdb[PDB minAvailable 1] -.-> dep
```

### Observability (docker compose, profile `monitoring`)

```mermaid
flowchart LR
  subgraph host[Docker host]
    app[app :8080<br/>/metrics + JSON logs]
    ne[Node Exporter<br/>host CPU/mem/disk/net]
    ca[cAdvisor<br/>per-container CPU/mem/limits]
    dock[(Docker API<br/>container logs)]
  end
  subgraph obs["internal network 'observability' (no host ports)"]
    prom[Prometheus<br/>15d retention<br/>alert rules]
    alloy[Grafana Alloy<br/>docker discovery<br/>JSON parsing]
    loki[Loki<br/>7d retention]
  end
  prom -->|scrape 15s| app & ne & ca
  dock --> alloy -->|push| loki
  graf[Grafana :3000<br/>datasources + dashboards<br/>provisioned from git] --> prom & loki
  you[You] -->|only exposed port| graf
```

---

## Quick start (local)

**Prerequisites:** Docker with Compose v2 (tested on Docker 29 and Compose 5), `curl`. For the other steps you also need `kind`, `kubectl` and `helm` (Step 4), and `terraform` ≥ 1.10 with the AWS CLI (Step 3).

```bash
git clone https://github.com/sajedul5/devops-assessment-task.git
cd devops-assessment-task
cp .env.example .env            # then set GRAFANA_ADMIN_PASSWORD (required)

# App only, on http://localhost:8080
docker compose up -d --build

# App + full observability stack
docker compose --profile monitoring up -d --build
docker compose --profile monitoring ps
```

| What | URL |
|---|---|
| App | http://localhost:8080/ , `/health`, `/metrics` (change `APP_PORT` in `.env` if 8080 is taken) |
| Grafana | http://localhost:3000 (user/password from `.env`). Open **Dashboards → DevOps Task**: *Application*, *Host (Node Exporter)*, *Containers (cAdvisor)* |

Generate some traffic and an error spike to see the dashboards and alerts work:

```bash
for i in $(seq 300); do curl -s -o /dev/null localhost:8080/; done
for i in $(seq 50);  do curl -s -o /dev/null localhost:8080/simulate/error; done   # CHAOS_ENABLED=true in .env
```

Stop: `docker compose --profile monitoring down` (add `-v` to delete the data volumes).

---

## Step 1: Application & container

**App** ([`app/src/app/main.py`](app/src/app/main.py)): FastAPI on uvicorn.

| Endpoint | Purpose |
|---|---|
| `GET /` | `{"message": "Hello from DevOps Task!", "status": "running", "version": "1.0.0"}` |
| `GET /health` | Liveness/readiness. The app has no dependencies, so "process serves HTTP" is the right signal for both. |
| `GET /metrics` | Prometheus: `http_requests_total{method,path,status}`, `http_request_errors_total{method,path}` (5xx), `http_request_duration_seconds` histogram |
| `GET /simulate/error` | Returns 500, used to demo alerts. Off unless `CHAOS_ENABLED=true`. Needs `X-Api-Key` if `API_KEY` is set. |

- **Config from env only:** `PORT`, `LOG_LEVEL`, `APP_ENV`, `APP_VERSION` (baked in at build), `API_KEY`, `CHAOS_ENABLED`, `SHUTDOWN_TIMEOUT`.
- **Structured logs:** one JSON object per line on stdout (`ts, level, logger, msg, method, path, status, duration_ms`). Uvicorn's own logs use the same formatter. Successful `/health` and `/metrics` calls are not logged, to avoid probe noise.
- **Metric labels use the route template**, not the raw URL. Unknown paths collapse to `path="other"`, so a scanner hitting random URLs cannot blow up Prometheus cardinality. This is covered by a unit test.
- **Graceful shutdown:** the Python process is PID 1 (exec-form `ENTRYPOINT`) and gets SIGTERM directly. Uvicorn then stops accepting connections, drains in-flight requests (up to `SHUTDOWN_TIMEOUT`) and runs the lifespan shutdown hook. You can check it: `docker stop` shows `Shutting down … shutdown complete` and exit code 0.

**Tests:**

```bash
cd app
python3.13 -m venv .venv && . .venv/bin/activate
pip install -r requirements-dev.txt
ruff check . && ruff format --check .
pytest                      # 11 tests, coverage report; fails under 85% (currently 96%)
```

**Dockerfile** ([`app/Dockerfile`](app/Dockerfile)):

- Multi-stage: `python:3.13-slim-trixie` installs the dependencies into a plain folder and pre-compiles bytecode. The final stage is `gcr.io/distroless/python3-debian13:nonroot`. Both are **pinned by digest**.
- **Final image: 128 MB on disk, 26.6 MB compressed** (pulled size). The image has no shell and no package manager. Trivy finds 0 CRITICAL.
- Runs as uid **65532** (non-root), `HEALTHCHECK` uses the Python interpreter (distroless has no curl), OCI labels (`version`, `revision`, `created`, `source`), and a strict allow-list `.dockerignore` (only `src/` and `requirements.txt` go into the build context).
- Layer order: requirements first and code last, so a code change rebuilds only the last layer.

**docker-compose.yml:** the app is on port 8080 with a health check, `restart: unless-stopped`, CPU and memory limits, a read-only root filesystem with a `/tmp` tmpfs, `cap_drop: ALL`, `no-new-privileges`, and log rotation.

---

## Step 2: CI/CD

| Workflow | Trigger | Does |
|---|---|---|
| [`ci.yml`](.github/workflows/ci.yml) | every PR (and called by release) | **app:** ruff lint + format check, pytest, coverage table in the job summary, coverage.xml/junit artifact. **lint-infra:** hadolint, shellcheck (all `*.sh`), `terraform fmt/validate`, kubeconform on the rendered kustomize output, promtool on Prometheus config + rules, `docker compose config`. **image-scan:** build, run a smoke test, Trivy report (HIGH+CRITICAL), then **Trivy gate: exit 1 on any CRITICAL**. |
| [`release.yml`](.github/workflows/release.yml) | push to `main` | Re-runs all of CI → builds **linux/amd64 + linux/arm64** with Buildx + QEMU and **GHA layer cache** → pushes to **GHCR** with tags `<semver>` (from `app/VERSION`), `sha-<7>` and `latest` → SBOM + SLSA provenance attestations → **keyless Cosign signature** → deploys to staging → production (behind approval). |
| [`deploy.yml`](.github/workflows/deploy.yml) | called by release, or run by hand | Assumes the environment's AWS role through **GitHub OIDC** → runs `deploy-app.sh <image>` on the instance through **SSM Run Command** (on-host `/health` check, automatic rollback) → **external smoke test** of `/health` and `/` → if that fails, runs `deploy-app.sh --rollback`. Manual run with `image=rollback` rolls back on demand. |

**Tagging:** `sha-<commit>` is immutable and is what gets deployed. `<semver>` is pushed only by the first build of that version; if it already exists the build warns and does not overwrite it. `latest` is a convenience tag and is never deployed.

**Supply chain:** every third-party action is pinned to a commit SHA. Trivy runs from its digest-pinned image instead of a third-party action. The workflow token defaults to `contents: read` and each job adds only what it needs (`packages: write`, `id-token: write`).

### Required secrets and variables

No long-lived secrets are needed. GHCR uses the built-in `GITHUB_TOKEN`, and AWS uses OIDC.

| Where | Name | Value |
|---|---|---|
| Repo → Settings → Variables | `DEPLOY_ENABLED` | `true` once the EC2 stack exists (until then the release stops after pushing the image) |
| Repo → Variables | `PRODUCTION_ENABLED` | `true` to enable the production job |
| Environment `staging` (and `production`) → Variables | `AWS_REGION` | `ap-southeast-1` |
| | `AWS_DEPLOY_ROLE_ARN` | `terraform output -raw github_deploy_role_arn` |
| | `EC2_INSTANCE_ID` | `terraform output -raw instance_id` |
| | `APP_URL` | `terraform output -raw app_url` |
| Environment `production` → Protection rules | Required reviewers | at least one person must approve before production deploys |

The IAM role trusts only the OIDC subject `repo:sajedul5@54474180/devops-assessment-task@1483066044:environment:<env>`. This is GitHub's *immutable* subject format, which pins the numeric owner and repo IDs. A fork, a job outside the environment, or a deleted-and-recreated repo with the same name cannot assume it.

**Evidence:** [`docs/evidence/`](docs/evidence/README.md) has a successful [release → staging deploy](https://github.com/sajedul5/devops-assessment-task/actions/runs/47278310203), a manual [rollback run](https://github.com/sajedul5/devops-assessment-task/actions/runs/47278536531), an automatic rollback on the real instance, and CloudWatch logs.

---

## Step 3: Terraform on AWS

```
terraform/
├── bootstrap/        # one-time: S3 state bucket (versioned, encrypted, TLS-only) + GitHub OIDC provider
├── versions.tf       # S3 backend with use_lockfile = true (native S3 locking, no DynamoDB)
├── main.tf           # default VPC, security group (80 in, 443 out only), CloudWatch log group with retention
├── iam.tf            # instance role (SSM core + write to its own log group), GitHub deploy role (OIDC)
├── ec2.tf            # AL2023 instance, IMDSv2 only, encrypted gp3, cloud-init user data
├── templates/        # user_data.sh.tftpl, deploy-app.sh (deploy + health check + rollback)
└── envs/             # staging / production .tfvars and .s3.tfbackend
```

- **Security group:** inbound **80/tcp only**. There is **no SSH**; Session Manager is used instead. Outbound is **443 only** (GHCR, dnf repos, SSM and CloudWatch endpoints).
- **IAM, least privilege:** the instance role has `AmazonSSMManagedInstanceCore` plus `logs:CreateLogStream/PutLogEvents` on *its own* log group. No registry permissions are needed because the image is public on GHCR. The GitHub deploy role can only run `ssm:SendCommand` with `AWS-RunShellScript` on *that one instance* and read the result. No static keys exist anywhere.
- **User data** installs Docker, writes `deploy-app.sh`, starts the app (`-p 80:8080`, read-only filesystem, dropped capabilities, memory/CPU limits, **`awslogs` log driver → CloudWatch Logs**), and installs `system_health.sh` with its systemd timer (Step 6).
- **Environments:** the same code is used with `envs/<env>.tfvars` and a separate state key per environment. Staging is a t3.micro with 7-day log retention and DEBUG logs. Production is a t3.small with 30-day log retention.

```bash
# 0) once per account (creates the state bucket and the GitHub OIDC provider)
cd terraform/bootstrap
terraform init && terraform apply            # -var create_github_oidc_provider=false if it already exists
BUCKET=$(terraform output -raw state_bucket)

# 1) an environment
cd ..
terraform init -reconfigure -backend-config=envs/staging.s3.tfbackend -backend-config="bucket=${BUCKET}"
terraform plan  -var-file=envs/staging.tfvars -out=staging.tfplan
terraform apply staging.tfplan
terraform output                              # values for the GitHub environment variables

# 2) clean up
terraform destroy -var-file=envs/staging.tfvars
```

Useful on the instance (Session Manager: `aws ssm start-session --target <instance-id>`): `sudo deploy-app.sh --status`, `sudo deploy-app.sh --rollback`, `systemctl list-timers system-health.timer`, `tail /var/log/system_health/health_log.txt`.

Plan and apply output (staging applied; production planned only): [`docs/evidence/`](docs/evidence/README.md).

---

## Step 4: Kubernetes

Manifests are in [`k8s/`](k8s) as Kustomize (`kubectl apply -k k8s`):

| File | Notes |
|---|---|
| `namespace.yaml` | Pod Security Admission **`restricted`** is enforced, so a pod that is not compliant is rejected |
| `deployment.yaml` | 2 replicas, `RollingUpdate` **maxSurge 1 / maxUnavailable 0**, `minReadySeconds 5`. **startup, readiness and liveness probes** on `/health`, each tuned for its job. Requests 50m/64Mi, limits 250m/128Mi. `preStop` sleep of 5s (a native sleep action, because distroless has no shell) so a pod leaves the Service endpoints before it gets SIGTERM. Topology spread across nodes. |
| `securityContext` | `runAsNonRoot` (uid 65532), **`readOnlyRootFilesystem: true`** (plus an emptyDir `/tmp`), `allowPrivilegeEscalation: false`, drop ALL capabilities, `seccompProfile: RuntimeDefault`, no service-account token |
| `configmap.yaml` / Secret | non-secret config in the ConfigMap. The Secret `devops-task-secrets` (`API_KEY`) is **not in git**; see below |
| `service.yaml`, `ingress.yaml` | ClusterIP + Traefik Ingress at `http://devops-task.localhost:8088` |
| `hpa.yaml` | CPU 70% of the request, 2–6 pods. Scale-up is immediate; scale-down waits 5 minutes to avoid flapping |
| `pdb.yaml` | `minAvailable: 1`, so a node drain never takes both pods |

**Kubernetes secrets:** the Secret is created out-of-band from a generated value, so nothing sensitive is committed:

```bash
kubectl -n devops-task create secret generic devops-task-secrets --from-literal=API_KEY="$(openssl rand -hex 16)"
```

On EKS this would be **External Secrets Operator** syncing from AWS Secrets Manager, authenticated with IRSA / EKS Pod Identity. Sealed Secrets or SOPS would also work if the secret must live in git encrypted.

### Run it

```bash
kind create cluster --config k8s/kind-config.yaml        # 1 control plane + 2 workers, port 8088 mapped
k8s/cluster-addons.sh                                    # Traefik (Ingress) + metrics-server (HPA), pinned charts

docker build -t ghcr.io/sajedul5/devops-assessment-task:1.0.0 --build-arg APP_VERSION=1.0.0 app
docker build -t ghcr.io/sajedul5/devops-assessment-task:1.1.0 --build-arg APP_VERSION=1.1.0 app
kind load docker-image ghcr.io/sajedul5/devops-assessment-task:1.0.0 ghcr.io/sajedul5/devops-assessment-task:1.1.0 --name devops-task
# (or skip build+load and let the nodes pull the public images from GHCR)

kubectl apply -f k8s/namespace.yaml
kubectl -n devops-task create secret generic devops-task-secrets --from-literal=API_KEY="$(openssl rand -hex 16)"
kubectl apply -k k8s
kubectl -n devops-task rollout status deploy/devops-task
curl http://devops-task.localhost:8088/

# port-forward alternative to the Ingress:
kubectl -n devops-task port-forward svc/devops-task 8081:80 && curl localhost:8081/
```

### Zero-downtime rolling update and rollback

[`k8s/rollout-demo.sh`](k8s/rollout-demo.sh) sends a request every ~50 ms through the Ingress while it runs `kubectl set image` and then `kubectl rollout undo`, and counts every non-200 response. Full output: [`docs/k8s-rollout-demo.txt`](docs/k8s-rollout-demo.txt).

```text
$ kubectl -n devops-task set image deploy/devops-task app=ghcr.io/sajedul5/devops-assessment-task:1.1.0
deployment.apps/devops-task image updated
$ kubectl -n devops-task rollout status deploy/devops-task
Waiting for deployment "devops-task" rollout to finish: 1 out of 2 new replicas have been updated...
Waiting for deployment "devops-task" rollout to finish: 1 old replicas are pending termination...
deployment "devops-task" successfully rolled out
--- rolling update to 1.1.0
>>> requests: 264, non-200: 0
$ curl -s http://devops-task.localhost:8088/
{"message":"Hello from DevOps Task!","status":"running","version":"1.1.0"}

$ kubectl -n devops-task rollout history deploy/devops-task
REVISION  CHANGE-CAUSE
1         <none>
2         <none>

$ kubectl -n devops-task rollout undo deploy/devops-task
deployment.apps/devops-task rolled back
$ kubectl -n devops-task rollout status deploy/devops-task
deployment "devops-task" successfully rolled out
--- rollback with rollout undo
>>> requests: 270, non-200: 0
$ curl -s http://devops-task.localhost:8088/
{"message":"Hello from DevOps Task!","status":"running","version":"1.0.0"}

$ kubectl -n devops-task get hpa
NAME          REFERENCE                TARGETS        MINPODS   MAXPODS   REPLICAS
devops-task   Deployment/devops-task   cpu: 20%/70%   2         6         2
```

**534 requests, 0 errors** across both rollouts. Three settings make this work together: `maxUnavailable: 0`, a readiness probe that gates traffic, and a `preStop` delay with graceful SIGTERM handling.

### How this changes on EKS

- **Ingress:** AWS Load Balancer Controller (ALB, ACM TLS certificate, WAF) instead of Traefik on a NodePort, with ExternalDNS for Route 53 records.
- **Secrets:** External Secrets Operator + AWS Secrets Manager (or the Secrets Store CSI driver). Envelope encryption of etcd secrets with KMS.
- **IAM:** IRSA or EKS Pod Identity gives each ServiceAccount its own role. Nodes keep only minimal permissions, and the IMDS hop limit is 1 so pods cannot borrow the node role.
- **Node autoscaling:** Karpenter (or Cluster Autoscaler) so the HPA's extra pods actually get capacity. Nodes spread over 3 AZs, with topology spread on `topology.kubernetes.io/zone`.
- **Delivery:** Argo CD / Flux syncing a Helm chart or Kustomize overlays per environment (GitOps), optionally Argo Rollouts canaries gated on Prometheus error-rate queries.
- **Observability:** kube-prometheus-stack + Loki or Amazon Managed Prometheus/Grafana. ServiceMonitor instead of static scrape configs.
- **Policy:** NetworkPolicies (VPC CNI network policy or Cilium), Kyverno/Gatekeeper to enforce signed images (cosign) and the restricted profile.

---

## Step 5: Observability

Everything is in [`monitoring/`](monitoring) and started by the `monitoring` compose profile. All six images are **pinned**: `prom/prometheus:v3.16.0`, `grafana/grafana:12.4.16`, `grafana/loki:3.7.11`, `grafana/alloy:v1.22.0`, `prom/node-exporter:v1.13.1`, `ghcr.io/google/cadvisor:v0.61.1`.

**Metrics:** Prometheus scrapes `app:8080/metrics`, `node-exporter:9100` and `cadvisor:8080` every 15s. **Retention is 15 days** (`--storage.tsdb.retention.time=15d`), with a 2 GB size cap as a safety net. cAdvisor output is filtered with `metric_relabel_configs` down to the 8 series the dashboards and alerts use.

**Logs:** Alloy discovers every container through the Docker API (`discovery.docker`), tails its logs (`loki.source.docker`) and pushes them to Loki. **Retention is 7 days** (`limits_config.retention_period: 168h`, with the compactor doing the deleting). For containers labelled `logging.format=json` (our app), Alloy parses the JSON:

| Field | Stored as | Why |
|---|---|---|
| `service`, `container` | **label** | bounded by the number of containers; this is how you pick a stream |
| `level` | **label** | only ~5 values, and it is the most common filter (`{service="app", level="error"}`) |
| `path`, `method`, `status` | **structured metadata** | still filterable (`… \| path="/simulate/error"`), but they do **not** create new streams. `path` is the classic cardinality trap, so it is kept out of the index on purpose |
| `duration_ms`, `client_ip`, `ts` | log line only | unbounded; use `\| json` at query time. `ts` becomes the entry timestamp |

**Grafana as code:** datasources ([`provisioning/datasources`](monitoring/grafana/provisioning/datasources/datasources.yml)) and dashboards ([`dashboards/*.json`](monitoring/grafana/dashboards)) are provisioned from files and are not editable in the UI. The admin user and password come from `.env` (Compose refuses to start without `GRAFANA_ADMIN_PASSWORD`). Sign-up and anonymous access are off.

**Exposure:** only Grafana (3000) and the app are published. Prometheus, Loki, Alloy, Node Exporter and cAdvisor are only on the `observability` network, which is `internal: true` (no published ports, no route out).

### Dashboards

**Application:** RED stats, request rate by path/status, latency p50/p95/p99, 5xx rate **with the Loki error log panel right next to it**, and all app logs filterable by level and path.

![Application dashboard](docs/screenshots/dashboard-application.png)

**Host (Node Exporter):** CPU by mode, memory, disk usage per filesystem (80% line), disk I/O, network rx/tx, load.

![Host dashboard](docs/screenshots/dashboard-host.png)

**Containers (cAdvisor):** memory **as a percentage of each container's configured limit** (bar gauge + history), CPU cores, working set, and network per container.

![Containers dashboard](docs/screenshots/dashboard-containers.png)

### Alerts ([`prometheus/alerts.yml`](monitoring/prometheus/alerts.yml))

| Alert | Condition | `for` | Why this threshold |
|---|---|---|---|
| `AppInstanceDown` | `up{job="app"} == 0` | 1m | 4 failed scrapes in a row. One missed scrape is often just a restart or GC; a full minute is real downtime. |
| `AppHighErrorRate` | 5xx / all > **5%** and > 0.1 req/s | 5m | 5% means users notice. The traffic floor stops one failed request at 3 a.m. (1 of 3 = 33%) from paging anyone. 5m filters out a single bad deploy probe. |
| `AppHighLatencyP95` | p95 > **500 ms** | 10m | Normal p95 is a few ms (no I/O). 500 ms means CPU throttling or saturation. Latency is a warning, not a page, so it gets a longer window. |
| `HostDiskUsageHigh` | any real filesystem > **80%** | 10m | Leaves headroom (and time) before 100%, when Docker, logs and Prometheus start failing. Disks fill slowly, so 10m avoids flapping on temp files. |
| `HostHighCpu` | CPU > **90%** | 15m | Short bursts (builds, deploys) are normal. Sustained saturation for 15m is not. |
| `ContainerMemoryNearLimit` | working set > **90% of limit** | 5m | At 100% the kernel OOM-kills the container. 90% gives a warning window, and 5m skips short GC spikes. Only containers that have a limit are checked. |

### Host access for cAdvisor and Node Exporter

| Component | Granted | Why |
|---|---|---|
| Node Exporter | `pid: host`; `/` → `/host` **read-only** with `--path.rootfs=/host` | sees host processes and every host filesystem for disk metrics, without write access |
| cAdvisor | `privileged: true`, `/dev/kmsg` | reads cgroup stats for all containers and kernel OOM events. This is cAdvisor's documented requirement and the biggest privilege in the stack, which is why it is on the internal network only |
| | `/:/rootfs:ro`, `/sys:/sys:ro`, `/var/lib/docker:ro`, `/dev/disk:ro` | filesystem, cgroup and per-container disk usage, all read-only |
| | `/var/run/docker.sock:ro`, `/run/containerd/containerd.sock:ro` | maps cgroup IDs to container names and labels. The socket is narrower than the usual whole `/var/run` mount. `:ro` on a socket does **not** stop API calls, so treat it as root-equivalent. |
| Alloy | `/var/run/docker.sock:ro` | container discovery + log tailing (same caveat) |

### Walkthrough: "An error spike appears on the Application dashboard. How do you find the cause?"

1. **Scope it** on the *Application* dashboard. The **5xx errors by path** panel shows *which route* is failing, and *Request rate by path & status* shows whether it is all traffic or one endpoint, and whether traffic itself jumped. Check *Latency p95/p99* to see if it is slowness (timeouts) or fast failures.
2. **Read the logs at the same moment.** Drag-select the spike: the **App error & warning logs** panel next to it switches to that time range. Expand a line to see `path`, `method` and `status` (structured metadata) and the exception text (`exc`). To dig further, set the *Path* variable or run in Explore: `{service="app", level="error"} | path="/simulate/error" | json`.
3. **Correlate with a change.** Did the `version` in the logs / `/` change at the start of the spike (a deploy)? The **Up** stat and the `AppInstanceDown` alert show restarts or crash loops.
4. **Check resources.** On the *Containers* dashboard, is the app's **memory % of limit** close to 100% (OOM kills) or its CPU pinned at the 0.5-core limit (throttling)? On the *Host* dashboard, check disk full, CPU saturation or memory pressure.
5. **Act.** If it started with a deploy, roll back (`deploy.yml` with `image=rollback`, or `kubectl rollout undo`). If it is resource pressure, raise limits or scale out. Then confirm the error rate goes back to zero and `AppHighErrorRate` resolves.

In the screenshots above the spike is the `/simulate/error` burst, and the logs panel shows those exact requests with `status=500`.

---

## Step 6: Linux automation script

[`scripts/system_health.sh`](scripts/system_health.sh) collects CPU (from `/proc/stat` over 1s), memory (`MemAvailable`-based), disk usage for every real filesystem, load average, and the top 5 processes by memory.

```text
$ ./scripts/system_health.sh --help
Usage: system_health.sh [options]
  --cpu PCT          CPU usage warning threshold      (default: 90)
  --mem PCT          Memory usage warning threshold   (default: 85)
  --disk PCT         Disk usage warning threshold     (default: 80)
  --crit PCT         Any metric at/above this is CRITICAL (default: 95)
  --json             Write the entry as JSON (stdout and log file)
  --log-file PATH    Log file to append to            (default: ./health_log.txt)
  --max-size BYTES   Rotate the log when larger than this (default: 1048576)
  --keep N           Number of rotated logs to keep    (default: 5)
  -q, --quiet        Do not print the report, only warnings
Exit codes: 0 healthy, 1 warning, 2 critical, 3 error.

$ ./scripts/system_health.sh --disk 40        # real run, inside an ubuntu:24.04 container
===== 2026-12-04T05:33:43Z web-1 status=WARNING =====
CPU:    3.4% (10 cores)
Memory: 34.3% (2721 / 7936 MiB)
Load:   0.41 0.58 0.54 (1m 5m 15m)
Disks:
  /etc/hosts                       4% ext4
  /s                              49% fakeowner
Top 5 processes by memory (pid mem% rss_mib command):
  24 0.0 3.3 ps
  7 0.0 3.2 bash
  1 0.0 2.9 bash
  23 0.0 2.1 bash
  26 0.0 1.4 awk
[WARNING] Disk /s usage 49% >= threshold 40%
$ echo $?
1
```

- `set -euo pipefail` and **shellcheck-clean** (checked in CI). Arguments are validated (exit 3 on bad input), and missing `/proc` or tools are detected.
- Each run appends a timestamped entry to `health_log.txt` (text or `--json`, one JSON object per line). **Size-based rotation** keeps `health_log.txt.1..N`, and `flock` stops overlapping runs from corrupting the log.
- **Bonus:** if `HEALTH_WEBHOOK_URL` is set (Slack or Discord incoming webhook), WARNING/CRITICAL results are posted there.
- **Scheduling:** [`systemd/system-health.service` + `.timer`](scripts/systemd) runs it every 5 minutes, sandboxed with `DynamicUser`, `ProtectSystem=strict` and only `/var/log/system_health` writable. Exit codes 1/2 count as results, not unit failures. The EC2 user data installs and enables it. A [cron alternative](scripts/system-health.cron) is included.

```bash
sudo install -m 0755 scripts/system_health.sh /usr/local/bin/
sudo cp scripts/systemd/system-health.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now system-health.timer
systemctl list-timers system-health.timer
```

---

## Design decisions

| Decision | Chosen | Trade-off |
|---|---|---|
| Language | **Python / FastAPI** | Fast to read and test, and `prometheus_client` is first-class. Go would give a ~10 MB static image, but the image here is already small and the team-readability gain is worth it. |
| Base image | **Distroless (Debian 13) over Alpine** | No shell, no package manager, glibc (so the compiled pydantic-core wheel just works; musl wheels are a common source of trouble on Alpine). Downside: no shell to `exec` into for debugging. Use `kubectl debug` / an ephemeral container instead. I first used Debian 12 distroless, but Trivy reported 2 CRITICAL (zlib, sqlite) with no fix available, so I moved to Debian 13: 0 CRITICAL. |
| Compute | **EC2 + Docker** (task target) over ECS/EKS | Cheapest and simplest for one container. ECS Fargate is the next step (no host patching, built-in rolling deploys and ALB health-based rollback, about $10–15/month for this size). EKS ($73/month control plane, plus ops) only pays off with many services. |
| Registry | **GHCR** | Free for public images, pushes with `GITHUB_TOKEN` (no secrets), and EC2/kind pull without credentials. With ECR you would add a scoped pull policy to the instance role and push with OIDC. |
| Deploy transport | **SSM Run Command** over SSH | No port 22, no SSH keys to rotate, IAM-scoped to one instance, and every command is audited in CloudTrail. |
| Tagging | `sha-<commit>` (deployed), `<semver>` (immutable, from `app/VERSION`), `latest` (convenience only) | Rollback targets are exact. Semver gives humans a release name without letting it be overwritten. |
| Secrets | none stored in CI. OIDC for AWS, `GITHUB_TOKEN` for GHCR. Runtime secrets: `.env` (git-ignored) locally, out-of-band Secret in k8s, SSM Parameter Store / Secrets Manager on AWS | Nothing to leak or rotate in the CI system. |
| State locking | **S3 native lockfile** (`use_lockfile`, Terraform ≥ 1.10) | No DynamoDB table to manage. The DynamoDB locking option is deprecated in the latest Terraform versions. |
| Log labels | `service`, `container`, `level` as labels. `path`/`method`/`status` as structured metadata | Keeps stream count small (Loki's main scaling factor) while every field stays filterable. |
| Ingress (kind) | **Traefik** | ingress-nginx was retired in March 2026; Traefik is maintained and works with standard `Ingress` objects. |
| One instance per env | Accepted brief restart during EC2 deploys (~2–5 s) | A single host cannot run old and new on port 80 at once. Zero-downtime is shown on Kubernetes. On AWS the fix is two instances behind an ALB, or ECS. |

---

## Deployment & rollback strategy

**How a release reaches production**

1. Work on a branch and open a PR. CI must pass: lint, tests ≥ 85% coverage, hadolint, shellcheck, terraform validate, kubeconform, promtool, image smoke test, and the Trivy CRITICAL gate. A reviewer approves and the PR is merged.
2. `main` runs the same gates again, then builds the multi-arch image **once**. That exact digest (tag `sha-<commit>`) is signed and promoted, never rebuilt.
3. **Staging** deploys automatically. On the host, `deploy-app.sh` pulls first (if the pull fails it aborts, and the old version keeps running), stops the old container gracefully, starts the new one and polls `/health` for up to 60s. The workflow then smoke-tests from the internet through the security group.
4. **Production** deploys the same image after a **required reviewer approves** the `production` environment, with the same checks.

**Rollback**

| Situation | What happens |
|---|---|
| New container never becomes healthy | `deploy-app.sh` restarts the previous container automatically (exit 1, workflow fails). |
| Healthy on the host but unreachable from outside | The workflow's smoke test fails, so it runs `deploy-app.sh --rollback` automatically. |
| Bug found later | Run **Deploy** manually with `image=rollback` (previous image) or with any earlier `sha-…` tag. On Kubernetes: `kubectl rollout undo deploy/devops-task` (or `--to-revision=N`). |
| Infrastructure change | `terraform plan` is reviewed in the PR, applied to staging first, and state is versioned in S3 so it can be restored. |

Tested locally: deploy 1.0.0 → 1.1.0 works, a missing image aborts with the old version untouched, and a crashing image is rolled back automatically.

---

## Security considerations

- **Secrets:** nothing secret in git or in CI settings (`.env` and `k8s/secret.env` are git-ignored). AWS access is short-lived OIDC credentials, limited to this repo's GitHub Environment. Grafana credentials come from the environment, and Compose fails without them. Production runtime secrets belong in Secrets Manager / Parameter Store (and External Secrets on EKS).
- **Image:** distroless, non-root (65532), base images pinned by digest, no shell. Trivy blocks CRITICAL CVEs on every PR. Accepted risks go in `.trivyignore` with a reason and an expiry date. Release images carry an SBOM, SLSA provenance and a Cosign signature (verify with `cosign verify ghcr.io/sajedul5/devops-assessment-task:sha-… --certificate-identity-regexp 'https://github.com/sajedul5/devops-assessment-task/' --certificate-oidc-issuer https://token.actions.githubusercontent.com`).
- **Runtime:** read-only root filesystem, all capabilities dropped, `no-new-privileges`, memory/CPU limits (Compose, EC2 and Kubernetes), seccomp `RuntimeDefault`, and PSA `restricted` on the namespace.
- **IAM:** instance role = SSM + write to one log group. Deploy role = `SendCommand` on one instance with one document. IMDSv2 is required with hop limit 1. No access keys anywhere.
- **Network:** EC2 exposes only port 80 (no SSH; Session Manager instead), and egress is 443 only. Locally, only Grafana and the app are published; the rest of the stack is on an `internal` Docker network. In production, put an ALB with TLS (ACM) and WAF in front, and move the instance to a private subnet.
- **Pipeline:** actions pinned by SHA, minimal `permissions` per job, workflow inputs passed through `env` (not interpolated into shell) and validated, deploy concurrency groups that are never cancelled mid-deploy.
- **Known trade-off:** cAdvisor runs privileged, and both cAdvisor and Alloy can reach the Docker socket. Both are standard for these tools, documented above, and isolated on the internal network.

---

## AWS cost estimate

Rough monthly on-demand prices in **ap-southeast-1 (Singapore)**, 730 h/month. Check the [AWS Pricing Calculator](https://calculator.aws/) for exact numbers.

| Item | Staging | Production (as built) |
|---|---|---|
| EC2 (t3.micro / t3.small) | ~$9.60 | ~$19.30 |
| EBS gp3 (16 / 20 GB) | ~$1.55 | ~$1.90 |
| Public IPv4 address ($0.005/h) | ~$3.65 | ~$3.65 |
| CloudWatch Logs (~1–3 GB ingest, 7/30 d retention) | ~$1 | ~$2–3 |
| Data transfer out (~10 GB) | ~$0 | ~$1.20 |
| S3 state, SSM, GHCR, GitHub OIDC | ~$0 | ~$0 |
| **Total** | **≈ $16 / month** | **≈ $28 / month** |

A **production-grade** version (2× t3.small across 2 AZs behind an ALB with TLS, ~$45 + ALB ~$20 + logs/metrics ~$10) costs about **$75–90/month**. ECS Fargate (2 × 0.25 vCPU/0.5 GB) + ALB costs about **$40–50/month**, with no hosts to patch. Free Tier covers most of staging in a new account.

---

## What I would improve with more time

- **Highly available AWS setup:** ALB + Auto Scaling Group (or ECS Fargate) across 2 AZs, TLS with ACM, private subnets, and ALB health checks for truly zero-downtime deploys on AWS.
- **Alertmanager** routing to Slack/Discord, with inhibition rules and runbook links on each alert. Alerts are evaluated but not routed today.
- **Helm chart** with staging/production values, and the monitoring stack on Kubernetes via kube-prometheus-stack + ServiceMonitor.
- **OpenTelemetry tracing** → Tempo, with trace IDs in the JSON logs so you can jump from a log line to a trace.
- **Canary / progressive delivery** (Argo Rollouts or CodeDeploy) gated on the same error-rate query the alert uses.
- **Terraform in CI:** `plan` posted as a PR comment, `tflint` + `checkov`/`trivy config`, and apply from CI through an OIDC role with approval.
- **Ansible playbook** for host hardening (CIS basics, auditd, unattended upgrades) and for rolling out the health script to a fleet.
- Signature verification at deploy time (`cosign verify` in `deploy-app.sh`), and a Kyverno policy on Kubernetes.
- Load test (k6) to tune the HPA target and the latency alert from real data instead of judgement.

---

## Use of AI tools

Yes. I used **Claude Code** (Anthropic's AI coding agent) heavily on this task, and I want to be clear about how.

**What the AI did:** wrote most of the code, configuration and this README, based on the task PDF and my instructions. It also ran the local checks (tests, image build and Trivy scan, the compose stack, the kind rollout demo), looked up current image and action versions, and opened the pull requests.

**What I did:** set the direction and constraints (simple design, everything through branches and PRs, AWS region and account), reviewed and merged every PR, and kept control of anything that changes real infrastructure. My local guard hooks block the AI from running `terraform apply`/`destroy` or deleting AWS resources, so I ran all of those myself and approved each plan first. I also checked that the AWS account was clean at the end.

**Where the testing changed the result** (each one is in the git history):
- Trivy found unfixable CRITICAL CVEs in the Debian 12 distroless image, so the base moved to Debian 13.
- `set -e` is silently disabled inside a bash function called with `||`, so a failed `docker pull` would have continued the deploy. Fixed with explicit checks.
- The first real deploy failed because GitHub now sends an immutable OIDC subject (`repo:owner@id/repo@id`). Fixed in the IAM trust policy (#9).
- A manual test overlapped with a CI deploy and deleted its rollback target. Fixed with a host-level lock in `deploy-app.sh` (#10).

I have gone through every part of the submission and can explain the design decisions and trade-offs in this README.
