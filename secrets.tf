# ==============================================================================
# SECRETS GENERATION & EXPORTS
# ==============================================================================

# Random Shadowsocks key per enabled service; AEAD-2022 128-bit ciphers need 16 bytes, others 32
resource "random_id" "ss_passwords" {
  for_each = local.enabled_services

  byte_length = length(regexall("128", each.value.method)) > 0 ? 16 : 32
}

# Passwords and URIs stored together in GCP Secret Manager
resource "google_secret_manager_secret" "credentials" {
  count     = length(local.services) > 0 ? 1 : 0
  secret_id = "${var.instance_name}-credentials"

  replication {
    auto {}
  }
}

resource "google_secret_manager_secret_version" "credentials_version" {
  count  = length(local.services) > 0 ? 1 : 0
  secret = google_secret_manager_secret.credentials[0].id
  secret_data = sensitive(yamlencode({
    passwords = local.service_passwords
    uris      = local.shadowsocks_uris
  }))
}

# Local copies (owner read/write only) for convenience when running Terraform locally
resource "local_sensitive_file" "passwords_json" {
  count = length(local.services) > 0 ? 1 : 0

  filename        = "${path.module}/configs/passwords.yaml"
  file_permission = "0600"
  content         = yamlencode(local.service_passwords)
}

resource "local_sensitive_file" "shadowsocks_uris" {
  count = length(local.services) > 0 ? 1 : 0

  filename        = "${path.module}/configs/shadowsocks_uris.yaml"
  file_permission = "0600"
  content         = yamlencode(local.shadowsocks_uris)
}
