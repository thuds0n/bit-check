import SwiftUI

@main
struct BitCheckApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 980, minHeight: 480)
        }
        // Wide enough for every default table column beside the inspector.
        .defaultSize(width: 1_240, height: 720)
        // The menu bar already names the app. The window keeps its title for the
        // Window menu and VoiceOver.
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands { BitCheckCommands() }
    }
}

/// Menu commands for the key window. Items are disabled when no Bit Check
/// window is key, or when they do not apply to its current state.
private struct BitCheckCommands: Commands {
    @FocusedObject private var viewModel: ValidationViewModel?
    @FocusedValue(\.showsInspector) private var showsInspector

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Divider()
            Button("Add Files…") { viewModel?.pickFiles() }
                .keyboardShortcut("o")
                .disabled(!canChangeQueue)
            Button("Add Folder…") { viewModel?.pickFolder() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(!canChangeQueue)
            Button("Remove from List") { viewModel?.removeSelected() }
                .disabled(!canChangeQueue || !hasSelection)
            Button("Clear List") { viewModel?.clearQueue() }
                .keyboardShortcut(.delete, modifiers: [.command, .option])
                .disabled(!canChangeQueue || !hasFiles)
            Divider()
            Button("Analyse") { viewModel?.startValidation() }
                .keyboardShortcut("r")
                .disabled(viewModel?.hasUnfinishedFiles != true)
            Button("Analyse Selected") { viewModel?.analyseSelected() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!canChangeQueue || !hasSelection)
            Button("Analyse All Again") { viewModel?.analyseAllAgain() }
                .disabled(!canChangeQueue || !hasFiles)
            Button("Cancel") { viewModel?.cancelWork() }
                .keyboardShortcut(".")
                .disabled(viewModel == nil || canChangeQueue || viewModel?.isCancelling == true)
            Divider()
            Button("View Spectrogram") { viewModel?.showSelectedSpectrogram() }
                .keyboardShortcut("y")
                .disabled(viewModel?.canShowSpectrogram != true)
            Button("Show in Finder") { viewModel?.showSelectedInFinder() }
                .keyboardShortcut("r", modifiers: [.command, .option])
                .disabled(!hasSelection)
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Find") { viewModel?.isSearchPresented = true }
                .keyboardShortcut("f")
                .disabled(!hasFiles)
        }
        CommandGroup(before: .toolbar) {
            Button(showsInspector?.wrappedValue == true ? "Hide Inspector" : "Show Inspector") {
                showsInspector?.wrappedValue.toggle()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(showsInspector == nil)
            Menu("Filter") {
                FilterPickers(filter: Binding(
                    get: { viewModel?.filter ?? ResultFilter() },
                    set: { viewModel?.filter = $0 }
                ))
                .disabled(!hasFiles)
            }
            Button("Clear Search and Filters") { viewModel?.filter = ResultFilter() }
                .keyboardShortcut("0", modifiers: [.command, .option])
                .disabled(viewModel?.filter.isActive != true)
            Divider()
        }
    }

    private var canChangeQueue: Bool { viewModel?.canChangeQueue == true }
    private var hasSelection: Bool { viewModel?.selectedResults.isEmpty == false }
    private var hasFiles: Bool { viewModel?.queuedFiles.isEmpty == false }
}
