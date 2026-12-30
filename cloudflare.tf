# ==============================================================================
# CLOUDFLARE DNS & ZERO TRUST TUNNELS
# ==============================================================================

locals {
  # True when any Cloudflare API call is needed (DNS records, tunnels, DNS-01 challenge).
  # Derived from var.services directly, not local.services: the provider configuration
  # must not depend on resources (local.services embeds generated passwords).
  needs_cloudflare = anytrue([
    for svc in local.enabled_services :
    local.service_types[svc.type].needs_domain || local.service_types[svc.type].needs_cert || svc.tunnel != null
  ])

  # "" and null both mean "not provided"
  cloudflare_api_token = var.cloudflare_api_token == null ? "" : trimspace(var.cloudflare_api_token)

  cloudflare_provider_token = (
    local.cloudflare_api_token != "" ? local.cloudflare_api_token :
    local.needs_cloudflare ? null : "0000000000000000000000000000000000000000"
  )
}

data "cloudflare_zone" "domain" {
  count      = local.needs_domain || length(local.tunnel_services) > 0 ? 1 : 0
  account_id = var.cloudflare_account_id
  name       = var.domain

  lifecycle {
    precondition {
      condition     = var.domain != "" && var.cloudflare_account_id != ""
      error_message = "domain and cloudflare_account_id are required for domain-based services (ws/grpc/quic) and tunnels."
    }
  }
}

# A record <subdomain>.<domain> -> VM, used by domain-based services (ws/grpc/quic)
resource "cloudflare_record" "dns_record" {
  count   = local.needs_domain ? 1 : 0
  zone_id = data.cloudflare_zone.domain[0].id
  name    = var.subdomain
  content = local.server_ip
  type    = "A"
  ttl     = 1
  proxied = var.dns_proxied

  lifecycle {
    precondition {
      condition     = var.subdomain != ""
      error_message = "subdomain is required when a domain-based service (ws/grpc/quic) is enabled."
    }
  }
}

# ---------------------------------------------------------------------------
# One tunnel per service with a `tunnel` block
# ---------------------------------------------------------------------------

resource "random_id" "tunnel_secret" {
  for_each    = local.tunnel_services
  byte_length = 32
}

resource "cloudflare_zero_trust_tunnel_cloudflared" "tunnel" {
  for_each   = local.tunnel_services
  account_id = var.cloudflare_account_id
  name       = "${var.instance_name}-${each.key}"
  secret     = random_id.tunnel_secret[each.key].b64_std
}

resource "cloudflare_zero_trust_tunnel_cloudflared_config" "tunnel_config" {
  for_each   = local.tunnel_services
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.tunnel[each.key].id

  config {
    ingress_rule {
      hostname = each.value.tunnel_host
      path     = "^${each.value.path}"
      service  = "http://${each.key}:${each.value.port}"
    }

    # Mandatory catch-all rule
    ingress_rule {
      service = "http_status:404"
    }
  }
}

resource "cloudflare_record" "tunnel_dns_record" {
  for_each = local.tunnel_services
  zone_id  = data.cloudflare_zone.domain[0].id
  name     = each.value.tunnel.subdomain
  content  = cloudflare_zero_trust_tunnel_cloudflared.tunnel[each.key].cname
  type     = "CNAME"
  proxied  = true
}
