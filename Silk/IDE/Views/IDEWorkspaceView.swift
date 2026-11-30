import SwiftUI
import UniformTypeIdentifiers

/// Three-pane IDE shell:
///
/// - Wide/regular layouts put the editor beside a vertically split inspector.
/// - Narrow layouts stack the editor above a tabbed inspector.
/// - The divider is draggable in both axes; the layout mode can be overridden
///   from the header menu (portrait users often prefer one or the other).
struct IDEWorkspaceView: View {
    @Environment(IDEStore.self) private var store
    @AppStorage(IDEPreferences.paneAxis) private var paneAxisPreference = SplitAxisPreference.automatic.rawValue

    @State private var editorFraction: CGFloat = 0.60
    @State private var variableFraction: CGFloat = 0.46
    @State private var compactSection: InspectorSection = .variables
    @State private var fileError: String?

    var body: some View {
        @Bindable var store = store

        GeometryReader { proxy in
            let mode = layoutMode(for: proxy.size)

            Group {
                switch mode {
                case .sideBySide:
                    ResizableSplit(
                        axis: .horizontal,
                        fraction: $editorFraction,
                        leadingMinimum: 330,
                        trailingMinimum: 280
                    ) {
                        CodeEditorPane(showsOptionsMenu: false)
                    } trailing: {
                        InspectorPane(
                            isCompact: false,
                            layout: mode,
                            variableFraction: $variableFraction,
                            compactSection: $compactSection
                        )
                    }

                case .stacked:
                    ResizableSplit(
                        axis: .vertical,
                        fraction: $editorFraction,
                        leadingMinimum: 220,
                        trailingMinimum: 230
                    ) {
                        CodeEditorPane(showsOptionsMenu: true)
                    } trailing: {
                        InspectorPane(
                            isCompact: true,
                            layout: mode,
                            variableFraction: $variableFraction,
                            compactSection: $compactSection
                        )
                    }
                }
            }
        }
        .background(IDEPalette.backdrop)
        .background(alignment: .top) {
            IDEPalette.header
                .frame(height: 42)
                .background(IDEPalette.header, ignoresSafeAreaEdges: .top)
        }
        .background(alignment: .topLeading) {
            if store.usesLiveRuntime {
                PyodideHostView(engine: store.engine)
                    .frame(width: 1, height: 1)
                    .opacity(0.02)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .preferredColorScheme(.dark)
        .fileImporter(
            isPresented: $store.isPresentingOpenDocument,
            allowedContentTypes: [.pythonFile, .plainText],
            allowsMultipleSelection: false
        ) { result in
            handleOpen(result)
        }
        .fileExporter(
            isPresented: $store.isPresentingSaveDocument,
            // Defer reading `store.source` until Save is presented so typing
            // does not invalidate `IDEWorkspaceView` on every keystroke.
            document: store.isPresentingSaveDocument ? PythonDocument(text: store.source) : nil,
            contentType: .pythonFile,
            defaultFilename: store.documentName
        ) { result in
            handleSave(result)
        }
        .sheet(isPresented: $store.isPresentingWorkspaceFiles) {
            FileWorkspaceView()
        }
        .sheet(isPresented: $store.isPresentingPrivacyPolicy) {
            PrivacyPolicyView()
        }
        .alert("File Error", isPresented: Binding(
            get: { (fileError ?? store.documentError) != nil },
            set: {
                if !$0 {
                    fileError = nil
                    store.documentError = nil
                }
            }
        )) {
            Button("OK", role: .cancel) {
                fileError = nil
                store.documentError = nil
            }
        } message: {
            Text(fileError ?? store.documentError ?? "")
        }
    }

    private func layoutMode(for size: CGSize) -> WorkspaceLayout {
        switch SplitAxisPreference(rawValue: paneAxisPreference) ?? .automatic {
        case .stacked:
            return .stacked
        case .sideBySide:
            return size.width >= 560 ? .sideBySide : .stacked
        case .automatic:
            return (size.width >= 700 && size.height >= 480) ? .sideBySide : .stacked
        }
    }

    private func handleOpen(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }

            do {
                let text = try DocumentBookmarkStore.readUTF8(from: url)
                store.loadDocument(text: text, name: url.lastPathComponent, url: url)
            } catch {
                fileError = error.localizedDescription
            }

        case .failure(let error):
            fileError = error.localizedDescription
        }
    }

    private func handleSave(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            store.markDocumentSaved(name: url.lastPathComponent, url: url)
        case .failure(let error):
            fileError = error.localizedDescription
        }
    }
}

/// Top-right overflow menu hosting file actions, editor settings, layout picker,
/// overflow variable actions, and kernel controls. Embedded directly into the
/// single top panel header row to maximize workspace height.
struct IDEOptionsMenu: View {
    @Environment(IDEStore.self) private var store
    @AppStorage(IDEPreferences.paneAxis) private var paneAxisPreference = SplitAxisPreference.automatic.rawValue
    @AppStorage(IDEPreferences.autoCloseBrackets) private var autoCloseBrackets = true
    @AppStorage(IDEPreferences.autoCloseQuotes) private var autoCloseQuotes = true
    @AppStorage(IDEPreferences.autoComplete) private var autoComplete = true
    @AppStorage(IDEPreferences.autoInsertColons) private var autoInsertColons = true
    @AppStorage(IDEPreferences.autoIndent) private var autoIndent = true

    var body: some View {
        Menu {
            Section("File") {
                Button {
                    store.isPresentingOpenDocument = true
                } label: {
                    Label("Open…", systemImage: "folder")
                }

                Button {
                    store.saveDocument()
                } label: {
                    Label("Save", systemImage: "square.and.arrow.down")
                }

                Button {
                    store.isPresentingSaveDocument = true
                } label: {
                    Label("Save As…", systemImage: "square.and.arrow.down.on.square")
                }
            }

            Section("Editor") {
                // Native Toggle menu items reserve a leading checkmark
                // gutter, which indents this section away from the others.
                // Command rows carry their tick at the end of the title so
                // every item keeps the menu's normal leading inset.
                Button {
                    autoComplete.toggle()
                } label: {
                    Text(autoComplete ? "Code Suggestions  ✓" : "Code Suggestions")
                }
                .accessibilityValue(autoComplete ? "On" : "Off")

                Button {
                    autoCloseBrackets.toggle()
                } label: {
                    Text(autoCloseBrackets ? "Autocomplete ( )  ✓" : "Autocomplete ( )")
                }
                .accessibilityValue(autoCloseBrackets ? "On" : "Off")

                Button {
                    autoCloseQuotes.toggle()
                } label: {
                    Text(autoCloseQuotes ? "Autocomplete \" \"  ✓" : "Autocomplete \" \"")
                }
                .accessibilityValue(autoCloseQuotes ? "On" : "Off")

                Button {
                    autoInsertColons.toggle()
                } label: {
                    Text(autoInsertColons ? "Autocomplete :  ✓" : "Autocomplete :")
                }
                .accessibilityValue(autoInsertColons ? "On" : "Off")

                Button {
                    autoIndent.toggle()
                } label: {
                    Text(autoIndent ? "Auto-indent  ✓" : "Auto-indent")
                }
                .accessibilityValue(autoIndent ? "On" : "Off")
            }

            Section("Layout") {
                Picker("Layout", selection: $paneAxisPreference) {
                    ForEach(SplitAxisPreference.allCases) { option in
                        Label(option.title, systemImage: option.symbolName)
                            .tag(option.rawValue)
                    }
                }
            }

            if !store.hiddenVariableBarActions.isEmpty {
                Section("Variables") {
                    if store.hiddenVariableBarActions.contains(.sort) {
                        Menu {
                            Picker("Sort by", selection: Binding(
                                get: { store.variableSortOption },
                                set: { store.variableSortOption = $0 }
                            )) {
                                ForEach(VariableSortOption.allCases) { option in
                                    Text(option.title).tag(option)
                                }
                            }

                            Button {
                                store.variableSortAscending.toggle()
                            } label: {
                                Label(
                                    store.variableSortAscending ? "Ascending" : "Descending",
                                    systemImage: store.variableSortAscending ? "arrow.up" : "arrow.down"
                                )
                            }
                        } label: {
                            Label("Sort Variables", systemImage: "arrow.up.arrow.down")
                        }
                    }

                    if store.hiddenVariableBarActions.contains(.reload) {
                        Button {
                            store.refreshWorkspace()
                        } label: {
                            Label("Reload variables", systemImage: "arrow.clockwise")
                        }
                    }

                    if store.hiddenVariableBarActions.contains(.files) {
                        Button {
                            store.isPresentingWorkspaceFiles = true
                        } label: {
                            Label("Workspace Files", systemImage: "folder")
                        }
                    }
                }
            }

            Section("Kernel") {
                Button {
                    store.restartRuntime()
                } label: {
                    Label("Restart Python Runtime", systemImage: "arrow.clockwise")
                }

                Button {
                    store.clearVariables()
                } label: {
                    Label("Remove All Variables", systemImage: "trash")
                }

                Button {
                    store.clearConsole()
                } label: {
                    Label("Clear Console", systemImage: "trash")
                }

                Button {
                    store.clearPlots()
                } label: {
                    Label("Clear Plots", systemImage: "photo.on.rectangle")
                }
            }

            Section("About") {
                Button {
                    store.isPresentingPrivacyPolicy = true
                } label: {
                    Label("Privacy Policy", systemImage: "hand.raised")
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .foregroundStyle(IDEPalette.secondaryText)
        .accessibilityLabel("IDE options")
    }
}
