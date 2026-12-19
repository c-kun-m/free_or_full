# 在电脑上复现 Agent 和记忆评测

[0.6.0 实测结果](V06_VALIDATION.md) · [题目和独立参考答案](V06_EVAL_SPEC.md) · [性能基线与门槛](V06_RAG_PERF.md) · [手机和手表](V06_HANDOFF.md)

先跑不需要模型的版本，可以确认账本、撤权、额度、打断和检索有没有退步。要回答“这台电脑上的模型能不能把报告写对”，再运行第二组。为隔离费用，脚本只启动指定的本地程序，使用合成数据和临时库，不读取手机账单，不调用付费 API。不要把日常数据库、个人聊天或 API 密钥放进题库。

## 一次离线检查

从仓库根目录运行。需要 Python 3.10 或更新版本、满足 [go.mod](../backend/go.mod) 的 Go 和已下载的模块。首次 `go mod download` 可能需要联网，后续可关闭模块代理。以下用 `python` 表示 Python 3，macOS 通常是 `python3`。每次给一个**尚不存在**的输出目录，保留旧结果。

```sh
go -C backend mod download
python -B scripts/test_eval_agent.py
python -B scripts/eval_agent.py --perf --repeats 100 --output .local/check
python -B scripts/eval_overlap.py --output .local/check-overlap
```

打开 `.local/check/report.md` 看结论。在 `summary.json` 查输入摘要、版本、判定覆盖、错误矩阵和性能分布。在 `cases.jsonl` 查单次执行的证据和失败原因。附加 `--perf` 产生 `stop.jsonl` 和 `gateway.jsonl`。没有模型时报告题标为 `not_run`，没有真实的 OCR 日志时 O01 也保持未测。通用聊天不接受图片，I01、I02 在产品层标为 `unsupported`。

- `--repeats 100` 只控制每道检索题的重复计时次数，不能把它当作 100 次独立答题。
- `eval_agent.py` 正常跑完返回 0，即使有题答错。开启 `--strict` 后，出现已评分的失败或待复核返回 1。运行故障、缺失执行证据、权限泄露、评分器回归或测量校验失败返回 2。检查各个分组的实际分母，不能用进程退出码推断模型成绩。
- `S01` 验证重试、改账、删除。`S02` 验证停上游、落盘确认和迟到事件。`S03` 验证抢占最后一次预算、未知结果、撤权和迟到输出。`S04` 检查临时会话、设备隔离和私密记忆。通过这些测试只能说明对应组件或运行时行为正确。
- 需要引入 O01 时，在 Mac 执行 `bash scripts/check-ios.sh > ios-tests.log 2>&1`，检查命令成功，再给评测追加 `--ios-log ios-tests.log`。保留原始日志在本机，只将测试状态和文件摘要带入结果。支付动作 UI 用 `python3 -B scripts/check-ios-loopback.py --payment-flow` 单独验证。
- 在 Mac 编译同版本 Go 服务后执行 `python3 -B scripts/check-ios-loopback.py --binary ./.local/assistant --report .local/loopback-01.json`。可用 `--device` 或 `PA_IOS_SIMULATOR` 指定可用的 iPhone 模拟器。每轮使用新的报告路径，四项测试、各组耗时、支付和打断计数均完整才生成 JSON。脚本仅安装临时包并在结束时移除。生成报告仅保留预定义字段。比较多轮时对每轮的 100 个计时排序，P50 和 P95 取第 50 和 95 个数，再计算各轮中位数。[三轮基线](V06_MAC_LOOPBACK.json)另附共用的主机和模拟器版本。

## 加入真实的本地推理

本轮使用 Windows x64、CPU 4 线程、4096 token 上下文、单并发槽、关闭模型思考输出与提示缓存。每轮重建会话。服务仅绑定 `127.0.0.1`，临时凭据由启动器生成，禁用代理转发和 Web UI。模型与推理程序均须由本机显式指定。评测包没有分发这些权重。下列文件名是本次放在 `.local/bench-model/` 的本机名称，可以替换为绝对路径。

| 文件 | 本次选用的上游版本 | SHA-256 |
|---|---|---|
| `llama-server.exe` | [llama.cpp b9500 Windows CPU](https://github.com/ggml-org/llama.cpp/releases/tag/b9500)，保留同包动态库 | `1657eac615be857c1dac7d56568a8f3a6dde2a979450148e9f4f42701866cc2f` |
| `local.gguf` | [Qwen3-1.7B，Q8_0](https://huggingface.co/Qwen/Qwen3-1.7B-GGUF/tree/90862c4b9d2787eaed51d12237eafdfe7c5f6077) | `061b54daade076b5d3362dac252678d17da8c68f07560be70818cace6590cb1a` |
| `vision.gguf` | [Qwen3-VL-2B-Instruct，Q4_K_M](https://huggingface.co/Qwen/Qwen3-VL-2B-Instruct-GGUF/tree/52d6c8ffea26cc873ac5ad116f8631268d7eb503) | `089d75c52f4b7ffc56ba998ffc50aae89fcafc755f9e7208aacca281dca6c2ae` |
| `projector.gguf` | [同版本 mmproj，Q8_0](https://huggingface.co/Qwen/Qwen3-VL-2B-Instruct-GGUF/tree/52d6c8ffea26cc873ac5ad116f8631268d7eb503) | `f9a68fabba69c3b81e153367b2c7521030b0fa8bb0de400c9599c8e6725f9c82` |
| `embedding.gguf` | [Qwen3-Embedding-0.6B，Q8_0](https://huggingface.co/Qwen/Qwen3-Embedding-0.6B-GGUF/tree/370f27d7550e0def9b39c1f16d3fbaa13aa67728) | `06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439` |

```sh
python -B scripts/eval_agent.py --perf --repeats 100 --threads 4 --llama-server .local/bench-model/llama-server.exe --model .local/bench-model/local.gguf --memory-answers --vision-model .local/bench-model/vision.gguf --projector .local/bench-model/projector.gguf --output .local/main
python -B scripts/eval_overlap.py --threads 4 --llama-server .local/bench-model/llama-server.exe --model .local/bench-model/local.gguf --output .local/collision
python -B scripts/eval_semantic.py --threads 4 --llama-server .local/bench-model/llama-server.exe --model .local/bench-model/local.gguf --embedding-model .local/bench-model/embedding.gguf --output .local/dense
python -B scripts/eval_semantic.py --threads 4 --llama-server .local/bench-model/llama-server.exe --model .local/bench-model/local.gguf --embedding-model .local/bench-model/embedding.gguf --on-crowding --output .local/routed
python -B scripts/eval_semantic.py --threads 4 --llama-server .local/bench-model/llama-server.exe --model .local/bench-model/local.gguf --embedding-model .local/bench-model/embedding.gguf --older-facts --output .local/older
```

第一条加入 `--ios-log` 后可以同时核对 O01。若只测文本，去掉 `--vision-model` 和 `--projector`。若只测图，保留 `--llama-server` 和上述视觉文件，去掉 `--model` 和 `--memory-answers`。Mac 或 Linux 可替换为对应系统的本地可执行文件。线程、模型、指令集与量化版本都会影响速度及输出。

| 入口 | 生成调用 | 结果文件与计数 |
|---|---:|---|
| `eval_agent.py` 完整版 | 192 | 简报 2 题 × 4 种方法 × 3 次，图表同样 24 次，记忆 24 题 × 6 种方法。另有 96 条独立检索判定和 7 条状态或能力记录 |
| `eval_overlap.py` 加模型 | 48 | `answers.json` 记录 8 个主题 × 2 个拥挤程度 × 3 种方法。`trials.json` 还比较了优先级和每个中间阶段 |
| `eval_semantic.py` 的 C 或 D 每次 | 40 | `results.json` 记录 24 道记忆题和 16 道同主题题。向量模型按候选文档和问题分开计数，每题至多 16 加 1 次，临时会话为零 |
| `eval_semantic.py --older-facts` | 48 | `results.json` 和 `report.md` 比较 B3、D 和 E。8 个旧问题 × 2 种干扰程度 × 3 种方法。与 `--on-crowding` 互斥，结果单独保存 |

### 为什么要分开报告

**简报与追问**使用[两行原始经营数据](../backend/internal/harness/testdata/eval/brief.json)。问题共享材料，各自独立运行，避免追问被上一轮错误答案污染。`raw` 直接作答，`guided` 加提示，`calculated` 先算数再写作，`controlled` 由程序固定两行表的算术与证据限制，模型只从两条建议中选一条。使用 [llama.cpp 输出语法](https://github.com/ggml-org/llama.cpp/blob/b9500/grammars/README.md)限制选项。最后一种成功不能推断自由写作可靠。温度 0.2，种子 601、602、603，普通回答上限 768 token，受限选择上限 12。对照[报告指标和扣分点](../scripts/evalkit/report.py)判断数字、口径、证据与推论。复核时尤其注意广告因果和没有分母的转化率。

**图表**分别输入原图和可见信息的人工转写。I02 只遮住关键数值，两种输入都不能读到底表。`pixels`、`transcript` 直接作答，上限 384 token。带 `_extract` 的变体只取三类整数或未知标志，上限 32 token，程序负责相减和固定说明。[测试专用图片入口](../backend/internal/harness/local_chart_test.go)与 iPhone 的收据 OCR 独立。要看图片原件，可直接打开[清晰图](../backend/internal/harness/testdata/eval/panel-a.png)和[遮挡图](../backend/internal/harness/testdata/eval/panel-b.png)。

**记忆**按模型实际收到的原文片段、来源、字符区间和必需事实检查。猜中但缺证据不计通过。无答案时收到无关片段和最后能否正确拒答分别统计。`review` 保留在计划数中，不加入成功分子。每一条件每题只跑一次，温度 0.2、种子 601、回答上限 96 token。小题集不能代替重复抽样和新用户验证。

| 方案 | 检索及发送策略 | 主要风险 |
|---|---|---|
| A | 正式路径，每题至多 4 段，每段至多 300 字符 | 同主题新记忆挤走旧答案 |
| B1 | 在已有结果里缩短和去重 | 可能删去互补事实 |
| B2 | 再用有限的历史信息补充一次检索与排序 | 相同主题的不同事实可能被压成一条 |
| B3 | 保留并列最高分且内容不同的片段 | 不能挽回没进入候选的事实 |
| C | 从同设备允许使用的至多 16 条记录中，按归一化向量点积取两段，不设相似度门槛 | 无答案也可能带入无关内容，旧记录还会落出 16 条范围 |
| D | 先跑 B3，准备发送 4 条时才改走 C，计入两步开销 | 同义改写如果没有挤满候选，不会触发 |
| E | B3 满 4 条时按词项扩展至最多 16 条有权限的候选，覆盖原片段且条数增加才重排。若索引累计命中超过 512 条就保留 B3 | 高频词或不同表述可能无法扩展。只做了旧记录压力测试 |
| none / oracle | 不给记忆 / 只给人工标明的有效原始证据 | 仅用于判断模型是否依赖记忆，以及给齐资料后的上限 |

B1、B2 在 12 道开发题后固定。`selection_test.go` 的 SHA-256 为 `45ee785e012d11c7a27742336ee6a5fe05808af23e24008c34116649c149e350`。另 12 道用于初次验证。后加的 B3、C、D、E 已经见过这套结果，`holdout` 只表示历史划分。新增同主题题同样不能再当未知题。正式替换前需要新题和更大库的独立结果。

## 在浏览器里逐题比较

把跑完的记录生成一个独立网页，直接打开即可。它显示所有实际作答的轮次，包括达到长度上限的失败。切换简报、图表和记忆后，选择同一问题的两种方法，可以比较分项得分、证据原文、模型回答、首段耗时与用量。参考答案与机器分数在此可见，盲评请另用下一节的材料。

```sh
python -B scripts/review_eval.py inspect .local/main .local/compare.html --semantic .local/dense --semantic .local/routed
```

只跑过主评测时，去掉两个 `--semantic` 参数即可。语义输入会复查题目、模型、推理程序、线程数、来源片段和调用次数。页面只纳入共同的 M01–M24，额外的同主题压力题在各次实验的 `report.md` 中单列。`--older-facts` 的结果不包含主问题，不能传给 `--semantic`。页面不需要外部脚本或网络服务，所有回答按纯文本显示。

## 怎样复查评分器和成本

```sh
python -B scripts/review_eval.py prepare .local/main .local/review
python -B scripts/review_eval.py rescore .local/main .local/scoring-diff.json
python -B scripts/review_eval.py compare .local/review a.csv b.csv
python -B scripts/review_eval.py compare .local/review a.csv b.csv --adjudicated tie.csv
python -B scripts/review_eval.py estimate .local/main --currency CNY --input-price 1 --output-price 2 --price-version example-only-2026-12-19
```

1. 开发者可以直接读 `comparison.md` 查看材料、输出和判定依据。独立复核者只看 `blind/`。两人各自复制 `labels.csv`，逐项填 `pass`、`fail` 或 `review`。`key.json` 留在评测端。内容相同的材料与回答只评一次。执行未完成的样本单列，不交给人猜答案。
2. `compare` 会报告分歧、未决项和一致性。仲裁文件只提供存在争议的编号。任一方要求复核时，都不能自动判为通过。当前没有独立双人标注。命令中的两个文件名仅表示复核者实际填写的文件。
3. 评测内置 [12 个校准例](../scripts/evalkit/calibration.py)、[39 个改写或反例](../scripts/evalkit/challenges.py)、[54 个记忆对照](../scripts/evalkit/memory_checks.py)和[28 条附加结论](../scripts/evalkit/contrasts.py)。它们验证重复打分、逆序、单位、数字归属、被遮挡值、事实被撤回和执行状态。它们参与过规则修正，不能替代独立复核。
4. `rescore` 用当前确定性规则重查已保存的回答，记录原文件和评分代码的 SHA-256，以及发生变化的字段。保留截断和无效执行的失败状态，不覆盖原结果。需要完整的已运行分组，不启动模型。
5. 估价命令中的 1 和 2 是**假设的每百万 token 单价**。所有请求包含失败尝试。缺回执时成本留空。每次通过的成本等于总成本除以通过次数，不能只算成功请求。换模型会同时改变分词与通过率。语义检索的文档和问题 token、CPU 与峰值内存要另看 `results.json`，不能直接套生成模型的定价。

## 复查速度和回归

```sh
go -C backend mod verify
go -C backend vet -tags "evalperf evalmodel evalsemantic" ./...
go -C backend test -count=1 -shuffle=on ./...
go -C backend test -count=1 -tags "evalmodel evalsemantic" -run "^TestSemantic" ./internal/harness ./internal/memory
go -C backend test -tags evalsemantic -run "^$" -bench "^BenchmarkSemanticWindow$" -benchtime=100x -count=3 -cpu=1 ./internal/memory
go -C backend test -race -count=1 ./...
go -C backend test -run "^$" -bench "^Benchmark(Memory|LargeArchive|SingleOwnerArchive)$" -benchtime=100x -count=3 -cpu=1 -timeout=20m ./internal/memory
```

运行 `-race` 需要工具链支持。Windows 本轮使用 LLVM-MinGW 和 CGO。执行 [HTTPS/WSS 兼容性脚本](../scripts/check-v1.mjs)前，先按 [Go 服务验证文档](HARNESS_VALIDATION.md)构建旧版和 Go 服务，并将 `PA_DEMO_EXE` 指到新编译的 Go 可执行文件。`node scripts/check-v1.mjs --bench` 在机器空闲时独立跑三轮。不要同时启动推理服务或另一轮压力测试。

需要额外核对取消确认时，可在相同准备条件下跑 `node --test scripts/test-bench-v1.mjs`，再运行 `node scripts/check-v1.mjs --bench-paired .local/paired`。输出目录须为新目录。10 轮交替服务顺序，每个服务每轮 2 次独立启动，每次 50 条 WSS、50 次串行请求。各轮保留原始计时，最后计算每轮 P95 的中位数、配对差、达标轮数以及每种实现 1,000 次合并样本的 P99。判定用未舍入的原始值。缺样、顺序错误或服务故障不会得到完成汇总。

主评测的 `first_ms` 衡量到本机测试适配器首次收到文本的时间。受限模式收到的是结构化选择或读数。它不包含手机录音、网络往返、语音合成与播放器。`--perf` 的模拟上游只验证打断顺序和持续时间。语义评测将候选准备、在线检索和首次文本分开，`all_cold_ms` 包含每题重做候选向量，`all_online_ms` 排除候选准备。两种数值均不代表已经存在持久化向量库。

## 单独验证客户端什么时候能读到文字

提交后收到的首个状态只包含进度。iPhone 依据事件里的版本号决定是否拉取最新聊天记录。下面两个实验都按这个流程测量，从发出提交请求开始，到第一次按版本取回并解码非空正文为止。两者都使用电脑本机 HTTPS 和 WSS，不能说明无线网络、手机显示或朗读的耗时。单独运行一组后再开始下一组。

### 可控上游

只需要 Python 和 Go。先跑 `-short` 检查读写、取消和迟到输出，再按全量口径计时。

```sh
go -C backend test -count=1 -short -tags evalperf -run "^TestEvaluationTextDelivery$" ./internal/gateway
python -B scripts/eval_delivery.py --output .local/delivery
python -B scripts/eval_delivery.py --replay .local/delivery/delivery.json --output .local/delivery-rechecked
```

[受控上游](../backend/internal/gateway/delivery_test.go)回复一条即时短答、每隔 25 毫秒发一段的连续回答和一条等待用户打断的回答。每种情况 3 轮，各轮独立临时库，先预热一次再计 100 次。客户端读到可见文字后立即打断第三组，上游故意再发一次内容。检查事件顺序、输出和数据库终态一致。总计 900 次。若缺样、重复或时序不一致，[汇总程序](../scripts/eval_delivery.py)会拒绝结果。回放只读旧文件，重新计算分组与分位数。

### 本地真实模型

先安装仓库的 Node 依赖并执行 `pnpm build`。下面使用 Windows x64。其他系统可将命令中的可执行文件换成对应本机版本。要独立复现旧版本，在 `a352cdc` 上按同样的参数构建并另存为 `.local/assistant-before.exe`。只测当前版本时去掉 `--before`。

```sh
go -C backend build -trimpath -o ../.local/assistant-current.exe ./cmd/assistant
python -B scripts/eval_stream.py --llama-server .local/bench-model/llama-server.exe --model .local/bench-model/local.gguf --threads 4 --assistant .local/assistant-current.exe --before .local/assistant-before.exe --output .local/stream
```

[运行器](../scripts/eval_stream.py)启动同一个本机模型服务，四轮交替两个可执行文件的先后顺序。每轮分别创建新的临时配对、数据库和聊天室，每个版本顺序发送三道合成题。每次请求限 128 个生成 token，关闭提示缓存。没有预热剔除。第一次启动模型本身的耗时记在 `results.json`，各次问答计时不含进程启动和配对。

[协议转换](../scripts/bench-local-stream.mjs)仅在评测期间占用本机 `127.0.0.1:11434`。如果已有程序占用，实验会退出。无需对日常运行的 Ollama 发请求。Go 经过本地模型接口，测试程序只接受三个固定合成问题，将它们送到临时 llama.cpp 端口，再把结果译回 Go 能读取的格式。临时会话凭据通过管道传递。不要单独给 `check-v1.mjs` 传内部评测标志。

`results.json` 留存可执行文件和模型摘要、全部问题与回答、实际 token、读取次数和提交版本数。这里的 `upstream_ms` 计到协议转换程序读到有效文字，`delivery_ms` 是其后到客户端读出的等待。总和为 `first_ms`。逐条验证客户端收到的全文与上游一致。程序不判语义正误，不把这些数据加到任务通过率里。
