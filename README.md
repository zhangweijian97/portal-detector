# portal-detector（中文说明）

## 是什么

一个 macOS 后台小工具：连上需要网页认证的 WiFi（captive portal，咖啡馆、酒店、机场常见）时，系统有时不会自动弹出认证页。它在网络配置变化后自动探测当前网络是不是这类网络，确认后用默认浏览器打开认证页，省掉手动输网址那一步。

## 原理

把探测域名 captive.apple.com 交给**本网络 DHCP 下发的 DNS** 解析，再**绑定物理网卡**直接请求探测页——请求走接口作用域路由，不经过 TUN 代理，所以与代理软件无关、开着代理也能正确判断。

## 已实测的场景

- 2026-12-15，macOS：连上需要网页认证的咖啡馆 WiFi，代理软件保持开启；探测器自动识别 portal 并打开认证页，认证后网络恢复。日志读数：`opened portal ...` → `probe ok (Success)`。
- 覆盖：HTTP 拦截型 portal；代理软件开启。
- 尚未单独实测：代理软件关闭；DNS 劫持型 portal。

## 安装

```bash
bash install.sh install
```

安装会在 `~/Library/LaunchAgents/` 下渲染并加载 `com.portal-detector.plist`（launchd 用户代理）：网络配置变化时触发一次，另外每 60 秒巡检一次。不需要 sudo。

## 卸载

```bash
bash install.sh uninstall
```

## 怎么判断它在工作 / 没工作

看日志 `~/.local/state/portal-detector/detector.log`：

- 正常网络：每次探测写一行 `probe ok (Success)`，说明探测通路正常。
- 认到 portal：写一行 `opened portal url=...`，同时浏览器打开认证页。
- 连上 portal 之后日志里**没有出现 `opened` 行**，就是没工作在预期上。先看这几类行判断卡在哪一步：`dhcp_dns 缺失`（拿不到 DHCP 下发的 DNS）、`dns 解析失败`（DNS 解析不出探测域名）、`探测超时或空响应`（探测请求全部失败）；再确认 launchd 代理在跑：`launchctl print gui/$(id -u)/com.portal-detector`。

手动跑一次：`bash install.sh once`。

## 已知边界

- 覆盖两类 portal：HTTP 拦截型（探测请求被拦并返回认证页）与 DNS 劫持型（DHCP DNS 把探测域名解析到 portal 侧地址）。
- 纯阻断型 portal（探测请求全部超时或空响应）不处理：确认不了就只写日志，不打开任何页面。
- 认证页地址提取是通用的：先取响应体里的 http 地址（优先带 `url=` 的），再取 HTTP Location 头，最后用网关根路径兜底，不针对任何特定厂商。
- macOS 自带的 Captive Network Assistant 已经弹出原生认证窗口时，不重复打开。
- 同一网关 10 分钟内只开一次，全局 60 秒防抖；任何异常都不弹窗、不报错，只写日志。
