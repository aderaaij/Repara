import Foundation
import Testing

@testable import ReparaCore

/// One area search in place of a request per type, and what happens without it.
@Suite("The look across types")
@MainActor
struct CrossTypeLookTests {

    /// An area search row `east` metres from the reference point. Every value is
    /// made up, and `local` is there to be dropped.
    private nonisolated static func row(
        _ id: Int, tipo: Int, east: Double, est: String = "Em análise", estId: String = "AN"
    ) -> String {
        let origin = Projection.reference.ptTm06
        let place = Projection.inverse(PtTm06(x: origin.x + east, y: origin.y))
        return """
            {"id":\(id),"num":"OCO/0000\(id)/2000","desc":"Exemplo \(id)","tipo":"Tipo \(tipo)",
             "tipoId":\(tipo),"area":"Área","areaId":1,"freg":"Freguesia Exemplo",
             "est":"\(est)","estId":"\(estId)","lat":\(place.lat),"lon":\(place.lng),"dist":1,
             "local":"Rua Secreta 14"}
            """
    }

    private nonisolated static func area(_ rows: [String]) -> Data {
        Data(#"{"data":{"ocos":[\#(rows.joined(separator: ","))]}}"#.utf8)
    }

    private struct Rig {
        let look: CrossTypeLook
        let mock: MockURLProtocol.Session
        let submitter: Submitter

        private func count(_ matches: (String) -> Bool) -> Int {
            mock.requests.filter { matches($0.url?.path() ?? "") }.count
        }
        var logins: Int { count { $0.contains("/utilizador/login") } }
        var areaSearches: Int { count { $0.contains("naminharuav2-app/ocorrencias") } }
        /// Not counting the one that resolved the address.
        var perType: [Int] { Array(mock.requestedTypes.dropFirst()) }

        func location(_ type: TipoOcorrencia, east: Double = 0) async throws -> ResolvedLocation {
            let origin = Projection.reference.ptTm06
            return try await submitter.prepare(
                type: type, at: Projection.inverse(PtTm06(x: origin.x + east, y: origin.y)),
                descricao: "x"
            ).location
        }
    }

    /// - Parameters:
    ///   - area: what the area search answers.
    ///   - perType: which types `getGeoAttributes` answers about; others fail.
    private func rig(
        area: MockURLProtocol.Stub, login: Int = 200, perType: [Int: String]? = nil,
        delay: TimeInterval = 0, patience: Duration = .seconds(10)
    ) throws -> Rig {
        let empty = try Fixture.data("geo-attributes-empty")
        let bodies = try perType?.mapValues { try Fixture.data($0) }
        let (session, mock) = MockURLProtocol.make { request in
            let path = request.url!.path()
            if path.contains("/utilizador/login") {
                return .init(status: login, body: Data(#"{"data":{"authToken":"exemplo"}}"#.utf8))
            }
            if path.contains("naminharuav2-app") {
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                return area
            }
            guard let bodies else { return .init(body: empty) }
            let tipo = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "ocoTipo" }?.value.flatMap(Int.init)
            // The drafted type always resolves: without an address there is no
            // report to check.
            if let tipo, let body = bodies[tipo] { return .init(body: body) }
            return tipo == TipoOcorrencia.litter.id
                ? .init(body: empty) : .init(status: 500, body: Data("{}".utf8))
        }
        let client = PortalClient(session: session)
        let app = AppSession(client: client) {
            Credentials(username: "exemplo@example.invalid", password: "exemplo")
        }
        return Rig(
            look: CrossTypeLook(client: client, session: app, patience: patience), mock: mock,
            submitter: Submitter(client: client))
    }

    private let container = Taxonomy.bundled.type(id: 446)!

    // MARK: One request

    @Test("one area search finds the booked collections, and none is asked per type")
    func oneRequest() async throws {
        let rig = try rig(area: .init(body: Self.area([
            Self.row(1, tipo: 259, east: 30), Self.row(2, tipo: 256, east: 8),
        ])))
        let answer = try await rig.look.look(for: .litter, at: rig.location(.litter))

        #expect(answer.booked.map(\.id) == [2, 1])
        #expect(answer.isComplete)
        #expect(rig.areaSearches == 1)
        #expect(rig.perType.isEmpty)
    }

    /// The filter and a submission go to the same kind of address, told apart by
    /// the body.
    @Test("what is sent is a JSON filter of 100 m to the app API, never a report")
    func requestShape() async throws {
        let rig = try rig(area: .init(body: Self.area([])))
        _ = try await rig.look.look(for: .litter, at: rig.location(.litter))

        let posts = rig.mock.requests.filter { $0.httpMethod == "POST" }
        #expect(posts.count == 2, "the app API's sign-in and one filter")
        for post in posts {
            #expect(post.value(forHTTPHeaderField: "Content-Type") == "application/json")
            #expect(post.url?.absoluteString.hasPrefix(Portal.apiBase + "/") == false)
        }
        #expect(AreaSearch.duplicateReachMetres == 100)
        // The warning radius, plus the most a pin can move inside one cache cell.
        #expect(Double(AreaSearch.duplicateReachMetres) >= Submitter.duplicateRadiusMetres + 15)
    }

    @Test("the same place is asked about once, whichever of the ten types it is")
    func cachedByPlace() async throws {
        let rig = try rig(area: .init(body: Self.area([Self.row(1, tipo: 256, east: 8)])))
        let first = try await rig.look.look(for: .litter, at: rig.location(.litter))
        let second = try await rig.look.look(for: container, at: rig.location(container))

        #expect(first.booked.map(\.id) == [1])
        #expect(second.booked.isEmpty)
        #expect(second.others.map(\.id) == [1], "to a container it is just another type")
        #expect(rig.areaSearches == 1)
    }

    // MARK: The other 117 types

    /// Arden's decision: these cost what they cost before the area search, one
    /// address lookup, and the model reads what it read before.
    @Test("a type without collection requests asks nothing and adds nothing to the model's list")
    func otherTypesAreUntouched() async throws {
        let rig = try rig(area: .init(body: Self.area([Self.row(1, tipo: 74, east: 5)])))
        let location = try await rig.location(.litter)
        // An answer in the cache must not leak into them either.
        _ = try await rig.look.look(for: .litter, at: location)
        let before = rig.mock.requests.count

        let plain = Taxonomy.bundled.types.filter {
            Taxonomy.bundled.related(to: $0, matching: .collectedByRequest).isEmpty
        }
        #expect(plain.count == 117)
        let same = try JSONDecoder().decode(
            GeoAttributes.self, from: Fixture.data("geo-attributes-monstros")
        ).nearBy.stripped(relativeTo: location.point)

        for type in plain {
            let answer = try await rig.look.look(for: type, at: location)
            #expect(answer.booked.isEmpty && answer.others.isEmpty && answer.isComplete)
            #expect(
                (same + answer.booked).judgeCandidates(alongside: answer.others, limit: 8)
                    == same.duplicateCandidates(limit: 8))
        }
        #expect(rig.mock.requests.count == before)
    }

    @Test("only the ten types with collection requests are looked up")
    func theTen() {
        let asking = Taxonomy.bundled.types.filter {
            !Taxonomy.bundled.related(to: $0, matching: .collectedByRequest).isEmpty
        }
        #expect(Set(asking.map(\.id)) == [55, 97, 262, 265, 430, 442, 445, 446, 447, 452])
    }

    // MARK: What is warned about

    @Test("nothing past 50 m comes through, though the search reaches further")
    func radiusStaysAtFifty() async throws {
        let rig = try rig(area: .init(body: Self.area([
            Self.row(1, tipo: 256, east: 49), Self.row(2, tipo: 256, east: 51),
            Self.row(3, tipo: 74, east: 49), Self.row(4, tipo: 74, east: 51),
        ])))
        let answer = try await rig.look.look(for: .litter, at: rig.location(.litter))

        #expect(answer.booked.map(\.id) == [1])
        #expect(answer.others.map(\.id) == [3])
    }

    /// The pin moved within the cache's cell. Its distances have to move too.
    @Test("a cached answer is measured from where the pin is now")
    func remeasured() async throws {
        let rig = try rig(area: .init(body: Self.area([Self.row(1, tipo: 256, east: 30)])))
        let origin = Projection.reference.ptTm06.x
        // The two ends of the 10 m cell the reference point is in.
        let cell = (origin / 10).rounded() * 10 - origin
        let far = try await rig.look.look(
            for: .litter, at: rig.location(.litter, east: cell - 4))
        let near = try await rig.look.look(
            for: .litter, at: rig.location(.litter, east: cell + 4))

        #expect(rig.areaSearches == 1)
        let before = try #require(far.booked.first?.distance)
        let after = try #require(near.booked.first?.distance)
        #expect(abs(before - after - 8) < 0.1)
    }

    @Test("an unrelated report 20 m away is kept apart from the findings")
    func unrelatedIsNotAFinding() async throws {
        let rig = try rig(area: .init(body: Self.area([
            Self.row(1, tipo: 74, east: 20),
            // The drafted type itself: `prepare` has already dealt with those.
            Self.row(2, tipo: TipoOcorrencia.litter.id, east: 10),
        ])))
        let answer = try await rig.look.look(for: .litter, at: rig.location(.litter))

        #expect(answer.booked.isEmpty)
        #expect(answer.others.map(\.id) == [1])
    }

    @Test("a closed collection request is no warning")
    func closedIsDropped() async throws {
        let rig = try rig(area: .init(body: Self.area([
            Self.row(1, tipo: 256, east: 8, est: "Concluído", estId: "XX")
        ])))
        let answer = try await rig.look.look(for: .litter, at: rig.location(.litter))
        #expect(answer.booked.isEmpty && answer.isComplete)
    }

    @Test("the model's list keeps the likely ones, whatever else is nearby")
    func judgeListIsNotCrowdedOut() async throws {
        let same = (100..<110).map { Self.row($0, tipo: 256, east: Double($0 - 60)) }
        let lamps = (1..<13).map { Self.row($0, tipo: 74, east: Double($0)) }
        let rig = try rig(area: .init(body: Self.area(lamps + same)))
        let answer = try await rig.look.look(for: .litter, at: rig.location(.litter))

        let list = answer.booked.judgeCandidates(alongside: answer.others, limit: 8)
        #expect(list.map(\.id) == Array(100..<108) + Array(1..<9))
        // One that is in both lists is read once.
        #expect(answer.booked.judgeCandidates(alongside: answer.booked, limit: 8).count == 8)
    }

    // MARK: When the area search is no use

    private nonisolated static let expired = Data(
        #"{"gap":{"invalidSession":true,"operationSucceeded":false}}"#.utf8)

    @Test(
        "an answer that may not be whole is not believed",
        arguments: [
            MockURLProtocol.Stub(status: 503, body: Data("{}".utf8)),
            .init(body: expired),
            .init(body: Data("{}".utf8)),
            .init(body: Data(#"{"data":{}}"#.utf8)),
            .init(body: Data(#"{"data":{"ocos":[{"id":1,"tipoId":256}]}}"#.utf8)),
            .init(body: area([row(1, tipo: 0, east: 5)])),
            .init(body: area((0..<451).map { row($0, tipo: 74, east: 5) })),
        ])
    func fallsBack(stub: MockURLProtocol.Stub) async throws {
        let rig = try rig(
            area: stub,
            perType: [
                256: "geo-attributes-monstros", 257: "geo-attributes-empty",
                258: "geo-attributes-empty", 259: "geo-attributes-empty",
            ])
        let answer = try await rig.look.look(for: .litter, at: rig.location(.litter))

        #expect(answer.booked.count == 1, "the collection 8 m away, not the closed one")
        #expect(answer.isComplete)
        #expect(answer.others.isEmpty)
        #expect(rig.perType == [256, 257, 258, 259])
    }

    @Test("450 rows are still a whole answer")
    func longestWholeAnswer() async throws {
        let rig = try rig(
            area: .init(body: Self.area((0..<450).map { Self.row($0, tipo: 74, east: 5) })))
        let answer = try await rig.look.look(for: .litter, at: rig.location(.litter))
        #expect(answer.others.count == 450)
    }

    @Test("when both routes fail, the answer says so")
    func bothFail() async throws {
        let rig = try rig(
            area: .init(status: 503, body: Data("{}".utf8)),
            perType: [257: "geo-attributes-empty"])
        let answer = try await rig.look.look(for: .litter, at: rig.location(.litter))

        #expect(answer.booked.isEmpty)
        #expect(!answer.isComplete)
        #expect(answer.unanswered == [256, 258, 259])
    }

    /// Dragging the pin resolves again each time it rests.
    @Test("a refused sign-in is not repeated until somebody asks again")
    func refusedOnce() async throws {
        let rig = try rig(area: .init(body: Self.area([])), login: 500)
        for east in [0.0, 40, 80] {
            _ = try await rig.look.look(
                for: .litter, at: rig.location(.litter, east: east))
        }
        #expect(rig.logins == 1)

        rig.look.tryAreaSearchAgain()
        _ = try await rig.look.look(
            for: .litter, at: rig.location(.litter, east: 120))
        #expect(rig.logins == 2)
    }

    @Test("a slow area search does not hold the warning up")
    func slowSearch() async throws {
        let rig = try rig(
            area: .init(body: Self.area([])), delay: 2, patience: .milliseconds(100))
        let answer = try await rig.look.look(for: .litter, at: rig.location(.litter))
        #expect(rig.perType == [256, 257, 258, 259] && answer.isComplete)
    }

    @Test("a pin that moved on is neither a failure nor an answer")
    func cancelled() async throws {
        let rig = try rig(area: .init(body: Self.area([])), delay: 0.3)
        let location = try await rig.location(.litter)
        let task = Task { [look = rig.look] in
            try await look.look(for: .litter, at: location)
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(rig.perType.isEmpty, "no request was spent on the old pin")

        let answer = try await rig.look.look(for: .litter, at: location)
        #expect(answer.isComplete)
        #expect(rig.areaSearches >= 1 && rig.perType.isEmpty, "the area search is still trusted")
    }

    /// The same-type check and the address do not depend on any of this.
    @Test("preparing a report uses neither the area search nor its token")
    func prepareStandsAlone() async throws {
        let rig = try rig(area: .init(status: 503, body: Data("{}".utf8)), login: 500)
        _ = try await rig.location(.litter)
        #expect(rig.mock.requests.count == 1)
        #expect(rig.logins == 0 && rig.areaSearches == 0)
    }
}
