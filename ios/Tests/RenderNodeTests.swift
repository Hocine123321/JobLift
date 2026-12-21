import XCTest
import SwiftUI
import CoreGraphics
import UIKit
import Compression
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

    // MARK: - Web jobs

    func testWebShotSpecDefaults() throws {
        let spec = try WebShotSpec(spec: ["url": .string("https://example.com/map/index.html")])
        XCTAssertEqual(spec.width, 1280)
        XCTAssertEqual(spec.height, 800)
        XCTAssertEqual(spec.scale, 1.0)
        XCTAssertEqual(spec.waitMilliseconds, 1500)
        XCTAssertFalse(spec.fullPage)
        XCTAssertEqual(spec.format, .png)
        XCTAssertEqual(spec.quality, 85)
        XCTAssertEqual(spec.outputKind, "png")
        XCTAssertEqual(spec.scaledWidth, 1280)
        XCTAssertEqual(spec.scaledHeight, 800)

        let jpeg = try WebShotSpec(spec: [
            "url": .string("https://example.com/"),
            "width": .number(1000),
            "height": .number(500),
            "scale": .number(2),
            "wait_ms": .number(0),
            "full_page": .bool(true),
            "format": .string("jpeg"),
            "quality": .number(90),
        ])
        XCTAssertEqual(jpeg.scaledWidth, 2000)
        XCTAssertEqual(jpeg.scaledHeight, 1000)
        XCTAssertEqual(jpeg.format.fileExtension, "jpg")
        XCTAssertEqual(jpeg.outputKind, "jpeg")
        XCTAssertEqual(jpeg.quality, 90)
        XCTAssertTrue(jpeg.fullPage)
    }

    func testWebShotSpecRejectsBadInput() {
        func fails(_ spec: [String: JSONValue]) -> Bool {
            do {
                _ = try WebShotSpec(spec: spec)
                return false
            } catch is JobFailure {
                return true
            } catch {
                return false
            }
        }
        let url = JSONValue.string("https://example.com/")
        XCTAssertTrue(fails([:]))
        XCTAssertTrue(fails(["url": .string("ftp://example.com")]))
        XCTAssertTrue(fails(["url": .string("https://example.com/a b")]))
        XCTAssertTrue(fails(["url": url, "width": .number(63)]))
        XCTAssertTrue(fails(["url": url, "width": .number(4097)]))
        XCTAssertTrue(fails(["url": url, "scale": .number(0.5)]))
        XCTAssertTrue(fails(["url": url, "scale": .number(4)]))
        XCTAssertTrue(fails(["url": url, "scale": .bool(true)]))
        XCTAssertTrue(fails(["url": url, "format": .string("png"), "quality": .number(80)]))
        XCTAssertTrue(fails(["url": url, "format": .string("webp")]))
        XCTAssertTrue(fails(["url": url, "format": .string("jpeg"), "quality": .number(0)]))
        XCTAssertTrue(fails(["url": url, "zoom": .number(2)]))
        XCTAssertTrue(fails(["url": url, "width": .number(4096), "scale": .number(3)]))
        XCTAssertTrue(fails([
            "url": url,
            "width": .number(4096),
            "height": .number(4096),
            "scale": .number(2),
        ]))
        XCTAssertTrue(fails(["url": url, "wait_ms": .number(30_001)]))
        XCTAssertTrue(fails(["url": url, "full_page": .string("yes")]))
        XCTAssertFalse(fails([
            "url": url,
            "width": .number(4096),
            "height": .number(2160),
            "scale": .number(2),
        ]))
    }

    func testServeAndViewSpecs() throws {
        let serve = try ServeSpec(spec: [:])
        XCTAssertEqual(serve.serveSeconds, 600)
        XCTAssertNil(serve.port)
        XCTAssertEqual(serve.index, "index.html")

        let custom = try ServeSpec(spec: [
            "serve_seconds": .number(120),
            "port": .number(8080),
            "index": .string("app/index.html"),
        ])
        XCTAssertEqual(custom.serveSeconds, 120)
        XCTAssertEqual(custom.port, 8080)
        XCTAssertEqual(custom.index, "app/index.html")

        XCTAssertThrowsError(try ServeSpec(spec: ["serve_seconds": .number(5)]))
        XCTAssertThrowsError(try ServeSpec(spec: ["port": .number(80)]))
        XCTAssertThrowsError(try ServeSpec(spec: ["port": .number(70_000)]))
        XCTAssertThrowsError(try ServeSpec(spec: ["index": .string("../index.html")]))
        XCTAssertThrowsError(try ServeSpec(spec: ["index": .string("/index.html")]))
        XCTAssertThrowsError(try ServeSpec(spec: ["index": .string("a\\b")]))
        XCTAssertThrowsError(try ServeSpec(spec: ["extra": .bool(true)]))

        XCTAssertThrowsError(try SiteSpecValidation.relativePath("a//b", name: "index"))
        XCTAssertThrowsError(try SiteSpecValidation.relativePath("C:index.html", name: "index"))
        XCTAssertThrowsError(try SiteSpecValidation.relativePath("", name: "index"))
        XCTAssertThrowsError(try SiteSpecValidation.relativePath("a/./b", name: "index"))
        XCTAssertEqual(try SiteSpecValidation.relativePath(" app/index.html ", name: "index"), "app/index.html")

        let view = try ViewSpec(spec: ["url": .string("http://example.com/")])
        XCTAssertEqual(view.url.absoluteString, "http://example.com/")
        XCTAssertThrowsError(try ViewSpec(spec: [
            "url": .string("https://example.com/"),
            "width": .number(10),
        ]))
        XCTAssertThrowsError(try ViewSpec(spec: [:]))
    }

    func testZipEntryNameSafety() {
        for name in ["a/../b", "/abs", "a\\b", "a//b", "C:a", "./a", "", "a/./b", ".."] {
            XCTAssertThrowsError(try ZipArchive.validateEntryName(name), name)
        }
        for name in ["index.html", "src/main.js", "dir/", "a b/c.png"] {
            XCTAssertNoThrow(try ZipArchive.validateEntryName(name), name)
        }
    }

    func testCRC32Checksum() {
        XCTAssertEqual(CRC32.checksum(Data("123456789".utf8)), 0xCBF43926)
        let first = Data("hello ".utf8)
        let second = Data("world".utf8)
        XCTAssertEqual(
            CRC32.checksum(second, seed: CRC32.checksum(first)),
            CRC32.checksum(first + second)
        )
    }

    func testZipWriterAndExtractorRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rendernode-zip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let zipURL = directory.appendingPathComponent("out.zip")
        let payload = Data((0..<70_000).map { UInt8($0 % 251) })
        let entries = [
            ZipEntry(name: "manifest.json", data: Data("{\"count\":1}".utf8)),
            ZipEntry(name: "shots/001.png", data: payload),
        ]
        try ZipWriter.write(entries: entries, to: zipURL)
        let extractedDir = directory.appendingPathComponent("out", isDirectory: true)
        let names = try ZipExtractor.extract(zipURL: zipURL, to: extractedDir)
        XCTAssertEqual(names.sorted(), ["manifest.json", "shots/001.png"])
        XCTAssertEqual(
            try Data(contentsOf: extractedDir.appendingPathComponent("manifest.json")),
            Data("{\"count\":1}".utf8)
        )
        XCTAssertEqual(
            try Data(contentsOf: extractedDir.appendingPathComponent("shots/001.png")),
            payload
        )
    }

    func testZipExtractorInflatesDeflateEntries() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rendernode-deflate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let raw = Data(String(repeating: "job the map and render it; ", count: 400).utf8)
        let compressed = try deflateRaw(raw)
        let zipData = makeRawZip(
            name: "index.html",
            method: 8,
            crc: CRC32.checksum(raw),
            compressed: compressed,
            uncompressedSize: UInt32(raw.count)
        )
        let zipURL = directory.appendingPathComponent("site.zip")
        try zipData.write(to: zipURL)
        let extractedDir = directory.appendingPathComponent("site", isDirectory: true)
        let names = try ZipExtractor.extract(zipURL: zipURL, to: extractedDir)
        XCTAssertEqual(names, ["index.html"])
        XCTAssertEqual(try Data(contentsOf: extractedDir.appendingPathComponent("index.html")), raw)
    }

    func testSiteServerMimeTypes() {
        XCTAssertEqual(LocalSiteServer.mimeType(forPath: "index.html"), "text/html; charset=utf-8")
        XCTAssertEqual(LocalSiteServer.mimeType(forPath: "src/main.JS"), "text/javascript; charset=utf-8")
        XCTAssertEqual(LocalSiteServer.mimeType(forPath: "scene.glb"), "model/gltf-binary")
        XCTAssertEqual(LocalSiteServer.mimeType(forPath: "map.wasm"), "application/wasm")
        XCTAssertEqual(LocalSiteServer.mimeType(forPath: "unknown.file"), "application/octet-stream")
    }

    func testWebStageLabelsAndActivityPhases() {
        XCTAssertEqual(ContinuedProcessingCoordinator.stageLabel(for: "loading"), "Loading page")
        XCTAssertEqual(ContinuedProcessingCoordinator.stageLabel(for: "capturing"), "Capturing")
        XCTAssertEqual(ContinuedProcessingCoordinator.stageLabel(for: "serving"), "Serving site")
        XCTAssertEqual(ContinuedProcessingCoordinator.stageLabel(for: "viewing"), "Viewing page")
        typealias Phase = JobActivityAttributes.ContentState.Phase
        XCTAssertEqual(Phase(stage: "loading"), .loading)
        XCTAssertEqual(Phase(stage: "capturing"), .capturing)
        XCTAssertEqual(Phase(stage: "serving"), .serving)
        XCTAssertEqual(Phase(stage: "viewing"), .viewing)
        let activeState = JobActivityAttributes.ContentState(
            phase: .serving,
            overall: 0.5,
            encodedSeconds: nil,
            totalSeconds: nil,
            speed: nil,
            etaSeconds: nil,
            note: nil,
            updatedAt: Date()
        )
        XCTAssertTrue(activeState.isActive)
        XCTAssertEqual(Phase.loading.stageIndex, 1)
        XCTAssertEqual(Phase.loading.webStageIndex, 0)
        XCTAssertEqual(Phase.capturing.webStageIndex, 1)
        XCTAssertEqual(Phase.serving.webStageIndex, 1)
        XCTAssertEqual(Phase.verifying.webStageIndex, 1)
        XCTAssertEqual(Phase.uploading.webStageIndex, 2)
        XCTAssertEqual(Phase.completed.webStageIndex, 2)
        XCTAssertEqual(Phase.loading.label, "Loading")
        XCTAssertEqual(WebJobKind.webShot.statusLine(stage: "capturing", servedUrl: nil), "Capturing page")
        XCTAssertEqual(
            WebJobKind.serve.statusLine(stage: "serving", servedUrl: "http://192.168.1.50:8080/"),
            "http://192.168.1.50:8080/"
        )
        XCTAssertEqual(WebJobKind.view.statusLine(stage: "viewing", servedUrl: nil), "Waiting for captures")
    }

    func testJobSummaryDecodesWebFieldsAndStages() throws {
        let json = """
        {"id":"job12345678","state":"processing","stage":"serving","job_type":"serve",
         "codec":"none","resolution":"source","output_kind":"json",
         "served_url":"http://192.168.1.50:8080/",
         "spec":{"serve_seconds":120,"port":8080,"index":"index.html"},
         "output":{"name":"site-access.json","size_bytes":null,"sha256":null,"available":false,"url":null}}
        """
        let job = try JSONDecoder().decode(JobSummary.self, from: Data(json.utf8))
        XCTAssertEqual(job.jobType, "serve")
        XCTAssertEqual(job.webKind, .serve)
        XCTAssertTrue(job.isWebJob)
        XCTAssertEqual(job.outputKindValue, "json")
        XCTAssertEqual(job.servedUrl, "http://192.168.1.50:8080/")
        XCTAssertEqual(job.spec?["port"]?.numberValue, 8080)
        XCTAssertEqual(job.spec?["index"]?.stringValue, "index.html")
        XCTAssertEqual(job.stageLabel, "Serving site")

        func label(_ stage: String) throws -> String {
            let body = "{\"id\":\"x\",\"state\":\"processing\",\"stage\":\"\(stage)\",\"job_type\":\"web_shot\"}"
            return try JSONDecoder().decode(JobSummary.self, from: Data(body.utf8)).stageLabel
        }
        XCTAssertEqual(try label("loading"), "Loading page")
        XCTAssertEqual(try label("capturing"), "Capturing")
        XCTAssertEqual(try label("serving"), "Serving site")
        XCTAssertEqual(try label("viewing"), "Viewing")
    }

    func testProgressRequestEncodesServedUrl() throws {
        let request = ProgressRequest(
            progress: 0.5,
            stage: "serving",
            stageProgress: 0.5,
            encodedSeconds: nil,
            totalSeconds: nil,
            speed: nil,
            etaSeconds: 30,
            uploadedBytes: nil,
            outputBytes: nil,
            servedUrl: "http://192.168.1.50:8080/"
        )
        let data = try JSONEncoder().encode(request)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(object?["served_url"] as? String, "http://192.168.1.50:8080/")
        XCTAssertEqual(object?["stage"] as? String, "serving")
        let decoded = try JSONDecoder().decode(ProgressRequest.self, from: data)
        XCTAssertEqual(decoded.servedUrl, "http://192.168.1.50:8080/")
    }

    func testWorkerCapabilitiesEncodeWebFlags() throws {
        let capabilities = WorkerCapabilities(
            codecs: [:],
            encoders: [],
            supportsMux: true,
            supportsShot: true,
            supportsServe: false,
            supportsView: true,
            hardwareEncodingMode: "prefer",
            hardwareOnly: false,
            maxLongEdge: nil,
            maxShortEdge: nil,
            preferredCodec: nil,
            thermalState: nil,
            lowPowerMode: false,
            deviceModel: nil,
            osVersion: nil,
            appVersion: nil
        )
        let data = try JSONEncoder().encode(capabilities)
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(object?["supports_shot"] as? Bool, true)
        XCTAssertEqual(object?["supports_serve"] as? Bool, false)
        XCTAssertEqual(object?["supports_view"] as? Bool, true)
    }

    func testBlankRasterDetection() {
        let blank = Data([
            10, 20, 30, 255, 10, 20, 30, 255,
            10, 20, 30, 255, 10, 20, 30, 255,
        ])
        XCTAssertTrue(WebsiteShotRunner.isUniformRGBA(blank, width: 2, height: 2))
        var varied = blank
        varied[4] = 200
        XCTAssertFalse(WebsiteShotRunner.isUniformRGBA(varied, width: 2, height: 2))
        XCTAssertTrue(WebsiteShotRunner.isUniformRGBA(Data(), width: 0, height: 0))
    }

    func testNearBlankRasterDetection() {
        let nearBlack = Data([
            0, 0, 0, 255, 0, 0, 2, 255,
            0, 1, 0, 255, 2, 0, 0, 255,
        ])
        XCTAssertTrue(WebsiteShotRunner.isNearlyUniformRGBA(nearBlack, width: 2, height: 2))
        var page = Data(repeating: 255, count: 4 * 4 * 4)
        page[0] = 0
        page[1] = 0
        page[2] = 0
        XCTAssertFalse(WebsiteShotRunner.isNearlyUniformRGBA(page, width: 4, height: 4))
        XCTAssertTrue(WebsiteShotRunner.isNearlyUniformRGBA(Data(), width: 0, height: 0))
    }

    func testLoadFailureMessageDescribesUrlStageAndReason() {
        let url = URL(string: "https://example.com/map/index.html")!
        let timedOut = NSError(
            domain: NSURLErrorDomain,
            code: -1001,
            userInfo: [NSLocalizedDescriptionKey: "The request timed out."]
        )
        let message = WebsiteShotRunner.describeLoadFailure(
            url: url,
            error: timedOut,
            stage: "provisional navigation",
            httpStatus: nil
        )
        XCTAssertTrue(message.contains("https://example.com/map/index.html"))
        XCTAssertTrue(message.contains("provisional navigation"))
        XCTAssertTrue(message.contains("-1001"))
        XCTAssertTrue(message.contains("local network"))

        let interrupted = NSError(
            domain: "WebKitErrorDomain",
            code: 102,
            userInfo: [NSLocalizedDescriptionKey: "Frame load interrupted"]
        )
        let withStatus = WebsiteShotRunner.describeLoadFailure(
            url: url,
            error: interrupted,
            stage: "navigation",
            httpStatus: 403
        )
        XCTAssertTrue(withStatus.contains("HTTP 403"))
        XCTAssertTrue(withStatus.contains("WebKitErrorDomain 102"))
    }

    func testFullPageCaptureCaps() {
        let spec = try! WebShotSpec(spec: [
            "url": .string("https://example.com/"),
            "width": .number(800),
            "height": .number(600),
            "scale": .number(2),
            "full_page": .bool(true),
        ])
        XCTAssertEqual(WebsiteShotRunner.maxOutputHeightPixels(for: spec), 16_384)
        XCTAssertEqual(WebsiteShotRunner.maxContentHeight(for: spec), 8_192)
        let wide = try! WebShotSpec(spec: [
            "url": .string("https://example.com/"),
            "width": .number(4096),
            "height": .number(2160),
            "scale": .number(2),
            "full_page": .bool(true),
        ])
        XCTAssertEqual(WebsiteShotRunner.maxOutputHeightPixels(for: wide), 7_812)
        XCTAssertEqual(WebsiteShotRunner.maxContentHeight(for: wide), 3_906)
    }

    @MainActor
    func testBlankImageDetection() {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 8, height: 8)
        let solid = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor(red: 0.2, green: 0.3, blue: 0.4, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        XCTAssertTrue(WebsiteShotRunner.isBlank(solid))
        let varied = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.black.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        XCTAssertFalse(WebsiteShotRunner.isBlank(varied))
        let nearBlack = UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor(white: 0.008, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        XCTAssertTrue(WebsiteShotRunner.isBlank(nearBlack))
    }

    func testWebShotActionsHeadersAndCookiesValidation() throws {
        let spec = try WebShotSpec(spec: [
            "url": .string("https://example.com/"),
            "actions": .array([
                .object(["type": .string("wait"), "ms": .number(100)]),
                .object(["type": .string("wait_for_selector"), "selector": .string("#app")]),
                .object(["type": .string("click"), "selector": .string("button.go")]),
                .object([
                    "type": .string("type"),
                    "selector": .string("input[name=q]"),
                    "text": .string("map"),
                ]),
                .object(["type": .string("scroll"), "y": .number(200)]),
                .object(["type": .string("eval"), "script": .string("document.title")]),
            ]),
            "headers": .object([
                "Authorization": .string("Bearer token"),
                "X-Map": .string("city"),
            ]),
            "cookies": .array([
                .object([
                    "name": .string("session"),
                    "value": .string("abc"),
                    "domain": .string(".example.com"),
                    "path": .string("/"),
                    "secure": .bool(true),
                ]),
            ]),
            "capture_console": .bool(true),
            "capture_network": .bool(true),
        ])
        XCTAssertEqual(spec.actions.map(\.kind), [
            .wait, .waitForSelector, .click, .type, .scroll, .eval,
        ])
        XCTAssertEqual(spec.actions[1].timeoutMilliseconds, 5000)
        XCTAssertEqual(spec.actions[4].x, 0)
        XCTAssertEqual(spec.actions[4].y, 200)
        XCTAssertEqual(spec.headers["X-Map"], "city")
        XCTAssertEqual(spec.cookies, [
            WebCookie(name: "session", value: "abc", domain: "example.com", path: "/", secure: true),
        ])
        XCTAssertTrue(spec.captureConsole)
        XCTAssertTrue(spec.captureNetwork)

        let request = WebsiteShotRunner.makeRequest(spec: spec)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Map"), "city")
        XCTAssertEqual(request.url?.absoluteString, "https://example.com/")

        func fails(_ value: [String: JSONValue]) -> Bool {
            do {
                var full = value
                full["url"] = .string("https://example.com/")
                _ = try WebShotSpec(spec: full)
                return false
            } catch is JobFailure {
                return true
            } catch {
                return false
            }
        }
        XCTAssertTrue(fails(["actions": .string("click")]))
        XCTAssertTrue(fails(["actions": .array([.object(["type": .string("tap")])])]))
        XCTAssertTrue(fails(["actions": .array([
            .object(["type": .string("click"), "selector": .string("")]),
        ])]))
        XCTAssertTrue(fails(["actions": .array([
            .object(["type": .string("wait"), "ms": .number(-1)]),
        ])]))
        XCTAssertTrue(fails(["actions": .array([.object(["type": .string("wait")])])]))
        XCTAssertTrue(fails(["actions": .array([
            .object(["type": .string("click"), "selector": .string("#a"), "extra": .number(1)]),
        ])]))
        XCTAssertTrue(fails(["actions": .array([
            .object([
                "type": .string("type"),
                "selector": .string("#a"),
                "text": .number(5),
            ]),
        ])]))
        XCTAssertTrue(fails(["actions": .array([
            .object(["type": .string("eval"), "script": .string("  ")]),
        ])]))
        XCTAssertTrue(fails(["headers": .object(["Host": .string("evil.example")])]))
        XCTAssertTrue(fails(["headers": .object(["Bad Header": .string("x")])]))
        XCTAssertTrue(fails(["headers": .object(["X-A": .string("line\nbreak")])]))
        XCTAssertTrue(fails(["cookies": .array([
            .object(["name": .string("bad name"), "value": .string("x")]),
        ])]))
        XCTAssertTrue(fails(["cookies": .array([
            .object([
                "name": .string("a"),
                "value": .string("x"),
                "path": .string("relative"),
            ]),
        ])]))
        XCTAssertTrue(fails(["cookies": .array([
            .object(["name": .string("a"), "value": .string("x"), "path": .null]),
        ])]))
        XCTAssertTrue(fails(["cookies": .array([
            .object(["name": .string("a"), "value": .string("x"), "domain": .string(".")]),
        ])]))
        XCTAssertTrue(fails(["cookies": .array([
            .object(["name": .string("a"), "value": .string("x"), "domain": .string("bad/host")]),
        ])]))
        XCTAssertTrue(fails(["cookies": .array([
            .object(["name": .string("a"), "value": .string("x"), "domain": .string("bad host")]),
        ])]))
        XCTAssertTrue(fails(["capture_console": .string("yes")]))
        XCTAssertTrue(fails(["width": .number(9.223372036854776e18)]))
        XCTAssertTrue(fails(["actions": .array([
            .object(["type": .string("wait"), "ms": .number(9.223372036854776e18)]),
        ])]))
        let nullDomain = try WebShotSpec(spec: [
            "url": .string("https://example.com/"),
            "cookies": .array([
                .object(["name": .string("a"), "value": .string("x"), "domain": .null]),
            ]),
        ])
        XCTAssertNil(nullDomain.cookies.first?.domain)
    }

    func testServeSpecTokenValidation() throws {
        let plain = try ServeSpec(spec: [:])
        XCTAssertNil(plain.token)
        let withToken = try ServeSpec(spec: ["token": .string("map-token_1234")])
        XCTAssertEqual(withToken.token, "map-token_1234")
        XCTAssertThrowsError(try ServeSpec(spec: ["token": .string("short")]))
        XCTAssertThrowsError(try ServeSpec(spec: ["token": .string("has space in it")]))
        XCTAssertThrowsError(try ServeSpec(spec: ["token": .number(12345678)]))
    }

    func testWebDiagnosticsHelpers() {
        XCTAssertEqual(WebsiteShotRunner.describeJSON("\"hello\""), "hello")
        XCTAssertEqual(WebsiteShotRunner.describeJSON("42"), "42")
        XCTAssertEqual(WebsiteShotRunner.describeJSON("true"), "true")
        XCTAssertEqual(WebsiteShotRunner.describeJSON("undefined"), "undefined")
        XCTAssertEqual(WebsiteShotRunner.describeJSON("1e30"), "1e+30")
        let huge: [String: JSONValue] = [
            "url": .string("https://example.com/"),
            "console": .string(String(repeating: "x", count: 40_000)),
            "resources": .string(String(repeating: "y", count: 40_000)),
        ]
        let bounded = WebsiteShotRunner.boundedDiagnostics(huge)
        XCTAssertEqual(bounded?["url"], .string("https://example.com/"))
        XCTAssertNil(bounded?["console"])
        XCTAssertTrue(WebsiteShotRunner.consoleScript.contains("__jobliftConsole"))
        XCTAssertTrue(WebsiteShotRunner.resourceScript.contains("performance.getEntriesByType"))
    }

    func testSiteServerLoggedPathsStripTokenAndQuery() {
        let token = "map-token_1234"
        XCTAssertEqual(
            LocalSiteServer.loggedPath(rawTarget: "/\(token)/index.html?x=1", token: token),
            "/index.html"
        )
        XCTAssertEqual(
            LocalSiteServer.loggedPath(rawTarget: "/\(token)/", token: token),
            "/"
        )
        XCTAssertEqual(
            LocalSiteServer.loggedPath(rawTarget: "/\(token)", token: token),
            "/"
        )
        XCTAssertEqual(
            LocalSiteServer.loggedPath(rawTarget: "/\(token)extra/a", token: token),
            "/"
        )
        XCTAssertEqual(
            LocalSiteServer.loggedPath(rawTarget: "/a%20b?q=1", token: nil),
            "/a b"
        )
        XCTAssertEqual(
            LocalSiteServer.loggedPath(rawTarget: "/%ZZ", token: nil),
            "/"
        )
        XCTAssertEqual(
            LocalSiteServer.loggedPath(rawTarget: "http://host/x", token: nil),
            "/"
        )
    }

    @MainActor
    func testWebJobSettingsDefaultAndPersist() {
        let suiteName = "rendernode.tests.web.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create a test defaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let fresh = AppSettings(defaults: defaults)
        XCTAssertTrue(fresh.allowWebShots)
        XCTAssertTrue(fresh.allowSiteServe)
        XCTAssertTrue(fresh.allowSiteView)
        defaults.set(false, forKey: "rendernode.settings.allowWebShots")
        defaults.set(false, forKey: "rendernode.settings.allowSiteServe")
        defaults.set(false, forKey: "rendernode.settings.allowSiteView")
        let loaded = AppSettings(defaults: defaults)
        XCTAssertFalse(loaded.allowWebShots)
        XCTAssertFalse(loaded.allowSiteServe)
        XCTAssertFalse(loaded.allowSiteView)
    }
}

private func deflateRaw(_ data: Data) throws -> Data {
    let capacity = max(1024, data.count + 64 * 1024)
    var output = Data(count: capacity)
    let written: Int = data.withUnsafeBytes { input in
        output.withUnsafeMutableBytes { out in
            guard let source = input.bindMemory(to: UInt8.self).baseAddress,
                  let destination = out.bindMemory(to: UInt8.self).baseAddress else {
                return 0
            }
            return compression_encode_buffer(
                destination,
                capacity,
                source,
                data.count,
                nil,
                COMPRESSION_ZLIB
            )
        }
    }
    guard written > 0 else {
        throw NSError(domain: "RenderNodeTests", code: 1)
    }
    return output.prefix(written)
}

private func makeRawZip(
    name: String,
    method: UInt16,
    crc: UInt32,
    compressed: Data,
    uncompressedSize: UInt32
) -> Data {
    let nameData = Data(name.utf8)
    var local = Data()
    local.appendTestLE32(0x04034b50)
    local.appendTestLE16(20)
    local.appendTestLE16(0x0800)
    local.appendTestLE16(method)
    local.appendTestLE16(0)
    local.appendTestLE16(0x21)
    local.appendTestLE32(crc)
    local.appendTestLE32(UInt32(compressed.count))
    local.appendTestLE32(uncompressedSize)
    local.appendTestLE16(UInt16(nameData.count))
    local.appendTestLE16(0)
    local.append(nameData)
    local.append(compressed)

    var central = Data()
    central.appendTestLE32(0x02014b50)
    central.appendTestLE16(0x0314)
    central.appendTestLE16(20)
    central.appendTestLE16(0x0800)
    central.appendTestLE16(method)
    central.appendTestLE16(0)
    central.appendTestLE16(0x21)
    central.appendTestLE32(crc)
    central.appendTestLE32(UInt32(compressed.count))
    central.appendTestLE32(uncompressedSize)
    central.appendTestLE16(UInt16(nameData.count))
    central.appendTestLE16(0)
    central.appendTestLE16(0)
    central.appendTestLE16(0)
    central.appendTestLE16(0)
    central.appendTestLE32(UInt32(0o100644) << 16)
    central.appendTestLE32(0)
    central.append(nameData)

    var eocd = Data()
    eocd.appendTestLE32(0x06054b50)
    eocd.appendTestLE16(0)
    eocd.appendTestLE16(0)
    eocd.appendTestLE16(1)
    eocd.appendTestLE16(1)
    eocd.appendTestLE32(UInt32(central.count))
    eocd.appendTestLE32(UInt32(local.count))
    eocd.appendTestLE16(0)
    return local + central + eocd
}

private extension Data {
    mutating func appendTestLE16(_ value: UInt16) {
        append(UInt8(truncatingIfNeeded: value))
        append(UInt8(truncatingIfNeeded: value >> 8))
    }

    mutating func appendTestLE32(_ value: UInt32) {
        append(UInt8(truncatingIfNeeded: value))
        append(UInt8(truncatingIfNeeded: value >> 8))
        append(UInt8(truncatingIfNeeded: value >> 16))
        append(UInt8(truncatingIfNeeded: value >> 24))
    }
}
