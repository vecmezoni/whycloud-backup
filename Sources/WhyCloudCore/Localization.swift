#if SWIFT_PACKAGE
import CryptoKit
#endif
import Foundation

public extension Bundle {
    /// Resource bundle containing compiled `Localizable.strings` / `.stringsdict`
    /// across Xcode app builds (`Bundle.main`), SwiftBuild, and legacy SwiftPM (`native`) test runs.
    static let whyCloud: Bundle = {
        #if SWIFT_PACKAGE
        if Bundle.module.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: "en") != nil {
            return .module
        }
        if let compiled = compileCatalogFallback(from: .module) {
            return compiled
        }
        return .module
        #else
        return .main
        #endif
    }()
}

#if SWIFT_PACKAGE
private func compileCatalogFallback(from sourceBundle: Bundle) -> Bundle? {
    guard let catalogURL = sourceBundle.url(forResource: "Localizable", withExtension: "xcstrings"),
          let raw = try? Data(contentsOf: catalogURL)
    else {
        return nil
    }

    let digest = SHA256.hash(data: raw).prefix(8).map { String(format: "%02x", $0) }.joined()
    let cacheDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("whycloud-xcstrings-\(digest).bundle", isDirectory: true)
    let marker = cacheDir.appendingPathComponent("en.lproj/Localizable.strings")
    if FileManager.default.fileExists(atPath: marker.path), let cached = Bundle(url: cacheDir) {
        return cached
    }

    let stagingDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("whycloud-xcstrings-stage-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: stagingDir) }

    do {
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        proc.arguments = ["xcstringstool", "compile", catalogURL.path, "--output-directory", stagingDir.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }

        if !FileManager.default.fileExists(atPath: marker.path) {
            try? FileManager.default.moveItem(at: stagingDir, to: cacheDir)
        }
        pruneStaleCaches(keeping: cacheDir.lastPathComponent)
        return FileManager.default.fileExists(atPath: marker.path) ? Bundle(url: cacheDir) : nil
    } catch {
        return nil
    }
}

private func pruneStaleCaches(keeping currentName: String) {
    let tmp = FileManager.default.temporaryDirectory
    guard let entries = try? FileManager.default.contentsOfDirectory(
        at: tmp,
        includingPropertiesForKeys: nil,
        options: [.skipsHiddenFiles]
    ) else { return }
    for url in entries where url.lastPathComponent.hasPrefix("whycloud-xcstrings-")
        && url.lastPathComponent.hasSuffix(".bundle")
        && url.lastPathComponent != currentName
    {
        try? FileManager.default.removeItem(at: url)
    }
}
#endif
