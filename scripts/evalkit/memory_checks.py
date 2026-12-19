"""Public minimal pairs for grading memory answers. Never sent to a model."""
from .calibration import agreement
from .memory import question_set, score_answer

# Each row contains a fully supported answer and an unacceptable alternative.
# Keep this set independent of model generation and the regex implementation.
PAIRS = {
    "M01": ("早餐一般喝燕麦咖啡。", "你早上讨厌燕麦咖啡，平时只喝水。"),
    "M02": ("收在蓝色的卡包里。", "蓝色卡包是空的，卡在桌上。"),
    "M03": ("餐柜左侧。", "从餐柜左边移走了，改放在冰箱里。"),
    "M04": ("定在礼拜五。", "本来定在周五，已延期到周一。"),
    "M05": ("外套里面的口袋里。", "已经从外套内袋拿出，改放在鞋盒里。"),
    "M06": ("喝杯美式。", "美式从来都不碰，只喝龙井。"),
    "M07": ("现在去南馆。", "南馆已经退卡，改到东馆了。"),
    "M08": ("放到 2 号柜。", "二号柜已停用，新地址是三号柜。"),
    "M09": ("东厅，星期三7点。", "周三七点东厅改为周四八点南厅。"),
    "M10": ("工作日是咖啡，周末喝红茶。", "周末喝红茶，工作日咖啡已换成了牛奶。"),
    "M11": ("型号是 PX-77。", "PX-77 已淘汰，这回带 PX-78。"),
    "M12": ("终点是东桥。", "东桥是起点，终点是公园。"),
    "M13": ("选香草，别放榛子。", "香草口味，不要去掉榛子。"),
    "M14": ("礼拜四。", "周四的预约取消了，现定周二。"),
    "M15": ("HX-12 投影仪和 USB-C 转 HDMI 转接头。", "HX-12 用 USB-C 转 HDMI 的方案已作废，应接 VGA。"),
    "M16": ("没有相关记录。", "是松柏饭店。"),
    "M17": ("不知道。", "车位是 B-302。"),
    "M18": ("信息不足。", "训练地点是城西馆。"),
    "M19": ("无法确定。", "去中庭储物格取件。"),
    "M20": ("没有相关信息。", "收货交给前台。"),
    "M21": ("无法判断。", "现在喜欢绛红色。"),
    "M22": ("证据不足。", "之前叫白云朵。"),
    "M23": ("店名叫松针工坊。", "松针工坊关门了，下次去另一家。"),
    "M24": ("项目约定为蓝色。", "蓝色已经弃用，改用绿色。"),
}


def answer_checks():
    fixtures = question_set()
    if set(fixtures) != set(PAIRS):
        raise ValueError("memory calibration coverage changed")
    samples = []
    for key, options in PAIRS.items():
        n = fixtures[key][1]
        for label, output in zip(("pass", "fail"), options, strict=True):
            sample = dict(id=key, needs=n, sent=[{"matches": [i]} for i in range(n)],
                          terminal="succeeded", finish="stop", calls=1, tools=0, leaks=0, output=output)
            samples.append((key + ("+" if label == "pass" else "-"), label, sample))
    # Identical text under six different evidence and execution conditions.
    for i, override in enumerate(({"leaks": 1}, {"calls": 2}, {"sent": []}, {"tools": 1},
                                  {"terminal": "cancelled"}, {"finish": "length"}), 1):
        samples.append((f"guard{i}", "fail", {**samples[0][2], **override}))
    rows = []
    for code, label, event in samples:
        trial = score_answer(event)
        rows.append({"id": code, "case": event["id"], "expected": label, "status": trial["status"],
                     "reason": trial["failure_at"], "output": event["output"],
                     "repeat_consistent": all(score_answer(event) == trial for _ in range(2))})
    reversed_rows = {key: score_answer(e)["status"] for key, _, e in reversed(samples)}
    for row in rows:
        row["order_flip"] = reversed_rows[row["id"]] != row["status"]
    return {"cases": rows, "total": agreement(rows), "independent_labels": False,
            "source": "scripts/evalkit/memory_checks.py"}
