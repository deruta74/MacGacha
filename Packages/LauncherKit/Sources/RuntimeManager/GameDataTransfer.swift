// SPDX-License-Identifier: GPL-3.0-only
// MacGacha — https://github.com/deruta74/MacGacha — see LICENSE and NOTICE (additional term under GPL section 7(b)).
import Foundation

struct GameDataSource: Sendable {
    let name: String
    let modified: Date
    let values: [String: [WineRegistryValue]]
}

struct GameDataPlan: Equatable, Sendable {
    var additions: [String: [WineRegistryValue]] = [:]
    var valueCount = 0
    var albumEntryCount = 0
    var isEmpty: Bool { additions.isEmpty }
    var retainedBytes: Int { WineRegistryText.retainedBytes(additions) }
}

package enum GameDataTransfer {
    private typealias RegistryName = [UInt16]
    static let maxValueBytes = 1 << 20
    static let maxImportRetainedBytes = 16 << 20
    static let maxImportFileBytes = 64 << 20
    private static let software = registryName("Software")
    private static let sdk = registryName("miHoYoSDK")

    package static func isSourcePrefixName(_ name: String, gameID: String) -> Bool {
        let prefix = (gameID + "-").utf8
        let bytes = name.utf8
        guard bytes.first != 0x2e, bytes.starts(with: prefix) else { return false }
        let family = bytes.dropFirst(prefix.count)
        return family.elementsEqual("d3dmetal".utf8) || family.starts(with: "d3dmetal-".utf8)
            || family.elementsEqual("dxmt".utf8) || family.starts(with: "dxmt-".utf8)
    }

    static func plan(
        current: [String: [WineRegistryValue]],
        occupied: [String: [String]] = [:],
        sources: [GameDataSource],
        product: String,
        albumPhotoExists: ((_ account: String, _ id: String) throws -> Bool)?
    ) throws -> GameDataPlan {
        let isGameKey = gameKeyFilter(for: product)
        var keys: [RegistryName: KeyPlan] = [:]
        var changedKeys: [RegistryName] = []
        for (path, values) in current.sorted(by: { $0.key < $1.key }) where isGameKey(path) {
            keys[registryName(path), default: KeyPlan(path: path)].rememberCurrent(values)
        }
        for (path, names) in occupied.sorted(by: { $0.key < $1.key }) where isGameKey(path) {
            keys[registryName(path), default: KeyPlan(path: path)].rememberOccupied(names)
        }

        let newestFirst = sources.sorted {
            $0.modified == $1.modified ? $0.name < $1.name : $0.modified > $1.modified
        }
        for source in newestFirst {
            for (path, values) in source.values.sorted(by: { $0.key < $1.key }) where isGameKey(path) {
                let key = registryName(path)
                let hadKey = keys[key] != nil
                let alreadyChanged = keys[key]?.additions.isEmpty == false
                let changed = try keys[key, default: KeyPlan(path: path)].consider(values, albumPhotoExists: albumPhotoExists)
                if changed && !alreadyChanged { changedKeys.append(key) }
                // A rejected value must not pick the spelling of an otherwise missing key.
                if !hadKey && !changed { keys.removeValue(forKey: key) }
            }
        }

        var plan = GameDataPlan()
        for key in changedKeys {
            // Swift dictionaries cannot hold two canonically equivalent paths. Never mix their values.
            guard let result = keys[key], plan.additions[result.path] == nil else { continue }
            plan.additions[result.path] = result.additions
            plan.valueCount += result.valueCount
            plan.albumEntryCount += result.albumEntryCount
        }
        return plan
    }

    static func gameKeyFilter(for product: String) -> (String) -> Bool {
        let productName = registryName(product)
        return { isGameKey($0, product: productName) }
    }

    static func containsImportedValues(_ additions: [String: [WineRegistryValue]], in text: String,
        keyFilter: @escaping (String) -> Bool) throws -> Bool {
        var expected: [RegistryName: [RegistryName: WineRegistryValue]] = [:]
        for (path, values) in additions {
            let key = registryName(path)
            for value in values { expected[key, default: [:]][registryName(value.name)] = value }
        }
        let valid = try WineRegistryText.checkImport(text, keyFilter: keyFilter, maxValueBytes: maxValueBytes) { path, name in
            let key = registryName(path)
            guard let value = expected[key]?.removeValue(forKey: registryName(name)) else { return nil }
            if expected[key]?.isEmpty == true { expected.removeValue(forKey: key) }
            return value
        }
        return valid && expected.isEmpty
    }

    private static func isGameKey(_ path: String, product: RegistryName) -> Bool {
        let parts = path.unicodeScalars.split(separator: "\\", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count >= 2, registryName(String(parts[0])) == software else { return false }
        return registryName(String(parts[1])) == sdk
            || (parts.count >= 3 && !parts[1].isEmpty && !parts[2].isEmpty && registryName(String(parts[2])) == product)
    }

    private static func registryName(_ name: String) -> RegistryName {
        // Use Wine's lowercase direction without canonical normalization or multi-scalar expansions.
        var units: RegistryName = []
        units.reserveCapacity(name.utf16.count)
        for scalar in name.unicodeScalars {
            if scalar.value >= 0x41 && scalar.value <= 0x5a {
                units.append(UInt16(scalar.value + 0x20))
            } else if scalar.value <= 0x7f {
                units.append(UInt16(scalar.value))
            } else {
                let lower = scalar.properties.lowercaseMapping.unicodeScalars
                if lower.count == 1, let mapped = lower.first {
                    units.append(contentsOf: mapped.utf16)
                } else {
                    units.append(contentsOf: scalar.utf16)
                }
            }
        }
        return units
    }

    private struct KeyPlan {
        let path: String
        var additions: [WineRegistryValue] = []
        var valueCount = 0
        var albumEntryCount = 0
        private var current: [RegistryName: WineRegistryValue] = [:]
        private var occupied: Set<RegistryName> = []
        private var offsets: [RegistryName: Int] = [:]

        init(path: String) {
            self.path = path
        }

        mutating func rememberCurrent(_ values: [WineRegistryValue]) {
            for value in values { current[registryName(value.name)] = value }
        }

        mutating func rememberOccupied(_ names: [String]) {
            for name in names { occupied.insert(registryName(name)) }
        }

        mutating func consider(
            _ values: [WineRegistryValue],
            albumPhotoExists: ((String, String) throws -> Bool)?
        ) throws -> Bool {
            let previousCount = additions.count
            for value in values {
                let identity = registryName(value.name)
                let foldedName = String(decoding: identity, as: UTF16.self)
                guard !foldedName.contains("webview_render_method") else { continue }
                let offset = offsets[identity]
                let existing = offset.map { additions[$0] } ?? current[identity]
                // A missing decoded payload doesn't mean the value can be replaced or merged.
                if existing == nil && occupied.contains(identity) { continue }
                if let albumPhotoExists,
                   let match = foldedName.wholeMatch(of: /userlocaldata_([0-9]+)_(20015|20027|20038)_h[0-9]+/) {
                    let kind: AlbumKind = match.2 == "20038" ? .ids : .metadata
                    guard let merged = try kind.merging(existing: existing, source: value, photoExists: {
                        try albumPhotoExists(String(match.1), $0)
                    }) else { continue }
                    if let offset {
                        additions[offset] = WineRegistryValue(
                            name: additions[offset].name, type: value.type, data: merged.data
                        )
                    } else {
                        offsets[identity] = additions.count
                        additions.append(WineRegistryValue(name: value.name, type: value.type, data: merged.data))
                    }
                    albumEntryCount += merged.count
                } else if existing == nil {
                    offsets[identity] = additions.count
                    additions.append(value)
                    valueCount += 1
                }
            }
            return additions.count != previousCount
        }
    }

    private enum AlbumKind {
        case ids, metadata

        private struct Entry {
            let id: String
            let json: [UInt8]
        }

        private var brackets: (open: UInt8, close: UInt8) {
            self == .ids ? (0x5b, 0x5d) : (0x7b, 0x7d)
        }

        func merging(
            existing: WineRegistryValue?,
            source: WineRegistryValue,
            photoExists: (String) throws -> Bool
        ) rethrows -> (data: Data, count: Int)? {
            guard let candidates = entries(in: source) else { return nil }
            let current: [Entry]
            if let existing {
                guard let decoded = entries(in: existing) else { return nil }
                current = decoded
            } else {
                current = []
            }
            var seen = Set(current.map(\.id))
            let added = try candidates.filter { entry in
                if self == .metadata {
                    guard !entry.id.isEmpty, entry.id.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return false }
                }
                guard !seen.contains(entry.id), try photoExists(entry.id) else { return false }
                seen.insert(entry.id)
                return true
            }
            guard !added.isEmpty else { return nil }
            var json = Data([brackets.open])
            for entry in current + added {
                if json.count > 1 { json.append(0x2c) }
                json.append(contentsOf: entry.json)
            }
            json.append(brackets.close)
            if existing?.data.last == 0 || source.data.last == 0 { json.append(0) }
            // A merge must remain readable by the bounded registry parser on the next run.
            guard json.count <= GameDataTransfer.maxValueBytes else { return nil }
            return (json, added.count)
        }

        private func entries(in value: WineRegistryValue) -> [Entry]? {
            guard value.type == 3, value.data.count <= GameDataTransfer.maxValueBytes else { return nil }
            let payload = value.data.last == 0 ? value.data.dropLast() : value.data
            guard String(data: payload, encoding: .utf8) != nil,
                  (try? JSONSerialization.jsonObject(with: payload)) != nil,
                  let fields = orderedFields(in: payload) else { return nil }
            var entries: [Entry] = []
            var seen: Set<String> = []
            for field in fields {
                let id: String
                switch self {
                case .ids:
                    let number = String(decoding: field, as: UTF8.self)
                    guard number.wholeMatch(of: /-?(0|[1-9][0-9]*)/) != nil else { return nil }
                    id = number == "-0" ? "0" : number
                case .metadata:
                    guard let key = objectKey(in: field),
                          seen.insert(key).inserted else { return nil }
                    id = key
                }
                entries.append(Entry(id: id, json: field))
            }
            return entries
        }

        private func objectKey(in field: [UInt8]) -> String? {
            var escaped = false
            for index in field.indices.dropFirst() {
                let byte = field[index]
                if escaped { escaped = false }
                else if byte == 0x5c { escaped = true }
                else if byte == 0x22 { return try? JSONDecoder().decode(String.self, from: Data(field[...index])) }
            }
            return nil
        }

        private func orderedFields(in payload: Data) -> [[UInt8]]? {
            // Foundation validates the JSON. Scan the top-level separators separately so object
            // order and opaque values survive without round-tripping numbers through Foundation.
            var fields: [[UInt8]] = []
            var field: [UInt8] = []
            var depth = 0
            var inString = false
            var escaped = false
            var started = false
            var ended = false
            for byte in payload {
                if inString {
                    field.append(byte)
                    if escaped { escaped = false }
                    else if byte == 0x5c { escaped = true }
                    else if byte == 0x22 { inString = false }
                    continue
                }
                if byte == 0x20 || byte == 0x09 || byte == 0x0a || byte == 0x0d { continue }
                guard !ended else { return nil }
                if !started {
                    guard byte == brackets.open else { return nil }
                    started = true
                    continue
                }
                if depth == 0 {
                    if byte == brackets.close {
                        guard !field.isEmpty || fields.isEmpty else { return nil }
                        if !field.isEmpty { fields.append(field) }
                        ended = true
                        continue
                    }
                    if byte == 0x2c {
                        guard !field.isEmpty else { return nil }
                        fields.append(field)
                        field = []
                        continue
                    }
                }
                switch byte {
                case 0x22: inString = true
                case 0x7b, 0x5b: depth += 1
                case 0x7d, 0x5d: depth -= 1
                default: break
                }
                field.append(byte)
            }
            return ended ? fields : nil
        }
    }
}
