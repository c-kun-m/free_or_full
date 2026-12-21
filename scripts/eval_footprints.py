#!/usr/bin/env python3
"""Score complete iOS footprint runs from local XCTest logs, emitting aggregates only."""
import argparse
import json
import math
from pathlib import Path
import re
from statistics import mean

PERF = {
    "SQLite": "重新读取数据库", "warm": "复用快照", "filter": "按城市和到访状态筛选",
    "search": "搜索地点", "markers": "生成地图标记", "notes": "搜索笔记", "month": "按月汇总到访",
    "stage+preview": "视频准备与预览", "files+SQL": "文件和数据库提交",
}
STEPS = (
    "confirmed Hangzhou exactly once and resolved public landmark",
    "opt-in reached matching bookmark and no repeat on relaunch",
    "revisit suppressed and next city held for review",
    "history lookup and city detail after location denial",
    "calendar summary opened exact period, excluded wishes, stepped back and restored all",
    "note-only phrase reached stored place without location or account",
    "retained note after location denial, manual pin and cancellation",
)
NUMBER = r"([0-9]+(?:\.[0-9]+)?)"
STORAGE = "Verified saved position, note ownership, photo, four-second movie and both previews"
DONE = "iOS footprints verified long press, mixed Photos import, relaunch and playback controls"


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def only(pattern, text, name):
    found = re.findall(pattern, text, re.MULTILINE)
    require(len(found) == 1, f"Expected one measurement for {name}")
    return found[0]


def checked(log):
    # Logs can also contain harmless OS diagnostics. Fail on actual test
    # failures, including a concatenation of a failed run and a successful one.
    require(not re.search(r"^\*\* .*FAILED \*\*|^Test (?:Suite|Case) .* failed\b|"
                          r"^\s*Executed \d+ tests?, with [1-9]", log, re.MULTILINE),
            "Failed test or mixed runs")


def native_metrics(log):
    checked(log)
    require(log.splitlines().count("** TEST SUCCEEDED **") == 1, "Missing full native test result")
    runs = re.findall(r"^Test Suite 'All tests' passed .*\n\s*Executed (\d+) tests, with 0 failures", log, re.MULTILINE)
    require(len(runs) == 2 and all(int(n) > 0 for n in runs), "Expected unit and UI suites")
    bad, injected, good, controls = map(int, only(
        r"^TRAIL_JUDGE acceptedBad=(\d+)/(\d+) rejectedGood=(\d+)/(\d+)$", log, "advice rubric"))
    require(bad == good == 0 and injected >= 11 and controls >= 2, "Advice rubric missed a control")
    cold, visible = only(r"^TRAIL_BENCH 1000 spots \+ 3000 visits, seed=[0-9.]+s cold=" +
                         NUMBER + r" ms visible=(\d+)$", log, "collection size")
    require(0 < int(visible) <= 125 and math.isfinite(float(cold)), "Invalid map summary")
    metrics = {}
    for name in PERF:
        video = name in ("stage+preview", "files+SQL")
        pattern = ("^TRAIL_IMPORT " if video else "^TRAIL_BENCH ") + re.escape(name)
        if video:
            pattern += r" 1920x1080 H\.264 bytes=([1-9]\d*)"
        fields = only(pattern + r" n=(\d+) P50=" + NUMBER + " P95=" + NUMBER +
                      " max=" + NUMBER + r" ms$", log, name)
        n, median, p95, peak = fields[-4:]
        require(int(n) >= (20 if video else 100) and
                0 <= float(median) <= float(p95) <= float(peak) < math.inf, "Invalid distribution for " + name)
        metrics[name] = dict(n=int(n), p50=float(median), p95=float(p95), maximum=float(peak))
        if video:
            metrics[name]["bytes"] = int(fields[0])
    require(metrics["stage+preview"]["bytes"] == metrics["files+SQL"]["bytes"],
            "Video metrics were not captured with the same file size")
    return dict(suites=list(map(int, runs)), invalid_controls=injected, valid_controls=controls,
                cold_ms=float(cold), visible=int(visible), times_ms=metrics)


def profile(log, journey):
    checked(log)
    lines = [entry.strip() for entry in log.splitlines()]
    expected = 2 if journey else 1
    for token in ("** TEST EXECUTE SUCCEEDED **", STORAGE):
        require(lines.count(token) == expected, "Incomplete or mixed simulator runs")
    require(lines.count(DONE) == 1, "Missing simulator storage verification")
    if journey:
        require(lines.count("Revocation cleared only pending location evidence after restart") == 1,
                "Missing location withdrawal check")
        for step in STEPS:
            require(lines.count("TRIP_UI " + step) == 1, "Missing flow check for " + step)
    raw = {}
    for metric, prefix in [("peak", "Memory Peak Physical"), ("absolute", "Absolute Memory Physical")]:
        record = only(r"measured \[" + prefix + r"(?: \([^\]]+\))?, kB\].*?values: \[([^\]]+)\]",
                      log, prefix)
        require(re.fullmatch(r"[0-9., ]+", record), "Unexpected memory units")
        values = [float(v) for v in record.split(",")]
        require(len(values) in (20, 80) and all(0 < v < math.inf for v in values), "Truncated memory series")
        raw[metric] = values
    current = raw["absolute"]
    require(len(raw["peak"]) == len(current) and max(raw["peak"]) >= max(current), "Inconsistent physical memory")
    times = re.findall(r"^TRIP_UI map-controls=" + NUMBER + r"s$", log, re.MULTILINE)
    require(len(times) >= 2, "Missing map open timings")
    media = only(r"^TRIP_UI photo-movie=" + NUMBER + r"s$", log, "mixed media")
    require(all(0 < float(t) < math.inf for t in [*times, media]), "Invalid UI timings")
    return dict(iterations=len(current), peak_mb=round(max(raw["peak"]) / 1000, 3),
                last_vs_first_5_mb=round((mean(current[-5:]) - mean(current[:5])) / 1000, 3),
                last_vs_previous_5_mb=round((mean(current[-5:]) - mean(current[-10:-5])) / 1000, 3),
                first_controls_s=float(times[0]), second_controls_s=float(times[1]), media_ui_s=float(media))


def summarize(native, journey, extended=None):
    first = native_metrics(native)
    data = dict(native=first, journey=profile(journey, True), simulator=True)
    if extended is not None:
        data["extended"] = profile(extended, False)
        require(data["extended"]["iterations"] == 80, "Expected an extended 80-open run")
    data["under_100_ms"] = all(first["times_ms"][k]["p95"] < 100
                               for k in ("SQLite", "warm", "filter", "search", "markers", "notes", "month"))
    return data


def report(data):
    first, run = data["native"], data["journey"]
    result = "达到" if data["under_100_ms"] else "未达到"
    lines = ["# 足迹与主动建议回归结果", "",
             f"两组 XCTest 分别通过 {first['suites'][0]} 和 {first['suites'][1]} 项。"
             f"建议评分器拦住了 {first['invalid_controls']} 个错误样例，接受了 {first['valid_controls']} 个正确样例。",
             "", "已检查杭州、宁波两个模拟地点、到访去重、收藏提醒、图文视频、撤回权限、"
             "查到访、按月回顾和切换年份、按笔记找店以及取消时保留备注。", "",
             f"1,000 个地点、3,000 条记录。首次读取 {first['cold_ms']:.3f} 毫秒。七项本机查询与标记计算"
             f"{result} P95 小于 100 毫秒的目标。", "",
             "| 项目 | 次数 | P50 毫秒 | P95 毫秒 | 最大毫秒 |", "|---|---:|---:|---:|---:|"]
    for key, label in PERF.items():
        item = first["times_ms"][key]
        lines.append(f"| {label} | {item['n']} | {item['p50']:.3f} | {item['p95']:.3f} | {item['maximum']:.3f} |")
    lines.extend(["", f"视频为 1920×1080 H.264，{first['times_ms']['files+SQL']['bytes']:,} 字节。"
                  "查询计时不含输入等待、地图瓦片下载与屏幕绘制。", "",
                  f"界面脚本首次等到地图控件耗时 {run['first_controls_s']:.3f} 秒，"
                  f"重开耗时 {run['second_controls_s']:.3f} 秒，选取照片和视频耗时 {run['media_ui_s']:.3f} 秒。"
                  "这些值包含脚本操作和等待。", "",
                  "| 打开详情次数 | 峰值 MB | 末五次与前五次均值差 MB | 末五次与上一组均值差 MB |",
                  "|---:|---:|---:|---:|"])
    for key in ("journey", "extended"):
        if key in data:
            r = data[key]
            lines.append(f"| {r['iterations']} | {r['peak_mb']:.3f} | {r['last_vs_first_5_mb']:+.3f} "
                         f"| {r['last_vs_previous_5_mb']:+.3f} |")
    lines.extend(["", "内存按十进制 MB 计算，差值来自每轮的绝对物理内存。"
                  "模拟器样本只能提示变化趋势，无法证明没有泄漏或推算真机耗电。"])
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--native", type=Path, required=True, help="Full check-ios.sh output")
    parser.add_argument("--journey", type=Path, required=True, help="--journey --advice --profile output")
    parser.add_argument("--extended", type=Path, help="Independent --profile 80 output")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.output.exists():
        parser.error("Choose an unused output folder")
    def read(path):
        return path.read_text(encoding="utf-8", errors="replace")
    try:
        result = summarize(read(args.native), read(args.journey), read(args.extended) if args.extended else None)
    except (OSError, ValueError) as exc:
        parser.error(str(exc))
    args.output.mkdir(parents=True)
    (args.output / "summary.json").write_text(json.dumps(result, allow_nan=False, indent=2) + "\n", encoding="utf-8")
    (args.output / "report.md").write_text(report(result), encoding="utf-8")
    return 0 if result["under_100_ms"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
