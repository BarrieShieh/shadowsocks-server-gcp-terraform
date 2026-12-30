# GCP Shadowsocks Server with Terraform

English | [简体中文](README.zh-CN.md)

Deploy one or more [Shadowsocks](https://shadowsocks.org/) endpoints (plain, WebSocket, gRPC, QUIC,
optionally behind a Cloudflare Tunnel) to a single Google Compute Engine VM with Terraform. Each
deployment is described by a small `.tfvars` file.

---

## Contents

- [How it works](#how-it-works)
- [Configuring a deployment](#configuring-a-deployment)
- [Running Terraform manually](#running-terraform-manually)
- [Client credentials](#client-credentials)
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

---

## Configuring a deployment

A deployment is a `.tfvars` file. The instance name is passed separately as `instance_name`
(lowercase RFC 1035 label, max. 30 characters); it is the VM's host name and prefixes all resource
names.

### Example

```hcl
gcp_project_id  = "my-gcp-project"
domain          = "example.com"
subdomain       = "edge"                                           # A record edge.example.com -> VM
email_address   = "admin@example.com"                              # Let's Encrypt account
acme_server_url = "https://acme-v02.api.letsencrypt.org/directory" # default is staging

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

The Cloudflare account ID and API token belong to the Cloudflare account, not to a deployment, and are
passed as `TF_VAR_cloudflare_account_id` / `TF_VAR_cloudflare_api_token` (see
[Other variables](#other-variables)).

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
| `port` | required | Public port, one of the ports Cloudflare proxies by default (HTTP: 80, 8080, 8880, 2052, 2082, 2086, 2095; HTTPS: 443, 2053, 2083, 2087, 2096, 8443), regardless of type. Only `ws` services may share a port (routed by `path`) |
| `enabled` | `true` | `false` keeps the definition without deploying it |
| `method` | `2022-blake3-aes-256-gcm` | Shadowsocks cipher; key length is derived from it |
| `path` | `/ws` | `ws` only: WebSocket path |
| `tunnel` | `null` | `ws` only: `{ subdomain = "x" }` publishes the service through a Cloudflare Tunnel |

Derived automatically: **Caddy** (when any `ws` service exists), one **cloudflared** connector per
tunnel, the **wildcard certificate** and the **A record** (when any `ws`/`grpc`/`quic` service
exists). Invalid combinations (unknown type, port outside the Cloudflare list, port clash, `tunnel`
on a non-`ws` service, missing domain) fail at plan time.

### Other variables

| Variable | Default | Description |
|---|---|---|
| `gcp_project_id` | required | Target GCP project |
| `instance_name` | `docker-compose-vm` | VM host name and resource name prefix |
| `region` / `zone` | `us-west1` / `us-west1-c` | VM location |
| `machine_type` | `e2-micro` | VM size |
| `network_tier` | `STANDARD` | `STANDARD` or `PREMIUM` |
| `public_ip_generation` | `0` | Increase to swap the VM's static IP for a new one (see [Operations](#operations)) |
| `enable_deletion_protection` | `false` | Protect the VM against deletion |
| `acme_server_url` | Let's Encrypt **staging** | Use `https://acme-v02.api.letsencrypt.org/directory` for a trusted certificate. With staging, client URIs include `allowInsecure=true` |
| `dns_proxied` | `true` | Proxy the A record through Cloudflare |
| `ssh_source_ranges` | `["35.235.240.0/20"]` | SSH sources; default is IAP only, `[]` disables SSH |
| `firewall_rules` | `{}` | Extra rules; a key equal to a built-in rule (`allow-ssh`, `allow-icmp`, `svc-<name>`) overrides it |
| `caddy_fallback_url` | `https://example.com` | Site Caddy serves for non-proxy requests (camouflage) |
| `ss_version`, `caddy_version`, `cloudflared_version` | pinned | Container image tags |
| `cloudflare_account_id` | `""` | Cloudflare account of `domain`, required for `ws` / `grpc` / `quic`; pass via `TF_VAR_cloudflare_account_id` |
| `cloudflare_api_token` | placeholder | Sensitive; pass via `TF_VAR_cloudflare_api_token` |
| `gcp_sa_key` | `null` | Sensitive; optional service account JSON key, otherwise Application Default Credentials are used |

### Firewall

Only these ingress rules exist; GCP's implied rules deny everything else and allow all egress:

- `allow-ssh`: tcp/22 from `ssh_source_ranges` (IAP by default)
- `allow-icmp`: ping
- `svc-<name>`: the service's port, limited to the protocols of its type (table above)

---

## Running Terraform manually

### Prerequisites

- **Tools**: Terraform in the version from `.terraform-version` (installed automatically by
  [tfenv](https://github.com/tfutils/tfenv)), the `gcloud` CLI, and optionally `yq` / `qrencode` to
  read client credentials.
- **Google Cloud**: a project with billing and these APIs enabled:

  ```bash
  gcloud services enable compute.googleapis.com secretmanager.googleapis.com iap.googleapis.com \
    --project=<PROJECT_ID>
  ```

  Your account needs **Compute Admin** and **Secret Manager Admin** on the project (project Owner
  includes both).
- **Cloudflare** (only for `ws` / `grpc` / `quic`): the domain added to Cloudflare, its **Account
  ID** (domain *Overview* page), and an **API token** (*My Profile → API Tokens → Create custom
  token*) with:
  - Zone → **Zone : Read** and **DNS : Edit** (DNS records + ACME DNS-01 challenge)
  - Account → **Cloudflare Tunnel : Edit** (only if any service uses `tunnel`)
- **HCP Terraform**: an organization (e.g. `hcp_coding`). The `cloud` block in `versions.tf` stores
  state there and selects workspaces tagged `statefile`.

### 1. Authenticate

```bash
gcloud auth login
gcloud auth application-default login   # credentials used by the Google provider
terraform login                         # HCP Terraform token, stored in ~/.terraform.d/credentials.tfrc.json

export TF_CLOUD_ORGANIZATION=<hcp-organization>
export TF_VAR_cloudflare_account_id=<cloudflare-account-id>   # omit for plain-only deployments
export TF_VAR_cloudflare_api_token=<cloudflare-token>         # omit for plain-only deployments
```

To use a service account key instead of your own account, set
`export TF_VAR_gcp_sa_key="$(cat key.json)"`.

### 2. Select the workspace

Each instance needs its own workspace; the VM refuses to be planned into a workspace whose name does
not end in `-<instance>`. Use `<project>-<instance>`:

```bash
terraform init

# First time only: creates the workspace in HCP Terraform with the statefile tag
terraform workspace new <PROJECT_ID>-<instance>
# Later: terraform workspace select <PROJECT_ID>-<instance>   (or export TF_WORKSPACE=...)
```

A new workspace inherits the organization's default execution mode. Set it to **Local** (workspace
*Settings → General → Execution Mode → Local*), so that Terraform runs on your machine with your
credentials and HCP Terraform only stores the state.

### 3. Plan and apply

```bash
TFVARS=path/to/<instance>.tfvars
INSTANCE=<instance>

terraform plan  -var-file=$TFVARS -var instance_name=$INSTANCE -out=tfplan
terraform apply tfplan
rm tfplan   # the plan file contains secrets in clear text
```

Review the plan before applying. `*.tfvars` files are git-ignored in this repository, so they are
never committed by accident.

```bash
terraform output                 # vm_external_ip, service_endpoints (sensitive values hidden)
```

---

## Client credentials

Passwords and SIP002 `ss://` URIs are stored in Secret Manager (`<instance>-credentials`). They are
also sensitive Terraform outputs (`terraform output -json shadowsocks_uris`), but reading them from
Secret Manager is the recommended way:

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

- **Changing services**: edit the tfvars file and run plan/apply again; `compose-sync` applies the
  new compose file on the running VM within seconds.
- **Certificate renewal**: `terraform apply` renews the Let's Encrypt certificate once it is within
  30 days of expiry. Run `apply` at least monthly.
- **Changing the public IP** (e.g. the current IP is blocked): increase `public_ip_generation` in the
  tfvars file (`0` → `1` → `2` …) and run plan/apply. Terraform reserves a new static IP, switches
  the VM to it in place (a few seconds of downtime, no reboot), then releases the old one. The
  Cloudflare A record and `shadowsocks_uris` update automatically; `plain` clients connecting by IP
  must import the new URI. The old IP cannot be recovered once released.

---

## Development

```bash
terraform fmt -check -recursive
terraform init -backend=false && terraform validate
tflint --init && tflint   # rules in .tflint.hcl
terraform test            # offline, mocked providers (Terraform >= 1.7)
```

These are exactly the steps CI runs. The Terraform version is pinned in `.terraform-version`
(picked up automatically by tfenv locally and read by CI), so local runs, CI and deployments use the
same version.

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

The workflows of this repository need no secrets: releases are created with the workflow's own
`GITHUB_TOKEN`. Only the labels and branch protection have to be set up once:

```bash
# Release labels
gh label create release:major --color B60205 --description "Breaking change: bump major version"
gh label create release:minor --color 0E8A16 --description "New feature: bump minor version"
gh label create release:patch --color 1D76DB --description "Fix or maintenance: bump patch version"
gh label create release:skip  --color CCCCCC --description "Do not publish a release"
```

Then protect `main` (*Settings → Branches* or *Rules → Rulesets*): require pull requests and the
status checks **`Checks`** and **`Release label`**.

---

## Teardown

```bash
terraform workspace select <PROJECT_ID>-<instance>
terraform plan -destroy -var-file=$TFVARS -var instance_name=$INSTANCE -out=tfplan
terraform apply tfplan && rm tfplan
```

Review the destroy plan before applying it. The HCP Terraform workspace is kept (empty) and can be
deleted afterwards in the HCP Terraform UI.

---

## License

MIT, see [LICENSE](LICENSE).
