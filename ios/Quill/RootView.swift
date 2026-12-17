import SwiftUI

struct RootView: View {
    let recorder: Recorder
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView {
            Tab("Recordings", systemImage: "waveform") {
                RecordingView(recorder: recorder)
            }
            Tab("Notes", systemImage: "note.text") {
                NotesView(recorder: recorder)
            }
        }
        .task(id: scenePhase) {
            // Transcripts and notes arrive from the hub whenever it gets to
            // them; look again every 20 s while the app is open.
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await recorder.library.refresh()
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }
}
