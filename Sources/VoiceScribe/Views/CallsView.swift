import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Lists recorded calls and their transcripts
struct CallsView: View {
    @ObservedObject var appState: AppState
    @State private var selection: CallRecord?

    var body: some View {
        HSplitView {
            List(appState.calls, selection: $selection) { call in
                VStack(alignment: .leading, spacing: 2) {
                    Text(call.name)
                    if let status = appState.callStatus[call.id] {
                        Text(status).font(.caption).foregroundColor(.orange)
                    } else if let status = appState.storageStatus {
                        Text(status).font(.caption).foregroundColor(.secondary)
                    } else if !call.hasTranscript {
                        Text("No transcript").font(.caption).foregroundColor(.secondary)
                    }
                }
                .tag(call)
                .contextMenu {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([call.folder]) }
                    Button("Re-transcribe") { appState.transcribeCall(call) }
                }
            }
            .frame(minWidth: 160, idealWidth: 180)

            Group {
                if let call = selection {
                    detail(call)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "phone")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text(appState.calls.isEmpty
                             ? "No calls yet. Press ⌃⌥⌘R or use the menu bar to record one."
                             : "Select a call")
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(minWidth: 300)
        }
        .toolbar {
            Button(appState.isCallRecording ? "Stop Call Recording" : "Record Call") {
                appState.toggleCallRecording()
            }
        }
        .onAppear { appState.reloadCalls() }
    }

    @ViewBuilder
    private func detail(_ call: CallRecord) -> some View {
        let _ = appState.callsRevision  // re-read files when a transcript or speaker changes
        let transcript = call.readTranscript()
        let speakers = call.readSpeakers()
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(call.name).font(.headline)
                Spacer()
                Button("Copy") {
                    if let transcript {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(transcript, forType: .string)
                    }
                }
                .disabled(transcript == nil)
                Button("Export…") { export(call, transcript) }
                    .disabled(transcript == nil)
                Button("Re-transcribe") { appState.transcribeCall(call) }
                    .disabled(appState.callStatus[call.id] != nil)
            }
            if !speakers.isEmpty {
                HStack(spacing: 6) {
                    Text("Speakers:").font(.caption).foregroundColor(.secondary)
                    ForEach(speakers, id: \.label) { speaker in
                        SpeakerMenu(appState: appState, call: call, speaker: speaker)
                    }
                }
            }
            ScrollView {
                Text(transcript ?? "Not transcribed yet.")
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .font(.body)
            }
        }
        .padding()
    }

    /// Writes a plain (unencrypted) copy of the transcript where the user chooses
    private func export(_ call: CallRecord, _ transcript: String?) {
        guard let transcript else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(call.name).md"
        panel.allowedContentTypes = [.init(filenameExtension: "md")!]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try transcript.write(to: url, atomically: true, encoding: .utf8) } catch {
            appState.lastError = error.localizedDescription
        }
    }
}

/// A speaker chip: shows who it is, and lets the user name them (which teaches the voice library)
private struct SpeakerMenu: View {
    @ObservedObject var appState: AppState
    let call: CallRecord
    let speaker: CallSpeaker
    @State private var naming = false
    @State private var newName = ""

    var body: some View {
        Menu {
            if speaker.autoMatched, let name = speaker.name {
                Button("Confirm \(name)") { appState.nameSpeaker(in: call, label: speaker.label, to: name) }
            }
            ForEach(appState.knownVoices.filter { $0.name != speaker.name }) { voice in
                Button(voice.name) { appState.nameSpeaker(in: call, label: speaker.label, to: voice.name) }
            }
            Divider()
            Button("New name…") {
                newName = ""
                naming = true
            }
            if speaker.name != nil {
                Button("Remove name") { appState.nameSpeaker(in: call, label: speaker.label, to: nil) }
            }
        } label: {
            Text(speaker.displayName + (speaker.autoMatched ? "?" : "") + " · " + duration)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(speaker.autoMatched
              ? "Recognised from a previous call. Confirm or pick the right name."
              : "Name this speaker so they're recognised on future calls")
        .alert("Who is \(speaker.displayName)?", isPresented: $naming) {
            TextField("Name", text: $newName)
            Button("Save") { appState.nameSpeaker(in: call, label: speaker.label, to: newName) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var duration: String {
        let minutes = Int(speaker.seconds / 60)
        return minutes > 0 ? "\(minutes) min" : "\(Int(speaker.seconds)) s"
    }
}
