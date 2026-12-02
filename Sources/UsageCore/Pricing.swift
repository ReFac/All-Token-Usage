import Foundation

public struct OfficialRate: Codable, Equatable, Identifiable, Sendable {
    public let vendor: String
    public let model: String
    public let input: Decimal
    public let output: Decimal
    public let cacheRead: Decimal?
    public let cacheWrite: Decimal?
    public let longCacheWrite: Decimal?
    public let minimumInput: Int64
    public let offPeak: OffPeakPrice?

    public var id: String { "\(vendor):\(model):\(minimumInput)" }

    public init(
        vendor: String, model: String, input: Decimal, output: Decimal, cacheRead: Decimal? = nil,
        cacheWrite: Decimal? = nil, longCacheWrite: Decimal? = nil, minimumInput: Int64 = 0,
        offPeak: OffPeakPrice? = nil
    ) {
        self.vendor = vendor
        self.model = model
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.longCacheWrite = longCacheWrite
        self.minimumInput = minimumInput
        self.offPeak = offPeak
    }

    func estimate(_ record: UsageRecord) -> Decimal? {
        guard let inputCount = record.tokens.input, let outputCount = record.tokens.output else { return nil }
        let discount = offPeak.flatMap { $0.applies(at: record.timestamp) ? $0 : nil }
        let input = discount?.input ?? self.input
        let output = discount?.output ?? self.output
        let cacheRead = discount?.cacheRead ?? self.cacheRead
        if record.tokens.cachedInput == nil, let cacheRead, cacheRead != input { return nil }
        if record.tokens.cacheWrite == nil, let cacheWrite, cacheWrite != input { return nil }
        let reads = record.tokens.cachedInput ?? 0
        let writes = record.tokens.cacheWrite ?? 0
        let longWrites = record.cacheWriteLong ?? 0
        guard reads <= inputCount, writes <= inputCount - reads, longWrites <= writes,
              reads == 0 || cacheRead != nil else { return nil }
        let regular = Decimal(inputCount - reads - writes) * input
        let hit = Decimal(reads) * (cacheRead ?? input)
        let short = Decimal(writes - longWrites) * (cacheWrite ?? input)
        let long = Decimal(longWrites) * (longCacheWrite ?? cacheWrite ?? input)
        return (regular + hit + short + long + Decimal(outputCount) * output) / Decimal(1_000_000)
    }
}

public struct OfficialPriceSource: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let url: URL
    public var rates: [OfficialRate] = []
    public var fetchedAt: Date?
    public var message: String?

    public var displayName: String { id == "cursor" ? Provider.cursor.name : name }
}

public struct PricingCatalog: Codable, Equatable, Sendable {
    public private(set) var sources: [OfficialPriceSource] = PricingFeed.sources
    public private(set) var lastAttemptAt: Date?

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let cached = try values.decodeIfPresent([OfficialPriceSource].self, forKey: .sources) ?? []
        sources = PricingFeed.sources.map { configured in
            guard let entry = cached.first(where: { $0.id == configured.id }) else { return configured }
            var merged = configured
            merged.rates = entry.rates
            merged.fetchedAt = entry.fetchedAt
            merged.message = entry.message
            return merged
        }
        sources += cached.filter { entry in !PricingFeed.sources.contains { $0.id == entry.id } }
        lastAttemptAt = try values.decodeIfPresent(Date.self, forKey: .lastAttemptAt)
    }

    public var rates: [OfficialRate] { sources.flatMap(\.rates) }

    mutating func apply(_ results: [OfficialPriceSource], attempt: Date) {
        for var source in results {
            if let prior = sources.first(where: { $0.id == source.id }) {
                let lostOffPeak = source.id == "deepseek" && !source.rates.isEmpty
                    && !source.rates.contains { $0.offPeak != nil }
                    && prior.rates.contains { $0.offPeak != nil }
                if source.rates.isEmpty || lostOffPeak {
                    source.rates = prior.rates
                    source.fetchedAt = prior.fetchedAt
                    if lostOffPeak {
                        source.message = "Could not refresh the official off-peak tariff."
                    }
                }
            }
            if let index = sources.firstIndex(where: { $0.id == source.id }) {
                sources[index] = source
            } else {
                sources.append(source)
            }
        }
        lastAttemptAt = attempt
    }

    struct ModelKey: Hashable {
        let model: String
        let vendor: String?
        let provider: Provider
    }

    func estimate(_ record: UsageRecord) -> Decimal? {
        if let amount = record.reportedCostUSD { return amount }
        guard let model = record.model, let input = record.tokens.input else { return nil }
        let key = ModelKey(model: model, vendor: record.modelVendor, provider: record.provider)
        return rates(for: key).first { $0.minimumInput <= input }?.estimate(record)
    }

    func rates(for key: ModelKey) -> [OfficialRate] {
        let model = PricingParser.modelID(key.model)
        let fallback = model.replacingOccurrences(of: #"-(?:20\d{2}-\d{2}-\d{2}|20\d{6}|latest)$"#,
                                                  with: "", options: .regularExpression)
        let owner = key.vendor?.lowercased()
        let vendor = if model.hasPrefix("claude-") { "anthropic" }
            else if model.hasPrefix("gpt-") || model.range(of: #"^o[1-9](?:-|$)"#, options: .regularExpression) != nil { "openai" }
            else if model.hasPrefix("grok-") { "xai" }
            else if model.hasPrefix("gemini-") { "google" }
            else if model.hasPrefix("glm-") { "zai" }
            else if model.hasPrefix("kimi-") || model.hasPrefix("moonshot-") { "moonshot" }
            else if model.hasPrefix("composer-") { "cursor" }
            else if model.hasPrefix("minimax-") { "minimax" }
            else if model.hasPrefix("deepseek-") { "deepseek" }
            else if model.hasPrefix("mimo-") { "mimo" }
            else if model.hasPrefix("muse-") { "muse" }
            else { owner ?? "" }

        var owners = [vendor]
        if key.provider == .cursor && vendor != "cursor" { owners.insert("cursor", at: 0) }
        var result: [OfficialRate] = []
        for owner in owners {
            let available = sources.first { $0.id == owner }?.rates ?? []
            for name in model == fallback ? [model] : [model, fallback] {
                let tiers = available.filter { $0.model == name }.sorted { $0.minimumInput > $1.minimumInput }
                result.append(contentsOf: tiers)
            }
        }
        return result
    }
}

/// Reuse the model/tier match while preserving each request's published rate and input threshold.
struct RecordPricing {
    let catalog: PricingCatalog
    private var models: [PricingCatalog.ModelKey: [OfficialRate]] = [:]

    init(_ catalog: PricingCatalog) { self.catalog = catalog }

    mutating func estimate(_ record: UsageRecord) -> Decimal? {
        if let amount = record.reportedCostUSD { return amount }
        guard let model = record.model, let input = record.tokens.input else { return nil }
        let key = PricingCatalog.ModelKey(model: model, vendor: record.modelVendor, provider: record.provider)
        let rates: [OfficialRate]
        if let cached = models[key] {
            rates = cached
        } else {
            rates = catalog.rates(for: key)
            models[key] = rates
        }
        return rates.first { $0.minimumInput <= input }?.estimate(record)
    }
}

public extension UsageSnapshot {
    func estimatedSpend(origin: UsageOrigin, exclusions: UsageSourceExclusions, interval: DateInterval?) -> CostSummary {
        var prices = RecordPricing(pricing)
        var cost = CostSummary()
        for (index, row) in records.enumerated() {
            if index.isMultiple(of: 256), Task.isCancelled { break }
            guard origin.includes(row), exclusions.includes(row) else { continue }
            if let interval, !(row.timestamp.map { $0 >= interval.start && $0 < interval.end } ?? false) { continue }
            cost.append(prices.estimate(row))
        }
        return cost
    }
}

public struct CostSummary: Codable, Sendable {
    public private(set) var estimatedUSD: Decimal = 0
    public private(set) var pricedEvents = 0
    public private(set) var unpricedEvents = 0

    mutating func append(_ amount: Decimal?) {
        if let amount {
            estimatedUSD += amount
            pricedEvents += 1
        } else {
            unpricedEvents += 1
        }
    }

    public var text: String {
        guard pricedEvents > 0 else { return "—" }
        return estimatedUSD.formatted(.currency(code: "USD").precision(.fractionLength(2...6)))
            + (unpricedEvents > 0 ? " +" : "")
    }
}

enum PricingFeed {
    static let sources = [
        source("openai", "OpenAI", "https://developers.openai.com/api/docs/pricing"),
        source("anthropic", "Anthropic", "https://platform.claude.com/docs/en/about-claude/pricing.md"),
        source("xai", "xAI", "https://docs.x.ai/developers/pricing"),
        source("google", "Google Gemini", "https://aistudio.google.com/docs/pricing.md"),
        source("cursor", Provider.cursor.name, "https://docs.grok.com/build/agents-window/models-and-pricing"),
        source("zai", "GLM · Z.ai", "https://docs.z.ai/guides/overview/pricing"),
        source("minimax", "MiniMax", "https://platform.minimax.io/docs/pricing/overview.md"),
        source("moonshot", "Kimi · Moonshot AI", "https://platform.kimi.ai/docs/pricing/chat"),
        source("deepseek", "DeepSeek", "https://api-docs.deepseek.com/quick_start/pricing/"),
        source("mimo", "Xiaomi MiMo", "https://mimo.mi.com/docs/en-US/price/pay-as-you-go"),
        source("muse", "Muse · Meta", "https://dev.meta.ai/docs/pricing-rate-limits"),
    ]

    private static func source(_ id: String, _ name: String, _ url: String) -> OfficialPriceSource {
        OfficialPriceSource(id: id, name: name, url: URL(string: url)!)
    }

    static func fetchAll() async -> [OfficialPriceSource] {
        await withTaskGroup(of: OfficialPriceSource.self, returning: [OfficialPriceSource].self) { group in
            for source in sources { group.addTask { await fetch(source) } }
            var completed: [OfficialPriceSource] = []
            for await result in group { completed.append(result) }
            return completed
        }
    }

    private static func fetch(_ configured: OfficialPriceSource) async -> OfficialPriceSource {
        var source = configured
        do {
            // The official Markdown publishes both Standard context tiers in one table.
            let url = ["openai", "zai"].contains(source.id) ? source.url.appendingPathExtension("md") : source.url
            var request = URLRequest(url: url, timeoutInterval: 18)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
            request.setValue(source.id == "mimo" ? "text/markdown" : "text/html,*/*;q=0.8", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.url?.isHTTPS == true,
                  (200..<300).contains(http.statusCode), data.count <= 12_000_000 else {
                throw UsageError.operation("The official page could not be downloaded.")
            }
            let retrievedAt = Date()
            source.rates = PricingParser.parse(String(decoding: data, as: UTF8.self), vendor: source.id, asOf: retrievedAt)
            guard !source.rates.isEmpty else { throw UsageError.invalidData("No standard USD token prices matched.") }
            source.fetchedAt = retrievedAt
        } catch {
            source.message = error.localizedDescription
        }
        return source
    }
}

enum PricingParser {
    static func parse(_ page: String, vendor: String, asOf: Date = Date()) -> [OfficialRate] {
        let result: [OfficialRate] = switch vendor {
        case "openai": openAI(page)
        case "anthropic": anthropic(page)
        case "xai": xAI(page)
        case "google": google(page, asOf: asOf)
        case "minimax": miniMax(page)
        case "moonshot": moonshot(page)
        case "zai": glm(page)
        case "deepseek": deepSeek(page)
        case "mimo": miMo(page)
        case "muse": muse(page)
        default: generic(page, vendor: vendor)
        }
        var unique: [String: OfficialRate] = [:]
        for rate in result where unique[rate.id] == nil { unique[rate.id] = rate }
        return unique.values.sorted { $0.id < $1.id }
    }

    static func modelID(_ text: String) -> String {
        let raw = text.lowercased().split(separator: "/").last.map(String.init) ?? text.lowercased()
        var name = raw.replacingOccurrences(of: #"\s*\((?:deprecated|retired|limited availability)[^)]*\).*"#,
                                             with: "", options: .regularExpression)
        name = name.replacingOccurrences(of: #"[^a-z0-9.\-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if name.hasPrefix("claude-") { name = name.replacingOccurrences(of: ".", with: "-") }
        return name
    }

    private static func pattern(_ regex: String, on text: String) -> [[String]] {
        guard let expression = try? NSRegularExpression(pattern: regex) else { return [] }
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { match in
            (0..<match.numberOfRanges).map { index in
                Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
            }
        }
    }

    private static func dollars(_ text: String) -> [Decimal] {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "free" { return [0] }
        return pattern(#"\$\s*([0-9]+(?:\.[0-9]+)?)"#, on: text)
            .compactMap { Decimal(string: $0[1], locale: Locale(identifier: "en_US_POSIX")) }
    }

    private static func price(_ value: Any) -> Decimal? {
        if let number = value as? NSNumber { return number.decimalValue }
        guard let text = value as? String else { return nil }
        return dollars(text).first
    }

    private static func entities(_ text: String) -> String {
        let replacements = ["&quot;": "\"", "&#34;": "\"", "&apos;": "'", "&#39;": "'",
                            "&lt;": "<", "&gt;": ">", "&nbsp;": " ", "&amp;": "&"]
        var decoded = text
        for entity in replacements.keys.sorted() where entity != "&amp;" {
            if let value = replacements[entity] { decoded = decoded.replacingOccurrences(of: entity, with: value) }
        }
        return decoded.replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func text(_ html: String) -> String {
        entities(html.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func tables(_ page: String) -> [[[String]]] {
        pattern(#"(?is)<table\b[^>]*>(.*?)</table>"#, on: page).map { table in
            pattern(#"(?is)<tr\b[^>]*>(.*?)</tr>"#, on: table[1]).map { row in
                pattern(#"(?is)<t[dh]\b[^>]*>(.*?)</t[dh]>"#, on: row[1]).map { text($0[1]) }
            }
        }
    }

    private static func generic(_ page: String, vendor: String) -> [OfficialRate] {
        tables(page).flatMap { rows -> [OfficialRate] in
            guard let header = rows.first?.map({ $0.lowercased() }),
                  header.first == "model" || header.first == "name",
                  let input = header.firstIndex(of: "input"),
                  let output = header.firstIndex(of: "output") else { return [] }
            let read = header.firstIndex(of: "cached input") ?? header.firstIndex(of: "cache read")
            let write = header.firstIndex(of: "cache write")
            return rows.dropFirst().compactMap { row in
                guard row.count == header.count, let incoming = price(row[input]), let outgoing = price(row[output]) else { return nil }
                return OfficialRate(
                    vendor: vendor, model: modelID(row[0]), input: incoming, output: outgoing,
                    cacheRead: read.flatMap { price(row[$0]) }, cacheWrite: write.flatMap { price(row[$0]) }
                )
            }
        }
    }

    private static func anthropic(_ page: String) -> [OfficialRate] {
        page.split(separator: "\n").compactMap { raw in
            let row = raw.trimmingCharacters(in: .whitespaces).split(separator: "|", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard row.count == 6, row[0].hasPrefix("Claude "),
                  let incoming = price(row[1]), let outgoing = price(row[5]) else { return nil }
            let name = row[0].components(separatedBy: " (").first ?? row[0]
            let over = pattern(#"for prompts over ([0-9,]+) tokens"#, on: row[0]).first
            let minimum = over.flatMap { Int64($0[1].replacingOccurrences(of: ",", with: "")) }.map { $0 + 1 } ?? 0
            return OfficialRate(
                vendor: "anthropic", model: modelID(name), input: incoming, output: outgoing,
                cacheRead: price(row[4]), cacheWrite: price(row[2]), longCacheWrite: price(row[3]), minimumInput: minimum
            )
        }
    }

    private static func xAI(_ page: String) -> [OfficialRate] {
        tables(page).flatMap { rows -> [OfficialRate] in
            guard let header = rows.first, header.contains("Short context") || header.contains("Context") else { return [] }
            return rows.compactMap { row -> [OfficialRate]? in
                guard row.count >= 5, row[0].hasPrefix("grok-"),
                      let name = row[0].split(separator: " ").first,
                      let input = price(row[2]), let output = price(row[4]) else { return nil }
                var result = [OfficialRate(
                    vendor: "xai", model: String(name), input: input, output: output, cacheRead: price(row[3])
                )]
                if row.count >= 8, let longInput = price(row[5]), let longOutput = price(row[7]),
                   let line = pattern(#"([0-9]+)\s*k\s+tokens"#, on: row[0]).first,
                   let threshold = Int64(line[1]) {
                    result.append(OfficialRate(
                        vendor: "xai", model: String(name), input: longInput, output: longOutput,
                        cacheRead: price(row[6]), minimumInput: threshold * 1_000
                    ))
                }
                return result
            }.flatMap { $0 }
        }
    }

    private static func openAI(_ page: String) -> [OfficialRate] {
        let sections = page.components(separatedBy: "\n### ")
        guard let standard = sections.first(where: { $0.hasPrefix("Standard pricing data\n") }),
              let threshold = pattern(#"(?i)Long context:\s*>\s*([0-9]+)K\s+input tokens"#, on: page).first,
              let thousands = Int64(threshold[1]), thousands > 0, thousands <= (Int64.max - 1) / 1_000
        else { return [] }
        let minimumInput = thousands * 1_000 + 1

        func row(_ line: Substring) -> [String] {
            line.split(separator: "|", omittingEmptySubsequences: false).dropFirst().dropLast()
                .map { $0.trimmingCharacters(in: .whitespaces) }
        }

        let standardRates = standard.split(separator: "\n").filter { $0.hasPrefix("|") }.flatMap { line -> [OfficialRate] in
            let cells = row(line)
            switch cells.count {
            case 4:
                return openAIRate(cells).map { [$0] } ?? []
            case 11:
                let short = openAIRate(Array(cells.prefix(6)))
                let long = openAIRate([cells[0]] + cells.suffix(5), minimumInput: minimumInput)
                return [short, long].compactMap { $0 }
            default:
                return []
            }
        }
        guard standardRates.contains(where: { $0.minimumInput > 0 }) else { return [] }

        let specializedHeading = "| Category | Model | Input | Output | Cached input | 30m write | 12h write |"
        let specialized = sections.first { $0.hasPrefix("Grouped Pricing Table data\n") && $0.contains(specializedHeading) }
        let specializedRates = specialized?.split(separator: "\n").filter { $0.hasPrefix("|") }.compactMap { line -> OfficialRate? in
            let cells = row(line)
            guard cells.count == 7 else { return nil }
            let minimum = cells[1].hasSuffix(" (long context)") ? minimumInput : 0
            return openAIRate(Array(cells.dropFirst()), minimumInput: minimum)
        } ?? []
        return standardRates + specializedRates
    }

    private static func openAIRate(_ row: [String], minimumInput: Int64 = 0) -> OfficialRate? {
        guard let name = row[0].split(separator: " ").first,
              let incoming = price(row[1]), let outgoing = price(row[2]) else { return nil }
        return OfficialRate(
            vendor: "openai", model: modelID(String(name)), input: incoming, output: outgoing,
            cacheRead: price(row[3]), cacheWrite: row.count >= 5 ? price(row[4]) : nil,
            longCacheWrite: row.count >= 6 ? price(row[5]) : nil, minimumInput: minimumInput
        )
    }

    private static func google(_ page: String, asOf: Date) -> [OfficialRate] {
        let markdown = page.contains("{% id=&quot;") ? entities(page) : page
        let sections = markdown.components(separatedBy: "\n## ")
        return sections.flatMap { section -> [OfficialRate] in
            let heading = String(section.prefix { $0 != "\n" })
            guard let found = pattern(#"id="((?:gemini|gemma)-[^"]+)""#, on: heading).first else { return [] }
            let name = found[1]
            let standard = pattern(#"(?is)\{%\s*tab title="Standard"\s*%\}(.*?)\{%\s*/tab\s*%\}"#, on: section).first?[1]
            guard let table = pattern(#"(?is)\{%\s*table\s*%\}(.*?)\{%\s*/table\s*%\}"#, on: standard ?? section).first?[1] else { return [] }
            guard table.contains("per 1M tokens in USD") else { return [] }
            var cells: [String: String] = [:]
            for row in table.components(separatedBy: "\n  ---") {
                let fields = pattern(#"(?m)^\s*\* (.+(?:\n(?!\s*\* ).+)*)"#, on: row)
                guard fields.count >= 3 else { continue }
                cells[fields[0][1].lowercased(), default: ""] = fields.last?[1] ?? ""
            }
            guard let rawInput = cells.first(where: { $0.key.hasPrefix("input price") })?.value,
                  let rawOutput = cells.first(where: { $0.key.hasPrefix("output price") })?.value,
                  !isGooglePerItemPrice(rawInput), !isGooglePerItemPrice(rawOutput),
                  let input = effectivePrice(rawInput, asOf: asOf), let output = effectivePrice(rawOutput, asOf: asOf) else { return [] }
            let rawCache = cells.first(where: { $0.key.hasPrefix("context caching price") })?.value ?? ""
            let result = OfficialRate(vendor: "google", model: name, input: input, output: output,
                                      cacheRead: effectivePrice(rawCache, asOf: asOf))
            guard rawInput.contains("> 200k"), rawOutput.contains("> 200k"),
                  let longerInput = dollars(rawInput).dropFirst().first,
                  let longerOutput = dollars(rawOutput).dropFirst().first else { return [result] }
            return [result, OfficialRate(
                vendor: "google", model: name, input: longerInput, output: longerOutput,
                cacheRead: rawCache.contains("> 200k") ? dollars(rawCache).dropFirst().first : result.cacheRead,
                minimumInput: 200_001
            )]
        }
    }

    private static func isGooglePerItemPrice(_ raw: String) -> Bool {
        !pattern(#"^\s*\$[0-9.]+\s+(?:per|/)\s+(?:image|video|audio|second|minute)\b"#, on: raw).isEmpty
    }

    private static func effectivePrice(_ raw: String, asOf: Date) -> Decimal? {
        let values = dollars(raw)
        if let date = pattern(#"starting ([A-Z][a-z]+ [0-9]{1,2}, 20[0-9]{2})"#, on: raw).first,
           let next = values.dropFirst().first {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "America/Los_Angeles")
            formatter.dateFormat = "MMMM d, yyyy"
            if let start = formatter.date(from: date[1]), asOf >= start { return next }
        }
        return values.first
    }

    private static func miniMax(_ page: String) -> [OfficialRate] {
        guard let text = pattern(#"(?ms)^## LLM\s*$(.*?)(?=^## |\z)"#, on: page).first?[1] else { return [] }
        let standard = text.components(separatedBy: "[tab] Priority")[0]
        return standard.split(separator: "\n").compactMap { line in
            let cells = line.trimmingCharacters(in: CharacterSet(charactersIn: "> |"))
                .components(separatedBy: "|")
            guard cells.count == 4,
                  let label = pattern(#"^\s*\*\*(MiniMax-[A-Za-z0-9.\-]+)\*\*"#, on: cells[0]).first,
                  let input = dollars(cells[1]).last, let output = dollars(cells[2]).last,
                  let cache = dollars(cells[3]).last else { return nil }
            var minimum: Int64 = 0
            if cells[0].contains(">") {
                guard let limit = pattern(#">\s*(\d+)k\s+input"#, on: cells[0]).first,
                      let threshold = Int64(limit[1]), threshold <= (Int64.max - 1) / 1_000 else { return nil }
                minimum = threshold * 1_000 + 1
            }
            return OfficialRate(vendor: "minimax", model: modelID(label[1]), input: input,
                                output: output, cacheRead: cache, minimumInput: minimum)
        }
    }

    private static func moonshot(_ page: String) -> [OfficialRate] {
        let plain = page.replacingOccurrences(of: #"\\""#, with: "\"")
        return pattern(#"`(kimi-[a-z0-9.\-]+)`\}?\)?,((?:`\$[0-9.]+\s*/\s*MTok`,?){3,5})"#, on: plain).compactMap { match in
            let values = dollars(match[2])
            guard values.count >= 3 else { return nil }
            return OfficialRate(
                vendor: "moonshot", model: match[1], input: values[0], output: values[1], cacheRead: values[2],
                cacheWrite: values.count > 3 ? values[3] : nil, longCacheWrite: values.count > 4 ? values[4] : nil
            )
        }
    }

    private static func glm(_ page: String) -> [OfficialRate] {
        let rows = page.split(whereSeparator: \.isNewline).compactMap { line -> [String]? in
            let content = line.trimmingCharacters(in: CharacterSet(charactersIn: "> "))
            guard content.hasPrefix("|") else { return nil }
            return content.split(separator: "|", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespaces) }
        }
        let html = tables(page).flatMap { $0 }
        return (rows + html).compactMap { row in
            guard row.count == 5, row[0].uppercased().hasPrefix("GLM-"),
                  let input = dollars(row[1]).first, let output = dollars(row[4]).first else { return nil }
            let cache = dollars(row[2]).first ?? (row[2] == "-" || row[2] == "\\" ? input : nil)
            return OfficialRate(vendor: "zai", model: modelID(row[0]), input: input, output: output, cacheRead: cache)
        }
    }

    private static func deepSeek(_ page: String) -> [OfficialRate] {
        guard let rows = tables(page).first(where: { $0.first?.first?.uppercased() == "MODEL" }),
              let header = rows.first, header.count > 1 else { return [] }
        let modelIDs = header.dropFirst().map { modelID(String($0.split(separator: " ").first ?? "")) }
        let version = rows.first { $0.first?.uppercased() == "MODEL VERSION" }
        let note = pattern(#"(?i)peak hours are\s+([^<.]+?)\s+UTC,\s*Monday through Friday"#, on: text(page)).first
        let windows = note.map { match in
            pattern(#"(\d{2}):(\d{2})\s*[-–—]\s*(\d{2}):(\d{2})"#, on: match[1]).compactMap { range -> OffPeakPrice.Window? in
                guard let firstHour = Int(range[1]), let firstMinute = Int(range[2]),
                      let lastHour = Int(range[3]), let lastMinute = Int(range[4]),
                      firstHour < 24, firstMinute < 60, lastHour <= 24, lastMinute < 60 else { return nil }
                let start = firstHour * 60 + firstMinute
                let end = lastHour * 60 + lastMinute
                return start < end && end <= 1440 ? .init(start: start, end: end) : nil
            }
        } ?? []
        var peak: [[Decimal]] = []
        var offPeak: [[Decimal]] = []
        var pricing = false
        for row in rows {
            if row.first?.uppercased().hasPrefix("PRICING") == true { pricing = true }
            guard pricing else { continue }
            let prices = row.suffix(modelIDs.count).compactMap { dollars($0).first }
            guard prices.count == modelIDs.count else { continue }
            let marker = row.dropLast(modelIDs.count).last?.uppercased()
            if marker == "PEAK" { peak.append(prices) }
            if marker == "OFF-PEAK" { offPeak.append(prices) }
        }
        guard peak.count == 3 else { return [] }
        return modelIDs.enumerated().flatMap { index, name -> [OfficialRate] in
            guard name.hasPrefix("deepseek-") else { return [] }
            var names = [name]
            if let version, version.count == header.count { names.append(modelID(version[index + 1])) }
            if name == "deepseek-flash", page.contains("deepseek-v4-flash-vision-exp") {
                names += ["deepseek-v4-flash", "deepseek-v4-flash-vision-exp"]
            }
            let discount = offPeak.count == 3 && !windows.isEmpty
                ? OffPeakPrice(input: offPeak[1][index], output: offPeak[2][index], cacheRead: offPeak[0][index], peakUTC: windows) : nil
            return names.map { OfficialRate(vendor: "deepseek", model: $0, input: peak[1][index],
                                            output: peak[2][index], cacheRead: peak[0][index], offPeak: discount) }
        }
    }

    private static func miMo(_ page: String) -> [OfficialRate] {
        var rates: [OfficialRate] = []
        for rows in tables(page) {
            var isRealtime = false
            for row in rows {
                if row.count == 5 { isRealtime = row[0].lowercased().contains("real-time") }
                guard isRealtime, row.count >= 4,
                      let read = dollars(row[row.count - 3]).first,
                      let input = dollars(row[row.count - 2]).first,
                      let output = dollars(row[row.count - 1]).first else { continue }
                let models = pattern(#"(?i)\bmimo-v[0-9][a-z0-9.\-]+"#, on: row[row.count - 4])
                rates += models.map { OfficialRate(vendor: "mimo", model: modelID($0[0]), input: input,
                                                  output: output, cacheRead: read, cacheWrite: 0) }
            }
        }
        return rates
    }

    private static func muse(_ page: String) -> [OfficialRate] {
        pattern(#"(?is)<h3\b[^>]*>.*?</h3>(.*?)(<table\b[^>]*>.*?</table>)"#, on: page).flatMap { section -> [OfficialRate] in
            let names = pattern(#"\bmuse-(?:wonder|spark|ember)-[0-9.]+(?:-contributor)?"#, on: text(section[1]))
                .map { $0[0].trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
            guard !names.isEmpty, let rows = tables(section[2]).first, rows.count == 4,
                  rows.allSatisfy({ $0.count == 3 }),
                  rows[1][0] == "Cached input", rows[2][0] == "Input", rows[3][0] == "Output" else { return [] }
            let threshold = pattern(#"(?i)over\s+([0-9]+)K input tokens"#, on: rows[0][2]).first
                .flatMap { Int64($0[1]) }.flatMap { $0 < 1_000_000 ? $0 * 1_000 + 1 : nil }
            return names.flatMap { name -> [OfficialRate] in
                let columns = threshold == nil ? [name.hasSuffix("-contributor") ? 1 : 2] : [1, 2]
                return columns.compactMap { column in
                    guard let input = dollars(rows[2][column]).first, let output = dollars(rows[3][column]).first else { return nil }
                    return OfficialRate(vendor: "muse", model: name, input: input, output: output,
                                        cacheRead: dollars(rows[1][column]).first, minimumInput: column == 2 ? threshold ?? 0 : 0)
                }
            }
        }
    }
}
