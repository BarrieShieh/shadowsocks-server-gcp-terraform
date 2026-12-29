#!/bin/bash
# Runs on every boot. Installs Docker (once) and a compose-sync service that keeps
# the stack in sync with the compose file stored in instance metadata, so that
# `terraform apply` changes (new services, renewed certificates) are applied
# without rebooting the VM.
set -euo pipefail

# 1. Install Docker Engine and Compose plugin from the official APT repository
if ! command -v docker >/dev/null 2>&1; then
  apt-get update
  apt-get install -y ca-certificates curl gnupg
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/debian/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg
  echo \
    "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/debian \
    $(. /etc/os-release && echo "$VERSION_CODENAME") stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update
  apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin
fi

# 2. compose-sync: long-polls the metadata server and redeploys on every change
install -m 0700 -d /opt/app
cat > /usr/local/bin/compose-sync <<'SCRIPT'
#!/bin/bash
set -uo pipefail
URL="http://metadata.google.internal/computeMetadata/v1/instance/attributes/compose-file-content"
DIR=/opt/app
etag=NONE

cd "$DIR"
while true; do
  # Returns immediately for etag=NONE, otherwise blocks until the value changes (or timeout)
  if curl -sf -D headers -o docker-compose.yml.new -H "Metadata-Flavor: Google" \
       "$URL?wait_for_change=true&timeout_sec=300&last_etag=$etag"; then
    etag=$(awk 'tolower($1)=="etag:" {print $2}' headers | tr -d '\r')
    if ! cmp -s docker-compose.yml.new docker-compose.yml; then
      install -m 0600 docker-compose.yml.new docker-compose.yml
      # Config contents are not part of compose's change detection, so recreate explicitly
      docker compose up -d --force-recreate --remove-orphans \
        && echo "compose-sync: stack updated (etag $etag)"
    fi
  else
    sleep 10
  fi
done
SCRIPT
chmod 0755 /usr/local/bin/compose-sync

cat > /etc/systemd/system/compose-sync.service <<'UNIT'
[Unit]
Description=Sync docker compose stack with GCE instance metadata
After=docker.service network-online.target
Requires=docker.service
Wants=network-online.target

[Service]
ExecStart=/usr/local/bin/compose-sync
Restart=always
RestartSec=10

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable compose-sync.service
systemctl restart compose-sync.service
