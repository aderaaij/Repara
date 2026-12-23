import Foundation
import Testing

@testable import ReparaCore

/// Closed reports on Browse: asked for by hand, one request at a time, and
/// never shown under a question they do not answer.
@Suite("Closed history")
@MainActor
struct ClosedHistoryTests {

    private let here = Projection.reference.wgs84
    private var litter: ClosedHistory.Question { .init(tipoId: 262, centre: here) }

    /// Holds every request until the test answers it.
    private actor Gate {
        private(set) var asked: [ClosedHistory.Question] = []
        private var waiting: [CheckedContinuation<[NearByOccurrence], any Error>] = []

        func fetch(_ question: ClosedHistory.Question) async throws -> [NearByOccurrence] {
            asked.append(question)
            return try await withCheckedThrowingContinuation { waiting.append($0) }
        }

        func answerNext(_ result: Result<[NearByOccurrence], any Error>) {
            waiting.removeFirst().resume(with: result)
        }

        func waitForRequests(_ count: Int) async {
            while asked.count < count { await Task.yield() }
        }
    }

    private func report(
        id: Int = 1, tipoId: Int = 262, estado: String = "Resolvido", metresEast: Double = 10
    ) throws -> NearByOccurrence {
        let point = Projection.forward(here)
        let row = try JSONDecoder().decode(
            NearByOccurrence.self,
            from: Data(
                """
                {"id": \(id), "numero": "OCO/\(id)/2000", "tipo_id": \(tipoId),
                 "naminharua_estado": "\(estado)",
                 "geo_x": \(point.x + metresEast), "geo_y": \(point.y)}
                """.utf8))
        return try #require([row].stripped(relativeTo: point).first)
    }

    private func reports(_ state: ClosedHistory.State) -> [Int]? {
        if case .answered(let answer) = state { answer.reports.map(\.id) } else { nil }
    }

    private func isAsking(_ state: ClosedHistory.State) -> Bool {
        if case .asking = state { true } else { false }
    }

    private func isNotAsked(_ state: ClosedHistory.State) -> Bool {
        if case .notAsked = state { true } else { false }
    }

    private func isFailed(_ state: ClosedHistory.State) -> Bool {
        if case .failed = state { true } else { false }
    }

    // MARK: The request

    @Test("nothing is requested until somebody asks, and then exactly once")
    func oneRequest() async throws {
        let (client, mock) = try Fixture.client(returning: "geo-attributes-building")
        let history = ClosedHistory(client: client)

        #expect(isNotAsked(history.state(for: litter)))
        #expect(mock.requests.isEmpty, "reading the state must not spend a request")

        await history.ask(litter)
        #expect(mock.requestedTypes == [262])

        // The fixture has three rows and one of them is resolved.
        let answered = try #require(reports(history.state(for: litter)))
        #expect(answered.count == 1)

        await history.ask(litter)
        #expect(mock.requests.count == 1, "an answered question is not asked again")
    }

    @Test("tapping again while it is loading sends nothing")
    func repeatedTaps() async throws {
        let gate = Gate()
        let history = ClosedHistory { try await gate.fetch($0) }

        let first = Task { await history.ask(litter) }
        await gate.waitForRequests(1)
        await history.ask(litter)
        await history.ask(litter)
        #expect(await gate.asked.count == 1)

        await gate.answerNext(.success([try report()]))
        await first.value
        #expect(reports(history.state(for: litter)) == [1])
    }

    // MARK: Failure and nothing are different answers

    @Test("a dead server reads as failed, not as empty, and can be asked again")
    func failureIsNotEmpty() async throws {
        let (client, mock) = try Fixture.client(perType: [:], otherwise: 503)
        let history = ClosedHistory(client: client)

        await history.ask(litter)
        #expect(isFailed(history.state(for: litter)))

        await history.ask(litter)
        #expect(mock.requests.count == 2)
    }

    @Test("nothing closed is an answer")
    func emptyIsAnswered() async throws {
        let (client, _) = try Fixture.client(returning: "geo-attributes-empty")
        let history = ClosedHistory(client: client)

        await history.ask(litter)
        #expect(reports(history.state(for: litter)) == [])
    }

    // MARK: Changing the question

    @Test("another type or another place starts from nothing")
    func newQuestionStartsClean() async throws {
        let (client, _) = try Fixture.client(returning: "geo-attributes-building")
        let history = ClosedHistory(client: client)
        await history.ask(litter)

        let otherType = ClosedHistory.Question(tipoId: 97, centre: here)
        let elsewhere = ClosedHistory.Question(
            tipoId: 262, centre: LatLng(lat: here.lat + 0.01, lng: here.lng))
        #expect(isNotAsked(history.state(for: otherType)))
        #expect(isNotAsked(history.state(for: elsewhere)))
    }

    @Test("a late answer to the old filter does not land on the new one")
    func lateAnswer() async throws {
        let gate = Gate()
        let history = ClosedHistory { try await gate.fetch($0) }
        let graffiti = ClosedHistory.Question(tipoId: 98, centre: here)

        let old = Task { await history.ask(litter) }
        await gate.waitForRequests(1)
        let new = Task { await history.ask(graffiti) }
        await gate.waitForRequests(2)

        await gate.answerNext(.success([try report(id: 7)]))
        await old.value
        #expect(isAsking(history.state(for: graffiti)))
        #expect(reports(history.state(for: litter)) == [7])

        await gate.answerNext(.success([try report(id: 8, tipoId: 98)]))
        await new.value
        #expect(reports(history.state(for: graffiti)) == [8])
    }

    // MARK: Refreshing and signing out

    @Test("a refresh forgets the answers but not a request on its way")
    func refresh() async throws {
        let gate = Gate()
        let history = ClosedHistory { try await gate.fetch($0) }
        let graffiti = ClosedHistory.Question(tipoId: 98, centre: here)

        let done = Task { await history.ask(litter) }
        await gate.waitForRequests(1)
        await gate.answerNext(.success([try report()]))
        await done.value
        let pending = Task { await history.ask(graffiti) }
        await gate.waitForRequests(2)

        history.forgetAnswers()
        #expect(isNotAsked(history.state(for: litter)))
        #expect(isAsking(history.state(for: graffiti)))

        await gate.answerNext(.success([]))
        await pending.value
        #expect(reports(history.state(for: graffiti)) == [])
    }

    @Test("an answer that arrives after signing out is dropped")
    func lateAfterReset() async throws {
        let gate = Gate()
        let history = ClosedHistory { try await gate.fetch($0) }

        let asking = Task { await history.ask(litter) }
        await gate.waitForRequests(1)
        history.reset()
        await gate.answerNext(.success([try report()]))
        await asking.value

        #expect(isNotAsked(history.state(for: litter)))
    }

    // MARK: What the answer claims

    @Test("only closed reports of the type asked for are kept")
    func closedOnly() throws {
        let answer = ClosedHistory.Answer(
            found: [
                try report(id: 1),
                try report(id: 2, estado: "Em curso"),
                try report(id: 3, tipoId: 97),
            ], tipoId: 262)
        #expect(answer.reports.map(\.id) == [1])
    }

    @Test(
        "every word for finished counts as closed",
        arguments: ["Resolvido", "RESOLVIDA", "Concluído", "Encerrada", "Anulado", "Cancelada"])
    func closedWords(estado: String) throws {
        let answer = ClosedHistory.Answer(found: [try report(estado: estado)], tipoId: 262)
        #expect(answer.reports.count == 1)
    }

    @Test(
        "a status for open work, or an unknown one, is not closed",
        arguments: ["Em curso", "Em análise", "Em execução", "Registado para Resolução", "Novo", ""])
    func openWords(estado: String) throws {
        let answer = ClosedHistory.Answer(found: [try report(estado: estado)], tipoId: 262)
        #expect(answer.reports.isEmpty)
    }

    @Test("the reach is the measured one, unless a report lies further out")
    func reach() throws {
        func reach(_ metres: Double...) throws -> Int {
            ClosedHistory.Answer(
                found: try metres.map { try report(metresEast: $0) }, tipoId: 262
            ).reachMetres
        }
        #expect(try reach() == 100)
        #expect(try reach(12, 99) == 100)
        #expect(try reach(12, 141) == 150)
    }
}
