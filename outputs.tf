# ==============================================================================
# OUTPUTS
# ==============================================================================

output "vm_external_ip" {
  description = "Static external IP address of the VM."
  value       = local.server_ip
}

output "service_endpoints" {
  description = "Client-facing endpoint (type, host, port) of each service."
  value       = local.client_endpoints
}

output "service_passwords" {
  description = "Generated Shadowsocks passwords, keyed by service name."
  sensitive   = true
  value       = local.service_passwords
}

output "shadowsocks_uris" {
  description = "SIP002 Shadowsocks URIs (with plugin parameters), keyed by service name."
  sensitive   = true
  value       = local.shadowsocks_uris
}

output "cloudflare_tunnel_tokens" {
  description = "Cloudflare Tunnel tokens, keyed by service name."
  sensitive   = true
  value       = { for k, t in cloudflare_zero_trust_tunnel_cloudflared.tunnel : k => t.tunnel_token }
}

output "fullchain_pem" {
  description = "Full-chain ACME certificate PEM (null when no TLS service is enabled)."
  sensitive   = true
  value       = local.acme_fullchain
}
