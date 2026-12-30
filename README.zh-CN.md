# 使用 Terraform 在 GCP 上部署 Shadowsocks 服务器

[English](README.md) | 简体中文

使用 Terraform 将一个或多个 [Shadowsocks](https://shadowsocks.org/) 端点（plain、WebSocket、gRPC、
QUIC，可选通过 Cloudflare Tunnel 发布）部署到一台 Google Compute Engine 虚拟机上。每个部署由一个
简短的 `.tfvars` 文件描述。

---

## 目录

- [工作原理](#工作原理)
- [配置部署](#配置部署)
- [手动执行 Terraform](#手动执行-terraform)
- [客户端凭据](#客户端凭据)
- [运维](#运维)
- [开发](#开发)
- [CI 与发布](#ci-与发布)
- [销毁](#销毁)

---

## 工作原理

```
                  ┌──────────────── GCE VM (Debian 12, Docker Compose) ────────────────┐
 client ──IP────▶ │  plain / quic        shadowsocks-rust containers                   │
 client ──CF────▶ │  caddy :443 ──path──▶ ws containers (v2ray-plugin, WebSocket)      │
 client ──CF────▶ │  grpc :8443          shadowsocks-rust + v2ray-plugin (TLS)         │
 client ──CF────▶ │  cloudflared ──────▶ ws container  (Cloudflare Tunnel, no inbound) │
                  │  compose-sync: redeploys when instance metadata changes            │
                  └────────────────────────────────────────────────────────────────────┘
```

- 只需声明 **services**（名称 + 类型 + 端口），其余内容均自动推导：容器、Caddy 配置、防火墙规则、
  Cloudflare DNS 记录和隧道、Let's Encrypt 通配符证书、密码以及客户端 URI。
- 渲染后的 `docker-compose.yml` 保存在虚拟机元数据中。虚拟机上的 `compose-sync` 服务会监听其变化，
  因此每次 `terraform apply`（新增服务、证书续期）都会在不重启虚拟机的情况下生效。
- 密码和 SIP002 客户端 URI 保存在 **Secret Manager**（`<instance>-credentials`）中。
- 状态保存在 **HCP Terraform** 中，每个实例一个 workspace（`<project>-<instance>`）。

---

## 配置部署

一个部署就是一个 `.tfvars` 文件。实例名通过 `instance_name` 单独传入（小写 RFC 1035 标签，最多 30
个字符），它既是虚拟机的主机名，也是所有资源名称的前缀。

### 示例

```hcl
gcp_project_id  = "my-gcp-project"
domain          = "example.com"
subdomain       = "edge"                                           # A record edge.example.com -> VM
email_address   = "admin@example.com"                              # Let's Encrypt account
acme_server_url = "https://acme-v02.api.letsencrypt.org/directory" # default is staging

/*
  Cloudflare proxied ports:
  - HTTP:  80, 8080, 8880, 2052, 2082, 2086, 2095
  - HTTPS: 443, 2053, 2083, 2087, 2096, 8443
*/
services = {
  direct = { type = "plain", port = 80 }

  ws-cdn = {
    type   = "ws"
    port   = 443
    path   = "/ws"
    tunnel = { subdomain = "cdn" }                 # cdn.example.com via Cloudflare Tunnel
  }
  ws-alt = { type = "ws", port = 443, path = "/alt" } # shares :443 with ws-cdn, routed by path

  grpc = { type = "grpc", port = 8443 }
  quic = { type = "quic", port = 2053, enabled = false }
}
```

Cloudflare Account ID 和 API token 属于 Cloudflare 账号而不是某个部署，通过
`TF_VAR_cloudflare_account_id` / `TF_VAR_cloudflare_api_token` 传入（见[其他变量](#其他变量)）。

只包含 `plain` 服务的部署完全不需要域名、Cloudflare 或证书相关的配置。

### Services

`services` 是一个可自由命名的端点映射。名称会用作容器名、防火墙规则和网络标签以及隧道名；`type`
决定协议，因此同一类型可以有多个服务并存。

| type | 传输方式 | 客户端连接地址 | 开放协议 | 需要域名 + 证书 |
|---|---|---|---|---|
| `plain` | 原生 Shadowsocks | 虚拟机 IP | tcp + udp | 否 |
| `ws` | v2ray-plugin WebSocket，由 Caddy 终止 TLS | `<subdomain>.<domain>` 或隧道主机名 | tcp + udp（Caddy） | 是 |
| `grpc` | v2ray-plugin gRPC + TLS | `<subdomain>.<domain>` | tcp | 是 |
| `quic` | v2ray-plugin QUIC + TLS | 虚拟机 IP（SNI 为 `<subdomain>.<domain>`） | udp | 是 |

| 字段 | 默认值 | 说明 |
|---|---|---|
| `type` | 必填 | `plain`、`ws`、`grpc` 或 `quic` |
| `port` | 必填 | 公网端口，无论何种类型都必须是 Cloudflare 默认代理的端口之一（HTTP：80、8080、8880、2052、2082、2086、2095；HTTPS：443、2053、2083、2087、2096、8443）。只有 `ws` 服务可以共用端口（按 `path` 路由） |
| `enabled` | `true` | 设为 `false` 时保留定义但不部署 |
| `method` | `2022-blake3-aes-256-gcm` | Shadowsocks 加密方式，密钥长度据此推导 |
| `path` | `/ws` | 仅 `ws`：WebSocket 路径 |
| `tunnel` | `null` | 仅 `ws`：`{ subdomain = "x" }` 表示通过 Cloudflare Tunnel 发布该服务 |

自动推导的内容：**Caddy**（存在任意 `ws` 服务时）、每个隧道一个 **cloudflared** 连接器、**通配符
证书**和 **A 记录**（存在任意 `ws`/`grpc`/`quic` 服务时）。非法组合（未知类型、端口不在 Cloudflare
列表中、端口冲突、在非 `ws` 服务上使用 `tunnel`、缺少域名）会在 plan 阶段报错。

### 其他变量

| 变量 | 默认值 | 说明 |
|---|---|---|
| `gcp_project_id` | 必填 | 目标 GCP 项目 |
| `instance_name` | `docker-compose-vm` | 虚拟机主机名和资源名称前缀 |
| `region` / `zone` | `us-west1` / `us-west1-c` | 虚拟机位置 |
| `machine_type` | `e2-micro` | 虚拟机规格 |
| `network_tier` | `STANDARD` | `STANDARD` 或 `PREMIUM` |
| `public_ip_generation` | `0` | 增大该值即可为虚拟机更换新的静态公网 IP（见[运维](#运维)） |
| `enable_deletion_protection` | `false` | 开启虚拟机删除保护 |
| `acme_server_url` | Let's Encrypt **staging** | 使用 `https://acme-v02.api.letsencrypt.org/directory` 获取受信任证书。使用 staging 时，客户端 URI 会带上 `allowInsecure=true` |
| `dns_proxied` | `true` | A 记录是否经过 Cloudflare 代理 |
| `ssh_source_ranges` | `["35.235.240.0/20"]` | 允许 SSH 的来源；默认仅 IAP，`[]` 表示禁用 SSH |
| `firewall_rules` | `{}` | 额外的防火墙规则；键名与内置规则（`allow-ssh`、`allow-icmp`、`svc-<name>`）相同时会覆盖内置规则 |
| `caddy_fallback_url` | `https://example.com` | Caddy 对非代理请求返回的站点（伪装） |
| `ss_version`、`caddy_version`、`cloudflared_version` | 已固定 | 容器镜像标签 |
| `cloudflare_account_id` | `""` | `domain` 所属的 Cloudflare 账号，`ws` / `grpc` / `quic` 需要；通过 `TF_VAR_cloudflare_account_id` 传入 |
| `cloudflare_api_token` | 占位值 | 敏感变量；通过 `TF_VAR_cloudflare_api_token` 传入 |
| `gcp_sa_key` | `null` | 敏感变量；可选的服务账号 JSON 密钥，未设置时使用 Application Default Credentials |

### 防火墙

只存在以下入站规则；GCP 的隐含规则会拒绝其他所有入站流量并允许所有出站流量：

- `allow-ssh`：来自 `ssh_source_ranges` 的 tcp/22（默认仅 IAP）
- `allow-icmp`：ping
- `svc-<name>`：服务端口，仅开放其类型对应的协议（见上表）

---

## 手动执行 Terraform

### 前置条件

- **工具**：`.terraform-version` 中指定版本的 Terraform（[tfenv](https://github.com/tfutils/tfenv)
  会自动安装）、`gcloud` CLI，以及读取客户端凭据时可选的 `yq` / `qrencode`。
- **Google Cloud**：一个已开通结算的项目，并启用以下 API：

  ```bash
  gcloud services enable compute.googleapis.com secretmanager.googleapis.com iap.googleapis.com \
    --project=<PROJECT_ID>
  ```

  你的账号需要在该项目上拥有 **Compute Admin** 和 **Secret Manager Admin** 角色（项目 Owner 已包含）。
- **Cloudflare**（仅 `ws` / `grpc` / `quic` 需要）：域名已添加到 Cloudflare，记下其 **Account ID**
  （域名 *Overview* 页面），并创建一个 **API token**（*My Profile → API Tokens → Create custom
  token*），权限为：
  - Zone → **Zone : Read** 和 **DNS : Edit**（DNS 记录 + ACME DNS-01 验证）
  - Account → **Cloudflare Tunnel : Edit**（仅当有服务使用 `tunnel` 时）
- **HCP Terraform**：一个组织（例如 `hcp_coding`）。`versions.tf` 中的 `cloud` 块将状态保存在该组织，
  并选择带有 `statefile` 标签的 workspace。

### 1. 登录认证

```bash
gcloud auth login
gcloud auth application-default login   # Google provider 使用的凭据
terraform login                         # HCP Terraform token，保存在 ~/.terraform.d/credentials.tfrc.json

export TF_CLOUD_ORGANIZATION=<hcp-organization>
export TF_VAR_cloudflare_account_id=<cloudflare-account-id>   # 仅含 plain 服务时可省略
export TF_VAR_cloudflare_api_token=<cloudflare-token>         # 仅含 plain 服务时可省略
```

如需使用服务账号密钥而不是你自己的账号，设置 `export TF_VAR_gcp_sa_key="$(cat key.json)"`。

### 2. 选择 workspace

每个实例都需要独立的 workspace；如果 workspace 名称不以 `-<instance>` 结尾，虚拟机资源会拒绝
plan。请使用 `<project>-<instance>`：

```bash
terraform init

# 仅首次：在 HCP Terraform 中创建带 statefile 标签的 workspace
terraform workspace new <PROJECT_ID>-<instance>
# 之后：terraform workspace select <PROJECT_ID>-<instance>   （或 export TF_WORKSPACE=...）
```

新建的 workspace 会继承组织的默认执行模式。请将其改为 **Local**（workspace *Settings → General →
Execution Mode → Local*），这样 Terraform 在本机使用你的凭据执行，HCP Terraform 只负责保存状态。

### 3. Plan 与 Apply

```bash
TFVARS=path/to/<instance>.tfvars
INSTANCE=<instance>

terraform plan  -var-file=$TFVARS -var instance_name=$INSTANCE -out=tfplan
terraform apply tfplan
rm tfplan   # plan 文件中包含明文密钥
```

apply 之前请先检查 plan。本仓库已在 git 中忽略 `*.tfvars`，因此不会被误提交。

```bash
terraform output                 # vm_external_ip、service_endpoints（敏感值会被隐藏）
```

---

## 客户端凭据

密码和 SIP002 `ss://` URI 保存在 Secret Manager（`<instance>-credentials`）中。它们同时也是敏感的
Terraform 输出（`terraform output -json shadowsocks_uris`），但推荐从 Secret Manager 读取：

```bash
SECRET=<instance>-credentials PROJECT=<PROJECT_ID>

# 所有 URI（需要 yq：brew install yq）
gcloud secrets versions access latest --secret=$SECRET --project=$PROJECT | yq '.uris'

# 单个 URI，例如 "ws" 服务
gcloud secrets versions access latest --secret=$SECRET --project=$PROJECT | yq -r '.uris.ws'

# 生成二维码供手机客户端扫描（需要 qrencode：brew install qrencode）
gcloud secrets versions access latest --secret=$SECRET --project=$PROJECT | yq -r '.uris.ws' | qrencode -t ansiutf8
```

读取需要 `roles/secretmanager.secretAccessor`（项目 Owner 已包含），并会记录在 Cloud Audit Logs
中。在控制台中：*Security → Secret Manager → `<instance>-credentials` → Versions → ⋮ → View
secret value*。

---

## 运维

```bash
# 通过 IAP SSH 登录（需要 roles/iap.tunnelResourceAccessor 或项目 Owner）
gcloud compute ssh <instance> --zone=us-west1-c --tunnel-through-iap --project=<PROJECT_ID>

# 首次启动：Docker 安装日志
sudo journalctl -u google-startup-scripts.service -f

# terraform apply 触发的服务栈更新
sudo journalctl -u compose-sync.service -f
sudo docker compose -f /opt/app/docker-compose.yml ps
```

- **修改服务**：编辑 tfvars 文件后重新执行 plan/apply；`compose-sync` 会在几秒内将新的 compose
  文件应用到运行中的虚拟机。
- **证书续期**：当 Let's Encrypt 证书距离过期不足 30 天时，`terraform apply` 会自动续期。请至少
  每月执行一次 `apply`。
- **更换公网 IP**（例如当前 IP 被封锁）：在 tfvars 文件中增大 `public_ip_generation`（`0` → `1` → `2` …）
  后执行 plan/apply。Terraform 会先申请新的静态 IP，原地将虚拟机切换到新 IP（中断数秒，无需重启），
  再释放旧 IP。Cloudflare A 记录和 `shadowsocks_uris` 会自动更新；通过 IP 直连的 `plain` 客户端需要
  重新导入新的 URI。旧 IP 释放后无法找回。

---

## 开发

```bash
terraform fmt -check -recursive
terraform init -backend=false && terraform validate
tflint --init && tflint   # 规则见 .tflint.hcl
terraform test            # 离线运行，使用 mock provider（Terraform >= 1.7）
```

以上正是 CI 执行的步骤。Terraform 版本固定在 `.terraform-version` 中（本地由 tfenv 自动读取，CI 也
从中读取），因此本地、CI 和部署始终使用同一版本。

Provider 版本锁定在 `.terraform.lock.hcl` 中。修改 provider 后，请为 CI 和本地平台更新锁文件：

```bash
terraform providers lock -platform=linux_amd64 -platform=darwin_arm64
```

### 代码结构

| 路径 | 职责 |
|---|---|
| `services.tf` | 服务类型目录、规范化后的服务、服务端配置、客户端 URI |
| `compose.tf` | Docker Compose 文档（用 HCL 构建，通过 `yamlencode` 渲染） |
| `network.tf` | VPC、防火墙规则、静态 IP |
| `compute.tf` | 虚拟机以及按实例隔离的 workspace 校验 |
| `certificate.tf` | Let's Encrypt 通配符证书（通过 Cloudflare 完成 DNS-01） |
| `cloudflare.tf` | DNS 记录和 Zero Trust 隧道 |
| `secrets.tf` | 密码和 Secret Manager secret |
| `templates/` | Caddyfile 模板和虚拟机启动脚本（Docker + compose-sync） |
| `tests/` | `terraform test` 用例 |
| `.github/workflows/` | CI + 发布以及 PR 标签 workflow（见下文） |
| `.terraform-version` | 全局使用的 Terraform 版本 |

### 新增服务类型

1. 在 `services.tf` 的 `local.service_types` 中添加条目（插件、模式、协议，以及是否需要域名、证书
   或 Caddy）。
2. 添加其服务端插件参数（`local.ss_server_configs`）和客户端插件参数（`local.client_plugin_opts`）。
3. 在 `variables.tf` 的 `services` 校验中允许该类型，并添加测试用例。

---

## CI 与发布

| Workflow | 触发条件 | 作用 |
|---|---|---|
| [`ci.yml`](.github/workflows/ci.yml) | 每次 push（所有分支）、来自 fork 的 PR | **checks**：fmt、validate、tflint、`terraform test`。仅在 `main` 上、checks 通过后执行 **release** |
| [`pr-labels.yml`](.github/workflows/pr-labels.yml) | 指向 `main` 的 PR | 要求有且仅有一个发布标签 |

合并到 `main` 的提交只测试一次，发布正是基于这个经过测试的提交。

### 版本规则

发布遵循[语义化版本](https://semver.org/lang/zh-CN/)，由每个 PR 上的**唯一一个**标签决定：

| 标签 | 合并后的效果 | 示例 |
|---|---|---|
| `release:major` | 不兼容变更 | `v1.4.2` → `v2.0.0` |
| `release:minor` | 向后兼容的新功能 | `v1.4.2` → `v1.5.0` |
| `release:patch` | 修复或维护 | `v1.4.2` → `v1.4.3` |
| `release:skip` | 不发布（仅文档、CI） | — |

合并提交通过 CI 后，release job 会找到对应的已合并 PR，读取其标签，在该提交上创建标签 `vX.Y.Z`，并
发布带有自动生成说明（按 `.github/release.yml` 分组）的 GitHub Release。首个版本从 `v0.0.0` 起算。
不是来自 PR 的直接 push 到 `main` 不会创建发布。

### 仓库一次性设置

本仓库的 workflow 不需要任何 secret：发布使用 workflow 自带的 `GITHUB_TOKEN` 创建。只需一次性设置
标签和分支保护：

```bash
# 发布标签
gh label create release:major --color B60205 --description "Breaking change: bump major version"
gh label create release:minor --color 0E8A16 --description "New feature: bump minor version"
gh label create release:patch --color 1D76DB --description "Fix or maintenance: bump patch version"
gh label create release:skip  --color CCCCCC --description "Do not publish a release"
```

然后保护 `main`（*Settings → Branches* 或 *Rules → Rulesets*）：要求通过 PR 合并，并要求状态检查
**`Checks`** 和 **`Release label`** 通过。

---

## 销毁

```bash
terraform workspace select <PROJECT_ID>-<instance>
terraform plan -destroy -var-file=$TFVARS -var instance_name=$INSTANCE -out=tfplan
terraform apply tfplan && rm tfplan
```

apply 之前请检查销毁计划。HCP Terraform workspace 会保留（为空），之后可在 HCP Terraform 界面中删除。

---

## 许可证

MIT，见 [LICENSE](LICENSE)。
