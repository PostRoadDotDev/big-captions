import SwiftUI

/// Full-screen view explaining how to turn the microphone on
struct PermissionDeniedView: View {
    
    var body: some View {
        // The steps scroll on small or sideways screens. The button never does,
        // so it is always in reach.
        ScrollView {
            VStack(spacing: 32) {
                Image(systemName: "mic.slash.circle.fill")
                    .font(.system(size: 80))
                    .foregroundColor(.orange)
                
                Text("Microphone Access Needed")
                    .font(.system(size: 32, weight: .bold))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                
                Text("Big Captions needs your microphone to hear speech and show captions.")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundColor(.white.opacity(0.9))
                    .multilineTextAlignment(.center)
                
                VStack(alignment: .leading, spacing: 16) {
                    stepRow(number: 1, text: "Tap Open Settings below")
                    stepRow(number: 2, text: "Turn on Microphone")
                    stepRow(number: 3, text: "Come back to Big Captions")
                }
            }
            .padding(.horizontal, 30)
            .padding(.vertical, 40)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            openSettingsButton
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
                .background(Color.black)
        }
        .background(Color.black.ignoresSafeArea())
    }
    
    private var openSettingsButton: some View {
        Button(action: openSettings) {
            HStack(spacing: 12) {
                Image(systemName: "gear")
                    .font(.system(size: 22, weight: .semibold))
                Text("Open Settings")
                    .font(.system(size: 22, weight: .bold))
            }
            .foregroundColor(.black)
            .padding(.horizontal, 40)
            .padding(.vertical, 18)
            .background(Color.white)
            .cornerRadius(16)
        }
    }
    
    private func stepRow(number: Int, text: String) -> some View {
        HStack(spacing: 16) {
            Text("\(number)")
                .font(.system(size: 18, weight: .bold))
                .foregroundColor(.black)
                .frame(width: 32, height: 32)
                .background(Color.white)
                .clipShape(Circle())
            
            Text(text)
                .font(.system(size: 20, weight: .medium))
                .foregroundColor(.white.opacity(0.9))
        }
    }
    
    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }
}

#Preview {
    PermissionDeniedView()
}

