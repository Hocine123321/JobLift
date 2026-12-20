import XCTest
import SwiftUI
import CoreGraphics
@testable import RenderNode

final class RenderNodeTests: XCTestCase {
    func testServerAddressNormalization() {
        XCTAssertEqual(normalizeServerAddress("192.168.1.20")?.absoluteString, "http://192.168.1.20:8765")
        XCTAssertEqual(normalizeServerAddress("192.168.1.20:9000")?.absoluteString, "http://192.168.1.20:9000")
        XCTAssertEqual(normalizeServerAddress("http://pc.local:8765")?.absoluteString, "http://pc.local:8765")
        XCTAssertNil(normalizeServerAddress(""))
        XCTAssertNil(normalizeServerAddress("not an address"))
        XCTAssertNil(normalizeServerAddress("ftp://192.168.1.20"))
        XCTAssertEqual(normalizeServerAddress("http://192.168.1.20:8765/some/path")?.path, "")
    }

    func testServerAddressLabel() {
        let url = URL(string: "http://192.168.1.20:8765")
        XCTAssertEqual(serverAddressLabel(url), "192.168.1.20:8765")
        XCTAssertEqual(serverAddressLabel(nil), "Not connected")
    }

    func testTargetGeometryLandscape() throws {
        let geometry = try JobValidation.targetGeometry(
            resolution: "720p",
            naturalSize: CGSize(width: 1920, height: 1080),
            preferredTransform: .identity,
            allowUpscale: false
        )
        XCTAssertEqual(geometry.width, 1280)
        XCTAssertEqual(geometry.height, 720)
        XCTAssertEqual(geometry.scale, 2.0 / 3.0, accuracy: 0.0001)
        XCTAssertEqual(geometry.offsetX, 0, accuracy: 0.5)
        XCTAssertEqual(geometry.offsetY, 0, accuracy: 0.5)
    }

    func testTargetGeometryPortraitPresetSwapsEdges() throws {
        let geometry = try JobValidation.targetGeometry(
            resolution: "1080p",
            naturalSize: CGSize(width: 1920, height: 1080),
            preferredTransform: CGAffineTransform(rotationAngle: .pi / 2),
            allowUpscale: true
        )
        XCTAssertEqual(geometry.width, 1080)
        XCTAssertEqual(geometry.height, 1920)
    }

    func testTargetGeometryDoesNotUpscaleByDefault() throws {
        let geometry = try JobValidation.targetGeometry(
            resolution: "1080p",
            naturalSize: CGSize(width: 640, height: 360),
            preferredTransform: .identity,
            allowUpscale: false
        )
        XCTAssertEqual(geometry.width, 1920)
        XCTAssertEqual(geometry.height, 1080)
        XCTAssertEqual(geometry.scale, 1.0, accuracy: 0.0001)
        XCTAssertEqual(geometry.offsetX, 640, accuracy: 0.5)
        XCTAssertEqual(geometry.offsetY, 360, accuracy: 0.5)
    }

    func testTargetGeometryRejectsInvalidResolution() {
        XCTAssertThrowsError(
            try JobValidation.targetGeometry(
                resolution: "1921x1080",
                naturalSize: CGSize(width: 1920, height: 1080),
                preferredTransform: .identity,
                allowUpscale: false
            )
        )
    }

    func testSHA256OfData() {
        XCTAssertEqual(
            SHA256Accumulator.hex(of: Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    func testSHA256OfFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rendernode-test-\(UUID().uuidString).bin")
        try Data(repeating: 0xAB, count: 100_000).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let (hash, size) = try SHA256Accumulator.hex(ofFileAt: url)
        XCTAssertEqual(size, 100_000)
        XCTAssertEqual(hash.count, 64)
    }

    func testMissingIndicesCollapsesRanges() {
        let ranges = [
            UploadStatus.ChunkRange(start: 1, end: 2),
            UploadStatus.ChunkRange(start: 5, end: 5),
        ]
        XCTAssertEqual(
            FileTransferService.missingIndices(ranges: ranges, chunkCount: 8, receivedChunks: 5),
            [1, 2, 5]
        )
        XCTAssertEqual(
            FileTransferService.missingIndices(ranges: [], chunkCount: 4, receivedChunks: 4),
            []
        )
        XCTAssertEqual(
            FileTransferService.missingIndices(ranges: [], chunkCount: 4, receivedChunks: 1),
            [0, 1, 2, 3]
        )
        XCTAssertEqual(
            FileTransferService.missingIndices(
                ranges: [UploadStatus.ChunkRange(start: 3, end: 99)],
                chunkCount: 5,
                receivedChunks: 3
            ),
            [3, 4]
        )
    }

    func testResolutionPresets() throws {
        XCTAssertNil(try JobValidation.resolutionEdges(for: "source"))
        XCTAssertEqual(try JobValidation.resolutionEdges(for: "1080p")?.long, 1920)
        XCTAssertEqual(try JobValidation.resolutionEdges(for: "1080p")?.short, 1080)
        XCTAssertEqual(try JobValidation.resolutionEdges(for: "1280x720")?.long, 1280)
        XCTAssertThrowsError(try JobValidation.resolutionEdges(for: "999p"))
    }

    func testFormatting() {
        XCTAssertEqual(Format.percent(0.456), "46%")
        XCTAssertEqual(Format.percent(1.5), "100%")
        XCTAssertEqual(Format.speed(2.345), "2.35x")
        XCTAssertEqual(Format.eta(45), "45s")
        XCTAssertEqual(Format.eta(125), "2m 05s")
    }

    @MainActor
    func testAppearanceModes() {
        XCTAssertNil(AppearanceMode.system.colorScheme)
        XCTAssertEqual(AppearanceMode.light.colorScheme, .light)
        XCTAssertEqual(AppearanceMode.dark.colorScheme, .dark)
        XCTAssertEqual(AppearanceMode.allCases.map(\.label), ["Automatic", "Day", "Dark"])
    }

    @MainActor
    func testAppearanceReadsFromDefaults() {
        let suiteName = "rendernode.tests.appearance.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create a test defaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(AppSettings(defaults: defaults).appearance, .dark)

        defaults.set(AppearanceMode.light.rawValue, forKey: "rendernode.settings.appearance")
        XCTAssertEqual(AppSettings(defaults: defaults).appearance, .light)

        defaults.set(AppearanceMode.system.rawValue, forKey: "rendernode.settings.appearance")
        XCTAssertEqual(AppSettings(defaults: defaults).appearance, .system)

        defaults.set("unsupported", forKey: "rendernode.settings.appearance")
        XCTAssertEqual(AppSettings(defaults: defaults).appearance, .dark)
    }

    func testActivityPhaseMapping() {
        typealias Phase = JobActivityAttributes.ContentState.Phase
        XCTAssertEqual(Phase(stage: "downloading"), .receiving)
        XCTAssertEqual(Phase(stage: "validating"), .encoding)
        XCTAssertEqual(Phase(stage: "encoding"), .encoding)
        XCTAssertEqual(Phase(stage: "verifying"), .verifying)
        XCTAssertEqual(Phase(stage: "uploading"), .uploading)
        XCTAssertEqual(Phase(stage: "unknown"), .encoding)

        XCTAssertEqual(Phase(recordState: "completed"), .completed)
        XCTAssertEqual(Phase(recordState: "failed"), .failed)
        XCTAssertEqual(Phase(recordState: "canceled"), .canceled)
        XCTAssertEqual(Phase(recordState: "interrupted"), .interrupted)
        XCTAssertEqual(Phase(recordState: "anything-else"), .interrupted)

        XCTAssertEqual(Phase.receiving.stageIndex, 0)
        XCTAssertEqual(Phase.encoding.stageIndex, 1)
        XCTAssertEqual(Phase.verifying.stageIndex, 2)
        XCTAssertEqual(Phase.uploading.stageIndex, 3)
        XCTAssertEqual(Phase.completed.stageIndex, 3)
        XCTAssertEqual(Phase.encoding.label, "Encoding")
        XCTAssertEqual(Phase.interrupted.label, "Interrupted")
    }

    func testActivityContentStateActivityFlags() {
        let running = JobActivityAttributes.ContentState(
            phase: .encoding,
            overall: 0.5,
            encodedSeconds: 10,
            totalSeconds: 20,
            speed: 1.2,
            etaSeconds: 8,
            note: nil,
            updatedAt: Date()
        )
        XCTAssertTrue(running.isActive)

        var finished = running
        finished.phase = .completed
        XCTAssertFalse(finished.isActive)
    }

    func testActivityFormatting() {
        XCTAssertEqual(JobActivityFormat.timecode(3723), "01:02:03")
        XCTAssertEqual(JobActivityFormat.timecode(nil), "--:--:--")
        XCTAssertEqual(JobActivityFormat.percent(0.456), "46%")
        XCTAssertEqual(JobActivityFormat.speed(1.5), "1.50x")
        XCTAssertEqual(JobActivityFormat.speed(nil), "—")
        XCTAssertEqual(JobActivityFormat.eta(45), "45s")
        XCTAssertEqual(JobActivityFormat.eta(125), "2m 05s")
        XCTAssertEqual(JobActivityFormat.eta(3_900), "1h 05m")
    }

    @MainActor
    func testLiveActivitySettingReadsFromDefaults() {
        let suiteName = "rendernode.tests.liveactivity.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create a test defaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(AppSettings(defaults: defaults).liveActivityEnabled)

        defaults.set(false, forKey: "rendernode.settings.liveActivity")
        XCTAssertFalse(AppSettings(defaults: defaults).liveActivityEnabled)
    }

    @MainActor
    func testBackgroundKeepAliveSettingReadsFromDefaults() {
        let suiteName = "rendernode.tests.background.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create a test defaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(AppSettings(defaults: defaults).backgroundKeepAlive)

        defaults.set(false, forKey: "rendernode.settings.backgroundKeepAlive")
        XCTAssertFalse(AppSettings(defaults: defaults).backgroundKeepAlive)
    }

    @MainActor
    func testSilentWaveIsValidLoopableSilence() {
        let wave = BackgroundKeeper.silentWave
        XCTAssertEqual(String(data: wave.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wave[8..<12], encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wave[12..<16], encoding: .ascii), "fmt ")
        XCTAssertEqual(String(data: wave[36..<40], encoding: .ascii), "data")

        let dataSize = UInt32(wave.count - 44)
        XCTAssertGreaterThan(dataSize, 1_000)
        let declaredData = wave[40..<44].enumerated().reduce(UInt32(0)) { value, pair in
            value | UInt32(pair.element) << UInt32(pair.offset * 8)
        }
        XCTAssertEqual(declaredData, dataSize)
        XCTAssertTrue(wave.dropFirst(44).allSatisfy { $0 == 0 })
    }

    func testContinuedProcessingStageLabels() {
        XCTAssertEqual(ContinuedProcessingCoordinator.stageLabel(for: "downloading"), "Receiving input")
        XCTAssertEqual(ContinuedProcessingCoordinator.stageLabel(for: "validating"), "Validating media")
        XCTAssertEqual(ContinuedProcessingCoordinator.stageLabel(for: "encoding"), "Encoding")
        XCTAssertEqual(ContinuedProcessingCoordinator.stageLabel(for: "verifying"), "Verifying output")
        XCTAssertEqual(ContinuedProcessingCoordinator.stageLabel(for: "uploading"), "Uploading output")
    }

    func testContinuedProcessingProgressUnits() {
        XCTAssertEqual(ContinuedProcessingCoordinator.units(for: 0), 0)
        XCTAssertEqual(ContinuedProcessingCoordinator.units(for: 0.426), 426)
        XCTAssertEqual(ContinuedProcessingCoordinator.units(for: 1.5), 1_000)
        XCTAssertEqual(ContinuedProcessingCoordinator.units(for: -0.2), 0)
        XCTAssertEqual(ContinuedProcessingCoordinator.units(for: .nan), 0)
    }
}
