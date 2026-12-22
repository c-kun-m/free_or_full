# 小管家 · Phone Assistant 0.11.0

**[索引混合检索使用指南](docs/V011_RAG.md)**　[开发报告](docs/V011_REPORT.md)　[逐题对照](docs/V011_REVIEW.html)　[中文长文验证](docs/V011_TRANSFER.md)　[八小时开发计划](docs/RAG_8H_PLAN.md)

**[足迹地图与主动建议](docs/V010_FOOTPRINTS.md)**　[0.10 测试报告](docs/V010_VALIDATION.md)　[离线真机记录表](docs/V010_FIELD_TEST.html)　[十小时开发方案](docs/FOOTPRINTS_AGENT_10H_PLAN.md)

**[启动 DeepSeek 与查看实测结果](docs/V09_DEEPSEEK.md)**　[手机操作手册](docs/V08_HANDOFF.md)　[0.8 功能和性能验收](docs/V08_VALIDATION.md) · [架构与协议](TECHNICAL_ARCHITECTURE.md) · [配置模型与额度](docs/BACKGROUND_BUDGET.md) · [记忆与 Dreaming](docs/MEMORY_DREAMING.md) · [Go 服务和开发接口](docs/HARNESS_VALIDATION.md)

这是一个可独立打开的 SwiftUI 手机 App。账本、事项统计、支付截图识别、行程、闹钟与表情包可以在未配对时使用。电脑上的自研 Go Harness 负责模型对话、长期记忆、定时整理、人格成长和受限的研究目标。聊天和后台分析分别选模型，后台计费、聊天采集、账本同步、联网和只读 Codex 委托均需主动开启。无需 Siri。

**只想找回一句记忆时**，在「记忆 → 电脑上的记忆索引」查原文。长记忆可翻到上一段或下一段，查看过程中不调用回答模型。需要助手回答时，可以让它自动找依据，也可以先在聊天框写好问题，再点「普通消息 → 本次用索引混合检索（实验）」勾选要发出的原文。只授权这一问。默认关闭，手机不保存向量库。

Windows 在项目根目录用 `python -B scripts/setup_rag.py` 安装，`python -B scripts/setup_rag.py --probe` 在本机测试向量与重排，`.\scripts\start-deepseek.ps1 -RagDir .local/rag` 启动。默认地址仅适用于本机。iPhone 私网连接、Mac 用法、隐私范围和常见问题见[图文指南](docs/V011_RAG.md)。

**打开「今日 → 足迹地图」。** 搜索、长按落点或按当前位置收藏一家店，保存文字、照片和视频。试试「收藏这里，下次坐窗边」「在收藏里搜窗边」「我上次去杭州是哪天」「上个月去过哪些城市」。地图顶部点「回顾」按日、周、月或年查看到访。查询已保存的足迹无需电脑。联网搜索和城市解析使用 Apple 地图服务。默认先核对新城市，后台到访、自动点亮、附近推荐与研究提醒分别开启。

**在电脑上使用 DeepSeek Flash 和 V4 Pro。** Windows 运行 `./scripts/start-deepseek.ps1`，支持已有的 `ds-apikey` 或 `DEEPSEEK_API_KEY`。配对后在聊天页确认「使用 DeepSeek Flash」，在「设置 → 模型与用量」切换到 Pro。前台发送走个人 API 额度。图片上传、记忆重排和付费 Dreaming 分别授权。无需安装 Ollama 或 Qwen。[配置、费用与评测](docs/V09_DEEPSEEK.md)中列出了每个开关的影响。

**想减少发给模型的记忆内容时**，在聊天输入框的消息菜单选择「本次精简检索记忆（实验）」。电脑使用本机索引筛选已确认的证据，只授权这一条消息。该选择默认关闭，筛选本身不调用生成或向量模型。另测的 99 道有证据问题里，精简检索找到 52 道，普通检索找到 60 道。这是[0.10 的对照测试](docs/V010_VALIDATION.md)。0.11 的本地 BGE 双模型在同一组有依据旧题找到 93 道，证据不足时仍会误取。

**在本机按渠道查账。** 输入「记账，用微信支付午饭 25 元，微信 地铁 3 元」，核对保存，再问「今天微信花了多少钱」。空账本开始会显示 2 笔共 28 元。可展开简报核对同周期线索，或进入「今日」按渠道和分类看明细。旧记录保留未标注状态。支付渠道随本机加密备份保存，电脑同步协议保持不变。

「今日 → 交易线索」支持自动收集、试运行、分类筛选和改动后的查重。iOS 27 起，用户可配置[通知自动化](https://support.apple.com/zh-cn/149045)，把微信或银行 App 的可读付款通知交给「接收交易线索」。日常接收无需逐笔截图。小管家在本机筛选，集中核对后记账。没有系统通知的消费和未付款订单仍可能漏掉。微信实际通知覆盖率和 Apple Watch 腕上朗读有待[实机验证](docs/V07_DEVICE.md)。

0.7 增加了两个**默认关闭**的实验功能。电脑可分别配置[看图提问](docs/V07_VISION.md)和[按关键词候选重排记忆](docs/V07_RETRIEVAL.md)。手机发图前有预览，记忆重排逐次授权。遇到遮挡时请先用本机柱状图核对，不把模型生成的金额直接入账。聊天输入「今天支出简报」能在手机上查看已确认总额、分类和对比日期。

实测时可以在电脑浏览器打开[离线记录表](docs/V06_DEVICE_TEST.html)。它按实际支付、可读通知和正确候选分开统计，也能分别记录手机和手表的显示、触感与朗读。使用方法见[实机验证单](docs/V06_DEVICE_CHECKLIST.md)。

## 从体验包开始

- **Apple 芯片 Mac**　先打开一台 iPhone 模拟器。在解压目录执行 `python3 scripts/try-simulator.py`，安装 App 并启动 DeepSeek 电脑服务。离线体验请加 `--demo`，仅安装请加 `--install-only`。预编译 App 供模拟器使用。
- **Windows x64**　在解压目录执行 `.\scripts\start-deepseek.ps1`。离线体验执行 `.\windows\assistant.exe --demo`。默认只监听本机。其他设备连接请看[网络与配对步骤](docs/V05_HANDOFF.md)。
- **源码**　用 [Go 构建服务](docs/HARNESS_VALIDATION.md)，在 `apps/ios` 用 XcodeGen 生成工程后用 Xcode 运行。Go 服务默认端口 4319。真实 API 模式需另配凭据和设备授权。更新前先停服并[备份数据目录](docs/MEMORY_PERF.md)。

在 App 里试试「午饭 25 元，地铁 3 块」「今天花了多少钱」「明早八点提醒我带合同」「今天阅读半小时」「做个表情包 下班啦」。记账、改行程和外发问题都提供确认步骤。语音入口在 App 内。详情见[手机操作手册](docs/V05_HANDOFF.md)。

## 设计与兼容

[0.8 五小时计划](docs/V08_5H_PLAN.md)记录了查账、查重、旧数据兼容与万笔账本的预定验收标准。[0.8 验收结果](docs/V08_VALIDATION.md)给出逐项结果、模拟器测试条件和复现步骤。

[十小时开发计划](docs/V07_10H_PLAN.md)保留了预定验收条件。[支付来源调研](docs/V06_WECHAT_RESEARCH.md)整理了开源项目和漏单验证方法。构建 Go 依赖后，运行 `python -B scripts/eval_agent.py --perf` 可离线验证账本、权限、记忆、打断和评分器。`python -B scripts/eval_deepseek.py` 只展示合成测试计划，增加 `--live` 并指定电脑端可执行文件后才会产生真实请求。旧版离线模型对照实验仍可显式指定本地文件或本地模型。参见[打断和性能](docs/V07_PERFORMANCE.md)及[记忆合库实验](docs/V07_SHARED_RESULTS.md)。[0.6 记录](docs/V06_VALIDATION.md)保留上轮基线。

[系统架构设计](docs/HARNESS_IMPLEMENTATION.md)和[模型用量设计](docs/MODEL_BUDGET.md)保留原评审决策。下方为旧 TypeScript 原型的兼容说明，监听 4318。新版 Go 路径没有 LangChain 依赖，支持向独立 Codex CLI 提交只读问题。旧原型的项目级操作和审批继续独立保留。两套服务没有共用数据库或配对令牌，本次未切换现有正式服务。

<details>
<summary>展开旧版原型的安装、开发与协议说明</summary>

## 现有 TypeScript 原型

独立 iOS 助手 App＋基于 LangChain 的电脑助手。手机提供文字聊天与 App 内语音，Siri 不是使用前提。总体规划见 [技术架构](TECHNICAL_ARCHITECTURE.md)，实际交付范围见 [实施记录](docs/IMPLEMENTATION_STATUS.md)。

电脑端已实现 LangChain `createAgent`、普通聊天、历史关键词查询、Codex 任务工具、流式文字与回答取消，并保留 HTTPS 配对、持久任务、审批、任务取消和事件重放。SwiftUI 源码提供聊天页、电脑任务页、本地缓存、语音转文字、结果朗读和按钮打断。

本文其余内容描述原型基线。新版 App 的语音打断、自动朗读、提醒与模拟器验收范围单列于[当前手册](docs/V05_HANDOFF.md)。

~~~text
iOS 独立 App：文字 / App 内语音 → HTTPS / WSS
                                      ↓
                           LangChain Assistant
                             ├─ 直接对话
                             ├─ 查询助手自己的历史
                             └─ Codex 工具 → TaskService → Codex App Server
                                      ↓
                           SQLite 记录 + 流式文字回传
~~~

## 运行旧版 TypeScript 电脑服务

要求 Node.js 24、pnpm 11，以及用于电脑任务的已登录 Codex CLI。LangChain 聊天还需要独立的模型 API 配置。本次验证机器为 Windows，Codex 版本为 0.166.0-alpha.6；App Server 为实验性接口，升级后需重新运行验证。

~~~powershell
Set-Location D:\project\phone_assistant
pnpm install
pnpm typecheck
pnpm test
pnpm build
pnpm smoke:service
pnpm start
~~~

默认只监听 127.0.0.1:4318。服务会生成本机 TLS 证书，并打印一次性配对码和证书 SHA-256 指纹。配对码 5 分钟内有效，使用一次后失效；需要重新配对时重启服务。

启动聊天功能前，在电脑当前 PowerShell 会话中配置：

~~~powershell
$env:PA_AGENT_MODEL = "替换为你可用且支持工具调用的模型ID"
$env:OPENAI_API_KEY = [System.Net.NetworkCredential]::new("", (Read-Host "输入模型 API Key" -AsSecureString)).Password
pnpm start
~~~

当前模型适配器是 `@langchain/openai` 的 `ChatOpenAI`；LangChain 在本机进程中运行，无需 LangSmith 账号。API Key 不发给手机，也不读取 Codex 桌面的登录令牌。未配置模型时，服务明确报告聊天不可用，保留 Codex 直接任务接口，不返回模拟回答。当前环境未配置模型 API，因此尚未验证真实 LangChain 云端推理的延迟和效果。

如需同一局域网内的 iPhone 连接：

~~~powershell
$env:PA_HOST = "0.0.0.0"
$env:PA_PROJECT_ROOT = "D:\project\phone_assistant"
pnpm start
~~~

手机填写 https://电脑的局域网IP:4318，不能填写 0.0.0.0 或 127.0.0.1。必要时在 Windows 防火墙仅为受信任专用网络开放此端口；本项目不会自动修改防火墙。

默认 Codex 工作在 read-only 沙盒。需要在配置的项目内修改文件时，在电脑上明确设置：

~~~powershell
$env:PA_SANDBOX = "workspace-write"
pnpm start
~~~

项目根目录由电脑启动配置决定，手机不能提交任意 cwd。Codex 的命令／文件审批显示在手机上；本客户端尚未支持的交互请求返回错误，不自动同意。

可用环境变量：

| 变量 | 默认值 | 含义 |
|---|---|---|
| PA_HOST | 127.0.0.1 | 监听地址 |
| PA_PORT | 4318 | HTTPS 端口 |
| PA_DATA_DIR | .local | SQLite 与 TLS 私钥目录 |
| PA_PROJECT_ROOT | 当前目录 | 允许操作的项目 |
| PA_CODEX_BIN | codex | 实际可执行文件路径；不使用 shell 拼接 |
| PA_CODEX_MODEL | 未设置 | 使用 Codex 配置中的可用模型 |
| PA_SANDBOX | read-only | read-only 或 workspace-write |
| PA_AGENT_MODEL | 未设置 | LangChain 助手使用的工具调用模型，与 Codex 模型独立 |
| OPENAI_API_KEY | 未设置 | 助手模型 API 凭证，仅在电脑配置 |

.env.example 是配置说明，不会自动加载。数据目录应只对当前操作系统用户开放；Windows 下应使用本地用户目录／合适的 NTFS ACL。当前原型未实现凭证轮换、设备撤销管理页和数据库加密。

## iOS 客户端

iOS 源代码在 apps/ios。本地开发环境为 Windows，仓库通过 GitHub Actions 的 macOS runner 编译与运行模拟器测试。iPhone 安装、签名和实际联网验收使用你的 Mac 与 iPhone。模块范围与验收步骤见 [iOS 客户端模块](docs/IOS_CLIENT_MODULE.md)。

在 Mac 的仓库根目录执行 `bash scripts/check-ios.sh`，可以复现自动化检查（需 Xcode、iPhone 模拟器和 XcodeGen）。报告输出到 `apps/ios/build`。

1. 在 Mac 安装兼容 iOS 18+ 的 Xcode 与 XcodeGen。
2. 在 apps/ios 目录运行以下命令。
3. 在 Xcode 中设置自己的 Signing Team 和唯一 Bundle Identifier。
4. 选择 iPhone 真机，运行应用并允许局域网访问。

~~~sh
cd apps/ios
xcodegen generate
open PhoneAssistant.xcodeproj
~~~

在手机选择“配对电脑”，填写 HTTPS 地址、电脑打印的证书指纹和一次性配对码。凭证存入 Keychain，不出现在请求 URL 中。

客户端只接受与输入指纹完全匹配的服务器证书，不全局信任自签证书。原型使用人工复制指纹建立首次信任；具体 ATS／真机证书行为仍需 Mac 端编译及设备验证。

“聊天”页支持文字输入、阅读回答、切换历史会话；“电脑任务”页显示 Codex 输出、执行审批和停止按钮。普通聊天由 LangChain 助手回答，要求电脑执行工作时才调用 Codex 工具。继续旧 Codex 上下文时，可以告诉助手对应任务编号或描述，助手先查询再续接。

点麦克风开始 App 内录音，结束后可以编辑识别文字再发送；点“朗读”播放文字。点“打断回答”或再次开启录音，会立即停止本机播报，并请求电脑停止当前回答。新消息也会中止旧的回答代次。**这不等于取消已经提交的 Codex 工作**，停止执行需要使用“电脑任务”中的停止按钮。

语音采集最长 45 秒；优先使用设备支持的本地识别，否则可能使用 Apple 的语音识别服务。进入后台停止录音／播报并关闭事件连接，回到前台读取快照并重连。尚未实现无需按钮的全双工连续语音、自动结果播报或后台唤醒。

网络失败后的“重试发送”复用 request_id，界面保留未确认消息。服务器明确拒绝的请求可恢复到输入框编辑。草稿、待发送请求与聊天／任务快照保存在受文件保护的本地文件中；重复配对会在待发送消息处理完后开放。实时事件只获取变更的单条记录，缓存写入合并到约每秒一次。此缓存是第一阶段实现，不是长期记忆数据库。不同配对身份使用独立缓存。

## 验证 Codex

~~~powershell
# 只检查协议握手和登录状态，不启动模型任务
pnpm smoke:codex

# 启动一个真实、只读、禁止调用工具的简单回答任务
pnpm smoke:codex --run

# 排查协议时打印方法名及受限的错误摘要，不打印凭证或完整协议消息
pnpm smoke:codex --run --trace
~~~

真实模型请求会使用已有 Codex 账号及额度。实际输出依赖账号、模型、插件启动与网络状态；握手成功不等于模型任务成功。

2026-11-10 的真实只读任务已返回 READY 并完成；测试中曾出现 responseStreamDisconnected 重试，前两次尝试在 90 秒超时后中断。当前环境的上游网络延迟需要后续诊断，不应据此承诺稳定秒级响应。客户端会显示重试进度。

## 旧版原型的接口

除 health 与一次性配对兑换外，均要求 Authorization: Bearer 设备令牌。

| 方法 | 路径 | 功能 |
|---|---|---|
| GET | /health | 基本存活与协议版本 |
| POST | /v1/pairings/claim | 一次性配对，返回设备令牌 |
| GET | /v1/info | 协议和项目名称 |
| GET | /v1/snapshot | 聊天＋任务的一致快照与游标 |
| POST | /v1/chats | 向 LangChain 助手提问；request_id、prompt、可选 conversation_id |
| GET | /v1/chats/:id | 单轮聊天、回答状态和关联 task_ids |
| POST | /v1/chats/:id/cancel | 停止本轮回答；不自动取消已提交任务 |
| POST | /v1/tasks | request_id、prompt、可选 conversation_id |
| GET | /v1/tasks | 最近 100 个任务与一致快照游标 |
| GET | /v1/tasks/:id | 任务快照 |
| POST | /v1/tasks/:id/cancel | 请求停止任务 |
| POST | /v1/tasks/:id/approval | approval_id、allow |
| GET | /v1/events/history?after=0 | 按游标查询持久事件 |
| WSS | /v1/events?after=0 | 可重放的事件通知 |

示例请求体：

~~~json
{
  "request_id": "a-unique-client-request-id",
  "prompt": "请概述这个项目当前有哪些模块。"
}
~~~

任务接口返回接受不等于执行成功。取消也不等于撤销已经产生的文件修改。

## 旧版原型的数据与恢复

- SQLite 在独立 worker 中运行，启用 WAL。
- 聊天 `running / succeeded / cancelled / failed` 与 Codex 任务状态独立保存。
- LangChain 使用有长度上限的近期上下文；历史关键词查询只访问当前设备记录，不启动 Codex。
- 回答最多 64,000 个 JavaScript 字符、每轮最多一个 Codex 提交、图执行深度上限 12、回答时限 120 秒。
- 重启停止未完成回答，不恢复工具循环，不重放可能产生副作用的命令。
- 任务状态与事件在同一事务提交。
- 相同设备的 request_id 唯一；重复且内容相同返回原任务，不同内容返回 409。
- 任务按项目串行，避免多个写任务同时操作工作目录。
- 重启后所有未结束任务标为 unknown；不会自动重放可能产生副作用的命令。
- unknown 会话不能直接自动续跑，需要核对后创建新会话。
- 事件是任务快照的失效通知，客户端读取快照后跳过已覆盖的旧事件。
- 单任务正文暂限 256,000 个 JavaScript 字符，超出时显式显示截断标记。
- 列表暂限最近 100 个任务，尚未实现分页、自动归档与历史清理。
- 聊天快照也暂限最近 100 轮；关键词检索保留原记录 ID，尚未实现摘要、向量或图谱。手机缓存和首连快照还需做大数据量压力测试。

## 项目结构

~~~text
apps/companion/src/
  main.ts               配置、TLS、进程入口
  server.ts             认证、配对、HTTP、WebSocket
  assistant.ts          LangChain createAgent、模型与四个工具
  chats.ts              聊天去重、上下文、打断、恢复
  tasks.ts              去重、队列、取消、恢复
  codex.ts              本机 App Server 适配
  storage/              SQLite worker
apps/companion/tests/   生命周期与协议测试
apps/ios/               SwiftUI 客户端与 XcodeGen 配置
packages/protocol/      共享协议类型与请求校验
scripts/                真实 Codex 冒烟检查
docs/                   实施记录与限制
~~~

</details>

## 后续验证

0.11 构建 12 已验证普通和小屏 iOS 模拟器、Windows 与 Apple 芯片 Mac 的本机检索。实际 iPhone、手表、移动网络及付费回答仍需单独验证，具体范围见[开发报告](docs/V011_REPORT.md)。

使用单独的测试账号和明确的试用预算，在已签名的测试设备上核对语音回声、电话中断、锁屏提醒和真实服务商的用量回执。0.10 的早期开发包已在 iPhone 上安装启动。包含足迹地图和主动建议的构建 11 完成模拟器验证，还没有在真机、Apple Watch 或实际模型账号上验收。可用[离线记录表](docs/V010_FIELD_TEST.html)保存每项实测结果。
