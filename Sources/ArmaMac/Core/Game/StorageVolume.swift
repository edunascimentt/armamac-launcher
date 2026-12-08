import Foundation

/// The disk an Arma install (or a Steam library) lives on.
///
/// Arma 3 is ~45 GB, so it often sits on an external drive. The launcher needs to know that
/// to explain itself: an install that "disappeared" is usually a drive that is not plugged
/// in, and exFAT drives behave differently from the internal APFS disk.
struct StorageVolume: Hashable, Sendable {
    /// Mount point, e.g. `/` or `/Volumes/Beta 2TB`.
    var mountPoint: URL
    var name: String
    var isInternal: Bool
    var isEjectable: Bool
    /// "APFS", "ExFAT", "MS-DOS (FAT32)"…
    var fileSystem: String
    var availableBytes: Int64?
    var totalBytes: Int64?

    var isExternal: Bool { !isInternal || isEjectable }

    /// exFAT and FAT have no extended attributes, so macOS stores them in `._name`
    /// AppleDouble files. Those break code signatures and confuse some tools.
    var usesAppleDouble: Bool {
        let type = fileSystem.lowercased()
        return type.contains("fat") || type.contains("msdos")
    }

    /// "External · Beta 2TB · ExFAT"
    var summary: String {
        "\(isExternal ? "External drive" : "Internal disk") · \(name) · \(fileSystem)"
    }

    var symbol: String { isExternal ? "externaldrive.fill" : "internaldrive.fill" }

    /// Reads the volume holding `url`. Nil when the path is not reachable.
    init?(containing url: URL) {
        let keys: Set<URLResourceKey> = [
            .volumeURLKey, .volumeNameKey, .volumeLocalizedNameKey, .volumeIsInternalKey,
            .volumeIsEjectableKey, .volumeIsRootFileSystemKey, .volumeTypeNameKey,
            .volumeLocalizedFormatDescriptionKey,
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
            .volumeTotalCapacityKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys),
              let mount = values.volume
        else { return nil }

        mountPoint = mount
        let isRoot = values.volumeIsRootFileSystem ?? false
        name = values.volumeLocalizedName ?? values.volumeName
            ?? (isRoot ? "Macintosh HD" : mount.lastPathComponent)
        // `volumeIsInternal` is nil for some USB bridges; anything under /Volumes that is
        // not the boot disk is treated as external.
        let underVolumes = mount.path(percentEncoded: false).hasPrefix("/Volumes/")
        isInternal = values.volumeIsInternal ?? !underVolumes
        isEjectable = values.volumeIsEjectable ?? false
        fileSystem = Self.prettyFileSystem(
            typeName: values.volumeTypeName,
            description: values.volumeLocalizedFormatDescription
        )
        // "Important usage" capacity is APFS-only; exFAT reports 0 there.
        let important = values.volumeAvailableCapacityForImportantUsage.flatMap { $0 > 0 ? $0 : nil }
        availableBytes = important ?? values.volumeAvailableCapacity.map(Int64.init)
        totalBytes = values.volumeTotalCapacity.map(Int64.init)
    }

    init(
        mountPoint: URL, name: String, isInternal: Bool, isEjectable: Bool = false,
        fileSystem: String, availableBytes: Int64? = nil, totalBytes: Int64? = nil
    ) {
        self.mountPoint = mountPoint
        self.name = name
        self.isInternal = isInternal
        self.isEjectable = isEjectable
        self.fileSystem = fileSystem
        self.availableBytes = availableBytes
        self.totalBytes = totalBytes
    }

    private static func prettyFileSystem(typeName: String?, description: String?) -> String {
        switch typeName?.lowercased() {
        case "apfs": "APFS"
        case "hfs": "Mac OS Extended"
        case "exfat": "ExFAT"
        case "msdos": "FAT32"
        case "ntfs": "NTFS"
        case "smbfs": "Network (SMB)"
        case let other?: other.uppercased()
        case nil: description ?? "Unknown"
        }
    }

    // MARK: - Offline drives

    /// For a path on a drive that is not mounted, the drive's name.
    ///
    /// `/Volumes/Beta 2TB/SteamLibrary/...` with nothing mounted at `/Volumes/Beta 2TB`
    /// returns "Beta 2TB". Paths on the boot disk, or on a mounted drive, return nil.
    static func offlineVolumeName(for path: String) -> String? {
        guard let name = volumeName(inPath: path) else { return nil }
        return mountedPaths().contains("/Volumes/\(name)") ? nil : name
    }

    /// For a path on a drive that is mounted but that macOS will not let the launcher read,
    /// the drive's name.
    ///
    /// External drives are "removable volumes" to the privacy system: until the user
    /// allows access, every read fails with EPERM and the install looks missing.
    static func accessDeniedVolumeName(for path: String) -> String? {
        guard let name = volumeName(inPath: path) else { return nil }
        let mount = "/Volumes/\(name)"
        guard mountedPaths().contains(mount) else { return nil }
        do {
            _ = try FileManager.default.contentsOfDirectory(atPath: mount)
            return nil
        } catch let error as NSError {
            let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError
            let denied = error.code == NSFileReadNoPermissionError
                || (underlying?.domain == NSPOSIXErrorDomain
                    && (underlying?.code == Int(EPERM) || underlying?.code == Int(EACCES)))
            return denied ? name : nil
        }
    }

    /// `Beta 2TB` for `/Volumes/Beta 2TB/...`; nil for paths on the boot disk.
    private static func volumeName(inPath path: String) -> String? {
        let components = URL(filePath: path).standardizedFileURL.pathComponents
        guard components.count >= 3, components[0] == "/", components[1] == "Volumes"
        else { return nil }
        return components[2]
    }

    /// Mount points, read from the mount table — which works even where the privacy
    /// system blocks reading a drive's contents.
    static func mountedPaths() -> Set<String> {
        let mounted = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil, options: []
        ) ?? []
        return Set(mounted.map {
            $0.standardizedFileURL.path(percentEncoded: false).trimmingTrailingSlash
        })
    }

    /// Mounted volumes other than the boot disk, e.g. `/Volumes/Beta 2TB`.
    static func mountedExternalRoots() -> [URL] {
        let keys: [URLResourceKey] = [.volumeIsRootFileSystemKey, .volumeIsBrowsableKey]
        let mounted = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]
        ) ?? []
        return mounted.filter { url in
            let values = try? url.resourceValues(forKeys: Set(keys))
            return values?.volumeIsRootFileSystem != true
                && url.path(percentEncoded: false).hasPrefix("/Volumes/")
        }
    }
}

extension String {
    fileprivate var trimmingTrailingSlash: String {
        var value = self
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }
}
