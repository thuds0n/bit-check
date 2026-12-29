#!/usr/bin/env python3
"""Build a controlled, ground-truth audio corpus for Bit Check calibration.

Every derivative is generated from a trusted lossless source with a recorded,
reproducible command. The manifest captures source hashes, tool versions,
exact arguments, nominal codec settings, and the complete transcode ancestry.

Sources are only read. All output is written beneath --output. Each
--sources directory is a named source set (its directory name); source IDs are
prefixed with that name, and splits are assigned within each set. A source
already present in an earlier manifest with the same content hash keeps its
recorded split, so adding sets never moves an existing recording between
train and held_out.

Usage:
    python3 -I Tools/Corpus/build_corpus.py \
        --sources ~/BitCheckCorpus/sources/sqam \
        --sources ~/BitCheckCorpus/sources/musdb18hq \
        --sources ~/BitCheckCorpus/sources/freischuetz \
        --excerpt musdb18hq=30 --excerpt freischuetz=30 \
        --output ~/BitCheckCorpus/generated --clean-work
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

CORPUS_SCHEMA_VERSION = 2
SOURCE_EXTENSIONS = {".flac", ".wav", ".aif", ".aiff", ".m4a"}
HELD_OUT_EVERY = 3  # One in three sources per category is held out.
ENCODER_RATE_LIMIT = 48_000  # Sources above this are resampled to 44.1 kHz.
EXCERPT_OFFSET_FRACTION = 0.4  # Excerpts start 40% into the recording.

# Per-set metadata. Sets without an entry use the directory name as title
# source and categorise every recording as "music".
SET_DESCRIPTIONS = {
    "sqam": "EBU SQAM (Tech 3253) test material, 44.1 kHz/16-bit",
    "musdb18hq": "MUSDB18-HQ mixtures (Zenodo 10.5281/zenodo.3338373), full-length modern mixes, 44.1 kHz/16-bit",
    "freischuetz": "Freischütz Digital stereo mixes (Zenodo 10.5281/zenodo.20285754), orchestral opera, 48 kHz/24-bit",
}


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
    # Drops this many samples from the decoded parent, so the second encoder's
    # frames no longer start where the first encoder's did. Without it, a
    # gapless decode followed by the same encoder reuses the frame grid.
    parent_offset_samples: int = 0
    # What happened to the audio between the decode and the lossless file, for
    # processed copies; one of PROCESSING.
    processing: str | None = None


def lossy_variants() -> list[Variant]:
    variants: list[Variant] = []
    for kbps in (64, 96, 128, 160, 192, 224, 256, 320):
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
    for kbps in (96, 128, 160, 192, 256):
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
    # libopus switches the high CELT bands to intensity stereo below fixed
    # per-frame bitrates, so 64/128 kbps cover distinct stereo layouts.
    for kbps in (64, 96, 128, 160):
        variants.append(Variant(
            id=f"opus_vbr{kbps}", extension="opus", tool="ffmpeg",
            args=("-c:a", "libopus", "-b:a", f"{kbps}k", "-vbr", "on"),
            codec="opus", container_class="lossy", nominal_kbps=kbps, mode="vbr", encoder="libopus",
        ))
    return variants + other_setting_variants()


def other_setting_variants() -> list[Variant]:
    """Settings that move the low-pass, the rate control or the sample rate away from the usual ones."""
    def lame(name: str, kbps: int, mode: str, *args: str) -> Variant:
        return Variant(id=f"mp3_lame_{name}", extension="mp3", tool="lame", args=("--silent", "--noreplaygain", *args),
                       codec="mp3", container_class="lossy", nominal_kbps=kbps, mode=mode, encoder="lame")

    def apple(name: str, kbps: int, mode: str, *args: str, rate: str = "") -> Variant:
        return Variant(id=f"aac_apple_{name}", extension="m4a", tool="afconvert",
                       args=("-f", "m4af", "-d", f"aac{rate}", *args),
                       codec="aac_lc", container_class="lossy", nominal_kbps=kbps, mode=mode, encoder="apple-aac")

    def ffmpeg_aac(name: str, kbps: int, *args: str) -> Variant:
        return Variant(id=f"aac_ffmpeg_{name}", extension="m4a", tool="ffmpeg", args=("-c:a", "aac", *args, "-b:a", f"{kbps}k"),
                       codec="aac_lc", container_class="lossy", nominal_kbps=kbps, mode="cbr", encoder="ffmpeg-aac")

    def opus(mode: str, kbps: int) -> Variant:
        return Variant(id=f"opus_{mode}{kbps}", extension="opus", tool="ffmpeg",
                       args=("-c:a", "libopus", "-b:a", f"{kbps}k", "-vbr", "on" if mode == "vbr" else "off"),
                       codec="opus", container_class="lossy", nominal_kbps=kbps, mode=mode, encoder="libopus")

    return [
        lame("abr128", 128, "abr", "--abr", "128"),
        lame("abr192", 192, "abr", "--abr", "192"),
        lame("v1", 225, "vbr", "-V", "1"),
        lame("v3", 175, "vbr", "-V", "3"),
        lame("cbr128_lowpass18", 128, "cbr", "-b", "128", "--cbr", "--lowpass", "18"),
        lame("cbr256_lowpass16", 256, "cbr", "-b", "256", "--cbr", "--lowpass", "16"),
        lame("mono64", 64, "cbr", "-b", "64", "--cbr", "-m", "m"),
        lame("mono128", 128, "cbr", "-b", "128", "--cbr", "-m", "m"),
        lame("48k_cbr320", 320, "cbr", "-b", "320", "--cbr", "--resample", "48"),
        apple("cvbr256", 256, "vbr", "-b", "256000", "-s", "2"),
        apple("tvbr64", 128, "vbr", "-s", "3", "-u", "vbrq", "64"),
        apple("48k_cbr256", 256, "cbr", "-b", "256000", "-s", "0", rate="@48000"),
        ffmpeg_aac("cbr192_cutoff16", 192, "-cutoff", "16000"),
        ffmpeg_aac("48k_cbr192", 192, "-ar", "48000"),
        ffmpeg_aac("mono64", 64, "-ac", "1"),
        ffmpeg_aac("mono128", 128, "-ac", "1"),
        opus("vbr", 48),
        opus("vbr", 80),
        opus("vbr", 112),
        opus("vbr", 192),
        opus("vbr", 256),
        opus("cbr", 96),
        opus("cbr", 128),
    ]


def derived_variants() -> list[Variant]:
    # "{rate}" is replaced with the source sample rate when the command is built.
    flac_args = ("-c:a", "flac", "-sample_fmt", "s16", "-ar", "{rate}")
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
            notes="source band-limited to its original Nyquist inside a 48 kHz Nyquist",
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
            args=("-c:a", "alac", "-sample_fmt", "s16p", "-ar", "{rate}"),
            codec="alac", container_class="lossless", parent="aac_apple_cbr128", truth_class="transcoded_lossless",
        ),
        # Near-transparent sources that keep content into the 20–21.5 kHz region.
        Variant(
            id="aac_apple_cbr256__alac", extension="m4a", tool="ffmpeg",
            args=("-c:a", "alac", "-sample_fmt", "s16p", "-ar", "{rate}"),
            codec="alac", container_class="lossless", parent="aac_apple_cbr256", truth_class="transcoded_lossless",
        ),
        Variant(
            id="mp3_lame_v0__flac", extension="flac", tool="ffmpeg", args=flac_args,
            codec="flac", container_class="lossless", parent="mp3_lame_v0", truth_class="transcoded_lossless",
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
        *(Variant(
            id=f"{parent}__flac", extension="flac", tool="ffmpeg", args=flac_args,
            codec="flac", container_class="lossless", parent=parent, truth_class="transcoded_lossless",
        ) for parent in ("mp3_lame_cbr192", "aac_ffmpeg_cbr256", "opus_vbr160")),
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
        # The same inflation with the two frame grids out of step, and from
        # AAC, whose transform never lines up with an MP3 frame.
        *(Variant(
            id=f"{parent}__{'offset_' if offset else ''}mp3_cbr320", extension="mp3", tool="lame",
            args=("--silent", "--noreplaygain", "-b", "320", "--cbr"),
            codec="mp3", container_class="lossy", nominal_kbps=320, mode="cbr", encoder="lame",
            parent=parent, truth_class="reencoded_lossy", parent_offset_samples=offset,
        ) for parent, offset in (
            ("mp3_lame_cbr128", 331),
            ("mp3_lame_cbr192", 0),
            ("mp3_lame_cbr192", 331),
            ("mp3_lame_cbr320", 331),
            ("aac_apple_cbr128", 0),
            ("aac_ffmpeg_cbr128", 0),
        )),
        # AAC re-encoded at a higher AAC bitrate, from AAC and from MP3.
        *(Variant(
            id=f"{parent}__aac_apple_cbr256", extension="m4a", tool="afconvert",
            args=("-f", "m4af", "-d", "aac", "-b", "256000", "-s", "0"),
            codec="aac_lc", container_class="lossy", nominal_kbps=256, mode="cbr", encoder="apple-aac",
            parent=parent, truth_class="reencoded_lossy", parent_offset_samples=offset,
        ) for parent, offset in (("aac_apple_cbr128", 331), ("mp3_lame_cbr128", 0))),
    ]


# What people do to audio before saving it losslessly. Each step but trimming
# works on floating point at the source's rate, which Opus does not decode to by
# itself, and ends in 16 bits with TPDF dither. "{other_rate}" is 48 kHz for a
# 44.1 kHz source, else 44.1 kHz.
FLOAT = "aresample={rate}:osf=fltp"
DITHER = "osf=s16:dither_method=triangular"
PROCESSING = {
    "trimmed": (),  # Only drops samples from the start; see processed_variants.
    "dithered": ("-af", f"{FLOAT},aresample={DITHER}"),
    "gain": ("-af", f"{FLOAT},volume=-1.3dB,aresample={DITHER}"),
    "limited": ("-af", f"{FLOAT},volume=4dB,alimiter=limit=0.89:level=false:latency=true,aresample={DITHER}"),
    "resampled": ("-af", f"{FLOAT},aresample={{other_rate}}:filter_size=64:cutoff=0.97:{DITHER}", "-ar", "{other_rate}"),
}
PROCESSED_PARENTS = (
    None,  # The genuine source: the same steps must not make it look lossy.
    "mp3_lame_cbr128", "mp3_lame_cbr320", "mp3_lame_v0", "aac_apple_cbr256", "heaac1_apple_64", "opus_vbr96",
)


def processed_variants() -> list[Variant]:
    """Lossless copies made after ordinary processing, which can weaken or remove a codec's traces."""
    return [
        Variant(
            id=f"{parent or 'lossless'}__{name}_flac", extension="flac", tool="ffmpeg",
            # Reading the decoder's own output keeps its precision until the
            # dither. FFmpeg would otherwise take its first short frame as the
            # FLAC block size.
            args=(*filters, "-c:a", "flac", "-sample_fmt", "s16", "-frame_size", "4096"),
            codec="flac", container_class="lossless", parent=parent,
            truth_class="transcoded_lossless" if parent else "genuine_lossless",
            direct_from_parent=bool(parent) and name != "trimmed",
            parent_offset_samples=TRIMMED_SAMPLES if parent and name == "trimmed" else 0,
            processing=name,
        )
        for parent in PROCESSED_PARENTS
        for name, filters in PROCESSING.items()
        if parent or name != "trimmed"  # Trimming a genuine file changes nothing to test.
    ]


# Not a multiple of either codec's block length.
TRIMMED_SAMPLES = 1_237

ALL_VARIANTS = lossy_variants() + derived_variants() + processed_variants()
VARIANTS_BY_ID = {variant.id: variant for variant in ALL_VARIANTS}


# ---------------------------------------------------------------------------
# Sources


@dataclass
class Source:
    id: str
    source_set: str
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
    # When set, only [excerpt_start, excerpt_start + excerpt_length) of the
    # source is used; every derivative is generated from that excerpt.
    excerpt_start: float | None = None
    excerpt_length: float | None = None
    split_origin: str = "assigned"
    # The encoders take at most 48 kHz, so higher rates become 44.1 kHz first.
    is_resampled: bool = False

    @property
    def pcm_codec(self) -> str:
        return "pcm_s24le" if (self.bits_per_sample or 16) > 16 else "pcm_s16le"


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


def set_category(source_set: str, title: str) -> str:
    if source_set == "sqam":
        return categorise(title)
    if source_set == "musdb18hq":
        # The archive carries no genre labels; these are full modern mixes.
        return "modern_mix"
    if source_set == "freischuetz":
        return "orchestral_48k"
    return "music"


def source_id_for(source_set: str, path: Path) -> str:
    stem = re.sub(r"[^A-Za-z0-9]+", "_", path.stem).strip("_") if source_set != "sqam" else path.stem
    return f"{source_set}-{stem}"


def excerpt_window(duration: float, length: float | None) -> tuple[float | None, float | None]:
    """Deterministic excerpt: starts EXCERPT_OFFSET_FRACTION into the source."""
    if not length or duration <= length:
        return None, None
    start = float(round(duration * EXCERPT_OFFSET_FRACTION))
    return min(start, float(int(duration - length))), float(length)


def discover_sources(tools: Toolchain, directory: Path, excerpt_length: float | None) -> list[Source]:
    source_set = directory.name
    titles = playlist_titles(directory)
    sources: list[Source] = []
    for path in sorted(directory.iterdir()):
        if path.suffix.lower() not in SOURCE_EXTENSIONS or path.name.startswith("."):
            continue
        info = probe(tools, path)
        title = titles.get(path.name, path.stem)
        start, length = excerpt_window(info["duration_seconds"], excerpt_length)
        sources.append(Source(
            id=source_id_for(source_set, path),
            source_set=source_set,
            path=path,
            sha256=sha256_of(path),
            title=title,
            category=set_category(source_set, title),
            sample_rate=info["sample_rate"] if info["sample_rate"] <= ENCODER_RATE_LIMIT else 44_100,
            is_resampled=info["sample_rate"] > ENCODER_RATE_LIMIT,
            channels=info["channels"],
            bits_per_sample=info["bits_per_sample"],
            duration_seconds=info["duration_seconds"],
            dual_mono="(mono)" in title.lower() or (info["channels"] == 2 and is_dual_mono(tools, path)),
            excerpt_start=start,
            excerpt_length=length,
        ))
    if len({source.id for source in sources}) != len(sources):
        sys.exit(f"Source ID collision in {directory}")
    assign_splits(sources)
    return sources


def pin_previous_splits(sources: list[Source], manifest_path: Path) -> None:
    """Keep splits recorded in an earlier manifest for unchanged sources."""
    if not manifest_path.exists():
        return
    previous = {entry["id"]: entry for entry in json.loads(manifest_path.read_text(encoding="utf-8"))["sources"]}
    for source in sources:
        earlier = previous.get(source.id)
        if earlier is None:
            continue
        if earlier["sha256"] != source.sha256:
            sys.exit(f"{source.id}: source content changed since the previous manifest; refusing to reuse its ID")
        if earlier["split"] != source.split:
            print(f"warning: {source.id} would move {earlier['split']} -> {source.split}; keeping {earlier['split']}",
                  file=sys.stderr)
        source.split = earlier["split"]
        source.split_origin = "pinned"


def assign_splits(sources: list[Source]) -> None:
    """Deterministic split by original recording, stratified by category.

    Called once per source set. Within each category, sources are ordered by
    content hash and every HELD_OUT_EVERY-th one is held out, so no derivative
    of a held-out recording can appear in the training set.
    """
    by_category: dict[str, list[Source]] = {}
    for source in sources:
        by_category.setdefault(source.category, []).append(source)
    for members in by_category.values():
        members.sort(key=lambda source: source.sha256)
        for index, source in enumerate(members):
            source.split = "held_out" if index % HELD_OUT_EVERY == HELD_OUT_EVERY - 1 else "train"


def fix_splits(sources: list[Source], assignments: dict[str, str]) -> None:
    """Put whole source sets in one split, for sets chosen for one purpose."""
    for source in sources:
        split = assignments.get(source.source_set)
        if split is None:
            continue
        if source.split_origin == "pinned" and source.split != split:
            sys.exit(f"{source.id}: already recorded as {source.split}; refusing to move it to {split}")
        source.split = split
        source.split_origin = "fixed_by_set"


# ---------------------------------------------------------------------------
# Generation


class GenerationError(RuntimeError):
    pass


def run(command: list[str]) -> None:
    result = subprocess.run(command, capture_output=True, text=True)
    if result.returncode != 0:
        raise GenerationError(f"{' '.join(command)}\n{result.stderr.strip()}")


def build_command(tools: Toolchain, variant: Variant, input_path: Path, output_path: Path, sample_rate: int) -> list[str]:
    other_rate = 48_000 if sample_rate == 44_100 else 44_100
    args = tuple(arg.replace("{rate}", str(sample_rate)).replace("{other_rate}", str(other_rate)) for arg in variant.args)
    variant = Variant(**{**variant.__dict__, "args": args})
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


def select_variants(pattern: str | None, processed: bool) -> list[Variant]:
    """Variants whose whole ID matches, plus every parent they are made from.

    Processed copies are left out unless asked for: they double the corpus.
    """
    if processed:
        pattern = "|".join([re.escape(variant.id) for variant in ALL_VARIANTS if variant.processing] + ["lossless_flac"]
                           + [f"(?:{pattern})"] * bool(pattern))
    if not pattern:
        return [variant for variant in ALL_VARIANTS if not variant.processing]
    wanted = {step.id for variant in ALL_VARIANTS if re.fullmatch(pattern, variant.id) for step in ancestry(variant)}
    if not wanted:
        sys.exit(f"No variant matches {pattern!r}")
    return [variant for variant in ALL_VARIANTS if variant.id in wanted]


def generate_for_source(tools: Toolchain, source: Source, output: Path, force: bool,
                        variants: list[Variant]) -> list[dict]:
    source_dir = output / "files" / source.id
    work_dir = output / "work" / source.id
    source_dir.mkdir(parents=True, exist_ok=True)
    work_dir.mkdir(parents=True, exist_ok=True)

    # A single PCM intermediate keeps every encoder fed identical samples.
    # Its bit depth matches the source, and an excerpt is cut here if requested.
    pcm = work_dir / "source.wav"
    trim = (["-ss", f"{source.excerpt_start:g}", "-t", f"{source.excerpt_length:g}"]
            if source.excerpt_start is not None else [])
    resample = ["-ar", str(source.sample_rate)] if source.is_resampled else []
    pcm_command = [tools.ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                   "-i", str(source.path), *trim, *resample, "-map_metadata", "-1", "-c:a", source.pcm_codec, str(pcm)]
    # Intermediates are created lazily, only when a missing output needs them,
    # so a rerun after --clean-work does not decode anything it can skip.
    produced: set[Path] = set()

    def ensure(path: Path, command: list[str]) -> None:
        if path not in produced and (force or not path.exists()):
            run(command)
        produced.add(path)

    decoded: dict[tuple[str, int], Path] = {}
    decode_commands: dict[tuple[str, int], list[str]] = {}
    entries: list[dict] = []
    outputs: dict[str, Path] = {}

    for variant in variants:
        if variant.codec == "he_aac_v2" and source.dual_mono:
            # Parametric stereo has no meaningful stereo image to code.
            continue
        if variant.parent and variant.parent not in outputs:
            continue

        parent_key = (variant.parent or "", variant.parent_offset_samples)
        destination = source_dir / f"{source.id}__{variant.id}.{variant.extension}"
        if variant.parent:
            parent_output = outputs[variant.parent]
            if not variant.direct_from_parent:
                # Decode the parent once to 16-bit PCM and reuse it.
                if parent_key not in decoded:
                    offset = variant.parent_offset_samples
                    decoded_path = work_dir / f"{variant.parent}{f'_offset{offset}' if offset else ''}.wav"
                    trim_head = ["-af", f"atrim=start_sample={offset}"] if offset else []
                    decode_command = [tools.ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
                                      "-i", str(parent_output), *trim_head, "-c:a", "pcm_s16le", "-ar", str(source.sample_rate),
                                      str(decoded_path)]
                    decoded[parent_key] = decoded_path
                    decode_commands[parent_key] = decode_command
                input_path = decoded[parent_key]
            else:
                input_path = parent_output
        else:
            input_path = pcm

        command = build_command(tools, variant, input_path, destination, source.sample_rate)
        if force or not destination.exists():
            if variant.parent and not variant.direct_from_parent:
                ensure(input_path, decode_commands[parent_key])
            elif not variant.parent:
                ensure(pcm, pcm_command)
            temporary = destination.with_name(destination.stem + ".partial." + variant.extension)
            run(build_command(tools, variant, input_path, temporary, source.sample_rate))
            temporary.replace(destination)
        outputs[variant.id] = destination

        info = probe(tools, destination)
        chain = ancestry(variant)
        entries.append({
            "id": f"{source.id}__{variant.id}",
            "path": str(destination.relative_to(output)),
            "sha256": sha256_of(destination),
            "source_id": source.id,
            "source_set": source.source_set,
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
            "processing": variant.processing,
            **ground_truth(variant),
            "ancestry": [
                {"variant": step.id, "codec": step.codec, "encoder": step.encoder,
                 "mode": step.mode, "quality": step.quality, "nominal_kbps": step.nominal_kbps,
                 "tool": step.tool, "tool_version": tools.versions[step.tool]}
                for step in chain
            ],
            "source_pcm_command": portable(pcm_command, output),
            "command": portable(command, output),
            "decode_command": (
                portable(decode_commands[parent_key], output)
                if variant.parent and not variant.direct_from_parent else None
            ),
        })
    return entries


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--sources", type=Path, action="append", required=True,
                        help="Read-only directory of trusted lossless originals; repeat for several source sets")
    parser.add_argument("--excerpt", action="append", default=[], metavar="SET=SECONDS",
                        help="Trim every source in SET to a fixed-length excerpt; repeatable")
    parser.add_argument("--clean-work", action="store_true",
                        help="Delete each source's intermediate WAVs once its files are generated")
    parser.add_argument("--output", type=Path, required=True, help="Writable corpus directory")
    parser.add_argument("--jobs", type=int, default=max(1, (os.cpu_count() or 4) - 2))
    parser.add_argument("--force", action="store_true", help="Regenerate files that already exist")
    parser.add_argument("--split", choices=["train", "held_out", "all"], default="all",
                        help="Only generate files for sources in this split; every source is still recorded")
    parser.add_argument("--assign-split", action="append", default=[], metavar="SET=SPLIT",
                        help="Put every source in SET in SPLIT (train or held_out); repeatable")
    parser.add_argument("--variants", metavar="REGEX",
                        help="Only generate variants whose whole ID matches, with the parents they need")
    parser.add_argument("--processed", action="store_true",
                        help="Generate the processed lossless copies, their parents and lossless_flac")
    parser.add_argument("--limit", type=int, help="Only process the first N sources (for smoke tests)")
    parser.add_argument("--every", type=int, default=1, metavar="N",
                        help="Only process 1 in N sources of each set, after splits are assigned")
    arguments = parser.parse_args()

    source_dirs = [path.expanduser().resolve() for path in arguments.sources]
    output = arguments.output.expanduser().resolve()
    for sources_dir in source_dirs:
        if output == sources_dir or sources_dir in output.parents:
            sys.exit("Output must not be inside a source directory.")
    if len({path.name for path in source_dirs}) != len(source_dirs):
        sys.exit("Source directories must have distinct names; the name is the source-set ID.")
    if arguments.every < 1:
        sys.exit("--every must be at least 1")
    variants = select_variants(arguments.variants, arguments.processed)
    excerpts: dict[str, float] = {}
    for spec in arguments.excerpt:
        name, _, seconds = spec.partition("=")
        if name not in {path.name for path in source_dirs} or not seconds:
            sys.exit(f"Invalid --excerpt {spec!r}; expected SET=SECONDS for a given source set")
        excerpts[name] = float(seconds)
    assignments: dict[str, str] = {}
    for spec in arguments.assign_split:
        name, _, split = spec.partition("=")
        if name not in {path.name for path in source_dirs} or split not in ("train", "held_out"):
            sys.exit(f"Invalid --assign-split {spec!r}; expected SET=train or SET=held_out for a given source set")
        assignments[name] = split
    output.mkdir(parents=True, exist_ok=True)

    tools = Toolchain.discover()
    sources: list[Source] = []
    for sources_dir in source_dirs:
        discovered = discover_sources(tools, sources_dir, excerpts.get(sources_dir.name))
        discovered = discovered[:: arguments.every]
        sources.extend(discovered[: arguments.limit] if arguments.limit else discovered)
    pin_previous_splits(sources, output / "manifest.json")
    fix_splits(sources, assignments)
    selected = [source for source in sources if arguments.split in ("all", source.split)]
    print(f"{len(selected)} of {len(sources)} sources, {len(variants)} variants each, {arguments.jobs} jobs")

    entries: list[dict] = []
    failures: list[str] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=arguments.jobs) as pool:
        futures = {pool.submit(generate_for_source, tools, source, output, arguments.force, variants): source for source in selected}
        for completed, future in enumerate(concurrent.futures.as_completed(futures), start=1):
            source = futures[future]
            try:
                entries.extend(future.result())
                if arguments.clean_work:
                    shutil.rmtree(output / "work" / source.id, ignore_errors=True)
                print(f"[{completed}/{len(selected)}] {source.id} ({source.category}, {source.split})")
            except GenerationError as error:
                failures.append(f"{source.id}: {error}")
                print(f"[{completed}/{len(selected)}] {source.id} FAILED", file=sys.stderr)

    entries.sort(key=lambda entry: entry["id"])
    manifest = {
        "schema_version": CORPUS_SCHEMA_VERSION,
        "generator": "Tools/Corpus/build_corpus.py",
        "toolchain": tools.versions,
        "split_policy": (f"by original recording, within each source set, stratified by category, every "
                         f"{HELD_OUT_EVERY}rd source by hash held out; splits recorded in an earlier manifest are pinned"),
        "source_sets": {
            name: {"description": SET_DESCRIPTIONS.get(name, name),
                   "sources": sum(source.source_set == name for source in sources),
                   "excerpt_seconds": excerpts.get(name),
                   "excerpt_offset_fraction": EXCERPT_OFFSET_FRACTION if name in excerpts else None}
            for name in [path.name for path in source_dirs]
        },
        "sources": [
            {"id": source.id, "source_set": source.source_set, "file_name": source.path.name,
             "sha256": source.sha256, "title": source.title,
             "category": source.category, "split": source.split, "split_origin": source.split_origin,
             "sample_rate": source.sample_rate,
             "channels": source.channels, "bits_per_sample": source.bits_per_sample,
             "duration_seconds": round(source.duration_seconds, 3), "dual_mono": source.dual_mono,
             "excerpt": ({"start_seconds": source.excerpt_start, "duration_seconds": source.excerpt_length}
                         if source.excerpt_start is not None else None)}
            for source in sorted(sources, key=lambda source: source.id)
        ],
        "variants": [variant.id for variant in variants],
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
