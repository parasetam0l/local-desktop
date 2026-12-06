import SwiftUI

struct AppSwitcherView: View {
    @ObservedObject var session: ClientSession
    @Binding var isPresented: Bool
    @State private var searchText = ""

    var filteredApps: [RDRunningApp] {
        if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return session.runningApps
        }
        return session.runningApps.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        let shortcuts = MacShortcut.all(for: session)
        VStack(spacing: 0) {
            header
            shortcutGrid(shortcuts)

            if session.runningApps.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Asking the Mac for its open apps")
                        .font(.footnote)
                        .foregroundStyle(SessionStyle.secondaryText)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 48)
            } else {
                searchField
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)

                // Every app where they fit the height the sheet has, and a scrolling
                // list where they don't, so the sheet is only as tall as they are.
                ViewThatFits(in: .vertical) {
                    appList
                    ScrollView { appList }
                        .frame(maxHeight: .infinity)
                }
            }
        }
        .sessionPage()
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onAppear {
            session.requestRunningApps()
        }
    }

    private var header: some View {
        HStack {
            Text("Mac apps")
                .font(.headline)
            Spacer()
            Button {
                session.requestRunningApps()
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(SessionStyle.accent)
            .accessibilityLabel("Refresh")
            .padding(.trailing, 14)
            Button("Done") {
                isPresented = false
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(SessionStyle.accent)
        }
        .padding(.horizontal, 18)
        .padding(.top, 20)
        .padding(.bottom, 14)
    }

    private func shortcutGrid(_ shortcuts: [MacShortcut]) -> some View {
        // Two rows: four labels don't fit side by side, on a phone or in the iPad's
        // popover.
        VStack(spacing: 8) {
            ForEach(Array(stride(from: 0, to: shortcuts.count, by: 2)), id: \.self) { start in
                HStack(spacing: 8) {
                    shortcutButtons(shortcuts[start..<min(start + 2, shortcuts.count)])
                }
            }
        }
        // One line each, so the buttons share a height.
        .lineLimit(1)
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }

    private var appList: some View {
        LazyVStack(spacing: 0) {
            ForEach(filteredApps) { app in
                appRow(app)
                if app.id != filteredApps.last?.id {
                    Rectangle()
                        .fill(SessionStyle.hairline)
                        .frame(height: 0.5)
                        .padding(.leading, 60)
                }
            }
        }
        .background(SessionStyle.raised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.bottom, 20)
    }

    private func shortcutButtons(_ shortcuts: ArraySlice<MacShortcut>) -> some View {
        ForEach(shortcuts) { shortcut in
            Button {
                shortcut.action()
                isPresented = false
            } label: {
                Label(shortcut.title, systemImage: shortcut.symbol)
            }
            .buttonStyle(SessionButtonStyle(compact: true, fullWidth: true))
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(SessionStyle.secondaryText)
            TextField("Search open apps", text: $searchText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(SessionStyle.secondaryText)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(SessionStyle.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func appRow(_ app: RDRunningApp) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            session.activateApp(bundleId: app.bundleId)
            isPresented = false
        } label: {
            HStack(spacing: 12) {
                if let iconData = app.iconPNG.flatMap({ Data(base64Encoded: $0) }),
                   let uiImage = UIImage(data: iconData) {
                    Image(uiImage: uiImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 34, height: 34)
                } else {
                    Image(systemName: "app.fill")
                        .font(.title3)
                        .frame(width: 34, height: 34)
                        .background(SessionStyle.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(app.name)
                        .font(.subheadline)
                        .lineLimit(1)
                    if app.isActive {
                        Text("In front")
                            .font(.caption)
                            .foregroundStyle(SessionStyle.accent)
                    } else if app.isHidden {
                        Text("Hidden")
                            .font(.caption)
                            .foregroundStyle(SessionStyle.secondaryText)
                    }
                }

                Spacer(minLength: 8)

                if app.isActive {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(SessionStyle.accent)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A Mac-wide command offered above the app list: its button, and what it does to
/// the Mac.
private struct MacShortcut: Identifiable {
    let id: String
    let title: String
    let symbol: String
    /// The actions drive a `ClientSession`, which lives on the main actor.
    let action: @MainActor () -> Void

    static func all(for session: ClientSession) -> [MacShortcut] {
        [
            MacShortcut(id: "desktop", title: "Desktop", symbol: "macwindow.on.rectangle") {
                session.triggerSystemAction(.showDesktop)
            },
            MacShortcut(id: "mission-control", title: "Mission Control", symbol: "square.grid.2x2") {
                session.triggerSystemAction(.missionControl)
            },
            MacShortcut(id: "spotlight", title: "Spotlight", symbol: "magnifyingglass") {
                session.keyTap(.space, modifiers: .command)
            },
            // The Mac's screenshot toolbar, on the same keys as the key bar.
            MacShortcut(id: "screenshot", title: "Screenshot", symbol: "camera.viewfinder") {
                session.keyTap(.key5, modifiers: [.command, .shift])
            },
        ]
    }
}
