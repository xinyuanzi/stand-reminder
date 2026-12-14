# FHL 接口访问异常

## 最新结果：替换为用户指定地址后

2026-11-25 22:27，按用户要求将已安装插件的 API_ROOT 改为 https://www.007.team，原脚本已备份为 generate.mjs.before-007-team.bak，Node 语法检查通过。

新地址不携带密钥访问 /v1/models 返回 HTTP 401，说明已能进入鉴权链路；插件携带已保存密钥访问同一接口返回 HTTP 403，业务错误为「API Key 所属专属分组不再允许当前用户使用」。当前阻碍已变为密钥所属分组权限，需要由用户在服务商后台选择有权限的分组或取得该分组下的新密钥。尚未执行生图请求。

以下保留旧地址的诊断记录。

核验时间：2026-11-25 22:24–22:25，中国标准时间。

## 已确认现象

- 插件 v0.3.1 已保存一个 FHL worker，尚未验证密钥有效性。
- 插件及官方仓库当前代码均将 API_ROOT 设置为 https://www.fhl.mom。
- 不携带密钥请求 GET https://www.fhl.mom/v1/models，返回 HTTP 308，Location 与请求 URL 完全相同，导致循环重定向。
- 本机直连和通过现有代理请求，上述行为相同。
- 不携带密钥请求 GET https://www.fhl.mom/v1/images/generations，也返回指向自身的 HTTP 308。此项仅验证访问路由，不代表实际执行了生图 POST 请求。
- 请求 https://fhl.mom/v1/models 返回 Cloudflare HTTP 525，表示 Cloudflare 与源站的 TLS 握手失败。
- 因接口尚未正常返回，不能据此认定密钥无效、权限不足或余额不足。

## 可复现命令（无需密钥）

```sh
curl --noproxy '*' -sS -D - --connect-timeout 8 --max-time 15 https://www.fhl.mom/v1/models -o /dev/null
curl -sS -D - --connect-timeout 8 --max-time 15 https://www.fhl.mom/v1/images/generations -o /dev/null
curl -sS -D - --connect-timeout 8 --max-time 15 https://fhl.mom/v1/models -o /dev/null
```

## 服务方需检查

1. 确认当前正式 API Base URL；如已迁移，请提供官方地址并同步插件。
2. 检查 Cloudflare 重定向规则、Worker、源站 HTTPS 强制跳转与 X-Forwarded-Proto 处理，排除将 HTTPS 请求再次重定向到自身的规则。
3. 检查源站 443 端口、SNI、证书及证书链，处理裸域名的 525 错误；具备有效源站证书后核对 Full (strict) 配置。不能只凭客户端状态确定具体错误规则。
4. 修复后先验证无凭据的 /v1/models 返回实际业务响应（例如 401），而非循环跳转；再使用合法凭据验证模型列表。

## 下一步

FHL 入口恢复或提供经确认的新地址后，重跑插件 --list-image-models；按插件首次配置流程选定全局模型，再生成哆啦 A 梦坐姿形象预览。

此说明不包含密钥，也未修改服务端、插件源代码或项目业务代码。
