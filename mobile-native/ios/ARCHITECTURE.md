# Orca Native iOS

SwiftUI 客户端与 Expo 参考实现并行，SwiftPM 包和 App 路径都在本目录。最低部署版本为 iOS 17。现有 Desktop、orcad、Relay 和 phone RPC 仍是服务端边界。

| 模块             | 职责                                                                                                                               |
| ---------------- | ---------------------------------------------------------------------------------------------------------------------------------- |
| OrcaProtocol     | 配对 offer、RPC 数据、mutation fingerprint、journal cursor 和投影。与宿主契约保持相同字段和语义。                                  |
| OrcaTransport    | WebSocket、E2EE v2、设备证明、Keychain、Relay Director/Cell 及连接代次。crypto primitives 使用 CryptoKit 和 libsodium。            |
| OrcaCore         | 配对、Bot/Agent/Owner Items、只读终端 transcript、附件和会话缓存。宿主记录为消息、审批和 Items 的事实来源。                        |
| OrcaMarkdown     | 按字节位置给完整块分配稳定 ID，仅重新解析流式尾部。行内 Markdown 由 SwiftUI 的 AttributedString 显示。                             |
| OrcaVisuals      | 按设备、宿主、会话和 revision 读取 HTML 与图片。独立 WKWebView 使用非持久化存储、iframe sandbox、CSP、远端资源拦截及隔离内容世界。 |
| OrcaUI / OrcaApp | SwiftUI 宿主、配对、对话和决策。UIKit 相机桥接归 UI，OrcaApp 仅负责应用入口和 iOS 配置。                                           |
| OrcaProbe        | 命令行只读联调。支持向本机 listener 发送 hello，或用通过 stdin 提供的一次性测试 offer 读已认证状态。                               |

## v1 里程碑

| 阶段                                          | 实施与验收                                                                                                                                                                                                                                                           |
| --------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| M1 协议与对话 / 决策 Spike                    | 解析 mobile / Relay offer，确认主机指纹，验证 v2 固定公钥与设备证明。建立直连及 Relay 拨号、能力查询、Keychain、代次续订，跑 Bot Home Chat、结构化会话、权限及 Needs you 单选决策。用上游 transcript 向量、加密 RPC fixture、失败的写入回执和只读 runtime 探针验收。 |
| M2 会话、Markdown、Visuals、附件、多 provider | 已接入按宿主检测的 provider 新开 Bot 对话、历史页、运行停止和续传、多题问答、Needs you 决策、只读终端 transcript、增量 Markdown、隔离 Visuals 及附件。后续用真实 Codex / Claude / Cursor / Pi 会话、Item 并发变更和长文本流验收。                                    |
| M3 Worktree、Git Diff、文件、Automations      | 已接入独立的执行宿主路由、Git 与文件夹目录、只读文件、工作区 / 分支 / 提交 Diff，以及自有自动化的管理与运行历史。隔离 orcad 验证本地路径，跨宿主转发仍需实机联调。                                                                                                   |
| M4 交互 PTY                                   | 已接入终端列表、新建、输入回执、窗口尺寸、二进制快照和恢复令牌。SwiftTerm 默认，xterm.js 本地兜底。同一份字节流在两套引擎回放，真实 PTY 已在隔离 orcad 联调。                                                                                                        |
| M5 APNs 与恢复                                | 已接入通知权限、APNs 注册与解绑、通知和 URL 跳转、按宿主恢复和设置页。真机签名、APNs 实际投递、与公网 Relay 的联合验收待补。                                                                                                                                         |

M1–M5 的 Native 范围见上表。公网 Relay、长时间挂起及真机 APNs 仍是发布前验收项。当前工程使用调试 Bundle ID `dev.onee.orca-native`。

## M2 实现边界

- 会话读取分为结构化 journal 和只读终端 transcript。打开终端 transcript 需要 provider 及 provider session ID。交互式 PTY 使用 M4 的独立终端页面。
- `ConversationStore` 按设备、宿主和会话分目录，原子持久化有上限的 transcript/cursor 和待确认发送。发送先保留 `clientMessageId`，出现未知结果后查询 `sendRecorded`。宿主证实未接收时恢复草稿。历史窗口及工具输出预览受宿主协议限额。
- 附件使用 `uploadStart/Append/Commit/Abort`，分块最多 384 KiB。连接中断后持同一 `pasteId` 重开，宿主可返还已提交结果。图片随消息传 `image-ref`，其他文件以 Orca 文件引用提交。附件预览分别走 `read` 和有快照的 `readTextChunk`。
- Visuals 只接收宿主已授权会话的 HTML 文件名。常规预览允许受限内联脚本，带有宿主图片的预览采用静态模式。尺寸消息和打开当前对话内已知的 Visual 是唯一桥接动作。原生代理拒绝其它导航，外部 CDN Visual 需要宿主随附可离线运行的内容。[Apple 的内容世界接口](https://developer.apple.com/documentation/webkit/wkusercontentcontroller) · [iframe 沙盒](https://developer.mozilla.org/en-US/docs/Web/HTML/Reference/Elements/iframe)

## M3 工作区与执行宿主

- 配对宿主负责 `mobileRelay.hosts.list`。`WorkspaceEndpoint` 只有在配对连接声明 `mobile.desktop-relay.v1` 且目录标记目标 `ready` 时，才为 `runtime:` 宿主添加顶层 `executionHost`。发送前在同一连接代次确认转发能力。执行宿主不可达时保留原目标。没有显式目标的 `default-scope-host` 调用由桌面决定作用域。
- `WorkspaceCatalog` 合并 `repo.list`、`worktree.ps` 与 `worktree.list`，按宿主和工作区 ID 去重。旧版宿主可能把文件夹注册的主目录回报为 Git，类型需同时查 Repo。Git 视图要求目标宿主声明 `git.history-refs.v1`，比较结果用宿主给出的完整提交 ID 和 merge base。二进制 Diff、服务端限额和本地复杂度上限分别处理。
- 文件服务只读。目录用 `files.readDir` 的 `after` 与 `limit` 浏览，小文件用 `files.readPreview`，旧宿主可回退 `files.read`。大文本按 48 KiB 页取 `files.readChunk`，核对文件标识、大小及时间戳，最多保留 512 KiB，并处理跨页 UTF-8。纯 SSH 路径和符号链接入口在手机端留为不可打开的条目。
- 自动化按所选执行宿主读取。现有工作区可设为新自动化的运行目标，名称、指令、Agent 和定时规则可以编辑。已有事件触发规则保留，桌面可调整这些规则。更新、启停、删除和立即运行使用 owner precondition（宿主提供时）。运行历史按预览页读取，`rerun` 与 `cancelRun` 在客户端拒绝。
- 使用独立 profile 和回环端口启动已安装的 orcad。Swift 客户端以手机 offer 注册并认证，确认协议 v3、两类工作区目录、`session.tabs.list`、文件目录和预览、连续两页大文本读取，以及工作区 / 分支 / 提交三类 Diff。实际创建、编辑、读取、查询历史及删除测试自动化，`runNow` 回执为 `pending`。跨宿主转发与代次失效由线协议和路由测试覆盖，公网 Relay 和真实远端执行宿主尚未联调。

## M4 交互式终端

- `TerminalService` 沿用 M3 的执行宿主路由。终端列表、工作区内新建、窗口尺寸、输入与输出额度各走 phone 允许的 RPC。输入优先用 `terminal.openInputSession` 与 sequenced `terminal.send`，串行检查宿主回执。结果未知时停止后续输入，重连后重新开序列，待确认按键由用户决定是否重输。调整屏幕或键盘时刷新 viewport，点击「适配手机宽度」切到 `auto` 模式，尊重宿主的显示控制权。
- `RPCConnection` 按加密连接与订阅的 `streamId` 分发 `terminal.subscribe` 二进制帧。页面离开或进入后台时退订，前台用上一条流的令牌及已接收的 UTF-16 单位数恢复。过期令牌、丢帧或宿主无法证明连续时由新快照替换屏幕。重连后的输入和额度回执绑定新连接代次。交互使用单终端流，终端多路复用仍归后续扩展。
- `OrcaTerminal` 默认使用 SwiftTerm 1.21.0 的 UIKit 视图。菜单可按本机偏好手动切换到随包提供的 xterm.js 5.5.0，继续回放同一批原始字节和窗口尺寸。xterm 使用非持久 WebKit 数据存储、局部资源和 CSP。导航、远程资源、终端请求打开的链接及 OSC 52 读写剪贴板被拦截。显式粘贴由原生按钮触发，两套引擎均处理 bracketed paste 和应用光标模式。
- `swiftTermAndBundledXtermReplayTheSameByteStream` 把同一组字节和尺寸事件送给 SwiftTerm 与实际随包 xterm.js 的离屏 WebKit，核对 256 色、跨分片 UTF-8、中文双宽单元格、alternate screen、真实 Vim 样本、180 行回滚，以及 32×8 到 42×12 的尺寸变化。两套引擎满足这些断言，SwiftTerm 继续作为默认以保留 UIKit 输入和选择行为。对照覆盖终端状态，像素、真机输入法与性能仍待实机验收。 [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) · [xterm.js write](https://xtermjs.org/docs/api/terminal/classes/terminal/#write)
- 隔离 orcad 实测创建并回读终端列表、二进制快照、序列输入回执、STDOUT、`stty size` 返回实际 29×92。断线后验证了快照回补，也在有基线的终端上实测了令牌续接，只收断线期间缺失的输出。公网 Relay 上的交互时延与切网恢复、tmux、多面板并行和 Duo 键盘实操仍待验收。

## M5 推送、路由与恢复

- APNs 权限由设置页按需请求。`OrcaNotificationDelegate` 收集系统 token 和通知点击，内存中的 token 只通过已鉴权的配对宿主 RPC 发送。每个宿主串行处理 `notifications.registerPush` 和 `notifications.unregisterPush`，合并同 token 重复注册。关闭系统权限或 App 内关闭推送时，在宿主可达后解绑。设置页展示在线路径、待决定数、推送状态和终端引擎。
- 原有 APNs `orca` 载荷以固定公钥指纹识别唯一配对宿主，再用认证 RPC 重新读取 Bot、session、审批、Item 或 PTY。旧式 `paneKey` 带 Chat pane 派生标识、Bot Item 前缀或终端 pane 地址。相同名称的宿主保持独立，重复指纹以及多处匹配均要求明确目标。URL 支持 `orca://bot/<id>`、`orca://session/<id>`、`orca://approval/<id>?session=<id>`、`orca://item/<id>`、`orca://terminal/<handle>`，可用 `host` 和 `executionHost` 限定范围。连接器授权回调和群组专用页面仍沿用已有客户端。
- 恢复由场景状态和 `NWPathMonitor` 驱动。后台/断网关闭旧连接代次，前台重新竞速直连和 Relay，并在确认设备身份后接受新 runtime ID。Relay 返回的已验证 Cell 和直连地址写回本机凭据。同一配对宿主的视图共享连接，切换宿主不会把旧宿主的结果写进新视图。会话重订阅使用 journal cursor 和 `sendRecorded`，PTY 使用恢复令牌和新代次。待决定角标重读宿主状态。iOS 后台推送用于系统通知和 tray 撤回，App 在下次可运行时恢复同步。
- M1 配对、扫码和直连/Relay，M2 Bot 对话、结构化会话、Markdown、附件、Visuals、决策和只读 transcript，M3 工作区、Git Diff、文件与 Automations，M4 PTY 和双渲染器，M5 推送、深链、恢复与设置均已接入 Native。M4 的真机输入法及 tmux，M5 的 APNs 真机投递、正式 topic、长时间休眠、公网 Relay、LAN/Tailscale 切网与真实远端宿主仍待外部验收。

### M5 本地验收

- iOS 27.1 的独立 Duo 模拟器使用真实手机配对 offer 连接隔离 `orcad`，冷启动 `orca://session/…` 到结构化会话。重启同端口宿主后，用既有设备身份重新连入，热启动 `orca://bot/…` 到原 Bot。常用 Duo 的已有配对也保留，更新后仍与本机 Desktop `:6768` 建立连接。
- 隔离 `orcad` 使用独立 profile 和临时 HTTPS 网关，跑通宿主 challenge/session、sandbox 测试 token 的 `registered=true` 回执和解绑回执。真实通知载荷解析和目标匹配使用相同认证读取链路，APNs 网关投递及签名真机留待后验。
- SwiftPM 38 项测试覆盖推送注册、撤销、token 更新、宿主指纹路由、多宿主、网络/场景切换与旧连接代次。iPhone Duo iOS 27.1 Debug 构建通过。

### 真机签名与 APNs

1. 在 Apple Developer 启用正式 App ID 的 Push Notifications，生成对应环境的 provisioning profile。Xcode Target 填 `DEVELOPMENT_TEAM` 和 `PRODUCT_BUNDLE_IDENTIFIER`。保留 `ORCA_APNS_TOPIC` 默认引用 Bundle ID，或填与 App ID 一致的值。
2. 真机 Debug 的 `ORCA_APNS_ENTITLEMENT=development`、`ORCA_APNS_ENVIRONMENT=sandbox`。Release 分发的两项均为 `production`。真机签名使用 `OrcaApp/OrcaPush.entitlements`。模拟器继续使用调试 Bundle ID。 [Apple 注册文档](https://developer.apple.com/documentation/usernotifications/registering-your-app-with-apns)
3. 配对宿主启动环境设 `ORCA_PUSH_GATEWAY_URL`。iOS 同名 build setting 可填实际网关地址用于设置页展示，设备不会自行向网关提交 token。网关配置 `ORCA_PUSH_PUBLIC_URL`、`ORCA_PUSH_APPLE_TEAM_ID`、`ORCA_PUSH_APNS_KEY_ID`、`ORCA_PUSH_APNS_KEY` 和 `ORCA_PUSH_APNS_TOPIC`，由网关保存签名密钥及下发 APNs 通知。 [Push gateway 配置](../../cloud/README.md)
4. 真机验收时先开启 App 推送并确认宿主已注册，再验证实际投递、点击、通知撤回、换 token、退出权限与跨宿主跳转。通过系统后台启动或通知点击后，复查未确认发送只出现一次，以及原 PTY 能续接。 [Apple 投递文档](https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns)

## 本地验证

从仓库根运行，构建产物放在缓存目录。

```sh
ORCA_BACKGROUND_LAUNCH=1 timeout 240 swift test \
  --package-path mobile-native/ios --scratch-path "$HOME/.cache/orca-native-m2/swift" \
  --skip-update --only-use-versions-from-resolved-file --jobs 2 -Xswiftc -j2 --no-parallel

ORCA_BACKGROUND_LAUNCH=1 timeout 240 xcodebuild \
  -project mobile-native/ios/OrcaNative.xcodeproj -scheme OrcaNative -configuration Debug \
  -destination 'platform=iOS Simulator,id=0533F8DF-E8F1-4264-9514-CDE37DC83B16' \
  -derivedDataPath "$HOME/.cache/orca-native-m2/xcode" \
  -clonedSourcePackagesDirPath "$HOME/.cache/orca-native-m2/xcode-packages" \
  -scmProvider system -skipPackageUpdates -jobs 2 OTHER_SWIFT_FLAGS=-j2 build

ORCA_BACKGROUND_LAUNCH=1 timeout 20 "$HOME/.cache/orca-native-m2/swift/debug/orca-native-probe" \
  --hello-only ws://127.0.0.1:6768
```

模拟器 ID 来自本机 `xcrun simctl list devices available`。探针 `--status-stdin` 可用于隔离的本机 orcad 及一次性测试 offer。探针不打印 token 并且只调用 `status.get`。

M2 用 Xcode 27.1 构建 iPhone Duo / iOS 27.1 模拟器通过。首次构建发现 WebKit 返回可选规则列表，添加规则失败保护后复验通过。修正附件测试的字典可选值解包后，完整 Swift 测试在提交 `45efbc6fb9c` 上编译并执行，16 项全部通过，其中 8 项为 M2 新增用例。

### M2 本机端到端联调

- 独立 `orcad` 使用临时 profile 和回环端口。Swift 探针和 iPhone Duo 模拟器均使用本机管理套接字签发的一次性手机 offer。`status.get` 返回协议 v3。设备注册后持 Ed25519 密钥重新鉴权，SwiftUI 重启后通过 Keychain 读取已配对宿主。配对确认页在校验通过后收起键盘。安装到模拟器时须保留 Xcode 默认签名，未签名构建调用 Keychain 会返回 `-34018`。
- 缺少客户端 `agent-session.structured.v1` 时，宿主会以 `structured_agent_session_unsupported` 拒绝历史、订阅、发送和附件请求。新增已实现的结构化能力声明后，`bots.roster`、`bots.chat.open`、`agentSession.history`、订阅 snapshot 和 batch、发送及 `sendRecorded` 均通过真实宿主。旧票据交换、token 复登和能力更新后读取历史也通过。模拟器渲染 Markdown 和代码块，展示沙盒 HTML 并验证重载和关闭。重复读 Visual 返回 `unchanged: true`。
- 测试宿主接入本地 Codex app-server fixture。macOS 应用内的 orcad 模板没有自己的 `bin/orca-provider-exec`。联调用隔离副本并放入同一安装包的辅助程序。真实 Orca 负责会话、journal、附件和 Items，生成式回复由 fixture 提供。
- Swift 分两段上传并提交 460,000 字节的文本。读取的前 256 KiB 逐字节比对通过，UI 预览在边界处提示限额。fixture 从 Bot 自己的会话创建 `Needs you`。手机 RPC 读回列表和详情，模拟器提交 `Approve` 后宿主记为 `e4` 并进入 `working`。`bots.items.owner.status` 返回 `e6`，复查为 `done`。
- Xcode 27.1 的签名模拟器构建通过，SwiftPM 17 项测试全部通过。公网 Relay、真机 LAN、外部模型及 APNs 尚未实测。临时调试 Bundle ID 为 `dev.onee.orca-native`。

协议演进时以仓库中的 [配对 schema](../../src/shared/remote-runtime/pairing/mobile-relay-pairing-offer.ts)、[E2EE 向量](../../src/shared/remote-runtime/e2ee/mobile-e2ee-v2-fixtures.ts)、[RPC 参数](../../src/shared/rpc-contract)、[Agent stream](../../src/shared/agent-session/agent-session-wire.ts) 和 [Relay contract](../../cloud/packages/relay-contract) 为基准。
