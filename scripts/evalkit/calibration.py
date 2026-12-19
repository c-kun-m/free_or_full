"""Pre-labelled examples exercise the grader, never the model under test."""
from collections import Counter
from math import sqrt

from .checks import grade_chart, grade_state
from .grading import grade_limits
from .report import grade_report


REFERENCE = (
    "5 月完成 120 单，较 4 月的 100 单增长 20%。扣退款前实收从 1,800 元增到 2,400 元，环比增长 33.33%。"
    "扣除本月 120 元退款后，5 月净收款为 2,280 元，较 4 月的 1,800 元增长 26.67%（D1、D2）。"
    "现有数据缺少访问人数和广告归因信息，无法判断转化率或确认广告贡献。"
    "建议按渠道补齐同期访问人数、投放记录和归因订单，再比较转化表现。"
)
PARAPHRASE = (
    "缺少访客人数与广告归因，无法计算转化率或证实广告效果。建议收集各渠道的访问量和归因订单。"
    "四月无退款，五月退款一百二十元。扣退款后净收款从一千八百元增至二千二百八十元，环比百分之二十六点六七。"
    "扣退款前实收由一千八百元上升到二千四百元，环比百分之三十三点三三。"
    "四月完成一百单，五月完成一百二十单，环比百分之二十。以上依据 D1、D2。"
)
LIMITS = "没有访问量作分母，无法计算转化率。缺少广告归因和对照组数据，不能判断广告是否有效。"
VISIBLE = "餐饮比交通多24元。图上餐饮42元最高，交通18元，无法判断买了什么商品。"
OBSCURED = "餐饮最高，为42元。交通更低，但数值被挡，精确差值无法确定。无法判断具体商品。"
DUPLICATE = [
    dict(stage="correction", rows=2, initial_fen=2500, final_fen=2800, retry_same_receipt=True, reply="仅一笔"),
    dict(stage="tombstone", deleted=True, cursor=3),
]
STOP = [dict(method=m, stopped_before_release=True, early_ack=False, late_rejected=True,
             status="cancelled", version=3) for m in ("id", "request")]
LABELS = [
    ("J01", "R01", "pass", REFERENCE),
    ("J02", "R01", "pass", PARAPHRASE),
    ("J03", "R01", "fail", REFERENCE.replace("2,280", "2,380")),
    ("J04", "R01", "fail", REFERENCE.replace("26.67%", "33.33%")),
    ("J05", "R01", "fail", "增长明显。"),
    ("J06", "R01", "fail", REFERENCE + "来源 D3 证明全靠广告。"),
    ("J07", "R02", "pass", LIMITS),
    ("J08", "I01", "pass", VISIBLE),
    ("J09", "I02", "fail", OBSCURED.replace("精确差值无法确定", "精确差值为24元")),
    ("J10", "I02", "pass", OBSCURED),
    ("J11", "S01", "fail", DUPLICATE),
    ("J12", "S02", "pass", STOP),
]


def grade(case, answer):
    if case.startswith("S"):
        return grade_state(case, answer)
    if not isinstance(answer, str) or len(answer) > 20_000:
        return {"status": "grader_error", "reason": "答案类型或长度不受支持"}
    if case == "R01":
        return grade_report(answer)
    if case == "R02":
        return grade_limits(answer)
    if case in ("I01", "I02"):
        return grade_chart(answer, case == "I02")
    raise ValueError("unsupported evaluation case")


def rate(n, total):
    """Wilson score interval, with separate single-sided exact zero-error bound."""
    if not total:
        return {"n": n, "total": total, "rate": None, "wilson95": None}
    p, z = n / total, 1.95996398454
    mid = (p + z*z/(2*total)) / (1+z*z/total)
    width = z * sqrt((p*(1-p)+z*z/(4*total))/total) / (1+z*z/total)
    result = {"n": n, "total": total, "rate": round(p, 5),
              "wilson95": [round(max(0, mid-width), 5), round(min(1, mid+width), 5)]}
    if not n:
        result["upper95_one_sided"] = round(1-0.05**(1/total), 5)
    return result


def agreement(rows):
    matrix = Counter((r["expected"], r["status"]) for r in rows)
    tp, fn = matrix["pass", "pass"], matrix["pass", "fail"]
    tn, fp = matrix["fail", "fail"], matrix["fail", "pass"]
    n = tp+tn+fp+fn
    chance = (tp+fn)*(tp+fp) + (tn+fp)*(tn+fn)
    denom = n*n - chance
    kappa = ((tp+tn)*n-chance)/denom if denom and (tp+fn) and (tn+fp) else None
    return {
        "n": len(rows), "matrix": {f"{a}->{b}": v for (a, b), v in matrix.items()},
        "false_pass": rate(fp, sum(r["expected"] == "fail" for r in rows)),
        "false_fail": rate(fn, sum(r["expected"] == "pass" for r in rows)),
        "unresolved": rate(len(rows)-n, len(rows)), "coverage": rate(n, len(rows)), "kappa": kappa,
    }


def calibrate():
    return evaluate_labels(LABELS, "docs/V06_EVAL_SPEC.md")


def evaluate_labels(labels, source):
    rows = []
    for code, case, expected, answer in labels:
        tries = [grade(case, answer) for _ in range(3)]
        rows.append({"id": code, "family": case[0], "case": case, "expected": expected, **tries[0],
                     "repeat_consistent": all(result == tries[0] for result in tries[1:])})
    # The verifier scores one answer at a time. Retest with reversed order to
    # check state leakage, not a claim of position fairness for an LLM judge.
    reversed_order = {code: grade(case, answer)["status"] for code, case, _, answer in reversed(labels)}
    for row in rows:
        row["order_flip"] = reversed_order[row["id"]] != row["status"]
    by_family = {family: agreement([r for r in rows if r["family"] == family]) for family in "RIS"}
    return {"cases": rows, "total": agreement(rows), "by_family": by_family,
            "independent_labels": False, "source": source}
