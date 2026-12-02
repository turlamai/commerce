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
