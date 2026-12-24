# Bit Check — Development Plan

## Product Direction

Bit Check is a native macOS application for determining whether an audio file's claimed quality is credible, whether it has been transcoded or upconverted, and whether the file has technical defects that deserve review. The Xcode target and Swift module remain `BitCheck`.

The long-term ambition is to deliver broad, advanced audio-quality analysis within a focused, polished Mac experience. Spectral cutoff detection remains an important signal, but it is not the final product boundary. Bit Check should combine spectral, codec, container, temporal, integrity, and signal-quality evidence to reach the strongest defensible result.

The work is deliberately staged. Repository accuracy, testability, correctness, performance, and core macOS interaction come before expanding the detector.

---

## Product Principles

- **Advanced, multi-signal analysis**: do not limit the product to a single spectral threshold or heuristic.
- **Evidence-backed results**: expose the evidence behind a verdict and calibrate confidence against labelled material.
- **Defensive classification**: retain an inconclusive state where evidence conflicts, without making that the limit of the product's ambition.
- **Native Mac workflow**: fast drag and drop, keyboard support, clear batch results, restrained hierarchy, and useful Finder integration.
- **Safe by default**: analysis is read-only. Any later rename, move, or delete capability must be explicit and recoverable.
- **Local processing**: keep audio analysis on-device with no external service or package dependency.
- **Scalable batches**: library-sized imports must remain responsive, cancellable, and memory-bounded.

---

## Current Implemented Baseline

### Application

- Native SwiftUI macOS application with App Sandbox enabled
- File and folder selection plus drag-and-drop import anywhere in the window, with an overlay shown only while dragging
- Recursive discovery of supported audio files
- Native toolbar and a dense, single-line results table that fills the window: File, Format, Estimated Source, Verdict, and Integrity, with optional Cutoff and Confidence Score columns
- Verdict and Integrity shown as symbol, text, and colour together, derived from the typed verdict and the worst integrity finding; filenames and measurements stay neutral
- Short verdict labels in the table and inspector; the training CSV keeps the longer wording
- Detail inspector for the selected result: verdict and what it means, typed source estimate, integrity findings, stream properties, measured bandwidth, detailed evidence, and spectrogram access
- Finder reveal action
- Results CSV export of the rows the table shows, in its order, with files that have no result marked as such
- Training CSV export
- Separate spectrogram windows keyed by file path

### Analysis

- Native decoding through `AVAudioFile`
- `Accelerate`/vDSP real FFT processing
- 8192-sample Hann windows with 50% overlap
- Power-spectrum averaging based on Welch's method
- Gradient, cumulative-energy, and noise-floor cutoff estimates fused by median
- Shelf sharpness, segment stability, high-band energy, spectral flatness, and method-agreement features
- Provisional codec-specific cutoff-to-bitrate mappings
- Provisional weighted confidence model
- Lossless-container decisions from bandwidth-edge evidence: floor-relative band edge, shelf depth, an abrupt-shelf test robust to decaying decoder residue, and resampler stop-band detection so upsampled masters are judged inside their source band
- Transient-bandwidth confirmation for lossless containers whose long-term edge is undecidable: loud frames that repeatedly carry content past the long-term edge and beyond 21 kHz, with no codec wall at the edge, mark the edge as a programme roll-off rather than a lossy low-pass
- Combined detector (bandwidth edge, transient bandwidth, SBR, and Opus intensity stereo) on the 7,546-file corpus (34 variants, adding Apple AAC 256 kbps-to-ALAC and LAME V0-to-FLAC transcodes), training split, synthetic test signals excluded: 4,918 files from 145 recordings. Genuine and upsampled files flagged as transcodes: 1.4% (6/435). Confirmed by the authentic verdict: 76.6% (333/435). Transcode recall: 69.4% (1104/1591), or 76.3% (1104/1446) excluding the 145 undecodable direct MP3-to-FLAC files; precision 99.5%. Near-transparent AAC 256 kbps and LAME V0 transcodes reach the authentic verdict in 73.4% (213/290), so that verdict reads "Lossless or high-bitrate lossy"; no transcode from any other source reaches it (0/1,301).
- Held-out split, scored once on 2026-12-01 after tuning, with the same detector and exclusions: 2,408 files from 71 recordings never used for tuning. Genuine and upsampled files flagged as transcodes: 1.4% (3/213). Confirmed by the authentic verdict: 73.7% (157/213). Transcode recall: 68.3% (532/779), precision 99.4%. Near-transparent transcodes reaching the authentic verdict: 65.5% (93/142). Two other transcodes reached it (0.3%, 2/637), both MP3 320 kbps-to-FLAC copies of quiet solo brass recordings, which the "high-bitrate lossy" wording still covers. Opus tier estimates generalise less well than on training (exact for 61–75% of files per variant, against 79–85%). HE-AAC tiers remain exact for 96–99%. Synthetic test tones, excluded from these figures, can pass lossy-to-lossless transcodes as authentic.
- Encoded codec inspection separated from filename container extension, including the AAC profile (AAC-LC, HE-AAC v1, HE-AAC v2) read from the stream's layered format list
- Signal-level Spectral Band Replication detection: QMF-grid-locked fine-structure correlation between high and low bands locates the SBR crossover, which replaces the cutoff for HE-AAC tier estimation in any container, so HE-AAC-to-lossless transcodes are caught with an HE-AAC source estimate
- Signal-level Opus detection from CELT intensity stereo: per-frame inter-channel level differences that become flat exactly at a CELT band edge reveal the shared-shape intensity region, whose start band follows the encoder's bitrate thresholds. This catches Opus-to-lossless transcodes and replaces the uninformative fullband cutoff for Opus tier estimation
- Five-region sampling for long tracks and all-channel power-domain analysis
- Per-method cutoff evidence retained through classification and training export
- Nearest-tier granular bitrate output for every valid cutoff, with continuous distance-weighted confidence instead of unlabelled gaps between reference ranges
- Explicit verdict classes for likely authentic, likely transcoded, lossy as expected, technically defective, and inconclusive results
- Runtime-generated native AAC, ALAC, FLAC, and AAC-to-ALAC corpus cases derived from a known deterministic broadband source
- A read-only external-corpus evaluator plus a default-on, user-controllable, memory-bounded full-stream pass for unreadable, truncated and failing streams, declared-versus-decoded duration, clipping as a share of programme time, 4× oversampled true peak, and long silence
- A native MPEG audio frame check that finds sync losses and frames missing against the Xing, Info or VBRI count, which the system decoder conceals
- MP3 peaks marked as lower bounds when the system decoder has clamped them at full scale
- Integrity findings graded as defect, warning, or information, with documented thresholds; only defects override the spectral verdict
- Bounded concurrent batch analysis with progress, cancellation, stable incremental row updates, and per-file failure isolation
- Per-window temporal cutoff percentiles, spread, and shelf-persistence evidence retained for encoder- and mode-specific modelling

Current codec cutoff tables, formulas, and thresholds are maintained in `CALCULATIONS.md`. They remain subject to corpus validation and replacement by codec-appropriate bandwidth models. The implementation treats these as absolute decoded bandwidths rather than scaling them with output sample rate.

### Spectrogram

- Logarithmic and linear frequency views
- Linear by default, with the choice remembered
- Perceptually even colour scale with a dBFS legend, calibrated against a full-scale tone
- Pointer readout of time, frequency, and level
- Accessible summary of length, bandwidth, and detected cutoff
- Detected-cutoff overlay, with row orientation tested against a known tone
- Outlined plot, with labelled and minor tick marks that adapt to the window size, the top frequency and exact length always labelled, and an optional grid
- Streamed decoding with images capped at 4,096 columns; long recordings merge FFT frames by per-bin maximum

### Verification status

- The application builds successfully with the current Xcode toolchain.
- The focused unit suite executes successfully: 104 tests covering the current foundation contracts, the explicit stream and source model, table and inspector content, filters and batch summary, list editing and undo, results export, imports, repeat analysis, batch and spectrogram status, spectrogram size, orientation, level, palette and axis ticks, native and externally encoded codec corpora, granular tier mapping, temporal evidence, lossless bandwidth-edge assessment, edge-wall and transient-bandwidth evidence, full-stream technical evidence, clipping grading, MPEG frame integrity, bounded concurrency, and cancellation.
- The unit-test target now contains deterministic coverage for codec routing, absolute bandwidth mapping, independent training labels, distributed window selection, all-channel analysis, cutoff fusion, generated PCM metadata, native AAC/ALAC/FLAC encoding and transcoding, verdicts, confidence caps, stable result identity, and technical-quality measurements. The UI-test target remains template-only.
- A read-only external corpus currently contributes 137 tracks: 56 filename-labelled bitrate mismatches, 39 composite technical-defect labels, and 42 unlabelled tracks. These are useful silver labels, not independent ground truth; the unlabelled group is excluded from scoring because it may include material added after the reference scan.
- The original gap-based mapping matched 14 of 56 precise bitrate labels. Reclassifying the retained cutoffs by the nearest granular tier maps 37 of 56 to the same tier, but performance remains highly uneven by label and is not a held-out result.
- A controlled ground-truth corpus is generated by `Tools/Corpus/build_corpus.py` from three read-only source sets: the 70 EBU SQAM recordings (44.1 kHz/16-bit, mostly solo acoustic material), 150 MUSDB18-HQ full-length modern mixtures (44.1 kHz/16-bit), and 3 Freischütz Digital orchestral stereo mixes (48 kHz/24-bit). MUSDB18-HQ and Freischütz recordings are trimmed to a 30-second excerpt starting 40% into each recording, and the excerpt is recorded in the manifest. The corpus holds 7,100 files across 32 variants, including libopus VBR at 64, 96, 128 and 160 kbps. Each file's manifest entry records the source hash, tool versions, exact commands (including the excerpt command), and full transcode ancestry. `Tools/Corpus/fetch_zip_members.py` extracts only the needed members of the published archives using HTTP range requests and verifies each member's CRC-32.
- Splits are assigned by original recording within each source set, stratified by category, and splits recorded in an earlier manifest are pinned, so no SQAM recording moved when the new sets were added. Training/held-out recordings: SQAM 48/22, MUSDB18-HQ 100/50, Freischütz 2/1.
- Baseline on the training split, excluding synthetic test signals (`Tools/Corpus/evaluate.py`, 3,766 files from 145 recordings): the SQAM results are unchanged. No genuine or upsampled lossless file reached `likely_authentic`; 12.4% (16/129) were flagged as transcodes and 40.7% (140/344) of disguised transcodes were detected.
- Dense modern mixes change the picture. On MUSDB18-HQ, 76.6% (613/800) of disguised transcodes are detected and none pass as authentic. However, 98 of 100 upsampled 96 kHz controls are flagged as transcodes, because a 44.1 kHz source's band edge inside a 48 kHz Nyquist is read as a lossy cutoff. Genuine FLAC/ALAC copies are flagged in 10.0% (20/200) and confirmed authentic in 3.0% (6/200). Many of those genuine files report fused cutoffs of 1.5–9 kHz, although their content above 20.5 kHz is intact; this is a cutoff-detection failure on dense material. Pooled across all training sets, the lossless false-positive rate is 31.0% (135/435), recall is 65.3% (757/1160), and transcode-verdict precision is 84.9%.
- Source-bitrate estimates fail for HE-AAC (all v1 64 kbps files map to 256 kbps on SQAM) and Opus (96 kbps maps to 192–256 kbps), and Apple AAC 128 kbps mostly maps to 160 kbps. (HE-AAC and Opus are addressed below.)
- The native 48 kHz set is very small (two training recordings) and orchestral only. No trustworthy openly licensed native 96 kHz full-mix source has been identified yet.
- Bandwidth-edge lossless discrimination, measured on SQAM only before the modern-mix sets were added (training split, same exclusions; the corpus now also includes HE-AAC variants, 1,278 files). Against the previous detector re-run on the same files: genuine and upsampled files flagged as transcodes fell from 12.4% (16/129) to 2.3% (3/129), all from one recording with a genuine 15.5 kHz shelf. Files confirmed authentic rose from 0% to 34.9% (45/129), led by speech (6/8) and voice (4/6) and including 15/43 upsampled masters. Transcode recall rose from 44.1% (169/383) to 65.0% (249/383) with 98.8% precision, and no transcode passed as authentic. On the original 26 variants recall rose from 40.7% to 61.9% (213/344). Source-bitrate labels for disguised 128 kbps transcodes improved (LAME 79.1% → 93.0% exact, FFmpeg AAC 83.7% → 93.0%). HE-AAC v1 (30/43 → 1/43) and Opus 96 kbps (30/43 → 24/43) transcodes are now inconclusive because their 20.2–20.5 kHz band limit overlaps genuine mastering filters.
- SBR detection, measured on SQAM only with its HE-AAC variants before the other branches were combined (training split): SBR is detected in 288 of 289 HE-AAC files across all five native variants and both FLAC transcodes, and in none of the 1,566 other files. HE-AAC tier estimates are exact for 97.4–100% of files per variant (v1 64 kbps: 0% → 100%; v2 32 kbps: 0% → 100%; v1 64 kbps → FLAC: 7.0% → 100%), and every HE-AAC → FLAC transcode now receives a `likely_transcoded` verdict (v1: 69.8% → 100%; v2: 100%). Transcode recall rose from 40.7% to 50.1% while the genuine-lossless false-positive rate stayed at 12.4% and every non-HE-AAC variant's verdicts and estimates are unchanged.
- Combined detector (bandwidth-edge lossless decisions plus SBR detection) on the full 30-variant corpus of 6,654 files, training split, synthetic test signals excluded: 4,338 files from 145 recordings. Genuine and upsampled files flagged as transcodes fell from 31.0% (135/435) in the multi-source baseline to 1.4% (6/435), and 24.1% (105/435) are confirmed authentic. Upsampled 96 kHz controls flagged as transcodes fell from 98 of 100 MUSDB18-HQ files to 2 of 145 across all sets. Transcode recall is 75.1% (977/1301), or 84.5% (977/1156) excluding the 145 undecodable direct FFmpeg MP3-to-FLAC files, with 99.4% precision, and no transcode passed as authentic. Every HE-AAC v1/v2-to-FLAC transcode is flagged, and HE-AAC tier estimates are exact for 97.9–100% of files per variant. Remaining gaps: Opus 96 kbps-to-FLAC transcodes are detected in only 18.6% (27/145) and Opus bitrates map to 192 kbps; MP3 320 kbps-to-FLAC transcodes are detected in 73.1%; Apple AAC 128 kbps still maps mostly to 160 kbps; and most genuine files, including 77% of MUSDB18-HQ copies and all native 48 kHz recordings, remain inconclusive.
- Opus intensity-stereo detection, combined detector, full corpus of 7,100 files across 32 variants (Opus 64 and 128 kbps added), training split, synthetic test signals excluded: 4,628 files from 145 recordings. On the 4,338 files shared with the previous run, every non-Opus verdict and estimate is unchanged. Opus 96 kbps-to-FLAC transcodes flagged rose from 18.6% (27/145) to 91.7% (133/145), with an exact source tier for 73.1% (106/145, previously 0%); intensity stereo is detected in 114 of them. Opus tier estimates are now exact for 80.7% at 64 kbps, 84.8% at 96 kbps (previously 0%), 78.6% at 128 kbps, and 78.6% at 160 kbps (previously 0%; every stereo Opus stream previously mapped to 192 kbps). Overall transcode recall rose from 75.1% (977/1301) to 83.2% (1083/1301). The genuine-lossless false-positive rate is unchanged at 1.4% (6/435), precision at 99.4%, and still no transcode passes as authentic.
- Transient-bandwidth confirmation, added to the combined detector and measured on the same training split (the corpus now also holds Opus 64/128 kbps lossy variants, which do not affect lossless-container results). Genuine and upsampled files confirmed authentic rose from 24.1% (105/435) to 76.6% (333/435): MUSDB18-HQ 20.0% → 88.7%, SQAM 34.9% → 47.3%, Freischütz 0% → 100% (6/6); by category, modern mixes 22% → 94%, orchestral 48 kHz 0/4 → 4/4, solo instruments 37.5% → 58.3%, music excerpts 10% → 20%, while pop (0/4), speech (6/8) and voice (4/6) are unchanged; upsampled 96 kHz controls 21.4% → 68.3%. Only inconclusive genuine and upsampled verdicts changed (228 files); the false-positive rate (1.4%, 6/435), transcode recall (75.1%), precision (99.4%) and every lossy verdict are unchanged, and no transcode passed as authentic. Of 326 training-split transcodes that received transient evidence, none met all three conditions; the eight closest each failed one by a wide margin (a ≥30 dB wall, or a peak frame edge ≤20.1 kHz). Every decoded lossy file from an encoder that low-passes at or below ~20.5 kHz (MP3 128–320, V2, V5, AAC 128, Opus 64–160, HE-AAC; 723 files) would also stay unconfirmed. Near-transparent AAC 256 kbps and LAME V0 decodes would not, and the corpus does not yet contain those transcodes.
- All 43 training-split direct FFmpeg MP3-to-FLAC files are unreadable by Apple's decoder because of their tiny fixed block size; they now fail analysis cleanly instead of terminating the application.
- The held-out split has now been used once. Any further tuning makes it a training set; a fresh held-out set requires new source recordings. Runtime-generated fixtures provide regression evidence but are not a calibration set.
- The current detector is therefore an implemented experimental baseline, not a calibrated final engine.

---

## Known Issues to Resolve

### Correctness

- Lossless-container transcodes are still tiered on the MP3 reference ladder. The source estimate now records the codec as unknown and names the ladder, but no codec-neutral ladder exists yet.
- A file's ADPCM or µ-law stream in a WAV container is analysed as lossless (the extension decides), although its stream codec is recorded as neither PCM nor lossless.
- Confidence scores are heuristics without empirical calibration. The app shows them out of 100, not as percentages, and only beside a verdict that supports a source estimate.
- Codec routing recognises the encoded stream independently from the container and exposes the AAC profile, but still groups other codec families broadly (for example, MP3 encoder and Opus mode are not distinguished).
- Channel and window disagreement contributes to stability but is not yet preserved as explicit per-channel evidence.
- A native Apple AAC file encoded at 128 kbps retains an approximately 18.7 kHz cutoff and currently maps to the provisional 192 kbps AAC bucket, demonstrating that cutoff-only bitrate tiers are not encoder-independent.
- Lossless material whose content ends between 20.3 and 21 kHz stays inconclusive unless its loud frames exceed 21 kHz: steep mastering filters there match the band limit of HE-AAC v1, Opus, and some MP3 320 kbps encodes. Genuine recordings that carry a real sub-20 kHz shelf are still flagged as transcodes.
- Transient-bandwidth confirmation cannot exclude near-transparent sources. AAC 256 kbps and LAME V0 do not low-pass below 21 kHz at 44.1 kHz, and about three quarters of their decodes would be confirmed as authentic (about a third already were under the long-term edge rule). The corpus needs AAC 256 and V0 lossless transcodes, and an artefact-based test for them.
- HE-AAC crossover tiers are measured from Apple's encoder at 44.1 kHz only; other encoders and 48 kHz streams use different crossover tables. Parametric Stereo is not yet detected from the signal, so a transcode cannot be attributed to v1 or v2 and receives the combined tier ladder.
- Opus tiers come from the CELT intensity-stereo layout, which needs stereo content: mono and near-mono Opus files (about 9% of each training variant) still fall back to the uninformative 192 kbps cutoff tier. Above 134 kbps the layout only bounds the bitrate from below, so 160 kbps-to-lossless transcodes are rarely detected and higher Opus rates read as 160 kbps. The tier table is calibrated on libopus VBR at 64–160 kbps only.

### Performance and resilience

- Spectral measurements of AAC and HE-AAC streams shift slightly with unrelated changes to memory allocation: a single unused allocation in sample loading moved cutoff, stability and confidence values on 19 of 20 AAC files, and occasionally a confidence percentage. Other codecs are unaffected, and no verdict or source label changed across the controlled corpus. The source of the sensitivity (decoder output or vector arithmetic) is not yet located.
- Batch analysis is bounded to at most four concurrent files and supports cancellation, but it does not yet persist interrupted queue state across application launches.
- Spectrogram rendering streams the file in chunks and caps each image at 4,096 × 1,024 one-byte pixels, so memory no longer grows with duration or sample rate. Render time still grows linearly with duration because every FFT frame is computed.
- Full-stream technical checks participate in the normal result path by default and can be disabled from the Analysis menu. Unreadable streams, decode failures, empty streams, material duration shortfalls and more than one second of missing MPEG frames are defects that override the verdict. Clipping over at least 5% of programme time, MPEG sync loss and smaller frame shortfalls are warnings. Lighter clipping, inter-sample peaks on lossless streams and long silence are informational. Warnings and information never change the verdict. Results carry the findings as data for the inspector. The Integrity column shows the worst finding, "Clear" when every check ran to completion and found nothing, and "Not checked" otherwise.
- A header that understates the stream length cannot be detected: the system decoder stops at the declared length. Truncated WAV and ADTS files also look intact, because the decoder derives their length from the bytes present.

### Product and project consistency

- The app icon set has no artwork.

---

## Staged Roadmap

### Stage 0 — Repository and product cleanup

- [x] Present the product as **Bit Check** while retaining `BitCheck` for the target, module, bundle identifier, and source symbols
- [x] Set and document macOS 14 as the compatibility floor
- [x] Remove stale legacy-script references from public documentation
- [x] Stop bundling development-only Markdown as an application resource
- [x] Remove the apparent self-reference from the Xcode project
- [ ] Add complete application icon artwork
- [x] Give results stable file-based identity
- [x] Align `README.md`, `PLAN.md`, and `CALCULATIONS.md` with what is actually implemented

### Stage 1 — Validation infrastructure

- [x] Expose narrow testable analysis seams without moving signal work onto the main actor
- [x] Replace the template unit test with deterministic coverage for codec routing, mapping, labels, sampling, all-channel analysis, and result identity
- [x] Add focused cutoff-fusion, metadata extraction, confidence, and verdict tests
- [x] Add runtime-generated native AAC, ALAC, FLAC, and AAC-to-ALAC cases from a deterministic known source
- [x] Add an opt-in read-only external filename-labelled corpus evaluator
- [x] Add test-only runtime-generated LAME MP3 and Opus CBR/VBR cases when the external encoders are available
- [x] Build a reproducible controlled ground-truth corpus with a provenance manifest (LAME CBR/VBR, FFmpeg and Apple AAC-LC, Apple HE-AAC v1/v2, Opus, FLAC/ALAC controls, upsampled controls, and lossless and lossy disguised transcodes)
- [x] Add dense modern full mixes (MUSDB18-HQ) and an initial native 48 kHz/24-bit source set to the controlled corpus
- [ ] Expand the controlled corpus with WAV/AIFF containers, ABR modes, additional encoders, more native 48 kHz material, and native 96 kHz sources
- [ ] Stop treating band-limited upsampled masters as transcodes, and fix low fused cutoffs on dense modern mixes
- [ ] Cover CBR, ABR, VBR, encoder-defined low-pass settings, mono/stereo, bit depth, and common sample rates
- [x] Create initial independently labelled genuine-lossless and AAC-to-lossless transcode material from a deterministic known source
- [x] Keep training and evaluation sets separate, split by original recording
- [x] Record precision, recall, confusion matrices, and false-positive rates by codec and source class
- [ ] Derive confidence calibration from held-out results rather than hand-selected percentages

### Stage 2 — Correct analysis foundations

- [x] Identify codec and container separately using stream metadata rather than extensions
- [x] Represent claimed bitrate, average encoded bitrate, PCM data rate, sample rate, bit depth, channels, and duration explicitly
- [x] Replace proportional sample-rate scaling with provisional absolute bandwidth models
- [x] Analyse every decoded channel in the power domain without phase cancellation
- [x] Sample multiple regions across the complete track
- [x] Introduce explicit result classes for likely authentic, likely transcoded, lossy as expected, technically defective, and inconclusive outcomes
- [x] Separate detected bandwidth from estimated source bitrate and source-codec hypotheses
- [x] Preserve individual gradient, cumulative-energy, and noise-floor cutoffs plus spread and agreement
- [x] Correct the training-label contract so only independent labels are trainable

### Stage 3 — Batch performance and spectrogram resilience

- [x] Move file discovery and metadata reads off the main actor
- [x] Add bounded task-group concurrency appropriate to Apple silicon
- [x] Add progress, cancellation, and per-file failure isolation
- [x] Update individual results without replacing stable collection identity
- [x] Bound spectrogram width and aggregate FFT frames into display columns
- [x] Avoid retaining duplicate full-resolution intensity and pixel buffers
- [x] Benchmark large folders, long recordings, and high-sample-rate material

Benchmark, 2026-12-01, Apple M4 (10 cores, 16 GB), measured with the opt-in `performanceBenchmark()` test in the Debug test build, one process per case. Material is synthetic stereo pink noise low-passed at 16 kHz, encoded as FLAC (16-bit at 44.1 kHz, 24-bit at 96 and 192 kHz). Peak is the process's peak physical footprint, including about 63 MB for the test host.

| Case | Before: wall / peak / image width | After: wall / peak / image width |
|---|---|---|
| Spectrogram, 3 min, 44.1 kHz | 5.8 s / 250 MB / 15,500 px | 1.2 s / 75 MB / 4,096 px |
| Spectrogram, 70 min, 44.1 kHz | 136.7 s / 4,394 MB / 361,754 px | 4.2 s / 75 MB / 4,096 px |
| Spectrogram, 30 min, 96 kHz | 125.8 s / 4,109 MB / 337,497 px | 5.2 s / 75 MB / 4,096 px |
| Spectrogram, 15 min, 192 kHz | 123.4 s / 4,104 MB / 337,497 px | 4.9 s / 75 MB / 4,096 px |
| Spectrogram, 60 min, 192 kHz | not run (projected above 16 GB) | 16.7 s / 77 MB / 4,096 px |
| Batch, 200 × 3 min, 44.1 kHz, default deep pass | 86.5 s / 298 MB | 87.3 s / 292 MB |

The spectrogram changes do not touch analysis, so batch time and memory are unchanged within noise. Batch throughput (about 2.3 files/s at four concurrent files) is dominated by the full-stream deep pass.

### Stage 4 — Native macOS workflow

- [x] Move adding, analysing, and cancelling into a native toolbar workflow
- [x] Keep only everyday actions in the toolbar, in working order, with the rest in the menu bar
- [x] Simplify the main table to the most decision-relevant columns
- [x] Add a detail inspector for codec metadata, evidence, confidence, and spectrogram access
- [x] Colour only Verdict and Integrity, from typed results, always with a symbol and text
- [x] Let the table fill the window, with one empty state and a drop overlay
- [x] Add verdict and integrity filters, filename search, and a compact batch summary
- [x] Add File and View menu commands with keyboard shortcuts
- [x] Support double-click and Space for fast inspection
- [x] Add accessible non-colour verdict labels
- [x] Show a source estimate and its score only where the verdict supports them
- [x] Analyse only unfinished files by default, with separate commands to repeat
- [x] Remove files and clear the list with undo, and copy results as text
- [x] Show folders, search them, and filter to the files needing review
- [x] Report import progress and skipped formats, and let an import be cancelled
- [x] Keep the table order between refreshes, so lists of thousands of files stay responsive
- [x] Add accessible spectrogram summaries
- [x] Rebuild the spectrogram window: finer detail, even palette, adaptive axes, and a pointer readout
- [x] Show only a border for file drops, and leave the app name to the menu bar
- [x] Export the results list as a CSV file for spreadsheets
- [ ] Zoom into part of a spectrogram, and draw every channel
- [ ] Preserve a read-only workflow while considering later Finder tags

### Stage 5 — Advanced multi-signal detection

- [x] Detect HE-AAC/SBR from stream metadata and from the decoded signal, including after transcoding
- [x] Detect Opus/CELT ancestry from intensity stereo on the CELT band grid, including after transcoding
- [ ] Detect Parametric Stereo, CELT band folding in mono material, and other bandwidth-extension patterns
- [ ] Detect resampling and sample-rate upconversion evidence
- [ ] Model encoder- and mode-specific artefacts beyond a single cutoff frequency
- [x] Preserve per-window cutoff percentiles, spread, and shelf persistence across distributed regions
- [x] Detect clipping and sustained inter-sample peak risk where practical
- [x] Validate declared duration against decoded frame duration
- [x] Detect truncated, malformed, unreadable, and internally inconsistent streams where the system decoder exposes them
- [x] Implement raw full-stream evidence for decode errors, frame shortfall, sample clipping, peak amplitude, and long silence
- [x] Check MPEG audio frame structure natively for sync loss and frames missing against the header count
- [ ] Investigate codec residue, quantisation-noise, low-pass shape, pre-echo, and spectral-texture features
- [ ] Combine independent feature families through a calibrated classifier when the corpus supports it
- [ ] Add optional playback with navigation to suspicious regions
- [ ] Expand format support where native macOS decoding permits reliable analysis
- [ ] Evaluate explicit rename, move, copy, Finder-tag, and delete workflows only after safe result handling is mature

---

## Success Criteria

Bit Check is ready to make strong automatic claims when:

- labelled-corpus results demonstrate repeatable accuracy across codecs, modes, sample rates, and musical styles;
- false-positive rates are documented and acceptable for the displayed verdict strength;
- confidence values are calibrated against observed outcomes;
- high-sample-rate, ALAC/M4A, multichannel, VBR, SBR, naturally bandwidth-limited, and historical recordings have dedicated coverage;
- large batches remain responsive and cancellable;
- spectrogram rendering remains memory-bounded for long files; and
- users can understand why a file was flagged without reading implementation details.

---

## Repository Structure

```text
BitCheck.xcodeproj/       Xcode project
BitCheck/
  BitCheckApp.swift       Application entry point
  ContentView.swift       Interface, analysis engine, and spectrogram renderer
  Assets.xcassets/
BitCheckTests/            Unit-test target with deterministic foundation coverage
BitCheckUITests/          UI-test target; meaningful coverage pending
README.md                 User-facing overview and usage
CALCULATIONS.md           Current algorithm specification
PLAN.md                   Product direction, current state, and roadmap
```

---

## Building

```bash
xcodebuild -scheme BitCheck -destination 'platform=macOS' build | xcbeautify
```
