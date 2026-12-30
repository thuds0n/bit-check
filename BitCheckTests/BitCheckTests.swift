import Accelerate
import AppKit
import AudioToolbox
import AVFoundation
import Combine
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
        let standardRate = CodecProfile.mp3.classifyContinuous(cutoffHz: 16_700, sampleRate: 44_100)
        let highRate = CodecProfile.mp3.classifyContinuous(cutoffHz: 16_700, sampleRate: 96_000)

        #expect(standardRate.label == "128 kbps")
        #expect(highRate.label == standardRate.label)
        #expect(highRate.score == standardRate.score)
    }

    @Test func codecFamiliesUseIndependentBandwidthRanges() {
        func label(_ profile: CodecProfile, _ hz: Double) -> String {
            profile.classifyContinuous(cutoffHz: hz, sampleRate: 44_100).label
        }
        #expect(label(.mp3, 11_000) == "64 kbps")
        #expect(label(.aac, 15_640) == "96 kbps" && label(.aac, 18_300) == "128–160 kbps")
        // LAME uses one low-pass for both rates, so neither can be claimed.
        #expect(label(.mp3, 19_500) == "224–256 kbps" && label(.aac, 19_500) == "160–192 kbps")
        #expect(label(.mp3, 20_160) == "320 kbps")
        // No encoder in the ladder stops here, and Opus never does.
        #expect(label(.mp3, 14_400) == "unknown" && label(.opus, 15_500) == "unknown")
    }

    /// White noise power, one value per bin, cut off by `dropDb` above `edgeHz`.
    private func shelvedPower(_ shelves: [(edgeHz: Double, dropDb: Float)], binHz: Double = 44_100.0 / 8_192) -> [Float] {
        (0..<4_096).map { bin in
            let drop = shelves.filter { Double(bin) * binHz > $0.edgeHz }.map(\.dropDb).reduce(0, +)
            return pow(10, -drop / 10)
        }
    }

    @Test func codecWallsAreFoundHighestFirst() {
        let binHz = 44_100.0 / 8_192
        func walls(_ shelves: [(edgeHz: Double, dropDb: Float)]) -> [CodecWall] {
            NativeTrueBitrateAnalyzer.codecWalls(peakPower: shelvedPower(shelves), frequencyResolution: binHz)
        }
        #expect(walls([]).isEmpty)
        // A gentle step is not a low-pass.
        #expect(walls([(17_000, 8)]).isEmpty)
        let two = walls([(16_030, 20), (18_780, 40)])
        #expect(two.map { Int(($0.hz / 100).rounded()) } == [188, 160])
        #expect(NativeTrueBitrateAnalyzer.codecWalls(peakPower: [], frequencyResolution: binHz).isEmpty)
    }

    @Test func wallsWithoutAnEncoderMeaningGiveNoTier() {
        func source(
            _ profile: CodecProfile, _ hz: Double?, rate: Int = 44_100, traced: SourceCodec? = nil, stated: Double? = nil
        ) -> String {
            profile.classify(
                walls: hz.map { [CodecWall(hz: $0, dropDb: 40)] } ?? [], sampleRate: rate,
                tracedCodec: traced, statedLowpassHz: stated
            ).label
        }
        #expect(source(.mp3, 18_780) == "192 kbps")
        #expect(source(.mp3, nil) == "unknown")
        // Any MP3 bitrate can stop at the last scale-factor band; AAC cannot.
        #expect(source(.mp3, 16_030) == "unknown" && source(.aac, 16_270) == "112 kbps")
        // An instrument can stop where only a low-rate stream would.
        #expect(source(.mp3, 7_700) == "unknown" && source(.mp3, 7_700, rate: 22_050) == "48 kbps")
        // Masters often stop near 20 kHz.
        #expect(source(.lossless, 20_160) == "unknown" && source(.lossless, 20_160, traced: .mp3) == "320 kbps MP3")
        #expect(source(.mp3, 20_160) == "320 kbps" && source(.mp3, 20_160, stated: 22_100) == "unknown")
        // A traced codec picks the ladder, and is named even without a tier.
        #expect(source(.mp3, 18_300, traced: .aac) == "128–160 kbps AAC" && source(.lossless, nil, traced: .aac) == "AAC")
    }

    @Test func tierConfidenceFallsWithDistanceAndDepth() throws {
        func confidence(_ hz: Double, _ drop: Double) throws -> Double {
            let source = try #require(CodecProfile.mp3.classifyContinuous(cutoffHz: hz, sampleRate: 44_100).source.lossySource)
            return CodecProfile.tierConfidence(for: source, wallDropDb: drop)
        }
        #expect(try confidence(16_730, 40) == 0.95)
        #expect(try confidence(16_730, 14) < 0.75)
        #expect(try confidence(16_490, 40) < 0.80)
    }

    @Test func statedBitrateIsComparedWithTheWall() {
        func compare(
            _ codec: StreamCodec?, _ kbps: Int?, _ wallHz: Double?, lowpass: Double? = nil
        ) -> BitrateComparison? {
            BitrateComparison(
                stream: StreamProperties(
                    codec: codec, sampleRateHz: 44_100, claimedBitrateBps: kbps.map { $0 * 1_000 },
                    encoder: lowpass.map { MPEGEncoderTag(name: "LAME", lowpassHz: $0) }
                ),
                wallHz: wallHz
            )
        }
        #expect(compare(.mp3, 320, 16_700) == .belowStated)
        // Low, but between tiers: still no 320 kbps encode.
        #expect(compare(.mp3, 320, 15_800) == .belowStated)
        #expect(compare(.mp3, 128, 16_700) == .consistent)
        #expect(compare(.mp3, 256, 19_470) == .consistent)
        // The encoder was told to use this low-pass.
        #expect(compare(.mp3, 320, 16_700, lowpass: 17_000) == .consistent)
        #expect(compare(.mp3, 190, 16_700, lowpass: 18_600) == .belowStated)
        #expect(compare(.mp3, 320, 20_000, lowpass: 22_100) == .consistent)
        #expect(compare(.mp3, 320, nil) == .cannotTell && compare(.mp3, 320, 16_030) == .cannotTell)
        #expect(compare(.aacLC, 256, 16_640) == .belowStated && compare(.aacLC, 256, 19_480) == .consistent)
        #expect(compare(.opus, 160, 16_700) == .cannotTell)
        #expect(compare(.flac, 900, 16_700) == nil && compare(.mp3, nil, 16_700) == nil && compare(nil, 320, 16_700) == nil)
    }

    @Test func earlierEncodesAreReadAgainstTheFilesOwnCodec() {
        func grid(_ score: Double, second: Double = 3) -> EncodeGridTrace {
            EncodeGridTrace(offset: 0, score: score, secondOffset: 9, secondScore: second, backgroundScore: 3)
        }
        func earlier(_ codec: StreamCodec?, aac: EncodeGridTrace = .none, mp3: EncodeGridTrace = .none) -> SourceCodec? {
            EncodeTraceEvidence(aac: aac, mp3: mp3).earlierCodec(in: codec)
        }
        // A file's own grid is not an earlier encode.
        #expect(earlier(.mp3, mp3: grid(80)) == nil && earlier(.aacLC, aac: grid(80)) == nil)
        #expect(earlier(.mp3, mp3: grid(40, second: 20)) == .mp3)
        #expect(earlier(.mp3, aac: grid(20), mp3: grid(40)) == .aac)
        #expect(earlier(.aacLC, aac: grid(80), mp3: grid(30)) == .mp3 && earlier(.aacLC, mp3: grid(12)) == nil)
        #expect(earlier(.flac, mp3: grid(30)) == .mp3 && earlier(.flac, aac: grid(9), mp3: grid(9)) == nil)
        #expect(earlier(.opus, aac: grid(80)) == nil && earlier(nil, aac: grid(80)) == nil)
    }

    @Test func codedValuesFillInAndLimitTheTier() {
        func coded(_ codec: SourceCodec, _ kbps: Double, channels: Int = 2, share: Double = 0.7) -> CodedValueEvidence {
            CodedValueEvidence(codec: codec, blockFraction: share, valueKbps: kbps, channels: channels)
        }
        func label(
            _ evidence: CodedValueEvidence?, tier: Int? = nil, codec: StreamCodec = .flac, stated: Int? = nil,
            channels: Int = 2, wallHz: Double = 16_700
        ) -> String {
            let source = tier.map {
                SourceEstimate.lossy(LossySource(
                    kbps: $0, codec: evidence?.codec ?? .mp3, codecBasis: .stream,
                    tierBasis: .cutoff(ladder: .mp3Reference), evidenceHz: wallHz
                ))
            }
            return SourceClassification(source: source ?? .unknown, score: 0.5).limited(
                by: evidence,
                stream: StreamProperties(
                    codec: codec, sampleRateHz: 44_100, channelCount: channels, claimedBitrateBps: stated.map { $0 * 1_000 }
                )
            ).label
        }
        // Without a readable low-pass, the values give the bitrate.
        #expect(label(coded(.aac, 235)) == "256 kbps AAC" && label(coded(.mp3, 210)) == "224–320 kbps MP3")
        #expect(label(coded(.aac, 235, share: 0.02)) == "unknown" && label(coded(.mp3, 4)) == "unknown")
        // They overrule a low-pass tier well above them, but not one below:
        // that can be an encode before the latest.
        #expect(label(coded(.mp3, 100), tier: 320) == "128 kbps MP3" && label(coded(.mp3, 220), tier: 128) == "128 kbps")
        #expect(label(coded(.mp3, 150), tier: 224) == "224 kbps")
        // A low edge that the values contradict can be a quiet recording's own.
        #expect(!label(coded(.mp3, 130), tier: 80, wallHz: 13_750).contains("kbps"))
        #expect(label(coded(.mp3, 80), tier: 80, wallHz: 13_750) == "80 kbps")
        // In a lossy file they only repeat its own bitrate.
        #expect(label(coded(.aac, 235), codec: .aacLC, stated: 256) == "unknown")
        // A mono file reaches a stereo low-pass at half the bitrate.
        #expect(label(nil, tier: 320, codec: .mp3, stated: 128, channels: 1) == "128–160 kbps")
        #expect(label(nil, tier: 128, codec: .mp3, stated: 64, channels: 1) == "64 kbps")
    }

    /// High bitrates leave no low-pass to read, only the encoder's numbers.
    @Test func codedValuesAreReadFromHighBitrateTranscodes() throws {
        let directory = try makeTemporaryDirectory("bit-check-coded-values")
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "source.wav")
        try writeBroadbandSource(to: source, durationSeconds: 20)

        var rates: [Double] = []
        for kbps in [128, 256] {
            let aac = directory.appending(path: "\(kbps).m4a")
            let alac = directory.appending(path: "\(kbps)-alac.m4a")
            try convert(source, to: aac, fileFormat: "m4af", dataFormat: "aac", bitrate: kbps * 1_000)
            try convert(aac, to: alac, fileFormat: "m4af", dataFormat: "alac")
            let result = NativeTrueBitrateAnalyzer.analyze(file: alac)
            let coded = try #require(result.encodeTrace?.coded, "\(kbps): \(describe(result))")
            #expect(coded.codec == .aac && coded.isConclusive, "\(kbps): \(coded)")
            #expect(result.verdict == .likelyTranscoded(estimatedSource: result.actualBitrate), "\(describe(result))")
            rates.append(coded.valueKbps)
        }
        #expect(rates[1] > 1.4 * rates[0], "\(rates)")
        #expect(NativeTrueBitrateAnalyzer.analyze(file: source).encodeTrace?.coded == nil)
    }

    @Test func outcomesSeparateReencodedAndOverstatedFiles() {
        func outcome(trace: EncodeGridTrace, wallHz: Double) -> ResultOutcome {
            ResultOutcome(state: .done, analysis: RunResult(
                success: true, actualBitrate: "128 kbps", frequency: "", confidence: "90%", analysisStatus: "",
                reportedBitrate: "320 kbps", bitrateMode: "", features: nil, cutoffHz: wallHz,
                verdict: .lossyAsExpected(estimatedSource: "128 kbps"),
                stream: StreamProperties(codec: .mp3, sampleRateHz: 44_100, claimedBitrateBps: 320_000),
                encodeTrace: EncodeTraceEvidence(aac: trace, mp3: .none),
                codecWall: CodecWall(hz: wallHz, dropDb: 40)
            ))
        }
        let found = EncodeGridTrace(offset: 0, score: 40, secondOffset: 9, secondScore: 3, backgroundScore: 3)
        #expect(outcome(trace: found, wallHz: 16_700) == .reencoded)
        #expect(outcome(trace: .none, wallHz: 16_700) == .belowStatedBitrate)
        #expect(outcome(trace: .none, wallHz: 20_160) == .lossyAsExpected)
        #expect(ResultOutcome.reencoded.needsReview && ResultOutcome.belowStatedBitrate.needsReview)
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
            cutoffHz: 17_450, sampleRate: 44_100, spectralBandReplication: .none, aacProfile: .lowComplexity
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
        #expect(CodecProfile.opus.classifyContinuous(cutoffHz: 20_000, sampleRate: 48_000, opusIntensityStereo: ninetySix).label == "96–112 kbps")
        // Inside a lossless container the label names the codec ancestry.
        #expect(CodecProfile.lossless.classifyContinuous(cutoffHz: 20_000, sampleRate: 44_100, opusIntensityStereo: ninetySix).label == "96–112 kbps Opus")
        #expect(CodecProfile.opus.classifyContinuous(cutoffHz: 20_000, sampleRate: 48_000, opusIntensityStereo: evidence([15: 700, 16: 300])).label == "64 kbps")
        #expect(CodecProfile.opus.classifyContinuous(cutoffHz: 20_000, sampleRate: 48_000, opusIntensityStereo: evidence([20: 800, 21: 200])).label == "112–128 kbps")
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
        #expect(CodecProfile.opus.classifyContinuous(cutoffHz: 20_000, sampleRate: 48_000, opusIntensityStereo: noIntensity).label == "160–256 kbps")
        // A small file cannot have run that high.
        #expect(CodecProfile.opus.classifyContinuous(
            cutoffHz: 20_000, sampleRate: 48_000, opusIntensityStereo: noIntensity, averageKbps: 48
        ).source == .unknown)
        // Elsewhere, absent intensity stereo leaves cutoff classification alone.
        #expect(CodecProfile.lossless.classifyContinuous(cutoffHz: 16_700, sampleRate: 44_100, opusIntensityStereo: noIntensity).label == "128 kbps")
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
        #expect(assessment == .bandLimited)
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
        #expect(assessment == .bandLimited)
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
        #expect(assessment == .bandLimited)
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
        #expect(NativeTrueBitrateAnalyzer.assessLosslessBandwidth(shelf, transient: transients) == .bandLimited)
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

        // Only a codec's own trace supports the firm verdict.
        var limited = estimate(inferredBitrate: "128 kbps", cutoffHz: 16_000, confidence: 0.8, isLossless: true)
        limited.losslessAssessment = .bandLimited
        #expect(limited.verdict == .bandLimited(estimatedSource: "128 kbps"))
        limited.losslessAssessment = .transcoded
        #expect(limited.verdict == .likelyTranscoded(estimatedSource: "128 kbps"))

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
        for plot in [output.logPlot, output.linearPlot] {
            #expect(plot.width == SpectrogramRenderer.maxDisplayColumns)
            #expect(plot.height == SpectrogramRenderer.maxDisplayHeight)
            #expect(plot.levels.count == plot.width * plot.height)
            // Every merged column is drawn, including the last one.
            #expect((0..<plot.height).contains { plot.levels[$0 * plot.width + plot.width - 1] > 0 })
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
        let cgImage = try #require(output.logPlot.image.cgImage(forProposedRect: nil, context: nil, hints: nil))

        #expect(cgImage.width == 1 + ((44_100 * 2 - SpectrogramRenderer.fftLength) / SpectrogramRenderer.hopLength))
        #expect(cgImage.height == SpectrogramRenderer.maxDisplayHeight)
    }

    @Test func spectrogramPutsHighFrequenciesAtTheTop() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appending(path: "bit-check-spectrogram-tone-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        // A 1 kHz tone, whose row the axis places by the same fraction.
        try writeSpectrogramSource(to: fileURL, sampleRate: 44_100, durationSeconds: 2)

        let output = try SpectrogramRenderer.render(fileURL: fileURL)
        for (plot, scale) in [(output.linearPlot, SpectrogramScale.linear), (output.logPlot, .logarithmic)] {
            let axes = SpectrogramAxes(scale: scale, nyquistHz: 22_050, durationSeconds: 2)
            let levels = (0..<plot.height).map { plot.levels[$0 * plot.width + plot.width / 2] }
            let peak = try #require(levels.max())
            // Low log rows can share one bin, so take the middle of the peak.
            let rows = levels.indices.filter { levels[$0] == peak }
            let row = (Double(rows.reduce(0, +)) / Double(rows.count) + 0.5) / Double(plot.height)
            #expect(abs(row - axes.fraction(hz: 1_000)) < 0.005)
            // Half of full scale is −6 dBFS, less up to 1.5 dB between bins.
            let level = plot.decibels(x: 0.5, y: row)
            #expect(level < -5.5 && level > -8, "\(scale) reads \(level)")
        }
    }

    @Test func spectrogramReadsATonesOwnLevelAndSurvivesBadSamples() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appending(path: "bit-check-spectrogram-level-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
        buffer.frameLength = 96_000
        let samples = try #require(buffer.floatChannelData?[0])
        // 1,500 Hz falls exactly on an FFT bin, so nothing leaks from its peak.
        for index in 0..<96_000 { samples[index] = Float(sin(2 * .pi * 1_500 * Double(index) / 48_000)) }
        samples[2_000] = .nan
        samples[3_000] = .infinity
        do {
            let file = try AVAudioFile(forWriting: fileURL, settings: format.settings)
            try file.write(from: buffer)
        }

        let output = try SpectrogramRenderer.render(fileURL: fileURL)
        for plot in [output.linearPlot, output.logPlot] {
            let column = plot.width / 2
            let peak = try #require((0..<plot.height).map { plot.levels[$0 * plot.width + column] }.max())
            #expect(peak >= 254, "Full scale reads \(peak) of 255")
            #expect((0..<plot.height).allSatisfy { plot.levels[$0 * plot.width] == 0 })
        }
    }

    @Test func spectrogramMarksACutoffOnlyWhereTheVerdictLeavesOne() {
        func cutoff(_ outcome: ResultOutcome, analysed: Bool = true, hz: Double? = 16_600) -> SpectrogramCutoff {
            SpectrogramCutoff(outcome: outcome, isAnalysed: analysed, cutoffHz: hz)
        }
        #expect(cutoff(.transcoded).hz == 16_600 && cutoff(.lossyAsExpected).hz == 16_600)
        #expect(cutoff(.transcoded).summary == "Detected cutoff at 16.6 kHz.")
        #expect(cutoff(.noLossyTrace) == .none && cutoff(.inconclusive, hz: nil) == .none)
        #expect(cutoff(.notAnalysed, analysed: false, hz: nil).summary == "Not analysed yet.")
    }

    @Test @MainActor func spectrogramWindowKeepsItsMinimumSizeOnceShown() async throws {
        let plot = SpectrogramPlot(image: NSImage(), levels: Data([0]), width: 1, height: 1)
        let window = SpectrogramWindowManager.shared.makeWindow(
            SpectrogramPresentation(
                fileURL: URL(filePath: "/Music/Song.flac"), logPlot: plot, linearPlot: plot,
                formatText: "FLAC", sampleRateHz: 44_100, channelCount: 2, durationSeconds: 60
            ),
            cutoff: Just(.notAnalysed).eraseToAnyPublisher()
        )
        defer { window.close() }
        #expect(window.contentRect(forFrameRect: window.frame).width == 1_080)
        // The hosting controller applies its own limits once the window is up.
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(500))
        #expect(window.contentMinSize == NSSize(width: 640, height: 340))
    }

    @Test func spectrogramPaletteGetsSteadilyLighter() {
        let palette = SpectrogramRenderer.palette
        #expect(palette.count == 768 && palette.prefix(3).allSatisfy { $0 == 0 })
        let luminance = (0...255).map { level -> Double in
            zip([0.2126, 0.7152, 0.0722], palette[(level * 3)..<(level * 3 + 3)]).reduce(0) {
                $0 + $1.0 * pow(Double($1.1) / 255, 2.2)
            }
        }
        // Rounding to 8 bits allows a hair's breadth either way.
        #expect(zip(luminance, luminance.dropFirst()).allSatisfy { $1 >= $0 - 0.001 })
        #expect(luminance[255] > 0.85)
    }

    @Test func spectrogramFrequencyTicksFitAndKeepTheCutoffRange() {
        func ticks(_ scale: SpectrogramScale, _ nyquistHz: Double, height: Double) -> SpectrogramTicks {
            SpectrogramAxes(scale: scale, nyquistHz: nyquistHz, durationSeconds: 1).frequencyTicks(height: height)
        }
        let linear = ticks(.linear, 22_050, height: 576)
        #expect(linear.labelled == Array(stride(from: 0, through: 20_000, by: 2_000)) + [22_050])
        #expect(linear.minor == Array(stride(from: 1_000, through: 21_000, by: 2_000)))
        #expect(ticks(.linear, 22_050, height: 276).labelled == [0, 5_000, 10_000, 15_000, 20_000, 22_050])

        let log = ticks(.logarithmic, 22_050, height: 576)
        #expect(log.labelled == [20, 50, 100, 200, 500, 1_000, 2_000, 5_000, 10_000, 15_000, 20_000, 22_050])
        #expect(log.minor.contains(16_000) == false && log.minor.contains(9_000) && log.minor.contains(30))

        for scale in SpectrogramScale.allCases {
            for nyquistHz in [4_000.0, 5_512.5, 8_000, 11_025, 16_000, 22_050, 24_000, 44_100, 48_000, 96_000, 192_000] {
                let axes = SpectrogramAxes(scale: scale, nyquistHz: nyquistHz, durationSeconds: 1)
                for height in stride(from: 276.0, through: 1_400, by: 25) {
                    let ticks = axes.frequencyTicks(height: height)
                    #expect(ticks.labelled.first == (scale == .linear ? 0 : 20) && ticks.labelled.last == nyquistHz)
                    #expect(Set(ticks.labelled).isDisjoint(with: ticks.minor))
                    var centres = ticks.labelled.map { axes.fraction(hz: $0) * height }
                    centres[centres.count - 1] -= axes.topLabelOffset(ticks.labelled, height: height)
                    #expect(
                        zip(centres, centres.dropFirst()).allSatisfy { $0 - $1 >= SpectrogramAxes.labelPitch - 0.001 },
                        "\(scale) \(nyquistHz) at \(height)"
                    )
                    // Common lossless rates keep the label a cutoff is read against.
                    if (22_050...48_000).contains(nyquistHz), scale == .logarithmic {
                        #expect(ticks.labelled.contains(20_000), "\(nyquistHz) at \(height)")
                    }
                }
                #expect(abs(axes.hz(fraction: axes.fraction(hz: 1_234)) - 1_234) < 0.001)
            }
        }
    }

    @Test func spectrogramTimeTicksEndAtTheExactLength() {
        func axes(_ seconds: Double) -> SpectrogramAxes {
            SpectrogramAxes(scale: .linear, nyquistHz: 22_050, durationSeconds: seconds)
        }
        let short = axes(33.02).timeTicks(width: 950)
        #expect(short.labelled == [0, 5, 10, 15, 20, 25, 30, 33.02] && short.minor.contains(31))
        // 3:30 stands too close to the end to keep its label, not its mark.
        #expect(axes(212).timeTicks(width: 900).labelled == [0, 30, 60, 90, 120, 150, 180, 212])
        #expect(axes(212).timeTicks(width: 900).minor.contains(210))
        #expect(axes(600).timeTicks(width: 900).labelled.suffix(2) == [540, 600])
        #expect(axes(0).timeTicks(width: 900).labelled == [0])
        #expect(axes(0.046).timeTicks(width: 900).labelled == [0])

        // Close labels show a part second at the end; distant ones round it.
        let brief = axes(7.6)
        #expect(brief.timeLabels(brief.timeTicks(width: 954).labelled).suffix(2) == ["0:07", "0:07.6"])
        #expect(axes(33.02).timeLabels(short.labelled).suffix(2) == ["0:30", "0:33"])

        for seconds in [0.06, 0.3, 1.04, 4.97, 9.6, 10.4, 33.4, 59.7, 61, 185, 222, 3_599.6, 3_605, 4_200, 20_000, 40_293, 108_000] {
            let axes = axes(seconds)
            for width in stride(from: 514.0, through: 2_400, by: 47) {
                let ticks = axes.timeTicks(width: width)
                let labels = axes.timeLabels(ticks.labelled)
                #expect(ticks.labelled.first == 0 && ticks.labelled.last == seconds)
                #expect(ticks.labelled.count > 2 || seconds < 0.1)
                #expect(Set(labels).count == labels.count, "\(labels)")
                // The ends of each label, the first and last lying inside the plot.
                let spans = zip(ticks.labelled, labels).map { time, text -> ClosedRange<Double> in
                    let size = Double(text.count) * 7
                    let x = time / seconds * width
                    let start = time == 0 ? 0 : time == seconds ? x - size : x - size / 2
                    return start...(start + size)
                }
                #expect(zip(spans, spans.dropFirst()).allSatisfy { $1.lowerBound - $0.upperBound >= 6 }, "\(labels) at \(width)")
                #expect(ticks.minor.allSatisfy { $0 > 0 && $0 < seconds })
            }
        }
    }

    @Test func spectrogramWordsItsValues() {
        let linear = SpectrogramAxes(scale: .linear, nyquistHz: 22_050, durationSeconds: 1)
        let log = SpectrogramAxes(scale: .logarithmic, nyquistHz: 22_050, durationSeconds: 1)
        #expect([0, 500, 2_000, 11_025, 22_050].map(linear.frequencyLabel) == ["0", "0.5", "2", "11.025", "22.05"])
        #expect([20, 500, 1_000, 22_050].map(log.frequencyLabel) == ["20", "500", "1k", "22.05k"])
        #expect(SpectrogramAxes.frequencyText(22_050) == "22.05 kHz" && SpectrogramAxes.frequencyText(20) == "20 Hz")
        #expect(SpectrogramAxes.timeText(222) == "3:42" && SpectrogramAxes.timeText(4_000) == "1:06:40")
        #expect(SpectrogramAxes.levelText(-0.2) == "0 dBFS" && SpectrogramAxes.levelText(-6.4) == "−6 dBFS")
        #expect(SpectrogramAxes.levelText(-120) == "below −120 dBFS")
        #expect(SpectrogramAxes.timeText(59.96, tenths: true) == "1:00.0")
        #expect(SpectrogramAxes.timeText(61.25, tenths: true) == "1:01.3")
    }

    @Test func tagsAreWordedAlikeAcrossFormats() {
        let id3 = MusicTags(items: [
            ("id3/TIT2", " Title\n"), ("id3/TPE1", "Artist"), ("id3/TPE2", "Artist"), ("id3/TALB", "Album"),
            ("id3/TRCK", "03/12"), ("id3/TPOS", "1/1"), ("id3/TDRC", "1999-06-12"), ("id3/TORY", "1975"),
        ])
        #expect(id3.title == "Title" && id3.album == "Album" && id3.track == "3 of 12" && id3.year == "1999")
        let vorbis = MusicTags(items: [
            ("vorb/Artist", "One"), ("vorb/ARTIST", "Two"), ("vorb/ARTIST", "One"), ("vorb/ALBUM ARTIST", "Various"),
            ("vorb/TRACKNUMBER", "3"), ("vorb/TRACKTOTAL", "12"), ("vorb/DATE", "c. 1970"),
        ])
        #expect(vorbis.artist == "One, Two" && vorbis.albumArtist == "Various")
        #expect(vorbis.track == "3 of 12" && vorbis.year == "c. 1970")
        let iTunes = MusicTags(items: [
            ("itsk/\u{A9}nam", "Title"), ("itsk/\u{A9}ART", "Artist"), ("itsk/aART", "Band"),
            ("itsk/\u{A9}day", "2001-02-03T08:00:00Z"),
        ])
        #expect(iTunes.title == "Title" && iTunes.artist == "Artist" && iTunes.albumArtist == "Band")
        #expect(iTunes.year == "2001")
        #expect(MusicTags(items: [("common/title", "Other"), ("id3/TIT2", "First")]).title == "First")
        #expect(MusicTags(items: [("id3/TIT2", " \0 "), ("id3/TRCK", "0/0")]).isEmpty)

        // A release date stands in only when there is no recording date.
        #expect(MusicTags(items: [("id3/TDRL", "2014")]).year == "2014")
        #expect(MusicTags(items: [("id3/TDRL", "2014"), ("id3/TDRC", "2013")]).year == "2013")

        #expect(MusicTags.position("A1") == "A1" && MusicTags.position("0") == nil && MusicTags.position("7/") == "7")
        #expect(MusicTags.cleaned("Two\nlines\tand\0more") == "Two lines and more")
        #expect(MusicTags.cleaned(String(repeating: "a", count: 5_000))?.count == 1_000)
        #expect(MusicTags.cleaned("a" + String(repeating: "\u{301}", count: 5_000))?.unicodeScalars.count == 1_000)
        #expect(MusicTags.cleaned("می\u{200C}خواهم") == "می\u{200C}خواهم")
        let crowd = (0..<500).map { MusicTags.Item(key: "vorb/ARTIST", text: "Artist number \($0)") }
        #expect(MusicTags(items: crowd).artist?.count == 1_000)
        #expect(MusicTags.year("20231105") == "2023" && MusicTags.year("20239905") == "20239905")
        #expect(TagReader.numberPair(Data([0, 0, 0, 3, 1, 4, 0, 0])) == "3/260" && TagReader.numberPair(Data([0, 0])) == nil)
        #expect(TagReader.repaired("BjÃ¶rk") == "Björk" && TagReader.repaired("Björk") == "Björk")
        #expect(TagReader.repaired("日本") == "日本")
    }

    @Test func tagsAndArtworkAreReadFromFiles() async throws {
        let directory = try makeTemporaryDirectory("bit-check-tags")
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "source.wav")
        let flac = directory.appending(path: "plain.flac")
        try writeSpectrogramSource(to: source, sampleRate: 44_100, durationSeconds: 1)
        try convert(source, to: flac, fileFormat: "flac", dataFormat: "flac")
        #expect(await TagReader.read(source, container: kAudioFileWAVEType) == MusicTags())
        #expect(await TagReader.read(flac, container: kAudioFileFLACType) == MusicTags())
        #expect(await TagReader.read(directory.appending(path: "missing.flac"), container: nil).isEmpty)

        func big(_ value: Int) -> Data { Data([24, 16, 8, 0].map { UInt8(value >> $0 & 0xFF) }) }
        func little(_ value: Int) -> Data { Data(big(value).reversed()) }
        func image(width: Int) throws -> Data {
            let bitmap = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 100, bitsPerSample: 8, samplesPerPixel: 3,
                hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            return try #require(bitmap.representation(using: .png, properties: [:]))
        }

        // WAV: text the system misreads, after an odd-sized chunk to step over.
        func info(_ id: String, _ text: Data) -> Data {
            Data(id.utf8) + little(text.count) + text + Data(count: text.count % 2)
        }
        let list = Data("INFO".utf8) + info("INAM", Data("Ágætis\0".utf8)) + info("IART", Data([0x42, 0xE9]))
            + info("IPRD", Data("Album".utf8)) + info("ICRD", Data("1999".utf8)) + info("IPRT", Data("3".utf8))
        var wave = try Data(contentsOf: source) + Data("junk".utf8) + little(3) + Data(count: 4)
            + Data("LIST".utf8) + little(list.count) + list
        wave.replaceSubrange(4..<8, with: little(wave.count - 8))
        let taggedWave = directory.appending(path: "tagged.wav")
        try wave.write(to: taggedWave)
        let waveTags = await TagReader.read(taggedWave, container: kAudioFileWAVEType)
        #expect(waveTags.title == "Ágætis" && waveTags.artist == "Bé" && waveTags.album == "Album")
        #expect(waveTags.year == "1999" && waveTags.track == "3" && !waveTags.hasArtwork)
        // Leftovers after the text, and a missing byte after an odd size.
        var loose = Data("INAM".utf8) + little(8) + Data("Real\0OLD".utf8)
        loose += Data("IART".utf8) + little(3) + Data("One".utf8)
        loose += Data("IPRD".utf8) + little(2) + Data("Al".utf8)
        #expect(TagReader.waveInfo(in: loose).map(\.text) == ["Real", "One", "Al"])
        // A 64-bit file, with its text after the audio and in a second list.
        func chunk(_ id: String, _ body: Data) -> Data { Data(id.utf8) + little(body.count) + body }
        let unknownSize = Data(repeating: 0xFF, count: 4)
        var long = Data("RF64".utf8) + unknownSize + Data("WAVE".utf8)
        long += chunk("ds64", Data(count: 8) + little(6) + Data(count: 16))
        long += chunk("LIST", Data("INFO".utf8) + info("ISFT", Data("Writer".utf8)))
        long += Data("data".utf8) + unknownSize + Data(count: 6)
        long += chunk("LIST", list)
        let longWave = directory.appending(path: "long.wav")
        try long.write(to: longWave)
        #expect(TagReader.waveInfo(of: longWave).first?.text == "Ágætis")
        // Cut anywhere, a file must fail quietly.
        for length in stride(from: 0, to: wave.count, by: 997) + [wave.count - 9, wave.count - 1] {
            try wave.prefix(length).write(to: taggedWave)
            _ = TagReader.waveInfo(of: taggedWave)
        }

        // FLAC: comments and two pictures, the front cover second.
        func picture(_ kind: Int, _ data: Data) -> Data {
            big(kind) + big(9) + Data("image/png".utf8) + big(0) + Data(count: 16) + big(data.count) + data
        }
        func block(_ type: UInt8, _ body: Data) -> Data { Data([type]) + big(body.count).dropFirst() + body }
        let comments = ["TITLE=Títle", "ARTIST=One", "ARTIST=Two", "ALBUM=Album", "TRACKNUMBER=3"]
        let vorbis = little(0) + little(comments.count) + comments.reduce(Data()) { $0 + little($1.utf8.count) + Data($1.utf8) }
        let front = try image(width: 200)
        let plain = try Data(contentsOf: flac)
        let blocks = try block(4, vorbis) + block(6, picture(4, image(width: 50))) + block(6, picture(3, front))
        // The first block, the stream's own properties, is always 34 bytes long.
        // Its last-block flag is cleared, and the audio's other blocks follow.
        var tagged = plain.prefix(4) + Data([plain[4] & 0x7F]) + plain[5..<42] + blocks
        if plain[4] & 0x80 == 0 {
            // Any comments already there would be a second set.
            var offset = 42
            var isLast = false
            while !isLast {
                isLast = plain[offset] & 0x80 != 0
                offset += 4 + plain[(offset + 1)..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
            }
            tagged += block(0x81, Data(count: 16)) + plain[offset...]
        } else {
            tagged += block(0x81, Data(count: 16)) + plain[42...]
        }
        // Named as something else, as a renamed download can be.
        for name in ["tagged.flac", "tagged.m4a"] {
            let file = directory.appending(path: name)
            try tagged.write(to: file)
            let tags = await TagReader.read(file, container: kAudioFileFLACType)
            #expect(tags.title == "Títle" && tags.artist == "One, Two" && tags.track == "3" && tags.hasArtwork, "\(name)")
            #expect(TagReader.flacContents(of: file, wantsPicture: true)?.picture == front)
            let artwork = try #require(await TagReader.artwork(of: file, container: kAudioFileFLACType, maxPixels: 100))
            #expect(artwork.width == 100 && artwork.height == 50)
        }
        // The cover as a comment instead of a block of its own.
        let coverComment = Data(("METADATA_BLOCK_PICTURE=" + picture(3, front).base64EncodedString()).utf8)
        let coverBlock = block(4, little(0) + little(1) + little(coverComment.count) + coverComment)
        let audioStart = 42 + blocks.count
        let commented = directory.appending(path: "commented.flac")
        try (tagged.prefix(42) + coverBlock + tagged.dropFirst(audioStart)).write(to: commented)
        #expect(await TagReader.read(commented, container: kAudioFileFLACType).hasArtwork)
        #expect(await TagReader.artwork(of: commented, container: kAudioFileFLACType, maxPixels: 100)?.width == 100)
        let cut = directory.appending(path: "cut.flac")
        for length in stride(from: 0, to: 42 + blocks.count, by: 13) {
            try tagged.prefix(length).write(to: cut)
            _ = TagReader.flacContents(of: cut, wantsPicture: true)
        }
        // An ID3 tag in front hides the comments from the system. They win, and it fills the gaps.
        var frames = Data("TIT2".utf8) + big(4) + Data(count: 3) + Data("ID3".utf8)
        frames += Data("TYER".utf8) + big(5) + Data(count: 3) + Data("1999".utf8)
        let prefixed = directory.appending(path: "prefixed.flac")
        let id3Header = Data("ID3".utf8) + Data([3, 0, 0, 0, 0, 0, UInt8(frames.count)])
        try (id3Header + frames + tagged).write(to: prefixed)
        let both = await TagReader.read(prefixed, container: kAudioFileFLACType)
        #expect(both.title == "Títle" && both.album == "Album" && both.year == "1999" && both.hasArtwork)
        #expect(TagReader.picture(in: big(3) + big(.init(Int32.max))) == nil)
    }

    @Test func slowTagReadsAreAbandoned() async {
        #expect(await TagReader.limited(to: .seconds(600)) { 1 } == 1)
        // Neither the time limit nor cancelling waits for work that ignores
        // both. The work cannot end before the gate opens, so getting an answer
        // while it is closed proves that, however busy the machine is.
        let gate = TestGate()
        defer { gate.open() }
        let stuck: @Sendable () async -> Int = {
            await gate.wait()
            return 1
        }
        #expect(await TagReader.limited(to: .milliseconds(50), stuck) == nil)
        #expect(!gate.isOpen)
        let task = Task { await TagReader.limited(to: .seconds(600), stuck) }
        task.cancel()
        #expect(await task.value == nil)
        #expect(!gate.isOpen)
    }

    @Test @MainActor func importedTagsReachTheInspectorTheTableAndSearch() async throws {
        let directory = try makeTemporaryDirectory("bit-check-tag-import")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "01.wav")
        try writeSpectrogramSource(to: file, sampleRate: 44_100, durationSeconds: 1)
        let text = Data("INFOIART".utf8) + Data([6, 0, 0, 0]) + Data("Björk".utf8)
        var wave = try Data(contentsOf: file) + Data("LIST".utf8) + Data([UInt8(text.count), 0, 0, 0]) + text
        let size = UInt32(wave.count - 8)
        wave.replaceSubrange(4..<8, with: (0..<4).map { UInt8(size >> ($0 * 8) & 0xFF) })
        try wave.write(to: file)

        let viewModel = ValidationViewModel(analysisOperation: { _, _ in fatalError("Not analysed here") })
        viewModel.enqueue(urls: [file])
        while viewModel.isImporting { try await Task.sleep(for: .milliseconds(10)) }
        let row = try #require(viewModel.results.first)
        #expect(row.tags.artist == "Björk" && row.sortArtist == "björk" && row.sortAlbum.isEmpty)
        #expect(ResultInspection(result: row).tags == [.init(label: "Artist", value: "Björk")])
        viewModel.filter.searchText = "bjork"
        #expect(viewModel.visibleResults.count == 1)
        viewModel.filter.searchText = "nobody"
        #expect(viewModel.visibleResults.isEmpty)
    }

    @Test func inspectorLeavesOutARepeatedAlbumArtist() {
        var tags = MusicTags()
        tags.artist = "Band"
        tags.albumArtist = "Band"
        func labels() -> [String] {
            ResultInspection(state: .pending, status: "", stream: nil, analysis: nil, tags: tags).tags.map(\.label)
        }
        #expect(labels() == ["Artist"])
        tags.albumArtist = "Various"
        #expect(labels() == ["Artist", "Album artist"])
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

    @Test func truncatedWAVIsTechnicallyDefective() throws {
        let directory = try makeTemporaryDirectory("bit-check-truncated-wav")
        defer { try? FileManager.default.removeItem(at: directory) }

        let intact = directory.appending(path: "intact.wav")
        try writeBroadbandSource(to: intact, durationSeconds: 8)
        let whole = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: intact)
        #expect(whole.declaredFrames == 8 * 48_000)
        #expect(whole.decodedFrames == 8 * 48_000)
        #expect(whole.defects.isEmpty)

        // The system reports only the audio that is left; the header still
        // states all 8 s.
        let truncated = directory.appending(path: "truncated.wav")
        try truncate(intact, to: truncated, keeping: 0.6)
        #expect(try AVAudioFile(forReading: truncated).length < 5 * 48_000)
        let evidence = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: truncated)
        #expect(evidence.readError == nil)
        #expect(evidence.reachedEndOfFileEarly)
        #expect(evidence.declaredFrames == 8 * 48_000)
        #expect(abs(evidence.decodedSeconds - 4.8) < 0.1)
        #expect(evidence.defects.map(\.kind) == [.durationShortfall])
        try expectDefectiveResult(for: truncated)

        // Written to a stream, the same bytes carry a placeholder size.
        var bytes = try Data(contentsOf: intact)
        let sizeOffset = try #require(bytes.range(of: Data("data".utf8))).upperBound
        for placeholder: UInt32 in [0x7FFF_F000, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF] {
            for index in 0..<4 { bytes[sizeOffset + index] = UInt8(truncatingIfNeeded: placeholder >> (8 * index)) }
            let streamed = directory.appending(path: "streamed-\(placeholder).wav")
            try bytes.write(to: streamed)
            let evidence = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: streamed)
            #expect(evidence.decodedFrames == 8 * 48_000)
            #expect(evidence.defects.isEmpty, "\(placeholder): \(evidence.findingKeys)")
        }
    }

    @Test func flacInOggIsReadInFull() throws {
        let directory = try makeTemporaryDirectory("bit-check-ogg-flac")
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "source.wav")
        let flac = directory.appending(path: "source.flac")
        try writeBroadbandSource(to: source, durationSeconds: 8)
        try convert(source, to: flac, fileFormat: "flac", dataFormat: "flac")
        let frames = 8 * 48_000

        func file(_ name: String, _ pages: [Data]) throws -> URL {
            let url = directory.appending(path: name)
            try Data(pages.joined()).write(to: url)
            return url
        }
        func samples(_ url: URL) throws -> [Float] {
            let file = try NativeTrueBitrateAnalyzer.openAudioFile(url)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(frames)))
            var result: [Float] = []
            while result.count < frames {
                try file.read(into: buffer)
                guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { break }
                result += UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
            }
            return result
        }

        // With and without a stated length, and joining a broadcast midway.
        let original = try samples(flac)
        #expect(original.count == frames)
        for (name, pages) in [
            ("stated.ogg", try oggFLACPages(flac)),
            ("unstated.ogg", try oggFLACPages(flac, statesLength: false)),
            ("joined.ogg", try oggFLACPages(flac, statesLength: false, firstPosition: 5_000_000)),
        ] {
            let ogg = try file(name, pages)
            #expect(try samples(ogg) == original, "\(name)")
            let result = NativeTrueBitrateAnalyzer.analyze(file: ogg, includeTechnicalEvidence: true)
            let evidence = try #require(result.technicalEvidence)
            #expect(result.success, "\(name): \(result.analysisStatus)")
            #expect(evidence.declaredFrames == AVAudioFramePosition(frames))
            #expect(evidence.decodedFrames == AVAudioFramePosition(frames))
            #expect(evidence.isLossless)
            #expect(evidence.defects.isEmpty, "\(name): \(evidence.findingKeys)")
            #expect(result.stream?.durationSeconds == 8)
            #expect(try SpectrogramRenderer.render(fileURL: ogg).durationSeconds == 8)
        }

        // Cut short against a stated length, and with pages lost midway.
        let stated = try oggFLACPages(flac)
        let unstated = try oggFLACPages(flac, statesLength: false)
        for (name, pages) in [
            ("cut.ogg", Array(stated.prefix(stated.count * 6 / 10))),
            ("lost.ogg", unstated.prefix(unstated.count * 3 / 10) + unstated.suffix(unstated.count * 3 / 10)),
        ] {
            let evidence = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: try file(name, pages))
            #expect(evidence.declaredFrames == AVAudioFramePosition(frames), "\(name)")
            #expect(evidence.defects.map(\.kind) == [.durationShortfall], "\(name): \(evidence.findingKeys)")
        }

        // A damaged position midway changes nothing.
        var damaged = unstated
        damaged[damaged.count / 2][9] ^= 1
        #expect(NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: try file("damaged.ogg", damaged)).defects.isEmpty)
        // A first page that ends inside its own opening is not a FLAC stream.
        for length: UInt8 in 0...12 {
            var opening = stated[0]
            opening[27] = length
            #expect(try opening.withUnsafeBytes(NativeTrueBitrateAnalyzer.oggFLACStream) == nil)
        }

        // Several streams are refused rather than read in part.
        let several = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: try file("several.ogg", stated + stated))
        #expect(several.findings.map(\.kind) == [.unreadable])
    }

    @Test func flacWithoutAStatedLengthIsReadInFull() throws {
        let directory = try makeTemporaryDirectory("bit-check-flac-length")
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "source.wav")
        let flac = directory.appending(path: "source.flac")
        try writeBroadbandSource(to: source, durationSeconds: 8)
        try convert(source, to: flac, fileFormat: "flac", dataFormat: "flac")
        let frames = AVAudioFramePosition(8 * 48_000)

        let stated = try Data(contentsOf: flac)
        #expect(stated.withUnsafeBytes(NativeTrueBitrateAnalyzer.flacStreamWithoutLength) == nil)
        var bytes = stated
        bytes[21] &= 0xF0
        for index in 22..<26 { bytes[index] = 0 }
        let tag = Data("ID3".utf8) + [4, 0, 0, 0, 0, 0, 20] + Data(count: 20)
        for (name, contents) in [
            ("unstated.flac", bytes),
            ("tagged.flac", tag + bytes),
            ("tagged-twice.flac", tag + tag + bytes),
            ("trailing.flac", bytes + Data("TAG".utf8) + Data(count: 125)),
        ] {
            let file = directory.appending(path: name)
            try contents.write(to: file)
            #expect(contents.withUnsafeBytes(NativeTrueBitrateAnalyzer.flacStreamWithoutLength)?.frames == frames, "\(name)")
            let result = NativeTrueBitrateAnalyzer.analyze(file: file, includeTechnicalEvidence: true)
            let evidence = try #require(result.technicalEvidence)
            #expect(result.success, "\(name): \(result.analysisStatus)")
            #expect(evidence.declaredFrames == frames, "\(name)")
            #expect(evidence.decodedFrames == frames, "\(name)")
            #expect(evidence.defects.isEmpty, "\(name): \(evidence.findingKeys)")
            #expect(result.stream?.durationSeconds == 8)
            #expect(try Data(contentsOf: file) == contents)
        }

        // Audio missing from the middle still counts towards the length.
        let gap = directory.appending(path: "gap.flac")
        try (bytes.prefix(bytes.count * 3 / 10) + bytes.suffix(bytes.count * 3 / 10)).write(to: gap)
        #expect(NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: gap).declaredFrames == frames)
        #expect(NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: gap).isTechnicallyDefective)

        // Any cut or empty file is read without a crash.
        for length in Array(0...60) + [bytes.count / 2] {
            _ = bytes.prefix(length).withUnsafeBytes(NativeTrueBitrateAnalyzer.flacStreamWithoutLength)
        }
    }

    /// The system decoder refuses blocks below 192 samples, which FFmpeg writes
    /// when it converts some MP3 files straight to FLAC.
    @Test func flacInVerySmallBlocksIsReadInFull() throws {
        let directory = try makeTemporaryDirectory("bit-check-flac-blocks")
        defer { try? FileManager.default.removeItem(at: directory) }
        let frames = 6 * 44_100
        var state: UInt32 = 1
        let samples = (0..<frames).map { _ -> Int16 in
            state = state &* 1_664_525 &+ 1_013_904_223
            return Int16(truncatingIfNeeded: Int32(bitPattern: state) >> 18)
        }
        let tag = Data("ID3".utf8) + [4, 0, 0, 0, 0, 0, 20] + Data(count: 20)

        for (name, blockSize, prefix, suffix) in [
            ("16.flac", 16, Data(), Data()), ("47.flac", 47, Data(), Data()), ("191.flac", 191, Data(), Data()),
            ("tagged.flac", 47, tag, Data("TAG".utf8) + Data(count: 125)),
        ] {
            let file = directory.appending(path: name)
            let contents = prefix + uncompressedFLAC(samples, blockSize: blockSize) + suffix
            try contents.write(to: file)
            #expect(contents.withUnsafeBytes(NativeTrueBitrateAnalyzer.flacStreamWithSmallBlocks) != nil, "\(name)")
            #expect(throws: (any Error).self, "\(name): the system reads this now, so the copy is not needed") {
                let plain = try AVAudioFile(forReading: file)
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: plain.processingFormat, frameCapacity: 4096))
                try plain.read(into: buffer)
            }

            let opened = try NativeTrueBitrateAnalyzer.openAudioFile(file)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: opened.processingFormat, frameCapacity: 32_768))
            var decoded: [Float] = []
            while decoded.count < frames {
                try opened.read(into: buffer)
                guard buffer.frameLength > 0, let channel = buffer.floatChannelData?[0] else { break }
                decoded += UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
            }
            #expect(decoded == samples.map { Float($0) / 32_768 }, "\(name)")

            let result = NativeTrueBitrateAnalyzer.analyze(file: file, includeTechnicalEvidence: true)
            let evidence = try #require(result.technicalEvidence)
            #expect(result.success, "\(name): \(result.analysisStatus)")
            #expect(evidence.decodedFrames == AVAudioFramePosition(frames), "\(name)")
            #expect(evidence.defects.isEmpty, "\(name): \(evidence.findingKeys)")
            #expect(try Data(contentsOf: file) == contents)
        }

        let usual = uncompressedFLAC(samples, blockSize: 192)
        #expect(usual.withUnsafeBytes(NativeTrueBitrateAnalyzer.flacStreamWithSmallBlocks) == nil)
        let small = uncompressedFLAC(samples, blockSize: 47)
        for length in 0...60 {
            _ = small.prefix(length).withUnsafeBytes(NativeTrueBitrateAnalyzer.flacStreamWithSmallBlocks)
        }
    }

    /// A mono 16-bit 44.1 kHz FLAC file that stores its samples as they are.
    private func uncompressedFLAC(_ samples: [Int16], blockSize: Int) -> Data {
        func bigEndian(_ value: Int, bytes: Int) -> [UInt8] {
            (0..<bytes).map { UInt8(truncatingIfNeeded: value >> (8 * (bytes - 1 - $0))) }
        }
        var file = Data("fLaC".utf8) + [0x80, 0, 0, 34]
        file += bigEndian(blockSize, bytes: 2) + bigEndian(blockSize, bytes: 2) + [0, 0, 0, 0, 0, 0]
        file += bigEndian(44_100 << 44 | 15 << 36 | samples.count, bytes: 8) + [UInt8](repeating: 0, count: 16)
        for (number, start) in stride(from: 0, to: samples.count, by: blockSize).enumerated() {
            let block = samples[start..<min(start + blockSize, samples.count)]
            var frame: [UInt8] = [0xFF, 0xF8, 0x79, 0x08]
            switch number {
            case ..<0x80: frame += [UInt8(number)]
            case ..<0x800: frame += [UInt8(0xC0 | number >> 6), UInt8(0x80 | number & 0x3F)]
            default: frame += [UInt8(0xE0 | number >> 12), UInt8(0x80 | number >> 6 & 0x3F), UInt8(0x80 | number & 0x3F)]
            }
            frame += bigEndian(block.count - 1, bytes: 2)
            frame.append(frame.reduce(UInt8(0)) { sum, byte in
                (0..<8).reduce(sum ^ byte) { value, _ in value & 0x80 != 0 ? value << 1 ^ 0x07 : value << 1 }
            })
            frame.append(0x02)
            for sample in block { frame += bigEndian(Int(sample), bytes: 2) }
            let checksum = frame.reduce(UInt16(0)) { sum, byte in
                (0..<8).reduce(sum ^ UInt16(byte) << 8) { value, _ in value & 0x8000 != 0 ? value << 1 ^ 0x8005 : value << 1 }
            }
            file += frame + bigEndian(Int(checksum), bytes: 2)
        }
        return file
    }

    /// Ogg pages holding the blocks of a FLAC file, a few to each page. The
    /// checksums are left at zero.
    private func oggFLACPages(_ flac: URL, statesLength: Bool = true, firstPosition: Int64 = 0) throws -> [Data] {
        var bytes = [UInt8](try Data(contentsOf: flac))
        try #require(bytes.starts(with: Array("fLaC".utf8)))
        let total = bytes[18..<26].reduce(Int64(0)) { $0 << 8 | Int64($1) } & (1 << 36 - 1)
        let blockFrames = Int64(bytes[8]) << 8 | Int64(bytes[9])
        if !statesLength {
            bytes[21] &= 0xF0
            for index in 22..<26 { bytes[index] = 0 }
        }
        // The header blocks, then audio blocks found by their sync code and
        // running number, which is one byte up to 127.
        var headers: [[UInt8]] = []
        var offset = 4
        var isLast = false
        while !isLast {
            isLast = bytes[offset] & 0x80 != 0
            let size = 4 + (Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3]))
            headers.append(Array(bytes[offset..<(offset + size)]))
            offset += size
        }
        func startsBlock(_ index: Int, number: Int) -> Bool {
            bytes[index] == 0xFF && bytes[index + 1] == 0xF8 && number < 128 && bytes[index + 4] == UInt8(number)
        }
        var starts = [offset]
        for index in (offset + 1)..<(bytes.count - 12) where startsBlock(index, number: starts.count) {
            starts.append(index)
        }
        try #require(Int64(starts.count) == (total + blockFrames - 1) / blockFrames)

        func page(_ packets: [[UInt8]], position: Int64, flags: UInt8, number: Int) -> Data {
            let lacing = packets.flatMap { Array(repeating: UInt8(255), count: $0.count / 255) + [UInt8($0.count % 255)] }
            precondition(lacing.count <= 255)
            var data = Data("OggS".utf8) + [0, flags]
            data += (0..<8).map { UInt8(truncatingIfNeeded: position >> (8 * $0)) }
            data += [7, 0, 0, 0] + (0..<4).map { UInt8(truncatingIfNeeded: number >> (8 * $0)) } + [0, 0, 0, 0]
            return data + [UInt8(lacing.count)] + lacing + packets.joined()
        }
        var pages = [page([[0x7F] + Array("FLAC".utf8) + [1, 0, 0, 0] + Array("fLaC".utf8) + headers[0]], position: 0, flags: 2, number: 0)]
        for header in headers.dropFirst() {
            pages.append(page([header], position: 0, flags: 0, number: pages.count))
        }
        for (index, start) in starts.enumerated() {
            let end = index + 1 < starts.count ? starts[index + 1] : bytes.count
            let position = firstPosition + min(total, Int64(index + 1) * blockFrames)
            pages.append(page([Array(bytes[start..<end])], position: position, flags: 0, number: pages.count))
        }
        return pages
    }

    @Test func waveHeaderStatesItsDataSize() {
        func little(_ value: UInt64, _ count: Int) -> [UInt8] {
            (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
        }
        func chunk(_ id: String, _ body: [UInt8], size: UInt64? = nil) -> [UInt8] {
            Array(id.utf8) + little(size ?? UInt64(body.count), 4) + body
        }
        func size(_ form: String, _ chunks: [UInt8]...) -> Int? {
            let bytes = Array(form.utf8) + little(0, 4) + Array("WAVE".utf8) + chunks.flatMap { $0 }
            return bytes.withUnsafeBytes { NativeTrueBitrateAnalyzer.waveDeclaredDataBytes(bytes: $0) }
        }
        let format = chunk("fmt ", Array(repeating: 0, count: 16))
        let long = chunk("ds64", little(0, 8) + little(6_000_000_000, 8) + little(0, 12))
        let unset = chunk("ds64", little(0, 28))
        let data = chunk("data", [1, 2, 3, 4], size: 1_000)
        let longData = chunk("data", [1, 2, 3, 4], size: 0xFFFF_FFFF)

        #expect(size("RIFF", format, data) == 1_000)
        // An odd-sized chunk is followed by a padding byte.
        #expect(size("RIFF", format, chunk("LIST", [0, 0, 0]) + [0], data) == 1_000)
        #expect(size("RF64", long, format, longData) == 6_000_000_000)
        #expect(size("BW64", long, format, longData) == 6_000_000_000)
        #expect(size("RF64", long, format, data) == 1_000)
        // No size stated, or nothing to read it from.
        #expect(size("RF64", unset, format, longData) == nil)
        #expect(size("RF64", chunk("ds64", little(.max, 8) + little(.max, 8) + little(0, 12)), longData) == nil)
        #expect(size("RIFF", format, longData) == nil)
        #expect(size("RIFF", format, chunk("data", [], size: 0)) == nil)
        #expect(size("RIFF", format) == nil)
        #expect(size("RIFF", chunk("LIST", [], size: 0xFFFF_FFF0)) == nil)
        #expect(size("FORM", format, data) == nil)
        #expect([UInt8]().withUnsafeBytes { NativeTrueBitrateAnalyzer.waveDeclaredDataBytes(bytes: $0) } == nil)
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
        #expect(evidence.findings.first?.severity == .info)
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
            silentFrames: AVAudioFramePosition = 0,
            clippedBlocks: Int64 = 0,
            codec: CodecProfile = .lossless
        ) -> StreamIntegrityEvidence {
            StreamIntegrityEvidence(
                declaredFrames: declared, decodedFrames: decoded, sampleRate: 48_000, channelCount: 2,
                clippedSamples: clippedRuns * 3, longestSilentFrames: silentFrames, peakAmplitude: 0.5,
                readError: readError, cancelled: cancelled, clippedRuns: clippedRuns,
                clippedRunSamples: clippedRuns * 3, truePeakAmplitude: truePeak, truePeakOvers: overs,
                codec: codec, clippedBlocks: clippedBlocks, totalBlocks: 200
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

        // Clipping is graded by the share of 50 ms blocks (200 here) holding a run.
        #expect(evidence(clippedRuns: 1, clippedBlocks: 1).findings.map(\.severity) == [.info])
        #expect(evidence(clippedRuns: 9, clippedBlocks: 9).findings.map(\.severity) == [.info])
        #expect(evidence(clippedRuns: 10, clippedBlocks: 10).findings.map(\.severity) == [.warning])
        #expect(evidence(clippedRuns: 1, clippedBlocks: 0, codec: .mp3).findings.isEmpty)
        #expect(evidence(clippedRuns: 1, clippedBlocks: 1, codec: .mp3).findings.map(\.severity) == [.info])
        #expect(evidence(clippedRuns: 10, clippedBlocks: 10, codec: .aac).findings.map(\.severity) == [.warning])
        // Inter-sample peaks are informational on lossless and not graded on lossy.
        #expect(evidence(truePeak: 1.01, overs: 10).findings.map(\.severity) == [.info])
        #expect(evidence(truePeak: 1.2, overs: 10_000, codec: .aac).findings.isEmpty)
        #expect(evidence(silentFrames: 48_000 * 10).findings.map(\.kind) == [.longSilence])
        #expect(evidence(silentFrames: 48_000 * 10 - 1).findings.isEmpty)

        let mixed = evidence(decoded: 100_000, clippedRuns: 20, truePeak: 1.1, overs: 50, clippedBlocks: 20)
        #expect(mixed.findings.map(\.severity) == [.defect, .warning, .info])
        #expect(mixed.defectReason == "decoded duration is 7.9 seconds short")
        #expect(mixed.summary.hasPrefix("Truncated:"))
        #expect(evidence(clippedRuns: 20, clippedBlocks: 20).summary.hasPrefix("Clipping:"))
    }

    // MARK: - Clipping grading by programme time

    /// Programme-like test signal: a steady tonal bed under twenty percussive
    /// hits of varied strength, normalised so its sample peak is exactly 1,
    /// then scaled by `gainDB` and hard clipped at ±1 as an overdriven master
    /// would be. Mild gain clips only the loudest hits; heavy gain clips most.
    private func writeSwellingProgramme(to fileURL: URL, gainDB: Double, seconds: Int = 10) throws {
        let sampleRate = 44_100
        let count = sampleRate * seconds
        let hitSpacing = sampleRate / 2
        var values = [Double](repeating: 0, count: count)
        for frame in 0..<count {
            let time = Double(frame) / Double(sampleRate)
            let hit = frame / hitSpacing
            let sinceHit = Double(frame % hitSpacing) / Double(sampleRate)
            let strength = 0.45 + 0.55 * (Double(hit) * 0.618_034).truncatingRemainder(dividingBy: 1)
            values[frame] = 0.15 * sin(2 * Double.pi * 220 * time)
                + 0.1 * sin(2 * Double.pi * 1_320 * time + 1)
                + strength * exp(-sinceHit / 0.03) * sin(2 * Double.pi * 180 * sinceHit)
        }
        let peak = values.map(abs).max() ?? 1
        let gain = pow(10, gainDB / 20) / peak
        try writeSixteenBitStereo(to: fileURL, sampleRate: sampleRate, seconds: seconds) { frame in
            Float(max(-1, min(1, values[frame] * gain)))
        }
    }

    /// A look-ahead peak limiter: gain is set per 2.5 ms block from the peak
    /// of the five blocks around it and interpolated between block centres,
    /// so the gain moves smoothly and no sample exceeds `ceiling`.
    private func lookAheadLimit(_ input: [Double], ceiling: Double, blockLength: Int = 110) -> [Double] {
        let blockCount = (input.count + blockLength - 1) / blockLength
        let blockPeaks = (0..<blockCount).map { block in
            input[(block * blockLength)..<min(input.count, (block + 1) * blockLength)].map(abs).max() ?? 0
        }
        let gains = (0..<blockCount).map { block -> Double in
            let neighbourhood = max(0, block - 2)...min(blockCount - 1, block + 2)
            let peak = neighbourhood.map { blockPeaks[$0] }.max() ?? 0
            return peak > ceiling ? ceiling / peak : 1
        }
        return input.indices.map { index in
            let position = (Double(index) + 0.5) / Double(blockLength) - 0.5
            let lower = min(blockCount - 1, max(0, Int(position.rounded(.down))))
            let upper = min(blockCount - 1, lower + 1)
            let weight = min(1, max(0, position - Double(lower)))
            return input[index] * (gains[lower] * (1 - weight) + gains[upper] * weight)
        }
    }

    /// Deterministic broadband noise with a roughly Gaussian distribution.
    private func denseNoise(count: Int) -> [Double] {
        var samples = [Double](repeating: 0, count: count)
        var state: UInt64 = 0x2545_F491_4F6C_DD1D
        for index in samples.indices {
            var sum = 0.0
            for _ in 0..<4 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                sum += Double(state >> 11) / Double(1 << 53) * 2 - 1
            }
            samples[index] = sum
        }
        return samples
    }

    @Test func clippingRunsMarkEveryBlockTheyOverlap() {
        var accumulator = NativeTrueBitrateAnalyzer.ClippingAccumulator(channelCount: 2, blockFrames: 10)
        // Channel 0: a 35-sample run over frames 5...39, split across two
        // chunks, covers blocks 0–3. A 2-sample peak is not a run.
        var first = [Float](repeating: 0, count: 20)
        var second = [Float](repeating: 0, count: 40)
        for frame in 5..<20 { first[frame] = 1 }
        for frame in 0..<20 { second[frame] = 1 }
        second[30] = 1; second[31] = 1
        accumulator.add(first, channelIndex: 0, chunkStartFrame: 0)
        accumulator.add(second, channelIndex: 0, chunkStartFrame: 20)
        // Channel 1: a run in block 2, already counted, and one still open at
        // the end of the stream in block 5.
        var other = [Float](repeating: 0, count: 60)
        for frame in 22..<26 { other[frame] = 1 }
        for frame in 55..<60 { other[frame] = 1 }
        accumulator.add(other, channelIndex: 1, chunkStartFrame: 0)
        accumulator.finish(atFrame: 60)

        #expect(accumulator.runs == 3)
        #expect(accumulator.runSamples == 35 + 4 + 5)
        #expect(accumulator.longestRun == 35)
        #expect(accumulator.clippedBlockCount == 5)
        #expect(accumulator.totalBlocks == 6)

        // A single run on a long lossless file is named, not shown as 0.00%.
        var single = StreamIntegrityEvidence(
            declaredFrames: 48_000 * 600, decodedFrames: 48_000 * 600, sampleRate: 48_000, channelCount: 2,
            clippedSamples: 3, longestSilentFrames: 0, peakAmplitude: 1, readError: nil
        )
        single.clippedRuns = 1
        single.clippedBlocks = 1
        single.totalBlocks = 12_000
        let finding = single.findings.first { $0.kind == .clipping }
        #expect(finding?.severity == .info)
        #expect(finding?.summary == "1 clipping run")
    }

    private func clippingSeverity(_ evidence: StreamIntegrityEvidence) -> IntegrityFinding.Severity? {
        evidence.findings.first { $0.kind == .clipping }?.severity
    }

    @Test func clippingIsGradedByProgrammeTimeOnLosslessAndAAC() throws {
        let directory = try makeTemporaryDirectory("bit-check-clipping-grades")
        defer { try? FileManager.default.removeItem(at: directory) }

        struct Case { let name: String; let gainDB: Double }
        let cases = [Case(name: "limited", gainDB: -0.1), Case(name: "plus1", gainDB: 1), Case(name: "plus6", gainDB: 6)]
        var measured: [String: (wav: StreamIntegrityEvidence, aac: StreamIntegrityEvidence)] = [:]
        for item in cases {
            let wav = directory.appending(path: "\(item.name).wav")
            let aac = directory.appending(path: "\(item.name).m4a")
            try writeSwellingProgramme(to: wav, gainDB: item.gainDB)
            try convert(wav, to: aac, fileFormat: "m4af", dataFormat: "aac", bitrate: 256_000)
            let pair = (
                wav: NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: wav),
                aac: NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: aac)
            )
            #expect(pair.wav.codec == .lossless)
            #expect(pair.aac.codec == .aac)
            #expect(!pair.wav.isTechnicallyDefective && !pair.aac.isTechnicallyDefective)
            #expect(!pair.aac.peaksAreLowerBounds, "AAC decodes are not clamped")
            measured[item.name] = pair
        }
        func describe(_ evidence: StreamIntegrityEvidence) -> String {
            String(format: "runs=%lld time=%.4f findings=%@", evidence.clippedRuns,
                   evidence.clippedTimeFraction, evidence.findingKeys)
        }

        // A master limited to −0.1 dBFS never reaches full scale, and its AAC
        // decode overshoots too rarely to be reported.
        let limited = try #require(measured["limited"])
        #expect(limited.wav.clippedRuns == 0, "\(describe(limited.wav))")
        #expect(clippingSeverity(limited.wav) == nil)
        #expect(clippingSeverity(limited.aac) == nil, "\(describe(limited.aac))")

        // A dense master driven 9 dB into a −0.1 dBFS look-ahead limiter
        // never reaches full scale losslessly. Its AAC decode overshoots the
        // ceiling in brief peaks that never form a clipping run.
        let brickwallWAV = directory.appending(path: "brickwall.wav")
        let brickwallAAC = directory.appending(path: "brickwall.m4a")
        let dense = denseNoise(count: 44_100 * 10)
        let drive = pow(10, 9.0 / 20) / (dense.map(abs).max() ?? 1)
        let ceiling = pow(10, -0.1 / 20)
        let limiterOutput = lookAheadLimit(dense.map { $0 * drive }, ceiling: ceiling)
        #expect(limiterOutput.map(abs).max() ?? 0 <= ceiling + 1e-12)
        try writeSixteenBitStereo(to: brickwallWAV, sampleRate: 44_100, seconds: 10) { Float(limiterOutput[$0]) }
        try convert(brickwallWAV, to: brickwallAAC, fileFormat: "m4af", dataFormat: "aac", bitrate: 256_000)
        let brickwall = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: brickwallWAV)
        let brickwallDecoded = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: brickwallAAC)
        #expect(brickwall.clippedRuns == 0, "\(describe(brickwall))")
        #expect(clippingSeverity(brickwall) == nil)
        #expect(brickwallDecoded.peakAmplitude > Float(ceiling), "\(brickwallDecoded.peakAmplitude)")
        #expect(clippingSeverity(brickwallDecoded) == nil, "\(describe(brickwallDecoded))")

        // 1 dB into full scale clips only the loudest hits.
        let plus1 = try #require(measured["plus1"])
        #expect(clippingSeverity(plus1.wav) == .info, "\(describe(plus1.wav))")
        #expect(clippingSeverity(plus1.aac) != .warning, "\(describe(plus1.aac))")

        // 6 dB into full scale clips every hit.
        let plus6 = try #require(measured["plus6"])
        #expect(clippingSeverity(plus6.wav) == .warning, "\(describe(plus6.wav))")
        #expect(clippingSeverity(plus6.aac) == .warning, "\(describe(plus6.aac))")
        #expect(plus6.wav.clippedTimeFraction > plus1.wav.clippedTimeFraction)
    }

    @Test func mp3PeaksAboveTheDecoderClampAreLowerBounds() throws {
        guard let ffmpegURL = externalFFmpegURL() else { return }
        let directory = try makeTemporaryDirectory("bit-check-mp3-clamp")
        defer { try? FileManager.default.removeItem(at: directory) }
        let wav = directory.appending(path: "limited-noise.wav")
        let mp3 = directory.appending(path: "limited-noise.mp3")
        // Broadband noise peaking at −0.1 dBFS: the MP3 decode overshoots
        // full scale by a fraction of a decibel, as hot masters do.
        let samples = denseNoise(count: 44_100 * 10)
        let scale = pow(10, -0.1 / 20) / (samples.map(abs).max() ?? 1)
        try writeSixteenBitStereo(to: wav, sampleRate: 44_100, seconds: 10) { Float(samples[$0] * scale) }
        try convertWithFFmpeg(ffmpegURL: ffmpegURL, source: wav, destination: mp3,
                              codecArguments: ["-c:a", "libmp3lame", "-b:a", "192k"])

        let evidence = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: mp3)
        #expect(evidence.isMPEGAudio)
        #expect(evidence.codec == .mp3)
        // The system decoder clamps the overshoot at 32767/32768, so the
        // sample peak, true peak and overs are lower bounds.
        #expect(evidence.peakAmplitude >= StreamIntegrityEvidence.Thresholds.decoderClampLevel)
        #expect(evidence.peaksAreLowerBounds)
        #expect(evidence.truePeakText?.hasPrefix("≥ ") == true, "\(evidence.truePeakText ?? "nil")")
        #expect(!evidence.findings.contains { $0.kind == .interSamplePeaks })
        // Clamped overshoot on an unclipped master stays below the warning.
        #expect(clippingSeverity(evidence) != .warning, "time \(evidence.clippedTimeFraction)")

        // The same source losslessly is not a lower bound.
        let lossless = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: wav)
        #expect(!lossless.peaksAreLowerBounds)
        #expect(lossless.truePeakText?.hasPrefix("≥") == false)

        let frames = try #require(evidence.mpegFrames)
        #expect(frames.resyncs.isEmpty)
        #expect(frames.headerTag == "Info" || frames.headerTag == "Xing")
        #expect(frames.missingFrames == 0)
        #expect(!evidence.isTechnicallyDefective)
    }

    // MARK: - MPEG frame walker

    /// Synthetic Layer III frames with silent (zero) bodies. The default is
    /// MPEG-1, 44.1 kHz, 128 kbit/s, stereo, no CRC: 417-byte frames of 1,152
    /// samples. `mpeg2Mono` gives MPEG-2, 22.05 kHz, 64 kbit/s, mono:
    /// 208-byte frames of 576 samples.
    private func syntheticMP3Frames(
        _ count: Int,
        infoFrameCount: Int? = nil,
        vbriFrameCount: Int? = nil,
        crc: Bool = false,
        mpeg2Mono: Bool = false
    ) -> [UInt8] {
        let frameLength = mpeg2Mono ? 208 : 417
        var frame = [UInt8](repeating: 0, count: frameLength)
        frame[0] = 0xFF
        frame[1] = (mpeg2Mono ? 0xF3 : 0xFB) & (crc ? 0xFE : 0xFF)
        frame[2] = mpeg2Mono ? 0x80 : 0x90
        frame[3] = mpeg2Mono ? 0xC0 : 0x00
        func bigEndian(_ value: Int) -> [UInt8] {
            [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: UInt32(value) >> $0) }
        }
        var bytes: [UInt8] = []
        if let infoFrameCount {
            var info = frame
            // The tag follows the side information (32 bytes for MPEG-1
            // stereo, 9 for MPEG-2 mono); encoders do not count the CRC.
            let tag = 4 + (mpeg2Mono ? 9 : 32)
            info.replaceSubrange(tag..<(tag + 4), with: Array("Info".utf8))
            info.replaceSubrange((tag + 4)..<(tag + 8), with: [0, 0, 0, 1])
            info.replaceSubrange((tag + 8)..<(tag + 12), with: bigEndian(infoFrameCount))
            bytes += info
        }
        if let vbriFrameCount {
            var vbri = frame
            vbri.replaceSubrange(36..<40, with: Array("VBRI".utf8))
            vbri.replaceSubrange(50..<54, with: bigEndian(vbriFrameCount))
            bytes += vbri
        }
        for _ in 0..<count { bytes += frame }
        return bytes
    }

    private func walk(_ bytes: [UInt8]) -> MPEGFrameIntegrity? {
        bytes.withUnsafeBytes { NativeTrueBitrateAnalyzer.inspectMPEGFrames(bytes: $0) }
    }

    private func mpegEvidence(_ frames: MPEGFrameIntegrity) -> StreamIntegrityEvidence {
        StreamIntegrityEvidence(
            declaredFrames: frames.samplesFound, decodedFrames: frames.samplesFound, sampleRate: 44_100,
            channelCount: 2, clippedSamples: 0, longestSilentFrames: 0, peakAmplitude: 0.5, readError: nil,
            truePeakAmplitude: 0.5, codec: .mp3, isMPEGAudio: true, mpegFrames: frames
        )
    }

    @Test func lowPassIsReadFromLAMETagsOnly() throws {
        let directory = try makeTemporaryDirectory("bit-check-encoder-tag")
        defer { try? FileManager.default.removeItem(at: directory) }
        func encoder(_ text: [UInt8]) throws -> MPEGEncoderTag? {
            var bytes = syntheticMP3Frames(50, infoFrameCount: 50)
            // Frame header, side information, tag, flags and the frame count.
            bytes.replaceSubrange(48..<(48 + text.count), with: text)
            let file = directory.appending(path: "\(UUID().uuidString).mp3")
            try Data(bytes).write(to: file)
            return NativeTrueBitrateAnalyzer.inspect(file: file).stream.encoder
        }
        #expect(try encoder(Array("LAME3.100".utf8) + [0, 205]) == MPEGEncoderTag(name: "LAME3.100", lowpassHz: 20_500))
        #expect(try encoder(Array("LAME3.100".utf8) + [0, 0]) == MPEGEncoderTag(name: "LAME3.100", lowpassHz: nil))
        #expect(try encoder(Array("Lavf55.19.104".utf8)) == MPEGEncoderTag(name: "Lavf55.19", lowpassHz: nil))
        #expect(try encoder([]) == nil)
    }

    @Test func mpegWalkerCountsCleanFramesAndIgnoresTags() throws {
        let clean = try #require(walk(syntheticMP3Frames(100, infoFrameCount: 100)))
        #expect(clean.sampleRate == 44_100)
        #expect(clean.samplesPerFrame == 1_152)
        #expect(clean.framesFound == 100)
        #expect(clean.headerTag == "Info")
        #expect(clean.headerFrameCount == 100)
        #expect(clean.missingFrames == 0)
        #expect(clean.resyncs.isEmpty)
        #expect(clean.leadingJunkBytes == 0)
        #expect(mpegEvidence(clean).findings.isEmpty)

        // ID3v2 in front, ID3v1, APEv2 and Lyrics3v2 behind: none of them is audio.
        var id3v2: [UInt8] = Array("ID3".utf8) + [4, 0, 0, 0, 0, 1, 0]  // 128-byte body
        id3v2 += [UInt8](repeating: 0x41, count: 128)
        let lyrics = Array("LYRICSBEGIN".utf8) + Array("IND00003110".utf8)
        let lyricsTag = lyrics + Array(String(format: "%06d", lyrics.count).utf8) + Array("LYRICS200".utf8)
        var ape = [UInt8](repeating: 0x42, count: 40) + Array("APETAGEX".utf8)
        ape += [0xD0, 0x07, 0, 0]          // version 2000
        ape += [72, 0, 0, 0]               // items plus footer
        ape += [0, 0, 0, 0, 0, 0, 0, 0]    // item count, flags (no header)
        ape += [UInt8](repeating: 0, count: 8)
        let id3v1 = Array("TAG".utf8) + [UInt8](repeating: 0x20, count: 125)
        let tagged = try #require(walk(id3v2 + syntheticMP3Frames(100, infoFrameCount: 100) + lyricsTag + ape + id3v1))
        #expect(tagged.framesFound == 100, "frames \(tagged.framesFound)")
        #expect(tagged.resyncs.isEmpty)
        #expect(tagged.leadingJunkBytes == 0)
        #expect(tagged.missingFrames == 0)

        // Leading junk before the first chained header is not a resync.
        let leading = try #require(walk([UInt8](repeating: 0x11, count: 300) + syntheticMP3Frames(50)))
        #expect(leading.leadingJunkBytes == 300)
        #expect(leading.framesFound == 50)
        #expect(leading.resyncs.isEmpty)
        #expect(leading.headerFrameCount == nil)

        #expect(walk([UInt8](repeating: 0, count: 4_096)) == nil)
    }

    @Test func mpegWalkerFindsInsertedJunkAsOneResync() throws {
        var bytes = syntheticMP3Frames(100, infoFrameCount: 100)
        let insertAt = 417 * 51
        bytes.insert(contentsOf: [UInt8](repeating: 0x55, count: 1_000), at: insertAt)
        let frames = try #require(walk(bytes))
        #expect(frames.resyncs.count == 1)
        let resync = try #require(frames.resyncs.first)
        // The frame before the damage is intact and still counts.
        #expect(resync.byteOffset == insertAt)
        #expect(resync.skippedBytes == 1_000)
        #expect(frames.framesFound == 100)
        #expect(frames.missingFrames == 0)

        let evidence = mpegEvidence(frames)
        #expect(evidence.findings.map(\.kind) == [.frameSyncLoss])
        #expect(evidence.findings.first?.severity == .warning)
        #expect(!evidence.isTechnicallyDefective)
    }

    @Test func mpegWalkerSkipsTagsBetweenJoinedFiles() throws {
        let id3v2: [UInt8] = Array("ID3".utf8) + [3, 0, 0, 0, 0, 0, 64] + [UInt8](repeating: 0x41, count: 64)
        let id3v1 = Array("TAG".utf8) + [UInt8](repeating: 0x20, count: 125)
        var apev2 = Array("APETAGEX".utf8) + [0xD0, 0x07, 0, 0] + [40, 0, 0, 0]
        apev2 += [0, 0, 0, 0, 0, 0, 0, 0xA0] + [UInt8](repeating: 0, count: 8)
        apev2 += [UInt8](repeating: 0x42, count: 8)  // items, then the footer
        apev2 += Array("APETAGEX".utf8) + [0xD0, 0x07, 0, 0] + [40, 0, 0, 0]
        apev2 += [0, 0, 0, 0, 0, 0, 0, 0x80] + [UInt8](repeating: 0, count: 8)
        // `cat a.mp3 b.mp3 c.mp3`, each file carrying its own tags.
        let joined = id3v2 + syntheticMP3Frames(40) + id3v1 + id3v2 + syntheticMP3Frames(40)
            + apev2 + syntheticMP3Frames(40)
        let frames = try #require(walk(joined))
        #expect(frames.framesFound == 120)
        #expect(frames.midStreamTags == 3)
        #expect(frames.resyncs.isEmpty, "\(frames.resyncs)")
    }

    @Test func mpegWalkerReadsCRCVBRIAndMPEG2Headers() throws {
        // CRC-protected: the Info tag still sits right after the side information.
        let crc = try #require(walk(syntheticMP3Frames(100, infoFrameCount: 100, crc: true)))
        #expect(crc.headerTag == "Info")
        #expect(crc.headerFrameCount == 100)
        #expect(crc.framesFound == 100)
        let crcShort = try #require(walk(syntheticMP3Frames(100, infoFrameCount: 200, crc: true)))
        #expect(mpegEvidence(crcShort).findings.map(\.kind) == [.frameCountShortfall])

        // A VBRI count includes the VBRI frame itself.
        let vbri = try #require(walk(syntheticMP3Frames(100, vbriFrameCount: 101)))
        #expect(vbri.headerTag == "VBRI")
        #expect(vbri.headerFrameCount == 100)
        #expect(vbri.missingFrames == 0)

        // MPEG-2 mono: 576 samples a frame, Info tag 9 bytes of side information in.
        let mpeg2 = try #require(walk(syntheticMP3Frames(100, infoFrameCount: 100, mpeg2Mono: true)))
        #expect(mpeg2.sampleRate == 22_050)
        #expect(mpeg2.samplesPerFrame == 576)
        #expect(mpeg2.framesFound == 100)
        #expect(mpeg2.headerFrameCount == 100)
        let mpeg2Short = try #require(walk(syntheticMP3Frames(100, infoFrameCount: 160, mpeg2Mono: true)))
        #expect(abs(mpeg2Short.missingSeconds - 60 * 576 / 22_050.0) < 1e-9)

        // A lone valid-looking header after leading junk, running past the
        // end, is not a stream.
        let lone: [UInt8] = [UInt8](repeating: 0x11, count: 100) + [0xFF, 0xFB, 0x90, 0x00] + [UInt8](repeating: 0, count: 50)
        #expect(walk(lone) == nil)
    }

    // MARK: - Explicit result model

    @Test func sourceLabelsComeFromTypedEstimates() {
        func lossy(_ kbps: Int, _ codec: SourceCodec, _ basis: SourceCodecBasis, _ tier: SourceTierBasis) -> String {
            SourceEstimate.lossy(LossySource(kbps: kbps, codec: codec, codecBasis: basis, tierBasis: tier, evidenceHz: nil)).label
        }
        #expect(SourceEstimate.lossless.label == "lossless")
        #expect(SourceEstimate.unknown.label == "unknown")
        #expect(lossy(128, .unknown, .none, .cutoff(ladder: .mp3Reference)) == "128 kbps")
        #expect(lossy(96, .opus, .stream, .opusIntensityStereo) == "96 kbps")
        #expect(lossy(96, .opus, .signal, .opusIntensityStereo) == "96 kbps Opus")
        #expect(lossy(48, .heAAC, .signal, .sbrCrossover) == "48 kbps HE-AAC")
        #expect(lossy(48, .heAACv1, .stream, .sbrCrossover) == "48 kbps HE-AAC v1")
        #expect(lossy(32, .heAACv2, .stream, .sbrCrossover) == "32 kbps HE-AAC v2")

        // A lossless container's tier names no codec: only bandwidth backs it.
        let transcoded = CodecProfile.lossless.classifyContinuous(cutoffHz: 16_700, sampleRate: 44_100)
        let source = transcoded.source.lossySource
        #expect(source?.kbps == 128)
        #expect(source?.codec == .unknown)
        #expect(source?.codecBasis == SourceCodecBasis.none)
        #expect(source?.tierBasis == .cutoff(ladder: .mp3Reference))
        #expect(source?.evidenceHz == 16_700)
        let aac = CodecProfile.aac.classifyContinuous(cutoffHz: 16_700, sampleRate: 44_100).source.lossySource
        #expect(aac?.codec == .aac)
        #expect(aac?.codecBasis == .stream)
        #expect(aac?.tierBasis == .cutoff(ladder: .aac))
        #expect(CodecProfile.mp3.classifyContinuous(cutoffHz: .nan, sampleRate: 44_100).source == .unknown)

        // A profile taken from the file extension names no codec.
        let fromExtension = CodecProfile.mp3.classifyContinuous(cutoffHz: 16_700, sampleRate: 44_100).source
        var layerTwo = StreamProperties()
        layerTwo.codec = .other(formatID: kAudioFormatMPEGLayer2)
        let unattributed = NativeTrueBitrateAnalyzer.attributingStreamCodecOnlyWhenDeclared(fromExtension, stream: layerTwo)
        #expect(unattributed.lossySource?.codec == .unknown)
        #expect(unattributed.lossySource?.codecBasis == SourceCodecBasis.none)
        #expect(unattributed.label == fromExtension.label)
        var layerThree = StreamProperties()
        layerThree.codec = .mp3
        #expect(NativeTrueBitrateAnalyzer.attributingStreamCodecOnlyWhenDeclared(fromExtension, stream: layerThree) == fromExtension)
    }

    @Test func explicitCSVColumnsMatchTheirHeader() {
        #expect(ExplicitResultCSV.fields(stream: nil, source: nil).count == ExplicitResultCSV.header.count)
        #expect(ExplicitResultCSV.fields(stream: nil, source: nil).allSatisfy { $0.isEmpty })
        var stream = StreamProperties()
        stream.containerTypeID = kAudioFileWAVEType
        stream.codec = .linearPCM
        stream.sampleRateHz = 44_100
        stream.channelCount = 2
        stream.bitDepth = DeclaredBitDepth(bits: 16, isFloat: false)
        stream.declaredFrames = 441_000
        stream.audioDataByteCount = 1_764_000
        stream.rateControl = .pcm
        let fields = ExplicitResultCSV.fields(stream: stream, source: .lossless)
        let row = Dictionary(uniqueKeysWithValues: zip(ExplicitResultCSV.header, fields))
        #expect(row["container_format"] == "WAVE")
        #expect(row["stream_codec"] == "pcm")
        #expect(row["duration_seconds"] == "10.000000")
        #expect(row["average_kbps"] == "1411.200")
        #expect(row["pcm_kbps"] == "1411.200")
        #expect(row["source_kind"] == "lossless")
        #expect(row["source_kbps"] == "")
    }

    @Test func decoderConfigBitratesAreReadFromTheDescriptor() {
        func cookie(average: UInt32, maximum: UInt32, versionPrefix: Bool) -> [UInt8] {
            func bigEndian(_ value: UInt32) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) } }
            let specific: [UInt8] = [0x05, 0x02, 0x12, 0x10]
            let config: [UInt8] = [0x40, 0x15, 0x00, 0x18, 0x00] + bigEndian(maximum) + bigEndian(average) + specific
            let decoder: [UInt8] = [0x04, 0x80, 0x80, 0x80, UInt8(config.count)] + config
            let sl: [UInt8] = [0x06, 0x01, 0x02]
            let body: [UInt8] = [0x00, 0x00, 0x00] + decoder + sl
            let es: [UInt8] = [0x03, UInt8(body.count)] + body
            return (versionPrefix ? [0, 0, 0, 0] : []) + es
        }
        let constant = NativeTrueBitrateAnalyzer.mpeg4DecoderConfigBitrates(
            cookie: cookie(average: 128_000, maximum: 140_000, versionPrefix: false)
        )
        #expect(constant?.average == 128_000)
        #expect(constant?.maximum == 140_000)
        let variable = NativeTrueBitrateAnalyzer.mpeg4DecoderConfigBitrates(
            cookie: cookie(average: 0, maximum: 256_000, versionPrefix: true)
        )
        #expect(variable?.average == 0)
        #expect(variable?.maximum == 256_000)
        // Truncated or unrelated bytes give no claim.
        let truncated = Array(cookie(average: 128_000, maximum: 140_000, versionPrefix: false).prefix(12))
        #expect(NativeTrueBitrateAnalyzer.mpeg4DecoderConfigBitrates(cookie: truncated) == nil)
        #expect(NativeTrueBitrateAnalyzer.mpeg4DecoderConfigBitrates(cookie: [0x12, 0x10]) == nil)
    }

    @Test func mpegStreamDeclarationReadsTheHeaderFrame() {
        func declaration(_ bytes: [UInt8]) -> NativeTrueBitrateAnalyzer.MPEGStreamDeclaration? {
            bytes.withUnsafeBytes { NativeTrueBitrateAnalyzer.mpegStreamDeclaration(bytes: $0) }
        }
        let info = declaration(syntheticMP3Frames(10, infoFrameCount: 10))
        #expect(info?.headerTag == "Info")
        #expect(info?.firstAudioFrameKbps == 128)
        let vbri = declaration(syntheticMP3Frames(10, vbriFrameCount: 11))
        #expect(vbri?.headerTag == "VBRI")
        let untagged = declaration([0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, 2, 0, 0] + syntheticMP3Frames(10))
        #expect(untagged?.headerTag == nil)
        #expect(untagged?.firstAudioFrameKbps == 128)
        #expect(declaration([UInt8](repeating: 0, count: 2_000)) == nil)
    }

    @Test func streamPropertiesDescribeNativeFormats() throws {
        let directory = try makeTemporaryDirectory("bit-check-stream-properties")
        defer { try? FileManager.default.removeItem(at: directory) }
        let wav = directory.appending(path: "source.wav")
        try writeSixteenBitStereo(to: wav, sampleRate: 44_100, seconds: 4) { frame in
            0.3 * Float(sin(2 * Double.pi * 997 * Double(frame) / 44_100))
        }
        let wav24 = directory.appending(path: "source24.wav")
        let alac = directory.appending(path: "source.m4a")
        let flac = directory.appending(path: "source.flac")
        let aacConstant = directory.appending(path: "cbr.m4a")
        let aacVariable = directory.appending(path: "vbr.m4a")
        let heAAC = directory.appending(path: "he.m4a")
        try convert(wav, to: wav24, fileFormat: "WAVE", dataFormat: "LEI24")
        try convert(wav, to: alac, fileFormat: "m4af", dataFormat: "alac")
        try convert(wav, to: flac, fileFormat: "flac", dataFormat: "flac")
        try convert(wav, to: aacConstant, fileFormat: "m4af", dataFormat: "aac", bitrate: 128_000, strategy: 0)
        try convert(wav, to: aacVariable, fileFormat: "m4af", dataFormat: "aac", bitrate: 128_000, strategy: 3)
        try convert(wav, to: heAAC, fileFormat: "m4af", dataFormat: "aach", bitrate: 48_000, strategy: nil)

        let pcm = NativeTrueBitrateAnalyzer.inspect(file: wav).stream
        #expect(pcm.containerKey == "WAVE")
        #expect(pcm.codec == .linearPCM)
        #expect(pcm.sampleRateHz == 44_100)
        #expect(pcm.channelCount == 2)
        #expect(pcm.bitDepth == DeclaredBitDepth(bits: 16, isFloat: false))
        #expect(pcm.declaredFrames == 176_400)
        #expect(pcm.rateControl == .pcm)
        #expect(pcm.pcmDataRateBps == 1_411_200)
        #expect(pcm.systemBitrateBps == 1_411_200)
        #expect(abs((pcm.averageBitrateBps ?? 0) - 1_411_200) < 1)
        #expect(pcm.claimedBitrateBps == nil)

        #expect(NativeTrueBitrateAnalyzer.inspect(file: wav24).stream.bitDepth?.bits == 24)
        for (url, codec, container) in [(alac, StreamCodec.appleLossless, "m4af"), (flac, .flac, "flac")] {
            let stream = NativeTrueBitrateAnalyzer.inspect(file: url).stream
            #expect(stream.codec == codec)
            #expect(stream.containerKey == container)
            #expect(stream.bitDepth?.bits == 16)
            #expect(stream.rateControl == .lossless)
            #expect(stream.pcmDataRateBps == 1_411_200)
            let average = try #require(stream.averageBitrateBps)
            #expect(average > 0 && average < 1_411_200)
        }

        let constant = NativeTrueBitrateAnalyzer.inspect(file: aacConstant).stream
        #expect(constant.codec == .aacLC)
        #expect(constant.bitDepth == nil)
        #expect(constant.pcmDataRateBps == nil)
        #expect(constant.claimedBitrateBps == 128_000)
        #expect(constant.claimedBitrateSource == .mpeg4DecoderConfig)
        #expect(constant.rateControl == .constantOrAverage)
        let variable = NativeTrueBitrateAnalyzer.inspect(file: aacVariable).stream
        #expect(variable.claimedBitrateBps == nil)
        #expect(variable.rateControl == .variable)

        // HE-AAC reports its output rate, not the half-rate core.
        let highEfficiency = NativeTrueBitrateAnalyzer.inspect(file: heAAC).stream
        #expect(highEfficiency.codec == .heAACv1)
        #expect(highEfficiency.sampleRateHz == 44_100)
        #expect(highEfficiency.channelCount == 2)
        let duration = try #require(highEfficiency.durationSeconds)
        #expect(abs(duration - 4) < 0.1)

        // The analysed result carries the same properties, and its label is
        // the typed estimate's.
        let result = NativeTrueBitrateAnalyzer.analyze(file: aacConstant)
        #expect(result.stream == constant)
        let source = try #require(result.source)
        #expect(source.label == result.actualBitrate)
        #expect(result.bandwidth?.fusedCutoffHz == result.cutoffHz)
    }

    @Test func filesAudioFileServicesCannotOpenHaveNoStream() throws {
        let directory = try makeTemporaryDirectory("bit-check-stream-unreadable")
        defer { try? FileManager.default.removeItem(at: directory) }
        let junk = directory.appending(path: "junk.wav")
        try Data(repeating: 0x5A, count: 4_096).write(to: junk)
        #expect(NativeTrueBitrateAnalyzer.inspect(file: junk).stream == .unknown)
        let result = NativeTrueBitrateAnalyzer.analyze(file: junk)
        #expect(result.stream == nil)
        #expect(result.source == nil)
        #expect(result.reportedBitrate == "N/A")
    }

    @Test func encodedMP3sDeclareTheirRateControl() throws {
        guard let ffmpegURL = externalFFmpegURL() else { return }
        let directory = try makeTemporaryDirectory("bit-check-mp3-declaration")
        defer { try? FileManager.default.removeItem(at: directory) }
        let wav = directory.appending(path: "source.wav")
        let vbr = directory.appending(path: "vbr.mp3")
        let cbr = directory.appending(path: "cbr.mp3")
        try writeBroadbandSource(to: wav, durationSeconds: 4)
        try convertWithFFmpeg(ffmpegURL: ffmpegURL, source: wav, destination: vbr,
                              codecArguments: ["-c:a", "libmp3lame", "-q:a", "2"])
        try convertWithFFmpeg(ffmpegURL: ffmpegURL, source: wav, destination: cbr,
                              codecArguments: ["-c:a", "libmp3lame", "-b:a", "192k"])
        let constant = NativeTrueBitrateAnalyzer.inspect(file: cbr).stream
        #expect(constant.codec == .mp3)
        #expect(constant.rateControl == .constant)
        #expect(constant.claimedBitrateBps == 192_000)
        #expect(constant.claimedBitrateSource == .mpegInfoTaggedStream)
        #expect(constant.encoder?.name.hasPrefix("L") == true)
        let variable = NativeTrueBitrateAnalyzer.inspect(file: vbr).stream
        #expect(variable.rateControl == .variable)
        #expect(variable.claimedBitrateBps == nil)
    }

    @Test func mpegWalkerComparesFramesWithTheInfoCount() throws {
        // 100 of 200 declared frames: 2.6 s missing is a defect.
        let truncated = try #require(walk(syntheticMP3Frames(100, infoFrameCount: 200)))
        #expect(truncated.missingFrames == 100)
        let truncatedEvidence = mpegEvidence(truncated)
        #expect(truncatedEvidence.findings.map(\.kind) == [.frameCountShortfall])
        #expect(truncatedEvidence.findings.first?.severity == .defect)
        #expect(truncatedEvidence.isTechnicallyDefective)

        // 100 of 120: 0.52 s missing is a warning.
        let short = try #require(walk(syntheticMP3Frames(100, infoFrameCount: 120)))
        #expect(short.missingFrames == 20)
        let shortEvidence = mpegEvidence(short)
        #expect(shortEvidence.findings.map(\.kind) == [.frameCountShortfall])
        #expect(shortEvidence.findings.first?.severity == .warning)

        // One frame of disagreement is tolerated.
        let offByOne = try #require(walk(syntheticMP3Frames(100, infoFrameCount: 101)))
        #expect(mpegEvidence(offByOne).findings.isEmpty)
        // More frames than declared is not damage.
        let extra = try #require(walk(syntheticMP3Frames(100, infoFrameCount: 90)))
        #expect(mpegEvidence(extra).findings.isEmpty)
    }

    @Test func damagedEncodedMP3sAreFoundByTheFrameWalker() throws {
        guard let ffmpegURL = externalFFmpegURL() else { return }
        let directory = try makeTemporaryDirectory("bit-check-mp3-damage")
        defer { try? FileManager.default.removeItem(at: directory) }
        let wav = directory.appending(path: "source.wav")
        let vbr = directory.appending(path: "vbr.mp3")
        let cbr = directory.appending(path: "cbr.mp3")
        try writeBroadbandSource(to: wav, durationSeconds: 8)
        try convertWithFFmpeg(ffmpegURL: ffmpegURL, source: wav, destination: vbr,
                              codecArguments: ["-c:a", "libmp3lame", "-q:a", "2"])
        try convertWithFFmpeg(ffmpegURL: ffmpegURL, source: wav, destination: cbr,
                              codecArguments: ["-c:a", "libmp3lame", "-b:a", "128k"])

        // A VBR file cut to 60% keeps a Xing count for the whole stream.
        let truncated = directory.appending(path: "truncated.mp3")
        try truncate(vbr, to: truncated, keeping: 0.6)
        let truncatedEvidence = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: truncated)
        let truncatedFrames = try #require(truncatedEvidence.mpegFrames)
        #expect(truncatedFrames.headerTag == "Xing")
        #expect(truncatedFrames.missingSeconds > 2, "missing \(truncatedFrames.missingSeconds) s")
        #expect(truncatedEvidence.findings.contains { $0.kind == .frameCountShortfall && $0.severity == .defect },
                "\(truncatedEvidence.findingKeys)")
        try expectDefectiveResult(for: truncated)

        // Bytes inserted mid-stream are concealed by the decoder but break the frame chain.
        var bytes = try Data(contentsOf: cbr)
        bytes.insert(contentsOf: Data(repeating: 0x55, count: 1_000), at: bytes.count / 2)
        let spliced = directory.appending(path: "spliced.mp3")
        try bytes.write(to: spliced)
        let splicedEvidence = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: spliced)
        let splicedFrames = try #require(splicedEvidence.mpegFrames)
        #expect(splicedFrames.resyncs.count == 1)
        #expect(splicedEvidence.findings.contains { $0.kind == .frameSyncLoss && $0.severity == .warning },
                "\(splicedEvidence.findingKeys)")
        #expect(!splicedEvidence.isTechnicallyDefective, "\(splicedEvidence.findingKeys)")

        // The intact encodes have neither finding.
        for intact in [vbr, cbr] {
            let evidence = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: intact)
            #expect(!evidence.findings.contains { [.frameSyncLoss, .frameCountShortfall].contains($0.kind) },
                    "\(intact.lastPathComponent): \(evidence.findingKeys)")
        }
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
            // The AAC block grid survives the lossless copy.
            #expect(result.encodeTrace?.earlierCodec(in: .appleLossless) == .aac)
        }
    }

    /// FFmpeg gives a direct MP3-to-FLAC transcode a tiny fixed block size,
    /// which the system decoder refuses unless the header is corrected.
    @Test func directMP3ToFLACTranscodeIsAnalysed() throws {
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
        #expect(result.success, "\(result.analysisStatus)")
        #expect(result.verdict == .likelyTranscoded(estimatedSource: result.actualBitrate), "\(describe(result))")
        #expect(result.encodeTrace?.coded?.codec == .mp3)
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
                == .bandLimited(estimatedSource: "128 kbps")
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

    private func inspectionResult(
        verdict: AnalysisVerdict?,
        source: SourceEstimate? = nil,
        technicalEvidence: StreamIntegrityEvidence? = nil,
        stream: StreamProperties? = nil,
        bandwidth: DetectedBandwidth? = nil
    ) -> RunResult {
        RunResult(
            success: verdict != nil,
            actualBitrate: source?.label ?? "N/A",
            frequency: "N/A",
            confidence: "72%",
            analysisStatus: verdict?.label ?? "Audio too short",
            reportedBitrate: "N/A",
            bitrateMode: "Unknown",
            features: nil,
            cutoffHz: nil,
            verdict: verdict,
            technicalEvidence: technicalEvidence,
            stream: stream,
            source: source,
            bandwidth: bandwidth
        )
    }

    @Test func inspectionDescribesATranscodeWithoutNamingItsCodec() {
        let source = SourceEstimate.lossy(LossySource(
            kbps: 128, codec: .unknown, codecBasis: .none,
            tierBasis: .cutoff(ladder: .mp3Reference), evidenceHz: 16_000
        ))
        let inspection = ResultInspection(
            state: .done,
            status: "ignored once a verdict exists",
            stream: nil,
            analysis: inspectionResult(
                verdict: .likelyTranscoded(estimatedSource: "128 kbps"),
                source: source,
                bandwidth: DetectedBandwidth(
                    fusedCutoffHz: 16_000, nyquistHz: 22_050, losslessEdgeHz: 16_100, codecLowpassHz: 16_100,
                    sbrCrossoverHz: nil, opusIntensityStartHz: nil, transientUpperEdgeHz: nil
                )
            )
        )
        #expect(inspection.headline == "Likely transcoded")
        #expect(inspection.tone == .negative)
        #expect(inspection.source.map(\.value) == [
            "128 kbps", "Not identified", "Cutoff, MP3 scale", "16.0 kHz", "72 / 100"
        ])
        // The low-pass estimate equals the band edge, so no shelf is claimed.
        #expect(inspection.bandwidth.map(\.label) == ["Cutoff", "Highest possible", "Band edge"])
        #expect(inspection.findings.isEmpty)
        #expect(inspection.integrityStatus?.hasPrefix("Not checked.") == true)
    }

    @Test func inspectionListsIntegrityFindingsAndClampedPeaks() {
        func evidence(
            clippedBlocks: Int64,
            cancelled: Bool = false,
            framesWalked: Bool = true
        ) -> StreamIntegrityEvidence {
            StreamIntegrityEvidence(
                declaredFrames: 441_000, decodedFrames: 441_000, sampleRate: 44_100, channelCount: 2,
                clippedSamples: 900, longestSilentFrames: 0, peakAmplitude: 1, readError: nil,
                cancelled: cancelled, clippedRuns: clippedBlocks, truePeakAmplitude: 1,
                codec: .mp3, isMPEGAudio: true, clippedBlocks: clippedBlocks, totalBlocks: 200,
                mpegFrames: framesWalked ? intactMPEGFrames : nil
            )
        }
        func inspect(_ evidence: StreamIntegrityEvidence) -> ResultInspection {
            ResultInspection(
                state: .done, status: "", stream: nil,
                analysis: inspectionResult(verdict: .lossyAsExpected(estimatedSource: nil), technicalEvidence: evidence)
            )
        }

        let clipped = inspect(evidence(clippedBlocks: 20))
        #expect(clipped.findings.map(\.kind) == [.clipping])
        #expect(clipped.integrityStatus == nil)
        #expect(clipped.levels.map(\.value) == ["≥ 0.0 dBFS", "≥ +0.0 dBTP", "10.00%", "0.0 s"])

        let clean = inspect(evidence(clippedBlocks: 0))
        #expect(clean.findings.isEmpty)
        #expect(clean.integrityStatus == "No issues found in the full stream.")

        // Partial evidence from a cancelled pass must not read as a clean file.
        let cancelled = inspect(evidence(clippedBlocks: 0, cancelled: true))
        #expect(cancelled.integrityStatus == "The full-stream check was cancelled.")
        #expect(cancelled.levels.isEmpty)

        // Nor may an MP3 whose frame check could not run.
        let unwalked = inspect(evidence(clippedBlocks: 0, framesWalked: false))
        #expect(unwalked.integrityStatus?.hasPrefix("Not fully checked.") == true)
    }

    private var intactMPEGFrames: MPEGFrameIntegrity {
        MPEGFrameIntegrity(
            sampleRate: 44_100, samplesPerFrame: 1_152, framesFound: 383, samplesFound: 441_216,
            headerTag: "Info", headerFrameCount: 383, leadingJunkBytes: 0, midStreamTags: 0, resyncs: []
        )
    }

    @Test func outcomesFollowTheTypedVerdictAndRunState() {
        func outcome(_ verdict: AnalysisVerdict) -> ResultOutcome {
            ResultOutcome(state: .done, analysis: inspectionResult(verdict: verdict))
        }
        #expect(outcome(.likelyAuthentic) == .noLossyTrace)
        #expect(outcome(.likelyTranscoded(estimatedSource: "128 kbps")) == .transcoded)
        #expect(outcome(.bandLimited(estimatedSource: "128 kbps")) == .bandLimited)
        #expect(outcome(.lossyAsExpected(estimatedSource: "320 kbps")) == .lossyAsExpected)
        #expect(outcome(.technicallyDefective(reason: "truncated")) == .defective)
        #expect(outcome(.inconclusive(reason: "Any reason")) == .inconclusive)

        #expect(ResultOutcome(state: .pending, analysis: nil) == .notAnalysed)
        #expect(ResultOutcome(state: .waiting, analysis: nil) == .waiting)
        #expect(ResultOutcome(state: .running, analysis: nil) == .analysing)
        #expect(ResultOutcome(state: .cancelled, analysis: nil) == .cancelled)
        #expect(ResultOutcome(state: .failed, analysis: inspectionResult(verdict: nil)) == .notEstimated)

        // A failed analysis takes its reason from the full-stream pass. An
        // unreadable stream may be valid, so it is not called defective.
        func failed(openFailed: Bool) -> ResultOutcome {
            ResultOutcome(state: .failed, analysis: inspectionResult(
                verdict: nil,
                technicalEvidence: StreamIntegrityEvidence(
                    declaredFrames: 44_100, decodedFrames: openFailed ? 0 : 22_050, sampleRate: 44_100,
                    channelCount: 2, clippedSamples: 0, longestSilentFrames: 0, peakAmplitude: 0.5,
                    readError: "broken", openFailed: openFailed
                )
            ))
        }
        #expect(failed(openFailed: true) == .undecodable)
        #expect(failed(openFailed: false) == .defective)

        // Every state reads without colour.
        #expect(Set(ResultOutcome.allCases.map(\.label)).count == ResultOutcome.allCases.count)
        #expect(ResultOutcome.allCases.allSatisfy { !$0.symbolName.isEmpty })
        // A genuine lossless file must never look like a problem.
        #expect(ResultOutcome.noLossyTrace.tone == .positive)
        // Nor may bandwidth alone read as firmly as a codec trace.
        #expect(ResultOutcome.transcoded.tone == .negative && ResultOutcome.bandLimited.tone == .caution)
        #expect(ResultOutcome.lossyAsExpected.tone == .neutral)
    }

    @Test func shortVerdictsLeaveTheExportedWordingUnchanged() {
        #expect(AnalysisVerdict.likelyAuthentic.label == "Lossless or high-bitrate lossy")
        #expect(
            AnalysisVerdict.likelyTranscoded(estimatedSource: "128 kbps").label
                == "Fake lossless — upconverted from ~128 kbps"
        )
        #expect(AnalysisVerdict.bandLimited(estimatedSource: "128 kbps").label == "Bandwidth looks lossy (~128 kbps)")
        #expect(AnalysisVerdict.bandLimited(estimatedSource: "unknown").label == "Bandwidth looks lossy")
        #expect(AnalysisVerdict.lossyAsExpected(estimatedSource: "320 kbps").label == "Likely lossy (320 kbps)")
        #expect(SourceEstimate.lossless.label == "lossless")
    }

    @Test func inspectorKeepsTheDetailTheShortVerdictDrops() {
        let inconclusive = ResultInspection(
            state: .done, status: "", stream: nil,
            analysis: inspectionResult(verdict: .inconclusive(
                reason: "Inconclusive — natural roll-off, no codec shelf"
            ))
        )
        #expect(inconclusive.headline == "Inconclusive")
        #expect(inconclusive.explanation?.hasPrefix("Natural roll-off, no codec shelf. ") == true)

        let short = ResultInspection(
            state: .failed, status: "Audio too short", stream: nil, analysis: inspectionResult(verdict: nil)
        )
        #expect(short.headline == "No estimate")
        #expect(short.explanation == "Audio too short. No source estimate could be made.")
    }

    @Test func integritySummaryIsClearOnlyAfterACompletedCheck() {
        func evidence(
            clippedBlocks: Int64 = 0,
            missingFrames: Int64 = 0,
            cancelled: Bool = false,
            codec: CodecProfile = .lossless,
            mpegFrames: MPEGFrameIntegrity? = nil
        ) -> StreamIntegrityEvidence {
            StreamIntegrityEvidence(
                declaredFrames: 4_410_000, decodedFrames: 4_410_000 - missingFrames, sampleRate: 44_100,
                channelCount: 2, clippedSamples: 0, longestSilentFrames: 0, peakAmplitude: 0.5, readError: nil,
                cancelled: cancelled, clippedRuns: clippedBlocks, codec: codec,
                clippedBlocks: clippedBlocks, totalBlocks: 200, mpegFrames: mpegFrames
            )
        }
        #expect(IntegritySummary(nil) == .notChecked)
        #expect(IntegritySummary(evidence(cancelled: true)) == .notChecked)
        #expect(IntegritySummary(evidence()) == .clear)
        #expect(IntegritySummary(evidence(codec: .mp3)) == .notChecked)
        #expect(IntegritySummary(evidence(codec: .mp3, mpegFrames: intactMPEGFrames)) == .clear)

        let clipped = IntegritySummary(evidence(clippedBlocks: 20))
        #expect(clipped.label == "Clipping" && clipped.tone == .caution)
        // The worst finding is the one shown.
        let truncated = IntegritySummary(evidence(clippedBlocks: 20, missingFrames: 882_000))
        #expect(truncated.label == "Truncated" && truncated.tone == .negative)
        #expect([.notChecked, .clear, clipped, truncated].sorted() == [truncated, clipped, .clear, .notChecked])
    }

    @MainActor
    @Test func sourceColumnSortsByTheTypedEstimate() {
        func row(_ name: String, _ source: SourceEstimate?) -> ValidationResult {
            var row = result(for: URL(fileURLWithPath: "/tmp/\(name).flac"))
            row.state = .done
            row.analysis = source.map { inspectionResult(verdict: .likelyAuthentic, source: $0) }
            return row
        }
        func lossy(_ kbps: Int, _ codec: SourceCodec) -> SourceEstimate {
            .lossy(LossySource(
                kbps: kbps, codec: codec, codecBasis: .signal, tierBasis: .sbrCrossover, evidenceHz: nil
            ))
        }
        // "48 kbps HE-AAC v1" used to sort as 481, above 320 kbps.
        let rows = [
            row("lossless", .lossless), row("he-aac", lossy(48, .heAACv1)), row("mp3", lossy(320, .mp3)),
            row("none", nil), row("unknown", .unknown),
        ]
        #expect(rows.sorted(using: KeyPathComparator(\.sourceSortKey)).map(\.sourceText) == [
            "—", "Unclear", "48 kbps HE-AAC v1", "320 kbps MP3", "None found"
        ])
    }

    @MainActor
    @Test func sourceAndScoreAppearOnlyWhereTheVerdictSupportsThem() throws {
        let tier = SourceEstimate.lossy(LossySource(
            kbps: 320, codec: .unknown, codecBasis: .none, tierBasis: .cutoff(ladder: .mp3Reference), evidenceHz: 20_000
        ))
        func row(_ verdict: AnalysisVerdict, _ source: SourceEstimate) -> ValidationResult {
            var row = result(for: URL(fileURLWithPath: "/tmp/source.flac"))
            row.state = .done
            row.confidence = "72%"
            row.analysis = inspectionResult(verdict: verdict, source: source)
            return row
        }
        func inspected(_ row: ValidationResult) -> [String] {
            ResultInspection(result: row).source.map { "\($0.label): \($0.value)" }
        }

        let transcoded = row(.likelyTranscoded(estimatedSource: "320 kbps"), tier)
        #expect(transcoded.sourceText == "320 kbps" && transcoded.confidenceText == "72 / 100")
        #expect(inspected(transcoded).first == "Source: 320 kbps")
        #expect(inspected(transcoded).last == "Confidence score: 72 / 100")

        // The same tier must not read as firmly without that verdict.
        // A lossy verdict withholds its tier when the evidence is weak.
        let unsupported: [AnalysisVerdict] = [
            .inconclusive(reason: nil), .technicallyDefective(reason: "truncated"), .lossyAsExpected(estimatedSource: nil),
            .bandLimited(estimatedSource: "320 kbps"),
        ]
        for verdict in unsupported {
            let unsure = row(verdict, tier)
            #expect(unsure.sourceText == "Unclear" && unsure.confidenceText == "—")
            #expect(unsure.sourceSortKey == 0 && unsure.sortConfidencePercent == -1)
            #expect(inspected(unsure).first == "Closest match: 320 kbps")
            #expect(!inspected(unsure).contains { $0.hasPrefix("Confidence") })
            // Without a tier there is no closest match to name.
            #expect(inspected(row(verdict, .lossless)) == ["Source: Unclear"])
            #expect(inspected(row(verdict, .unknown)) == ["Source: Unclear"])
        }
        #expect(row(.lossyAsExpected(estimatedSource: "320 kbps"), tier).sourceText == "320 kbps")
        #expect(row(.likelyAuthentic, .lossless).sourceText == "None found")
        #expect(inspected(row(.likelyAuthentic, .lossless)).first == "Source: No lossy source found")

        // The table shortens a codec without a bitrate; everything else keeps the full wording.
        let codecOnly = row(.likelyTranscoded(estimatedSource: "AAC"), .codecOnly(.aac))
        #expect(codecOnly.shortSourceText == "AAC · unclear" && codecOnly.sourceText == "AAC (bitrate unclear)")
        #expect(transcoded.shortSourceText == transcoded.sourceText)

        // The tooltip words the verdict as the inspector does, not as the CSV.
        #expect(transcoded.outcomeDetail == ResultInspection(result: transcoded).explanation)
        #expect(!transcoded.outcomeDetail.contains("Fake"))
    }

    @Test func unreadableStreamsAreShownAsACautionNotADefect() throws {
        let evidence = StreamIntegrityEvidence(
            declaredFrames: 0, decodedFrames: 0, sampleRate: 44_100, channelCount: 2, clippedSamples: 0,
            longestSilentFrames: 0, peakAmplitude: 0, readError: "unsupported", openFailed: true
        )
        let finding = try #require(evidence.findings.first)
        // Still graded as a defect; only its presentation is softer.
        #expect(finding.severity == .defect)
        #expect(finding.heading == "Unreadable")
        let summary = IntegritySummary(evidence)
        #expect(summary.tone == .caution && !summary.detail.contains("Defect"))
        #expect(summary.symbolName == ResultOutcome.undecodable.symbolName)
    }

    @MainActor
    @Test func formatColumnUsesTheStatedThenTheAverageBitrate() {
        func text(_ stream: StreamProperties?) -> String {
            var row = result(for: URL(fileURLWithPath: "/tmp/format.wav"))
            row.stream = stream
            return row.formatText
        }
        func stream(_ codec: StreamCodec, container: UInt32, averageKbps: Int64, claimed: Int? = nil) -> StreamProperties {
            StreamProperties(
                containerTypeID: container, codec: codec, sampleRateHz: 44_100, declaredFrames: 44_100 * 8,
                audioDataByteCount: averageKbps * 1_000, claimedBitrateBps: claimed
            )
        }
        #expect(text(stream(.mp3, container: kAudioFileMP3Type, averageKbps: 318, claimed: 320_000)) == "MP3 · 320 kbps")
        #expect(text(stream(.mp3, container: kAudioFileMP3Type, averageKbps: 245)) == "MP3 · 245 kbps")
        #expect(text(stream(.flac, container: kAudioFileFLACType, averageKbps: 900)) == "FLAC · 900 kbps")
        #expect(text(stream(.appleLossless, container: kAudioFileM4AType, averageKbps: 880)) == "ALAC · 880 kbps")
        #expect(text(stream(.linearPCM, container: kAudioFileWAVEType, averageKbps: 1_411)) == "WAV · 1411 kbps")
        #expect(text(StreamProperties(codec: .opus)) == "Opus")
        // Without typed properties the import's display text is all there is.
        #expect(text(nil) == "WAV · Lossless")
    }

    @Test func inspectionDescribesDeclaredStreamProperties() {
        let mp3 = StreamProperties(
            containerTypeID: kAudioFileMP3Type, codec: .mp3, sampleRateHz: 44_100, channelCount: 2,
            declaredFrames: 44_100 * 61, audioDataByteCount: 61 * 24_000,
            claimedBitrateBps: 192_000, claimedBitrateSource: .mpegInfoTaggedStream, rateControl: .constant
        )
        let pending = ResultInspection(state: .pending, status: "Not run", stream: mp3, analysis: nil)
        #expect(pending.headline == "Not analysed")
        #expect(pending.integrityStatus == "Not checked yet.")
        #expect(pending.source.isEmpty && pending.bandwidth.isEmpty && pending.evidence.isEmpty)
        #expect(pending.stream.map(\.label) == [
            "Container", "Codec", "Sample rate", "Channels", "Duration",
            "Average bitrate", "Stated bitrate", "Bitrate mode"
        ])
        #expect(pending.stream.map(\.value) == [
            "MP3", "MP3", "44.1 kHz", "Stereo", "1:01.0", "192 kbps", "192 kbps", "Constant"
        ])

        #expect(ResultInspection.duration(59.97) == "1:00.0")
        #expect(ResultInspection.duration(3_725.25) == "1:02:05.3")
    }

    @MainActor
    @Test func analysedRowsKeepTheirFullResultForInspection() async throws {
        let directory = try makeTemporaryDirectory("bit-check-inspection")
        defer { try? FileManager.default.removeItem(at: directory) }
        let wav = directory.appending(path: "tone.wav")
        try writeSixteenBitStereo(to: wav, sampleRate: 44_100, seconds: 4) { frame in
            0.3 * Float(sin(2 * Double.pi * 997 * Double(frame) / 44_100))
        }
        let viewModel = ValidationViewModel()
        viewModel.queuedFiles = [wav]
        await viewModel.validateQueuedFiles()

        let row = try #require(viewModel.results.first)
        let analysis = try #require(row.analysis)
        #expect(row.stream?.codec == .linearPCM)
        let inspection = ResultInspection(result: row)
        #expect(row.state == .done && analysis.verdict != nil)
        #expect(inspection.headline == row.outcome.label)
        #expect(inspection.stream.first { $0.label == "Bit depth" }?.value == "16-bit")
        #expect(!inspection.evidence.isEmpty)
        // Row labels double as identifiers within a section.
        for rows in [inspection.source, inspection.levels, inspection.stream, inspection.bandwidth, inspection.evidence] {
            #expect(Set(rows.map(\.id)).count == rows.count)
        }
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
    @Test(.timeLimit(.minutes(5))) func cancellingABatchStopsSchedulingAndMarksUnfinishedRows() async throws {
        // No analysis ends before the cancellation, so none can free a slot
        // for a third file, however late the cancellation comes.
        let recorder = AnalysisConcurrencyRecorder(runsUntilCancelled: true)
        let viewModel = ValidationViewModel(maxConcurrentAnalyses: 2) { file, _ in
            recorder.analyse(file)
        }
        viewModel.queuedFiles = (0..<12).map {
            URL(fileURLWithPath: "/tmp/bit-check-cancel-\($0).mp3")
        }

        viewModel.startValidation()
        while recorder.startedCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        viewModel.cancelWork()

        // Nothing may replace the pending cancellation, including the
        // spectrogram status that used to share its message.
        #expect(viewModel.isCancelling)
        await viewModel.presentSpectrogram(for: URL(fileURLWithPath: "/tmp/bit-check-missing.mp3"))
        if viewModel.isRunning { #expect(viewModel.batchStatus == "Cancelling…") }

        while viewModel.isRunning {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(viewModel.completedCount < viewModel.totalCount)
        #expect(recorder.startedCount <= 2)
        #expect(viewModel.results.contains { result in
            if case .cancelled = result.state { return true }
            return false
        })
        #expect(!viewModel.isCancelling)
        #expect(viewModel.batchStatus.contains("cancelled"))
    }

    private func finding(_ severity: IntegrityFinding.Severity) -> IntegritySummary {
        .finding(IntegrityFinding(kind: .clipping, severity: severity, title: "Clipping", summary: "", detail: ""))
    }

    @Test func filtersCombineSearchVerdictAndIntegrity() {
        var filter = ResultFilter()
        #expect(!filter.isActive && filter.categoryDescription == "Off")
        filter.searchText = "  "
        #expect(!filter.isActive)

        filter.searchText = " CAFE "
        #expect(filter.includes(fileName: "Café del Mar.flac", outcome: .transcoded, integrity: .clear))
        #expect(!filter.includes(fileName: "Other.flac", outcome: .transcoded, integrity: .clear))

        filter.verdict = .transcoded
        filter.integrity = .issues
        #expect(filter.categoryDescription == "Likely transcoded, Defects and Warnings")
        #expect(filter.includes(fileName: "cafe.wav", outcome: .transcoded, integrity: finding(.warning)))
        #expect(!filter.includes(fileName: "cafe.wav", outcome: .inconclusive, integrity: finding(.warning)))
        #expect(!filter.includes(fileName: "cafe.wav", outcome: .transcoded, integrity: finding(.info)))
        #expect(!filter.includes(fileName: "cafe.wav", outcome: .transcoded, integrity: .clear))
    }

    @Test func everyOutcomeAndIntegrityResultHasExactlyOneFilter() {
        for outcome in ResultOutcome.allCases {
            let matches = VerdictFilter.allCases.filter { $0 != .all && $0.includes(outcome) }
            #expect(matches.count == 1, "\(outcome) matches \(matches)")
        }
        for summary in [.notChecked, .clear, finding(.info), finding(.warning), finding(.defect)] as [IntegritySummary] {
            #expect(IntegrityFilter.allCases.filter { $0 != .all && $0.includes(summary) }.count == 1)
        }
    }

    @Test func selectionSummaryCountsVerdictsAndSeparatesSeverities() {
        let summary = SelectionSummary(
            outcomes: [.noLossyTrace, .transcoded, .noLossyTrace, .notAnalysed],
            integrity: [.clear, finding(.info), finding(.warning), .notChecked]
        )
        #expect(summary.verdicts.map(\.label) == ["Likely transcoded", "No lossy trace", "Not analysed"])
        #expect(summary.verdicts.map(\.files) == [1, 2, 1])
        // One finding at two severities stays two rows, worst first.
        #expect(summary.integrity.map(\.tone) == [.caution, .neutral, .positive, .neutral])
        #expect(Set(summary.integrity.map(\.id)).count == 4)
        #expect(summary.integrity.allSatisfy { $0.files == 1 })
    }

    @Test func tableShortensOnlyTheLongestIntegrityLabel() {
        func peaks(_ title: String) -> IntegritySummary {
            .finding(IntegrityFinding(
                kind: .interSamplePeaks, severity: .info, title: title, summary: "true peak +1.2 dBTP", detail: ""
            ))
        }
        let sustained = peaks(IntegrityFinding.sustainedPeaksTitle)
        #expect(sustained.shortLabel == "Sustained peaks" && sustained.label == "Sustained inter-sample peaks")
        #expect(sustained.tooltip == "Sustained inter-sample peaks. Info: true peak +1.2 dBTP")
        let ordinary = peaks("Inter-sample peaks")
        #expect(ordinary.shortLabel == ordinary.label && ordinary.tooltip == ordinary.detail)
    }

    @MainActor
    @Test func inspectorHeaderDescribesTheFormat() {
        var row = result(for: URL(fileURLWithPath: "/tmp/format.wav"))
        func detail(_ codec: StreamCodec, _ depth: DeclaredBitDepth?) -> String {
            row.stream = StreamProperties(
                containerTypeID: kAudioFileWAVEType, codec: codec, sampleRateHz: 44_100, channelCount: 2,
                bitDepth: depth, declaredFrames: nil, audioDataByteCount: nil, rateControl: .unknown
            )
            return row.formatDetailText
        }
        #expect(detail(.flac, DeclaredBitDepth(bits: 16, isFloat: false)).hasSuffix("44.1 kHz · 16-bit"))
        #expect(detail(.linearPCM, DeclaredBitDepth(bits: 32, isFloat: true)).hasSuffix("44.1 kHz · 32-bit float"))
        // A lossy stream has no bit depth to show.
        #expect(detail(.mp3, nil).hasSuffix("44.1 kHz"))
    }

    @Test func batchSummaryListsProblemsFirstAndShortens() {
        let outcomes: [ResultOutcome] = [.lossyAsExpected, .noLossyTrace, .defective, .transcoded, .transcoded]
        let summary = BatchSummary(outcomes: outcomes, visibleCount: 5)
        #expect(summary.text() == "5 files: 1 defective, 2 likely transcoded, 1 no lossy trace, 1 lossy format")
        #expect(summary.text(limit: 2) == "5 files: 1 defective, 2 likely transcoded…")
        #expect(BatchSummary(outcomes: outcomes, visibleCount: 2).text(limit: 1) == "Showing 2 of 5 files · Whole list: 1 defective…")
        #expect(BatchSummary(outcomes: [.waiting], visibleCount: 1).text() == "1 file: 1 waiting")
    }

    @MainActor
    @Test func actionsReachOnlyVisibleSelectedRows() {
        let viewModel = ValidationViewModel()
        viewModel.results = ["One.flac", "Two.flac", "Three.flac"].map {
            result(for: URL(fileURLWithPath: "/tmp/\($0)"))
        }
        viewModel.selection = Set(viewModel.results.map(\.id))
        #expect(viewModel.selectedResults.count == 3 && !viewModel.canShowSpectrogram)
        viewModel.filter.searchText = "two"
        #expect(viewModel.selectedResults.map(\.fileURL.lastPathComponent) == ["Two.flac"])
        #expect(viewModel.canShowSpectrogram)
        viewModel.selection = []
        #expect(!viewModel.canShowSpectrogram)
    }

    @MainActor
    private func batchModel(_ names: [String], recorder: AnalysisConcurrencyRecorder) -> ValidationViewModel {
        let viewModel = ValidationViewModel(maxConcurrentAnalyses: 2) { file, _ in recorder.analyse(file) }
        viewModel.queuedFiles = names.map { URL(fileURLWithPath: "/tmp/bit-check-list/\($0)") }
        return viewModel
    }

    @MainActor
    @Test func analyseSkipsFinishedFilesUnlessTheyAreChosen() async throws {
        let recorder = AnalysisConcurrencyRecorder(delay: 0)
        let viewModel = batchModel(["A.mp3", "B.mp3"], recorder: recorder)
        await viewModel.validateQueuedFiles()
        #expect(recorder.startedCount == 2 && !viewModel.hasUnfinishedFiles)

        // Nothing is left to do, so nothing runs and no result is lost.
        await viewModel.validateQueuedFiles()
        #expect(recorder.startedCount == 2 && viewModel.results.allSatisfy { $0.state == .done })

        // A new file runs alone.
        viewModel.queuedFiles.append(URL(fileURLWithPath: "/tmp/bit-check-list/C.mp3"))
        #expect(viewModel.hasUnfinishedFiles)
        await viewModel.validateQueuedFiles()
        #expect(recorder.startedCount == 3 && viewModel.totalCount == 1 && viewModel.results.count == 3)
        #expect(viewModel.statusMessage == "Analysed 1 file.")

        await viewModel.validateQueuedFiles([viewModel.queuedFiles[0]])
        #expect(recorder.startedCount == 4)
        await viewModel.validateQueuedFiles(viewModel.queuedFiles)
        #expect(recorder.startedCount == 7)
    }

    @MainActor
    @Test func theListIsFixedFromTheMomentABatchIsRequested() async throws {
        let viewModel = batchModel(["A.mp3"], recorder: AnalysisConcurrencyRecorder(delay: 0))
        viewModel.startValidation()
        // The batch has not begun to run, but a late drop must not join it.
        #expect(!viewModel.isRunning && !viewModel.canChangeQueue)
        viewModel.enqueue(urls: [FileManager.default.temporaryDirectory])
        #expect(!viewModel.isImporting)
        while !viewModel.canChangeQueue { try await Task.sleep(for: .milliseconds(5)) }
        #expect(viewModel.results.map(\.state) == [.done])
    }

    @MainActor
    @Test func filesThatFailAreFinishedToo() async {
        let missing = URL(fileURLWithPath: "/tmp/bit-check-missing.flac")
        let viewModel = ValidationViewModel()
        viewModel.queuedFiles = [missing]
        await viewModel.validateQueuedFiles()
        #expect(viewModel.results.map(\.state) == [.failed] && !viewModel.hasUnfinishedFiles)
        #expect(viewModel.statusMessage == "Analysed 1 file, 1 could not be analysed.")
    }

    @MainActor
    @Test(.timeLimit(.minutes(5))) func cancellingARepeatKeepsEarlierResults() async throws {
        let quick = batchModel(["A.mp3", "B.mp3"], recorder: AnalysisConcurrencyRecorder(delay: 0))
        await quick.validateQueuedFiles()
        let recorder = AnalysisConcurrencyRecorder(runsUntilCancelled: true)
        let viewModel = batchModel(["A.mp3", "B.mp3", "C.mp3"], recorder: recorder)
        viewModel.results = quick.results

        viewModel.analyseAllAgain()
        while recorder.startedCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
        viewModel.cancelWork()
        while viewModel.isRunning { try await Task.sleep(for: .milliseconds(10)) }

        #expect(viewModel.results.map(\.state) == [.done, .done, .cancelled])
        #expect(viewModel.results[0].analysis != nil)
        // The cancelled file is still to do.
        #expect(viewModel.hasUnfinishedFiles)
    }

    @MainActor
    @Test func removingFilesCanBeUndoneAndRedone() async {
        let viewModel = batchModel(["A.mp3", "B.mp3", "C.mp3"], recorder: AnalysisConcurrencyRecorder(delay: 0))
        await viewModel.validateQueuedFiles()
        let undoManager = UndoManager()
        undoManager.groupsByEvent = false
        viewModel.undoManager = undoManager
        func names() -> [String] { viewModel.results.map(\.fileURL.lastPathComponent) }

        viewModel.selection = [viewModel.results[1].id]
        undoManager.beginUndoGrouping()
        viewModel.removeSelected()
        undoManager.endUndoGrouping()
        #expect(names() == ["A.mp3", "C.mp3"] && viewModel.queuedFiles.count == 2 && viewModel.selection.isEmpty)
        #expect(undoManager.undoActionName == "Remove from List")

        undoManager.undo()
        #expect(names() == ["A.mp3", "B.mp3", "C.mp3"] && viewModel.queuedFiles.count == 3)
        #expect(viewModel.results[1].state == .done)
        #expect(viewModel.statusMessage == "Restored 1 file.")
        undoManager.redo()
        #expect(names() == ["A.mp3", "C.mp3"])
        #expect(viewModel.statusMessage == "Removed 1 file from the list.")

        undoManager.beginUndoGrouping()
        viewModel.clearQueue()
        undoManager.endUndoGrouping()
        #expect(names().isEmpty && viewModel.queuedFiles.isEmpty)
        undoManager.undo()
        #expect(names() == ["A.mp3", "C.mp3"])
    }

    @MainActor
    @Test func importKeepsSubfoldersAndReportsWhatItSkipped() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bit-check-import-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let album = root.appending(path: "Artist/Album")
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
        for file in ["Top.mp3", "Artist/Album/Track.mp3", "Artist/Album/Old.wma", "Old.ape", "Artist/Album/cover.jpg"] {
            try Data().write(to: root.appending(path: file))
        }
        let viewModel = ValidationViewModel()
        viewModel.enqueue(urls: [root])
        #expect(viewModel.isImporting)
        while viewModel.isImporting { try await Task.sleep(for: .milliseconds(5)) }

        #expect(viewModel.statusMessage == "Added 2 files. Skipped 2 files in unsupported formats.")
        let folders = Dictionary(uniqueKeysWithValues: viewModel.results.map { ($0.fileURL.lastPathComponent, $0.folderText) })
        let name = root.lastPathComponent
        #expect(folders == ["Track.mp3": "\(name)/Artist/Album", "Top.mp3": name])
        viewModel.filter.searchText = name
        #expect(viewModel.visibleResults.count == 2)
        viewModel.filter.searchText = "album"
        #expect(viewModel.visibleResults.map(\.fileURL.lastPathComponent) == ["Track.mp3"])

        viewModel.enqueue(urls: [root])
        viewModel.cancelWork()
        while viewModel.isImporting { try await Task.sleep(for: .milliseconds(5)) }
        #expect(viewModel.results.count == 2 && !viewModel.isCancelling)
        #expect(viewModel.statusMessage == "Cancelled. No files were added.")
    }

    @MainActor
    @Test func copiedRowsFollowTheTableAndStayOneLineEach() {
        let viewModel = ValidationViewModel()
        viewModel.results = ["B.wav", "A\tline\nbreak.wav", "C.wav"].map {
            result(for: URL(fileURLWithPath: "/tmp/\($0)"))
        }
        let ids = Set(viewModel.results.prefix(2).map(\.id))
        let lines = viewModel.copyText(for: ids).components(separatedBy: "\n")
        #expect(lines.count == 2)
        #expect(lines.allSatisfy { $0.components(separatedBy: "\t").count == 5 })
        #expect(lines[0].hasPrefix("/tmp/A line break.wav\t") && lines[1].hasPrefix("/tmp/B.wav\t"))
        #expect(viewModel.copyText(for: []).isEmpty)
    }

    /// Reads quoted CSV back into rows, as a spreadsheet would.
    private func parseCSV(_ data: Data) throws -> [[String]] {
        #expect(data.starts(with: [0xEF, 0xBB, 0xBF]))
        let text = try #require(String(data: data.dropFirst(3), encoding: .utf8))
        var rows: [[String]] = []
        var row: [String] = []
        var cell = String.UnicodeScalarView()
        var isQuoted = false
        let scalars = Array(text.unicodeScalars)
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            let next = index + 1 < scalars.count ? scalars[index + 1] : nil
            index += 1
            switch scalar {
            case "\"" where isQuoted && next == "\"":
                cell.append(scalar)
                index += 1
            case "\"": isQuoted.toggle()
            case _ where isQuoted: cell.append(scalar)
            case ",", "\r":
                row.append(String(cell))
                cell.removeAll()
                if scalar == "\r" {
                    #expect(next == "\n")
                    index += 1
                    rows.append(row)
                    row = []
                }
            default: Issue.record("Unquoted text in the CSV")
            }
        }
        #expect(!isQuoted && row.isEmpty)
        return rows
    }

    private func exportedCells(_ row: ValidationResult) -> [String: String] {
        let fields = ResultsCSV.fields(for: row)
        #expect(fields.count == ResultsCSV.header.count)
        return Dictionary(uniqueKeysWithValues: zip(ResultsCSV.header, fields))
    }

    private let scoreColumn = "Confidence Score (out of 100, not a probability)"

    @MainActor
    @Test func exportedColumnsFollowTheTableAndInspector() {
        let tier = SourceEstimate.lossy(LossySource(
            kbps: 128, codec: .unknown, codecBasis: .none, tierBasis: .cutoff(ladder: .mp3Reference), evidenceHz: 16_000
        ))
        func cells(_ verdict: AnalysisVerdict, _ source: SourceEstimate) -> [String: String] {
            var row = result(for: URL(fileURLWithPath: "/Music/Album/Song.flac"))
            row.state = .done
            row.confidence = "72%"
            row.cutoffHz = 16_040
            row.analysis = inspectionResult(verdict: verdict, source: source, stream: StreamProperties(
                containerTypeID: kAudioFileFLACType, codec: .flac, sampleRateHz: 44_100, channelCount: 2,
                declaredFrames: 44_100 * 8, audioDataByteCount: 900_000
            ))
            return exportedCells(row)
        }

        let transcoded = cells(.likelyTranscoded(estimatedSource: "128 kbps"), tier)
        #expect(transcoded == [
            "File Name": "Song.flac", "Folder": "/Music/Album", "Format": "FLAC", "Codec": "FLAC",
            "Bitrate (kbps)": "900", "Sample Rate (Hz)": "44100", "Channels": "2", "Duration (seconds)": "8.0",
            "Verdict": "Likely transcoded", "Estimated Source": "128 kbps",
            "Against Stated Bitrate": "", scoreColumn: "72",
            "Integrity": "Not checked", "Integrity Detail": "", "Detected Cutoff (kHz)": "16.0",
            "Explanation": ResultOutcome.transcoded.explanation ?? "",
        ])

        let inconclusive = cells(.inconclusive(reason: nil), tier)
        #expect(inconclusive["Estimated Source"] == "Unclear" && inconclusive[scoreColumn] == "")
        // The natural edge of a recording is not a lossy cutoff.
        let clean = cells(.likelyAuthentic, .lossless)
        #expect(clean["Estimated Source"] == "None found" && clean["Detected Cutoff (kHz)"] == "")
    }

    @MainActor
    @Test func exportMarksFilesWithoutAResult() {
        func cells(_ state: ValidationState, _ analysis: RunResult? = nil) -> [String: String] {
            var row = result(for: URL(fileURLWithPath: "/tmp/file.wav"))
            row.state = state
            row.analysis = analysis
            row.analysisStatus = analysis?.analysisStatus ?? ""
            return exportedCells(row)
        }
        let unreadable = StreamIntegrityEvidence(
            declaredFrames: 0, decodedFrames: 0, sampleRate: 44_100, channelCount: 2, clippedSamples: 0,
            longestSilentFrames: 0, peakAmplitude: 0, readError: "unsupported", openFailed: true
        )
        let undecodable = cells(.failed, inspectionResult(verdict: nil, technicalEvidence: unreadable))
        let short = cells(.failed, inspectionResult(verdict: nil))
        #expect(undecodable["Verdict"] == "Could not decode" && undecodable["Integrity"] == "Unreadable")
        #expect(undecodable["Integrity Detail"]?.isEmpty == false)
        #expect(short["Verdict"] == "No estimate" && short["Explanation"]?.hasPrefix("Audio too short.") == true)
        let pending = cells(.pending)
        let cancelled = cells(.cancelled)
        #expect(pending["Verdict"] == "Not analysed" && cancelled["Verdict"] == "Cancelled")
        for row in [undecodable, short, pending, cancelled] {
            #expect(row["Estimated Source"] == "" && row[scoreColumn] == "" && row["Detected Cutoff (kHz)"] == "")
            #expect(row["Explanation"]?.isEmpty == false && !row.values.contains("—"))
        }
        #expect(pending["Format"] == "WAV · Lossless" && pending["Codec"] == "")
    }

    @MainActor
    @Test func exportKeepsAwkwardNamesInOneHarmlessCell() throws {
        // A combining mark after a quote or a sign makes one Character of both.
        let names = [
            "Plain, with comma.wav", "Say \"hi\".wav", "Two\nlines\r\nhere.wav", "Beyoncé – 東京.wav",
            "Quote\"\u{301},=1+1.wav", "=1+1.wav", "+61.wav", "-1.wav", "@SUM(A1).wav", "=\u{301}1.wav", "\t=1.wav",
        ]
        let rows = names.map { result(for: URL(fileURLWithPath: "/tmp/=Folder").appending(path: $0)) }
        let parsed = try parseCSV(ResultsCSV.data(for: rows))
        #expect(parsed.first == ResultsCSV.header && parsed.count == names.count + 1)
        #expect(parsed.allSatisfy { $0.count == ResultsCSV.header.count })
        for (index, (name, row)) in zip(names, parsed.dropFirst()).enumerated() {
            #expect(Array(row[0].utf8) == Array((index < 5 ? name : "'" + name).utf8))
            #expect(row[1] == "/tmp/=Folder")
        }
    }

    @MainActor
    @Test func exportHoldsTheRowsShownInTheirOrder() async throws {
        let directory = try makeTemporaryDirectory("bit-check-export")
        defer { try? FileManager.default.removeItem(at: directory) }
        let viewModel = ValidationViewModel()
        #expect(!viewModel.canExportResults)
        viewModel.results = ["Live B.wav", "Studio.wav", "Live A.wav"].map {
            result(for: URL(fileURLWithPath: "/tmp/\($0)"))
        }
        viewModel.filter.searchText = "live"
        viewModel.sortOrder = [KeyPathComparator(\.sortFileName, order: .reverse)]
        #expect(viewModel.canExportResults)

        let file = directory.appending(path: "results.csv")
        await viewModel.writeResults(viewModel.visibleResults, to: file)
        #expect(try parseCSV(Data(contentsOf: file)).map { $0[0] } == ["File Name", "Live B.wav", "Live A.wav"])
        #expect(viewModel.batchStatus == "Exported 2 files to “results.csv”.")

        await viewModel.writeResults(viewModel.visibleResults, to: directory.appending(path: "missing/results.csv"))
        #expect(viewModel.batchStatus.hasPrefix("Could not export the results: "))

        viewModel.filter.searchText = "nothing"
        #expect(!viewModel.canExportResults)
    }

    @Test func exportPanelStatesItsScopeAndLocalDate() throws {
        #expect(ResultsCSV.panelMessage(rowCount: 1, totalCount: 1) == "Exports 1 file, in the order shown.")
        #expect(ResultsCSV.panelMessage(rowCount: 2, totalCount: 9)
            == "Exports only the 2 files shown, of 9 in the list, in the order shown.")
        // 24 December in Sydney, still the 23rd in UTC.
        let date = Date(timeIntervalSince1970: 1_798_030_800)
        let sydney = try #require(TimeZone(identifier: "Australia/Sydney"))
        #expect(ResultsCSV.defaultFileName(for: date, timeZone: sydney) == "Bit Check Results 2026-12-24.csv")
    }

    @Test func needsReviewCoversVerdictsAndIntegrity() {
        var filter = ResultFilter()
        filter.needsReview = true
        #expect(filter.isActive && filter.categoryDescription == "Needs Review")
        func shows(_ outcome: ResultOutcome, _ integrity: IntegritySummary) -> Bool {
            filter.includes(fileName: "a.flac", outcome: outcome, integrity: integrity)
        }
        for outcome in [ResultOutcome.defective, .transcoded, .bandLimited, .inconclusive, .undecodable, .notEstimated] {
            #expect(shows(outcome, .clear))
        }
        #expect(!shows(.noLossyTrace, .clear) && !shows(.lossyAsExpected, finding(.info)))
        #expect(shows(.noLossyTrace, finding(.warning)))
        #expect(!shows(.waiting, .notChecked) && !shows(.notAnalysed, .notChecked))
    }

    @MainActor
    @Test func tableOrderFollowsTheSortColumnAfterEveryChange() {
        let viewModel = ValidationViewModel()
        viewModel.results = ["x/B.wav", "x/C.wav", "y/A.wav"].map { result(for: URL(fileURLWithPath: "/tmp/\($0)")) }
        func names() -> String { viewModel.visibleResults.map { $0.fileURL.deletingPathExtension().lastPathComponent }.joined() }
        #expect(names() == "ABC")
        viewModel.sortOrder = [KeyPathComparator(\.sortFileName, order: .reverse)]
        #expect(names() == "CBA")
        // Equal keys keep the list's own order, whatever was sorted before.
        viewModel.sortOrder = [KeyPathComparator(\.sortFolder)]
        #expect(names() == "BCA")
        viewModel.results.removeFirst()
        #expect(names() == "CA")
        viewModel.results.append(result(for: URL(fileURLWithPath: "/tmp/a/D.wav")))
        #expect(names() == "DCA")
    }

    @MainActor
    @Test func spectrogramErrorsAreReportedApartFromTheBatch() async {
        let viewModel = ValidationViewModel()
        viewModel.statusMessage = "Analysed 3 files."
        await viewModel.presentSpectrogram(for: URL(fileURLWithPath: "/tmp/bit-check-missing.flac"))
        guard case .failed(let name, let message)? = viewModel.spectrogramStatus else {
            Issue.record("Expected a failure, got \(String(describing: viewModel.spectrogramStatus))")
            return
        }
        #expect(name == "bit-check-missing.flac" && !message.isEmpty)
        #expect(viewModel.batchStatus == "Analysed 3 files.")
        viewModel.dismissSpectrogramError()
        #expect(viewModel.spectrogramStatus == nil)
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
            "sample_peak_dbfs",
            "true_peak_dbtp",
            "true_peak_overs",
            "clipped_runs",
            "clipped_run_ratio",
            "reached_end_of_file_early",
            "integrity_findings",
            "clipped_time_fraction",
            "longest_clipped_run_ms",
            "peaks_lower_bound",
            "mpeg_resyncs",
            "mpeg_missing_frames",
        ] + ExplicitResultCSV.header]

        for (index, fileURL) in files.enumerated() {
            let result = NativeTrueBitrateAnalyzer.analyze(file: fileURL)
            let integrity = NativeTrueBitrateAnalyzer.inspectStreamIntegrity(file: fileURL)
            let expectation = TrainingLabelParser.parse(
                fileName: fileURL.deletingPathExtension().lastPathComponent,
                reportedBitrate: result.reportedBitrate
            )
            let prediction = TrainingLabelParser.normalize(result.actualBitrate)
            let isMatch = expectation.isTrainable
                ? TrainingLabelParser.matches(prediction, expected: expectation.label) : nil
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
                integrity.samplePeakDBFS.map { String(format: "%.3f", $0) } ?? "",
                integrity.truePeakDBTP.map { String(format: "%.3f", $0) } ?? "",
                String(integrity.truePeakOvers),
                String(integrity.clippedRuns),
                String(format: "%.9f", integrity.clippedRunRatio),
                integrity.reachedEndOfFileEarly ? "true" : "false",
                integrity.findingKeys,
                String(format: "%.6f", integrity.clippedTimeFraction),
                String(format: "%.3f", integrity.longestClippedRunSeconds * 1000),
                integrity.peaksAreLowerBounds ? "true" : "false",
                integrity.mpegFrames.map { String($0.resyncs.count) } ?? "",
                integrity.mpegFrames.map { String($0.missingFrames) } ?? "",
            ] + ExplicitResultCSV.fields(stream: result.stream, source: result.source, trace: result.encodeTrace, wall: result.codecWall))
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
            fields["image_width"] = "\(output.logPlot.width)"
            fields["image_height"] = "\(output.logPlot.height)"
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
            "clipped_time_fraction", "longest_clipped_run_ms", "peaks_lower_bound", "mpeg_resyncs",
            "mpeg_missing_frames",
        ] + ExplicitResultCSV.header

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
                technical.map { String(format: "%.6f", $0.clippedTimeFraction) } ?? "",
                technical.map { String(format: "%.3f", $0.longestClippedRunSeconds * 1000) } ?? "",
                technical.map { $0.peaksAreLowerBounds ? "true" : "false" } ?? "",
                technical?.mpegFrames.map { String($0.resyncs.count) } ?? "",
                technical?.mpegFrames.map { String($0.missingFrames) } ?? "",
            ] + ExplicitResultCSV.fields(stream: result.stream, source: result.source, trace: result.encodeTrace, wall: result.codecWall)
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
        case .bandLimited: return "band_limited"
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

/// Holds back work, whatever its task is told, until the test opens it. Opens by
/// itself after five minutes so that a broken test cannot hang.
private final class TestGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var hasOpened = false

    init() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 300) { [weak self] in self?.open() }
    }

    var isOpen: Bool { lock.withLock { hasOpened } }

    func wait() async {
        await withCheckedContinuation { continuation in
            let passes = lock.withLock {
                if !hasOpened { waiting.append(continuation) }
                return hasOpened
            }
            if passes { continuation.resume() }
        }
    }

    func open() {
        let released = lock.withLock {
            hasOpened = true
            defer { waiting = [] }
            return waiting
        }
        released.forEach { $0.resume() }
    }
}

private final class AnalysisConcurrencyRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let delay: TimeInterval
    private let runsUntilCancelled: Bool
    private var activeCount = 0
    private var recordedMaximum = 0
    private var recordedStartedCount = 0

    /// With `runsUntilCancelled`, an analysis ends only when its task is
    /// cancelled, or after five minutes so that a broken test cannot hang.
    init(delay: TimeInterval = 0, runsUntilCancelled: Bool = false) {
        self.delay = runsUntilCancelled ? 300 : delay
        self.runsUntilCancelled = runsUntilCancelled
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
            if runsUntilCancelled, Task.isCancelled { break }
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
