import AppKit
import SwiftUI

struct MainView: View {
    @ObservedObject var model: AppModel
    @State private var search = ""
    @State private var expandedEntry: UUID?
    @State private var confirmClearHistory = false

    private var background: Color { Color(hex: model.brand.backgroundHex) }
    private var surface: Color { Color(hex: model.brand.surfaceHex) }
    private var savedSnapshot: Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(SavedState(preferences: model.preferences, vocabulary: model.vocabulary, snippets: model.snippets, commands: model.commands))) ?? Data()
    }

    var body: some View {
        HStack(spacing: 16) {
            sidebar
            VStack(spacing: 16) {
                toolbar
                if let error = model.errorMessage {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                        Text(error).font(.system(size: 12)).textSelection(.enabled)
                        Spacer()
                        Button { model.errorMessage = nil } label: { Image(systemName: "xmark") }
                            .buttonStyle(.plain).help("Dismiss error")
                    }
                    .padding(14).background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                }
                routeContent
            }
            .padding(.vertical, 16).padding(.trailing, 16)
        }
        .font(.system(size: 14)).foregroundStyle(Color.white.opacity(0.94))
        .frame(minWidth: 940, minHeight: 650)
        .background(background)
        .tint(model.accent)
        .preferredColorScheme(.dark)
        .onChange(of: savedSnapshot) { _, _ in model.save() }
        .sheet(isPresented: $model.showSettings) { SayzenSettingsView(model: model) }
        .confirmationDialog("Clear all transcription history?", isPresented: $confirmClearHistory, titleVisibility: .visible) {
            Button("Clear history", role: .destructive) { model.clearHistory() }
            Button("Cancel", role: .cancel) { }
        } message: { Text("This removes saved transcripts and answers from this Mac.") }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                SayzenBrandMark(model: model, size: 27)
                Text(model.brand.name).font(.system(size: 18, weight: .semibold))
            }
            .padding(.horizontal, 12).padding(.top, 24).padding(.bottom, 22)

            ForEach(AppRoute.allCases) { route in
                Button { model.route = route } label: {
                    HStack(spacing: 12) {
                        Image(systemName: route.icon)
                            .font(.system(size: 16)).frame(width: 18)
                            .foregroundStyle(model.route == route ? model.accent : Color.white.opacity(0.66))
                        Text(route.rawValue)
                        Spacer()
                        if route == .commands {
                            Text("Beta").font(.system(size: 10)).foregroundStyle(model.accent)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .background(model.accent.opacity(0.15), in: RoundedRectangle(cornerRadius: 3))
                        }
                    }
                    .padding(.horizontal, 12).frame(height: 40)
                    .contentShape(Rectangle())
                    .background(model.route == route ? surface : .clear, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.route == route ? .isSelected : [])
            }
            Spacer(minLength: 20)
            Button { model.showSettings = true } label: {
                Label("Settings", systemImage: "gearshape")
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            .buttonStyle(.plain).foregroundStyle(.white.opacity(0.72))
            HStack(spacing: 9) {
                Circle().fill(model.accent).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Local workspace").font(.system(size: 12))
                    Text("Whisper on this Mac").font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "lock.shield").font(.system(size: 13)).foregroundStyle(.secondary)
            }
            .padding(12).background(RoundedRectangle(cornerRadius: 5).stroke(Color.white.opacity(0.12)))
            .padding(.top, 4)
        }
        .padding(.horizontal, 16).padding(.bottom, 16).frame(width: 256)
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Circle().fill(model.phase == .error ? Color.orange : model.accent).frame(width: 6, height: 6)
                Text(model.phase == .idle && !model.modelReady ? "Set up local Whisper in Settings" : model.phase.label)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            if model.phase.isBusy {
                if model.phase != .listening { ProgressView().controlSize(.small) }
                Button(model.phase == .listening ? "Stop recording" : "Cancel") {
                    if model.phase == .listening { model.toggleRecording(mode: model.mode) }
                    else { model.cancel() }
                }.buttonStyle(SayzenButtonStyle(accent: model.accent, prominent: true))
            } else {
                Button { model.toggleRecording(mode: .dictation) } label: { Label("Dictate", systemImage: "mic") }
                    .buttonStyle(SayzenButtonStyle(accent: model.accent))
                Button { model.toggleRecording(mode: .assistant) } label: { Label("Ask", systemImage: "at") }
                    .buttonStyle(SayzenButtonStyle(accent: model.accent, prominent: true))
            }
        }.frame(height: 32)
    }

    @ViewBuilder private var routeContent: some View {
        switch model.route {
        case .home: home
        case .formatting: formatting
        case .dictionary: dictionary
        case .snippets: snippets
        case .commands: commands
        case .insights: insights
        }
    }

    private var home: some View {
        VStack(spacing: 16) {
            HStack(spacing: 16) {
                statCard("TIME SAVED", value: model.timeSaved, caption: "Compared with typing at 40 wpm", icon: "stopwatch")
                statCard("DICTATION SPEED", value: model.dictationSpeed, caption: "Your voice, at your pace", icon: "bolt")
                statCard("DAY STREAK", value: model.dayStreak, caption: "A little less typing, every day", icon: "flame")
            }
            if model.phase == .answer && !(model.mode == .dictation ? model.transcript : model.answer).isEmpty {
                latestResult
            }
            VStack(alignment: .leading, spacing: 20) {
                HStack {
                    HStack(spacing: 6) {
                        sectionLabel("ACTIVITY")
                        Image(systemName: "checkmark.shield").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    HStack(spacing: 7) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search transcriptions…", text: $search).textFieldStyle(.plain).font(.system(size: 12))
                    }.padding(8).frame(width: 220).background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 4))
                }
                Text(model.preferences.keepHistory
                     ? "Saved transcriptions are encrypted and stored locally on this Mac."
                     : "Activity saving is off. New results stay in this session only.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                if model.history.isEmpty {
                    if !model.preferences.keepHistory {
                        emptyState(icon: "clock.badge.xmark", title: "Activity saving is off", detail: "Your latest result is still available to copy. Turn on Save activity in Settings to keep future transcripts and answers.") {
                            Button("History settings") { model.settingsTab = "General"; model.showSettings = true }
                                .buttonStyle(SayzenButtonStyle(accent: model.accent))
                        }
                    } else {
                        emptyState(icon: "waveform", title: "Your voice starts here", detail: model.modelReady
                                   ? "Press Dictate to start. Your transcriptions and answers will appear here."
                                   : "Set up local Whisper, then press Dictate. Your transcriptions and answers will appear here.") {
                            Button(model.modelReady ? "Start dictating" : "Set up Whisper") {
                                if model.modelReady { model.toggleRecording(mode: .dictation) }
                                else { model.settingsTab = "Dictation"; model.showSettings = true }
                            }
                            .buttonStyle(SayzenButtonStyle(accent: model.accent, prominent: true))
                        }
                    }
                } else if filteredHistory.isEmpty {
                    emptyState(icon: "magnifyingglass", title: "No matching transcriptions", detail: "Try a different word or phrase.") { EmptyView() }
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(historyDays, id: \.self) { day in
                                Text(dayLabel(day)).font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.7))
                                    .padding(.top, 10).padding(.bottom, 9)
                                ForEach(filteredHistory.filter { Calendar.current.isDate($0.date, inSameDayAs: day) }) { entry in
                                    historyRow(entry)
                                }
                            }
                        }
                    }
                }
            }
            .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(surface, in: RoundedRectangle(cornerRadius: 7))
        }
    }

    private var latestResult: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionLabel(model.mode == .dictation ? "LATEST TRANSCRIPTION" : "LATEST ANSWER")
                Spacer()
                Button { model.copyText(model.mode == .dictation ? model.transcript : model.answer) } label: { Label("Copy", systemImage: "doc.on.doc") }
                    .buttonStyle(SayzenButtonStyle(accent: model.accent))
            }
            ScrollView {
                Text(model.mode == .dictation ? model.transcript : model.answer).font(.system(size: 13)).lineSpacing(4).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 90)
        }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .background(surface, in: RoundedRectangle(cornerRadius: 7))
    }

    private var filteredHistory: [HistoryEntry] {
        model.history.sorted { $0.date > $1.date }.filter {
            search.isEmpty || $0.text.localizedCaseInsensitiveContains(search) || $0.answer.localizedCaseInsensitiveContains(search)
        }
    }
    private var historyDays: [Date] {
        Array(Set(filteredHistory.map { Calendar.current.startOfDay(for: $0.date) })).sorted(by: >)
    }
    private func dayLabel(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "Today  \(date.formatted(date: .abbreviated, time: .omitted))" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday  \(date.formatted(date: .abbreviated, time: .omitted))" }
        return date.formatted(date: .complete, time: .omitted)
    }
    private func historyRow(_ entry: HistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Button { expandedEntry = expandedEntry == entry.id ? nil : entry.id } label: {
                HStack(alignment: .top, spacing: 16) {
                    SayzenBrandMark(model: model, size: 30)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(entry.text).lineLimit(expandedEntry == entry.id ? nil : 2).frame(maxWidth: .infinity, alignment: .leading)
                        Text(entry.mode == .assistant ? "Command" : "Local Whisper").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    if entry.mode == .assistant {
                        Text("@ Command").font(.system(size: 10)).foregroundStyle(.secondary)
                            .padding(5).background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 3))
                    }
                    Text(entry.date.formatted(date: .omitted, time: .shortened)).font(.system(size: 11)).foregroundStyle(.secondary)
                }.padding(.vertical, 14).contentShape(Rectangle())
            }.buttonStyle(.plain)
            if expandedEntry == entry.id {
                if !entry.answer.isEmpty {
                    Text(entry.answer).font(.system(size: 13)).lineSpacing(5).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                        .background(.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 5))
                }
                HStack {
                    Button { model.copyText(entry.answer.isEmpty ? entry.text : entry.answer) } label: { Label("Copy", systemImage: "doc.on.doc") }
                        .buttonStyle(SayzenButtonStyle(accent: model.accent))
                    Spacer()
                    Button(role: .destructive) { model.deleteEntry(entry.id) } label: { Label("Delete", systemImage: "trash") }
                        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
                }.padding(.bottom, 10)
            }
        }.padding(.horizontal, 12)
        .background(expandedEntry == entry.id ? Color.white.opacity(0.025) : .clear, in: RoundedRectangle(cornerRadius: 5))
    }

    private func statCard(_ label: String, value: String, caption: String, icon: String) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) { Image(systemName: icon).font(.system(size: 17)).foregroundStyle(model.accent); sectionLabel(label) }
            Text(value).font(.system(size: 33, weight: .semibold)).tracking(-1)
            Text(caption).font(.system(size: 11)).foregroundStyle(.secondary)
        }.padding(24).frame(maxWidth: .infinity, minHeight: 160, alignment: .leading)
        .background(surface, in: RoundedRectangle(cornerRadius: 7))
    }

    private var formatting: some View {
        page(title: "Formatting", subtitle: "Turn your words into clean, natural text.") {
            settingsCard {
                Toggle(isOn: $model.preferences.cleanUpText) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Clean up dictation").fontWeight(.medium)
                        Text("Use Anthropic after local transcription to improve punctuation and remove filler words.")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }.toggleStyle(.switch)
                Divider().overlay(.white.opacity(0.06)).padding(.vertical, 8)
                Text("Formatting instructions").font(.system(size: 12, weight: .medium))
                TextEditor(text: $model.preferences.formattingPrompt).font(.system(size: 13)).scrollContentBackground(.hidden)
                    .padding(10).frame(minHeight: 160).background(.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 5))
                Text("When enabled, dictated text is sent to Anthropic using your API key. Audio stays on this Mac.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            settingsCard {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "character.book.closed").foregroundStyle(model.accent)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Keep your words yours").fontWeight(.medium)
                        Text("Add names and special terms to Dictionary. Use Snippets for phrases you say often.")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var dictionary: some View {
        page(title: "Dictionary", subtitle: "Help Sayzen get names, technical terms, and everyday phrases right.") {
            HStack {
                Text("\(model.vocabulary.count) terms").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Button { model.vocabulary.append(.init(spoken: "", written: "")) } label: { Label("Add term", systemImage: "plus") }
                    .buttonStyle(SayzenButtonStyle(accent: model.accent, prominent: true))
            }
            if model.vocabulary.isEmpty {
                settingsCard {
                    emptyState(icon: "book", title: "A dictionary that speaks your language", detail: "Add the way a term sounds and how it should be written.") {
                        Button("Add your first term") { model.vocabulary.append(.init(spoken: "", written: "")) }
                            .buttonStyle(SayzenButtonStyle(accent: model.accent))
                    }.frame(minHeight: 220)
                }
            } else {
                settingsCard {
                    HStack { sectionLabel("WHEN YOU SAY"); Spacer(); sectionLabel("WRITE IT AS"); Spacer().frame(width: 36) }
                    ForEach($model.vocabulary) { $entry in
                        HStack(spacing: 16) {
                            entryField("Spoken term", text: $entry.spoken)
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            entryField("Correct spelling", text: $entry.written)
                            deleteButton("Delete term") { model.vocabulary.removeAll { $0.id == entry.id } }
                        }
                    }
                }
            }
        }
    }

    private var snippets: some View {
        page(title: "Snippets", subtitle: "Say a short phrase. Insert the words you use every day.") {
            HStack {
                Text("Snippets expand exact dictated trigger phrases.").font(.system(size: 12)).foregroundStyle(.secondary)
                Spacer()
                Button { model.snippets.append(.init(trigger: "", content: "")) } label: { Label("Add snippet", systemImage: "plus") }
                    .buttonStyle(SayzenButtonStyle(accent: model.accent, prominent: true))
            }
            if model.snippets.isEmpty {
                settingsCard {
                    emptyState(icon: "text.bubble", title: "Less repetition, more flow", detail: "Create a trigger such as “my signature” and the full text it should insert.") {
                        Button("Create a snippet") { model.snippets.append(.init(trigger: "", content: "")) }
                            .buttonStyle(SayzenButtonStyle(accent: model.accent))
                    }.frame(minHeight: 220)
                }
            }
            ForEach($model.snippets) { $snippet in
                settingsCard {
                    HStack {
                        Text("Trigger phrase").font(.system(size: 12)).foregroundStyle(.secondary)
                        Spacer()
                        deleteButton("Delete snippet") { model.snippets.removeAll { $0.id == snippet.id } }
                    }
                    entryField("For example, my signature", text: $snippet.trigger)
                    Text("Text to insert").font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, 6)
                    TextEditor(text: $snippet.content).font(.system(size: 13)).scrollContentBackground(.hidden)
                        .padding(8).frame(minHeight: 100).background(.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 5))
                }
            }
        }
    }

    private var commands: some View {
        page(title: "Commands", subtitle: "Ask a question or give your words a new direction.") {
            settingsCard {
                sectionLabel("ASK SAYZEN")
                if let selectedID = model.selectedCommandID, let selected = model.commands.first(where: { $0.id == selectedID }) {
                    HStack {
                        Label("Using: \(selected.title)", systemImage: "sparkle").font(.system(size: 12)).foregroundStyle(model.accent)
                        Spacer()
                        Button("Clear selection") { model.selectedCommandID = nil }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                TextEditor(text: $model.commandInput).font(.system(size: 14)).scrollContentBackground(.hidden)
                    .padding(10).frame(minHeight: 100).background(.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 5))
                    .accessibilityLabel("Question or text for a command")
                HStack {
                    Text("Text is sent to Anthropic with your API key.").font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    Button { model.toggleRecording(mode: .assistant) } label: { Label("Speak", systemImage: "mic") }
                        .buttonStyle(SayzenButtonStyle(accent: model.accent)).disabled(model.phase.isBusy)
                    Button { model.askTyped() } label: { Label("Ask", systemImage: "arrow.up") }
                        .buttonStyle(SayzenButtonStyle(accent: model.accent, prominent: true))
                        .disabled(model.commandInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.phase.isBusy)
                }
                if !model.answer.isEmpty {
                    Divider().padding(.vertical, 8)
                    Text(model.answer).lineSpacing(5).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    HStack {
                        Button { model.copyText(model.answer) } label: { Label("Copy answer", systemImage: "doc.on.doc") }
                            .buttonStyle(SayzenButtonStyle(accent: model.accent))
                        Spacer()
                    }
                }
            }
            HStack {
                sectionLabel("SAVED COMMANDS")
                Spacer()
                Button { model.commands.append(.init(title: "New command", prompt: "")) } label: { Label("Add command", systemImage: "plus") }
                    .buttonStyle(SayzenButtonStyle(accent: model.accent))
            }.padding(.top, 8)
            ForEach($model.commands) { $command in
                settingsCard {
                    HStack {
                        TextField("Command name", text: $command.title).textFieldStyle(.plain).font(.system(size: 15, weight: .medium))
                        Spacer()
                        Button { model.runCommand(command) } label: { Label("Run", systemImage: "play.fill") }
                            .buttonStyle(SayzenButtonStyle(accent: model.accent))
                            .disabled(model.commandInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.phase.isBusy)
                        deleteButton("Delete command") { model.commands.removeAll { $0.id == command.id } }
                    }
                    TextEditor(text: $command.prompt).font(.system(size: 12)).scrollContentBackground(.hidden)
                        .padding(8).frame(minHeight: 70).background(.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 5))
                        .accessibilityLabel("Instructions for \(command.title)")
                }
            }
        }
    }

    private var insights: some View {
        page(title: "Insights", subtitle: "A little perspective on how you use your voice.") {
            HStack(spacing: 16) {
                statCard("WORDS DICTATED", value: model.totalWords.formatted(), caption: "Across your saved activity", icon: "text.alignleft")
                statCard("RECORDING TIME", value: durationLabel(model.totalDuration), caption: "Time spent speaking", icon: "mic")
            }
            settingsCard {
                sectionLabel("LAST 7 DAYS")
                ForEach((0..<7).reversed(), id: \.self) { offset in
                    let day = Calendar.current.date(byAdding: .day, value: -offset, to: Date()) ?? Date()
                    let count = model.history.filter { Calendar.current.isDate($0.date, inSameDayAs: day) }.count
                    HStack(spacing: 16) {
                        Text(day.formatted(.dateTime.weekday(.abbreviated))).font(.system(size: 12)).frame(width: 36, alignment: .leading)
                        GeometryReader { proxy in
                            RoundedRectangle(cornerRadius: 3).fill(model.accent.opacity(0.8))
                                .frame(width: count == 0 ? 0 : max(4, proxy.size.width * Double(count) / Double(max(1, maxDailyCount))))
                        }.frame(height: 13).background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 3))
                        Text("\(count)").font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary).frame(width: 36, alignment: .trailing)
                    }.padding(.vertical, 7)
                }
            }
            settingsCard {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Activity stays on this Mac").fontWeight(.medium)
                        Text("Statistics are calculated from your saved history.").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Clear history", role: .destructive) { confirmClearHistory = true }
                        .buttonStyle(SayzenButtonStyle(accent: model.accent)).disabled(model.history.isEmpty)
                }
            }
        }
    }
    private var maxDailyCount: Int {
        (0..<7).map { offset in
            let day = Calendar.current.date(byAdding: .day, value: -offset, to: Date()) ?? Date()
            return model.history.filter { Calendar.current.isDate($0.date, inSameDayAs: day) }.count
        }.max() ?? 1
    }
    private func durationLabel(_ seconds: Double) -> String {
        seconds < 60 ? "\(Int(seconds)) sec" : "\(Int(seconds / 60)) min"
    }

    private func page<Content: View>(title: String, subtitle: String, @ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(title).font(.system(size: 27, weight: .semibold)).tracking(-0.6)
                    Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary)
                }.padding(.bottom, 4)
                content()
            }.padding(26).frame(maxWidth: .infinity, alignment: .leading)
        }.background(surface.opacity(0.35), in: RoundedRectangle(cornerRadius: 7))
    }
    private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 14, content: content).padding(22)
            .frame(maxWidth: .infinity, alignment: .leading).background(surface, in: RoundedRectangle(cornerRadius: 7))
    }
    private func entryField(_ placeholder: String, text: Binding<String>) -> some View {
        TextField(placeholder, text: text).textFieldStyle(.plain).padding(10)
            .background(.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
    }
    private func deleteButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: action) { Image(systemName: "trash").font(.system(size: 12)).padding(7) }
            .buttonStyle(.plain).foregroundStyle(.secondary).help(label).accessibilityLabel(label)
    }
    private func sectionLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 10, weight: .regular, design: .monospaced)).tracking(0.5).foregroundStyle(.white.opacity(0.72))
    }
    private func emptyState<Actions: View>(icon: String, title: String, detail: String, @ViewBuilder actions: () -> Actions) -> some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 26, weight: .light)).foregroundStyle(model.accent).padding(.bottom, 4)
            Text(title).font(.system(size: 18, weight: .medium))
            Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 390)
            actions().padding(.top, 4)
        }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(26)
    }
}

struct SayzenBrandMark: View {
    @ObservedObject var model: AppModel
    var size: CGFloat = 30
    private var image: NSImage? {
        guard let file = model.brand.logoFile, !file.isEmpty, !file.hasPrefix("/"), !file.split(separator: "/").contains("..") else { return nil }
        return NSImage(contentsOf: model.storageDirectory.appendingPathComponent("Brand", isDirectory: true).appendingPathComponent(file))
    }
    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFit() }
            else {
                Image(systemName: model.brand.symbol).font(.system(size: size * 0.57, weight: .bold))
                    .foregroundStyle(model.accent).frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.black)
            }
        }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: size * 0.22))
        .accessibilityLabel(model.brand.name)
    }
}

struct SayzenButtonStyle: ButtonStyle {
    var accent: Color
    var prominent = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12, weight: prominent ? .medium : .regular))
            .foregroundStyle(prominent ? Color.black : Color.white.opacity(0.88))
            .padding(.horizontal, 12).frame(minHeight: 30)
            .background(prominent ? accent : Color.white.opacity(configuration.isPressed ? 0.1 : 0.045), in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(prominent ? Color.clear : Color.white.opacity(0.12)))
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
    }
}

private struct SayzenSettingsView: View {
    @ObservedObject var model: AppModel
    @State private var confirmRemoveKey = false
    @State private var confirmClearHistory = false
    private let tabs: [(String, String)] = [("Dictation", "keyboard"), ("Hotkeys", "command"), ("General", "slider.horizontal.3"), ("AI Providers", "sparkle")]
    private var selectedTab: String { tabs.contains(where: { $0.0 == model.settingsTab }) ? model.settingsTab : "Dictation" }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack {
                Text("Settings").font(.system(size: 20, weight: .semibold))
                Spacer()
                Button { model.showSettings = false } label: { Image(systemName: "xmark").font(.system(size: 13)).padding(6) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Close settings").keyboardShortcut(.cancelAction)
            }
            HStack(alignment: .top, spacing: 34) {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(tabs, id: \.0) { tab in
                        Button { model.settingsTab = tab.0 } label: {
                            HStack(spacing: 12) {
                                Image(systemName: tab.1).frame(width: 18).foregroundStyle(selectedTab == tab.0 ? model.accent : .white.opacity(0.65))
                                Text(tab.0).font(.system(size: 13))
                                Spacer()
                            }.padding(.horizontal, 12).frame(height: 40)
                                .background(selectedTab == tab.0 ? .white.opacity(0.045) : .clear, in: RoundedRectangle(cornerRadius: 4))
                        }.buttonStyle(.plain)
                    }
                    Spacer()
                    Text("\(model.brand.name) 0.1.0").font(.system(size: 10)).foregroundStyle(.secondary).padding(10)
                }.frame(width: 190)
                ScrollView {
                    VStack(alignment: .leading, spacing: 26) {
                        Text(selectedTab).font(.system(size: 16, weight: .medium))
                        if let error = model.errorMessage {
                            Label(error, systemImage: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(.orange).textSelection(.enabled)
                        }
                        switch selectedTab {
                        case "Hotkeys": hotkeys
                        case "General": general
                        case "AI Providers": providers
                        default: dictation
                        }
                    }.padding(.trailing, 8).padding(.bottom, 24)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(24).frame(width: 900, height: 640)
        .background(Color(hex: "202020"))
        .foregroundStyle(.white.opacity(0.94)).font(.system(size: 13))
        .tint(model.accent).preferredColorScheme(.dark)
        .onDisappear { model.apiKeyDraft = "" }
        .confirmationDialog("Remove the saved Anthropic API key?", isPresented: $confirmRemoveKey, titleVisibility: .visible) {
            Button("Remove key", role: .destructive) { model.removeAPIKey() }
            Button("Cancel", role: .cancel) { }
        }
        .confirmationDialog("Clear all transcription history?", isPresented: $confirmClearHistory, titleVisibility: .visible) {
            Button("Clear history", role: .destructive) { model.clearHistory() }
            Button("Cancel", role: .cancel) { }
        }
    }

    private var dictation: some View {
        Group {
            group("LOCAL WHISPER") {
                settingRow(icon: "cpu", title: "Transcription model", subtitle: "Downloaded once. Runs entirely on this Mac.") {
                    Picker("Whisper model", selection: $model.preferences.whisperModel) {
                        Text("Tiny · fastest").tag("tiny")
                        Text("Base · balanced").tag("base")
                        Text("Small · more accurate").tag("small")
                        Text("Large v3 Turbo · best quality").tag("large-v3-v20240930_626MB")
                    }.labelsHidden().frame(width: 190)
                }
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: model.modelReady ? "checkmark.circle.fill" : "arrow.down.circle").foregroundStyle(model.modelReady ? model.accent : .secondary)
                    Text(model.providerStatus).font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    Button(model.modelReady ? "Load model" : "Download & load") { model.prepareWhisper() }
                        .buttonStyle(SayzenButtonStyle(accent: model.accent)).disabled(model.phase.isBusy)
                }.padding(.leading, 13)
            }
            group("INPUT") {
                settingRow(icon: "mic", title: "Microphone", subtitle: "Permission: \(model.micPermissionStatus). Uses your Mac’s current default input device.") {
                    Button("Allow microphone") { model.requestMicrophone() }.buttonStyle(SayzenButtonStyle(accent: model.accent))
                }
                settingRow(icon: "character.bubble", title: "Dictation language", subtitle: "Choose Auto-detect for multilingual speech.") {
                    Picker("Language", selection: $model.preferences.language) {
                        Text("Auto-detect").tag("auto")
                        Text("English").tag("en")
                        Text("Türkçe").tag("tr")
                        Text("Deutsch").tag("de")
                        Text("Français").tag("fr")
                        Text("Español").tag("es")
                        Text("Italiano").tag("it")
                        Text("Português").tag("pt")
                        Text("العربية").tag("ar")
                        Text("日本語").tag("ja")
                        Text("中文").tag("zh")
                    }.labelsHidden().frame(width: 160)
                }
            }
            group("BEHAVIOR") {
                toggleRow("Auto-paste", detail: "Paste dictation into the app where you started recording.", icon: "doc.on.clipboard", value: $model.preferences.autoPaste)
                settingRow(icon: "hand.raised", title: "Accessibility permission", subtitle: "Permission: \(model.accessibilityGranted ? "Allowed" : "Not allowed"). Needed for auto-paste and hold-key shortcuts.") {
                    Button("Open permission") { model.requestAccessibility() }.buttonStyle(SayzenButtonStyle(accent: model.accent))
                }
                toggleRow("Copy to clipboard", detail: "Keep dictated text on the clipboard after pasting.", icon: "doc.on.doc", value: $model.preferences.copyToClipboard)
                toggleRow("Interaction sounds", detail: "Play feedback when recording starts and stops.", icon: "speaker.wave.2", value: $model.preferences.interactionSounds)
                toggleRow("Clean up dictation", detail: "Send text to Anthropic for punctuation and formatting.", icon: "textformat", value: $model.preferences.cleanUpText)
            }
        }
    }

    private var hotkeys: some View {
        Group {
            group("GLOBAL SHORTCUTS") {
                settingRow(icon: "mic", title: "Dictation", subtitle: "Press to start recording. Press again to finish.") {
                    shortcutPicker("Dictation shortcut", value: $model.preferences.dictationShortcut)
                }
                settingRow(icon: "at", title: "Voice command", subtitle: "Ask Anthropic and see the answer at the notch.") {
                    shortcutPicker("Command shortcut", value: $model.preferences.assistantShortcut)
                }
            }
            Text("Choose different shortcuts for Dictation and Voice command. Press Return to finish a recording. Press Escape to cancel. Hold Fn and Right ⌥ record while held and require Accessibility permission.")
                .font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(4)
            group("PREVIEW") {
                settingRow(icon: "waveform", title: "Speaking overlay", subtitle: "Preview the floating recording control.") {
                    Button("Preview") { model.previewOverlay() }.buttonStyle(SayzenButtonStyle(accent: model.accent))
                }
                settingRow(icon: "rectangle.topthird.inset.filled", title: "Notch response", subtitle: "Preview the expanding answer panel.") {
                    Button("Preview") { model.previewNotch() }.buttonStyle(SayzenButtonStyle(accent: model.accent))
                }
            }
        }
    }

    private var general: some View {
        Group {
            group("APPEARANCE") {
                toggleRow("Speaking overlay", detail: "Show recording controls near the bottom of your display.", icon: "waveform", value: $model.preferences.showRecordingOverlay)
                toggleRow("Notch answers", detail: "Show answers in a panel at the top of your display.", icon: "rectangle.topthird.inset.filled", value: $model.preferences.showNotch)
                settingRow(icon: "paintpalette", title: "Brand assets", subtitle: "Replace the logo, accent, and colors in brand.json, then relaunch.") {
                    Button("Open folder") { model.openBrandFolder() }.buttonStyle(SayzenButtonStyle(accent: model.accent))
                }
            }
            group("STARTUP") {
                toggleRow("Launch at login", detail: "Keep Sayzen ready in your menu bar.", icon: "power", value: $model.preferences.launchAtLogin)
            }
            group("HISTORY") {
                toggleRow("Save activity", detail: "Store encrypted transcripts and answers on this Mac.", icon: "clock", value: $model.preferences.keepHistory)
                settingRow(icon: "trash", title: "Clear saved activity", subtitle: "Remove local transcripts, answers, and statistics.") {
                    Button("Clear history", role: .destructive) { confirmClearHistory = true }
                        .buttonStyle(SayzenButtonStyle(accent: model.accent)).disabled(model.history.isEmpty)
                }
            }
            Text("Audio is transcribed locally and removed after each session. Text reaches Anthropic only when you use a command or turn on cleanup.")
                .font(.system(size: 11)).foregroundStyle(.secondary).lineSpacing(4)
        }
    }

    private var providers: some View {
        Group {
            group("ANTHROPIC") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("API key").fontWeight(.medium)
                    Text("Your key is stored in macOS Keychain. Paste it here and choose Save key.").font(.system(size: 11)).foregroundStyle(.secondary)
                    HStack(spacing: 9) {
                        SecureField(model.hasAPIKey ? "Enter a replacement key" : "sk-ant-…", text: $model.apiKeyDraft)
                            .textFieldStyle(.plain).padding(10).background(.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
                            .accessibilityLabel("Anthropic API key").onSubmit { model.saveAPIKey() }
                        Button("Save key") { model.saveAPIKey() }.buttonStyle(SayzenButtonStyle(accent: model.accent, prominent: true))
                            .disabled(model.apiKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    HStack {
                        Label(model.hasAPIKey ? "Key saved in Keychain" : "No key saved", systemImage: model.hasAPIKey ? "checkmark.shield" : "key")
                            .font(.system(size: 11)).foregroundStyle(model.hasAPIKey ? model.accent : .secondary)
                        Spacer()
                        if model.hasAPIKey {
                            Button("Remove key", role: .destructive) { confirmRemoveKey = true }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    if !model.keyStatus.isEmpty { Text(model.keyStatus).font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled) }
                }
                Divider().padding(.vertical, 7)
                VStack(alignment: .leading, spacing: 10) {
                    Text("Claude model").fontWeight(.medium)
                    HStack {
                        TextField("Model ID", text: $model.preferences.anthropicModel).textFieldStyle(.plain).padding(10)
                            .background(.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
                        Button("Refresh models") { model.refreshModels() }.buttonStyle(SayzenButtonStyle(accent: model.accent)).disabled(!model.hasAPIKey)
                    }
                    if !model.availableModels.isEmpty {
                        Picker("Available models", selection: $model.preferences.anthropicModel) {
                            if !model.availableModels.contains(model.preferences.anthropicModel) { Text(model.preferences.anthropicModel).tag(model.preferences.anthropicModel) }
                            ForEach(model.availableModels, id: \.self) { Text($0).tag($0) }
                        }.font(.system(size: 12))
                    }
                    Text("Use a model available to your Anthropic account. Requests go directly to api.anthropic.com.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            group("ASSISTANT INSTRUCTIONS") {
                TextEditor(text: $model.preferences.systemPrompt).font(.system(size: 12)).scrollContentBackground(.hidden)
                    .padding(10).frame(minHeight: 125).background(.black.opacity(0.2), in: RoundedRectangle(cornerRadius: 4))
                    .accessibilityLabel("Assistant instructions")
            }
        }
    }

    private func shortcutPicker(_ label: String, value: Binding<String>) -> some View {
        Picker(label, selection: value) {
            Text("⌃ ⌥ Space").tag("controlOptionSpace")
            Text("⌃ ⌥ ⇧ Space").tag("controlOptionShiftSpace")
            Text("⌥ Space").tag("optionSpace")
            Text("⌥ ⇧ Space").tag("optionShiftSpace")
            Text("⌘ ⇧ Space").tag("commandShiftSpace")
            Text("Hold Fn").tag("function")
            Text("Hold Right ⌥").tag("rightOption")
            Text("Disabled").tag("disabled")
        }.labelsHidden().frame(width: 160)
            .help("Hold Fn and Right Option require Accessibility permission. Open Dictation settings to grant it.")
    }
    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary).tracking(0.5)
            content()
        }
    }
    private func settingRow<Control: View>(icon: String, title: String, subtitle: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: icon).font(.system(size: 16)).foregroundStyle(.white.opacity(0.7))
                .frame(width: 38, height: 38).background(.white.opacity(0.025), in: RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 13))
                Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.frame(maxWidth: .infinity, alignment: .leading)
            control()
        }.padding(.vertical, 6)
    }
    private func toggleRow(_ title: String, detail: String, icon: String, value: Binding<Bool>) -> some View {
        settingRow(icon: icon, title: title, subtitle: detail) {
            Toggle(title, isOn: value).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}
