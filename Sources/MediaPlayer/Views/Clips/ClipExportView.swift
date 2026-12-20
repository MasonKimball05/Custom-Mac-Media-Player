import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Saves part of the current video or song as its own file: the A–B loop if one is set,
/// otherwise the next 30 seconds, adjustable either way.
struct ClipExportView: View {
    @ObservedObject var viewModel: PlayerViewModel
    @Environment(\.dismiss) private var dismiss

    @AppStorage("clipExportIsExact") private var isExact = true
    @State private var start = ""
    @State private var end = ""
    @State private var progress: Double?
    @State private var saved: URL?
    @State private var error: String?
    @State private var task: Task<Void, Never>?

    private var range: ClosedRange<Double>? {
        guard let from = Self.seconds(start), let to = Self.seconds(end), to > from,
              viewModel.duration <= 0 || from < viewModel.duration else { return nil }
        return from...(viewModel.duration > 0 ? min(to, viewModel.duration) : to)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Export Clip").font(.headline)
                Text(viewModel.currentItem?.title ?? "").font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                timeRow("Start", text: $start)
                timeRow("End", text: $end)
            }
            .disabled(progress != nil)

            Picker("Cut", selection: $isExact) {
                Text("Exact").tag(true)
                Text("Fast").tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(progress != nil)
            Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            if let progress {
                ProgressView(value: progress)
            } else if let error {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            } else if let saved {
                HStack {
                    Label("Saved \u{201C}\(saved.lastPathComponent)\u{201D}", systemImage: "checkmark.circle.fill").foregroundStyle(.green).lineLimit(1)
                    Spacer()
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                }
            }

            HStack {
                if let range {
                    Text("\(TimeFormatter.string(from: range.upperBound - range.lowerBound)) long").font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("The end has to be after the start.").font(.callout).foregroundStyle(.red)
                }
                Spacer()
                Button(progress == nil ? "Done" : "Cancel") {
                    if progress == nil { dismiss() } else { task?.cancel() }
                }
                .keyboardShortcut(.cancelAction)
                Button("Save\u{2026}", action: chooseDestination)
                    .keyboardShortcut(.defaultAction)
                    .disabled(range == nil || progress != nil)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            let from = viewModel.loopPointA ?? viewModel.currentTime
            let to = viewModel.loopPointB ?? (from + 30)
            start = Self.text(from)
            end = Self.text(viewModel.duration > 0 ? min(to, viewModel.duration) : to)
        }
        .onDisappear { task?.cancel() }
    }

    private var note: String {
        if !viewModel.isVideoTrackPresent {
            return isExact ? "Starts and ends exactly where you said. Saved as M4A." : "Copies the original audio without converting it."
        }
        return isExact
            ? "Starts and ends exactly where you said. The video is converted to MP4, which takes a moment and plays anywhere. Subtitles aren\u{2019}t included."
            : "Copies the original without converting it, so it\u{2019}s instant with no quality loss, but it can start a few seconds early. Subtitles aren\u{2019}t included."
    }

    private func timeRow(_ label: String, text: Binding<String>) -> some View {
        GridRow {
            Text(label)
            TextField(label, text: text, prompt: Text("1:23.5"))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .monospacedDigit()
                .frame(width: 110)
            Button("Use Current Position") { text.wrappedValue = Self.text(viewModel.currentTime) }
        }
    }

    // MARK: Exporting

    private func chooseDestination() {
        guard let range, let source = viewModel.playbackURL, let item = viewModel.currentItem else { return }
        let clip = Clip(source: source, range: range, isExact: isExact, hasVideo: viewModel.isVideoTrackPresent,
                        audioTrack: viewModel.availableAudioTracks().firstIndex(where: \.isSelected) ?? 0,
                        originalExtension: item.url.pathExtension)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(item.title) (\(Self.text(range.lowerBound).replacingOccurrences(of: ":", with: "."))).\(clip.fileExtension)"
        if let type = UTType(filenameExtension: clip.fileExtension) { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        (progress, error, saved) = (0, nil, nil)
        task = Task {
            defer { progress = nil }
            do {
                try await clip.export(to: destination) { fraction in
                    Task { @MainActor in if progress != nil { progress = fraction } }
                }
                saved = destination
            } catch is CancellationError {
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    // MARK: Times

    /// "83.5", "1:23.5" or "1:02:03" to seconds.
    static func seconds(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false).map { Double($0) }
        guard (1...3).contains(parts.count), !parts.contains(nil), parts.allSatisfy({ ($0 ?? -1) >= 0 }) else { return nil }
        return parts.compactMap(\.self).reduce(0) { $0 * 60 + $1 }
    }

    static func text(_ seconds: Double) -> String {
        let tenths = Int((max(0, seconds) * 10).rounded())
        let (hours, minutes) = (tenths / 36000, tenths / 600 % 60)
        let rest = String(format: "%02d.%d", tenths / 10 % 60, tenths % 10)
        return hours > 0 ? String(format: "%d:%02d:", hours, minutes) + rest : "\(minutes):" + rest
    }
}

/// One piece of a file to cut out with ffmpeg.
struct Clip {
    let source: URL
    let range: ClosedRange<Double>
    /// Re-encoded, to start on any frame. Otherwise copied, which can only start on one of
    /// the video's keyframes, usually every few seconds.
    let isExact: Bool
    let hasVideo: Bool
    /// Which of the file's audio tracks to keep when re-encoding.
    let audioTrack: Int
    let originalExtension: String

    var fileExtension: String {
        if isExact { return hasVideo ? "mp4" : "m4a" }
        return originalExtension.isEmpty ? "mkv" : originalExtension.lowercased()
    }

    /// Seeking before the input is fast (no decoding up to the start) and, when re-encoding,
    /// still exact.
    var arguments: (before: [String], after: [String]) {
        let before = ["-v", "error", "-nostdin", "-y", "-ss", String(format: "%.3f", range.lowerBound)]
        var after = ["-t", String(format: "%.3f", range.upperBound - range.lowerBound), "-progress", "pipe:1", "-nostats", "-map_chapters", "-1"]
        // No subtitles either way: a line that runs past the end would make the clip longer.
        if !isExact {
            after += ["-map", "0:v?", "-map", "0:a?", "-c", "copy", "-avoid_negative_ts", "make_zero"]
        } else {
            if hasVideo {
                after += ["-map", "0:v:0", "-c:v", "h264_videotoolbox", "-q:v", "65", "-pix_fmt", "yuv420p", "-movflags", "+faststart"]
            } else {
                after += ["-vn"]
            }
            after += ["-map", "0:a:\(audioTrack)?", "-c:a", "aac", "-b:a", "192k"]
        }
        return (before, after)
    }

    /// Written in the app's own temporary folder first, so a cancelled or failed export never
    /// leaves half a file where the user asked for one.
    func export(to destination: URL, onProgress: @escaping @Sendable (Double) -> Void) async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("Clip-\(UUID().uuidString)").appendingPathExtension(fileExtension)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let length = range.upperBound - range.lowerBound
        let (before, after) = arguments
        try await FFmpeg.run("ffmpeg", input: source, before: before, after: after + [temporary.path]) { output in
            let done = output.split(whereSeparator: \.isNewline).last { $0.hasPrefix("out_time_us=") }
            if let done, let microseconds = Double(done.dropFirst("out_time_us=".count)), length > 0 {
                onProgress(min(1, max(0, microseconds / 1_000_000 / length)))
            }
        }
        // The save panel has already asked about replacing an existing file.
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }
}
