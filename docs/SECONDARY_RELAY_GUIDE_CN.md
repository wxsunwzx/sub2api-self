# Sub2API 二道中转（二级聚合网关）架构评估与团队落地指南

本文档沉淀了将 `Sub2API` 作为 **“中转的中转（二级 API 聚合路由网关）”**、对上**仅放行真实 `Claude Code CLI` / `Codex CLI` 官方客户端**、对下连接第三方 API 中转商的架构评估、源码排查结论、实测踩坑经验与 60~100 人跨网研发团队的生产运维规范。

---

## 一、架构选型对比结论

### 1. 社区常见“双层拼接方案”（`Cloudflare + Nginx + New API + CPA`）的局限
- **链路冗余**：`CPA (CLI Proxy API)` 负责订阅 OAuth 转换，`New API` 负责计费发卡，多一层内部 HTTP 反代序列化开销，且跨组件难以维持精细的会话粘性（Sticky Session）。
- **常见配置隐患**：
  1. Docker Compose 中误将 `ports: - '3000'` 当作内网暴露（实际会绑定宿主机 `0.0.0.0` 随机高端口并绕过 `firewalld`）；
  2. 套用 Cloudflare 橙色云朵代理后未配置 `CF-Connecting-IP` 信任还原，导致风控限流全部误判为 CDN 节点 IP；
  3. **Cloudflare 免费版 100 秒首字节超时（HTTP 524）** 会直接掐断高推理强度模型（如长思考或大文件重构）的流式请求；
  4. Nginx 默认丢弃带下划线的请求头（如 Codex CLI 强依赖的 `session_id`），需额外显式配置 `underscores_in_headers on;`。

### 2. `Sub2API` vs `New API` vs `yetone/magpie` 在二道中转场景的定位

| 维度 | `Sub2API`（云端主力网关） | `New API` | `yetone/magpie`（客户端侧拍档） |
| :--- | :--- | :--- | :--- |
| **核心定位** | 云端多租户订阅/中转配额分发网关 | 通用商业模型聚合与发卡面板 | 个人本机/受信内网全能 Agent 网关 |
| **真实 CLI 原样透传** | **原生专精**（`anthropic_passthrough` / `openai_passthrough`） | 需走原生路由，偶发剥离新 `anthropic-beta` 头 | 默认 `user-agent=agent` 原样透传 |
| **客户端强校验拦截** | 分组级 `claude_code_only` + 账号级 `codex_cli_only` | 无内置深度 CLI System Prompt 校验 | 不做下游客户端拦截 |
| **防下游 WAF 拦截** | 内置 `tls_fingerprint`（uTLS 握手模拟）+ `header_overrides` | 不支持 TLS 指纹模拟 | 支持自定义 Header |
| **60~100 人多租户账单** | **完整支持**（PostgreSQL + Redis、分组倍率、日限额、粘性会话） | **完整支持** | 仅支持轻量 Gateway Key 限额，无多用户体系 |

> **最佳实践组合**：云端部署 `Sub2API`（前置 `Caddy` 自动 TLS + 默认保留下划线 Header + 禁用 `text/event-stream` 压缩）作为团队统一二级中转入口；开发者个人电脑可按需使用 `Magpie` 指向云端 `Sub2API` 以启用本地 `.env` 密钥隐私脱敏（Privacy Masking）。

---

## 二、下游“客户端限制校验”底层原理与透传避坑结论

### 1. 下游中转商如何识别请求是否来自真实 CLI？
主流限制客户端的中转站（基于 `CRS`、`Sub2API` 或官方 Coding Plan）通常执行四层校验：
1. **请求头校验**：强匹配 `User-Agent`（如 `^claude-cli/\d+\.\d+\.\d+` 或 `codex_cli_rs/...`），并校验 `X-App`、`anthropic-beta`、`anthropic-version` 非空。
2. **请求体指纹校验**：检查顶层 `system` 数组是否包含官方归因块 `x-anthropic-billing-header`（含 `cc_entrypoint=`）或官方提示词模板（Dice 相似度 ≥ `0.5`），同时校验 `metadata.user_id` 格式。
3. **辅助探测端点**：CLI 会高频调用 `/v1/messages/count_tokens` 及 `max_tokens=1` 探测请求。
4. **协议完整性要求**：一旦中间网关将 `/v1/messages` 转换为 OpenAI `/v1/chat/completions` 格式，`system` 结构、`cache_control` 缓存锚点与 `metadata.user_id` 会全部丢失，既触发下游 `403` 拦截，又导致 Prompt Cache 失效、Token 成本暴涨。

### 2. 二道中转实测关键结论（已端到端验证）
1. **必须启用同构协议透传（Passthrough）**：
   - Claude 渠道：平台选 `Anthropic`，类型选 `API Key`，开启 **`anthropic_passthrough = true`**。网关仅替换鉴权头（若配置了模型映射，仅原地替换字节流中的 `model` 字段），100% 保留原始请求体、`thinking` 块与 `cache_control`。
   - 实测两轮连续会话中，第一轮建立的 `21,000+` 系统提示词缓存可在第二轮 **100% 命中 `cache_read_input_tokens`**，且网关扣费金额与 `Claude Code CLI` 本地计算金额精确对齐至小数点后 8 位。
2. **下游为 OneAPI / NewAPI 变体时的鉴权头避坑（极易踩坑）**：
   - `Sub2API` 的 Anthropic `API Key` 渠道默认发送 `x-api-key: sk-...`。
   - 但市面上大量基于 OneAPI / NewAPI 搭建的下游中转站在 `/v1/models` 等端点**仅识别 `Authorization: Bearer sk-...`**，使用默认 `x-api-key` 会返回 `401 未提供令牌`。
   - **解决方案**：在账号 `extra` 配置中显式开启 **`anthropic_apikey_auth_scheme = "authorization_bearer"`**。
3. **本网关层的客户端强校验行为核实**：
   - **Claude Code**：分组开启 `claude_code_only = true`（不设兜底分组）后，普通 `curl`、调用 `/v1/chat/completions`、甚至**伪造了 `User-Agent: claude-cli/x.x.x` 但缺少真实 CLI 系统提示词与 `metadata.user_id` 的请求**均会在本网关层被直接拦截，**0 请求穿透至下游中转商**。
   - **Codex CLI（二次开发备忘）**：原生源码 `backend/internal/service/account.go` 中的 `IsCodexCLIOnlyEnabled()` 默认仅对 `OpenAI OAuth` 账号生效（`!a.IsOpenAIOAuth()` 返回 `false`）。后续接入 Codex `API Key` 下游渠道并需要强制限制客户端时，需放宽该判断至 `AccountTypeAPIKey` 并开放后台弹窗开关（注：`.env` 中的 `GATEWAY_FORCE_CODEX_CLI` 为反向兜底开关，必须保持 `false`）。

---

## 三、面向 60~100 人跨网研发团队的扩容与生产规范

当服务对象扩展至 60~100 名外部跨网访问的团队成员（预计工作日高峰 15~30 路并发 SSE 长连接）时，上线前需落实以下四项保障：

### 1. 域名解耦与 DNS 直连策略
- **正式分发前务必绑定独立域名**：避免将临时 IP 域名（如 `sslip.io`）固化进近百人的 `~/.claude/settings.json` 与 `~/.codex/config.toml`，否则后续迁移机器或更换 IP 时通知全员改配置成本极高。
- **推荐仅启用 DNS 解析（关闭免费版 Cloudflare 橙色云朵代理）**：团队直连云服务器骨干网延迟最低，且彻底规避 Cloudflare 免费版 100 秒超时（HTTP 524）截断长推理流；若确需套用 CDN 隐藏源站 IP，必须按 `deploy/EDGE_SECURITY.md` 在 Caddy 中配置 `trusted_proxies` 还原真实客户端 IP，否则 IP 限流将误伤全员。

### 2. 下游多 Key 池化与粘性排队调优
- **多 Key 分摊并发**：下游中转商通常对单 Key 限制并发（如 5~10 并发）。60~100 人使用切勿只挂单个下游 Key，建议在下游拆开创建 **3~5 个独立 Key（或接入 2 家下游互为主备）** 挂入同一 `Sub2API` 分组，单账号设置匹配的 `Concurrency`。
- **调高粘性等待队列**：在 `deploy/.env` 中将 `GATEWAY_SCHEDULING_STICKY_SESSION_MAX_WAITING` 从默认 `3` 调至 `10~15`，使同一会话的突发请求平滑排队数秒，避免因瞬时满载跳号导致下游 Prompt Cache 失效。

### 3. 成员配额风控与云账单保护
- **关闭公开自由注册**：保持 `registration_enabled = false`，通过管理员导入或邀请机制发放一人一 Key。
- **设置日限额与 RPM 上限**：为团队分组或个人 Key 设定 `daily_limit_usd` / `rate_limit_1d` 与 `rpm_limit`，防止自动化死循环脚本刷穿下游总额度。
- **云厂商流量预算告警**：百人团队高频代码上下文交互预计月公网出站流量 `50~200 GB`，需在云平台 Billing 控制台配置月度预算告警。

### 4. 容器日志轮转与不停机热备份
- **日志防爆盘**：`deploy/docker-compose.local.yml` 已为 `sub2api`、`postgres`、`redis` 配置 `json-file` 日志轮转（`50m × 3`），防止长期运行撑满服务器系统盘。
- **在线热备份**：生产运行期严禁使用 `docker compose stop` 停机打包备份（会切断在线流式连接并丢失异步结算窗口账单），统一使用 `deploy/backup-hot.sh` 配合 `crontab` 每日凌晨执行 `pg_dump -Fc` 在线热备份。
