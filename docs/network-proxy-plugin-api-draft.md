# Morning Mist 网络节点插件接入说明

桌面端已实现临时代理和用户授权确认。账号授权码签发、真实节点及流量结算仍需后端接入。范围为桌面端使用应用代理的请求，不修改操作系统代理，不承诺覆盖 SSH 远端、所有终端命令或其他应用。流量按用户账号独立结算，与模型 Token 额度分开。

## 现有能力

- 设置 → 网络支持系统、手动 HTTP 代理和关闭。可先手动指定插件的本机 HTTP 代理来验证转发。支持 HTTPS 目标经 HTTP CONNECT 访问，不能直接填写 SOCKS 节点。
- 插件可以使用 openUrl、promptForm、getSecret、setSecret、deleteSecret、reportAccountsUpdated、reportStatusUpdated、reportQuotaUpdated。proxyEnv 是宿主下发的代理环境，modelProxy 是模型调用接口。
- 额度展示可用 PluginQuotaBucket.remainingFraction（0 到 1），精确字节数、节点名称和统计时间用状态卡显示。总量为零时避免除法，不把未知额度显示成无限。

## 宿主 SDK

在 package.json 的 baocode 对象中声明 `"providesNetworkProxy": true`。使用 `ctx.networkProxy`，旧版宿主可能没有此属性。RPC 方法为 `host/networkProxy`。宿主从本机插件进程确定调用者身份，远端插件无权调用。每次启用或切换都需用户确认。

```ts
interface NetworkProxyHost {
  state(): Promise<{active: boolean; ownedByCaller: boolean; nodeId?: string}>;
  authorize(): Promise<{code: string; expiresAt: string}>;
  activate(input: {
    port: number;
    proof: string;
    nodeId: string;
    expiresAt: string;
  }): Promise<{leaseId: string}>;
  deactivate(leaseId: string): Promise<void>;
}
```

- authorize 预留给 Morning Mist 账号。当前未配置 issueCode，调用返回 NETWORK_AUTH_NOT_CONFIGURED。后续由服务端签发一次性授权码，绑定用户、插件、设备和用途。独立登录可以改用浏览器授权。插件不接收主账号密码、Cookie 或长期登录令牌。
- activate 仅允许 127.0.0.1 的有效监听端口。端口范围 1024 至 65535，nodeId 为 1 至 80 位英文字母、数字、点、下划线或短横线。expiresAt 采用 UTC ISO 8601，最长 24 小时。插件先验证节点可用。宿主经用户同意后验证监听端口，再临时覆盖 NetworkProxy。拒绝抢占其他插件的有效租约。原设置保持不变。节点凭证不能写入 http.proxy 或 proxyEnv。
- 切换节点时先连通新节点再切换新请求，旧连接按策略排空。节点连接和服务端管理请求不得回到本地代理形成循环。限额耗尽、节点掉线时暂停代理请求并提示用户，避免静默直连。用户主动断开、退出账号或禁用插件时释放租约并恢复当前设置。插件进程退出或租约到期时宿主自动恢复原网络设置。该功能不是系统级断网保护。
- 同一插件重复释放当前租约应幂等。旧租约不能覆盖后续用户设置或解除其他租约。环境变量只在进程支持更新时即时生效，其他进程需要重新启动。

## 端口验证与调用顺序

1. 插件仅在 127.0.0.1 启动 HTTP 代理，支持 HTTPS CONNECT。每次连接生成 32 字节随机值，编码为 64 位小写十六进制 proof。它仅用于本机端口验证，不得使用用户令牌或节点密码。
2. 本机监听器收到 `GET /.well-known/morning-mist-proxy` 时，在 3 秒内返回 HTTP 204，响应头 `X-Morning-Mist-Proof` 为 proof。不要将这个路径转发到外网。宿主不向被验证端口发送 proof，也不跟随重定向。
3. 调用 `const {leaseId} = await ctx.networkProxy.activate({port, proof, nodeId, expiresAt})`。成功后保存 leaseId 在内存中。拒绝、超时、端口验证失败时关闭新监听器，原租约不变。
4. 调用 `await ctx.networkProxy.deactivate(leaseId)` 再关闭本地监听器。用户也能在设置 → 网络中断开。插件通过 state() 核对当前归属。其他插件无法读取节点编号或解除租约。
5. 网络节点插件自行处理管理连接和隧道连接，避免使用自身代理。流量统计在服务端完成，插件用 reportQuotaUpdated 和 reportStatusUpdated 展示。

## 建议新增服务端 API

所有管理请求走 HTTPS。用户身份从鉴权信息解析，客户端不提交用户 ID 指定扣费对象。

| 方法与路径 | 请求参数 | 成功响应核心字段 |
|---|---|---|
| POST /v1/network/token | code | accessToken、expiresAt |
| GET /v1/network/nodes | 无 | nodes 数组，每项含 id、name、region、status、可选的倍率 multiplier |
| GET /v1/network/quota | 无 | totalBytes、usedBytes、remainingBytes、resetsAt、asOf |
| POST /v1/network/sessions | nodeId，请求头 Idempotency-Key | sessionId、gateway、短期节点凭证、expiresAt |
| POST /v1/network/sessions/{id}/renew | 请求头 Idempotency-Key | 新凭证、expiresAt |
| DELETE /v1/network/sessions/{id} | 无 | 204，重复断开不重复扣费 |
| GET /v1/network/usage | from、to、可选 cursor | items、nextCursor，按节点和时间段列出 upBytes、downBytes、chargedBytes |

时间使用 UTC ISO 8601。网关只接受当前会话、指定节点有效的短期凭证。节点协议和 gateway 字段结构需与实际节点系统确定。服务端校验套餐、节点权限、并发数和剩余额度。网关根据实际转发量计量，按会话和计量序号去重，多设备共享额度时由服务端原子扣减。客户端只展示统计，不决定扣费。计费方向、倍率、重置周期和断线结算方式需在套餐中明确。

建议错误码包括 401 AUTH_EXPIRED、403 NODE_FORBIDDEN、403 QUOTA_EXHAUSTED、409 SESSION_LIMIT、429 RATE_LIMITED 和 503 NODE_UNAVAILABLE。限流响应可附 Retry-After。后台统计异常与额度耗尽要分别显示。
