#!/usr/bin/env python3
"""Score a controlled-corpus evaluation CSV against its manifest ground truth.

Usage:
    python3 -I Tools/Corpus/evaluate.py evaluation.csv [--split train|held_out|all]
        [--source-set NAME] [--include-test-signals] [--output report.md]

The headline metrics exclude synthetic test signals (sine waves, gongs, pink
noise) by default: they carry no high-frequency programme content, so no
spectral method can distinguish their lossless and lossy forms.
"""

from __future__ import annotations

import argparse
import csv
import re
from collections import Counter, defaultdict
from pathlib import Path

VERDICTS = ["likely_authentic", "likely_transcoded", "band_limited", "lossy_as_expected", "inconclusive", "technically_defective", "failed"]
LOSSLESS_TRUTHS = ["genuine_lossless", "upsampled_lossless", "transcoded_lossless"]


def source_set(row: dict) -> str:
    """Source-set name: the source ID prefix before the first hyphen."""
    return row.get("source_set") or row["source_id"].split("-", 1)[0]


def kbps_range(text: str) -> tuple[int, int] | None:
    """Bitrates a label such as "128 kbps" or "224–256 kbps" names, or None."""
    match = re.match(r"\s*(\d+)(?:–(\d+))?\s*kbps", text or "")
    return (int(match.group(1)), int(match.group(2) or match.group(1))) if match else None


def names_rate(predicted: tuple[int, int] | None, truth: int, tolerance: float) -> bool:
    """Whether the truth lies in the predicted range, give or take a tolerance."""
    return predicted is not None and predicted[0] * (1 - tolerance) <= truth <= predicted[1] * (1 + tolerance)


def pct(numerator: int, denominator: int) -> str:
    return f"{100 * numerator / denominator:.1f}% ({numerator}/{denominator})" if denominator else "n/a"


def table(headers: list[str], rows: list[list[str]]) -> str:
    lines = ["| " + " | ".join(headers) + " |", "|" + "|".join("---" for _ in headers) + "|"]
    lines += ["| " + " | ".join(str(cell) for cell in row) + " |" for row in rows]
    return "\n".join(lines)


def load(path: Path, split: str, include_test_signals: bool, sets: list[str]) -> list[dict]:
    with path.open(newline="", encoding="utf-8") as handle:
        rows = list(csv.DictReader(handle))
    if sets:
        rows = [row for row in rows if source_set(row) in sets]
    if split != "all":
        rows = [row for row in rows if row["split"] == split]
    if not include_test_signals:
        rows = [row for row in rows if row["category"] != "test_signal"]
    return rows


def verdict_matrix(rows: list[dict]) -> str:
    truths = ["genuine_lossless", "upsampled_lossless", "transcoded_lossless", "lossy", "reencoded_lossy"]
    counts = Counter((row["truth_class"], row["predicted_verdict"]) for row in rows)
    present = [verdict for verdict in VERDICTS if any(counts[(truth, verdict)] for truth in truths)]
    body = []
    for truth in truths:
        total = sum(counts[(truth, verdict)] for verdict in VERDICTS)
        if total:
            body.append([truth, str(total)] + [str(counts[(truth, verdict)]) for verdict in present])
    return table(["truth \\ predicted", "n"] + present, body)


# Lossy sources that keep content to about 21.7 kHz at 44.1 kHz. Their decodes
# carry no spectral evidence that separates them from genuine lossless audio,
# which is why the authentic verdict reads "lossless or high-bitrate lossy".
NEAR_TRANSPARENT_PARENTS = {"aac_apple_cbr256", "aac_ffmpeg_cbr256", "mp3_lame_v0"}


def is_near_transparent(row: dict) -> bool:
    return row["variant"].split("__")[0] in NEAR_TRANSPARENT_PARENTS


# Suffixes of the copies build_corpus.py makes with --processed.
PROCESSED = re.compile(r"__(trimmed|dithered|gain|limited|resampled)_flac$")


def processing(row: dict) -> str | None:
    match = PROCESSED.search(row["variant"])
    return match.group(1) if match else None


def share(rows: list[dict], *verdicts: str) -> str:
    return pct(sum(row["predicted_verdict"] in verdicts for row in rows), len(rows))


def by_processing(rows: list[dict]) -> str:
    """Verdicts on lossless files by what was done to them, untouched copies first.

    Only the variants that have processed copies are compared.
    """
    origin = lambda row: row["variant"].split("__")[0].removesuffix("_flac").removesuffix("_alac")
    origins = {origin(row) for row in rows if processing(row)}
    groups: dict[tuple, list[dict]] = defaultdict(list)
    for row in rows:
        if origin(row) in origins and row["truth_class"] in ("genuine_lossless", "transcoded_lossless"):
            groups[(row["truth_class"] != "genuine_lossless", origin(row), processing(row) or "")].append(row)
    return table(
        ["origin", "processing", "n", "codec trace", "bandwidth only", "inconclusive", "authentic"],
        [[name, step or "none", str(len(members)), share(members, "likely_transcoded"), share(members, "band_limited"),
          share(members, "inconclusive"), share(members, "likely_authentic")]
         for (_, name, step), members in sorted(groups.items())])


def lossless_container_metrics(rows: list[dict]) -> str:
    genuine = [row for row in rows if row["truth_class"] in ("genuine_lossless", "upsampled_lossless")]
    transcoded = [row for row in rows if row["truth_class"] == "transcoded_lossless"]
    authentic = sum(row["predicted_verdict"] == "likely_authentic" for row in genuine)
    missed = sum(row["predicted_verdict"] == "likely_authentic" for row in transcoded)
    flagged = [row for row in rows if row["predicted_verdict"] == "likely_transcoded"]
    limited = [row for row in rows if row["predicted_verdict"] == "band_limited"]

    def precision(members: list[dict]) -> str:
        return pct(sum(row["truth_class"] == "transcoded_lossless" for row in members), len(members))

    lines = [
        f"- Genuine files flagged by a codec trace (false-positive rate): **{share(genuine, 'likely_transcoded')}**",
        f"- Genuine files flagged by bandwidth alone: **{share(genuine, 'band_limited')}**",
        f"- Genuine files confirmed authentic: {pct(authentic, len(genuine))}",
        f"- Transcodes with a codec trace (recall): **{share(transcoded, 'likely_transcoded')}**",
        f"- Transcodes flagged by bandwidth alone: {share(transcoded, 'band_limited')}",
        f"- Transcodes passed as authentic (missed): {pct(missed, len(transcoded))}",
        f"  - from near-transparent sources (consistent with the 'lossless or high-bitrate lossy' label): "
        f"{pct(sum(row['predicted_verdict'] == 'likely_authentic' for row in transcoded if is_near_transparent(row)), sum(is_near_transparent(row) for row in transcoded))}",
        f"  - from all other sources (errors): **"
        f"{pct(sum(row['predicted_verdict'] == 'likely_authentic' for row in transcoded if not is_near_transparent(row)), sum(not is_near_transparent(row) for row in transcoded))}**",
        f"- Precision of a codec-trace verdict: {precision(flagged)}",
        f"- Precision of a bandwidth-only verdict: {precision(limited)}",
    ]
    return "\n".join(lines)


def per_source_set(rows: list[dict]) -> str:
    groups: dict[str, list[dict]] = defaultdict(list)
    for row in rows:
        groups[source_set(row)].append(row)
    body = []
    for name in sorted(groups):
        members = groups[name]
        genuine = [row for row in members if row["truth_class"] in ("genuine_lossless", "upsampled_lossless")]
        transcoded = [row for row in members if row["truth_class"] == "transcoded_lossless"]
        lossy = [row for row in members if row["truth_class"] in ("lossy", "reencoded_lossy")]
        body.append([
            name, str(len({row["source_id"] for row in members})), str(len(members)),
            pct(sum(row["predicted_verdict"] == row["expected_verdict"] for row in members), len(members)),
            share(genuine, "likely_transcoded"), share(genuine, "band_limited"),
            pct(sum(row["predicted_verdict"] == "likely_authentic" for row in genuine), len(genuine)),
            share(transcoded, "likely_transcoded"), share(transcoded, "band_limited"),
            pct(sum(row["predicted_verdict"] == "likely_authentic" for row in transcoded), len(transcoded)),
            pct(sum(row["predicted_verdict"] == "lossy_as_expected" for row in lossy), len(lossy)),
        ])
    return table(["source set", "sources", "files", "expected verdict", "genuine: codec trace", "genuine: bandwidth only",
                  "genuine authentic", "transcode: codec trace", "transcode: bandwidth only", "transcode missed", "lossy as expected"], body)


def per_group(rows: list[dict], key, title: str) -> str:
    groups: dict[str, list[dict]] = defaultdict(list)
    for row in rows:
        groups[key(row)].append(row)
    body = []
    for name in sorted(groups):
        members = groups[name]
        verdicts = Counter(row["predicted_verdict"] for row in members)
        expected = sum(row["predicted_verdict"] == row["expected_verdict"] for row in members)
        body.append([
            name, str(len(members)), pct(expected, len(members)),
            ", ".join(f"{verdict} {count}" for verdict, count in verdicts.most_common()),
        ])
    return table([title, "n", "expected verdict", "predicted verdicts"], body)


def bitrate_accuracy(rows: list[dict]) -> str:
    """Source-bitrate estimation for files with a known lossy origin."""
    groups: dict[str, list[dict]] = defaultdict(list)
    for row in rows:
        if row["lossy_origin_kbps"]:
            groups[f"{row['variant'].split('__')[0]}" if row["truth_class"] == "lossy" else row["variant"]].append(row)
    body = []
    for name in sorted(groups):
        members = groups[name]
        truth = int(members[0]["lossy_origin_kbps"])
        predicted = [kbps_range(row["predicted_source"]) for row in members]
        # Nominal averages of VBR modes (190, 130) sit just off a tier.
        exact = sum(names_rate(value, truth, 0.02) for value in predicted)
        within = sum(names_rate(value, truth, 0.25) for value in predicted)
        unknown = sum(value is None for value in predicted)
        labels = Counter(row["predicted_source"] for row in members).most_common(3)
        cutoffs = sorted(float(row["cutoff_khz"]) for row in members if row["cutoff_khz"])
        median_cutoff = f"{cutoffs[len(cutoffs) // 2]:.2f}" if cutoffs else ""
        body.append([
            name, str(truth), str(len(members)), pct(exact, len(members)), pct(within, len(members)),
            pct(unknown, len(members)), median_cutoff, ", ".join(f"{label} {count}" for label, count in labels),
        ])
    return table(["variant", "truth kbps", "n", "exact", "within ±25%", "no estimate", "median cutoff kHz", "top predictions"], body)


def report(rows: list[dict], description: str) -> str:
    # Processed copies are scored on their own, so the headline figures keep
    # describing the same files whether or not a corpus holds them.
    everything, rows = rows, [row for row in rows if not processing(row)]
    sections = [
        f"# Controlled corpus evaluation — {description}",
        f"{len(rows)} files from {len({row['source_id'] for row in rows})} sources.",
        "## By source set\n\n" + per_source_set(rows),
        "## Verdicts\n\n" + verdict_matrix(rows),
        "## Lossless-container decisions\n\n" + lossless_container_metrics(
            [row for row in rows if row["truth_class"] in LOSSLESS_TRUTHS]),
        "## By variant\n\n" + per_group(rows, lambda row: row["variant"], "variant"),
        "## Genuine lossless by content category\n\n" + per_group(
            [row for row in rows if row["truth_class"] == "genuine_lossless"], lambda row: row["category"], "category"),
        "## Source bitrate estimation\n\n" + bitrate_accuracy(rows),
    ]
    processed = [row for row in everything if processing(row)]
    if processed:
        sections += [
            f"## Processed copies\n\n{len(processed)} files, not counted above.\n\n" + by_processing(everything),
            "### Source bitrate estimation\n\n" + bitrate_accuracy(processed),
        ]
    return "\n\n".join(sections) + "\n"


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("csv", type=Path)
    parser.add_argument("--split", choices=["train", "held_out", "all"], default="train")
    parser.add_argument("--source-set", action="append", default=[], help="Only score these source sets; repeatable")
    parser.add_argument("--include-test-signals", action="store_true")
    parser.add_argument("--output", type=Path)
    arguments = parser.parse_args()

    rows = load(arguments.csv, arguments.split, arguments.include_test_signals, arguments.source_set)
    description = f"split={arguments.split}" + (", including test signals" if arguments.include_test_signals else "")
    if arguments.source_set:
        description += ", source sets: " + ", ".join(arguments.source_set)
    text = report(rows, description)
    if arguments.output:
        arguments.output.write_text(text, encoding="utf-8")
    print(text)


if __name__ == "__main__":
    main()
