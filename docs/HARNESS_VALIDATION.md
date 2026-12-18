# Go 服务与后台限额演示

**2026-12-18 · S0、S1 与部分 S2 · Windows 实测**

[架构基线](HARNESS_IMPLEMENTATION.md) · [模型与用量规范](MODEL_BUDGET.md) · [旧版 iOS 验收记录](IOS_CLIENT_MODULE.md)

新服务只允许 `--demo`，所有模型、研究和审批均为模拟。没有 OpenAI、Gemini 或 Codex 凭证读取，没有外部推理、Shell 操作和定时唤醒。旧版 TypeScript 仍承担真实对话及电脑任务。请勿把模拟结果当作任务实际完成的凭据。

## 直接运行

在仓库根目录构建。Go 版本见 [go.mod](../backend/go.mod)。首次构建需要下载 Go 依赖。运行构建好的程序无需 Node、Python 或模型密钥。

| 平台 | 构建 | 启动 |
|---|---|---|
| Windows PowerShell | `go -C backend build -trimpath -o ../.local/assistant.exe ./cmd/assistant` | `.\.local\assistant.exe --demo` |
| macOS / Linux | `go -C backend build -trimpath -o ../.local/assistant ./cmd/assistant` | `./.local/assistant --demo` |

如果本机仅在项目目录安装工具链，可在 PowerShell 用 `.\.local\go\bin\go.exe` 替代 `go`。程序默认监听 `127.0.0.1:4319`，Ctrl+C 停止。数据写入当前目录的 `.local/go-demo`，只创建演示数据库和单独的 TLS 身份文件。请勿上传该目录或转发终端配对信息。

已有 iOS App 的用户可以在可信局域网显式指定 `--listen 电脑内网IPv4:4319`。在测试用 iPhone 配对页填写实际 HTTPS 地址、终端显示的证书指纹和一次性配对码。配对码五分钟内有效，重启生成新码。旧 App 只能连接一个服务，切换前先处理待发消息。已配对原型的真机不需要为自动化验证重新配对。

- 普通文字返回带「模拟回复」前缀的文字。输入 `hold` 模拟长回答，等看到部分文字再停止。输入 `demo:clock` 测试一次本地工具调用及第二次推理。
- 电脑任务提交 `approval` 会请求一次模拟审批。通过或拒绝都不会真的执行命令。任务状态表示模拟流程结束，具体决策见输出。
- 现有 iOS 界面尚无后台用量设置页。以下自动化命令可直接体验额度限制，无需先启动服务或配对。

## 一次跑完对照验证

仓库根目录按上表构建 Go 程序，安装原型依赖后运行。

```sh
pnpm install --frozen-lockfile
pnpm check:v1
go -C backend test ./...
go -C backend vet ./...
go -C backend mod verify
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

## 模拟环境的 v2 接口

全部接口使用与 v1 一致的 Bearer 认证。各配对设备暂时是独立空间。演示用例由用户或测试主动提交，同一空间同一时刻只运行一份后台任务。

| 路径 | 行为 |
|---|---|
| `GET /v2/models` | 返回 `demo-economy` 和 `demo-reasoning` 两个模拟标识。二者使用相同的确定性生成器，按标识分别计数。 |
| `GET /v2/background/presets` | 返回关闭、节省、标准、深入四套模板。 |
| `GET /v2/background/policy`、`PUT /v2/background/policy` | 读取当前配置。写入完整配置，携带读到的版本。过期版本返回 409。模型和分类可分别限额。 |
| `POST /v2/background/pause`、`POST /v2/background/resume` | 请求携带 `version`。暂停会终止在途模拟，不清零额度。恢复只允许后续请求。 |
| `POST /v2/demo/runs` | 请求示例 `{"request_id":"trial-1","category":"memory","scenario":"single"}`。类别可选 `memory`、`reflection`、`research`，场景可选 `single`、`tool`、`wait`。同编号同内容返回原任务。 |
| `GET /v2/runs/{id}` | 返回状态、模型、结果或触发的限制。已受理不等于已执行。 |
| `POST /v2/runs/{id}/commands` | 当前只接受 `{"action":"cancel"}`。 |
| `GET /v2/usage` | 返回今日和本周总次数、预留、待核对、累计占用毫秒以及重置时间。当前以 UTC+8 的零点和周一为界。 |

## Windows 基准结果

运行 `node scripts/check-v1.mjs --bench`。每个服务运行两组，每组 50 条同设备的 WSS 连接和 50 轮请求，合计 100 轮。固定第一条连接记录首个版本事件，之后向服务提交取消并计时到收到持久化响应。本机回环、HTTPS 与模拟模型，不含真实推理、移动网络、录音或播放。

| 2026-12-18 最后一次完整运行 | 首事件 P50 | 首事件 P95 | 取消 P50 | 取消 P95 |
|---|---:|---:|---:|---:|
| TypeScript 原型 | 259.61 ms | 261.30 ms | 1.87 ms | 2.71 ms |
| Go 模拟服务 | 12.37 ms | 13.03 ms | 2.69 ms | 3.27 ms |

**未满足切换条件。** Go 取消确认的 P95 较原型高约 21%，超过 v0.4 设定的 10%。保留原型作为当前正式路径。首事件测量的是服务受理消息，不能当成语音打断或模型首字速度。原型按 250 毫秒轮询，Go 由事务提交触发通知并合并短时间内的更新，两者的差异包含调度策略。

Go 演示服务启用 SQLite WAL 与 FULL 同步。用 `go -C backend test -run '^$' -bench BenchmarkRecordCommit -benchtime=100x -count=2 ./internal/storage` 单独测临时库，FULL 单次提交 P95 约 2.5 ms，NORMAL 约 0.5 ms。磁盘同步是显著成本之一。测试未证明它能解释所有差异。实际服务继续采用 FULL。

## 当前边界

- **S0** 已取得 Windows 上的原型基线与 v1 正常路径及故障样例。并非所有异常返回都做了逐字节对齐。
- **S1** 已运行 Windows 独立服务。macOS arm64、macOS amd64、Linux amd64 仅交叉编译。尚未验证 Mac 安装、真实 iPhone 的证书与音频链路。新增[跨平台工作流](../.github/workflows/harness.yml)在 PR 或手动触发时运行，尚无此次远程执行结果。
- **S2 部分验证** 已实现关闭默认值、配置版本、分类与模型、日／周／单任务次数、执行时长、并发保留和未知结果冻结。未接入收费渠道、金额与 token 上界、跨主机额度、供应商窗口、无人值守定时器或完整 Dreaming。本阶段模拟验证不能替代 Q1 至 Q10 的完整生产验收。
- **继续开发前** 在 Mac 和 Windows 分别复测磁盘、鉴权及取消链路，核验旧客户端配对与重放。正式切换前继续保留旧数据库，禁止双写或在未知状态下重放电脑任务。
