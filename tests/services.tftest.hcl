# Offline tests with mocked providers: `terraform init && terraform test` (Terraform >= 1.7)

mock_provider "google" {}
mock_provider "cloudflare" {}
mock_provider "acme" {}
mock_provider "tls" {}
mock_provider "local" {}
mock_provider "random" {}

variables {
  gcp_project_id        = "demo-project"
  instance_name         = "demo"
  domain                = "example.org"
  subdomain             = "edge"
  email_address         = "admin@example.org"
  cloudflare_account_id = "test-account"
}

run "mixed_services" {
  command = apply

  variables {
    services = {
      direct = { type = "plain", port = 80 }
      ws     = { type = "ws", port = 443, tunnel = { subdomain = "cdn" } }
      ws2    = { type = "ws", port = 443, path = "/v2" } # shares 443 via Caddy
      grpc   = { type = "grpc", port = 8443 }
      quic   = { type = "quic", port = 2053 }
      off    = { type = "plain", port = 8080, enabled = false }
    }
  }

  assert {
    condition     = length(output.shadowsocks_uris) == 5
    error_message = "Disabled services must not produce URIs."
  }
  assert {
    condition     = alltrue([for uri in values(output.shadowsocks_uris) : strcontains(uri, "uot=2")])
    error_message = "Every URI must enable UDP over TCP v2 (uot=2)."
  }
  assert {
    condition     = strcontains(output.shadowsocks_uris["direct"], "/?uot=2#") && strcontains(output.shadowsocks_uris["ws"], "&uot=2#")
    error_message = "uot=2 must be appended correctly with and without a plugin parameter."
  }
  assert {
    condition     = output.service_endpoints["ws"].host == "cdn.example.org" && output.service_endpoints["ws2"].host == "edge.example.org"
    error_message = "ws endpoints must use the tunnel host when a tunnel is configured, otherwise the VM subdomain."
  }
  assert {
    condition     = keys(cloudflare_zero_trust_tunnel_cloudflared.tunnel) == ["ws"]
    error_message = "Tunnels must be created only for services with a tunnel block."
  }
  assert {
    condition     = length(acme_certificate.cert) == 1 && length(cloudflare_record.dns_record) == 1
    error_message = "TLS services require the certificate and A record."
  }
}

run "plain_only_needs_no_cloudflare" {
  command = apply

  variables {
    domain   = ""
    services = { only = { type = "plain", port = 8880 } }
  }

  assert {
    condition     = length(acme_certificate.cert) == 0 && length(data.cloudflare_zone.domain) == 0
    error_message = "Plain-only deployments must not touch ACME or Cloudflare."
  }
}

run "rejects_port_conflict" {
  command = plan

  variables {
    services = {
      a = { type = "plain", port = 443 }
      b = { type = "ws", port = 443 }
    }
  }

  expect_failures = [var.services]
}

run "rejects_port_not_proxied_by_cloudflare" {
  command = plan

  variables {
    services = { a = { type = "plain", port = 8388 } }
  }

  expect_failures = [var.services]
}

run "rejects_tunnel_on_non_ws" {
  command = plan

  variables {
    services = { g = { type = "grpc", port = 8443, tunnel = { subdomain = "x" } } }
  }

  expect_failures = [var.services]
}

run "firewall_matches_service_protocols" {
  command = plan

  variables {
    services = {
      grpc = { type = "grpc", port = 8443 }
      quic = { type = "quic", port = 2053 }
    }
  }

  assert {
    condition     = toset(keys(google_compute_firewall.rules)) == toset(["allow-ssh", "allow-icmp", "svc-grpc", "svc-quic"])
    error_message = "Only baseline SSH/ICMP and per-service rules should exist."
  }
  assert {
    condition     = [for a in google_compute_firewall.rules["svc-quic"].allow : a.protocol] == ["udp"]
    error_message = "quic must only open UDP."
  }
  assert {
    condition     = google_compute_firewall.rules["allow-ssh"].source_ranges == toset(["35.235.240.0/20"])
    error_message = "SSH must default to the IAP range only."
  }
}

run "public_ip_generation_renames_address" {
  command = plan

  variables {
    services = { direct = { type = "plain", port = 80 } }
  }

  assert {
    condition     = google_compute_address.vm_static_ip.name == "demo-static-ip"
    error_message = "Generation 0 must keep the original address name."
  }
}

run "public_ip_generation_bumped" {
  command = plan

  variables {
    services             = { direct = { type = "plain", port = 80 } }
    public_ip_generation = 2
  }

  assert {
    condition     = google_compute_address.vm_static_ip.name == "demo-static-ip-2"
    error_message = "A bumped generation must produce a new address name (forcing a new IP)."
  }
}

run "public_ip_generation_rejects_negative" {
  command = plan

  variables {
    services             = { direct = { type = "plain", port = 80 } }
    public_ip_generation = -1
  }

  expect_failures = [var.public_ip_generation]
}
