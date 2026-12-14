import Foundation

public enum TriptychConstants {
    public static let teamID = "7B2GP77Y4A"
    public static let appBundleID = "com.davidsansome.triptych"
    public static let shareExtensionBundleID = "com.davidsansome.triptych.share"
    public static let appGroupID = "group.com.davidsansome.triptych"
    public static let keychainAccessGroup = "7B2GP77Y4A.com.davidsansome.triptych"
    public static let pendingUploadDarwinNotification = "com.davidsansome.triptych.pendingUpload"
    public static let shareBackgroundSessionIdentifier = "com.davidsansome.triptych.share.bg-upload"
    public static let defaultServerURL = URL(string: "https://triptych.purplehatstands.com")!
    public static let subsystem = "com.davidsansome.triptych"
    public static let maxUploadBytes = 15 * 1024 * 1024
}

public enum ReservationKind: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case flight
    case lodging
    case car
    case rail
    case ferry
    case restaurant
    case activity
    case other

    public var id: String { rawValue }

    public var isTransport: Bool {
        self == .flight || self == .rail || self == .ferry
    }

    public var serviceLabel: String {
        switch self {
        case .flight: return "Flight"
        case .rail: return "Train"
        case .ferry: return "Sailing"
        default: return "Number"
        }
    }

    public var displayName: String {
        switch self {
        case .flight: return "Flight"
        case .lodging: return "Lodging"
        case .car: return "Car rental"
        case .rail: return "Train"
        case .ferry: return "Ferry"
        case .restaurant: return "Restaurant"
        case .activity: return "Activity"
        case .other: return "Other"
        }
    }
}

public enum TripRole: String, Sendable, Hashable, Codable, CaseIterable {
    case view
    case edit
    case owner

    private var rank: Int {
        switch self {
        case .view: return 0
        case .edit: return 1
        case .owner: return 2
        }
    }

    public func allows(_ need: TripRole) -> Bool {
        rank >= need.rank
    }
}

/// Normalized [0, 1] focal point matching `models.py:Photo.position(frame:)`.
public struct PhotoFocusPoint: Sendable, Hashable, Codable {
    public let x: Double
    public let y: Double
    public let cssPosition: String

    public init(x: Double, y: Double, cssPosition: String) {
        self.x = x
        self.y = y
        self.cssPosition = cssPosition
    }
}

public struct TripPhoto: Sendable, Hashable, Codable {
    public let file: String
    public let pageUrl: String
    public let articleUrl: String?
    public let artist: String?
    public let licence: String?
    public let licenceUrl: String?
    public let version: String
    public let aspect: Double?
    public let subject: [Double]?

    public init(
        file: String,
        pageUrl: String,
        articleUrl: String? = nil,
        artist: String? = nil,
        licence: String? = nil,
        licenceUrl: String? = nil,
        version: String,
        aspect: Double? = nil,
        subject: [Double]? = nil
    ) {
        self.file = file
        self.pageUrl = pageUrl
        self.articleUrl = articleUrl
        self.artist = artist
        self.licence = licence
        self.licenceUrl = licenceUrl
        self.version = version
        self.aspect = aspect
        self.subject = subject
    }

    /// Exact Swift port of `src/triptych/models.py:Photo.position(frame:)`.
    /// Default focus is `50% 35%` (x: 0.5, y: 0.35).
    public func subjectFocus(frameAspect: Double) -> PhotoFocusPoint {
        guard let subject, subject.count == 4, let aspect, aspect > 0, frameAspect > 0 else {
            return PhotoFocusPoint(x: 0.5, y: 0.35, cssPosition: "50% 35%")
        }
        let left = subject[0]
        let top = subject[1]
        let right = subject[2]
        let bottom = subject[3]
        if aspect > frameAspect {
            let seen = frameAspect / aspect
            let start = (left + right) / 2.0 - seen / 2.0
            let (fraction, pct) = Self.percent(start: start, seen: seen)
            return PhotoFocusPoint(x: fraction, y: 0.5, cssPosition: "\(pct) 50%")
        }
        let seen = aspect / frameAspect
        let start = (bottom - top <= seen) ? ((top + bottom) / 2.0 - seen / 2.0) : top
        let (fraction, pct) = Self.percent(start: start, seen: seen)
        return PhotoFocusPoint(x: 0.5, y: fraction, cssPosition: "50% \(pct)")
    }

    private static func percent(start: Double, seen: Double) -> (Double, String) {
        if seen >= 1.0 {
            return (0.5, "50%")
        }
        let clamped = min(max(start, 0.0), 1.0 - seen)
        let ratio = clamped / (1.0 - seen)
        let rounded = (ratio * 1000.0).rounded() / 10.0
        return (rounded / 100.0, "\(Self.formatOneDecimal(rounded))%")
    }

    private static func formatOneDecimal(_ value: Double) -> String {
        // Python `round(x, 1)` formatted via f-string produces e.g. `50.0` or `0.0` or `35.4`
        String(format: "%.1f", value)
    }
}

public struct ReservationFields: Sendable, Hashable, Codable {
    public var kind: ReservationKind
    public var title: String
    public var provider: String?
    public var confirmationCode: String?
    public var startLocal: LocalDateTime
    public var startTz: String?
    public var endLocal: LocalDateTime?
    public var endTz: String?
    public var startLocation: String?
    public var endLocation: String?
    public var address: String?
    public var city: String?
    public var serviceNumber: String?
    public var seat: String?
    public var travelers: [String]
    public var notes: String?

    public init(
        kind: ReservationKind,
        title: String,
        provider: String? = nil,
        confirmationCode: String? = nil,
        startLocal: LocalDateTime,
        startTz: String? = nil,
        endLocal: LocalDateTime? = nil,
        endTz: String? = nil,
        startLocation: String? = nil,
        endLocation: String? = nil,
        address: String? = nil,
        city: String? = nil,
        serviceNumber: String? = nil,
        seat: String? = nil,
        travelers: [String] = [],
        notes: String? = nil
    ) {
        self.kind = kind
        self.title = title
        self.provider = provider
        self.confirmationCode = confirmationCode
        self.startLocal = startLocal
        self.startTz = startTz
        self.endLocal = endLocal
        self.endTz = endTz
        self.startLocation = startLocation
        self.endLocation = endLocation
        self.address = address
        self.city = city
        self.serviceNumber = serviceNumber
        self.seat = seat
        self.travelers = travelers
        self.notes = notes
    }
}

public struct Reservation: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var kind: ReservationKind
    public var title: String
    public var provider: String?
    public var confirmationCode: String?
    public var startLocal: LocalDateTime
    public var startTz: String?
    public var endLocal: LocalDateTime?
    public var endTz: String?
    public var startLocation: String?
    public var endLocation: String?
    public var address: String?
    public var city: String?
    public var serviceNumber: String?
    public var seat: String?
    public var travelers: [String]
    public var notes: String?
    public var countryCode: String?
    public var sourceIngestId: String?
    public var sourceRunId: String?
    public var editedFields: [String]
    public var addedBy: String?

    public init(
        id: String,
        kind: ReservationKind,
        title: String,
        provider: String? = nil,
        confirmationCode: String? = nil,
        startLocal: LocalDateTime,
        startTz: String? = nil,
        endLocal: LocalDateTime? = nil,
        endTz: String? = nil,
        startLocation: String? = nil,
        endLocation: String? = nil,
        address: String? = nil,
        city: String? = nil,
        serviceNumber: String? = nil,
        seat: String? = nil,
        travelers: [String] = [],
        notes: String? = nil,
        countryCode: String? = nil,
        sourceIngestId: String? = nil,
        sourceRunId: String? = nil,
        editedFields: [String] = [],
        addedBy: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.provider = provider
        self.confirmationCode = confirmationCode
        self.startLocal = startLocal
        self.startTz = startTz
        self.endLocal = endLocal
        self.endTz = endTz
        self.startLocation = startLocation
        self.endLocation = endLocation
        self.address = address
        self.city = city
        self.serviceNumber = serviceNumber
        self.seat = seat
        self.travelers = travelers
        self.notes = notes
        self.countryCode = countryCode
        self.sourceIngestId = sourceIngestId
        self.sourceRunId = sourceRunId
        self.editedFields = editedFields
        self.addedBy = addedBy
    }

    public init(id: String, fields: ReservationFields, sourceIngestId: String? = nil, addedBy: String? = nil) {
        self.init(
            id: id,
            kind: fields.kind,
            title: fields.title,
            provider: fields.provider,
            confirmationCode: fields.confirmationCode,
            startLocal: fields.startLocal,
            startTz: fields.startTz,
            endLocal: fields.endLocal,
            endTz: fields.endTz,
            startLocation: fields.startLocation,
            endLocation: fields.endLocation,
            address: fields.address,
            city: fields.city,
            serviceNumber: fields.serviceNumber,
            seat: fields.seat,
            travelers: fields.travelers,
            notes: fields.notes,
            countryCode: nil,
            sourceIngestId: sourceIngestId,
            sourceRunId: nil,
            editedFields: [],
            addedBy: addedBy
        )
    }

    public var startDate: LocalDate { startLocal.date }
    public var endDate: LocalDate { (endLocal ?? startLocal).date }
    public var serviceLabel: String { kind.serviceLabel }

    public var fields: ReservationFields {
        ReservationFields(
            kind: kind,
            title: title,
            provider: provider,
            confirmationCode: confirmationCode,
            startLocal: startLocal,
            startTz: startTz,
            endLocal: endLocal,
            endTz: endTz,
            startLocation: startLocation,
            endLocation: endLocation,
            address: address,
            city: city,
            serviceNumber: serviceNumber,
            seat: seat,
            travelers: travelers,
            notes: notes
        )
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, title, provider, confirmationCode, startLocal, startTz, endLocal, endTz
        case startLocation, endLocation, address, city, serviceNumber, seat, travelers, notes
        case countryCode, sourceIngestId, sourceRunId, editedFields, addedBy
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(ReservationKind.self, forKey: .kind)
        title = try c.decode(String.self, forKey: .title)
        provider = try c.decodeIfPresent(String.self, forKey: .provider)
        confirmationCode = try c.decodeIfPresent(String.self, forKey: .confirmationCode)
        startLocal = try c.decode(LocalDateTime.self, forKey: .startLocal)
        startTz = try c.decodeIfPresent(String.self, forKey: .startTz)
        endLocal = try c.decodeIfPresent(LocalDateTime.self, forKey: .endLocal)
        endTz = try c.decodeIfPresent(String.self, forKey: .endTz)
        startLocation = try c.decodeIfPresent(String.self, forKey: .startLocation)
        endLocation = try c.decodeIfPresent(String.self, forKey: .endLocation)
        address = try c.decodeIfPresent(String.self, forKey: .address)
        city = try c.decodeIfPresent(String.self, forKey: .city)
        serviceNumber = try c.decodeIfPresent(String.self, forKey: .serviceNumber)
        seat = try c.decodeIfPresent(String.self, forKey: .seat)
        travelers = try c.decodeIfPresent([String].self, forKey: .travelers) ?? []
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
        countryCode = try c.decodeIfPresent(String.self, forKey: .countryCode)
        sourceIngestId = try c.decodeIfPresent(String.self, forKey: .sourceIngestId)
        sourceRunId = try c.decodeIfPresent(String.self, forKey: .sourceRunId)
        editedFields = try c.decodeIfPresent([String].self, forKey: .editedFields) ?? []
        addedBy = try c.decodeIfPresent(String.self, forKey: .addedBy)
    }
}

/// Tri-state field update so `PATCH` distinguishes omitted vs explicitly cleared (`null`) vs set.
public enum PatchValue<Value: Sendable & Hashable & Codable>: Sendable, Hashable {
    case omitted
    case clear
    case set(Value)

    public var isPresent: Bool {
        if case .omitted = self { return false }
        return true
    }
}

/// Minimal partial update for `PATCH /api/v1/trips/{trip_id}/reservations/{reservation_id}`.
/// Only fields explicitly marked `.set(...)` or `.clear` are serialized into JSON.
public struct ReservationPatch: Sendable, Hashable, Codable {
    public var kind: ReservationKind?
    public var title: String?
    public var provider: PatchValue<String> = .omitted
    public var confirmationCode: PatchValue<String> = .omitted
    public var startLocal: LocalDateTime?
    public var startTz: PatchValue<String> = .omitted
    public var endLocal: PatchValue<LocalDateTime> = .omitted
    public var endTz: PatchValue<String> = .omitted
    public var startLocation: PatchValue<String> = .omitted
    public var endLocation: PatchValue<String> = .omitted
    public var address: PatchValue<String> = .omitted
    public var city: PatchValue<String> = .omitted
    public var serviceNumber: PatchValue<String> = .omitted
    public var seat: PatchValue<String> = .omitted
    public var travelers: [String]?
    public var notes: PatchValue<String> = .omitted

    public init(
        kind: ReservationKind? = nil,
        title: String? = nil,
        provider: PatchValue<String> = .omitted,
        confirmationCode: PatchValue<String> = .omitted,
        startLocal: LocalDateTime? = nil,
        startTz: PatchValue<String> = .omitted,
        endLocal: PatchValue<LocalDateTime> = .omitted,
        endTz: PatchValue<String> = .omitted,
        startLocation: PatchValue<String> = .omitted,
        endLocation: PatchValue<String> = .omitted,
        address: PatchValue<String> = .omitted,
        city: PatchValue<String> = .omitted,
        serviceNumber: PatchValue<String> = .omitted,
        seat: PatchValue<String> = .omitted,
        travelers: [String]? = nil,
        notes: PatchValue<String> = .omitted
    ) {
        self.kind = kind
        self.title = title
        self.provider = provider
        self.confirmationCode = confirmationCode
        self.startLocal = startLocal
        self.startTz = startTz
        self.endLocal = endLocal
        self.endTz = endTz
        self.startLocation = startLocation
        self.endLocation = endLocation
        self.address = address
        self.city = city
        self.serviceNumber = serviceNumber
        self.seat = seat
        self.travelers = travelers
        self.notes = notes
    }

    public var isEmpty: Bool {
        kind == nil && title == nil && !provider.isPresent && !confirmationCode.isPresent &&
        startLocal == nil && !startTz.isPresent && !endLocal.isPresent && !endTz.isPresent &&
        !startLocation.isPresent && !endLocation.isPresent && !address.isPresent && !city.isPresent &&
        !serviceNumber.isPresent && !seat.isPresent && travelers == nil && !notes.isPresent
    }

    public static func diff(from original: ReservationFields, to updated: ReservationFields) -> ReservationPatch {
        func optDiff<T: Equatable>(_ a: T?, _ b: T?) -> PatchValue<T> {
            if a == b { return .omitted }
            if let b { return .set(b) }
            return .clear
        }
        return ReservationPatch(
            kind: original.kind == updated.kind ? nil : updated.kind,
            title: original.title == updated.title ? nil : updated.title,
            provider: optDiff(original.provider, updated.provider),
            confirmationCode: optDiff(original.confirmationCode, updated.confirmationCode),
            startLocal: original.startLocal == updated.startLocal ? nil : updated.startLocal,
            startTz: optDiff(original.startTz, updated.startTz),
            endLocal: optDiff(original.endLocal, updated.endLocal),
            endTz: optDiff(original.endTz, updated.endTz),
            startLocation: optDiff(original.startLocation, updated.startLocation),
            endLocation: optDiff(original.endLocation, updated.endLocation),
            address: optDiff(original.address, updated.address),
            city: optDiff(original.city, updated.city),
            serviceNumber: optDiff(original.serviceNumber, updated.serviceNumber),
            seat: optDiff(original.seat, updated.seat),
            travelers: original.travelers == updated.travelers ? nil : updated.travelers,
            notes: optDiff(original.notes, updated.notes)
        )
    }

    public func applying(to reservation: Reservation) -> Reservation {
        var copy = reservation
        var edited = Set(copy.editedFields)

        func apply<T: Equatable>(_ patch: PatchValue<T>, key: String, target: inout T?) {
            switch patch {
            case .omitted: break
            case .clear:
                if target != nil {
                    target = nil
                    edited.insert(key)
                }
            case .set(let v):
                if target != v {
                    target = v
                    edited.insert(key)
                }
            }
        }

        if let kind, copy.kind != kind { copy.kind = kind; edited.insert("kind") }
        if let title, copy.title != title { copy.title = title; edited.insert("title") }
        apply(provider, key: "provider", target: &copy.provider)
        apply(confirmationCode, key: "confirmation_code", target: &copy.confirmationCode)
        if let startLocal, copy.startLocal != startLocal { copy.startLocal = startLocal; edited.insert("start_local") }
        apply(startTz, key: "start_tz", target: &copy.startTz)
        apply(endLocal, key: "end_local", target: &copy.endLocal)
        apply(endTz, key: "end_tz", target: &copy.endTz)
        apply(startLocation, key: "start_location", target: &copy.startLocation)
        apply(endLocation, key: "end_location", target: &copy.endLocation)
        apply(address, key: "address", target: &copy.address)
        let oldCity = copy.city
        apply(city, key: "city", target: &copy.city)
        if copy.city != oldCity { copy.countryCode = nil }
        apply(serviceNumber, key: "service_number", target: &copy.serviceNumber)
        apply(seat, key: "seat", target: &copy.seat)
        if let travelers, copy.travelers != travelers { copy.travelers = travelers; edited.insert("travelers") }
        apply(notes, key: "notes", target: &copy.notes)

        copy.editedFields = edited.sorted()
        return copy
    }

    private enum CodingKeys: String, CodingKey {
        case kind, title, provider, confirmationCode, startLocal, startTz, endLocal, endTz
        case startLocation, endLocation, address, city, serviceNumber, seat, travelers, notes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)

        func decodePatch<T: Codable>(_ type: T.Type, forKey key: CodingKeys) throws -> PatchValue<T> {
            guard c.contains(key) else { return .omitted }
            if try c.decodeNil(forKey: key) { return .clear }
            return .set(try c.decode(T.self, forKey: key))
        }

        kind = try c.decodeIfPresent(ReservationKind.self, forKey: .kind)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        provider = try decodePatch(String.self, forKey: .provider)
        confirmationCode = try decodePatch(String.self, forKey: .confirmationCode)
        startLocal = try c.decodeIfPresent(LocalDateTime.self, forKey: .startLocal)
        startTz = try decodePatch(String.self, forKey: .startTz)
        endLocal = try decodePatch(LocalDateTime.self, forKey: .endLocal)
        endTz = try decodePatch(String.self, forKey: .endTz)
        startLocation = try decodePatch(String.self, forKey: .startLocation)
        endLocation = try decodePatch(String.self, forKey: .endLocation)
        address = try decodePatch(String.self, forKey: .address)
        city = try decodePatch(String.self, forKey: .city)
        serviceNumber = try decodePatch(String.self, forKey: .serviceNumber)
        seat = try decodePatch(String.self, forKey: .seat)
        travelers = try c.decodeIfPresent([String].self, forKey: .travelers)
        notes = try decodePatch(String.self, forKey: .notes)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)

        func encodePatch<T: Codable>(_ value: PatchValue<T>, forKey key: CodingKeys) throws {
            switch value {
            case .omitted: break
            case .clear: try c.encodeNil(forKey: key)
            case .set(let v): try c.encode(v, forKey: key)
            }
        }

        if let kind { try c.encode(kind, forKey: .kind) }
        if let title { try c.encode(title, forKey: .title) }
        try encodePatch(provider, forKey: .provider)
        try encodePatch(confirmationCode, forKey: .confirmationCode)
        if let startLocal { try c.encode(startLocal, forKey: .startLocal) }
        try encodePatch(startTz, forKey: .startTz)
        try encodePatch(endLocal, forKey: .endLocal)
        try encodePatch(endTz, forKey: .endTz)
        try encodePatch(startLocation, forKey: .startLocation)
        try encodePatch(endLocation, forKey: .endLocation)
        try encodePatch(address, forKey: .address)
        try encodePatch(city, forKey: .city)
        try encodePatch(serviceNumber, forKey: .serviceNumber)
        try encodePatch(seat, forKey: .seat)
        if let travelers { try c.encode(travelers, forKey: .travelers) }
        try encodePatch(notes, forKey: .notes)
    }
}

public struct TripSummary: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var name: String
    public var destination: String?
    public var startDate: LocalDate
    public var endDate: LocalDate
    public var reservationCount: Int
    public var photo: TripPhoto?

    public init(
        id: String,
        name: String,
        destination: String? = nil,
        startDate: LocalDate,
        endDate: LocalDate,
        reservationCount: Int,
        photo: TripPhoto? = nil
    ) {
        self.id = id
        self.name = name
        self.destination = destination
        self.startDate = startDate
        self.endDate = endDate
        self.reservationCount = reservationCount
        self.photo = photo
    }
}

public struct Trip: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var owner: String
    public var name: String
    public var destination: String?
    public var reservations: [Reservation]
    public var photo: TripPhoto?

    public init(
        id: String,
        owner: String,
        name: String,
        destination: String? = nil,
        reservations: [Reservation] = [],
        photo: TripPhoto? = nil
    ) {
        self.id = id
        self.owner = owner
        self.name = name
        self.destination = destination
        self.reservations = reservations
        self.photo = photo
    }

    public func computedSummary(fallbackDate: LocalDate = LocalDate(date: Date(), timeZone: .current)) -> TripSummary {
        let start = reservations.map(\.startDate).min() ?? fallbackDate
        let end = reservations.map(\.endDate).max() ?? fallbackDate
        return TripSummary(
            id: id,
            name: name,
            destination: destination,
            startDate: start,
            endDate: end,
            reservationCount: reservations.count,
            photo: photo
        )
    }
}

public struct TripSource: Sendable, Hashable, Codable, Identifiable {
    public let ingestId: String
    public let label: String

    public var id: String { ingestId }

    public init(ingestId: String, label: String) {
        self.ingestId = ingestId
        self.label = label
    }
}

public struct TripMember: Sendable, Hashable, Codable, Identifiable {
    public let email: String
    public var role: TripRole
    public let accepted: Bool

    public var id: String { email }

    public init(email: String, role: TripRole, accepted: Bool) {
        self.email = email
        self.role = role
        self.accepted = accepted
    }
}

public struct ShareLink: Sendable, Hashable, Codable, Identifiable {
    public let id: String
    public let label: String?
    public let createdAt: Date
    public let expiresAt: Date?
    public let lastUsedAt: Date?
    public let token: String

    public init(
        id: String,
        label: String? = nil,
        createdAt: Date,
        expiresAt: Date? = nil,
        lastUsedAt: Date? = nil,
        token: String
    ) {
        self.id = id
        self.label = label
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.lastUsedAt = lastUsedAt
        self.token = token
    }

    public func url(baseURL: URL) -> URL {
        baseURL.appendingPathComponent("s").appendingPathComponent(token)
    }
}

public struct TripEnvelope: Sendable, Hashable, Codable, Identifiable {
    public var trip: Trip
    public var summary: TripSummary
    public var role: TripRole
    public var sharedBy: String?
    public var inFeed: Bool?
    public var addedBy: [String: String]
    public var sources: [TripSource]
    public var members: [TripMember]
    public var links: [ShareLink]

    public var id: String { trip.id }

    public init(
        trip: Trip,
        summary: TripSummary? = nil,
        role: TripRole = .owner,
        sharedBy: String? = nil,
        inFeed: Bool? = nil,
        addedBy: [String: String] = [:],
        sources: [TripSource] = [],
        members: [TripMember] = [],
        links: [ShareLink] = []
    ) {
        self.trip = trip
        self.summary = summary ?? trip.computedSummary()
        self.role = role
        self.sharedBy = sharedBy
        self.inFeed = inFeed
        self.addedBy = addedBy
        self.sources = sources
        self.members = members
        self.links = links
    }

    private enum CodingKeys: String, CodingKey {
        case trip, summary, role, sharedBy, inFeed, addedBy, sources, members, links
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let trip = try c.decode(Trip.self, forKey: .trip)
        self.trip = trip
        self.summary = try c.decodeIfPresent(TripSummary.self, forKey: .summary) ?? trip.computedSummary()
        self.role = try c.decode(TripRole.self, forKey: .role)
        self.sharedBy = try c.decodeIfPresent(String.self, forKey: .sharedBy)
        self.inFeed = try c.decodeIfPresent(Bool.self, forKey: .inFeed)
        self.addedBy = try c.decodeIfPresent([String: String].self, forKey: .addedBy) ?? [:]
        self.sources = try c.decodeIfPresent([TripSource].self, forKey: .sources) ?? []
        self.members = try c.decodeIfPresent([TripMember].self, forKey: .members) ?? []
        self.links = try c.decodeIfPresent([ShareLink].self, forKey: .links) ?? []
    }
}

public struct TripInvite: Sendable, Hashable, Codable, Identifiable {
    public let tripId: String
    public let tripName: String
    public let role: TripRole
    public let invitedBy: String?

    public var id: String { tripId }

    public init(tripId: String, tripName: String, role: TripRole, invitedBy: String? = nil) {
        self.tripId = tripId
        self.tripName = tripName
        self.role = role
        self.invitedBy = invitedBy
    }
}

public enum IngestSource: String, Sendable, Hashable, Codable {
    case upload
    case paste
    case email
}

public enum IngestState: String, Sendable, Hashable, Codable {
    case queued
    case parsing
    case extracting
    case filing
    case done
    case noTravel = "no_travel"
    case failed

    public var isActive: Bool {
        switch self {
        case .queued, .parsing, .extracting, .filing: return true
        case .done, .noTravel, .failed: return false
        }
    }
}

public struct InboxItem: Sendable, Hashable, Codable, Identifiable {
    public let ingestId: String
    public let source: IngestSource
    public let label: String
    public let receivedAt: Date
    public var state: IngestState
    public var message: String?
    public var tripIds: [String]
    public var reclassifiable: Bool

    public var id: String { ingestId }

    public init(
        ingestId: String,
        source: IngestSource,
        label: String,
        receivedAt: Date,
        state: IngestState,
        message: String? = nil,
        tripIds: [String] = [],
        reclassifiable: Bool = false
    ) {
        self.ingestId = ingestId
        self.source = source
        self.label = label
        self.receivedAt = receivedAt
        self.state = state
        self.message = message
        self.tripIds = tripIds
        self.reclassifiable = reclassifiable
    }
}

public struct AppNotification: Sendable, Hashable, Codable, Identifiable {
    public let id: String
    public let at: Date
    public let tripId: String?
    public let text: String

    public init(id: String, at: Date, tripId: String? = nil, text: String) {
        self.id = id
        self.at = at
        self.tripId = tripId
        self.text = text
    }
}

public struct UserProfile: Sendable, Hashable, Codable, Identifiable {
    public let id: String
    public let email: String
    public let waitlisted: Bool

    public init(id: String, email: String, waitlisted: Bool = false) {
        self.id = id
        self.email = email
        self.waitlisted = waitlisted
    }
}

public struct PasskeyInfo: Sendable, Hashable, Codable, Identifiable {
    public let id: String
    public let name: String
    public let backedUp: Bool
    public let createdAt: Date
    public let lastUsedAt: Date?

    public init(id: String, name: String, backedUp: Bool, createdAt: Date, lastUsedAt: Date? = nil) {
        self.id = id
        self.name = name
        self.backedUp = backedUp
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
    }
}

public struct SenderInfo: Sendable, Hashable, Codable, Identifiable {
    public let email: String
    public let createdAt: Date
    public let verifiedAt: Date?

    public var id: String { email }

    public init(email: String, createdAt: Date, verifiedAt: Date? = nil) {
        self.email = email
        self.createdAt = createdAt
        self.verifiedAt = verifiedAt
    }
}

public struct PendingSenderInfo: Sendable, Hashable, Codable, Identifiable {
    public let email: String
    public let expiresAt: Date

    public var id: String { email }

    public init(email: String, expiresAt: Date) {
        self.email = email
        self.expiresAt = expiresAt
    }
}

public struct EvalSharingInfo: Sendable, Hashable, Codable {
    public let since: Date
    public let copied: Int
    public let total: Int

    public init(since: Date, copied: Int, total: Int) {
        self.since = since
        self.copied = copied
        self.total = total
    }
}

public struct AccountInfo: Sendable, Hashable, Codable {
    public let email: String
    public let inboundAddress: String?
    public var passkeys: [PasskeyInfo]
    public var senders: [SenderInfo]
    public var pendingSenders: [PendingSenderInfo]
    public var evalSharing: EvalSharingInfo?
    public let evalSharingAvailable: Bool

    public var isEvalSharingEnabled: Bool { evalSharing != nil }

    public init(
        email: String,
        inboundAddress: String? = nil,
        passkeys: [PasskeyInfo] = [],
        senders: [SenderInfo] = [],
        pendingSenders: [PendingSenderInfo] = [],
        evalSharing: EvalSharingInfo? = nil,
        evalSharingAvailable: Bool = false
    ) {
        self.email = email
        self.inboundAddress = inboundAddress
        self.passkeys = passkeys
        self.senders = senders
        self.pendingSenders = pendingSenders
        self.evalSharing = evalSharing
        self.evalSharingAvailable = evalSharingAvailable
    }
}

public struct SenderVerificationResponse: Sendable, Hashable, Codable {
    public let email: String
    public let code: String
    public let inboundAddress: String?

    public init(email: String, code: String, inboundAddress: String? = nil) {
        self.email = email
        self.code = code
        self.inboundAddress = inboundAddress
    }
}

public struct SyncSnapshot: Sendable, Hashable, Codable {
    public let user: UserProfile
    public let inboundAddress: String?
    public let evalSharingAvailable: Bool
    public let serverTime: Date
    public let trips: [TripEnvelope]
    public let invites: [TripInvite]
    public let inbox: [InboxItem]
    public let notifications: [AppNotification]

    public init(
        user: UserProfile,
        inboundAddress: String? = nil,
        evalSharingAvailable: Bool = false,
        serverTime: Date = Date(),
        trips: [TripEnvelope] = [],
        invites: [TripInvite] = [],
        inbox: [InboxItem] = [],
        notifications: [AppNotification] = []
    ) {
        self.user = user
        self.inboundAddress = inboundAddress
        self.evalSharingAvailable = evalSharingAvailable
        self.serverTime = serverTime
        self.trips = trips
        self.invites = invites
        self.inbox = inbox
        self.notifications = notifications
    }
}

public enum MutationKind: String, Sendable, Hashable, Codable {
    case addReservation = "add_reservation"
    case patchReservation = "patch_reservation"
    case deleteReservation = "delete_reservation"
    case renameTrip = "rename_trip"
    case mergeTrips = "merge_trips"
    case deleteTrip = "delete_trip"
    case acceptInvite = "accept_invite"
    case declineInvite = "decline_invite"
    case leaveTrip = "leave_trip"
    case setFeedShown = "set_feed_shown"
    case dismissNotifications = "dismiss_notifications"
    case reclassifyInbox = "reclassify_inbox"
}

public enum MutationStatus: String, Sendable, Hashable, Codable {
    case pending
    case failed
}

public struct QueuedMutation: Sendable, Hashable, Codable, Identifiable {
    public let seq: Int64
    public let mutationId: String
    public let kind: MutationKind
    public var tripId: String?
    public var entityId: String?
    public let payloadJson: String
    public var status: MutationStatus
    public let createdAt: Date
    public var attemptCount: Int
    public var lastError: String?

    public var id: String { mutationId }

    public init(
        seq: Int64,
        mutationId: String,
        kind: MutationKind,
        tripId: String? = nil,
        entityId: String? = nil,
        payloadJson: String,
        status: MutationStatus = .pending,
        createdAt: Date = Date(),
        attemptCount: Int = 0,
        lastError: String? = nil
    ) {
        self.seq = seq
        self.mutationId = mutationId
        self.kind = kind
        self.tripId = tripId
        self.entityId = entityId
        self.payloadJson = payloadJson
        self.status = status
        self.createdAt = createdAt
        self.attemptCount = attemptCount
        self.lastError = lastError
    }
}

public enum PendingUploadStatus: String, Sendable, Hashable, Codable {
    case pending
    case uploading
    case failed
}

public struct PendingUpload: Sendable, Hashable, Codable, Identifiable {
    public let uploadId: String
    public let source: IngestSource
    public let textBody: String?
    public let fileRelPath: String?
    public let filename: String?
    public let contentType: String
    public var status: PendingUploadStatus
    public let createdAt: Date
    public var attemptCount: Int
    public var lastError: String?

    public var id: String { uploadId }

    public init(
        uploadId: String,
        source: IngestSource,
        textBody: String? = nil,
        fileRelPath: String? = nil,
        filename: String? = nil,
        contentType: String = "text/plain",
        status: PendingUploadStatus = .pending,
        createdAt: Date = Date(),
        attemptCount: Int = 0,
        lastError: String? = nil
    ) {
        self.uploadId = uploadId
        self.source = source
        self.textBody = textBody
        self.fileRelPath = fileRelPath
        self.filename = filename
        self.contentType = contentType
        self.status = status
        self.createdAt = createdAt
        self.attemptCount = attemptCount
        self.lastError = lastError
    }
}

public struct AppStateRecord: Sendable, Hashable, Codable {
    public var lastViewedTripId: String?
    public var lastSyncEtag: String?
    public var lastSyncAt: Date?
    public var lastAckedSeq: Int64
    public var user: UserProfile?
    public var inboundAddress: String?
    public var evalSharingAvailable: Bool

    public init(
        lastViewedTripId: String? = nil,
        lastSyncEtag: String? = nil,
        lastSyncAt: Date? = nil,
        lastAckedSeq: Int64 = 0,
        user: UserProfile? = nil,
        inboundAddress: String? = nil,
        evalSharingAvailable: Bool = false
    ) {
        self.lastViewedTripId = lastViewedTripId
        self.lastSyncEtag = lastSyncEtag
        self.lastSyncAt = lastSyncAt
        self.lastAckedSeq = lastAckedSeq
        self.user = user
        self.inboundAddress = inboundAddress
        self.evalSharingAvailable = evalSharingAvailable
    }
}

public enum AuthState: Sendable, Hashable {
    case signedOut
    case signedIn(UserProfile)
    case reauthRequired(UserProfile?)
    case waitlisted(UserProfile)
}

public struct SyncStatusSnapshot: Sendable, Hashable {
    public var isOnline: Bool
    public var isSyncing: Bool
    public var pendingMutationCount: Int
    public var pendingUploadCount: Int
    public var failedMutations: [QueuedMutation]
    public var failedUploads: [PendingUpload]
    public var lastSyncAt: Date?
    public var lastError: String?

    public var totalPendingCount: Int { pendingMutationCount + pendingUploadCount }
    public var totalFailedCount: Int { failedMutations.count + failedUploads.count }

    public init(
        isOnline: Bool = true,
        isSyncing: Bool = false,
        pendingMutationCount: Int = 0,
        pendingUploadCount: Int = 0,
        failedMutations: [QueuedMutation] = [],
        failedUploads: [PendingUpload] = [],
        lastSyncAt: Date? = nil,
        lastError: String? = nil
    ) {
        self.isOnline = isOnline
        self.isSyncing = isSyncing
        self.pendingMutationCount = pendingMutationCount
        self.pendingUploadCount = pendingUploadCount
        self.failedMutations = failedMutations
        self.failedUploads = failedUploads
        self.lastSyncAt = lastSyncAt
        self.lastError = lastError
    }
}

public struct CachedSnapshotData: Sendable, Hashable {
    public var appState: AppStateRecord
    public var trips: [TripEnvelope]
    public var invites: [TripInvite]
    public var inbox: [InboxItem]
    public var notifications: [AppNotification]
    public var mutations: [QueuedMutation]
    public var pendingUploads: [PendingUpload]

    public init(
        appState: AppStateRecord = AppStateRecord(),
        trips: [TripEnvelope] = [],
        invites: [TripInvite] = [],
        inbox: [InboxItem] = [],
        notifications: [AppNotification] = [],
        mutations: [QueuedMutation] = [],
        pendingUploads: [PendingUpload] = []
    ) {
        self.appState = appState
        self.trips = trips
        self.invites = invites
        self.inbox = inbox
        self.notifications = notifications
        self.mutations = mutations
        self.pendingUploads = pendingUploads
    }
}
