# ==============================================================================
# 0. PROVIDER CONFIGURATIONS
# ==============================================================================

# Google Cloud Platform provider for managing VPC, firewall, and Compute Engine resources
provider "google" {
  project     = var.gcp_project_id
  region      = var.region
  zone        = var.zone
  credentials = var.gcp_sa_key # null -> Application Default Credentials
}

# Cloudflare provider for managing Zero Trust tunnels and DNS records.
# Terraform configures it even when every Cloudflare resource has count = 0, so
# plain-only deployments get a syntactically valid dummy token (never used for an
# API call). Otherwise a null token lets the provider fall back to the
# CLOUDFLARE_API_TOKEN environment variable.
provider "cloudflare" {
  api_token = local.cloudflare_provider_token
}

# ACME provider for automated TLS certificate requesting and renewal
provider "acme" {
  server_url = var.acme_server_url
}