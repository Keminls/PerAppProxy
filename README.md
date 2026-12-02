# PerAppProxy

给**单个 iOS App** 配置代理服务器的注入式 `dylib`。双指长按任意界面弹出设置面板，可配置代理类型、地址、端口、认证、总开关，并保存多组代理随时切换。

面板 UI 参考 Telegram iOS 的「代理」界面：inset-grouped 白色卡片、蓝色强调、分组灰标题、单选打勾、开关、「已连接 / Ping」状态副标题、分享入口。全部用代码构建，不依赖 storyboard / 资源包 —— 最终产物就是一个自包含的 `PerAppProxy.dylib`。

> **零本地 Mac 依赖**：Windows 上只写代码 + 推 git，编译由 GitHub Actions 的 `macos-15`（自带 Xcode 与 iOS SDK）交叉编译 arm64 dylib 完成。

---

## 1. 兼容性：先看清这张表

| 设备 / 系统 | 注入通道 | 结论 |
| --- | --- | --- |
| iPhone 12 / **iOS 16.6.1** | TrollStore 2 + **TrollFools** | ✅ 主力目标 |
| iPhone 17 / **iOS 27.0.1** | **LiveContainer** + TweakLoader | ✅ 有条件可行（见下） |
| iOS 17.0.1 及以上，想直接注入系统里装的 App | TrollStore / 越狱 | ❌ 不可行 |

**为什么 iOS 27 不能用 TrollStore**：TrollStore 2 依赖 CoreTrust 漏洞 `CVE-2023-41991`，Apple 在 iOS 16.7 / **17.0.1** 修复；TrollFools 官方声明支持 TrollStore 覆盖的版本（iOS 14.0–17.0），且 iOS 17.6 / 18 起又增加了 `persona-mgmt` 缓解措施。所以 iOS 27 上原生安装的 App 无法用 dylib 注入。

**为什么 LiveContainer 可以**：它不依赖该漏洞。原理是把 guest IPA 的 Mach-O 从 `MH_EXECUTE` 改成 `MH_DYLIB`、重写 `__PAGEZERO`，在自己的进程里 `dlopen` 运行；同时通过新增 Load Command 注入 `TweakLoader.dylib`，由 TweakLoader 加载 **`.dylib` / `.framework` 插件**。要求 iOS 15+，3.7.0 起专门增加了 **iOS 26 的 JIT-less 签名路径**（iOS 26+ 必须走 JIT-less，需从 SideStore 导入证书）。请以官方 Release 说明确认 iOS 27 的具体版本支持。

**关键结论：同一份 `PerAppProxy.dylib` 两条路通用。** 两者都是 `LC_LOAD_DYLIB` + `__attribute__((constructor))`，而本插件刻意不依赖 CydiaSubstrate / libhooker / ElleKit（用 ObjC runtime swizzle + 自带 fishhook），正好避开 TweakLoader 预加载 ElleKit 的兼容问题。

### LiveContainer 路线必须知道的代价

- **需要已解密的 YouTube IPA**。App Store 下载的是 DRM 加密二进制，Mach-O 头无法改写，TrollFools / LiveContainer / `insert_dylib` 都要求解密后的 IPA。本项目不提供、不分发任何应用二进制。
- **Guest 的 entitlements 不生效**：远程推送、Siri、iCloud、App Extension、部分自定义 URL scheme 查询不可用。YouTube 的 Google 登录依赖 URL scheme / Universal Links，**务必先确认 YouTube 能在 LiveContainer 里正常启动并登录**，再谈注入。
- **容器之间没有完整沙盒隔离**，权限全局共享。本项目已用 `mainBundle` 的 bundle id 给 `NSUserDefaults` 的 key 加前缀做隔离，但仍建议用 **App 专属 Tweak Folder**，不要放全局 Tweaks 根目录。
- iOS 26+ 的 JIT-less 需要导入证书；LiveContainer 本体用免费账号签名，**每 7 天要刷新**。
- 官方文档说明：部分 tweak 通过 TweakLoader 加载不如直接注入。若加载失败，可在 Tweaks 页点 **Sign** 重签，或改用 `insert_dylib` 直接注入 guest 二进制。
- ⚠️ 只用 LiveContainer **官方 GitHub Release**。已有第三方闭源改版，它能读取容器内所有数据（含钥匙串与登录凭据）。

---

## 2. 架构

```
┌──────────────────────────────────────────────────────────────┐
│  UI 层                                                        │
│  UIWindow 双指长按 (0.55s, numberOfTouchesRequired=2)         │
│    → 独立 UIWindow (UIWindowLevelAlert+100)                    │
│    → UINavigationController + inset-grouped UITableView       │
│    → NSUserDefaults (按 bundle id 加前缀)                      │
└──────────────────────────────────────────────────────────────┘
┌──────────────────────────────────────────────────────────────┐
│  ObjC 层  (PPPProxyEngine)                                    │
│  swizzle NSURLSessionConfiguration:                           │
│    +default / +ephemeral / +background... / getter / setter    │
│  swizzle NSURLSession: +sessionWithConfiguration: (两个重载)   │
│  fishhook CFNetworkCopySystemProxySettings                    │
│    → connectionProxyDictionary (HTTP / HTTPS / SOCKS 三组键)  │
└──────────────────────────────────────────────────────────────┘
┌──────────────────────────────────────────────────────────────┐
│  C 层  (PPPSocketHook, 实验性, 默认关)                        │
│  fishhook connect() → 连代理 → SOCKS5 / HTTP CONNECT 握手      │
│  UDP :443 直接返回 ECONNREFUSED → 促使 QUIC 回退到 TCP         │
└──────────────────────────────────────────────────────────────┘
```

`connectionProxyDictionary` 的键（与配置描述文件 / CFNetwork 一致）：

| 组 | 键 |
| --- | --- |
| HTTP | `HTTPEnable` `HTTPProxy` `HTTPPort` |
| HTTPS | `HTTPSEnable` `HTTPSProxy` `HTTPSPort` |
| SOCKS | `SOCKSEnable` `SOCKSProxy` `SOCKSPort` |
| 认证 | `Username` / `Password`、`HTTPProxyUsername` / `...Password` 等 |
| 防绕过 | `ProxyAutoConfigEnable=0` `ProxyAutoDiscoveryEnable=0` |

> 注意 HTTP 与 HTTPS 是**两组独立键**，只开一组，另一类请求仍直连。UI 里的 `HTTP` / `HTTPS` 类型对应单组；想覆盖普通 HTTP CONNECT 代理的全部明文+加密流量，选 **SOCKS5** 最省事。

---

## 3. UI 与参考图的对应

| Telegram 参考 | 本项目实现 |
| --- | --- |
| 顶部 X / 标题「代理」/ 圆形 ✓ | 白色圆形 SF Symbols 按钮，✓ 根据输入有效性启用/置灰 |
| SOCKS5 / MTProto 单选 + 蓝色勾 | `SOCKS5` / `HTTP` / `HTTPS` 三行单选 + 原生蓝色 checkmark |
| 「连接信息」服务器 / 端口 | 分组 2，两行无边框输入框（URL / 数字键盘） |
| 「认证信息（可选）」用户名 / 密码 | 分组 3，密码行 `secureTextEntry` |
| 「使用代理」绿色开关 | 分组 0 总开关，改动即时生效 |
| 已存代理列表 + ✓ + (i) + 「已连接, Ping: 249 毫秒」 | 分组 4，`PPPMeasureProxyLatency` 真实 TCP 测速；左蓝勾、右 (i) |
| 「＋ 添加代理」「分享代理列表」 | 新建 profile / `UIActivityViewController` 导出 |
| 「对通话启用代理」+ 底部灰字说明 | 分组 5 高级开关 + footer 详细技术说明 |
| 浅灰分组背景 / 白色圆角卡片 | `UITableViewStyleInsetGrouped` + 系统动态色（自动适配深色模式） |

(i) 按钮提供「复制代理地址 / 删除此代理」。

---

## 4. 目录结构

```
PerAppProxy/
├── .github/workflows/build.yml   # macOS runner 交叉编译 + 打包 + Release
├── scripts/patch_ipa.sh          # 可选：把 dylib 注入自建 IPA
├── src/
│   ├── PPPLog.h                  # 统一日志前缀 [PerAppProxy]
│   ├── PPPSettings.h/.m         # 多配置模型 + NSUserDefaults 持久化
│   ├── PPPProxyEngine.h/.m      # NSURLSession / CFNetwork 层代理注入
│   ├── PPPSocketHook.h/.m       # connect() 重定向 + QUIC 阻断 + Ping 测速
│   ├── PPPGestureTrigger.h/.m   # 双指长按 + UIWindow hook
│   ├── PPPProxyPanel.h/.m       # Telegram 风格设置面板
│   ├── PPPEntry.m               # __attribute__((constructor)) 入口
│   └── fishhook.h/.c            # 自包含符号重绑定 (BSD, 已改前缀)
├── Makefile                     # xcrun clang 直接编译，不用 Theos
├── build.sh                     # 本地包装脚本
├── .gitignore
├── LICENSE
└── README.md
```

---

## 5. Windows 本地开发流程

本地只需 git 和一个编辑器，**不需要 Xcode / Theos / macOS**。

```bash
cd PerAppProxy
git init
git add .
git commit -m "Initial PerAppProxy project"
git branch -M main
git remote add origin https://github.com/<你的用户名>/PerAppProxy.git
git push -u origin main
```

推上去后 Actions 会自动跑；在 **Actions → Build PerAppProxy** 里下载 `PerAppProxy-dylib` artifact。打 tag 会自动发 Release：

```bash
git tag v0.1.0 && git push origin v0.1.0
```

手动构建：**Actions → Run workflow**，可填 `deployment_target`（默认 `15.0`）。`ipa_url` 留空即可，只产出 dylib。

---

## 6. GitHub Actions 产物

| 文件 | 用途 |
| --- | --- |
| `build/PerAppProxy.dylib` | 直接导入 TrollFools / LiveContainer Tweaks |
| `build/PerAppProxy.zip` | 打包好的 dylib（TrollFools 支持 zip / deb） |
| `build/Proxied.ipa` | 仅当手动填了 `ipa_url` 时生成的注入成品 |

workflow 用 `macos-15`，会 `xcode-select` 到最新 Xcode、`brew install ldid` 做 ad-hoc 签名，然后 `make package`。签名不是必需 —— TrollFools 的 `ct_bypass` 和 LiveContainer 的自动重签都会在导入时再签一次。

可选 IPA 注入脚本只接受**你自己提供的直链**，会保留原 entitlements 并重打包。它属于 best-effort：设备端用 TrollFools / LiveContainer 注入更可靠。

---

## 7. 设备侧部署

### 路线 A — iPhone 12 / iOS 16.6.1（TrollStore + TrollFools）

1. 安装 TrollStore 2（16.6.1 有 CoreTrust 漏洞，可装）。
2. 安装 **TrollFools**（用户口中的「trolltool」实际做 dylib 注入的是它，不是 TrollTools）。
3. 准备**已解密的 YouTube IPA**，用 TrollStore 安装（直接从 App Store 装的加密 App 无法注入）。
4. 打开 TrollFools → 选 YouTube → 导入 `PerAppProxy.dylib`（或 `PerAppProxy.zip`）→ 完成注入。
5. 启动 YouTube，**双指长按**任意位置约 0.55 秒。

> TrollFools 会保留 App 原有 entitlements，插件只拿到目标 App 已有的权限；App 更新后注入会自动失效，需要重新注入。

### 路线 B — iPhone 17 / iOS 27.0.1（LiveContainer）

1. 从 LiveContainer **官方 GitHub Releases** 安装（独立版需 SideStore 0.6.2+ / AltStore 2.2.1+）。
2. 设置 **JIT-less**：`Import Certificate from SideStore`，并用诊断页确认配置（iOS 26+ 必需）。
3. `+` 导入已解密的 YouTube IPA，**先确认能正常启动 / 登录**。
4. **Tweaks** 标签 → `+` → **新建文件夹**（如 `PerAppProxy`）→ 文件夹内 `导入模块` 选 `PerAppProxy.dylib`。
5. **Apps** → 长按 YouTube → **设置 → 模块文件夹** → 选 `PerAppProxy`（推荐 App 专属，别放全局）。
6. 若未加载：Tweaks 页点 **Sign** 重签；确认 `不注入 TweakLoader` / `不加载 TweakLoader` 两个开关都没开；共享应用需先转成私有应用再设置文件夹。
7. 启动 YouTube，双指长按。

---

## 8. 使用说明

- **双指长按** 0.55s 呼出面板；`cancelsTouchesInView=NO` + 允许同时识别，尽量不干扰 YouTube 的捏合缩放。
- **使用代理**：总开关。关闭时不动 App 自身的网络配置。
- **代理类型**：`SOCKS5` / `HTTP` / `HTTPS`。
- **连接信息**：服务器（域名或 IP）、端口（1–65535）。
- **认证信息（可选）**：用户名 / 密码，用于 SOCKS5 user/pass 或 HTTP `Proxy-Authorization: Basic`。
- **已存代理**：`＋ 添加代理` 新建、点条目切换（蓝色 ✓ 表示当前）、右侧 (i) 复制 / 删除、`分享代理列表` 导出。状态行显示真实 TCP Ping。
- **高级**：
  - `低级 Socket 重定向` —— 实验性，**默认关**。接管 TCP 连接走 SOCKS5 / HTTP CONNECT。
  - `阻断 QUIC (UDP/443)` —— **默认开**，配合上一项使用。
- 点右上 **✓** 保存后即时生效（所有 hook 每次都读 `PPPSettings.shared`，无需重启）；点 **X** 丢弃未保存改动。

设备日志过滤：`[PerAppProxy]`。

---

## 9. 技术边界（务必读完）

这是本方案最需要坦诚的部分，**YouTube 是最难的目标**：

1. **NSURLSession 层只覆盖走 NSURLSession 的请求**。`WKWebView`、`SFSafariViewController`、`AVPlayer` 的 HLS 视频流运行在独立进程 / 独立网络栈，进程内 hook 完全够不到。
2. **YouTube 主要用 Google Cronet（QUIC / HTTP3 + gRPC）**，不经过 `NSURLSession`。要覆盖它必须打开「低级 Socket 重定向」并阻断 QUIC，让流量回退到 TCP —— 即便如此也不保证 100%。
3. **QUIC 是 UDP**，HTTP / SOCKS TCP 代理无法承载，只能阻断 UDP/443 促其回退。仅拦截 `connect()` 过的 socket；使用 `sendto` 的 UDP 路径可能漏掉。
4. **证书绑定**：YouTube / Google 部分接口做 pinning，经代理后可能校验失败。
5. **DNS 在本地解析**：`connect()` 拿到的是已解析的 `sockaddr`，我们向 SOCKS5 代理发送的是 IP 而非域名（非 remote DNS），存在 DNS 泄漏 / 污染风险。
6. **非阻塞 socket**：握手期间临时清掉 `O_NONBLOCK`、设 5 秒收发超时，完成后恢复。个别应用的状态机可能因此异常 —— 崩溃时先关掉高级开关。
7. **fishhook 与宿主冲突**：LiveContainer 自己也链接 fishhook，因此本项目的入口函数改名为 `ppp_rebind_symbols`，并配合 `-fvisibility=hidden` 把内部符号全部隐藏。
8. **LiveContainer 多 guest 共享进程**：`NSUserDefaults` 的 key 已按 `mainBundle` bundle id 加前缀，但仍建议用 App 专属 Tweak Folder。

> 想要生产级的「按 App 代理」，Apple 官方路径是 **NetworkExtension**：`NEPacketTunnelProvider` + `NEProxySettings`，或 `NEAppProxyProvider` 配合 MDM / 配置描述文件的 per-app VPN。那需要开发者账号、NetworkExtension entitlement 和独立 App（不是 dylib），但能覆盖包括 UDP 在内的全部流量，且在 iOS 27 上完全合规可用。退而求其次，系统 **设置 → 无线局域网 → 配置代理** 是全局 HTTP 代理，iOS 27 一定可用，只是不分 App。

---

## 10. 排错

| 现象 | 排查 |
| --- | --- |
| 双指长按没反应 | 看日志是否有 `[PerAppProxy] loaded into ...`；确认 dylib 真的被加载；检查是否被 `不加载 TweakLoader` 关掉 |
| 代理不生效 | 先用普通 NSURLSession 请求验证；确认总开关开、profile 有效；打开「低级 Socket 重定向」+「阻断 QUIC」 |
| App 崩溃 / 网络卡死 | 关掉「低级 Socket 重定向」；该模式对非阻塞 socket 是实验性的 |
| Ping 一直「无法连接」 | 代理主机/端口不通，或代理在蜂窝网络下不可达；Ping 走真实 TCP connect，2 秒超时 |
| LiveContainer 报签名错误 | Tweaks 页点 **Sign**；或确认已正确配置 JIT-less 证书 |
| TrollFools 注入失败 | 目标必须是已解密 IPA / TrollStore 安装的 App；App Store 加密二进制不可注入 |
| YouTube 更新后失效 | 重新注入（TrollFools 会在 App 更新时自动禁用插件） |
| 保存按钮灰色 | 服务器为空或端口不在 1–65535 |

---

## 11. 合规与免责

- 本项目仅用于在**你自己合法取得的设备与应用**上做开发调试、网络配置研究。
- **不提供、不托管、不分发**任何已解密 IPA、受版权保护的应用二进制或签名材料。
- 使用代理服务器、侧载工具与 tweak 请遵守所在地法律法规，以及目标应用的服务条款。
- 请勿用于绕过授权机制、侵犯他人权益或未经授权访问第三方服务。
- LiveContainer 容器之间无完整沙盒隔离，不要在其中混放敏感账号；只用官方构建。

---

## 12. License

MIT（见 `LICENSE`）。`src/fishhook.*` 来自 Facebook fishhook，BSD 3-Clause，已改函数前缀以避免符号冲突。
