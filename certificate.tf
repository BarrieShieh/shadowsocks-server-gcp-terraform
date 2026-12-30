# ==============================================================================
# ACME WILDCARD CERTIFICATE
# ------------------------------------------------------------------------------
# Issued only when at least one service type needs TLS (see local.needs_cert).
# ==============================================================================

resource "tls_private_key" "acme_account_key" {
  count     = local.needs_cert ? 1 : 0
  algorithm = "RSA"
  rsa_bits  = 4096
}

resource "acme_registration" "reg" {
  count           = local.needs_cert ? 1 : 0
  account_key_pem = tls_private_key.acme_account_key[0].private_key_pem
  email_address   = var.email_address

  lifecycle {
    precondition {
      condition     = var.email_address != ""
      error_message = "email_address is required when a TLS-based service (ws/grpc/quic) is enabled."
    }
  }
}

# Wildcard certificate via Cloudflare DNS-01 challenge
resource "acme_certificate" "cert" {
  count                        = local.needs_cert ? 1 : 0
  account_key_pem              = acme_registration.reg[0].account_key_pem
  common_name                  = var.domain
  subject_alternative_names    = ["*.${var.domain}"]
  disable_complete_propagation = var.acme_disable_complete_propagation

  # Without an explicit token, lego reads CF_DNS_API_TOKEN / CLOUDFLARE_DNS_API_TOKEN
  # from the environment
  dns_challenge {
    provider = "cloudflare"
    config = local.cloudflare_api_token != "" ? {
      CF_DNS_API_TOKEN = local.cloudflare_api_token
    } : {}
  }

  lifecycle {
    precondition {
      condition     = var.domain != ""
      error_message = "domain is required when a TLS-based service (ws/grpc/quic) is enabled."
    }
  }
}
