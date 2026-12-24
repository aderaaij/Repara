import Foundation

/// What is reported around a report's pin under any **other** type.
///
/// The report's own type is not looked for here. `getGeoAttributes` has to be
/// called anyway — it is the only call that resolves an address — and it brings
/// the reports of that one type with it, so `Submitter.prepare` has checked them
/// before this runs, without a token and without another request.
///
/// Everything else comes from one area search, which answers about every type at
/// once and is filtered here. When that search cannot be used, the collection
/// requests are looked up one type at a time instead. That route covers less, so
/// it is the fallback and not the rule.
///
/// Nothing here may hold up or stop a submission.
@MainActor
public final class CrossTypeLook {

    public struct Answer: Sendable {
        /// Open collection requests that mean this may already be scheduled,
        /// nearest first, within `Submitter.duplicateRadiusMetres`.
        public let booked: [NearByOccurrence]

        /// Every other open report of another type within the same radius.
        ///
        /// **Not a finding.** Most of these have nothing to do with the report —
        /// a dead street lamp next to a pothole — so none may be shown as a
        /// possible duplicate on distance alone. They are what
        /// `Drafter.judgeDuplicates` reads.
        public let others: [NearByOccurrence]

        /// Collection request types nobody could answer about.
        public let unanswered: [Int]

        /// False when `others` is empty because it was not looked at.
        public let readEveryType: Bool

        /// True when an empty `booked` means that nothing is booked.
        public var isComplete: Bool { unanswered.isEmpty }
    }

    private let client: PortalClient
    private let session: AppSession
    private let patience: Duration

    /// - Parameter patience: how long to wait for the area search before taking
    ///   the other route. Shorter than the client's own 30 s, because the
    ///   warnings and the model's reading both wait for this.
    public init(client: PortalClient, session: AppSession, patience: Duration = .seconds(10)) {
        self.client = client
        self.session = session
        self.patience = patience
    }

    // MARK: Looking

    /// - Parameter readingEveryType: whether anybody will read `Answer.others`.
    ///   Without a reader, a type that has no collection requests costs nothing.
    /// - Throws: only for a cancelled task or a projection that has drifted. A
    ///   lookup that failed is in the answer.
    public func look(
        for type: TipoOcorrencia, at location: ResolvedLocation, readingEveryType: Bool
    ) async throws -> Answer {
        try Projection.verify()

        let requests = Taxonomy.bundled.related(to: type, matching: .collectedByRequest)
            .map(\.id)
        guard readingEveryType || !requests.isEmpty else {
            return Answer(booked: [], others: [], unanswered: [], readEveryType: false)
        }

        if let rows = try await everyType(around: location) {
            let near = Self.warnable(rows, from: location.point)
            return Answer(
                booked: near.filter { requests.contains($0.tipoId) },
                others: near.filter { $0.tipoId != type.id && !requests.contains($0.tipoId) },
                unanswered: [],
                readEveryType: true)
        }

        let search = try await oneByOne(requests, for: type, around: location)
        return Answer(
            booked: Self.warnable(search.found, from: location.point),
            others: [],
            unanswered: search.failed,
            readEveryType: false)
    }

    /// Open, within the one radius every warning uses, nearest first.
    ///
    /// Measured from this pin with our own projection, not taken from the
    /// server or the cache: an answer is reused for a pin a few metres away, and
    /// the same-type check measures this way too.
    private static func warnable(_ found: [NearByOccurrence], from point: PtTm06)
        -> [NearByOccurrence]
    {
        found.stripped(relativeTo: point).filter {
            !$0.isResolved && $0.distance <= Submitter.duplicateRadiusMetres
        }
    }

    // MARK: The two routes

    /// Everything open around the pin, or nil when the area search is no use.
    private func everyType(around location: ResolvedLocation) async throws -> [NearByOccurrence]? {
        let place = Place(location.point)
        if let hit = areas[place] { return hit }
        guard !areaSearchFailed else { return nil }

        let asked = generation
        do {
            let rows = try await withDeadline { [client, session] in
                try await AreaSearch.wholeAnswer(client, session: session, near: location.coordinate)
            }
            try Task.checkCancellation()
            let found = rows.map { NearByOccurrence($0) }
            if generation == asked { areas[place] = found }
            return found
        } catch {
            // A pin that moved on is not a search that failed.
            try Task.checkCancellation()
            if generation == asked { areaSearchFailed = true }
            Log.portal.error("area search unusable for the duplicate check, asking per type")
            return nil
        }
    }

    /// One request per collection request type — four at most.
    private func oneByOne(
        _ requests: [Int], for type: TipoOcorrencia, around location: ResolvedLocation
    ) async throws -> RelatedSearch {
        guard !requests.isEmpty else { return RelatedSearch(found: [], searched: [], failed: []) }
        let question = Question(tipoId: type.id, place: Place(location.point))
        if let hit = searches[question] { return hit }

        let asked = generation
        let search = try await Geo.nearBy(
            client, around: location.coordinate, tipoIds: requests)
        try Task.checkCancellation()
        // Only complete answers are kept. Keeping a partial one would turn a
        // moment's bad network into a warning that stays missing.
        if search.isComplete, generation == asked { searches[question] = search }
        return search
    }

    private struct TooSlow: Error {}

    private func withDeadline<T: Sendable>(
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let patience = patience
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: patience)
                throw TooSlow()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw TooSlow() }
            return first
        }
    }

    // MARK: What is remembered

    /// Same place to within ~10 m: the pin moves continuously under a finger.
    /// Two pins in one cell are at most 15 m apart, which
    /// `AreaSearch.duplicateReachMetres` leaves room for.
    private struct Place: Hashable {
        let x: Int
        let y: Int

        init(_ point: PtTm06) {
            x = Int((point.x / 10).rounded())
            y = Int((point.y / 10).rounded())
        }
    }

    private struct Question: Hashable {
        let tipoId: Int
        let place: Place
    }

    /// Keyed by place alone, so choosing another type costs no request.
    private var areas: [Place: [NearByOccurrence]] = [:]
    private var searches: [Question: RelatedSearch] = [:]

    /// Set by the first failure and kept until `tryAreaSearchAgain`. Every pin
    /// drag resolves again, and a refused sign-in must not be repeated against
    /// somebody's account each time.
    private var areaSearchFailed = false
    /// Bumped by `reset`, so an answer still on its way for one account is not
    /// kept for the next.
    private var generation = 0

    /// For a new report, or for somebody who asked to check again.
    public func tryAreaSearchAgain() {
        areaSearchFailed = false
    }

    /// Forget everything, for signing out.
    public func reset() {
        generation += 1
        areas.removeAll()
        searches.removeAll()
        areaSearchFailed = false
    }
}

extension Array where Element == NearByOccurrence {
    /// The list `Drafter.judgeDuplicates` reads: these candidates, then the
    /// nearest reports of other types.
    ///
    /// The two are capped apart. Under one cap, a busy corner's unrelated
    /// reports would push out the ones most likely to be the same problem, or a
    /// street full of litter reports would leave no room for any other type.
    public func judgeCandidates(alongside others: [NearByOccurrence], limit: Int)
        -> [NearByOccurrence]
    {
        let likely = duplicateCandidates(limit: limit)
        let known = Set(map(\.id))
        return likely + others.filter { !known.contains($0.id) }.duplicateCandidates(limit: limit)
    }
}
