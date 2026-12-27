import SwiftUI

/// Full-screen view explaining how to enable permissions
struct PermissionDeniedView: View {
    
    var body: some View {
        ZStack {
            // Background
            Color.black.ignoresSafeArea()
            
            VStack(spacing: 40) {
                Spacer()
                
                // Icon
                Image(systemName: "mic.slash.circle.fill")
                    .font(.system(size: 80))
                    .foregroundColor(.orange)
                
                // Title
                Text("Microphone Access Needed")
                    .font(.system(size: 32, weight: .bold))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                
                // Explanation
                VStack(spacing: 20) {
                    Text("Big Captions needs access to your microphone and speech recognition to show captions.")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundColor(.white.opacity(0.9))
                        .multilineTextAlignment(.center)
                    
                    Text("Please enable these in Settings:")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundColor(.white.opacity(0.8))
                }
                .padding(.horizontal, 30)
                
                // Steps
                VStack(alignment: .leading, spacing: 16) {
                    stepRow(number: 1, text: "Open Settings app")
                    stepRow(number: 2, text: "Tap Privacy & Security")
                    stepRow(number: 3, text: "Enable Microphone for Big Captions")
                    stepRow(number: 4, text: "Enable Speech Recognition for Big Captions")
                }
                .padding(.horizontal, 40)
                .padding(.vertical, 30)
                
                // Open Settings Button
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
                
                Spacer()
                Spacer()
            }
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

