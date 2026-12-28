# GCP Shadowsocks Server with Terraform

An automated Infrastructure-as-Code (IaC) project to deploy and manage a secure [Shadowsocks](https://shadowsocks.org/) proxy server on Google Cloud Platform (GCP) using [Terraform](https://www.terraform.io/).

---

## Overview

This repository provides a fully automated setup for running a containerized Shadowsocks server on a GCP Compute Engine instance. It automatically provisions the necessary virtual network, configures ingress/egress firewall rules, boots a Virtual Machine (VM), and initializes the Shadowsocks service upon startup.

## Features

- **Automated Infrastructure:** Zero-touch provisioning and teardown using standard Terraform workflows.
- **Firewall & Security Configuration:** Configures specific GCP Compute Firewall ingress rules for Shadowsocks traffic, SSH access, and ICMP health checks.
- **Multi-Plugin Support:** Native support for various Shadowsocks plugins and transports (e.g., v2ray-plugin with WebSockets/gRPC/QUIC, TLS obfs, and Cloudflare Tunnels).
- **Dockerized Setup:** Runs the Shadowsocks service via Docker inside the instance for isolation, stability, and easy updates.
- **Flexible Parameters:** Customizable server specs, region/zone selection, proxy listening ports, passwords, and encryption ciphers via Terraform variables.

---

## Prerequisites

Ensure you have installed and configured the following tools on your local machine:

1. **[Terraform](https://developer.hashicorp.com/terraform/downloads)** (v1.5.0 or higher; v1.7+ to run `terraform test`)
2. **[Google Cloud SDK (`gcloud`)](https://cloud.google.com/sdk/docs/install)**
3. An active **GCP Project** with billing enabled.

---

## Configuration

Deployments are described by a `.tfvars` file (in CI they live in the
`shadowsocks-server-gcp-configurations` repo under `deployments/<project>/<instance>.tfvars`).

### Service model

`services` is a map of **freely named** Shadowsocks endpoints. The map key is the
service name (used for the container, firewall rule / network tag and tunnel), and
`type` selects the protocol, so several services of the same type can coexist.

| type    | Transport                                  | Client connects to                  | Needs domain/cert |
|---------|--------------------------------------------|-------------------------------------|-------------------|
| `plain` | Raw Shadowsocks                            | VM IP                               | no                |
| `ws`    | v2ray-plugin WebSocket, TLS via Caddy      | `<subdomain>.<domain>` or tunnel host | yes             |
| `grpc`  | v2ray-plugin gRPC + TLS                    | `<subdomain>.<domain>`              | yes               |
| `quic`  | v2ray-plugin QUIC + TLS                    | VM IP (SNI = `<subdomain>.<domain>`) | yes              |

Per-service fields:

| field     | default                     | description                                              |
|-----------|-----------------------------|----------------------------------------------------------|
| `type`    | —                           | `plain` / `ws` / `grpc` / `quic`                         |
| `port`    | —                           | Public port (ws services may share a port, routed by path) |
| `enabled` | `true`                      | Set `false` to keep the definition but not deploy it     |
| `method`  | `2022-blake3-aes-256-gcm`   | Shadowsocks cipher (key length derived automatically)    |
| `path`    | `/ws`                       | ws only: WebSocket path                                  |
| `tunnel`  | `null`                      | ws only: `{ subdomain = "x" }` exposes it via Cloudflare Tunnel |

Supporting components are derived, not configured:

- **Caddy** is deployed when at least one `ws` service exists.
- **cloudflared** runs one connector per service with a `tunnel` block.
- **ACME wildcard certificate** and the **A record** `<subdomain>.<domain>` are created only
  when a TLS/domain-based service is enabled. A `plain`-only deployment needs no Cloudflare at all.

### Example `tfvars`

```hcl
domain                = "example.com"
subdomain             = "edge"
cloudflare_account_id = "your-cloudflare-account-id"
email_address         = "admin@example.com"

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
    tunnel = { subdomain = "cdn" }
  }
  ws-alt = { type = "ws", port = 443, path = "/alt" } # shares 443 with ws-cdn

  grpc = { type = "grpc", port = 8443 }
  quic = { type = "quic", port = 2053, enabled = false }
}
```

Secrets are never stored in `tfvars`: GCP authentication uses Application Default Credentials
(`gcloud auth application-default login` locally, Workload Identity Federation in CI), and
`cloudflare_api_token` is passed via the `TF_VAR_cloudflare_api_token` environment variable.

### Firewall

Only the following ingress is opened; GCP's implied rules deny everything else:

- `allow-ssh`: tcp/22 from `ssh_source_ranges` (default: IAP range `35.235.240.0/20` only, so SSH
  goes through `gcloud compute ssh --tunnel-through-iap`). Set `ssh_source_ranges = []` to disable SSH.
- `allow-icmp`: ping.
- `svc-<name>`: each service's public port, limited to the protocols of its type
  (`plain`/`ws`: tcp+udp, `grpc`: tcp, `quic`: udp).

Extra rules or overrides (same key) can be added with `firewall_rules`.

### Adding a new service type

1. Add an entry to `local.service_types` in `services.tf` (plugin, mode, whether it needs domain/cert/Caddy).
2. Add its server plugin options (`local.ss_server_configs`) and client plugin options (`local.client_plugin_opts`).
3. Allow the type in the `services` validation in `variables.tf`, and add a case to `tests/`.

### Code layout

| file               | responsibility                                            |
|--------------------|-----------------------------------------------------------|
| `services.tf`      | Type catalog, normalized services, server configs, client URIs |
| `compose.tf`       | Docker Compose document (built in HCL, rendered with `yamlencode`) |
| `network.tf`       | VPC, firewall rules, static IP                            |
| `compute.tf`       | Compute Engine VM                                         |
| `certificate.tf`   | ACME wildcard certificate                                 |
| `cloudflare.tf`    | DNS records and Zero Trust tunnels                        |
| `secrets.tf`       | Passwords, Secret Manager, local exports                  |
| `templates/`       | Caddyfile template and VM startup script                  |
| `tests/`           | Offline `terraform test` cases with mocked providers      |

---

## 🚀 Quick Start & CLI Operations

Follow these shell commands to authenticate with Google Cloud, initialize Terraform, apply infrastructure changes, and access the deployed instance. All command comments are provided in English.

```shell
# Install gcloud-cli
# Refer to the official Google Cloud documentation for OS-specific installation instructions.

# Authenticate via browserless flow
gcloud auth application-default login --no-launch-browser

# Set project ID for Application Default Credentials
gcloud auth application-default set-quota-project <project-id>

# Initialize Terraform modules and providers
terraform init

# Review the plan, then apply exactly the reviewed plan
terraform plan -var-file=configs/prod.tfvars -out=tfplan
terraform apply tfplan

# Fetch client connection URIs (also stored in Secret Manager as <instance_name>-credentials)
terraform output -json shadowsocks_uris
gcloud secrets versions access latest --secret=<instance_name>-credentials

# Authenticate user account for Compute Engine operations
gcloud auth login

# Set active GCP project ID
gcloud config set project <project-id>

# SSH into the deployed VM instance
gcloud compute ssh --zone=us-west1-c --tunnel-through-iap docker-compose-vm

# View startup script (Docker installation) logs
sudo journalctl -u google-startup-scripts.service -f

# View compose-sync logs: the stack is redeployed automatically whenever
# `terraform apply` changes the compose metadata (new services, renewed certificate)
sudo journalctl -u compose-sync.service -f
```

> The ACME certificate is renewed by `terraform apply` once it is within 30 days of
> expiry, so run `apply` at least monthly (e.g. a scheduled plan/apply workflow).

---

## CI/CD (`deploy-ss` workflow in the configuration repository)

`checks` (fmt / validate / `terraform test`, no secrets) → `plan` (summary in the job page,
encrypted plan artifact) → `apply` (waits for approval on the `<project>-apply` environment and
applies exactly the reviewed plan). Every instance gets its own Terraform Cloud workspace
`<project>-<instance>`; the configuration refuses to run in a workspace of another instance.

One-time setup:

1. **Workload Identity Federation** (replaces the long-lived `GCP_SA_KEY`):

   ```bash
   PROJECT_ID=cloud-162606
   PROJECT_NUMBER=$(gcloud projects describe $PROJECT_ID --format='value(projectNumber)')
   REPO=<owner>/shadowsocks-server-gcp-configurations
   SA=<deployer-sa>@$PROJECT_ID.iam.gserviceaccount.com   # needs roles/compute.admin + roles/secretmanager.admin

   gcloud iam workload-identity-pools create github --project=$PROJECT_ID --location=global
   gcloud iam workload-identity-pools providers create-oidc github-actions \
     --project=$PROJECT_ID --location=global --workload-identity-pool=github \
     --issuer-uri=https://token.actions.githubusercontent.com \
     --attribute-mapping=google.subject=assertion.sub,attribute.repository=assertion.repository \
     --attribute-condition="assertion.repository=='$REPO' && assertion.sub.startsWith('repo:$REPO:environment:')"
   gcloud iam service-accounts add-iam-policy-binding $SA --project=$PROJECT_ID \
     --role=roles/iam.workloadIdentityUser \
     --member="principalSet://iam.googleapis.com/projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/github/attribute.repository/$REPO"
   ```

   Then set repository **variables** `GCP_WORKLOAD_IDENTITY_PROVIDER`
   (`projects/<PROJECT_NUMBER>/locations/global/workloadIdentityPools/github/providers/github-actions`)
   and `GCP_SERVICE_ACCOUNT` (`$SA`), and delete the `GCP_SA_KEY` secret and the key itself.
   Until the variables are set, the workflow falls back to `GCP_SA_KEY`.

2. **Secrets:** `CLOUDFLARE_API_TOKEN`, `TF_API_TOKEN`, `PAT`, and `TF_PLAN_PASSPHRASE`
   (random string used to encrypt the plan artifact, e.g. `openssl rand -base64 32`).
   Store them as repository secrets, or in both environments below.
3. **Environments:** `<project>` (plan) and `<project>-apply` with **Required reviewers** (apply).
4. **Terraform Cloud:** set the organization's *Default Execution Mode* to **Local**, because new
   per-instance workspaces are created automatically and credentials come from the runner.

---

## Cleanup / Teardown

To avoid ongoing GCP charges, you can remove all infrastructure managed by this project:

```bash
# Review every resource that will be deleted before confirming
terraform plan -destroy -var-file=configs/prod.tfvars -out=destroy.tfplan
terraform apply destroy.tfplan
```

---

## License

This project is licensed under the MIT License - see the [LICENSE](LICENSE) file for details.
