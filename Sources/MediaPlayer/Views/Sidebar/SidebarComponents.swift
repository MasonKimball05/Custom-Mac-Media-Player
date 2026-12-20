import SwiftUI

// What the sidebar's three tabs are built from, so they look like one thing.

/// The tab switcher: icons, with the current tab opened up to show its name.
struct SidebarTabBar: View {
    @Binding var selection: SidebarContainerView.Tab
    @Namespace private var namespace

    var body: some View {
        HStack(spacing: 4) {
            ForEach(SidebarContainerView.Tab.allCases, id: \.self) { tab in
                let isSelected = tab == selection
                Button {
                    withAnimation(.snappy(duration: 0.25)) { selection = tab }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.systemImage).font(.system(size: 13, weight: .medium))
                        if isSelected {
                            Text(tab.title).font(.system(size: 12, weight: .semibold)).lineLimit(1).fixedSize()
                        }
                    }
                    .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .frame(maxWidth: isSelected ? .infinity : 44)
                    .frame(height: 28)
                    .background {
                        if isSelected {
                            Capsule().fill(Color.primary.opacity(0.13)).matchedGeometryEffect(id: "tab", in: namespace)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(tab.title)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Color.primary.opacity(0.06), in: Capsule())
    }
}

struct SidebarSearchField: View {
    let prompt: String
    @Binding var text: String
    var focus: FocusState<Bool>.Binding?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            field.textFieldStyle(.plain).font(.system(size: 12.5))
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(Color.primary.opacity(0.07), in: Capsule())
    }

    @ViewBuilder
    private var field: some View {
        if let focus {
            TextField(prompt, text: $text).focused(focus)
        } else {
            TextField(prompt, text: $text)
        }
    }
}

/// A round icon button for the headers.
struct SidebarIconButton: View {
    let systemImage: String
    let help: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isHovering ? .primary : .secondary)
                .frame(width: 26, height: 26)
                .background(Color.primary.opacity(isHovering ? 0.14 : 0.07), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// One video or song: its picture, title, and where you are in it.
struct SidebarMediaRow: View {
    let title: String
    let detail: String?
    let isVideo: Bool
    var duration: Double?
    /// 0...1 of it watched, for the bar along the bottom of the picture.
    var watched: Double?
    var isCurrent = false
    var isPlaying = false
    /// Set for the current item, whose bar moves as it plays.
    var clock: PlaybackClock?
    let image: Image?

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            picture
            VStack(alignment: .leading, spacing: 3) {
                Text(Self.displayTitle(title))
                    .font(.system(size: 12.5, weight: isCurrent ? .semibold : .medium))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let detail {
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(isCurrent ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .help(title)
    }

    private var picture: some View {
        ZStack {
            if let image {
                image.resizable().aspectRatio(contentMode: .fill)
            } else {
                LinearGradient(colors: [.primary.opacity(0.14), .primary.opacity(0.05)], startPoint: .topLeading, endPoint: .bottomTrailing)
                if !isPlaying {
                    Image(systemName: isVideo ? "film" : "music.note").font(.system(size: 15)).foregroundStyle(.secondary)
                }
            }
            if isPlaying {
                Color.black.opacity(0.45)
                EqualizerGlyph()
            }
        }
        .frame(width: 72, height: 41)
        .overlay(alignment: .bottomTrailing) {
            if let duration, duration > 0, !isPlaying {
                Text(TimeFormatter.string(from: duration))
                    .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1.5)
                    .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 3))
                    .padding(4)
            }
        }
        .overlay(alignment: .bottom) {
            if let clock, let duration, duration > 0 {
                LiveProgress(clock: clock, duration: duration)
            } else if let watched {
                WatchedBar(fraction: watched)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(isCurrent ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.white.opacity(0.08)), lineWidth: isCurrent ? 2 : 1)
        }
    }

    /// Without the video ID yt-dlp puts at the end of a download's name.
    static func displayTitle(_ title: String) -> String {
        let trimmed = title.replacing(#/\s*\[[A-Za-z0-9_-]{11}\](?=$| \d+$)/#, with: "")
        return trimmed.isEmpty ? title : trimmed
    }

    /// Redraws on every tick of the clock, so it's as small as it can be.
    private struct LiveProgress: View {
        @ObservedObject var clock: PlaybackClock
        let duration: Double
        var body: some View { WatchedBar(fraction: clock.currentTime / duration) }
    }

    private struct WatchedBar: View {
        let fraction: Double
        var body: some View {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Color.black.opacity(0.5)
                    Color.accentColor.frame(width: geometry.size.width * min(1, max(0, fraction)))
                }
            }
            .frame(height: 3)
        }
    }
}

/// Tiny animated bars, the classic "now playing" indicator.
struct EqualizerGlyph: View {
    @State private var animate = false

    var body: some View {
        HStack(alignment: .bottom, spacing: 2.5) {
            ForEach(0..<3) { i in
                Capsule()
                    .fill(.white)
                    .frame(width: 3, height: animate ? CGFloat.random(in: 6...16) : 5)
                    .animation(
                        .easeInOut(duration: 0.4)
                        .repeatForever(autoreverses: true)
                        .delay(Double(i) * 0.12),
                        value: animate
                    )
            }
        }
        .frame(height: 16)
        .onAppear { animate = true }
    }
}

/// For when a tab has nothing to list.
struct SidebarPlaceholder<Actions: View>: View {
    let systemImage: String
    let message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 54, height: 54)
                .background(Color.primary.opacity(0.07), in: Circle())
            Text(message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            actions
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A soft wash of the current video's colors behind the top of the sidebar.
struct SidebarGlow: View {
    let image: CGImage?

    var body: some View {
        ZStack(alignment: .top) {
            if let image {
                // The size is fixed before blurring, so this never affects the layout.
                Color.clear
                    .frame(height: 290)
                    .overlay { Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill) }
                    .clipped()
                    .blur(radius: 50, opaque: true)
                    .saturation(1.5)
                    .mask(LinearGradient(colors: [.black.opacity(0.5), .clear], startPoint: .top, endPoint: .bottom))
                    .id(ObjectIdentifier(image))
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
