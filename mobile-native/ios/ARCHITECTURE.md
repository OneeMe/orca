# Orca Native iOS

SwiftUI 客户端与 Expo 参考实现并行，SwiftPM 包和 App 路径都在本目录。最低部署版本为 iOS 17。现有 Desktop、orcad、Relay 和 phone RPC 仍是服务端边界。

| 模块 | 职责 |
| --- | --- |
| OrcaProtocol | 配对 offer、RPC 数据、mutation fingerprint、journal cursor 和投影。与宿主契约保持相同字段和语义。 |
| OrcaTransport | WebSocket、E2EE v2、设备证明、Keychain、Relay Director/Cell 及连接代次。crypto primitives 使用 CryptoKit 和 libsodium。 |
| OrcaCore | 配对生命周期、Bot/Agent/Owner Items 操作。宿主记录为消息、审批和 Items 的事实来源。 |
| OrcaUI / OrcaApp | SwiftUI 宿主、配对、对话和决策。UIKit 相机桥接归 UI，OrcaApp 仅负责应用入口和 iOS 配置。 |
| OrcaProbe | 命令行只读联调。支持向本机 listener 发送 hello，或用通过 stdin 提供的一次性测试 offer 读已认证状态。 |

## v1 里程碑

| 阶段 | 实施与验收 |
| --- | --- |
| M1 协议与对话 / 决策 Spike | 解析 mobile / Relay offer，确认主机指纹，验证 v2 固定公钥与设备证明。建立直连及 Relay 拨号、能力查询、Keychain、代次续订，跑 Bot Home Chat、结构化会话、权限及 Needs you 单选决策。用上游 transcript 向量、加密 RPC fixture、失败的写入回执和只读 runtime 探针验收。 |
| M2 会话、Markdown、Visuals、附件、多 provider | 对照现有手机能力逐项接入新建/历史/切换、运行状态、工具结果、队列、回退与中断、多组审批和多选/自由文本问答、完整 Items 编辑。把会话/请求读模型从界面移入 Core。原生 Markdown 增量更新；为动态 Visual 新建独立 WebKit 模块，以宿主授权文件名和 revision 读取，非持久化数据、CSP 和窄桥接。附件单独管理上传进度、分段重试和 commit 引用。使用 Codex、Claude 和宿主声明的其他 provider 走完收发、工具、问答和附件。 |
| M3 Worktree、Git Diff、文件、Automations | Core 加 workspace/execution-host 路由与文件/SCM/automation 服务。区分 Git worktree 与普通目录，支持本地和远端宿主、文件浏览编辑、Git diff 和现有移动端动作，按能力提供自动化管理与历史。用 Git workspace、文件夹 workspace 和经 Desktop 导向远端的组合验收。 |
| M4 交互 PTY | 独立终端模块适配 subscribe/multiplex 二进制帧、snapshot、resume、输出顺序、viewport 与 input ack。SwiftTerm 先接同一流，保留 xterm.js 适配点和确定性回放。用 vim/tmux、中文输入、横竖屏、重连补偿和键盘/前后端输入归属验收。 |
| M5 APNs 与恢复 | iOS Push 边界负责通知注册、token 更新和 deep link；Core 根据 host 和 session/Item 身份重新授权并读状态。复用 Push gateway，配置新签名和 APNs topic。补齐 Relay resume 更新、配对落盘恢复与长时间挂起后的回补。以真实 iPhone、LAN/Tailscale/Relay、网络切换、冷启动和权限撤销矩阵验收。 |

官方手机端的完整能力是 v1 发布条件。M1 的限制包括只支持 v2 的 XSalsa20-Poly1305 framing，直接连接只使用配对 offer 地址，Relay 有 invite/resume 拨号与首次凭据提交，持久续期、跨崩溃恢复和已配对端点刷新仍待完成。聊天先显示结构化文本、工具摘要和单选决策，分页、历史缓存、完整 prompt 编辑和 Visuals 等在 M2 交付。APNs 使用临时开发签名之外的发布身份，需 Apple Team、Bundle ID 和可配置的既有 Push 网关。

## 本地验证

从仓库根运行，构建产物放在缓存目录。

~~~sh
ORCA_BACKGROUND_LAUNCH=1 timeout 240 swift test \
  --package-path mobile-native/ios --scratch-path "$HOME/.cache/orca-native-m1/swift" \
  --jobs 2 --no-parallel

ORCA_BACKGROUND_LAUNCH=1 timeout 240 xcodebuild \
  -project mobile-native/ios/OrcaNative.xcodeproj -scheme OrcaNative -configuration Debug \
  -destination 'platform=iOS Simulator,id=0533F8DF-E8F1-4264-9514-CDE37DC83B16' \
  -derivedDataPath "$HOME/.cache/orca-native-m1/xcode" \
  -clonedSourcePackagesDirPath "$HOME/.cache/orca-native-m1/xcode-packages" \
  -scmProvider system -jobs 2 CODE_SIGNING_ALLOWED=NO build

ORCA_BACKGROUND_LAUNCH=1 timeout 20 "$HOME/.cache/orca-native-m1/swift/debug/orca-native-probe" \
  --hello-only ws://127.0.0.1:6768
~~~

模拟器 ID 来自本机 `xcrun simctl list devices available`。探针 `--status-stdin` 可用于隔离的本机 orcad 及一次性测试 offer。探针不打印 token 并且只调用 `status.get`。

本轮用 Xcode 27.1、Swift 6.4 验证。Swift Testing 的 8 项测试通过；iPhone Duo / iOS 27.1 模拟器构建通过。现有 Desktop listener 返回 v2 ready，隔离的打包 orcad 用一次性 runtime offer 完成 E2EE 鉴权，并读回 514 项能力。手机设备注册、真实 Agent/Item 写入、公网 Relay 和 APNs 留待后续联调。本机调试 Bundle ID 暂用 `dev.onee.orca-native`。

协议演进时以仓库中的 [配对 schema](../../src/shared/remote-runtime/pairing/mobile-relay-pairing-offer.ts)、[E2EE 向量](../../src/shared/remote-runtime/e2ee/mobile-e2ee-v2-fixtures.ts)、[RPC 参数](../../src/shared/rpc-contract)、[Agent stream](../../src/shared/agent-session/agent-session-wire.ts) 和 [Relay contract](../../cloud/packages/relay-contract) 为基准。
