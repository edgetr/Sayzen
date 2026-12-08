import SwiftUI

struct CommandPaletteView: View {
    @ObservedObject var model: AppModel
    @State private var search = ""
    @State private var highlighted = 0
    @FocusState private var searchFocused: Bool

    private struct Action: Identifiable {
        var id: String
        var title: String
        var detail: String
        var icon: String
        var section: String
        var enabled = true
        var perform: () -> Void
    }

    private var actions: [Action] {
        var result: [Action] = [
            .init(id: "dictate", title: "Dictate", detail: "Transcribe speech on this Mac", icon: "mic", section: "ACTIONS", enabled: !model.phase.isBusy) {
                dismiss()
                model.toggleRecording(mode: .dictation)
            },
            .init(id: "ask", title: "Ask", detail: "Start a voice command", icon: "at", section: "ACTIONS", enabled: !model.phase.isBusy) {
                dismiss()
                model.toggleRecording(mode: .assistant)
            },
            .init(id: "settings", title: "Settings", detail: "Whisper, Anthropic, shortcuts, and appearance", icon: "gearshape", section: "ACTIONS") {
                dismiss()
                model.showSettings = true
            }
        ]
        result += AppRoute.allCases.map { route in
            Action(id: "route-\(route.rawValue)", title: "Go to \(route.rawValue)", detail: "Open \(route.rawValue.lowercased())", icon: route.icon, section: "NAVIGATION") {
                model.route = route
                dismiss()
            }
        }
        result += model.commands.map { command in
            Action(id: "preset-\(command.id)", title: command.title.isEmpty ? "Untitled command" : command.title, detail: "Select saved command", icon: "sparkle", section: "SAVED COMMANDS") {
                model.selectedCommandID = command.id
                model.route = .commands
                dismiss()
            }
        }
        return result
    }

    private var filtered: [Action] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? actions : actions.filter {
            $0.title.localizedCaseInsensitiveContains(query) || $0.detail.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").font(.system(size: 17)).foregroundStyle(model.accent)
                TextField("Search actions and commands…", text: $search)
                    .textFieldStyle(.plain).font(.system(size: 15)).focused($searchFocused)
                    .accessibilityLabel("Search actions and commands")
                    .onSubmit { activateHighlighted() }
                Button { dismiss() } label: {
                    Text("esc").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
                }.buttonStyle(.plain).keyboardShortcut(.cancelAction).help("Close command palette")
            }.padding(20)
            Divider().overlay(.white.opacity(0.04))
            if filtered.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").font(.system(size: 24, weight: .light)).foregroundStyle(.secondary)
                    Text("No matching actions").font(.system(size: 14, weight: .medium))
                    Text("Try a route name or a saved command.").font(.system(size: 12)).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(filtered.enumerated()), id: \.element.id) { index, action in
                                if index == 0 || filtered[index - 1].section != action.section {
                                    Text(action.section).font(.system(size: 9, design: .monospaced)).tracking(0.6)
                                        .foregroundStyle(.secondary).padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 5)
                                }
                                actionRow(action, index: index).id(action.id)
                            }
                        }.padding(8)
                    }
                    .onChange(of: highlighted) { _, next in
                        if filtered.indices.contains(next) { proxy.scrollTo(filtered[next].id, anchor: .center) }
                    }
                }
            }
            Divider().overlay(.white.opacity(0.04))
            HStack(spacing: 16) {
                Text("↑ ↓  Navigate")
                Text("↵  Select")
                Spacer()
                Text(model.brand.name)
            }.font(.system(size: 10)).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.vertical, 12)
        }
        .frame(width: 500, height: 480)
        .background(Color(hex: model.brand.surfaceHex))
        .foregroundStyle(.white.opacity(0.94)).tint(model.accent).preferredColorScheme(.dark)
        .onAppear { searchFocused = true }
        .onChange(of: search) { _, _ in highlighted = 0 }
        .onMoveCommand { direction in
            guard !filtered.isEmpty else { return }
            switch direction {
            case .down: highlighted = (highlighted + 1) % filtered.count
            case .up: highlighted = (highlighted - 1 + filtered.count) % filtered.count
            default: break
            }
        }
        .onExitCommand { dismiss() }
    }

    private func actionRow(_ action: Action, index: Int) -> some View {
        Button {
            guard action.enabled else { return }
            action.perform()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: action.icon).font(.system(size: 16)).foregroundStyle(index == highlighted ? model.accent : .white.opacity(0.65))
                    .frame(width: 25)
                VStack(alignment: .leading, spacing: 4) {
                    Text(action.title).font(.system(size: 13))
                    Text(action.enabled ? action.detail : "Available after the current session finishes")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }
                Spacer()
                if index == highlighted { Image(systemName: "return").font(.system(size: 11)).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 12).padding(.vertical, 10).contentShape(Rectangle())
            .background(index == highlighted ? Color.white.opacity(0.055) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .opacity(action.enabled ? 1 : 0.45)
        }
        .buttonStyle(.plain).disabled(!action.enabled)
        .accessibilityLabel("\(action.title). \(action.detail)")
    }

    private func activateHighlighted() {
        guard filtered.indices.contains(highlighted), filtered[highlighted].enabled else { return }
        filtered[highlighted].perform()
    }

    private func dismiss() { model.showCommandPalette = false }
}
