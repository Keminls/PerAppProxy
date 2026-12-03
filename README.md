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
│  配置层  (PPPRuntimeConfig)                                   │
│  不可变快照 + pthread mutex，网络热路径只读快照                 │
│  消除「UI 改 profiles / 网络线程读 profiles」的并发崩溃         │
│  预生成 connectionProxyDictionary 与代理地址缓存               │
└──────────────────────────────────────────────────────────────┘
┌──────────────────────────────────────────────────────────────┐
│  ObjC 层  (PPPProxyEngine)                                    │
│  swizzle NSURLSessionConfiguration:                           │
│    +default / +ephemeral / +background... / getter / setter    │
│  swizzle NSURLSession: +sessionWithConfiguration: (两个重载)   │
│  fishhook CFNetworkCopySystemProxySettings                    │
│    → connectionProxyDictionary (HTTP+HTTPS / SOCKS 键)        │
└──────────────────────────────────────────────────────────────┘
┌──────────────────────────────────────────────────────────────┐
│  C 层  (PPPSocketHook, 实验性, 默认关)                        │
│  fishhook connect() + 观察 getaddrinfo 建立 IP→域名反查表      │
│  → SOCKS5 ATYP=DOMAIN / HTTP CONNECT 用域名（代理远程解析）    │
│  → poll 驱动的非阻塞握手，4 秒硬超时 + 失败熔断                 │
│  UDP :443 直接返回 ECONNREFUSED → 促使 QUIC 回退到 TCP         │
└──────────────────────────────────────────────────────────────┘
┌──────────────────────────────────────────────────────────────┐
│  诊断层  (PPPLog / PPPVersion)                                │
│  分级日志 + 600 行环形缓冲 + 限流 + 连接统计                   │
│  面板「诊断」区可查看/复制日志，dylib 内嵌版本字符串            │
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

> HTTP 与 HTTPS 是**两组独立键**：早期版本只填一组，导致全 HTTPS 的 App（YouTube）完全绕开 HTTP 代理，而 SOCKS5 一组覆盖所有协议所以正常。现在 `HTTP` / `HTTPS` 类型都会**同时填两组**，两类请求都走代理。

---

## 3. UI 与参考图的对应

| Telegram 参考 | 本项目实现 |
| --- | --- |
| 顶部 X / 标题「代理」/ 圆形 ✓ | 白色圆形 SF Symbols 按钮，✓ 根据输入有效性启用/置灰 |
| SOCKS5 / MTProto 单选 + 蓝色勾 | `SOCKS5` / `HTTP` / `HTTPS` 三行单选 + 原生蓝色 checkmark |
| 「连接信息」服务器 / 端口 | 分组 2，两行无边框输入框（URL / 数字键盘） |
| 「认证信息（可选）」用户名 / 密码 | 分组 3，密码行 `secureTextEntry` |
| 「使用代理」绿色开关 | 分组 0 总开关，改动即时生效 |
| 已存代理列表 + ✓ + (i) + 「已连接, Ping: 249 毫秒」 | 分组 4，`PPPMeasureProxyLatency` 测**完整代理握手**（DNS+TCP+SOCKS5/HTTP CONNECT 到测试域名）；左蓝勾、右 (i) |
| 「＋ 添加代理」「分享代理列表」 | 新建 profile / `UIActivityViewController` 导出 |
| 「对通话启用代理」+ 底部灰字说明 | 分组 5 高级开关 + footer 详细技术说明 |
| 浅灰分组背景 / 白色圆角卡片 | `UITableViewStyleInsetGrouped` + 系统动态色（自动适配深色模式） |
| —（新增） | 分组 6「诊断」：详细日志开关、连接统计、运行日志页、版本号 |

(i) 按钮提供「复制代理地址 / 删除此代理」。

> Ping 不再是「到代理的 TCP connect」——本地代理常常 <1ms 显示 0，而 Telegram 测的是完整握手 + 到目标的 RTT。现在测的是完整往返，失败时直接显示具体原因（认证失败 / SOCKS5 错误码 / HTTP 状态码 / 超时）。

---

## 4. 目录结构

```
PerAppProxy/
├── .github/workflows/build.yml   # macOS runner 交叉编译 + 打包 + Release
├── scripts/patch_ipa.sh          # 可选：把 dylib 注入自建 IPA
├── src/
│   ├── PPPLog.h/.m              # 分级日志、环形缓冲、限流、连接统计
│   ├── PPPVersion.h/.m          # 版本字符串（编译期注入）
│   ├── PPPSettings.h/.m         # 多配置模型 + NSUserDefaults 持久化
│   ├── PPPRuntimeConfig.h/.m    # 不可变运行时快照 + 代理字典生成
│   ├── PPPProxyEngine.h/.m      # NSURLSession / CFNetwork 层代理注入
│   ├── PPPSocketHook.h/.m       # connect()/getaddrinfo hook + 握手 + Ping
│   ├── PPPMediaServer.h/.m      # 进程内 127.0.0.1 媒体代理服务（含 ATS 自检）
│   ├── PPPAVRelay.h/.m          # 视频 URL 改写 + AVFoundation 入口 hook
│   ├── PPPGestureTrigger.h/.m   # 双指长按 + UIWindow hook
│   ├── PPPProxyPanel.h/.m       # Telegram 风格设置面板 + 日志查看页
│   ├── PPPEntry.m               # __attribute__((constructor)) 入口
│   └── fishhook.h/.c            # 自包含符号重绑定 (BSD, 已改前缀 + 幂等重放修复)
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

推上去后 Actions 会自动跑；在 **Actions → Build PerAppProxy** 里下载 `PerAppProxy-<版本>` artifact。打 tag 会自动发 Release：

```bash
git tag v0.1.0 && git push origin v0.1.0
```

手动构建：**Actions → Run workflow**，可填 `deployment_target`（默认 `15.0`）。`ipa_url` 留空即可，只产出 dylib。

---

## 6. GitHub Actions 产物

| 文件 | 用途 |
| --- | --- |
| `build/PerAppProxy.dylib` | 稳定文件名，直接导入 TrollFools / LiveContainer Tweaks |
| `build/PerAppProxy-<版本>.dylib` | 带版本号的副本，便于归档对比 |
| `build/PerAppProxy.zip` / `build/PerAppProxy-<版本>.zip` | 打包好的 dylib（含 `VERSION.txt`） |
| `build/VERSION.txt` | 纯文本 `版本+提交号` |
| `build/Proxied.ipa` | 仅当手动填了 `ipa_url` 时生成的注入成品 |

> **两个 dylib 有什么区别？** 内容完全相同，只是文件名不同：`PerAppProxy.dylib` 是稳定名（每次构建都叫这个，导入用它），`PerAppProxy-<版本>.dylib` 是带版本号的归档副本（用于区分构建、回滚对比）。zip 同理，`PerAppProxy.zip` 里装的是稳定名 + `VERSION.txt`。

**版本号规则**：tag 构建用 tag 名去掉 `v`（如 `v0.2.0` → `0.2.0`），普通 push 用 `0.2.0-dev.<run_number>`；`BUILD_ID` 为短 commit sha。版本通过 `build/PPPBuildInfo.h` 编译进 dylib，可用以下命令核对，面板底部也会显示：

```bash
strings PerAppProxy.dylib | grep 'PerAppProxy/'
# PerAppProxy/0.2.0+a1b2c3d
```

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
- **已存代理**：`＋ 添加代理` 新建、点条目切换（蓝色 ✓ 表示当前）、右侧 (i) 复制 / 删除、`分享代理列表` 导出。状态行显示完整代理握手 Ping，失败时显示具体原因。
- **高级**：
  - `低级 Socket 重定向` —— 实验性，**默认关**。接管 TCP 连接走 SOCKS5 / HTTP CONNECT，并把系统 DNS 结果反查为域名交给代理远程解析。
  - `阻断 QUIC (UDP/443)` —— **默认开**，配合上一项使用。
- **诊断**：
  - `详细日志` —— 打开后记录每条 `connect` 的 Debug/Trace 细节（默认关，避免高频日志拖慢热路径）。
  - `连接统计` —— 点一下复制完整诊断报告（拦截数 / 成功失败 / 握手耗时 / 最近失败原因）。
  - `查看运行日志` —— 页内显示最近 600 行日志，可复制全部、清空、重置统计。
  - footer 显示 `PerAppProxy v<版本>+<提交号>`。
- 点右上 **✓** 保存后立即生效（发布一份不可变的运行时快照，无需重启）；点 **X** 丢弃未保存改动。

设备日志过滤：`[PerAppProxy]`。面板内也能直接看日志，不用连电脑。

---

## 9. 技术边界（务必读完）

这是本方案最需要坦诚的部分，**YouTube 是最难的目标**：

1. **NSURLSession 层只覆盖走 NSURLSession 的请求**。`WKWebView`、`SFSafariViewController`、`AVPlayer` 的 HLS 视频流运行在独立进程 / 独立网络栈，进程内 hook 完全够不到。
2. **YouTube 主要用 Google Cronet（QUIC / HTTP3 + gRPC）**，不经过 `NSURLSession`。要覆盖它必须打开「低级 Socket 重定向」并阻断 QUIC，让流量回退到 TCP —— 即便如此也不保证 100%。
3. **QUIC 是 UDP**，HTTP / SOCKS TCP 代理无法承载，只能阻断 UDP/443 促其回退。仅拦截 `connect()` 过的 socket；使用 `sendto` 的 UDP 路径可能漏掉。
4. **证书绑定**：YouTube / Google 部分接口做 pinning，经代理后可能校验失败。
5. **DNS 反查是尽力而为**：`connect()` 只拿到 IP。现在额外观察 `getaddrinfo` 建立 `IP → 域名` 映射，SOCKS5 用 `ATYP=DOMAIN`、HTTP CONNECT 用域名，让代理远程解析（这是首页能开而视频转圈的关键修复）。但 Cronet 若使用 `CFHost` / `DNSService` / 自己缓存的硬编码 IP，映射会缺失，此时仍退回 IP 形式。
6. **非阻塞 socket**：握手期间临时置 `O_NONBLOCK`，用 `poll()` 驱动 I/O、4 秒硬超时，结束后恢复原 flags；不再同步阻塞网络线程。仍有个别应用状态机可能异常 —— 异常时先关掉高级开关。连续失败 3 次会熔断 8 秒直连放行，避免每个新连接都等超时。
7. **fishhook 与宿主冲突**：LiveContainer 自己也链接 fishhook，因此本项目的入口函数改名为 `ppp_rebind_symbols`，并配合 `-fvisibility=hidden` 把内部符号全部隐藏。同时修复了多次 `rebind_symbols` 重放时把「原实现」覆盖成自身 hook 的问题（会导致启动即递归崩溃），并对不可写页做了跳过保护。
8. **LiveContainer 多 guest 共享进程**：`NSUserDefaults` 的 key 已按 `mainBundle` bundle id 加前缀，但仍建议用 App 专属 Tweak Folder。

> 想要生产级的「按 App 代理」，Apple 官方路径是 **NetworkExtension**：`NEPacketTunnelProvider` + `NEProxySettings`，或 `NEAppProxyProvider` 配合 MDM / 配置描述文件的 per-app VPN。那需要开发者账号、NetworkExtension entitlement 和独立 App（不是 dylib），但能覆盖包括 UDP 在内的全部流量，且在 iOS 27 上完全合规可用。退而求其次，系统 **设置 → 无线局域网 → 配置代理** 是全局 HTTP 代理，iOS 27 一定可用，只是不分 App。

---

## 10. 排错

| 现象 | 排查 |
| --- | --- |
| 双指长按没反应 | 看日志是否有 `[PerAppProxy]` 启动行；确认 dylib 真的被加载；检查是否被 `不加载 TweakLoader` 关掉 |
| 注入某 App 一打开就闪退 | 看设备控制台**有没有第一条 `[PerAppProxy] PerAppProxy/... starting in ...`**。完全没有 → dylib 未被加载或加载前就被系统拒绝（签名 / 反注入检测）；有启动行后崩 → 复制「诊断报告」并关掉「低级 Socket 重定向」。已修复 fishhook 重放覆盖原实现导致的递归崩溃，若仍复现请提供日志首 20 行 |
| 打开设置面板偶发闪退 | 已修复：`connect()` 热路径曾与 UI 线程并发读写 `PPPSettings.profiles` 可变数组，现改为不可变运行时快照；同时加固了损坏的 NSUserDefaults 数据与 iPad popover anchor |
| HTTP 代理不生效、SOCKS5 正常 | 早期版本只填了 `HTTPEnable`，漏了 `HTTPSEnable`，全 HTTPS 的 App 会绕开代理。现已同时填 HTTP + HTTPS 两组键，升级到带版本号的新 dylib |
| 首页列表能开、视频一直转圈 | 视频走 Cronet，socket 层原先只把（可能被污染的）本地 IP 发给代理。现已做 `IP → 域名` 反查，用域名交给代理远程解析。打开「详细日志」，在日志页看 `已代理 xxx 经 ... (域名/IP, Nms)` 和 `SOCKS5 错误码 / HTTP 状态码` |
| 感觉卡、要等几秒才有结果 | 原先每次 `connect()` 都同步 `getaddrinfo` 解析代理地址 + 阻塞握手。现改为代理地址缓存 + `poll` 非阻塞握手 + 4 秒硬超时 + 连续失败熔断。日志页「连接统计」可看握手平均/最慢耗时 |
| Ping 一直 0ms | 旧实现只测到代理的 TCP connect（本地代理 <1ms）。现测 DNS + TCP + 完整 SOCKS5/HTTP CONNECT 握手，最小显示 1ms；失败显示具体原因 |
| 代理不生效 | 先用普通 NSURLSession 请求验证；确认总开关开、profile 有效；打开「低级 Socket 重定向」+「阻断 QUIC」；看日志页诊断报告里的「拦截连接 / 经代理」计数 |
| Ping「无法连接」 | 状态行会带原因：无法解析代理地址 / 连接代理超时 / 代理认证失败 / SOCKS5 目标拒绝连接 / 代理返回 HTTP 407 等 |
| QUIC 没拦住 | 诊断报告看 `UDP/443阻断` 计数；为 0 说明 Cronet 用的是 `sendto` 而非 `connect()`，当前只能拦 `connect` 过的 UDP socket |
| LiveContainer 报签名错误 | Tweaks 页点 **Sign**；或确认已正确配置 JIT-less 证书 |
| TrollFools 注入失败 | 目标必须是已解密 IPA / TrollStore 安装的 App；App Store 加密二进制不可注入 |
| YouTube 更新后失效 | 重新注入（TrollFools 会在 App 更新时自动禁用插件） |
| 保存按钮灰色 | 服务器为空或端口不在 1–65535 |
| SOCKS5 不行、HTTP 可以 | 看 `socket=` 是否为 0。SOCKS5 在 NSURLSession 层由 CFNetwork 本地解析 DNS；开启「低级 Socket 重定向」（会以 `ATYP=DOMAIN` 把域名交给代理远端解析），或改用 HTTP 类型 |
| 日志里只有 `connectionProxyDictionary getter`、没有任何连接记录 | `socket=0`：TCP 没被接管，只能证明字典注入成功，不能证明请求走了代理。见下方「实战」 |
| 启动行版本是 `0.2.0-dev+local` | 导入的是早期被 `make verify` 覆盖过版本字符串的 `PerAppProxy.dylib`；请改用最终 artifact 里带版本号的 `PerAppProxy-<版本>.dylib` |
| 切换代理类型后不生效，停用/启用插件（重启）才恢复 | `NSURLSession` 在创建时把代理字典拷贝固化，运行期改配置影响不了已建立的会话。重启应用让会话重建；或开启「低级 Socket 重定向」（connect 层每次读最新配置，即时生效）。见下方说明 |

### 日志怎么看

1. 面板 → **诊断** → 打开「详细日志」，复现问题。
2. 回到面板 → **查看运行日志**，顶部是诊断摘要（拦截数、成功/失败、握手耗时、最近失败），下面是最近 600 行日志。
3. 「操作」里可复制全部日志 / 诊断摘要，或清空日志、重置统计。
4. 设备控制台同步输出，过滤 `[PerAppProxy]`；日志级别 `E/W/I/D/T`，`D/T` 只在「详细日志」开启时记录。
5. 高频网络日志按目标做 3 秒限流，被抑制的条数在诊断摘要里统计，不会刷爆缓冲。

启动第一行会打印精确版本，例如：

```
[PerAppProxy][I] PerAppProxy/0.2.0-dev.42+a1b2c3d starting in com.google.ios.youtube
```

### 实战：读懂 `socket=0` 的日志

启动行后面的 `published:` / `ready` 行现在会直接打印能力矩阵：

```
[I] [cfg] published: enabled=1 socket=0 quic=1 type=SOCKS5 host=192.168.3.9 port=7891 valid=1
[I] [cfg] 能力: TCP代理=关 QUIC阻断=开 DNS=本机(CFNetwork)
[W] [cfg] SOCKS5 未启用低级重定向：连接由 CFNetwork 的 SOCKSEnable 处理，DNS 在本机解析...
```

**`socket=0` 是最关键的一行**，含义：

- `connect()` hook 虽然已安装（`socket hook installed ...`），但 **TCP 连接完全没有被接管**。日志里因此不会有任何 `已代理 xxx` / `代理失败` / `阻断 QUIC` 这类连接级记录 —— 只有 `connectionProxyDictionary getter` 被反复读取（这是 NSLog 打印的多行字典，续行没有时间戳，别误以为是几千条独立日志）。
- 这类日志**只能证明代理字典注入成功、Ping 成功**，不能证明请求真的走了代理。失败发生在 CFNetwork / Cronet 内部，进程内 hook 看不到。
- 早期版本「阻断 QUIC」也被 `socket=0` 一起短路，是纯粹的摆设；现已解耦，只要总开关开着就会拦 UDP/443，日志里会出现 `阻断 QUIC UDP/443 → ...`。

**为什么 SOCKS5 不行、HTTP 可以**（同一台代理、不同端口）：

| | NSURLSession 层由谁处理 | DNS 在哪解析 |
| --- | --- | --- |
| HTTP / HTTPS | `HTTPEnable` + `HTTPSEnable`，对 HTTPS 发 `CONNECT 域名:443` | **代理远端**解析，域名直接交给代理 |
| SOCKS5 | `SOCKSEnable` 一组键，由 CFNetwork 建立 SOCKS 会话 | **本机**解析，SOCKS5 报文里带的是 IP（不是 `ATYP=DOMAIN`） |

在 DNS 被污染的网络里，本机解析 YouTube 域名拿到错误 IP，SOCKS5 会老老实实去连那个 IP → 失败；HTTP CONNECT 把域名交给代理远端解析 → 正常。**只有开启「低级 Socket 重定向」，我们才会把 `getaddrinfo` 的结果反查成域名并用 `ATYP=DOMAIN` 发出去**，SOCKS5 才等价于远端 DNS。

推荐组合：

| 场景 | 代理类型 | 低级 Socket 重定向 | 阻断 QUIC |
| --- | --- | --- | --- |
| 只求首页 / 图片 / API 可用 | HTTP（端口填 HTTP / mixed 端口） | 关 | 开 |
| SOCKS5 想覆盖视频 | SOCKS5 | **开** | 开 |
| 不折腾、已验证视频可播 | HTTP | 关 | 开 |

> 详细日志开启时，`connectionProxyDictionary getter` 的字典打印已改为 10 秒限流一行，避免刷屏拖慢应用。

### 为什么「切换代理类型后要重启」

`NSURLSession` 在 `+sessionWithConfiguration:` 时会把 `connectionProxyDictionary` **拷贝进会话内部**。之后即使我们发布了新的运行时快照、getter 也返回新字典，**已经存在的会话仍按创建时的代理走**；CFNetwork 的连接池同样复用旧连接。

典型症状（与设备日志完全一致）：

- 切到 SOCKS5 → 切回 HTTP → 视频 / 页面仍然不行；
- **停用再启用注入的插件（＝进程重启）后立即正常**；
- 日志里 `settings saved` / `published` 都是新配置，Ping 也成功，但请求依旧失败；
- `已注入 NSURLSession 代理字典` 只在启动和极少数时刻出现（YouTube 创建少量长生命周期会话后一直复用），而 `connectionProxyDictionary getter` 被调用几百次 —— getter 返回的是新字典，但会话没重建。

这**不是配置错误，也不是 hook 失效**，是 NSURLSession 的固有行为，进程内 hook 无法让已建立的会话换代理。三条出路：

1. **重启应用**（停用/启用插件，或从后台彻底杀掉重开）—— 会话重建，读到新配置。
2. **开启「低级 Socket 重定向」** —— `connect()` hook 每次连接都读 `PPPRuntimeConfig current`，切换**即时生效**，且 SOCKS5 会用 `ATYP=DOMAIN` 走远端 DNS。代价是该层仍是实验性的。
3. 只在需要切换时重启；日常保持一套配置不动。

保存配置时若检测到代理参数变化，面板会直接弹出这条提示，日志里也会有一行 `[W] [cfg] 代理参数已变更 ...`。

---

## 11. 视频为什么播不了，以及怎么修

### 现象

页面、列表、图片全部正常，代理日志里 `api.twitter.com`、`pbs.twimg.com` 都是 0.5–1.5s 的 HTTP 200，**只有视频一直转圈**。

### 原因

`connectionProxyDictionary` 只作用于 `NSURLSession`。而视频是 **AVFoundation 加载的**：`AVPlayer` / `AVURLAsset` 用自己的网络栈去取 m3u8 与分片，完全不看这个字典。于是同一份配置下，接口走代理、视频直连 —— 直连在国内必然失败，表现为「一切正常，只有视频不动」。

这跟代理类型（HTTP / SOCKS5）、要不要开「低级重定向」都无关：即使 `connect()` 被成功接管，AVFoundation 的媒体连接也不一定经过它。

### 做法

打开「高级 → 视频代理转发（实验）」。插件在**本进程内**监听 `127.0.0.1` 的一个随机端口，把视频资源地址改写成 `http://127.0.0.1:<端口>/v/<原始地址>`；播放器用普通 HTTP 取流，字节由插件通过**带代理字典**的 `NSURLSession` 拉回并转发。m3u8 里的分片、`#EXT-X-KEY`、`#EXT-X-MAP` 的 URI 也会一并改写到同一个本地服务，所以整条链路都在代理里。

为什么不用 `AVAssetResourceLoader`（这是 dev.22 / dev.23 走过的路，两次都失败）：

- dev.22 日志：**改写 34 次，回填成功 0、失败 0** —— 两个都是 0 只可能是回调一次都没被调用。
- dev.23 日志：**改写 57、接管 57（失败 0）、取数 0** —— delegate 确实挂上了，AVFoundation 依然一个字节都不来要。

结论是这个 App 根本不用我们改写过的那个 asset 实例去加载媒体。既然如此，任何依赖自定义 scheme + resource loader 的方案都不可能生效；本地 HTTP 服务不依赖它：AVFoundation 对 `http://` 是原生支持的。

实现上几个必须守住的点：

1. **只改视频**。白名单限定 `video.twimg.com`、`*.twimg.com`、`googlevideo.com` 等媒体 CDN，以及 `.m3u8/.mp4/.m4s/.ts` 等视频后缀。早期版本改写进程内**所有** `AVURLAsset`，App 里任何检查 `asset.URL.scheme` 的代码都会拿到意料之外的 URL —— 这是「开视频开关就闪退」的直接原因。
2. **Range 必须透传，并在上游忽略 Range 时自己裁剪**。播放器按字节区间取流；服务器回 200 带整个文件时不裁剪，就是内存暴涨 → 被杀。
3. **本地服务只服务「视频」，且不参与代理链路**。上游取流用插件自己的 `NSURLSession`（带代理字典）；播放器访问 `127.0.0.1` 是直连，不经过代理，所以不会绕回自己。ATS 无法在插件里自检（本进程所有 `NSURLSession` 都会被注入代理，探测必然假失败），因此报告用「改写 >0、取数 0」+ 提示 `-1022` 来表达这一类失败。
4. **一个连接只服务一个请求然后关闭**。keep-alive 会让线程停在 `recv()` 上，而播放一个视频会开好几条连接，很快打满并发上限、开始回 503。环回新建连接只要微秒级，关闭更稳。
5. **失败要有名字**。每个分片/清单的失败原因（HTTP 状态、NSError code）都写进「最后一次失败」，不用再靠猜。

### 怎么确认它在工作

播放一个视频，再打开「诊断 → 连接统计」，底部有「视频转发」一段：

| 读数 | 含义 | 下一步 |
|---|---|---|
| 命中 0 | 播放器没走 `AVURLAsset` 的两个公开入口 | 贴出「打开视频那一刻」的日志，需要补 hook 入口 |
| 命中 >0，改写 0 | 该资源域名不在白名单，或本地服务/ATS 自检没通过 | 看 `[video]` 行：白名单、`bind` 失败、`-1022` 三者之一 |
| **改写 >0，本地服务 0** | 服务没起来（bind/listen 失败） | 转发不会生效，日志里有 errno |
| **改写 >0，取数 0** | 地址改成 `127.0.0.1` 了，但本地服务一次请求都没收到 | 播放器只是拿 asset 做探测后丢弃，或 ATS 拦截（看自检行） |
| 取数 >0，回填成功 0 | 收到请求但上游取流全失败 | 看「最后一次失败」：403 / 超时 / 代理不通 |
| 回填成功 >0，失败 0 | 转发链路全通 | 画面仍不出则不是网络问题（编码 / DRM） |

判读顺序就是「哪一级先变成 0」，不用把整份日志读完。

### 已知边界

- 直播与部分 DRM 流（`#EXT-X-KEY:URI="skd://..."`）不走这条路，播放仍会失败 —— 那不是网络问题。
- 宿主 App 若禁止明文 `http://127.0.0.1`（ATS 未放行本地网络），该功能不会生效：报告会停在「改写 >0 · 取数 0」，此时应关掉这个开关（页面与接口不受影响）。
- 开关默认关闭。它改写的是系统类并监听本地端口，属于实验特性，不会默认打开。


---

## 12. 稳定性：三项开关只需要开一项

设备实测（iPhone 12 / iOS 16.6.1 / X，SOCKS5）：

| 开关 | 是否需要 | 说明 |
|---|---|---|
| 视频代理转发 | **只需要这一项** | 页面与视频同时可用 |
| 低级 Socket 重定向 | 不需要 | 开着只是多一层 `connect()` hook，多一类崩溃面 |
| 阻断 QUIC (UDP/443) | 不需要 | 关着也能正常取流 |

早期版本把「页面打不开」归因于后两项没开，那是错的 —— 真正的原因是 X 登录过期导致接口 400 与重试风暴。现在的面板与日志文案已经按这个结论改写，不再把「没开低级重定向」打成 `[W]`。

### 12.1 dev.24 为什么「视频通了但容易闪退」

dev.24 第一次让视频真正走通（`取数 67 · 回填成功 65`），代价是引入了一个**高频、多线程、大内存**的新组件。四个问题叠在一起：

| 问题 | 后果 |
|---|---|
| 每个客户端连接一个 detached pthread，上限 24 | 线程数与内存峰值随并发线性上升 |
| 上游响应整包读进 `NSData` 再发 | 长视频会话的内存占用不可控，被 jetsam 杀掉（对用户就是「闪退」） |
| HEAD 探测被改成完整 GET | 每个探测请求都可能拉一整个文件进内存 |
| hook 了 `AVPlayerItem -initWithAsset:automaticallyLoadedAssetKeys:`，并在 init 后访问 `item.asset` | 在播放器最热的初始化路径上触碰 App 自己的 `AVAsset` 子类；Swift 的 `precondition`/`fatalError` 抛的是 SIGTRAP/SIGILL，`@try` 抓不到 |

### 12.2 dev.25 的处置，以及它为什么反而更糟

dev.25 的五个改动方向都对，但**排队那一项把问题从「内存」换成了「卡死」**：

- 并发 24 → 8，超出并发的连接**在 accept 侧无限期等信号量**。播放器打开一个视频会同时发起主 playlist、子 playlist、若干个分片和若干预加载，很容易超过 8 个 —— 于是**监听线程自己停住了**，内核 backlog 被填满，后面所有请求连 TCP 都建不起来。播放器在等一个永远不会被 accept 的连接，主线程跟着等，最后被 watchdog 杀掉。在用户看来就是「一打开视频就闪退」。
- 其余几项则是对的，保留：只 hook `AVURLAsset` 的两个 URL 入口（`AVPlayerItem` / `AVPlayer` 的观测 hook 会插进播放器 init 路径，Swift 的 `precondition` 抛 SIGTRAP，`@try` 抓不到）、HEAD 走真 HEAD、客户端线程整体 `@try/@catch`、改写失败回退原 URL。

### 12.3 dev.26：不再排队、不再整包缓冲、会自己熔断

| 改动 | 解决的 |
|---|---|
| **accept 循环永不阻塞**；准入等待挪进客户端线程，最多 1.5 s，超时立刻回 `503 + Retry-After: 1` | 监听线程被占满后彻底停止服务，导致播放器请求悬挂 → watchdog kill |
| **流式转发**：`NSURLSessionDataDelegate` 的 `didReceiveData` 直接写 socket，峰值内存只有一个 transfer chunk | 之前用 completion-handler 的 dataTask，body 必须**先整包落进 `NSData`** 才能被看到；32 MiB 的上限是在**已经分配完之后**才检查，等于没有。上游忽略 Range 回整文件时直接 jetsam |
| 去掉了 `32 MiB 上限`、本地 Range 裁剪、`Content-Length: -1` | 不再需要「先缓冲再判断」，这些代码连同它们的错误分支一起删除 |
| **熔断**：连续 6 次真实失败后暂停转发 120 秒，期间视频走直连 | 转发链路本身有问题时，宁可视频不播，也不让 App 反复被杀。拖动进度条、暂停、切下一个视频造成的客户端断开**不计入**失败 |
| **黑匣子**：媒体链路每个阶段往 `tmp/ppp_media_trace.txt` 写一行（`open/write/close`，无锁无分配） | SIGKILL 无法被任何 handler 捕获 —— 这正是之前「闪退但日志里没有 `[crash]`」的原因。下次启动会把上一次的最后 14 行打进 `[video]` 日志 |

### 12.4 闪退怎么定位

dev.25 起会记录**上一次运行是怎么死的**：

- `NSSetUncaughtExceptionHandler` 捕获未捕获的 ObjC 异常；
- `SIGABRT / SIGSEGV / SIGBUS / SIGILL / SIGFPE / SIGTRAP` 各装一个 handler（Swift 的 `fatalError`、强制解包崩溃落在 SIGTRAP/SIGILL）；
- 写到 `tmp/ppp_last_crash.txt`，内容包含信号名、崩溃时正在服务的媒体请求、以及 backtrace；写完后恢复默认处理并 `raise`，所以系统自己的崩溃日志仍然会生成。

**如果日志里没有「上次运行崩溃」这一段**，说明进程是被 `SIGKILL` 拿走的（jetsam 内存超限，或 watchdog 卡死），这时代码层的问题看不到 —— 但 dev.26 的媒体链路黑匣子会留下最后一步，形如：

```
16:50:02.741 listen 57523
16:50:09.116 serve video.twimg.com/amplify_video/.../pl/...m3u8
16:50:09.208 done .../pl/...m3u8 1832
16:50:09.311 serve video.twimg.com/.../seg-1.m4s
```

「最后一行是 `serve` 且没有对应的 `done`/`fail`」= 死在取流途中；「连 `serve` 都没有」= 死在改写或播放器初始化；「出现 `busy`」= 并发打满了。把这几行贴出来即可定位。


---

## 13. 合规与免责

- 本项目仅用于在**你自己合法取得的设备与应用**上做开发调试、网络配置研究。
- **不提供、不托管、不分发**任何已解密 IPA、受版权保护的应用二进制或签名材料。
- 使用代理服务器、侧载工具与 tweak 请遵守所在地法律法规，以及目标应用的服务条款。
- 请勿用于绕过授权机制、侵犯他人权益或未经授权访问第三方服务。
- LiveContainer 容器之间无完整沙盒隔离，不要在其中混放敏感账号；只用官方构建。

---

## 14. License

MIT（见 `LICENSE`）。`src/fishhook.*` 来自 Facebook fishhook，BSD 3-Clause，已改函数前缀以避免符号冲突。
