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
| 已存代理列表 + ✓ + (i) + 「已连接, Ping: 249 毫秒」 | 分组 4，`PPPMeasureProxyLatency` 测**完整代理握手**（DNS+TCP+SOCKS5/HTTP CONNECT），且同时测**两个目标**：固定基准 `www.google.com` + 「连接信息」里可改的「Ping 对照域名」；左蓝勾、右 (i) |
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
  - `详细日志` —— 打开后记录 Debug / Trace 级别细节（默认关，避免高频日志拖慢热路径）。
  - `深度连接观测` —— **默认开**。被动记录每条 TCP 连接是经代理还是直连、DNS 解析耗时与 IP 列表，并**追踪每个 NSURLSessionTask 的最终结果**（耗时 / HTTP 状态 / NSError 错误码），WebSocket 长连接不再误报慢请求；排查完成后关掉即恢复零开销直连。
  - `连接统计` —— 点一下复制完整诊断报告（代理握手 / 被动观测连接 / DNS / 会话 / 最近连接采样 / 最近失败）。
  - `查看运行日志` —— 页内显示最近 600 行日志，可复制全部、清空、重置统计。
  - footer 显示 `PerAppProxy v<版本>+<提交号>`。
- 点右上 **✓** 保存后立即生效（发布一份不可变的运行时快照，无需重启）；点 **X** 丢弃未保存改动。

设备日志过滤：`[PerAppProxy]`。面板内也能直接看日志，不用连电脑。

---

## 9. 技术边界（务必读完）

这是本方案最需要坦诚的部分，**YouTube 是最难的目标**：

1. **NSURLSession 层只覆盖走 NSURLSession 的请求**。`WKWebView`、`SFSafariViewController` 运行在独立进程 / 独立网络栈，进程内 hook 完全够不到。**`AVPlayer` / `AVURLAsset` 的视频加载也不读 `connectionProxyDictionary`**，且系统库的 `connect()` 因 arm64e + dyld chained fixups 无法被经典 fishhook 重绑 —— 这就是 X 这类 App「列表/图片正常、视频一定无法播放」的根因。dev.19 起提供实验开关「视频代理转发」：把 AVURLAsset 的 http(s) 改成自定义 scheme，借 `AVAssetResourceLoaderDelegate` 由本插件自己的 NSURLSession（已注入代理字典）代为取数据，从而把视频流量搬进可代理的栈。默认关闭，关闭时不安装任何 AVFoundation hook。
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
| 新版偶发闪退 | **先关「深度连接观测」**（同时停掉请求看门狗 / 连接观测 / Ping 对照 / 启动诊断，只留代理注入）。dev.18 已把 12 个并发定时器改成单条递归链、给 Ping 后台 block 加 `@try/@catch`、给自动 Ping 加节流。若仍复现请提供设备 `.ips` 崩溃堆栈与闪退时机 |
| X 有时能用、大部分时候卡，一个接口 ~20 秒才返回，列表等 1 分多钟；**一堆卡住突然全通，新页面又卡** | 打开「深度连接观测」+「详细日志」复现，看诊断报告新增的「按域名排行」与「批量峰值」。dev.20 判读：少数遥测/广告域名（firebase / app-analytics / grok.com）反复超时占住 CONNECT 隧道，拖住同批业务请求。把「对照域名」改成报告里最慢的那个域名再测；打开「卡顿缓解」重启对比；根治是把这类域名在代理服务端设为 REJECT。见下方「dev.20」 |
| 日志里出现 `[obs] ... 直连/绕过代理` | 该 TCP 连接没有走代理字典（Cronet / 独立网络栈 / 系统服务），字典层覆盖不到；开启「低级 Socket 重定向」接管 |
| 列表 / 图片 / 接口都能开，**视频一定无法播放**（X 等） | 视频由 AVFoundation 独立加载，不读代理字典也不经过可 hook 的 BSD socket → 必然直连失败，与代理服务端无关。开启「高级 → 视频代理转发（实验）」并**重新打开视频**，看 `[video] 改写视频资源` / `转发 ... HTTP 206` 日志；播放异常时关掉该开关即恢复原行为。见下方「dev.19」 |

### 日志怎么看

1. 面板 → **诊断** → 打开「详细日志」（「深度连接观测」默认已开），复现问题。
2. 回到面板 → **查看运行日志**，顶部是完整诊断报告（代理握手、被动观测连接、DNS、会话、最近连接采样、最近握手失败），下面是最近 600 行日志。
3. 「操作」里可复制全部日志 / 诊断摘要，或清空日志、重置统计；「连接统计」行点一下也能直接复制报告。
4. 设备控制台同步输出，过滤 `[PerAppProxy]`；日志级别 `E/W/I/D/T`，`D/T` 只在「详细日志」开启时记录。
5. 标签：`[cfg]` 配置与能力、`[session]` 字典注入、`[net]` 握手/QUIC、`[obs]` 被动连接观测、`[dns]` DNS 解析、`[req]` 请求看门狗、`[ping]` 测速、`[panel]` 面板。
6. 高频网络日志按目标做 3 秒限流，被抑制条数在诊断报告里统计。`[obs]` 的「直连/绕过代理」和 `[req]` 的慢请求使用 `W` 级别，**不开详细日志也能看到**。

启动第一行会打印精确版本，例如：

```
[PerAppProxy][I] PerAppProxy/0.2.0-dev.42+a1b2c3d starting in com.google.ios.youtube
```

`settings saved` 行现在带 `obs=1`（深度观测开关），`能力:` 行带 `观测=开 verbose=1`：

```
[PerAppProxy][I] settings saved: enabled=1 socket=0 quic=1 verbose=1 obs=1 active=0 profiles=1
[PerAppProxy][I] [cfg] 能力: TCP代理=关 QUIC阻断=开 DNS=本机(CFNetwork) 观测=开 verbose=1
```

### 实战：读懂 `socket=0` 的日志

启动行后面的 `published:` / `ready` 行现在会直接打印能力矩阵：

```
[I] [cfg] published: enabled=1 socket=0 quic=1 type=SOCKS5 host=192.168.3.9 port=7891 valid=1
[I] [cfg] 能力: TCP代理=关 QUIC阻断=开 DNS=本机(CFNetwork) 观测=开 verbose=1
[W] [cfg] SOCKS5 未启用低级重定向：连接由 CFNetwork 的 SOCKSEnable 处理，DNS 在本机解析...
```

**`socket=0` 是最关键的一行**，含义：

- `connect()` hook 虽已安装（`socket hook installed ...`），但 **TCP 连接没有被接管**，所以不会有 `已代理 xxx` / `代理失败` 这类握手记录。
- 新版会**被动观测**这些连接（不改变其行为）：日志里出现 `[obs] 域名 (IP:端口) → 经代理 / 直连·绕过代理 · errno · 耗时`、`[dns] 域名 → N 地址 (IPv6 N) 耗时 [IP 列表]`，以及 `深度连接观测` 开启时的 `[req] 发起 / 请求 20 秒仍未完成`。
- `connectionProxyDictionary getter` 是 NSLog 打印的多行字典，续行没有时间戳，别误以为是几千条独立日志；它**只能证明字典注入成功**，`[obs]` 行才能证明某条连接是否真的走向代理。
- 早期版本「阻断 QUIC」也被 `socket=0` 一起短路，是纯粹的摆设；现已解耦，只要总开关开着就会拦 UDP/443，日志里出现 `阻断 QUIC UDP/443 → ...`，并附带反查到的域名（未命中会标注「本机 DNS 已解析为 IP」）。

**为什么 SOCKS5 不行、HTTP 可以**（同一台代理、不同端口）：

| | NSURLSession 层由谁处理 | DNS 在哪解析 |
| --- | --- | --- |
| HTTP / HTTPS | `HTTPEnable` + `HTTPSEnable`，对 HTTPS 发 `CONNECT 域名:443` | **代理远端**解析，域名直接交给代理 |
| SOCKS5 | `SOCKSEnable` 一组键，由 CFNetwork 建立 SOCKS 会话 | **本机**解析，SOCKS5 报文里带的是 IP（不是 `ATYP=DOMAIN`） |

在 DNS 被污染的网络里，本机解析 YouTube 域名拿到错误 IP，SOCKS5 会老老实实去连那个 IP → 失败；HTTP CONNECT 把域名交给代理远端解析 → 正常。**只有开启「低级 Socket 重定向」，我们才会把 `getaddrinfo` 的结果反查成域名并用 `ATYP=DOMAIN` 发出去**，SOCKS5 才等价于远端 DNS。

推荐组合：

| 场景 | 代理类型 | 低级 Socket 重定向 | 阻断 QUIC | 状态 |
| --- | --- | --- | --- | --- |
| 首页 / 图片 / API / **视频可播** | HTTP（填 HTTP / mixed 端口，如 7890） | 关 | 开 | 已验证可用 |
| SOCKS5 想覆盖**视频** | SOCKS5（如 7893） | **开** | 开 | 已验证可用 |
| SOCKS5 关闭低级重定向 | SOCKS5 | 关 | 开 | 不可用：只能浏览网页，视频失败（本机 DNS 解析成 IP 交给代理） |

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

### 实战：定位「一个接口卡 ~20 秒」

典型症状：X 有时能用、大部分时候要等 ~20 秒才返回一个接口，有的接口干脆打不开，访问一个列表等 1 分多钟最终也能出来。日志里 `connectionProxyDictionary getter` 的间隔正好是 **17.7s → 20.0s → 15.0s** —— 说明慢在**请求等待超时**，不是连接建立（局域网代理的 TCP connect 通常 <1 ms）。

`HTTP CONNECT` 代理下，客户端 `connect()` 的目标是 `代理IP:端口`，20 秒发生在隧道建立**之后**（代理服务器连目标 / TLS / 服务端响应），connect 层看不到。因此新版加了三层只读观测：

| 标签 | 输出 | 能回答什么 |
| --- | --- | --- |
| `[obs]` | `域名 (IP:端口) → 经代理 / 直连·绕过代理 · errno · 耗时` | 请求到底有没有走代理；哪些连接绕过了代理字典 |
| `[dns]` | `域名 → N 地址 (IPv6 N) 耗时 [IP 列表]` | 本机 DNS 是否慢 / 失败 / 解析出大量 IPv6（IPv6 超时是 20s 卡顿的常见来源） |
| `[req]` | `发起 GET host` 与 `[W] 请求 5 / 20 秒仍未完成: GET host` | 哪个接口卡住、卡了多久；与 getter 的 20 秒间隔对照 |

诊断报告新增字段（点「连接统计」复制）：

```
观测连接    123
  经代理    45
  直连/绕过 78
  connect失败 2
DNS 解析    56 次 · 失败 3 · 平均 45 ms · 最慢 1203 ms
会话创建    3 · 代理字典读取 266
最近连接 / DNS（按目标采样）：
  22:07:12 api.example.com (1.2.3.4:443) → 直连/绕过代理 · 连接中 · 0.3ms
```

判读：

- **大量 `直连/绕过代理`** → 目标 App 用了 Cronet / 独立网络栈，代理字典层覆盖不到 → 开启「低级 Socket 重定向」。
- **DNS 平均/最慢耗时很大，或 IPv6 地址很多** → 本机 DNS（尤其 AAAA 查询）超时；可换 DNS，或开启低级重定向让代理远端解析。
- **`[req] 请求 20 秒仍未完成` 但 `[obs]` / `[dns]` 都很快** → 等待发生在代理隧道之后，属于**代理服务器端**连目标慢或超时，进程内 hook 无能为力；换节点 / 端口 / 协议。
- **`connect失败` 多且 errno 为超时 / 不可达** → 检查代理地址、端口、防火墙。

「深度连接观测」默认开启；排查完在「诊断」区关掉即可，连接路径随即恢复为原始 `connect()` 直通，零额外开销。这部分日志是临时的，问题定位后可以整体移除观测代码。

### dev.17：为什么 X 的日志里一条 `[obs]` 都没有

真机日志（X / iOS 16.6.1 / HTTP 7890 / `socket=0`）显示：`观测=开`、代理字典每次 getter 都正确注入、Ping 7–11 ms、`HTTP CONNECT 200`，但整整 3 分钟里 **0 条 `[obs]`、0 条业务域名 `[dns]`**，只有一条系统 NTP 的 `time.google.com`；同时 `[req]` 里 `x.com` / `twitter.com` 被反复重发 5 次、`api.twitter.com` 的 POST 每 10 秒一次——典型的**请求超时重试**。

结论：X 的网络流量走 **CFNetwork / Network.framework 高层栈**，没有经过我们可重绑的 BSD `connect()` / `getaddrinfo()` 符号。iOS 15+ 系统库普遍使用 dyld chained fixups，经典 fishhook 只覆盖 App 自身二进制的 lazy stub；YouTube 的 Cronet 在 App 二进制里所以「低级重定向」有效，X 则基本无效。因此：

- 「低级 Socket 重定向」和「阻断 QUIC」对 X 这类 App **基本不生效**，别再拿它们当修复手段；
- 代理只由 `NSURLSession` 代理字典提供，而字典已注入成功 → **卡顿不在插件注入层**；
- 诊断报告新增「BSD socket 层覆盖率」段落，启动 12 秒后若 `connect() 观测 = 0` 会输出一条 `[W] [diag]` 提示。

dev.17 因此补了三类东西（都在「深度连接观测」开关下）：

1. **请求最终结果**：`[req] 完成/失败 GET api.twitter.com · 18.4s · HTTP 200 · 12KB` 或 `· -1001 请求超时`，0.5/1/2/3/5/8/12/20/30/45/60/90 秒轮询，只写一次结果；`chat-ws.x.com` / `api-stream.twitter.com` 等 WebSocket 识别为长连接，不再误报 5s/20s。
2. **Ping 双探针**：固定基准 `www.google.com` + 可配置的「Ping 对照域名」（默认 `api.twitter.com`）。基准 10 ms 而对照域名 6 秒超时 → 代理服务端对该域名的分流规则 / 出口节点慢，是**代理配置问题**，与 dylib 无关；把对照域名改成卡住的接口域名即可复验。
3. **请求耗时统计**：诊断报告记录追踪数、成功/失败、`>20s` 数、平均/最慢耗时与最近 12 条结果明细。

快速定性步骤：把「Ping 对照域名」改成 `api.twitter.com` → 保存 → 点已存代理触发 Ping → 看 `[基准]` / `[对照]` 两行。若两者差异巨大，去代理服务端（Clash / Mihomo 等）看 `api.twitter.com` 命中的规则与节点，换节点或调整分流；也可把手机全局切到同一代理对比，若同样卡即可 100% 确认是代理服务端。

### dev.18：真机复测结论 + 闪退加固

dev.17 真机诊断报告（X，约 2 分钟）：

```
追踪请求 35（长连接 4）· 已完成 34 · 超过20秒 0 · 平均 1.1s / 最慢 5.0s
[基准] www.google.com 6~15 ms   [对照] api.twitter.com 5~8 ms
connect() 观测 0 · getaddrinfo() 0 · 会话 13 · 字典读取 521
```

**上一轮「代理服务端对 X 域名分流慢」的假设被证伪**：基准与对照都是个位数毫秒，实际请求也全部在 0.5–5 秒内返回，本次运行链路健康、卡顿未复现。结合用户此前「停用→启用插件后立刻恢复正常」的规律，dev.16 那次 20 秒卡顿更可能是**旧 NSURLSession 会话/连接池状态陈旧，或代理服务端当时临时抖动**；导入新 dylib 等于进程重启、会话重建，问题随之消失。不是 dylib 的转发缺陷。

同时这份日志暴露了诊断代码自身的误报，已全部修正：

| 现象 | 旧判定 | dev.18 判定 |
| --- | --- | --- |
| `GET chat-ws.x.com · 60.2s · HTTP 101` | 失败 `[W]` | **网络成功**（101 = WebSocket 升级成功，1xx/2xx/3xx 都算通） |
| `POST api-stream.twitter.com · NSError -999` | 失败 | **主动取消**（App 主动 cancel，非故障） |
| `GET api.x.com · HTTP 404` / `x.com · HTTP 400` | 失败 | **业务错误**（4xx/5xx，网络是通的，单独计数） |
| `任务已释放（按完成计）` | 成功 | **结果未知**（weak task 已释放，读不到结果，不计入成功/失败） |
| Ping 对比行 | 永远打印「差异大说明代理服务端慢」 | 按实际差值动态判定；两者都快时明确输出「代理服务端分流正常，本层未发现瓶颈」 |

长连接不再计入平均/最慢耗时；诊断报告新增「本次判读」一行（无 >20s 且无网络失败 → 直接写「本次运行链路健康，卡顿未复现」）。

**闪退加固（本轮重点）**：dev.17 为每个被采样请求调度 12 个并发 `dispatch_after` block，每个都从后台队列读取 `NSURLSessionTask` 属性，外加一个自定义 `@synchronized` token —— 这是该版本新增的最大并发面。dev.18 改为：

- **单条自调度 0.5 秒递归链**，每个请求任意时刻只有 1 个 block 在飞（`__block __weak` 自引用避免循环）；去掉自定义锁类；task 属性只在链终止时读一次。
- **Ping 探测整个 GCD block 加 `@try/@catch`**，异常降级为一条 `[E] [ping]` 日志并必定回调 completion，未捕获的 ObjC 异常不再终止宿主 App。
- **面板自动 Ping 加 10 秒节流**，反复开关面板不再叠加完整握手；同时不递增 generation，让在途回调仍能正常落地。
- **「深度连接观测」成为总止损开关**：关闭后会同时停掉请求看门狗、连接/DNS 观测、Ping 对照探测和启动 12 秒诊断，只保留代理字典注入本身。若遇到闪退，先关这个开关。

若 dev.18 仍闪退，请提供设备崩溃堆栈（设置 → 隐私与安全性 → 分析与改进 → 分析数据，找对应 App 的 `.ips`；或用 Xcode Devices 窗口导出），并说明闪退时机（启动时 / 打开面板时 / 滑动列表时 / 后台静置时）。仅凭运行日志无法定位 `EXC_BAD_ACCESS` 类崩溃的调用栈。

### dev.19：视频一定无法播放的根因与转发方案

dev.18 真机反馈：**关闭「深度连接观测」后不再闪退**（确认闪退来自 dev.17 新增的观测层，dev.18 已修）；但**连接仍间歇性卡顿**，且**视频一定无法播放**。日志里 `观测=关`、Ping 基准 8–10 ms、字典注入正常、无崩溃 —— 说明代理链路本身健康，问题在覆盖不到流量。

**为什么是「一定」而不是「有时」**：X 的视频由 `AVURLAsset` / `AVPlayer` 加载，它

1. 不读取 `NSURLSessionConfiguration.connectionProxyDictionary`（那是 NSURLSession 专属），
2. 内部连接走系统库（arm64e + dyld chained fixups / PAC），经典 fishhook 只能重绑 App 自身二进制的 lazy stub，覆盖不到 —— 这正是诊断报告里 `connect() 观测 0 / getaddrinfo 0` 的含义。

于是列表 / 图片 / API 走 NSURLSession 能吃代理，视频流量则**始终直连**，与代理类型、节点、QUIC 开关、低级重定向都无关。YouTube 能用「低级重定向 + SOCKS5」救回来，是因为 Cronet 在 App 二进制内；X 没有这个条件。

**dev.19 的解法**：新增「高级 → 视频代理转发（实验）」，把视频流量搬进 NSURLSession 栈。

- Hook `AVURLAsset -initWithURL:options:` / `+URLAssetWithURL:options:`，把 `http(s)://` 重写为自定义 `ppphttp(s)://`。AVFoundation 不认识该 scheme，会把所有字节请求交给 `AVAssetResourceLoaderDelegate`（Apple 官方用于 FairPlay / 自定义加载的机制，不受 ATS 限制）。
- 单例 delegate 用**本插件自己的 NSURLSession**（配置已注入代理字典）请求还原后的真实 URL，再把数据 / 元信息回填给 `AVAssetResourceLoadingRequest`。
- 支持 `Range` 拖动、`206 Partial Content`、单次最大 1 MiB 分片（避免大视频一次性缓冲）、`didCancelLoadingRequest:` 取消、HLS playlist 内绝对 URL 改写（相对 URL 会自然解析到自定义 scheme）。
- 全程 `@try/@catch`、`PPPLogThrottled` 限流日志 `[video]`：`改写视频资源` / `加载 ...` / `转发 ... HTTP 206` / `转发失败 ...`。
- **默认关闭**：关闭时 `PPPAVRelayInstall()` 直接返回，不安装任何 AVFoundation hook，dylib 对媒体路径完全无副作用。运行时打开会幂等安装，仅对**之后新创建**的 AVURLAsset 生效，所以打开后要重新进入播放。

已知边界：`AVPlayer` 若通过其它入口（如 `AVAssetResourceLoader` 自有 delegate、DRM/FairPlay、或 App 自研播放器）加载，转发可能不生效；此时日志里不会出现 `[video] 改写视频资源`，可按日志判断。出现播放异常时关掉开关即恢复系统原生加载。

间歇性卡顿仍需请求耗时数据：dev.18 已重写看门狗，可尝试短暂打开「深度连接观测」复现，看 `[req] ... 耗时 + HTTP 状态/错误码`；若仍闪退立即关掉并提供 `.ips`。

### dev.20：定位「一堆请求卡住 → 突然全通 → 新页面又卡住」

真机反馈（dev.19，X / HTTP 代理）：关掉观测不闪退，但**卡顿变成一种很规律的形态**——打开新页面时一批请求同时卡住，等一段时间「突然一下全部通了」，再开新页面又卡住；请求最终都能返回，只是要等很久。

**日志判读要点（这次最关键的证据）**：

| 观察 | 结论 |
| --- | --- |
| `代理字典读取 701` 次、`会话创建 20`、无 `setter-override` | 字典注入完全正常，插件注入层不是问题 |
| Ping 基准 46–86 ms / 对照 43–62 ms，CONNECT 200 | 隧道握手正常；但 **Ping 只测握手**，不测请求往返 |
| `connect() 观测 0` | 架构边界，X 走 CFNetwork/Network.framework，低级重定向与 QUIC 阻断对它无效 |
| 失败集中在 `firebaselogging-pa.googleapis.com`(-1200)、`app-analytics-services.com`(NSError 310)、`grok.com`(20–25s 后 -999)、`googleads.g.doubleclick-cn.net`(-1200) | **少数遥测/广告/Grok 域名反复失败+重试**，而非业务域名整体慢 |
| `请求 5 秒仍未完成: POST grok.com` → `20 秒仍未完成` → `已取消 25.5s` | 卡住的请求要等超时才释放，同批业务请求排在它后面 |
| 一批 `GET x.com / twitter.com / api.twitter.com / ...` 在同一毫秒发起 | 每批 7–10 个并发，超过 CFNetwork 每主机约 6 条连接 → 排队 |

**机制**：HTTP CONNECT 代理下，每个目标域名要先建隧道。一批请求里夹着几个「注定失败但要等 5–25s 超时」的遥测/广告域名，它们占住有限的隧道/连接；排在后面的 `api.twitter.com`、`pbs.twimg.com` 只能等。等慢请求超时释放，积压的请求瞬间全部完成 → 用户感受到「突然全通」。再开新页面又是一批 → 又卡。这解释了为什么「请求最终能返回，只是要等很久」，也解释了为什么时快时慢（取决于这一批里有没有夹带慢域名）。

**⚠ 上一轮「Ping 对比正常 ⇒ 分流没问题」的结论是假阴性**：对照域名被设成了 `api.twitter.com`——它恰恰是全程最快的域名（0.5–1.5s / 200）。真正卡住的 `grok.com`、`app-analytics-services.com` 根本没被测到。dev.20 起 Ping 结论文案不再无条件写「分流正常」，并提示把对照域名改成诊断报告里失败/最慢的域名。

**dev.20 改动**（commit 见构建记录）：

1. **诊断纠错**：dev.19 报告里 `结果未知 26` 是假象——看门狗在 0.5s 首次 tick 时弱引用的 task 已被 X 释放，说明请求其实**快速完成**了。新增 `快速完成（<2s 已释放）` 分类，且这类健康噪声不再占「最近请求结果」12 个槽位，真正的失败不会被淹没。
2. **按域名排行**：诊断报告新增一段，按 `失败×10 + ≥3s 次数×3 + 最慢耗时` 加权列出 Top 10 域名，直接指出是谁拖慢整批，不必从原始日志里数。
3. **批量峰值**：新增「1 秒内最多发起 N 个请求」指标（N>6 即会排队），把这个卡顿形态量化。
4. **「卡顿缓解（连接池调优）」开关**（高级区，默认关）：开启后把 `HTTPMaximumConnectionsPerHost` 从 6 提到 12、开启 `HTTPShouldUsePipelining`、请求超时压到 20s，让卡住的请求尽快失败释放隧道。仅对之后新建的会话生效，建议开启后重启 App 做 A/B 对比；不适用时关掉即完全恢复。

**建议的排查顺序**：① 导入 dev.20 → 打开「详细日志」+「深度连接观测」复现一次 → 复制「连接统计」，看「按域名排行」的头部是谁；② 把「Ping 对照域名」改成那个域名再测；③ 打开「卡顿缓解」重启 App 对比是否改善；④ **根治手段在代理服务端**：把 `*.googleapis.com`（firebase/crashlytics 遥测）、`doubleclick`、`app-analytics-services.com` 这类域名设为 REJECT / 直连丢弃，让它们立即失败而不占用 CONNECT 隧道；`grok.com` 若不使用可一并 REJECT。这样同批业务请求不再排队，卡顿应从根上消失。手机全局切到同一代理若同样卡，即可 100% 确认与 dylib 无关。

> 视频：本次日志里 `视频转发=开` 但**没有任何 `[video]` 转发记录**，说明这次没有实际触发视频播放（X 可能未走 `AVURLAsset` 的两个入口）。dev.19 的视频转发仍需单独打开一个视频验证；若日志始终无 `[video]` 行，说明入口不对，需要提供该 App 的播放器线索再补 hook 点。

### dev.21：纠正 dev.20 的误判，并给出真正对症的「域名短路」

真机反馈（dev.20 + 打开了「卡顿缓解」开关）：**卡顿没有改善**。这一版的日志把根因彻底锁死了，也证伪了 dev.20 的一个关键推断。

**⚠ 勘误：dev.20 上表最后一行「每批 7–10 个并发，超过 CFNetwork 每主机约 6 条连接 → 排队」是错的。** `批量峰值` 是**所有域名合计**的 1 秒发起数，而 CFNetwork 的「6 条」是**按单个域名**算的。dev.20 日志里那 10 个请求分散在 `api.twitter.com` / `pbs.twimg.com` / `video.twimg.com` / `x.com` / `twitter.com` / `pagead2` / `googleads` / `firebase` / `crashlytics` / `grok.com` **10 个不同域名**，单域名并发从未到 6。因此：

| 事实 | 推论 |
| --- | --- |
| 业务域名 `api.twitter.com` / `x.com` / `twitter.com` / `pbs.twimg.com` / `video.twimg.com` 全部 0.5–1.5 s · HTTP 200 | 代理链路健康，业务请求根本没排队 |
| Ping 基准 68 ms / 对照 54 ms，CONNECT 200 | 隧道握手正常 |
| `会话创建 12 · 代理字典读取 436`；`[tune] 卡顿缓解已应用` 全日志仅 2 次 | 调优只在**会话创建时**写入 configuration，X 的绝大多数请求复用注入前就存在的会话，参数根本没落到它们身上 |
| 唯一 >20 s 是 `grok.com`（24.1 s，App 自己 -999 取消），另有 5 个遥测/广告域名失败重试 | 长尾请求占住代理的 CONNECT 隧道 / 上游队列，这才是「突然全通」的来源 |
| `connect() 观测 0` | 低级重定向、QUIC 阻断、以及任何 BSD socket 层手段对 X 都不生效 |

**结论**：`HTTPMaximumConnectionsPerHost` 从 6 提到 12 改的是一个从未被触及的瓶颈——「卡顿缓解」对 X 基本无效。`timeoutIntervalForRequest=20s` 同样没生效（`grok.com` 是 24.1 s 才被 App 主动取消，不是超时）。这一版起该开关的说明改为「对 X 通常无效」，不再推荐作为排查手段。

**dev.21 改动**：

1. **「域名短路」开关（高级区，推荐，默认关，即时生效）**：命中黑名单的请求在 `-[NSURLSessionTask resume]` 的**最前面**就被 `[self cancel]`，并且**不调用原 resume** —— 请求根本不发送、不建 CONNECT 隧道、不占代理上游队列、不挂看门狗，App 只收到一个 `-999`。默认黑名单已含日志里实测的 `grok.com`、`firebaselogging-pa` / `crashlyticsreports-pa`、`app-analytics-services.com`、`doubleclick` / `googlesyndication` / `google-analytics` / `app-measurement` / `firebaseinstallations` / `crashlytics`，可在面板里逗号分隔自行编辑。因为 `-resume` 每次都读 `+current` 不可变快照，**打开后无需重启 App** 即可 A/B。代价：Grok / 广告 / 遥测相关功能失效，属预期。
2. **诊断纠错**：报告把「批量峰值」改标为「全部域名合计」，新增**「单主机 1 秒峰值」**（在 3 s 采样之前统计，避免被采样抹掉）——只有它 >6 才说明真的发生了 per-host 排队。新增「域名短路」段列出被拦截次数。
3. **Ping 对照域名自动化**：旧的默认值 `api.twitter.com` 是最快域名，连续两版造成假阴性。现在留空即自动选本次「按域名排行」里最慢 / 失败最多的域名；历史存下的 `api.twitter.com` 也按「自动」处理，日志会标注 `[自动选取本次最慢/失败最多域名]`。同时明确写出 **Ping 只测 CONNECT 握手，测不到代理连上游的 20 s**，以「按域名排行」为准。
4. **视频转发命中计数**：报告新增「hook 命中 N 次」。dev.20 日志里 `video.twimg.com` 只有 `HTTP 200 · 79 B` 且**一行 `[video]` 都没有**，说明 X 播放视频没有走 `AVURLAsset` 的两个被 hook 的初始化入口。命中 0 次时报告直接给出这个判断，而不是继续盲目补 hook 引入闪退。需要你**打开视频那一刻**的日志来定位真正入口。

**建议的操作顺序**：① 导入 dev.21 → 打开「域名短路」（黑名单保持默认）→ 直接开新页面对比，无需重启；② 若明显改善，说明瓶颈确认就是这些长尾域名，去代理服务端把它们设 REJECT 可让所有设备受益；③ 若仍卡，复制「连接统计」看「单主机 1 秒峰值」是否 >6，以及「按域名排行」头部是否有新域名需要加进黑名单；④ 视频请单独打开一个视频并贴出那一刻的日志。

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
