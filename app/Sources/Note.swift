import SwiftUI

/// A short note of the server's over the page shown, as plain text: the channel's `note`.
///
/// References: docs/DESIGN.md, section 3
struct Note: Equatable {
    /// How many characters a note holds, and how many seconds it may stay, as the contract bounds them.
    static let most = 500
    static let stays = 3...120

    let id = UUID()
    let text: String

    /// The `note` command's text and seconds, or why its args aren't the contract's.
    static func read(_ args: [String: Any]) -> Result<(text: String, seconds: Int?), ViewerError> {
        guard let text = args["text"] as? String, text.unicodeScalars.count <= most,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.words("The note's text isn't 1 to \(most) characters.", fix: nil))
        }
        guard let asked = args["seconds"] else { return .success((text, nil)) }
        guard let seconds = asked as? Int, stays.contains(seconds) else {
            return .failure(.words("The note's seconds isn't a whole number from \(stays.lowerBound) to \(stays.upperBound).",
                                   fix: nil))
        }
        return .success((text, seconds))
    }
}

/// The note, over the bottom of the page. A tap takes it away.
struct NoteView: View {
    let note: Note
    let dismiss: () -> Void

    var body: some View {
        Button(action: dismiss) {
            HStack(alignment: .top, spacing: 12) {
                Text(verbatim: note.text)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "xmark").accessibilityHidden(true)
            }
            .padding(16)
            .foregroundStyle(Color.primary)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            .shadow(radius: 6)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 640)
        .padding(16)
        .accessibilityHint("Closes the note.")
        .accessibilityIdentifier("note")
    }
}
