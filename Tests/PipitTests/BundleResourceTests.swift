import Foundation
import Testing

@Suite("Bundle resources")
struct BundleResourceTests {
    private struct Result {
        var status: Int32
        var output: String
    }

    private func locate(_ folder: String, in bundle: URL) throws -> Result {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/bundle-resource-path.sh")
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, bundle.path, folder]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return Result(
            status: process.terminationStatus,
            output: String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        )
    }

    @Test(
        "the bundler finds a resource folder in either SwiftPM resource layout",
        arguments: ["EchoModels", "AlignerTokenizer"], ["", "Contents/Resources/"])
    func findsResources(_ folder: String, _ prefix: String) throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent(prefix + folder, isDirectory: true)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        let result = try locate(folder, in: root)
        #expect(result.status == 0)
        #expect(result.output == models.path + "\n")
    }

    @Test("a missing resource folder stops packaging")
    func missingResourcesFail() throws {
        let root = try TestPaths.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try locate("EchoModels", in: root)
        #expect(result.status == 1)
        #expect(result.output.isEmpty)
    }
}
