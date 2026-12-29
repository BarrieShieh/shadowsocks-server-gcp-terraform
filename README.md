# GCP Shadowsocks Server with Terraform

Deploy one or more [Shadowsocks](https://shadowsocks.org/) endpoints (plain, WebSocket, gRPC, QUIC,
optionally behind a Cloudflare Tunnel) to a single Google Compute Engine VM with Terraform. Each
deployment is described by a small `.tfvars` file and rolled out through a reviewed GitHub Actions
pipeline.

---

## Contents

- [How it works](#how-it-works)
- [Repositories](#repositories)
- [One-time setup](#one-time-setup)
- [Configuring a deployment](#configuring-a-deployment)
- [Deploying](#deploying)
- [Operations](#operations)
- [Development](#development)
- [CI and releases](#ci-and-releases)
- [Teardown](#teardown)

---

## How it works

```
                  ┌──────────────── GCE VM (Debian 12, Docker Compose) ────────────────┐
 client ──IP────▶ │  plain / quic        shadowsocks-rust containers                   │
 client ──CF────▶ │  caddy :443 ──path──▶ ws containers (v2ray-plugin, WebSocket)      │
 client ──CF────▶ │  grpc :8443          shadowsocks-rust + v2ray-plugin (TLS)         │
 client ──CF────▶ │  cloudflared ──────▶ ws container  (Cloudflare Tunnel, no inbound) │
                  │  compose-sync: redeploys when instance metadata changes            │
                  └────────────────────────────────────────────────────────────────────┘
```

- You declare **services** (name + type + port). Everything else is derived: containers, Caddy
  config, firewall rules, Cloudflare DNS records and tunnels, the Let's Encrypt wildcard
  certificate, passwords and client URIs.
- The rendered `docker-compose.yml` is stored in the VM's metadata. A `compose-sync` service on the
  VM watches it, so every `terraform apply` (new service, renewed certificate) is rolled out without
  rebooting.
- Passwords and SIP002 client URIs are stored in **Secret Manager** (`<instance>-credentials`).
- State lives in **HCP Terraform**, one workspace per instance (`<project>-<instance>`).

## Repositories

| Repository | Content |
|---|---|
| `shadowsocks-server-gcp-terraform` (this repo) | Terraform code, templates, tests |
| `shadowsocks-server-gcp-configurations` (private) | `deployments/<project>/<instance>.tfvars` and the `deploy-ss` workflow |

---

## One-time setup

You need: a GCP project with billing, an HCP Terraform organization, a GitHub account, and, only for
`ws`/`grpc`/`quic` services, a domain managed by Cloudflare.

### 1. Google Cloud

**Enable APIs** (*APIs & Services → Library*): Compute Engine, Secret Manager, IAM Service Account
Credentials, Security Token Service, Cloud Identity-Aware Proxy. **IAM Service Account Credentials**
and **Security Token Service** are required by Workload Identity Federation; without them the
pipeline cannot impersonate the deployer service account.

```bash
gcloud services enable compute.googleapis.com secretmanager.googleapis.com \
  iamcredentials.googleapis.com sts.googleapis.com iap.googleapis.com --project=<PROJECT_ID>
```

**Deployer service account** (*IAM & Admin → Service Accounts → Create*), e.g.
`github-deployer@<PROJECT_ID>.iam.gserviceaccount.com`, with the roles **Compute Admin** and
**Secret Manager Admin**. No key is created: GitHub Actions authenticates through Workload Identity
Federation.

**Workload Identity Federation** (*IAM & Admin → Workload Identity Federation → Create pool*):

| Setting | Value |
|---|---|
| Pool ID | `github` |
| Provider | OIDC, ID `github-actions`, issuer `https://token.actions.githubusercontent.com`, *Default audience* |
| Attribute mapping | `google.subject` = `assertion.sub`, `attribute.repository` = `assertion.repository` |
| Attribute condition | see below |

The condition only lets **jobs running in a GitHub environment of the configuration repository**
obtain credentials. GitHub's `sub` claim embeds immutable owner and repository IDs:

```
assertion.repository == '<owner>/shadowsocks-server-gcp-configurations' &&
assertion.sub.startsWith('repo:<owner>@<owner_id>/shadowsocks-server-gcp-configurations@<repo_id>:environment:')
```

> To find `<owner_id>` and `<repo_id>` (the repository is private, so an authenticated call is needed):
> `gh api repos/<owner>/shadowsocks-server-gcp-configurations --jq '.owner.id, .id'`.
> Repositories configured with the legacy format use `repo:<owner>/<repo>:environment:` instead.

Then, on the pool page, click **Grant access → Grant access using service account
impersonation**, pick the deployer service account, and restrict principals to attribute
`repository` = `<owner>/shadowsocks-server-gcp-configurations`.

<details>
<summary>Same with gcloud</summary>

```bash
PROJECT_ID=<PROJECT_ID>
PROJECT_NUMBER=$(gcloud projects describe $PROJECT_ID --format='value(projectNumber)')
REPO=<owner>/shadowsocks-server-gcp-configurations
SUB_PREFIX='repo:<owner>@<owner_id>/shadowsocks-server-gcp-configurations@<repo_id>:environment:'
SA=github-deployer@$PROJECT_ID.iam.gserviceaccount.com

gcloud iam service-accounts create github-deployer --project=$PROJECT_ID
for role in roles/compute.admin roles/secretmanager.admin; do
  gcloud projects add-iam-policy-binding $PROJECT_ID --member="serviceAccount:$SA" --role=$role
done

gcloud iam workload-identity-pools create github --project=$PROJECT_ID --location=global
gcloud iam workload-identity-pools providers create-oidc github-actions \
  --project=$PROJECT_ID --location=global --workload-identity-pool=github \
  --issuer-uri=https://token.actions.githubusercontent.com \
  --attribute-mapping=google.subject=assertion.sub,attribute.repository=assertion.repository \
  --attribute-condition="assertion.repository=='$REPO' && assertion.sub.startsWith('$SUB_PREFIX')"

gcloud iam service-accounts add-iam-policy-binding $SA --project=$PROJECT_ID \
  --role=roles/iam.workloadIdentityUser \
  --member="principalSet://iam.googleapis.com/projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/github/attribute.repository/$REPO"
```
</details>

Note the provider's full resource name (it uses the project **number**):
`projects/<PROJECT_NUMBER>/locations/global/workloadIdentityPools/github/providers/github-actions`.

### 2. Cloudflare (only for `ws` / `grpc` / `quic`)

- Add the domain to Cloudflare and note the **Account ID** (domain *Overview* page).
- Create an **API token** (*My Profile → API Tokens → Create custom token*) with:
  - Zone → **Zone : Read** and **DNS : Edit** (DNS records + ACME DNS-01 challenge)
  - Account → **Cloudflare Tunnel : Edit** (only if any service uses `tunnel`)

### 3. HCP Terraform

- Create an organization (e.g. `hcp_coding`).
- Create an **API token** that may create workspaces: a user token of an organization owner, or a
  team token with *Manage workspaces*.

Workspaces are created by the pipeline on the first plan of each instance: `<project>-<instance>`,
**Local** execution mode (credentials come from the GitHub runner; only state is stored in HCP
Terraform), tagged `statefile` (matched by the `cloud` block in `versions.tf`).

### 4. GitHub (configuration repository)

*Settings → Secrets and variables → Actions*, as **repository** variables and secrets (not
environment-scoped: the plan job runs in `<project>` and the apply job in `<project>-apply`, and both
need them):

| Type | Name | Value |
|---|---|---|
| Variable | `GCP_WORKLOAD_IDENTITY_PROVIDER` | Provider resource name from step 1 |
| Variable | `GCP_SERVICE_ACCOUNT` | Deployer service account email |
| Secret | `TF_API_TOKEN` | HCP Terraform token from step 3 |
| Secret | `CLOUDFLARE_API_TOKEN` | Cloudflare token from step 2 (if Cloudflare is unused: any 40-character placeholder) |
| Secret | `TF_PLAN_PASSPHRASE` | Random string, e.g. `openssl rand -base64 32` (see below) |

*Settings → Environments*: create `<project>` (used by plan) and `<project>-apply` with
**Required reviewers** (used by apply/destroy). The environments only provide the approval gate.
If you prefer environment-scoped secrets instead, define all of the above in **both** environments.
Both jobs check this up front and name any missing value.

> **Why `TF_PLAN_PASSPHRASE`?** A Terraform plan file contains secret values in clear text
> (passwords, tunnel tokens, TLS private key). The plan travels from the plan job to the approved
> apply job as a GitHub artifact, which anyone with read access could download, so it is encrypted
> with this passphrase first. It never needs to be remembered or backed up and can be rotated at any
> time.

Finally, add the project ID to the `environment` choice list in `deploy-ss.yml` if it is not there yet.

---

## Configuring a deployment

Create `deployments/<project>/<instance>.tfvars` in the configuration repository. The file name is
the instance name (lowercase, max. 30 characters); the project and instance are passed in by the
workflow. The file must be `terraform fmt`-formatted (checked by CI).

### Example

```hcl
domain                = "example.com"
subdomain             = "edge"                 # A record edge.example.com -> VM
cloudflare_account_id = "<cloudflare-account-id>"
email_address         = "admin@example.com"    # Let's Encrypt account
acme_server_url       = "https://acme-v02.api.letsencrypt.org/directory" # default is staging

/*
  Cloudflare proxied ports:
  - HTTP:  80, 8080, 8880, 2052, 2082, 2086, 2095
  - HTTPS: 443, 2053, 2083, 2087, 2096, 8443
*/
services = {
  direct = { type = "plain", port = 80 }

  ws-cdn = {
    type   = "ws"
    port   = 443
    path   = "/ws"
    tunnel = { subdomain = "cdn" }                 # cdn.example.com via Cloudflare Tunnel
  }
  ws-alt = { type = "ws", port = 443, path = "/alt" } # shares :443 with ws-cdn, routed by path

  grpc = { type = "grpc", port = 8443 }
  quic = { type = "quic", port = 2053, enabled = false }
}
```

A deployment with only `plain` services needs no domain, Cloudflare or certificate settings at all.

### Services

`services` is a map of freely named endpoints. The name becomes the container name, firewall rule
and network tag, and tunnel name; `type` selects the protocol, so several services of the same type
can coexist.

| type | Transport | Client connects to | Opens | Needs domain + cert |
|---|---|---|---|---|
| `plain` | Raw Shadowsocks | VM IP | tcp + udp | no |
| `ws` | v2ray-plugin WebSocket, TLS terminated by Caddy | `<subdomain>.<domain>`, or the tunnel host | tcp + udp (Caddy) | yes |
| `grpc` | v2ray-plugin gRPC + TLS | `<subdomain>.<domain>` | tcp | yes |
| `quic` | v2ray-plugin QUIC + TLS | VM IP (SNI `<subdomain>.<domain>`) | udp | yes |

| Field | Default | Description |
|---|---|---|
| `type` | required | `plain`, `ws`, `grpc` or `quic` |
| `port` | required | Public port. Only `ws` services may share a port (routed by `path`) |
| `enabled` | `true` | `false` keeps the definition without deploying it |
| `method` | `2022-blake3-aes-256-gcm` | Shadowsocks cipher; key length is derived from it |
| `path` | `/ws` | `ws` only: WebSocket path |
| `tunnel` | `null` | `ws` only: `{ subdomain = "x" }` publishes the service through a Cloudflare Tunnel |

Derived automatically: **Caddy** (when any `ws` service exists), one **cloudflared** connector per
tunnel, the **wildcard certificate** and the **A record** (when any `ws`/`grpc`/`quic` service
exists). Invalid combinations (unknown type, port clash, `tunnel` on a non-`ws` service, missing
domain) fail at plan time.

### Other variables

| Variable | Default | Description |
|---|---|---|
| `region` / `zone` | `us-west1` / `us-west1-c` | VM location |
| `machine_type` | `e2-micro` | VM size |
| `network_tier` | `STANDARD` | `STANDARD` or `PREMIUM` |
| `enable_deletion_protection` | `false` | Protect the VM against deletion |
| `acme_server_url` | Let's Encrypt **staging** | Use `https://acme-v02.api.letsencrypt.org/directory` for a trusted certificate. With staging, client URIs include `allowInsecure=true` |
| `dns_proxied` | `true` | Proxy the A record through Cloudflare |
| `ssh_source_ranges` | `["35.235.240.0/20"]` | SSH sources; default is IAP only, `[]` disables SSH |
| `firewall_rules` | `{}` | Extra rules; a key equal to a built-in rule (`allow-ssh`, `allow-icmp`, `svc-<name>`) overrides it |
| `caddy_fallback_url` | `https://example.com` | Site Caddy serves for non-proxy requests (camouflage) |
| `ss_version`, `caddy_version`, `cloudflared_version` | pinned | Container image tags |

### Firewall

Only these ingress rules exist; GCP's implied rules deny everything else and allow all egress:

- `allow-ssh`: tcp/22 from `ssh_source_ranges` (IAP by default)
- `allow-icmp`: ping
- `svc-<name>`: the service's port, limited to the protocols of its type (table above)

---

## Deploying

Run **Actions → Deploy Shadowsocks → Run workflow** in the configuration repository:

| Input | Meaning |
|---|---|
| `environment` | GCP project ID (also selects `deployments/<project>/`) |
| `instance` | Instance name = tfvars file name |
| `action` | `plan`, `apply` or `destroy` |
| `terraform_ref` | `latest` (default: newest release of this repository), a release tag such as `v1.2.0`, a branch or a commit SHA |
| `config_ref` | Branch, tag or SHA of the configuration repository (default `main`) |

```
prepare ──▶ plan ──▶ (approval on <project>-apply) ──▶ apply
```

1. **prepare** (no secrets): resolves `terraform_ref` to an exact commit, reads the Terraform
   version from `.terraform-version`, validates the instance name, and checks that the deployment
   file exists and is formatted. Code quality is not re-tested here: it is enforced by this
   repository's CI, and releases are only published from tested commits.
2. **plan**: creates the HCP Terraform workspace if needed, runs `terraform plan`, and shows a
   change summary on the run page. For `apply`/`destroy`, the plan is encrypted and uploaded.
3. **apply**: waits for a reviewer, then applies **exactly the reviewed plan**, built from the same
   commits. If the state changed in between, it stops ("saved plan is stale").

Until this repository has its first release, run with `terraform_ref = main`.

Always run `plan` first and review the summary. `destroy` shows every resource to be deleted before
asking for approval.

### Client credentials

Passwords and SIP002 `ss://` URIs are stored only in Secret Manager (`<instance>-credentials`); they
never appear in workflow logs or artifacts (GitHub shows them as `***`). The apply run's summary
lists the non-sensitive outputs (`vm_external_ip`, `service_endpoints`) and the command below.

```bash
SECRET=<instance>-credentials PROJECT=<PROJECT_ID>

# All URIs (requires yq: brew install yq)
gcloud secrets versions access latest --secret=$SECRET --project=$PROJECT | yq '.uris'

# One URI, e.g. the "ws" service
gcloud secrets versions access latest --secret=$SECRET --project=$PROJECT | yq -r '.uris.ws'

# As a QR code for mobile clients (requires qrencode: brew install qrencode)
gcloud secrets versions access latest --secret=$SECRET --project=$PROJECT | yq -r '.uris.ws' | qrencode -t ansiutf8
```

Reading requires `roles/secretmanager.secretAccessor` (included in project Owner) and is recorded in
Cloud Audit Logs. In the console: *Security → Secret Manager → `<instance>-credentials` → Versions →
⋮ → View secret value*.

---

## Operations

```bash
# SSH through IAP (requires roles/iap.tunnelResourceAccessor or project Owner)
gcloud compute ssh <instance> --zone=us-west1-c --tunnel-through-iap --project=<PROJECT_ID>

# First boot: Docker installation
sudo journalctl -u google-startup-scripts.service -f

# Stack updates triggered by terraform apply
sudo journalctl -u compose-sync.service -f
sudo docker compose -f /opt/app/docker-compose.yml ps
```

- **Changing services**: edit the tfvars file and run the workflow; `compose-sync` applies the new
  compose file on the running VM within seconds.
- **Certificate renewal**: `terraform apply` renews the Let's Encrypt certificate once it is within
  30 days of expiry. Run `apply` at least monthly.

---

## Development

```bash
terraform fmt -check -recursive
terraform init -backend=false && terraform validate
tflint --init && tflint   # rules in .tflint.hcl
terraform test            # offline, mocked providers (Terraform >= 1.7)
```

These are exactly the steps CI runs. The Terraform version is pinned in `.terraform-version`
(picked up automatically by [tfenv](https://github.com/tfutils/tfenv) locally and read by CI and the
deploy workflow), so local, CI and deployment always use the same version.

Provider versions are locked in `.terraform.lock.hcl`. After changing providers, update it for CI
and local platforms:

```bash
terraform providers lock -platform=linux_amd64 -platform=darwin_arm64
```

### Code layout

| Path | Responsibility |
|---|---|
| `services.tf` | Service type catalog, normalized services, server configs, client URIs |
| `compose.tf` | Docker Compose document (built in HCL, rendered with `yamlencode`) |
| `network.tf` | VPC, firewall rules, static IP |
| `compute.tf` | VM and the per-instance workspace guard |
| `certificate.tf` | Let's Encrypt wildcard certificate (DNS-01 via Cloudflare) |
| `cloudflare.tf` | DNS records and Zero Trust tunnels |
| `secrets.tf` | Passwords and the Secret Manager secret |
| `templates/` | Caddyfile template and VM startup script (Docker + compose-sync) |
| `tests/` | `terraform test` cases |
| `.github/workflows/` | CI + release and PR label workflows (see below) |
| `.terraform-version` | Terraform version used everywhere |

### Adding a service type

1. Add an entry to `local.service_types` in `services.tf` (plugin, mode, protocols, whether it needs
   a domain, certificate or Caddy).
2. Add its server plugin options (`local.ss_server_configs`) and client plugin options
   (`local.client_plugin_opts`).
3. Allow the type in the `services` validation in `variables.tf`, and add a test case.

---

## CI and releases

| Workflow | Trigger | What it does |
|---|---|---|
| [`ci.yml`](.github/workflows/ci.yml) | every push (all branches), PRs from forks | **checks**: fmt, validate, tflint, `terraform test`. On `main` only, after checks pass: **release** |
| [`pr-labels.yml`](.github/workflows/pr-labels.yml) | pull requests to `main` | Requires exactly one release label |

A merge to `main` is tested once, and the release is published from that exact, tested commit.

### Versioning

Releases follow [Semantic Versioning](https://semver.org/) and are chosen per pull request with
**exactly one** label:

| Label | Effect on merge | Example |
|---|---|---|
| `release:major` | breaking change | `v1.4.2` → `v2.0.0` |
| `release:minor` | new feature, backwards compatible | `v1.4.2` → `v1.5.0` |
| `release:patch` | fix or maintenance | `v1.4.2` → `v1.4.3` |
| `release:skip` | no release (docs, CI only) | — |

After the merge commit passes CI, the release job looks up the merged pull request, reads its label,
creates the tag `vX.Y.Z` on that commit and publishes a GitHub Release with generated notes (grouped
by `.github/release.yml`). The first release starts from `v0.0.0`. Direct pushes to `main` that do not
come from a pull request never create a release.

### One-time repository setup

```bash
# Release labels
gh label create release:major --color B60205 --description "Breaking change: bump major version"
gh label create release:minor --color 0E8A16 --description "New feature: bump minor version"
gh label create release:patch --color 1D76DB --description "Fix or maintenance: bump patch version"
gh label create release:skip  --color CCCCCC --description "Do not publish a release"
```

Then protect `main` (*Settings → Branches* or *Rules → Rulesets*): require pull requests and the
status checks **`Checks`** and **`Release label`**. Releases are
created with the workflow's own `GITHUB_TOKEN`, so no extra secret is needed.

---

## Teardown

Run the workflow with `action = destroy`, review the destroy plan, and approve it. The HCP Terraform
workspace is kept (empty) and can be deleted afterwards in the HCP Terraform UI.

---

## License

MIT, see [LICENSE](LICENSE).
