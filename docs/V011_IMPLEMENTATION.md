# 小管家 0.11 · 混合检索实现与设计选择

[开发报告](V011_REPORT.md) · [手机操作与安装](V011_RAG.md) · [八小时计划](RAG_8H_PLAN.md) · [逐题核对](V011_REVIEW.html)

## 目标与取舍

用户问「上次说的那个展馆，清晨从哪里进」，资料可能只写了「茶园最早去南门」。语义检索可以从没有相同关键词的原文找起。用户问某张票的编号、哪位家人的用药记录或某家分店的营业时间，则不能只靠语义近似。这里需要控制两类风险。一是遗漏真正相关的原文，二是把另一个人或另一件事的细节发给回答模型。

**推荐配置**为电脑本机 BGE-small-zh-v1.5、中文 BM25、相对分数融合，再用 bge-reranker-v2-m3 对少量候选复核。手机负责授权、预览、打断和核对来源。生成仍可用用户配置的 DeepSeek。用 Go 自研 Harness 和现有 SQLite，Python 进程只做本地数值推理。整个流程没有在每次提问时额外调用生成模型改写问题、总结全文或生成关键词。

### 调研如何影响选择

| 待解决的事 | 参考工作 | 本次落地与保留意见 |
|---|---|---|
| 原来先按字词筛选，改换说法后找不到 | [Azure 混合检索](https://learn.microsoft.com/en-us/azure/search/hybrid-search-ranking) 和 [Qdrant 混合查询](https://qdrant.tech/documentation/search/hybrid-queries/)分别合并多路候选 | 字词与向量各自覆盖当前完整可用集合。两路逻辑独立，同一请求内顺序计算，限制电脑资源竞争 |
| 合并后按什么排序 | [融合函数比较](https://arxiv.org/abs/2210.11934)、[Weaviate 两种融合](https://docs.weaviate.io/weaviate/concepts/search/hybrid-search)、[The Fusion Tax](https://arxiv.org/abs/2610.30612) | 实测单路、RRF 和相对分数。固定混合不保证全面胜过向量单路。保留字面精确约束，生产权重只在旧题上确定 |
| 稀有编号与改写的要求相反 | [IMPRINT](https://arxiv.org/abs/2612.30095)、[SelRoute](https://arxiv.org/abs/2604.02431) | 验证问题中明确编号的匹配，给两路头部候选保留位置。尚无独立数据足以训练动态路由器 |
| 丢失文件上下文，近似结果没有答案 | [Anthropic 上下文检索](https://www.anthropic.com/research/contextual-retrieval)、[检索后重排](https://www.sbert.net/examples/sentence_transformer/applications/retrieve_rerank/README.html)、[Google Research 充分上下文](https://research.google/blog/deeper-insights-into-retrieval-augmented-generation-the-role-of-sufficient-context/) | 文档沿用文件名和已有标题。原文预览允许给出近邻，自动发送要经过筛选，允许空结果。重排分数不能证明证据充分 |
| 长期记忆会过期、冲突或需要多个事实 | [LongMemEval](https://arxiv.org/abs/2410.10813)、[MemX](https://arxiv.org/abs/2603.16171) | 将状态检查放在排序前，单独评估更新、双证据和缺一条证据的题。第二轮[补段实验](V011_PARTS.md)未过限制，已撤回 |
| 电脑资源与生成费用 | [BGE-small 中文模型](https://huggingface.co/BAAI/bge-small-zh-v1.5)及[导出文件](https://huggingface.co/Xenova/bge-small-zh-v1.5)、[重排模型](https://huggingface.co/BAAI/bge-reranker-v2-m3)及[量化版本](https://huggingface.co/onnx-community/bge-reranker-v2-m3-ONNX)、[BGE-M3](https://arxiv.org/abs/2402.03216) | 小型向量模型加 int8 重排器作为推荐组合，另测 Ollama BGE-M3 的纯向量编码接口。两组同时改变编码器和重排器，不能把差异单独归因给某个模型 |

论文和产品文档用于提出可验证的问题。本文的效果来自项目内固定的中文合成题、[CMRC 中文长文检索](V011_TRANSFER.md)和对应程序。后续若面对几十万条资料、多跳实体关系或成册书籍，需要另建规模与任务基准。当前每个配对最多 4,096 段，全量余弦搜索避免近似索引的召回损失及额外服务。知识图谱可以保留为事实关系层，本轮没有用生成模型给所有原文抽图。

## 一条消息如何处理

1. **决定能否使用。** [iOS](../apps/ios/PhoneAssistant/MemoryIndex.swift) 从 `GET /v1/info` 读取 `memory_index`、`indexed_models`、`memory_selection`。只有电脑配置了检索和受支持的回答模型才出现对应入口。索引模式需要 `use_memory=true`，与临时消息、图片、精简模式、旧的候选重排互斥。连接、会话、回答模型或问题变化时，旧选择不能继续沿用。
2. **固定允许使用的原文。** [记忆服务](../backend/internal/memory/vector_store.go) 在 SQLite 快照中按已认证配对读取已确认的可分享文字，排除草稿、已归档、暂定、已过期、争议失效、私密、仅本地和触发敏感规则的内容。标签仅供电脑内的字词评分。最近对话、位置、账本、照片、通知及未确认的 Dreaming 建议不会直接进入这个索引。
3. **分段和建库。** [分段](../backend/internal/retrieval/fragments.go) 最长 240 个 Unicode 码点，优先靠近末尾的句段边界，重叠 32。每段保留来源、版本和段号。小型中文 BGE 只给问题添加检索指令，正文按原文编码。归一化后按小端 float32 存储。文档格式 `passage-v1`、模型名、模型版本或维度改变时禁止混用。
4. **独立召回。** [BM25](../backend/internal/retrieval/bm25.go) 以汉字单字、相邻双字、非汉字词和完整编号查找，k1 为 1.2，b 为 0.75。只统计本次配对允许的数据。另一侧用查询向量对所有可用向量计算余弦相似度。两侧各取最多 32 个正分候选，合并去重。
5. **融合和复核。** [融合](../backend/internal/retrieval/rank.go) 每一路的最小值和最大值来自全体可用片段。进入该路前 32 的项贡献 `(分数 − 最低分) / (最高分 − 最低分)`，同分时正分项按 1，未进入该路的贡献为 0。最终是 0.85 × 向量加 0.15 × BM25。对照组 RRF 采用 `Σ 1/(60 + 名次)`。固定排序和优先级用于平局。问法、人物、明确编号、时段、开闭馆或费用等参与[一致性检查](../backend/internal/retrieval/scope.go)，这些启发式检查可能漏掉口语表达。
6. **选最少够用的证据。** [自动检索](../backend/internal/retrieval/search.go) 让两路各自有支持的首项有机会进入至多 8 项的重排批次，重复正文去重，每个来源最多进两段。已配对的 BGE 交叉编码器输出原始 logit。通常低于 1.5 就舍弃，至少两项且头两项差距达到 4 时阈值降到 −1。距首位超过 1.5 的也去掉，多问题放宽到 3。单问题最多两段，多问题最多四段，每个来源最终最多一段。分数没有概率含义。无重排器与纯 BM25 分别有独立规则。
7. **发给回答模型。** [Harness](../backend/internal/harness/indexed.go) 只在当前问题前加原文的 JSON 数组和使用限制。给回答模型的正常会话上下文仍可能含有此前发过的资料。发送前再次核对配对和索引状态。成功记录索引路径以及 `recall_sources` 的 `id/version/part`。来源页按旧版本精确核对，变更后拒绝打开，不能悄悄替换为新版文字。来源证明哪些内容送入了模型，无法证明模型的每句话都有依据。

### 预览和手选

[预览](../backend/internal/memory/vector_index.go) 返回最多四条不同来源的相似原文，跳过交叉编码器和自动发送阈值。仅预览不会创建聊天或让回答模型接收内容。用户在聊天界面勾选后，[手动选择](../backend/internal/memory/vector_selection.go) 的每个定位值绑定可用集合快照、去除首尾空白的问题、来源、段号和原文。它们只用于定位，不能作为登录凭据。提交时重新读取授权集合，按选择顺序全部还原。含重复、替换、过期或失效项则整次拒绝，不替用户另选。手选提交不会再跑一次向量模型或重排器。

多段记忆仅在初次命中后附上分段位置。用户点一次翻页，电脑核对当前配对、问题、索引版本和来源，再返回一段相邻的原文。借鉴[层次分段检索](https://docs.aws.amazon.com/en_en/bedrock/latest/userguide/kb-chunking.html)的上下文扩展思路，将是否查看更多原文和是否给模型两项决定分开。翻页不会扩大自动发送的范围。在 iOS 上，勾选状态与实际段落的定位值绑定。翻页会撤掉该条的选择，另几条的选择保留。即使旧复选框的事件延迟到达，失效定位值也无法给替换内容授权。手机在离开页面、退至后台、连接变化和查找条件变化时清理临时结果。

## 协议与一致性

| 接口 | 请求及处理 |
|---|---|
| `GET /v2/memory-index` | 以当前配对读取 `eligible/passages/indexed/stored/ready/overflow` 等统计、模型、`corpus` 和 `snapshot`。前者用于判断连续建库时资料是否仍相同，后者绑定索引状态 |
| `POST /v2/memory-index/build` | `{"snapshot":"…"}`。每次最多 64 段，每子批最多 16，构建 16 秒，网关 17 秒。每分钟最多 12 次。iOS 一次确认至多连续调用四次，资料或模型改变即暂停 |
| `POST /v2/memory-index/lookup` | `{"snapshot":"…","q":"…"}`。问题最多 384 个码点，网关 5 秒，每分钟 30 次。返回 `semantic/excerpts/choices/snapshot`。有多段记忆时附与结果等长的 `positions`，含从零计数的 `part` 和总数 `count`。旧版不返回位置仍可预览 |
| `POST /v2/memory-index/neighbor` | `{"snapshot":"…","q":"…","from":"…","step":1}`，`from` 是当前段的选择值，`step` 只接受 −1 或 1。返回 `snapshot/from/choice/excerpt/position`。独立限额每配对每分钟 30 次，5 秒超时。翻页与预览不写聊天或整理记录 |
| `POST /v1/chats` | 按原协议发送问题，增加 `use_memory`、64 位小写十六进制 `memory_index` 和可选的 `memory_selection` 列表。重试复用请求 ID。改变已提交的选择不能冒用同一 ID |
| `GET /v2/memory-index/sources/{id}` | 仅限已成功的本人聊天。按保存的索引信息核对原文。失效时要求刷新 |
| `POST /v2/memory-index/clear` | `{"snapshot":"…"}`。仅清除该配对的索引，停用推理后仍可用。保留原始记忆和已有对话 |

[网关](../backend/internal/gateway/indexed.go) 复用现有 TLS 和设备鉴权。`snapshot` 与 `corpus` 均不授予访问权限。自动聊天路径有 `indexed_reranked`、`indexed_hybrid`、`indexed_fallback`，筛后为空会带 `_empty` 后缀。无可用资料为 `indexed_empty`，手选为 `indexed_selected`。旧版客户端继续走原来的通路。

[构建事务](../backend/internal/memory/vector_index.go) 不会在模型推理期间占用写锁。每次写入前重新核对来源、索引代际和有效期，旧批次不能在清除后重新填回来。数据库触发器处理新增、修改、删除及设备撤销，读操作也会清理失效的索引项。超过容量时停止使用整个不完整索引。4,096 段全部新建需 64 次接口调用，至少 16 次用户确认。模型纯计算时间不能代表从手机完成的时间。

## 延迟、故障和资源边界

- 向量和可选重排共用 1.2 秒尝试预算，包含排队。超时、无有效模型结果或问题过长时，允许对**同一允许集合**走 BM25。用户打断、取消、权限或快照变化都必须终止。1.2 秒不覆盖建库、数据库、整条网络通信和答案生成。
- [Go 控制器](../backend/internal/localrag/worker.go) 启动一个离线 Python 进程。安装目录、模型和可执行文件由电脑端指定。输入有上限，只从受信任安装目录加载[固定的四个文件](../backend/internal/localrag/manifest.json)，检查长度和摘要，直接使用验证过的字节。推理时无需 Hugging Face。模型安装和 Python 依赖的下载是独立步骤。
- [Python 推理](../backend/internal/localrag/worker.py) 使用 ONNX Runtime CPU，默认算子内部 4 线程、算子间 1 线程，关闭空转。启动时在原生 arm64 macOS 上按 [Apple 的核心拓扑说明](https://developer.apple.com/documentation/kernel/1387446-sysctlbyname/determining_system_capabilities)探测可用核心数。仅检测到两级、六个性能核心与两个能效核心时把算子内并行改为 6。探测使用系统绝对路径、无命令解释器、1 秒超时。失败或其他配置继续用 4。实测取舍见[长文与 CPU 对照](V011_TRANSFER.md)。按长度分组可以避免一个长片段让所有短片段也补到同样长度。恢复原顺序后返回分数。动态量化会因同批输入不同而产生分数变化，必须用结果集验证。
- 加载大图优先。仅在固定 ONNX Runtime 1.23.2、CPU 单后端、禁用回退且对象身份匹配时清理重复的序列化权重引用。这里依赖了[该版本的私有实现](https://github.com/microsoft/onnxruntime/blob/v1.23.2/onnxruntime/python/onnxruntime_inference_collection.py#L461-L495)。升级需重新跑驻留内存、精确分数、故障与取消对照，禁止直接沿用假设。
- 每次只允许一个推理请求在途。独立读线程接收取消，计算线程使用每次新建的 [RunOptions.terminate](https://onnxruntime.ai/docs/api/python/api_summary.html#onnxruntime.RunOptions.terminate)。Go 丢掉已取消请求的返回后才释放队列。已在执行的请求若无法配合停止，125 毫秒后触发终止进程的兜底。启动中断、管道损坏等情况下重新预热，不重放失败的私人输入。
- 可选 Ollama 通道只使用本机[模型清单](https://docs.ollama.com/api/tags)及[向量接口](https://docs.ollama.com/api/embed)，检查版本。启用前由操作者[禁用云能力](https://docs.ollama.com/faq#how-do-i-disable-ollamas-cloud-features)。本轮测试的 BGE-M3 只用稠密向量，不代表其全部检索能力。

## 资料库是单独的通路

[资料库](../backend/internal/research/indexed.go) 需要 `--research-dir`、`--research-index` 和本机双模型目录。只有明确选择「混合查资料库」才启用该步骤，旧的「查资料库」与 Dreaming 的默认路径保留。文件名和相邻 Markdown 标题与正文一起编码。结果显示来源和原文，检索前后复核文件变化。临时向量按内容标识缓存在电脑内存，重启丢弃，不将查询加入缓存。

每次只处理合规目录中最多 64 份 UTF-8 文档，单份最多 128 KiB，合计最多 2 MiB。最多 1,024 段、一次新算最多 128 段，最多返回三个文件。超额或语义服务故障时说明回退。每步仍计入研究任务的预算，结果进入任务历史。请只授权适合这样处理的目录。

## 维护时应保留的测试

引入新编码器后要更换索引版本，调整分段后要更换格式，调整重排器后需重校准阈值。每次保留同源输入、旧版预期和无答案题。在[开发报告](V011_REPORT.md)列出的重放检查之外，运行实际数据库、模型、HTTPS、撤回与重启用例。检索失效时先看 `recall_route` 和本次实际提供的来源，再判断是候选缺失、证据过滤还是生成的问题。避免把用户私人内容写进故障记录。
