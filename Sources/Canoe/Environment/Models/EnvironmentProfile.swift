import Foundation

/// A named set of variables that can be substituted into requests using
/// the `{{variable}}` syntax. Persisted as one JSON file per environment.
/// Environments are workspace-scoped: each belongs to exactly one workspace.
nonisolated struct EnvironmentProfile: Identifiable, Codable, Hashable, Sendable {
    var id: UUID = UUID()
    var name: String = "New Environment"
    var orderIndex: Int = 0
    var createdAt: Date = Date()
    /// Owning workspace. Optional only for decoding legacy files written
    /// before scoping existed - those are migrated on load.
    var workspaceID: UUID?
    var variables: [Variable] = []

    init(
        id: UUID = UUID(),
        name: String = "New Environment",
        orderIndex: Int = 0,
        workspaceID: UUID? = nil
    ) {
        self.id = id
        self.name = name
        self.orderIndex = orderIndex
        self.workspaceID = workspaceID
    }

    /// A flat dictionary of enabled `key: value` pairs for variable
    /// resolution. Disabled variables and blank keys are skipped.
    var variablesDictionary: [String: String] {
        variables.resolvingDictionary()
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case orderIndex
        case createdAt
        case workspaceID
        case variables
    }

    /// Tolerant like the other vault models: an absent key falls back to its
    /// default, and a single malformed variable row is skipped instead of
    /// taking the whole environment file - and every variable in it - down.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? "New Environment"
        orderIndex = try container.decodeIfPresent(Int.self, forKey: .orderIndex) ?? 0
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        workspaceID = try container.decodeIfPresent(UUID.self, forKey: .workspaceID)
        variables = try container.decodeLossyArray(forKey: .variables)
    }
}
/// Transition alias for the pre-rename environment name. Remove once all call sites use `EnvironmentProfile` directly.
typealias EnvProfile = EnvironmentProfile
