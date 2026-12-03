import Foundation

/// A visible Finder folder. Its ID and name do not expose the ADB serial.
public struct DeviceFolder: Codable, Equatable, Sendable {
    public let id: UUID
    public let filename: String
}

/// An immutable view of the device folders and the anchor for that view.
public struct DeviceFolderSnapshot: Codable, Equatable, Sendable {
    public let anchor: String
    public let folders: [DeviceFolder]
}

/// One delta from a known anchor through the latest committed snapshot.
public struct DeviceFolderChanges: Equatable, Sendable {
    public let updated: [DeviceFolder]
    public let removed: [UUID]
    public let anchor: String
}

/// The menu app is the writer. The extension reads whole snapshots and uses
/// the retained history to answer File Provider change requests after relaunch.
public struct DeviceFolderState: Codable, Equatable, Sendable {
    public static let emptyAnchor = "device-folders-v1-empty"
    public private(set) var current = DeviceFolderSnapshot(anchor: Self.emptyAnchor, folders: [])

    private static let historyLimit = 128
    private var previous: [DeviceFolderSnapshot] = []
    private var usbAssignments: [String: Assignment] = [:]
    private var ambiguousUSBSerials: Set<String> = []
    private var session: UUID?
    private var sessionAssignments: [UInt64: SessionAssignment] = [:]
    private var nextNumber = 1
    private var serverPort: UInt16?
    var listenerIdentity: ADBListenerIdentity?
    private(set) var serverSelection: ServerSelection?
    private var markerReservations: [ADBTransportMarker]?

    public init() {}

    public var adbPort: UInt16 { serverPort ?? ADBHostClient.defaultPort }
    var selectedPort: UInt16? {
        if let serverSelection { return serverSelection.isConfirmed ? serverSelection.port : nil }
        return adbPort
    }

    var endpoint: Endpoint {
        Endpoint(port: selectedPort, selection: serverSelection?.id, session: serverSelection == nil ? nil : session,
                 listener: listenerIdentity)
    }

    mutating func setServerPort(_ port: UInt16) {
        serverPort = port == ADBHostClient.defaultPort ? nil : port
    }

    mutating func selectServer(_ port: UInt16?) -> ServerSelection {
        if let serverSelection, serverSelection.port == port { return serverSelection }
        rememberLegacyUSBOrigins()
        let former = serverSelection?.handoffFromPort ?? selectedPort
        let selection = ServerSelection(port: port, id: UUID(), handoffFromPort: former == port ? nil : former,
                                        isConfirmed: false)
        serverSelection = selection
        session = nil
        sessionAssignments.removeAll()
        // Keep the last view while requests are gated. Publishing a transient
        // deletion could discard Finder's cached state for a phone that moves.
        if port == nil { publish([]) }
        return selection
    }

    mutating func completeHandoff() {
        serverSelection?.handoffFromPort = nil
        serverSelection?.isConfirmed = true
    }

    mutating func suspendSelection(_ selection: UUID) -> Bool {
        guard serverSelection?.id == selection, serverSelection?.isConfirmed == true else { return false }
        serverSelection?.isConfirmed = false
        return true
    }

    /// Old stores can prove origins for the visible USB identities on their
    /// published endpoint. Older hidden identities may have no useful origin.
    mutating func rememberLegacyUSBOrigins() {
        let visible = Set(current.folders.map(\.id))
        let knownPort = serverSelection?.handoffFromPort ?? adbPort
        for (serial, assignment) in usbAssignments where assignment.port == nil {
            if serverSelection == nil || visible.contains(assignment.id) {
                usbAssignments[serial]?.port = knownPort
            }
        }
    }

    func usbOrigins(for devices: [ADBDevice], at port: UInt16) -> [UInt16: Set<String>] {
        var origins: [UInt16: Set<String>] = [:]
        for device in devices where device.isUSB && device.state == .device && device.transportID != nil {
            let serial = Self.serialKey(device)
            guard let formerPort = usbAssignments[serial]?.port, formerPort != port else { continue }
            origins[formerPort, default: []].insert(serial)
        }
        return origins
    }

    static func usbSerials(in devices: [ADBDevice]) -> Set<String> {
        Set(devices.filter { $0.isUSB && !$0.serial.isEmpty }.map(serialKey))
    }

    /// Selects a candidate from fresh ADB data. The caller must prove any
    /// session marker after pinning that transport and before sending paths.
    func authorizedTransport(for id: UUID, in devices: [ADBDevice]) throws -> DeviceTransport {
        guard current.folders.contains(where: { $0.id == id }) else { throw ADBFileError.deviceUnavailable }
        if let serial = usbAssignments.first(where: {
            $0.value.id == id && (serverSelection == nil || $0.value.port == selectedPort)
        })?.key {
            let matches = devices.filter { $0.isUSB && Self.serialKey($0) == serial }
            if matches.count == 1, matches[0].state == .device, let transportID = matches[0].transportID {
                return DeviceTransport(id: transportID, marker: nil)
            }
        } else if let (transportID, candidate) = sessionAssignments.first(where: { $0.value.assignment.id == id }) {
            guard let marker = candidate.marker else { throw ADBFileError.deviceIdentityUnconfirmed }
            guard marker.port == adbPort, devices.contains(where: {
                $0.state == .device && $0.transportID == transportID && Data($0.serial.utf8) == marker.serial
            }) else { throw ADBFileError.deviceUnavailable }
            return DeviceTransport(id: transportID, marker: marker)
        }
        throw ADBFileError.deviceUnavailable
    }

    var pendingAndPublishedMarkers: [ADBTransportMarker] { markerReservations ?? [] }

    var sessionTargets: [SessionTarget] {
        let visible = Set(current.folders.map(\.id))
        return sessionAssignments.compactMap { transport, value in
            guard visible.contains(value.assignment.id), let serial = Data(base64Encoded: value.serial) else { return nil }
            return SessionTarget(folderID: value.assignment.id, transportID: transport, serial: serial, marker: value.marker)
        }.sorted { $0.transportID < $1.transportID }
    }

    mutating func reserveMarker(_ marker: ADBTransportMarker) {
        markerReservations = pendingAndPublishedMarkers + [marker]
    }

    mutating func releaseMarker(_ marker: ADBTransportMarker) {
        let remaining = pendingAndPublishedMarkers.filter { $0 != marker }
        markerReservations = remaining.isEmpty ? nil : remaining
    }

    /// Changes identity at the moment a transport acquires a new proof.
    /// The old Finder ID must never become a handle for that proof, even
    /// if it was previously visible with missing or expired authorization.
    mutating func publishMarker(_ marker: ADBTransportMarker, for target: SessionTarget) -> Bool {
        guard marker.port == adbPort, marker.transportID == target.transportID, marker.serial == target.serial,
              pendingAndPublishedMarkers.contains(marker),
              let existing = sessionAssignments[target.transportID], existing.assignment.id == target.folderID,
              current.folders.contains(where: { $0.id == target.folderID }) else { return false }
        let newAssignment = Assignment(id: UUID(), number: existing.assignment.number)
        sessionAssignments[target.transportID] = SessionAssignment(
            serial: existing.serial, assignment: newAssignment, marker: marker
        )
        publish(current.folders.map { folder in
            folder.id == target.folderID ? DeviceFolder(id: newAssignment.id, filename: folder.filename) : folder
        })
        return true
    }

    /// Call only for an authoritative long-form ADB snapshot. A new tracking
    /// stream must use a new session because ADB can recycle transport IDs.
    public mutating func reconcile(_ devices: [ADBDevice], trackingSession: UUID) {
        reconcile(devices, trackingSession: trackingSession, recording: Self.usbSerialCollisions(in: devices))
    }

    static func usbSerialCollisions(in devices: [ADBDevice]) -> Set<String> {
        let groups = Dictionary(grouping: devices.filter { $0.isUSB && !$0.serial.isEmpty }, by: serialKey)
        return Set(groups.keys.filter { (groups[$0]?.count ?? 0) > 1 })
    }

    /// Also records collisions from any snapshots superseded before publication.
    mutating func reconcile(
        _ devices: [ADBDevice], trackingSession: UUID, recording collisions: Set<String>, movedUSB: Set<String> = []
    ) {
        if session != trackingSession {
            session = trackingSession
            sessionAssignments.removeAll()
        }
        for serial in collisions {
            // Once a serial proves ambiguous, it cannot reclaim an old ID even
            // after one of the transports leaves.
            ambiguousUSBSerials.insert(serial)
            usbAssignments.removeValue(forKey: serial)
        }
        let connectedIDs = Set(devices.compactMap(\.transportID))
        sessionAssignments = sessionAssignments.filter { connectedIDs.contains($0.key) }

        var folders: [DeviceFolder] = []
        for device in devices where device.state == .device {
            guard let transportID = device.transportID else { continue }
            let serial = Self.serialKey(device)
            let assignment: Assignment
            let previousUSB = usbAssignments[serial]
            let canUseUSB = previousUSB == nil || previousUSB?.port == adbPort || movedUSB.contains(serial)
            if device.isUSB && !serial.isEmpty && !ambiguousUSBSerials.contains(serial) && canUseUSB {
                var confirmed = previousUSB ?? allocate()
                confirmed.port = adbPort
                usbAssignments[serial] = confirmed
                sessionAssignments.removeValue(forKey: transportID)
                assignment = confirmed
            } else {
                if let previous = sessionAssignments[transportID], previous.serial == serial {
                    assignment = previous.assignment
                } else {
                    assignment = allocate()
                    sessionAssignments[transportID] = SessionAssignment(serial: serial, assignment: assignment)
                }
            }
            let model = Self.displayModel(device.model)
            folders.append(DeviceFolder(id: assignment.id, filename: "\(model) (\(assignment.number))"))
        }
        folders.sort { $0.filename < $1.filename }
        publish(folders)
    }

    private mutating func publish(_ folders: [DeviceFolder]) {
        guard folders != current.folders else { return }
        previous.append(current)
        if previous.count > Self.historyLimit {
            previous.removeFirst(previous.count - Self.historyLimit)
        }
        current = DeviceFolderSnapshot(anchor: UUID().uuidString, folders: folders)
    }

    /// Returns nil for an unknown or retired anchor so the caller can restart
    /// enumeration. The delta describes the difference between two full views.
    public func changes(since anchor: String) -> DeviceFolderChanges? {
        guard let baseline = anchor == current.anchor ? current : previous.first(where: { $0.anchor == anchor }) else {
            return nil
        }
        let oldFolders = Dictionary(uniqueKeysWithValues: baseline.folders.map { ($0.id, $0) })
        let currentIDs = Set(current.folders.map(\.id))
        return DeviceFolderChanges(
            updated: current.folders.filter { oldFolders[$0.id] != $0 },
            removed: baseline.folders.map(\.id).filter { !currentIDs.contains($0) },
            anchor: current.anchor
        )
    }

    private mutating func allocate() -> Assignment {
        let assignment = Assignment(id: UUID(), number: nextNumber)
        nextNumber += 1
        return assignment
    }

    private static func serialKey(_ device: ADBDevice) -> String {
        Data(device.serial.utf8).base64EncodedString()
    }

    private static func displayModel(_ model: String?) -> String {
        let cleaned = (model ?? "").unicodeScalars.prefix(48).map { scalar in
            CharacterSet.alphanumerics.contains(scalar) ? String(scalar) : " "
        }.joined().split(separator: " ").joined(separator: " ")
        return cleaned.isEmpty ? "Android Device" : cleaned
    }

    private struct Assignment: Codable, Equatable, Sendable {
        let id: UUID
        let number: Int
        var port: UInt16? = nil
    }

    private struct SessionAssignment: Codable, Equatable, Sendable {
        let serial: String
        let assignment: Assignment
        var marker: ADBTransportMarker?
    }

    struct SessionTarget: Equatable, Sendable {
        let folderID: UUID
        let transportID: UInt64
        let serial: Data
        let marker: ADBTransportMarker?
    }

    struct DeviceTransport: Equatable, Sendable {
        let id: UInt64
        let marker: ADBTransportMarker?
    }

    struct ServerSelection: Codable, Equatable, Sendable {
        let port: UInt16?
        let id: UUID
        var handoffFromPort: UInt16?
        var isConfirmed: Bool
    }

    struct Endpoint: Hashable, Sendable {
        let port: UInt16?
        let selection: UUID?
        var session: UUID? = nil
        var listener: ADBListenerIdentity? = nil

        func check(_ state: DeviceFolderState) throws {
            guard state.endpoint == self else { throw ADBFileError.deviceUnavailable }
        }
    }
}
