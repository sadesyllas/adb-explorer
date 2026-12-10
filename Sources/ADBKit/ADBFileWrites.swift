import Foundation
import CryptoKit
import os

/// The Finder mount and parent observed when a live write acquired its slot.
struct ADBWriteScope: Sendable {
    let volume: AndroidPath
    let volumeMetadata: ADBFileMetadata
    let parentMetadata: ADBFileMetadata
}

extension ADBFileSystem {
    /// Creates one directory. Its parent must exist, contain no symbolic-link
    /// components, and let the selected ADB identity create a child.
    public func createDirectory(_ path: AndroidPath) async throws -> ADBFileMetadata {
        try await createDirectory(path, scope: nil)
    }

    func createDirectory(_ path: AndroidPath, scope: ADBWriteScope?) async throws -> ADBFileMetadata {
        let target = try ADBWriteTarget(path)
        let transport = try await resolveTransport(false)
        let features = try await features(on: transport)
        let prelude = try await mutationPrelude(for: target, scope: scope, on: transport, features: features)
        let script = prelude + Data(("""

        \(ADBWriteTarget.requireVacancy)
        mkdir -- "$target" || {
            \(ADBWriteTarget.requireVacancy)
            exit 1
        }
        \(ADBWriteTarget.describeResult)
        """).utf8)
        return try await performWrite(script, on: transport, features: features, kind: .directory)
    }

    /// Rechecks a confirmed import in its original write scope. The shell
    /// supplies the same full stat even when legacy sync cannot report identity.
    func inspectPublishedImport(_ path: AndroidPath, scope: ADBWriteScope) async throws -> ADBFileMetadata {
        let target = try ADBWriteTarget(path)
        let transport = try await resolveTransport(false)
        let features = try await features(on: transport)
        let prelude = try await mutationPrelude(for: target, scope: scope, on: transport, features: features)
        // A missing target after the scoped parent check is a new observation,
        // distinct from a lost reply from the original publication command.
        let stat = prelude + Data(("\n" + ADBWriteTarget.statTarget + " || exit 1").utf8)
        let output = try await writeShell(stat, on: transport, features: features)
        return try ADBWriteTarget.parseMetadata(output, features: features)
    }

    /// Permanently removes a regular file or a directory in a pinned Finder
    /// scope. A replay can confirm absence; an observed replacement is rejected.
    func delete(
        _ path: AndroidPath, expecting expected: ADBFileMetadata, scope: ADBWriteScope, recursive: Bool = false
    ) async throws {
        guard expected.kind == .regularFile || expected.kind == .directory,
              path != scope.volume else { throw ADBFileError.writePermissionDenied }
        let target = try ADBWriteTarget(path)
        let transport = try await resolveTransport(false)
        let features = try await features(on: transport)
        let prelude = try await mutationPrelude(for: target, scope: scope, on: transport, features: features)
        let directory = expected.kind == .directory
        let removal: Data
        switch (directory, recursive) {
        case (true, true): removal = target.rejectNestedMounts + Data("""

        # Android 14 Toybox can print successfully deleted paths by default.
        find "$target" -xdev -depth -delete >/dev/null || exit 1
        """.utf8)
        case (true, false): removal = Data(#"rmdir -- "$target" || exit 1"#.utf8)
        case (false, _): removal = Data(#"rm -- "$target" || exit 1"#.utf8)
        }
        let script = prelude + Data(("""

        [ -r . ] && [ -x . ] || exit 21
        [ -L "$target" ] || [ -e "$target" ] || exit 0
        [ -w . ] || exit 21
        \(ADBWriteTarget.requireSource(expected, comparingDirectoryContents: recursive))

        """).utf8) + removal + Data("""

        [ ! -L "$target" ] && [ ! -e "$target" ] || exit 26
        """.utf8)
        let output = try await runMutation(script, on: transport, features: features, timeout: .seconds(30))
        guard output.isEmpty else { throw ADBFileError.writeUnconfirmed }
    }

    /// Moves an observed item between physical parents on the same mount.
    /// A replay can confirm the original inode at the exact destination.
    func move(
        _ path: AndroidPath, to destination: AndroidPath, expecting expected: ADBFileMetadata,
        from sourceScope: ADBWriteScope, into destinationScope: ADBWriteScope
    ) async throws -> ADBFileMetadata {
        guard sourceScope.volume == destinationScope.volume else { throw ADBFileError.crossFilesystem }
        guard path != sourceScope.volume, destination != destinationScope.volume,
              !destination.components.starts(with: path.components),
              expected.kind == .regularFile || expected.kind == .directory else { throw ADBFileError.invalidPath }
        let source = try ADBWriteTarget(path)
        let target = try ADBWriteTarget(destination)
        let transport = try await resolveTransport(false)
        let features = try await features(on: transport)
        let from = try await mutationPrelude(for: source, scope: sourceScope, on: transport, features: features)
        let to = try await mutationPrelude(for: target, scope: destinationScope, on: transport, features: features)
        let script = from + Data("""

        source=$target
        source_parent=$parent
        [ -r . ] && [ -x . ] || exit 21
        exec 8< . || exit 20
        (

        """.utf8) + to + Data("""

        [ -r . ] && [ -x . ] || exit 21
        exec 9< . || exit 20
        destination="/proc/self/fd/9/$target"
        mount_id() {
            while read -r key value; do
                if [ "$key" = mnt_id: ]; then printf '%s' "$value"; return; fi
            done < "/proc/self/fdinfo/$1"
            return 1
        }
        source_mount=$(mount_id 8) && dest_mount=$(mount_id 9) || exit 30
        [ -n "$source_mount" ] && [ "$source_mount" = "$dest_mount" ] || exit 29
        dest_dev=$(stat_value '%D:%i' .) || exit 20
        [ -w . ] || exit 21
        cd -P -- /proc/self/fd/8 && [ "$PWD" = "$source_parent" ] || exit 20
        source_dev=$(stat_value '%D:%i' .) || exit 20
        [ "${source_dev%:*}" = "${dest_dev%:*}" ] || exit 29
        target=$source
        result() {
            [ ! -L "$destination" ] || exit 26
            stat_value '\(ADBWriteTarget.statFormat)' "$destination" pinned || exit 26
        }
        if [ ! -L "$target" ] && [ ! -e "$target" ]; then
            [ -e "$destination" ] && [ ! -L "$destination" ] || exit 28
            \(expected.inode == nil || expected.filesystem == nil ? "exit 26" : "result; exit 0")
        fi
        [ -w . ] || exit 21
        \(ADBWriteTarget.requireSource(expected))
        source_id="${before#*:*:*:}"
        source_id="${source_id%:*}"
        [ "${source_id%:*}" = "${source_dev%:*}" ] || exit 29

        """.utf8) + source.rejectNestedMounts + Data("""

        case "$(toybox mv --help 2>&1)" in *-T*) ;; *) exit 30 ;; esac
        [ ! -L "$destination" ] && [ ! -e "$destination" ] || exit 22
        # Toybox checks vacancy and renames separately. -T keeps the target
        # exact if the destination becomes a directory during that interval.
        # Explicit redirection keeps the directory descriptor open in mksh's child.
        toybox mv -nT -- "$target" "$destination" 9<&9 || {
            [ ! -L "$destination" ] && [ ! -e "$destination" ] || exit 22
            exit 1
        }
        [ ! -L "$target" ] && [ ! -e "$target" ] || {
            [ ! -L "$destination" ] && [ ! -e "$destination" ] || exit 22
            exit 26
        }
        installed=$(result) || exit 26
        installed_id="${installed#*:*:*:}"
        [ "${installed_id%:*}" = "$source_id" ] || exit 26
        printf '%s\\n' "$installed"
        )
        """.utf8)
        let output = try await runMutation(script, on: transport, features: features, timeout: .seconds(10))
        let moved = try ADBWriteTarget.parseMetadata(output, features: features, kind: expected.kind)
        guard moved.agreesAfterMove(with: expected) else { throw ADBFileError.writeUnconfirmed }
        return moved
    }

    /// Sends a regular file into an exclusively reserved sibling directory,
    /// then publishes it. A base observation permits replacement only while
    /// the live regular file agrees with it. The caller owns the local handle.
    func upload(
        _ path: AndroidPath, from file: FileHandle, size: UInt64, modificationTime: UInt32,
        replacing base: ADBFileMetadata?,
        stageID: UUID, scope: ADBWriteScope? = nil,
        revalidate: @escaping @Sendable () async throws -> Void,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> ADBFileMetadata {
        let target = try ADBWriteTarget(path)
        guard let entry = path.components.last else { throw ADBFileError.invalidPath }
        let transport = try await resolveTransport(false)
        let features = try await features(on: transport)
        let candidate = try Self.uploadStage(in: target.parent, id: stageID)
        let stage = candidate == path ? try Self.uploadStage(in: target.parent, id: UUID()) : candidate

        let prelude = try await mutationPrelude(for: target, scope: scope, on: transport, features: features)
        let marker = Data((".owner-" + UUID().uuidString).utf8)
        let owner = entry == marker || entry == marker + Data(".link".utf8) ? marker + Data(".other".utf8) : marker
        let script = prelude + Data("\nstage=".utf8) + stage.relativeName.shellQuoted
            + Data("\nowner=".utf8) + owner.shellQuoted
        let reserving = OSAllocatedUnfairLock(initialState: false)
        let observation = base == nil ? ADBWriteTarget.requireVacancy : ADBWriteTarget.requireRegularDestination
        let selectMethod = base == nil ? ADBPublicationMethod.discoverImport(name: entry, size: size) : "method=replace"
        if let base { try await verifySaveBase(base, at: path, on: transport) }
        let reserve = script + Data(("""

        \(observation)
        [ -w . ] && [ -x . ] || exit 21
        parent_id=$(stat_value '%D:%i' .) || exit 1
        prior=$(stat_value '\(ADBWriteTarget.statFormat)' "$target" 2>/dev/null) || prior=
        (umask 077; mkdir -- "$stage") || exit 1
        (umask 077; set -C; printf '%s' "$owner" > "$stage/$owner") || exit 1
        stage_id=$(stat_value '%D:%i' "$stage") || exit 1
        \(selectMethod)
        printf '%s\n%s\n%s\n%s' "$parent_id" "$stage_id" "$prior" "$method"
        """).utf8)
        var confirmedStage: Data?
        do {
            let reservation = try await writeShell(reserve, on: transport, features: features, started: reserving)
            let fields = reservation.split(separator: 10, omittingEmptySubsequences: false)
            guard fields.count == 4, let parentIdentity = ADBWriteDirectoryIdentity(fields[0]),
                  let stageIdentity = ADBWriteDirectoryIdentity(fields[1]),
                  let method = ADBPublicationMethod(rawValue: String(decoding: fields[3], as: UTF8.self)),
                  (method == .replace) == (base != nil) else {
                throw ADBHostError.invalidReply
            }
            guard method != .unsupported else { throw ADBFileError.unsupportedImport }
            let payload = method == .zip ? Data("contents.zip".utf8) : entry
            let stagedFile = try stage.appending(payload)
            guard stagedFile.bytes.count + 5 <= 1024 else { throw ADBFileError.pathTooLong }
            let pinned = script + Data("\npayload=".utf8) + payload.shellQuoted + Data(("""

            [ "$(stat_value '%D:%i' .)" = '\(parentIdentity.shellValue)' ] || exit 20
            stage_id='\(stageIdentity.shellValue)'
            [ ! -L "$stage" ] && [ -d "$stage" ] || exit 24
            [ "$(stat_value '%D:%i' "$stage")" = "$stage_id" ] || exit 24
            """).utf8)
            confirmedStage = pinned
            guard parentIdentity.filesystem == stageIdentity.filesystem else {
                throw ADBFileError.remoteFailure("The Android upload stage is on a different filesystem.")
            }
            if let base {
                // Sync may have seen only the low size word and mtime. The
                // complete reservation observation must agree with the base,
                // not just with the next observation before publication.
                guard let earlier = ADBWriteTarget.fullMetadata(fields[2]), earlier.agreesWithObservation(base) else {
                    throw ADBFileError.saveConflict
                }
            }
            let archive = method == .zip ? try ADBImportArchive(name: entry, size: size) : nil
            let tarEntry = method == .legacyTar ? try ADBLegacyTarEntry(name: entry, size: size) : nil
            let digest = try await withSync(on: transport, streaming: true) { sync in
                try await host.initialReply(on: sync.socket) {
                    guard let observed = try await sync.checkAncestors(of: stagedFile),
                          observed.filesystem.map({ $0 == stageIdentity.filesystem }) ?? true,
                          observed.inode.map({ $0 == stageIdentity.inode }) ?? true else {
                        throw ADBFileError.remoteFailure("The Android upload staging folder changed before transfer.")
                    }
                }
                return try await sync.upload(stagedFile, from: file, size: size, modificationTime: modificationTime,
                                             archive: archive, host: host, progress: progress)
            }
            try await revalidate()
            if let base { try await verifySaveBase(base, at: path, on: transport) }
            let publish = try publicationScript(pinned, entry: entry, prior: fields[2], method: method,
                                                digest: digest, tarEntry: tarEntry)
            let result = try await performWrite(publish, on: transport, features: features, kind: .regularFile,
                                                size: size, exclusiveCopy: method.usesExclusiveCopy)
            // Link and rename publication already removed the staged name.
            await cleanUpload(pinned, removingPayload: method.usesExclusiveCopy, on: transport, features: features)
            return result
        } catch {
            if reserving.withLock({ $0 }) {
                await cleanUpload(confirmedStage ?? script, removingPayload: confirmedStage != nil,
                                  on: transport, features: features)
            }
            throw error
        }
    }

    static func uploadStage(in parent: AndroidPath, id: UUID) throws -> AndroidPath {
        try parent.appending(Data((".adb-explorer-upload-" + id.uuidString).utf8))
    }

    private func mutationPrelude(
        for target: ADBWriteTarget, scope: ADBWriteScope?, on transport: DeviceTransport, features: Set<Substring>
    ) async throws -> Data {
        guard let scope else { return target.script }
        guard target.parent.components.starts(with: scope.volume.components) else { throw ADBFileError.notDirectory }
        let script = target.script + Data("\nmount=".utf8) + scope.volume.bytes.shellQuoted + Data(("""

        mounted_id() {
            (cd -P -- "$mount" && [ "$PWD" = "$mount" ] && stat_value '%D:%i' .)
        }
        """).utf8)
        let mount: ADBWriteDirectoryIdentity
        let parent: ADBWriteDirectoryIdentity
        if let observedMount = ADBWriteDirectoryIdentity(scope.volumeMetadata),
           let observedParent = ADBWriteDirectoryIdentity(scope.parentMetadata) {
            mount = observedMount
            parent = observedParent
        } else {
            // Legacy sync can prove list access without returning an inode or
            // filesystem number. Obtain the identities with a read-only shell
            // before running a separate command that can mutate either path.
            let probe = script + Data(("""

            volume_id=$(mounted_id) || exit 20
            parent_id=$(stat_value '%D:%i' .) || exit 20
            printf '%s\n%s' "$volume_id" "$parent_id"
            """).utf8)
            let fields = try await writeShell(probe, on: transport, features: features).split(separator: 10)
            guard fields.count == 2, let observedMount = ADBWriteDirectoryIdentity(fields[0]),
                  let observedParent = ADBWriteDirectoryIdentity(fields[1]) else { throw ADBHostError.invalidReply }
            guard observedMount.agreesWithKnown(scope.volumeMetadata),
                  observedParent.agreesWithKnown(scope.parentMetadata) else { throw ADBFileError.notDirectory }
            mount = observedMount
            parent = observedParent
        }
        return script + Data(("""

        [ "$(mounted_id)" = '\(mount.shellValue)' ] || exit 20
        [ "$(stat_value '%D:%i' .)" = '\(parent.shellValue)' ] || exit 20
        [ "$(stat_value '%D:%i' "$parent")" = '\(parent.shellValue)' ] || exit 20
        """).utf8)
    }

    private func publicationScript(
        _ pinned: Data, entry: Data, prior: Data, method: ADBPublicationMethod,
        digest: String?, tarEntry: ADBLegacyTarEntry?
    ) throws -> Data {
        let script = pinned + Data(("""

        source="$stage/$payload"
        [ ! -L "$source" ] && [ -f "$source" ] || exit 24
        source_id=$(stat_value '%D:%i' "$source") || exit 24
        """).utf8)
        switch method {
        case .replace:
            // Compare again in the command that performs the rename. Use the
            // shell's full stat evidence even on a legacy sync transport.
            return script + Data(("""

            \(ADBWriteTarget.requireRegularDestination)
            prior=
            """).utf8) + prior.shellQuoted + Data(("""

            [ -n "$prior" ] || exit 23
            [ "$(stat_value '\(ADBWriteTarget.statFormat)' "$target")" = "$prior" ] || exit 23
            mode=$(stat -c '%a' "$target") || exit 1
            if [ "$(stat -c '%a' "$source")" != "$mode" ]; then chmod -- "$mode" "$source" || exit 1; fi
            [ "$(stat_value '\(ADBWriteTarget.statFormat)' "$target")" = "$prior" ] || exit 23
            mv -f -- "$source" . || exit 1
            \(ADBWriteTarget.describeInstalledSource)
            """).utf8)
        case .link:
            // Both paths share a filesystem and source has the requested
            // basename. link(2) fails if that exact name is already in use.
            return script + Data(("""

            \(ADBWriteTarget.requireVacancy)
            ln -- "$source" . || {
                \(ADBWriteTarget.requireVacancy)
                exit 1
            }
            # Unlinking the stage changes the installed inode's ctime. Only
            # its final link count can supply the base version for the next save.
            [ ! -L "$source" ] && [ "$(stat_value '%D:%i' "$source")" = "$source_id" ] || exit 26
            rm -- "$source" || exit 26
            \(ADBWriteTarget.describeInstalledSource)
            """).utf8)
        case .zip:
            guard let digest else { throw ADBHostError.invalidReply }
            // Select the exact single component stored in the archive. This
            // also works on Android 11, whose ziptool has no -j option.
            // A no-clobber skip succeeds without the member message.
            let escapes: Set<UInt8> = [92, 42, 63, 91, 45] // quote fnmatch and leading option characters
            let pattern = Data(entry.flatMap { escapes.contains($0) ? [92, $0] : [$0] })
            let extract = Data("\npattern=".utf8) + pattern.shellQuoted
                + Data("\nmessage=".utf8) + (Data("  inflating: ".utf8) + entry).shellQuoted
                + Data(("""

                output=$(
                    /system/bin/unzip -n /proc/self/fd/0 "$pattern" <&3 2>&1
                    status=$?
                    printf '.'
                    exit "$status"
                ) || {
                    printf '%s\\n' "${output%.}" >&2
                    exit 27
                }
                case "$output" in
                    *'
                '"$message"'
                '.) ;;
                    *) \(ADBWriteTarget.requireVacancy); exit 26 ;;
                esac
                """).utf8)
            let compare = """
            digest=$(sha256sum <&4) || exit 26
            [ "${digest%% *}" = '\(digest)' ] || exit 26
            """
            return exclusivePublication(script, extracting: extract, verifying: compare)
        case .legacyTar:
            guard let tarEntry else { throw ADBHostError.invalidReply }
            // The archive header is generated locally. Cap the staged read
            // so unexpected trailing bytes cannot become another tar entry.
            let extract = Data(("""

            set -o pipefail
            output=$({
                \(tarEntry.emitHeader) &&
                \(tarEntry.emitContents) &&
                \(tarEntry.emitFooter)
            } | /system/bin/toybox tar -xkmo -f - 2>&1) || {
                case "$output" in
                    *': File exists') exit 22 ;;
                esac
                printf '%s\\n' "$output" >&2
                exit 27
            }
            """).utf8)
            let compare = """
            cmp -s -- /proc/self/fd/5 /proc/self/fd/0 5<&3 <&4 || exit 26
            """
            let publication = exclusivePublication(script, extracting: extract, verifying: compare)
            // Android 6 accepts an ADB OPEN payload of at most 4 KiB.
            guard publication.count <= 4_000 else { throw ADBFileError.unsupportedImport }
            return publication
        case .unsupported:
            throw ADBFileError.unsupportedImport
        }
    }

    private func exclusivePublication(_ script: Data, extracting extract: Data, verifying compare: String) -> Data {
        script + Data(("""

        \(ADBWriteTarget.requireVacancy)
        exec 3< "$source" || exit 24
        [ -f /proc/self/fd/3 ] && [ "$source" -ef /proc/self/fd/3 ] &&
            [ "$(stat_value '%D:%i' "$source")" = "$source_id" ] || exit 24
        """).utf8) + extract + Data(("""

        [ ! -L "$target" ] && [ -f "$target" ] || exit 26
        result=$(stat_value '\(ADBWriteTarget.statFormat)' "$target") || exit 26
        exec 4< "$target" || exit 26
        [ -f /proc/self/fd/4 ] && [ "$target" -ef /proc/self/fd/4 ] &&
            [ "$(stat_value '\(ADBWriteTarget.statFormat)' "$target")" = "$result" ] || exit 26
        \(compare)
        [ ! -L "$target" ] && [ "$(stat_value '\(ADBWriteTarget.statFormat)' "$target")" = "$result" ] || exit 26
        printf '%s\\n' "$result"
        """).utf8)
    }

    private func verifySaveBase(_ base: ADBFileMetadata, at path: AndroidPath, on transport: DeviceTransport) async throws {
        do {
            let current = try await withSync(on: transport) { sync in
                try await sync.checkAncestors(of: path)
                return try await sync.stat(path)
            }
            guard current.agreesWithObservation(base) else { throw ADBFileError.saveConflict }
        } catch ADBFileError.notFound, ADBFileError.metadataUnavailable {
            throw ADBFileError.saveConflict
        }
    }

    private func cleanUpload(
        _ pinned: Data, removingPayload: Bool, on transport: DeviceTransport, features: Set<Substring>
    ) async {
        let cleanContents = removingPayload ? #"rm -f -- "./$payload" || exit 24"# : ""
        let cleanup = pinned + Data(("""

        (
            cd -P -- "$stage" &&
            [ "$PWD" = "${parent%/}/${stage#./}" ] &&
            [ ! -L "./$owner" ] && [ -f "./$owner" ] &&
            [ "$(cat -- "./$owner")" = "$owner" ] || exit 24
            actual=$(stat_value '%D:%i' .) || exit 24
            [ -z "${stage_id-}" ] || [ "$actual" = "$stage_id" ] || exit 24
            \(cleanContents)
            if [ ! -L "./$owner.link" ] && [ -f "./$owner.link" ] &&
                [ "$(stat_value '%D:%i' "./$owner.link")" = "$(stat_value '%D:%i' "./$owner")" ]; then
                rm -- "./$owner.link" || exit 24
            fi
            rm -- "./$owner" &&
            cd -P -- .. &&
            [ "$PWD" = "$parent" ] &&
            [ ! -L "$stage" ] &&
            [ "$(stat_value '%D:%i' "$stage")" = "$actual" ] &&
            rmdir -- "$stage"
        )
        """).utf8)
        // A request cancelled by Finder can still clean its own stage while
        // the session is awake. Carry its authorization across detachment so
        // sleep or host loss can prevent or cancel this socket as well.
        let authorization = ADBWorkAuthorization.current
        let task = Task.detached {
            await ADBWorkAuthorization.$current.withValue(authorization) {
                _ = try? await writeShell(cleanup, on: transport, features: features, timeout: .seconds(2))
            }
        }
        await task.value
    }

    private func performWrite(
        _ script: Data, on transport: DeviceTransport, features: Set<Substring>,
        kind: ADBFileMetadata.Kind, size: UInt64? = nil, exclusiveCopy: Bool = false
    ) async throws -> ADBFileMetadata {
        let timeout: Duration = exclusiveCopy ? .seconds(30 + Int64((size ?? 0) / 524_288)) : .seconds(5)
        do {
            let output = try await runMutation(script, on: transport, features: features, timeout: timeout)
            return try ADBWriteTarget.parseMetadata(output, features: features, kind: kind, size: size)
        } catch ADBFileError.writeUnconfirmed where exclusiveCopy {
            throw ADBFileError.importUnconfirmed
        }
    }

    private func runMutation(
        _ script: Data, on transport: DeviceTransport, features: Set<Substring>, timeout: Duration
    ) async throws -> Data {
        let started = OSAllocatedUnfairLock(initialState: false)
        do {
            return try await writeShell(script, on: transport, features: features, timeout: timeout, started: started)
        } catch let failure as ADBFileError {
            throw failure
        } catch {
            if started.withLock({ $0 }) { throw ADBFileError.writeUnconfirmed }
            throw error
        }
    }

    private func writeShell(
        _ script: Data, on transport: DeviceTransport, features: Set<Substring>,
        timeout: Duration = .seconds(5), started: OSAllocatedUnfairLock<Bool>? = nil
    ) async throws -> Data {
        try await host.initialReply(timeout: timeout) {
            try await host.withConnection { socket in
                try await select(transport, on: socket)
                try Task.checkCancellation()
                let result: (output: Data, diagnostics: Data, status: UInt8)
                if features.contains("shell_v2") {
                    started?.withLock { $0 = true }
                    try await socket.request(Data("shell,v2,raw:".utf8) + script, newConnection: false)
                    result = try await socket.readShellResult(limit: 16_384)
                } else {
                    let service = Data("shell:(\n".utf8) + script + Data("\n) 2>&1; printf '\\000%03d' $?".utf8)
                    started?.withLock { $0 = true }
                    try await socket.request(service, newConnection: false)
                    let data = try await socket.readUntilEOF(limit: 16_384)
                    guard data.count >= 4, data[data.count - 4] == 0,
                          let status = UInt8(String(decoding: data.suffix(3), as: UTF8.self)) else {
                        throw ADBHostError.invalidReply
                    }
                    // Old Android shells can use a PTY and translate LF to CRLF.
                    let output = Data(data.dropLast(4).filter { $0 != 13 })
                    result = (output, output, status)
                }
                switch result.status {
                case 0: return result.output
                case 20: throw ADBFileError.notDirectory
                case 21: throw ADBFileError.writePermissionDenied
                case 22: throw ADBFileError.destinationExists
                case 23: throw ADBFileError.saveConflict
                case 24: throw ADBFileError.remoteFailure("The Android upload staging folder changed before publication.")
                case 25: throw ADBFileError.contentsChanged
                case 26: throw ADBFileError.writeUnconfirmed
                case 27: throw ADBFileError.importCopyFailed(
                    String(decoding: result.diagnostics, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                )
                case 28: throw ADBFileError.notFound
                case 29: throw ADBFileError.crossFilesystem
                case 30: throw ADBFileError.unsupportedMove
                default: throw ADBFileError.remoteWriteFailure(
                    String(decoding: result.diagnostics, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                )
                }
            }
        }
    }
}

private struct ADBWriteTarget {
    static let statFormat = "%s:%Y:%Z:%D:%i:%f"
    static let requireVacancy = #"[ ! -L "$target" ] && [ ! -e "$target" ] || exit 22"#
    static let requireRegularDestination = #"""
    [ ! -L "$target" ] && [ -f "$target" ] || exit 23
    [ -w "$target" ] || exit 21
    """#
    static let statTarget = "stat_value '\(statFormat)' \"$target\""
    static let describeResult = statTarget + " || exit 26"
    static let describeInstalledSource = """
    [ ! -L "$target" ] && [ -f "$target" ] || exit 26
    result=$(stat_value '\(statFormat)' "$target") || exit 26
    identity="${result#*:*:*:}"
    [ "${identity%:*}" = "$source_id" ] || exit 26
    printf '%s\\n' "$result"
    """

    let parent: AndroidPath
    let script: Data
    let path: AndroidPath

    init(_ path: AndroidPath) throws {
        guard let parent = path.parent else { throw ADBFileError.invalidPath }
        self.path = path
        self.parent = parent
        // The physical cwd is pinned for the command. A link anywhere in the
        // path changes its physical spelling and rejects the mutation.
        script = Data("export LC_ALL=C\nparent=".utf8) + parent.bytes.shellQuoted
            + Data("\ntarget=".utf8) + path.relativeName.shellQuoted + Data(#"""

            cd -P -- "$parent" || exit 20
            [ "$PWD" = "$parent" ] || exit 20

            # Legacy Toybox adds h after the hexadecimal device number.
            stat_value() {
                local value
                if [ "$#" -eq 3 ]; then
                    value=$(stat -c "$1" "$2" 9<&9) || return
                else
                    value=$(stat -c "$1" "$2") || return
                fi
                case "$value" in
                    *h:*) printf '%s:%s\n' "${value%%h:*}" "${value#*h:}" ;;
                    *) printf '%s\n' "$value" ;;
                esac
            }
            """#.utf8)
    }

    /// mountinfo escapes whitespace and backslashes as octal byte values.
    var mountInfoPath: Data {
        path.bytes.reduce(into: Data()) { bytes, byte in
            switch byte {
            case 9, 10, 32, 92: bytes.append(Data(String(format: "\\%03o", byte).utf8))
            default: bytes.append(byte)
            }
        }
    }

    /// Protects the target and its subtree from separately mounted storage,
    /// including bind mounts that share the same device number.
    var rejectNestedMounts: Data {
        Data("victim=".utf8) + mountInfoPath.shellQuoted + Data("""

        while read -r mount_id parent_id dev root mount_point rest; do
            case "$mount_point" in "$victim"|"$victim/"*) exit 21 ;; esac
        done < /proc/self/mountinfo || exit 21
        """.utf8)
    }

    static func requireSource(_ metadata: ADBFileMetadata, comparingDirectoryContents: Bool = true) -> String {
        let kind = metadata.kind == .directory ? "d" : "f"
        // Opening a child changes directory metadata. Let rmdir test
        // emptiness at the removal itself, while the inode still pins it.
        let compareVersion = metadata.kind != .directory || comparingDirectoryContents ||
            metadata.filesystem == nil || metadata.inode == nil
        let fields = [
            compareVersion ? metadata.size.map(String.init) : nil,
            compareVersion ? metadata.modificationTime.map(String.init) : nil,
            compareVersion ? metadata.changeTime.map(String.init) : nil,
            metadata.filesystem.map { String($0, radix: 16) }, metadata.inode.map(String.init)
        ]
        let pattern = fields.map { $0 ?? "*" }.joined(separator: ":") + ":*"
        let validation = """
        [ ! -L "$target" ] && [ -\(kind) "$target" ] || exit 25
        before=$(\(statTarget)) || exit 25
        case "$before" in \(pattern)) ;; *) exit 25 ;; esac
        """
        guard compareVersion, metadata.size == nil, let lowWord = metadata.legacySizeLowWord else { return validation }
        // Android's shell can use 32-bit signed arithmetic. Reduce each
        // decimal digit into two 16-bit words to avoid overflow in mksh.
        return validation + "\n" + """
        length=${before%%:*}
        case "$length" in ''|*[!0-9]*) exit 25 ;; esac
        high=0 low=0
        while [ -n "$length" ]; do
            tail=${length#?}
            digit=${length%"$tail"}
            sum=$((low * 10 + digit))
            low=$((sum % 65536))
            high=$(((high * 10 + sum / 65536) % 65536))
            length=$tail
        done
        [ "$high:$low" = '\(lowWord >> 16):\(lowWord & 65535)' ] || exit 25
        """
    }

    static func parseMetadata(
        _ output: Data, features: Set<Substring>, kind: ADBFileMetadata.Kind? = nil, size: UInt64? = nil
    ) throws -> ADBFileMetadata {
        guard var full = fullMetadata(output), let length = full.size, full.kind != .unknown,
              kind.map({ $0 == full.kind }) ?? true,
              size.map({ $0 == length }) ?? true else { throw ADBFileError.writeUnconfirmed }
        if !features.contains("stat_v2") || !features.contains("ls_v2") {
            // Keep the full observation for future saves while deriving a
            // token that a legacy sync lookup can also represent.
            full.usesLegacyContentVersion = true
            if full.kind == .regularFile { full.usesLegacySizeInContentVersion = true }
        }
        return full
    }

    static func fullMetadata(_ output: Data) -> ADBFileMetadata? {
        let fields = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines).split(separator: ":")
        guard fields.count == 6, let length = UInt64(fields[0]), let modified = Int64(fields[1]),
              let changed = Int64(fields[2]), let filesystem = UInt64(fields[3], radix: 16),
              let inode = UInt64(fields[4]), let mode = UInt32(fields[5], radix: 16) else { return nil }
        return ADBFileMetadata(
            mode: mode, size: length, modificationTime: modified, changeTime: changed,
            filesystem: filesystem, inode: inode
        )
    }
}

private enum ADBPublicationMethod: String {
    case replace, link, zip, legacyTar = "legacy-tar", unsupported

    var usesExclusiveCopy: Bool { self == .zip || self == .legacyTar }

    // Test the filesystem inside the owned stage. Only select command
    // implementations whose exclusive open and post-write behavior is known.
    static func discoverImport(name: Data, size: UInt64) -> String {
        // Android 11 ziptool reads ZIP32. Android 12 added ZIP64.
        let needsZIP64 = ADBImportArchive.requiresZIP64(name: name, size: size)
        let zipVersionCheck = needsZIP64 ? #" && [ "$(getprop ro.build.version.sdk)" -ge 31 ]"# : ""
        return #"""
        if ln -- "$stage/$owner" "$stage/$owner.link" 2>/dev/null; then
            rm -- "$stage/$owner.link" || exit 1
            method=link
        else
            method=unsupported
            case "$(readlink /system/bin/unzip)" in
                ziptool|/system/bin/ziptool)
                    if [ -x /system/bin/ziptool ] && command -v sha256sum >/dev/null\#(zipVersionCheck); then method=zip; fi ;;
            esac
            uid=$(id -u 2>/dev/null) || uid=0
            # Audited tar revisions force a pathname chmod when run as root.
            if [ "$method" = unsupported ] && [ -n "$uid" ] && [ "$uid" != 0 ]; then
                case "$(readlink /system/bin/tar)" in
                    toybox|/system/bin/toybox)
                        case "$(getprop ro.build.version.sdk):$(/system/bin/toybox --version)" in
                            '23:c96e42498c99-android'|'27:toybox 0.7.4-android') method=legacy-tar ;;
                        esac ;;
                esac
            fi
        fi
        """#
    }
}

private struct ADBWriteDirectoryIdentity {
    let filesystem: UInt64
    let inode: UInt64

    var shellValue: String { "\(String(filesystem, radix: 16)):\(inode)" }

    init?(_ bytes: Data) {
        let parts = String(decoding: bytes, as: UTF8.self).split(separator: ":")
        guard parts.count == 2, let filesystem = UInt64(parts[0], radix: 16), let inode = UInt64(parts[1]) else {
            return nil
        }
        self.filesystem = filesystem
        self.inode = inode
    }

    init?(_ metadata: ADBFileMetadata) {
        guard let filesystem = metadata.filesystem, let inode = metadata.inode else { return nil }
        self.filesystem = filesystem
        self.inode = inode
    }

    func agreesWithKnown(_ metadata: ADBFileMetadata) -> Bool {
        (metadata.filesystem.map { $0 == filesystem } ?? true) && (metadata.inode.map { $0 == inode } ?? true)
    }
}

private extension AndroidPath {
    var relativeName: Data { Data("./".utf8) + (components.last ?? Data()) }
}

private extension ADBSyncConnection {
    enum UploadEvent {
        case acknowledged
        case sent(digest: String?)
    }

    func upload(
        _ path: AndroidPath, from file: FileHandle, size: UInt64, modificationTime: UInt32,
        archive: ADBImportArchive?, host: ADBHostClient,
        progress: @escaping @Sendable (UInt64, UInt64) -> Void
    ) async throws -> String? {
        try await send("SEND", bytes: path.bytes + Data(",0644".utf8))
        let digest = try await withThrowingTaskGroup(of: UploadEvent.self) { group -> String? in
            group.addTask {
                try await withTaskCancellationHandler {
                    let id = try await readID()
                    if id == "FAIL" { throw try await readFailure(writing: true) }
                    let length = try await socket.readExactly(4).u32(at: 0)
                    guard id == "OKAY", length == 0 else { throw ADBHostError.invalidReply }
                    return .acknowledged
                } onCancel: { socket.cancel() }
            }
            group.addTask {
                try await withTaskCancellationHandler {
                    var archive = archive
                    var hash = archive.map { _ in SHA256() }
                    var sent: UInt64 = 0
                    progress(sent, size)
                    if let archive { try await sendUploadData(archive.header) }
                    while let chunk = try file.read(upToCount: 65_536), !chunk.isEmpty {
                        try Task.checkCancellation()
                        sent += UInt64(chunk.count)
                        guard sent <= size else { throw CocoaError(.fileReadCorruptFile) }
                        archive?.record(chunk)
                        hash?.update(data: chunk)
                        try await sendUploadData(chunk)
                        progress(sent, size)
                    }
                    guard sent == size else { throw CocoaError(.fileReadCorruptFile) }
                    if let archive { try await sendUploadData(archive.footer) }
                    try await socket.send(Self.header("DONE", modificationTime))
                    return .sent(digest: hash?.finalize().map { String(format: "%02x", $0) }.joined())
                } onCancel: { socket.cancel() }
            }
            // Read early FAIL even while the sender is streaming. The
            // acknowledgement deadline starts only when all bytes are sent.
            let first = try await group.next()
            if case .sent = first {
                group.addTask {
                    try await Task.sleep(for: .seconds(5))
                    throw ADBHostError.timedOut
                }
            }
            let second = try await group.next()
            group.cancelAll()
            if case let .sent(digest) = first { return digest }
            if case let .sent(digest) = second { return digest }
            throw ADBHostError.invalidReply
        }
        // adbd applies the requested mtime after writing OKAY. A subsequent
        // sync reply ensures SEND has finished before the shell publishes.
        let metadata = try await host.initialReply(on: socket) { try await stat(path) }
        guard metadata.kind == .regularFile, metadata.receiveLength.matches(archive?.stagedSize ?? size) else {
            throw ADBFileError.remoteFailure("ADB could not verify the staged Android file.")
        }
        return digest
    }

    func sendUploadData(_ bytes: Data) async throws {
        try await socket.send(Self.header("DATA", UInt32(bytes.count)) + bytes)
    }
}
