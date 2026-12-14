import Foundation

public struct AddReservationMutationPayload: Sendable, Codable, Hashable {
    public let reservationId: String
    public let fields: ReservationFields
    public let ingestId: String?
    public let addedBy: String?

    public init(reservationId: String, fields: ReservationFields, ingestId: String?, addedBy: String?) {
        self.reservationId = reservationId
        self.fields = fields
        self.ingestId = ingestId
        self.addedBy = addedBy
    }
}

public struct PatchReservationMutationPayload: Sendable, Codable, Hashable {
    public let reservationId: String
    public let patch: ReservationPatch

    public init(reservationId: String, patch: ReservationPatch) {
        self.reservationId = reservationId
        self.patch = patch
    }
}

public struct DeleteReservationMutationPayload: Sendable, Codable, Hashable {
    public let reservationId: String

    public init(reservationId: String) {
        self.reservationId = reservationId
    }
}

public struct RenameTripMutationPayload: Sendable, Codable, Hashable {
    public let name: String

    public init(name: String) {
        self.name = name
    }
}

public struct MergeTripsMutationPayload: Sendable, Codable, Hashable {
    public let into: String

    public init(into: String) {
        self.into = into
    }
}

public struct SetFeedShownMutationPayload: Sendable, Codable, Hashable {
    public let shown: Bool

    public init(shown: Bool) {
        self.shown = shown
    }
}

public struct DismissNotificationsMutationPayload: Sendable, Codable, Hashable {
    public let upTo: Date?

    public init(upTo: Date?) {
        self.upTo = upTo
    }
}

public struct EmptyMutationPayload: Sendable, Codable, Hashable {
    public init() {}
}
