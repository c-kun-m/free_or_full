# 电脑端后台预算、联网研究与 Codex

2026-12-19 · [0.5 体验手册](V05_HANDOFF.md) · [记忆和定时整理](MEMORY_DREAMING.md) · [模拟器与服务验收](HARNESS_VALIDATION.md) · [检索性能与升级](MEMORY_PERF.md)

后台付费分析和资料库检索默认关闭。它们各自需要电脑开放能力，并由配对设备保存策略。日常聊天模型可以与记忆、反思、研究三类后台模型分开选择。使用助手无需 Linux。

## 从本地处理开始

先停止现有程序，备份整个数据目录。真实环境默认为 `.local/go-live`，演示为 `.local/go-demo`。首次启动会更新记忆索引和权限字段。旧版不理解本地资料的限制，回退要恢复旧版备份。

- 想离线体验记忆和用量控制流程，可以用 `--demo`。该模式使用模拟回复及内置摘录，不接入付费模型或真实目录。
- 只想用本机模型时，按[启动说明](HARNESS_VALIDATION.md)配置 Ollama，真实模式可附加 `--research-dir`。不需要设置任何后台费用上限。
- 只用 DeepSeek 聊天时，按[DeepSeek 启动说明](MEMORY_DREAMING.md)运行脚本。不带预算参数时只提供前台云端聊天。前台调用不消耗后台额度，仍可能产生 API 费用。

## 允许 DeepSeek 后台计费

人民币预算仅覆盖 `deepseek/deepseek-flash`。启动前先核对自己的账号和[当前官方价格](https://api-docs.deepseek.com/zh-cn/quick_start/pricing/)。这项功能使用 API Key，不读取 ChatGPT 订阅或桌面应用的凭据。已在聊天中分享的密钥应先轮换，在启动脚本的隐藏输入提示中填写新密钥。

例如将同一电脑数据库内所有配对设备合计的后台预算限制为每天 5 元、每月 30 元。参数单位是分。

~~~powershell
.\scripts\start-deepseek.ps1 -DailyFen 500 -MonthlyFen 3000
~~~

~~~sh
bash scripts/start-deepseek.sh --deepseek-daily-fen 500 --deepseek-monthly-fen 3000
~~~

1. 在「设置 → 模型与用量」选择「轻量」或「标准」，也可以自定义次数和时长。首次使用预设时默认选择本地处理。修改现有预设时请检查保留的模型选择。
2. 打开「允许 DeepSeek 后台计费」，为当前设备填写每日、每月上限。两项均不得超过电脑设定的对应限额。电脑和设备的日、月上限都要在 211 到 100,000,000 分之间。
3. 在希望交给云端的类别选择 Flash，确认类别和模型的每日次数均大于零。保留本地模型的类别继续在电脑上运行。若使用资料库，研究类别必须选择本地处理。
4. 需要定时运行时，另开启「定时整理」。若希望将自动收集的提问交给 Flash 整理记忆，必须额外打开「允许发送自动收集的提问」。保存前的确认会覆盖已排队资料和后续新增资料。仅选对话模型不会作出这些授权。
5. 查看「后台用量」中的预留、待核对、已回报 token 和资料库次数。可立即暂停，或关闭某个类别并保存。停用付费开关会把对应类别的次数清零。暂停、修改策略和重启都不会退回已派发的调用。

## 选择 OpenAI 或 Gemini 后台模型

正式服务需要在电脑进程中提供相应的 `OPENAI_API_KEY` 或 `GEMINI_API_KEY`。不要把密钥放在命令参数、项目文件或手机中。这里的 [OpenAI API 与 ChatGPT 套餐分开计费](https://help.openai.com/en/articles/9039756-managing-billing-for-chatgpt-and-the-api-platform)。当前版本没有让人直接用 ChatGPT 订阅支付普通对话的登录流程。

下面的例子使用 Apple 芯片 Mac 体验包，在同一数据库中所有设备共用每天 50 美分、每月 300 美分。选择其中一家时删掉另一家的聊天参数和对应的 `--usd-models` 条目。Windows 版将可执行文件改为 `.\windows\assistant.exe`，参数写在同一行。源码构建版 Mac 使用 `./.local/assistant`。正式服务与演示服务需要分别配对。

~~~sh
./mac/assistant-darwin-arm64 \
  --openai gpt-5-nano-2025-08-07,gpt-5.4-mini-2026-03-17 \
  --gemini gemini-3.1-flash-lite \
  --usd-models openai/gpt-5-nano-2025-08-07,openai/gpt-5.4-mini-2026-03-17,gemini/gemini-3.1-flash-lite \
  --usd-daily-cents 50 --usd-monthly-cents 300
~~~

在手机「设置 → 模型与用量」打开「允许美元后台计费」，设设备日、月上限，再为三类任务分别选择模型、模型用量和分类用量。**设备和电脑两组上限同时生效**。只列在聊天参数中的模型不会取得付费后台权限。若打开自动收集，还需单独同意把已排队及今后收集的提问交给指定接收方。更换接收方需重新确认。不要把自动整理权限授予含有敏感信息的来源。

### 预留和结算规则

价格版本 `text-usd-20261218-v1` 适用于标准文本请求，按每百万 token 的美元单价计算，金额向上取整到微美元。未使用免费额度、批量折扣或缓存折扣来缩小预留。只要电脑开放多个后台美元模型，电脑限额就要容纳其中最大的预留。余额不足时不会退回更便宜的模型。

| 支持的后台 ID | 输入 / 输出单价（美元） | 每次预留（美元） | 最小整数上限 |
|---|---:|---:|---:|
| [openai/gpt-5-nano-2025-08-07](https://developers.openai.com/api/docs/models/gpt-5-nano) | 0.05 / 0.40 | 0.020410 | 3 美分 |
| [openai/gpt-5.4-mini-2026-03-17](https://developers.openai.com/api/docs/models/gpt-5.4-mini) | 0.75 / 4.50 | 0.304608 | 31 美分 |
| [gemini/gemini-3.1-flash-lite](https://ai.google.dev/gemini-api/docs/models/gemini-3.1-flash-lite) | [0.25 / 1.50](https://ai.google.dev/gemini-api/docs/pricing) | 0.360448 | 37 美分 |

- 对 OpenAI 以 400,000 输入和 1,024 输出 token 预留。[Responses 请求](https://developers.openai.com/api/reference/resources/responses/methods/create)使用标准服务层、`store=false` 和固定上限。实际输出用量含推理部分。
- Gemini 请求限制输出 1,024 token。预留仍按 1,048,576 输入和 65,536 输出覆盖模型窗口，核对 [UsageMetadata](https://ai.google.dev/api/generate-content) 中的输出和思考 token。缺失、矛盾或超界的回执保留整笔预留。
- 人民币、美元分账，均按北京时间 2026-12-18 零点起生效，**2027-01-18 零点失效**。价格表不会自动联网刷新。服务商改价或账号差异可能导致估计与最终账单不同。有效期、金额和授权只约束本服务的后台调用。

## 额度怎样扣减

| 情况 | 结果 |
|---|---|
| 准备派发 | SQLite 在一个事务中检查次数、类别、模型、时间、设备与整机的金额余额。并发争用最后一份额度时只有一个请求能通过。派发前再次检查授权和价格时效。 |
| 价格无效或余额不足 | 不发请求，也不改用另一模型。设备与电脑任意一项余额不足都会阻止运行。 |
| 返回有效用量 | 按回报的输入、输出 token 计算保守金额，释放预留差额。即使已打断或正文不能使用，也会处理有效用量。 |
| 已发出，网络中断、用量缺失、回执异常或进程退出 | 按完整预留计入当期占用，标为待核对，不重复发起。当前客户端不能向服务商自动追账或手动退款。 |
| 用户暂停或删除在途来源 | 取消请求。迟到的回答不会自动形成新记忆，已派发费用仍可能发生。 |
| 电脑重启后撤掉能力 | 失去模型、目录授权或超过新上限的策略将被持久关闭，版本递增。重新开放电脑能力不会自动恢复先前被关闭的授权。 |

计价表 `flash-cny-20261218-v1` 使用 [DeepSeek Flash 公开价格](https://api-docs.deepseek.com/zh-cn/quick_start/pricing/)中的高峰未命中输入 2 元、输出 8 元每百万 token。忽略缓存折扣和空闲时段优惠。按[聊天接口](https://api-docs.deepseek.com/api/create-chat-completion/)关闭思考，后台输出最多 1,024 token，禁用外部工具。当前计价表有效期为北京时间 2026-12-18 零点至 2027-01-18 零点前。过期后停止派发付费分析，需要更新计价表并重新确认。

**211 分是按整分配置预算时，允许一次请求所需的最低上限。** 程序不使用字数猜测 token，按整个上下文窗口保守预留。每次需有 2,105,344 微元的可用余额，即 `1,048,576 × 2 + 1,024 × 8`。例如测试服务报告输入 600、输出 125 个 token，最终占用为 2,200 微元，约 0.0022 元。若设置很小的预算，剩余余额不足以再次完整预留时就会停下。

日期和月份按电脑时间的 UTC+8 自然日、自然月划分，周一重置周限额。该限制覆盖一份电脑数据库中的后台任务。不同数据目录、其他电脑、前台聊天和其他应用不会计入。价格变更、时钟错误或账号结算币种不同也可能导致与账单不一致。请以服务商账单为准。价格表不会自动联网刷新。

## 允许本地研究

启动前创建专用的本机目录，只放允许所有配对设备查看的公开资料。例如 Windows 脚本附加 `-ResearchDir 'D:\assistant-public'`，Mac 脚本附加 `--research-dir "$HOME/assistant-public"`。不需要为检索本身开放云端预算。禁止将项目根目录、完整文档目录或含密钥的目录作为资料库。

在设置中填写「每日检索次数」，设为 0 关闭，最多 1,000 次。研究类别和本地模型也要有可用次数。单次分析和定时研究任务，每批最多只读检索一次，另占一次常规分析次数。检索无匹配或发生读取错误时也计入检索次数。读取失败不会改走云端。

- 只读取目录第一层的 UTF-8 `.txt` 和 `.md`。跳过隐藏条目、链接和部分可疑文件。目录最多 128 项，最多处理 64 个文件，单文件 128 KiB，合计 2 MiB。调用等待上限 1 秒，只允许一次扫描在途。
- 按关键词排序，返回最多 3 段参考资料。内置摘录器附带文件名和摘录，Ollama 获取参考片段并附上文件名。来源文件和生成结果可能有误，需用户核对。服务无法保证识别所有敏感内容，也无法保证第三方本机模型不自行联网。
- 使用资料库的定时研究草稿标有「仅本地模型」。确认、更正或重启后仍然保留，云端聊天的单字检索和多词检索都会在取前 4 条之前排除它。用户仍然可以在已配对设备上查看，或选择离线保留。手动复制内容提交给其他模型不会继承标记。删除原文件不会撤回既有草稿和已保存的单次分析。
- 输入笔记、草稿与分析历史在电脑数据库内保存，尚无应用层加密。敏感格式检测只能识别部分外发风险。

## 允许一条公开搜索或只读 Codex 研究

需要先启动配置了至少一个对话模型的正式服务。下方是应追加到电脑服务命令的参数组。只选需要的组。手机端在「联网研究」或「电脑 Codex · 只读问答」设置设备限额，并分配研究类、总次数和执行时长。0 表示关闭。最后还需核对并授权具体目标。任一步缺失都不能运行。建议先从每天 1 次开始。

~~~sh
--research-web wikipedia-zh --web-daily 5
~~~

搜索可选 `wikipedia-zh`、`wikipedia-en` 或 `searxng:自己信任的公网域名`。维基使用[搜索](https://www.mediawiki.org/wiki/API:Search)和[开头摘录](https://www.mediawiki.org/wiki/Extension:TextExtracts)接口。SearXNG 需允许 [JSON 搜索](https://docs.searxng.org/dev/search_api.html)，也可能将问题转发给其上游搜索引擎。只向约定的 HTTPS 站点发送问题。服务拒绝内网目的地址、未授权的跳转和任意链接抓取。显示的标题、摘要和出处需要自行核对，远端内容不能再发起第二个工具。

~~~sh
--codex-bin /absolute/path/to/codex \
--codex-profile-dir /absolute/path/to/dedicated-profile \
--codex-model YOUR_AVAILABLE_MODEL --codex-daily 2
~~~

选择实际的原生可执行文件，Windows 需要 `.exe`。不能传入 shell 脚本或路径别名。选择你为管家单独准备且已获授权的登录目录，不能用日常项目配置目录。Mac 该目录仅允许本人访问。已发现规则、代理、记忆、钩子或 MCP 配置时会拒绝。程序不复制现有账号令牌，不接管正在运行的桌面会话。不要把个人配置、密钥或项目文件放入研究目录。

每次启动[非交互式 Codex CLI](https://developers.openai.com/codex/noninteractive/)，在空临时工作区内请求只读分析。显式限制功能、会话保存、工具调用和联网搜索，只传该步问题，最多 240 个字符。使用兼容的 Codex CLI 版本，升级后先复测参数。这里没有授权其改项目或浏览用户目录。对账号按回合限制，无法换算为套餐剩余比例，也不承诺美元或人民币上限。

- 新建目标时逐条查看步骤。「现在推进」授权当前一步，「允许 Dreaming 定时推进」才会授权该计划在之后的窗口继续。普通对话或收集一条资料不会自动发送到外部工具。
- 搜索和 Codex 每步各计一次研究额度与相应工具额度。单次搜索最多 15 秒，Codex 最多 120 秒，还要遵守总时长限制。整机每天最多可配置 1,000 次搜索和 100 次 Codex 回合。每次只调用对应目的地，不额外记一笔分析模型 API 费。
- 额度不足与超时分开处理。未派发的任务在额度恢复且仍有授权时才可继续。响应丢失、授权撤销、计价失效、隐私过滤和工具报错不会被当作安全的免费重试。

## 接口与复测

- `GET /v2/models` 的 `usd` 说明可用价格。美元设备字段为 `daily_cents`、`monthly_cents` 和 `usd_price_id`，工具字段为 `web_provider`、`web_daily`、`codex_model` 和 `codex_daily`。`GET /v2/tools` 列出开放的研究工具。`GET /v2/dreams/report` 展示按日统计。

- `GET /v2/models` 返回 `host` 和可选的 `price`。完整保存 `PUT /v2/background/policy` 时，金额字段是 `daily_fen`、`monthly_fen`、`price_id`，聊天外发另有 `cloud_chats`，目录次数为 `library_daily`。写入时必须带上读取到的策略版本。
- `GET /v2/usage` 返回当前设备的 `today_micro`、`month_micro`、`held_micro`、`unknown_micro`、`month_input`、`month_output` 和 `library_today`。日、月占用均已包含所属期间的预留和待核对，不要重复相加。`GET /v2/memories` 中 `local_only=true` 表示仅限本地模型召回。
- [跨设备争抢、重启和授权测试](../backend/internal/budget/cost_test.go)、[暂停和检索隔离测试](../backend/internal/scheduler/cloud_test.go)、[用量回执到草稿的 TLS 集成测试](../backend/internal/providers/paid_integration_test.go)全部使用临时数据与测试凭据。

~~~sh
go -C backend test -count=3 ./internal/budget ./internal/providers ./internal/scheduler ./internal/research
go -C backend test -run '^$' -bench BenchmarkPaidLedger -benchtime=100x -count=3 ./internal/budget
go -C backend test -run '^$' -bench BenchmarkLibrary -benchmem -benchtime=1s -count=2 ./internal/research
~~~

Windows 上，在 SQLite FULL 同步模式下，预留、授权复查和结算合计每轮 100 次，三轮平均耗时分别约 5.03、4.36、4.43 毫秒每次。读取 8 个 4 KiB 文件平均约 2.9 至 3.0 毫秒，64 个 32 KiB 文件约 53.5 至 57.5 毫秒。均为合成数据本机测试，不包含云端模型速度。
