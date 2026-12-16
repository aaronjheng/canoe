import Foundation

/// Unsaved edits mirrored into the machine-local SQLite store so they
/// survive relaunches without being written into the saved entity files. Keys are UUID strings
/// (JSON objects need string keys).
nonisolated struct VaultDrafts: Codable {
    var requests: [String: Request] = [:]
    var environments: [String: EnvironmentProfile] = [:]
    var workspaceVariables: [String: [Variable]] = [:]
    var collectionVariables: [String: [Variable]] = [:]
    var collectionAuthorizations: [String: Authorization] = [:]
    var folderAuthorizations: [String: Authorization] = [:]
    /// Scratch requests created without a collection context: they have no
    /// entity file to hold an edit draft, so the whole request mirrors here
    /// until an explicit save gives them a home (or the tab is discarded).
    var unfiledRequests: [String: Request] = [:]

    /// Declared explicitly because the decoding initializer below would
    /// otherwise suppress the memberwise one.
    init(
        requests: [String: Request] = [:],
        environments: [String: EnvironmentProfile] = [:],
        workspaceVariables: [String: [Variable]] = [:],
        collectionVariables: [String: [Variable]] = [:],
        collectionAuthorizations: [String: Authorization] = [:],
        folderAuthorizations: [String: Authorization] = [:],
        unfiledRequests: [String: Request] = [:]
    ) {
        self.requests = requests
        self.environments = environments
        self.workspaceVariables = workspaceVariables
        self.collectionVariables = collectionVariables
        self.collectionAuthorizations = collectionAuthorizations
        self.folderAuthorizations = folderAuthorizations
        self.unfiledRequests = unfiledRequests
    }

    var isEmpty: Bool {
        requests.isEmpty && environments.isEmpty
            && workspaceVariables.isEmpty && collectionVariables.isEmpty
            && collectionAuthorizations.isEmpty && folderAuthorizations.isEmpty
            && unfiledRequests.isEmpty
    }

    enum CodingKeys: String, CodingKey {
        case requests
        case environments
        case workspaceVariables
        case collectionVariables
        case collectionAuthorizations
        case folderAuthorizations
        case unfiledRequests
    }

    /// Every kind is optional and every value is decoded leniently, on purpose:
    /// this file holds the user's UNSAVED work, so it is the last place a
    /// synthesized (all-keys-required) decoder can hurt. A file written before
    /// a kind existed must still load, and one unreadable draft must cost only
    /// that draft - not the other kinds.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        requests = try container.decodeLossyMap(forKey: .requests)
        environments = try container.decodeLossyMap(forKey: .environments)
        // Every kind decodes lossily - a single malformed Variable or
        // Authorization row must drop only its own entry, never throw away
        // the whole file (the next mirror write would make that permanent).
        workspaceVariables = try container.decodeLossyMap(forKey: .workspaceVariables)
        collectionVariables = try container.decodeLossyMap(forKey: .collectionVariables)
        collectionAuthorizations = try container.decodeLossyMap(forKey: .collectionAuthorizations)
        folderAuthorizations = try container.decodeLossyMap(forKey: .folderAuthorizations)
        unfiledRequests = try container.decodeLossyMap(forKey: .unfiledRequests)
    }
}

nonisolated extension KeyedDecodingContainer {
    /// A `[String: T]` map that drops only the entries whose value fails to
    /// decode, keeping the rest of the map (and the file) usable. A malformed
    /// *container* still throws, for the same reason as `decodeLossyArray`:
    /// silently mapping it to an empty map would drop every draft in the file
    /// with no way to tell.
    func decodeLossyMap<T: Decodable>(forKey key: Key) throws -> [String: T] {
        guard let raw = try decodeIfPresent([String: Lossy<T>].self, forKey: key) else { return [:] }
        var result: [String: T] = [:]
        for (id, element) in raw {
            if let value = element.value { result[id] = value }
        }
        return result
    }
}
