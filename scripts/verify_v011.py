#!/usr/bin/env python3
"""Recheck the 0.11 evaluation and optional four original ZIPs offline. No packaged code is executed."""

import argparse
import hashlib
import io
import json
from pathlib import Path
import re
from tempfile import TemporaryDirectory
import zipfile

from eval_deepseek import CheckError
import eval_rag_interrupt
import eval_rag_load
import eval_rag_selection
from simulator_inputs import archive_stamp
import verify_rag
from verify_rag import canonical, load, require
import verify_rag_parts
import verify_rag_release

DATA = verify_rag.DEFAULT.parent
RELEASE = "256c2c0b02f7204327010082b35cce58ad718fcf"
TESTS = "e95020bf5a8c30b2437222e1e31c838d9ff6005b"
SIM = "PhoneAssistant-Simulator-v011.zip"
MAC = "PhoneAssistant-v011-Mac.zip"
WIN = "PhoneAssistant-v011-Windows.zip"
RECORDS = "PhoneAssistant-v011-Validation.zip"
NAMES = (SIM, MAC, WIN, RECORDS)
CASES = ("reboot1", "rebootse", "reboot2", "feature1", "featurese")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def verify_receipts(info):
    require(set(info) == {"schema", "release", "tests", "archives", "receipts"} and
            type(info["schema"]) is int and info["schema"] == 1 and info["release"] == RELEASE
            and info["tests"] == TESTS, "unexpected release or test revision")
    require(set(info["archives"]) == set(NAMES) and set(info["receipts"]) == set(CASES), "incomplete delivery")
    for entry in info["archives"].values():
        require(set(entry) == {"bytes", "sha256"} and type(entry["bytes"]) is int
                and 0 < entry["bytes"] <= 64 << 20 and re.fullmatch("[0-9a-f]{64}", entry["sha256"]),
                "invalid archive reference")
    first = info["receipts"]["reboot1"]
    for key in ("companionSha256", "executableSha256"):
        require(re.fullmatch("[0-9a-f]{64}", first[key]), "invalid program digest")
    require(re.fullmatch("phone-assistant-ios-inputs-v1:[0-9a-f]{64}", first["sourceStamp"]),
            "missing simulator input stamp")
    for name in CASES:
        stages = "launch address fingerprint submit paired "
        models = None
        if name.startswith("feature"):
            stages += "model facts exercised reopened"
            models = dict(imageUploads=2, embeddingBatches=2, memoryAnswers=1, indexBatches=1, indexQueries=3,
                          indexAnswers=1, selectedAnswers=1, invalidEmbeddings=1, lexicalAnswers=1)
        else:
            stages += "partial restored cancelled terminal answered"
        expected = dict(schema=1, stages=stages.split(), platform="iOS Simulator", compact=name.endswith("se"),
                        simulatedModels=models, verifiedOfflineIndex=False, sourceStamp=first["sourceStamp"],
                        archiveSha256=info["archives"][SIM]["sha256"], executableSha256=first["executableSha256"],
                        companionSha256=first["companionSha256"])
        require(canonical(info["receipts"][name]) == canonical(expected), "unexpected UI receipt " + name)
    return first


def pinned_file(path, reference):
    # Check the exact bytes being opened. A locally replaced SHA256SUMS alone cannot change the pins.
    require(path.is_file() and not path.is_symlink() and path.stat().st_size == reference["bytes"],
            "missing or different size " + path.name)
    with path.open("rb") as src:
        data = src.read(reference["bytes"] + 1)
    require(len(data) == reference["bytes"] and sha(data) == reference["sha256"], "different bytes " + path.name)
    return data


def replay_sources(folder, platform, prefix):
    selection = eval_rag_selection.replay(folder / platform / "selection.json", check_frozen=True)
    require(selection["calls"] == 59 and selection["multiSelected"] == 12, "unexpected manual selection")
    raw = load(folder / (prefix + "-fresh") / "receipts.json")["events"]
    reference = {r["id"]: r for r in raw if r.get("variant") == "indexed"}
    models = ("deepseek/deepseek-flash", "deepseek/deepseek-v4-pro")
    require(list(reference) == [f"fresh/Q{i:02d}" for i in range(1, 85)], "missing or reordered source positions")
    normal = [dict(id=q, model=m, refs=row["refs"], route=row["route"])
              for q, row in reference.items() for m in models]
    for variant in ("deepseek", "deepseek-busy" if platform == "mac" else "deepseek-race"):
        trial = load(folder / platform / (variant + ".json"))
        busy = variant.endswith("-busy")
        rows = [dict(row) for row in normal]
        if busy:
            # Preserve the one observed fallback rather than treating a missing answer as a pass.
            row = next(r for r in rows if r["id"] == "fresh/Q12" and r["model"] == models[0])
            require(row["refs"] == [3], "changed pressure-test reference")
            row.update(route="indexed_fallback_empty", refs=[])
        counts = dict(id="totals", attempted=172, automatic=168, selected=2, retry=168, rejected=2, sent=170, external=0)
        expected = dict(schema=1, revision=RELEASE, events=rows, totals=counts, race=variant.endswith("-race"),
                        concurrentSimulator=busy, fallbacks=int(busy), changed=int(busy))
        require(canonical(trial) == canonical(expected), "answer request mismatch " + platform + "/" + variant)


def replay(folder):
    baseline = verify_rag_release.verify(folder / "final", folder / "final-scale",
                                         folder / "apple", folder / "apple-scale")
    require(canonical(baseline) == canonical(load(DATA / "v011-platforms.json")), "platform comparison changed")
    for platform, old, new in (("windows", "final", "winprod"), ("mac", "apple", "applesix")):
        result = verify_rag_release.same_host(folder / old, folder / (old + "-scale"),
                                              folder / new, folder / (new + "-scale"))
        require(canonical(result) == canonical(load(DATA / f"v011-retiming-{platform}.json")),
                "same-host results changed " + platform)
        replay_sources(folder, platform, new)
    for name, records in (("hour-1", 4800), ("hour-2", 4800), ("hour-3", 4800),
                          ("apple-load", 416), ("win-race-load", 640)):
        run = eval_rag_load.replay(folder / name)
        require(run["records"] == run["replays"] == records and run["integrity"] == "ok", "load mismatch " + name)
    for name in ("win-interrupt", "mac-interrupt", "mac-six-interrupt", "win-race-interrupt"):
        result = eval_rag_interrupt.replay(folder / name)
        require(result["matched_followups"] == (24 if "race" in name else 60), "interruption mismatch " + name)


def check_archives(folder, pins, app):
    raw = {name: pinned_file(folder / name, pins[name]) for name in NAMES}
    expected = "".join(pins[name]["sha256"] + "  " + name + "\n" for name in NAMES)
    listing = folder / "SHA256SUMS.txt"
    require(listing.is_file() and not listing.is_symlink() and listing.stat().st_size < 1024
            and listing.read_text(encoding="ascii") == expected, "checksum list changed")
    with zipfile.ZipFile(io.BytesIO(raw[SIM])) as sim:
        require(sim.comment == app["sourceStamp"].encode("ascii") and
                sha(sim.read("PhoneAssistant.app/PhoneAssistant")) == app["executableSha256"], "changed simulator")
    binaries = {}
    for name, platform, binary in ((MAC, "mac", "mac/assistant-darwin-arm64"), (WIN, "windows", "windows/assistant.exe")):
        root = Path(name).stem + "/"
        with zipfile.ZipFile(io.BytesIO(raw[name])) as z:
            require(z.read(root + "REVISION.txt").decode().splitlines() == ["Phone Assistant 0.11.0", RELEASE],
                    "changed desktop revision")
            binaries[platform] = sha(z.read(root + binary))
            if name == MAC:
                require(binaries[platform] == app["companionSha256"] and
                        z.read(root + "simulator/PhoneAssistant-Simulator.zip") == raw[SIM], "different bundled app")
                inputs = {p[len(root):]: z.read(p) for p in z.namelist() if p.startswith(root + "apps/ios/")}
                require(archive_stamp(inputs).decode() == app["sourceStamp"], "simulator sources changed")
    with zipfile.ZipFile(io.BytesIO(raw[RECORDS])) as z, TemporaryDirectory(prefix="pa-review-") as temp:
        # Copy plain JSON only, with at most one alphanumeric subdirectory. Do not unpack test programs.
        records = Path(temp)
        for item in z.infolist():
            if not item.filename.endswith(".json"):
                continue
            require(re.fullmatch(r"(?:[a-z0-9_-]+/)?[a-z0-9_-]+\.json", item.filename), "unexpected record name")
            dest = records / item.filename
            dest.parent.mkdir(exist_ok=True)
            with dest.open("xb") as out:
                out.write(z.read(item))
        for platform, digest in binaries.items():
            for check in ("selection", "page-confirm"):
                require(load(records / platform / (check + ".json"))["binarySha256"] == digest,
                        "test used another desktop program")
        replay(records)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--dist", type=Path, help="Include all four original ZIPs and SHA256SUMS.txt")
    args = p.parse_args()
    try:
        info = load(DATA / "v011-delivery.json")
        app = verify_receipts(info)
        if args.dist is not None:
            check_archives(args.dist, info["archives"], app)
            # verify_rag_release replays the same two repository controls before comparing platforms.
            quality = load(verify_rag.DEFAULT / "summary.json")
            trial = load(verify_rag_parts.FOLDER / "summary.json")
            print("Verified all four ZIPs, retrieval choices, CPU controls, load, retries and offline model requests.")
        else:
            quality = verify_rag.verify(verify_rag.DEFAULT)
            trial = verify_rag_parts.verify()
            print("Verified repository evaluation. No ZIPs checked.")
        print("Verified five simulator receipts. Windows evidence retrieval, 84 fresh questions:")
        for name, result in quality["results"]["local-fresh"]["totals"].items():
            print(f"  {name}: all sources {result['hit']}/{result['positive']}, "
                  f"unanswerable with evidence {result['wrong']}/{result['negative']}")
        missed = [k for k, passed in trial["gates"].items() if not passed]
        print("Separate multi-part experiment, missed adoption criteria:", ", ".join(missed) or "none")
    except (CheckError, OSError, ValueError, TypeError, LookupError, OverflowError, AttributeError,
            RecursionError, zipfile.BadZipFile) as exc:
        p.error("0.11 verification failed: " + (str(exc) if isinstance(exc, ValueError) else type(exc).__name__))


if __name__ == "__main__":
    main()
