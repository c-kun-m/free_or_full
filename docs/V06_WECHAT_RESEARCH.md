# 个人微信扣款能否自动获取

2026-12-19 · 针对用户确认的 iOS 27 或更新、普通个人微信、任意商家。要求无需逐笔操作，全程不截图。本文核对了系统文档、公开项目和部分源码，并做了一次合成文本测试。没有安装第三方快捷指令、读取个人通知、登录微信或进行真实支付。

[五小时计划](V06_5H_PLAN.md) · [支付与手表验证单](V06_DEVICE_CHECKLIST.md)

## 应当改变的结论

**优先试 iOS 27 的通知自动化。** 上一版只考虑了 App 直接读取其他 App 的通知，漏掉了用户在系统“快捷指令”中授权的另一条路。[Apple 中文更新说明](https://support.apple.com/zh-cn/149045)明确列出通知触发器，[WWDC26 演示](https://developer.apple.com/videos/play/wwdc2026/310/)展示了按指定 App 和通知内容筛选的用法。普通 App 自己的[已送达通知接口](https://developer.apple.com/documentation/usernotifications/unusernotificationcenter/getdeliverednotifications%28completionhandler%3A%29?changes=l__6)仍只返回自身通知。两者的授权主体和数据范围不同。

用户一次性选择来源并启用自动化。系统在符合条件的通知到达时运行快捷指令，按预设字段调用小管家的本地 App Intent。手机完成筛选、解析和候选保存。无需 Siri，不要求电脑在线或打开小管家，不为每笔调用大模型。**0.6.0 已提供「接收交易线索」和集中核对**，见[设置手册](V06_HANDOFF.md)。首次授权、锁屏写入、实际通知内容和漏单率要在真机验证。

| 实际场景 | 优先看哪条信号 | 产品能说到哪一步 |
|---|---|---|
| 微信前台扫码，绑定银行卡 | 发卡银行 App 的资金变动推送。微信同时出现可读系统通知时辅助核对 | 识别扣款金额。渠道未写明时只标银行卡消费，不猜成微信 |
| 微信小程序下单，还没付款 | 已授权的商家 App 确实发出了有订单状态的通知，或有订单邮件 | 可提示这家商户的待付订单，支出为零。不能从扣款倒推全部下单 |
| 付款后微信在后台，或稍后才自动扣费 | 微信系统通知、银行通知分别观察 | 若正文有明确实付金额和成功状态，可生成支出候选。通知晚到时保留发生与送达两个时间 |
| 零钱付款 | 微信或商户实际发出的系统通知 | 有可读实付信息才可能捕获。只有微信内的凭证页或笼统提示时，金额未知 |
| 银行通知与微信消息都出现 | 先按可靠交易引用关联 | 不重复记账。同一分钟同金额只能提示疑似重复，不能合并两笔真实消费 |
| 日后退款或撤销 | 银行或微信的成功退款通知，必要时用个人账单核对 | 分开记原支出与实退，申请中、失败、冲正和成功分别判断 |

**最重要的区别**是“微信内看得到付款凭证”和“iOS 真正收到了一条可供自动化处理的通知”。前者不保证后者。个别合作商家可以直接推送订单事件。[微信支付成功通知](https://pay.wechatpay.cn/doc/v3/merchant/4012791861)和[商户账单接口](https://pay.wechatpay.cn/doc/v3/merchant/4013071254)没有提供普通消费者横跨所有商家的实时订阅能力。

## 别人的项目实际怎么做

下表中的源码链接尽量固定到核对的提交。项目方说明是可行性线索，未知用户设备上的实际覆盖率。

| 项目 | 查到的实现或实测 | 对小管家的取舍 |
|---|---|---|
| [WillingE / financial-freedom](https://github.com/WillingE/financial-freedom) | 解析其[快捷指令源文件](https://github.com/WillingE/financial-freedom/blob/dbff8c7308b7c141308d4923b50c6b53a4aca8e3/shortcuts/src/%E8%87%AA%E5%8A%A8%E8%AE%B0%E8%B4%A6.plist#L10040-L10088)，确有 `WFNotificationTrigger`，默认选择微信、支付宝、云闪付和钱包。命中后留存并发送到外部例程。作者在 [FAQ](https://github.com/WillingE/financial-freedom/blob/main/docs/faq.md) 提到聊天误送和锁屏空内容 | 可借鉴系统触发和失败状态。舍弃原文外发、通用关键词直接转发及按近似时间自动合并 |
| [NanWang-EE / PennyLog](https://github.com/NanWang-EE/PennyLog) | 作者遇到微信在前台付款只显示应用内提示，改接银行 App 的系统通知。[Swift 接收动作](https://github.com/NanWang-EE/PennyLog/blob/e121a4d75f2d604d9ac2062c18cb55c6f8360134/PennyLog/Intents/CaptureNotificationIntent.swift#L4-L43)接受来源、标题、副标题、正文及通知时间，后台保存候选 | 最适合本项目的 iPhone 实现范例。借鉴其收件箱和[解析测试](https://github.com/NanWang-EE/PennyLog/blob/e121a4d75f2d604d9ac2062c18cb55c6f8360134/Tests/PennyLogCoreTests/BankNotificationTests.swift)。我们只保留最少的结构化字段 |
| [FY0627 / Tacito](https://github.com/FY0627/Tacito-iOS) | [后台动作](https://github.com/FY0627/Tacito-iOS/blob/0e0bb9cc575ed5847063d71a3a04be35b3dab08e/ios-swift/Bookkeeping/Intents/RecordBankMessageIntent.swift)处理银行消息，多渠道去重。项目明确区分绑卡和零钱，后者另用截图 | 采用多渠道和低打扰处理。零钱覆盖缺口保留，不沿用截图流程 |
| [Audreator / Bookkeeping-Assistant](https://github.com/Audreator/Bookkeeping-Assistant) | 快捷指令将内容送至自托管服务。[测试](https://github.com/Audreator/Bookkeeping-Assistant/blob/c673825ba553a7c3521c6623fbfe9e8ec506fb42/server/src/ingest/notification.test.ts)检查不同语言的通知字段、空输入和日志脱敏 | 借用字段兼容测试的思路。手机先落候选，电脑只同步用户允许的账目，手机不依赖随时可达的公网服务 |
| [Topf 使用指南](https://topfapp.com/zh-hans/guides/bank-notifications/) | 提供含自动化的快捷指令，用户选择银行并打开自动化。产品另有云端解析授权 | 首次安装做引导，显示“等待第一条有效通知”和“上次捕获时间”。默认不发云端 |
| [BeeCount 账单导入](https://github.com/TNT-Likely/BeeCount/wiki/%E5%BE%AE%E4%BF%A1%E8%B4%A6%E5%8D%95%E5%AF%BC%E5%85%A5)与 [easyaccounts-bills-sync](https://github.com/lam-hub/easyaccounts-bills-sync) | 用户申请导出微信账单后，本地文件或邮件附件再被[解析](https://github.com/lam-hub/easyaccounts-bills-sync/blob/026268ac54c860bf8f9c521f4edaebba693cf738/csv_parser.py)和导入 | 可选期末对账，补漏与核对退款。申请导出仍有人工步骤，不能算实时、全自动获取 |

### 还查了几条看似能用的路径

- **电脑或配件接收通知**。[Apple ANCS 规范](https://developer.apple.com/library/archive/documentation/CoreBluetooth/Reference/AppleNotificationCenterServiceSpecification/Specification/Specification.html)允许有授权的蓝牙配件取得可用的通知属性。[iphoneToWindows](https://github.com/reacher-dev/iphoneToWindows)和 [nekolink](https://github.com/zheznanohana/nekolink)将 iPhone 通知桥接到 Windows。它们要求配对和可用连接，无法补出从未产生的系统通知。对已有 iOS 27 的用户，手机端触发更适合出门消费。
- **安卓通知或界面识别**。[WhereIsMyMoney](https://github.com/FridayKoi/WhereIsMyMoney) 和 [AutoAccounting](https://github.com/AutoAccountingOrg/AutoAccounting) 有安卓专用采集实现。[简记账的验证报告](https://github.com/jinyule/bookkeeping/blob/main/docs/verification-report.md)中一项微信通知测试通过投递模拟样例完成。说明能解析这种文本，尚不足以证明真实微信每次都会发送同样的通知。
- **收款项目和官方小程序**。[wechat-payment-monitor](https://github.com/allyn0303/wechat-payment-monitor)关注收赞助款，方向与本人花钱相反。[微信记账本曾提供微信支付账单同步](https://www.ithome.com/0/451/067.htm)，这说明官方产品有同步路径，未发现相同的普通第三方授权接口。
- **iOS 26 及更早**。有独立短信或邮件时可参考 [partition-budget](https://github.com/nanilzx/partition-budget) 的信息自动化。[ZenCoin](https://github.com/Jhang-Z/ZenCoin) 等产品的自动截屏或背面轻点依赖图像，不符合本需求。

## 最能决定方案的两次核对

**第一，银行真的有这类通知渠道。** [中国银行的公开说明](https://www.boc.cn/aboutboc/ab1/202504/t20250409_25316940.html)列出手机银行的信用卡和借记卡动账提醒。[建设银行的说明](https://www.ccb.com/chn/home/gnfx/gnfxgglm/fqdywtj/ywtj/dzyxwjt/sjdzdxsy/index.shtml)提到可选择起点金额、变动方向和通知方式。这只说明有选择渠道的可能。特定卡种是否支持、是否每笔都推、文案是否含渠道及金额，取决于用户的银行和设置。微信里的银行公众号消息归在微信来源里，不能当作第二条独立的银行 App 推送。

**第二，代码里写有微信，仍要看实际测试记录。** [financial-freedom 的 2.2.0 真机清单](https://github.com/WillingE/financial-freedom/blob/dbff8c7308b7c141308d4923b50c6b53a4aca8e3/tests/device_checklist.md)将小额付款写日志、发送成功两项标为通过，整版仍为未验证。没有列明支付渠道，也没有证明微信零钱、前台扫码、锁屏和小程序都能采集。

### 用 12 条合成文本检查第一层筛选

读取上述提交的 [plist 过滤条件](https://github.com/WillingE/financial-freedom/blob/dbff8c7308b7c141308d4923b50c6b53a4aca8e3/shortcuts/src/%E8%87%AA%E5%8A%A8%E8%AE%B0%E8%B4%A6.plist#L421-L450)。将关键词按源码的“任一出现、不区分大小写”规则匹配下列虚构文本。测试在电脑内存中完成，只验证这一层，没执行下载的工作流、上传文本或运行后续裁判。

| 样本 | 合成输入 | 初筛命中 | 小管家应如何处理 |
|---|---|---|---|
| N01 | 微信支付，实付 25.00 元 | 是 | 有相符来源时进入候选，仍需防伪 |
| N02 | 消费人民币 12.50 元，交易渠道微信，余额 306.00 元 | 是 | 银行模板只取 12.50 元，不取余额 |
| N03 | 微信支付，付款成功 | 是 | 缺少金额，不加总 |
| N04 | 你收到了一条新消息 | 否 | 无金额和交易证据 |
| N05 | 今晚 AA 每人 25 元，记得带伞 | 是 | 普通聊天，直接丢弃 |
| N06 | 本周支付满 50 元减 10 元 | 是 | 营销，丢弃 |
| N07 | 待付款 28 元，剩余 10 分钟 | 是 | 仅在有明确订单来源时显示待支付 |
| N08 | 支付失败，未扣款 28 元 | 是 | 失败，不入账 |
| N09 | 退款成功 5.00 元 | 是 | 走退款匹配，不新增支出 |
| N10 | 收款到账 25 元 | 是 | 收入方向，不能当作消费 |
| N11 | 验证码用于支付，请勿泄露 | 是 | 敏感提示，先丢弃，不记录正文 |
| N12 | 与 N01 的显示文本完全相同，实际来自联系人 | 是 | 无法仅凭文字证明身份，不自动确认 |

**结果为 11/12 命中，但只有前两例的设定是明确扣款。** 这组题特意加入了反例，只能用于说明单个关键词过滤器的边界，不代表任何项目的真实漏记率或最终错账率。N01 和 N12 显示同一句话，证明了单靠文本无法完成来源验证。快捷指令里手填的来源、通知标题和联系人昵称均不能视为银行签名。

## 用现有 iPhone 验证时怎么做

下面是待做的验证方案。先确认数据是否真的到达，再投入时间接账本。无需支付截图，也不用把任何消息发给开发者。

1. **分开建立两条本地自动化**。iOS 27 在“快捷指令”中打开新建的指令，选择“编辑 → 自动化 → 通知”。一条只选择实际发卡银行 App，另一条只选微信。按设备上的实际标题或副标题限定支付类通知，再用正文模板检查明确的交易动词。微信没有可靠过滤条件时，保留银行路线。参考 [Apple 的添加与运行指引](https://support.apple.com/en-us/guide/shortcuts/apdfbdbd7123/10.0/ios/27)和[通知字段实测](https://sspai.com/post/114536)。
2. **先验证，不用等 App 开发完成**。在快捷指令中选“通知”变量的正文，用“如果”判断有无内容。对非空正文用“匹配文本”检查是否有金额形式，例如 `(?:[¥￥]\s*[0-9]+(?:\.[0-9]{1,2})?|[0-9]+(?:\.[0-9]{1,2})?\s*元)`。用“显示通知”输出固定短语“无正文”“有正文，未匹配金额”或“疑似含金额”。不显示或保存原文、金额及匹配结果明细，不连接网络。此表达式仅用于判断常见表述，优惠和余额也会命中。指示通知本身受权限和专注模式影响，没看到提示不能直接判定触发失败。正式测试改成小管家本地计数。
3. **核对运行边界**。确认自动化已开启，按系统提供的选项选择立即运行。若测试锁屏，在快捷指令信息页检查隐私中的锁定运行权限。首次隐私确认需由用户完成。保留用户原有的通知预览偏好，不要求把银行和微信内容公开到锁屏。锁定运行许可、可读通知内容、能写受保护文件是三个独立条件。
4. **按自然消费取样**。记录微信前台扫码、出示付款码、小程序、跳转支付、零钱、后台扣费、退款七类。每种分别看是否有系统通知、快捷指令是否触发、金额是否可读、是否能安全落地、是否无需逐笔点按。先做连续一周或连续 30 笔的小样本，达不到数量按实际例数报告。没有样本的类别保持未知。
5. **对账只在用户本机进行**。以独立账单统计总笔数，归并重复通知后，按支付方式分别报发现比例、金额正确比例、无点击比例、误入账、漏记和首条证据延迟。没有独立账单就只报采到的候选数。统计“下单即知”需要包含未付款订单的另一份清单。

## 初版设计记录

下方保留调研阶段的设想。当前交付只接受用户指定的微信和银行 App 两种来源。退款仅提示，未接入跨商家订单、自动冲销或个人账单导入。功能以[实测记录](V06_VALIDATION.md)为准。

- **iPhone 收件箱**。计划增加“接收交易线索”App Intent 和来源开关，触发条件尽量放在系统侧。先在手机内拒绝非交易和敏感内容，再解析金额、币种、方向、时间、渠道及有依据的商家。缺字段保留未知，交易时间和通知时间分开。不访问聊天历史、不保存通知全文、不自动把原文送给电脑、模型或 Dreaming。
- **存储**。候选与正式账本隔离。现有 [DayBook](../apps/ios/PhoneAssistant/DayBook.swift) 使用完全文件保护。锁屏无法持久化时不得返回成功，另测解锁后能否补齐。快捷指令的[存储可通过 iCloud 同步](https://developer.apple.com/videos/play/wwdc2026/310/)，不把它当作存放支付原文的本地私密队列。
- **去重与授权**。投递 ID 只用来消除同一事件重试。不同来源的交易靠稳定交易引用或已核实的关联去重。若只有金额和时间，保留两笔候选并提示疑似重复。默认只自动捕获，用户可以集中核对。以后对通过验证的银行模板单独提供自动入账开关。微信文本或分类模型本身不能授予写账权限。
- **电脑端**。用户开启同步后才接收允许的结构化账目，负责汇总、对账和预算分析。若用户选择批量导入，按交易号补全候选和退款。电脑不常驻读微信，不开放公网记账入口，不要求银行、微信账号或解压凭据交给 Agent。

**决定是否继续开发的依据**　能稳定收到实际扣款信息的渠道才进入下一轮。若某类支付无系统通知、看不到金额、每笔均需点按或无法安全保存，就明确报告部分覆盖。用户要的全量跨商户即时下单检测仍有缺口。
