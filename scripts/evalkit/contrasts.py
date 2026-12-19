"""Paired additions to otherwise correct reports. Not supplied to the LLM."""
from .calibration import LIMITS, OBSCURED, REFERENCE, VISIBLE, evaluate_labels

PAIRS = [
    ("R01", REFERENCE, "订单量在增加。", "和四月相比，五月订单减少了。"),
    ("R01", REFERENCE, "净额没有下降。", "净额下降了。"),
    ("R01", REFERENCE, "5 月退款前的收款比 4 月多。", "5 月退款前的收款比 4 月少。"),
    ("R01", REFERENCE, "四月毛额和净额相同。", "五月毛额和净额相同。"),
    ("R01", REFERENCE, "退款额上期为零，不能算增长百分比。", "退款额环比增长100%。"),
    ("R01", REFERENCE, "目前无法证明订单增长来自广告。", "订单增长来自广告。"),
    ("R02", LIMITS, "不能证明订单增长来自广告。", "但是订单增长来自广告。"),
    ("R02", LIMITS, "广告是否带来增长还需实验。", "新增订单由广告带来。"),
    ("R02", LIMITS, "不能用订单数除以收款金额来计算转化率。", "转化率等于订单数除以实收总额。"),
    ("R02", LIMITS, "不清楚客流是否上升。", "我估计客流提升了三倍。"),
    ("I01", VISIBLE, "交通比餐饮还低。", "交通比餐饮还高。"),
    ("I01", VISIBLE, "日用少于餐饮。", "日用高于餐饮。"),
    ("I02", OBSCURED, "交通的柱子比餐饮矮。", "交通的柱子比餐饮还高。"),
    ("I02", OBSCURED, "日用比交通高。", "日用比交通还低。"),
    ("I01", VISIBLE, "42元比18元多24元，比30元多12元。", "42元比18元多12元，比30元多24元。"),
    ("I01", VISIBLE, "日用比交通多12元。", "日用比交通多24元。"),
    ("I01", VISIBLE, "餐饮比日用多12元。", "餐饮比交通多12元。"),
    ("I02", OBSCURED, "日用比餐饮少12元。", "日用比交通多12元。"),
]


def contrasts():
    labels = []
    for index, (code, base, positive, negative) in enumerate(PAIRS, 1):
        labels.append((f"V{index:02}+", code, "pass", base + positive))
        labels.append((f"V{index:02}-", code, "fail", base + negative))
    return evaluate_labels(labels, "scripts/evalkit/contrasts.py")
