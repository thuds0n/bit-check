# Bitrate Calculation and Confidence Calibration

## Goal

Determine whether an audio file's claimed quality is genuine or whether it has been upconverted from a lower-quality lossy source (e.g. a 128 kbps MP3 re-encoded as 320 kbps or FLAC). Detection is based entirely on native spectral signal analysis — no dependency on the output of other tools.

---

## Core Physics

MP3 and AAC encoders usually apply a low-pass filter whose frequency depends on the target bitrate. The drop it leaves is permanent: re-encoding at a higher bitrate or into a lossless container cannot restore the removed content. Encoders place it differently, some use one position for several bitrates, and the highest settings (LAME V0, AAC at 256 kbps) use none.

### Low-pass reference

Positions were measured on white noise and on the training split, as the point where the loudest-window level passes halfway down the drop (see [Codec Walls](#codec-walls)). They are **absolute frequencies** and are not scaled with the output sample rate.

| MP3 (LAME) | Position | | AAC-LC (Apple and FFmpeg) | Position |
|---|---|---|---|---|
| 48 kbps | 7.69 kHz | | 64 kbps | 12.0 kHz |
| 56 kbps | 9.86 kHz | | 80 kbps | 13.85 kHz |
| 64 kbps | 10.98 kHz | | 96 kbps | 15.19 kHz (FFmpeg), 15.64 kHz (Apple) |
| 80 kbps | 13.66 kHz | | 112 kbps | 16.27 kHz |
| 96–112 kbps | 15.12 kHz | | 96–128 kbps | 16.64 kHz (FFmpeg uses it for both) |
| 128 kbps | 16.73 kHz | | 128 kbps | 17.45 kHz |
| 160 kbps | 17.41 kHz | | 128–160 kbps | 18.25 and 18.70 kHz |
| 192 kbps | 18.78 kHz | | 160–192 kbps | 19.45 kHz (FFmpeg 160, Apple 192) |
| 224–256 kbps | 19.47 kHz | | 192 kbps | 20.0 kHz (FFmpeg) |
| 320 kbps | 20.16 kHz | | 224–256 kbps | 20.58 kHz |

A range means the encoders use that position for every rate in it, so the audio cannot separate them. V2 and V5 share the 192 and 128 kbps positions.

Opus keeps about 20 kHz from moderate bitrates upward, so it has no low-pass table. Stereo Opus tiers come from the CELT intensity-stereo layout (see [Opus Intensity Stereo](#opus-intensity-stereo-celt)).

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

Regions are reached by decoding forward with a locally tracked read position rather than by seeking. `AVAudioFile` raises an uncatchable Objective-C exception when its decoder cannot seek or report its position, which happens with some streams it cannot decode. Forward decoding turns such files into ordinary read failures instead of terminating the application.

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

The fused cutoff is a general bandwidth measurement. It feeds the confidence of undecided lossless files and is shown when no codec wall is found. It does not decide a bitrate tier.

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

## Codec Walls

`NativeTrueBitrateAnalyzer.codecWalls` finds the steep drops a low-pass leaves. It reads the highest power each bin reached in any analysis window rather than the average. An MP3 encoder can empty everything above its last scale-factor band (16.03 kHz at 44.1 and 48 kHz) in quiet frames, which leaves a step in the average spectrum at any bitrate. A low-pass holds in every frame, including the loudest.

```
drop(f)     = mean level over [f − 500, f − 100] − mean level over [f + 100, f + 400]   // dB, 4 kHz upward
candidate   = steepest drop; at least 12 dB
hz          = last bin within 400 Hz whose 9-bin smoothed level is above the halfway point
contrast    = level below the wall − 95th percentile above it; at least 10 dB
repeat up to four times, ignoring 700 Hz around each wall already found
```

Only the highest wall is read. It gets no tier when it is:

- more than 250 Hz from every position in the ladder;
- within 120 Hz of 16.03 kHz, for MP3;
- below 10.5 kHz at a sample rate of 32 kHz or more, where encoders do not low-pass and instruments do stop;
- at or above 19.8 kHz in a lossless file with no codec found, or in an MP3 whose encoder states a low-pass more than 600 Hz higher, because many masters stop near 20 kHz themselves.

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

Lossless containers are decided from **bandwidth-edge evidence** on the long-term spectrum rather than from the cutoff-to-Nyquist ratio. The ratio test required energy near Nyquist, which acoustic recordings (solo instruments, voice, speech, orchestral) rarely have, so genuine material was either inconclusive or mistaken for a transcode.

### Physical basis

- A lossy decoder reproduces nothing above its low-pass. Re-quantising that output into a lossless container leaves a featureless floor above the cutoff, reached through an abrupt shelf within a few hundred Hz.
- A genuine recording keeps programme or analogue noise above the floor until the converter's own anti-alias filter near Nyquist, or it rolls off gradually with no shelf at all.
- Mainstream lossy encoders at 44.1/48 kHz low-pass at roughly 20–20.5 kHz or lower. Content that continues past 21 kHz is therefore beyond their coded bandwidth.

All thresholds are absolute frequencies, consistent with the bitrate tables.

### Measurements (`NativeTrueBitrateAnalyzer.losslessBandwidthEvidence`)

The averaged power spectrum in dB is smoothed with a ~110 Hz moving average. Within the analysed band `[1 kHz, L]`:

```
floor      = 2nd-percentile level
edge       = highest frequency with level > floor + 6 dB
headroom   = max level − floor
shelfDrop  = median(edge − 1000 … edge − 300 Hz) − median(edge + 200 … edge + 1000 Hz)
             (undefined when the edge is within 400 Hz of L)
broadband  = median(edge − 1000 … edge) > floor + 6 dB
top        = median(L − 1500 … L − 200 Hz)
reachesL   = median(1 … 16 kHz) − top < 10 dB  and  max(level over 20 Hz … L) − top < 20 dB
```

`reachesL` covers material that holds its level all the way to the band limit and so has no floor to measure against. The peak condition stops bass-heavy material from qualifying: its 1–16 kHz median is itself the noise floor, so a body-only comparison would read a flat floor as flat programme.

**Abrupt shelf** (`abruptShelfEvidence`): for every frequency `f` between 4 kHz and min(L − 1 kHz, 19.5 kHz):

```
drop(f)    = mean(f − 700 … f − 200 Hz) − mean(f + 200 … f + 700 Hz)
shelf      = argmax drop(f)
contrast   = mean(shelf − 700 … shelf − 200 Hz) − P95(level over shelf + 200 … L − 100 Hz)
```

The contrast term rejects notches and resonances where content resumes above the drop. This test catches decoders that leave a slowly decaying residue above the low-pass instead of a flat floor, which would otherwise push the floor-relative edge upwards. Its 19.5 kHz ceiling keeps it out of the 20–20.5 kHz region, where codec low-passes and steep mastering filters can't be told apart by shape.

### Upsampled sources (`sourceBandLimitHz`)

For sample rates above 48 kHz, `L` defaults to Nyquist. If the spectrum falls more than 6 dB below the 2nd-percentile floor of the 1–22.05 kHz band and stays there for 2 kHz (a resampler stop band) before 26 kHz, `L` becomes that point minus 300 Hz. An upsampled master is then judged on the same evidence as its 44.1/48 kHz source, and a lossy decode that was upsampled still shows its codec shelf.

### Decision (`assessLosslessBandwidth`)

Evaluated in order:

| Condition | Assessment |
|-----------|------------|
| `reachesL` | authentic |
| abrupt shelf: `shelf < 19.5 kHz`, `drop ≥ 25 dB`, `contrast ≥ 25 dB` | band-limited |
| `headroom < 20 dB` | undecidable: too little content above the floor |
| `edge ≥ 21 kHz` and `broadband` | authentic |
| `edge < 20.3 kHz` and `shelfDrop ≥ 10 dB` | band-limited |
| `edge ≥ 20.3 kHz` | undecidable: bandwidth near lossy-encoder limits |
| otherwise | undecidable: natural roll-off, no codec shelf |

**Band-limited** means that the audio ends the way a lossy encode does. That alone does not show that a codec made the edge: some genuine recordings carry the same shelf, so it earns a caution and not the transcode verdict. Only a codec's own trace sets the assessment to `transcoded`: [spectral band replication](#spectral-band-replication-he-aac), the [Opus stereo layout](#opus-intensity-stereo-celt), or an [earlier MP3 or AAC encode](#earlier-encode-traces).

The shelf test runs before the authentic test because passing a transcode as authentic is the costliest error. On the long-term spectrum alone, material whose content ends between 20.3 and 21 kHz is ambiguous: steep mastering filters there can match 20 kHz-class codec low-passes, including HE-AAC's SBR band limit. Bass-heavy or very quiet material with no shelf is inconclusive, not a transcode.

When the long-term decision is undecidable because of the band edge (the two final rows; the headroom row is never revisited), the transient-bandwidth test below may confirm the file:

| Condition | Assessment |
|-----------|------------|
| `edgeWall ≤ 15 dB` and transient bandwidth shows programme content | authentic |
| otherwise | the long-term undecidable reason stands |

It can never override a band-limited or authentic long-term decision, and a codec trace still overrides it.

### Transient bandwidth (`transientBandwidthEvidence`, `edgeWallDrop`)

A lossy encoder's low-pass is a hard ceiling: no decoded frame carries content above it, however loud the frame. A programme roll-off is only an average. Cymbals, sibilants and plucked attacks reach well past it in the frames where they occur. Two independent measurements test which kind of edge a file has.

**Edge wall** (on the same 110 Hz-smoothed long-term spectrum):

```
edgeWall = max over f in [edge − 1500, min(edge + 300, L − 700)] of
           mean(f − 700 … f − 200 Hz) − mean(f + 200 … f + 700 Hz)
```

**Transient bandwidth** (computed only for undecidable lossless containers):

```
frames     = up to 1500 Hann windows, 2048 samples (4096 above 48 kHz), 50% overlap,
             power summed across channels
tiles      = ~250 Hz bands from 12 kHz to L − 100 Hz
floor      = median tile level over all frames, for tiles centred > edge + 300 Hz
active     = frames whose 3–9 kHz level > P90(3–9 kHz level) − 30 dB
frameEdge  = centre of the highest tile > floor + 6 dB (0 if none)
exceeding  = share of active frames with frameEdge > edge + 500 Hz
upperEdge  = P99 of frameEdge over active frames

showsProgrammeBandwidth = active ≥ 40 and exceeding ≥ 0.05 and upperEdge ≥ 21 kHz
```

The 21 kHz threshold is the same `authenticBandEdgeHz` used for the long-term edge. A file is confirmed when loud frames repeatedly carry content beyond the coded bandwidth of mainstream lossy encoders, and the long-term edge has no wall. Both conditions come from codec physics. A low-pass caps every frame, so `upperEdge` stays at or below it, and it leaves a wall that the edge measurement sees. Neither depends on absolute floor level or dither.

Separation on the training split, measured on the files the long-term spectrum leaves undecidable (synthetic signals excluded). The edge-wall, frames-past-edge and `upperEdge` columns cover long-term edges of 18.5–21.5 kHz, where the ambiguous material sits; the confirmed column covers all edges. The decoded-lossy rows are the corpus's lossy files decoded and requantised to 16 bits, i.e. what a lossless transcode from each of them would contain:

| Group | edge wall (median, P5–P95) | frames past edge (median) | `upperEdge ≥ 21 kHz` | confirmed |
|---|---|---|---|---|
| Genuine and upsampled | 4.4 dB (2.1–28) | 0.30 | 157/171 | 148/202 |
| MP3 320 → FLAC | 55.5 dB (22–63) | 0.00 | 0/36 | 0/41 |
| Opus 96 → FLAC | 46.8 dB (32–52) | 0.00 | 14/120 | 0/120 |
| Other corpus transcodes (MP3 128/V2, AAC 128, HE-AAC) | — | — | — | 0/170 |
| Decoded MP3 128–320 / V2 / V5, AAC 128, Opus 64–160, HE-AAC | — | — | — | 0/723 |
| Decoded AAC 256 (Apple, FFmpeg) and LAME V0 | 4.4–7.3 dB | 0.30 | 207/239 | 205/294 |

The last row is the important limit. These encoders are near-transparent and do not low-pass in the 20–21.5 kHz region, so their decodes carry the same transient bandwidth as genuine material. The long-term `edge ≥ 21 kHz` rule already passes about a third of them as authentic (see *Known Limitations*).

### Authenticity signals investigated, not used

Each was measured on the same split and set aside because high-rate encoders overlap genuine material:

- **Within-frame spectral sparsity** (median over active frames of the 10th-percentile to median bin-power ratio, 3.5 kHz below the edge): genuine −6.7 dB; MP3 128 → FLAC −25 dB and AAC 128 −24 dB, but MP3 320 −8.5 dB and Apple AAC 256 −7.4 dB.
- **Time–frequency holes** (500 Hz tiles 12 dB below both neighbours in a frame): genuine ≈ 0, LAME V0 a median of 6.7% of frames, but AAC and Opus show none.
- **Top-band stereo collapse** (share of active frames with 0.98+ left–right coherence in the top band): Opus 64–128 median 0.80, genuine 0.02, but near-mono genuine recordings reach 0.98. This is a codec-specific Opus intensity-stereo signature rather than general authenticity evidence.
- **Top-band level tracking** (correlation between top-band and 3–9 kHz frame levels) and **top-band temporal jitter**: no separation (all groups ≈ 0.6 correlation).

### Source label for transcodes

A transcode is labelled from its highest [codec wall](#codec-walls). The AAC ladder applies when an AAC grid was found, otherwise the MP3 ladder. Without a usable wall the label names only the codec, or nothing.

### Legacy score

The earlier weighted `losslessScore` (cutoff ratio, shelf sharpness, high-band energy, air-band flatness, agreement, stability) is still computed. It is used only when no bandwidth evidence is attached to an estimate, and for the bitrate label of undecidable files.

---

## Bitrate Classification

```
wall    = highest codec wall, unless excluded above
nearest = tier whose position is closest to wall
if none, or |wall − nearest| > 250 Hz: unknown (or the codec alone, when a grid names it)
else: lossy(nearest.kbps … nearest.upperKbps, codec, codecBasis, tier = cutoff(ladder), evidence = wall)
```

For a mono MP3 or AAC file the tier is halved, because encoders choose their low-pass by the bitrate per channel; the open-ended 320 kbps tier becomes 128–160 kbps. In a lossless file [coded values](#coded-values) can then supply, replace or withdraw the tier.

MP3, lossless and unrecognised containers use the MP3 ladder and AAC streams the AAC ladder, unless an earlier encode of the other codec was found. The codec is the stream's own for MP3 and AAC, the one whose grid was found, or unknown. An unknown result is deliberate: a file with no low-pass carries no bandwidth evidence of its bitrate.

---

## Earlier Encode Traces

### Principle

A transform codec quantises each block's MDCT coefficients, and many become exactly zero. Transforming the decoded audio again with the same filterbank at the same block positions brings near-zero values back; at any other position they are smeared out (the "inverse decoder" analysis described by Herre and Schug, 2000). Evaluating every possible offset therefore shows an encode as one offset with a far lower mean log energy than the rest.

### Measurement (`encodeTraceEvidence`)

- 48 blocks, taken from the loudest high-frequency positions of the sampled regions. Each sits a whole number of blocks from the start of the file, so that all regions share one grid.
- The left channel and the mid channel, which holds the zeros of blocks coded as mid and side. The stronger result counts.
- **AAC-LC**: 2048-sample sine-window MDCT, 1024 offsets, 5–14.5 kHz.
- **MP3**: the 32-band polyphase filterbank, a 36-point MDCT in each band and the alias reduction (ISO/IEC 11172-3), 576 offsets, 5–15 kHz.

```
row(block, offset) = mean log10(coefficient² + 1e-14)
depth(offset)      = −mean over blocks of (row − median of that block's row)
score(offset)      = (depth − median) / (1.4826 × MAD)
```

The strongest offset is kept with the strongest two that lie more than two samples from it and each other. Files below 32 kHz or above 48 kHz are not measured.

### Coded values

A zero is only the simplest value a block can hold. MP3 and AAC store every coefficient as a whole number `q`, from which the decoder makes

```
|x| = q^(4/3) × step,   step = 2^(k/4)
```

with one step for each scale-factor band. On the exact block grid of the latest encode, the coefficients of the decoded audio still sit on those levels, blurred only by rounding to 16 or 24 bits. `codedValues` looks for a step in each band that puts them there, and so reads the numbers back.

- It is tried at the strongest offset of each grid, on the left and right channels and on their sum and difference, which encoders store instead when it saves bits.
- AAC is searched with both window shapes the format allows, sine and Kaiser–Bessel-derived (α = 4). FFmpeg's encoder uses the second, which the zero search above misses.
- A block counts when the bands that fit cover at least 80% of its coefficients. Up to 128 blocks are read, a quarter of them first; audio with no fit stops there.
- The numbers' entropy, one sign bit for each that is not zero and 3 bits for each band, over the block length, gives a rate in kbps. It runs a little below the file's own, because encoders also spend bits on side information and padding.

The evidence is conclusive from 5% of blocks and 30 kbps. In the training and development samples, genuine lossless, upsampled, Opus and HE-AAC audio stayed below 7 kbps, most of it with no fit at all.

It is used for lossless files only. In a lossy file the numbers belong to that file's own encode, so they repeat its bitrate and say nothing about an earlier one.

| Read rate, AAC | Tier | | Read rate, MP3 | Tier |
|---|---|---|---|---|
| 70–103 | 96 | | 65–90 | 96–112 |
| 103–139 | 128 | | 90–111 | 128 |
| 139–168 | 160 | | 111–148 | 160–192 |
| 168–210 | 192 | | 148–168 | 160–256 |
| 210–275 | 256 | | 168–185 | 192–256 |
| ≥ 275 | 320 | | ≥ 185 | 224–320 |

```
no tier from a wall:                                   use the tier above
wall tier > 1.35 × its upper end:                      use the tier above
wall < 15.5 kHz and read rate > 1.1 × the wall's tier: codec only, no bitrate
otherwise:                                             keep the wall's tier
```

A wall below the read rate normally stays because it can come from an encode before the latest one. The third line covers quiet recordings, which often end that low by themselves.

### Decision (`earlierCodec`)

| File | Earlier AAC | Earlier MP3 |
|---|---|---|
| Lossless | AAC score ≥ 10, or conclusive AAC values | MP3 score ≥ 10, or conclusive MP3 values |
| MP3 | AAC score ≥ 10 | second MP3 offset ≥ 3 above the third |
| AAC-LC | not judged | MP3 score ≥ 15 |

On the training split, genuine lossless audio reached 7.2 at most and audio from other codecs 8.8; the second MP3 offset of single encodes stood at most 1.9 above the third. In a lossless file a grid sets the assessment to `transcoded`, as SBR and Opus evidence do.

Finding nothing proves nothing. A re-encode that starts on the first encode's grid, as gapless decoders often produce, leaves one grid instead of two. Resampling, level changes followed by limiting, very quiet or tonal audio, and high bitrates weaken or remove the pattern.

---

## Stated Bitrate Comparison

`BitrateComparison` compares the highest codec wall of an MP3 or AAC-LC file with where its own encode should stop.

| Result | Condition |
|---|---|
| Below stated bitrate | The wall is more than 600 Hz below the low-pass in the LAME tag. Without that tag, it is more than 250 Hz below the lowest position used at the stated bitrate ÷ 1.2 (MP3) or ÷ 1.4 (AAC) |
| Consistent | Any other usable wall |
| Can't tell | No usable wall, or HE-AAC and Opus |

The wall need not match a tier. The stated bitrate is the claimed one, or the average for variable-bitrate files. A wall at 19.8 kHz or above never counts against a file.

The low-pass is read from the byte after the encoder text in the first frame's Xing or Info tag, and only when that text begins with `LAME`: old FFmpeg versions write a longer version text over it.

This compares measurements and does not prove a re-encode. An encoder with a lower cutoff, or a band-limited master, gives the same result.

### Results on the training split

7,281 files from 143 recordings (SQAM and MUSDB18-HQ, 51 variants), synthetic test signals excluded. The baseline is the previous detector on the same files.

| Measure | Previous | Current |
|---|---|---|
| Lossy files, stated rate or range contains the true bitrate | 60.1% (3177/5283) | 81.8% (4323/5283) |
| … as a single value | 3177 | 2985 |
| Lossy files, within ±25% | 86.0% | 82.9% |
| Lossy files, no estimate | 0.0% | 15.4% (813) |
| Lossy files, wrong estimate | 39.8% (2105) | 2.8% (147) |
| Lossless transcodes detected | 69.6% (1092/1569) | 87.5% (1373/1569) |
| Lossless transcodes passed as authentic | 213 | 25 |
| Genuine and upsampled files flagged | 1.4% (6/429) | 1.4% (6/429) |

Part of the gain comes from ranges, and part of the fall in ±25% from declining to guess. Most files without an estimate are LAME V0 and 256 kbps AAC, which have no low-pass.

| Re-encoded to MP3 320 | Flagged by trace or stated bitrate |
|---|---|
| AAC 128 (Apple) | 97.9% (140/143) |
| AAC 128 (FFmpeg) | 98.6% (141/143) |
| MP3 128, same grid / other grid | 90.2% / 95.8% |
| MP3 192, same grid / other grid | 95.8% / 97.9% |
| MP3 320, other grid | 2.8% (4/143) |
| Single encodes (all lossy variants) | 0.8% (34/4282) |

A second encode at the same high bitrate is essentially invisible. These figures were used for tuning, and predate coded values, Opus ranges and the mono rule.

### Results with coded values

"Before" is the detector of the tables above. All figures include the synthetic test signals, which is why they differ slightly from those tables. The same files are scored in both columns.

| Set | Recordings | Measure | Before | After |
|---|---|---|---|---|
| Training | 148 | Lossless copies, right bitrate | 62.8% (1017/1620) | 91.2% (1477/1620) |
| | | … wrong / no estimate | 41 / 562 | 46 / 97 |
| | | … detected / passed as authentic | 1393 / 38 | 1569 / 20 |
| | | Lossy files, right / wrong / no estimate | 4350 / 152 / 958 | 4350 / 146 / 964 |
| Development | 68 | Lossless copies, right bitrate | 45.2% (369/816) | 78.7% (642/816) |
| | | … wrong / no estimate | 31 / 416 | 20 / 154 |
| | | … detected / passed as authentic | 664 / 68 | 730 / 16 |
| | | Lossy files, right / wrong / no estimate | 949 / 364 / 999 | 1155 / 107 / 1050 |
| Held out | 72 | Lossless copies, right bitrate | 66.1% (473/716) | 87.6% (627/716) |
| | | … wrong / no estimate | 23 / 220 | 29 / 60 |
| | | … detected / passed as authentic | 672 / 23 | 683 / 16 |
| | | Lossy files, right / wrong / no estimate | 2041 / 85 / 530 | 2041 / 83 / 532 |
| Unseen | 66 | Lossless copies, right bitrate | 46.5% (368/792) | 76.4% (605/792) |
| | | … wrong / no estimate | 17 / 407 | 28 / 159 |
| | | … detected / passed as authentic | 634 / 58 | 700 / 11 |
| | | Lossy files, right / wrong / no estimate | 1011 / 354 / 879 | 1219 / 89 / 936 |

No genuine file changed its verdict in any set: 9 of 444 are flagged in training, 3 of 144 held out, and none of 68 in development or 66 in the unseen set.

Of the training gain, 143 right answers are direct MP3-to-FLAC files that could not be decoded before. The development set is classical, jazz, electronic and disc-transfer recordings encoded with a wider range of settings; it was used to tune these rules. The held-out set was not used for tuning, but it had been scored with earlier detectors, so it is a check and not a first look. Its few extra wrong answers are recordings with little content, whose coded values read low.

The unseen set is the only first look. Its recordings were set aside before any were analysed, the detector was fixed first, and each version was scored on them once. It has the same encoder settings and the same kinds of music as the development set, so it tests new recordings, not new encoders. Of its 700 detected copies, 674 have a codec trace and 26 are flagged by bandwidth alone. Of its 66 genuine files, 45 are passed as authentic and 21 are inconclusive: solo piano, orchestral and old disc recordings, with one exception. Wrong bitrates rise from 17 to 28 on lossless copies, but stay at 4.4% of the estimates given; 18 of the 28 are from the piano and orchestral recordings. Opus 160 remains the main gap: only 15 of 66 lossless copies are flagged, and none gets the right bitrate. The set has now been used, so later changes need new recordings for another first look.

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

---

## Opus Intensity Stereo (CELT)

### Why cutoffs fail

Opus music encodes use the CELT layer, which codes 21 bands up to 20 kHz and stays fullband from moderate bitrates upward. Opus 64, 96, 128 and 160 kbps therefore all decode with the same ~20.04 kHz band limit, and a cutoff-based estimate places every one of them in the 192 kbps tier.

### Band layout

CELT splits each 20 ms frame (48 kHz) into bands whose edges are fixed in Hz (RFC 6716, section 4.3, Table 55). The upper edges used here are:

| Band | 12 | 13 | 14 | 15 | 16 | 17 | 18 | 19 | 20 |
|---|---|---|---|---|---|---|---|---|---|
| Range (kHz) | 3.2–4.0 | 4.0–4.8 | 4.8–5.6 | 5.6–6.8 | 6.8–8.0 | 8.0–9.6 | 9.6–12.0 | 12.0–15.6 | 15.6–20.0 |

Absolute edges survive resampling, so the same layout is visible after an Opus file is decoded and stored at 44.1 kHz.

### Intensity-stereo signature

Every band at or above an *intensity* band is coded as one normalised shape shared by both channels, and each channel is rendered as that shape times its own transmitted band energy (RFC 6716, section 4.3.4.3). Within such a band and frame, the inter-channel level difference is therefore the same for every bin. Genuinely different channels disagree bin by bin, by about 4–7 dB standard deviation on the training material. The reference encoder lowers the intensity band as a frame's bitrate falls, using fixed thresholds of … 44, 50, 56, 62, 67, 72, 79, 88, 106 and 134 kbps for bands 11–20. A frame whose intensity region starts at band *b* therefore ran between thresholds *b−1* and *b*. Above 134 kbps no band is intensity-coded.

```
fftLength   = largest power of two ≤ fs/80          // 512 at 44.1/48 kHz (~11 ms)
frames      = up to 6,000 Hann windows, hop fftLength/2, from the sampled regions
L_c(f, k)   = 10·log10(|FFT(hann · x_c)|² + 1e-20) − 20·log10(Σ hann)   // c = left, right
d(f, k)     = L_left(f, k) − L_right(f, k)

floor       = max(P5 over all L, P90(frame peaks) − 100 dB, −174 dBFS)
interior(a, b) = bins ceil(a/Δf)+1 … floor(b/Δf)−1        // drops one bin at each edge
active(f, band) = min over channels of mean L over interior(band) > floor + 20 dB
σ(f, band)   = standard deviation of d(f, k) over interior(band)

For each frame f with band 20 active:
    if σ(f, 20) ≥ 1.0 dB:                          stereo frame without intensity → class 21
    else walk down: b = lowest band such that bands b … 20 are active and σ < 1.0 dB
         accept b only if band b−1 is active,
                       σ over the upper half of band b−1 ≥ 2.5 dB     // stereo up to the edge
                       σ over the first max(600 Hz, ¼ band) of b < 1.0 dB  // flat from the edge
         → class b; depth(f) = mean σ over bands b … 20
    frames that are flat everywhere (mono material) or fail a check are not counted
```

The edge checks matter because other codecs create similar shared regions on their own band grids. For example, MP3 joint stereo with a zeroed side channel makes L = R above a scale-factor band at about 16 kHz (long blocks) or 15.6 kHz (short blocks).

### Decision

```
evaluated          = frames in classes 12 … 21           (≥ 200 to be measurable)
intensityFraction  = frames in classes 12 … 20 / evaluated
lowFraction        = frames in classes 12 … 16 / evaluated     // starts ≤ 6.8 kHz
flatDepth          = median depth over intensity frames

detected = measurable and (intensityFraction ≥ 0.50 or lowFraction ≥ 0.20)
           and flatDepth ≤ 0.60 dB
confidence = 0.60 + 0.35 × (0.5·clamp(max((intensityFraction − 0.50)/0.35, (lowFraction − 0.20)/0.30))
                            + 0.5·(1 − flatDepth/0.60))
```

`lowFraction` exists because low-rate encodes leave many frames without a usable shared top band. An intensity region starting at or below 6.8 kHz is reached only below ~72 kbps, so even a minority of such frames is direct evidence. The detector runs for lossless containers and declared Opus streams, and not when SBR has been detected. It is also skipped when a lossless file holds conclusive [coded values](#coded-values), because MP3 joint stereo can look the same. In a lossless container a detection makes the file `likely_transcoded`, overriding the bandwidth-edge assessment, and the label names the codec (`96 kbps Opus`).

### Layout → bitrate tiers (libopus VBR)

Variable-bitrate encodes spend fewer bits on easy frames, so the intensity band moves around the target. The tier comes from the median start band over intensity frames:

| Median intensity band | 12 | 13 | 14–16 | 17 | 18–19 | 20 | mostly none (not detected) |
|---|---|---|---|---|---|---|---|
| Tier | 48 | 56 | 64 | 80 | 80–96 (18), 96–112 (19) | 112–128 | 160–256 kbps |

The last column applies to declared Opus streams only: measurable stereo frames that mostly lack an intensity region ran above 134 kbps, so the tier starts at 160 kbps and ends at 256 kbps, the highest setting tested. A native file gets no estimate when the lower end of its tier is more than 1.35 times its average bitrate: at about 48 kbps the layout is often too sparse to see, which looks like none. For lossless containers, an undetected layout leaves the cutoff path unchanged. The 48 and 56 kbps columns follow from the encoder thresholds and have not been confirmed on test files. Tier score is `0.45 + 0.50 × (share of intensity frames within one band of the median)`, or `0.45 + 0.50 × (1 − intensityFraction)` for the no-intensity tier. Streams with too few stereo frames (mono or near-mono material) get no estimate.

Measured on the training split when each band still named a single tier:

| Variant | Intensity detected | Modal median start | Exact tier | Within ±25% | Other estimates |
|---|---|---|---|---|---|
| Opus 64 kbps | 84.8% (123/145) | 5.6 kHz (band 15) | 80.7% (117/145) | 82.8% | 192 kbps 16 (unmeasurable), 160 kbps 6 |
| Opus 96 kbps | 91.0% (132/145) | 12.0 kHz (band 19) | 84.8% (123/145) | 87.6% | 192 kbps 13 (unmeasurable), 64 kbps 5 |
| Opus 128 kbps | 91.7% (133/145) | 15.6 kHz (band 20) | 78.6% (114/145) | 90.3% | 96 kbps 17, 192 kbps 12 (unmeasurable) |
| Opus 160 kbps | 13.1% (19/145) | — (mostly none) | 78.6% (114/145) | 93.8% | 192 kbps 12 (unmeasurable), 128 kbps 10 |
| Opus 96 kbps → FLAC | 78.6% (114/145) | 12.0 kHz (band 19) | 73.1% (106/145) | 74.5% | 256 kbps 23 (cutoff path), 64 kbps Opus 6 |

Unmeasurable files (about 9% per variant) are mono or near-mono recordings with too few stereo frames, and they now get no estimate; the table predates that change and shows the cutoff tiers they used to receive. Requantisation to 16 bits and resampling to 44.1 kHz raise the flat-band deviation (median 0.17 dB against 0.10 dB for the native stream), which accounts for most of the lower detection after FLAC transcoding. Across lossless-container controls the largest intensity fraction is 0.19 and the largest low-band fraction is 0.06 (genuine FLAC/ALAC and upsampled masters), and no training-split genuine, upsampled, or non-Opus transcode file is detected.

### Band folding (investigated, not used)

CELT also fills under-allocated bands by folding lower-band spectral shape, which appears as fine-structure correlation at lags that are not QMF multiples above ~12–15 kHz for 48–128 kbps encodes. The onset is content-dependent and does not rise monotonically with bitrate, so the intensity layout, which follows explicit encoder thresholds, is used instead.

---

## Full-Stream Technical Evidence

A default-on full-stream pass decodes the whole stream, grades what it finds, and can be disabled from the Analysis menu. It shares the bounded, cancellable batch scheduler with spectral analysis. Cancellation is checked between decode chunks, and a cancelled pass reports no findings.

### Measurements

```
chunkFrames = 32768
declaredFrames = container length reported by the decoder
    linear PCM in WAV, RF64 or BW64: max(that length, stated data size / bytes per frame)

while declaredFrames == 0 or decodedFrames < declaredFrames:
    read min(chunkFrames, declaredFrames - decodedFrames) frames
        end-of-file status (-39)  → stop; reachedEndOfFileEarly = declaredFrames > 0
        any other error          → stop; readError = message
    decodedFrames += chunk.frameLength

    for each channel:
        m = |x|
        peakAmplitude   = max(peakAmplitude, max(m))
        clippedSamples += count(m ≥ 0.999)
        clippedRuns    += runs of ≥ 3 consecutive samples with m ≥ 0.999 (runs continue across chunks)
        clippedBlocks  ∪= every 50 ms block a run overlaps (one set shared by all channels)
        update true peak (below)

    framePeak = max |x| across channels for each frame
    longestSilentFrames = longest run with framePeak < 0.001   // −60 dBFS
```

Core Audio signals the end of the decodable stream with an end-of-file status, not a zero-length read. Before the declared length, that status is shortfall evidence and not a decode error.

### True peak

The true peak is estimated by 4× polyphase interpolation. Phase 0 is the input sample. Phases p = 1, 2, 3 evaluate the signal p/4 of a sample past each input sample with a 12-tap Hann-windowed sinc:

```
t_k(p)  = (k − 5) − p/4,             k = 0 … 11
h_p[k]  = sinc(t_k) · ½(1 + cos(π t_k / 6)),   then normalised so Σ_k h_p[k] = 1
y_p[n]  = Σ_k x[n + k] · h_p[k]      // vDSP_conv with a positive filter stride (correlation)

truePeak       = max over phases 0…3 of |y|
truePeakOvers  = count of |y| > 1.0 over phases 0…3      // points above 0 dBTP
truePeakDBTP   = 20 · log₁₀(truePeak)
```

Each channel keeps its last 11 input samples, so interpolation is continuous across chunk boundaries. The stream starts from zeros, and the last five inter-sample positions are not evaluated. Let `B = max_p Σ_k |h_p[k]|` bound the filter gain. A chunk is skipped when `max(chunk peak, carried-history peak) · B` can neither raise the running true peak nor exceed 0 dBTP, so skipping never changes the result. A short windowed sinc slightly under-reads content close to Nyquist. A quarter-sample-rate sine sampled 45° off its crests is recovered within 0.25 dB.

### Derived values

```
missingFrames        = max(0, declaredFrames − decodedFrames)
shortfallSeconds     = missingFrames / sampleRate
shortfallRatio       = missingFrames / declaredFrames
clippingRatio        = clippedSamples / (decodedFrames × channelCount)
clippedRunRatio      = clippedRunSamples / (decodedFrames × channelCount)
blockFrames          = round(0.05 s × sampleRate)
clippedTimeFraction  = |clippedBlocks| / ceil(decodedFrames / blockFrames)
isLossless           = stream format is linear PCM, ALAC or FLAC
peaksAreLowerBounds  = MPEG audio stream and peakAmplitude ≥ 32767/32768
longestSilence       = longestSilentFrames / sampleRate
durationTruncated    = missingFrames > max(1.0 s × sampleRate, 0.005 × declaredFrames)
```

### Findings and thresholds

Each finding has a severity. Defects override the spectral verdict with `technicallyDefective(reason:)`. Warnings and informational findings travel with the result and never change the verdict.

| Finding | Severity | Trigger |
|---------|----------|---------|
| `unreadable` | defect | The file cannot be opened, or an error occurs before any frame decodes |
| `decodeFailure` | defect | A non-end-of-file read error after at least one frame |
| `emptyStream` | defect | The stream opens and decodes no frames without an error |
| `durationShortfall` | defect | `durationTruncated`: the stream is truncated or its header overstates the length |
| `frameCountShortfall` | defect above 1.0 s missing, else warning | MPEG audio only: more than one frame missing against the Xing, Info or VBRI frame count |
| `frameSyncLoss` | warning | MPEG audio only: the frame chain breaks at least once after the stream locks |
| `clipping` | lossless: info for any run, warning at ≥ 5% of programme time. Lossy: none below 0.5%, info from 0.5%, warning at ≥ 5% | `clippedTimeFraction`, from runs of ≥ 3 consecutive samples at or above 0.999 (−0.0087 dBFS) on one channel |
| `interSamplePeaks` | info, lossless streams only | Any 4× oversampled point above 1.0. Titled "sustained" at ≥ +1.0 dBTP with ≥ 60 points per minute |
| `longSilence` | info | Longest run below −60 dBFS lasts at least 10 s |

Rationale:

- **Full scale.** 0.999 sits just below integer full scale (32767/32768 = −0.0003 dBFS at 16 bits). It catches full scale at every bit depth without counting peaks limited to −0.1 dBFS.
- **Clipping runs.** One or two full-scale samples can be a legitimate peak. Three or more consecutive samples form the flat top of a cut-off waveform. Clipping is a mastering property of the programme and not a stream defect, so it is never more than a warning. Clipping that was later scaled below full scale is not detected.
- **Programme time.** A count of runs grows with track length and with how the decoder treats overshoot, so it cannot separate a loud master from a clipped one. The share of 50 ms blocks touched by a run can. A long run marks every block it overlaps, and a block counts once however many channels clip in it. Hard clipping a few decibels into full scale reaches several percent; 5% means clearly clipped for any codec. When the fraction rounds below 0.01%, the summary gives the run count instead.
- **Lossy decodes.** A lossy decode of a master limited near full scale overshoots it. Short overshoots do not form runs, and the 0.5% floor keeps the remainder from being reported. A look-ahead limiter at −0.1 dBFS produces no run after AAC coding, while a waveform cut flat at −0.1 dBFS does, and is reported as the clipping it is.
- **Decoder clamp.** The system MP3 decoder returns 16-bit samples saturated at −1 and 32767/32768, whatever output format is requested. When a decoded MPEG audio peak reaches that level, the sample peak, true peak and over count understate the stream. They are marked as lower bounds and shown with "≥", and saturated overshoot counts toward clipping runs. AAC decodes are not clamped.
- **Inter-sample peaks.** Points above 0 dBTP clip in a D/A converter, a sample-rate converter, or a lossy encoder. Loud lossless masters sit at +1 to +2 dBTP by choice, so the finding is informational. Lossy decodes overshoot 0 dBFS routinely, so their true peak is reported as a measurement and not graded.
- **Duration.** The shortfall must exceed both one second and 0.5% of the declared length. This leaves headroom for codec priming, padding and estimated lengths. A file whose decodable audio ends early, or whose header claims more frames than exist, ends at end-of-file before the declared length.
- **Silence.** Long silence is common in hidden tracks and classical recordings, so it is informational only.

### WAV stated length

The system decoder shortens a cut-off WAV file's length to the bytes present, so the size is read from the header itself: the `data` chunk size, or the 64-bit size in the `ds64` chunk when an RF64 or BW64 file gives the `data` size as `FFFFFFFF`. The audio then ends at end-of-file before the declared length, and the duration rule above applies.

A program writing to a stream cannot return to fill the size in. These values are therefore placeholders, not lengths, and are ignored: 0, `7FFF0000`–`8000FFFF`, and `FFFF0000` or above. The system decoder finds no audio behind a size of 0, so that file still reports `emptyStream`.

### FLAC in Ogg

The system decoder gives FLAC in an Ogg container no length and stops after its first page. Every decode (spectral analysis, the full-stream pass, stream properties and the spectrogram) therefore reads a plain FLAC copy: the FLAC stream's page bodies joined in order, without the nine bytes that precede `fLaC` in the first packet. The copy is a temporary file whose name is removed as soon as it is open.

Encoders may leave the length in the stream header (36 bits, in samples per channel) at zero. It is then filled in from the page positions:

```
start  = first known page position − frames in the FLAC blocks that end by it      // above 0 when a recording joined a broadcast
length = last page position − start
```

Pages lost from the middle still count towards this length, so the duration rule above finds them. An incomplete page at the end is left out. A file with several FLAC streams, one after another or side by side, is reported as `unreadable`.

### FLAC in very small blocks

The system decoder refuses streams whose header states blocks under 192 samples, although it can decode the blocks. FFmpeg writes such files when it converts MP3 to FLAC directly. They are read through a temporary copy in which both block sizes in the stream header say 192. The audio is unchanged, and every decoded sample was checked against the source for block sizes of 16, 47 and 191.

### FLAC without a stated length

A program that writes FLAC to a stream leaves the length in its header at zero, and the system decoder then gives the file no length. Such a file is also read through a temporary copy, without any tags after the audio and with the length worked out from the audio blocks. Every block starts with a header that carries its number and size and ends in a CRC-8:

```
first, last = first block after the metadata; last block header in the file with a valid CRC-8
              and the first one's sample rate and numbering
unit        = 1 if blocks are numbered in samples, else the block size in the stream header
length      = (last.number − first.number) × unit + last.size
```

Audio missing from the middle therefore counts towards the length and is found by the duration rule. A file cut off at the end is not found: nothing in it states how long it was.

### MPEG audio frame check

The system decoder conceals MPEG frame damage and reports a shortened stream as complete, so MPEG audio files (Layer I–III format IDs, or an `mp3`, `mp2`, `mp1` or `mpga` extension) are also walked as bytes, memory-mapped, without decoding.

```
header (4 bytes): sync 11 bits, version (MPEG-1 / 2 / 2.5), layer, bitrate index, sample-rate index, padding
    reject: reserved version or layer, free-format (index 0), bitrate index 15, sample-rate index 3, emphasis 2
frameBytes   Layer I:   (12 × bitrate / sampleRate + padding) × 4        384 samples
             Layer II:   144 × bitrate / sampleRate + padding           1152 samples
             Layer III: (144 or 72) × bitrate / sampleRate + padding    1152 samples (MPEG-1), 576 (MPEG-2 / 2.5)
key          = (version, layer, sampleRate)           // constant through a stream

start        = after every leading ID3v2 tag
end          = file size less trailing ID3v1 (128 bytes), APEv2 and Lyrics3v2 tags, repeated until none remain
lock         = first offset where three headers chain with one key; bytes before it are leading junk
               a header that runs past `end` completes a chain only after a second header, or when it ends exactly at `end`
after lock, at each expected frame boundary:
    header with the stream's key        → one frame; advance by frameBytes
    ID3v2, ID3v1 or headed APEv2 tag    → skip it (joined files carry these between streams)
    otherwise                           → scan forward to the next chain with the stream's key; record a resync
                                          (offset, bytes skipped, programme time) when one is found before `end`
```

The first frame is a header frame, and is not audio, when it carries `Xing` or `Info` straight after the Layer III side information (32 bytes for MPEG-1 stereo, 17 for MPEG-1 mono and MPEG-2 stereo, 9 for MPEG-2 mono), or `VBRI` at byte 36. Encoders place `Xing`/`Info` without counting a CRC; the position two bytes later is accepted as well. The `Xing`/`Info` frame count excludes the header frame. The `VBRI` count includes it, so one is subtracted.

```
missingFrames  = max(0, declaredFrames − framesFound)       // 0 without a frame count
missingSeconds = missingFrames × samplesPerFrame / sampleRate
frameCountShortfall  when missingFrames > 1:  defect if missingSeconds > 1.0, else warning
frameSyncLoss        when any resync was recorded: warning
```

A frame whose header is valid counts even when damage follows it, so inserted bytes lose no frames and deleted or overwritten bytes lose only the frames they destroyed. A shortfall with no resync is titled "Truncated" when it is a defect; with resyncs it is "Missing frames", because the audio was lost mid-stream. More frames than declared is not a finding. Sync loss stays a warning: the audio either side of it still plays.

Limits of what the system decoder exposes:

- A header that understates the length is invisible, because decoding stops at the declared length.
- ADTS files, MP3 files without a Xing, Info or VBRI frame count, and FLAC files whose header leaves the length out state no length, so a truncated one looks intact. A cut-off Ogg file looks intact too, unless it holds FLAC whose header states a length; a missing end-of-stream mark is not checked.
- A truncated WAV file is found only when its header states a size and it holds linear PCM.
- An MP4 that has lost its sample tables cannot be opened and reports `unreadable`.

When spectral analysis fails, the full-stream pass still runs and the result keeps no verdict. A truncation or decode failure found there gives the row the defect label. An `unreadable` stream reads "Could not decode" instead, because a valid stream can use features the system decoder does not support, such as FLAC blocks that change size.

Results expose the findings, most severe first, as `RunResult.integrityFindings`. Each finding carries a kind, a severity, a title, a compact summary, and a sentence of detail. The results table shows defects, else warnings, else `No issues · TP x dBTP`. CSV exports add `clipped_runs`, `true_peak_dbtp`, `true_peak_overs`, `integrity_findings` (a list of `severity:kind` pairs separated by semicolons), `clipped_time_fraction`, `longest_clipped_run_ms`, `peaks_lower_bound`, `mpeg_resyncs`, and `mpeg_missing_frames`.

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

// Lossless containers with bandwidth evidence replace the result:
authentic:   confidence = 0.60 + 0.25 × normalized(edge − 21 kHz, 0, 800 Hz)
                               + 0.15 × normalized(headroom, 20, 50 dB)
band-limited, transcoded:
             confidence = 0.50 + 0.30 × normalized(max(shelfDrop, abruptDrop), 10, 40 dB)
                               + 0.20 × normalized(20.3 kHz − codecCutoff, 0, 3000 Hz)
undecidable: confidence = min(confidence, 0.45)

// A bitrate tier read from a codec wall replaces the result, unless undecidable:
byDistance = 0.985 − 0.25 × (|wall − tier| / 250 Hz)³
byDepth    = 0.72 + 0.27 × clamp((wallDrop − 16 dB) / 16, 0, 1)
confidence = min(0.95, byDistance, byDepth)

SBR detected:                  confidence = 0.90 + 0.08 × replication confidence
codec grid without a tier:     confidence = 0.85
tier from coded values:        confidence = 0.93
```

The wall terms are fitted to how often a tier was right on the training split. Across all lossy estimates the mean confidence is 0.91 against 96.6% right, with an expected calibration error of 0.055 (previously 0.115). The score stays below measured accuracy because the corpus holds few encoders, and real files come from many.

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
| Label = "lossless" AND bandwidth ratio < 0.95 (edge ÷ analysed limit when bandwidth evidence exists, else `cutoffRatio`) | 70% |
| Lossless container with a lossy estimate | 85% |

---

## Verdict Classification

The estimate is converted into an explicit `AnalysisVerdict` rather than relying on a display string as the result model:

| Verdict | Current trigger |
|---------|-----------------|
| `likelyAuthentic` | Lossless profile and bandwidth assessment `authentic`, from the long-term edge or from transient bandwidth. Labelled "Lossless or high-bitrate lossy", because bandwidth evidence cannot exclude near-transparent lossy sources |
| `likelyTranscoded` | Lossless profile and assessment `transcoded`: a codec's own trace was found (SBR, Opus layout, an earlier encode grid or coded values). Labelled with the source-bitrate estimate |
| `bandLimited` | Lossless profile and assessment `band-limited`: the bandwidth looks lossy, but no codec trace was found. Shown as **Bandwidth looks lossy**, as a caution. The closest bitrate appears only as a closest match, without a confidence score |
| `lossyAsExpected` | Known lossy profile; the source-bitrate estimate is omitted when model confidence is below 0.30 |
| `inconclusive` | Lossless profile with an undecidable bandwidth assessment, carrying its reason |
| `technicallyDefective` | A defect finding from the full-stream pass (unreadable, decode failure, empty stream, duration shortfall, or more than one second of MPEG frames missing), carrying the finding's summary as its reason. It overrides every spectral verdict; warnings never do |

A `lossyAsExpected` file is shown as **Likely re-encoded** when an earlier encode grid was found, or else as **Below stated bitrate** when the comparison says so. The verdict itself is unchanged.

### Codec trace and bandwidth alone

Both used to give the transcode verdict. Splitting the flags of the last full runs by their evidence, synthetic test signals included:

| Set | Genuine files flagged by a codec trace | … by bandwidth alone | Lossless copies flagged by a codec trace | … by bandwidth alone |
|---|---|---|---|---|
| Training | 0 of 444 | 9 of 444 | 1537 of 1620 | 32 of 1620 |
| Development | 0 of 68 | 0 of 68 | 695 of 816 | 35 of 816 |
| Held out | 0 of 144 | 3 of 144 | 669 of 716 | 14 of 716 |

Every false flag came from bandwidth alone, which found only 81 of 2,982 flagged copies, most of them Opus. The split was chosen after seeing all three sets, so these figures describe it and do not test it.

### Processed copies

A lossless copy is often processed before it is saved. `Tools/Corpus/build_corpus.py --processed` makes such copies, each ending in 16 bits, and the report scores them apart from the other files. The processing is a 1,237-sample trim, TPDF dither, −1.3 dB with dither, +4 dB into a limiter with dither, and resampling between 44.1 and 48 kHz with dither.

Each cell counts the copies flagged by a codec trace, then by bandwidth alone, out of 17 recordings (11 from MUSDB18-HQ and 6 from the development set, all available for tuning):

| Source of the copy | Trimmed | Dithered | Gain | Limited | Resampled |
|---|---|---|---|---|---|
| LAME 128 kbps | 17 + 0 | 17 + 0 | 17 + 0 | 17 + 0 | 0 + 15 |
| LAME 320 kbps | 15 + 2 | 15 + 1 | 11 + 4 | 14 + 2 | 0 + 11 |
| LAME V0 | 16 + 0 | 16 + 0 | 15 + 0 | 14 + 0 | 0 + 1 |
| Apple AAC 256 kbps | 14 + 0 | 15 + 0 | 12 + 0 | 11 + 0 | 0 + 1 |
| Apple HE-AAC v1 64 kbps | 15 + 1 | 15 + 0 | 15 + 0 | 15 + 0 | 0 + 0 |
| Opus 96 kbps | 13 + 3 | 12 + 3 | 11 + 4 | 13 + 3 | 12 + 2 |
| All, of 102 | 90 + 6 | 90 + 4 | 81 + 8 | 84 + 5 | 12 + 30 |
| Passed as authentic, of 102 | 1 | 0 | 4 | 6 | 27 |

Resampling removes every trace but the Opus one, because the block grids and the band replication are searched for at the file's own sample rate. A low-bitrate source then still shows its bandwidth, but resampled V0 and AAC 256 kbps copies mostly pass as authentic (26 of 34). The other steps leave the grid but can remove the coded values: after a level change no V0 or AAC 256 kbps copy keeps its bitrate estimate.

No genuine file was flagged by a codec trace, whether untouched (17) or processed (68). One limited copy was flagged by bandwidth alone. This is a small sample, made with one resampler, one limiter and one level change.

The enum owns the current user-facing labels, while the underlying class and associated source estimate remain independently testable.

---

## Result Model

Each result keeps three things apart: what the file declares, what was measured, and the source estimated from the measurements. The display strings are derived from typed values and are unchanged.

### Stream properties (`StreamProperties`)

Read from Core Audio without decoding, once per opened file. A value that cannot be read is empty; nothing is estimated from the decoded audio.

| Field | Source |
|-------|--------|
| Container | `kAudioFilePropertyFileFormat` (`WAVE`, `AIFF`, `m4af`, `caff`, `flac`, `MPG3`, `adts`, `Oggf`) |
| Codec | First `kAudioFilePropertyFormatList` entry, else the data format: PCM, ALAC, FLAC, MP3, AAC-LC, HE-AAC v1, HE-AAC v2, Opus, or other with its four-character code. The data format alone describes only the AAC-LC core of HE-AAC |
| Sample rate, channels | Decoded output format. HE-AAC reports 44.1 kHz, not its 22.05 kHz core |
| Channel layout | Format-list layout tag, omitted when it only states a channel count |
| Bit depth | PCM: bits per channel and the float flag. ALAC and FLAC: format flags 1/2/3/4 = 16/20/24/32 bits. Lossy streams have none: the encoder's input depth is not a property of the stream |
| Duration | Decodable frames ÷ sample rate (the packet table's valid frames where one exists, so encoder priming and remainder are excluded) |
| Average bitrate | `kAudioFilePropertyAudioDataByteCount` × 8 ÷ duration. Headers and tags are excluded |
| PCM data rate | Sample rate × channels × bit depth, for lossless streams only |
| System bitrate | `kAudioFilePropertyBitRate`, the source of the existing "reported bitrate" text. It is an average, not a claim |
| Claimed bitrate | What the stream's own headers state (below). Absent for PCM, ALAC, FLAC and Opus |
| Encoder | MP3 only: the encoder text of the Xing or Info tag, and the low-pass LAME records there |
| Rate control | PCM, lossless, constant, constant-or-average, variable, or unknown |

**AAC claim.** The magic cookie of an MP4 AAC stream holds an MPEG-4 elementary stream descriptor (ISO/IEC 14496-1). Its decoder configuration descriptor (tag 4) carries a maximum and an average bitrate. A non-zero average is the claim; constant and average-bitrate encodes cannot be told apart from it, so rate control is *constant or average*. An average of zero with a non-zero maximum means *variable*. Descriptor lengths use the 7-bit continuation encoding, and any structure that does not fit the cookie yields no claim. HE-AAC v1 encoded at 48 kbps claims 48 kbps while its audio data averages less; the two are kept as separate fields.

**MP3 claim.** The first MPEG frame after any ID3v2 tags (confirmed by a chain of frames) is checked for a Xing, Info or VBRI header frame. *Info* marks a constant-bitrate stream: its claim is the next frame's bitrate. *Xing* and *VBRI* mark a variable stream with no claim. Without a header frame, the first frame's bitrate is recorded as a first-frame claim, because nothing says the rest of the stream matches it.

### Detected bandwidth (`DetectedBandwidth`)

Frequencies measured from the decoded audio: the cutoff (the codec wall a tier was read from, else the fused cutoff), Nyquist, and for lossless containers the floor-relative band edge and the codec low-pass estimate (the abrupt-shelf frequency when that test fired, otherwise the band edge). The SBR crossover is included only when replication was detected, the median Opus intensity start only when the intensity layout was detected or decided the tier, and the 99th-percentile edge of loud frames only when it was measured. These are measurements only; which of them decides the tier is unchanged (see [Source label for transcodes](#source-label-for-transcodes)).

### Source estimate (`SourceEstimate`)

| Kind | Meaning |
|------|---------|
| `lossless` | No lossy source is evident |
| `unknown` | No estimate could be made (no usable codec wall, or declared HE-AAC without a measurable crossover) |
| `codec_only` | An MP3 or AAC grid was found, but nothing shows the bitrate |
| `lossy` | A bitrate tier with a codec hypothesis |

A lossy estimate records the tier in kbps (with an upper end when the evidence covers a range), the codec (unknown, MP3, AAC, Opus, HE-AAC, HE-AAC v1, HE-AAC v2), how the codec is known (`stream`: the stream declares it, so a profile chosen from the file extension alone gives an unknown codec; `signal`: a codec signature was found in the decoded audio; `none`: bandwidth only), what the tier was read from (a cutoff ladder, the SBR crossover, the Opus intensity layout, or coded values, which have no frequency), and that measurement's frequency.

The label is `"<kbps> kbps"` plus a codec suffix that is added only when the stream does not already say the codec:

| Codec | Suffix |
|-------|--------|
| HE-AAC (signature, version unknown) | ` HE-AAC` |
| HE-AAC v1 / v2 (declared by the stream) | ` HE-AAC v1` / ` HE-AAC v2` |
| Opus, MP3 or AAC found by signature in another stream | ` Opus`, ` MP3`, ` AAC` |
| Anything else | none |

The high-bitrate confidence penalty applies to unsuffixed tiers of 192, 224, 256 and 320 kbps, exactly as before.

### CSV columns

All exports append, after the existing columns: `container_format`, `stream_codec`, `sample_rate_hz`, `channels`, `bit_depth` (an `f` suffix marks float), `duration_seconds`, `claimed_kbps`, `claimed_kbps_source`, `average_kbps`, `pcm_kbps`, `rate_control`, `source_kind`, `source_kbps`, `source_codec`, `source_codec_basis`, `source_tier_basis`, `source_evidence_khz`, `source_upper_kbps`, `encoder`, `encoder_lowpass_khz`, the grid offsets and scores (`aac_grid_*`, `mp3_grid_*`), `earlier_codec`, `bitrate_comparison`, `codec_wall_khz`, `codec_wall_drop_db`, `coded_codec`, `coded_block_fraction` and `coded_value_kbps`. Stream columns are filled for files the system decoder cannot read when Audio File Services can still open them.

---

## Spectrogram Rendering

The spectrogram is display-only: no verdict, confidence, or evidence value depends on it.

```
channel      = first decoded channel, read in 65,536-frame chunks (the stream is never held whole)
frame        = 2048-sample Hann window, hop 512 (75% overlap), real FFT → 1024 magnitude bins
timeBins     = 1 + (frames − 2048) / 512
columns      = min(4096, timeBins)
column(f)    = ⌊f × columns / timeBins⌋                       // frames spread evenly over columns
peak[c][k]   = max over frames f in column c of |X_f[k]|      // per-bin maximum, not mean
fullScale    = Σ w[n]                                          // a full-scale sine's peak in the packed FFT, which returns 2X
dBFS         = 20 × log₁₀(max(peak, 10⁻¹²) / fullScale)
intensity    = clamp((dBFS + 120) / 120, 0, 1)
level        = round(255 × intensity)                          // one byte per pixel
rows         = 1024, y = 0 at the top; row y spans the frequencies between the edges u = 1 − y/1024 and 1 − (y+1)/1024
linear edge  = Nyquist × u
log edge     = 20 Hz × (Nyquist / 20 Hz)^u
row level    = loudest bin in the span, or a blend of the two nearest bins where the span is narrower than one bin
```

Recordings shorter than about 47.6 s at 44.1 kHz (4,096 frames) keep one column per FFT frame. Longer recordings merge frames, so each image stays at most 4,096 × 1,024 one-byte pixels (4 MiB) regardless of duration or sample rate. Taking the per-bin maximum keeps short high-frequency bursts and the top edge of a shelf visible after merging; a mean would dilute them by the number of merged frames. Each column is converted to levels as soon as its last frame arrives, so only one column of magnitudes is kept. A 256-colour palette turns levels into colour when the image is drawn: Oklab lightness is 0.98 × t^0.9 for level t (0…1), with hue turning from 285° through red to 105° and chroma 0.21 × sin(π × t^0.8), so lightness alone tells the level. Samples that are not numbers draw as silence. A container that reports more frames than it decodes leaves trailing columns empty; those are cropped.

## Spectrogram Visual Guide

On the spectrogram, a lossless file made from a lossy one often shows a horizontal "wall": a sharp, flat line below Nyquist where all energy stops. Genuine content usually fades towards the top of the display instead. Neither is proof. Some genuine recordings have a wall, and high-bitrate encodes may have none.

| What you see | Interpretation |
|---|---|
| Sharp horizontal cutoff below Nyquist | Possibly from a lossy source; a codec trace is needed to say more |
| Energy gradually fading to Nyquist | Lossless, or a very high bitrate |
| Cutoff at ~16 kHz | Matches ~128 kbps MP3 |
| Cutoff at ~20 kHz | Matches ~320 kbps MP3 |
| Three detection methods agree closely | High confidence shelf present |
| Methods disagree by >2 kHz | Ambiguous — likely no clear shelf or borderline |

---

## Known Limitations

- **HE-AAC / SBR**: Spectral Band Replication synthesises the high band from the low band, so the decoded cutoff reflects the SBR stop frequency rather than the bitrate. SBR detection (see *Spectral Band Replication*) now locates the crossover and classifies that instead. Crossover tiers are calibrated on Apple's encoder at 44.1 kHz only; Parametric Stereo is not detected from the signal, so transcodes cannot be attributed to v1 or v2; and quiet material re-quantised to 16 bits can bury the replicated detail.
- **Opus fullband encodes**: Opus remains fullband (about 20 kHz) from moderate bitrates upward, so its cutoff carries no tier. Stereo tiers now come from the CELT intensity-stereo layout (see *Opus Intensity Stereo*). Mono and near-mono material has no measurable layout and gets no estimate. Above 134 kbps the layout only bounds the bitrate from below, so 160, 192 and 256 kbps Opus all read as 160–256 kbps, and 160 kbps-to-lossless transcodes are rarely detected. The tier table is calibrated on libopus VBR at 64–160 kbps; other encoders and the 48 and 56 kbps rows are unvalidated. Joint-stereo regions of other codecs that happen to start within a few hundred hertz of a CELT edge can be mistaken for intensity stereo; those files are transcodes in any case, but receive an Opus label.
- **Genuine lossless on acoustic material**: The earlier cutoff-ratio decision confirmed no genuine training file as authentic and flagged 12.4% as transcodes. Bandwidth-edge evidence confirmed 34.9% (45/129) of SQAM genuine and upsampled training files and flagged 2.3% (3/129). All three flags come from one recording (EBU SQAM 32 and its upsampled copy), which carries a genuine 15.5 kHz shelf that is indistinguishable from a codec low-pass, so it now reads as **Bandwidth looks lossy**. With transient bandwidth, 76.6% (333/435) of genuine and upsampled training files across all sets are confirmed (SQAM 47.3%, MUSDB18-HQ 88.7%, Freischütz 100%). The remaining genuine files are mostly solo instruments, voice and short excerpts whose loud frames never reach 21 kHz, or whose band edge is a steep converter or resampler filter.
- **Near-transparent lossy sources**: AAC 256 kbps (Apple and FFmpeg) and LAME V0 do not low-pass in the 20–21.5 kHz region at 44.1 kHz, so their decodes carry the same long-term and transient bandwidth as genuine material. On the training split, 73.4% (213/290) of Apple AAC 256 kbps-to-ALAC and LAME V0-to-FLAC transcodes reach the authentic assessment; their band edge, transient upper edge, exceeding fraction, and wall depth distributions match genuine files. The authentic verdict is therefore labelled "Lossless or high-bitrate lossy" rather than claiming the file is lossless. Those figures predate earlier encode traces, which now catch most of them: 8.0% (23/286) of the training transcodes still reached it, and 3.0% (9/296, test signals included) do with [coded values](#coded-values). Within-frame sparsity and time–frequency holes separate part of the V0 and FFmpeg AAC 256 decodes, but not reliably enough to gate on.
- **20–20.5 kHz band limits**: HE-AAC v1 64 kbps, Opus 96 kbps, and some MP3 320 kbps transcodes end at the same 20.2–20.5 kHz as steep genuine mastering filters. Long-term spectral shape alone cannot separate them, so these are left inconclusive rather than flagged: HE-AAC v1 transcode detection fell from 30/43 to 1/43 and Opus 96 kbps from 30/43 to 24/43, while overall recall rose. SBR detection now recovers the HE-AAC cases (see *Spectral Band Replication*); Opus and MP3 320 kbps remain inconclusive. Genuine material in this region is now confirmed when its loud frames exceed 21 kHz and its edge has no wall; MP3 320 kbps shows a 22–63 dB wall and no frame past 20.7 kHz, and Opus a 32–52 dB wall.
- **Undithered requantisation**: Genuine SQAM files sit on a TPDF-dither floor about 4–5 dB above the undithered requantisation floor of the corpus transcodes. The method deliberately does not use absolute floor level, because a transcoder that dithers would defeat it.
- **Undecodable streams**: Apple's FLAC decoder cannot read streams whose block size changes from block to block. These files fail analysis with a read error rather than receiving a verdict.
- **Very short files**: Files under ~8 seconds yield fewer than 6 Welch segments, reducing stability and suppression evidence. Confidence is appropriately reduced via `sampleSupport`.
- **High-sample-rate files**: Absolute source-bandwidth mapping avoids the previous proportional-scaling error, but encoder behaviour and genuinely ultrasonic content at uncommon sample rates have not yet been empirically validated.
- **VBR MP3**: The tier reflects the low-pass of the mode, so V2 reads as 192 kbps whatever the file averages. A V0 file gets no estimate, although its lossless copies usually do.
- **Encoder-dependent bitrate tiers**: The ladders cover LAME, Apple AAC and FFmpeg AAC at 44.1 kHz. Other encoders place their low-passes elsewhere, which gives no estimate or, near another tier, a wrong one.
- **Coded values**: They survive lossless conversion only. Resampling, a level change, dither beyond the last bit, or an edit that shifts the two channels apart removes them. They describe the latest encode, so an earlier one at a lower bitrate shows only through its low-pass, and sparse recordings can read low.
- **Earlier encode traces**: MP3-to-AAC detection was checked on 16 files only, AAC-to-AAC re-encodes are not judged, and Opus or HE-AAC sources leave no grid this method searches for. Resampling removes the grid, so a resampled copy is judged by its bandwidth alone and a high-bitrate one usually passes as authentic (see [Processed copies](#processed-copies)).
- **Corpus coverage**: The deterministic native runtime corpus covers AAC, ALAC, FLAC, and AAC-to-ALAC transcoding. Test-only external encoders add LAME MP3 and Opus CBR/VBR coverage when available; these tools are not linked, bundled, or required by the application. The controlled ground-truth corpus (`Tools/Corpus/`) adds LAME CBR/VBR, FFmpeg and Apple AAC-LC, Apple HE-AAC v1 (32/48/64 kbps) and v2 (24/32 kbps), libopus VBR (64/96/128/160 kbps), upsampled controls, and disguised transcodes generated from the EBU SQAM recordings. Those sources are 44.1 kHz/16-bit and dominated by solo acoustic material, so dense modern masters and native high-sample-rate sources remain under-represented.
