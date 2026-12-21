# Tizi · 梯子 v2.3.0

macOS 14 及以上版本的 SwiftUI 菜单栏代理客户端，使用 Mihomo 和特权助手 v7。默认采用白名单，未匹配的目标走 `MATCH,DIRECT`。已有的自定义分流与继承策略保留。

[GitHub](https://github.com/w3345137/tizi) · [Gitee](https://gitee.com/binbin3344/tizi) · [MIT 许可证](LICENSE)

## 快速开始

本仓库只发布客户端源码。请准备 Xcode 命令行工具、系统 Ruby 和以下四个本地文件。已验证环境为 Apple Silicon，内核为 Mihomo v1.19.25，带 gVisor。

| 本地路径 | 来源与用途 |
| --- | --- |
| `Vendor/mihomo-user` | 从 [Mihomo 发布页](https://github.com/MetaCubeX/mihomo/releases/tag/v1.19.25) 获取对应架构的 macOS 版本，解压后重命名 |
| `Vendor/geoip.dat`、`Vendor/geosite.dat`、`Vendor/Country.mmdb` | 从 [MetaCubeX Geo 数据发布页](https://github.com/MetaCubeX/meta-rules-dat/releases) 获取兼容文件 |

请核实来源和上游校验值。MIT 许可仅覆盖本仓库自有代码。内核、地理数据及可选客户端由各自上游授权，分发含依赖的应用包前请分别核对许可。

```bash
mkdir -p Vendor
# 放好上表文件后执行
chmod +x Vendor/mihomo-user
./scripts/build.sh --staging
open build/staging/梯子.app
```

构建脚本优先使用本机开发签名，无证书时使用临时签名。未提供公证安装包。首次启动会尝试读取本机 Clash Verge 配置，并在用户登录项中启动本地内核。请先备份现有网络设置，避免其他客户端同时接管。没有可用配置时，从订阅页导入自己的 Clash 配置。TUN 需安装以 root 身份运行的助手，请先审查源码。只导入可信订阅。使用已有安装的同一账户时，新版会复用同一份配置和服务。

AI 实测需要本机已登录的 `codex` 与 `agy` CLI，会向服务提供商发送测试请求并可能消耗额度。可选的极速版共享线路适配需要辅助功能权限。仓库不提供节点、账号或订阅。

## 使用

- 总览将接管方式和分流模式分开。接管方式在关闭、系统代理、TUN 中单选，分流模式在直连、规则、全局中单选。退出菜单栏程序保留后台内核。停止代理服务会释放入口。
- 在总览中选择默认、OpenAI 和 Google 出口。节点按来源与名称定位。同名时保留来源。移除被选中的节点前先换出口。
- 订阅支持 URL 和本地 Clash YAML、JSON、Base64，解析可用额度。可从本机 Clash Verge 导入生成配置，支持农夫山泉独立节点及极速版共享线路。仅有外部 proxy-providers 的订阅无法生成节点目录。助手 v7 的 TUN 不接受外部提供器、文件型凭据和自定义监听，请使用包含完整 proxies 的配置。
- 延迟测速不调用 AI。AI 双端实测会调用 Codex 和反重力，按两端耗时之和排序，平手时优先较低的最大耗时。农夫榜单取双端均通过的前三。独立测速按来源、节点配置和 DNS 指纹校验，最多复用七天。无指纹的旧成绩保留在原文件中，不再参与排名。共享极速版测速仍需确认且执行期间独占配置写入。
- 分流支持白名单、继承和自定义兜底。编辑后校验配置、核对内核规则、选择和模式。配置有分歧时，先查看网络健康，确认当前持久化配置正确后再点重新应用。

## 网络健康与微信诊断

总览 → 网络健康 → 详情 → TUN DNS。需要 TUN 规则模式和助手 v7。

| 策略 | 内置 DNS 的普通查询 | 虚拟 IPv6 入口（`utun479`） |
| --- | --- | --- |
| 保持双栈（默认） | 提供 A 和 AAAA 地址。 | 始终挂载，接管公网 IPv6。 |
| 优先 IPv4 | 暂停 AAAA 应答，保留 A 应答。重新开启 TUN 后保持这个选择。 | 白名单下连续两轮确认物理网络仅 IPv4 后热卸载，恢复双栈或待确认时自动挂回。 |
| 自适应 | 同一网络连续两轮确认 IPv4 可用且无可用 IPv6 时暂停 AAAA；IPv6 TCP 恢复后重新开启。 | 同上：仅在确认无物理公网 IPv6 时热卸载，双栈或待确认时保持挂载。 |

自适应在网络变化、睡眠唤醒、手动检测和每五分钟复查时评估。重新开启 TUN 时先恢复双栈入口再评估。物理网卡对阿里公共 DNS 和 Cloudflare DNS 探测 TCP 443 和 UDP 53（查询 example.com），每项优先尝试第一个目标，失败再试第二个。若已分配 IPv6 地址，需要两个目标的 IPv6 TCP 与 UDP 均失败，且 IPv4 TCP 与 UDP 均能往返，才会暂停 AAAA（同时保留 `utun479` 防止绕行）。

**仅 IPv4 网络按需热卸载 `utun479`**　在纯 IPv4 物理网络中，长期挂载虚拟 IPv6 入口会让自带内置 DNS/IP 缓存的应用误以为本机支持 IPv6 并反复尝试 IPv6 连接。在白名单 TUN 规则模式下，配合「优先 IPv4」或「自适应」连续两轮确认仅有 IPv4 后，通过热重载直接卸载 `tizi-ipv6` 监听器（`utun479`）及全局 IPv6 路由，同时保持 `utun478` 及现有 IPv4 连接不断开。切换回双栈网络、出现公网 IPv6 地址、检测待确认或手动切回「保持双栈」时，自动热挂回 `utun479`。仅 IPv6 网络或只提供 AAAA 的网站请切回「保持双栈」。

连接 → 微信诊断 90 秒。切到微信打开原图或发送测试图片，再返回连接页查看微信记录。面板关闭后仍采样至倒计时结束，半秒一次，最多保留 150 条去重连接，存放于菜单栏程序内存。只记录连接元数据，不读取消息。短连接可能遗漏。已收包和暂无收发均无法单独判断微信业务结果。悬停可查看原地址、远端、嗅探域名、入口、DNS 和策略链。

## 运行与恢复

- 本地内核负责 127.0.0.1:17897。特权内核通过 utun478、utun479 分别接管公网 IPv4、IPv6，保留本地、链路本地和组播豁免。两个入口共用 TUN 规则和策略。
- 特权控制套接字由 root 持有，前端通过助手的受限命令操作。助手以授权 UID 与 getpeereid 校验请求。安装时检查签名和资源摘要。系统代理逐网络服务备份，恢复时保留其他客户端改过的地址。
- 完整热更新记录候选版本、上一代和配置摘要。若助手未返回成功，先核对当前版本，再按版本条件撤销。遇到进程中止或未完成的恢复，保留待核对标记。旧配置首次读回为 legacy，在下次正常完整提交后获得版本号。启动时发现在线内核和磁盘不一致会提示，避免擅自重载。
- Geo 更新在 TUN 运行时分别调用两端内置更新器，核对三份文件，失败尝试恢复。仅运行本地内核时只更新本地。网络健康可查看当前两端资源差异。
- 仅替换菜单栏程序时用 `open -g build/梯子.app --args --attach-only` 接入已有内核，跳过启动迁移和延迟测速。助手升级需 macOS 管理员授权。

## 构建与验证

```bash
./scripts/build.sh --staging
/usr/bin/codesign --verify --strict --deep build/staging/梯子.app
/usr/bin/ruby tests/audit_regressions.rb
/usr/bin/ruby tests/ipv6_fallback.rb
/usr/bin/ruby tests/tun_script_regressions.rb
/usr/bin/ruby tests/helper_preflight.rb
```

前两组回归用临时内核或模拟系统接口。最后一组依赖本机已有配置，以临时副本验证助手输入及内核语法，不创建新 TUN。常规构建 `./scripts/build.sh` 会替换 build/梯子.app，运行期间优先使用隔离构建。
