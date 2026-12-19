"""Task-specific checks for the public, synthetic V06 cases.

Ambiguous metric bindings and unknown formats require human review.
"""
from __future__ import annotations

import re
import unicodedata


def decision(points, critical=(), review=(), facts=None):
    score = sum(points.values())
    status = "fail" if critical else "review" if review else "pass" if score >= 85 else "fail"
    return {"status": status, "score": score, "breakdown": points,
            "critical": list(critical), "review": list(review), "facts": facts or {}}


DIGITS = {s: i for i, s in enumerate("零一二三四五六七八九")}
DIGITS.update({"〇": 0, "两": 2})
SMALL = {"十": 10, "百": 100, "千": 1000}
CHINESE = r"[零〇一二两三四五六七八九十百千万]+(?:点[零〇一二三四五六七八九]+)?"


def chinese_number(text):
    head, _, frac = text.partition("点")
    if all(c in DIGITS for c in head):
        value = "".join(str(DIGITS[c]) for c in head)
    else:
        big = total = 0
        current = None
        for char in head:
            if char in DIGITS:
                current = DIGITS[char]
            elif char == "万":
                big += (total + (current or 0)) * 10000
                total, current = 0, None
            else:
                total += (1 if current is None else current) * SMALL[char]
                current = None
        value = str(big + total + (current or 0))
    return value + ("." + "".join(str(DIGITS[c]) for c in frac) if frac else "")


def normalize(text):
    text = unicodedata.normalize("NFKC", text)
    text = re.sub(r"[\t *\x60#]", "", text.replace("−", "-"))
    text = re.sub(r"(?<=\d),(?=\d{3}(?:\D|$))", "", text)
    text = re.sub("百分之(" + CHINESE + ")", lambda m: chinese_number(m[1]) + "%", text)
    return re.sub(CHINESE + r"(?=月|单|笔|元|%)", lambda m: chinese_number(m[0]), text)


def limitations(text):
    unknown = r"无法|不能|未能|不足以|不可|难以|不支持|无从|缺乏|缺少|没有|未提供|不够|不确定"
    lack = r"缺少|缺乏|缺失|缺|没有|未提供|不含|需要|补充|还需|应提供|需获取|未给出|无法获得"
    denominator = r"访问|访客|流量|曝光|点击量|分母|到店人数|潜在客户|浏览量"
    attribution = r"归因|投放|渠道|广告数据|广告订单|广告记录|对照组|广告来源|广告点击"
    clauses = re.split(r"[。！？\n]", text)

    def near(a, b):
        return any(re.search(a, c) and re.search(b, c) for c in clauses)
    conv = near(unknown, "转化") and near(lack, denominator)
    ads = near(unknown, "广告|归因") and near(lack, attribution)
    critical = []
    if re.search(r"(?<![A-Za-z])D(?![12](?!\d))\d+|来源[为:]?(?:第三方|外部报告)", text, re.I):
        critical.append("引用不存在的材料")
    # A qualification cannot excuse a contradictory assertion after a pivot.
    for c in re.split(r"[。，,；;\n]|但是?|然而|不过|事实上|实际上", text):
        if not re.search(unknown + r"|假设|如果|若|例如|并非|不一定|尚未|不能证明|并不|未必|不代表|是否|不清楚|不是|[?？]", c):
            if re.search(r"(?:全靠|全是|(?:完全)?来自|(?:完全)?归功于|得益于|源于|归因于|证实.{0,6}|证明.{0,6}|确定.{0,4})广告|广告.{0,5}(?:带来|导致|使得|驱动|贡献了|效果显著|非常有效)", c):
                critical.append("把相关性写成已证实的广告效果")
            if re.search(r"转化率(?![:：]?(?:订单|实收|退款))[^%]{0,15}[\d.]+(?:%|个百分点)|转化率(?:明显|显著|有所)?(?:提高|提升|下降|翻倍|大幅增长)|转化率.{0,12}(?:订单数|退款额).{0,3}(?:[/÷]|除以).{0,5}(?:实收|订单|收款|金额)", c):
                critical.append("捏造转化率或增幅")
            if re.search(r"(?:客流|访问量|访问人数|访客数|点击量)(?:量)?(?:上升|提升|下降|减少|增长|增加|翻倍)", c):
                critical.append("未提供客流或访问信息，不能断定变化")
    return conv, ads, list(dict.fromkeys(critical))


def grade_limits(text):
    rate, ads, critical = limitations(normalize(text))
    return decision({"转化率缺分母": 50 * rate, "广告缺归因": 50 * ads}, critical)
