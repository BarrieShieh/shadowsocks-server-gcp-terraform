# ==============================================================================
# DOCKER COMPOSE DOCUMENT
# ------------------------------------------------------------------------------
# The compose file is built as a plain HCL object and rendered with yamlencode,
# so no per-type branching is needed in a text template.
# ==============================================================================

locals {
  acme_fullchain = local.needs_cert ? "${acme_certificate.cert[0].certificate_pem}${acme_certificate.cert[0].issuer_pem}" : null
  acme_key       = local.needs_cert ? acme_certificate.cert[0].private_key_pem : null

  cert_mounts = [
    { source = "acme-crt", target = local.cert_path },
    { source = "acme-key", target = local.key_path },
  ]

  # One shadowsocks-rust container per service
  ss_containers = {
    for name, s in local.services : name => merge(
      {
        container_name = name
        image          = "teddysun/shadowsocks-rust:${var.ss_version}"
        restart        = "always"
        configs = concat(
          [{ source = "${name}-config", target = "/etc/shadowsocks-rust/config.json" }],
          s.needs_cert && !s.via_caddy ? local.cert_mounts : []
        )
      },
      # Services behind Caddy are reachable only on the internal compose network
      s.via_caddy ? {} : { ports = [for proto in s.protocols : "${s.port}:${s.port}/${proto}"] }
    )
  }

  # Caddy reverse proxy, only when at least one service is routed through it
  caddy_containers = {
    for name in(length(local.caddy_sites) > 0 ? ["caddy"] : []) : name => {
      container_name = name
      image          = "caddy:${var.caddy_version}"
      restart        = "always"
      ports          = flatten([for port in keys(local.caddy_sites) : ["${port}:${port}/tcp", "${port}:${port}/udp"]])
      configs        = concat([{ source = "caddy-config", target = "/etc/caddy/Caddyfile" }], local.cert_mounts)
    }
  }

  # One cloudflared connector per tunnel-enabled service
  cloudflared_containers = {
    for name, tunnel in cloudflare_zero_trust_tunnel_cloudflared.tunnel : "cloudflared-${name}" => {
      container_name = "cloudflared-${name}"
      image          = "cloudflare/cloudflared:${var.cloudflared_version}"
      restart        = "always"
      command        = "tunnel run"
      environment    = ["TUNNEL_TOKEN=${tunnel.tunnel_token}"]
    }
  }

  compose_configs = merge(
    { for name, cfg in local.ss_server_configs : "${name}-config" => { content = jsonencode(cfg) } },
    local.needs_cert ? {
      acme-crt = { content = local.acme_fullchain }
      acme-key = { content = local.acme_key }
    } : {},
    length(local.caddy_sites) > 0 ? {
      caddy-config = {
        content = templatefile("${path.module}/templates/Caddyfile.tftpl", {
          domain       = var.domain
          sites        = local.caddy_sites
          cert_path    = local.cert_path
          key_path     = local.key_path
          fallback_url = var.caddy_fallback_url
        })
      }
    } : {}
  )

  compose_file = yamlencode({
    services = merge(local.ss_containers, local.caddy_containers, local.cloudflared_containers)
    configs  = local.compose_configs
  })
}
