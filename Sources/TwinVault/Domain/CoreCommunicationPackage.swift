import CryptoKit
import Foundation

// MARK: - coos-communication-package/1 (the whole wire format lives in this file)
//
// Company OS Core receives approved meetings through `POST /api/v1/communications/packages`
// (migration 038). The contract is owned by Company OS:
// `contracts/coos-communication-package-1.schema.json` and its fixtures, copied under
// `Tests/TwinVaultTests/Fixtures/coos-communication-package-1/`.
//
// Everything that knows field names, JSON types, canonicalization or Core's rejection codes is
// here, so a contract change after Codex's review of Core touches one file. The builder
// (`CoreCommunicationPackageBuilder`) only fills the typed model; the sender only moves bytes.
//
// Never in a package: audio, the transcript or any part of it beyond the literal quote of a fact.

/// A JSON value with the distinctions the contract needs: integers only (no fractions or
/// exponents, RFC 8785 profile of the contract) and booleans apart from numbers.
indirect enum CoreJSON: Equatable, Sendable {
    case object([String: CoreJSON])
    case array([CoreJSON])
    case string(String)
    case integer(Int64)
    /// An integer outside Int64, kept exactly as its decimal text (Python's ints are unbounded,
    /// so Core digests and checks it exactly; Codex r1 P3).
    case bigInteger(String)
    case bool(Bool)
    case null

    subscript(key: String) -> CoreJSON? {
        if case let .object(members) = self { return members[key] }
        return nil
    }

    subscript(index: Int) -> CoreJSON? {
        if case let .array(items) = self, items.indices.contains(index) { return items[index] }
        return nil
    }

    func clampedIntegers() -> CoreJSON {
        switch self {
        case let .object(members): return .object(members.mapValues { $0.clampedIntegers() })
        case let .array(items): return .array(items.map { $0.clampedIntegers() })
        case let .bigInteger(text): return .integer(text.hasPrefix("-") ? .min : .max)
        default: return self
        }
    }

    /// Exact order of two integers, as Python compares its ints. Nil if either is not one.
    static func compareIntegers(_ a: CoreJSON, _ b: CoreJSON) -> ComparisonResult? {
        func parts(_ value: CoreJSON) -> (negative: Bool, digits: String)? {
            switch value {
            case let .integer(number): return (number < 0, String(number.magnitude))
            case let .bigInteger(text): return (text.hasPrefix("-"), String(text.drop { $0 == "-" }))
            default: return nil
            }
        }
        guard let x = parts(a), let y = parts(b) else { return nil }
        let xZero = x.digits == "0", yZero = y.digits == "0"
        let xSign = xZero ? 0 : (x.negative ? -1 : 1), ySign = yZero ? 0 : (y.negative ? -1 : 1)
        if xSign != ySign { return xSign < ySign ? .orderedAscending : .orderedDescending }
        let magnitude: ComparisonResult = x.digits.count != y.digits.count
            ? (x.digits.count < y.digits.count ? .orderedAscending : .orderedDescending)
            : (x.digits == y.digits ? .orderedSame : (x.digits < y.digits ? .orderedAscending : .orderedDescending))
        guard xSign < 0, magnitude != .orderedSame else { return magnitude }
        return magnitude == .orderedAscending ? .orderedDescending : .orderedAscending
    }
}

/// Why a package is not acceptable, with the code Core answers for the same problem
/// (`comms_intake.py`, §5 of the design). `path` points at the field, never at its value.
struct CorePackageRejection: Error, Equatable, Sendable, CustomStringConvertible {
    let status: Int
    let code: String
    let path: String?

    init(_ status: Int, _ code: String, path: String? = nil) {
        self.status = status
        self.code = code
        self.path = path
    }

    static func schema(_ path: String) -> CorePackageRejection { .init(400, "schema_invalid", path: path) }

    var description: String { path.map { "\(status) \(code) \($0)" } ?? "\(status) \(code)" }
}

enum CoreCommunicationContract {
    static let contract = "coos-communication-package"
    static let major: Int64 = 1
    static let minor: Int64 = 0
    /// 1.1 («Solo el resumen», Core047): topics, who wrote the summary and tasks without an assignee.
    static let summaryOnlyMinor: Int64 = 1
    static let summaryOnlyDetail = "summary_only"
    static let canonicalization = "rfc8785-zeroed-integrity-field-v1"
    static let requestKind = "publish_conversation_version"
    static let zeroDigest = String(repeating: "0", count: 64)
    static let maxBodyBytes = 256 * 1024
    static let sources: Set<String> = ["twinvault", "meetily_converter", "whatsapp_bridge", "linkedin_agent", "mail_reader"]
    static let captureModes: Set<String> = ["microphone", "system_audio", "multi_channel", "imported_recording", "imported_transcript"]
    static let categories: Set<String> = ["meeting_metadata", "participants", "summary", "commitments", "facts"]
    static let summaryOnlyCategories: Set<String> = categories.union(["topics"])
    static let summaryOrigins: Set<String> = ["local_model", "local_model_edited", "owner"]
    static let maxTopics = 8
    static let maxTopicLength = 80
    static let maxDueTextLength = 100
    static let maxParticipants = 50
    static let maxCommitments = 30
    static let maxFacts = 40
    static let maxFindings = 50
    static let maxSummaryLines = 6
    static let maxSummaryLength = 1200
    static let maxTitleLength = 300
    static let maxDisplayNameLength = 200
    static let maxCommitmentLength = 500
    static let maxQuoteLength = 200
    static let maxMeetingDuration: TimeInterval = 12 * 3600

    /// communication-facts-catalog/1, PROVISIONAL in Core (first cut, to confirm with TwinVault).
    static let factsCatalog: [String: Set<String>] = [
        "canal_preferido": ["email", "telefono", "whatsapp", "linkedin", "presencial", "videollamada"],
        "canal_a_evitar": ["email", "telefono", "whatsapp", "linkedin"],
        "idioma_preferido": ["es", "ca", "en", "fr", "de", "it", "pt"],
        "horario_preferido": ["manana", "mediodia", "tarde", "noche"],
        "tratamiento": ["tu", "usted"],
        "formato_preferido": ["one_pager", "presentacion", "documento_largo", "resumen_breve", "llamada"],
        "antelacion_aviso": ["mismo_dia", "un_dia", "una_semana", "mas_de_una_semana"],
    ]
}

// MARK: - Strict JSON parsing and RFC 8785 canonical form

extension CoreJSON {
    /// Parses UTF-8 JSON. Rejects (400 `schema_invalid`, path "/") anything Core's
    /// `json.loads` + `canonical_bytes` would reject: invalid UTF-8, non-JSON constants,
    /// numbers with a fraction or exponent, non-ASCII keys.
    static func parse(_ data: Data) throws -> CoreJSON {
        var parser = Parser(bytes: Array(data))
        let value = try parser.parseDocument()
        try value.checkCanonicalProfile()
        return value
    }

    /// RFC 8785 for the contract's profile (integers only, ASCII keys): keys sorted, no
    /// whitespace, strings as Python's `json.dumps(ensure_ascii=False)` writes them.
    func canonicalBytes() throws -> Data {
        try checkCanonicalProfile()
        var out = [UInt8]()
        write(into: &out)
        return Data(out)
    }

    private func checkCanonicalProfile() throws {
        switch self {
        case let .object(members):
            for (key, value) in members {
                guard key.unicodeScalars.allSatisfy(\.isASCII) else { throw CorePackageRejection.schema("key") }
                try value.checkCanonicalProfile()
            }
        case let .array(items):
            for item in items { try item.checkCanonicalProfile() }
        default:
            break
        }
    }

    private func write(into out: inout [UInt8]) {
        switch self {
        case .null: out += Array("null".utf8)
        case let .bool(value): out += Array((value ? "true" : "false").utf8)
        case let .integer(value): out += Array(String(value).utf8)
        case let .bigInteger(text): out += Array(text.utf8)
        case let .string(value): Self.writeString(value, into: &out)
        case let .array(items):
            out.append(UInt8(ascii: "["))
            for (index, item) in items.enumerated() {
                if index > 0 { out.append(UInt8(ascii: ",")) }
                item.write(into: &out)
            }
            out.append(UInt8(ascii: "]"))
        case let .object(members):
            out.append(UInt8(ascii: "{"))
            // ASCII keys: UTF-16 order (RFC 8785) equals code point order (Python sort_keys).
            let keys = members.keys.sorted { Array($0.utf16).lexicographicallyPrecedes(Array($1.utf16)) }
            for (index, key) in keys.enumerated() {
                if index > 0 { out.append(UInt8(ascii: ",")) }
                Self.writeString(key, into: &out)
                out.append(UInt8(ascii: ":"))
                members[key]!.write(into: &out)
            }
            out.append(UInt8(ascii: "}"))
        }
    }

    private static func writeString(_ value: String, into out: inout [UInt8]) {
        out.append(UInt8(ascii: "\""))
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += Array("\\\"".utf8)
            case "\\": out += Array("\\\\".utf8)
            case "\u{08}": out += Array("\\b".utf8)
            case "\u{0C}": out += Array("\\f".utf8)
            case "\n": out += Array("\\n".utf8)
            case "\r": out += Array("\\r".utf8)
            case "\t": out += Array("\\t".utf8)
            default:
                if scalar.value < 0x20 {
                    out += Array(String(format: "\\u%04x", scalar.value).utf8)
                } else {
                    out += Array(String(scalar).utf8)
                }
            }
        }
        out.append(UInt8(ascii: "\""))
    }

    private struct Parser {
        let bytes: [UInt8]
        var index = 0
        var depth = 0

        static let invalid = CorePackageRejection.schema("/")

        mutating func parseDocument() throws -> CoreJSON {
            skipWhitespace()
            let value = try parseValue()
            skipWhitespace()
            guard index == bytes.count else { throw Self.invalid }
            return value
        }

        mutating func skipWhitespace() {
            while index < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[index]) { index += 1 }
        }

        mutating func parseValue() throws -> CoreJSON {
            guard index < bytes.count else { throw Self.invalid }
            switch bytes[index] {
            case UInt8(ascii: "{"): return try parseObject()
            case UInt8(ascii: "["): return try parseArray()
            case UInt8(ascii: "\""): return .string(try parseString())
            case UInt8(ascii: "t"): try expect("true"); return .bool(true)
            case UInt8(ascii: "f"): try expect("false"); return .bool(false)
            case UInt8(ascii: "n"): try expect("null"); return .null
            default: return try parseNumber()
            }
        }

        mutating func expect(_ literal: String) throws {
            let expected = Array(literal.utf8)
            guard index + expected.count <= bytes.count, Array(bytes[index..<index + expected.count]) == expected else {
                throw Self.invalid
            }
            index += expected.count
        }

        mutating func parseObject() throws -> CoreJSON {
            depth += 1
            guard depth <= 64 else { throw Self.invalid }
            defer { depth -= 1 }
            index += 1
            var members: [String: CoreJSON] = [:]
            skipWhitespace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "}") { index += 1; return .object(members) }
            while true {
                skipWhitespace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: "\"") else { throw Self.invalid }
                let key = try parseString()
                skipWhitespace()
                guard index < bytes.count, bytes[index] == UInt8(ascii: ":") else { throw Self.invalid }
                index += 1
                skipWhitespace()
                members[key] = try parseValue()   // last duplicate wins, as in Python
                skipWhitespace()
                guard index < bytes.count else { throw Self.invalid }
                if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                if bytes[index] == UInt8(ascii: "}") { index += 1; return .object(members) }
                throw Self.invalid
            }
        }

        mutating func parseArray() throws -> CoreJSON {
            depth += 1
            guard depth <= 64 else { throw Self.invalid }
            defer { depth -= 1 }
            index += 1
            var items: [CoreJSON] = []
            skipWhitespace()
            if index < bytes.count, bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
            while true {
                skipWhitespace()
                items.append(try parseValue())
                skipWhitespace()
                guard index < bytes.count else { throw Self.invalid }
                if bytes[index] == UInt8(ascii: ",") { index += 1; continue }
                if bytes[index] == UInt8(ascii: "]") { index += 1; return .array(items) }
                throw Self.invalid
            }
        }

        mutating func parseNumber() throws -> CoreJSON {
            let start = index
            if index < bytes.count, bytes[index] == UInt8(ascii: "-") { index += 1 }
            let digitsStart = index
            while index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) { index += 1 }
            let digits = index - digitsStart
            guard digits > 0, !(digits > 1 && bytes[digitsStart] == UInt8(ascii: "0")) else { throw Self.invalid }
            // A fraction or exponent is a float in Python: Core rejects it (`canonical_bytes`).
            if index < bytes.count, [UInt8(ascii: "."), UInt8(ascii: "e"), UInt8(ascii: "E")].contains(bytes[index]) {
                throw CorePackageRejection.schema("number")
            }
            guard let text = String(bytes: bytes[start..<index], encoding: .utf8) else { throw Self.invalid }
            if let value = Int64(text) { return .integer(value) }
            // Python refuses integers of more than 4300 digits (`sys.int_info.default_max_str_digits`).
            guard digits <= 4300 else { throw Self.invalid }
            return .bigInteger(text)
        }

        mutating func parseString() throws -> String {
            index += 1
            var scalars = String.UnicodeScalarView()
            var run = [UInt8]()
            func flush() throws {
                guard !run.isEmpty else { return }
                guard let text = String(bytes: run, encoding: .utf8) else { throw Self.invalid }
                scalars.append(contentsOf: text.unicodeScalars)
                run.removeAll(keepingCapacity: true)
            }
            while true {
                guard index < bytes.count else { throw Self.invalid }
                let byte = bytes[index]
                if byte == UInt8(ascii: "\"") { index += 1; try flush(); return String(scalars) }
                if byte < 0x20 { throw Self.invalid }
                if byte != UInt8(ascii: "\\") { run.append(byte); index += 1; continue }
                try flush()
                index += 1
                guard index < bytes.count else { throw Self.invalid }
                let escape = bytes[index]
                index += 1
                switch escape {
                case UInt8(ascii: "\""): scalars.append("\"")
                case UInt8(ascii: "\\"): scalars.append("\\")
                case UInt8(ascii: "/"): scalars.append("/")
                case UInt8(ascii: "b"): scalars.append("\u{08}")
                case UInt8(ascii: "f"): scalars.append("\u{0C}")
                case UInt8(ascii: "n"): scalars.append("\n")
                case UInt8(ascii: "r"): scalars.append("\r")
                case UInt8(ascii: "t"): scalars.append("\t")
                case UInt8(ascii: "u"):
                    var code = try hex4()
                    if (0xD800...0xDBFF).contains(code) {
                        guard index + 1 < bytes.count, bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u") else {
                            throw Self.invalid
                        }
                        index += 2
                        let low = try hex4()
                        guard (0xDC00...0xDFFF).contains(low) else { throw Self.invalid }
                        code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                    }
                    guard let scalar = Unicode.Scalar(code) else { throw Self.invalid }
                    scalars.append(scalar)
                default:
                    throw Self.invalid
                }
            }
        }

        mutating func hex4() throws -> UInt32 {
            guard index + 4 <= bytes.count, let text = String(bytes: bytes[index..<index + 4], encoding: .ascii),
                  let value = UInt32(text, radix: 16) else { throw Self.invalid }
            index += 4
            return value
        }
    }
}

// MARK: - What Core's refusals mean for TwinVault

/// How the sender treats a 4xx answer from Core, by its `code` (§5 and `STATE_CODES`).
enum CoreIntakeAnswer: Equatable, Sendable {
    /// The package's content is refused (layers 1–3): not sent again as it is.
    case contentRefused
    /// The key, the installation or the configuration on either side is wrong: stop, keep the
    /// meeting pending; it goes once it is fixed.
    case configuration
    /// Core holds another version of the meeting (`stale_head`, `conversation_exists`): TwinVault
    /// does not know Core's current head, so the owner reconciles it in Company OS.
    case reconcile
    /// TwinVault built the request wrongly (size, media type, header, reused manifest, the same
    /// key with another body) or Core answered something unknown: stop, keep pending with the
    /// sealed package kept for diagnosis, show the reason.
    case clientDefect

    static let configurationCodes: Set<String> = [
        "invalid_credentials", "ambiguous_credentials", "owner_not_participant", "installation_mismatch",
        "source_mismatch", "approval_mismatch", "approval_mode_mismatch", "comms_forbidden", "comms_not_found",
        "comms_not_installed", "policy_not_active", "policy_superseded", "policy_mismatch",
    ]
    static let reconcileCodes: Set<String> = ["stale_head", "conversation_exists"]
    static let clientDefectCodes: Set<String> = [
        "request_too_large", "unsupported_media_type", "idempotency_header_mismatch", "manifest_reused",
        "idempotency_conflict",
    ]
    /// Core's state changed while it handled the request: the same sealed package and key are
    /// sent again (the sender retries them like a 5xx); never a new key.
    static let retrySameCodes: Set<String> = ["comms_state_changed", "comms_busy"]
    /// Codes that, on a 404 or a 503, are Core's own answer and not a missing route or an outage.
    static let configurationOnRouteErrors: Set<String> = ["comms_not_found", "comms_not_installed"]
    /// Content codes from Core's validator (layers 1–3) and TwinVault's own build checks.
    static func isContent(_ code: String) -> Bool {
        code == "schema_invalid" || code == "package_invalid" || code == "comms_invalid"
            || code.hasPrefix("local_") || code.hasPrefix("manifest_") && code != "manifest_reused"
            || contentCodes.contains(code)
    }

    static let contentCodes: Set<String> = [
        "digest_mismatch", "approval_digest_mismatch", "subject_mismatch", "reviewed_after_approval",
        "approved_after_creation", "summary_not_admitted", "summary_too_long", "quote_invalid",
        "fact_not_in_catalog", "participant_ref_unknown", "commitment_owner_unknown", "duplicate_ref",
        "category_not_declared", "category_missing", "meeting_times_invalid", "language_invalid",
        "stamp_invalid", "text_invalid", "evidence_invalid", "health_invalid", "unknown_owner",
        "no_certified_transcript", "not_approved", "invalid_owner_email", "invalid_installation_id",
        "invalid_meeting_times",
    ]

    static func classify(status: Int, code: String) -> CoreIntakeAnswer {
        if status == 401 || configurationCodes.contains(code) { return .configuration }
        if reconcileCodes.contains(code) { return .reconcile }
        if status == 413 || status == 415 || clientDefectCodes.contains(code) { return .clientDefect }
        if isContent(code) { return .contentRefused }
        if status == 409 { return .reconcile }
        if status == 403 { return .configuration }
        // 400 and 422 carry content errors from layers 1–3; Core's codes there are not all listed
        // in §5, so an unknown 400/422 is still treated as content.
        if status == 400 || status == 422 { return .contentRefused }
        return .clientDefect
    }
}

// MARK: - Digest

enum CoreCommunicationDigest {
    /// `rfc8785-zeroed-integrity-field-v1`: SHA-256 of the canonical form with
    /// `integrity.manifest_sha256` and `approval.approved_manifest_sha256` set to 64 zeros
    /// (created if missing, like Core's `setdefault`).
    static func manifestSHA256(of document: CoreJSON) throws -> String {
        guard case var .object(root) = document else { throw CorePackageRejection.schema("/") }
        for (section, field) in [("integrity", "manifest_sha256"), ("approval", "approved_manifest_sha256")] {
            var members: [String: CoreJSON] = [:]
            if case let .object(existing)? = root[section] { members = existing }
            members[field] = .string(CoreCommunicationContract.zeroDigest)
            root[section] = .object(members)
        }
        let bytes = try CoreJSON.object(root).canonicalBytes()
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Typed model (what TwinVault fills in)
//
// Encoding policy: an optional that is nil is left out, except `due_on`, which is always written
// (null when there is no date), as in Core's fixtures. Null and absent hash differently, but each
// side hashes the document as sent, so both are valid; this policy keeps the fixtures byte-equal.

struct CoreCommunicationPackage: Codable, Equatable, Sendable {
    struct SchemaRef: Codable, Equatable, Sendable {
        var contract = CoreCommunicationContract.contract
        var major = CoreCommunicationContract.major
        var minor = CoreCommunicationContract.minor
    }

    struct Manifest: Codable, Equatable, Sendable {
        var manifestID: String
        var createdAt: String
        var producer = "twinvault"
        var producerVersion: String
        var idempotencyKey: String
        var requestKind = CoreCommunicationContract.requestKind
        enum CodingKeys: String, CodingKey {
            case manifestID = "manifest_id", createdAt = "created_at", producer
            case producerVersion = "producer_version", idempotencyKey = "idempotency_key", requestKind = "request_kind"
        }
    }

    struct Origin: Codable, Equatable, Sendable {
        var namespace = "twinvault"
        var installationID: String
        var localWorkspaceID: String
        var conversationID: String
        var conversationKind = "meeting"
        enum CodingKeys: String, CodingKey {
            case namespace, installationID = "installation_id", localWorkspaceID = "local_workspace_id"
            case conversationID = "conversation_id", conversationKind = "conversation_kind"
        }
    }

    struct TranscriptRef: Codable, Equatable, Sendable {
        var transcriptID: String
        var transcriptVersionID: String
        var transcriptVersion: Int64
        var contentRevision: Int64
        var contentSHA256: String
        var reviewAttestationID: String
        enum CodingKeys: String, CodingKey {
            case transcriptID = "transcript_id", transcriptVersionID = "transcript_version_id"
            case transcriptVersion = "transcript_version", contentRevision = "content_revision"
            case contentSHA256 = "content_sha256", reviewAttestationID = "review_attestation_id"
        }
    }

    struct Content: Codable, Equatable, Sendable {
        var transcriptRef: TranscriptRef
        enum CodingKeys: String, CodingKey { case transcriptRef = "transcript_ref" }
    }

    struct LocalDeclaration: Codable, Equatable, Sendable {
        var status = "attested"
        var attestationID: String
        var reviewedAt: String
        enum CodingKeys: String, CodingKey { case status, attestationID = "attestation_id", reviewedAt = "reviewed_at" }
    }

    struct ReviewerIdentity: Codable, Equatable, Sendable {
        var status = "local_unverified"
    }

    struct Review: Codable, Equatable, Sendable {
        var localDeclaration: LocalDeclaration
        var reviewerIdentity = ReviewerIdentity()
        enum CodingKeys: String, CodingKey { case localDeclaration = "local_declaration", reviewerIdentity = "reviewer_identity" }
    }

    struct Finding: Codable, Equatable, Sendable {
        var code: String
        var severity: String
        var acceptedForPublication: Bool
        enum CodingKeys: String, CodingKey { case code, severity, acceptedForPublication = "accepted_for_publication" }
    }

    struct Binding: Codable, Equatable, Sendable {
        var contentSHA256: String
        var reviewAttestationID: String
        enum CodingKeys: String, CodingKey { case contentSHA256 = "content_sha256", reviewAttestationID = "review_attestation_id" }
    }

    struct HealthCheck: Codable, Equatable, Sendable {
        var status: String
        var policyVersion: String?
        var findings: [Finding]
        var binding: Binding
        enum CodingKeys: String, CodingKey { case status, policyVersion = "policy_version", findings, binding }

        init(status: String, policyVersion: String?, findings: [Finding], binding: Binding) {
            self.status = status
            self.policyVersion = policyVersion
            self.findings = findings
            self.binding = binding
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            status = try c.decode(String.self, forKey: .status)
            policyVersion = try c.decodeIfPresent(String.self, forKey: .policyVersion)
            findings = try c.decodeIfPresent([Finding].self, forKey: .findings) ?? []
            binding = try c.decode(Binding.self, forKey: .binding)
        }
    }

    struct Approval: Codable, Equatable, Sendable {
        var status = "approved"
        var authority = "coos-source-connection"
        var subject: String
        var approvedAt: String
        var approvedManifestSHA256: String
        enum CodingKeys: String, CodingKey {
            case status, authority, subject, approvedAt = "approved_at", approvedManifestSHA256 = "approved_manifest_sha256"
        }
    }

    struct DerivedFrom: Codable, Equatable, Sendable {
        var transcriptVersionID: String
        var reviewAttestationID: String
        enum CodingKeys: String, CodingKey {
            case transcriptVersionID = "transcript_version_id", reviewAttestationID = "review_attestation_id"
        }
    }

    struct Provenance: Codable, Equatable, Sendable {
        var originSystem = "twinvault"
        var captureMode: String
        var modelCode: String?
        var templateCode: String?
        var rulesVersion: String?
        var derivedFrom: DerivedFrom
        enum CodingKeys: String, CodingKey {
            case originSystem = "origin_system", captureMode = "capture_mode", modelCode = "model_code"
            case templateCode = "template_code", rulesVersion = "rules_version", derivedFrom = "derived_from"
        }
    }

    struct Selection: Codable, Equatable, Sendable {
        /// 1.1 only; absent in 1.0, like every other optional below marked so.
        var detail: String?
        var includedCategories: [String]
        var transcriptIncluded = false
        var audioIncluded = false
        enum CodingKeys: String, CodingKey {
            case detail, includedCategories = "included_categories", transcriptIncluded = "transcript_included", audioIncluded = "audio_included"
        }
    }

    struct Privacy: Codable, Equatable, Sendable {
        var sensitivity = "confidential"
        var containsSpecialCategoryData = "no"
        var userTwinIncluded = false
        enum CodingKeys: String, CodingKey {
            case sensitivity, containsSpecialCategoryData = "contains_special_category_data", userTwinIncluded = "user_twin_included"
        }
    }

    struct AssertionVerification: Codable, Equatable, Sendable {
        var status = "not_applicable"
        var scope = "none"
    }

    struct Supersession: Codable, Equatable, Sendable {
        var mode = "none"
        var supersedesPublicationID: String?
        enum CodingKeys: String, CodingKey { case mode, supersedesPublicationID = "supersedes_publication_id" }
    }

    struct Integrity: Codable, Equatable, Sendable {
        var canonicalization = CoreCommunicationContract.canonicalization
        var manifestSHA256: String
        enum CodingKeys: String, CodingKey { case canonicalization, manifestSHA256 = "manifest_sha256" }
    }

    struct MeetingInfo: Codable, Equatable, Sendable {
        var title: String?
        var startedAt: String
        var endedAt: String
        var language: String?
        var calendarUIDSHA256: String?
        var captureMode: String
        var recordingNotice: String
        enum CodingKeys: String, CodingKey {
            case title, startedAt = "started_at", endedAt = "ended_at", language
            case calendarUIDSHA256 = "calendar_uid_sha256", captureMode = "capture_mode", recordingNotice = "recording_notice"
        }
    }

    struct Participant: Codable, Equatable, Sendable {
        var participantRef: String
        var role: String
        var email: String?
        var displayName: String?
        enum CodingKeys: String, CodingKey { case participantRef = "participant_ref", role, email, displayName = "display_name" }
    }

    struct Summary: Codable, Equatable, Sendable {
        var text: String
        var lineCount: Int64
        /// 1.1 only.
        var origin: String?
        var modelCode: String?
        enum CodingKeys: String, CodingKey { case text, lineCount = "line_count", origin, modelCode = "model_code" }
    }

    struct Commitment: Codable, Equatable, Sendable {
        var itemRef: String
        var side: String
        var what: String
        var dueOn: String?
        var assigneeEmail: String?
        var counterpartRef: String?
        /// 1.1 only, with side `unassigned`.
        var ownerLabel: String?
        var dueText: String?
        enum CodingKeys: String, CodingKey {
            case itemRef = "item_ref", side, what, dueOn = "due_on", assigneeEmail = "assignee_email", counterpartRef = "counterpart_ref"
            case ownerLabel = "owner_label", dueText = "due_text"
        }

        init(itemRef: String, side: String, what: String, dueOn: String?, assigneeEmail: String?, counterpartRef: String?,
             ownerLabel: String? = nil, dueText: String? = nil) {
            self.ownerLabel = ownerLabel
            self.dueText = dueText
            self.itemRef = itemRef
            self.side = side
            self.what = what
            self.dueOn = dueOn
            self.assigneeEmail = assigneeEmail
            self.counterpartRef = counterpartRef
        }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(itemRef, forKey: .itemRef)
            try c.encode(side, forKey: .side)
            try c.encode(what, forKey: .what)
            try c.encode(dueOn, forKey: .dueOn)   // always written, null without a date
            try c.encodeIfPresent(assigneeEmail, forKey: .assigneeEmail)
            try c.encodeIfPresent(counterpartRef, forKey: .counterpartRef)
            try c.encodeIfPresent(ownerLabel, forKey: .ownerLabel)
            try c.encodeIfPresent(dueText, forKey: .dueText)
        }
    }

    struct Locator: Codable, Equatable, Sendable {
        var segmentID: String
        var startMs: Int64
        var endMs: Int64
        enum CodingKeys: String, CodingKey { case segmentID = "segment_id", startMs = "start_ms", endMs = "end_ms" }
    }

    struct Fact: Codable, Equatable, Sendable {
        var itemRef: String
        var subjectRef: String
        var factKey: String
        var valueCode: String
        var kind: String
        var quote: String
        var locator: Locator?
        enum CodingKeys: String, CodingKey {
            case itemRef = "item_ref", subjectRef = "subject_ref", factKey = "fact_key", valueCode = "value_code", kind, quote, locator
        }
    }

    struct Payload: Codable, Equatable, Sendable {
        var meeting: MeetingInfo
        var participants: [Participant]
        var summary: Summary?
        var commitments: [Commitment]
        var facts: [Fact]
        /// 1.1 only.
        var topics: [String]?

        init(meeting: MeetingInfo, participants: [Participant], summary: Summary?, commitments: [Commitment], facts: [Fact],
             topics: [String]? = nil) {
            self.topics = topics
            self.meeting = meeting
            self.participants = participants
            self.summary = summary
            self.commitments = commitments
            self.facts = facts
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            meeting = try c.decode(MeetingInfo.self, forKey: .meeting)
            participants = try c.decode([Participant].self, forKey: .participants)
            summary = try c.decodeIfPresent(Summary.self, forKey: .summary)
            commitments = try c.decodeIfPresent([Commitment].self, forKey: .commitments) ?? []
            facts = try c.decodeIfPresent([Fact].self, forKey: .facts) ?? []
            topics = try c.decodeIfPresent([String].self, forKey: .topics)
        }
    }

    var schema = SchemaRef()
    var manifest: Manifest
    var origin: Origin
    var content: Content
    var review: Review
    var healthCheck: HealthCheck
    var approval: Approval
    var provenance: Provenance
    var selection: Selection
    var privacy = Privacy()
    var assertionVerification = AssertionVerification()
    var supersession = Supersession()
    var integrity: Integrity
    var payload: Payload

    enum CodingKeys: String, CodingKey {
        case schema, manifest, origin, content, review, healthCheck = "health_check", approval, provenance
        case selection, privacy, assertionVerification = "assertion_verification", supersession, integrity, payload
    }

    /// The document as JSON, digests as they are in the model.
    func json() throws -> CoreJSON {
        try CoreJSON.parse(JSONEncoder().encode(self))
    }

    /// The typed model has Int64 fields: an integer beyond them is clamped for this decode only.
    /// Digest and layer 1 use the exact value; the one rule that compares two integers
    /// (fact locator) reads them from the document (`CorePackageValidator.rules`).
    static func decode(_ document: CoreJSON) throws -> CoreCommunicationPackage {
        try JSONDecoder().decode(CoreCommunicationPackage.self, from: document.clampedIntegers().canonicalBytes())
    }

    /// Fills both digest fields and returns the canonical body that goes on the wire.
    func sealed() throws -> CoreSealedPackage {
        let digest = try CoreCommunicationDigest.manifestSHA256(of: json())
        var copy = self
        copy.integrity.manifestSHA256 = digest
        copy.approval.approvedManifestSHA256 = digest
        let body = try copy.json().canonicalBytes()
        return CoreSealedPackage(body: body, manifestSHA256: digest, idempotencyKey: copy.manifest.idempotencyKey)
    }
}

/// A finished package, frozen: retries and later drains send exactly these bytes with the
/// same idempotency key («un timeout no autoriza a generar una clave nueva»).
struct CoreSealedPackage: Codable, Equatable, Sendable {
    let body: Data
    let manifestSHA256: String
    let idempotencyKey: String
}

// MARK: - Validation (layers 1-3 of Core, so TwinVault never sends what Core must refuse)

enum CorePackageValidator {
    struct Result: Equatable, Sendable {
        let document: CoreJSON
        let manifestSHA256: String
    }

    /// Validates a body like `comms_intake.parse`: structure (400), digest (422), bindings
    /// (422) and contract rules (422/403). The checks only Core can make (the connection, the
    /// owner's addresses, installation, rate) are not here.
    static func validate(body: Data, idempotencyHeader: String? = nil) throws -> Result {
        guard body.count <= CoreCommunicationContract.maxBodyBytes else { throw CorePackageRejection(413, "request_too_large") }
        let document = try CoreJSON.parse(body)
        try Structure.package(document)
        let package = try CoreCommunicationPackage.decode(document)
        if let header = idempotencyHeader {
            guard Patterns.uuid.matches(header), UUID(uuidString: header) == UUID(uuidString: package.manifest.idempotencyKey) else {
                throw CorePackageRejection(400, "idempotency_header_mismatch")
            }
        }
        let computed = try CoreCommunicationDigest.manifestSHA256(of: document)
        guard computed == package.integrity.manifestSHA256, computed == package.approval.approvedManifestSHA256 else {
            throw CorePackageRejection(422, "digest_mismatch")
        }
        let ref = package.content.transcriptRef
        let binding = package.healthCheck.binding
        let declaration = package.review.localDeclaration
        let derived = package.provenance.derivedFrom
        guard binding.contentSHA256 == ref.contentSHA256,
              sameUUID(binding.reviewAttestationID, declaration.attestationID),
              sameUUID(declaration.attestationID, ref.reviewAttestationID),
              sameUUID(derived.reviewAttestationID, ref.reviewAttestationID),
              sameUUID(derived.transcriptVersionID, ref.transcriptVersionID) else {
            throw CorePackageRejection(422, "binding_mismatch")
        }
        try rules(package, document: document)
        return Result(document: document, manifestSHA256: computed)
    }

    private static func sameUUID(_ a: String, _ b: String) -> Bool {
        guard let x = UUID(uuidString: a), let y = UUID(uuidString: b) else { return false }
        return x == y
    }

    /// Layer 3, as `comms_intake.rules`.
    ///
    /// - Parameter document: the package as parsed, so integers beyond Int64 compare exactly.
    static func rules(_ p: CoreCommunicationPackage, document: CoreJSON? = nil) throws {
        func reject(_ status: Int, _ code: String) -> CorePackageRejection { CorePackageRejection(status, code) }
        if p.review.localDeclaration.status != "attested" { throw reject(422, "not_reviewed") }
        let hc = p.healthCheck
        switch hc.status {
        case "passed_with_warnings":
            if hc.findings.contains(where: { $0.severity == "error" })
                || !hc.findings.filter({ $0.severity == "warning" }).allSatisfy(\.acceptedForPublication) {
                throw reject(422, "health_check_blocked")
            }
        case "passed":
            if hc.findings.contains(where: { $0.severity == "warning" || $0.severity == "error" }) {
                throw reject(422, "health_check_blocked")
            }
        case "not_run":
            if p.manifest.producer != "meetily_converter" { throw reject(422, "health_check_blocked") }
        default:
            throw reject(422, "health_check_blocked")
        }
        if p.origin.namespace != p.manifest.producer || p.provenance.originSystem != p.manifest.producer {
            throw reject(403, "source_mismatch")
        }
        let isPolicy = p.approval.authority == "policy"
        if isPolicy != Patterns.policySubject.matches(p.approval.subject) { throw reject(422, "approval_mismatch") }
        if p.approval.authority == "coos-source-connection", !CoreText.isPythonUUID(p.approval.subject) {
            throw reject(422, "approval_mismatch")
        }
        let pl = p.payload
        let categories = Set(p.selection.includedCategories)
        if categories.count != p.selection.includedCategories.count
            || !categories.isSuperset(of: ["meeting_metadata", "participants"]) {
            throw reject(422, "selection_mismatch")
        }
        if (pl.summary != nil) != categories.contains("summary")
            || (!pl.commitments.isEmpty && !categories.contains("commitments"))
            || (!pl.facts.isEmpty && !categories.contains("facts")) {
            throw reject(422, "selection_mismatch")
        }
        if pl.meeting.captureMode != p.provenance.captureMode { throw reject(422, "selection_mismatch") }
        if let summary = pl.summary {
            if pl.meeting.recordingNotice == "unknown" { throw reject(422, "summary_not_admitted") }
            if CoreText.pythonStrip(summary.text).split(separator: "\n", omittingEmptySubsequences: false).count
                != Int(summary.lineCount) {
                throw reject(422, "summary_invalid")
            }
        }
        guard let start = CoreStamp.date(pl.meeting.startedAt), let end = CoreStamp.date(pl.meeting.endedAt),
              end >= start, end.timeIntervalSince(start) <= CoreCommunicationContract.maxMeetingDuration else {
            throw reject(422, "meeting_invalid")
        }
        let refs = pl.participants.map { $0.participantRef.lowercased() }
        if Set(refs).count != refs.count { throw reject(422, "participant_invalid") }
        let owners = pl.participants.filter { $0.role == "owner" }
        if owners.count != 1 || owners[0].email == nil { throw reject(422, "owner_not_participant") }
        let emails = pl.participants.compactMap(\.email)
        if Set(emails).count != emails.count { throw reject(422, "participant_invalid") }
        let items = (pl.commitments.map(\.itemRef) + pl.facts.map(\.itemRef)).map { $0.lowercased() }
        if Set(items).count != items.count { throw reject(422, "item_invalid") }
        if p.schema.minor == CoreCommunicationContract.summaryOnlyMinor { try summaryOnlyRules(p, categories: categories) }
        let refSet = Set(refs)
        for c in pl.commitments {
            if c.side == "theirs", !(c.counterpartRef.map { refSet.contains($0.lowercased()) } ?? false) || c.assigneeEmail != nil {
                throw reject(422, "commitment_invalid")
            }
            if c.side == "ours", c.counterpartRef != nil { throw reject(422, "commitment_invalid") }
            if let due = c.dueOn, !CoreStamp.isRealDay(due) { throw reject(422, "commitment_invalid") }
        }
        for (index, f) in pl.facts.enumerated() {
            if f.kind == "inferred" { throw reject(422, "fact_kind_not_admitted") }
            if !refSet.contains(f.subjectRef.lowercased()) { throw reject(422, "fact_invalid") }
            if !(CoreCommunicationContract.factsCatalog[f.factKey]?.contains(f.valueCode) ?? false) {
                throw reject(422, "fact_not_in_catalog")
            }
            let length = f.quote.unicodeScalars.count
            if length < 1 || length > CoreCommunicationContract.maxQuoteLength || CoreText.pythonStrip(f.quote).isEmpty {
                throw reject(422, "quote_invalid")
            }
            if let locator = f.locator {
                let raw = document?["payload"]?["facts"]?[index]?["locator"]
                if let start = raw?["start_ms"], let end = raw?["end_ms"],
                   let order = CoreJSON.compareIntegers(end, start) {
                    if order == .orderedAscending { throw reject(422, "fact_invalid") }
                } else if locator.endMs < locator.startMs {
                    throw reject(422, "fact_invalid")
                }
            }
        }
    }

    /// What 1.1 adds to layer 3, as `comms_intake._rules_11`.
    private static func summaryOnlyRules(_ p: CoreCommunicationPackage, categories: Set<String>) throws {
        let pl = p.payload, topics = pl.topics ?? []
        guard p.approval.authority == "coos-source-connection" else { throw CorePackageRejection(422, "approval_mismatch") }
        guard topics.isEmpty != categories.contains("topics") else { throw CorePackageRejection(422, "selection_mismatch") }
        // Python compares `casefold()`; folding case alone agrees on every title TwinVault can write.
        guard Set(topics.map { CoreText.pythonStrip($0).folding(options: .caseInsensitive, locale: nil) }).count == topics.count,
              !topics.contains(where: { CoreText.pythonStrip($0).isEmpty }) else { throw CorePackageRejection(422, "topics_invalid") }
        if pl.summary?.origin == "owner", pl.summary?.modelCode != nil { throw CorePackageRejection(422, "summary_invalid") }
        for c in pl.commitments {
            let loose = c.side == "unassigned"
            if loose ? (c.assigneeEmail != nil || c.counterpartRef != nil) : (c.ownerLabel != nil || c.dueText != nil) {
                throw CorePackageRejection(422, "commitment_invalid")
            }
            if [c.ownerLabel, c.dueText].contains(where: { $0.map { CoreText.pythonStrip($0).isEmpty } ?? false }) {
                throw CorePackageRejection(422, "commitment_invalid")
            }
        }
    }

    /// Layer 1 as the JSON Schema says it: exact keys, JSON types, constants, patterns, sizes,
    /// NFC text without control or invisible characters, real calendar instants.
    enum Structure {
        typealias Members = [String: CoreJSON]

        static func package(_ value: CoreJSON) throws {
            let root = try object(value, "", required: [
                "schema", "manifest", "origin", "content", "review", "health_check", "approval", "provenance",
                "selection", "privacy", "assertion_verification", "supersession", "integrity", "payload",
            ])
            let schema = try object(root["schema"]!, "/schema", required: ["contract", "major", "minor"])
            try constant(schema["contract"]!, .string(CoreCommunicationContract.contract), "/schema/contract")
            try constant(schema["major"]!, .integer(CoreCommunicationContract.major), "/schema/major")
            let summaryOnly = schema["minor"] == .integer(CoreCommunicationContract.summaryOnlyMinor)
            if !summaryOnly { try constant(schema["minor"]!, .integer(CoreCommunicationContract.minor), "/schema/minor") }

            let manifest = try object(root["manifest"]!, "/manifest", required: [
                "manifest_id", "created_at", "producer", "producer_version", "idempotency_key", "request_kind",
            ])
            try pattern(manifest["manifest_id"]!, Patterns.uuid, "/manifest/manifest_id")
            try stamp(manifest["created_at"]!, "/manifest/created_at")
            try oneOf(manifest["producer"]!, CoreCommunicationContract.sources, "/manifest/producer")
            try pattern(manifest["producer_version"]!, Patterns.producerVersion, "/manifest/producer_version")
            try pattern(manifest["idempotency_key"]!, Patterns.uuid, "/manifest/idempotency_key")
            try constant(manifest["request_kind"]!, .string(CoreCommunicationContract.requestKind), "/manifest/request_kind")

            let origin = try object(root["origin"]!, "/origin", required: [
                "namespace", "installation_id", "local_workspace_id", "conversation_id", "conversation_kind",
            ])
            try oneOf(origin["namespace"]!, CoreCommunicationContract.sources, "/origin/namespace")
            try pattern(origin["installation_id"]!, Patterns.installation, "/origin/installation_id")
            try pattern(origin["local_workspace_id"]!, Patterns.uuid, "/origin/local_workspace_id")
            try pattern(origin["conversation_id"]!, Patterns.uuid, "/origin/conversation_id")
            try constant(origin["conversation_kind"]!, .string("meeting"), "/origin/conversation_kind")

            let content = try object(root["content"]!, "/content", required: ["transcript_ref"])
            let ref = try object(content["transcript_ref"]!, "/content/transcript_ref", required: [
                "transcript_id", "transcript_version_id", "transcript_version", "content_revision", "content_sha256",
                "review_attestation_id",
            ])
            try pattern(ref["transcript_id"]!, Patterns.uuid, "/content/transcript_ref/transcript_id")
            try pattern(ref["transcript_version_id"]!, Patterns.uuid, "/content/transcript_ref/transcript_version_id")
            try integer(ref["transcript_version"]!, min: 1, "/content/transcript_ref/transcript_version")
            try integer(ref["content_revision"]!, min: 0, "/content/transcript_ref/content_revision")
            try pattern(ref["content_sha256"]!, Patterns.hex64, "/content/transcript_ref/content_sha256")
            try pattern(ref["review_attestation_id"]!, Patterns.uuid, "/content/transcript_ref/review_attestation_id")

            let review = try object(root["review"]!, "/review", required: ["local_declaration", "reviewer_identity"])
            let declaration = try object(review["local_declaration"]!, "/review/local_declaration",
                                         required: ["status", "attestation_id", "reviewed_at"])
            try oneOf(declaration["status"]!, ["attested", "not_attested"], "/review/local_declaration/status")
            try pattern(declaration["attestation_id"]!, Patterns.uuid, "/review/local_declaration/attestation_id")
            try stamp(declaration["reviewed_at"]!, "/review/local_declaration/reviewed_at")
            let reviewer = try object(review["reviewer_identity"]!, "/review/reviewer_identity", required: ["status"])
            try oneOf(reviewer["status"]!, ["local_unverified", "verified"], "/review/reviewer_identity/status")

            let health = try object(root["health_check"]!, "/health_check", required: ["status", "binding"],
                                    optional: ["policy_version", "findings"])
            try oneOf(health["status"]!, ["passed", "passed_with_warnings", "failed", "not_run"], "/health_check/status")
            if let version = health["policy_version"] { try nullable(version) { try pattern($0, Patterns.versionCode, "/health_check/policy_version") } }
            if let findings = health["findings"] {
                for (i, item) in try array(findings, max: CoreCommunicationContract.maxFindings, "/health_check/findings").enumerated() {
                    let path = "/health_check/findings/\(i)"
                    let finding = try object(item, path, required: ["code", "severity", "accepted_for_publication"])
                    try pattern(finding["code"]!, Patterns.snakeCode, path + "/code")
                    try oneOf(finding["severity"]!, ["info", "warning", "error"], path + "/severity")
                    try boolean(finding["accepted_for_publication"]!, path + "/accepted_for_publication")
                }
            }
            let binding = try object(health["binding"]!, "/health_check/binding", required: ["content_sha256", "review_attestation_id"])
            try pattern(binding["content_sha256"]!, Patterns.hex64, "/health_check/binding/content_sha256")
            try pattern(binding["review_attestation_id"]!, Patterns.uuid, "/health_check/binding/review_attestation_id")

            let approval = try object(root["approval"]!, "/approval", required: [
                "status", "authority", "subject", "approved_at", "approved_manifest_sha256",
            ])
            try constant(approval["status"]!, .string("approved"), "/approval/status")
            try oneOf(approval["authority"]!, ["coos-source-connection", "policy"], "/approval/authority")
            try string(approval["subject"]!, maxLength: 140, "/approval/subject")
            try stamp(approval["approved_at"]!, "/approval/approved_at")
            try pattern(approval["approved_manifest_sha256"]!, Patterns.hex64, "/approval/approved_manifest_sha256")

            let provenance = try object(root["provenance"]!, "/provenance", required: ["origin_system", "capture_mode", "derived_from"],
                                        optional: ["model_code", "template_code", "rules_version"])
            try oneOf(provenance["origin_system"]!, CoreCommunicationContract.sources, "/provenance/origin_system")
            try oneOf(provenance["capture_mode"]!, CoreCommunicationContract.captureModes, "/provenance/capture_mode")
            if let code = provenance["model_code"] { try nullable(code) { try pattern($0, Patterns.code, "/provenance/model_code") } }
            if let code = provenance["template_code"] { try nullable(code) { try pattern($0, Patterns.code, "/provenance/template_code") } }
            if let code = provenance["rules_version"] { try nullable(code) { try pattern($0, Patterns.versionCode, "/provenance/rules_version") } }
            let derived = try object(provenance["derived_from"]!, "/provenance/derived_from",
                                     required: ["transcript_version_id", "review_attestation_id"])
            try pattern(derived["transcript_version_id"]!, Patterns.uuid, "/provenance/derived_from/transcript_version_id")
            try pattern(derived["review_attestation_id"]!, Patterns.uuid, "/provenance/derived_from/review_attestation_id")

            let selection = try object(root["selection"]!, "/selection", required: ["included_categories", "transcript_included", "audio_included"]
                                       + (summaryOnly ? ["detail"] : []))
            if summaryOnly { try constant(selection["detail"]!, .string(CoreCommunicationContract.summaryOnlyDetail), "/selection/detail") }
            let allowed = summaryOnly ? CoreCommunicationContract.summaryOnlyCategories : CoreCommunicationContract.categories
            let categories = try array(selection["included_categories"]!, max: allowed.count, "/selection/included_categories")
            guard categories.count >= (summaryOnly ? 3 : 2) else { throw CorePackageRejection.schema("/selection/included_categories") }
            for (i, item) in categories.enumerated() {
                try oneOf(item, allowed, "/selection/included_categories/\(i)")
            }
            try constant(selection["transcript_included"]!, .bool(false), "/selection/transcript_included")
            try constant(selection["audio_included"]!, .bool(false), "/selection/audio_included")

            let privacy = try object(root["privacy"]!, "/privacy", required: ["sensitivity", "contains_special_category_data", "user_twin_included"])
            try constant(privacy["sensitivity"]!, .string("confidential"), "/privacy/sensitivity")
            try constant(privacy["contains_special_category_data"]!, .string("no"), "/privacy/contains_special_category_data")
            try constant(privacy["user_twin_included"]!, .bool(false), "/privacy/user_twin_included")

            let verification = try object(root["assertion_verification"]!, "/assertion_verification", required: ["status", "scope"])
            try constant(verification["status"]!, .string("not_applicable"), "/assertion_verification/status")
            try constant(verification["scope"]!, .string("none"), "/assertion_verification/scope")

            let supersession = try object(root["supersession"]!, "/supersession", required: ["mode"], optional: ["supersedes_publication_id"])
            try oneOf(supersession["mode"]!, ["none", "supersede"], "/supersession/mode")
            let supersedes = supersession["supersedes_publication_id"] ?? .null
            if supersession["mode"] == .string("supersede") {
                try pattern(supersedes, Patterns.uuid, "/supersession/supersedes_publication_id")
            } else if supersedes != .null {
                throw CorePackageRejection.schema("/supersession/supersedes_publication_id")
            }

            let integrity = try object(root["integrity"]!, "/integrity", required: ["canonicalization", "manifest_sha256"])
            try constant(integrity["canonicalization"]!, .string(CoreCommunicationContract.canonicalization), "/integrity/canonicalization")
            try pattern(integrity["manifest_sha256"]!, Patterns.hex64, "/integrity/manifest_sha256")

            try payload(root["payload"]!, summaryOnly: summaryOnly)
        }

        static func payload(_ value: CoreJSON, summaryOnly: Bool = false) throws {
            let payload = try object(value, "/payload", required: ["meeting", "participants"] + (summaryOnly ? ["summary"] : []),
                                     optional: summaryOnly ? ["topics", "commitments", "facts"] : ["summary", "commitments", "facts"])
            if summaryOnly, payload["summary"] == .null { throw CorePackageRejection.schema("/payload/summary") }
            if let topics = payload["topics"] {
                for (i, item) in try array(topics, max: CoreCommunicationContract.maxTopics, "/payload/topics").enumerated() {
                    try text(item, min: 1, max: CoreCommunicationContract.maxTopicLength, "/payload/topics/\(i)")
                }
            }
            let meeting = try object(payload["meeting"]!, "/payload/meeting", required: ["started_at", "ended_at", "capture_mode", "recording_notice"],
                                     optional: ["title", "language", "calendar_uid_sha256"])
            if let title = meeting["title"] {
                try nullable(title) { try text($0, min: 1, max: CoreCommunicationContract.maxTitleLength, "/payload/meeting/title") }
            }
            try stamp(meeting["started_at"]!, "/payload/meeting/started_at")
            try stamp(meeting["ended_at"]!, "/payload/meeting/ended_at")
            if let language = meeting["language"] { try nullable(language) { try pattern($0, Patterns.language, "/payload/meeting/language") } }
            if let uid = meeting["calendar_uid_sha256"] { try nullable(uid) { try pattern($0, Patterns.hex64, "/payload/meeting/calendar_uid_sha256") } }
            try oneOf(meeting["capture_mode"]!, CoreCommunicationContract.captureModes, "/payload/meeting/capture_mode")
            try oneOf(meeting["recording_notice"]!, ["notified", "unknown"], "/payload/meeting/recording_notice")

            let participants = try array(payload["participants"]!, max: CoreCommunicationContract.maxParticipants, "/payload/participants")
            guard !participants.isEmpty else { throw CorePackageRejection.schema("/payload/participants") }
            for (i, item) in participants.enumerated() {
                let path = "/payload/participants/\(i)"
                let p = try object(item, path, required: ["participant_ref", "role"], optional: ["email", "display_name"])
                try pattern(p["participant_ref"]!, Patterns.uuid, path + "/participant_ref")
                try oneOf(p["role"]!, ["owner", "organizer", "attendee"], path + "/role")
                if let email = p["email"] { try nullable(email) { try Self.email($0, path + "/email") } }
                if let name = p["display_name"] {
                    try nullable(name) { try text($0, min: 1, max: CoreCommunicationContract.maxDisplayNameLength, path + "/display_name") }
                }
            }

            if let summary = payload["summary"] {
                try nullable(summary) { value in
                    let s = try object(value, "/payload/summary", required: ["text", "line_count"] + (summaryOnly ? ["origin"] : []),
                                       optional: summaryOnly ? ["model_code"] : [])
                    if let origin = s["origin"] { try oneOf(origin, CoreCommunicationContract.summaryOrigins, "/payload/summary/origin") }
                    if let code = s["model_code"] { try nullable(code) { try pattern($0, Patterns.code, "/payload/summary/model_code") } }
                    try text(s["text"]!, min: 1, max: CoreCommunicationContract.maxSummaryLength, newline: true, "/payload/summary/text")
                    try integer(s["line_count"]!, min: 1, max: Int64(CoreCommunicationContract.maxSummaryLines), "/payload/summary/line_count")
                }
            }

            if let commitments = payload["commitments"] {
                for (i, item) in try array(commitments, max: CoreCommunicationContract.maxCommitments, "/payload/commitments").enumerated() {
                    let path = "/payload/commitments/\(i)"
                    let c = try object(item, path, required: ["item_ref", "side", "what"],
                                       optional: ["due_on", "assignee_email", "counterpart_ref"] + (summaryOnly ? ["owner_label", "due_text"] : []))
                    try pattern(c["item_ref"]!, Patterns.uuid, path + "/item_ref")
                    try oneOf(c["side"]!, summaryOnly ? ["ours", "theirs", "unassigned"] : ["ours", "theirs"], path + "/side")
                    for (key, max) in [("owner_label", CoreCommunicationContract.maxDisplayNameLength), ("due_text", CoreCommunicationContract.maxDueTextLength)] {
                        if let value = c[key] { try nullable(value) { try text($0, min: 1, max: max, path + "/" + key) } }
                    }
                    try text(c["what"]!, min: 1, max: CoreCommunicationContract.maxCommitmentLength, path + "/what")
                    if let due = c["due_on"] { try nullable(due) { try pattern($0, Patterns.day, path + "/due_on") } }
                    if let email = c["assignee_email"] { try nullable(email) { try Self.email($0, path + "/assignee_email") } }
                    if let ref = c["counterpart_ref"] { try nullable(ref) { try pattern($0, Patterns.uuid, path + "/counterpart_ref") } }
                }
            }

            if let facts = payload["facts"] {
                for (i, item) in try array(facts, max: CoreCommunicationContract.maxFacts, "/payload/facts").enumerated() {
                    let path = "/payload/facts/\(i)"
                    let f = try object(item, path, required: ["item_ref", "subject_ref", "fact_key", "value_code", "kind", "quote"],
                                       optional: ["locator"])
                    try pattern(f["item_ref"]!, Patterns.uuid, path + "/item_ref")
                    try pattern(f["subject_ref"]!, Patterns.uuid, path + "/subject_ref")
                    try pattern(f["fact_key"]!, Patterns.snakeCode, path + "/fact_key")
                    try pattern(f["value_code"]!, Patterns.valueCode, path + "/value_code")
                    try oneOf(f["kind"]!, ["declared", "observed", "inferred"], path + "/kind")
                    try text(f["quote"]!, min: 0, max: nil, path + "/quote")
                    if let locator = f["locator"] {
                        try nullable(locator) { value in
                            let l = try object(value, path + "/locator", required: ["segment_id", "start_ms", "end_ms"])
                            try pattern(l["segment_id"]!, Patterns.uuid, path + "/locator/segment_id")
                            try integer(l["start_ms"]!, min: 0, path + "/locator/start_ms")
                            try integer(l["end_ms"]!, min: 0, path + "/locator/end_ms")
                        }
                    }
                }
            }
        }

        // Building blocks.

        static func object(_ value: CoreJSON, _ path: String, required: [String], optional: [String] = []) throws -> Members {
            guard case let .object(members) = value else { throw CorePackageRejection.schema(path.isEmpty ? "/" : path) }
            let allowed = Set(required + optional)
            if let extra = members.keys.sorted().first(where: { !allowed.contains($0) }) {
                throw CorePackageRejection.schema(path + "/" + extra)
            }
            if let missing = required.first(where: { members[$0] == nil }) {
                throw CorePackageRejection.schema(path + "/" + missing)
            }
            return members
        }

        static func array(_ value: CoreJSON, max: Int, _ path: String) throws -> [CoreJSON] {
            guard case let .array(items) = value, items.count <= max else { throw CorePackageRejection.schema(path) }
            return items
        }

        static func nullable(_ value: CoreJSON, _ check: (CoreJSON) throws -> Void) throws {
            if value != .null { try check(value) }
        }

        static func constant(_ value: CoreJSON, _ expected: CoreJSON, _ path: String) throws {
            guard value == expected else { throw CorePackageRejection.schema(path) }
        }

        static func oneOf(_ value: CoreJSON, _ allowed: Set<String>, _ path: String) throws {
            guard case let .string(text) = value, allowed.contains(text) else { throw CorePackageRejection.schema(path) }
        }

        static func boolean(_ value: CoreJSON, _ path: String) throws {
            guard case .bool = value else { throw CorePackageRejection.schema(path) }
        }

        static func integer(_ value: CoreJSON, min: Int64, max: Int64? = nil, _ path: String) throws {
            switch value {
            case let .integer(number) where number >= min && number <= (max ?? .max):
                return
            case let .bigInteger(text) where !text.hasPrefix("-") && max == nil:
                return   // beyond Int64 but above any minimum, and no maximum: Python accepts it
            default:
                throw CorePackageRejection.schema(path)
            }
        }

        static func string(_ value: CoreJSON, maxLength: Int, _ path: String) throws {
            guard case let .string(text) = value, text.unicodeScalars.count <= maxLength else { throw CorePackageRejection.schema(path) }
        }

        static func pattern(_ value: CoreJSON, _ regex: Patterns.Pattern, _ path: String) throws {
            guard case let .string(text) = value, regex.matches(text) else { throw CorePackageRejection.schema(path) }
        }

        static func stamp(_ value: CoreJSON, _ path: String) throws {
            guard case let .string(text) = value, CoreStamp.date(text) != nil else { throw CorePackageRejection.schema(path) }
        }

        static func text(_ value: CoreJSON, min: Int, max: Int?, newline: Bool = false, _ path: String) throws {
            guard case let .string(text) = value, CoreText.isClean(text, newline: newline) else { throw CorePackageRejection.schema(path) }
            let length = text.unicodeScalars.count
            guard length >= min, length <= (max ?? .max) else { throw CorePackageRejection.schema(path) }
        }

        static func email(_ value: CoreJSON, _ path: String) throws {
            guard case let .string(text) = value, CoreText.isContractEmail(text) else { throw CorePackageRejection.schema(path) }
        }
    }
}

// MARK: - Shared text, pattern and date rules

enum Patterns {
    /// ECMA-262 / Python `fullmatch` semantics, matched on Unicode scalars.
    struct Pattern: @unchecked Sendable {
        let regex: Regex<AnyRegexOutput>
        init(_ source: String) { regex = try! Regex(source).matchingSemantics(.unicodeScalar) }
        func matches(_ text: String) -> Bool { (try? regex.wholeMatch(in: text)) != nil }
    }

    static let uuid = Pattern("[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}")
    static let hex64 = Pattern("[0-9a-f]{64}")
    static let stamp = Pattern("([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(\\.[0-9]{1,6})?Z")
    static let day = Pattern("[0-9]{4}-[0-9]{2}-[0-9]{2}")
    static let email = Pattern("[a-z0-9._%+'-]+@[a-z0-9.-]+\\.[a-z]{2,63}")
    static let code = Pattern("[A-Za-z0-9._:-]{1,100}")
    static let versionCode = Pattern("[A-Za-z0-9._-]{1,64}")
    static let producerVersion = Pattern("[0-9A-Za-z.+-]{1,64}")
    static let installation = Pattern("[A-Za-z0-9._:-]{8,128}")
    static let language = Pattern("[a-z]{2,3}(-[A-Za-z0-9]{2,8})?")
    static let snakeCode = Pattern("[a-z][a-z0-9_]{1,63}")
    static let valueCode = Pattern("[a-z0-9][a-z0-9_+-]{0,63}")
    static let policySubject = Pattern("[a-z][a-z0-9-]{1,63}@[A-Za-z0-9._-]{1,64}")
}

enum CoreText {
    /// Invisible and bidirectional controls Core refuses in any text.
    static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00AD, 0x061C, 0x180E, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069, 0xFEFF, 0x2028, 0x2029:
            return true
        default:
            return false
        }
    }

    static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
    }

    /// NFC, no control characters (except `\n` when allowed), no invisible characters.
    static func isClean(_ text: String, newline: Bool = false) -> Bool {
        guard Array(text.precomposedStringWithCanonicalMapping.unicodeScalars) == Array(text.unicodeScalars) else { return false }
        return !text.unicodeScalars.contains { isInvisible($0) || (isControl($0) && !(newline && $0 == "\n")) }
    }

    /// Lower case, valid by the contract's pattern, at most 320 characters.
    static func isContractEmail(_ text: String) -> Bool {
        isClean(text) && text == text.lowercased() && text.unicodeScalars.count <= 320 && Patterns.email.matches(text)
    }

    /// Text made acceptable: NFC, invisible and control characters removed (keeping `\n` when
    /// asked), outer whitespace trimmed. Used by the builder, never to «repair» a received package.
    static func cleaned(_ text: String, newline: Bool = false) -> String {
        let nfc = text.precomposedStringWithCanonicalMapping
        var scalars = String.UnicodeScalarView()
        for scalar in nfc.unicodeScalars {
            if isInvisible(scalar) { continue }
            if isControl(scalar) {
                if newline, scalar == "\n" { scalars.append(scalar) }
                else if scalar == "\t" || scalar == "\r" || scalar == "\n" { scalars.append(" ") }
                continue
            }
            scalars.append(scalar)
        }
        // Again: removing an invisible character may join a letter and its accent.
        return String(scalars).precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Python's `str.strip()`.
    static func pythonStrip(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether Python's `uuid.UUID(text)` accepts it (Core's check of `approval.subject`):
    /// `urn:` and `uuid:` removed anywhere, braces stripped from both ends, hyphens removed,
    /// exactly 32 characters left, then `int(hex, 16)`: surrounding whitespace, one sign, an
    /// optional `0x`, single underscores between digits, any Unicode decimal digit; the value
    /// must fit in 128 bits (Codex r1 P3).
    static func isPythonUUID(_ text: String) -> Bool {
        var hex = text.replacingOccurrences(of: "urn:", with: "").replacingOccurrences(of: "uuid:", with: "")
        hex = String(hex.unicodeScalars.drop { $0 == "{" || $0 == "}" })
        while let last = hex.unicodeScalars.last, last == "{" || last == "}" { hex.unicodeScalars.removeLast() }
        hex = hex.replacingOccurrences(of: "-", with: "")
        guard hex.unicodeScalars.count == 32 else { return false }
        var scalars = Array(pythonStrip(hex).unicodeScalars)
        var negative = false
        if let sign = scalars.first, sign == "+" || sign == "-" { negative = sign == "-"; scalars.removeFirst() }
        if scalars.count >= 2, scalars[0] == "0", scalars[1] == "x" || scalars[1] == "X" {
            scalars.removeFirst(2)
            if scalars.first == "_" { scalars.removeFirst() }   // Python allows 0x_1
        }
        var digits: [Int] = []
        var previousUnderscore = true
        for scalar in scalars {
            if scalar == "_" {
                guard !previousUnderscore else { return false }
                previousUnderscore = true
                continue
            }
            let value: Int
            if scalar.properties.numericType == .decimal, let number = scalar.properties.numericValue {
                value = Int(number)
            } else if let ascii = scalar.isASCII ? Character(scalar).hexDigitValue : nil {
                value = ascii
            } else {
                return false
            }
            digits.append(value)
            previousUnderscore = false
        }
        guard !digits.isEmpty, !previousUnderscore else { return false }
        let significant = digits.drop { $0 == 0 }
        if negative { return significant.isEmpty }   // -0 is 0; any other negative is out of range
        return significant.count <= 32
    }

    /// The first `max` Unicode scalars, never splitting a character.
    static func prefix(_ text: String, scalars max: Int) -> String {
        var result = ""
        var count = 0
        for character in text {
            let size = character.unicodeScalars.count
            if count + size > max { break }
            result.append(character)
            count += size
        }
        return result
    }
}

enum CoreStamp {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// `YYYY-MM-DDTHH:MM:SSZ` in UTC, whole seconds: what TwinVault writes.
    static func string(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02dZ", c.year!, c.month!, c.day!, c.hour!, c.minute!, c.second!)
    }

    /// The instant of a contract stamp, or nil when it does not match or is no real date
    /// (Core rejects 2026-02-30T09:00:00Z).
    static func date(_ text: String) -> Date? {
        guard let match = try? Patterns.stamp.regex.wholeMatch(in: text) else { return nil }
        func part(_ i: Int) -> Int? { match.output[i].substring.flatMap { Int($0) } }
        guard let y = part(1), let mo = part(2), let d = part(3), let h = part(4), let mi = part(5), let s = part(6),
              y >= 1, h < 24, mi < 60, s < 60, isReal(year: y, month: mo, day: d) else { return nil }
        var fraction = 0.0
        if let f = match.output[7].substring { fraction = Double("0" + f) ?? 0 }
        let components = DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: s)
        return calendar.date(from: components)?.addingTimeInterval(fraction)
    }

    static func isRealDay(_ text: String) -> Bool {
        let parts = text.split(separator: "-").compactMap { Int($0) }
        guard Patterns.day.matches(text), parts.count == 3 else { return false }
        return parts[0] >= 1 && isReal(year: parts[0], month: parts[1], day: parts[2])
    }

    static func day(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    private static func isReal(year: Int, month: Int, day: Int) -> Bool {
        guard (1...12).contains(month), day >= 1 else { return false }
        let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
        return day <= days
    }
}
