# Bitrate Calculation and Confidence Calibration

## Goal

Determine whether an audio file's claimed quality is genuine or whether it has been upconverted from a lower-quality lossy source (e.g. a 128 kbps MP3 re-encoded as 320 kbps or FLAC). Detection is based entirely on native spectral signal analysis — no dependency on the output of other tools.

---

## Core Physics

All common lossy codecs (MP3, AAC, Opus) apply a low-pass filter during encoding whose cutoff frequency is determined by the target bitrate. This "spectral shelf" is a permanent artefact baked into the decoded PCM — re-encoding at a higher bitrate or into a lossless container cannot restore the removed high-frequency content.

### MP3 (LAME) Cutoff Reference — 44.1 kHz

| Bitrate | Approx. cutoff | Cutoff ratio | Hz range |
|---------|---------------|--------------|----------|
| 32 kbps | ~4 kHz | 0.18 | 3500–4500 Hz |
| 64 kbps | ~11 kHz | 0.50 | 10500–11500 Hz |
| 96 kbps | ~14 kHz | 0.63 | 13500–14500 Hz |
| 128 kbps | ~16 kHz | 0.73 | 15500–16500 Hz |
| 160 kbps | ~17.5 kHz | 0.79 | 17000–18000 Hz |
| 192 kbps | ~19 kHz | 0.86 | 18500–19500 Hz |
| 224 kbps | ~19.5 kHz | 0.88 | 19200–19800 Hz |
| 256 kbps | ~20 kHz | 0.91 | 19800–20200 Hz |
| 320 kbps | ~20.25 kHz | 0.92 | 20000–20500 Hz |
| Lossless | ~Nyquist | ≥ 0.96 | — |

These ranges are treated as **absolute decoded bandwidths**. They are not scaled with the output sample rate: a 16 kHz shelf remains evidence at 16 kHz when a lower-rate source has been transcoded into a 44.1, 48, or 96 kHz file. The tables are provisional and still require encoder- and corpus-based calibration.

### AAC-LC Cutoff Reference — 44.1 kHz

| Bitrate | Approx. cutoff | Hz range |
|---------|---------------|----------|
| 64 kbps | ~13 kHz | 12500–13500 Hz |
| 96 kbps | ~15 kHz | 14500–15500 Hz |
| 128 kbps | ~16 kHz | 15500–17000 Hz |
| 160 kbps | ~17.5 kHz | 17000–18000 Hz |
| 192 kbps | ~19 kHz | 18500–19500 Hz |
| 256 kbps | ~20 kHz | 19800–20500 Hz |

### Opus Cutoff Reference — 44.1 kHz

| Bitrate | Approx. cutoff | Hz range |
|---------|---------------|----------|
| 64 kbps | ~11 kHz | 10000–12000 Hz |
| 96 kbps | ~13 kHz | 12000–14000 Hz |
| 128 kbps | ~15.5 kHz | 14000–17000 Hz |
| 160 kbps | ~18 kHz | 17000–19000 Hz |
| 192 kbps | ~19.5 kHz | 19000–20500 Hz |

---

## Signal Processing Pipeline

### 1. Sample Loading

```
frameBudget = min(file.length, sampleRate × 30)

if file.length ≤ frameBudget:
    regions = [the complete file]
else:
    regions = 5 evenly distributed ranges whose combined length is frameBudget

for each region:
    decode forward and discard frames until region.start
    decode every channel as PCM
    append each channel to its analysis buffer
    record the appended range as a region boundary
```

Regions are reached by decoding forward with a locally tracked read position rather than by seeking. `AVAudioFile` raises an uncatchable Objective-C exception when its decoder cannot seek or report its position, which happens with FLAC streams that use very small fixed block sizes (for example direct FFmpeg MP3-to-FLAC transcodes). Forward decoding turns such files into ordinary read failures instead of terminating the application.

Region boundaries are retained so an FFT window can never bridge two non-contiguous parts of the source. Analysing channels separately in the power domain preserves content that appears in only one channel and avoids phase cancellation from a premature mono mix.

### 2. Welch's Method — Power Spectral Density

```
fftLength = 8192
hopLength = fftLength × 0.50    // 50% overlap
freqBins  = fftLength / 2       // 4096 bins
candidateStarts = every valid hop-aligned start within each sampled region
segmentStarts   = at most 200 starts selected evenly across candidateStarts
transformCount  = 0

for each start in segmentStarts:
  for each decoded channel:
    windowed[i] = channel[start + i] × hannWindow[i]   for i in [0, fftLength)

    // Real FFT: reinterpret float buffer as complex pairs
    // windowed[0,1] → complex[0].re, complex[0].im  etc.
    vDSP_ctoz(windowed as DSPComplex*, stride=2, &split, stride=1, freqBins)
    vDSP.fft.forward(split)
    vDSP_zvabs(split, &magnitudes)                      // |FFT[k]|

    power[k] = magnitudes[k]²                          for k in [0, freqBins)
    averagedPower += power
    transformCount += 1

averagedPower /= transformCount

spectrumDb[k] = 10 × log₁₀(max(averagedPower[k], 1e-24))
smoothedDb    = movingAverage(spectrumDb, window = max(3, freqBins / 80))
```

**Why power averaging?** Averaging squared magnitudes (power) is mathematically correct (Welch's method). Averaging linear magnitudes before log conversion biases the estimate, as `E[log(x)] ≠ log(E[x])`.

**Why 8192 FFT?** Gives ~5.4 Hz/bin frequency resolution at 44.1 kHz — sufficient to distinguish adjacent bitrate tiers (the narrowest gap between tiers is ~300 Hz at 224/256 kbps). Using sampleRate as FFT length (previous approach) wasted computation without improving resolution.

---

## Multi-Method Cutoff Detection

Three independent methods are run in parallel, then fused by taking the **median**.

### Method A: Gradient (Steepest Spectral Descent)

```
step = max(4, freqBins / 200)      // ~0.5% of spectrum per derivative step

steepestDrop = 0
kneeIndex = 0

for i in [freqBins/20, freqBins × 19/20):   // search 5%–95% of spectrum
    drop = smoothedDb[i] - smoothedDb[min(i + step, freqBins - 1)]
    if drop > steepestDrop:
        steepestDrop = drop
        kneeIndex = i

if steepestDrop < 3.0 dB:
    cutoffA = (freqBins - 1) × frequencyResolution   // no clear shelf → near Nyquist
else:
    cutoffA = kneeIndex × frequencyResolution
```

The 3 dB minimum drop requirement prevents gradual natural high-frequency roll-off from being mistaken for a codec shelf.

### Method B: Cumulative Energy Ratio

```
cumulative[i] = Σ averagedPower[0..i]
totalEnergy   = cumulative[freqBins - 1]

cutoffB = first k where cumulative[k] ≥ 0.995 × totalEnergy
cutoffB = cutoffB × frequencyResolution
```

For lossy audio, 99.5% of energy lies below the shelf. For genuine lossless content, 99.5% energy extends close to Nyquist. The 0.995 threshold was chosen to sit comfortably between the two cases.

### Method C: Noise Floor Scan

```
noiseSlice = smoothedDb[freqBins × 0.95 .. freqBins]
noiseFloor = mean(noiseSlice)           // estimate noise from top 5% of bins
margin     = 10.0 dB
bandWidth  = max(4, freqBins / 50)      // ~500 Hz per band

scan from top downward in bands of bandWidth:
    bandMean = mean(smoothedDb[bandStart .. bandEnd])
    if bandMean > noiseFloor + margin:
        cutoffC = bandEnd × frequencyResolution
        break

if no band rises above the top-band reference:
    cutoffC = frequency of the final bin   // no distinct shelf; bandwidth reaches Nyquist
```

### Fusion

```
sortedCutoffs = sort([cutoffA, cutoffB, cutoffC])
fusedCutoffHz = sortedCutoffs[1]                            // median

cutoffSpread     = sortedCutoffs[2] - sortedCutoffs[0]      // Hz
meanDeviation    = mean(abs(cutoff - fusedCutoffHz))         // robust around median
cutoffAgreement  = 1 - normalized(meanDeviation, 0, 2000)   // 0..1
cutoffRatio      = fusedCutoffHz / nyquistHz
```

High `cutoffAgreement` is strong evidence for a well-defined spectral shelf. Agreement is centred on the median so one outlying method cannot erase agreement between the other two; full spread remains available as a diagnostic.

The analyser retains `cutoffA`, `cutoffB`, `cutoffC`, the fused cutoff, spread, mean deviation, and agreement as `CutoffEvidence`. These values flow into `AnalysisFeatures` and the training CSV so disagreements can be examined during corpus calibration instead of being lost after fusion.

---

## Shelf Sharpness

Measures how abruptly the spectrum drops at the fused cutoff.

```
fusedIndex = round(fusedCutoffHz / frequencyResolution)
width      = max(4, freqBins / 100)   // ~50 Hz wide measurement window

preBand  = smoothedDb[fusedIndex - width .. fusedIndex]
postBand = smoothedDb[fusedIndex + 2 .. fusedIndex + 2 + width]

preMean  = mean(preBand)
postMean = mean(postBand)
drop     = max(0, preMean - postMean)       // dB

shelfSharpness = normalized(drop, minValue=0, maxValue=20)   // 0..1
```

A genuine MP3 shelf drops 15–30 dB across a few hundred Hz. Natural high-frequency roll-off drops gradually over several kHz.

---

## Sub-Band Energy Analysis

Divides the spectrum into 8 logarithmically-spaced bands (at 44.1 kHz) and computes energy distributions.

| Band | Frequency range | Label |
|------|----------------|-------|
| 1 | 20–200 Hz | sub-bass |
| 2 | 200–500 Hz | bass |
| 3 | 500–1500 Hz | low-mid |
| 4 | 1500–4000 Hz | mid |
| 5 | 4000–8000 Hz | upper-mid |
| 6 | 8000–12000 Hz | presence |
| 7 | 12000–16000 Hz | brilliance |
| 8 | 16000–Nyquist Hz | air |

```
for each band b:
    loIdx = round(band.lo / binHz)
    hiIdx = round(band.hi / binHz)
    bandEnergy[b] = Σ averagedPower[loIdx..hiIdx]

// High-band energy ratio
lowEnergy         = Σ bandEnergy[0..5]      // bands 1–6
highEnergy        = Σ bandEnergy[6..7]      // bands 7–8
highBandEnergyRatio = highEnergy / max(lowEnergy, 1e-12)
```

Typical values:
- Genuine lossless: `highBandEnergyRatio > 0.01`
- 320 kbps MP3: `highBandEnergyRatio ≈ 0.005–0.01`
- 128 kbps MP3: `highBandEnergyRatio < 0.001`

### Air Band Spectral Flatness (Wiener Entropy)

Measures how noise-like the content is above 16 kHz. Genuine high-frequency audio content has higher flatness; synthesised or near-zero energy content has near-zero flatness.

```
airSlice = averagedPower[airLo .. freqBins]

geometricMean  = exp(mean(log(airSlice)))
arithmeticMean = mean(airSlice)

airBandFlatness = geometricMean / max(arithmeticMean, 1e-24)   // 0..1
```

---

## Lossless Discrimination

Replaces the previous single `cutoffRatio ≥ 0.92` threshold with a weighted multi-feature score.

```
losslessScore =
    0.25 × normalized(cutoffRatio, 0.90, 1.00)
  + 0.20 × (1 − shelfSharpness)
  + 0.20 × normalized(highBandEnergyRatio, 0.001, 0.02)
  + 0.15 × normalized(airBandFlatness, 0.01, 0.50)
  + 0.10 × (1 − cutoffAgreement)
  + 0.10 × (1 − segmentStability)

if losslessScore > 0.65  →  classify as lossless
else                     →  classify as upconverted lossy (use Hz-precision bucket mapping)
```

**Why the additional features?** A 320 kbps MP3 has `cutoffRatio ≈ 0.91–0.92`, dangerously close to the old 0.92 threshold. It also has low `highBandEnergyRatio`, high `shelfSharpness`, and high `cutoffAgreement`. Genuine lossless content may occasionally roll off naturally below 0.95 (especially in bass-heavy or recorded-in-poor-room material) but will score high on flatness and low on sharpness. The combined score separates these cases cleanly.

---

## Hz-Precision Bitrate Classification

Classification uses distance-weighted scoring over absolute Hz threshold ranges. `sampleRate` is retained in the current API but deliberately does not rescale the ranges.

```
func classifyContinuous(cutoffHz, sampleRate):
    if cutoffHz is not finite or cutoffHz ≤ 0:
        return ("unknown", 0)

    nearest = bucket whose centre has the smallest absolute distance from cutoffHz
    spread  = max(100 Hz, (nearest.hi - nearest.lo) × 0.55)
    score   = exp(-|cutoffHz - nearest.center| / spread)
    score   = clamp(score, 0.30, 0.99)

    return (nearest.label, score)
```

The named tiers form the product's granular bitrate vocabulary. A valid cutoff always receives the nearest tier, while distance continuously reduces confidence; falling into a narrow gap between provisional ranges no longer erases the estimate. The bucket centres and ranges remain provisional until validated against independently generated, encoder-diverse material.

---

## Spectral Band Replication (HE-AAC)

### Stream profile

For AAC files the stream's object type is read before any signal analysis. The data format of an HE-AAC stream describes only its AAC-LC core (`aac `, at half the output sample rate), so the analyser reads the AudioToolbox format list, whose first entry is the richest decodable layer: `aacp` (`kAudioFormatMPEG4AAC_HE_V2`) → HE-AAC v2, `aach` (`kAudioFormatMPEG4AAC_HE`) → HE-AAC v1, `aac ` → AAC-LC. The profile is reported as the file's codec name.

### Why cutoffs fail

HE-AAC codes the low band with an AAC-LC core at half the sample rate (so the core cannot exceed fs/4) and reconstructs the high band with Spectral Band Replication: each high-band subband of a 64-band complex QMF bank is a copy ("patch") of a lower subband, rescaled to a transmitted coarse time/frequency envelope, with added noise and sinusoids (ISO/IEC 14496-3; Dietz, Liljeryd, Kjörling and Kunz, AES 112th Convention, 2002). The decoded bandwidth therefore reaches the SBR stop frequency (about 19–20.5 kHz) regardless of bitrate, and a cutoff-based estimate reads it as a high-bitrate encode.

### Replication signature

A complex-exponential-modulated QMF patch translates content by an integer number of QMF bands, each fs/128 wide. With a 2048-point FFT at the same sample rate, one QMF band is exactly 16 bins at any rate, so a replicated region's **fine structure** (spectrum with its smooth envelope removed) repeats the low band at lags that are exact multiples of 16 bins. Natural harmonic structure also repeats, but at pitch-dependent lags that drift over time and are not locked to that grid; transform-domain folding (for example Opus/CELT band folding) copies at lags that are not QMF multiples.

```
frames      = up to 400 non-overlapping 2048-sample windows from the sampled regions
x[n]        = mean of all channels (HE-AAC v2 channels share one mono core)
L_f(k)      = 10·log10(|FFT(hann · x)|² + 1e-20) − 20·log10(Σ hann)      // dBFS
fine_f(k)   = L_f(k) − movingAverage(L_f, 33 bins)(k)                       // remove envelope

floor       = max(P5 over all L, P90(frame peaks) − 100 dB, −174 dBFS)
active(f,w) = mean L_f over window w > floor + 10 dB, and frame peak > −114 dBFS

For each QMF band b = 8 … 61 (target window: bins 16b … 16b+31):
    C(b, ℓ)    = mean over frames where target and source are active (≥ 8 frames) of
                 corr(fine_f[16b …], fine_f[16b − ℓ …])          // centred, 32 bins
    grid(b)    = max over m = 4 … b−2 of C(b, 16m)
    offGrid(b) = max over m of C(b, 16m ± 8)                       // half a QMF band off
    replicated(b) = grid(b) ≥ 0.30  and  grid(b) − offGrid(b) ≥ 0.12
```

The regional gate matters: re-quantising a decoded stream to 16 bits buries low-level replicated detail under a white noise floor, and decoded floating-point silence carries numerical structure that is not audio.

### Crossover and decision

The crossover (SBR start frequency) is the band that best separates non-replicated bands below from replicated bands above — a step fit maximising `Σ_{b<x} −v_b + Σ_{b≥x} v_b` with `v_b = ±1` — restricted to `x ≤ 32` (fs/4), because the half-rate core cannot cross over higher.

```
crossoverHz        = x · fs / 128
replicatedFraction = replicated bands ≥ x / measurable bands ≥ x
correlationMargin  = mean(grid − offGrid) over measurable bands ≥ x
belowFraction      = replicated bands < x / measurable bands < x

detected = replicatedFraction ≥ 0.60 and replicatedBands ≥ 8
           and correlationMargin ≥ 0.13 and belowFraction ≤ 0.35

confidence = 0.55 + 0.40 × (0.5·norm(replicatedFraction, 0.60, 0.90) + 0.5·norm(correlationMargin, 0.13, 0.35))
```

When SBR is detected it overrides the cutoff path in any container: the crossover is classified instead of the cutoff, the lossless score is not consulted, and the SBR confidence replaces the shelf-based confidence (which describes a lowpass that SBR streams do not have). A stream declared HE-AAC with no measurable replication (near-silent material) claims no tier.

### Crossover → bitrate tiers (Apple HE-AAC, 44.1 kHz)

The core bandwidth, and so the crossover, rises with the bitrate available per coded channel. HE-AAC v2 codes one core channel plus Parametric Stereo, so it reaches a given crossover at roughly half the stereo bitrate. Measured on the training split (crossover in QMF bands of 344.5 Hz, modal value):

| Variant | Modal crossover | Hz |
|---|---|---|
| HE-AAC v2 24 kbps | 20 | 6.89 kHz |
| HE-AAC v1 32 kbps | 23 | 7.92 kHz |
| HE-AAC v2 32 kbps | 25 | 8.61 kHz |
| HE-AAC v1 48 kbps | 26 | 8.96 kHz |
| HE-AAC v1 64 kbps | 28 | 9.65 kHz |

Apple's crossover saturates at band 28 for v1 at 56–80 kbps and for v2 at 40–48 kbps, so those rates share the top tier.

| Profile | Tier boundaries (crossover Hz) |
|---|---|
| Declared HE-AAC v1 | < 8785 → 32 · 8785–9130 → 48 · ≥ 9130 → 64 kbps |
| Declared HE-AAC v2 | < 7407 → 24 · 7407–9130 → 32 · ≥ 9130 → 48 kbps |
| Unknown (transcode) | < 7407 → 24 · 7407–8785 → 32 · 8785–9130 → 48 · ≥ 9130 → 64 kbps |

Labels carry the profile (`64 kbps HE-AAC v1`, `32 kbps HE-AAC v2`, or `64 kbps HE-AAC` when the stream no longer declares it). Tier score is `clamp(exp(−|crossover − centre| / 690 Hz), 0.30, 0.99)` — two QMF bands of spread. The boundaries are specific to Apple's encoder at 44.1 kHz; other encoders choose different crossover tables.

### Opus band folding (investigated, not used)

Opus 96 kbps reports the same ~20 kHz bandwidth as Opus 160 kbps because CELT fills under-allocated high bands by folding lower-band spectral shape. The same fine-structure correlation shows this folding — high correlation at lags that are not QMF multiples above ~12–15 kHz for 48–128 kbps encodes and none at 160 kbps — but the onset is content-dependent and does not rise monotonically with bitrate, so it does not yet support a tier mapping.

---

## Full-Stream Technical Evidence

A default-on full-stream pass exposes raw evidence for technical-quality evaluation and can be disabled from the Analysis menu. It shares the bounded, cancellable batch scheduler with spectral analysis; cancellation is checked between decode chunks.

```
chunkFrames = 32768

while decoded frames remain:
    decode one PCM chunk for every channel
    decodedFrames += chunk.frameLength
    peakAmplitude = max(peakAmplitude, max(abs(samples)))
    clippedSamples += count(abs(sample) ≥ 0.999)

    framePeak = maximum absolute sample across channels for each frame
    longestSilentFrames = longest consecutive run where framePeak < 0.001  // below -60 dBFS

clippingRatio        = clippedSamples / (decodedFrames × channelCount)
longestSilence       = longestSilentFrames / sampleRate
durationShortfall    = max(0, declaredFrames - decodedFrames) / sampleRate
durationShortfallPct = max(0, declaredFrames - decodedFrames) / declaredFrames
```

A full-read error is technical defect evidence. A duration shortfall must exceed both one second and 0.5% of the declared frames to avoid normal codec padding. Either condition can override the spectral verdict. Clipping and silence are retained as measurements rather than converted directly into a defect verdict: both are programme-dependent, and the available composite labels do not reveal which user-configurable check produced them.

---

## Per-Segment Stability

Stability measures how consistently the cutoff is detected across sampled windows and decoded channels, using the gradient method for each channel/window transform.

```
for each sampled window and channel:
    segmentCutoffRatios.append(gradientCutoff(segment) / nyquistHz)

mean = average(segmentCutoffRatios)
variance = average((ratio - mean)² for ratio in segmentCutoffRatios)
stdDev = sqrt(variance)

segmentStability = clamp(1 - (stdDev / 0.12), 0, 1)

sortedCutoffs = sort(segmentCutoffHz)
temporalP10   = percentile(sortedCutoffs, 0.10)
temporalMedian = percentile(sortedCutoffs, 0.50)
temporalP90   = percentile(sortedCutoffs, 0.90)
temporalSpread = temporalP90 - temporalP10

shelfPersistence = count(abs(segmentCutoffHz - fusedCutoffHz) ≤ 1000 Hz)
                   / segmentCutoffCount
```

A codec shelf at a fixed frequency produces low standard deviation, narrow percentile spread, and high shelf persistence. Natural content without a shelf produces a broader, less persistent distribution. The percentile and persistence fields are retained through `AnalysisFeatures` and CSV export for future encoder- and mode-specific classification; they do not yet alter the bitrate tier directly.

---

## Confidence Model

```
highBandSuppression = 1 - normalized(highBandEnergyRatio, 0.001, 0.10)
sampleSupport       = normalized(sampledWindowCount, 6, 60)

evidenceConfidence =
    clamp(
        0.05
      + 0.25 × shelfSharpness
      + 0.20 × segmentStability
      + 0.15 × highBandSuppression
      + 0.15 × cutoffAgreement
      + 0.10 × normalized(airBandFlatness, 0, 0.30)
      + 0.05 × sampleSupport
      + 0.05 × shelfSharpness     // double-weighted as primary discriminator
    )

if classification == lossless:
    bandwidthSupport = normalized(cutoffRatio, 0.92, 1.00)
    highBandPresence  = 1 - highBandSuppression
    confidence =
        0.55 × classificationScore
      + 0.25 × bandwidthSupport
      + 0.10 × highBandPresence
      + 0.10 × sampleSupport
else:
    confidence = clamp(0.65 × evidenceConfidence + 0.35 × classificationScore)
```

Lossless confidence uses positive authenticity evidence. Penalising low shelf sharpness, unstable per-window cutoffs, or low high-band suppression would invert their meaning for a genuine full-band lossless signal.

### Post-Adjustment Penalties

| Condition | Multiplier |
|-----------|-----------|
| `shelfSharpness < 0.05` AND `segmentStability < 0.10` | × 0.45 |
| `highBandSuppression < 0.20` | × 0.75 |
| `cutoffAgreement < 0.30` (three methods disagree strongly) | × 0.60 |
| High-bitrate label (192/224/256/320) AND `evidenceConfidence < 0.30` | × 0.60 |
| `cutoffRatio > 0.995` (ambiguous near-Nyquist) | × 0.90 |

### Output Caps

| Condition | Cap |
|-----------|-----|
| Label = "unknown" | 55% |
| Label = "lossless" AND `cutoffRatio < 0.95` | 70% |
| Fake lossless (lossless container, lossy content) | 85% |

---

## Verdict Classification

The estimate is converted into an explicit `AnalysisVerdict` rather than relying on a display string as the result model:

| Verdict | Current trigger |
|---------|-----------------|
| `likelyAuthentic` | Lossless profile, inferred lossless, cutoff ratio at least 0.95, and sufficient model confidence |
| `likelyTranscoded` | Lossless profile with a lossy source-bitrate estimate |
| `lossyAsExpected` | Known lossy profile; the source-bitrate estimate is omitted when model confidence is below 0.30 |
| `inconclusive` | Raw model confidence below 0.30 or a borderline lossless result |
| `technicallyDefective` | Reserved for decoded integrity and defect evidence introduced in a later analysis stage |

The enum owns the current user-facing labels, while the underlying class and associated source estimate remain independently testable.

---

## Spectrogram Visual Guide

On the spectrogram, a fake lossless file shows a horizontal "wall" — a sharp, flat line where all energy suddenly cuts off below Nyquist. Genuine lossless content extends with diminishing energy all the way to the top of the display (Nyquist frequency).

| What you see | Interpretation |
|---|---|
| Sharp horizontal cutoff below Nyquist | Upconverted from lossy (fake) |
| Energy gradually fading to Nyquist | Genuine lossless or very high bitrate |
| Cutoff at ~16 kHz | Upconverted from ~128 kbps MP3 |
| Cutoff at ~20 kHz | Upconverted from ~320 kbps MP3 |
| Three detection methods agree closely | High confidence shelf present |
| Methods disagree by >2 kHz | Ambiguous — likely no clear shelf or borderline |

---

## Known Limitations

- **HE-AAC / SBR**: Spectral Band Replication synthesises the high band from the low band, so the decoded cutoff reflects the SBR stop frequency rather than the bitrate. SBR detection (see *Spectral Band Replication*) now locates the crossover and classifies that instead. Crossover tiers are calibrated on Apple's encoder at 44.1 kHz only; Parametric Stereo is not detected from the signal, so transcodes cannot be attributed to v1 or v2; and quiet material re-quantised to 16 bits can bury the replicated detail.
- **Opus fullband encodes**: Opus remains fullband (about 20 kHz) from moderate bitrates upward, so 96 kbps maps to the 192 kbps tier. Band folding is measurable but not yet mapped (see *Opus band folding*).
- **Genuine lossless on acoustic material**: Acoustic recordings often carry little energy near Nyquist. On the controlled corpus no genuine lossless training file reached the `likely_authentic` verdict; most were inconclusive and 12.4% were flagged as transcodes. The lossless decision needs evidence other than a near-Nyquist cutoff.
- **Undecodable streams**: Apple's FLAC decoder cannot read streams with very small fixed block sizes. These files fail analysis with a read error rather than receiving a verdict.
- **Very short files**: Files under ~8 seconds yield fewer than 6 Welch segments, reducing stability and suppression evidence. Confidence is appropriately reduced via `sampleSupport`.
- **High-sample-rate files**: Absolute source-bandwidth mapping avoids the previous proportional-scaling error, but encoder behaviour and genuinely ultrasonic content at uncommon sample rates have not yet been empirically validated.
- **VBR MP3**: Variable bitrate files show per-segment cutoff variation. Stability, percentile spread, and shelf persistence now preserve that behaviour, but the inferred tier still comes from the globally fused cutoff.
- **Encoder-dependent bitrate tiers**: A runtime-generated Apple AAC encode labelled 128 kbps retained a cutoff around 18.7 kHz and currently maps to the provisional 192 kbps AAC bucket. Cutoff frequency alone is therefore insufficient for reliable source-bitrate claims across encoders.
- **Corpus coverage**: The deterministic native runtime corpus covers AAC, ALAC, FLAC, and AAC-to-ALAC transcoding. Test-only external encoders add LAME MP3 and Opus CBR/VBR coverage when available; these tools are not linked, bundled, or required by the application. The controlled ground-truth corpus (`Tools/Corpus/`) adds LAME CBR/VBR, FFmpeg and Apple AAC-LC, Apple HE-AAC v1 (32/48/64 kbps) and v2 (24/32 kbps), Opus, upsampled controls, and disguised transcodes generated from the EBU SQAM recordings. Those sources are 44.1 kHz/16-bit and dominated by solo acoustic material, so dense modern masters and native high-sample-rate sources remain under-represented.
