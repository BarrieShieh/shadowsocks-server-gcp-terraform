# ==============================================================================
# COMPUTE ENGINE WORKLOAD
# ==============================================================================

resource "google_compute_instance" "app_vm" {
  name                      = var.instance_name
  machine_type              = var.machine_type
  zone                      = var.zone
  allow_stopping_for_update = true
  deletion_protection       = var.enable_deletion_protection

  # Network tags referenced by all firewall rules
  tags = distinct(flatten([for rule in local.firewall_rules : rule.target_tags]))

  boot_disk {
    initialize_params {
      image = "${var.boot_disk_project}/${var.boot_disk_family}"
      size  = var.boot_disk_size
      type  = var.boot_disk_type
    }
  }

  network_interface {
    network = google_compute_network.app_vpc.name
    access_config {
      nat_ip       = google_compute_address.vm_static_ip.address
      network_tier = var.network_tier
    }
  }

  metadata = {
    "compose-file-content" = sensitive(local.compose_file)
  }

  # Installs Docker and starts the compose stack on every boot
  metadata_startup_script = file("${path.module}/templates/startup.sh")

  lifecycle {
    # Each instance must have its own state (workspace "<project>-<instance>"). Deploying an
    # instance into another instance's workspace would plan to replace that instance.
    precondition {
      condition = (
        terraform.workspace == "default" ||
        terraform.workspace == var.instance_name ||
        endswith(terraform.workspace, "-${var.instance_name}")
      )
      error_message = "Workspace \"${terraform.workspace}\" does not belong to instance \"${var.instance_name}\". Use a dedicated workspace named \"<project>-${var.instance_name}\"."
    }
  }
}
