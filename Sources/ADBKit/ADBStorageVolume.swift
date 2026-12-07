import Foundation

/// A canonical, mounted shared-storage candidate reported by Android. Callers
/// must still prove that the selected ADB identity can list its directory.
public struct ADBStorageVolume: Equatable, Sendable {
    public let path: AndroidPath
    public let name: String
    public let identity: String
    public let isReadOnly: Bool

    // Android 6 has no am get-current-user. Its accessibility service prints
    // the active user explicitly; extract only that numeric field on-device.
    // Multiple, missing, or malformed IDs cannot select a storage namespace.
    // Send only the inventory through ADB. Some devices append enough history
    // to exceed the reply limit. Drain the dump so pipefail sees its exit status.
    static let inventoryCommand = #"""
    user=$(am get-current-user 2>/dev/null)
    case "$user" in
        ''|*[!0-9]*) user=$(dumpsys accessibility | sed -n 's/^User state\[attributes:{id=\([0-9][0-9]*\), currentUser=true,.*/\1/p') ;;
    esac
    case "$user" in ''|*[!0-9]*) exit 1 ;; esac
    set -o pipefail
    printf '%s\n' "$user" && dumpsys mount | sed -n '1,/^Records:$/ { /^Disks:$/,$p; }'
    """#

    static func parse(_ output: Data) throws -> [Self] {
        guard let text = String(data: output, encoding: .utf8) else { throw ADBHostError.invalidReply }
        // The legacy shell's PTY can translate every newline into CRLF.
        let lines = text.split(whereSeparator: \.isNewline)
        guard let userLine = lines.first, let user = UInt32(userLine.trimmingCharacters(in: .whitespaces)),
              let disksStart = lines.firstIndex(where: { $0 == "Disks:" }),
              let volumesStart = lines.firstIndex(where: { $0 == "Volumes:" }),
              let recordsStart = lines.firstIndex(where: { $0 == "Records:" }),
              disksStart < volumesStart, volumesStart < recordsStart else {
            throw ADBFileError.storageInventoryUnavailable
        }
        let sdDisks = Set(records(in: lines[(disksStart + 1)..<volumesStart], named: "DiskInfo").compactMap { disk in
            disk.fields["flags"]?.split(separator: "|").contains("SD") == true ? disk.id : nil
        })
        let volumeLines = lines[(volumesStart + 1)..<recordsStart]
        var byPath: [AndroidPath: Self] = [:]
        var ambiguous: Set<AndroidPath> = []
        for record in records(in: volumeLines, named: "VolumeInfo") {
            guard let candidate = try volume(record, user: user, sdDisks: sdDisks) else { continue }
            if let former = byPath[candidate.path], former != candidate {
                ambiguous.insert(candidate.path)
            }
            byPath[candidate.path] = candidate
        }
        return byPath.values.filter { !ambiguous.contains($0.path) }.sorted { $0.name < $1.name }
    }

    private static func volume(_ record: Record, user: UInt32, sdDisks: Set<String>) throws -> Self? {
        let fields = record.fields
        guard let state = fields["state"], state == "MOUNTED" || state == "MOUNTED_READ_ONLY" else { return nil }
        let belongsToUser = fields["mountUserId"].flatMap(UInt32.init) == user
        let readOnly = state == "MOUNTED_READ_ONLY"
        let storage = try AndroidPath.root.appending(Data("storage".utf8))
        switch fields["type"] {
        case "EMULATED":
            // Older vold versions mount one primary for all users. Its volume
            // ID has no user suffix and its public directory is per user.
            let global = fields["mountUserId"] == "-1" &&
                record.id.range(of: #"^emulated(?::[0-9]+,[0-9]+)?$"#, options: .regularExpression) != nil
            guard belongsToUser || global, fields["path"] == "/storage/emulated",
                  fields["mountFlags"]?.split(separator: "|").contains("PRIMARY") == true else { return nil }
            let path = try storage.appending(Data("emulated".utf8)).appending(Data(String(user).utf8))
            return Self(path: path, name: "Internal Storage", identity: record.id, isReadOnly: readOnly)
        case "PUBLIC":
            guard belongsToUser, let disk = fields["diskId"], sdDisks.contains(disk),
                  let mountName = publicMountName(for: record), fields["path"] == "/storage/\(mountName)" else { return nil }
            let path = try storage.appending(Data(mountName.utf8))
            let displayName = mountName.replacingOccurrences(of: "public:", with: "")
            return Self(path: path, name: "SD Card (\(displayName))", identity: "\(record.id):\(disk):\(mountName)",
                        isReadOnly: readOnly)
        default: return nil
        }
    }

    // vold uses the public major/minor volume ID as the mount basename when
    // no filesystem UUID was reported. Keep the fallback to that exact shape.
    private static func publicMountName(for record: Record) -> String? {
        guard let uuid = record.fields["fsUuid"] else { return nil }
        if uuid.isEmpty || uuid == "null" {
            return record.id.range(of: #"^public:[0-9]+,[0-9]+$"#, options: .regularExpression) != nil ? record.id : nil
        }
        let validUUID = uuid.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0 == 45
        }
        return validUUID ? uuid : nil
    }

    private struct Record {
        let id: String
        var fields: [String: String] = [:]
    }

    // StorageManager dumps AOSP DiskInfo and VolumeInfo records in separate
    // sections. Only use fixed structural fields and canonical paths. Labels
    // can contain whitespace and must never drive identity or path resolution.
    private static func records(in lines: ArraySlice<Substring>, named name: String) -> [Record] {
        let prefix = "\(name){"
        var result: [Record] = []
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix(prefix), line.hasSuffix("}:") {
                result.append(Record(id: String(line.dropFirst(prefix.count).dropLast(2))))
                continue
            }
            guard !result.isEmpty else { continue }
            let allowed: [String]
            if line.hasPrefix("type=") { allowed = ["type", "diskId", "mountFlags", "mountUserId", "state"] }
            else if line.hasPrefix("flags=") { allowed = ["flags"] }
            else if line.hasPrefix("path=") { allowed = ["path"] }
            else if line.hasPrefix("fsType=") { allowed = ["fsUuid"] }
            else { continue }
            for word in line.split(whereSeparator: \.isWhitespace) {
                let pair = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if pair.first == "fsLabel" { break }
                guard pair.count == 2, allowed.contains(String(pair[0])) else { continue }
                result[result.count - 1].fields[String(pair[0])] = String(pair[1])
            }
        }
        return result
    }
}
