import Foundation

public struct HostProfile: Codable, Identifiable, Equatable, Hashable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: UInt16
    public var fingerprint: String
    public var note: String

    public init(
        id: UUID = UUID(),
        name: String,
        host: String,
        port: UInt16 = 48910,
        fingerprint: String = "",
        note: String = ""
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.fingerprint = fingerprint
        self.note = note
    }
}

/// Persistent multi-machine host manager backed by UserDefaults (`kagami.hosts.v1`).
final class HostStore: ObservableObject {
    private static let storageKey = "kagami.hosts.v1"
    private static let selectedKey = "kagami.selectedHostId.v1"

    @Published var hosts: [HostProfile] = [] {
        didSet { save() }
    }
    @Published var selectedHostId: UUID? {
        didSet {
            if let id = selectedHostId {
                UserDefaults.standard.set(id.uuidString, forKey: Self.selectedKey)
            }
        }
    }

    var selectedHost: HostProfile? {
        hosts.first { $0.id == selectedHostId } ?? hosts.first
    }

    init() {
        load()
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([HostProfile].self, from: data),
           !decoded.isEmpty {
            self.hosts = decoded
        } else {
            let initial = HostProfile(
                name: "nolan-arch",
                host: "192.168.5.11",
                port: 48910,
                fingerprint: "",
                note: "CachyOS • AMD Radeon 780M"
            )
            self.hosts = [initial]
        }

        if let idStr = UserDefaults.standard.string(forKey: Self.selectedKey),
           let uuid = UUID(uuidString: idStr),
           hosts.contains(where: { $0.id == uuid }) {
            self.selectedHostId = uuid
        } else {
            self.selectedHostId = hosts.first?.id
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(hosts) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    func upsert(_ profile: HostProfile) {
        if let idx = hosts.firstIndex(where: { $0.id == profile.id }) {
            hosts[idx] = profile
        } else {
            hosts.append(profile)
        }
        selectedHostId = profile.id
    }

    func delete(_ profile: HostProfile) {
        hosts.removeAll { $0.id == profile.id }
        if selectedHostId == profile.id {
            selectedHostId = hosts.first?.id
        }
    }

    func ensureHost(host: String, port: UInt16) -> HostProfile {
        if let existing = hosts.first(where: { $0.host == host && $0.port == port }) {
            selectedHostId = existing.id
            return existing
        }
        let created = HostProfile(name: host, host: host, port: port, note: "CLI Host")
        upsert(created)
        return created
    }
}
