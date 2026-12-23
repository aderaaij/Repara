import Foundation
import Observation

/// The closed reports of one type around one point, fetched when somebody asks.
///
/// Browse reads the area search, which answers about every type at once and
/// returns **open reports only**. The history of a corner is still in
/// `getGeoAttributes`, one type per request — so this is one request, made on a
/// tap and never otherwise.
///
/// **Every answer is filed under the question it was asked for**, and a screen
/// reads the state of the question it is showing *now*. There is no single
/// "current answer" to go stale: change the type or the place and the state
/// becomes that of the new question, and a late answer to the old one lands
/// under the old one. Going back to it shows what was already paid for.
@MainActor
@Observable
public final class ClosedHistory {

    /// What was asked: one type, around the centre of the answer on screen.
    public struct Question: Hashable, Sendable {
        public let tipoId: Int
        public let centre: LatLng

        public init(tipoId: Int, centre: LatLng) {
            self.tipoId = tipoId
            self.centre = centre
        }
    }

    public struct Answer: Sendable, Equatable {
        /// Closed reports of the type asked for, nearest first.
        public let reports: [NearByOccurrence]

        /// How far out the answer can honestly be said to reach, in metres.
        ///
        /// `Geo.nearByRadiusMetres` is measured, not documented, so a report
        /// from further out wins over it, rounded up to the next ten. Nothing
        /// is dropped for being further away than expected.
        public let reachMetres: Int

        /// The portal answers with open reports too. Those are already on the
        /// screen from the area search, so only the closed ones are kept.
        public init(found: [NearByOccurrence], tipoId: Int) {
            reports = found.filter { $0.isResolved && $0.tipoId == tipoId }
            let furthest = reports.map(\.distance).filter(\.isFinite).max() ?? 0
            reachMetres = max(
                Int(Geo.nearByRadiusMetres), Int((furthest / 10).rounded(.up)) * 10)
        }
    }

    /// Four states, because "could not check" and "nothing found" must never
    /// look the same.
    public enum State {
        case notAsked
        case asking
        case answered(Answer)
        case failed(any Error)
    }

    public typealias Fetch = @Sendable (Question) async throws -> [NearByOccurrence]

    private let fetch: Fetch
    private var states: [Question: State] = [:]
    /// Bumped by `reset`, so an answer fetched for one account cannot land
    /// after it has signed out.
    private var generation = 0

    public init(fetch: @escaping Fetch) {
        self.fetch = fetch
    }

    public convenience init(client: PortalClient) {
        self.init { question in
            try await Geo.nearBy(client, around: question.centre, tipoId: question.tipoId)
        }
    }

    public func state(for question: Question) -> State {
        states[question] ?? .notAsked
    }

    /// One request — or none, when this question is already being asked or has
    /// been answered. A failed one may be asked again.
    public func ask(_ question: Question) async {
        switch state(for: question) {
        case .asking, .answered: return
        case .notAsked, .failed: break
        }

        states[question] = .asking
        let asked = generation
        let outcome: State
        do {
            outcome = .answered(Answer(found: try await fetch(question), tipoId: question.tipoId))
        } catch {
            outcome = .failed(error)
        }
        guard generation == asked else { return }
        states[question] = outcome
    }

    /// Drop what came back, for a screen that has just been refreshed. A
    /// question still in flight stays in flight: forgetting it would let the
    /// next tap send the same request twice.
    public func forgetAnswers() {
        states = states.filter {
            if case .asking = $0.value { true } else { false }
        }
    }

    /// Drop everything, including whatever is still on its way.
    public func reset() {
        generation += 1
        states.removeAll()
    }
}
