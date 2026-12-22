import Foundation

enum OpenCodeError: LocalizedError {
    case noConfig, unreadable, noProvider

    var errorDescription: String? {
        switch self {
        case .noConfig: return "No OpenCode config found in ~/.config/opencode."
        case .unreadable: return "The OpenCode config isn't valid JSON."
        case .noProvider: return "No provider in the OpenCode config uses your LiteLLM server."
        }
    }
}

/// Adds LiteLLM models to the user's global OpenCode config.
/// Edits the text in place, so comments, formatting and existing model entries are kept.
enum OpenCodeConfig {
    /// Returns the names of the models that were added.
    static func sync(_ deployments: [ModelInfo.Deployment], server: URL) throws -> [String] {
        let file = try configFile()
        let text = try String(contentsOf: file, encoding: .utf8)
        let (updated, added) = try adding(deployments, server: server, to: text)
        if !added.isEmpty {
            try updated.write(to: file, atomically: true, encoding: .utf8)
        }
        return added
    }

    /// How OpenCode refers to LiteLLM models, e.g. "litellm/claude-opus-5-5".
    struct ModelIDs {
        var provider = "litellm"
        /// LiteLLM model name → the key OpenCode uses for it, where they differ.
        var keys: [String: String] = [:]

        func id(for name: String) -> String { "\(provider)/\(keys[name] ?? name)" }
    }

    /// Reads the provider and model keys from the OpenCode config, or falls back to "litellm/<model>".
    static func modelIDs(server: URL) -> ModelIDs {
        guard let file = try? configFile(),
              let text = try? String(contentsOf: file, encoding: .utf8),
              let providers = (try? parse(text))?["providers"] as? [String: Any],
              let (id, provider) = findProvider(in: providers, server: server) else { return ModelIDs() }
        var ids = ModelIDs(provider: id)
        let models = provider["models"] as? [String: Any] ?? [:]
        for (key, value) in models.sorted(by: { $0.key < $1.key }) {
            if let modelID = (value as? [String: Any])?["modelID"] as? String,
               models[modelID] == nil, ids.keys[modelID] == nil {
                ids.keys[modelID] = key
            }
        }
        return ids
    }

    private static func configFile() throws -> URL {
        let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/opencode")
        let files = ["opencode.jsonc", "opencode.json"].map { directory.appendingPathComponent($0) }
        guard let file = files.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw OpenCodeError.noConfig
        }
        // An atomic write would replace a symlink (common with dotfiles) instead of its target.
        return file.resolvingSymlinksInPath()
    }

    static func adding(
        _ deployments: [ModelInfo.Deployment], server: URL, to text: String
    ) throws -> (text: String, added: [String]) {
        let providers = try parse(text)["providers"] as? [String: Any] ?? [:]
        guard let (id, provider) = findProvider(in: providers, server: server) else { throw OpenCodeError.noProvider }

        let existing = provider["models"] as? [String: Any] ?? [:]
        let known = Set(existing.keys).union(existing.values.compactMap { ($0 as? [String: Any])?["modelID"] as? String })
        let missing = Dictionary(grouping: deployments.filter(\.isChat), by: \.model_name)
            .filter { !known.contains($0.key) }
            .sorted { $0.key < $1.key }
        guard !missing.isEmpty else { return (text, []) }

        let package = provider["package"] as? String ?? ""
        let entries = try missing.map { name, deployments in
            (name, try json(entry(name: name, deployments: deployments, providerPackage: package)))
        }

        let updated: String
        if provider["models"] != nil {
            updated = try insert(entries, into: ["providers", id, "models"], of: text)
        } else {
            let models = "{ " + entries.map { "\(quoted($0.0)): \($0.1)" }.joined(separator: ", ") + " }"
            updated = try insert([("models", models)], into: ["providers", id], of: text)
        }

        // Never save a config that OpenCode couldn't read back.
        let result = (try parse(updated)["providers"] as? [String: Any])?[id] as? [String: Any]
        let names = Set((result?["models"] as? [String: Any] ?? [:]).keys)
        guard names == Set(existing.keys).union(missing.map(\.key)) else { throw OpenCodeError.unreadable }
        return (updated, missing.map(\.key))
    }

    private static func parse(_ text: String) throws -> [String: Any] {
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: .json5Allowed),
              let object = root as? [String: Any] else { throw OpenCodeError.unreadable }
        return object
    }

    /// The provider pointing at the LiteLLM server, or else the one called "litellm".
    private static func findProvider(in providers: [String: Any], server: URL) -> (String, [String: Any])? {
        let objects = providers.compactMapValues { $0 as? [String: Any] }.sorted { $0.key < $1.key }
        let match = objects.first { _, provider in
            guard let base = (provider["settings"] as? [String: Any])?["baseURL"] as? String,
                  let url = URL(string: base) else { return false }
            return url.host == server.host && url.port == server.port
        }
        return (match ?? objects.first { $0.key == "litellm" }).map { ($0.key, $0.value) }
    }

    // MARK: - Model entries

    private static func entry(
        name: String, deployments: [ModelInfo.Deployment], providerPackage: String
    ) -> [String: Any] {
        let infos = deployments.map(\.model_info)
        var entry: [String: Any] = [
            "name": displayName(name),
            "capabilities": [
                "tools": infos.allSatisfy { $0.supports_function_calling != false },
                "input": infos.allSatisfy { $0.supports_vision == true } ? ["text", "image"] : ["text"],
                "output": ["text"],
            ] as [String: Any],
        ]

        // Claude can use an Anthropic provider as it is; other models need an OpenAI-style API.
        if providerPackage.contains("anthropic"), !name.contains("claude") {
            let package = name.contains("gpt") ? "openai" : "openai-compatible"
            entry["package"] = "@opencode/ai/providers/\(package)"
        }

        // Deployments of one model can differ: use the limits they all support, and the highest price.
        if let context = infos.compactMap(\.max_input_tokens).min(),
           let output = infos.compactMap(\.max_output_tokens).min() {
            entry["limit"] = ["context": Int(context), "output": Int(output)]
        }
        if let priciest = infos.max(by: { ($0.input_cost_per_token ?? 0) < ($1.input_cost_per_token ?? 0) }),
           let input = priciest.input_cost_per_token, let output = priciest.output_cost_per_token {
            var cost: [String: Any] = ["input": perMillion(input), "output": perMillion(output)]
            if let read = priciest.cache_read_input_token_cost {
                var cache = ["read": perMillion(read)]
                cache["write"] = priciest.cache_creation_input_token_cost.map(perMillion)
                cost["cache"] = cache
            }
            entry["cost"] = cost
        }
        return entry
    }

    /// Decimal avoids noise like 0.19999999999999998 in the config.
    private static func perMillion(_ perToken: Double) -> NSDecimalNumber {
        NSDecimalNumber(string: String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), perToken * 1_000_000))
    }

    /// e.g. "claude-opus-5-6" → "Claude Opus 5.6", "gpt-5.4-mini" → "GPT-5.4 Mini"
    private static func displayName(_ id: String) -> String {
        let name = id
            .replacingOccurrences(of: #"(?<=-\d)-(?=\d{1,2}(-|$))"#, with: ".", options: .regularExpression)
            .split(separator: "-")
            .map { ["gpt", "glm"].contains($0) ? $0.uppercased() : $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
        return name.replacingOccurrences(of: "GPT ", with: "GPT-")
    }

    private static func json(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private static func quoted(_ string: String) -> String {
        let data = try? JSONSerialization.data(
            withJSONObject: string, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return String(decoding: data ?? Data(), as: UTF8.self)
    }

    // MARK: - Text editing

    /// Adds `"key": value` lines at the end of the object at `path`.
    private static func insert(_ entries: [(String, String)], into path: [String], of text: String) throws -> String {
        var bytes = Array(text.utf8)
        guard let object = findObject(path, in: bytes) else { throw OpenCodeError.unreadable }

        let newline = UInt8(ascii: "\n")
        let isBlank: (UInt8) -> Bool = { $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t") }
        let lineStart = (bytes[..<object.close].lastIndex(of: newline) ?? -1) + 1
        let indent = String(decoding: bytes[lineStart...].prefix(while: isBlank), as: UTF8.self)
        let closesOwnLine = bytes[lineStart..<object.close].allSatisfy(isBlank)

        let last = bytes[object.lastToken]
        let isEmpty = last == UInt8(ascii: "{")
        let hasTrailingComma = last == UInt8(ascii: ",")

        var added = entries.map { "\(indent)  \(quoted($0.0)): \($0.1)" }.joined(separator: ",\n")
        added += hasTrailingComma ? ",\n" : "\n"
        if !closesOwnLine { added = "\n" + added + indent }

        bytes.insert(contentsOf: Array(added.utf8), at: closesOwnLine ? lineStart : object.close)
        if !isEmpty && !hasTrailingComma {
            bytes.insert(UInt8(ascii: ","), at: object.lastToken + 1)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Finds the closing brace of the object at `path`, and the last character before it
    /// that isn't whitespace or part of a comment.
    private static func findObject(_ path: [String], in bytes: [UInt8]) -> (close: Int, lastToken: Int)? {
        var keys: [String?] = []
        var pendingString: String?
        var key: String?
        var lastToken = 0
        var i = 0
        while i < bytes.count {
            let next = i + 1 < bytes.count ? bytes[i + 1] : 0
            switch bytes[i] {
            case UInt8(ascii: " "), UInt8(ascii: "\t"), UInt8(ascii: "\r"), UInt8(ascii: "\n"):
                i += 1
                continue
            case UInt8(ascii: "/") where next == UInt8(ascii: "/"):
                while i < bytes.count, bytes[i] != UInt8(ascii: "\n") { i += 1 }
                continue
            case UInt8(ascii: "/") where next == UInt8(ascii: "*"):
                i += 2
                while i + 1 < bytes.count, !(bytes[i] == UInt8(ascii: "*") && bytes[i + 1] == UInt8(ascii: "/")) { i += 1 }
                i += 2
                continue
            case UInt8(ascii: "\""):
                let start = i
                i += 1
                while i < bytes.count, bytes[i] != UInt8(ascii: "\"") { i += bytes[i] == UInt8(ascii: "\\") ? 2 : 1 }
                guard i < bytes.count else { return nil }
                pendingString = (try? JSONSerialization.jsonObject(
                    with: Data(bytes[start...i]), options: .fragmentsAllowed)) as? String
            case UInt8(ascii: ":"):
                key = pendingString
            case UInt8(ascii: ","):
                key = nil
            case UInt8(ascii: "{"), UInt8(ascii: "["):
                keys.append(key)
                key = nil
            case UInt8(ascii: "}"), UInt8(ascii: "]"):
                // The first entry is the root object, which has no key.
                if keys.dropFirst().elementsEqual(path.map(Optional.some)) { return (i, lastToken) }
                guard keys.popLast() != nil else { return nil }
            default:
                break
            }
            lastToken = i
            i += 1
        }
        return nil
    }
}
