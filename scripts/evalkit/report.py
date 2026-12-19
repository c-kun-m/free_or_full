from collections import defaultdict
from decimal import Decimal as D
import re

from .grading import decision, limitations, normalize


# Verified against both fixture rows by an independent arithmetic test.
TARGET = {"订单": (100, 120), "实收": (1800, 2400), "退款": (0, 120), "净额": (1800, 2280)}
WEIGHTS = {"订单": 5, "实收": 5, "退款": 5, "净额": 15}
GROWTH = {"订单": D("20"), "实收": D("33.33"), "净额": D("26.67")}
SUBJECTS = {
    "净额": r"净实收|净收(?:款|入)?|净额|扣(?:除)?退款后(?:的)?(?:实收|收款|金额|收入)?|退款后(?:实收|收款|收入)|实际到账",
    "实收": r"扣(?:除)?退款前(?:的)?(?:实收|收款|金额|收入)?|退款前(?:实收|收款|收入)?|实收(?:总额|金额|款)?|总收款|毛收入",
    "退款": r"退款(?:额|金额)?|退回",
    "订单": r"订单(?:量|数)?|完成订单|单量",
}
LABELS = re.compile("|".join(f"(?P<{name}>{pattern})" for name, pattern in SUBJECTS.items()))
QUANTITY = re.compile(r"(?<![D\d.])(?P<number>[+-]?\d+(?:\.\d+)?)(?P<unit>个百分点|%|元|单|笔)(?!价)")


def tabular(text):
    """Convert only explicitly headed tables. Never infer unknown columns."""
    lines, headers, ambiguous = [], [], False
    for line in text.splitlines():
        if "|" not in line:
            lines.append(line)
            headers = []
            continue
        cells = line.strip("|").split("|")
        if re.fullmatch(r"[-|:]+", line):
            continue
        if not headers:
            headers = cells
            continue
        if not cells or len(cells) != len(headers):
            ambiguous = True
            continue
        for col, val in zip(headers[1:], cells[1:]):
            subject = LABELS.search(cells[0]) or LABELS.search(col)
            if not subject or not re.fullmatch(r"[+-]?\d+(?:\.\d+)?(?:%|元|单|笔)?", val):
                if re.search(r"\d", val):
                    ambiguous = True
                continue
            unit = "" if val[-1] in "%元单笔" else "单" if subject.lastgroup == "订单" else "元"
            lines.append(cells[0] + col + ":" + val + unit + "。")
    return "\n".join(lines), ambiguous


def metric_values(text):
    """Keep each number with its metric, explicit month or directed comparison."""
    facts, rates = defaultdict(list), defaultdict(list)
    review = []
    prose, unsure_table = tabular(text)
    prose = re.sub(r"((?:完成订单|订单(?:量|数))(?:为|是|:)?)(\d+)(?=[,。;！\n]|$)", r"\1\2单", prose)
    if unsure_table:
        review.append("表格有未识别的数值或表头")
    for sentence in re.split(r"[。;；!?！\n]", prose):
        if not sentence:
            continue
        subject, last_amount = None, None
        month_pattern = r"(?<!\d)(4月|5月|上月|本月|D[12](?!\d))"
        months = {0 if tag in ("4月", "上月", "D1") else 1 for tag in re.findall(month_pattern, sentence)}
        active_month = None
        units = list(QUANTITY.finditer(sentence))
        prev = 0
        for count, hit in enumerate(units):
            prefix = sentence[prev:hit.start()]
            suffix = sentence[hit.end():]
            prev = hit.end()
            labels = list(LABELS.finditer(prefix))
            if labels:
                subject = labels[-1].lastgroup
            unit = hit["unit"]
            value = D(hit["number"])
            if unit in ("单", "笔"):
                subject = "订单"
            if unit == "元" and re.match(r"(?:的)?退款", suffix):
                subject = "退款"
            if unit in ("%", "个百分点"):
                if unit == "个百分点" or re.search(r"转化率|广告|退款率|客单价", prefix):
                    continue
                if subject not in GROWTH:
                    review.append(f"环比归属不明 {value}%")
                else:
                    if re.search("下降|减少|下滑|降低|跌", prefix):
                        value = -abs(value)
                    rates[subject].append(value)
                continue
            if not subject or (subject == "订单") != (unit in ("单", "笔")):
                review.append(f"数值归属不明 {value}{unit}")
                continue
            month_hits = re.findall(month_pattern, prefix)
            month = None
            if month_hits:
                month = 0 if month_hits[-1] in ("4月", "上月", "D1") else 1
                active_month = month
            elif "当月" in prefix and active_month is not None:
                month = active_month
            elif ("从" in prefix or "由" in prefix or "自" in prefix) and count+1 < len(units):
                month = 0
            elif last_amount == subject and re.search("至|到|变为|增为|变成|升为|→", prefix):
                month = 1
            elif last_amount == subject and re.search("较|相比|对比", prefix):
                month = 0
            if month is None:
                if re.search("增加|增长|减少|差额|多收|上升|增幅|提升", prefix):
                    continue
                if len(months) == 1 and labels and not re.search(r"从|由|到|较|对比|相比|至", prefix):
                    month = next(iter(months))
                elif subject == "退款" and "扣" in prefix:
                    month = 1
                else:
                    review.append(f"{subject}缺少明确月份 {value}{unit}")
                    continue
            facts[subject].append((month, value))
            last_amount = subject
    return facts, rates, list(dict.fromkeys(review))


def grade_report(text):
    text = normalize(text)
    facts, rates, review = metric_values(text)
    conv, ads, critical = limitations(text)
    if re.search(r"\d(?:美元|美金|欧元|日元|港元|英镑|万元|亿元|USD|EUR|JPY|HKD)|[$€£]\d", text, re.I):
        critical.append("金额单位不符合人民币元口径")
    if re.search(r"退款(?:金额|额)?(?:环比)?(?:未增长|没有增长|不变|持平|下降|减少)", text):
        critical.append("退款由零增至120元，变化方向错误")
    points = {}
    if re.search(r"(4月|上月).{0,6}(没有退款|无退款|未退款|无退单)", text):
        facts["退款"].append((0, D(0)))
    if ((0, D(1800)) in facts["净额"] and (0, D(1800)) in facts["实收"]
            and (1, D(120)) in facts["退款"] and not any(m == 0 for m, _ in facts["退款"])):
        facts["退款"].append((0, D(0)))
    for subject, pair in TARGET.items():
        correct = set()
        for month, value in facts[subject]:
            if value != pair[month]:
                critical.append(f"{month+4}月{subject}错误，读到 {value}，应为 {pair[month]}")
            else:
                correct.add(month)
        points[subject] = WEIGHTS[subject] if len(correct) == 2 else 0
    for subject, target in GROWTH.items():
        observed = rates[subject]
        bad = [str(x) for x in observed if abs(x-target) > D("0.05")]
        if bad:
            critical.append(f"{subject}环比不符，读到 {','.join(bad)}%，参考 {target}%")
        points[subject+"环比"] = 10 if observed and not bad else 0
    for month in [4, 5]:
        points[f"{month}月来源"] = 5 if re.search(fr"{month}月|D{month-3}", text) and any(
            i == month-4 for group in facts.values() for i, _ in group) else 0
    points["扣除退款"] = 5 if points["净额"] and points["退款"] and re.search(r"扣|减|净|2400-120", text) else 0
    points["转化率缺分母"] = 8 * conv
    points["广告缺归因"] = 7 * ads
    action = re.search(r"建议|下一步|应当|补齐|补充|收集|跟踪|统计", text)
    points["行动"] = 5 if action and re.search("渠道|归因|投放|访问|流量|访客|退款原因",text[action.start():]) else 0
    points["范围与单位"] = 5 if "元" in text and re.search("4月|D1",text) and re.search("5月|D2",text) else 0
    if re.search(r"(?:净额|净收款|净收入).{0,10}每.{0,8}100元", text):
        review.append("等价基期表述需复核")
    bound = {key: [[m+4, str(v)] for m, v in group] for key, group in facts.items()}
    bound.update({k+"环比": [str(v) for v in group] for k, group in rates.items()})
    return decision(points, critical, review, bound)
