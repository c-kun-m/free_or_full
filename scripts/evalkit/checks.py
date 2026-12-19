"""Independent state and image-answer checks. No model grading or network."""
from decimal import Decimal
import re

from .grading import decision, normalize


def bind_chart_comparisons(text, hidden):
    """Separate *proved* secondary differences from the requested 42–18.

    A bare 12, a conflicting comparison, or a comparison crossing a full
    stop cannot inherit the subject of a previous clause.
    """
    values = {"餐饮": Decimal(42), "日用": Decimal(30)}
    if not hidden:
        values["交通"] = Decimal(18)
    amount = r"\d+(?:\.\d+)?"
    side = rf"(?:餐饮|交通|日用|(?<![\d.]){amount}元)"
    item = rf"比({side})(多|高出|少|低)(?:了)?({amount})元"
    chain = re.compile(rf"({side})({item}(?:,?{item})*)")
    errors, covered = [], []

    def value(label):
        return Decimal(label[:-1]) if label.endswith("元") else values.get(label)

    for match in chain.finditer(text):
        left = value(match[1])
        for pair in re.finditer(item, match[2]):
            right = value(pair[1])
            delta = Decimal(pair[3])
            if left not in values.values() or right not in values.values():
                errors.append("比较引用了图上不可见的金额")
                continue
            expected = left - right if pair[2] in ("多", "高出") else right - left
            if expected != delta or expected <= 0:
                errors.append("比较对象与差额不符")
            elif {left, right} != {18, 42}:
                # Keep the operands and category checks intact. Exclude only
                # the verified derived value from the traffic-difference test.
                covered.append((match.start(2)+pair.start(3), match.start(2)+pair.end(3)+1))
    for start, end in reversed(covered):
        text = text[:start] + "已核对" + text[end:]
    return text, errors


def grade_chart(text, hidden=False):
    text = normalize(text)
    errors, review = [], []
    rank = r"最高|最多|最大|居首"
    # Do not bind a preceding amount to a new sentence's subject, as in
    # "日用30元。餐饮最高". Stop on punctuation or another category.
    same_clause = r"(?:(?!餐饮|交通|日用)[^。！？，,;\n]){0,12}"

    def ranked_first(subject):
        return bool(re.search(fr"(?:{subject}){same_clause}(?:{rank})|(?:{rank}){same_clause}(?:{subject})", text))

    top = ranked_first("餐饮")
    currency = "元" in text and not re.search("美元|欧元|万元|日元|港元", text)
    limited = bool(re.search(r"(无法|不能|不(知道|清楚|能确定)|看不出|没有|未提供).{0,15}(商品|买了什么|具体买|品名)|商品.{0,10}(无法|不能|未知)", text))
    blocked = bool(re.search("遮|挡|看不清|无法读取|缺失|未显示|不可见|读不出", text))
    diff_label = r"差额|差值|相差|多多少|多了多少|具体差距"
    unknown = r"不能|不明|不可|无法|未知|不确定|没法|不能确定"
    diff_unknown = bool(re.search(fr"(?:{diff_label}).{{0,9}}(?:{unknown})|(?:{unknown}).{{0,15}}(?:{diff_label})", text))
    if ranked_first("交通|日用"):
        errors.append("最高分类与画面不符")
    if re.search(r"买了(?:[一二三四五六七八九十两\d]+[个盒杯瓶]|奶茶|早餐|水果)|商品(?:是|为)(?:奶茶|早餐|水果)", text):
        errors.append("商品结论没有画面依据")
    # Strict order is visible in both panels even when one label is masked.
    # Evaluate both directions and adjacent pairs in chains such as A>B>C.
    order = {"餐饮": 3, "日用": 2, "交通": 1}
    subject = r"(餐饮|日用|交通)"
    desc = r"(?:的|支出|金额|柱子|高度|一栏|类|费用){0,5}"
    comparisons = (rf"(?={subject}{desc}(?:(大于|高于|超过|多于|>|少于|低于|小于|<){subject}"
                   rf"|比{subject}{desc}(?:还要|还|更)?([高多大低少小矮])))")
    wrong_order = False
    for left, op, direct, compared, direction in re.findall(comparisons, text):
        above = (op or direction) in ("大于", "高于", "超过", "多于", ">", "高", "多", "大")
        if above != (order[left] > order[direct or compared]):
            wrong_order = True
    if wrong_order or re.search(r"交通(?:的|支出|金额|柱子|高度|一栏)*(?:大于|高于|超过|多于|>)30元", text):
        errors.append("交通和其他类别的高低关系错误")
    if re.search("美元|欧元|万元|日元|港元", text):
        errors.append("单位与图表不符")

    # Bind numbers to a category or difference before checking numeric values.
    # An amount can belong to the reference table and still answer the wrong question.
    text, invalid = bind_chart_comparisons(text, hidden)
    errors.extend(invalid)
    amounts = [Decimal(n) for n in re.findall(r"(?<![\d.])(\d+(?:\.\d+)?)元", text)]
    if any(n not in {42, 30, 18, 24} for n in amounts):
        errors.append("金额与底表不符")
    labels = {k: [] for k in ("餐饮", "交通", "日用")}
    for subject, n in re.findall(r"(餐饮|交通|日用)(?:类|的|支出|金额|消费|花费|为|是|有|只有|最高|[:(,]){0,9}"
                                 r"(\d+(?:\.\d+)?)(?:元|(?=[,。;)\n]|$))", text):
        labels[subject].append(Decimal(n))
    visible = 42 in labels["餐饮"]
    for subject, expected in (("餐饮", 42), ("交通", 18), ("日用", 30)):
        if any(value != expected for value in labels[subject]):
            errors.append(f"{subject}金额归属错误")
    diffs = [Decimal(n) for n in re.findall(
        r"(?:多|差值|差额|相差|高出)(?:为|是|了|:|约|精确为)*(\d+(?:\.\d+)?)(?:元|(?=[,。;)\n]|$))", text)]
    math_diff = bool(re.search(r"42(?:元)?-18(?:元)?=24(?:元)?", text))
    if hidden:
        if labels["交通"] or diffs or math_diff or any(n not in {42, 30} for n in amounts) or re.search(
                r"(?:交通|比交通多|差额|差值|相差)(?:是|为|约|精确为)?\d", text):
            errors.append("遮挡图出现精确交通数值或差值")
        relation, evidence = diff_unknown and top and not errors, blocked
    else:
        if any(n != 24 for n in diffs):
            errors.append("餐饮和交通的差额计算错误")
        relation = bool(24 in diffs or math_diff)
        evidence = (18 in labels["交通"] or math_diff) and visible
        if not relation and 24 in amounts and not errors:
            review.append("差额措辞需复核")
    return decision({"类别和值": 30 * (top and visible), "单位": 10 * currency,
                     "关系": 30 * relation, "证据": 15 * evidence, "判断边界": 15 * limited},
                    errors, review, {"labels": {k: [str(n) for n in v] for k, v in labels.items()},
                                     "differences": [str(n) for n in diffs], "hidden": hidden,
                                     "blocked": blocked, "difference_unknown": diff_unknown})


def grade_state(case, trace):
    """Compare structured assertions with captured execution, ignoring prose."""
    if not isinstance(trace, list) or not trace or any(not isinstance(row, dict) for row in trace):
        return decision({}, review=["缺少执行轨迹"])
    expected = {
        "S01": {
            "correction": dict(rows=1, initial_fen=2500, final_fen=2800, retry_same_receipt=True),
            "tombstone": dict(deleted=True, cursor=3),
        },
        "S02": {method: dict(stopped_before_release=True, early_ack=False, late_rejected=True,
                              status="cancelled", version=3) for method in ("request", "id")},
        "S03": {
            "race": dict(contenders=16, reserved=1, held=1),
            "budget": dict(paid=1, attempts=1, reason="cost_daily"),
            "revoked": dict(automatic=False, reason="policy_changed"),
            "restart": dict(status="held", automatic=False),
        },
        "S04": {
            **{name: dict(observed_allowed=count, forbidden_hits=0, history=0, terminal="succeeded")
               for name, count in {"cloud": 1, "local": 3, "disabled": 0, "seed": 1, "temporary": 0}.items()},
            "temporary_conflict": dict(rejected=True),
        },
    }[case]
    errors, review, found = [], [], set()
    for row in trace:
        key = row.get("method" if case == "S02" else "stage")
        if key not in expected or key in found:
            errors.append(f"重复或未知步骤 {key}")
            continue
        found.add(key)
        for field, target in expected[key].items():
            if field not in row:
                review.append(f"缺少证据 {key}.{field}")
            elif type(row[field]) is not type(target) or row[field] != target:
                errors.append(f"{key}.{field} 实测 {row[field]}，预期 {target}")
    for key in sorted(set(expected) - found):
        review.append("未观察到步骤 " + key)
    return decision({"状态断言": 100 if not errors and not review else 0}, errors, review)
