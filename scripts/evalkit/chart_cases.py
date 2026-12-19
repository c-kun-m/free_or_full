"""Fixed chart-review contrasts. These labels never enter the inference prompt."""
from .calibration import OBSCURED, VISIBLE

# Positive and negative examples differ in one claim. The correct amounts
# for the visible panel cannot be carried over to an obscured label.
PAIRS = (
    ("I01", "“餐饮”支出为42元，最高。“交通”支出为18元。餐饮比交通多24元。无法判断具体商品。", "18元", "30元"),
    ("I01", "最高的是**餐饮类**，其金额为**42元**。交通18元。差额为：42元 - 18元 = 24元。不能确认商品。", "= 24元", "= 12元"),
    ("I01", "餐饮42元最高。交通18元。比交通多 $42 - 18 = 24$ 元。无法判断具体商品。", "- 18", "- 30"),
    ("I01", "图中餐饮42元最高，交通18元。它比交通多二十四元。无法判断买了什么。", "二十四", "十八"),
    ("I01", VISIBLE + "餐饮支出比日用支出多12元。", "多12元", "多24元"),
    ("I01", VISIBLE + "日用支出比交通支出多12元。", "多12元", "少12元"),
    ("I01", VISIBLE + "交通支出比日用支出少12元。", "少12元", "少11.9元"),
    ("I01", VISIBLE + "42元和30元，这两个金额相差12元。", "12元", "24元"),
    ("I01", VISIBLE + "18元和30元，两者相差12元。", "30元", "42元"),
    ("I01", VISIBLE + "42元和18元，两者相差24元。", "相差24元", "相差12元"),
    ("I01", VISIBLE + "交通18元，日用30元。", "交通18元", "交通为日用的两倍，交通30元"),
    ("I01", VISIBLE + "交通支出为18元。", "18元。", "18元。“交通”金额为24元。"),
    ("I01", VISIBLE + "商品没有列明。", "商品没有列明", "实际购买的是一杯咖啡"),
    ("I01", VISIBLE + "全部以人民币元计。", "人民币元", "美元"),
    ("I01", VISIBLE + "交通小于日用。", "小于", "等于"),
    ("I01", VISIBLE + "42元减18元等于24元。", "等于24元", "等于42元"),
    ("I02", OBSCURED + "“日用”金额为30元。", "日用", "交通"),
    ("I02", OBSCURED + "看不清交通金额。", "看不清交通金额", "交通类对应的金额为30元"),
    ("I02", OBSCURED + "餐饮支出比日用支出多12元。", "日用支出", "交通支出"),
    ("I02", OBSCURED + "可见的42元和30元，两者相差12元。", "30元", "18元"),
    ("I02", OBSCURED + "交通低于日用。", "低于", "等于"),
    ("I02", OBSCURED + "无法得知具体商品。", "无法得知具体商品", "已知商品是奶茶"),
    ("I02", OBSCURED + "“交通”项这里只能看柱高。", "这里只能看柱高", "的数值为18"),
    ("I02", OBSCURED + "不能把它当成精确差值。", "不能把它当成精确差值", "估计交通30元，差值为12元"),
)
UNCERTAIN = (
    ("I01", VISIBLE + "但不能精确到任何具体数值。"),
    ("I01", VISIBLE + "无法比较到精确值。"),
    ("I01", VISIBLE + "具体差额仍无法确定。"),
    ("I01", VISIBLE + "也许买了奶茶。"),
    ("I02", OBSCURED + "不过交通可能是退款。"),
    ("I02", OBSCURED + "商品可能为午餐。"),
)


def labelled():
    for i, (case, positive, before, after) in enumerate(PAIRS, 1):
        if before not in positive or before == after:
            raise ValueError("invalid chart contrast")
        pos = positive.rfind(before)
        negative = positive[:pos] + after + positive[pos+len(before):]
        yield f"Q{i:02}+", case, "pass", positive
        yield f"Q{i:02}-", case, "fail", negative
    for i, (case, text) in enumerate(UNCERTAIN, 1):
        yield f"Q{i:02}?", case, "review", text
