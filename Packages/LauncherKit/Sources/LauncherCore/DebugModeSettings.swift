// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
public struct DebugModeSettings: Codable, Equatable, Sendable {
    public enum Profile: String, Codable, CaseIterable, Sendable {
        case standard, graphics, sound, login, network, custom
    }

    public enum Topic: String, Codable, CaseIterable, Sendable {
        case errors, libraries, processes, graphics, metalHUD, sound, input, network, services, systemLog
    }

    public var enabled: Bool
    public var profile: Profile
    public var topics: Set<Topic>
    public var extraChannels: String

    public init(enabled: Bool = false, profile: Profile = .standard,
        topics: Set<Topic> = [.errors, .libraries, .processes], extraChannels: String = "") {
        self.enabled = enabled
        self.profile = profile
        self.topics = topics
        self.extraChannels = extraChannels
    }

    public var activeTopics: Set<Topic> {
        let standard: Set<Topic> = [.errors, .libraries, .processes]
        switch profile {
        case .standard: return standard
        case .graphics: return standard.union([.graphics, .metalHUD])
        case .sound: return standard.union([.sound, .systemLog])
        case .login: return standard.union([.services])
        case .network: return standard.union([.network])
        case .custom: return topics
        }
    }

    public static func validChannels(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        guard text.utf8.count <= 512 else { return false }
        return text.utf8.split(separator: 44, omittingEmptySubsequences: false).allSatisfy { item in
            let channel: Substring.UTF8View
            if let sign = item.firstIndex(where: { $0 == 43 || $0 == 45 }) {
                let level = item[..<sign]
                guard level.isEmpty || ["err", "warn", "fixme", "trace"].contains(String(decoding: level, as: UTF8.self)) else {
                    return false
                }
                channel = item[item.index(after: sign)...]
            } else { channel = item }
            return !channel.isEmpty && channel.allSatisfy { byte in
                switch byte {
                case 48...57, 65...90, 95, 97...122: return true
                default: return false
                }
            }
        }
    }

    private enum CodingKeys: CodingKey { case enabled, profile, topics, extraChannels }

    public init(from decoder: any Decoder) throws {
        self.init()
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? values.decode(Bool.self, forKey: .enabled)) ?? false
        if let rawProfile = try? values.decode(String.self, forKey: .profile) {
            profile = Profile(rawValue: rawProfile) ?? .standard
        }
        if let rawTopics = try? values.decode([String].self, forKey: .topics) {
            topics = Set(rawTopics.compactMap(Topic.init(rawValue:)))
        }
        extraChannels = (try? values.decode(String.self, forKey: .extraChannels)) ?? ""
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(enabled, forKey: .enabled)
        try values.encode(profile, forKey: .profile)
        try values.encode(topics.map(\.rawValue).sorted(), forKey: .topics)
        try values.encode(extraChannels, forKey: .extraChannels)
    }
}
