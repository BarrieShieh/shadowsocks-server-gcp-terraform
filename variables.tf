# ==============================================================================
# 1. GCP CORE PROJECT SETTINGS
# ==============================================================================

variable "gcp_project_id" {
  description = "The target GCP Project ID where all resources will be deployed"
  type        = string
}

variable "region" {
  description = "The target GCP region for regional infrastructure resources"
  type        = string
  default     = "us-west1"
}

variable "zone" {
  description = "The specific GCP zone within the region for zonal resource deployment"
  type        = string
  default     = "us-west1-c"
}

variable "gcp_sa_key" {
  description = "Optional JSON key of a GCP service account. Leave null to use Application Default Credentials (gcloud ADC locally, Workload Identity Federation in CI)."
  type        = string
  default     = null
  sensitive   = true
}
# ==============================================================================
# 2. DOMAIN, DNS & ACME SETTINGS
# ==============================================================================
variable "domain" {
  description = "Primary domain name managed via Cloudflare"
  type        = string
  default     = ""
}

variable "subdomain" {
  description = "Subdomain of the A record pointing to the VM; used by domain-based services (ws/grpc/quic)"
  type        = string
  default     = ""
}

variable "dns_proxied" {
  description = "Whether the VM A record is proxied through Cloudflare (orange cloud)"
  type        = bool
  default     = true
}

variable "email_address" {
  description = "Email address for ACME/Let's Encrypt registration and certificate expiration notices"
  type        = string
  default     = ""
}

# "https://acme-v02.api.letsencrypt.org/directory" for production
# "https://acme-staging-v02.api.letsencrypt.org/directory" for testing
# Shadowsocks can use the staging server for testing to avoid hitting rate limits during development.
variable "acme_server_url" {
  description = "The ACME directory URL for SSL/TLS certificate issuing"
  type        = string
  default     = "https://acme-staging-v02.api.letsencrypt.org/directory"
}

variable "acme_disable_complete_propagation" {
  description = "When true, disables the local DNS propagation pre-check for ACME DNS-01 challenges"
  type        = bool
  default     = false
}

# ==============================================================================
# 3. CLOUDFLARE & EXTERNAL CREDENTIALS
# ==============================================================================

variable "cloudflare_account_id" {
  description = "Cloudflare Account ID associated with the target domain (required for domain-based services and tunnels)"
  type        = string
  default     = ""
}

variable "cloudflare_api_token" {
  description = "Cloudflare API Token granted with DNS management and Cloudflare Tunnel permissions. Only needed for domain-based services (ws/grpc/quic) and tunnels; leave unset (or empty) for plain-only deployments. When unset, the CLOUDFLARE_API_TOKEN environment variable is used instead."
  type        = string
  sensitive   = true
  default     = null
}

# ==============================================================================
# 4. NETWORKING & FIREWALL CONFIGURATIONS
# ==============================================================================

variable "network_tier" {
  description = "GCP network service routing tier. Allowed options: 'PREMIUM' or 'STANDARD'"
  type        = string
  default     = "STANDARD"
}

variable "public_ip_generation" {
  description = "Generation number of the VM's static public IP. Increase it (e.g. 0 -> 1) and apply to swap in a new IP; the DNS record and client URIs follow automatically."
  type        = number
  default     = 0

  validation {
    condition     = var.public_ip_generation >= 0 && floor(var.public_ip_generation) == var.public_ip_generation
    error_message = "public_ip_generation must be a non-negative integer."
  }
}

variable "auto_create_subnetworks" {
  description = "When set to true, automatically provisions default subnets across all GCP regions"
  type        = bool
  default     = true
}

variable "ssh_source_ranges" {
  description = "CIDR ranges allowed to SSH (tcp/22) into the VM. Defaults to Google IAP TCP forwarding only (use `gcloud compute ssh --tunnel-through-iap`); set [] to disable SSH."
  type        = list(string)
  default     = ["35.235.240.0/20"]
}

variable "firewall_rules" {
  description = "Additional custom firewall rules; a key matching a built-in rule (allow-ssh, allow-icmp, svc-<service>) overrides it"
  type = map(object({
    name               = optional(string)            # Optional: defaults to key name if omitted
    enforcement_order  = optional(number, 1)         # Rule execution order
    deployment_scope   = optional(string, "GLOBAL")  # Deployment scope
    priority           = optional(number, 1000)      # Rule evaluation priority
    description        = optional(string, null)      # Rule description
    direction          = optional(string, "INGRESS") # Direction: INGRESS or EGRESS
    target_tags        = optional(list(string), [])  # Applied target network tags
    source_ranges      = optional(list(string), [])  # IPv4/IPv6 source CIDR ranges
    destination_ranges = optional(list(string), [])  # IPv4/IPv6 destination CIDR ranges
    action             = optional(string, "ALLOW")   # Rule action: ALLOW or DENY
    allow = optional(list(object({                   # Protocol and ports configuration
      protocol = string
      ports    = optional(list(string), [])
    })), [])
  }))

  default = {}
}

# ==============================================================================
# 5. COMPUTE INSTANCE CONFIGURATIONS
# ==============================================================================

variable "instance_name" {
  description = "Host name and GCP resource ID for the Compute Engine VM instance (also prefixes all resource names)"
  type        = string
  default     = "docker-compose-vm"

  validation {
    condition     = can(regex("^[a-z]([-a-z0-9]{0,28}[a-z0-9])?$", var.instance_name))
    error_message = "instance_name must be a lowercase RFC1035 label of at most 30 characters."
  }
}

variable "machine_type" {
  description = "GCP machine type specifying hardware allocation (vCPU/RAM)"
  type        = string
  default     = "e2-micro"
}

variable "enable_deletion_protection" {
  description = "Prevents accidental destruction of the VM instance via Terraform or API requests"
  type        = bool
  default     = false
}

# ==============================================================================
# 6. BOOT DISK & OPERATING SYSTEM CONFIGURATIONS
# ==============================================================================

variable "boot_disk_family" {
  description = "OS image family used to pull the latest image version (e.g., 'debian-12')"
  type        = string
  default     = "debian-12"
}

variable "boot_disk_project" {
  description = "GCP Project ID hosting the official base operating system image"
  type        = string
  default     = "debian-cloud"
}

variable "boot_disk_size" {
  description = "Allocated boot disk size in Gigabytes (GB)"
  type        = number
  default     = 10
}

variable "boot_disk_type" {
  description = "GCP persistent disk type (e.g., 'pd-standard', 'pd-ssd', 'pd-balanced')"
  type        = string
  default     = "pd-standard"
}

# ==============================================================================
# 7. PROXY SERVICES & APPLICATION CONFIGURATIONS
# ==============================================================================

variable "services" {
  description = <<-EOT
    Shadowsocks endpoints to deploy, keyed by a unique name. The name is used for
    the container, firewall rule / network tag and tunnel, so several services of
    the same type can coexist. Supported types (see local.service_types):
      plain - raw Shadowsocks, clients connect by IP
      ws    - v2ray-plugin WebSocket behind Caddy TLS, optional Cloudflare Tunnel
      grpc  - v2ray-plugin gRPC with TLS
      quic  - v2ray-plugin QUIC with TLS
  EOT
  type = map(object({
    type    = string
    port    = number
    enabled = optional(bool, true)
    method  = optional(string, "2022-blake3-aes-256-gcm")
    path    = optional(string, "/ws")                  # ws only: WebSocket path
    tunnel  = optional(object({ subdomain = string })) # ws only: expose via Cloudflare Tunnel
  }))
  default = {}

  validation {
    condition     = alltrue([for s in values(var.services) : contains(["plain", "ws", "grpc", "quic"], s.type)])
    error_message = "Service type must be one of: plain, ws, grpc, quic."
  }

  validation {
    condition = alltrue([
      for name in keys(var.services) :
      can(regex("^[a-z]([-a-z0-9]{0,30}[a-z0-9])?$", name)) && name != "caddy" && !startswith(name, "cloudflared")
    ])
    error_message = "Service names must be lowercase RFC1035 labels (a-z, 0-9, '-'), and must not be 'caddy' or start with 'cloudflared'."
  }

  validation {
    condition     = alltrue([for s in values(var.services) : s.tunnel == null || s.type == "ws"])
    error_message = "Only ws services support 'tunnel'."
  }

  validation {
    condition     = alltrue([for s in values(var.services) : startswith(s.path, "/")])
    error_message = "Service 'path' must start with '/'."
  }

  # Ports Cloudflare proxies by default (protocol-agnostic check):
  # https://developers.cloudflare.com/fundamentals/reference/network-ports/
  #   HTTP:  80, 8080, 8880, 2052, 2082, 2086, 2095
  #   HTTPS: 443, 2053, 2083, 2087, 2096, 8443
  validation {
    condition = alltrue([
      for s in values(var.services) :
      contains([80, 8080, 8880, 2052, 2082, 2086, 2095, 443, 2053, 2083, 2087, 2096, 8443], s.port)
    ])
    error_message = "Service 'port' must be a Cloudflare-proxied port: 80, 8080, 8880, 2052, 2082, 2086, 2095, 443, 2053, 2083, 2087, 2096 or 8443."
  }

  # A public port may only be shared by ws services (they are multiplexed by path in Caddy)
  validation {
    condition = alltrue([
      for port, types in { for s in values(var.services) : tostring(s.port) => s.type... if s.enabled } :
      length(types) == 1 || alltrue([for t in types : t == "ws"])
    ])
    error_message = "Each port may be used by only one service, unless all services on it are of type ws."
  }
}

variable "ss_version" {
  description = "Container image tag for teddysun/shadowsocks-rust"
  type        = string
  default     = "1.24.0"
}

variable "ss_nameserver" {
  description = "DNS server used by shadowsocks-rust to resolve target hosts"
  type        = string
  default     = "8.8.8.8"
}

variable "caddy_version" {
  description = "Container image tag for Caddy (deployed only when a ws service exists)"
  type        = string
  default     = "2"
}

variable "caddy_fallback_url" {
  description = "Upstream that Caddy reverse-proxies non-proxy requests to, disguising the server as a regular website"
  type        = string
  default     = "https://example.com"
}

variable "cloudflared_version" {
  description = "Container image tag for cloudflare/cloudflared (deployed only for tunnel-enabled services); pinned for reproducible deployments"
  type        = string
  default     = "2026.12.2"
}
