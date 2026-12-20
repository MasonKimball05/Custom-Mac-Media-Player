import SwiftUI

/// Asked once subtitles have been added to the current video: put them in the video file
/// itself, have Media Player remember them, or neither.
struct KeepSubtitlesView: View {
    let subtitles: PlayerViewModel.NewSubtitles
    @ObservedObject var viewModel: PlayerViewModel
    @Environment(\.dismiss) private var dismiss

    private enum Phase: Equatable {
        case asking, working(Double), done
        case failed(String)
    }
    @State private var phase = Phase.asking
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(phase == .done ? "Subtitles Added to the Video" : "Keep These Subtitles?").font(.headline)

            switch phase {
            case .asking:
                Text([subtitles.note, "Not sure they line up yet? Choose Just This Time, and add them later from the Subtitles menu."]
                    .compactMap(\.self).joined(separator: " "))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                choice("Add to the Video File", systemImage: "film.stack",
                       detail: obstacle ?? "They become part of the file and work in any player. The picture and sound aren\u{2019}t changed.",
                       isEnabled: obstacle == nil, action: embed)
                choice("Keep in Media Player", systemImage: "tray.and.arrow.down",
                       detail: "They load whenever you play this video here. The file isn\u{2019}t changed.") {
                    finish { try viewModel.keepSubtitles(subtitles) }
                }
                choice("Just This Time", systemImage: "clock", detail: "Gone once you play something else.") {
                    finish { viewModel.forgetSubtitles(subtitles) }
                }
            case .working(let fraction):
                ProgressView(value: fraction) { Text("Making the new version\u{2026}").font(.callout) }
                HStack {
                    Spacer()
                    Button("Cancel") { task?.cancel() }.keyboardShortcut(.cancelAction)
                }
            case .done:
                Text("They\u{2019}ll be there next time you open it. The CC button turns them on and off.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            case .failed(let message):
                Text(message).font(.callout).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Back") { phase = .asking }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 420)
        .interactiveDismissDisabled()
    }

    private var obstacle: String? { SubtitleEmbedder.obstacle(for: subtitles.item.url) }

    private func choice(_ title: String, systemImage: String, detail: String, isEnabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: systemImage).font(.system(size: 18)).frame(width: 26).foregroundStyle(isEnabled ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.medium)
                    Text(detail).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }

    private func finish(_ action: () throws -> Void) {
        do {
            try action()
            dismiss()
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private func embed() {
        phase = .working(0)
        task = Task {
            do {
                try await SubtitleEmbedder.embed(subtitles.file, into: subtitles.item.url, language: subtitles.language) { fraction in
                    Task { @MainActor in if case .working = phase { phase = .working(fraction) } }
                }
                viewModel.didEmbedSubtitles(subtitles)
                phase = .done
            } catch is CancellationError {
                phase = .asking
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }
}
