import Foundation

/// Reads the council's status words.
///
/// One list for the whole app, so a report cannot be closed on one screen and
/// open, or missing, on another.
public enum CouncilStatus {

    private static let closedWords = ["resolvid", "conclu", "encerrad", "anulad", "cancelad"]

    /// Whether a status says the council is finished with a report.
    ///
    /// Matches on wording because the endpoints disagree on the field and the
    /// code. "Resolvido" and "Concluído" are words the portal is known to use;
    /// the other three are a guess. A word this does not know reads as open,
    /// the safer mistake: the report stays on screen, with its status verbatim.
    public static func isClosed(_ estado: String) -> Bool {
        let word = estado.folding(
            options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        return closedWords.contains { word.contains($0) }
    }
}
