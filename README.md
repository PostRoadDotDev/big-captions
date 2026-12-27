# Big Captions

Full-screen live captions for iPhone and iPad.

Open the app and it starts listening. Speech appears as large, bold white text on a black screen. There are no menus, buttons or accounts.

<p>
  <img src="AppStore/screenshots/iphone/01.png" width="200" alt="iPhone showing the caption: Grandma, did you want more mashed potatoes? We made them with extra butter, just the way you like.">
  <img src="AppStore/screenshots/ipad/02.png" width="326" alt="iPad showing the caption: Your blood pressure looks great today. Keep taking the same dose, and we'll see you again in three months.">
</p>

## How it behaves

- **Text fits the screen.** Long captions shrink to fit. If they still don't fit, the oldest lines slide off the top.
- **Each turn starts fresh.** After a 1.5 second pause, the next words replace the old ones.
- **The screen stays on** while the app is open.
- **It recovers by itself.** Captions restart after a phone call, a Siri request or a headphone change. If they stay paused, a notice says so.

Captions are in US English by default. You can [change the language](#make-it-your-own) in the code.

## Set up a dedicated device

Big Captions works well on an iPad that stays on a table or stand. Two built-in settings help keep it simple:

- **Focus** silences notifications so they don't cover the captions. Turn on Do Not Disturb, or set up your own in **Settings > Focus**.
- **Guided Access** keeps the device in one app, so a stray tap or swipe doesn't leave the captions. Turn it on in **Settings > Accessibility > Guided Access**. Then open Big Captions and triple-click the top button, or the Home button on iPads that have one.

After that, just open the app and it goes.

## Privacy

Speech is transcribed on the device with Apple's Speech framework. The app does not save audio or captions, and it has no analytics. The first launch may need an internet connection so iOS can download the speech model.

## Build it

You need:

- A Mac with Xcode 26 or later
- An iPhone or iPad running iOS or iPadOS 26 or later

Use a real device. Speech transcription may not be available in the simulator.

1. Clone the repo and open the project:

   ```bash
   git clone https://github.com/PostRoadDotDev/big-captions.git
   cd big-captions
   open BigCaptions.xcodeproj
   ```

2. Select the BigCaptions target and open **Signing & Capabilities**.
3. Choose your own team.
4. Change the bundle identifier from `com.bigcaptions.app` to something unique, such as `com.yourname.captions`.
5. Select your device and press Run.
6. Allow microphone access when asked.

There are no packages to install.

## Make it your own

Fork it and change whatever you need. These are good places to start:

| To change | Edit |
| --- | --- |
| Text size | `captionFontSize` in [CaptionsView.swift](BigCaptions/Views/CaptionsView.swift) (88 on iPad, 48 on iPhone) |
| How far long captions shrink | `minimumScale` and the scale steps in [CaptionsView.swift](BigCaptions/Views/CaptionsView.swift) |
| Colors and font weight | `captionText(scale:)` and `Color.black` in [CaptionsView.swift](BigCaptions/Views/CaptionsView.swift) |
| Language | `requestedLocale` in [SpeechRecognizer.swift](BigCaptions/Services/SpeechRecognizer.swift) |
| Pause before a new caption | `silenceGap` in [SpeechRecognizer.swift](BigCaptions/Services/SpeechRecognizer.swift) |
| App icon | `AppIcon` in [Assets.xcassets](BigCaptions/Assets.xcassets) |

The language must be one that Apple's `SpeechTranscriber` supports, or `DictationTranscriber` on older devices. The app shows a message if it isn't.

## How the code is organized

- [SpeechRecognizer.swift](BigCaptions/Services/SpeechRecognizer.swift) handles the microphone, transcription and recovery from interruptions.
- [CaptionsViewModel.swift](BigCaptions/ViewModels/CaptionsViewModel.swift) connects the recognizer to the interface.
- [CaptionsView.swift](BigCaptions/Views/CaptionsView.swift) draws the captions.
- [PermissionDeniedView.swift](BigCaptions/Views/PermissionDeniedView.swift) explains how to turn permissions back on.

## A note on accuracy

Automatic captions make mistakes, especially with background noise or several people talking. Double-check anything important, such as medical instructions.

## License

[MIT](LICENSE). You can use, change and share this code, including in your own apps. Keep the copyright and license notice with it.
