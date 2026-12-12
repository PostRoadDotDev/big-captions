import Foundation
import SwiftUI
import Combine

/// ViewModel that bridges SpeechRecognizer with the UI
@MainActor
final class CaptionsViewModel: ObservableObject {
    
    // MARK: - Published Properties
    
    @Published private(set) var captionText: String = ""
    @Published private(set) var isListening: Bool = false
    @Published private(set) var isPreparingModel: Bool = false
    @Published private(set) var isAuthorized: Bool = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var showPermissionDenied: Bool = false
    
    // MARK: - Dependencies
    
    private let speechRecognizer: SpeechRecognizer
    private var cancellables = Set<AnyCancellable>()
    
    // MARK: - Initialization
    
    init(speechRecognizer: SpeechRecognizer) {
        self.speechRecognizer = speechRecognizer
        setupBindings()
    }
    
    convenience init() {
        self.init(speechRecognizer: SpeechRecognizer())
    }
    
    // MARK: - Setup
    
    private func setupBindings() {
        // Bind transcript
        speechRecognizer.$transcript
            .receive(on: DispatchQueue.main)
            .assign(to: &$captionText)
        
        // Bind listening state
        speechRecognizer.$isListening
            .receive(on: DispatchQueue.main)
            .assign(to: &$isListening)
        
        // Bind on-device model download state
        speechRecognizer.$isPreparingModel
            .receive(on: DispatchQueue.main)
            .assign(to: &$isPreparingModel)
        
        // Bind start-up failures
        speechRecognizer.$errorMessage
            .receive(on: DispatchQueue.main)
            .assign(to: &$errorMessage)
        
        // Bind authorization status
        speechRecognizer.$authorizationStatus
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                switch status {
                case .authorized:
                    self?.isAuthorized = true
                    self?.showPermissionDenied = false
                case .denied, .restricted:
                    self?.isAuthorized = false
                    self?.showPermissionDenied = true
                case .notDetermined:
                    self?.isAuthorized = false
                    self?.showPermissionDenied = false
                }
            }
            .store(in: &cancellables)
    }
    
    // MARK: - Actions
    
    /// Request permissions and start listening
    func onAppear() async {
        await speechRecognizer.requestAuthorization()
        await startListening()
    }
    
    /// Start listening
    func startListening() async {
        // The recognizer owns the authorization check. Re-checking `isAuthorized`
        // here would race: it arrives via a `.receive(on: DispatchQueue.main)`
        // hop that has not run yet when `requestAuthorization()` returns.
        await speechRecognizer.startTranscribing()
    }
    
    /// Cleanup when app goes to background
    func onDisappear() {
        Task { await speechRecognizer.cleanup() }
    }
}

