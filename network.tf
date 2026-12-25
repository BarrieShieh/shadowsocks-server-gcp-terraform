# ==============================================================================
# NETWORKING & FIREWALL
# ==============================================================================

locals {
  # One ingress rule per service, targeting the VM via a network tag named after the service
  service_firewall_rules = {
    for name, s in local.services : "svc-${name}" => {
      name               = "allow-${name}"
      priority           = 1000
      description        = "Auto-generated ingress rule for ${s.type} service: ${name}"
      direction          = "INGRESS"
      target_tags        = [name]
      source_ranges      = ["0.0.0.0/0"]
      destination_ranges = []
      action             = "ALLOW"
      allow = [
        { protocol = "tcp", ports = [tostring(s.port)] },
        { protocol = "udp", ports = [tostring(s.port)] },
      ]
    }
  }

  # Precedence: defaults < service-generated < user overrides
  firewall_rules = merge(
    var.default_firewall_rules,
    local.service_firewall_rules,
    var.firewall_rules
  )
}

# Dedicated VPC network for workload isolation
resource "google_compute_network" "app_vpc" {
  name                    = "${var.instance_name}-vpc"
  auto_create_subnetworks = var.auto_create_subnetworks
}

resource "google_compute_firewall" "rules" {
  for_each = local.firewall_rules

  name        = "${var.instance_name}-${coalesce(each.value.name, each.key)}"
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

# Static public IP for stable DNS records and client URIs
resource "google_compute_address" "vm_static_ip" {
  name         = "${var.instance_name}-static-ip"
  region       = var.region
  network_tier = var.network_tier
}
