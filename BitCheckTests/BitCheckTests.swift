//
//  BitCheckTests.swift
//  BitCheckTests
//
//  Created by Timothy Hudson on 28/2/2026.
//

import Accelerate
import AppKit
import AudioToolbox
import AVFoundation
import Foundation
import Testing
@testable import BitCheck

struct BitCheckTests {
    @Test func codecDetectionUsesStreamFormatBeforeContainerExtension() {
        #expect(
            CodecProfile.detect(formatID: kAudioFormatAppleLossless, fileExtension: "m4a") == .lossless
        )
        #expect(
            CodecProfile.detect(formatID: kAudioFormatMPEG4AAC, fileExtension: "m4a") == .aac
        )
        #expect(
            CodecProfile.detect(formatID: kAudioFormatOpus, fileExtension: "ogg") == .opus
        )
    }

    @Test func cutoffClassificationDoesNotScaleWithOutputSampleRate() {
        let standardRate = CodecProfile.mp3.classifyContinuous(cutoffHz: 16_000, sampleRate: 44_100)
        let highRate = CodecProfile.mp3.classifyContinuous(cutoffHz: 16_000, sampleRate: 96_000)

        #expect(standardRate.label == "128 kbps")
        #expect(highRate.label == standardRate.label)
        #expect(highRate.score == standardRate.score)
    }

    @Test func codecFamiliesUseIndependentBandwidthRanges() {
        #expect(CodecProfile.mp3.classifyContinuous(cutoffHz: 11_000, sampleRate: 44_100).label == "64 kbps")
        #expect(CodecProfile.aac.classifyContinuous(cutoffHz: 13_000, sampleRate: 44_100).label == "64 kbps")
        #expect(CodecProfile.opus.classifyContinuous(cutoffHz: 15_500, sampleRate: 48_000).label == "128 kbps")
    }

    @Test func validCutoffsUseTheNearestGranularTierAcrossReferenceGaps() {
        let formerGap = CodecProfile.mp3.classifyContinuous(cutoffHz: 16_600, sampleRate: 44_100)
        let invalid = CodecProfile.mp3.classifyContinuous(cutoffHz: .nan, sampleRate: 44_100)

        #expect(formerGap.label == "128 kbps")
        #expect(formerGap.score >= 0.30)
        #expect(invalid.label == "unknown")
        #expect(invalid.score == 0)
    }

    @Test func aacProfileComesFromTheStreamFormat() {
        #expect(AACProfile.detect(formatID: kAudioFormatMPEG4AAC) == .lowComplexity)
        #expect(AACProfile.detect(formatID: kAudioFormatMPEG4AAC_HE) == .highEfficiency)
        #expect(AACProfile.detect(formatID: kAudioFormatMPEG4AAC_HE_V2) == .highEfficiencyV2)
        #expect(AACProfile.detect(formatID: kAudioFormatMPEGLayer3) == nil)
        #expect(CodecProfile.detect(formatID: kAudioFormatMPEG4AAC_HE_V2, fileExtension: "m4a") == .aac)
    }

    @Test func spectralBandReplicationIsDetectedFromQMFGridLockedPatches() {
        let sampleRate = 44_100
        let qmfBandHz = Double(sampleRate) / 128
        let crossoverHz = 28 * qmfBandHz

        func evidence(highBand: SyntheticHighBand) -> SpectralBandReplicationEvidence {
            let samples = Self.syntheticReplicationSignal(
                sampleRate: sampleRate,
                seconds: 8,
                crossoverHz: crossoverHz,
                highBand: highBand
            )
            return NativeTrueBitrateAnalyzer.spectralBandReplicationEvidence(
                channels: [samples, samples],
                regionRanges: [0..<samples.count],
                sampleRate: sampleRate
            )
        }

        // An SBR patch translates the low band by a whole number of QMF bands.
        let replicated = evidence(highBand: .shiftedCopy(hz: 18 * qmfBandHz))
        #expect(replicated.isDetected, "Replication not detected: \(replicated)")
        let measuredCrossover = replicated.crossoverHz ?? 0
        #expect(abs(measuredCrossover - crossoverHz) <= qmfBandHz, "Crossover \(measuredCrossover) Hz")

        // A copy half a QMF band off the grid (like transform-domain folding)
        // and an independent high band must not be mistaken for SBR.
        let offGrid = evidence(highBand: .shiftedCopy(hz: 18.5 * qmfBandHz))
        #expect(!offGrid.isDetected, "Off-grid copy detected as SBR: \(offGrid)")
        let independent = evidence(highBand: .independent)
        #expect(!independent.isDetected, "Independent high band detected as SBR: \(independent)")
    }

    @Test func spectralBandReplicationCrossoverMapsToHighEfficiencyTiers() {
        func evidence(crossoverHz: Double) -> SpectralBandReplicationEvidence {
            SpectralBandReplicationEvidence(
                crossoverHz: crossoverHz,
                replicatedBandFraction: 0.9,
                replicatedBandCount: 30,
                belowCrossoverFraction: 0,
                correlationMargin: 0.35
            )
        }
        let band = 44_100.0 / 128

        // A transcode carries no profile: the combined ladder applies, even
        // inside a lossless container and despite a near-Nyquist cutoff.
        let transcoded = CodecProfile.lossless.classifyContinuous(
            cutoffHz: 20_300, sampleRate: 44_100, spectralBandReplication: evidence(crossoverHz: 28 * band)
        )
        #expect(transcoded.label == "64 kbps HE-AAC")
        #expect(CodecProfile.lossless.classifyContinuous(
            cutoffHz: 20_300, sampleRate: 44_100, spectralBandReplication: evidence(crossoverHz: 23 * band)
        ).label == "32 kbps HE-AAC")
        #expect(CodecProfile.aac.classifyContinuous(
            cutoffHz: 19_000, sampleRate: 44_100,
            spectralBandReplication: evidence(crossoverHz: 25 * band), aacProfile: .highEfficiencyV2
        ).label == "32 kbps HE-AAC v2")
        #expect(CodecProfile.aac.classifyContinuous(
            cutoffHz: 20_300, sampleRate: 44_100,
            spectralBandReplication: evidence(crossoverHz: 26 * band), aacProfile: .highEfficiency
        ).label == "48 kbps HE-AAC v1")
        #expect(evidence(crossoverHz: 28 * band).confidence >= 0.90)

        // Declared HE-AAC without measurable replication claims no tier, and
        // AAC-LC keeps cutoff classification.
        #expect(CodecProfile.aac.classifyContinuous(
            cutoffHz: 20_300, sampleRate: 44_100, spectralBandReplication: .none, aacProfile: .highEfficiency
        ).label == "unknown")
        #expect(CodecProfile.aac.classifyContinuous(
            cutoffHz: 16_000, sampleRate: 44_100, spectralBandReplication: .none, aacProfile: .lowComplexity
        ).label == "128 kbps")
    }

    @Test func nativeHighEfficiencyAACReportsProfileAndReplicationTier() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "bit-check-heaac-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appending(path: "tonal-source.wav")
        try writeTonalSource(to: source, durationSeconds: 8)
        let fixtures = [
            ("aach", 64_000, "HE-AAC v1"),
            ("aacp", 32_000, "HE-AAC v2"),
        ]
        for (dataFormat, bitrate, profileName) in fixtures {
            let encoded = directory.appending(path: "\(dataFormat)-\(bitrate).m4a")
            try convert(source, to: encoded, fileFormat: "m4af", dataFormat: dataFormat, bitrate: bitrate, strategy: nil)
            let metadata = NativeTrueBitrateAnalyzer.inspect(file: encoded)
            let result = NativeTrueBitrateAnalyzer.analyze(file: encoded)
            #expect(metadata.codecName == profileName)
            #expect(result.features?.sbrDetected == true, "SBR not detected in \(profileName): \(describe(result))")
            #expect(result.actualBitrate.hasSuffix(profileName), "Unexpected estimate \(result.actualBitrate)")
        }
    }

    @Test func opusIntensityStereoIsDetectedOnTheCELTBandGrid() {
        func evidence(sampleRate: Int, sharedFromHz: Double?, identical: Bool = false) -> OpusIntensityStereoEvidence {
            let channels = Self.syntheticIntensityStereoSignal(
                sampleRate: sampleRate, seconds: 8, sharedFromHz: sharedFromHz, identicalChannels: identical
            )
            return NativeTrueBitrateAnalyzer.opusIntensityStereoEvidence(
                channels: channels, regionRanges: [0..<channels[0].count], sampleRate: sampleRate
            )
        }

        // A shared shape from a CELT band edge (12 kHz, band 19) up, at the
        // native Opus rate and after resampling to 44.1 kHz.
        for sampleRate in [48_000, 44_100] {
            let intensity = evidence(sampleRate: sampleRate, sharedFromHz: 12_000)
            #expect(intensity.isDetected, "Intensity stereo not detected at \(sampleRate) Hz: \(intensity)")
            #expect(intensity.medianIntensityStartHz == 12_000, "Start \(String(describing: intensity.medianIntensityStartHz))")
            #expect((intensity.medianFlatDeviationDb ?? 99) < 0.5)
        }

        // A shared region that starts off the CELT grid (another codec's
        // joint-stereo band), independent channels and identical channels
        // carry no Opus signature.
        let offGrid = evidence(sampleRate: 44_100, sharedFromHz: 13_000)
        #expect(!offGrid.isDetected, "Off-grid shared region detected as Opus: \(offGrid)")
        let independent = evidence(sampleRate: 44_100, sharedFromHz: nil)
        #expect(independent.isMeasurable && !independent.isDetected, "Independent channels: \(independent)")
        let mono = evidence(sampleRate: 44_100, sharedFromHz: nil, identical: true)
        #expect(!mono.isMeasurable, "Identical channels should not be measurable: \(mono)")
    }

    @Test func opusIntensityLayoutMapsToBitrateTiers() {
        func evidence(_ counts: [Int: Int]) -> OpusIntensityStereoEvidence {
            var slots = [Int](repeating: 0, count: 22)
            for (band, count) in counts { slots[band] = count }
            return OpusIntensityStereoEvidence(startBandCounts: slots, firstBand: 12)
        }
        let ninetySix = evidence([19: 600, 18: 200, 21: 200])
        #expect(ninetySix.isDetected)
        #expect(ninetySix.medianIntensityStartHz == 12_000)
        #expect(CodecProfile.opus.classifyContinuous(cutoffHz: 20_000, sampleRate: 48_000, opusIntensityStereo: ninetySix).label == "96 kbps")
        // Inside a lossless container the label names the codec ancestry.
        #expect(CodecProfile.lossless.classifyContinuous(cutoffHz: 20_000, sampleRate: 44_100, opusIntensityStereo: ninetySix).label == "96 kbps Opus")
        #expect(CodecProfile.opus.classifyContinuous(cutoffHz: 20_000, sampleRate: 48_000, opusIntensityStereo: evidence([15: 700, 16: 300])).label == "64 kbps")
        #expect(CodecProfile.opus.classifyContinuous(cutoffHz: 20_000, sampleRate: 48_000, opusIntensityStereo: evidence([20: 800, 21: 200])).label == "128 kbps")
        // Low-rate encodes leave many frames without a shared top band, but
        // an intensity region starting at or below 6.8 kHz is itself proof.
        let lowRate = evidence([15: 250, 21: 750])
        #expect(lowRate.isDetected, "Low-rate layout not detected: \(lowRate)")
        #expect(CodecProfile.lossless.classifyContinuous(cutoffHz: 20_000, sampleRate: 44_100, opusIntensityStereo: lowRate).label == "64 kbps Opus")
        // Shared bands that are only roughly flat are not intensity stereo.
        var rough = evidence([19: 800, 21: 200])
        rough.medianFlatDeviationDb = 0.8
        #expect(!rough.isDetected)

        // A declared Opus stream with stereo frames and no intensity region
        // runs above the top intensity threshold.
        let noIntensity = evidence([21: 1_000])
        #expect(!noIntensity.isDetected && noIntensity.isMeasurable)
        #expect(CodecProfile.opus.classifyContinuous(cutoffHz: 20_000, sampleRate: 48_000, opusIntensityStereo: noIntensity).label == "160 kbps")
        // Elsewhere, absent intensity stereo leaves cutoff classification alone.
        #expect(CodecProfile.lossless.classifyContinuous(cutoffHz: 16_000, sampleRate: 44_100, opusIntensityStereo: noIntensity).label == "128 kbps")
    }

    @Test func onlyIndependentFilenameLabelsAreTrainable() {
        let explicit = TrainingLabelParser.parse(fileName: "reference [REAL 128]", reportedBitrate: "320 kbps")
        let unlabelled = TrainingLabelParser.parse(fileName: "ordinary track", reportedBitrate: "320 kbps")
        let corrupted = TrainingLabelParser.parse(fileName: "track [CORRUPTED]", reportedBitrate: "128 kbps")

        #expect(explicit.label == "128 kbps")
        #expect(explicit.isTrainable)
        #expect(unlabelled.label.isEmpty)
        #expect(!unlabelled.isTrainable)
        #expect(!corrupted.isTrainable)
    }

    @Test func analysisWindowsStayWithinDistributedRegions() {
        let regions = [0..<20_000, 30_000..<50_000]
        let starts = NativeTrueBitrateAnalyzer.analysisWindowStarts(
            regionRanges: regions,
            fftLength: 1_000,
            hopLength: 500,
            maxWindows: 12
        )

        #expect(starts.count == 12)
        #expect(starts.contains(where: { $0 < 20_000 }))
        #expect(starts.contains(where: { $0 >= 30_000 }))
        #expect(starts.allSatisfy { start in
            regions.contains(where: { $0.contains(start) && $0.contains(start + 999) })
        })
    }

    @Test func cutoffFusionFindsAnIdealSixteenKilohertzShelf() {
        let sampleRate = 44_100.0
        let fftLength = 8_192
        let binCount = fftLength / 2
        let frequencyResolution = sampleRate / Double(fftLength)
        let cutoffBin = Int((16_000 / frequencyResolution).rounded())
        let power = (0..<binCount).map { $0 <= cutoffBin ? Float(1) : Float(1e-8) }
        let spectrumDb = power.map { 10 * log10f($0) }

        let evidence = NativeTrueBitrateAnalyzer.cutoffEvidence(
            powerSpectrum: power,
            spectrumDb: spectrumDb,
            frequencyResolution: frequencyResolution,
            nyquistHz: sampleRate / 2
        )

        #expect(abs(evidence.gradientHz - 16_000) < 800)
        #expect(abs(evidence.energyHz - 16_000) < 800)
        #expect(abs(evidence.noiseFloorHz - 16_000) < 800)
        #expect(abs(evidence.fusedHz - 16_000) < 400)
        #expect(evidence.agreement > 0.60)
    }

    /// Builds a 4096-bin dB spectrum from a level function of frequency (Hz).
    private func syntheticSpectrum(sampleRate: Double, level: (Double) -> Double) -> (db: [Float], resolution: Double) {
        let resolution = sampleRate / 8_192
        return ((0..<4_096).map { Float(level(Double($0) * resolution)) }, resolution)
    }

    private func bandwidthAssessment(sampleRate: Double, level: (Double) -> Double)
        -> (LosslessBandwidthEvidence, LosslessBandwidthAssessment) {
        let spectrum = syntheticSpectrum(sampleRate: sampleRate, level: level)
        let evidence = NativeTrueBitrateAnalyzer.losslessBandwidthEvidence(
            spectrumDb: spectrum.db,
            frequencyResolution: spectrum.resolution,
            nyquistHz: sampleRate / 2
        )
        return (evidence, NativeTrueBitrateAnalyzer.assessLosslessBandwidth(evidence))
    }

    /// Gentle programme slope, then a converter anti-alias skirt into the floor near Nyquist.
    private func naturalRollOff(_ hz: Double) -> Double {
        if hz <= 20_000 { return max(-80, -20 - 1.5 * (hz - 1_000) / 1_000) }
        return max(-80, -48.5 - 15 * (hz - 20_000) / 1_000)
    }

    @Test func codecShelfOntoFlatFloorIsATranscode() {
        let (evidence, assessment) = bandwidthAssessment(sampleRate: 44_100) { $0 <= 16_000 ? -20 : -90 }
        #expect(abs(evidence.edgeHz - 16_000) < 150)
        #expect((evidence.shelfDropDb ?? 0) > 40)
        #expect(assessment == .transcoded)
    }

    @Test func naturalRollOffToNyquistIsAuthentic() {
        let (evidence, assessment) = bandwidthAssessment(sampleRate: 44_100, level: naturalRollOff)
        #expect(evidence.edgeHz >= NativeTrueBitrateAnalyzer.authenticBandEdgeHz)
        #expect(assessment == .authentic)
    }

    @Test func codecShelfWithDecayingResidueIsATranscode() {
        // Some decoders leave a slowly decaying residue above the low-pass rather than a flat floor.
        let (evidence, assessment) = bandwidthAssessment(sampleRate: 48_000) { hz in
            hz <= 18_500 ? 15 : -50 - 5 * (hz - 18_500) / 1_000
        }
        #expect(evidence.hasAbruptCodecShelf)
        #expect(abs(evidence.codecCutoffHz - 18_500) < 300)
        #expect(assessment == .transcoded)
    }

    @Test func gradualEarlyRollOffIsUndecidableNotATranscode() {
        let (_, assessment) = bandwidthAssessment(sampleRate: 44_100) { max(-80, -20 - 4 * ($0 - 2_000) / 1_000) }
        guard case .undecidable = assessment else {
            Issue.record("Expected undecidable, got \(assessment)")
            return
        }
    }

    @Test func flatSpectrumToNyquistIsAuthentic() {
        let (evidence, assessment) = bandwidthAssessment(sampleRate: 48_000) { _ in -30 }
        #expect(evidence.reachesBandLimit)
        #expect(assessment == .authentic)
    }

    @Test func bassOnlyMaterialOnAFlatFloorIsNotAuthentic() {
        // Programme below 1 kHz, then the noise floor all the way to Nyquist.
        let (evidence, assessment) = bandwidthAssessment(sampleRate: 44_100) { $0 < 800 ? -10 : -80 }
        #expect(!evidence.reachesBandLimit)
        #expect(assessment != .authentic)
    }

    @Test func upsampledMasterIsJudgedInsideItsSourceBand() {
        // A 44.1 kHz master whose converter skirt reaches its floor at 21.6 kHz,
        // resampled to 96 kHz with a stop band from 22.6 kHz.
        let (evidence, assessment) = bandwidthAssessment(sampleRate: 96_000) { hz in
            if hz > 22_600 { return -130 }
            if hz <= 20_000 { return -20 - 1.5 * (hz - 1_000) / 1_000 }
            return max(-80, -48.5 - 20 * (hz - 20_000) / 1_000)
        }
        #expect(evidence.analysisLimitHz < 23_000)
        #expect(assessment == .authentic)
    }

    @Test func upsampledTranscodeStillShowsItsCodecShelf() {
        let (evidence, assessment) = bandwidthAssessment(sampleRate: 96_000) { $0 <= 16_000 ? -20 : -140 }
        #expect(abs(evidence.edgeHz - 16_000) < 150)
        #expect(assessment == .transcoded)
    }

    @Test func edgeWallSeparatesCodecLowPassFromProgrammeRollOff() {
        // A 20.3 kHz codec low-pass onto a flat floor, versus programme that
        // fades into the same floor at 8 dB/kHz and meets it near 20.7 kHz.
        let (wall, _) = bandwidthAssessment(sampleRate: 44_100) { $0 <= 20_300 ? -30 : -90 }
        let (rollOff, _) = bandwidthAssessment(sampleRate: 44_100) { hz in
            hz <= 14_000 ? -30 : max(-90, -30 - 8 * (hz - 14_000) / 1_000)
        }
        #expect(wall.edgeWallDropDb > 40)
        #expect(rollOff.edgeWallDropDb < NativeTrueBitrateAnalyzer.edgeWallMaximumDropDb)
    }

    @Test func transientFramesPastTheEdgeShowProgrammeBandwidth() {
        let sampleRate = 44_100
        func evidence(transientTopHz: Double?) -> TransientBandwidthEvidence {
            let signal = Self.syntheticTransientSignal(
                sampleRate: sampleRate, seconds: 12, steadyTopHz: 19_000, transientTopHz: transientTopHz
            )
            return NativeTrueBitrateAnalyzer.transientBandwidthEvidence(
                channels: [signal, signal],
                regionRanges: [0..<signal.count],
                sampleRate: sampleRate,
                edgeHz: 19_000,
                limitHz: Double(sampleRate) / 2
            )
        }

        // Cymbal-like bursts carry content to 21.8 kHz although the long-term edge is 19 kHz.
        let programme = evidence(transientTopHz: 21_800)
        #expect(programme.activeFrameCount >= NativeTrueBitrateAnalyzer.transientMinimumActiveFrames)
        #expect(programme.exceedingFraction > 0.10)
        #expect(programme.upperFrameEdgeHz > 21_300)
        #expect(programme.showsProgrammeBandwidth)

        // A codec low-pass at 20 kHz caps the same bursts: they exceed the
        // long-term edge but never reach beyond lossy-encoder bandwidth.
        let ceiling = evidence(transientTopHz: 19_900)
        #expect(ceiling.upperFrameEdgeHz < NativeTrueBitrateAnalyzer.authenticBandEdgeHz)
        #expect(!ceiling.showsProgrammeBandwidth)

        let steady = evidence(transientTopHz: nil)
        #expect(steady.exceedingFraction < 0.01)
        #expect(!steady.showsProgrammeBandwidth)
    }

    @Test func transientEvidenceConfirmsOnlyUndecidableEdgesWithoutAWall() {
        func edge(edgeHz: Double, wallDb: Double, shelfDropDb: Double? = 4) -> LosslessBandwidthEvidence {
            LosslessBandwidthEvidence(
                analysisLimitHz: 22_050, floorDb: -90, edgeHz: edgeHz, shelfDropDb: shelfDropDb,
                headroomDb: 60, edgeIsBroadband: true, reachesBandLimit: false,
                abruptShelfHz: 9_000, abruptShelfDropDb: 3, abruptShelfContrastDb: 3,
                edgeWallDropDb: wallDb
            )
        }
        let transients = TransientBandwidthEvidence(activeFrameCount: 500, exceedingFraction: 0.25, upperFrameEdgeHz: 21_600)
        let capped = TransientBandwidthEvidence(activeFrameCount: 500, exceedingFraction: 0.25, upperFrameEdgeHz: 20_400)

        // Near-limit and natural roll-off edges are confirmed by transients past 21 kHz.
        let nearLimit = edge(edgeHz: 20_600, wallDb: 5)
        guard case .undecidable = NativeTrueBitrateAnalyzer.assessLosslessBandwidth(nearLimit) else {
            Issue.record("Expected the long-term edge alone to be undecidable")
            return
        }
        #expect(NativeTrueBitrateAnalyzer.assessLosslessBandwidth(nearLimit, transient: transients) == .authentic)
        #expect(NativeTrueBitrateAnalyzer.assessLosslessBandwidth(edge(edgeHz: 18_800, wallDb: 6), transient: transients) == .authentic)

        // A wall at the edge, or transients capped below 21 kHz, leave it undecidable.
        #expect(NativeTrueBitrateAnalyzer.assessLosslessBandwidth(edge(edgeHz: 20_300, wallDb: 45), transient: transients) != .authentic)
        #expect(NativeTrueBitrateAnalyzer.assessLosslessBandwidth(nearLimit, transient: capped) != .authentic)

        // A codec shelf is never overridden.
        let shelf = edge(edgeHz: 16_000, wallDb: 5, shelfDropDb: 40)
        #expect(NativeTrueBitrateAnalyzer.assessLosslessBandwidth(shelf, transient: transients) == .transcoded)
    }

    @Test func bandwidthAssessmentDecidesTheLosslessContainerVerdict() {
        var undecided = estimate(inferredBitrate: "lossless", cutoffHz: 21_500, confidence: 0.8, isLossless: true)
        undecided.losslessAssessment = .undecidable(reason: "Inconclusive — test")
        #expect(undecided.verdict == .inconclusive(reason: "Inconclusive — test"))

        var authentic = estimate(inferredBitrate: "lossless", cutoffHz: 4_000, confidence: 0.1, isLossless: true)
        authentic.losslessAssessment = .authentic
        #expect(authentic.verdict == .likelyAuthentic)
        // Bandwidth evidence cannot exclude near-transparent lossy sources,
        // so the label must not claim more than lossless-or-transparent.
        #expect(authentic.verdict.label == "Lossless or high-bitrate lossy")

        var lossy = estimate(inferredBitrate: "128 kbps", cutoffHz: 16_000, confidence: 0.8, isLossless: false)
        lossy.losslessAssessment = .transcoded
        #expect(lossy.verdict == .lossyAsExpected(estimatedSource: "128 kbps"))
    }

    @Test func temporalCutoffEvidenceRetainsDistributionAndPersistence() {
        let evidence = NativeTrueBitrateAnalyzer.temporalCutoffEvidence(
            segmentCutoffsHz: [
                15_900, 16_000, 16_000, 16_050, 16_100,
                16_100, 16_150, 16_200, 19_800, 20_000,
            ],
            referenceCutoffHz: 16_000
        )

        #expect(evidence.sampleCount == 10)
        #expect(evidence.lowerPercentileHz < evidence.medianHz)
        #expect(evidence.medianHz < evidence.upperPercentileHz)
        #expect(evidence.percentileSpreadHz > 3_000)
        #expect(evidence.shelfPersistence == 0.8)
    }

    @Test func analysisIncludesAudioPresentOnlyInSecondChannel() throws {
        let sampleRate = 44_100
        let sampleCount = sampleRate * 2
        let silentChannel = [Float](repeating: 0, count: sampleCount)
        var state: UInt64 = 0xC0FFEE
        let noiseChannel: [Float] = (0..<sampleCount).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1
            let unit = Float((state >> 40) & 0xFFFFFF) / Float(0xFFFFFF)
            return unit * 2 - 1
        }
        let audio = AudioSamples(
            sampleRate: sampleRate,
            channels: [silentChannel, noiseChannel],
            regionRanges: [0..<sampleCount],
            reportedBitrate: "N/A",
            bitrateMode: "Unknown",
            codecProfile: .lossless
        )

        let estimate = try NativeTrueBitrateAnalyzer.estimateBitrate(from: audio)

        #expect(estimate.cutoffHz > 16_000)
        #expect(estimate.cutoffRatio > 0.70)
    }

    @Test func generatedPCMFixtureExposesContainerAndCodecSeparately() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appending(path: "bit-check-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        do {
            let file = try AVAudioFile(forWriting: fileURL, settings: format.settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_024))
            buffer.frameLength = 1_024
            try file.write(from: buffer)
        }

        let metadata = NativeTrueBitrateAnalyzer.inspect(file: fileURL)

        #expect(metadata.containerName == "WAV")
        #expect(metadata.codecName == "Lossless")
        #expect(metadata.displayFormat == "WAV · Lossless")
    }

    @Test func spectrogramWidthIsCappedForLongInput() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appending(path: "bit-check-spectrogram-long-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try writeSpectrogramSource(to: fileURL, sampleRate: 44_100, durationSeconds: 90)

        let output = try SpectrogramRenderer.render(fileURL: fileURL)
        let uncappedFrames = 1 + ((44_100 * 90 - SpectrogramRenderer.fftLength) / SpectrogramRenderer.hopLength)

        #expect(uncappedFrames > SpectrogramRenderer.maxDisplayColumns)
        for image in [output.logImage, output.linearImage] {
            let cgImage = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            #expect(cgImage.width == SpectrogramRenderer.maxDisplayColumns)
            #expect(cgImage.height == SpectrogramRenderer.maxDisplayHeight)
            // Every merged column is drawn, including the last one.
            let pixels = try #require(cgImage.dataProvider?.data as Data?)
            let lastColumnAlpha = (0..<cgImage.height).map { pixels[($0 * cgImage.bytesPerRow) + (cgImage.width - 1) * 4 + 3] }
            #expect(lastColumnAlpha.contains { $0 > 0 })
        }
        #expect(abs(output.durationSeconds - 90) < 0.01)
        #expect(output.sampleRateHz == 44_100)
    }

    @Test func spectrogramKeepsOneColumnPerFrameForShortInput() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appending(path: "bit-check-spectrogram-short-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try writeSpectrogramSource(to: fileURL, sampleRate: 44_100, durationSeconds: 2)

        let output = try SpectrogramRenderer.render(fileURL: fileURL)
        let cgImage = try #require(output.logImage.cgImage(forProposedRect: nil, context: nil, hints: nil))

        #expect(cgImage.width == 1 + ((44_100 * 2 - SpectrogramRenderer.fftLength) / SpectrogramRenderer.hopLength))
        #expect(cgImage.height == SpectrogramRenderer.maxDisplayHeight)
    }

    @Test func fullStreamReadCapturesClippingAndSilenceEvidence() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appending(path: "bit-check-technical-quality-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try writeTechnicalQualitySource(to: fileURL)

        let evidence = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: fileURL)
        #expect(evidence.readError == nil)
        #expect(evidence.missingFrames == 0)
        #expect(evidence.peakAmplitude >= 0.999)
        #expect(evidence.clippingRatio > 0.20)
        #expect(evidence.longestSilenceSeconds >= 1.9)
    }

    @Test func deepAnalysisRetainsTechnicalEvidenceWithoutOverclassifyingClipping() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appending(path: "bit-check-deep-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try writeTechnicalQualitySource(to: fileURL)

        let result = NativeTrueBitrateAnalyzer.analyze(
            file: fileURL,
            includeTechnicalEvidence: true
        )
        let evidence = try #require(result.technicalEvidence)

        #expect(result.success)
        #expect(evidence.clippingRatio > 0.20)
        #expect(evidence.longestSilenceSeconds >= 1.9)
        if case .technicallyDefective = result.verdict {
            Issue.record("Raw clipping or silence evidence must not become a stream-defect verdict without calibration")
        }
    }

    @Test func truncatedFLACAndAACAreTechnicallyDefective() throws {
        let directory = try makeTemporaryDirectory("bit-check-truncated")
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appending(path: "source.wav")
        let flac = directory.appending(path: "intact.flac")
        let aac = directory.appending(path: "intact.m4a")
        try writeBroadbandSource(to: source, durationSeconds: 8)
        try convert(source, to: flac, fileFormat: "flac", dataFormat: "flac")
        try convert(source, to: aac, fileFormat: "m4af", dataFormat: "aac", bitrate: 128_000)

        // Cutting 40% of the bytes leaves STREAMINFO declaring 8 s while
        // only the frames that survive decode.
        let truncatedFLAC = directory.appending(path: "truncated.flac")
        try truncate(flac, to: truncatedFLAC, keeping: 0.6)
        let flacEvidence = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: truncatedFLAC)
        #expect(flacEvidence.declaredFrames == 8 * 48_000)
        #expect(flacEvidence.shortfallSeconds > 2)
        #expect(flacEvidence.findings.first?.kind == .durationShortfall)
        #expect(flacEvidence.findings.first?.severity == .defect)
        try expectDefectiveResult(for: truncatedFLAC)

        // An MP4 cut short loses the sample tables, so it cannot be opened.
        let truncatedAAC = directory.appending(path: "truncated.m4a")
        try truncate(aac, to: truncatedAAC, keeping: 0.6)
        let aacEvidence = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: truncatedAAC)
        #expect(aacEvidence.openFailed)
        #expect(aacEvidence.findings.map(\.kind) == [.unreadable])
        try expectDefectiveResult(for: truncatedAAC)
    }

    @Test func headerDurationBeyondDecodedFramesIsTechnicallyDefective() throws {
        let directory = try makeTemporaryDirectory("bit-check-header-mismatch")
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appending(path: "source.wav")
        let flac = directory.appending(path: "intact.flac")
        try writeBroadbandSource(to: source, durationSeconds: 6)
        try convert(source, to: flac, fileFormat: "flac", dataFormat: "flac")

        // Every audio byte is intact; only STREAMINFO's 36-bit total-samples
        // field is doubled, so the header promises 12 s of a 6 s stream.
        var bytes = try Data(contentsOf: flac)
        #expect(bytes.prefix(4) == Data("fLaC".utf8))
        let fieldOffset = 18
        var packed: UInt64 = 0
        for byte in bytes[fieldOffset..<(fieldOffset + 8)] { packed = packed << 8 | UInt64(byte) }
        let totalMask: UInt64 = (1 << 36) - 1
        #expect(packed & totalMask == 6 * 48_000)
        packed = (packed & ~totalMask) | (packed & totalMask) * 2
        for index in 0..<8 {
            bytes[fieldOffset + index] = UInt8(truncatingIfNeeded: packed >> (56 - 8 * UInt64(index)))
        }
        let mismatched = directory.appending(path: "header-mismatch.flac")
        try bytes.write(to: mismatched)

        let evidence = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: mismatched)
        #expect(evidence.readError == nil)
        #expect(evidence.reachedEndOfFileEarly)
        #expect(evidence.declaredFrames == 12 * 48_000)
        #expect(evidence.decodedFrames == 6 * 48_000)
        #expect(evidence.findings.map(\.kind) == [.durationShortfall])
        try expectDefectiveResult(for: mismatched)
    }

    @Test func hardClippedSineIsAWarningNotADefect() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appending(path: "bit-check-clipped-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        // A 1 kHz sine driven to twice full scale and cut at ±1 has a flat top
        // of about 14 samples on every half cycle.
        try writeSixteenBitStereo(to: fileURL, sampleRate: 44_100, seconds: 6) { frame in
            let value = 2 * sin(2 * Double.pi * 1_000 * Double(frame) / 44_100)
            return Float(max(-1, min(1, value)))
        }

        let evidence = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: fileURL)
        #expect(evidence.clippedRuns >= 2 * 6 * 2_000 - 4)
        let clipping = try #require(evidence.findings.first { $0.kind == .clipping })
        #expect(clipping.severity == .warning)
        #expect(evidence.defects.isEmpty)

        let result = NativeTrueBitrateAnalyzer.analyze(file: fileURL, includeTechnicalEvidence: true)
        #expect(result.integrityFindings.contains { $0.kind == .clipping && $0.severity == .warning })
        if case .technicallyDefective = result.verdict {
            Issue.record("Clipping alone must not make a file technically defective: \(result.analysisStatus)")
        }
    }

    @Test func interSamplePeaksAreFoundWithoutSampleClipping() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appending(path: "bit-check-inter-sample-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        // A quarter-sample-rate sine sampled 45° off its crests: every sample
        // is ±0.849 (−1.4 dBFS) while the waveform between samples peaks at
        // 1.2 (+1.6 dBTP).
        let amplitude = 1.2
        try writeSixteenBitStereo(to: fileURL, sampleRate: 44_100, seconds: 4) { frame in
            Float(amplitude * sin(Double.pi / 2 * Double(frame) + Double.pi / 4))
        }

        let evidence = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: fileURL)
        #expect(evidence.peakAmplitude < 0.85)
        #expect(evidence.clippedSamples == 0)
        #expect(evidence.clippedRuns == 0)
        let truePeak = try #require(evidence.truePeakDBTP)
        #expect(abs(truePeak - 20 * log10(amplitude)) < 0.25, "true peak \(truePeak) dBTP")
        #expect(evidence.truePeakOvers > 10_000)
        #expect(evidence.findings.map(\.kind) == [.interSamplePeaks])
        #expect(evidence.findings.first?.severity == .warning)
        #expect(!evidence.isTechnicallyDefective)
    }

    @Test func cleanControlHasNoFindingsAndKeepsItsSpectralVerdict() throws {
        let directory = try makeTemporaryDirectory("bit-check-clean-control")
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "source.wav")
        let flac = directory.appending(path: "clean.flac")
        try writeBroadbandSource(to: source, durationSeconds: 6)
        try convert(source, to: flac, fileFormat: "flac", dataFormat: "flac")

        let evidence = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: flac)
        #expect(evidence.findings.isEmpty, "Unexpected findings: \(evidence.findingKeys)")
        #expect(evidence.missingFrames == 0)
        let truePeak = try #require(evidence.truePeakDBTP)
        let samplePeak = try #require(evidence.samplePeakDBFS)
        #expect(truePeak >= samplePeak)
        #expect(truePeak < 0)
        #expect(evidence.summary.hasPrefix("No issues"))

        let withChecks = NativeTrueBitrateAnalyzer.analyze(file: flac, includeTechnicalEvidence: true)
        let spectralOnly = NativeTrueBitrateAnalyzer.analyze(file: flac)
        #expect(withChecks.verdict == spectralOnly.verdict)
        #expect(withChecks.verdict == .likelyAuthentic)
    }

    @Test func integrityThresholdsSeparateDefectsWarningsAndInformation() {
        func evidence(
            declared: AVAudioFramePosition = 480_000,
            decoded: AVAudioFramePosition = 480_000,
            readError: String? = nil,
            cancelled: Bool = false,
            clippedRuns: Int64 = 0,
            truePeak: Float = 0.5,
            overs: Int64 = 0,
            silentFrames: AVAudioFramePosition = 0
        ) -> StreamIntegrityEvidence {
            StreamIntegrityEvidence(
                declaredFrames: declared, decodedFrames: decoded, sampleRate: 48_000, channelCount: 2,
                clippedSamples: clippedRuns * 3, longestSilentFrames: silentFrames, peakAmplitude: 0.5,
                readError: readError, cancelled: cancelled, clippedRuns: clippedRuns,
                clippedRunSamples: clippedRuns * 3, truePeakAmplitude: truePeak, truePeakOvers: overs
            )
        }

        // Shortfall must exceed both one second and 0.5% of the declared length.
        #expect(!evidence(decoded: 480_000 - 48_000).isTechnicallyDefective)
        #expect(evidence(decoded: 480_000 - 48_001).isTechnicallyDefective)
        let long: AVAudioFramePosition = 48_000 * 600
        #expect(!evidence(declared: long, decoded: long - 144_000).isTechnicallyDefective)
        #expect(evidence(declared: long, decoded: long - 144_001).isTechnicallyDefective)

        #expect(evidence(decoded: 0, readError: "bad").findings.map(\.kind) == [.unreadable])
        #expect(evidence(decoded: 100_000, readError: "bad").findings.map(\.kind) == [.decodeFailure])
        #expect(evidence(declared: 0, decoded: 0).findings.map(\.kind) == [.emptyStream])
        #expect(evidence(decoded: 0, cancelled: true).findings.isEmpty)

        #expect(evidence(clippedRuns: 9).findings.map(\.severity) == [.info])
        #expect(evidence(clippedRuns: 10).findings.map(\.severity) == [.warning])
        #expect(evidence(truePeak: 1.01, overs: 9).findings.map(\.severity) == [.info])
        #expect(evidence(truePeak: 1.01, overs: 10).findings.map(\.severity) == [.warning])
        #expect(evidence(silentFrames: 48_000 * 10).findings.map(\.kind) == [.longSilence])
        #expect(evidence(silentFrames: 48_000 * 10 - 1).findings.isEmpty)

        let mixed = evidence(decoded: 100_000, clippedRuns: 20, truePeak: 1.1, overs: 50)
        #expect(mixed.findings.map(\.severity) == [.defect, .warning, .warning])
        #expect(mixed.defectReason == "decoded duration is 7.9 seconds short")
        #expect(mixed.summary.hasPrefix("Truncated:"))
        #expect(evidence(clippedRuns: 20).summary.hasPrefix("Clipping:"))
    }

    @Test func nativeCodecCorpusSeparatesGenuineAndTranscodedLossless() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "bit-check-corpus-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appending(path: "broadband-source.wav")
        try writeBroadbandSource(to: source, durationSeconds: 6)

        let aac = directory.appending(path: "aac-128.m4a")
        let alac = directory.appending(path: "genuine-alac.m4a")
        let flac = directory.appending(path: "genuine-flac.flac")

        try convert(source, to: aac, fileFormat: "m4af", dataFormat: "aac", bitrate: 128_000)
        try convert(source, to: alac, fileFormat: "m4af", dataFormat: "alac")
        try convert(source, to: flac, fileFormat: "flac", dataFormat: "flac")

        for (fileURL, codecName) in [(aac, "AAC-LC")] {
            let metadata = NativeTrueBitrateAnalyzer.inspect(file: fileURL)
            let result = NativeTrueBitrateAnalyzer.analyze(file: fileURL)
            #expect(metadata.codecName == codecName, "Unexpected codec for \(fileURL.lastPathComponent)")
            #expect(result.success, "Analysis failed for \(fileURL.lastPathComponent): \(result.analysisStatus)")
            let expected = AnalysisVerdict.lossyAsExpected(
                estimatedSource: result.actualBitrate == "unknown" ? nil : result.actualBitrate
            )
            #expect(
                result.verdict == expected,
                "Unexpected direct-lossy verdict for \(fileURL.lastPathComponent): \(describe(result))"
            )
        }

        for fileURL in [alac, flac] {
            let result = NativeTrueBitrateAnalyzer.analyze(file: fileURL)
            #expect(result.success, "Analysis failed for \(fileURL.lastPathComponent): \(result.analysisStatus)")
            #expect(
                result.verdict == .likelyAuthentic,
                "Unexpected genuine-lossless verdict for \(fileURL.lastPathComponent): \(describe(result))"
            )
        }

        let aacToALAC = directory.appending(path: "aac-128-to-alac.m4a")
        try convert(aac, to: aacToALAC, fileFormat: "m4af", dataFormat: "alac")

        for fileURL in [aacToALAC] {
            let result = NativeTrueBitrateAnalyzer.analyze(file: fileURL)
            #expect(result.success, "Analysis failed for \(fileURL.lastPathComponent): \(result.analysisStatus)")
            #expect(
                result.verdict == .likelyTranscoded(estimatedSource: result.actualBitrate),
                "Unexpected transcode verdict for \(fileURL.lastPathComponent): \(describe(result))"
            )
        }
    }

    /// FFmpeg encodes a direct MP3-to-FLAC transcode with a tiny fixed block
    /// size that Apple's decoder cannot seek in or decode. Touching
    /// `AVAudioFile.framePosition` on such a file raises an Objective-C
    /// exception that terminates the process, so analysis must report a
    /// failure instead.
    @Test func undecodableFLACBlockSizeFailsWithoutTerminating() throws {
        guard let ffmpegURL = externalFFmpegURL() else { return }

        let directory = FileManager.default.temporaryDirectory
            .appending(path: "bit-check-flac-blocksize-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appending(path: "broadband-source.wav")
        let mp3 = directory.appending(path: "source.mp3")
        let flac = directory.appending(path: "direct-transcode.flac")
        try writeBroadbandSource(to: source, durationSeconds: 40)
        try convertWithFFmpeg(ffmpegURL: ffmpegURL, source: source, destination: mp3,
                              codecArguments: ["-c:a", "libmp3lame", "-b:a", "128k"])
        try convertWithFFmpeg(ffmpegURL: ffmpegURL, source: mp3, destination: flac,
                              codecArguments: ["-c:a", "flac"])

        let result = NativeTrueBitrateAnalyzer.analyze(file: flac, includeTechnicalEvidence: true)
        if !result.success {
            #expect(result.verdict == nil)
        }
    }

    @Test func externalEncoderCorpusCoversMP3AndOpusModesWhenAvailable() throws {
        guard let ffmpegURL = externalFFmpegURL() else { return }

        let directory = FileManager.default.temporaryDirectory
            .appending(path: "bit-check-external-codecs-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = directory.appending(path: "broadband-source.wav")
        try writeBroadbandSource(to: source, durationSeconds: 6)

        let fixtures: [(name: String, codec: String, arguments: [String])] = [
            ("mp3-cbr-128.mp3", "MP3", ["-c:a", "libmp3lame", "-b:a", "128k"]),
            ("mp3-vbr-q2.mp3", "MP3", ["-c:a", "libmp3lame", "-q:a", "2"]),
            ("opus-vbr-96.ogg", "Opus", ["-c:a", "libopus", "-b:a", "96k", "-vbr", "on"]),
            ("opus-cbr-160.ogg", "Opus", ["-c:a", "libopus", "-b:a", "160k", "-vbr", "off"]),
        ]

        for fixture in fixtures {
            let fileURL = directory.appending(path: fixture.name)
            try convertWithFFmpeg(
                ffmpegURL: ffmpegURL,
                source: source,
                destination: fileURL,
                codecArguments: fixture.arguments
            )

            let metadata = NativeTrueBitrateAnalyzer.inspect(file: fileURL)
            let result = NativeTrueBitrateAnalyzer.analyze(file: fileURL)
            #expect(metadata.codecName == fixture.codec, "Unexpected codec for \(fixture.name)")
            #expect(result.success, "Analysis failed for \(fixture.name): \(result.analysisStatus)")
            #expect(result.features != nil, "No analysis features for \(fixture.name)")
            #expect(result.cutoffHz ?? 0 > 0, "No cutoff evidence for \(fixture.name)")
        }
    }

    @Test func explicitVerdictsCoverCurrentResultClasses() {
        #expect(
            estimate(inferredBitrate: "lossless", cutoffHz: 21_500, confidence: 0.8, isLossless: true).verdict
                == .likelyAuthentic
        )
        #expect(
            estimate(inferredBitrate: "128 kbps", cutoffHz: 16_000, confidence: 0.8, isLossless: true).verdict
                == .likelyTranscoded(estimatedSource: "128 kbps")
        )
        #expect(
            estimate(inferredBitrate: "128 kbps", cutoffHz: 16_000, confidence: 0.8, isLossless: false).verdict
                == .lossyAsExpected(estimatedSource: "128 kbps")
        )
        #expect(
            estimate(inferredBitrate: "unknown", cutoffHz: 18_000, confidence: 0.2, isLossless: false).verdict
                == .lossyAsExpected(estimatedSource: nil)
        )
        #expect(AnalysisVerdict.technicallyDefective(reason: "truncated stream").label.contains("truncated stream"))
    }

    @Test func ambiguityCapsRemainBounded() {
        let unknown = estimate(inferredBitrate: "unknown", cutoffHz: 18_000, confidence: 0.95, isLossless: false)
        let borderline = estimate(inferredBitrate: "lossless", cutoffHz: 20_000, confidence: 0.95, isLossless: true)
        let transcoded = estimate(inferredBitrate: "128 kbps", cutoffHz: 16_000, confidence: 0.95, isLossless: true)

        #expect(unknown.finalConfidence == 0.55)
        #expect(borderline.finalConfidence == 0.70)
        #expect(transcoded.finalConfidence == 0.85)
    }

    @MainActor
    @Test func resultIdentityIsStableForAFile() {
        let fileURL = URL(fileURLWithPath: "/tmp/bit-check-stable-id.wav")
        let first = result(for: fileURL)
        let second = result(for: fileURL)

        #expect(first.id == second.id)
        #expect(first.id == fileURL.standardizedFileURL.path)
    }

    @MainActor
    @Test func batchValidationRespectsItsConcurrencyLimit() async {
        let recorder = AnalysisConcurrencyRecorder(delay: 0.04)
        let viewModel = ValidationViewModel(maxConcurrentAnalyses: 2) { file, _ in
            recorder.analyse(file)
        }
        viewModel.queuedFiles = (0..<8).map {
            URL(fileURLWithPath: "/tmp/bit-check-batch-\($0).mp3")
        }

        await viewModel.validateQueuedFiles()

        #expect(viewModel.completedCount == 8)
        #expect(viewModel.totalCount == 8)
        #expect(recorder.maximumConcurrent == 2)
        #expect(viewModel.results.allSatisfy { result in
            if case .done = result.state { return true }
            return false
        })
    }

    @MainActor
    @Test func cancellingABatchStopsSchedulingAndMarksUnfinishedRows() async throws {
        // Each analysis outlasts the cancellation by a wide margin and returns
        // early once cancelled, so the first batch cannot finish (and free a
        // slot) before cancellation even when the test host is heavily loaded.
        let recorder = AnalysisConcurrencyRecorder(delay: 5.0, observesCancellation: true)
        let viewModel = ValidationViewModel(maxConcurrentAnalyses: 2) { file, _ in
            recorder.analyse(file)
        }
        viewModel.queuedFiles = (0..<12).map {
            URL(fileURLWithPath: "/tmp/bit-check-cancel-\($0).mp3")
        }

        viewModel.startValidation()
        let startDeadline = Date().addingTimeInterval(5)
        while recorder.startedCount == 0, Date() < startDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        viewModel.cancelValidation()

        while viewModel.isRunning {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(viewModel.completedCount < viewModel.totalCount)
        #expect(recorder.startedCount <= 2)
        #expect(viewModel.results.contains { result in
            if case .cancelled = result.state { return true }
            return false
        })
        #expect(viewModel.statusMessage.contains("cancelled"))
    }

    /// Opt-in evaluator for an external, filename-labelled audio corpus.
    ///
    /// Set `BITCHECK_EVALUATION_CORPUS` to a directory and optionally
    /// `BITCHECK_EVALUATION_OUTPUT` to a CSV path. The corpus is only read;
    /// the report is written to the separate output path.
    @Test func externalFilenameLabelCorpusEvaluation() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let corpusPath = environment["BITCHECK_EVALUATION_CORPUS"], !corpusPath.isEmpty else {
            return
        }

        let corpusURL = URL(fileURLWithPath: corpusPath, isDirectory: true)
        let files = try externalCorpusFiles(in: corpusURL)
        let outputPath = environment["BITCHECK_EVALUATION_OUTPUT"]
            ?? FileManager.default.temporaryDirectory
                .appending(path: "bitcheck-external-corpus.csv")
                .path
        let outputURL = URL(fileURLWithPath: outputPath)

        var rows = [[
            "file_name",
            "reference_label",
            "reference_label_type",
            "is_scored",
            "reported_bitrate",
            "predicted_bitrate",
            "is_match",
            "analysis_succeeded",
            "analysis_status",
            "confidence_percent",
            "cutoff_khz",
            "gradient_cutoff_khz",
            "energy_cutoff_khz",
            "noise_floor_cutoff_khz",
            "cutoff_agreement",
            "temporal_cutoff_p10_khz",
            "temporal_cutoff_median_khz",
            "temporal_cutoff_p90_khz",
            "temporal_cutoff_spread_khz",
            "temporal_shelf_persistence",
            "evidence_confidence",
            "classification_confidence",
            "integrity_defective",
            "declared_frames",
            "decoded_frames",
            "shortfall_seconds",
            "shortfall_ratio",
            "integrity_read_error",
            "clipped_samples",
            "clipping_ratio",
            "peak_amplitude",
            "longest_silence_seconds",
        ]]

        for (index, fileURL) in files.enumerated() {
            let result = NativeTrueBitrateAnalyzer.analyze(file: fileURL)
            let integrity = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: fileURL)
            let expectation = TrainingLabelParser.parse(
                fileName: fileURL.deletingPathExtension().lastPathComponent,
                reportedBitrate: result.reportedBitrate
            )
            let prediction = TrainingLabelParser.normalize(result.actualBitrate)
            let isMatch = expectation.isTrainable ? expectation.label == prediction : nil
            let features = result.features
            rows.append([
                fileURL.lastPathComponent,
                expectation.label,
                expectation.type,
                expectation.isTrainable ? "true" : "false",
                result.reportedBitrate,
                result.actualBitrate,
                isMatch.map { $0 ? "true" : "false" } ?? "",
                result.success ? "true" : "false",
                result.analysisStatus,
                result.confidence,
                features?.cutoffKHzText ?? "",
                features?.gradientCutoffKHzText ?? "",
                features?.energyCutoffKHzText ?? "",
                features?.noiseFloorCutoffKHzText ?? "",
                features?.cutoffAgreementText ?? "",
                features?.temporalCutoffP10KHzText ?? "",
                features?.temporalCutoffMedianKHzText ?? "",
                features?.temporalCutoffP90KHzText ?? "",
                features?.temporalCutoffSpreadKHzText ?? "",
                features?.temporalShelfPersistenceText ?? "",
                features?.evidenceConfidenceText ?? "",
                features?.classificationConfidenceText ?? "",
                integrity.isTechnicallyDefective ? "true" : "false",
                String(integrity.declaredFrames),
                String(integrity.decodedFrames),
                String(format: "%.6f", integrity.shortfallSeconds),
                String(format: "%.6f", integrity.shortfallRatio),
                integrity.readError ?? "",
                String(integrity.clippedSamples),
                String(format: "%.9f", integrity.clippingRatio),
                String(format: "%.6f", integrity.peakAmplitude),
                String(format: "%.6f", integrity.longestSilenceSeconds),
            ])
            print("Evaluated external corpus file \(index + 1) of \(files.count)")
        }

        let csv = rows
            .map { $0.map(Self.csvEscape).joined(separator: ",") }
            .joined(separator: "\n") + "\n"
        try csv.write(to: outputURL, atomically: true, encoding: .utf8)
        print("External corpus report: \(outputURL.path)")
    }

    /// Opt-in evaluator for the controlled ground-truth corpus produced by
    /// `Tools/Corpus/build_corpus.py`.
    ///
    /// Set `BITCHECK_CONTROLLED_CORPUS` to the corpus directory containing
    /// `manifest.json`, and optionally `BITCHECK_CONTROLLED_OUTPUT` to a CSV
    /// path the test host's sandbox can write (it defaults to the sandbox
    /// temporary directory). Every file is analysed exactly as the application
    /// does by default, including the full-stream pass. Ground truth comes only
    /// from the manifest.
    @Test func controlledCorpusEvaluation() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let corpusPath = environment["BITCHECK_CONTROLLED_CORPUS"], !corpusPath.isEmpty else {
            return
        }

        let corpusURL = URL(fileURLWithPath: corpusPath, isDirectory: true)
        let outputURL = URL(fileURLWithPath: environment["BITCHECK_CONTROLLED_OUTPUT"]
            ?? FileManager.default.temporaryDirectory.appending(path: "bitcheck-controlled-corpus.csv").path)
        try ControlledCorpusEvaluator.run(corpusURL: corpusURL, outputURL: outputURL)
    }

    @MainActor
    private func result(for fileURL: URL) -> ValidationResult {
        ValidationResult(
            fileURL: fileURL,
            actualBitrate: "—",
            frequency: "—",
            confidence: "—",
            analysisStatus: "Not run",
            state: .pending,
            reportedBitrate: "N/A",
            bitrateMode: "Unknown",
            fileType: "WAV · Lossless",
            cutoffHz: nil
        )
    }

    private func estimate(
        inferredBitrate: String,
        cutoffHz: Double,
        confidence: Double,
        isLossless: Bool
    ) -> BitrateEstimate {
        let evidence = CutoffEvidence(
            gradientHz: cutoffHz,
            energyHz: cutoffHz,
            noiseFloorHz: cutoffHz,
            fusedHz: cutoffHz,
            spreadHz: 0,
            meanDeviationHz: 0,
            agreement: 1
        )
        return BitrateEstimate(
            cutoffHz: cutoffHz,
            nyquistHz: 22_050,
            inferredBitrate: inferredBitrate,
            dropScore: 1,
            stability: 1,
            suppressionScore: 1,
            sampleSupport: 1,
            evidenceConfidence: confidence,
            classificationConfidence: confidence,
            confidence: confidence,
            isLosslessContainer: isLossless,
            cutoffEvidence: evidence,
            temporalCutoffEvidence: TemporalCutoffEvidence(
                sampleCount: 1,
                lowerPercentileHz: cutoffHz,
                medianHz: cutoffHz,
                upperPercentileHz: cutoffHz,
                percentileSpreadHz: 0,
                shelfPersistence: 1
            )
        )
    }

    private func externalCorpusFiles(in directory: URL) throws -> [URL] {
        let supportedExtensions: Set<String> = [
            "aac", "aif", "aiff", "alac", "flac", "m4a", "mp3", "ogg", "opus", "wav",
        ]
        let keys: [URLResourceKey] = [.isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            throw CorpusError.cannotEnumerate(directory.path)
        }

        var files: [URL] = []
        for case let fileURL as URL in enumerator {
            let values = try fileURL.resourceValues(forKeys: Set(keys))
            if values.isRegularFile == true,
               supportedExtensions.contains(fileURL.pathExtension.lowercased()) {
                files.append(fileURL)
            }
        }
        return files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    private static func csvEscape(_ value: String) -> String {
        "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    /// Mono 1 kHz tone with low-level noise, written in chunks.
    private func writeSpectrogramSource(to fileURL: URL, sampleRate: Int, durationSeconds: Int) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1))
        let file = try AVAudioFile(forWriting: fileURL, settings: format.settings)
        let chunkFrames = sampleRate
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)))
        buffer.frameLength = AVAudioFrameCount(chunkFrames)
        let channel = try #require(buffer.floatChannelData?[0])
        var state: UInt64 = 0x5EC7_0001
        for second in 0..<durationSeconds {
            for index in 0..<chunkFrames {
                state = state &* 6_364_136_223_846_793_005 &+ 1
                let noise = (Float((state >> 40) & 0xFFFFFF) / Float(0xFFFFFF) * 2 - 1) * 0.01
                let time = Double(second * chunkFrames + index) / Double(sampleRate)
                channel[index] = Float(0.5 * sin(2 * .pi * 1_000 * time)) + noise
            }
            try file.write(from: buffer)
        }
    }

    private func makeTemporaryDirectory(_ prefix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "\(prefix)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func truncate(_ source: URL, to destination: URL, keeping fraction: Double) throws {
        let bytes = try Data(contentsOf: source)
        try bytes.prefix(Int(Double(bytes.count) * fraction)).write(to: destination)
    }

    /// A defective stream either overrides a successful spectral verdict or,
    /// when spectral analysis itself fails, explains the failure.
    private func expectDefectiveResult(for fileURL: URL) throws {
        let result = NativeTrueBitrateAnalyzer.analyze(file: fileURL, includeTechnicalEvidence: true)
        let evidence = try #require(result.technicalEvidence)
        #expect(evidence.isTechnicallyDefective)
        #expect(result.integrityFindings.first?.severity == .defect)
        let expectedPrefix = evidence.defects.first?.kind == .unreadable ? "Could not decode" : "Technically defective"
        #expect(result.analysisStatus.hasPrefix(expectedPrefix), "\(result.analysisStatus)")
        if result.success {
            #expect(result.verdict == .technicallyDefective(reason: evidence.defectReason ?? ""))
        } else {
            #expect(result.verdict == nil)
        }
    }

    private func writeSixteenBitStereo(
        to fileURL: URL,
        sampleRate: Int,
        seconds: Int,
        sample: (Int) -> Float
    ) throws {
        let format = try #require(
            AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 2)
        )
        let frameCount = AVAudioFrameCount(sampleRate * seconds)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let channelData = try #require(buffer.floatChannelData)
        for frame in 0..<Int(frameCount) {
            let value = sample(frame)
            channelData[0][frame] = value
            channelData[1][frame] = value
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(
            forWriting: fileURL,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try file.write(from: buffer)
    }

    private func writeBroadbandSource(to fileURL: URL, durationSeconds: Int) throws {
        let sampleRate = 48_000
        let format = try #require(
            AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 2)
        )
        let frameCount = AVAudioFrameCount(sampleRate * durationSeconds)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let channelData = try #require(buffer.floatChannelData)
        var state: UInt64 = 0xB17C_4EC5
        for frame in 0..<Int(frameCount) {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            let unit = Float((state >> 40) & 0xFFFFFF) / Float(0xFFFFFF)
            let sample = (unit * 2 - 1) * 0.25
            channelData[0][frame] = sample
            channelData[1][frame] = -sample
        }
        let file = try AVAudioFile(forWriting: fileURL, settings: format.settings)
        try file.write(from: buffer)
    }

    private func writeTonalSource(to fileURL: URL, durationSeconds: Int) throws {
        let sampleRate = 44_100
        let left = Self.syntheticReplicationSignal(
            sampleRate: sampleRate, seconds: Double(durationSeconds), crossoverHz: 19_000,
            highBand: .independent, seed: 0x5EED_0001
        )
        let right = Self.syntheticReplicationSignal(
            sampleRate: sampleRate, seconds: Double(durationSeconds), crossoverHz: 19_000,
            highBand: .independent, seed: 0x5EED_0002
        )
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(left.count)))
        buffer.frameLength = AVAudioFrameCount(left.count)
        let channelData = try #require(buffer.floatChannelData)
        for frame in left.indices {
            // Partly correlated channels give Parametric Stereo a real image.
            channelData[0][frame] = 0.7 * left[frame] + 0.3 * right[frame]
            channelData[1][frame] = 0.3 * left[frame] + 0.7 * right[frame]
        }
        let file = try AVAudioFile(forWriting: fileURL, settings: format.settings)
        try file.write(from: buffer)
    }

    /// Overlapping 0.25 s segments of dense random tones from 2 kHz to
    /// 19.9 kHz. Below `sharedFromHz` each tone has independent amplitudes in
    /// the two channels; at and above it the right channel is the left scaled
    /// by `sharedGain`, an idealised intensity-stereo region. `nil` keeps the
    /// channels independent throughout, and a gain of 1 with no edge yields
    /// identical (mono) channels.
    static func syntheticIntensityStereoSignal(
        sampleRate: Int,
        seconds: Double,
        sharedFromHz: Double?,
        sharedGain: Float = 0.5,
        identicalChannels: Bool = false,
        seed: UInt64 = 0x0905_CE17
    ) -> [[Float]] {
        let count = Int(seconds * Double(sampleRate))
        let segmentLength = sampleRate / 4
        let hop = segmentLength / 2
        var outputs = [[Float]](repeating: [Float](repeating: 0, count: count + segmentLength), count: 2)
        var envelope = [Float](repeating: 0, count: segmentLength)
        vDSP_hann_window(&envelope, vDSP_Length(segmentLength), Int32(vDSP_HANN_DENORM))
        var state = seed
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        var phase = [Float](repeating: 0, count: segmentLength)
        var tone = [Float](repeating: 0, count: segmentLength)
        var segments = [[Float]](repeating: [Float](repeating: 0, count: segmentLength), count: 2)
        var length = Int32(segmentLength)
        for start in stride(from: 0, to: count, by: hop) {
            for channel in 0..<2 { vDSP.fill(&segments[channel], with: 0) }
            for _ in 0..<400 {
                let hz = 2_000 + random() * 17_900
                let increment = Float(2 * Double.pi * hz / Double(sampleRate))
                vDSP.formRamp(withInitialValue: Float(random() * 2 * Double.pi), increment: increment, result: &phase)
                vvsinf(&tone, phase, &length)
                let leftAmplitude = Float(0.0005 + 0.004 * random())
                let independentRight = Float(0.0005 + 0.004 * random())
                let shared = identicalChannels || sharedFromHz.map { hz >= $0 } == true
                let rightAmplitude = shared ? leftAmplitude * (identicalChannels ? 1 : sharedGain) : independentRight
                vDSP.add(multiplication: (tone, leftAmplitude), segments[0], result: &segments[0])
                if shared {
                    vDSP.add(multiplication: (tone, rightAmplitude), segments[1], result: &segments[1])
                } else {
                    // An independent phase as well as amplitude.
                    vDSP.formRamp(withInitialValue: Float(random() * 2 * Double.pi), increment: increment, result: &phase)
                    vvsinf(&tone, phase, &length)
                    vDSP.add(multiplication: (tone, rightAmplitude), segments[1], result: &segments[1])
                }
            }
            for channel in 0..<2 {
                vDSP.multiply(segments[channel], envelope, result: &segments[channel])
                outputs[channel].withUnsafeMutableBufferPointer { destination in
                    segments[channel].withUnsafeBufferPointer { source in
                        vDSP_vadd(destination.baseAddress! + start, 1, source.baseAddress!, 1,
                                  destination.baseAddress! + start, 1, vDSP_Length(segmentLength))
                    }
                }
            }
        }
        return outputs.map { Array($0.prefix(count)) }
    }

    enum SyntheticHighBand {
        case shiftedCopy(hz: Double)
        case independent
    }

    /// Overlapping 0.25 s segments of random, non-harmonic tones below
    /// `crossoverHz`. Above it, either a frequency-shifted copy of the low
    /// band (an idealised SBR patch) or a fresh, independent tone set.
    /// Overlap-added 50 ms segments of random-phase tones: a 2 kHz–`steadyTopHz`
    /// programme band in every segment, a band from `steadyTopHz` to
    /// `transientTopHz` in every fifth segment, and a low white floor.
    static func syntheticTransientSignal(
        sampleRate: Int,
        seconds: Double,
        steadyTopHz: Double,
        transientTopHz: Double?,
        seed: UInt64 = 0x7A11_B0A7
    ) -> [Float] {
        let count = Int(seconds * Double(sampleRate))
        let segmentLength = sampleRate / 20
        let hop = segmentLength / 2
        var output = [Float](repeating: 0, count: count + segmentLength)
        var envelope = [Float](repeating: 0, count: segmentLength)
        vDSP_hann_window(&envelope, vDSP_Length(segmentLength), Int32(vDSP_HANN_DENORM))
        var state = seed
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        var phase = [Float](repeating: 0, count: segmentLength)
        var tone = [Float](repeating: 0, count: segmentLength)
        var segment = [Float](repeating: 0, count: segmentLength)
        var length = Int32(segmentLength)
        for (index, start) in stride(from: 0, to: count, by: hop).enumerated() {
            vDSP.fill(&segment, with: 0)
            var tones: [(hz: Double, amplitude: Float)] = (0..<60).map { _ in
                (2_000 + random() * (steadyTopHz - 2_000), Float(0.002 + 0.006 * random()))
            }
            if let transientTopHz, index % 5 == 0 {
                for _ in 0..<40 {
                    tones.append((steadyTopHz + random() * (transientTopHz - steadyTopHz), Float(0.004 + 0.004 * random())))
                }
            }
            for item in tones {
                let increment = Float(2 * Double.pi * item.hz / Double(sampleRate))
                vDSP.formRamp(withInitialValue: Float(random() * 2 * Double.pi), increment: increment, result: &phase)
                vvsinf(&tone, phase, &length)
                vDSP.add(multiplication: (tone, item.amplitude), segment, result: &segment)
            }
            vDSP.multiply(segment, envelope, result: &segment)
            output.withUnsafeMutableBufferPointer { destination in
                segment.withUnsafeBufferPointer { source in
                    vDSP_vadd(destination.baseAddress! + start, 1, source.baseAddress!, 1,
                              destination.baseAddress! + start, 1, vDSP_Length(segmentLength))
                }
            }
        }
        return (0..<count).map { output[$0] + Float((random() - 0.5) * 2.0e-5) }
    }

    static func syntheticReplicationSignal(
        sampleRate: Int,
        seconds: Double,
        crossoverHz: Double,
        highBand: SyntheticHighBand,
        seed: UInt64 = 0x5B12_C0DE
    ) -> [Float] {
        let count = Int(seconds * Double(sampleRate))
        let segmentLength = sampleRate / 4
        let hop = segmentLength / 2
        var output = [Float](repeating: 0, count: count + segmentLength)
        var envelope = [Float](repeating: 0, count: segmentLength)
        vDSP_hann_window(&envelope, vDSP_Length(segmentLength), Int32(vDSP_HANN_DENORM))
        var state = seed
        func random() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        let highWidthHz: Double = {
            if case .shiftedCopy(let hz) = highBand { return hz }
            return 6_200
        }()
        var phase = [Float](repeating: 0, count: segmentLength)
        var tone = [Float](repeating: 0, count: segmentLength)
        var segment = [Float](repeating: 0, count: segmentLength)
        var length = Int32(segmentLength)
        for start in stride(from: 0, to: count, by: hop) {
            vDSP.fill(&segment, with: 0)
            var tones: [(hz: Double, amplitude: Float)] = []
            for _ in 0..<80 {
                let hz = 800 + random() * (crossoverHz - 800)
                tones.append((hz, Float(0.002 + 0.01 * random())))
            }
            switch highBand {
            case .shiftedCopy(let shiftHz):
                for low in tones where low.hz + shiftHz >= crossoverHz {
                    tones.append((low.hz + shiftHz, low.amplitude * 0.3))
                }
            case .independent:
                for _ in 0..<30 {
                    let hz = crossoverHz + random() * highWidthHz
                    if hz < Double(sampleRate) / 2 - 200 {
                        tones.append((hz, Float(0.003 * random())))
                    }
                }
            }
            for item in tones {
                let increment = Float(2 * Double.pi * item.hz / Double(sampleRate))
                vDSP.formRamp(withInitialValue: Float(random() * 2 * Double.pi), increment: increment, result: &phase)
                vvsinf(&tone, phase, &length)
                vDSP.add(multiplication: (tone, item.amplitude), segment, result: &segment)
            }
            vDSP.multiply(segment, envelope, result: &segment)
            output.withUnsafeMutableBufferPointer { destination in
                segment.withUnsafeBufferPointer { source in
                    vDSP_vadd(destination.baseAddress! + start, 1, source.baseAddress!, 1,
                              destination.baseAddress! + start, 1, vDSP_Length(segmentLength))
                }
            }
        }
        return Array(output.prefix(count))
    }

    private func writeTechnicalQualitySource(to fileURL: URL) throws {
        let sampleRate = 48_000
        let frameCount = AVAudioFrameCount(sampleRate * 4)
        let format = try #require(
            AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 2)
        )
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let channelData = try #require(buffer.floatChannelData)

        for frame in 0..<Int(frameCount) {
            let sample: Float
            switch frame {
            case 0..<sampleRate:
                sample = frame.isMultiple(of: 2) ? 1 : -1
            case sampleRate..<(sampleRate * 3):
                sample = 0
            default:
                sample = 0.25
            }
            channelData[0][frame] = sample
            channelData[1][frame] = sample
        }

        let file = try AVAudioFile(forWriting: fileURL, settings: format.settings)
        try file.write(from: buffer)
    }

    private func convert(
        _ source: URL,
        to destination: URL,
        fileFormat: String,
        dataFormat: String,
        bitrate: Int? = nil,
        strategy: Int? = 0
    ) throws {
        let process = Process()
        let errorPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        process.standardError = errorPipe
        var arguments = [
            source.path,
            "-o", destination.path,
            "-f", fileFormat,
            "-d", dataFormat,
        ]
        if let bitrate {
            arguments.append(contentsOf: ["-b", String(bitrate)])
            if let strategy {
                arguments.append(contentsOf: ["-s", String(strategy)])
            }
        }
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        let errorText = String(decoding: errorData, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw CorpusError.conversionFailed(
                source: source.lastPathComponent,
                destination: destination.lastPathComponent,
                message: errorText
            )
        }
    }

    private func externalFFmpegURL() -> URL? {
        let environment = ProcessInfo.processInfo.environment
        let candidates = [
            environment["BITCHECK_FFMPEG"],
            "/opt/homebrew/bin/ffmpeg",
            "/usr/local/bin/ffmpeg",
        ].compactMap { $0 }
        return candidates
            .map { URL(fileURLWithPath: $0) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private func convertWithFFmpeg(
        ffmpegURL: URL,
        source: URL,
        destination: URL,
        codecArguments: [String]
    ) throws {
        let process = Process()
        let errorPipe = Pipe()
        process.executableURL = ffmpegURL
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errorPipe
        process.arguments = [
            "-nostdin",
            "-hide_banner",
            "-loglevel", "error",
            "-y",
            "-i", source.path,
        ] + codecArguments + [destination.path]
        try process.run()
        process.waitUntilExit()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        let errorText = String(decoding: errorData, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            throw CorpusError.externalConversionFailed(
                destination: destination.lastPathComponent,
                message: errorText
            )
        }
    }

    private func describe(_ result: RunResult) -> String {
        guard let features = result.features else {
            return "status=\(result.analysisStatus), no features"
        }
        return "status=\(result.analysisStatus), source=\(result.actualBitrate), confidence=\(result.confidence), "
            + "cutoff=\(features.cutoffKHzText) kHz, gradient=\(features.gradientCutoffKHzText), "
            + "energy=\(features.energyCutoffKHzText), noise=\(features.noiseFloorCutoffKHzText), "
            + "deviation=\(features.cutoffMeanDeviationKHzText), agreement=\(features.cutoffAgreementText), "
            + "drop=\(features.dropScoreText), "
            + "stability=\(features.stabilityText), suppression=\(features.suppressionScoreText), "
            + "evidence=\(features.evidenceConfidenceText), model=\(features.modelConfidenceText)"
    }

    /// Opt-in performance benchmark. Set `BITCHECK_BENCH_SPECTROGRAM` to an
    /// audio file, or `BITCHECK_BENCH_FOLDER` to a folder of audio files, and
    /// run this test alone so the process peak footprint belongs to one case.
    /// One JSON line is appended to `bitcheck-benchmark.jsonl` in the sandbox
    /// temporary directory.
    @MainActor @Test func performanceBenchmark() async throws {
        let environment = ProcessInfo.processInfo.environment
        let spectrogramPath = environment["BITCHECK_BENCH_SPECTROGRAM"].flatMap { $0.isEmpty ? nil : $0 }
        let folderPath = environment["BITCHECK_BENCH_FOLDER"].flatMap { $0.isEmpty ? nil : $0 }
        guard spectrogramPath != nil || folderPath != nil else { return }

        let startFootprint = Self.footprint().current
        let clock = ContinuousClock()
        let started = clock.now
        var fields: [String: String] = [:]

        if let spectrogramPath {
            let output = try SpectrogramRenderer.render(fileURL: URL(fileURLWithPath: spectrogramPath))
            fields["case"] = "\"spectrogram\""
            fields["file"] = "\"\((spectrogramPath as NSString).lastPathComponent)\""
            fields["image_width"] = "\(Int(output.logImage.size.width))"
            fields["image_height"] = "\(Int(output.logImage.size.height))"
            fields["duration_s"] = String(format: "%.1f", output.durationSeconds)
            fields["sample_rate"] = "\(output.sampleRateHz)"
        } else if let folderPath {
            let folderURL = URL(fileURLWithPath: folderPath, isDirectory: true)
            let files = try FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil)
                .filter { ["flac", "wav", "m4a", "mp3"].contains($0.pathExtension.lowercased()) }
                .sorted { $0.path < $1.path }
            let viewModel = ValidationViewModel()
            viewModel.queuedFiles = files
            await viewModel.validateQueuedFiles()
            fields["case"] = "\"folder\""
            fields["files"] = "\(files.count)"
            fields["succeeded"] = "\(viewModel.results.filter { $0.state == .done }.count)"
        }

        let elapsed = started.duration(to: clock.now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let footprint = Self.footprint()
        fields["wall_s"] = String(format: "%.2f", seconds)
        fields["start_footprint_mb"] = String(format: "%.1f", Double(startFootprint) / 1_048_576)
        fields["peak_footprint_mb"] = String(format: "%.1f", Double(footprint.peak) / 1_048_576)
        let line = "{" + fields.sorted { $0.key < $1.key }.map { "\"\($0.key)\":\($0.value)" }
            .joined(separator: ",") + "}\n"
        let outputURL = FileManager.default.temporaryDirectory.appending(path: "bitcheck-benchmark.jsonl")
        if let handle = try? FileHandle(forWritingTo: outputURL) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try handle.close()
        } else {
            try Data(line.utf8).write(to: outputURL)
        }
    }

    private static func footprint() -> (current: UInt64, peak: UInt64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { return (0, 0) }
        return (info.phys_footprint, UInt64(info.ledger_phys_footprint_peak))
    }

    private enum CorpusError: Error {
        case conversionFailed(source: String, destination: String, message: String)
        case externalConversionFailed(destination: String, message: String)
        case cannotEnumerate(String)
    }
}

nonisolated private enum ControlledCorpusEvaluator {
    /// Analyses every manifest entry concurrently and writes one CSV row per file.
    static func run(corpusURL: URL, outputURL: URL) throws {
        let manifestData = try Data(contentsOf: corpusURL.appending(path: "manifest.json"))
        let manifest = try JSONDecoder().decode(ControlledCorpusManifest.self, from: manifestData)
        let entries = manifest.files

        let header = [
            "id", "source_id", "split", "category", "variant", "codec", "encoder", "mode", "nominal_kbps",
            "truth_class", "expected_verdict", "lossy_origin_codec", "lossy_origin_kbps",
            "predicted_verdict", "predicted_source", "analysis_succeeded", "analysis_status",
            "confidence_percent", "final_confidence", "reported_bitrate",
            "cutoff_khz", "gradient_cutoff_khz", "energy_cutoff_khz", "noise_floor_cutoff_khz",
            "cutoff_agreement", "cutoff_ratio", "drop_score", "stability", "suppression_score",
            "temporal_cutoff_p10_khz", "temporal_cutoff_median_khz", "temporal_cutoff_p90_khz",
            "temporal_shelf_persistence", "evidence_confidence", "classification_confidence",
            "sbr_detected", "sbr_crossover_khz", "sbr_band_fraction", "sbr_correlation_margin",
            "opus_intensity_detected", "opus_intensity_fraction", "opus_intensity_start_khz", "opus_estimated_kbps",
            "lossless_edge_khz", "edge_wall_drop_db", "transient_exceeding_fraction", "transient_upper_edge_khz",
            "sample_peak_dbfs", "true_peak_dbtp", "true_peak_overs", "clipped_runs", "integrity_findings",
        ]

        let lock = NSLock()
        var rows = [[String]](repeating: [], count: entries.count)
        var completed = 0
        DispatchQueue.concurrentPerform(iterations: entries.count) { index in
            let entry = entries[index]
            let fileURL = corpusURL.appending(path: entry.path)
            let result = NativeTrueBitrateAnalyzer.analyze(file: fileURL, includeTechnicalEvidence: true)
            let features = result.features
            let technical = result.technicalEvidence
            let row: [String] = [
                entry.id, entry.sourceID, entry.split, entry.category, entry.variant, entry.codec,
                entry.encoder ?? "", entry.mode ?? "", entry.nominalKbps.map(String.init) ?? "",
                entry.truthClass, entry.expectedVerdict, entry.lossyOriginCodec ?? "",
                entry.lossyOriginKbps.map(String.init) ?? "",
                verdictKey(result.verdict), result.actualBitrate,
                result.success ? "true" : "false", result.analysisStatus, result.confidence,
                features.map { String(format: "%.4f", $0.finalConfidence) } ?? "",
                result.reportedBitrate,
                features?.cutoffKHzText ?? "", features?.gradientCutoffKHzText ?? "",
                features?.energyCutoffKHzText ?? "", features?.noiseFloorCutoffKHzText ?? "",
                features?.cutoffAgreementText ?? "",
                features.map { String(format: "%.4f", $0.cutoffRatio) } ?? "",
                features?.dropScoreText ?? "", features?.stabilityText ?? "",
                features?.suppressionScoreText ?? "",
                features?.temporalCutoffP10KHzText ?? "", features?.temporalCutoffMedianKHzText ?? "",
                features?.temporalCutoffP90KHzText ?? "", features?.temporalShelfPersistenceText ?? "",
                features?.evidenceConfidenceText ?? "", features?.classificationConfidenceText ?? "",
                features.map { $0.sbrDetected ? "true" : "false" } ?? "",
                features?.sbrCrossoverKHzText ?? "", features?.sbrReplicatedBandFractionText ?? "",
                features?.sbrCorrelationMarginText ?? "",
                features.map { $0.opusIntensityDetected ? "true" : "false" } ?? "",
                features?.opusIntensityFractionText ?? "", features?.opusIntensityStartKHzText ?? "",
                features?.opusEstimatedKbpsText ?? "",
                features?.losslessEdgeKHzText ?? "", features?.edgeWallDropDbText ?? "",
                features?.transientExceedingFractionText ?? "", features?.transientUpperEdgeKHzText ?? "",
                technical?.samplePeakDBFS.map { String(format: "%.3f", $0) } ?? "",
                technical?.truePeakDBTP.map { String(format: "%.3f", $0) } ?? "",
                technical.map { String($0.truePeakOvers) } ?? "",
                technical.map { String($0.clippedRuns) } ?? "",
                technical?.findingKeys ?? "",
            ]
            lock.lock()
            rows[index] = row
            completed += 1
            if completed.isMultiple(of: 100) || completed == entries.count {
                print("Evaluated controlled corpus file \(completed) of \(entries.count)")
            }
            lock.unlock()
        }

        let csv = ([header] + rows)
            .map { $0.map(csvEscape).joined(separator: ",") }
            .joined(separator: "\n") + "\n"
        try csv.write(to: outputURL, atomically: true, encoding: .utf8)
        print("Controlled corpus report: \(outputURL.path)")
    }

    static func verdictKey(_ verdict: AnalysisVerdict?) -> String {
        switch verdict {
        case .likelyAuthentic: return "likely_authentic"
        case .likelyTranscoded: return "likely_transcoded"
        case .lossyAsExpected: return "lossy_as_expected"
        case .technicallyDefective: return "technically_defective"
        case .inconclusive: return "inconclusive"
        case nil: return "failed"
        }
    }

    static func csvEscape(_ value: String) -> String {
        "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
    }
}

nonisolated private struct ControlledCorpusManifest: Decodable {
    let schemaVersion: Int
    let files: [Entry]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case files
    }

    struct Entry: Decodable, Sendable {
        let id: String
        let path: String
        let sourceID: String
        let split: String
        let category: String
        let variant: String
        let codec: String
        let encoder: String?
        let mode: String?
        let nominalKbps: Int?
        let truthClass: String
        let expectedVerdict: String
        let lossyOriginCodec: String?
        let lossyOriginKbps: Int?

        enum CodingKeys: String, CodingKey {
            case id, path, split, category, variant, codec, encoder, mode
            case sourceID = "source_id"
            case nominalKbps = "nominal_kbps"
            case truthClass = "truth_class"
            case expectedVerdict = "expected_verdict"
            case lossyOriginCodec = "lossy_origin_codec"
            case lossyOriginKbps = "lossy_origin_kbps"
        }
    }
}

private final class AnalysisConcurrencyRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let delay: TimeInterval
    private let observesCancellation: Bool
    private var activeCount = 0
    private var recordedMaximum = 0
    private var recordedStartedCount = 0

    init(delay: TimeInterval, observesCancellation: Bool = false) {
        self.delay = delay
        self.observesCancellation = observesCancellation
    }

    var maximumConcurrent: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedMaximum
    }

    var startedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedStartedCount
    }

    func analyse(_ file: URL) -> RunResult {
        lock.lock()
        activeCount += 1
        recordedStartedCount += 1
        recordedMaximum = max(recordedMaximum, activeCount)
        lock.unlock()

        defer {
            lock.lock()
            activeCount -= 1
            lock.unlock()
        }

        let deadline = Date().addingTimeInterval(delay)
        while Date() < deadline {
            if observesCancellation, Task.isCancelled { break }
            Thread.sleep(forTimeInterval: 0.005)
        }

        return RunResult(
            success: true,
            actualBitrate: "128 kbps",
            frequency: "16 kHz (16.0 kHz)",
            confidence: "80%",
            analysisStatus: "Likely lossy (128 kbps)",
            reportedBitrate: "320 kbps",
            bitrateMode: "CBR",
            features: nil,
            cutoffHz: 16_000,
            verdict: .lossyAsExpected(estimatedSource: "128 kbps")
        )
    }
}
