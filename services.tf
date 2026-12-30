# ==============================================================================
# SERVICE MODEL
# ------------------------------------------------------------------------------
# Each Shadowsocks endpoint is declared in var.services under a free-form name
# with a `type`. The type catalog below describes what each type requires; all
# other resources (containers, Caddy, firewall, DNS, tunnels, certificates and
# client URIs) are derived from it.
#
# Adding a new service type:
#   1. Add an entry to local.service_types.
#   2. Add its server plugin options (local.ss_server_configs) and client plugin
#      options (local.client_plugin_opts), if it uses a plugin.
#   3. Allow the type in the var.services validation (variables.tf).
# ==============================================================================

locals {
  service_types = {
    # Raw Shadowsocks without plugin; clients connect directly by IP.
    plain = {
      plugin       = null
      ss_mode      = "tcp_and_udp"
      needs_domain = false          # Requires var.domain / var.subdomain
      needs_cert   = false          # Requires the ACME wildcard certificate
      via_caddy    = false          # Published through Caddy instead of directly
      protocols    = ["tcp", "udp"] # Public protocols opened in the firewall
    }
    # v2ray-plugin WebSocket; TLS terminated by Caddy, optional Cloudflare Tunnel.
    ws = {
      plugin       = "v2ray-plugin"
      ss_mode      = "tcp_and_udp"
      needs_domain = true
      needs_cert   = true
      via_caddy    = true
      protocols    = ["tcp", "udp"]
    }
    # v2ray-plugin gRPC with TLS terminated by the plugin itself.
    grpc = {
      plugin       = "v2ray-plugin"
      ss_mode      = "tcp_only"
      needs_domain = true
      needs_cert   = true
      via_caddy    = false
      protocols    = ["tcp"]
    }
    # v2ray-plugin QUIC (UDP) with TLS; UDP relay disabled to avoid port clash.
    quic = {
      plugin       = "v2ray-plugin"
      ss_mode      = "tcp_only"
      needs_domain = true
      needs_cert   = true
      via_caddy    = false
      protocols    = ["udp"]
    }
  }

  # In-container locations of the shared ACME certificate
  cert_path = "/certs/fullchain.crt"
  key_path  = "/certs/private.key"

  domain_host = "${var.subdomain}.${var.domain}"
  server_ip   = google_compute_address.vm_static_ip.address

  # Staging ACME certificates are not trusted by clients
  client_allow_insecure = length(regexall("staging", var.acme_server_url)) > 0

  # ----------------------------------------------------------------------------
  # Normalized services: user settings + type traits + generated secrets
  # ----------------------------------------------------------------------------
  enabled_services = { for name, svc in var.services : name => svc if svc.enabled }

  services = {
    for name, svc in local.enabled_services : name => merge(svc, local.service_types[svc.type], {
      password    = random_id.ss_passwords[name].b64_std
      tunnel_host = svc.tunnel == null ? null : "${svc.tunnel.subdomain}.${var.domain}"
    })
  }

  # ----------------------------------------------------------------------------
  # Derived feature flags (which shared components are required)
  # ----------------------------------------------------------------------------
  needs_cert      = anytrue([for s in local.services : s.needs_cert])
  needs_domain    = anytrue([for s in local.services : s.needs_domain])
  tunnel_services = { for name, s in local.services : name => s if s.tunnel != null }

  # Caddy sites grouped by public port; several ws services may share a port with different paths
  caddy_sites = {
    for name, s in local.services : tostring(s.port) => { path = s.path, upstream = "${name}:${s.port}" }...
    if s.via_caddy
  }

  # ----------------------------------------------------------------------------
  # Server side: shadowsocks-rust config.json per service
  # ----------------------------------------------------------------------------
  ss_server_configs = {
    for name, s in local.services : name => merge(
      {
        server      = "0.0.0.0"
        server_port = s.port
        method      = s.method
        password    = s.password
        mode        = s.ss_mode
        nameserver  = var.ss_nameserver
      },
      s.plugin == null ? {} : {
        plugin = s.plugin
        plugin_opts = {
          ws   = "server;path=${s.path}"
          grpc = "server;mode=grpc;tls;host=${local.domain_host};cert=${local.cert_path};key=${local.key_path}"
          quic = "server;mode=quic;host=${local.domain_host};cert=${local.cert_path};key=${local.key_path}"
        }[s.type]
      }
    )
  }

  # ----------------------------------------------------------------------------
  # Client side: endpoint + SIP002 URI per service
  # ----------------------------------------------------------------------------
  client_endpoints = {
    for name, s in local.services : name => {
      type = s.type
      # Tunnel endpoints are always served by Cloudflare on 443
      host = s.tunnel_host != null ? s.tunnel_host : (contains(["ws", "grpc"], s.type) ? local.domain_host : local.server_ip)
      port = s.tunnel_host != null ? 443 : s.port
    }
  }

  client_plugin_opts = {
    for name, s in local.services : name => s.plugin == null ? null : join(";", compact([
      s.plugin,
      local.client_allow_insecure ? "allowInsecure=true" : "",
      s.type == "ws" ? "mux=true" : "",
      s.type == "ws" ? "path=${s.path}" : "",
      "host=${s.tunnel_host != null ? s.tunnel_host : local.domain_host}",
      "mode=${s.type == "ws" ? "websocket" : s.type}",
      "tls=true",
    ]))
  }

  # SIP002 query parameters per service. `uot=2` asks clients to enable
  # UDP over TCP (version 2), so UDP is tunnelled through the TCP connection.
  client_query_params = {
    for name, s in local.services : name => join("&", compact([
      local.client_plugin_opts[name] == null ? "" : "plugin=${urlencode(local.client_plugin_opts[name])}",
      "uot=2",
    ]))
  }

  shadowsocks_uris = {
    for name, ep in local.client_endpoints : name => format("ss://%s@%s:%d/?%s#%s",
      base64encode("${local.services[name].method}:${local.services[name].password}"),
      ep.host,
      ep.port,
      local.client_query_params[name],
      urlencode("${var.gcp_project_id}-${var.instance_name}-${name}")
    )
  }

  service_passwords = { for name, s in local.services : name => s.password }
}
