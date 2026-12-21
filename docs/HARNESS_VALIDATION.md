# Go 服务、iOS 模型选择与后台用量

**[0.9 模型配置](V09_DEEPSEEK.md)**　[0.5 快速体验](V05_HANDOFF.md) · [本轮验证和限制](V05_VALIDATION.md)

[架构基线](HARNESS_IMPLEMENTATION.md) · [模型与用量规范](MODEL_BUDGET.md) · [旧版 iOS 验收记录](IOS_CLIENT_MODULE.md)

Go 服务有两种启动方式。`--demo` 使用模拟模型。0.9 起，无模型参数时使用 DeepSeek，缺少凭据会在监听前退出。显式选择其他模型时仅启用列出的适配器。即使使用相同的 `--data`，两种方式也使用不同的证书、数据库和设备令牌，需要分别配对。新服务不接受手机传来的 Shell 命令。用户配置独立 Codex 可执行文件、专用登录目录与回合上限后，可授权[只读单步研究](BACKGROUND_BUDGET.md)。原有 TypeScript 服务继续可用。

| 选择 | 对话与语音转写后的文字 | 后台分析 |
|---|---|---|
| 离线演示 | 模拟回复和手动打断 | 合成任务与用量测试 |
| DeepSeek API | 在手机上选择并确认后，主动发送才调用 | 默认关闭，Flash 可启用[付费预算与额外授权](BACKGROUND_BUDGET.md) |
| OpenAI 或 Gemini API | 在手机上选择并确认后，主动发送才调用 | 默认关闭，可为指定版本启用[美元预算](BACKGROUND_BUDGET.md) |
| 本机 Ollama | 指定本机已安装的模型 | 按需分析或受限额约束的定时整理 |
| 内置文本摘录 | 仅用于分析 | 未配置 Ollama 时提供本地规则整理，无需模型密钥或权重 |

## 直接运行

在仓库根目录构建。Go 版本见 [go.mod](../backend/go.mod)。首次构建需要下载 Go 依赖。运行构建好的程序无需 Node 或 Python。离线演示无需模型密钥。

| 平台 | 构建 | 启动 |
|---|---|---|
| Windows PowerShell | `go -C backend build -trimpath -o ../.local/assistant.exe ./cmd/assistant` | `.\.local\assistant.exe --demo` |
| macOS / Linux | `go -C backend build -trimpath -o ../.local/assistant ./cmd/assistant` | `./.local/assistant --demo` |

如果本机仅在项目目录安装工具链，可在 PowerShell 用 `.\.local\go\bin\go.exe` 替代 `go`。程序默认监听 `127.0.0.1:4319`，Ctrl+C 停止。数据写入当前目录的 `.local/go-demo`，只创建演示数据库和单独的 TLS 身份文件。请勿上传该目录或转发终端配对信息。

已有 iOS App 的用户可以在可信局域网显式指定 `--listen 电脑内网IPv4:4319`。在测试用 iPhone 配对页填写实际 HTTPS 地址、终端显示的证书指纹和一次性配对码。配对码五分钟内有效，重启生成新码。旧 App 只能连接一个服务，切换前先处理待发消息。已配对原型的真机不需要为自动化验证重新配对。

- 普通文字返回带「模拟回复」前缀的文字。输入 `hold` 模拟长回答，等看到部分文字再停止。输入 `demo:clock` 测试一次本地工具调用及第二次推理。
- 电脑任务提交 `approval` 会请求一次模拟审批。通过或拒绝都不会真的执行命令。任务状态表示模拟流程结束，具体决策见输出。
- 新版 iOS App 打开「设置 → 模型与用量」，选择「套用预设 → 每天 2 次 · 仅记忆整理」，在底部保存。连续执行三次「模拟一次分析」，等每次结束再点下一次。前两次完成，第三次应显示「今日额度已用完」。切换对话模型，回聊天页发送 `hold` 并打断。后台用量仍为 2。重启电脑服务，刷新设置再查。
- 连接 4318 原型时，设置页会说明该服务不支持新版模型设置。聊天、语音按钮和电脑任务沿用原流程。

## 配置电脑模型

使用 DeepSeek 可以直接运行 [Windows 启动脚本](../scripts/start-deepseek.ps1) 或 [Mac 启动脚本](../scripts/start-deepseek.sh)，启动方式和权限说明见[记忆与 Dreaming](MEMORY_DREAMING.md)。

用逗号分隔同一服务的模型 ID，最多 32 个模型。只列自己有权限使用的文本模型。手机列表反映电脑端配置，实际发送时核验可用性。下列大写模型名需替换成实际 ID，可删去不用的选项。

```sh
# 本机模式。先在可信电脑上启用 Ollama 离线模式，安装模型并启动服务。
./.local/assistant --ollama-local LOCAL_SMALL,LOCAL_LARGE

# 混合模式。先将对应的 API 凭据安全注入电脑进程的环境。
./.local/assistant --openai OPENAI_MODEL --gemini GEMINI_MODEL --ollama-local LOCAL_SMALL
```

Windows 使用 `.\.local\assistant.exe` 和相同参数。配对手机时同样需要指定 `--listen 电脑内网IPv4:4319`。只在可信局域网内开放。真实模式默认使用 `.local/go-live`。配对后的手机会取得电脑配置的对话调用权，前台请求没有后台次数或费用保护。请妥善保管配对信息和本地文件。

- DeepSeek 从电脑进程读取 `DEEPSEEK_API_KEY` 或 `ds-apikey`，也可用 `--deepseek deepseek-flash` 只提供 Flash。使用流式聊天接口，Flash 关闭思考模式，Pro 使用低强度推理。默认不开放后台计费。Flash 需另配电脑和设备上限，见[启用步骤](BACKGROUND_BUDGET.md)。
- OpenAI 从电脑进程读取 `OPENAI_API_KEY`，通过 [Responses 流式接口](https://developers.openai.com/api/docs/guides/streaming-responses/)调用，设置 `store=false`。[OpenAI API 和 ChatGPT 分开计费](https://help.openai.com/en/articles/9039756-managing-billing-for-chatgpt-and-the-api-platform)。尚未接入 ChatGPT 套餐登录，也不读取桌面 Codex 登录信息。
- Gemini 使用 `GEMINI_API_KEY` 和 [streamGenerateContent](https://ai.google.dev/api/generate-content)。三个云端适配器使用固定官方域名，拒绝重定向。不会将密钥、标注为思考的片段或供应商原始错误文本交给手机。
- Ollama 只访问 `127.0.0.1:11434`。按[官方离线配置说明](https://docs.ollama.com/faq#how-do-i-disable-ollamas-cloud-features)设置 **Ollama 服务进程**的 `OLLAMA_NO_CLOUD=1`，重启并确认离线模式。传给助手进程的同名变量无法替代服务端设置。发送文本前检查 `/api/show`，拒绝标明云端转发或缺少本地模型元数据的模型。助手无法证明电脑上的第三方服务是否遵守离线设置。模型生成使用 [Ollama 聊天接口](https://docs.ollama.com/api/chat)。

### 在手机上使用

1. 进入设置选择对话模型，云端选项需要确认。切换模型会新建聊天。普通对话用同一设备、同一会话最近连续使用同一模型的成功记录作为上下文。遇到跳过上下文或单次授权召回的历史回合就截断，最多 6 轮、合计 24,000 字节。生成请求设置 2,048 个输出 token 和 120 秒超时。打断会取消 HTTP 请求，已经产生的云端用量仍可能计费。服务不会自动重试或改用其他模型。
2. 分析默认关闭。可以调整日、周、单任务请求次数，以及每日和单次时长，分别设置各类任务及各模型的日限额。类别限额合计不能超过每日总次数。设为 0 即禁止该类调用。保存后会停止在途分析。调整对话模型不会修改后台策略。电脑撤回能力导致原策略失效时会持久停用旧策略，重新保存后再启用。
3. 在「单次分析」输入一份不超过 16,000 字节的笔记，选择记忆整理、复盘反思或研究提纲。按保存的类别模型执行。已授权的付费类别会向指定的模型服务商发送资料，选择检索目录的研究任务仅使用本地模型或内置摘录器。输入和结果保存在电脑本地 SQLite，当前数据库未加密。输出为草稿，不修改长期记忆或读取其他应用。公开搜索和 Codex 是另行审批的研究目标，单次分析无权调用它们。离开页面不会取消已受理的电脑任务。可以手动停止或暂停，电脑服务重启后不会重放。

## 一次跑完对照验证

仓库根目录按上表构建 Go 程序，安装原型依赖后运行。

```sh
pnpm install --frozen-lockfile
pnpm check:v1
go -C backend test ./...
go -C backend vet ./...
go -C backend mod verify
# 选做，需 11434 端口空闲。如果已被占用会退出，不会向正在运行的 Ollama 发送内容。
node scripts/check-v1.mjs --local-fixture
```

[对照脚本](../scripts/check-v1.mjs)从[相同的请求样例](../packages/contracts/v1/cases.json)出发，分别启动临时的原型和 Go HTTPS 服务，验证鉴权、单次配对、重复请求、会话续接、取消、审批、快照和 WSS 断线重放。脚本验证真实 TLS 证书，测试结束后关闭临时服务并清理临时数据。

随后在另一个临时 Go 实例上设置两次额度并提交三个独立的模拟整理任务。预期输出如下。

```text
legacy v1 HTTPS/WSS contract passed
native v1 HTTPS/WSS contract passed
background 1 demo-economy succeeded
background 2 demo-economy succeeded
background 3 demo-economy blocked daily
background quota: 2/2, foreground accepted
```

[网关测试](../backend/internal/gateway/api_test.go)额外在第二份任务后关闭数据库并重建服务，使用原配对令牌检查第三份仍被拦截。测试还会检查切换设备的隔离、撤权、暂停在途任务和工具调用的二次计量。

[流式适配器测试](../backend/internal/providers/client_test.go)通过本机 TLS 测试服务器覆盖四种协议、拒绝重定向、错误脱敏、截断和取消。[真实模式网关测试](../backend/internal/gateway/live_test.go)覆盖模型切换、拒绝未授权的云端后台路由、暂停和模型移除。`--local-fixture` 启用真实模式的 Go 可执行文件及临时 Ollama 测试服务，走配对、HTTPS、WSS、笔记分析和重复提交。所有自动化验证均未使用真实账号或模型权重。

## 客户端接口

全部接口使用与 v1 一致的 Bearer 认证。各配对设备暂时是独立空间。演示用例由用户或测试主动提交，同一空间同一时刻只运行一份后台任务。

| 路径 | 行为 |
|---|---|
| `GET /v1/info`、`POST /v1/chats` | `assistant.chat_models` 给出对话清单，真实模式发送消息必须提供 `model_id`。已有请求按原模型和请求编号去重。 |
| `GET /v2/models` | `demo` 区分环境。`chat_models` 为对话清单，`models` 为分析清单。后者为空时不注册其他 v2 路由。演示环境使用两种独立计数的模拟模型。 |
| `GET /v2/background/presets` | 返回关闭、节省、标准、深入四套模板。 |
| `GET /v2/background/policy`、`PUT /v2/background/policy` | 读取当前配置。写入完整配置，携带读到的版本。过期版本返回 409。模型和分类可分别限额。 |
| `POST /v2/background/pause`、`POST /v2/background/resume` | 请求携带 `version`。暂停会终止在途分析，不清零额度。恢复只允许后续请求。 |
| `POST /v2/demo/runs` | 请求示例 `{"request_id":"trial-1","category":"memory","scenario":"single"}`。类别可选 `memory`、`reflection`、`research`，场景可选 `single`、`tool`、`wait`。同编号同内容返回原任务。 |
| `POST /v2/runs` | 按设备策略提交单次分析。示例 `{"request_id":"note-1","category":"memory","note":"午饭 38 元","version":1}`。必须使用当前已保存的策略版本，模型由电脑按策略选取。 |
| `GET /v2/runs/latest` | 返回 `{"run":null}` 或当前设备最近一次受理的分析，支持重连后查询。 |
| `GET /v2/runs/{id}` | 返回状态、模型、结果或触发的限制。已受理不等于已执行。 |
| `POST /v2/runs/{id}/commands` | 当前只接受 `{"action":"cancel"}`。 |
| `GET /v2/usage` | 返回今日和本周总次数、预留、待核对、时长、后台金额、检索次数和重置时间。按 UTC+8 的零点、周一、月初划分。 |

### 0.5 新增接口

| 路径 | 行为 |
|---|---|
| `POST /v2/chat-stops` | 携带 `request_id`。停止信号先于聊天提交时，保留停止记录拦截迟到请求。 |
| `POST /v2/device/revoke` | 携带 `{"confirm":true}`。撤销当前配对并中断连接和工作，保留服务端历史。 |
| `GET /v2/tools`、`GET /v2/goals`、`POST /v2/goals` | 查询能力和目标，按请求 ID 创建计划。 |
| `GET /v2/goals/{id}`、`POST /v2/goals/{id}/commands` | 核对步骤、授权、暂停、重试、编辑或删除。版本不一致时重新加载。 |
| `GET /v2/dreams/report`、`POST /v2/dreams/advance` | 查询最近记录，用 `request_id`、`category` 和 `version` 推进一批来源。 |
| `GET /v2/persona`、`PUT /v2/persona`、`POST /v2/persona/commands` | 分别查询、配置和处理成长建议。 |
| `POST /v2/operations` | 提交 `operations` 数组，每批最多 25 项支出操作。单项带请求标识及基准版本，整批原子提交。 |
| `GET /v2/changes?after=0`、`POST /v2/changes` | 获取当前设备的支出版本及删除标记，读完一页后持久化返回的游标。 |

记忆相关接口和草稿的处理流程另见[记忆说明](MEMORY_DREAMING.md)。[网关源码](../backend/internal/gateway)和[Swift 客户端](../apps/ios/PhoneAssistant/CompanionAPI.swift)给出了确切的方法、字段和响应。

## iOS 模拟器联调

Mac 需要 Xcode、iOS 模拟器、Python 3 和 XcodeGen。在仓库根目录执行下列命令。Mac 试用包带有编译好的服务，可将最后一条命令中的程序路径换成 `./mac/assistant-darwin-arm64` 或 `./mac/assistant-darwin-amd64`。

~~~sh
bash scripts/check-ios.sh
go -C backend build -trimpath -o ../.local/assistant ./cmd/assistant
python3 scripts/check-ios-loopback.py --binary ./.local/assistant --report .local/loopback-01.json
~~~

第二个测试脚本可用 `--device` 指定模拟器 UDID。它把源码复制到临时目录，启动仅监听 `127.0.0.1` 随机端口的临时 Go 服务。使用一次性测试配对资料，不写入个人钥匙串。演示模式验证证书指纹、配对、定时整理、草稿追溯和确认、限额、暂停、单次召回、打断、重连和删除。资料库模式仅用假凭据及内置摘录器，验证策略、符号链接隔离和检索配额。另有两个独立测试服务，分别验证支付核对后的选择性同步及首段文字、打断与重连。结束后删除临时安装及服务数据。可通过 `PA_IOS_SIMULATOR` 给两个脚本指定同一模拟器。`--report` 只写新文件。最新结果见 [0.6 跨端联调](V06_VALIDATION.md)。

### 早期客户端的历史基线

Apple 芯片 Mac、macOS 15.6、Xcode 26.3、iPhone 17 模拟器、iOS 26.2。通过 18 项单元测试、1 项界面测试和 2 项端到端联调测试。Release 版 `.app` 在新建的模拟器中安装启动并重新解压、验签、安装。模拟器包仅适用于 Apple 芯片 Mac 的 iOS 18 及以上模拟器。解压后将 `PhoneAssistant.app` 拖进已启动的模拟器，或使用 `xcrun simctl install booted PhoneAssistant.app`。

| iOS 到同机 Go 服务 | 提交 P50 | 提交 P95 | 打断 P50 | 打断 P95 |
|---|---:|---:|---:|---:|
| 第 1 轮 | 2.226 ms | 3.635 ms | 1.935 ms | 3.708 ms |
| 第 2 轮 | 1.355 ms | 2.042 ms | 1.205 ms | 1.721 ms |
| 第 3 轮 | 1.377 ms | 2.724 ms | 1.199 ms | 2.177 ms |
| 各轮中位数 | 1.377 ms | 2.724 ms | 1.205 ms | 2.177 ms |

每轮先预热一次，再用客户端的 HTTPS 传输层连续发 50 个 `hold` 请求并立即取消。计时到解码服务确认响应，WSS 同时接收状态变化。排除首次 TLS、语音、模型生成和移动网络。压力测试曾在第 50 次打断时返回 429。旧版刷新、发送和打断共用每分钟 240 次，流式输出每 80 毫秒就可能触发一次刷新。现在成功认证的设备将普通操作、详情刷新和停止指令分别限制在每分钟 240、1,200、120 次。配对仍按来源地址每分钟最多 5 次。iOS 已有同版或更新数据时跳过重复拉取，旧协议不带版本时保留原行为。回归测试刻意用完普通和刷新两项限额，再验证打断和暂停能成功。

## Windows 基准结果（0.4 阶段记录）

运行 `node scripts/check-v1.mjs --bench`。每个服务运行两组，每组 50 条同设备的 WSS 连接和 50 轮请求，合计 100 轮。固定第一条连接记录首个版本事件，之后向服务提交取消并计时到收到持久化响应。本机回环、HTTPS 与模拟模型，不含真实推理、移动网络、录音或播放。

| 2026-12-18 最后一次完整运行 | 首事件 P50 | 首事件 P95 | 取消 P50 | 取消 P95 |
|---|---:|---:|---:|---:|
| TypeScript 原型 | 259.60 ms | 261.57 ms | 1.90 ms | 2.77 ms |
| Go 模拟服务 | 3.30 ms | 3.85 ms | 2.70 ms | 3.47 ms |

另用 `node scripts/check-v1.mjs --bench-native` 对比 Go 新旧版本。用 `PA_DEMO_EXE` 指定不同二进制，在同一台电脑交替跑三个 100 次样本，取各轮 P95 的中位数。相对 `3b23802`，首事件从 13.33 降至 3.78 毫秒，取消从 3.58 降至 3.04 毫秒。首次受理在事务提交后立即通知，后续短时间更新仍合并。[万条记忆检索与升级基准](MEMORY_PERF.md)单独测量。

**未满足切换条件。** 上表单次完整对照中，Go 取消确认的 P95 较原型高约 25%，超过 v0.4 设定的 10%。保留原型作为当前正式路径。首事件测量的是服务受理消息，不能当成语音打断或模型首字速度。原型按 250 毫秒轮询，Go 由事务提交触发通知并合并短时间内的更新，两者的差异包含调度策略。

Go 演示服务启用 SQLite WAL 与 FULL 同步。用 `go -C backend test -run '^$' -bench BenchmarkRecordCommit -benchtime=100x -count=2 ./internal/storage` 单独测临时库，FULL 单次提交 P95 约 2.5 ms，NORMAL 约 0.5 ms。磁盘同步是显著成本之一。测试未证明它能解释所有差异。实际服务继续采用 FULL。

## 0.4 阶段的验收边界

以下数字和缺口保留作历史对照。0.5 的双币种预算、联网与 Codex 研究、iOS 测试数和性能复测见[新版测试报告](V05_VALIDATION.md)。

- **S0** 已取得 Windows 上的原型基线与 v1 正常路径及故障样例。并非所有异常返回都做了逐字节对齐。
- **S1** 已运行 Windows 独立服务。macOS arm64 版已通过本机模拟器联调。macOS amd64、Linux amd64 仅交叉编译。尚未验证真实 iPhone 的证书与音频链路。新增[跨平台工作流](../.github/workflows/harness.yml)在 PR 或手动触发时运行，尚无此次远程执行结果。
- **S2 部分验证** 已实现关闭默认值、配置版本、分类与模型、日／周／单任务次数、执行时长、并发保留和未知结果冻结。后台仅对 DeepSeek Flash 开放可选的人民币限额和回执结算，仍未支持跨主机额度、订阅窗口或联网研究。已加入电脑本地定时器和带来源的确认流程。本阶段模拟验证不能替代 Q1 至 Q10 的完整生产验收。
- **S3 部分验证** 已在 Windows 上完成 Go 构建、服务测试、HTTPS／WSS 模拟验证和四种适配器的协议测试。新增 iOS 设置、用量、任务控制和测试源码。本次已使用 Xcode 运行新增用例。尚待真机和真实账号联调。Windows 本地 63 个 Go 顶层测试及 19 个 TypeScript 测试通过。Windows 权限限制跳过 1 个符号链接子测试，Mac 模拟器端到端验证了忽略指向目录外的符号链接。另用 Go 竞态检测器对 8 个测试包随机排序执行两轮，全部通过。当前 Windows 环境使用本地 Zig 工具链。它没有传递 Go 在 Windows 竞态检测模式要求的固定加载地址选项，因此仅对临时测试程序副本设置了固定加载地址。发布二进制使用标准 Go 工具链，未做该调整。
- **切换前** 在 Mac 和 Windows 分别复测磁盘、鉴权及取消链路，核验旧客户端配对与重放。正式切换前继续保留旧数据库，禁止双写或在未知状态下重放电脑任务。
