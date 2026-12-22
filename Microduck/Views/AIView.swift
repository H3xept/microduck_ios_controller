import SwiftUI

struct AIView: View {
    @Environment(RobotStore.self) private var robot
    @Environment(AIStore.self) private var ai
    @State private var question = ""
    @State private var settings = false
    @FocusState private var asking: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                SessionHeader()
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                Conversation()
                composer
            }
            .navigationTitle("AI Companion")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { settings = true } label: { Image(systemName: "slider.horizontal.3") }
                        .accessibilityLabel("AI settings")
                }
            }
            .sheet(isPresented: $settings) { AISettings() }
            .onAppear { ai.activate() }
            .onDisappear { ai.stopAudio() }
        }
    }

    private var composer: some View {
        HStack(spacing: 8) {
            TextField("Ask what it sees…", text: $question)
                .focused($asking)
                .submitLabel(.send)
                .onSubmit(ask)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Theme.cardRaised, in: .capsule)
            Button(action: ask) {
                Group {
                    if ai.visionBusy || ai.busy == "vision" { ProgressView() } else { Image(systemName: "camera.viewfinder") }
                }
                .font(.title3)
                .frame(width: 42, height: 42)
                .background(Theme.duck, in: .circle)
                .foregroundStyle(.black)
            }
            .disabled(!ai.ready || ai.visionBusy)
            .accessibilityLabel("Look and answer")
            Button { Task { await ai.commit() } } label: {
                Image(systemName: "text.badge.checkmark").font(.title3).frame(width: 42, height: 42)
                    .background(Theme.cardRaised, in: .circle)
            }
            .disabled(!ai.ready)
            .accessibilityLabel("End sentence")
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func ask() {
        asking = false
        let q = question
        question = ""
        Task { await ai.ask(q) }
    }
}

struct SessionHeader: View {
    @Environment(RobotStore.self) private var robot
    @Environment(AIStore.self) private var ai

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(ai.ready ? Theme.duck.opacity(0.2) : Color.white.opacity(0.06)).frame(width: 52, height: 52)
                    Image(systemName: ai.running ? "waveform" : "waveform.slash")
                        .font(.title2)
                        .foregroundStyle(ai.ready ? Theme.duck : .secondary)
                        .symbolEffect(.variableColor.iterative, isActive: ai.phase == "replying" || ai.phase == "listening")
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(ai.phaseLabel).font(.headline)
                    if let note = ai.note, ai.running {
                        Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    } else if !ai.credentialsPresent, ai.loaded {
                        Text("Add a Doubao speech key in settings to start.").font(.caption).foregroundStyle(Theme.warn)
                    } else {
                        Text("Talks through the robot's own microphone and speaker.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button {
                    Task { ai.running ? await ai.stop() : await ai.start() }
                } label: {
                    Group {
                        if ai.busy == "start" || ai.busy == "stop" { ProgressView() } else { Text(ai.running ? "Stop" : "Start") }
                    }
                    .frame(minWidth: 64, minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                .tint(ai.running ? Theme.bad : Theme.duck)
                .foregroundStyle(ai.running ? .white : .black)
                .disabled(ai.busy != nil || !ai.loaded)
            }

            if ai.running {
                HStack(spacing: 12) {
                    MicMeter()
                    Toggle(isOn: Binding(get: { ai.voiceUnlocked }, set: { v in Task { await ai.setSpeech(v) } })) {
                        Label("Speak", systemImage: "speaker.wave.2.fill").font(.subheadline)
                    }
                    .toggleStyle(.button)
                    .tint(ai.voiceUnlocked ? Theme.duck : .gray)
                    .disabled(!ai.ready || ai.speechPending || ai.busy != nil)
                    Button { Task { await ai.setMuted(!ai.muted) } } label: {
                        Image(systemName: ai.muted ? "speaker.slash.fill" : "speaker.fill")
                    }
                    .buttonStyle(.bordered)
                    .tint(ai.muted ? Theme.warn : .gray)
                    .accessibilityLabel(ai.muted ? "Unmute robot speaker" : "Mute robot speaker")
                }
            }

            if let error = ai.error ?? ai.sessionError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(Theme.warn)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onTapGesture { ai.error = nil }
            }

            HStack(spacing: 8) {
                PadButton(title: robot.status.motion.homed == true ? "Hold / Walk" : "HOME", symbol: "house.fill", tint: Theme.duck) {
                    Task { await robot.press(.start) }
                }
                PadButton(title: "Relax", symbol: "powersleep") { Task { await robot.press(.select) } }
            }
            .frame(height: 48)
        }
        .padding(14)
        .background(Theme.card, in: .rect(cornerRadius: 20))
    }
}

/// The robot's microphone level, 16 bars from -60 dBFS to -6 dBFS.
struct MicMeter: View {
    @Environment(AIStore.self) private var ai

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let bars = ai.micBars
            HStack(spacing: 2) {
                ForEach(0..<16, id: \.self) { i in
                    Capsule()
                        .fill(i < bars ? (i > 12 ? Theme.bad : i > 9 ? Theme.warn : Theme.good) : Color.white.opacity(0.1))
                        .frame(width: 3, height: 6 + CGFloat(i))
                }
            }
            .frame(height: 22, alignment: .bottom)
            .overlay(alignment: .bottomTrailing) {
                if ai.mic?.blocked == true {
                    Image(systemName: "mic.slash.fill").font(.caption2).foregroundStyle(Theme.warn).offset(x: 14)
                }
            }
            .accessibilityLabel("Microphone level")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct Conversation: View {
    @Environment(AIStore.self) private var ai

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 10) {
                    if ai.messages.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "bubble.left.and.bubble.right").font(.largeTitle).foregroundStyle(.secondary)
                            Text(ai.running ? "Say something to the robot." : "Start a session, then talk to the robot.")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Text("Replies come from the robot's speaker. Tap a reply to hear it on your phone.")
                                .font(.caption).foregroundStyle(.tertiary).multilineTextAlignment(.center)
                        }
                        .padding(.top, 60)
                    }
                    ForEach(ai.messages) { message in
                        MessageRow(message: message).id(message.id)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: ai.messages.last?.id) { _, id in
                if let id { withAnimation { proxy.scrollTo(id, anchor: .bottom) } }
            }
        }
    }
}

struct MessageRow: View {
    @Environment(AIStore.self) private var ai
    var message: AIMessage

    var body: some View {
        switch (message.role, message.type) {
        case ("user", _):
            HStack {
                Spacer(minLength: 50)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(message.text.isEmpty ? "…" : message.text)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(Theme.duck, in: .rect(cornerRadius: 18))
                        .foregroundStyle(.black)
                    if !message.final { Text("Hearing…").font(.caption2).foregroundStyle(.secondary) }
                }
            }
        case ("assistant", "action"):
            HStack(spacing: 8) {
                Image(systemName: "figure.dance").foregroundStyle(Theme.duck)
                Text(message.actionSummary).font(.caption)
                Spacer()
            }
            .padding(10)
            .background(Theme.cardRaised.opacity(0.6), in: .rect(cornerRadius: 12))
        case ("assistant", _):
            HStack(alignment: .bottom, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(message.text.isEmpty ? "…" : message.text)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(Theme.cardRaised, in: .rect(cornerRadius: 18))
                    if message.blocked { Text("Text only").font(.caption2).foregroundStyle(.secondary) }
                }
                if let id = message.audioID, ai.readyClips.contains(id) {
                    Button { ai.toggleAudio(id) } label: {
                        Image(systemName: ai.playingAudioID == id ? "stop.circle.fill" : "play.circle.fill").font(.title2)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.duck)
                    .accessibilityLabel(ai.playingAudioID == id ? "Stop reply" : "Play reply")
                }
                Spacer(minLength: 40)
            }
        case (_, "vision"):
            VisionCard(message: message)
        default:
            Label(ServerText.english(message.text), systemImage: "info.circle")
                .font(.caption).foregroundStyle(Theme.warn)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct VisionCard: View {
    @Environment(AIStore.self) private var ai
    var message: AIMessage

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(message.question ?? "Looking", systemImage: "camera.viewfinder").font(.caption.bold())
            if let id = message.captureID, message.imageAvailable {
                if let data = ai.photos[id], let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFit().clipShape(.rect(cornerRadius: 12))
                } else {
                    RoundedRectangle(cornerRadius: 12).fill(.white.opacity(0.05)).frame(height: 140).overlay(ProgressView())
                }
            }
            if !message.text.isEmpty { Text(message.text).font(.subheadline) }
            if message.distance["available"].bool == true, let center = message.distance["center_m"].double {
                Text("Distance ahead: \(Format.quantity(center, "m", digits: 2)) · \(message.distance["valid_zones"].int ?? 0)/64 zones")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: .rect(cornerRadius: 16))
    }
}

struct AISettings: View {
    @Environment(AIStore.self) private var ai
    @Environment(\.dismiss) private var dismiss
    @State private var apiKey = ""
    @State private var visionKey = ""
    @State private var persona: String?
    @State private var visionModel: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Voice", selection: Binding(get: { ai.voiceID ?? "" }, set: { id in Task { await ai.selectVoice(id) } })) {
                        ForEach(ai.voices, id: \.id) { voice in Text(ServerText.english(voice.name)).tag(voice.id) }
                    }
                    .disabled(ai.voicePending || (ai.running && !ai.ready))
                    Toggle("Camera always on", isOn: Binding(get: { ai.cameraAlwaysOn }, set: { v in Task { await ai.setCameraAlwaysOn(v) } }))
                } footer: {
                    Text("With the camera always on, the robot answers questions about what it sees faster, but uses more power.")
                }

                Section("Persona") {
                    TextEditor(text: Binding(get: { persona ?? ai.persona }, set: { persona = $0 }))
                        .frame(minHeight: 140)
                        .disabled(ai.running)
                }

                Section {
                    SecureField(ai.credentialsPresent ? "Speech key (saved)" : "Speech key", text: $apiKey)
                    SecureField(ai.visionCredentials ? "Vision key (saved)" : "Vision key", text: $visionKey)
                    TextField("Vision model", text: Binding(get: { visionModel ?? ai.visionModel }, set: { visionModel = $0 }))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: {
                    Text("Doubao keys")
                } footer: {
                    Text(ai.running ? "Stop the AI session to change keys, persona or model." : "Keys stay on the robot and are never shown again. Leave a field empty to keep the saved key.")
                }
                .disabled(ai.running)

                if let error = ai.error { Section { Text(error).foregroundStyle(Theme.warn) } }
            }
            .navigationTitle("AI Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            let edited = persona.flatMap { $0 == ai.persona ? nil : $0 }
                            let model = visionModel.flatMap { $0 == ai.visionModel ? nil : $0 }
                            if await ai.configure(apiKey: apiKey, persona: edited, visionKey: visionKey, visionModel: model) {
                                dismiss()
                            }
                        }
                    }
                    .disabled(ai.running || ai.busy != nil)
                }
            }
        }
    }
}
