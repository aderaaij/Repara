import Foundation
import Observation
import ReparaCore
import UIKit

/// One photograph, in the two forms this app needs it in.
///
/// Both are produced once, when the photo is taken or picked. They are lossy
/// work that should not happen twice, and holding these means nothing after
/// capture has to keep the full-resolution original alive.
struct ReportPhoto: Identifiable, Equatable, Sendable {
    let id = UUID()
    /// Scaled, and inside `Photo.maxBytes`. This is what the council gets.
    let council: Data
    /// Downscaled further, for a model provider. Only the first photograph's
    /// copy is ever sent — see `AppModel.makeDraft`.
    let forModel: Data
}

/// The state behind the Capture → Draft → Resolve → Review → Submit flow.
///
/// The one rule this whole app is built around: **nothing submits without
/// passing through a Review screen the user has seen.** That is enforced two
/// ways here — `ReviewConfirmation` from `ReparaCore` can only be made from a
/// prepared report and is invalidated by any subsequent edit, and `submitMode`
/// defaults to `.dryRun` so a forgotten toggle never files anything.
@MainActor
@Observable
final class AppModel {

    // MARK: Dependencies

    let client: PortalClient
    let location = LocationProvider()
    let auth: Auth
    let submitter: Submitter
    /// Read-only browsing of what has already been reported. Held here for its
    /// lifetime — leaving the screen and coming back must not re-buy the answer —
    /// but it is nothing to do with the report being built below.
    let browse: NearbyBrowser
    /// The app API's token, which the web `JSESSIONID` does not satisfy.
    ///
    /// Deliberately **not** part of the sign-in gate: `auth` alone decides
    /// whether somebody is signed in, and this is acquired on first use of the
    /// screen that needs it. Browsing and the look across types read it, and an
    /// outage there may not stop somebody filing a report.
    let appSession: AppSession
    private let crossTypes: CrossTypeLook
    private let drafter = Drafter()

    /// - Parameter session: Injected only by `ScreenshotMode`, which serves the
    ///   portal's endpoints from synthetic fixtures so the screenshots can be
    ///   regenerated without a network or an account. `nil` everywhere else, and
    ///   `PortalClient` builds its own configured session — this parameter adds
    ///   no path that behaves differently in a shipping build.
    init(session: URLSession? = nil) {
        let client = PortalClient(session: session)
        self.client = client
        self.auth = Auth(client: client)
        self.submitter = Submitter(client: client)
        let appSession = AppSession(client: client)
        self.appSession = appSession
        self.browse = NearbyBrowser(client: client, session: appSession)
        self.crossTypes = CrossTypeLook(client: client, session: appSession)
    }

    // MARK: Flow

    enum Stage: Equatable {
        case capture
        case drafting
        case review
        case filed(SubmitResult)
        case dryRan(payload: String, bytes: Int)
    }

    var stage: Stage = .capture
    var account: Utilizador?
    var busyMessage: String?
    var error: String?

    /// Lives here rather than in `RootView` so signing out can close the sheet
    /// as the welcome screen takes over behind it.
    var showingSettings = false

    /// `account == nil` means two different things at launch — signed out, or
    /// the stored cookie has not been checked yet. Without this the welcome
    /// screen flashes in front of every returning user for as long as
    /// `/utilizador` takes to answer.
    private(set) var isRestoringSession = true

    // MARK: The report under construction

    /// The photographs on this report, in the order they were taken.
    ///
    /// Up to `Photo.maxPerReport` of them, which is the portal's own limit. The
    /// first one is special in exactly one way — it is the one the drafting
    /// model reads; see `makeDraft`. To the council they are just evidence, and
    /// all of them are sent.
    private(set) var photos: [ReportPhoto] = []

    /// Whether there is room for another. The portal's own form stops at three.
    var canAddPhoto: Bool { photos.count < Photo.maxPerReport }

    /// What the submission carries, numbered so three parts of a multipart body
    /// cannot arrive under one filename.
    private var councilPhotos: [Photo] {
        photos.enumerated().map { Photo(jpeg: $1.council, filename: "foto-\($0 + 1).jpg") }
    }

    var userText = ""
    var type: TipoOcorrencia?
    var descricao = ""
    var referencia = ""
    var draftNotes: String?
    var draftConfidence: Drafter.Draft.Confidence?

    /// Where the pin is. Starts at the GPS fix; the user drags it onto the
    /// building frontage, which is the single biggest quality improvement this
    /// app offers over the other surfaces.
    var pin: LatLng?

    private(set) var prepared: PreparedReport?
    private(set) var isResolving = false
    private var resolveTask: Task<Void, Never>?

    // MARK: Settings

    /// **Defaults to a dry run.** Turning this off is a deliberate act, made in
    /// Settings, and the Review screen says loudly which mode it is in. A real
    /// submission dispatches a council worker and cannot be undone.
    var submitMode: SubmitMode {
        get { UserDefaults.standard.bool(forKey: "liveSubmit") ? .live : .dryRun }
        set { UserDefaults.standard.set(newValue == .live, forKey: "liveSubmit") }
    }

    /// Whether the *selected* provider has a key. Keys for the others may well
    /// be stored — switching provider must not silently keep drafting with the
    /// previous one's key.
    var hasAPIKey: Bool { ModelSettings.hasAPIKey }

    /// For the copy that tells the user which key is missing.
    var providerName: String { ModelSettings.provider.displayName }

    // MARK: Launch

    /// Run the projection self-check before anything else can happen.
    ///
    /// It needs no network and takes microseconds. If it ever fails, the app
    /// must not be used to file reports: every coordinate it produces would be
    /// suspect, and a wrong coordinate sends a worker to the wrong door.
    func start() async {
        // Whatever happens, stop showing the launch placeholder — a failed
        // projection check or a dead network must not leave the app spinning
        // with no way to read the error.
        defer { isRestoringSession = false }

        do {
            try Projection.verify()
        } catch {
            self.error = String(describing: error)
            return
        }
        location.start()
        await signInIfPossible()
    }

    func signInIfPossible() async {
        guard await auth.hasStoredCredentials else { return }
        do {
            account = try await auth.ensureSignedIn()
        } catch {
            self.error = describe(error)
        }
    }

    func signIn(username: String, password: String) async {
        busyMessage = "Signing in…"
        defer { busyMessage = nil }
        do {
            account = try await auth.logIn(Credentials(username: username, password: password))
            error = nil
        } catch {
            self.error = describe(error)
        }
    }

    func signOut() async {
        try? await auth.signOut()
        account = nil
        // The welcome screen replaces everything behind this sheet, so leaving
        // it open would sit a Settings form on top of the sign-up gate — and
        // leaving the flag set would spring it open again on the next sign-in.
        showingSettings = false
        // Someone else's neighbourhood should not still be in memory behind the
        // welcome screen — neither what was browsed nor what was looked up on
        // their behalf while filing.
        browse.reset()
        crossTypes.reset()
        await appSession.invalidate()
        startOver()
    }

    // MARK: Capture → Draft

    func accept(image: UIImage) async {
        await accept(images: [image])
    }

    /// Take on as many of these as there is room for.
    ///
    /// Anything past `Photo.maxPerReport` is dropped rather than refused: the
    /// library picker is already limited to the remaining slots, so a longer
    /// list means something upstream miscounted, and losing the surplus beats
    /// putting an error in front of somebody who has just chosen three photos.
    func accept(images: [UIImage]) async {
        let room = Photo.maxPerReport - photos.count
        guard room > 0, !images.isEmpty else { return }

        // Encoding three large JPEGs takes long enough to drop frames, and this
        // is a main-actor type — so the work happens off it and only the bytes
        // come back.
        let encoded = await Self.encode(Array(images.prefix(room)))
        photos.append(contentsOf: encoded)

        // Taking a photo re-reads the GPS fix, which may well have improved
        // since launch — but **only on the Capture screen**. Adding evidence on
        // Review must never move a pin somebody has dragged onto a building
        // frontage, and that is exactly what a photo count of zero looks like
        // there after removing the last one.
        if stage == .capture { pin = location.coordinate }
        reattachPhotos()
    }

    func removePhoto(_ id: ReportPhoto.ID) {
        photos.removeAll { $0.id == id }
        reattachPhotos()
    }

    /// Throw all of them away and go back to an empty frame.
    ///
    /// This is the Capture screen's × — "that shot is no good, let me start
    /// again" — and it is deliberately all-or-nothing there. Picking one
    /// photograph out of three is a Review screen job, on the screen where they
    /// are all visible.
    func discardPhotos() {
        photos = []
        reattachPhotos()
    }

    /// Scaling and JPEG encoding, off the main actor.
    ///
    /// `nonisolated` and `static` on purpose: it touches no state, so nothing
    /// here can be racing the screen that is waiting for it.
    private nonisolated static func encode(_ images: [UIImage]) async -> [ReportPhoto] {
        await Task.detached(priority: .userInitiated) {
            images.compactMap { image in
                guard let council = PhotoScaler.forCouncil(image),
                    let forModel = PhotoScaler.forModel(image)
                else { return nil }
                return ReportPhoto(council: council, forModel: forModel)
            }
        }.value
    }

    /// Put the current photographs on the prepared report.
    ///
    /// This re-makes `PreparedReport` rather than re-preparing it: the pin has
    /// not moved, so the address is still resolved and no municipal request is
    /// spent. The new report gets a **new id**, so a `ReviewConfirmation` bound
    /// to the previous one no longer matches — changing the evidence changes
    /// what is being filed, and it is governed by the same rule as a pin drag
    /// or a text edit.
    private func reattachPhotos() {
        guard let current = prepared else { return }
        do {
            prepared = try current.with(photos: councilPhotos)
        } catch {
            self.error = describe(error)
        }
    }

    /// One model call: photo in, `{tipo_id, descricao}` out — both editable on
    /// the Review screen afterwards.
    ///
    /// **The first photograph is the one that goes**, not all of them. It is the
    /// one somebody framed the problem with; the others are extra angles for a
    /// council worker, and paying three times the image tokens on the strongest
    /// model the provider offers would buy very little on top of it. The others
    /// are never sent to a model provider at all.
    func makeDraft() async {
        guard let photoForModel = photos.first?.forModel else { return }
        stage = .drafting
        error = nil
        do {
            // No address and no nearby reports to pass: both are resolved from
            // the occurrence type, and the type is what this call produces.
            // Duplicates are judged after `resolve`, in `judgeDuplicates`.
            let draft = try await drafter.draft(
                photo: photoForModel,
                userText: userText,
                address: nil,
                readerLocale: AppLanguage.selected.locale
            )
            type = draft.type
            descricao = draft.descricao
            draftNotes = draft.notesForUser
            draftConfidence = draft.confidence
        } catch {
            // A failed draft is not a dead end: the Review screen still works,
            // it just starts blank. Someone standing in the street should never
            // be blocked by the model being unavailable.
            self.error = describe(error)
        }
        stage = .review
        resolve()
    }

    /// Skip the model entirely and fill the report in by hand.
    func skipDraft() {
        stage = .review
        resolve()
    }

    // MARK: Resolve

    /// Re-resolve the address for the current pin. Debounced, because this is a
    /// municipal service and the pin moves continuously while a finger is on it.
    func resolve() {
        resolveTask?.cancel()
        guard let pin, let type else {
            prepared = nil
            return
        }
        let text = descricao.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = text.isEmpty ? "…" : text

        resolveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }

            let report: PreparedReport
            do {
                self.isResolving = true
                defer { self.isResolving = false }
                report = try await self.submitter.prepare(
                    type: type,
                    at: pin,
                    descricao: body,
                    referencia: self.referencia,
                    photos: self.councilPhotos
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self.prepared = nil
                self.error = self.describe(error)
                self.clearDuplicateJudgement()
                self.clearCollectionCheck()
                return
            }

            guard !Task.isCancelled else { return }
            self.prepared = report
            self.error = nil

            // Both of these run *after* `isResolving` has dropped. Neither may
            // hold up the Submit button: somebody standing in the street can
            // file while the app is still looking things up, and a check that
            // gates submission is a check that will one day strand them.
            await self.lookAcrossTypes(for: report)
            guard !Task.isCancelled else { return }
            self.judgeDuplicates(for: report)
        }
    }

    // MARK: Already booked for collection

    /// Open collection requests found near this pin, under a **different** type.
    ///
    /// `getGeoAttributes` scopes `nearBy` to the one type asked for, so
    /// `prepare` never sees these. Somebody books a bulky-waste collection and
    /// puts the mattress out; a passer-by sees an abandoned mattress and files
    /// fly-tipping. Two type ids, one mattress, and the second report sends a
    /// worker to a job that is already on somebody's list.
    private(set) var bookedCollections: [NearByOccurrence] = []

    /// Open reports of every other type within 50 m, for the model to read.
    /// Always empty for a type without collection requests.
    ///
    /// Never shown as they are: being close is no reason to think two problems
    /// are the same one. One reaches the screen only when the model flags it.
    private var otherTypesNearby: [NearByOccurrence] = []

    /// True when at least one of the collection lookups did not answer.
    ///
    /// Silence has to mean "nothing is booked", and it only does if the question
    /// was actually asked. Without this an empty result after a failed request
    /// reads as an all-clear.
    private(set) var collectionCheckFailed = false
    private(set) var isCheckingCollections = false

    /// The one thing in this app that spends requests on the user's behalf
    /// without being asked: one area search per place, and only for the types
    /// that have collection requests. See `CrossTypeLook`.
    ///
    /// Only `.collectedByRequest` types warn on their type alone. Those are the
    /// reports that mean *this is already handled, filing wastes a trip* — the
    /// case where the person most in need of the warning is the one who would
    /// never think to go looking for it. The rest of the answer goes to
    /// `judgeDuplicates`, unless there is no text yet to compare it with.
    ///
    /// Only the collection lookup has a card for "could not check". When the
    /// other types could not be read the screen claims nothing about them: its
    /// clear card speaks of "this type", which `prepare` did check.
    private func lookAcrossTypes(for report: PreparedReport) async {
        let warnsAboutCollections = !Taxonomy.bundled
            .related(to: report.type, matching: .collectedByRequest).isEmpty
        let hasText = !descricao.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        isCheckingCollections = warnsAboutCollections
        defer { isCheckingCollections = false }

        do {
            let answer = try await crossTypes.look(for: report.type, at: report.location)
            guard !Task.isCancelled else { return }
            bookedCollections = answer.booked
            otherTypesNearby = hasText ? answer.others : []
            collectionCheckFailed = !answer.isComplete
        } catch {
            // Cancelled, or a projection failure. Failed lookups are in the answer.
            guard !Task.isCancelled else { return }
            clearCollectionCheck()
            collectionCheckFailed = warnsAboutCollections
        }
    }

    private func clearCollectionCheck() {
        bookedCollections = []
        otherTypesNearby = []
        collectionCheckFailed = false
    }

    // MARK: Duplicate judgement

    /// Nearby reports the model thinks describe the same problem, and why.
    ///
    /// Separate from `PreparedReport.possibleDuplicates`, which is the
    /// deterministic check: same type id, within 50 m, still open. This one reads
    /// the descriptions, so it can also see a problem filed under another type —
    /// but only for the types `lookAcrossTypes` looks for.
    private(set) var flaggedDuplicates: [NearByOccurrence] = []
    private(set) var duplicateNote: String?

    private var judgeTask: Task<Void, Never>?
    private var lastJudgedKey: String?

    /// The second model call, made only when there is something to compare
    /// against.
    ///
    /// It adds no load on the municipal service — `prepare` fetched the
    /// same-type reports and `lookAcrossTypes` has already fetched the rest —
    /// but it is a paid call, and `resolve` runs every time the pin moves. Hence
    /// the key: dragging the pin around the same few reports re-uses the verdict
    /// instead of re-buying it.
    ///
    /// It runs **after** the cross-type look, on the union of both: before that
    /// look the list holds one type, and the same problem gets filed under
    /// different ones. For a type without collection requests it still holds one.
    private func judgeDuplicates(for report: PreparedReport) {
        // Same type and booked collections share eight places, nearest first: a
        // collection request 8 m away earns its slot ahead of a litter report at
        // 90. The other types, where they were fetched, get eight of their own,
        // so that neither group can push the other out.
        //
        // `duplicateCandidates` also drops the resolved ones, which matters
        // most here: the deterministic layers dropped them already, so a closed
        // report reaching this list was the only way one could still surface
        // under "possibly already reported" — a warning against filing, made
        // about a report the council has already closed.
        let nearBy = (report.location.nearBy + bookedCollections)
            .judgeCandidates(alongside: otherTypesNearby, limit: 8)
        let includesOtherTypes = !otherTypesNearby.isEmpty

        guard hasAPIKey, !nearBy.isEmpty else {
            clearDuplicateJudgement()
            return
        }

        let key = "\(report.type.id)|\(descricao)|\(nearBy.map(\.id).sorted())"
        guard key != lastJudgedKey else { return }
        lastJudgedKey = key

        judgeTask?.cancel()
        judgeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            do {
                let verdict = try await self.drafter.judgeDuplicates(
                    descricao: self.descricao,
                    type: report.type,
                    address: report.location.address,
                    nearBy: nearBy,
                    includesOtherTypes: includesOtherTypes,
                    readerLocale: AppLanguage.selected.locale
                )
                guard !Task.isCancelled else { return }
                self.flaggedDuplicates = verdict.matches.compactMap { position in
                    nearBy.indices.contains(position - 1) ? nearBy[position - 1] : nil
                }
                self.duplicateNote = self.flaggedDuplicates.isEmpty ? nil : verdict.reason
            } catch {
                // A failed duplicate check is not a reason to block anything.
                // The deterministic 50 m check still ran, the nearby reports
                // are on the Review screen either way, and the person standing
                // in the street can still file.
                guard !Task.isCancelled else { return }
                self.lastJudgedKey = nil
                self.flaggedDuplicates = []
                self.duplicateNote = nil
            }
        }
    }

    private func clearDuplicateJudgement() {
        judgeTask?.cancel()
        lastJudgedKey = nil
        flaggedDuplicates = []
        duplicateNote = nil
    }

    // MARK: What Review has to say

    /// The reports Review offers as "possibly this same problem": the
    /// deterministic same-type list, plus anything the judge flagged, minus
    /// anything already shown as a booked collection.
    ///
    /// A booked collection says something stronger than "possibly already
    /// reported" and has its own card above; listing it twice reads as two
    /// separate problems.
    var surfacedDuplicates: [NearByOccurrence] {
        let geometric = prepared?.possibleDuplicates ?? []
        let flagged = flaggedDuplicates.filter { candidate in
            !geometric.contains { $0.id == candidate.id }
                && !bookedCollections.contains { $0.id == candidate.id }
        }
        return geometric + flagged
    }

    /// Reports the user has said are not the problem they are filing.
    ///
    /// Answering is the whole point of the Decide tier — an acknowledged
    /// warning teaches nobody anything, whereas "no, mine is new" is a fact the
    /// screen can then stop asking about. Kept as ids rather than a flag so
    /// dragging the pin onto a *different* report asks again: the answer was
    /// about those reports, not about this session.
    private(set) var answeredDuplicateIDs: Set<Int> = []

    /// Booked collections the user has said are a different problem from theirs.
    private(set) var dismissedBookedIDs: Set<Int> = []

    var openBookedCollections: [NearByOccurrence] {
        bookedCollections.filter { !dismissedBookedIDs.contains($0.id) }
    }

    /// How close a booked collection has to be before "already booked **here**"
    /// is a claim rather than a guess.
    ///
    /// The check that finds these has no distance test of its own — it takes
    /// everything within `Submitter.duplicateRadiusMetres`. That is the right
    /// radius for *looking*, and much too wide for the conclusion: a collection
    /// booked across the road and fifty metres down the street is a different
    /// pile of rubbish, and a filled red card saying "don't file this" over it is
    /// simply wrong.
    ///
    /// 25 m is roughly a building frontage either side of the pin. The scenario
    /// this warning exists for — somebody booked a bulky-waste collection, put
    /// the mattress out, and a passer-by is about to file fly-tipping on top of
    /// it — happens *at the same spot*, because the mattress is on the pavement
    /// where it will be collected. Beyond that the two are probably not the
    /// same thing, and the screen should ask rather than tell.
    static let bookedStopRadiusMetres = 25.0

    /// True when the nearest booked collection is close enough for the Stop
    /// tier. Further out the same finding is worth a Decide card — same facts,
    /// a question instead of a verdict.
    ///
    /// A `NaN` distance reads as *not* certain: an unmeasurable separation is
    /// not evidence that two things are the same.
    var bookedCollectionIsAtThisSpot: Bool {
        guard let nearest = openBookedCollections.first?.distance, nearest.isFinite else {
            return false
        }
        return nearest <= Self.bookedStopRadiusMetres
    }

    var duplicatesNeedAnswer: Bool {
        !surfacedDuplicates.isEmpty
            && !surfacedDuplicates.allSatisfy { answeredDuplicateIDs.contains($0.id) }
    }

    /// How many questions Review is still holding open.
    ///
    /// Counted and stated on the submit bar, **never a gate**. Somebody
    /// standing in the street can file while the app is still looking things
    /// up; a check that blocks submission is a check that will one day strand
    /// them in the rain with a dead network. Saying "2 checks outstanding" out
    /// loud is the honest version — it neither hides the doubt nor pretends to
    /// authority it does not have.
    var outstandingChecks: Int {
        var count = 0
        if !openBookedCollections.isEmpty { count += 1 }
        if duplicatesNeedAnswer { count += 1 }
        if isCheckingCollections { count += 1 }
        if collectionCheckFailed { count += 1 }
        return count
    }

    func answerDuplicatesAsNew() {
        answeredDuplicateIDs.formUnion(surfacedDuplicates.map(\.id))
    }

    func dismissBookedWarning() {
        dismissedBookedIDs.formUnion(bookedCollections.map(\.id))
    }

    /// Ask again after a lookup that did not answer.
    ///
    /// Only complete answers are cached, so a failed check has nothing stale
    /// behind it — this is a real second attempt, not a re-read.
    func retryCollectionCheck() async {
        guard let prepared else { return }
        crossTypes.tryAreaSearchAgain()
        await lookAcrossTypes(for: prepared)
        guard self.prepared?.id == prepared.id else { return }
        judgeDuplicates(for: prepared)
    }

    // MARK: Submit — the irreversible bit

    /// Called only from the Review screen's confirm action.
    ///
    /// The `ReviewConfirmation` is bound to this exact prepared report: if the
    /// user has since dragged the pin or edited the text, `prepare` ran again,
    /// the id changed, and `ReparaCore` refuses the submission rather than
    /// filing something the user did not read.
    func submitReviewedReport() async {
        guard let report = prepared else { return }
        busyMessage = submitMode == .live ? "Filing…" : "Building the payload…"
        defer { busyMessage = nil }

        do {
            let outcome = try await submitter.submit(
                report,
                confirmation: ReviewConfirmation(userConfirmed: report),
                mode: submitMode
            )
            switch outcome {
            case let .filed(result):
                stage = .filed(result)
            case let .dryRun(payload, _, multipartBytes):
                stage = .dryRan(payload: payload, bytes: multipartBytes)
            }
            error = nil
        } catch {
            self.error = describe(error)
        }
    }

    // MARK: Reset

    func startOver() {
        resolveTask?.cancel()
        crossTypes.tryAreaSearchAgain()
        clearDuplicateJudgement()
        clearCollectionCheck()
        answeredDuplicateIDs = []
        dismissedBookedIDs = []
        photos = []
        userText = ""
        type = nil
        descricao = ""
        referencia = ""
        draftNotes = nil
        draftConfidence = nil
        prepared = nil
        pin = location.coordinate
        error = nil
        stage = .capture
    }

    // MARK: Errors

    /// The message a person reads, in the language the app is in.
    ///
    /// Each type decides for itself which of its cases are worth translating and
    /// which are diagnostics — see `PortalError.message(in:)`. `TaxonomyError`
    /// has no `message(in:)` because it cannot reach a screen: nothing in the
    /// app calls `Taxonomy.resolve`, which is the only thing that throws it.
    private func describe(_ error: any Error) -> String {
        let locale = AppLanguage.selected.locale
        switch error {
        case let error as PortalError: return error.message(in: locale)
        case let error as SubmitError: return error.message(in: locale)
        case let error as TaxonomyError: return error.description
        case let error as ProjectionError: return error.message(in: locale)
        case let error as ModelError: return error.message(in: locale)
        case let error as Drafter.DrafterError: return error.message(in: locale)
        default: return error.localizedDescription
        }
    }
}
