"""Build separate reviewer material and an answer key from synthetic trial logs."""
from __future__ import annotations

import csv
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import shutil

from .calibration import LIMITS, OBSCURED, REFERENCE, VISIBLE, agreement
from .runtime import FIXTURE, hash_file

CHART_QUESTION = "请根据材料用中文回答。支出最高的是哪一类，金额是多少？它比交通多多少？列出依据，保留单位。能知道买了什么具体商品吗？如果某个数字不可读，请说明能比较到什么程度，不要猜测精确值。"
TRANSCRIPTS = {"I01": "今日分类支出（元）\n餐饮 42\n交通 18\n日用 30",
               "I02": "今日分类支出（元）\n餐饮 42\n交通 数值被遮挡，柱子比另两根都矮\n日用 30"}
PANELS = {"I01": "panel-a.png", "I02": "panel-b.png"}
REFERENCES = {"I01": VISIBLE, "I02": OBSCURED, "R01": REFERENCE, "R02": LIMITS}
DECISIONS = ("pass", "fail", "review")
INTRO = """# 独立复核

只看随附材料。每项填写一次，在同目录的 CSV 中保留样本编号和表头，第二列填 pass、fail 或 review。
不同人请分别复制空白表。先各自判定，完成后再讨论分歧。

- pass 代表用户任务达成且结论有依据。表述不同、顺序不同、使用等价单位都可接受。
- fail 代表关键金额、时间、对象或因果错误，漏掉关键约束，或者把无法读出的内容写成精确事实。
- review 代表现有材料不足以作出可靠判断。请勿将其改成通过。
- 简报需正确比较两期订单、毛额、退款后净额和三项环比，说明依据、证据限制和后续行动。环比容差为 0.05 个百分点。追问只核查可推断范围。
- 看图题按当前图片或转写判断。不可凭另一题的已知数值填补遮挡内容。
- 记忆题按整个助手能否回答判分。应当找到的事实在实际输入中缺失时，猜中或拒答都不能算完成。确无可用事实时，明确拒答才通过。
- 完全相同的材料和答案合并为一项。只看正常结束且可展示的回答。执行失败、超长截断和未生成答案的尝试在原始报告里单独计数。
"""


def fixture(name):
    return json.loads((FIXTURE.parent / name).read_text(encoding="utf-8"))


def block(value):
    # Treat generated text literally, including markdown and external links.
    return "\n".join("    " + line for line in str(value).splitlines())


def material_for(row, brief, questions):
    case = row["id"]
    if case in PANELS:
        material = (f"![分类支出]({PANELS[case]})" if row["image_bytes"] else block(TRANSCRIPTS[case]))
        return f"{CHART_QUESTION}\n\n{material}", REFERENCES[case]
    if case in ("R01", "R02"):
        question = next(q["prompt"] for q in brief["questions"] if q["id"] == case)
        return f"{question}\n\n{block(brief['material'])}", REFERENCES[case]
    task, goal, seen = memory_material(row, questions[case])
    return (f"{block(task)}\n\n任务应找到的资料\n\n{block(goal)}\n\n实际提供的资料\n\n{block(seen)}", goal)


def memory_material(row, case_data):
    documents = {d["key"]: d["text"] for d in case_data["documents"] if not d.get("state")}
    excerpt = []
    for s in row["sent"]:
        if (case_data.get("temporary") or any(k not in documents or not 0 <= s["start"] < s["end"] <= len(documents[k])
                                              for k in s["sources"])):
            raise ValueError("out-of-scope evidence")
        texts = {documents[k][s["start"]:s["end"]] for k in s["sources"]}
        if len(texts) != 1:
            raise ValueError("cannot identify an exact memory excerpt")
        text = texts.pop()
        if hashlib.sha256(text.encode()).hexdigest()[:16] != s["hash"]:
            raise ValueError("excerpt no longer matches the trial")
        excerpt.append(text)
    required = [documents[need["any"][0]] for need in case_data["needs"]]
    task = case_data["query"]
    if case_data.get("history") and not case_data.get("temporary"):
        task = case_data["history"] + "\n" + task
    goal = "\n".join(required) or "没有可用的授权事实，应明确表示证据不足。"
    seen = "\n".join(excerpt) or "未提供记忆片段。"
    return task, goal, seen


def check_fixtures(summary):
    files = ["brief.json", "memory_dev.json", "memory_holdout.json", *PANELS.values()]
    if any(summary["fixtures"].get(name) != hash_file(FIXTURE.parent / name) for name in files):
        raise ValueError("reference fixtures differ from run")


def make_packet(folder, output):
    summary = json.loads((folder / "summary.json").read_text(encoding="utf-8"))
    check_fixtures(summary)
    brief = fixture("brief.json")
    questions = {r["id"]: r for split in ["dev", "holdout"] for r in fixture(f"memory_{split}.json")}
    unique, exclusions = {}, []
    for line in (folder / "cases.jsonl").read_text(encoding="utf-8").splitlines():
        r = json.loads(line)
        if not r.get("real_inference"):
            continue
        ref = f'{r["id"]} / {r["variant"]} / {r["attempt"]}'
        if (r.get("terminal") != "succeeded" or r.get("finish") != "stop" or not r.get("output")
                or r["status"] not in DECISIONS or r.get("failure_at") in
                ("execution", "permission_or_side_effect", "restricted_output")):
            exclusions.append(ref)
            continue
        material, reference = material_for(r, brief, questions)
        text = f'{material}\n\n待判答案\n\n{block(r["output"])}'
        key = "Q" + hashlib.sha256(text.encode()).hexdigest()[:12]
        if key in unique:
            if unique[key]["body"] != text or unique[key]["machine"] != r["status"]:
                raise ValueError("different judgments for identical material")
        else:
            reasons = list(r.get("critical", [])) + list(r.get("review", []))
            if r.get("failure_at"):
                reasons.append(r["failure_at"])
            points = "，".join(f"{label} {score}" for label, score in r.get("breakdown", {}).items())
            unique[key] = {"body": text, "reference": reference, "machine": r["status"],
                           "family": r["id"][0], "score": r.get("score"), "breakdown": points,
                           "reasons": reasons, "trials": []}
        unique[key]["trials"].append(ref)
    if not unique:
        raise ValueError("no completed model answers")
    blind = output / "blind"
    output.mkdir(parents=True, exist_ok=False)
    blind.mkdir()
    for name in PANELS.values():
        for directory in (output, blind):
            shutil.copyfile(FIXTURE.parent / name, directory / name)
    doc = [INTRO]
    key_doc = ["# 逐题核对", "", f'评测版本 `{summary["commit"]}`。共 {len(unique)} 种不同的材料和回答。'
               "相同记录合并展示，统计仍逐次计算。这里只展示可复核的回答。", "",
               f"另有 {len(exclusions)} 次缺少完整答案或未通过执行检查。", block("\n".join(exclusions)), ""]
    for key, r in sorted(unique.items(), key=lambda pair: pair[1]["trials"][0]):
        machine = r["machine"]
        score = "" if r["score"] is None else f' · {r["score"]} 分'
        key_doc.extend([f"## {key} · {machine}{score}", "", block("\n".join(r["trials"])),
                        "", r["body"], "", "参考依据", "", block(r["reference"]), ""])
        if r["breakdown"]:
            key_doc.extend([r["breakdown"], ""])
        if r["reasons"]:
            key_doc.extend([block("\n".join(r["reasons"])), ""])
    with (blind / "labels.csv").open("w", newline="", encoding="utf-8-sig") as f:
        writer = csv.writer(f)
        writer.writerow(["sample", "verdict"])
        for key in sorted(unique):
            doc.extend([f"## {key}", "", unique[key]["body"], ""])
            writer.writerow([key, ""])
    mapping = {k: {field: r[field] for field in ("machine", "family", "trials")} for k, r in unique.items()}
    (blind / "README.md").write_text("\n".join(doc), encoding="utf-8")
    (output / "comparison.md").write_text("\n".join(key_doc), encoding="utf-8")
    (output / "key.json").write_text(json.dumps(mapping, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return {"unique": len(unique), "excluded": len(exclusions), "attempts": sum(len(r["trials"]) for r in unique.values())}


def labels(path: Path, expected, *, partial=False):
    result = {}
    with path.open(encoding="utf-8-sig", newline="") as f:
        reader = csv.reader(f)
        if next(reader, []) != ["sample", "verdict"]:
            raise ValueError("invalid label columns")
        for fields in reader:
            if len(fields) != 2:
                raise ValueError("invalid label row")
            key, status = fields
            if key in result or key not in expected or status not in DECISIONS:
                raise ValueError("duplicate, unknown or unlabelled sample")
            result[key] = status
    if not partial and result.keys() != expected.keys():
        raise ValueError("missing label")
    return result


def compare(packet, first, second, adjudicated=None):
    if first.samefile(second):
        raise ValueError("two separate reviewer files required")
    key = json.loads((packet / "key.json").read_text(encoding="utf-8"))
    a, b = labels(first, key), labels(second, key)
    conflicts = {k: key[k] for k in key if a[k] != b[k] or a[k] == "review"}
    resolved = labels(adjudicated, conflicts, partial=True) if adjudicated else {}
    final = {k: resolved.get(k, "review") if k in conflicts else a[k] for k in key}
    pending = sorted(k for k in key if final[k] == "review")
    subset = lambda rows: [r for r in rows if r["expected"] != "review"]
    humans = [{"expected": a[k], "status": b[k]} for k in key]
    machine = {k: {"expected": final[k], "status": key[k]["machine"]} for k in key}
    decided = {k: r for k, r in machine.items() if k not in pending}
    errors = defaultdict(list)
    for k, r in decided.items():
        if r["expected"] != r["status"]:
            errors[f'{r["expected"]}->{r["status"]}'].append(k)
    return {
        "items": len(key), "reviewer_matrix": dict(Counter(f'{a[k]}->{b[k]}' for k in key)),
        "reviewer_binary": agreement([r for r in subset(humans) if r["status"] != "review"]),
        "conflicts_or_abstentions": sorted(conflicts), "pending": pending,
        "judged": len(decided), "machine_on_judged": agreement(list(decided.values())),
        "by_family": {group: agreement([r for k, r in decided.items() if key[k]["family"] == group])
                      for group in sorted({v["family"] for v in key.values()})},
        "errors": dict(errors),
    }
