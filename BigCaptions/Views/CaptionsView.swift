import SwiftUI

/// Main view displaying real-time captions
struct CaptionsView: View {
    
    @StateObject private var viewModel = CaptionsViewModel()
    @Environment(\.scenePhase) private var scenePhase

    /// Set once listening has been down for a moment while an old caption is
    /// still up, so nobody waits on words that aren't coming.
    @State private var showPausedNotice = false

    /// Captions can be private, so hide them whenever the app is not in front:
    /// in the app switcher, and in the picture iOS keeps of the app. A Mac has
    /// neither, and there the window should stay readable beside other apps.
    private var hidesCaptions: Bool {
        scenePhase != .active && !ProcessInfo.processInfo.isiOSAppOnMac
    }
    
    /// Dynamic font size based on device
    private var captionFontSize: CGFloat {
        // iPad gets much larger text to fill its screen; long captions still
        // shrink to fit. iPhone is smaller but still very readable.
        UIDevice.current.userInterfaceIdiom == .pad ? 88 : 48
    }

    private let lineSpacing: CGFloat = 12

    var body: some View {
        ZStack {
            // Black background
            Color.black.ignoresSafeArea()

            if viewModel.showPermissionDenied {
                PermissionDeniedView()
            } else {
                captionContent
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        if showPausedNotice && !viewModel.captionText.isEmpty {
                            pausedNotice
                        }
                    }
            }
        }
        .overlay {
            if hidesCaptions {
                Color.black.ignoresSafeArea()
            }
        }
        .task {
            await viewModel.onAppear()
        }
        .onDisappear {
            viewModel.onDisappear()
        }
        .onChange(of: scenePhase) { _, phase in
            // The system takes the microphone away in the background, so release
            // it cleanly there and start again when the app comes back.
            switch phase {
            case .active:
                Task { await viewModel.startListening() }
            case .background:
                viewModel.onDisappear()
            default:
                break
            }
        }
        .task(id: viewModel.isListening) {
            showPausedNotice = false
            guard !viewModel.isListening else { return }
            // Brief restarts, such as plugging in headphones, need no notice.
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            showPausedNotice = true
        }
        .persistentSystemOverlays(.hidden)
    }
    
    // MARK: - Caption Content
    
    /// Fills the screen. No scrolling: each turn starts at the top, and a long
    /// utterance shrinks to fit. Once it no longer fits even at the smallest
    /// size, the oldest lines slide off the top so the newest words stay visible.
    private var captionContent: some View {
        ViewThatFits(in: .vertical) {
            captionText(scale: 1.0)
            captionText(scale: 0.85)
            captionText(scale: 0.7)
            captionText(scale: 0.55)
            captionText(scale: minimumScale)

            Color.clear
                .overlay(alignment: .bottomLeading) {
                    captionText(scale: minimumScale)
                }
                .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 24)
        .padding(.vertical, 24)
    }

    private let minimumScale: CGFloat = 0.4

    /// The caption at one fixed size, as tall as its text needs.
    private func captionText(scale: CGFloat) -> some View {
        Text(viewModel.captionText.isEmpty ? waitingText : viewModel.captionText)
            .font(.system(size: captionFontSize * scale, weight: .bold))
            .foregroundColor(viewModel.captionText.isEmpty ? .white.opacity(0.7) : .white)
            .multilineTextAlignment(.leading)
            .lineSpacing(lineSpacing * scale)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
    
    private var pausedNotice: some View {
        Label(viewModel.errorMessage ?? "Captions paused. Restarting...", systemImage: "mic.slash.fill")
            .font(.system(size: captionFontSize * 0.5, weight: .bold))
            .foregroundColor(.black)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .background(Color.orange)
    }

    private var waitingText: String {
        if viewModel.isListening {
            return "Listening..."
        } else if viewModel.isPreparingModel {
            // First launch downloads the on-device speech model.
            return "Preparing language model..."
        } else if let errorMessage = viewModel.errorMessage {
            return errorMessage
        } else {
            return "Starting..."
        }
    }
}

#Preview {
    CaptionsView()
}

