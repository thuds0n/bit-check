#!/usr/bin/env python3
"""Build a controlled, ground-truth audio corpus for Bit Check calibration.

Every derivative is generated from a trusted lossless source with a recorded,
reproducible command. The manifest captures source hashes, tool versions,
exact arguments, nominal codec settings, and the complete transcode ancestry.

Sources are only read. All output is written beneath --output.

Usage:
    python3 -I Tools/Corpus/build_corpus.py \
        --sources ~/BitCheckCorpus/sources/sqam \
        --output ~/BitCheckCorpus/generated
"""

from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path

CORPUS_SCHEMA_VERSION = 1
SOURCE_EXTENSIONS = {".flac", ".wav", ".aif", ".aiff", ".m4a"}
HELD_OUT_EVERY = 3  # One in three sources per category is held out.


# ---------------------------------------------------------------------------
# Tools


def find_tool(name: str, override: str | None = None) -> str:
    candidates = [override, shutil.which(name), f"/opt/homebrew/bin/{name}", f"/usr/local/bin/{name}", f"/usr/bin/{name}"]
    for candidate in candidates:
        if candidate and os.access(candidate, os.X_OK):
            return candidate
    sys.exit(f"Required tool not found: {name}")


def first_line(command: list[str]) -> str:
    result = subprocess.run(command, capture_output=True, text=True)
    text = (result.stdout or result.stderr).strip()
    return text.splitlines()[0] if text else "unknown"


@dataclass(frozen=True)
class Toolchain:
    ffmpeg: str
    ffprobe: str
    lame: str
    afconvert: str
    versions: dict

    @staticmethod
    def discover() -> "Toolchain":
        ffmpeg = find_tool("ffmpeg", os.environ.get("BITCHECK_FFMPEG"))
        ffprobe = find_tool("ffprobe")
        lame = find_tool("lame")
        afconvert = find_tool("afconvert")
        mac_version = platform.mac_ver()[0] or "unknown"
        build = first_line(["sw_vers", "-buildVersion"])
        return Toolchain(
            ffmpeg=ffmpeg,
            ffprobe=ffprobe,
            lame=lame,
            afconvert=afconvert,
            versions={
                "ffmpeg": first_line([ffmpeg, "-version"]),
                "lame": first_line([lame, "--version"]),
                "afconvert": f"macOS {mac_version} ({build}) AudioToolbox",
            },
        )


# ---------------------------------------------------------------------------
# Variant specification
#
# Each variant is a chain of steps applied to the source PCM. `parent` names an
# earlier variant whose output is the input for this one, so transcodes reuse
# the exact lossy file that is also present in the corpus.


@dataclass(frozen=True)
class Variant:
    id: str
    extension: str
    tool: str  # ffmpeg | lame | afconvert
    args: tuple[str, ...]
    codec: str  # mp3 | aac_lc | he_aac_v1 | he_aac_v2 | opus | flac | alac
    container_class: str  # lossy | lossless
    nominal_kbps: int | None = None
    mode: str | None = None  # cbr | vbr | abr
    encoder: str | None = None
    quality: str | None = None
    parent: str | None = None
    truth_class: str | None = None
    notes: str | None = None
    # Transcodes normally decode the parent to 16-bit PCM first, as a typical
    # decode-then-encode workflow does. Direct variants feed the lossy parent
    # straight into the encoder, preserving encoder-specific stream quirks.
    direct_from_parent: bool = False


def lossy_variants() -> list[Variant]:
    variants: list[Variant] = []
    for kbps in (128, 192, 320):
        variants.append(Variant(
            id=f"mp3_lame_cbr{kbps}", extension="mp3", tool="lame",
            args=("--silent", "--noreplaygain", "-b", str(kbps), "--cbr"),
            codec="mp3", container_class="lossy", nominal_kbps=kbps, mode="cbr", encoder="lame",
        ))
    for quality, approx in (("0", 245), ("2", 190), ("5", 130)):
        variants.append(Variant(
            id=f"mp3_lame_v{quality}", extension="mp3", tool="lame",
            args=("--silent", "--noreplaygain", "-V", quality),
            codec="mp3", container_class="lossy", nominal_kbps=approx, mode="vbr", encoder="lame",
            quality=f"V{quality}",
        ))
    for kbps in (128, 256):
        variants.append(Variant(
            id=f"aac_ffmpeg_cbr{kbps}", extension="m4a", tool="ffmpeg",
            args=("-c:a", "aac", "-b:a", f"{kbps}k"),
            codec="aac_lc", container_class="lossy", nominal_kbps=kbps, mode="cbr", encoder="ffmpeg-aac",
        ))
        variants.append(Variant(
            id=f"aac_apple_cbr{kbps}", extension="m4a", tool="afconvert",
            args=("-f", "m4af", "-d", "aac", "-b", str(kbps * 1000), "-s", "0"),
            codec="aac_lc", container_class="lossy", nominal_kbps=kbps, mode="cbr", encoder="apple-aac",
        ))
    # Apple's encoder accepts 32-80 kbps for stereo HE-AAC v1 and 24-48 kbps
    # for HE-AAC v2 at 44.1 kHz; the SBR crossover rises with the bitrate.
    for kbps in (32, 48, 64):
        variants.append(Variant(
            id=f"heaac1_apple_{kbps}", extension="m4a", tool="afconvert",
            args=("-f", "m4af", "-d", "aach", "-b", str(kbps * 1000)),
            codec="he_aac_v1", container_class="lossy", nominal_kbps=kbps, mode="cbr", encoder="apple-aac",
        ))
    for kbps in (24, 32):
        variants.append(Variant(
            id=f"heaac2_apple_{kbps}", extension="m4a", tool="afconvert",
            args=("-f", "m4af", "-d", "aacp", "-b", str(kbps * 1000)),
            codec="he_aac_v2", container_class="lossy", nominal_kbps=kbps, mode="cbr", encoder="apple-aac",
        ))
    for kbps in (96, 160):
        variants.append(Variant(
            id=f"opus_vbr{kbps}", extension="opus", tool="ffmpeg",
            args=("-c:a", "libopus", "-b:a", f"{kbps}k", "-vbr", "on"),
            codec="opus", container_class="lossy", nominal_kbps=kbps, mode="vbr", encoder="libopus",
        ))
    return variants


def derived_variants() -> list[Variant]:
    flac_args = ("-c:a", "flac", "-sample_fmt", "s16", "-ar", "44100")
    return [
        # Genuine lossless control: a fresh FLAC encode of the source PCM.
        Variant(
            id="lossless_flac", extension="flac", tool="ffmpeg", args=("-c:a", "flac"),
            codec="flac", container_class="lossless", truth_class="genuine_lossless",
        ),
        Variant(
            id="lossless_alac", extension="m4a", tool="ffmpeg", args=("-c:a", "alac"),
            codec="alac", container_class="lossless", truth_class="genuine_lossless",
        ),
        # Upsampled control: genuine content resampled to 96 kHz/24-bit.
        Variant(
            id="upsampled_96k_flac", extension="flac", tool="ffmpeg",
            args=("-af", "aresample=filter_size=64:cutoff=0.97", "-ar", "96000", "-c:a", "flac", "-sample_fmt", "s32"),
            codec="flac", container_class="lossless", truth_class="upsampled_lossless",
            notes="44.1 kHz source band-limited to ~22 kHz inside a 48 kHz Nyquist",
        ),
        # Disguised transcodes into lossless containers.
        Variant(
            id="mp3_lame_cbr128__flac", extension="flac", tool="ffmpeg", args=flac_args,
            codec="flac", container_class="lossless", parent="mp3_lame_cbr128", truth_class="transcoded_lossless",
        ),
        Variant(
            id="mp3_lame_cbr320__flac", extension="flac", tool="ffmpeg", args=flac_args,
            codec="flac", container_class="lossless", parent="mp3_lame_cbr320", truth_class="transcoded_lossless",
        ),
        Variant(
            id="mp3_lame_v2__flac", extension="flac", tool="ffmpeg", args=flac_args,
            codec="flac", container_class="lossless", parent="mp3_lame_v2", truth_class="transcoded_lossless",
        ),
        Variant(
            id="aac_apple_cbr128__alac", extension="m4a", tool="ffmpeg",
            args=("-c:a", "alac", "-sample_fmt", "s16p", "-ar", "44100"),
            codec="alac", container_class="lossless", parent="aac_apple_cbr128", truth_class="transcoded_lossless",
        ),
        Variant(
            id="aac_ffmpeg_cbr128__flac", extension="flac", tool="ffmpeg", args=flac_args,
            codec="flac", container_class="lossless", parent="aac_ffmpeg_cbr128", truth_class="transcoded_lossless",
        ),
        Variant(
            id="heaac1_apple_64__flac", extension="flac", tool="ffmpeg", args=flac_args,
            codec="flac", container_class="lossless", parent="heaac1_apple_64", truth_class="transcoded_lossless",
        ),
        Variant(
            id="heaac2_apple_32__flac", extension="flac", tool="ffmpeg", args=flac_args,
            codec="flac", container_class="lossless", parent="heaac2_apple_32", truth_class="transcoded_lossless",
        ),
        Variant(
            id="opus_vbr96__flac", extension="flac", tool="ffmpeg", args=flac_args,
            codec="flac", container_class="lossless", parent="opus_vbr96", truth_class="transcoded_lossless",
        ),
        # FFmpeg's FLAC encoder adopts the first decoded MP3 frame size (after
        # gapless trimming) as a tiny fixed block size. Apple's decoder cannot
        # read such streams, so this is a decoder-robustness case.
        Variant(
            id="mp3_lame_cbr128__flac_direct", extension="flac", tool="ffmpeg", args=("-c:a", "flac"),
            codec="flac", container_class="lossless", parent="mp3_lame_cbr128", truth_class="transcoded_lossless",
            direct_from_parent=True, notes="direct FFmpeg MP3-to-FLAC; non-standard small block size",
        ),
        # Lossy-to-lossy inflation: a 128 kbps MP3 re-encoded at 320 kbps.
        Variant(
            id="mp3_lame_cbr128__mp3_cbr320", extension="mp3", tool="lame",
            args=("--silent", "--noreplaygain", "-b", "320", "--cbr"),
            codec="mp3", container_class="lossy", nominal_kbps=320, mode="cbr", encoder="lame",
            parent="mp3_lame_cbr128", truth_class="reencoded_lossy",
        ),
    ]


ALL_VARIANTS = lossy_variants() + derived_variants()
VARIANTS_BY_ID = {variant.id: variant for variant in ALL_VARIANTS}


# ---------------------------------------------------------------------------
# Sources


@dataclass
class Source:
    id: str
    path: Path
    sha256: str
    title: str
    category: str
    sample_rate: int
    channels: int
    bits_per_sample: int | None
    duration_seconds: float
    split: str = "train"
    dual_mono: bool = False


def sha256_of(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def playlist_titles(directory: Path) -> dict[str, str]:
    titles: dict[str, str] = {}
    for playlist in directory.glob("*.m3u"):
        pending: str | None = None
        for line in playlist.read_bytes().decode("latin-1").splitlines():
            line = line.strip()
            if line.startswith("#EXTINF:"):
                pending = line.split(",", 1)[1] if "," in line else None
            elif line and not line.startswith("#"):
                if pending:
                    titles[Path(line).name] = re.sub(r"^EBU Sound Quality Assessment Material - ", "", pending)
                pending = None
    return titles


def categorise(title: str) -> str:
    lowered = title.lower()
    if any(word in lowered for word in ("sine wave", "pink noise", "electronic gong", "electronic tune")):
        return "test_signal"
    if "speech" in lowered:
        return "speech"
    if any(word in lowered for word in ("abba", "eddie rabbitt")):
        return "pop"
    if any(word in lowered for word in (
        "orchestra", "ensemble", "choir", "soloists", "quartet", "haydn", "händel", "h�ndel",
        "bach", "sarasate", "ravel", "schubert", "mozart", "spiritual", "verdi", "orff", "strauss", "stravinsky", "baird",
    )):
        return "music_excerpt"
    if any(word in lowered for word in ("soprano", "alto", "tenor", "bass (stereo)")):
        return "voice"
    return "solo_instrument"


def probe(tools: Toolchain, path: Path) -> dict:
    result = subprocess.run(
        [tools.ffprobe, "-v", "error", "-select_streams", "a:0",
         "-show_entries", "stream=sample_rate,channels,bits_per_raw_sample,bits_per_sample,codec_name,profile",
         "-show_entries", "format=duration,bit_rate", "-of", "json", str(path)],
        capture_output=True, text=True, check=True,
    )
    data = json.loads(result.stdout)
    stream = data["streams"][0]
    fmt = data.get("format", {})
    bits = stream.get("bits_per_raw_sample") or stream.get("bits_per_sample")
    return {
        "codec_name": stream.get("codec_name"),
        "profile": stream.get("profile"),
        "sample_rate": int(stream["sample_rate"]),
        "channels": int(stream["channels"]),
        "bits_per_sample": int(bits) if bits and str(bits) != "0" else None,
        "duration_seconds": float(fmt.get("duration", 0)),
        "bit_rate": int(fmt["bit_rate"]) if fmt.get("bit_rate") else None,
    }


def is_dual_mono(tools: Toolchain, path: Path) -> bool:
    """True when the left and right channels are bit-identical."""
    result = subprocess.run(
        [tools.ffmpeg, "-nostdin", "-v", "error", "-i", str(path), "-af",
         "pan=mono|c0=c0-c1,astats=metadata=1:reset=0:measure_overall=Peak_level:measure_perchannel=none",
         "-f", "null", "-"],
        capture_output=True, text=True,
    )
    match = re.search(r"Peak level dB:\s*(-?inf|-?[0-9.]+)", result.stderr)
    return bool(match) and match.group(1).endswith("inf")


def discover_sources(tools: Toolchain, directory: Path) -> list[Source]:
    titles = playlist_titles(directory)
    sources: list[Source] = []
    for path in sorted(directory.iterdir()):
        if path.suffix.lower() not in SOURCE_EXTENSIONS or path.name.startswith("."):
            continue
        info = probe(tools, path)
        title = titles.get(path.name, path.stem)
        sources.append(Source(
            id=f"{directory.name}-{path.stem}",
            path=path,
            sha256=sha256_of(path),
            title=title,
            category=categorise(title),
            sample_rate=info["sample_rate"],
            channels=info["channels"],
            bits_per_sample=info["bits_per_sample"],
            duration_seconds=info["duration_seconds"],
            dual_mono="(mono)" in title.lower() or (info["channels"] == 2 and is_dual_mono(tools, path)),
        ))
    assign_splits(sources)
    return sources


def assign_splits(sources: list[Source]) -> None:
    """Deterministic split by original recording, stratified by category.

    Within each category, sources are ordered by content hash and every
    HELD_OUT_EVERY-th one is held out, so no derivative of a held-out
    recording can appear in the training set.
    """
    by_category: dict[str, list[Source]] = {}
    for source in sources:
        by_category.setdefault(source.category, []).append(source)
    for members in by_category.values():
        members.sort(key=lambda source: source.sha256)
        for index, source in enumerate(members):
            source.split = "held_out" if index % HELD_OUT_EVERY == HELD_OUT_EVERY - 1 else "train"


# ---------------------------------------------------------------------------
# Generation


class GenerationError(RuntimeError):
    pass


def run(command: list[str]) -> None:
    result = subprocess.run(command, capture_output=True, text=True)
    if result.returncode != 0:
        raise GenerationError(f"{' '.join(command)}\n{result.stderr.strip()}")


def build_command(tools: Toolchain, variant: Variant, input_path: Path, output_path: Path) -> list[str]:
    if variant.tool == "lame":
        return [tools.lame, *variant.args, str(input_path), str(output_path)]
    if variant.tool == "afconvert":
        return [tools.afconvert, str(input_path), "-o", str(output_path), *variant.args]
    if variant.tool == "ffmpeg":
        return [tools.ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                "-i", str(input_path), "-map_metadata", "-1", *variant.args, str(output_path)]
    raise GenerationError(f"Unknown tool {variant.tool}")


def portable(command: list[str], root: Path) -> list[str]:
    """Record commands with corpus-relative paths so the manifest is portable."""
    text = []
    for part in command:
        if part.startswith(str(root)):
            part = "$CORPUS" + part[len(str(root)):]
        text.append(part)
    return text


def ancestry(variant: Variant) -> list[Variant]:
    chain: list[Variant] = []
    current: Variant | None = variant
    while current is not None:
        chain.append(current)
        current = VARIANTS_BY_ID[current.parent] if current.parent else None
    return list(reversed(chain))


def ground_truth(variant: Variant) -> dict:
    chain = ancestry(variant)
    lossy_steps = [step for step in chain if step.container_class == "lossy"]
    # The narrowest lossy generation determines the recoverable bandwidth.
    origin = min(lossy_steps, key=lambda step: step.nominal_kbps or 0) if lossy_steps else None
    if variant.truth_class:
        truth_class = variant.truth_class
    else:
        truth_class = "lossy"
    expected_verdict = {
        "genuine_lossless": "likely_authentic",
        "upsampled_lossless": "likely_authentic",
        "transcoded_lossless": "likely_transcoded",
        "lossy": "lossy_as_expected",
        "reencoded_lossy": "lossy_as_expected",
    }[truth_class]
    return {
        "truth_class": truth_class,
        "expected_verdict": expected_verdict,
        "claimed_container_class": variant.container_class,
        "lossy_origin_codec": origin.codec if origin else None,
        "lossy_origin_encoder": origin.encoder if origin else None,
        "lossy_origin_mode": origin.mode if origin else None,
        "lossy_origin_quality": origin.quality if origin else None,
        "lossy_origin_kbps": origin.nominal_kbps if origin else None,
    }


def generate_for_source(tools: Toolchain, source: Source, output: Path, force: bool) -> list[dict]:
    source_dir = output / "files" / source.id
    work_dir = output / "work" / source.id
    source_dir.mkdir(parents=True, exist_ok=True)
    work_dir.mkdir(parents=True, exist_ok=True)

    # A single PCM intermediate keeps every encoder fed identical samples.
    pcm = work_dir / "source.wav"
    if force or not pcm.exists():
        run([tools.ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
             "-i", str(source.path), "-map_metadata", "-1", "-c:a", "pcm_s16le", str(pcm)])

    decoded: dict[str, Path] = {}
    decode_commands: dict[str, list[str]] = {}
    entries: list[dict] = []
    outputs: dict[str, Path] = {}

    for variant in ALL_VARIANTS:
        if variant.codec == "he_aac_v2" and source.dual_mono:
            # Parametric stereo has no meaningful stereo image to code.
            continue
        if variant.parent and variant.parent not in outputs:
            continue

        destination = source_dir / f"{source.id}__{variant.id}.{variant.extension}"
        if variant.parent:
            parent_output = outputs[variant.parent]
            if not variant.direct_from_parent:
                # Decode the parent once to 16-bit PCM and reuse it.
                if variant.parent not in decoded:
                    decoded_path = work_dir / f"{variant.parent}.wav"
                    decode_command = [tools.ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                                      "-i", str(parent_output), "-c:a", "pcm_s16le", "-ar", "44100", str(decoded_path)]
                    if force or not decoded_path.exists():
                        run(decode_command)
                    decoded[variant.parent] = decoded_path
                    decode_commands[variant.parent] = decode_command
                input_path = decoded[variant.parent]
            else:
                input_path = parent_output
        else:
            input_path = pcm

        command = build_command(tools, variant, input_path, destination)
        if force or not destination.exists():
            temporary = destination.with_name(destination.stem + ".partial." + variant.extension)
            run(build_command(tools, variant, input_path, temporary))
            temporary.replace(destination)
        outputs[variant.id] = destination

        info = probe(tools, destination)
        chain = ancestry(variant)
        entries.append({
            "id": f"{source.id}__{variant.id}",
            "path": str(destination.relative_to(output)),
            "sha256": sha256_of(destination),
            "source_id": source.id,
            "split": source.split,
            "category": source.category,
            "variant": variant.id,
            "codec": variant.codec,
            "encoder": variant.encoder,
            "mode": variant.mode,
            "quality": variant.quality,
            "nominal_kbps": variant.nominal_kbps,
            "measured": info,
            "notes": variant.notes,
            **ground_truth(variant),
            "ancestry": [
                {"variant": step.id, "codec": step.codec, "encoder": step.encoder,
                 "mode": step.mode, "quality": step.quality, "nominal_kbps": step.nominal_kbps,
                 "tool": step.tool, "tool_version": tools.versions[step.tool]}
                for step in chain
            ],
            "command": portable(command, output),
            "decode_command": (
                portable(decode_commands[variant.parent], output)
                if variant.parent and not variant.direct_from_parent else None
            ),
        })
    return entries


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sources", type=Path, required=True, help="Read-only directory of trusted lossless originals")
    parser.add_argument("--output", type=Path, required=True, help="Writable corpus directory")
    parser.add_argument("--jobs", type=int, default=max(1, (os.cpu_count() or 4) - 2))
    parser.add_argument("--force", action="store_true", help="Regenerate files that already exist")
    parser.add_argument("--limit", type=int, help="Only process the first N sources (for smoke tests)")
    arguments = parser.parse_args()

    sources_dir = arguments.sources.expanduser().resolve()
    output = arguments.output.expanduser().resolve()
    if output == sources_dir or sources_dir in output.parents:
        sys.exit("Output must not be inside the source directory.")
    output.mkdir(parents=True, exist_ok=True)

    tools = Toolchain.discover()
    sources = discover_sources(tools, sources_dir)
    if arguments.limit:
        sources = sources[: arguments.limit]
    print(f"{len(sources)} sources, {len(ALL_VARIANTS)} variants each, {arguments.jobs} jobs")

    entries: list[dict] = []
    failures: list[str] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=arguments.jobs) as pool:
        futures = {pool.submit(generate_for_source, tools, source, output, arguments.force): source for source in sources}
        for completed, future in enumerate(concurrent.futures.as_completed(futures), start=1):
            source = futures[future]
            try:
                entries.extend(future.result())
                print(f"[{completed}/{len(sources)}] {source.id} ({source.category}, {source.split})")
            except GenerationError as error:
                failures.append(f"{source.id}: {error}")
                print(f"[{completed}/{len(sources)}] {source.id} FAILED", file=sys.stderr)

    entries.sort(key=lambda entry: entry["id"])
    manifest = {
        "schema_version": CORPUS_SCHEMA_VERSION,
        "generator": "Tools/Corpus/build_corpus.py",
        "toolchain": tools.versions,
        "split_policy": f"by original recording, stratified by category, every {HELD_OUT_EVERY}rd source by hash held out",
        "sources": [
            {"id": source.id, "file_name": source.path.name, "sha256": source.sha256, "title": source.title,
             "category": source.category, "split": source.split, "sample_rate": source.sample_rate,
             "channels": source.channels, "bits_per_sample": source.bits_per_sample,
             "duration_seconds": round(source.duration_seconds, 3), "dual_mono": source.dual_mono}
            for source in sorted(sources, key=lambda source: source.id)
        ],
        "variants": [variant.id for variant in ALL_VARIANTS],
        "files": entries,
        "failures": failures,
    }
    manifest_path = output / "manifest.json"
    temporary = manifest_path.with_suffix(".json.partial")
    temporary.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    temporary.replace(manifest_path)
    print(f"Wrote {len(entries)} files to {manifest_path}")
    if failures:
        print(f"{len(failures)} source(s) failed:", file=sys.stderr)
        for failure in failures:
            print(f"  {failure}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
