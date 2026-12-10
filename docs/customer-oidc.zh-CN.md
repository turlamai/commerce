# 客户中心与 OIDC

[English](customer-oidc.md)

Commerce 的客户中心接入标准 OIDC。身份提供商负责注册和登录界面。请为客户
应用配置 Authorization Code、PKCE S256、RS256 签名、单一客户端受众，以及
精确的 `https://<客户中心域名>/customer/callback`。身份提供商需要返回 nonce，
并支持 OIDC 的 `max_age` 和 `auth_time`。注册入口由身份提供商的登录页提供。

Commerce 将一次性登录事务绑定到浏览器，十分钟后过期。重启会失效未完成的事务。
事务状态共享前，请运行单个客户中心进程。客户中心通过私有进程管道完成 Discovery、
授权码交换和 JWKS 验签。Commerce 以 `issuer + subject` 查找稳定的内部客户 ID，
邮箱不用于判定所有权。退出会撤销 Commerce 会话。重新认证会要求提供商重新登录，
并校验本次认证时间。绑定老账户与申请恢复需要最近 300 秒内的认证，绑定还必须由
产品验证客户的现有凭据。

## 部署与验证

1. 在开发机或 CI 按目标架构编译 OIDC 程序。按照
   [配置模板](../deploy/oidc-client/client.json.example) 创建仅供服务读取的配置，
   把客户端密钥保存在该私有文件里。
2. 用独立 SQLite 数据库运行
   [客户中心示例](../examples/customer-portal-service.rkt)。示例只监听回环地址。
   实际产品绑定与恢复确认需要接入产品侧验证和交付。
3. 按[英文部署手册](customer-oidc.md#casdoor-on-one-host)
   安装并校验官方 Casdoor 预编译包。使用非 root 系统用户、独立数据库和
   [systemd 服务](../deploy/casdoor/commerce-casdoor-staging.service)，
   启用 SQLite WAL，并验证只监听回环。为内建管理员设置随机强密码，
   关闭内建应用的自助注册，移除运行配置里的初始密码，再创建专用客户应用。
4. 确认 DNS 与证书后，备份 Caddy 配置，按
   [Caddy 示例](../deploy/casdoor/Caddyfile.example) 添加独立站点，验证配置再重载。
   固定 HTTPS issuer 地址。客户中心与身份提供商使用不同主机名。
   日志应排除 OIDC 回调查询串、Cookie、令牌、凭据及正文。
5. 按[备份与恢复步骤](customer-oidc.md#database-backup-and-recovery-drill)
   配置加密 SQLite 在线备份，恢复到新路径并校验完整性后再恢复服务。异地保存独立
   备份及恢复密钥，以覆盖整机故障。Casdoor 和 Commerce 分别备份。

```sh
CGO_ENABLED=0 go -C deploy/oidc-client build -trimpath -o /tmp/commerce-oidc-client .
racket examples/customer-portal-service.rkt /path/to/isolated-commerce.db \
  https://customer.example /tmp/commerce-oidc-client /etc/commerce/oidc-client.json 18752
```

## Publy Key 交付

在同一 Unix 主机按 [Publy 部署指南](https://github.com/turlamai/publy/blob/main/deploy/README.zh-CN.md#可选的客户-api-key-恢复)
配置访问受限的 socket。用 `commerce/hosted-replay/sqlite` 的
`initialize-sqlite-hosted-replay-store!` 初始化独立 nonce 数据库，并在重启后保留。
在 `customer-portal-service.rkt` 的位置参数之前传入以下选项。

- `--publy-socket` 指向 Publy 的私有 socket，用于核验账号归属及交付 Key。
  socket 所属组仅包含两个服务账号。
- `--recovery-key`、`--recovery-nonce-db`、`--recovery-issuer` 和
  `--recovery-service-id` 配置 Publy 的独立认证回调。这五个恢复选项一起启用。
  HTTPS 代理只在内部放行 `/v1/recovery/*`，门户请求日志继续关闭或脱敏。
- 可选的 `--identity-logout` 指向 issuer 同源的身份提供方登出地址，供仍有身份会话的用户使用。

绑定需要当前产品 Key 与近期验证的登录会话。Commerce 为每个账号和更新的身份认证
持久化一次交付许可，再联系 Publy。浏览器生成不可导出的私钥并解密替换 Key，
Commerce 只接收密文。交付中断后须重新登录并申请换发，随后第一把未送达的 Key 失效。
账号恢复不授予付费权益。

## Publy 邮箱开通

用电脑打开付款页时，用手机支付宝「扫一扫」扫描二维码。
用手机打开付款页时，选择「打开支付宝 App 付款」。
如果电脑暂时无法显示二维码，可以重新加载付款方式，或在手机上继续。

Publy 采用 NowPay Direct 时，可以在配齐换 Key 参数的门户服务上加
`--publy-hosted`，并启用 OIDC 客户端的邮箱登录。门户请求 `openid email`，
要求签名后的 ID token 同时包含邮箱和 `email_verified: true`。门户会话只保存验证
结果，Commerce 用签名签发方和区分大小写的 subject 稳定识别用户。

在独立的 Casdoor 客户应用里，为该组织开启自助注册，并将登录方式设为
**Magic link → Sign in or sign up**。把可用的邮件 Provider 按 `magicLink`
规则关联到应用。自定义邮件可用 `%link`、`%code` 和 `%expireTime`，
让用户在发起登录的浏览器打开链接，或在另一台设备看邮件后回到原浏览器输入验证码。
隐藏 **Signup link** 登录项并保持自助注册开启，让首次和再次使用都走同一个邮箱入口。
配置好注册限制和必填项，让新用户用邮箱即可完成注册。切换公开购买入口前，
在实际身份服务验证首次注册、再次登录、签名邮箱声明和换 Key 时的重新身份验证。

门户通过私有 socket 获取产品账户标识，请求与已登录客户关联。付费能力继续由产品
验证 Permit 凭证后开放。已关联的账户优先使用，开通过程因服务或数据库故障中断时，
用户可用同一身份安全重试。

门户确认权益生效后，会引导用户保存 Publy Key、连接微信公众号，再选择网页排版台或
Obsidian 插件投递第一篇草稿。两种用法共用同一个账号和 Key。草稿由用户在微信后台检查并发布。
