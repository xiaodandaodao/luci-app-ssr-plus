# luci-app-ssr-plus

基于上游 [`fw876/helloworld`](https://github.com/fw876/helloworld) v198.7 的 ShadowsocksR Plus+ 衍生版：增强 Mihomo 面板，支持自动切换、延迟可视化与**内置分流**。

![version](https://img.shields.io/badge/version-198--r2009-blue)
![license](https://img.shields.io/badge/license-GPL--3.0-green)
![upstream](https://img.shields.io/badge/upstream-v198.7-orange)

## 安装

从 [Releases](../../releases) 下载对应格式（主程序 + 中文语言包）：

```sh
# opkg（ipk）
opkg install luci-app-ssr-plus_198-r2009_all.ipk
opkg install luci-i18n-ssr-plus-zh-cn_*_all.ipk

# apk（apk-tools v3）
apk add --allow-untrusted ./luci-app-ssr-plus-198-r2009.apk
apk add --allow-untrusted ./luci-i18n-ssr-plus-zh-cn-*.apk
```

也可在 LuCI「系统 → 软件包 → 上传软件包」上传安装，装完刷新 LuCI 即可。

## 使用

打开 **LuCI → 服务 → ShadowSocksR Plus+**：

1. 「服务器」添加节点 / 订阅（Clash 节点用 Clash 订阅或本地 YAML）
2. 「客户端」选择主服务器并启动
3. 点「Mihomo 面板」打开统一面板：

| 页签 | 用途 |
|---|---|
| 代理组 | 自动选择 / 当前选中 / 实际出口 + 各节点延迟（绿 <200ms / 黄 <500ms / 橙 <1s / 红 ≥1s），支持单组 / 全部测速 |
| 客户端规则 | 按设备（IP / MAC）指定出口策略组，规则以 `SRC-IP-CIDR` 插在 Clash 规则最前 |
| 分流规则 | 内置分流（见下） |
| 自定义分流规则 | 手写 Clash 原生规则（见下） |
| 组件更新 | 在线升级内核（Xray / Mihomo / NaiveProxy）、Geo 数据与主程序，完成后自动重载 |

**Clash 自动切换**：在「服务器」勾选「Clash 自动切换」后，每个 `select` 选择器都会多一个成员相同的 `url-test` 自动组，由 Mihomo 自动挑最快的节点；面板上手选节点照旧。勾选「启动后自动应用」可让每次启动自动切到自动组。

## 内置分流

**分流规则**页签（推荐）：

- 内置 8 个服务预设：YouTube / TikTok / Telegram / Twitter (X) / Google / Cloudflare / GitHub / AI 服务（非中国大陆），选好出口策略组即生效
- 支持自定义规则：`GEOSITE` / `DOMAIN` / `DOMAIN-SUFFIX` / `DOMAIN-KEYWORD` / `DOMAIN-REGEX` / `IP-CIDR`（一条可填多个匹配内容，IPv6 自动用 `IP-CIDR6`）
- 每条规则可选出口策略、勾选启停、拖动手柄或 ↑↓ 排序；**按列表顺序匹配**
- 规则优先于「自定义分流规则」与订阅自带规则；保存后自动热重载，无需重启服务
- 已默认开启 Mihomo 域名嗅探，NAT / redir 模式下 `DOMAIN-*` 与 `GEOSITE` 规则同样生效
- 旧版「按服务分流」配置首次打开面板时自动迁移

**自定义分流规则**页签：

- 手写 Clash 原生规则（一行一条，`#` 注释），插在订阅全部规则最前，可覆盖 `GEOIP,CN` 等订阅判断
- 内置 PikPak 模板（下载域名直连，主站 / API 走指定组）
- 与「分流规则」页签互不影响，保存后同样自动热重载

## 常见问题

1. **分流规则不生效，日志里连接还是走 `Final`？**

   按顺序检查：规则目标策略组在当前配置里存在（组名变了会失效）→ 规则顺序是否被更宽的前置规则抢先（从上往下匹配，具体的放前面）→ 是否已点「保存」（保存后自动热重载）。`GEOIP,CN` 误判的网站（如 PikPak）在「自定义分流规则」里加域名规则并置顶即可覆盖。

2. **旧版「按服务分流」入口不见了？**

   已升级为「分流规则」页签，首次打开面板会自动迁移旧配置；手写的「自定义分流规则」不受影响。

3. **开了「Clash 自动切换」，但选择器里没看到自动组？**

   只对成员 ≥ 2 的 `select` 组生效（`DIRECT` / `REJECT` 与「剩余流量 / 到期时间」伪节点会被过滤）；修改后保存并重启服务生效。

4. **改完规则需要重启服务吗？**

   不需要。分流规则、自定义分流规则、客户端规则保存后都会自动热重载；组件升级完成后也会自动重载。

5. **「组件更新」里的主程序从哪升级？**

   主程序走本仓库 Releases；内核与 Geo 数据仍来自上游 `fw876/helloworld`，直连失败会自动换镜像 / 代理重试。

## 声明

- 基于上游 [`fw876/helloworld`](https://github.com/fw876/helloworld)（GPL-3.0），不是官方发布渠道，产品问题请优先反馈上游。
- 相对上游的全部改动与来源见 [ATTRIBUTION.md](./ATTRIBUTION.md)。