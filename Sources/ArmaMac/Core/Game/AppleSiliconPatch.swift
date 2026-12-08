import CryptoKit
import Foundation

/// Fix for `ArmA3 AS Native.app` crashing at launch on macOS 27.
///
/// The Mac port's wrapper (Virtual Programs' eON) loads the Windows game binary and its
/// DLLs at a hard-coded address, `0x300000000`. On macOS 27 the arm64 dyld shared cache
/// grew past 7 GB and always covers that address, so the fixed mapping fails, a region
/// lookup returns NULL and the app dies with SIGSEGV at `0x10` before showing a window.
///
/// The fix moves the base to `0x7800000000`, which is free address space above the region
/// macOS reserves. Two values change:
///
/// - the `mov x0, #0x300000000` that sets up the module region, and
/// - the initial value of the module bump pointer in `__data`.
///
/// Editing the binary breaks its signature, so the bundle is re-signed ad hoc with the
/// entitlements it already had (JIT, unsigned executable memory, library validation off).
/// A Steam update or "Verify integrity" restores the original, and the launcher patches it
/// again the next time that build is started.
struct AppleSiliconPatch: Sendable {
    enum Status: Equatable, Sendable {
        /// Not the Apple Silicon build, or a macOS that does not need the fix.
        case notNeeded
        case needsPatch
        case patched
        /// A build whose bytes are not where this fix expects them. Left alone.
        case unknownBuild
    }

    enum PatchError: Error, LocalizedError {
        case gameRunning
        case unknownBuild
        case io(String)
        case codesign(String)

        var errorDescription: String? {
            switch self {
            case .gameRunning:
                "Quit Arma 3 before fixing the Apple Silicon build."
            case .unknownBuild:
                "This Arma 3 build is newer than the fix knows about, so it was left untouched. Use “Play Arma 3” (Intel) for now."
            case let .io(reason):
                "Could not edit the game: \(reason)"
            case let .codesign(reason):
                "Could not re-sign the game: \(reason)"
            }
        }
    }

    static let originalBase: UInt64 = 0x3_0000_0000
    static let patchedBase: UInt64 = 0x78_0000_0000

    /// File offsets in the known build (Mac port 2.22, eON 20241031.1).
    struct Layout: Sendable {
        var codeOffset: UInt64
        var dataOffset: UInt64
    }

    static let knownLayouts: [Layout] = [
        Layout(codeOffset: 0x59A38, dataOffset: 0x1CD8728),
    ]

    /// `movz x0, #imm16, lsl #32`.
    static func movzX0LSL32(_ base: UInt64) -> UInt32 {
        0xD2C0_0000 | UInt32((base >> 32) & 0xFFFF) << 5
    }

    var bundle: URL
    var binary: URL { bundle.appending(path: "Contents/MacOS/ArmA3 AS Native") }

    /// macOS 27 is where the shared cache started covering the eON base address.
    static var systemNeedsPatch: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
    }

    static func forInstallation(_ installation: GameInstallation) -> AppleSiliconPatch? {
        installation.executables
            .first { $0.kind == .macOSAppleSilicon }
            .map { AppleSiliconPatch(bundle: $0.url) }
    }

    // MARK: - Status

    func status() -> Status {
        guard let layout = matchingLayout() else {
            return Self.systemNeedsPatch ? .unknownBuild : .notNeeded
        }
        switch layout.state {
        case .patched: return .patched
        case .original: return Self.systemNeedsPatch ? .needsPatch : .notNeeded
        }
    }

    private enum State { case original, patched }

    private func matchingLayout() -> (layout: Layout, state: State)? {
        guard let handle = try? FileHandle(forReadingFrom: binary) else { return nil }
        defer { try? handle.close() }

        for layout in Self.knownLayouts {
            guard let code = read(handle, at: layout.codeOffset, count: 4),
                  let data = read(handle, at: layout.dataOffset, count: 8)
            else { continue }
            let instruction = code.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            let pointer = data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
            if instruction == Self.movzX0LSL32(Self.patchedBase), pointer == Self.patchedBase {
                return (layout, .patched)
            }
            if instruction == Self.movzX0LSL32(Self.originalBase), pointer == Self.originalBase {
                return (layout, .original)
            }
        }
        return nil
    }

    private func read(_ handle: FileHandle, at offset: UInt64, count: Int) -> Data? {
        guard (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.read(upToCount: count), data.count == count
        else { return nil }
        return data
    }

    // MARK: - Applying

    /// Where untouched copies of every patched build are kept.
    static var backupDirectory: URL {
        AppPaths.supportDirectory.appending(path: "AppleSiliconPatch")
    }

    /// Patches and re-signs the bundle. Blocking: run it off the main thread.
    func apply() throws {
        guard !isGameRunning() else { throw PatchError.gameRunning }
        guard let (layout, state) = matchingLayout() else { throw PatchError.unknownBuild }
        if state == .patched { return }

        let fileManager = FileManager.default
        try? fileManager.createDirectory(
            at: Self.backupDirectory, withIntermediateDirectories: true
        )

        // Entitlements first: they are read from the signature the edit is about to break.
        let entitlements = Self.backupDirectory.appending(path: "entitlements.plist")
        let extracted = try runTool(
            "/usr/bin/codesign",
            ["-d", "--entitlements", "-", "--xml", bundle.path(percentEncoded: false)]
        )
        if extracted.status == 0, let start = extracted.output.range(of: "<?xml") {
            try Data(extracted.output[start.lowerBound...].utf8)
                .write(to: entitlements, options: .atomic)
        } else if !fileManager.fileExists(atPath: entitlements.path(percentEncoded: false)) {
            try Data(Self.fallbackEntitlements.utf8).write(to: entitlements, options: .atomic)
        }

        var data: Data
        do { data = try Data(contentsOf: binary) } catch {
            throw PatchError.io(error.localizedDescription)
        }

        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let backup = Self.backupDirectory.appending(
            path: "ArmA3 AS Native.orig-\(digest.prefix(12))"
        )
        if !fileManager.fileExists(atPath: backup.path(percentEncoded: false)) {
            do { try data.write(to: backup) } catch {
                throw PatchError.io("backup failed: \(error.localizedDescription)")
            }
        }

        withUnsafeBytes(of: Self.movzX0LSL32(Self.patchedBase).littleEndian) { bytes in
            data.replaceSubrange(
                Int(layout.codeOffset)..<Int(layout.codeOffset) + 4, with: bytes
            )
        }
        withUnsafeBytes(of: Self.patchedBase.littleEndian) { bytes in
            data.replaceSubrange(
                Int(layout.dataOffset)..<Int(layout.dataOffset) + 8, with: bytes
            )
        }
        // In place, not atomically: replacing the file would drop its permissions.
        do {
            let handle = try FileHandle(forWritingTo: binary)
            defer { try? handle.close() }
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: data)
        } catch {
            throw PatchError.io(error.localizedDescription)
        }

        do {
            try resign(entitlements: entitlements)
        } catch {
            // A patched binary with a broken signature will not start at all; put the
            // original back so the game is no worse off than before.
            if let original = try? Data(contentsOf: backup),
               let handle = try? FileHandle(forWritingTo: binary) {
                try? handle.seek(toOffset: 0)
                try? handle.write(contentsOf: original)
                try? handle.close()
            }
            throw error
        }
    }

    /// exFAT drives keep extended attributes in `._*` files, which `codesign` refuses to
    /// seal. Clear them, then sign ad hoc with the hardened runtime the bundle had.
    private func resign(entitlements: URL) throws {
        let path = bundle.path(percentEncoded: false)
        if let enumerator = FileManager.default.enumerator(atPath: path) {
            for case let relative as String in enumerator
            where (relative as NSString).lastPathComponent.hasPrefix("._") {
                try? FileManager.default.removeItem(atPath: path + "/" + relative)
            }
        }
        _ = try? runTool("/usr/bin/xattr", ["-cr", path])

        let sign = try runTool("/usr/bin/codesign", [
            "--force", "--sign", "-", "--options", "runtime",
            "--entitlements", entitlements.path(percentEncoded: false), path,
        ])
        guard sign.status == 0 else { throw PatchError.codesign(sign.output) }
        let verify = try runTool("/usr/bin/codesign", ["--verify", path])
        guard verify.status == 0 else { throw PatchError.codesign(verify.output) }
    }

    private func isGameRunning() -> Bool {
        let target = binary.standardizedFileURL.resolvingSymlinksInPath()
        let result = try? runTool("/bin/ps", ["-axo", "comm="])
        return result?.output.split(separator: "\n").contains {
            URL(filePath: String($0)).standardizedFileURL.resolvingSymlinksInPath() == target
        } ?? false
    }

    private func runTool(_ tool: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        // stdout and stderr apart: `codesign -d` prints "Executable=…" on stderr, and mixing
        // it into the entitlements XML made the re-sign reject the file.
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        do { try process.run() } catch { throw PatchError.io(error.localizedDescription) }
        let stdout = output.fileHandleForReading.readDataToEndOfFile()
        let stderr = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: stdout, as: UTF8.self)
        return (
            process.terminationStatus,
            process.terminationStatus == 0 ? text : text + String(decoding: stderr, as: UTF8.self)
        )
    }

    /// What the 2.22 build ships with, in case its signature was already unreadable.
    private static let fallbackEntitlements = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>com.apple.security.cs.allow-dyld-environment-variables</key><true/>
        <key>com.apple.security.cs.allow-jit</key><true/>
        <key>com.apple.security.cs.disable-library-validation</key><true/>
        <key>com.apple.security.device.audio-input</key><true/>
        <key>com.apple.security.network.client</key><true/>
        <key>com.apple.security.network.server</key><true/>
    </dict>
    </plist>
    """
}
