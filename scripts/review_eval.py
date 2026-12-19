"""Prepare blinded synthetic model answers, or compare two completed label sheets."""
import argparse
import json
from pathlib import Path
from evalkit.review import compare, make_packet
from evalkit.cost import estimate


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    prepare = commands.add_parser("prepare", help="Prepare blind/ for reviewers, keeping the answer key separate")
    prepare.add_argument("run", type=Path)
    prepare.add_argument("output", type=Path, help="A new folder")
    inspect = commands.add_parser("inspect", help="Create a standalone local comparison of measured answers")
    inspect.add_argument("run", type=Path)
    inspect.add_argument("output", type=Path, help="A new .html file")
    inspect.add_argument("--semantic", action="append", type=Path, default=[],
                         help="Comparable C or D run, repeat for both")
    rescore = commands.add_parser("rescore", help="Recheck saved answers with current rubrics, no model calls")
    rescore.add_argument("run", type=Path)
    rescore.add_argument("output", type=Path, help="A new JSON file containing the differences")
    evaluate = commands.add_parser("compare", help="Score unique answers after two independent reviews")
    evaluate.add_argument("packet", type=Path)
    evaluate.add_argument("first", type=Path)
    evaluate.add_argument("second", type=Path)
    evaluate.add_argument("--adjudicated", type=Path, help="Optional verdicts on disputes only")
    prices = commands.add_parser("estimate", help="What-if cost of the measured memory QA token usage")
    prices.add_argument("run", type=Path)
    prices.add_argument("--currency", required=True, help="Three-letter currency, e.g. CNY")
    prices.add_argument("--input-price", required=True, help="Uncached price per million input tokens")
    prices.add_argument("--output-price", required=True, help="Price per million output tokens")
    prices.add_argument("--price-version", required=True, help="Assumption label and date")
    args = parser.parse_args()
    try:
        if args.action == "prepare":
            result = make_packet(args.run, args.output)
        elif args.action == "inspect":
            from evalkit.inspection import build
            result = build(args.run, args.output, args.semantic)
        elif args.action == "rescore":
            from evalkit.rescore import audit
            result = audit(args.run, args.output)
        elif args.action == "estimate":
            result = estimate(args.run, args.currency, args.input_price, args.output_price, args.price_version)
        else:
            result = compare(args.packet, args.first, args.second, args.adjudicated)
    except (ValueError, OSError, KeyError, TypeError) as exc:
        parser.error(str(exc))
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
