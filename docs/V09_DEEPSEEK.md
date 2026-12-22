# 小管家 0.9 · DeepSeek 配置和验证

2026-12-21 · [项目首页](../README.md) · [记忆和 Dreaming](MEMORY_DREAMING.md) · [后台预算](BACKGROUND_BUDGET.md) · [手机配对](V05_HANDOFF.md)

电脑上的 Go 服务默认提供 **DeepSeek Flash** 和 **DeepSeek V4 Pro**。日常问答推荐 Flash，复杂的文字推理可以手动选 Pro。手机保留自己已选且仍可用的模型。旧选择已停用时，App 等待重新选择，不会把草稿、旧模型历史或待发请求改投其他模型。无需安装 Ollama 或下载 Qwen。

## 在 Windows 上启动

在源码目录或已解压的 Windows 包根目录，使用 PowerShell 运行下面的命令。源码版须先按[构建说明](HARNESS_VALIDATION.md)生成 `.local/assistant.exe`。体验包自带 `windows/assistant.exe`。

~~~powershell
.\scripts\start-deepseek.ps1
~~~

- 若已设置 `ds-apikey`，可以直接使用。脚本按当前进程、当前用户、Windows 系统的顺序查找，每层优先使用非空的 `DEEPSEEK_API_KEY`，其次为 `ds-apikey`。脚本可读取终端启动后才添加的变量。旧进程若已继承旧值，轮换后要重新打开终端和重启服务。
- 没有环境变量时可以在脚本的隐藏提示中输入一次，只对这次启动有效。若需持久保存，按 `Win+R`，运行 `sysdm.cpl`，进入「高级 → 环境变量」。个人电脑优先在「用户变量」新建或修改。系统变量可被别的账户和程序读取，避免在共享电脑使用。详情见[微软的环境变量说明](https://learn.microsoft.com/zh-cn/powershell/module/microsoft.powershell.core/about/about_environment_variables)。
- 只检查系统变量是否有值，可以运行 `-not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable('ds-apikey','Machine'))`。若配置的是用户变量，把 `Machine` 改成 `User`。不要把值发进聊天、截图、Git 或命令参数。若某个密钥曾被分享，请在[服务商后台](https://platform.deepseek.com/api_keys)撤销它并替换。
- 直接运行 Go 程序时只读进程环境。没有凭据时在监听之前退出。想完全离线体验时，使用 `.\windows\assistant.exe --demo`，源码目录使用 `.\.local\assistant.exe --demo`。演示和真实模式有独立的配对码、证书和数据库。
- 默认 `127.0.0.1:4319` 只供本机。要从 iPhone 连接，先确认电脑的可信局域网 IPv4，例如 `192.168.1.23`。把示例换成实际地址后运行 `.\scripts\start-deepseek.ps1 -Listen '192.168.1.23:4319'`。仅在可信网络允许对应端口，避免公网转发。用 `Ctrl+C` 停止。
- 升级时先停服并[备份完整数据目录](MEMORY_PERF.md)。若解压到新位置，使用 `-Data` 指向原来的真实数据目录，否则会出现一套新配对和空历史。不要同时启动两个服务访问同一目录。

## 在 Mac 和手机上使用

Mac 版运行 `bash scripts/start-deepseek.sh`，按隐藏提示输入或在该电脑进程中配置密钥。Windows 环境变量不会跨机器同步。若只想让 Windows 提供模型，Mac 无需配置密钥。

Apple 芯片 Mac 打开一台 iPhone 模拟器，在解压后的 Mac 包根目录运行 `python3 scripts/try-simulator.py`，它会安装 App 并启动同机 DeepSeek 服务。仅安装加 `--install-only`，离线体验加 `--demo`。真机需要用 Xcode 签名安装，模拟器包无法直接安装到 iPhone。

1. 在手机「配对电脑」填入电脑显示的 HTTPS 地址、证书指纹和五分钟内有效的一次性配对码。已配对的正式服务继续使用原来的数据目录即可。
2. 在聊天页点击「使用 DeepSeek Flash → 允许并切换」。也可以在「设置 → 模型与用量 → 当前模型」选 Pro。选择本身不产生推理请求，语音转写后的文字与键入文字走同一条路径。
3. 普通聊天最多附带同一设备、同一会话、同一模型的最近六轮成功记录，上限 24,000 字节。临时对话、用过记忆的回合和不同模型会切断历史。前台输出上限为 2,048 token，包含 Pro 的推理消耗。App 只显示可见回答和有效回执里的用量。没有回执表示用量未知。
4. 点击停止时，App 可以先发 WSS 打断信号，再等待 HTTPS 持久化确认。断流、超时、达到上限或余额不足时不会自动重发。停止不保证已经生成的 token 免费。

## 各项功能怎样使用模型

| 功能 | 默认状态 | 开启方法和边界 |
|---|---|---|
| 文字与语音问答 | 手机确认后可用 | Flash 使用非思考模式。Pro 使用低强度思考模式。前台 API 请求按账户计费，不受后台额度保护 |
| 看图提问 | 关闭 | Windows 启动加 `-Vision`，Mac 加 `--deepseek-vision`。选 Flash，每张图预览后单独确认。电脑解码并重编码 JPEG，去掉元数据，只提交本图和问题。图片中的可见文字依然会外发，问答文字会保存 |
| 记忆召回 | 每题授权 | 在聊天页从「普通消息」选择本次使用记忆。关键词检索在电脑上运行。云端只收到最多四条合格摘录，排除私密、仅本地和其他设备的内容 |
| 0.11 索引混合检索 | 关闭 | 新入口可在电脑上独立查语义与关键词，先查原文，勾选后再发送。见[安装、授权与清除](V011_RAG.md) |
| 旧版候选重排 | 关闭 | Windows 加 `-OllamaEmbedding '已安装的向量模型名'`，Mac 加 `--ollama-embedding 模型名`。手机单次确认。候选较多时在本机排序，预算 1.2 秒。超时退回关键词，发送前再次核查可分享范围 |
| 后台 Dreaming | 付费关闭 | 默认提供内置摘录器。使用 Flash 须在电脑设置每日和每月两种金额上限，再由手机授权具体任务。Pro 未开放后台计费。详见[预算和有效期](BACKGROUND_BUDGET.md) |

授权、余额和价格以服务商为准。参阅 [DeepSeek 模型与价格](https://api-docs.deepseek.com/zh-cn/quick_start/pricing/)、[推理参数](https://api-docs.deepseek.com/zh-cn/guides/thinking_mode/)和[图片处理](https://api-docs.deepseek.com/zh-cn/guides/vision/)。图片模型可能看错金额，核对支出请优先使用本机账本和原始票据。

### Ollama 在哪里调用

手机只连接配对电脑。正常文字请求从 `POST /v1/chats` 进入自研 Go Harness，电脑检查设备、模型、会话和记忆授权后发起推理。DeepSeek 请求发往 `https://api.deepseek.com/chat/completions`，只转发可见文本，推理过程不会写入对话。App 收到版本事件后读取 `GET /v1/chats/{id}`。手机无须持有模型服务商密钥。

仅在主动选择本地模型时，电脑才访问 `http://127.0.0.1:11434/api/`。先用 [show](https://docs.ollama.com/api/show) 检查本机模型信息和能力，拒绝远端别名。生成文字用 [chat](https://docs.ollama.com/api/chat)，重排用 [embed](https://docs.ollama.com/api/embed)。只启用向量模型时，Ollama 不生成聊天回复。模型缺失时不会自动下载。只想使用本地聊天时，给 Go 程序显式传 `--ollama-local 模型名`，并在 Ollama 服务端[关闭云功能](https://docs.ollama.com/faq#how-do-i-disable-ollamas-cloud-features)。DeepSeek 出错也不会自动改用 Qwen。

## 真实问答抽查

2026-12-21，Windows x64 新启动临时 Go 服务，经本机 TLS 配对、提交和读取。样本为固定合成材料，没有读取日常会话、个人照片或支付数据。延迟从提交开始，每约 75 毫秒读取一次记录，含电脑处理和网络往返。每项一例，无法据此估算总体准确率或 P95。

| 题目 | 模型 | 首次读到文字 | 完成 | 输入 / 输出 token | 核对结果 |
|---|---|---:|---:|---:|---|
| T01 短答 | Flash | 468 ms | 468 ms | 12 / 1 | 只返回 317 |
| R01 经营简报 | Flash | 984 ms | 1,672 ms | 206 / 146 | 订单增长 20%，净收款 2,280 元，增长 26.67% |
| R02 同会话追问 | Flash | 390 ms | 1,062 ms | 371 / 127 | 指出缺访问量和广告归因证据 |
| M01 记忆 | Flash | 687 ms | 750 ms | 55 / 4 | 回答《晴港》。私密干扰项未出现在回答里，发送隔离另由离线测试验证 |
| I01 清晰图表 | Flash | 1,000 ms | 1,906 ms | 390 / 250 | 餐饮 42 元，比交通多 24 元 |
| I02 数字被遮挡 | Flash | 391 ms | 1,375 ms | 390 / 234 | **人工核对不通过**。模型拒绝给出精确差值，但额外写出有误的 30 至 42 元区间 |
| P01 与 R01 同题 | Pro 初次 | 未记录 | 未完成 | 未知 | 旧诊断仅有通用错误，无法追溯具体原因 |
| P01 同题复测 | Pro 低强度 | 18,282 ms | 19,719 ms | 206 / 1,500 | 对照材料，关键指标和证据边界正确 |

共八次请求，七次有完整回执，合计输入 1,630、输出 2,262 token。按测试日人民币高峰、输入缓存全部未命中的[公开单价](https://api-docs.deepseek.com/zh-cn/quick_start/pricing/)估算，这七次约 0.0513 元。首次 Pro 缺回执，未计入估算，实际费用以账户记录为准。

遮挡图的交通柱低于日用的 30 元。原评分器只检查了精确金额、差额和部分顺序关系，误放了用两个可见标签拼出的区间。新增的第二次检查会拒绝明确错误的区间，代词指向不清时转人工复核。原始评分与复核结果分开保留。该样本参加过规则修正，不能用来证明新规则的泛化能力。

## 如何复测

`python -B scripts/eval_deepseek.py` 默认仅检查题目与文件摘要，不读取密钥或启动模型。下面的命令只预览七道题。`R02` 必须跟在 `R01` 后面。图片使用固定摘要的合成图，`P01` 只调用 Pro 一次。

~~~powershell
python -B scripts/eval_deepseek.py --cases T01 R01 R02 M01 I01 I02 P01 --max-calls 7
~~~

要真实付费测试，请使用可信的本机可执行文件。以下命令仅发送一道短答。源码版将路径换成 `.\.local\assistant.exe`。Mac 版可用 `python3` 与 `./mac/assistant-darwin-arm64`。

~~~powershell
python -B scripts/eval_deepseek.py --live --executable .\windows\assistant.exe --cases T01 --max-calls 1
~~~

单次计划最多七次问答，不重复题目，不自动重试。`--max-calls` 是本次请求数限制，不是金额限制。可用 `--out` 指定已存在目录中的新 JSON 文件。默认只记录测量值和评分，加 `--include-answers` 才保留合成回答。服务故障会中止后续题目并保留已完成部分。请将报告放在本机私有目录。

不调用付费模型的验证包括 `go -C backend test ./...`、`python -B -m unittest discover -s scripts -p "test_*.py"`、`python -B scripts/test-preview.py`、`python -B scripts/eval_agent.py --perf` 和 `python -B scripts/eval_interrupt.py`。本轮本机 HTTPS 打断三轮各 100 次，完整往返 P95 的中位数为 3.04 ms。在 SQLite 连接被占用约 80 ms 的 150 组成对测试里，附加 WSS 信号全部在释放前到达模拟上游。该结果不含语音检测、真实云服务停算和手机扬声器延迟。

Mac 运行 `bash scripts/check-ios.sh` 和 `python3 -B scripts/check-ios-local-ui.py --binary .local/assistant`。后者使用临时模拟器、占位凭据和合成图片，验证手动选择、逐图取消和本机检索。连续两次取消后，独立测试数据库中应为一台配对设备、零条任务记录。真机、Apple Watch 和真实微信支付通知覆盖率不在这次验证范围内。
