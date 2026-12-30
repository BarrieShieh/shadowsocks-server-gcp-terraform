# ==============================================================================
# NETWORKING & FIREWALL
# ==============================================================================

locals {
  # Baseline access. GCP's implied rules already allow all egress and deny all other ingress.
  base_firewall_rules = merge(
    length(var.ssh_source_ranges) == 0 ? {} : {
      allow-ssh = {
        name          = "allow-ssh"
        description   = "SSH (default: Google IAP TCP forwarding range only)"
        source_ranges = var.ssh_source_ranges
        allow         = [{ protocol = "tcp", ports = ["22"] }]
      }
    },
    {
      allow-icmp = {
        name          = "allow-icmp"
        description   = "ICMP (ping) from anywhere"
        source_ranges = ["0.0.0.0/0"]
        allow         = [{ protocol = "icmp", ports = [] }]
      }
    }
  )

  # One ingress rule per service: only its public port and the protocols its type uses
  service_firewall_rules = {
    for name, s in local.services : "svc-${name}" => {
      name          = "allow-${name}"
      description   = "Auto-generated ingress rule for ${s.type} service: ${name}"
      target_tags   = [name]
      source_ranges = ["0.0.0.0/0"]
      allow         = [for proto in s.protocols : { protocol = proto, ports = [tostring(s.port)] }]
    }
  }

  # Precedence: baseline < service-generated < user overrides (var.firewall_rules).
  # Missing attributes are filled with the same defaults as var.firewall_rules.
  firewall_rules = {
    for key, rule in merge(local.base_firewall_rules, local.service_firewall_rules, var.firewall_rules) : key => {
      name               = coalesce(try(rule.name, null), key)
      priority           = try(rule.priority, 1000)
      description        = try(rule.description, null)
      direction          = try(rule.direction, "INGRESS")
      target_tags        = try(rule.target_tags, [])
      source_ranges      = try(rule.source_ranges, [])
      destination_ranges = try(rule.destination_ranges, [])
      action             = try(rule.action, "ALLOW")
      allow              = rule.allow
    }
  }
}

# Dedicated VPC network for workload isolation
resource "google_compute_network" "app_vpc" {
  name                    = "${var.instance_name}-vpc"
  auto_create_subnetworks = var.auto_create_subnetworks
}

resource "google_compute_firewall" "rules" {
  for_each = local.firewall_rules

  name        = "${var.instance_name}-${each.value.name}"
  network     = google_compute_network.app_vpc.name
  priority    = each.value.priority
  description = each.value.description
  direction   = each.value.direction

  # CIDR ranges only apply to the matching direction
  source_ranges      = each.value.direction == "INGRESS" && length(each.value.source_ranges) > 0 ? each.value.source_ranges : null
  destination_ranges = each.value.direction == "EGRESS" && length(each.value.destination_ranges) > 0 ? each.value.destination_ranges : null

  target_tags = length(each.value.target_tags) > 0 ? each.value.target_tags : null

  dynamic "allow" {
    for_each = each.value.action == "ALLOW" ? each.value.allow : []
    content {
      protocol = allow.value.protocol
      ports    = length(allow.value.ports) > 0 ? allow.value.ports : null
    }
  }

  dynamic "deny" {
    for_each = each.value.action == "DENY" ? each.value.allow : []
    content {
      protocol = deny.value.protocol
      ports    = length(deny.value.ports) > 0 ? deny.value.ports : null
    }
  }
}

# Static public IP for stable DNS records and client URIs.
# Bumping var.public_ip_generation changes the name, which forces a new address. The new address
# is reserved first, the VM's access config is switched to it in place, then the old one is
# released (generation 0 keeps the original name, so existing deployments are unaffected).
resource "google_compute_address" "vm_static_ip" {
  name         = var.public_ip_generation == 0 ? "${var.instance_name}-static-ip" : "${var.instance_name}-static-ip-${var.public_ip_generation}"
  region       = var.region
  network_tier = var.network_tier

  lifecycle {
    create_before_destroy = true
  }
}
