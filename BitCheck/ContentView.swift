import AppKit
import Accelerate
import AVFoundation
import AudioToolbox
import Combine
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var viewModel = ValidationViewModel()
    @State private var isDropTargeted = false
    @Environment(\.undoManager) private var undoManager
    @SceneStorage("showsInspector") private var showsInspector = true
    @AppStorage("resultColumns") private var columnCustomization = TableColumnCustomization<ValidationResult>()

    var body: some View {
        Group {
            if viewModel.results.isEmpty {
                emptyState
            } else {
                resultsTable
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // One drop target for the whole content area, so dropping works the
        // same way over the empty state and over a populated table.
        .contentShape(Rectangle())
        // Accepting no types while busy makes the system show that a drop
        // would do nothing.
        .onDrop(
            of: viewModel.canChangeQueue ? [UTType.fileURL.identifier] : [],
            isTargeted: $isDropTargeted
        ) { providers in
            guard viewModel.canChangeQueue else { return false }
            viewModel.handleDrop(providers: providers)
            return true
        }
        .overlay {
            if isDropTargeted, viewModel.canChangeQueue {
                Rectangle()
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            StatusBar(viewModel: viewModel)
        }
        .navigationTitle("Bit Check")
        .focusedSceneObject(viewModel)
        .onChange(of: undoManager, initial: true) { viewModel.undoManager = undoManager }
        .focusedSceneValue(\.showsInspector, $showsInspector)
        .inspector(isPresented: $showsInspector) {
            ResultInspectorView(
                results: viewModel.selectedResults,
                showSpectrogram: { url in viewModel.showSpectrogram(for: url) },
                showInFinder: { urls in viewModel.showInFinder(urls) },
                analyse: { urls in viewModel.startValidation(of: urls) },
                canAnalyse: viewModel.canChangeQueue
            )
            // With the window's minimum width, leaves room for every toolbar item.
            .inspectorColumnWidth(min: 270, ideal: 320, max: 380)
            // Declared by the inspector so the button keeps to the window's corner,
            // in the same place whether the pane is open or not.
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Spacer()
                    Button(showsInspector ? "Hide Inspector" : "Show Inspector", systemImage: "info.circle") {
                        showsInspector.toggle()
                    }
                    .help(showsInspector ? "Hide the inspector" : "Show details for the selected file")
                }
            }
        }
        .toolbar {
            // Fill the list and analyse it on the left; look closer and narrow
            // the list down on the right. Everything else is in the menu bar.
            ToolbarItem(placement: .navigation) {
                Button("Add", systemImage: "plus") {
                    viewModel.pickFiles()
                }
                .help("Add audio files or folders")
                .disabled(!viewModel.canChangeQueue)
            }
            ToolbarItem(placement: .navigation) {
                AnalyseControl(viewModel: viewModel)
            }

            ToolbarItemGroup(placement: .primaryAction) {
                Spacer()
                Button("Spectrogram", systemImage: "waveform") {
                    viewModel.showSelectedSpectrogram()
                }
                .labelStyle(.titleAndIcon)
                .help("Show the spectrogram of the selected file")
                .disabled(!viewModel.canShowSpectrogram)

                Menu {
                    FilterPickers(filter: $viewModel.filter)
                    Divider()
                    Button("Clear Search and Filters") { viewModel.filter = ResultFilter() }
                        .disabled(!viewModel.filter.isActive)
                } label: {
                    Label(
                        "Filter",
                        systemImage: viewModel.filter.hasCategoryFilter
                            ? "line.3.horizontal.decrease.circle.fill"
                            : "line.3.horizontal.decrease.circle"
                    )
                }
                .help("Show only files with a chosen verdict or integrity result")
                .accessibilityValue(viewModel.filter.categoryDescription)
                .disabled(viewModel.queuedFiles.isEmpty)
            }
            ToolbarItem(placement: .primaryAction) {
                SearchField(
                    text: $viewModel.filter.searchText,
                    isFocusRequested: $viewModel.isSearchPresented,
                    prompt: "Search"
                )
                // Fixed, and narrow enough for the smallest list: the toolbar hides
                // a field that does not fit and overlaps one that changes width.
                .frame(width: 150)
                .help("Search file names, folders and tags")
            }
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Audio Files", systemImage: "waveform")
        } description: {
            Text("Drop audio files or folders here to check whether their quality matches their format.")
        } actions: {
            Button("Add Files or Folders…") { viewModel.pickFiles() }
                .disabled(!viewModel.canChangeQueue)
        }
    }

    private var resultsTable: some View {
        Table(
            viewModel.visibleResults,
            selection: $viewModel.selection,
            sortOrder: $viewModel.sortOrder,
            columnCustomization: $columnCustomization
        ) {
            TableColumn("File", value: \.sortFileName) { item in
                Text(item.fileURL.lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.fileURL.path)
            }
            .width(min: 130, ideal: 230)
            .customizationID("file")
            .disabledCustomizationBehavior(.visibility)

            TableColumn("Folder", value: \.sortFolder) { item in
                Text(item.folderText)
                    .lineLimit(1)
                    // The nearest folder says the most.
                    .truncationMode(.head)
                    .help(item.fileURL.deletingLastPathComponent().path)
            }
            .width(min: 90, ideal: 160)
            .customizationID("folder")
            .defaultVisibility(.hidden)

            TableColumn("Artist", value: \.sortArtist) { item in
                Text(item.tags.artist ?? "—")
                    .lineLimit(1)
                    .help(item.tags.artist ?? "")
            }
            .width(min: 90, ideal: 150)
            .customizationID("artist")
            .defaultVisibility(.hidden)

            TableColumn("Album", value: \.sortAlbum) { item in
                Text(item.tags.album ?? "—")
                    .lineLimit(1)
                    .help(item.tags.album ?? "")
            }
            .width(min: 90, ideal: 160)
            .customizationID("album")
            .defaultVisibility(.hidden)

            TableColumn("Format", value: \.formatSortKey) { item in
                Text(item.formatText)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .width(min: 112, ideal: 140)
            .customizationID("format")

            TableColumn("Estimated Source", value: \.sourceSortKey) { item in
                Text(item.shortSourceText)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(item.sourceText)
            }
            .width(min: 125, ideal: 130)
            .customizationID("source")

            TableColumn("Verdict", value: \.outcome) { item in
                StatusLabel(
                    text: item.outcome.label,
                    symbolName: item.outcome.symbolName,
                    tone: item.outcome.tone
                )
                .help(item.outcomeDetail)
            }
            .width(min: 168, ideal: 175)
            .customizationID("verdict")

            TableColumn("Integrity", value: \.integrity) { item in
                StatusLabel(
                    text: item.integrity.shortLabel,
                    symbolName: item.integrity.symbolName,
                    tone: item.integrity.tone
                )
                .help(item.integrity.tooltip)
            }
            .width(min: 145, ideal: 150)
            .customizationID("integrity")

            TableColumn("Cutoff", value: \.sortCutoffHz) { item in
                Text(item.cutoffText)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .width(min: 65, ideal: 80)
            .customizationID("cutoff")
            .defaultVisibility(.hidden)

            TableColumn("Confidence Score", value: \.sortConfidencePercent) { item in
                Text(item.confidenceText)
                    .monospacedDigit()
                    .lineLimit(1)
                    .help(ResultInspection.scoreNote)
            }
            .width(min: 115, ideal: 120)
            .customizationID("confidence")
            .defaultVisibility(.hidden)
        }
        .contextMenu(forSelectionType: ValidationResult.ID.self) { ids in
            let urls = viewModel.fileURLs(for: ids)
            if !urls.isEmpty {
                Button("View Spectrogram") {
                    if let url = urls.first { viewModel.showSpectrogram(for: url) }
                }
                .disabled(urls.count != 1)
                Button("Show in Finder") { viewModel.showInFinder(urls) }
                Divider()
                Button("Copy") { viewModel.copyRows(ids) }
                Button("Copy File Paths") { viewModel.copyPaths(ids) }
                Divider()
                Button("Analyse Selected") { viewModel.startValidation(of: urls) }
                    .disabled(!viewModel.canChangeQueue)
                Button("Remove from List") { viewModel.remove(ids) }
                    .disabled(!viewModel.canChangeQueue)
            }
        } primaryAction: { ids in
            let urls = viewModel.fileURLs(for: ids)
            if urls.count == 1 { viewModel.showSpectrogram(for: urls[0]) }
        }
        .onKeyPress(.space) {
            guard viewModel.canShowSpectrogram else { return .ignored }
            viewModel.showSelectedSpectrogram()
            return .handled
        }
        .onDeleteCommand { viewModel.removeSelected() }
        .onCopyCommand {
            let text = viewModel.copyText(for: viewModel.selection)
            return text.isEmpty ? [] : [NSItemProvider(object: text as NSString)]
        }
        .overlay {
            if viewModel.visibleResults.isEmpty {
                ContentUnavailableView {
                    Label("No Matching Files", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("No file in the list matches the search and filters.")
                } actions: {
                    Button("Clear Search and Filters") { viewModel.filter = ResultFilter() }
                }
            }
        }
    }
}

/// The system's search field as an ordinary toolbar item. `searchable` always
/// puts its field last, over the inspector, but search belongs to the list and
/// the corner to the inspector's button.
private struct SearchField: NSViewRepresentable {
    @Binding var text: String
    /// Set to move the keyboard to the field; cleared once it has moved.
    @Binding var isFocusRequested: Bool
    let prompt: String

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = prompt
        field.setAccessibilityLabel("Search files, folders and tags")
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text { field.stringValue = text }
        guard isFocusRequested else { return }
        // After this update, which must not change state itself.
        Task { @MainActor in
            field.window?.makeFirstResponder(field)
            isFocusRequested = false
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            text.wrappedValue = field.stringValue
        }
    }
}

/// Starts or stops work. While files are waiting, a click analyses them and the
/// arrow offers the rest; once every file has a result, a click opens the menu.
private struct AnalyseControl: View {
    @ObservedObject var viewModel: ValidationViewModel

    var body: some View {
        if viewModel.isRunning || viewModel.isImporting {
            Button("Cancel", systemImage: "stop.fill", role: .cancel) {
                viewModel.cancelWork()
            }
            .labelStyle(.titleAndIcon)
            .help(viewModel.isImporting ? "Stop adding files" : "Stop, and keep every finished result")
            .disabled(viewModel.isCancelling)
        } else if viewModel.hasUnfinishedFiles {
            Menu {
                moreActions
            } label: {
                label
            } primaryAction: {
                viewModel.startValidation()
            }
            .labelStyle(.titleAndIcon)
            .help("Analyse the files that have no result yet")
        } else {
            Menu {
                moreActions
            } label: {
                label
            }
            .labelStyle(.titleAndIcon)
            .help(viewModel.queuedFiles.isEmpty ? "Add files to analyse them" : "Every file has a result")
            .disabled(viewModel.queuedFiles.isEmpty || !viewModel.canChangeQueue)
        }
    }

    private var label: some View { Label("Analyse", systemImage: "play.fill") }

    /// Repeating an analysis and choosing its depth.
    @ViewBuilder private var moreActions: some View {
        Button("Analyse Selected") { viewModel.analyseSelected() }
            .disabled(!viewModel.canChangeQueue || viewModel.selectedResults.isEmpty)
        Button("Analyse All Again") { viewModel.analyseAllAgain() }
            .disabled(!viewModel.canChangeQueue || viewModel.queuedFiles.isEmpty)
        Divider()
        Toggle("Full-Stream Technical Checks", isOn: $viewModel.deepAnalysisEnabled)
    }
}

/// The verdict and integrity filters, shared by the toolbar and the View menu.
struct FilterPickers: View {
    @Binding var filter: ResultFilter

    var body: some View {
        Toggle("Needs Review", isOn: $filter.needsReview)
        Picker("Verdict", selection: $filter.verdict) {
            ForEach(VerdictFilter.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .pickerStyle(.inline)
        Picker("Integrity", selection: $filter.integrity) {
            ForEach(IntegrityFilter.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .pickerStyle(.inline)
    }
}

private struct ShowsInspectorKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

extension FocusedValues {
    /// Whether the key window shows its inspector, for the View menu.
    var showsInspector: Binding<Bool>? {
        get { self[ShowsInspectorKey.self] }
        set { self[ShowsInspectorKey.self] = newValue }
    }
}

/// A coloured symbol beside plain text. The symbol and the words carry the
/// meaning; colour only repeats it.
private struct StatusLabel: View {
    let text: String
    let symbolName: String
    let tone: ResultTone
    @Environment(\.backgroundProminence) private var backgroundProminence

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbolName)
                .foregroundStyle(
                    // On a selected row the accent colour is the background.
                    backgroundProminence == .increased ? AnyShapeStyle(.primary) : AnyShapeStyle(tone.colour)
                )
                // A fixed height keeps rows even whatever the symbol.
                .frame(width: 16, height: 14)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(tone == .neutral ? .secondary : .primary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Batch state on the left; the list's totals, or spectrogram rendering while
/// there is any, on the right.
private struct StatusBar: View {
    @ObservedObject var viewModel: ValidationViewModel

    var body: some View {
        HStack(spacing: 10) {
            if viewModel.isRunning, viewModel.totalCount > 0 {
                ProgressView(value: Double(viewModel.completedCount), total: Double(viewModel.totalCount))
                    .frame(width: 100)
                    .accessibilityLabel("Analysis progress")
                    .accessibilityValue("\(viewModel.completedCount) of \(viewModel.totalCount) files")
            } else if viewModel.isImporting {
                ProgressView()
                    .accessibilityLabel("Adding files")
            }
            Text(viewModel.batchStatus)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(viewModel.batchStatus)
                // Measured first, so the totals can use all the width left over.
                .layoutPriority(1)
            Spacer(minLength: 0)
            if let status = viewModel.spectrogramStatus {
                spectrogram(status)
            } else if !viewModel.results.isEmpty {
                totals
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .controlSize(.small)
        .padding(.horizontal, 12)
        .frame(height: 26)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private var totals: some View {
        let summary = BatchSummary(
            outcomes: viewModel.outcomes,
            visibleCount: viewModel.visibleResults.count
        )
        return ViewThatFits(in: .horizontal) {
            Text(summary.text())
            Text(summary.text(limit: 4))
            Text(summary.text(limit: 2))
            Text(summary.countText)
        }
        .lineLimit(1)
        .monospacedDigit()
        .help(summary.text())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary.text())
    }

    @ViewBuilder
    private func spectrogram(_ status: SpectrogramStatus) -> some View {
        switch status {
        case .rendering:
            ProgressView()
                .accessibilityHidden(true)
            Text(status.text)
                .lineLimit(1)
                .truncationMode(.middle)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(status.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(status.text)
            Button("Dismiss", systemImage: "xmark.circle.fill") {
                viewModel.dismissSpectrogramError()
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.plain)
            .help("Dismiss this message")
        }
    }
}

/// Details for the selected result. All wording and formatting comes from
/// `ResultInspection`; this view only lays it out.
private struct ResultInspectorView: View {
    let results: [ValidationResult]
    let showSpectrogram: (URL) -> Void
    let showInFinder: ([URL]) -> Void
    let analyse: ([URL]) -> Void
    let canAnalyse: Bool

    // Kept outside the form, which is rebuilt for each file.
    @AppStorage("inspectorShowsTags") private var showsTags = false
    @AppStorage("inspectorShowsFile") private var showsFile = false
    @AppStorage("inspectorShowsBandwidth") private var showsBandwidth = false
    @AppStorage("inspectorShowsEvidence") private var showsEvidence = false

    var body: some View {
        if results.count == 1, let result = results.first {
            details(for: result, inspection: ResultInspection(result: result))
        } else if results.isEmpty {
            ContentUnavailableView(
                "No Selection",
                systemImage: "info.circle",
                description: Text("Select a file to see its details.")
            )
        } else {
            overview(SelectionSummary(results: results))
        }
    }

    /// Totals for several selected files.
    private func overview(_ summary: SelectionSummary) -> some View {
        Form {
            Section {
                Text("\(BatchSummary.files(results.count)) selected")
                    .font(.headline)
                HStack {
                    Button("Analyse Selected") { analyse(results.map(\.fileURL)) }
                        .disabled(!canAnalyse)
                    Button("Show in Finder") { showInFinder(results.map(\.fileURL)) }
                }
                .controlSize(.small)
            }
            counts("Verdict", summary.verdicts)
            counts("Integrity", summary.integrity, note: "Each file counts once, under its most serious finding.")
        }
        .formStyle(.grouped)
    }

    private func counts(_ title: String, _ counts: [SelectionSummary.Count], note: String? = nil) -> some View {
        Section {
            ForEach(counts) { count in
                LabeledContent {
                    Text(count.files, format: .number)
                        .monospacedDigit()
                } label: {
                    StatusLabel(text: count.label, symbolName: count.symbolName, tone: count.tone)
                }
            }
        } header: {
            Text(title)
        } footer: {
            if let note { Text(note) }
        }
    }

    /// The artwork beside the names that identify the file. The file name leads,
    /// because the verdict is about the file and tags can be wrong. Long names
    /// are cut off so that the verdict stays in view.
    private func identity(of result: ValidationResult) -> some View {
        HStack(alignment: .top, spacing: 10) {
            if result.tags.hasArtwork {
                ArtworkView(file: result.fileURL, container: result.knownStream?.containerTypeID)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(result.fileURL.lastPathComponent)
                    .font(.headline)
                    .lineLimit(3)
                    .truncationMode(.middle)
                    .help(result.fileURL.lastPathComponent)
                Group {
                    if let title = result.tags.title { Text(title).help(title) }
                    if let artist = result.tags.artist { Text(artist).help(artist) }
                }
                .font(.callout)
                .lineLimit(1)
                Text(result.formatDetailText)
                    .font(.callout)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .textSelection(.enabled)
        }
    }

    private func details(for result: ValidationResult, inspection: ResultInspection) -> some View {
        Form {
            Section {
                identity(of: result)
                Label {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(inspection.headline)
                            .fontWeight(.medium)
                        if let explanation = inspection.explanation {
                            Text(explanation)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .textSelection(.enabled)
                } icon: {
                    Image(systemName: inspection.symbolName)
                        .foregroundStyle(inspection.tone.colour)
                        .accessibilityHidden(true)
                }
                HStack {
                    Button("View Spectrogram") { showSpectrogram(result.fileURL) }
                    Button("Show in Finder") { showInFinder([result.fileURL]) }
                }
                .controlSize(.small)
            }

            if !inspection.source.isEmpty {
                Section("Estimated Source") {
                    ForEach(inspection.source, content: InspectionRowView.init)
                }
            }

            Section("Integrity") {
                if let integrityStatus = inspection.integrityStatus {
                    Text(integrityStatus)
                        .foregroundStyle(.secondary)
                }
                ForEach(inspection.findings) { finding in
                    FindingRow(finding: finding)
                }
                ForEach(inspection.levels, content: InspectionRowView.init)
            }

            Section {
                rows("Tags", inspection.tags, isExpanded: $showsTags)
                rows("File", inspection.stream, isExpanded: $showsFile)
                rows("Measured Bandwidth", inspection.bandwidth, isExpanded: $showsBandwidth)
                rows("Detailed Evidence", inspection.evidence, isExpanded: $showsEvidence)
            }
        }
        .formStyle(.grouped)
        .id(result.id)
    }

    @ViewBuilder
    private func rows(
        _ title: String, _ rows: [ResultInspection.Row], isExpanded: Binding<Bool>
    ) -> some View {
        if !rows.isEmpty {
            DisclosureGroup(isExpanded: isExpanded) {
                ForEach(rows, content: InspectionRowView.init)
            } label: {
                // On its own, only the small arrow responds to a click.
                Text(title)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation { isExpanded.wrappedValue.toggle() } }
            }
        }
    }
}

/// A file's cover, read when the file is selected. Its space is taken from the
/// start, so nothing around it moves when it arrives.
private struct ArtworkView: View {
    let file: URL
    let container: AudioFileTypeID?
    @State private var image: CGImage?
    @State private var hasFailed = false
    @Environment(\.displayScale) private var displayScale

    private static let side = 64.0

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: displayScale)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                RoundedRectangle(cornerRadius: 6)
                    .fill(.quaternary)
                    .overlay {
                        if hasFailed {
                            Image(systemName: "photo").foregroundStyle(.secondary)
                        }
                    }
            }
        }
        .frame(width: Self.side, height: Self.side)
        .accessibilityElement()
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel(hasFailed ? "Album artwork, unreadable" : "Album artwork")
        .help(hasFailed ? "The artwork could not be read" : "")
        .task {
            let artwork = await TagReader.artwork(
                of: file, container: container, maxPixels: Int(Self.side * displayScale)
            )
            guard !Task.isCancelled else { return }
            image = artwork
            hasFailed = artwork == nil
        }
    }
}

private struct InspectionRowView: View {
    let row: ResultInspection.Row

    var body: some View {
        LabeledContent {
            Text(row.value)
                .monospacedDigit()
                .textSelection(.enabled)
        } label: {
            Text(row.label)
            if let note = row.note {
                Text(note)
            }
        }
    }
}

private struct FindingRow: View {
    let finding: IntegrityFinding

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(finding.heading)
                    .fontWeight(.medium)
                Text(finding.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .textSelection(.enabled)
        } icon: {
            Image(systemName: finding.symbolName)
                .foregroundStyle(finding.tone.colour)
                .accessibilityHidden(true)
        }
    }
}

/// One frequency scale's image, with the level behind every pixel.
struct SpectrogramPlot {
    let image: NSImage
    /// One byte per pixel, row 0 at the top: 0 is −120 dBFS and 255 is 0 dBFS.
    let levels: Data
    let width: Int
    let height: Int

    /// The level at a position given as fractions from the top left.
    func decibels(x: Double, y: Double) -> Double {
        let column = min(width - 1, max(0, Int(x * Double(width))))
        let row = min(height - 1, max(0, Int(y * Double(height))))
        return (Double(levels[levels.startIndex + row * width + column]) / 255 - 1) * SpectrogramRenderer.rangeDB
    }
}

struct SpectrogramPresentation {
    let fileURL: URL
    let logPlot: SpectrogramPlot
    let linearPlot: SpectrogramPlot
    /// Format and bitrate, as the results table words them.
    let formatText: String
    let sampleRateHz: Int
    let channelCount: Int
    let durationSeconds: Double

    var subtitle: String {
        var parts = [
            formatText,
            SpectrogramAxes.frequencyText(Double(sampleRateHz)),
            SpectrogramAxes.timeText(durationSeconds),
        ]
        if channelCount > 1 { parts.append("Channel 1 of \(channelCount)") }
        return parts.joined(separator: " · ")
    }

    /// The plot in words, for VoiceOver.
    func summary(_ cutoff: SpectrogramCutoff) -> String {
        let nyquist = SpectrogramAxes.frequencyText(Double(sampleRateHz) / 2)
        let length = Duration.seconds(durationSeconds.rounded())
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
        return "\(length), up to \(nyquist). \(cutoff.summary)"
    }
}

/// What an analysis says about the file's cutoff.
nonisolated enum SpectrogramCutoff: Equatable, Sendable {
    case notAnalysed
    /// Nothing was measured, or the verdict finds no sign of a lossy cutoff, so
    /// a line would point at the natural edge of the recording.
    case none
    case detected(hz: Double)

    init(outcome: ResultOutcome, isAnalysed: Bool, cutoffHz: Double?) {
        if !isAnalysed {
            self = .notAnalysed
        } else if let cutoffHz, cutoffHz > 0, outcome != .noLossyTrace {
            self = .detected(hz: cutoffHz)
        } else {
            self = .none
        }
    }

    var hz: Double? {
        if case .detected(let hz) = self { return hz }
        return nil
    }

    var summary: String {
        switch self {
        case .notAnalysed: return "Not analysed yet."
        case .none: return "No lossy cutoff detected."
        case .detected(let hz): return "Detected cutoff at \(Self.text(hz))."
        }
    }

    static func text(_ hz: Double) -> String { String(format: "%.1f kHz", hz / 1_000) }
}

nonisolated enum SpectrogramScale: String, CaseIterable, Sendable {
    case linear, logarithmic

    var label: String { self == .linear ? "Linear" : "Log" }
}

/// Values to mark along one axis, lowest first.
nonisolated struct SpectrogramTicks: Equatable, Sendable {
    var labelled: [Double]
    /// Shorter marks between the labels.
    var minor: [Double]
}

/// Where frequencies and times fall on the plot, and which ones to label.
nonisolated struct SpectrogramAxes: Sendable {
    static let lowestLogHz = 20.0
    /// Least distance between the centres of two frequency labels.
    static let labelPitch = 13.0
    /// How far the top label may rise to clear the one below it.
    static let topLabelRise = 10.0
    /// Least distance from a minor mark to the end of its axis.
    private static let minorClearance = 4.0

    let scale: SpectrogramScale
    let nyquistHz: Double
    let durationSeconds: Double

    /// Distance from the top of the plot, 0…1. The renderer places its rows
    /// with the same function, so the image and the axis cannot disagree.
    func fraction(hz: Double) -> Double {
        let share: Double
        switch scale {
        case .linear: share = hz / nyquistHz
        case .logarithmic: share = log(max(hz, Self.lowestLogHz) / Self.lowestLogHz) / log(nyquistHz / Self.lowestLogHz)
        }
        return 1 - min(1, max(0, share))
    }

    func hz(fraction: Double) -> Double {
        let share = 1 - min(1, max(0, fraction))
        switch scale {
        case .linear: return share * nyquistHz
        case .logarithmic: return Self.lowestLogHz * pow(nyquistHz / Self.lowestLogHz, share)
        }
    }

    /// Round frequencies that fit the height, between the ends of the range,
    /// which always have a label.
    func frequencyTicks(height: Double) -> SpectrogramTicks {
        let lowest: Double
        let candidates: [Double]
        let minor: [Double]
        switch scale {
        case .linear:
            let steps: [(step: Double, minor: Double)] = [
                (500, 100), (1_000, 500), (2_000, 1_000), (5_000, 1_000), (10_000, 2_000), (20_000, 5_000),
                (50_000, 10_000),
            ]
            let (step, minorStep) = steps.first { $0.step / nyquistHz * height >= 32 } ?? (nyquistHz, nyquistHz)
            lowest = 0
            candidates = Array(stride(from: step, to: nyquistHz, by: step))
            minor = Array(stride(from: minorStep, to: nyquistHz, by: minorStep))
        case .logarithmic:
            lowest = Self.lowestLogHz
            // Most useful first. Lossy cutoffs mostly fall from 15 to 20 kHz.
            candidates = [20_000, 10_000, 5_000, 2_000, 1_000, 500, 200, 100, 50, 50_000, 15_000]
            minor = [10, 100, 1_000, 10_000, 100_000].flatMap { decade in (1...9).map { Double($0) * decade } }
        }
        func distance(_ a: Double, _ b: Double) -> Double { abs(fraction(hz: a) - fraction(hz: b)) * height }
        var labelled = [lowest, nyquistHz]
        for hz in candidates where hz > lowest && hz < nyquistHz {
            // The top label can rise out of the way, so it needs less room.
            let clearsTop = distance(hz, nyquistHz) >= Self.labelPitch - Self.topLabelRise
            if clearsTop, labelled.allSatisfy({ $0 == nyquistHz || distance(hz, $0) >= Self.labelPitch + 3 }) {
                labelled.append(hz)
            }
        }
        return SpectrogramTicks(
            labelled: labelled.sorted(),
            minor: minor.filter {
                $0 > lowest && $0 < nyquistHz && !labelled.contains($0)
                    && distance($0, nyquistHz) >= Self.minorClearance
            }
        )
    }

    /// How far above its tick the top label sits to clear the one below.
    func topLabelOffset(_ labelled: [Double], height: Double) -> Double {
        guard let next = labelled.dropLast().last else { return 0 }
        return min(Self.topLabelRise, max(0, Self.labelPitch - fraction(hz: next) * height))
    }

    /// Round times that fit the width, between the start and the exact end.
    /// The first and last labels sit inside the plot's edges.
    func timeTicks(width: Double) -> SpectrogramTicks {
        guard durationSeconds > 0 else { return SpectrogramTicks(labelled: [0], minor: []) }
        let steps: [(step: Double, minor: Double)] = [
            (0.1, 0.02), (0.2, 0.05), (0.5, 0.1), (1, 0.2), (2, 0.5), (5, 1), (10, 2), (15, 5), (30, 10), (60, 15),
            (120, 30), (300, 60), (600, 120), (900, 300), (1_800, 600), (3_600, 900), (7_200, 1_800),
            (14_400, 3_600), (21_600, 3_600), (43_200, 10_800), (86_400, 21_600),
        ]
        // From the centre of a label to the far side of one inside an edge, at
        // no more than 7 points a character.
        func room(_ step: Double) -> Double { Double(timeLabel(durationSeconds, step: step).count) * 7 * 1.5 + 8 }
        let (step, minorStep) = steps.first { $0.step / durationSeconds * width >= max(70, room($0.step)) }
            ?? (durationSeconds, durationSeconds)

        func multiples(of interval: Double) -> [Double] {
            (0...Int(durationSeconds / interval)).map { Double($0) * interval }
        }
        let end = timeLabel(durationSeconds, step: step)
        var labelled = multiples(of: step).filter {
            (durationSeconds - $0) / durationSeconds * width >= room(step) && timeLabel($0, step: step) != end
        }
        if labelled.first != 0 { labelled.insert(0, at: 0) }
        if timeLabel(0, step: step) != end { labelled.append(durationSeconds) }
        return SpectrogramTicks(labelled: labelled, minor: multiples(of: minorStep).filter { time in
            (durationSeconds - time) / durationSeconds * width >= Self.minorClearance
                && labelled.allSatisfy { abs($0 - time) > minorStep / 10 }
        })
    }

    /// A time as its axis words it: in tenths when labels are closer than a
    /// second, or when rounding a length would misplace it between close labels.
    private func timeLabel(_ time: Double, step: Double) -> String {
        let isWhole = (time * 10).rounded() == time.rounded() * 10
        return Self.timeText(time, tenths: step < 1 || (step < 5 && !isWhole))
    }

    /// The wording of a set of labelled times, whose second one is their step.
    func timeLabels(_ labelled: [Double]) -> [String] {
        labelled.map { timeLabel($0, step: labelled.dropFirst().first ?? 1) }
    }

    /// The unit at the head of the frequency axis, for `frequencyLabel`.
    var frequencyUnit: String { scale == .linear ? "kHz" : "Hz" }

    /// A frequency without its unit: 22.05 on the linear scale, 22.05k on the log one.
    func frequencyLabel(_ hz: Double) -> String {
        if scale == .logarithmic, hz < 1_000 { return "\(Int(hz.rounded()))" }
        let thousands = (hz / 1_000).formatted(.number.precision(.fractionLength(0...3)).grouping(.never))
        return scale == .linear ? thousands : thousands + "k"
    }

    static func frequencyText(_ hz: Double) -> String {
        guard hz >= 1_000 else { return "\(Int(hz.rounded())) Hz" }
        return (hz / 1_000).formatted(.number.precision(.fractionLength(0...2)).grouping(.never)) + " kHz"
    }

    /// A level as drawn, whose lowest value stands for anything quieter.
    static func levelText(_ decibels: Double) -> String {
        let level = Int(-decibels.rounded())
        if level >= Int(SpectrogramRenderer.rangeDB) { return "below −\(level) dBFS" }
        return (level > 0 ? "−\(level)" : "0") + " dBFS"
    }

    /// Minutes and seconds, with hours when there are any and tenths when asked.
    static func timeText(_ seconds: Double, tenths: Bool = false) -> String {
        let total = max(0, tenths ? (seconds * 10).rounded() / 10 : seconds.rounded())
        let whole = Int(total)
        let end = tenths
            ? String(format: "%04.1f", total - Double(whole / 60 * 60))
            : String(format: "%02d", whole % 60)
        return whole >= 3_600
            ? String(format: "%d:%02d:", whole / 3_600, whole / 60 % 60) + end
            : "\(whole / 60):" + end
    }
}

private struct SpectrogramDetailView: View {
    let presentation: SpectrogramPresentation
    /// Arrives or changes when the file is analysed after the window opens.
    let cutoffUpdates: AnyPublisher<SpectrogramCutoff, Never>
    @State private var cutoff = SpectrogramCutoff.notAnalysed
    @AppStorage("spectrogramScale") private var scale = SpectrogramScale.linear
    @AppStorage("spectrogramShowsCutoff") private var showsCutoff = true
    @AppStorage("spectrogramShowsGrid") private var showsGrid = false

    private static let margins = EdgeInsets(top: 34, leading: 56, bottom: 30, trailing: 70)

    private var axes: SpectrogramAxes {
        SpectrogramAxes(
            scale: scale,
            nyquistHz: Double(presentation.sampleRateHz) / 2,
            durationSeconds: presentation.durationSeconds
        )
    }

    private var plot: SpectrogramPlot { scale == .linear ? presentation.linearPlot : presentation.logPlot }
    private var visibleCutoffHz: Double? { showsCutoff ? cutoff.hz : nil }

    var body: some View {
        GeometryReader { proxy in
            let margins = Self.margins
            let size = CGSize(
                width: max(1, (proxy.size.width - margins.leading - margins.trailing).rounded(.down)),
                height: max(1, (proxy.size.height - margins.top - margins.bottom).rounded(.down))
            )
            ZStack(alignment: .topLeading) {
                Image(nsImage: plot.image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size.width, height: size.height)
                    .overlay {
                        SpectrogramMarks(axes: axes, showsGrid: showsGrid, cutoffHz: visibleCutoffHz)
                    }
                    .overlay {
                        SpectrogramReadout(axes: axes, plot: plot)
                    }
                    .offset(x: margins.leading, y: margins.top)
                SpectrogramAxisLabels(axes: axes, plotFrame: CGRect(
                    origin: CGPoint(x: margins.leading, y: margins.top), size: size
                ))
            }
        }
        .background(.black)
        // The window takes its own minimum from this.
        .frame(minWidth: 640, minHeight: 340)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isImage)
        .accessibilityLabel("Spectrogram of \(presentation.fileURL.lastPathComponent)")
        .accessibilityValue(presentation.summary(cutoff))
        .onReceive(cutoffUpdates) { cutoff = $0 }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Picker("Frequency Scale", selection: $scale) {
                    ForEach(SpectrogramScale.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .help("Linear shows a cutoff most clearly; Log gives low frequencies more room")

                Toggle("Cutoff", isOn: $showsCutoff)
                    .help(cutoff.hz == nil ? cutoff.summary : "Mark the detected cutoff")
                    .disabled(cutoff.hz == nil)
                Toggle("Grid", isOn: $showsGrid)
                    .help("Show grid lines")
            }
        }
    }
}

/// One-point lines that fall on whole pixels, so all of them look equally sharp.
private struct SpectrogramLines {
    let displayScale: Double
    private(set) var path = Path()

    init(displayScale: Double) { self.displayScale = displayScale }

    /// The nudge settles exact halves, so a grid line and its tick, measured
    /// from different origins, always round the same way.
    private func aligned(_ centre: Double) -> Double {
        ((centre - 0.5) * displayScale + 0.001).rounded() / displayScale
    }

    mutating func addHorizontal(y: Double, from x: Double, length: Double) {
        path.addRect(CGRect(x: x, y: aligned(y), width: length, height: 1))
    }

    mutating func addVertical(x: Double, from y: Double, length: Double) {
        path.addRect(CGRect(x: aligned(x), y: y, width: 1, height: length))
    }
}

/// The grid and the detected cutoff, drawn over the image.
private struct SpectrogramMarks: View {
    let axes: SpectrogramAxes
    let showsGrid: Bool
    let cutoffHz: Double?
    @Environment(\.displayScale) private var displayScale

    // Cool against a warm palette, so the line never reads as signal.
    private static let cutoffColour = Color(red: 0.45, green: 0.9, blue: 1)

    var body: some View {
        Canvas { context, size in
            if showsGrid {
                // The border already marks both ends of each axis.
                var grid = SpectrogramLines(displayScale: displayScale)
                for hz in axes.frequencyTicks(height: size.height).labelled.dropFirst().dropLast() {
                    grid.addHorizontal(y: axes.fraction(hz: hz) * size.height, from: 0, length: size.width)
                }
                for time in axes.timeTicks(width: size.width).labelled.dropFirst().dropLast() {
                    grid.addVertical(x: time / axes.durationSeconds * size.width, from: 0, length: size.height)
                }
                context.fill(grid.path, with: .color(.white.opacity(0.14)))
            }
            if let cutoffHz, cutoffHz > 0 {
                let y = axes.fraction(hz: cutoffHz) * size.height
                var line = Path()
                line.move(to: CGPoint(x: 0, y: y))
                line.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(
                    line, with: .color(Self.cutoffColour), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])
                )
                let label = context.resolve(
                    Text("Detected cutoff \(SpectrogramCutoff.text(cutoffHz))")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Self.cutoffColour)
                )
                let text = label.measure(in: size)
                // Above the line, where a cutoff leaves silence, unless there
                // is no room.
                let top = y >= text.height + 10 ? y - text.height - 8 : y + 6
                let box = CGRect(x: size.width - text.width - 18, y: top, width: text.width + 12, height: text.height + 4)
                context.fill(Path(roundedRect: box, cornerRadius: 4), with: .color(.black.opacity(0.7)))
                context.draw(label, at: CGPoint(x: box.midX, y: box.midY))
            }
        }
        .allowsHitTesting(false)
    }
}

/// Time, frequency and level under the pointer. Its own view, so moving the
/// pointer redraws nothing else.
private struct SpectrogramReadout: View {
    let axes: SpectrogramAxes
    let plot: SpectrogramPlot
    @State private var pointer: CGPoint?

    var body: some View {
        GeometryReader { proxy in
            Color.clear
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let location) = phase { pointer = location } else { pointer = nil }
                }
                .overlay(alignment: .topLeading) {
                    if let pointer {
                        crosshair(at: pointer, size: proxy.size)
                    }
                }
        }
    }

    private func crosshair(at point: CGPoint, size: CGSize) -> some View {
        let x = point.x / size.width
        let y = point.y / size.height
        let level = plot.decibels(x: x, y: y)
        let text = [
            SpectrogramAxes.timeText(x * axes.durationSeconds, tenths: true),
            SpectrogramAxes.frequencyText((axes.hz(fraction: y) / 10).rounded() * 10),
            SpectrogramAxes.levelText(level),
        ].joined(separator: "   ")
        return Canvas { context, size in
            var lines = Path()
            lines.move(to: CGPoint(x: point.x, y: 0))
            lines.addLine(to: CGPoint(x: point.x, y: size.height))
            lines.move(to: CGPoint(x: 0, y: point.y))
            lines.addLine(to: CGPoint(x: size.width, y: point.y))
            context.stroke(lines, with: .color(.white.opacity(0.35)), lineWidth: 1)
            let label = context.resolve(
                Text(text).font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(.white)
            )
            let measured = label.measure(in: size)
            // Beside the pointer, flipping before it would leave the plot.
            let width = measured.width + 14
            let height = measured.height + 8
            let box = CGRect(
                x: point.x + 14 + width <= size.width ? point.x + 14 : max(0, point.x - 14 - width),
                y: point.y + 14 + height <= size.height ? point.y + 14 : max(0, point.y - 14 - height),
                width: width, height: height
            )
            context.fill(Path(roundedRect: box, cornerRadius: 5), with: .color(.black.opacity(0.8)))
            context.draw(label, at: CGPoint(x: box.midX, y: box.midY))
        }
        .allowsHitTesting(false)
    }
}

/// The plot's border, with frequency, time and level marks around it.
private struct SpectrogramAxisLabels: View {
    let axes: SpectrogramAxes
    let plotFrame: CGRect
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Canvas { context, _ in
            let plot = plotFrame
            let bar = CGRect(x: plot.maxX + 16, y: plot.minY, width: 10, height: plot.height)
            func label(_ text: String, at point: CGPoint, anchor: UnitPoint) {
                context.draw(
                    Text(text).font(.system(size: 11).monospacedDigit()).foregroundStyle(.white.opacity(0.8)),
                    at: point, anchor: anchor
                )
            }
            func unit(_ text: String, x: Double, anchor: UnitPoint) {
                context.draw(
                    Text(text).font(.system(size: 11)).foregroundStyle(.white.opacity(0.55)),
                    at: CGPoint(x: x, y: plot.minY - 23), anchor: anchor
                )
            }
            var major = SpectrogramLines(displayScale: displayScale)
            var minor = SpectrogramLines(displayScale: displayScale)
            // Marks at either end run on from the border, which lies just outside.
            func row(_ fraction: Double) -> Double {
                plot.minY + fraction * plot.height + (fraction <= 0 ? -0.5 : fraction >= 1 ? 0.5 : 0)
            }
            func column(_ time: Double) -> Double {
                let fraction = axes.durationSeconds > 0 ? time / axes.durationSeconds : 0
                return plot.minX + fraction * plot.width + (fraction <= 0 ? -0.5 : fraction >= 1 ? 0.5 : 0)
            }

            let frequencies = axes.frequencyTicks(height: plot.height)
            for hz in frequencies.minor {
                minor.addHorizontal(y: row(axes.fraction(hz: hz)), from: plot.minX - 4, length: 3)
            }
            let rise = axes.topLabelOffset(frequencies.labelled, height: plot.height)
            for hz in frequencies.labelled {
                let y = row(axes.fraction(hz: hz))
                major.addHorizontal(y: y, from: plot.minX - 7, length: 6)
                label(
                    axes.frequencyLabel(hz),
                    at: CGPoint(x: plot.minX - 11, y: hz == axes.nyquistHz ? y - rise : y), anchor: .trailing
                )
            }
            unit(axes.frequencyUnit, x: plot.minX - 11, anchor: .trailing)

            let times = axes.timeTicks(width: plot.width)
            for time in times.minor {
                minor.addVertical(x: column(time), from: plot.maxY + 1, length: 3)
            }
            for (time, text) in zip(times.labelled, axes.timeLabels(times.labelled)) {
                let x = column(time)
                major.addVertical(x: x, from: plot.maxY + 1, length: 6)
                // The first and last labels stay within the plot's width, clear
                // of the frequency axis and the legend.
                let anchor: UnitPoint = time <= 0 ? .topLeading : time >= axes.durationSeconds ? .topTrailing : .top
                label(text, at: CGPoint(x: x, y: plot.maxY + 10), anchor: anchor)
            }

            context.fill(Path(bar), with: .linearGradient(
                Gradient(colors: SpectrogramRenderer.legendColours),
                startPoint: CGPoint(x: bar.midX, y: bar.maxY), endPoint: CGPoint(x: bar.midX, y: bar.minY)
            ))
            let step = plot.height >= 480 ? 10 : 20
            for level in stride(from: 0, through: Int(SpectrogramRenderer.rangeDB), by: step / 2) {
                let y = row(Double(level) / SpectrogramRenderer.rangeDB)
                if level.isMultiple(of: step) {
                    major.addHorizontal(y: y, from: bar.maxX + 1, length: 6)
                    label(level == 0 ? "0" : "−\(level)", at: CGPoint(x: bar.maxX + 11, y: y), anchor: .leading)
                } else {
                    minor.addHorizontal(y: y, from: bar.maxX + 1, length: 3)
                }
            }
            unit("dBFS", x: bar.minX, anchor: .leading)

            // Silence is as black as the window, so the edges need drawing.
            var border = Path(plot.insetBy(dx: -0.5, dy: -0.5))
            border.addRect(bar.insetBy(dx: -0.5, dy: -0.5))
            context.stroke(border, with: .color(.white.opacity(0.35)), lineWidth: 1)
            context.fill(major.path, with: .color(.white.opacity(0.6)))
            context.fill(minor.path, with: .color(.white.opacity(0.35)))
        }
        .allowsHitTesting(false)
    }
}

@MainActor
final class SpectrogramWindowManager: NSObject, NSWindowDelegate {
    static let shared = SpectrogramWindowManager()
    private var controllersByFilePath: [String: NSWindowController] = [:]
    private var filePathByWindowID: [ObjectIdentifier: String] = [:]
    /// Where the next window goes, so each one leaves the last one's title visible.
    private var nextTopLeft: NSPoint?

    /// Brings an open window for the file forward. False when there is none.
    func showExisting(for fileURL: URL) -> Bool {
        guard let window = controllersByFilePath[fileURL.standardizedFileURL.path]?.window else { return false }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func present(_ presentation: SpectrogramPresentation, cutoff: AnyPublisher<SpectrogramCutoff, Never>) {
        if showExisting(for: presentation.fileURL) { return }
        let filePath = presentation.fileURL.standardizedFileURL.path
        let window = makeWindow(presentation, cutoff: cutoff)
        window.delegate = self
        let controller = NSWindowController(window: window)
        controllersByFilePath[filePath] = controller
        filePathByWindowID[ObjectIdentifier(window)] = filePath
        if nextTopLeft == nil { window.center() }
        nextTopLeft = window.cascadeTopLeft(from: nextTopLeft ?? NSPoint(x: window.frame.minX, y: window.frame.maxY))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func makeWindow(
        _ presentation: SpectrogramPresentation, cutoff: AnyPublisher<SpectrogramCutoff, Never>
    ) -> NSWindow {
        let rootView = SpectrogramDetailView(presentation: presentation, cutoffUpdates: cutoff)
        let host = NSHostingController(rootView: rootView)
        host.sceneBridgingOptions = [.toolbars]
        // The controller overwrites any minimum set on the window, so the view
        // sets it.
        host.sizingOptions = [.minSize]
        let window = NSWindow(contentViewController: host)
        window.title = presentation.fileURL.lastPathComponent
        window.subtitle = presentation.subtitle
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        window.toolbarStyle = .unified
        // The plot is dark whatever the system appearance, as images and video
        // are shown, so faint high frequencies stay visible.
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = .black
        window.setContentSize(NSSize(width: 1_080, height: 620))
        window.isReleasedWhenClosed = false
        return window
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        let windowID = ObjectIdentifier(window)
        guard let filePath = filePathByWindowID[windowID] else { return }
        controllersByFilePath[filePath] = nil
        filePathByWindowID[windowID] = nil
        if controllersByFilePath.isEmpty { nextTopLeft = nil }
    }
}

nonisolated enum SpectrogramRenderer {
    static let fftLength = 2048
    static let hopLength = 512
    /// One row per frequency bin on the linear scale.
    static let maxDisplayHeight = 1024
    /// Levels from this far below full scale up to full scale are drawn.
    static let rangeDB = 120.0
    /// Upper bound on image width. Longer inputs merge consecutive FFT frames
    /// into one display column, so image memory no longer grows with duration.
    static let maxDisplayColumns = 4096
    /// Frames decoded per read, so the whole stream is never held in memory.
    static let decodeChunkFrames: AVAudioFrameCount = 65_536

    static func render(
        fileURL: URL,
        maxSeconds: Int? = nil,
        maxColumns: Int = maxDisplayColumns
    ) throws -> SpectrogramRenderOutput {
        let file = try NativeTrueBitrateAnalyzer.openAudioFile(fileURL)
        let format = file.processingFormat
        let sampleRate = Int(format.sampleRate.rounded())
        guard sampleRate > 0 else { throw SpectrogramError.invalidSampleRate }

        let requestedMaxFrames: AVAudioFramePosition = {
            guard let maxSeconds else { return file.length }
            return AVAudioFramePosition(sampleRate * maxSeconds)
        }()
        let framesToRead = Int(max(0, min(file.length, requestedMaxFrames)))
        guard framesToRead > 0 else { throw SpectrogramError.noAudioData }
        guard framesToRead > fftLength else { throw SpectrogramError.notEnoughSamples }

        let expectedTimeBins = 1 + ((framesToRead - fftLength) / hopLength)
        let columns = max(1, min(maxColumns, expectedTimeBins))
        let freqBins = fftLength / 2
        let displayHeight = min(maxDisplayHeight, freqBins)

        guard let chunk = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: decodeChunkFrames) else {
            throw SpectrogramError.bufferCreationFailed
        }

        var hannWindow = [Float](repeating: 0, count: fftLength)
        vDSP_hann_window(&hannWindow, vDSP_Length(fftLength), Int32(vDSP_HANN_NORM))
        // The packed real FFT returns twice the transform, so a full-scale sine
        // peaks at the sum of the window.
        let fullScale = vDSP.sum(hannWindow)
        let log2n = vDSP_Length(log2(Double(fftLength)))
        guard let fft = vDSP.FFT(log2n: log2n, radix: .radix2, ofType: DSPSplitComplex.self) else {
            throw SpectrogramError.fftSetupFailed
        }

        let nyquistHz = Double(sampleRate) / 2.0
        func rows(_ scale: SpectrogramScale) -> [RowSource] {
            let axes = SpectrogramAxes(scale: scale, nyquistHz: nyquistHz, durationSeconds: 0)
            return (0..<displayHeight).map { row in
                func bin(_ edge: Int) -> Double {
                    axes.hz(fraction: Double(edge) / Double(displayHeight)) / nyquistHz * Double(freqBins)
                }
                return RowSource(from: bin(row + 1), to: bin(row), binCount: freqBins)
            }
        }
        let logRows = rows(.logarithmic)
        let linearRows = rows(.linear)

        let logPixels = PixelBuffer(width: columns, height: displayHeight)
        let linearPixels = PixelBuffer(width: columns, height: displayHeight)

        var samples = [Float]()
        samples.reserveCapacity(fftLength + Int(decodeChunkFrames))
        var converted = [Float](repeating: 0, count: Int(decodeChunkFrames))
        var windowed = [Float](repeating: 0, count: fftLength)
        var real = [Float](repeating: 0, count: freqBins)
        var imag = [Float](repeating: 0, count: freqBins)
        var magnitudes = [Float](repeating: 0, count: freqBins)
        var columnPeak = [Float](repeating: 0, count: freqBins)
        var intensities = [Float](repeating: 0, count: freqBins)

        var frameIndex = 0
        var currentColumn = -1
        var lastWrittenColumn = -1
        var framesRead = 0

        func flushColumn() {
            guard currentColumn >= 0 else { return }
            normalise(peak: columnPeak, fullScale: fullScale, into: &intensities)
            intensities.withUnsafeBufferPointer { bins in
                logPixels.setColumn(currentColumn, rows: logRows, bins: bins)
                linearPixels.setColumn(currentColumn, rows: linearRows, bins: bins)
            }
            lastWrittenColumn = currentColumn
        }

        while framesRead < framesToRead {
            let remaining = AVAudioFrameCount(min(Int(decodeChunkFrames), framesToRead - framesRead))
            try file.read(into: chunk, frameCount: remaining)
            let decoded = Int(chunk.frameLength)
            if decoded == 0 { break }
            framesRead += decoded
            try firstChannel(of: chunk, into: &converted)
            samples.append(contentsOf: converted[0..<decoded])

            var offset = 0
            while offset + fftLength <= samples.count, frameIndex < expectedTimeBins {
                samples.withUnsafeBufferPointer { samplePointer in
                    vDSP_vmul(samplePointer.baseAddress! + offset, 1, hannWindow, 1, &windowed, 1, vDSP_Length(fftLength))
                }
                real.withUnsafeMutableBufferPointer { realPointer in
                    imag.withUnsafeMutableBufferPointer { imagPointer in
                        guard let realBase = realPointer.baseAddress, let imagBase = imagPointer.baseAddress else { return }
                        var split = DSPSplitComplex(realp: realBase, imagp: imagBase)
                        windowed.withUnsafeBufferPointer { windowedPtr in
                            windowedPtr.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: freqBins) { complexPtr in
                                vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(freqBins))
                            }
                        }
                        fft.forward(input: split, output: &split)
                        vDSP_zvabs(&split, 1, &magnitudes, 1, vDSP_Length(freqBins))
                    }
                }

                // Frames map evenly onto columns; each column keeps the
                // per-bin maximum magnitude of the frames it covers.
                let column = min(columns - 1, (frameIndex * columns) / expectedTimeBins)
                if column != currentColumn {
                    flushColumn()
                    currentColumn = column
                    columnPeak.withUnsafeMutableBufferPointer { peak in
                        peak.baseAddress!.update(from: magnitudes, count: freqBins)
                    }
                } else {
                    vDSP.maximum(columnPeak, magnitudes, result: &columnPeak)
                }
                frameIndex += 1
                offset += hopLength
            }
            samples.removeFirst(offset)
        }
        flushColumn()

        guard framesRead > 0 else { throw SpectrogramError.noAudioData }
        guard lastWrittenColumn >= 0 else { throw SpectrogramError.notEnoughSamples }
        // A container that over-reports its length leaves trailing columns
        // empty; crop them rather than draw a blank band.
        let width = lastWrittenColumn + 1
        return SpectrogramRenderOutput(
            logPlot: try logPixels.makePlot(width: width),
            linearPlot: try linearPixels.makePlot(width: width),
            sampleRateHz: sampleRate,
            channelCount: Int(format.channelCount),
            durationSeconds: Double(framesRead) / Double(sampleRate)
        )
    }

    /// Converts per-bin peak magnitudes to 0…1 display intensity over −120…0 dBFS.
    /// `fullScale` is the peak magnitude of a full-scale sine.
    private static func normalise(peak: [Float], fullScale: Float, into intensities: inout [Float]) {
        var floor: Float = 1.0e-12
        var reference = fullScale
        var scale = Float(1 / rangeDB)
        var offset: Float = 1.0
        var low: Float = 0
        var high: Float = 1
        let count = vDSP_Length(peak.count)
        intensities.withUnsafeMutableBufferPointer { buffer in
            let values = buffer.baseAddress!
            vDSP_vthr(peak, 1, &floor, values, 1, count)
            vDSP_vdbcon(values, 1, &reference, values, 1, count, 1)
            vDSP_vsmsa(values, 1, &scale, &offset, values, 1, count)
            vDSP_vclip(values, 1, &low, &high, values, 1, count)
        }
    }

    private static func firstChannel(of buffer: AVAudioPCMBuffer, into output: inout [Float]) throws {
        let frameCount = Int(buffer.frameLength)
        let length = vDSP_Length(frameCount)
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let channels = buffer.floatChannelData else { throw SpectrogramError.noAudioData }
            output.withUnsafeMutableBufferPointer { $0.baseAddress!.update(from: channels[0], count: frameCount) }
        case .pcmFormatInt16:
            guard let channels = buffer.int16ChannelData else { throw SpectrogramError.noAudioData }
            var divisor = Float(Int16.max)
            output.withUnsafeMutableBufferPointer { destination in
                vDSP_vflt16(channels[0], 1, destination.baseAddress!, 1, length)
                vDSP_vsdiv(destination.baseAddress!, 1, &divisor, destination.baseAddress!, 1, length)
            }
        case .pcmFormatInt32:
            guard let channels = buffer.int32ChannelData else { throw SpectrogramError.noAudioData }
            var divisor = Float(Int32.max)
            output.withUnsafeMutableBufferPointer { destination in
                vDSP_vflt32(channels[0], 1, destination.baseAddress!, 1, length)
                vDSP_vsdiv(destination.baseAddress!, 1, &divisor, destination.baseAddress!, 1, length)
            }
        default:
            throw SpectrogramError.unsupportedPCMFormat
        }
    }

    /// The part of the spectrum one row shows. Where a row covers whole bins it
    /// takes the loudest, so narrow peaks survive; where bins are wider than
    /// rows it blends its two neighbours, so low frequencies are not blocky.
    private struct RowSource {
        let first: Int
        let last: Int
        /// How far to blend from `first` to `last`; nil takes the maximum.
        let blend: Float?

        init(from low: Double, to high: Double, binCount: Int) {
            let top = binCount - 1
            if high - low > 0.999_999 {
                first = min(top, max(0, Int(low.rounded())))
                last = min(top, max(first, Int(high.rounded()) - 1))
                blend = nil
            } else {
                let centre = min(Double(top), max(0, (low + high) / 2))
                first = Int(centre)
                last = min(top, first + 1)
                blend = Float(centre - Double(first))
            }
        }
    }

    /// One image's levels, a byte per pixel. The palette turns them into colour
    /// when drawn, so an image needs a quarter of the memory of an RGBA one.
    private final class PixelBuffer {
        private var bytes: [UInt8]
        private let capacityWidth: Int
        private let height: Int

        init(width: Int, height: Int) {
            bytes = [UInt8](repeating: 0, count: width * height)
            capacityWidth = width
            self.height = height
        }

        func setColumn(_ column: Int, rows: [RowSource], bins: UnsafeBufferPointer<Float>) {
            bytes.withUnsafeMutableBufferPointer { bytes in
                var offset = column
                for row in rows {
                    var value = bins[row.first]
                    if let blend = row.blend {
                        value += (bins[row.last] - value) * blend
                    } else if row.last > row.first {
                        for bin in (row.first + 1)...row.last { value = max(value, bins[bin]) }
                    }
                    // A float file can hold samples that are not numbers; they
                    // draw as silence.
                    bytes[offset] = value > 0 ? UInt8((min(1, value) * 255).rounded()) : 0
                    offset += capacityWidth
                }
            }
        }

        func makePlot(width: Int) throws -> SpectrogramPlot {
            var levels = Data(capacity: width * height)
            bytes.withUnsafeBufferPointer { bytes in
                for row in 0..<height {
                    let start = row * capacityWidth
                    levels.append(UnsafeBufferPointer(rebasing: bytes[start..<(start + width)]))
                }
            }
            guard
                let provider = CGDataProvider(data: levels as CFData),
                let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
                let space = CGColorSpace(indexedBaseSpace: sRGB, last: 255, colorTable: palette),
                let cgImage = CGImage(
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bitsPerPixel: 8,
                    bytesPerRow: width,
                    space: space,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                    provider: provider,
                    decode: nil,
                    shouldInterpolate: true,
                    intent: .defaultIntent
                )
            else {
                throw SpectrogramError.imageCreationFailed
            }
            return SpectrogramPlot(
                image: NSImage(cgImage: cgImage, size: NSSize(width: width, height: height)),
                levels: levels, width: width, height: height
            )
        }
    }

    /// Colours for levels 0…255 as RGB triples. Lightness rises evenly with
    /// level in a perceptual space (Oklab) while the hue turns from violet
    /// through red to yellow, so brightness alone tells the level.
    static let palette: [UInt8] = (0...255).flatMap { level -> [UInt8] in
        let t = Double(level) / 255
        let lightness = 0.98 * pow(t, 0.9)
        let hue = (285 + 180 * t) * .pi / 180
        let chroma = 0.21 * sin(.pi * pow(t, 0.8))
        let a = chroma * cos(hue)
        let b = chroma * sin(hue)
        let l = pow(lightness + 0.3963377774 * a + 0.2158037573 * b, 3)
        let m = pow(lightness - 0.1055613458 * a - 0.0638541728 * b, 3)
        let s = pow(lightness - 0.0894841775 * a - 1.2914855480 * b, 3)
        return [
            4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
            -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
            -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s,
        ].map { linear in
            let value = min(1, max(0, linear))
            let encoded = value <= 0.0031308 ? 12.92 * value : 1.055 * pow(value, 1 / 2.4) - 0.055
            return UInt8((encoded * 255).rounded())
        }
    }

    /// The palette from quietest to loudest, for the legend.
    static let legendColours: [Color] = stride(from: 0, through: 255, by: 15).map { level in
        Color(
            .sRGB,
            red: Double(palette[level * 3]) / 255,
            green: Double(palette[level * 3 + 1]) / 255,
            blue: Double(palette[level * 3 + 2]) / 255
        )
    }
}

struct SpectrogramRenderOutput {
    let logPlot: SpectrogramPlot
    let linearPlot: SpectrogramPlot
    let sampleRateHz: Int
    let channelCount: Int
    let durationSeconds: Double
}

private enum SpectrogramError: LocalizedError {
    case invalidSampleRate
    case bufferCreationFailed
    case noAudioData
    case unsupportedPCMFormat
    case notEnoughSamples
    case fftSetupFailed
    case imageCreationFailed

    var errorDescription: String? {
        switch self {
        case .invalidSampleRate: return "Invalid sample rate."
        case .bufferCreationFailed: return "Failed to create audio buffer."
        case .noAudioData: return "No audio data found."
        case .unsupportedPCMFormat: return "Unsupported audio format."
        case .notEnoughSamples: return "Not enough audio samples for spectrogram."
        case .fftSetupFailed: return "Failed to initialize FFT."
        case .imageCreationFailed: return "Failed to create spectrogram image."
        }
    }
}

@MainActor
final class ValidationViewModel: ObservableObject {
    @Published var queuedFiles: [URL] = []
    @Published var results: [ValidationResult] = [] { didSet { derived = nil } }
    @Published var isRunning = false
    @Published private(set) var isImporting = false
    @Published var statusMessage = ""
    /// Cancellation was requested and running files have not stopped yet.
    @Published private(set) var isCancelling = false
    @Published private(set) var spectrogramStatus: SpectrogramStatus?
    @Published var selection = Set<ValidationResult.ID>()
    @Published var filter = ResultFilter() { didSet { derived = nil } }
    @Published var sortOrder = [KeyPathComparator(\ValidationResult.sortFileName, order: .forward)] {
        didSet { derived = nil }
    }
    @Published var isSearchPresented = false
    @Published private(set) var completedCount = 0
    @Published private(set) var totalCount = 0
    @Published var deepAnalysisEnabled = true
    @Published var trainingModeEnabled = false
    @Published private(set) var trainingSamples: [TrainingSample] = []

    private let maxConcurrentAnalyses: Int
    private let analysisOperation: @Sendable (URL, Bool) -> RunResult
    private var validationTask: Task<Void, Never>?
    private var importTask: Task<Void, Never>?
    private var renderingFiles: [URL] = []
    /// Row positions, fixed while a batch runs.
    private var rowIndexByFile: [URL: Int] = [:]
    /// The key window's undo stack, for removing files from the list.
    weak var undoManager: UndoManager?

    /// What the table and status bar show, worked out once per change because
    /// several views read it and a list can hold thousands of files.
    private struct Derived {
        let visible: [ValidationResult]
        let outcomes: [ResultOutcome]
    }
    private var derived: Derived?
    /// Row positions in table order, kept as the start of the next sort.
    private var rowOrder: [Int] = []

    private let supportedAudioExtensions: Set<String> = [
        "mp3", "flac", "wav", "m4a", "aac", "ogg", "opus", "aiff", "aif", "alac"
    ]

    /// Audio formats macOS may not recognise as audio, so an import can still
    /// report that it skipped them.
    nonisolated private static let unsupportedAudioExtensions: Set<String> = [
        "ape", "dff", "dsf", "mpc", "ofr", "shn", "tak", "tta", "wma", "wv"
    ]

    init(
        maxConcurrentAnalyses: Int = ValidationViewModel.defaultConcurrencyLimit,
        analysisOperation: @escaping @Sendable (URL, Bool) -> RunResult = { file, includeTechnicalEvidence in
            NativeTrueBitrateAnalyzer.analyze(
                file: file,
                includeTechnicalEvidence: includeTechnicalEvidence
            )
        }
    ) {
        self.maxConcurrentAnalyses = max(1, maxConcurrentAnalyses)
        self.analysisOperation = analysisOperation
    }

    /// Text for the batch side of the status bar. A pending cancellation wins
    /// over any other message until it completes.
    var batchStatus: String {
        if isCancelling { return "Cancelling…" }
        return statusMessage.isEmpty ? "Ready" : statusMessage
    }

    private var current: Derived {
        if let derived { return derived }
        let rows = results
        let filter = filter
        // The last order is nearly right after most changes, and sorting a
        // nearly sorted list is quick. Ties keep the list's own order.
        if rowOrder.count != rows.count { rowOrder = Array(rows.indices) }
        rowOrder.sort {
            switch sortOrder.compare(rows[$0], rows[$1]) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return $0 < $1
            }
        }
        var visible = rowOrder.map { rows[$0] }
        if filter.isActive {
            visible.removeAll {
                !filter.includes(
                    fileName: $0.fileURL.lastPathComponent, folder: $0.folderText, tags: $0.tagText,
                    outcome: $0.outcome, integrity: $0.integrity
                )
            }
        }
        let value = Derived(visible: visible, outcomes: rows.map(\.outcome))
        derived = value
        return value
    }

    /// The rows the filter shows, in table order.
    var visibleResults: [ValidationResult] { current.visible }

    /// The outcome of every file in the list, shown or not.
    var outcomes: [ResultOutcome] { current.outcomes }

    /// Whether Analyse has anything to do.
    var hasUnfinishedFiles: Bool {
        canChangeQueue && (results.count < queuedFiles.count || results.contains { !$0.state.isFinished })
    }

    /// Selected rows that the filter shows, so no action reaches a hidden file.
    var selectedResults: [ValidationResult] {
        selection.isEmpty ? [] : visibleResults.filter { selection.contains($0.id) }
    }

    func fileURLs(for ids: Set<ValidationResult.ID>) -> [URL] {
        visibleResults.filter { ids.contains($0.id) }.map(\.fileURL)
    }

    /// A spectrogram shows one file.
    var canShowSpectrogram: Bool { selectedResults.count == 1 }

    func showSelectedSpectrogram() {
        let selected = selectedResults
        guard selected.count == 1 else { return }
        showSpectrogram(for: selected[0].fileURL)
    }

    func showSelectedInFinder() {
        showInFinder(selectedResults.map(\.fileURL))
    }

    func analyseSelected() {
        startValidation(of: selectedResults.map(\.fileURL))
    }

    func analyseAllAgain() {
        startValidation(of: queuedFiles)
    }

    /// One line per file in table order, tab-separated for a spreadsheet:
    /// path, format, estimated source, verdict, integrity.
    func copyText(for ids: Set<ValidationResult.ID>) -> String {
        visibleResults.filter { ids.contains($0.id) }.map { row in
            [row.fileURL.path, row.formatText, row.sourceText, row.outcome.label, row.integrity.label]
                // A file name may hold a tab or a line break.
                .map { $0.components(separatedBy: .controlCharacters).joined(separator: " ") }
                .joined(separator: "\t")
        }
        .joined(separator: "\n")
    }

    func copyRows(_ ids: Set<ValidationResult.ID>) {
        copy(copyText(for: ids))
    }

    func copyPaths(_ ids: Set<ValidationResult.ID>) {
        copy(fileURLs(for: ids).map(\.path).joined(separator: "\n"))
    }

    private func copy(_ text: String) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// The queue is fixed while files are being discovered or analysed, from
    /// the moment a batch is requested.
    var canChangeQueue: Bool { !isRunning && !isImporting && validationTask == nil }

    nonisolated static var defaultConcurrencyLimit: Int {
        min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
    }

    func pickFiles() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        // The types also decide which folders and drives can be chosen.
        panel.allowedContentTypes = [.audio, .folder, .volume]
        panel.prompt = "Add"
        panel.message = "Choose audio files, or folders to add everything inside them."

        guard panel.runModal() == .OK else { return }
        enqueue(urls: panel.urls)
    }

    func handleDrop(providers: [NSItemProvider]) {
        Task { [weak self] in
            var urls: [URL] = []
            for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                if let url = await Self.droppedURL(from: provider) {
                    urls.append(url)
                }
            }
            self?.enqueue(urls: urls)
        }
    }

    func clearQueue() {
        guard canChangeQueue, !queuedFiles.isEmpty else { return }
        remove(files: Set(queuedFiles), actionName: "Clear List")
        completedCount = 0
        totalCount = 0
        statusMessage = ""
    }

    func removeSelected() {
        remove(Set(selectedResults.map(\.id)))
    }

    /// Takes files off the list. The files on disk are not touched.
    func remove(_ ids: Set<ValidationResult.ID>) {
        let files = Set(fileURLs(for: ids))
        guard canChangeQueue, !files.isEmpty else { return }
        remove(files: files, actionName: "Remove from List")
    }

    private func remove(files: Set<URL>, actionName: String) {
        let removed = RemovedFiles(
            files: queuedFiles.filter(files.contains),
            rows: results.filter { files.contains($0.fileURL) },
            samples: trainingSamples.filter { files.contains($0.fileURL) }
        )
        queuedFiles.removeAll(where: files.contains)
        results.removeAll { files.contains($0.fileURL) }
        trainingSamples.removeAll { files.contains($0.fileURL) }
        selection.subtract(removed.rows.map(\.id))
        // A filter left behind would hide the files added next.
        if queuedFiles.isEmpty { filter = ResultFilter() }
        statusMessage = "Removed \(BatchSummary.files(files.count)) from the list."
        undoManager?.registerUndo(withTarget: self) { model in
            model.restore(removed, actionName: actionName)
        }
        undoManager?.setActionName(actionName)
    }

    /// Undoes a removal. Files added since then stay, and any of these added
    /// again keep their newer row.
    private func restore(_ removed: RemovedFiles, actionName: String) {
        let present = Set(queuedFiles)
        let files = Set(removed.files).subtracting(present)
        queuedFiles = (queuedFiles + files).sorted { $0.path < $1.path }
        results = (results + removed.rows.filter { files.contains($0.fileURL) })
            .sorted { $0.fileURL.path < $1.fileURL.path }
        trainingSamples += removed.samples.filter { files.contains($0.fileURL) }
        statusMessage = "Restored \(BatchSummary.files(files.count))."
        undoManager?.registerUndo(withTarget: self) { model in
            model.remove(files: files, actionName: actionName)
        }
        undoManager?.setActionName(actionName)
    }

    /// Analyses the given files again, or without any the ones that have no
    /// result yet.
    func startValidation(of files: [URL]? = nil) {
        guard canChangeQueue, files.map({ !$0.isEmpty }) ?? hasUnfinishedFiles else { return }
        validationTask = Task { [weak self] in
            await self?.validateQueuedFiles(files)
        }
    }

    /// Stops the running batch or import.
    func cancelWork() {
        guard !isCancelling, let task = validationTask ?? importTask else { return }
        isCancelling = true
        task.cancel()
    }

    func validateQueuedFiles(_ requested: [URL]? = nil) async {
        defer { validationTask = nil }
        guard !queuedFiles.isEmpty, !isRunning, !isImporting else { return }

        let existingByFile = Dictionary(results.map { ($0.fileURL, $0) }, uniquingKeysWith: { first, _ in first })
        let requestedFiles = requested.map(Set.init)
        let files = queuedFiles.filter { file in
            requestedFiles?.contains(file) ?? (existingByFile[file]?.state.isFinished != true)
        }
        guard !files.isEmpty else { return }

        isRunning = true
        // Row positions must hold until the batch ends.
        undoManager?.removeAllActions(withTarget: self)
        defer {
            isRunning = false
            isCancelling = false
        }

        let includeTechnicalEvidence = deepAnalysisEnabled
        completedCount = 0
        totalCount = files.count
        statusMessage = "Analysing 0 of \(BatchSummary.files(files.count))…"

        let batch = Set(files)
        results = queuedFiles.map { file in
            var row = existingByFile[file] ?? defaultResult(for: file, metadata: metadata(for: file))
            if batch.contains(file) { row.reset(to: .waiting, status: "Waiting") }
            return row
        }
        rowIndexByFile = Dictionary(uniqueKeysWithValues: results.indices.map { (results[$0].fileURL, $0) })

        await withTaskGroup(of: BatchAnalysisOutput.self) { group in
            var nextFileIndex = 0

            while nextFileIndex < min(maxConcurrentAnalyses, files.count) {
                let file = files[nextFileIndex]
                nextFileIndex += 1
                markRunning(file: file)
                let operation = analysisOperation
                group.addTask(priority: .userInitiated) {
                    BatchAnalysisOutput(
                        file: file,
                        result: operation(file, includeTechnicalEvidence)
                    )
                }
            }

            while let output = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    continue
                }

                apply(output)
                completedCount += 1
                statusMessage = "Analysing \(completedCount) of \(BatchSummary.files(files.count))…"

                if nextFileIndex < files.count {
                    let file = files[nextFileIndex]
                    nextFileIndex += 1
                    markRunning(file: file)
                    let operation = analysisOperation
                    group.addTask(priority: .userInitiated) {
                        BatchAnalysisOutput(
                            file: file,
                            result: operation(file, includeTechnicalEvidence)
                        )
                    }
                }
            }
        }

        if Task.isCancelled {
            markUnfinishedAsCancelled(restoring: existingByFile)
            statusMessage = "Analysis cancelled after \(completedCount) of \(BatchSummary.files(files.count))."
            return
        }

        let failedCount = results.filter {
            batch.contains($0.fileURL) && VerdictFilter.notAnalysable.includes($0.outcome)
        }.count
        statusMessage = "Analysed \(BatchSummary.files(files.count))"
            + (failedCount == 0 ? "." : ", \(failedCount) could not be analysed.")
        if trainingModeEnabled {
            let trainableCount = trainingSamples.filter(\.isTrainable).count
            statusMessage += " Training rows: \(trainingSamples.count) (\(trainableCount) trainable)."
        }
    }

    private func markRunning(file: URL) {
        guard let index = rowIndexByFile[file] else { return }
        results[index].state = .running
        results[index].analysisStatus = "Analysing"
    }

    private func apply(_ output: BatchAnalysisOutput) {
        guard let index = rowIndexByFile[output.file] else { return }
        let result = output.result
        // One assignment, so the table updates once.
        var row = results[index]
        row.state = result.success ? .done : .failed
        row.actualBitrate = result.actualBitrate
        row.frequency = result.frequency
        row.confidence = result.confidence
        row.analysisStatus = result.analysisStatus
        row.reportedBitrate = result.reportedBitrate
        row.bitrateMode = result.bitrateMode
        row.cutoffHz = result.cutoffHz
        row.analysis = result
        results[index] = row

        if trainingModeEnabled {
            let expectation = TrainingLabelParser.parse(
                fileName: output.file.deletingPathExtension().lastPathComponent,
                reportedBitrate: result.reportedBitrate
            )
            let predictedLabel = TrainingLabelParser.normalize(result.actualBitrate)
            let isMatch = expectation.isTrainable
                ? TrainingLabelParser.matches(predictedLabel, expected: expectation.label) : nil
            trainingSamples.removeAll { $0.fileURL == output.file }
            trainingSamples.append(
                TrainingSample(
                    fileURL: output.file,
                    fileType: row.fileType,
                    reportedBitrate: result.reportedBitrate,
                    predictedBitrate: result.actualBitrate,
                    confidenceText: result.confidence,
                    analysisStatus: result.analysisStatus,
                    expectedLabel: expectation.label,
                    expectationType: expectation.type,
                    isTrainable: expectation.isTrainable,
                    isMatch: isMatch,
                    features: result.features,
                    technicalEvidence: result.technicalEvidence,
                    stream: result.stream,
                    source: result.source,
                    encodeTrace: result.encodeTrace,
                    codecWall: result.codecWall
                )
            )
        }
    }

    /// A file that was being analysed again gets its previous result back.
    private func markUnfinishedAsCancelled(restoring previous: [URL: ValidationResult]) {
        results = results.map { row in
            guard row.state == .waiting || row.state == .running else { return row }
            if let old = previous[row.fileURL], old.state.isFinished { return old }
            var row = row
            row.reset(to: .cancelled, status: "Cancelled")
            return row
        }
    }

    func exportTrainingCSV() {
        guard !trainingSamples.isEmpty else {
            statusMessage = "No training samples to export."
            return
        }

        let panel = NSSavePanel()
        panel.title = "Export Training Dataset"
        panel.message = "Save extracted training samples as CSV."
        panel.nameFieldStringValue = "bitcheck-training-\(Self.timestampForFileName()).csv"
        panel.allowedContentTypes = [.commaSeparatedText, .plainText]

        guard panel.runModal() == .OK, let destinationURL = panel.url else {
            return
        }

        do {
            try trainingCSV().write(to: destinationURL, atomically: true, encoding: .utf8)
            statusMessage = "Exported \(trainingSamples.count) training rows to \(destinationURL.path)."
        } catch {
            statusMessage = "Failed to export CSV: \(error.localizedDescription)"
        }
    }

    /// Whether there are rows to export. The list must be at rest, so a file
    /// never mixes finished results with ones about to change.
    var canExportResults: Bool { canChangeQueue && !visibleResults.isEmpty }

    /// Saves the rows the table shows, in its order.
    func exportResults() {
        guard canExportResults else { return }
        // Taken before the panel opens, so the file holds what its message says.
        let rows = visibleResults
        let panel = NSSavePanel()
        panel.title = "Export Results"
        panel.prompt = "Export"
        panel.message = ResultsCSV.panelMessage(rowCount: rows.count, totalCount: results.count)
        panel.nameFieldStringValue = ResultsCSV.defaultFileName()
        panel.allowedContentTypes = [.commaSeparatedText]

        guard panel.runModal() == .OK, let destinationURL = panel.url else { return }
        Task { await writeResults(rows, to: destinationURL) }
    }

    func writeResults(_ rows: [ValidationResult], to destinationURL: URL) async {
        do {
            // Grading thousands of rows takes long enough to notice.
            try await Task.detached(priority: .userInitiated) {
                try ResultsCSV.data(for: rows).write(to: destinationURL, options: .atomic)
            }.value
            // Only the name, since a full path would push the totals off the status bar.
            statusMessage = "Exported \(BatchSummary.files(rows.count)) to “\(destinationURL.lastPathComponent)”."
        } catch {
            statusMessage = "Could not export the results: \(error.localizedDescription)"
        }
    }

    func enqueue(urls: [URL]) {
        guard !urls.isEmpty, canChangeQueue else { return }
        isImporting = true
        statusMessage = "Finding audio files…"
        let supportedExtensions = supportedAudioExtensions

        importTask = Task { [weak self] in
            let (progress, continuation) = AsyncStream.makeStream(
                of: ImportProgress.self, bufferingPolicy: .bufferingNewest(1)
            )
            let work = Task.detached(priority: .userInitiated) {
                defer { continuation.finish() }
                return await Self.scan(urls, supportedExtensions: supportedExtensions) { continuation.yield($0) }
            }
            let scan = await withTaskCancellationHandler {
                for await step in progress {
                    self?.statusMessage = "Reading \(step.read) of \(BatchSummary.files(step.total))…"
                }
                return await work.value
            } onCancel: {
                work.cancel()
            }
            self?.finishImport(scan, wasCancelled: Task.isCancelled)
        }
    }

    private func finishImport(_ scan: ImportScan, wasCancelled: Bool) {
        isImporting = false
        isCancelling = false
        importTask = nil
        guard !wasCancelled else {
            statusMessage = "Cancelled. No files were added."
            return
        }
        let existing = Set(results.map(\.fileURL))
        let added = scan.candidates.filter { !existing.contains($0.fileURL) }
        if !added.isEmpty {
            queuedFiles = Set(queuedFiles).union(added.map(\.fileURL)).sorted { $0.path < $1.path }
            results = (results + added.map {
                defaultResult(for: $0.fileURL, metadata: $0.metadata, folder: $0.folder, tags: $0.tags)
            })
            .sorted { $0.fileURL.path < $1.fileURL.path }
        }
        statusMessage = scan.message(addedCount: added.count)
    }

    private func defaultResult(
        for file: URL, metadata: FileMetadata, folder: String? = nil, tags: MusicTags = MusicTags()
    ) -> ValidationResult {
        ValidationResult(
            fileURL: file,
            folder: folder,
            tags: tags,
            actualBitrate: "—",
            frequency: "—",
            confidence: "—",
            analysisStatus: "Not run",
            state: .pending,
            reportedBitrate: metadata.reportedBitrate,
            bitrateMode: metadata.bitrateMode,
            fileType: metadata.displayFormat,
            cutoffHz: nil,
            stream: metadata.stream
        )
    }

    /// Finds the supported audio files in the given files and folders, then
    /// reads each one's metadata. Stops early when its task is cancelled.
    nonisolated private static func scan(
        _ urls: [URL],
        supportedExtensions: Set<String>,
        report: (ImportProgress) -> Void
    ) async -> ImportScan {
        var folderByFile: [URL: String?] = [:]
        var skipped = Set<URL>()

        func consider(_ file: URL, in root: URL?) {
            let fileExtension = file.pathExtension.lowercased()
            if supportedExtensions.contains(fileExtension) {
                folderByFile[file] = root.flatMap { folder(of: file, below: $0) }
            } else if unsupportedAudioExtensions.contains(fileExtension)
                || UTType(filenameExtension: fileExtension)?.conforms(to: .audio) == true {
                skipped.insert(file)
            }
        }

        for url in urls where !Task.isCancelled {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            guard isDirectory.boolValue else {
                consider(url, in: nil)
                continue
            }
            let enumerator = FileManager.default.enumerator(
                at: url,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
            while !Task.isCancelled, let file = enumerator?.nextObject() as? URL {
                consider(file, in: url)
            }
        }

        var candidates: [QueuedFileCandidate] = []
        for (file, folder) in folderByFile {
            guard !Task.isCancelled else { break }
            if candidates.count.isMultiple(of: 20) {
                report(ImportProgress(read: candidates.count, total: folderByFile.count))
            }
            let metadata = NativeTrueBitrateAnalyzer.inspect(file: file)
            candidates.append(QueuedFileCandidate(
                fileURL: file, metadata: metadata, folder: folder,
                tags: await TagReader.read(file, container: metadata.stream.containerTypeID)
            ))
        }
        return ImportScan(candidates: candidates, skippedCount: skipped.count)
    }

    /// The path from an added folder down to the file's own folder, starting
    /// with the added folder's name; nil for a file outside it.
    nonisolated static func folder(of file: URL, below root: URL) -> String? {
        let base = root.standardizedFileURL.pathComponents
        let parent = file.standardizedFileURL.deletingLastPathComponent().pathComponents
        guard !base.isEmpty, parent.starts(with: base) else { return nil }
        return parent.dropFirst(base.count - 1).joined(separator: "/")
    }

    private func metadata(for file: URL) -> FileMetadata {
        NativeTrueBitrateAnalyzer.inspect(file: file)
    }

    nonisolated private static func droppedURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                guard let data else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(
                    returning: NSURL(absoluteURLWithDataRepresentation: data, relativeTo: nil) as URL?
                )
            }
        }
    }

    func showInFinder(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func dismissSpectrogramError() {
        if case .failed = spectrogramStatus { spectrogramStatus = nil }
    }

    func showSpectrogram(for url: URL) {
        Task { await presentSpectrogram(for: url) }
    }

    func presentSpectrogram(for url: URL) async {
        if SpectrogramWindowManager.shared.showExisting(for: url) { return }
        guard !renderingFiles.contains(url) else { return }
        renderingFiles.append(url)
        spectrogramStatus = .rendering(fileNames: renderingFiles.map(\.lastPathComponent))
        var failure: SpectrogramStatus?
        defer {
            renderingFiles.removeAll { $0 == url }
            // Other files may still be rendering; an error outlasts them only
            // when nothing else is left to report.
            spectrogramStatus = renderingFiles.isEmpty
                ? failure
                : .rendering(fileNames: renderingFiles.map(\.lastPathComponent))
        }
        do {
            let renderOutput = try await Task.detached(priority: .userInitiated) {
                try SpectrogramRenderer.render(fileURL: url)
            }.value
            let formatText = results.first { $0.fileURL == url }?.formatText ?? metadata(for: url).displayFormat
            let presentation = SpectrogramPresentation(
                fileURL: url,
                logPlot: renderOutput.logPlot,
                linearPlot: renderOutput.linearPlot,
                formatText: formatText,
                sampleRateHz: renderOutput.sampleRateHz,
                channelCount: renderOutput.channelCount,
                durationSeconds: renderOutput.durationSeconds
            )
            // Follows the file's row, and keeps the last value once it is gone.
            let cutoff = $results
                .compactMap { rows in rows.first { $0.fileURL == url } }
                .map { SpectrogramCutoff(outcome: $0.outcome, isAnalysed: $0.analysis != nil, cutoffHz: $0.cutoffHz) }
                .removeDuplicates()
                .eraseToAnyPublisher()
            SpectrogramWindowManager.shared.present(presentation, cutoff: cutoff)
        } catch {
            failure = .failed(fileName: url.lastPathComponent, message: error.localizedDescription)
        }
    }

    private func trainingCSV() -> String {
        let header = [
            "file_path",
            "file_name",
            "file_type",
            "reported_bitrate",
            "predicted_bitrate",
            "confidence_percent",
            "analysis_status",
            "expected_label",
            "expectation_type",
            "is_trainable",
            "is_match",
            "cutoff_khz",
            "gradient_cutoff_khz",
            "energy_cutoff_khz",
            "noise_floor_cutoff_khz",
            "cutoff_spread_khz",
            "cutoff_mean_deviation_khz",
            "cutoff_agreement",
            "temporal_cutoff_p10_khz",
            "temporal_cutoff_median_khz",
            "temporal_cutoff_p90_khz",
            "temporal_cutoff_spread_khz",
            "temporal_shelf_persistence",
            "cutoff_ratio",
            "drop_score",
            "stability",
            "suppression_score",
            "sample_support",
            "evidence_confidence",
            "classification_confidence",
            "model_confidence",
            "final_confidence",
            "integrity_defective",
            "declared_frames",
            "decoded_frames",
            "shortfall_seconds",
            "shortfall_ratio",
            "integrity_read_error",
            "clipped_samples",
            "clipping_ratio",
            "peak_amplitude",
            "longest_silence_seconds",
            "clipped_runs",
            "true_peak_dbtp",
            "true_peak_overs",
            "integrity_findings",
            "clipped_time_fraction",
            "longest_clipped_run_ms",
            "peaks_lower_bound",
            "mpeg_resyncs",
            "mpeg_missing_frames"
        ] + ExplicitResultCSV.header
        var lines = [header.map(ResultsCSV.quoted).joined(separator: ",")]
        for sample in trainingSamples {
            let features = sample.features
            var row: [String] = []
            row.append(sample.fileURL.path)
            row.append(sample.fileURL.lastPathComponent)
            row.append(sample.fileType)
            row.append(sample.reportedBitrate)
            row.append(sample.predictedBitrate)
            row.append(sample.confidenceText)
            row.append(sample.analysisStatus)
            row.append(sample.expectedLabel)
            row.append(sample.expectationType)
            row.append(sample.isTrainable ? "true" : "false")
            row.append(sample.isMatch.map { $0 ? "true" : "false" } ?? "")
            row.append(features?.cutoffKHzText ?? "")
            row.append(features?.gradientCutoffKHzText ?? "")
            row.append(features?.energyCutoffKHzText ?? "")
            row.append(features?.noiseFloorCutoffKHzText ?? "")
            row.append(features?.cutoffSpreadKHzText ?? "")
            row.append(features?.cutoffMeanDeviationKHzText ?? "")
            row.append(features?.cutoffAgreementText ?? "")
            row.append(features?.temporalCutoffP10KHzText ?? "")
            row.append(features?.temporalCutoffMedianKHzText ?? "")
            row.append(features?.temporalCutoffP90KHzText ?? "")
            row.append(features?.temporalCutoffSpreadKHzText ?? "")
            row.append(features?.temporalShelfPersistenceText ?? "")
            row.append(features?.cutoffRatioText ?? "")
            row.append(features?.dropScoreText ?? "")
            row.append(features?.stabilityText ?? "")
            row.append(features?.suppressionScoreText ?? "")
            row.append(features?.sampleSupportText ?? "")
            row.append(features?.evidenceConfidenceText ?? "")
            row.append(features?.classificationConfidenceText ?? "")
            row.append(features?.modelConfidenceText ?? "")
            row.append(features?.finalConfidenceText ?? "")
            let technical = sample.technicalEvidence
            row.append(technical.map { $0.isTechnicallyDefective ? "true" : "false" } ?? "")
            row.append(technical.map { String($0.declaredFrames) } ?? "")
            row.append(technical.map { String($0.decodedFrames) } ?? "")
            row.append(technical.map { String(format: "%.6f", $0.shortfallSeconds) } ?? "")
            row.append(technical.map { String(format: "%.6f", $0.shortfallRatio) } ?? "")
            row.append(technical?.readError ?? "")
            row.append(technical.map { String($0.clippedSamples) } ?? "")
            row.append(technical.map { String(format: "%.9f", $0.clippingRatio) } ?? "")
            row.append(technical.map { String(format: "%.6f", $0.peakAmplitude) } ?? "")
            row.append(technical.map { String(format: "%.6f", $0.longestSilenceSeconds) } ?? "")
            row.append(technical.map { String($0.clippedRuns) } ?? "")
            row.append(technical?.truePeakDBTP.map { String(format: "%.3f", $0) } ?? "")
            row.append(technical.map { String($0.truePeakOvers) } ?? "")
            row.append(technical?.findingKeys ?? "")
            row.append(technical.map { String(format: "%.6f", $0.clippedTimeFraction) } ?? "")
            row.append(technical.map { String(format: "%.3f", $0.longestClippedRunSeconds * 1000) } ?? "")
            row.append(technical.map { $0.peaksAreLowerBounds ? "true" : "false" } ?? "")
            row.append(technical?.mpegFrames.map { String($0.resyncs.count) } ?? "")
            row.append(technical?.mpegFrames.map { String($0.missingFrames) } ?? "")
            row.append(contentsOf: ExplicitResultCSV.fields(stream: sample.stream, source: sample.source, trace: sample.encodeTrace, wall: sample.codecWall))
            lines.append(row.map(ResultsCSV.quoted).joined(separator: ","))
        }
        return lines.joined(separator: "\n")
    }

    private static func timestampForFileName() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }

}

nonisolated enum NativeTrueBitrateAnalyzer {
    static func inspect(file: URL) -> FileMetadata {
        do {
            let audioFile = try openAudioFile(file)
            let format = audioFile.processingFormat
            return metadata(from: audioFile, fileURL: file, format: format)
        } catch {
            return FileMetadata(
                reportedBitrate: "N/A",
                bitrateMode: "Unknown",
                codecName: "Unknown",
                containerName: containerName(for: file),
                stream: inspectStreamProperties(file: file) ?? .unknown
            )
        }
    }

    static func inspectStreamIntegrity(file: URL) -> StreamIntegrityEvidence {
        let audioFile: AVAudioFile
        do {
            audioFile = try openAudioFile(file)
        } catch {
            return StreamIntegrityEvidence(
                declaredFrames: 0,
                decodedFrames: 0,
                sampleRate: 0,
                channelCount: 0,
                clippedSamples: 0,
                longestSilentFrames: 0,
                peakAmplitude: 0,
                readError: error.localizedDescription,
                openFailed: true
            )
        }

        let format = audioFile.processingFormat
        let sampleRate = format.sampleRate
        let channelCount = Int(format.channelCount)
        let storedFormat = audioFile.fileFormat.streamDescription.pointee
        let formatID = storedFormat.mFormatID
        // The system shortens a cut-off WAV file's length to the bytes that are
        // left, so the length its header states is read separately.
        var declaredFrames = max(0, audioFile.length)
        if formatID == kAudioFormatLinearPCM, storedFormat.mBytesPerFrame > 0,
           let bytes = waveDeclaredDataBytes(file: file) {
            declaredFrames = max(declaredFrames, AVAudioFramePosition(bytes / Int(storedFormat.mBytesPerFrame)))
        }
        let chunkFrames: AVAudioFrameCount = 32_768
        // A WAV or AIFF extension can hold ADPCM or µ-law; only linear PCM,
        // ALAC and FLAC are graded as lossless.
        let detectedCodec = CodecProfile.detect(formatID: formatID, fileExtension: file.pathExtension)
        let losslessFormats: Set<AudioFormatID> = [kAudioFormatLinearPCM, kAudioFormatAppleLossless, kAudioFormatFLAC]
        let codec = detectedCodec == .lossless && !losslessFormats.contains(formatID) ? .generic : detectedCodec
        let isMPEGAudio = isMPEGAudioStream(formatID: formatID, fileExtension: file.pathExtension)
        guard sampleRate > 0, channelCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
            return StreamIntegrityEvidence(
                declaredFrames: declaredFrames,
                decodedFrames: 0,
                sampleRate: sampleRate,
                channelCount: channelCount,
                clippedSamples: 0,
                longestSilentFrames: 0,
                peakAmplitude: 0,
                readError: sampleRate > 0 ? "Failed to allocate integrity buffer" : "Unsupported sample rate",
                codec: codec,
                isMPEGAudio: isMPEGAudio
            )
        }

        let thresholds = StreamIntegrityEvidence.Thresholds.self
        var decodedFrames: AVAudioFramePosition = 0
        var clippedSamples: Int64 = 0
        var clipping = ClippingAccumulator(
            channelCount: channelCount,
            blockFrames: max(1, Int64((sampleRate * thresholds.clippingBlockSeconds).rounded()))
        )
        var truePeak = TruePeakAccumulator(channelCount: channelCount)
        var currentSilentFrames: AVAudioFramePosition = 0
        var longestSilentFrames: AVAudioFramePosition = 0
        var peakAmplitude: Float = 0
        var readError: String?
        var reachedEndOfFileEarly = false
        var cancelled = false

        while declaredFrames == 0 || decodedFrames < declaredFrames {
            if Task.isCancelled {
                cancelled = true
                break
            }
            let requestedFrames: AVAudioFrameCount
            if declaredFrames == 0 {
                requestedFrames = chunkFrames
            } else {
                requestedFrames = AVAudioFrameCount(
                    min(AVAudioFramePosition(chunkFrames), declaredFrames - decodedFrames)
                )
            }

            do {
                try audioFile.read(into: buffer, frameCount: requestedFrames)
            } catch {
                // Core Audio reports the end of the decodable stream as an
                // end-of-file status rather than a zero-length read. Before the
                // declared length that is shortfall evidence, not a decode error.
                if isEndOfFile(error) {
                    reachedEndOfFileEarly = declaredFrames > 0
                } else {
                    readError = error.localizedDescription
                }
                break
            }

            guard buffer.frameLength > 0 else { break }
            let channels: [[Float]]
            do {
                channels = try extractChannelData(from: buffer)
            } catch {
                readError = error.localizedDescription
                break
            }
            let frameCount = Int(buffer.frameLength)
            var framePeaks = [Float](repeating: 0, count: frameCount)
            var magnitudes = [Float](repeating: 0, count: frameCount)

            for (channelIndex, channel) in channels.enumerated() {
                vDSP_vabs(channel, 1, &magnitudes, 1, vDSP_Length(frameCount))
                vDSP_vmax(framePeaks, 1, magnitudes, 1, &framePeaks, 1, vDSP_Length(frameCount))
                let fullScale = countMagnitudes(magnitudes, atLeast: thresholds.clippingLevel)
                clippedSamples += fullScale
                if fullScale > 0 || clipping.hasOpenRun(channelIndex: channelIndex) {
                    clipping.add(magnitudes, channelIndex: channelIndex, chunkStartFrame: Int64(decodedFrames))
                }
                truePeak.add(channel: channel, magnitudes: magnitudes, channelIndex: channelIndex)
            }

            var bufferPeak: Float = 0
            vDSP_maxv(framePeaks, 1, &bufferPeak, vDSP_Length(frameCount))
            peakAmplitude = max(peakAmplitude, bufferPeak)
            for framePeak in framePeaks {
                if framePeak < thresholds.silenceLevel {
                    currentSilentFrames += 1
                    longestSilentFrames = max(longestSilentFrames, currentSilentFrames)
                } else {
                    currentSilentFrames = 0
                }
            }
            decodedFrames += AVAudioFramePosition(buffer.frameLength)
        }

        clipping.finish(atFrame: Int64(decodedFrames))
        // The frame walk reads only container bytes. The system decoder
        // conceals MPEG sync loss and trusts a truncated stream's own length,
        // so neither shows up in the decode above.
        let mpegFrames = isMPEGAudio && !cancelled ? inspectMPEGFrames(file: file) : nil

        return StreamIntegrityEvidence(
            declaredFrames: declaredFrames,
            decodedFrames: decodedFrames,
            sampleRate: sampleRate,
            channelCount: channelCount,
            clippedSamples: clippedSamples,
            longestSilentFrames: longestSilentFrames,
            peakAmplitude: peakAmplitude,
            readError: readError,
            reachedEndOfFileEarly: reachedEndOfFileEarly,
            cancelled: cancelled,
            clippedRuns: clipping.runs,
            clippedRunSamples: clipping.runSamples,
            truePeakAmplitude: truePeak.peak,
            truePeakOvers: truePeak.overs,
            codec: codec,
            isMPEGAudio: isMPEGAudio,
            clippedBlocks: clipping.clippedBlockCount,
            totalBlocks: clipping.totalBlocks,
            longestClippedRunFrames: clipping.longestRun,
            mpegFrames: mpegFrames
        )
    }

    /// MPEG-1/2/2.5 Layer I–III audio, by stream format or extension.
    static func isMPEGAudioStream(formatID: AudioFormatID, fileExtension: String) -> Bool {
        switch formatID {
        case kAudioFormatMPEGLayer1, kAudioFormatMPEGLayer2, kAudioFormatMPEGLayer3:
            return true
        default:
            return ["mp3", "mp2", "mp1", "mpga"].contains(fileExtension.lowercased())
        }
    }

    // MARK: - Stream properties

    /// Reads the typed stream properties from an open audio file. `audioFile`
    /// supplies the decoded frame count when it opened; without it the
    /// duration is unknown.
    private static func streamProperties(
        audioFileID: AudioFileID,
        fileURL: URL,
        audioFile: AVAudioFile?
    ) -> StreamProperties {
        func property<Value: BitwiseCopyable>(_ id: AudioFilePropertyID, _ initial: Value) -> Value? {
            var value = initial
            var size = UInt32(MemoryLayout<Value>.size)
            return AudioFileGetProperty(audioFileID, id, &size, &value) == noErr ? value : nil
        }

        var stream = StreamProperties()
        stream.containerTypeID = property(kAudioFilePropertyFileFormat, AudioFileTypeID(0))
        let dataFormat = property(kAudioFilePropertyDataFormat, AudioStreamBasicDescription())

        // The first format-list entry is the richest layer: HE-AAC's data
        // format describes only its half-rate AAC-LC core.
        var richest: AudioFormatListItem?
        var listSize: UInt32 = 0
        if AudioFileGetPropertyInfo(audioFileID, kAudioFilePropertyFormatList, &listSize, nil) == noErr,
           listSize >= UInt32(MemoryLayout<AudioFormatListItem>.size) {
            var items = [AudioFormatListItem](
                repeating: AudioFormatListItem(),
                count: Int(listSize) / MemoryLayout<AudioFormatListItem>.size
            )
            if AudioFileGetProperty(audioFileID, kAudioFilePropertyFormatList, &listSize, &items) == noErr,
               listSize >= UInt32(MemoryLayout<AudioFormatListItem>.size) {
                richest = items.first
            }
        }

        let formatID = richest?.mASBD.mFormatID ?? dataFormat?.mFormatID
            ?? audioFile?.fileFormat.streamDescription.pointee.mFormatID
        let codec = formatID.map(StreamCodec.init(formatID:))
        stream.codec = codec

        if let audioFile {
            stream.sampleRateHz = audioFile.fileFormat.sampleRate
            stream.channelCount = Int(audioFile.fileFormat.channelCount)
            stream.declaredFrames = max(0, audioFile.length)
        } else if let asbd = richest?.mASBD ?? dataFormat {
            stream.sampleRateHz = asbd.mSampleRate > 0 ? asbd.mSampleRate : nil
            stream.channelCount = asbd.mChannelsPerFrame > 0 ? Int(asbd.mChannelsPerFrame) : nil
        }
        if let tag = richest?.mChannelLayoutTag,
           tag != 0, tag & 0xFFFF_0000 != kAudioChannelLayoutTag_Unknown {
            stream.channelLayoutTag = tag
        }

        if let dataFormat {
            switch codec {
            case .linearPCM? where dataFormat.mBitsPerChannel > 0:
                stream.bitDepth = DeclaredBitDepth(
                    bits: Int(dataFormat.mBitsPerChannel),
                    isFloat: dataFormat.mFormatFlags & kAudioFormatFlagIsFloat != 0
                )
            case .appleLossless?, .flac?:
                // Both carry the source depth in their format flags.
                let depths: [UInt32: Int] = [1: 16, 2: 20, 3: 24, 4: 32]
                if let bits = depths[dataFormat.mFormatFlags] {
                    stream.bitDepth = DeclaredBitDepth(bits: bits, isFloat: false)
                }
            default:
                break
            }
        }

        if let bytes = property(kAudioFilePropertyAudioDataByteCount, UInt64(0)), bytes > 0 {
            stream.audioDataByteCount = Int64(clamping: bytes)
        }
        if let bitRate = property(kAudioFilePropertyBitRate, UInt32(0)), bitRate > 0 {
            stream.systemBitrateBps = Int(bitRate)
        }

        switch codec {
        case .linearPCM?:
            stream.rateControl = .pcm
        case .appleLossless?, .flac?:
            stream.rateControl = .lossless
        case let codec? where codec.isAAC:
            if let cookie = magicCookie(audioFileID: audioFileID),
               let rates = mpeg4DecoderConfigBitrates(cookie: cookie) {
                if rates.average > 0 {
                    stream.claimedBitrateBps = rates.average
                    stream.claimedBitrateSource = .mpeg4DecoderConfig
                    stream.rateControl = .constantOrAverage
                } else if rates.maximum > 0 {
                    stream.rateControl = .variable
                }
            }
        case .mp3?:
            if let declaration = mpegStreamDeclaration(file: fileURL) {
                stream.encoder = declaration.encoder
                switch declaration.headerTag {
                case "Info"?:
                    stream.rateControl = .constant
                    if let kbps = declaration.firstAudioFrameKbps {
                        stream.claimedBitrateBps = kbps * 1_000
                        stream.claimedBitrateSource = .mpegInfoTaggedStream
                    }
                case "Xing"?, "VBRI"?:
                    stream.rateControl = .variable
                default:
                    if let kbps = declaration.firstAudioFrameKbps {
                        stream.claimedBitrateBps = kbps * 1_000
                        stream.claimedBitrateSource = .mpegFirstFrame
                    }
                }
            }
        default:
            break
        }
        return stream
    }

    /// Stream properties for a file that may not decode: opens it with Audio
    /// File Services alone when `AVAudioFile` cannot.
    static func inspectStreamProperties(file: URL) -> StreamProperties? {
        var audioFileID: AudioFileID?
        guard AudioFileOpenURL(file as CFURL, .readPermission, 0, &audioFileID) == noErr, let audioFileID else {
            return nil
        }
        defer { AudioFileClose(audioFileID) }
        return streamProperties(audioFileID: audioFileID, fileURL: file, audioFile: try? openAudioFile(file))
    }

    private static func magicCookie(audioFileID: AudioFileID) -> [UInt8]? {
        var size: UInt32 = 0
        guard AudioFileGetPropertyInfo(audioFileID, kAudioFilePropertyMagicCookieData, &size, nil) == noErr,
              size > 0, size < 1 << 20 else { return nil }
        var cookie = [UInt8](repeating: 0, count: Int(size))
        guard AudioFileGetProperty(audioFileID, kAudioFilePropertyMagicCookieData, &size, &cookie) == noErr else {
            return nil
        }
        return Array(cookie.prefix(Int(size)))
    }

    /// Maximum and average bitrates from an MPEG-4 elementary stream
    /// descriptor (ISO/IEC 14496-1): the ES descriptor (tag 3), optionally
    /// after a 4-byte version and flags, holds a decoder configuration
    /// descriptor (tag 4) whose bytes 5–8 and 9–12 are the maximum and
    /// average bitrates. An average of zero states no average (variable
    /// bitrate). Any malformed structure returns nil.
    static func mpeg4DecoderConfigBitrates(cookie: [UInt8]) -> (maximum: Int, average: Int)? {
        func length(at index: inout Int) -> Int? {
            var value = 0
            for _ in 0..<4 {
                guard index < cookie.count else { return nil }
                let byte = cookie[index]
                index += 1
                value = value << 7 | Int(byte & 0x7F)
                if byte & 0x80 == 0 { return value }
            }
            return value
        }
        func bigEndian(_ index: Int) -> Int {
            (0..<4).reduce(0) { $0 << 8 | Int(cookie[index + $1]) }
        }
        func decoderConfig(at start: Int) -> (maximum: Int, average: Int)? {
            var index = start + 1
            guard let size = length(at: &index), index + 13 <= cookie.count, size >= 13 else { return nil }
            return (bigEndian(index + 5), bigEndian(index + 9))
        }
        for start in [0, 4] where start < cookie.count {
            if cookie[start] == 0x04 { return decoderConfig(at: start) }
            guard cookie[start] == 0x03 else { continue }
            var index = start + 1
            guard let size = length(at: &index) else { return nil }
            let end = min(cookie.count, index + size)
            guard index + 3 <= end else { return nil }
            let flags = cookie[index + 2]
            index += 3
            if flags & 0x80 != 0 { index += 2 }
            if flags & 0x40 != 0 {
                guard index < end else { return nil }
                index += 1 + Int(cookie[index])
            }
            if flags & 0x20 != 0 { index += 2 }
            while index < end {
                if cookie[index] == 0x04 { return decoderConfig(at: index) }
                index += 1
                guard let skip = length(at: &index) else { return nil }
                index += skip
            }
            return nil
        }
        return nil
    }

    /// What the start of an MPEG audio stream declares.
    struct MPEGStreamDeclaration: Equatable {
        /// "Xing", "Info" or "VBRI" when the first frame is a header frame.
        let headerTag: String?
        /// Bitrate of the first audio frame, after any header frame.
        let firstAudioFrameKbps: Int?
        var encoder: MPEGEncoderTag? = nil
    }

    /// Reads the leading frames of an MPEG audio file, past any ID3v2 tag.
    static func mpegStreamDeclaration(file: URL) -> MPEGStreamDeclaration? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 10) else { return nil }
        var skip = 0
        head.withUnsafeBytes { bytes in
            skip = id3v2Length(in: bytes, at: 0, end: bytes.count) ?? 0
        }
        guard (try? handle.seek(toOffset: UInt64(skip))) != nil,
              let data = try? handle.read(upToCount: 64 * 1_024), !data.isEmpty else { return nil }
        return data.withUnsafeBytes { mpegStreamDeclaration(bytes: $0) }
    }

    static func mpegStreamDeclaration(bytes: UnsafeRawBufferPointer) -> MPEGStreamDeclaration? {
        var position = 0
        while let length = id3v2Length(in: bytes, at: position, end: bytes.count) {
            position += length
        }
        while position + 4 <= bytes.count {
            if let header = mpegFrameHeader(in: bytes, at: position, end: bytes.count),
               mpegFramesChain(in: bytes, from: position, key: nil, end: bytes.count) {
                guard let info = mpegHeaderFrameCount(in: bytes, frameOffset: position, header: header) else {
                    return MPEGStreamDeclaration(headerTag: nil, firstAudioFrameKbps: header.bitrateKbps)
                }
                let next = mpegFrameHeader(in: bytes, at: position + header.byteLength, end: bytes.count)
                return MPEGStreamDeclaration(
                    headerTag: info.tag,
                    firstAudioFrameKbps: next?.key == header.key ? next?.bitrateKbps : nil,
                    encoder: mpegEncoderTag(in: bytes, frameOffset: position, header: header)
                )
            }
            position += 1
        }
        return nil
    }

    // MARK: - FLAC the system cannot open as it is

    /// Opens a file for decoding. The system gives no length to FLAC in an Ogg
    /// container, and stops after its first page, nor to a FLAC file whose
    /// header leaves the length out. It refuses a FLAC file that states very
    /// small blocks. All are first copied to a plain FLAC file with its header
    /// corrected, which is gone again by the time this returns.
    static func openAudioFile(_ file: URL) throws -> AVAudioFile {
        guard let data = try? Data(contentsOf: file, options: .alwaysMapped),
              let stream = try data.withUnsafeBytes({
                  try oggFLACStream(bytes: $0) ?? flacStreamWithoutLength(bytes: $0) ?? flacStreamWithSmallBlocks(bytes: $0)
              }) else {
            return try AVAudioFile(forReading: file)
        }
        let copy = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).flac")
        // The open file stays readable after its name is removed.
        defer { try? FileManager.default.removeItem(at: copy) }
        do {
            try write(stream, of: data, to: copy)
        } catch {
            throw AnalyzerError.cannotCopyStream
        }
        return try AVAudioFile(forReading: copy)
    }

    /// Writes a FLAC stream found in the file `data` as a plain FLAC file.
    private static func write(_ stream: FLACStream, of data: Data, to copy: URL) throws {
        try Data().write(to: copy, options: .withoutOverwriting)
        let handle = try FileHandle(forUpdating: copy)
        defer { try? handle.close() }
        var pending = Data()
        for range in stream.ranges {
            pending.append(data[range])
            if pending.count >= 1 << 20 {
                try handle.write(contentsOf: pending)
                pending.removeAll(keepingCapacity: true)
            }
        }
        try handle.write(contentsOf: pending)

        // Blocks also carry their own size, which is what the decoder uses, so
        // a larger one here only gets the file opened.
        try handle.seek(toOffset: 8)
        if let field = try handle.read(upToCount: 4), field.count == 4, statesSmallBlocks(field) {
            let size = [UInt8(smallestDecodableFLACBlock >> 8), UInt8(smallestDecodableFLACBlock & 0xFF)]
            try handle.seek(toOffset: 8)
            try handle.write(contentsOf: Data(size + size))
        }

        // The low 36 bits here are the stream's length, or zero when the
        // encoder left it out. The decoder needs it.
        try handle.seek(toOffset: 18)
        if let field = try handle.read(upToCount: 8), field.count == 8 {
            let packed = field.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            if packed & (1 << 36 - 1) == 0, (1..<(1 << 36)).contains(stream.frames) {
                let filled = packed | UInt64(stream.frames)
                try handle.seek(toOffset: 18)
                try handle.write(contentsOf: Data((0..<8).map { UInt8(truncatingIfNeeded: filled >> (56 - 8 * $0)) }))
            }
        }
    }

    struct FLACStream: Equatable {
        /// The parts of the file that, joined, are a plain FLAC stream.
        var ranges: [Range<Int>] = []
        /// The length by the positions the audio itself carries, or zero if it
        /// gives none. Audio missing from the middle still counts.
        var frames: Int64 = 0
    }

    /// Finds the FLAC stream in an Ogg file: nil if it holds none, an error if
    /// it holds several. A page cut off at the end is left out, and damage
    /// between pages is skipped.
    static func oggFLACStream(bytes: UnsafeRawBufferPointer) throws -> FLACStream? {
        func isPage(_ offset: Int) -> Bool {
            bytes[offset] == 0x4F && bytes[offset + 1] == 0x67 && bytes[offset + 2] == 0x67 && bytes[offset + 3] == 0x53
        }
        guard bytes.count >= 27, isPage(0) else { return nil }

        var stream = FLACStream()
        var serial: Int?
        var firstPosition: Int64?
        // Frames of audio in the packets before the first known position.
        var leadingFrames: Int64 = 0
        var packetFrames: Int64 = 0
        var startsPacket = true
        var offset = 0
        while offset + 27 <= bytes.count {
            guard isPage(offset) else {
                offset += 1
                continue
            }
            let segments = offset + 27
            let body = segments + Int(bytes[offset + 26])
            guard body <= bytes.count else { break }
            let end = (segments..<body).reduce(body) { $0 + Int(bytes[$1]) }
            guard end <= bytes.count else { break }
            let pageSerial = littleEndianUInt32(bytes, at: offset + 14)
            let isFirst = bytes[offset + 5] & 0x2 != 0
            let position = (0..<8).reduce(Int64(0)) { $0 | Int64(bytes[offset + 6 + $1]) << (8 * Int64($1)) }
            offset = end

            if isFirst {
                // The first packet is the plain stream's opening, after nine
                // bytes of its own except in files from the oldest encoders.
                let start: Int
                if end >= body + 13, bytes[body] == 0x7F, matches(bytes, at: body + 1, "FLAC"), matches(bytes, at: body + 9, "fLaC") {
                    start = body + 9
                } else if end >= body + 4, matches(bytes, at: body, "fLaC") {
                    start = body
                } else {
                    continue
                }
                guard serial == nil else { throw AnalyzerError.multipleOggStreams }
                serial = pageSerial
                stream.ranges.append(start..<end)
                continue
            }
            guard serial != nil else { return nil }
            guard pageSerial == serial else { continue }
            stream.ranges.append(body..<end)

            if firstPosition == nil {
                var packet = body
                for segment in segments..<body {
                    if startsPacket { packetFrames = flacBlock(in: bytes, at: packet, end: end)?.frames ?? 0 }
                    packet += Int(bytes[segment])
                    startsPacket = bytes[segment] < 255
                    if startsPacket { leadingFrames += packetFrames }
                }
            }
            // A page on which no packet ends has the position −1.
            if position > 0, leadingFrames > 0 {
                // A recording that joined a broadcast does not begin at zero.
                let first = firstPosition ?? max(0, position - leadingFrames)
                firstPosition = first
                // The last page decides, so one damaged position does no harm.
                stream.frames = max(0, position - first)
            }
        }
        return serial == nil ? nil : stream
    }

    /// A plain FLAC file whose header leaves the length out, as one written to
    /// a stream does, or nil for any other file. The first and last blocks of
    /// audio say where they belong, which gives the length.
    static func flacStreamWithoutLength(bytes: UnsafeRawBufferPointer) -> FLACStream? {
        var start = 0
        while let length = id3v2Length(in: bytes, at: start, end: bytes.count) { start += length }
        guard matches(bytes, at: start, "fLaC"), start + 42 <= bytes.count, bytes[start + 4] & 0x7F == 0,
              bytes[start + 21] & 0x0F == 0, bytes[(start + 22)..<(start + 26)].allSatisfy({ $0 == 0 })
        else { return nil }

        // The decoder drops the last block when a tag follows it.
        let end = mpegAudioEnd(in: bytes)
        var audio = start + 4
        while let header = bigEndianUInt32(bytes, at: audio) {
            audio += 4 + header & 0xFF_FFFF
            if header & 0x8000_0000 != 0 { break }
        }
        guard let first = flacBlock(in: bytes, at: audio, end: end) else { return nil }
        // Blocks of one stream agree on the sample rate and the numbering.
        guard let last = (audio..<end).reversed().lazy.compactMap({ offset -> FLACBlock? in
            guard bytes[offset] == 0xFF, offset + 2 < end, bytes[offset + 1] == bytes[audio + 1],
                  bytes[offset + 2] & 0x0F == bytes[audio + 2] & 0x0F else { return nil }
            return flacBlock(in: bytes, at: offset, end: end)
        }).first else { return nil }

        // Blocks are numbered in samples, or by count when all but the last
        // have the size the header gives.
        let blockSize = Int64(bytes[start + 10]) << 8 | Int64(bytes[start + 11])
        let unit = first.isNumberedInFrames ? 1 : blockSize
        let frames = (last.number - first.number) * unit + last.frames
        guard frames > 0 else { return nil }
        let ranges = stride(from: start, to: end, by: 1 << 20).map { $0..<min($0 + 1 << 20, end) }
        return FLACStream(ranges: ranges, frames: frames)
    }

    /// The smallest block size the system decoder accepts in a FLAC header.
    private static let smallestDecodableFLACBlock = 192

    /// Whether the smallest and largest block sizes of a FLAC header, two bytes
    /// each, are one size too small for the system decoder. Streams that mix
    /// sizes are left alone: it cannot decode those whatever the header says.
    private static func statesSmallBlocks(_ field: some Collection<UInt8>) -> Bool {
        let sizes = field.map(Int.init)
        let smallest = sizes[0] << 8 | sizes[1]
        return (1..<smallestDecodableFLACBlock).contains(smallest) && smallest == sizes[2] << 8 | sizes[3]
    }

    /// A plain FLAC file in blocks too small for the system decoder, or nil for
    /// any other file. Converting an MP3 with FFmpeg can make one, because the
    /// first piece of decoded audio, cut short to remove the encoder's padding,
    /// sets the block size.
    static func flacStreamWithSmallBlocks(bytes: UnsafeRawBufferPointer) -> FLACStream? {
        var start = 0
        while let length = id3v2Length(in: bytes, at: start, end: bytes.count) { start += length }
        guard matches(bytes, at: start, "fLaC"), start + 42 <= bytes.count, bytes[start + 4] & 0x7F == 0,
              statesSmallBlocks(bytes[(start + 8)..<(start + 12)]) else { return nil }
        let end = mpegAudioEnd(in: bytes)
        return FLACStream(ranges: stride(from: start, to: end, by: 1 << 20).map { $0..<min($0 + 1 << 20, end) })
    }

    private struct FLACBlock {
        var frames: Int64
        /// The position of the first frame, or the count of blocks before it.
        var number: Int64
        var isNumberedInFrames: Bool
    }

    /// The header of the FLAC block that starts at `offset`, or nil if none does.
    private static func flacBlock(in bytes: UnsafeRawBufferPointer, at offset: Int, end: Int) -> FLACBlock? {
        guard offset + 6 <= end, bytes[offset] == 0xFF, bytes[offset + 1] & 0xFE == 0xF8,
              bytes[offset + 2] & 0x0F != 0x0F, bytes[offset + 3] & 1 == 0 else { return nil }
        // The number is coded like a UTF-8 character of up to seven bytes.
        let lead = bytes[offset + 4]
        let ones = (~lead).leadingZeroBitCount
        guard ones != 1, ones < 8 else { return nil }
        var next = offset + 4 + max(1, ones)
        guard next < end else { return nil }
        var number = ones == 0 ? Int64(lead) : Int64(lead & (0x7F >> ones))
        for index in (offset + 5)..<max(offset + 5, next) {
            guard bytes[index] & 0xC0 == 0x80 else { return nil }
            number = number << 6 | Int64(bytes[index] & 0x3F)
        }

        /// Reads a value written out after the number.
        func value(bytes count: Int) -> Int64? {
            guard next + count < end else { return nil }
            defer { next += count }
            return (next..<(next + count)).reduce(0) { $0 << 8 | Int64(bytes[$1]) }
        }
        let frames: Int64
        switch bytes[offset + 2] >> 4 {
        case 1: frames = 192
        case let code where (2...5).contains(code): frames = 576 << Int64(code - 2)
        case 6:
            guard let size = value(bytes: 1) else { return nil }
            frames = size + 1
        case 7:
            guard let size = value(bytes: 2) else { return nil }
            frames = size + 1
        case let code where code >= 8: frames = 256 << Int64(code - 8)
        default: return nil
        }
        switch bytes[offset + 2] & 0x0F {
        case 12: guard value(bytes: 1) != nil else { return nil }
        case 13, 14: guard value(bytes: 2) != nil else { return nil }
        default: break
        }
        // CRC-8, polynomial x⁸ + x² + x + 1, closes the header.
        let checksum = (offset..<next).reduce(UInt8(0)) { sum, index in
            (0..<8).reduce(sum ^ bytes[index]) { value, _ in value & 0x80 != 0 ? value << 1 ^ 0x07 : value << 1 }
        }
        guard checksum == bytes[next] else { return nil }
        return FLACBlock(frames: frames, number: number, isNumberedInFrames: bytes[offset + 1] & 1 == 1)
    }

    // MARK: - WAV declared length

    /// The size a WAV, RF64 or BW64 header gives for its audio, or nil when it
    /// gives none: a program that writes to a stream cannot go back to fill the
    /// size in, and leaves zero or a value near a 32-bit limit.
    static func waveDeclaredDataBytes(file: URL) -> Int? {
        guard let data = try? Data(contentsOf: file, options: .alwaysMapped) else { return nil }
        return data.withUnsafeBytes { bytes in waveDeclaredDataBytes(bytes: bytes) }
    }

    static func waveDeclaredDataBytes(bytes: UnsafeRawBufferPointer) -> Int? {
        let isLong = matches(bytes, at: 0, "RF64") || matches(bytes, at: 0, "BW64")
        guard isLong || matches(bytes, at: 0, "RIFF"), matches(bytes, at: 8, "WAVE") else { return nil }
        var longSize: Int?
        var offset = 12
        // Far more chunks than a real file has, in case one is broken.
        for _ in 0..<1_000 {
            guard let size = littleEndianUInt32(bytes, at: offset + 4) else { return nil }
            if matches(bytes, at: offset, "data") {
                // 64-bit files keep the size in the `ds64` chunk instead.
                if isLong, size == 0xFFFF_FFFF { return longSize }
                let isPlaceholder = size == 0 || (0x7FFF_0000...0x8000_FFFF).contains(size) || size >= 0xFFFF_0000
                return isPlaceholder ? nil : size
            }
            if isLong, matches(bytes, at: offset, "ds64"),
               let low = littleEndianUInt32(bytes, at: offset + 16),
               let high = littleEndianUInt32(bytes, at: offset + 20),
               high < 1 << 16, low > 0 || high > 0 {
                longSize = high << 32 | low
            }
            offset += 8 + size + size % 2
        }
        return nil
    }

    // MARK: - MPEG audio frame integrity

    /// One MPEG audio frame header. `key` (version, layer, sample rate) must
    /// stay constant through a stream.
    nonisolated struct MPEGFrameHeader: Equatable {
        struct Key: Equatable { let version: Int; let layer: Int; let sampleRate: Int }
        let key: Key
        let byteLength: Int
        let samplesPerFrame: Int
        let bitrateKbps: Int
        let hasCRC: Bool
        let isMono: Bool
        var isMPEG1: Bool { key.version == 3 }
    }

    private static let mpegSampleRates: [Int: [Int]] = [
        3: [44_100, 48_000, 32_000],
        2: [22_050, 24_000, 16_000],
        0: [11_025, 12_000, 8_000],
    ]
    private static let mpeg1Bitrates: [Int: [Int]] = [
        1: [0, 32, 64, 96, 128, 160, 192, 224, 256, 288, 320, 352, 384, 416, 448],
        2: [0, 32, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384],
        3: [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320],
    ]
    private static let mpeg2Bitrates: [Int: [Int]] = [
        1: [0, 32, 48, 56, 64, 80, 96, 112, 128, 144, 160, 176, 192, 224, 256],
        2: [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
        3: [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160],
    ]

    /// Parses a frame header at `offset`. Free-format, reserved and invalid
    /// headers return nil.
    static func mpegFrameHeader(in bytes: UnsafeRawBufferPointer, at offset: Int, end: Int) -> MPEGFrameHeader? {
        guard offset >= 0, offset + 4 <= end else { return nil }
        let b0 = bytes[offset], b1 = bytes[offset + 1], b2 = bytes[offset + 2], b3 = bytes[offset + 3]
        guard b0 == 0xFF, b1 & 0xE0 == 0xE0 else { return nil }
        let version = Int((b1 >> 3) & 0x3)
        let layerBits = Int((b1 >> 1) & 0x3)
        let bitrateIndex = Int(b2 >> 4)
        let sampleRateIndex = Int((b2 >> 2) & 0x3)
        let padding = Int((b2 >> 1) & 0x1)
        guard version != 1, layerBits != 0, bitrateIndex != 0, bitrateIndex != 15,
              sampleRateIndex != 3, b3 & 0x3 != 2,
              let sampleRate = mpegSampleRates[version]?[sampleRateIndex] else { return nil }
        let layer = 4 - layerBits
        let isMPEG1 = version == 3
        guard let kbps = (isMPEG1 ? mpeg1Bitrates : mpeg2Bitrates)[layer]?[bitrateIndex] else { return nil }
        let bitrate = kbps * 1000
        let byteLength: Int
        let samplesPerFrame: Int
        switch layer {
        case 1:
            byteLength = (12 * bitrate / sampleRate + padding) * 4
            samplesPerFrame = 384
        case 2:
            byteLength = 144 * bitrate / sampleRate + padding
            samplesPerFrame = 1152
        default:
            byteLength = (isMPEG1 ? 144 : 72) * bitrate / sampleRate + padding
            samplesPerFrame = isMPEG1 ? 1152 : 576
        }
        guard byteLength > 4 else { return nil }
        return MPEGFrameHeader(
            key: .init(version: version, layer: layer, sampleRate: sampleRate),
            byteLength: byteLength,
            samplesPerFrame: samplesPerFrame,
            bitrateKbps: kbps,
            hasCRC: b1 & 0x1 == 0,
            isMono: (b3 >> 6) & 0x3 == 3
        )
    }

    /// True when `count` consecutive headers chain from `offset` with the same
    /// key, or the chain runs into the end of the audio region.
    private static func mpegFramesChain(
        in bytes: UnsafeRawBufferPointer,
        from offset: Int,
        key: MPEGFrameHeader.Key?,
        end: Int,
        count: Int = 3
    ) -> Bool {
        var position = offset
        var expected = key
        for index in 0..<count {
            guard let header = mpegFrameHeader(in: bytes, at: position, end: end),
                  expected == nil || header.key == expected else { return false }
            expected = header.key
            position += header.byteLength
            // Running into the end counts only after a second header, or when
            // the frame ends exactly there: one random header is not a chain.
            if position >= end { return index > 0 || position == end }
        }
        return true
    }

    /// Size of an ID3v2 tag at `offset`, including any footer.
    private static func id3v2Length(in bytes: UnsafeRawBufferPointer, at offset: Int, end: Int) -> Int? {
        guard offset + 10 <= end,
              bytes[offset] == 0x49, bytes[offset + 1] == 0x44, bytes[offset + 2] == 0x33 else { return nil }
        let size = (Int(bytes[offset + 6] & 0x7F) << 21) | (Int(bytes[offset + 7] & 0x7F) << 14)
            | (Int(bytes[offset + 8] & 0x7F) << 7) | Int(bytes[offset + 9] & 0x7F)
        return 10 + size + (bytes[offset + 5] & 0x10 != 0 ? 10 : 0)
    }

    /// Size of a tag embedded between frames, as joined files carry: ID3v2,
    /// a 128-byte ID3v1 block, or an APEv2 tag that starts with its header.
    private static func midStreamTagLength(in bytes: UnsafeRawBufferPointer, at offset: Int, end: Int) -> Int? {
        if let length = id3v2Length(in: bytes, at: offset, end: end) { return length }
        if offset + 128 <= end, matches(bytes, at: offset, "TAG") { return 128 }
        if offset + 32 <= end, matches(bytes, at: offset, "APETAGEX"),
           let size = littleEndianUInt32(bytes, at: offset + 12), size > 0 {
            return 32 + size
        }
        return nil
    }

    private static func matches(_ bytes: UnsafeRawBufferPointer, at offset: Int, _ ascii: String) -> Bool {
        let pattern = Array(ascii.utf8)
        guard offset >= 0, offset + pattern.count <= bytes.count else { return false }
        return pattern.indices.allSatisfy { bytes[offset + $0] == pattern[$0] }
    }

    private static func bigEndianUInt32(_ bytes: UnsafeRawBufferPointer, at offset: Int) -> Int? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        return (Int(bytes[offset]) << 24) | (Int(bytes[offset + 1]) << 16)
            | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
    }

    private static func littleEndianUInt32(_ bytes: UnsafeRawBufferPointer, at offset: Int) -> Int? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        return Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            | (Int(bytes[offset + 2]) << 16) | (Int(bytes[offset + 3]) << 24)
    }

    /// End of the audio region once trailing ID3v1, APEv2 and Lyrics3v2 tags
    /// are removed.
    private static func mpegAudioEnd(in bytes: UnsafeRawBufferPointer) -> Int {
        var end = bytes.count
        var changed = true
        while changed {
            changed = false
            if end >= 128, matches(bytes, at: end - 128, "TAG") {
                end -= 128
                changed = true
            }
            if end >= 32, matches(bytes, at: end - 32, "APETAGEX"),
               let size = littleEndianUInt32(bytes, at: end - 20),
               let flags = littleEndianUInt32(bytes, at: end - 12) {
                let total = size + (flags & 0x8000_0000 != 0 ? 32 : 0)
                if total > 0, total <= end {
                    end -= total
                    changed = true
                }
            }
            if end >= 15, matches(bytes, at: end - 9, "LYRICS200") {
                let digits = (0..<6).map { bytes[end - 15 + $0] }
                if digits.allSatisfy({ (0x30...0x39).contains($0) }),
                   let size = Int(String(decoding: digits, as: UTF8.self)),
                   size + 15 <= end {
                    end -= size + 15
                    changed = true
                }
            }
        }
        return end
    }

    /// Where a Xing or Info tag starts in a layer III header frame.
    private static func xingTag(
        in bytes: UnsafeRawBufferPointer,
        frameOffset offset: Int,
        header: MPEGFrameHeader
    ) -> (tag: String, offset: Int)? {
        let sideInfo = header.isMPEG1 ? (header.isMono ? 17 : 32) : (header.isMono ? 9 : 17)
        // Encoders write the tag straight after the side information and do
        // not count a CRC; the CRC-shifted position is accepted as well.
        let candidates = [offset + 4 + sideInfo] + (header.hasCRC ? [offset + 6 + sideInfo] : [])
        for tagOffset in candidates {
            for tag in ["Xing", "Info"] where matches(bytes, at: tagOffset, tag) {
                return (tag, tagOffset)
            }
        }
        return nil
    }

    /// The encoder text and low-pass that follow the optional Xing fields.
    /// The low-pass byte counts hundreds of hertz and zero means not stated,
    /// which is what encoders that copy the tag without filling it in write.
    /// It is read from LAME alone: old FFmpeg versions let a longer version
    /// text run on over it.
    private static func mpegEncoderTag(
        in bytes: UnsafeRawBufferPointer,
        frameOffset: Int,
        header: MPEGFrameHeader
    ) -> MPEGEncoderTag? {
        guard header.key.layer == 3,
              let (_, tagOffset) = xingTag(in: bytes, frameOffset: frameOffset, header: header),
              let flags = bigEndianUInt32(bytes, at: tagOffset + 4) else { return nil }
        // Frame count, byte count, seek table and quality, each when flagged.
        let fields = [(0x1, 4), (0x2, 4), (0x4, 100), (0x8, 4)]
        let start = tagOffset + 8 + fields.reduce(0) { $0 + (flags & $1.0 != 0 ? $1.1 : 0) }
        guard start + 11 <= min(bytes.count, frameOffset + header.byteLength) else { return nil }
        let text = (0..<9).map { bytes[start + $0] }
        guard (0x41...0x5A).contains(text[0]), text.allSatisfy({ $0 == 0 || (0x20...0x7E).contains($0) }) else {
            return nil
        }
        let name = String(decoding: text.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        let lowpass = name.hasPrefix("LAME") ? Double(bytes[start + 10]) * 100 : 0
        return MPEGEncoderTag(name: name, lowpassHz: lowpass > 0 ? lowpass : nil)
    }

    /// The frame count a Xing, Info or VBRI header in the first frame declares.
    private static func mpegHeaderFrameCount(
        in bytes: UnsafeRawBufferPointer,
        frameOffset offset: Int,
        header: MPEGFrameHeader
    ) -> (tag: String, frames: Int?)? {
        guard header.key.layer == 3 else { return nil }
        if let (tag, tagOffset) = xingTag(in: bytes, frameOffset: offset, header: header) {
            guard let flags = bigEndianUInt32(bytes, at: tagOffset + 4) else { return (tag, nil) }
            return (tag, flags & 0x1 != 0 ? bigEndianUInt32(bytes, at: tagOffset + 8) : nil)
        }
        if matches(bytes, at: offset + 36, "VBRI") {
            // The VBRI count includes the VBRI frame itself.
            return ("VBRI", bigEndianUInt32(bytes, at: offset + 50).map { max(0, $0 - 1) })
        }
        return nil
    }

    /// Walks MPEG audio frame headers through the file's bytes. A stream locks
    /// on the first header that chains to two more with the same version,
    /// layer and sample rate; leading junk before it is ignored. After that,
    /// every place where the next header is not where the previous frame's
    /// length says, and no embedded tag is there either, is a resync. A Xing, Info or VBRI first frame is not
    /// counted as audio, and its frame count is kept for comparison.
    static func inspectMPEGFrames(file: URL) -> MPEGFrameIntegrity? {
        guard let data = try? Data(contentsOf: file, options: .alwaysMapped) else { return nil }
        return data.withUnsafeBytes { bytes in inspectMPEGFrames(bytes: bytes) }
    }

    static func inspectMPEGFrames(bytes: UnsafeRawBufferPointer) -> MPEGFrameIntegrity? {
        var position = 0
        while let length = id3v2Length(in: bytes, at: position, end: bytes.count) {
            position += length
        }
        let end = mpegAudioEnd(in: bytes)

        var key: MPEGFrameHeader.Key?
        var samplesPerFrame = 0
        var frames = 0
        var samples: Int64 = 0
        var leadingJunkBytes = 0
        var midStreamTags = 0
        var resyncs: [MPEGFrameIntegrity.Resync] = []
        var headerTag: String?
        var headerFrameCount: Int?

        while position + 4 <= end {
            if let header = mpegFrameHeader(in: bytes, at: position, end: end) {
                let accepted: Bool
                if let key {
                    // Once locked, a header with the stream's key at the
                    // expected boundary is a frame even when damage follows
                    // it; the resync starts after it.
                    accepted = header.key == key
                } else {
                    accepted = mpegFramesChain(in: bytes, from: position, key: nil, end: end)
                }
                if accepted {
                    if key == nil {
                        key = header.key
                        samplesPerFrame = header.samplesPerFrame
                        if let info = mpegHeaderFrameCount(in: bytes, frameOffset: position, header: header) {
                            headerTag = info.tag
                            headerFrameCount = info.frames
                            position += header.byteLength
                            continue
                        }
                    }
                    frames += 1
                    samples += Int64(header.samplesPerFrame)
                    position += header.byteLength
                    continue
                }
            }
            if key != nil, let length = midStreamTagLength(in: bytes, at: position, end: end) {
                midStreamTags += 1
                position += length
                continue
            }
            var next = position + 1
            while next + 4 <= end,
                  !(mpegFrameHeader(in: bytes, at: next, end: end) != nil
                    && mpegFramesChain(in: bytes, from: next, key: key, end: end)) {
                next += 1
            }
            if let key {
                if next + 4 <= end {
                    resyncs.append(.init(
                        byteOffset: position,
                        skippedBytes: next - position,
                        seconds: Double(samples) / Double(key.sampleRate)
                    ))
                }
            } else {
                leadingJunkBytes += next - position
            }
            position = next
        }

        guard let key else { return nil }
        return MPEGFrameIntegrity(
            sampleRate: key.sampleRate,
            samplesPerFrame: samplesPerFrame,
            framesFound: frames,
            samplesFound: samples,
            headerTag: headerTag,
            headerFrameCount: headerFrameCount,
            leadingJunkBytes: leadingJunkBytes,
            midStreamTags: midStreamTags,
            resyncs: resyncs
        )
    }

    /// `eofErr` (-39) from `AVAudioFile.read(into:)`.
    private static func isEndOfFile(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == NSOSStatusErrorDomain && error.code == -39
    }

    /// Counts values in a non-negative magnitude vector at or above `threshold`.
    /// `vDSP_vthrsc` maps each value to +1 or -1, so the sum is `2 × count − n`.
    static func countMagnitudes(_ magnitudes: [Float], atLeast threshold: Float) -> Int64 {
        let count = magnitudes.count
        guard count > 0 else { return 0 }
        var flags = [Float](repeating: 0, count: count)
        var level = threshold
        var marker: Float = 1
        vDSP_vthrsc(magnitudes, 1, &level, &marker, &flags, 1, vDSP_Length(count))
        var signedSum: Float = 0
        vDSP_sve(flags, 1, &signedSum, vDSP_Length(count))
        return Int64(((signedSum + Float(count)) * 0.5).rounded())
    }

    /// Streams clipping runs: at least `clippedRunMinimumSamples`
    /// consecutive samples at or above `clippingLevel` on one channel. A run
    /// marks every block of `blockFrames` frames it overlaps, and the clipped
    /// time fraction counts each block once across channels.
    nonisolated struct ClippingAccumulator {
        private(set) var runs: Int64 = 0
        private(set) var runSamples: Int64 = 0
        private(set) var longestRun: Int64 = 0
        private(set) var totalBlocks: Int64 = 0
        private var openRuns: [Int64]
        private var clippedBlocks = Set<Int64>()
        let blockFrames: Int64

        init(channelCount: Int, blockFrames: Int64) {
            openRuns = [Int64](repeating: 0, count: channelCount)
            self.blockFrames = max(1, blockFrames)
        }

        var clippedBlockCount: Int64 { Int64(clippedBlocks.count) }

        func hasOpenRun(channelIndex: Int) -> Bool {
            openRuns.indices.contains(channelIndex) && openRuns[channelIndex] > 0
        }

        mutating func add(_ magnitudes: [Float], channelIndex: Int, chunkStartFrame: Int64) {
            guard openRuns.indices.contains(channelIndex) else { return }
            let level = StreamIntegrityEvidence.Thresholds.clippingLevel
            var run = openRuns[channelIndex]
            for (offset, magnitude) in magnitudes.enumerated() {
                if magnitude >= level {
                    run += 1
                } else {
                    close(run: run, endingBefore: chunkStartFrame + Int64(offset))
                    run = 0
                }
            }
            openRuns[channelIndex] = run
        }

        /// Closes runs still open at the end of the stream and fixes the
        /// block count.
        mutating func finish(atFrame endFrame: Int64) {
            for index in openRuns.indices {
                close(run: openRuns[index], endingBefore: endFrame)
                openRuns[index] = 0
            }
            totalBlocks = (endFrame + blockFrames - 1) / blockFrames
        }

        private mutating func close(run: Int64, endingBefore frame: Int64) {
            guard run >= StreamIntegrityEvidence.Thresholds.clippedRunMinimumSamples else { return }
            runs += 1
            runSamples += run
            longestRun = max(longestRun, run)
            let firstBlock = max(0, frame - run) / blockFrames
            let lastBlock = max(0, frame - 1) / blockFrames
            for block in firstBlock...max(firstBlock, lastBlock) {
                clippedBlocks.insert(block)
            }
        }
    }

    /// Phase filters of a 4× polyphase interpolator for the true-peak
    /// estimate. Phase `p` (1...3) evaluates the signal `p/4` of a sample past
    /// the centre tap with a Hann-windowed sinc spanning ±6 input samples,
    /// normalised to unit DC gain. Phase 0 is the input sample itself.
    static let truePeakTapsPerPhase = 12
    static let truePeakPhaseFilters: [[Float]] = {
        let taps = truePeakTapsPerPhase
        let halfSpan = Double(taps / 2)
        return (1..<4).map { phase -> [Float] in
            let offset = Double(phase) / 4
            var filter = (0..<taps).map { tap -> Double in
                let t = Double(tap - (taps / 2 - 1)) - offset
                let sinc = t == 0 ? 1 : sin(Double.pi * t) / (Double.pi * t)
                let window = 0.5 * (1 + cos(Double.pi * t / halfSpan))
                return sinc * window
            }
            let gain = filter.reduce(0, +)
            filter = filter.map { $0 / gain }
            return filter.map(Float.init)
        }
    }()

    /// The largest absolute gain any phase filter can apply, which bounds how
    /// far an interpolated value can exceed the input peak.
    static let truePeakFilterBound: Float = truePeakPhaseFilters
        .map { $0.reduce(0) { $0 + abs($1) } }
        .max() ?? 1

    /// Streams the 4× oversampled peak and the count of oversampled points
    /// above 0 dBTP across decode chunks. Each channel keeps the last
    /// `taps − 1` input samples so interpolation is continuous across chunk
    /// boundaries. A chunk is skipped when its input peak times the filter
    /// bound can neither raise the running peak nor exceed 0 dBTP.
    nonisolated struct TruePeakAccumulator {
        private(set) var peak: Float = 0
        private(set) var overs: Int64 = 0
        private var histories: [[Float]]
        private var combined: [Float] = []
        private var output: [Float] = []

        init(channelCount: Int) {
            histories = [[Float]](
                repeating: [Float](repeating: 0, count: NativeTrueBitrateAnalyzer.truePeakTapsPerPhase - 1),
                count: channelCount
            )
        }

        mutating func add(channel: [Float], magnitudes: [Float], channelIndex: Int) {
            let frameCount = channel.count
            guard frameCount > 0, histories.indices.contains(channelIndex) else { return }
            let overLevel = StreamIntegrityEvidence.Thresholds.truePeakOverLevel
            let history = histories[channelIndex]

            var samplePeak: Float = 0
            vDSP_maxv(magnitudes, 1, &samplePeak, vDSP_Length(frameCount))
            var historyPeak: Float = 0
            vDSP_maxmgv(history, 1, &historyPeak, vDSP_Length(history.count))
            peak = max(peak, samplePeak)
            if samplePeak > overLevel {
                overs += NativeTrueBitrateAnalyzer.countMagnitudes(magnitudes, atLeast: overLevel.nextUp)
            }

            combined.removeAll(keepingCapacity: true)
            combined.append(contentsOf: history)
            combined.append(contentsOf: channel)
            histories[channelIndex] = Array(combined.suffix(history.count))

            let bound = max(samplePeak, historyPeak) * NativeTrueBitrateAnalyzer.truePeakFilterBound
            guard bound > peak || bound > overLevel else { return }

            if output.count != frameCount {
                output = [Float](repeating: 0, count: frameCount)
            }
            let taps = NativeTrueBitrateAnalyzer.truePeakTapsPerPhase
            for filter in NativeTrueBitrateAnalyzer.truePeakPhaseFilters {
                // Positive filter stride makes vDSP_conv a correlation:
                // output[n] = Σ combined[n + k] · filter[k].
                vDSP_conv(combined, 1, filter, 1, &output, 1, vDSP_Length(frameCount), vDSP_Length(taps))
                var phasePeak: Float = 0
                vDSP_maxmgv(output, 1, &phasePeak, vDSP_Length(frameCount))
                peak = max(peak, phasePeak)
                if phasePeak > overLevel {
                    var phaseMagnitudes = [Float](repeating: 0, count: frameCount)
                    vDSP_vabs(output, 1, &phaseMagnitudes, 1, vDSP_Length(frameCount))
                    overs += NativeTrueBitrateAnalyzer.countMagnitudes(phaseMagnitudes, atLeast: overLevel.nextUp)
                }
            }
        }
    }

    static func analyze(file: URL, includeTechnicalEvidence: Bool = false) -> RunResult {
        do {
            try Task.checkCancellation()
            let samples = try loadSamples(from: file, maxSeconds: 30)
            guard samples.regionRanges.contains(where: { $0.count >= samplesPerWindow(samples.sampleRate) }) else {
                return RunResult(
                    success: false,
                    actualBitrate: "N/A",
                    frequency: "N/A",
                    confidence: "0%",
                    analysisStatus: "Audio too short",
                    reportedBitrate: samples.reportedBitrate,
                    bitrateMode: samples.bitrateMode,
                    features: nil,
                    cutoffHz: nil,
                    verdict: nil,
                    technicalEvidence: includeTechnicalEvidence ? inspectStreamIntegrity(file: file) : nil,
                    stream: samples.stream
                )
            }

            let estimate = try estimateBitrate(from: samples)
            let technicalEvidence = includeTechnicalEvidence ? inspectStreamIntegrity(file: file) : nil
            try Task.checkCancellation()
            let verdict: AnalysisVerdict
            // Only defect findings override the spectral verdict; warnings and
            // informational findings travel with the result as evidence.
            if let defectReason = technicalEvidence?.defectReason {
                verdict = .technicallyDefective(reason: defectReason)
            } else {
                verdict = estimate.verdict
            }
            return RunResult(
                success: true,
                actualBitrate: estimate.actualBitrate,
                frequency: estimate.frequency,
                confidence: estimate.confidenceText,
                analysisStatus: verdict.label,
                reportedBitrate: samples.reportedBitrate,
                bitrateMode: samples.bitrateMode,
                features: estimate.features,
                cutoffHz: estimate.cutoffHz,
                verdict: verdict,
                technicalEvidence: technicalEvidence,
                stream: samples.stream,
                source: estimate.source,
                bandwidth: estimate.detectedBandwidth,
                encodeTrace: estimate.encodeTrace,
                codecWall: estimate.codecWall
            )
        } catch is CancellationError {
            return RunResult(
                success: false,
                actualBitrate: "N/A",
                frequency: "N/A",
                confidence: "0%",
                analysisStatus: "Cancelled",
                reportedBitrate: "N/A",
                bitrateMode: "Unknown",
                features: nil,
                cutoffHz: nil,
                verdict: nil
            )
        } catch {
            // Spectral analysis failed. The full-stream pass still runs so the
            // row can say why: unreadable, truncated, or failing to decode.
            let technicalEvidence = includeTechnicalEvidence && !Task.isCancelled
                ? inspectStreamIntegrity(file: file)
                : nil
            // A stream the system decoder cannot open or decode may still be a
            // valid file, so it is not labelled defective.
            let status: String
            if let defect = technicalEvidence?.defects.first {
                status = defect.kind == .unreadable
                    ? "Could not decode — \(error.localizedDescription)"
                    : AnalysisVerdict.technicallyDefective(reason: defect.summary).label
            } else {
                status = "Error: \(error.localizedDescription)"
            }
            return RunResult(
                success: false,
                actualBitrate: "N/A",
                frequency: "N/A",
                confidence: "0%",
                analysisStatus: status,
                reportedBitrate: "N/A",
                bitrateMode: "Unknown",
                features: nil,
                cutoffHz: nil,
                verdict: nil,
                technicalEvidence: technicalEvidence,
                stream: Task.isCancelled ? nil : inspectStreamProperties(file: file)
            )
        }
    }

    /// A cutoff tier is attributed to the stream's own codec only when the
    /// stream declares that codec; a profile chosen from the file extension
    /// names no codec. The label is unchanged: neither attribution adds a
    /// suffix.
    static func attributingStreamCodecOnlyWhenDeclared(
        _ source: SourceEstimate,
        stream: StreamProperties
    ) -> SourceEstimate {
        guard case .lossy(let lossy) = source, lossy.codecBasis == .stream else { return source }
        let declared: Bool
        switch lossy.codec {
        case .mp3: declared = stream.codec == .mp3
        case .aac: declared = stream.codec?.isAAC == true
        case .opus: declared = stream.codec == .opus
        case .heAACv1: declared = stream.codec == .heAACv1
        case .heAACv2: declared = stream.codec == .heAACv2
        case .unknown, .heAAC: declared = true
        }
        guard !declared else { return source }
        return .lossy(LossySource(
            kbps: lossy.kbps, codec: .unknown, codecBasis: .none, tierBasis: lossy.tierBasis,
            evidenceHz: lossy.evidenceHz, upperKbps: lossy.upperKbps
        ))
    }

    private static func loadSamples(from fileURL: URL, maxSeconds: Int) throws -> AudioSamples {
        try Task.checkCancellation()
        let file = try NativeTrueBitrateAnalyzer.openAudioFile(fileURL)
        let format = file.processingFormat
        let sampleRate = Int(format.sampleRate.rounded())
        guard sampleRate > 0 else {
            throw AnalyzerError.invalidSampleRate
        }
        let metadata = metadata(from: file, fileURL: fileURL, format: format)

        let maxFrames = AVAudioFramePosition(sampleRate * maxSeconds)
        let totalFramesToRead = min(file.length, maxFrames)
        guard totalFramesToRead > 0 else { throw AnalyzerError.noAudioData }

        let regionCount = file.length > maxFrames ? 5 : 1
        let baseRegionLength = totalFramesToRead / AVAudioFramePosition(regionCount)
        let remainder = totalFramesToRead % AVAudioFramePosition(regionCount)
        let maxStart = max(0, file.length - baseRegionLength)
        var channels = Array(repeating: [Float](), count: Int(format.channelCount))
        var regionRanges: [Range<Int>] = []
        var regionStartFrames: [Int] = []
        // Regions are reached by decoding forward, and the read position is
        // tracked locally. Reading or assigning `framePosition` makes
        // AVAudioFile raise an uncatchable Objective-C exception when the
        // decoder cannot seek or tell (for example FLAC streams with very small
        // fixed block sizes), which would terminate the app.
        let skipCapacity: AVAudioFrameCount = 32_768
        var skipBuffer: AVAudioPCMBuffer?
        var position: AVAudioFramePosition = 0

        for regionIndex in 0..<regionCount {
            try Task.checkCancellation()
            let regionLength = baseRegionLength + (regionIndex == regionCount - 1 ? remainder : 0)
            guard regionLength > 0 else { continue }
            let startFrame: AVAudioFramePosition
            if regionCount == 1 {
                startFrame = 0
            } else {
                startFrame = AVAudioFramePosition(
                    (Double(maxStart) * Double(regionIndex) / Double(regionCount - 1)).rounded()
                )
            }
            while position < startFrame {
                try Task.checkCancellation()
                if skipBuffer == nil {
                    skipBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: skipCapacity)
                }
                guard let skipBuffer else { throw AnalyzerError.bufferCreationFailed }
                let skipFrames = AVAudioFrameCount(min(AVAudioFramePosition(skipCapacity), startFrame - position))
                try file.read(into: skipBuffer, frameCount: skipFrames)
                guard skipBuffer.frameLength > 0 else { break }
                position += AVAudioFramePosition(skipBuffer.frameLength)
            }

            let frameCount = AVAudioFrameCount(regionLength)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
                throw AnalyzerError.bufferCreationFailed
            }
            let regionStart = position
            try file.read(into: buffer, frameCount: frameCount)
            position += AVAudioFramePosition(buffer.frameLength)
            guard buffer.frameLength > 0 else { continue }

            let extractedChannels = try extractChannelData(from: buffer)
            guard extractedChannels.count == channels.count, let extractedLength = extractedChannels.first?.count else {
                throw AnalyzerError.noAudioData
            }
            let destinationStart = channels.first?.count ?? 0
            for channelIndex in channels.indices {
                channels[channelIndex].append(contentsOf: extractedChannels[channelIndex])
            }
            regionRanges.append(destinationStart..<(destinationStart + extractedLength))
            regionStartFrames.append(Int(regionStart))
        }

        guard !channels.isEmpty, !regionRanges.isEmpty else { throw AnalyzerError.noAudioData }
        let formatID = file.fileFormat.streamDescription.pointee.mFormatID
        return AudioSamples(
            sampleRate: sampleRate,
            channels: channels,
            regionRanges: regionRanges,
            regionStartFrames: regionStartFrames,
            reportedBitrate: metadata.reportedBitrate,
            bitrateMode: metadata.bitrateMode,
            codecProfile: CodecProfile.detect(formatID: formatID, fileExtension: fileURL.pathExtension),
            aacProfile: AACProfile.detect(formatID: formatID),
            stream: metadata.stream
        )
    }

    private static func metadata(from file: AVAudioFile, fileURL: URL, format: AVAudioFormat) -> FileMetadata {
        if let metadata = metadataFromAudioToolbox(fileURL: fileURL, audioFile: file) {
            return metadata
        }

        let reported = reportedBitrateFromSizeAndDuration(file: file, fileURL: fileURL, format: format) ?? "N/A"
        let formatID = file.fileFormat.streamDescription.pointee.mFormatID
        let profile = CodecProfile.detect(formatID: formatID, fileExtension: fileURL.pathExtension)
        var stream = StreamProperties()
        stream.codec = StreamCodec(formatID: formatID)
        stream.sampleRateHz = file.fileFormat.sampleRate
        stream.channelCount = Int(file.fileFormat.channelCount)
        stream.declaredFrames = max(0, file.length)
        return FileMetadata(
            reportedBitrate: reported,
            bitrateMode: "Unknown",
            codecName: AACProfile.detect(formatID: formatID)?.displayName ?? profile.displayName,
            containerName: containerName(for: fileURL),
            stream: stream
        )
    }

    private static func metadataFromAudioToolbox(fileURL: URL, audioFile: AVAudioFile?) -> FileMetadata? {
        var audioFileID: AudioFileID?
        guard AudioFileOpenURL(fileURL as CFURL, .readPermission, 0, &audioFileID) == noErr, let audioFileID else {
            return nil
        }
        defer { AudioFileClose(audioFileID) }

        var bitRate: UInt32 = 0
        var bitRateSize = UInt32(MemoryLayout<UInt32>.size)
        let hasBitRate = AudioFileGetProperty(audioFileID, kAudioFilePropertyBitRate, &bitRateSize, &bitRate) == noErr && bitRate > 0
        let reported = hasBitRate ? "\(Int((Double(bitRate) / 1_000.0).rounded())) kbps" : "N/A"

        var asbd = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let hasASBD = AudioFileGetProperty(audioFileID, kAudioFilePropertyDataFormat, &asbdSize, &asbd) == noErr

        let mode: String
        if hasASBD, asbd.mBytesPerPacket > 0 {
            mode = "CBR"
        } else {
            var upper: UInt32 = 0
            var upperSize = UInt32(MemoryLayout<UInt32>.size)
            let hasUpper = AudioFileGetProperty(audioFileID, kAudioFilePropertyPacketSizeUpperBound, &upperSize, &upper) == noErr

            var maxPacket: UInt32 = 0
            var maxSize = UInt32(MemoryLayout<UInt32>.size)
            let hasMax = AudioFileGetProperty(audioFileID, kAudioFilePropertyMaximumPacketSize, &maxSize, &maxPacket) == noErr

            if hasUpper, hasMax {
                mode = upper == maxPacket ? "CBR" : "VBR"
            } else {
                mode = "Unknown"
            }
        }

        let profile = CodecProfile.detect(
            formatID: hasASBD ? asbd.mFormatID : nil,
            fileExtension: fileURL.pathExtension
        )
        let aacProfile = profile == .aac ? layeredAACProfile(audioFileID: audioFileID) : nil
        return FileMetadata(
            reportedBitrate: reported,
            bitrateMode: mode,
            codecName: aacProfile?.displayName ?? profile.displayName,
            containerName: containerName(for: fileURL),
            stream: streamProperties(audioFileID: audioFileID, fileURL: fileURL, audioFile: audioFile)
        )
    }

    /// The data format of an HE-AAC stream describes only its AAC-LC core
    /// (half the output sample rate). The format list orders the decodable
    /// layers from richest to plainest, so its first entry names the profile.
    private static func layeredAACProfile(audioFileID: AudioFileID) -> AACProfile? {
        var size: UInt32 = 0
        guard AudioFileGetPropertyInfo(audioFileID, kAudioFilePropertyFormatList, &size, nil) == noErr,
              size >= UInt32(MemoryLayout<AudioFormatListItem>.size) else {
            return nil
        }
        var items = [AudioFormatListItem](
            repeating: AudioFormatListItem(),
            count: Int(size) / MemoryLayout<AudioFormatListItem>.size
        )
        guard AudioFileGetProperty(audioFileID, kAudioFilePropertyFormatList, &size, &items) == noErr else {
            return nil
        }
        let filled = Int(size) / MemoryLayout<AudioFormatListItem>.size
        return items.prefix(filled).lazy.compactMap { AACProfile.detect(formatID: $0.mASBD.mFormatID) }.first
    }

    private static func reportedBitrateFromSizeAndDuration(file: AVAudioFile, fileURL: URL, format: AVAudioFormat) -> String? {
        let durationSeconds = Double(file.length) / format.sampleRate
        if
            durationSeconds > 0,
            let fileSizeNumber = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize
        {
            let bitsPerSecond = (Double(fileSizeNumber) * 8.0) / durationSeconds
            if bitsPerSecond.isFinite, bitsPerSecond > 0 {
                return "\(Int((bitsPerSecond / 1_000.0).rounded())) kbps"
            }
        }

        if let encoded = file.fileFormat.settings[AVEncoderBitRateKey] as? NSNumber {
            let value = encoded.doubleValue
            if value > 0 {
                return "\(Int((value / 1_000.0).rounded())) kbps"
            }
        }

        return nil
    }

    private static func containerName(for fileURL: URL) -> String {
        let fileExtension = fileURL.pathExtension.uppercased()
        return fileExtension.isEmpty ? "Unknown" : fileExtension
    }

    private static func extractChannelData(from buffer: AVAudioPCMBuffer) throws -> [[Float]] {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, channelCount > 0 else { throw AnalyzerError.noAudioData }
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let channels = buffer.floatChannelData else { throw AnalyzerError.noAudioData }
            return (0..<channelCount).map { channelIndex in
                Array(UnsafeBufferPointer(start: channels[channelIndex], count: frameCount))
            }
        case .pcmFormatInt16:
            guard let channels = buffer.int16ChannelData else { throw AnalyzerError.noAudioData }
            return (0..<channelCount).map { channelIndex in
                let source = channels[channelIndex]
                return (0..<frameCount).map { Float(source[$0]) / Float(Int16.max) }
            }
        case .pcmFormatInt32:
            guard let channels = buffer.int32ChannelData else { throw AnalyzerError.noAudioData }
            return (0..<channelCount).map { channelIndex in
                let source = channels[channelIndex]
                return (0..<frameCount).map { Float(source[$0]) / Float(Int32.max) }
            }
        default:
            throw AnalyzerError.unsupportedPCMFormat
        }
    }

    // MARK: - Welch's Method Spectral Analysis

    private static let analysisFFTLength = 8192
    private static let analysisHopFraction = 0.5 // 50% overlap

    static func estimateBitrate(from audio: AudioSamples) throws -> BitrateEstimate {
        try Task.checkCancellation()
        let sampleRate = audio.sampleRate
        let fftLength = analysisFFTLength
        let hopLength = Int(Double(fftLength) * analysisHopFraction)
        let freqBins = fftLength / 2
        let nyquistHz = Double(sampleRate) / 2.0
        let frequencyResolution = Double(sampleRate) / Double(fftLength)
        let profile = audio.codecProfile

        let segmentStarts = analysisWindowStarts(
            regionRanges: audio.regionRanges,
            fftLength: fftLength,
            hopLength: hopLength,
            maxWindows: 200
        )
        guard !audio.channels.isEmpty, !segmentStarts.isEmpty else { throw AnalyzerError.noAudioData }

        var hannWindow = [Float](repeating: 0, count: fftLength)
        vDSP_hann_window(&hannWindow, vDSP_Length(fftLength), Int32(vDSP_HANN_NORM))

        let log2n = vDSP_Length(log2(Double(fftLength)))
        guard let fft = vDSP.FFT(log2n: log2n, radix: .radix2, ofType: DSPSplitComplex.self) else {
            throw AnalyzerError.fftSetupFailed
        }

        // Accumulate power spectrum (squared magnitudes) — Welch's method
        var averagedPower = [Float](repeating: 0, count: freqBins)
        var peakPower = [Float](repeating: 0, count: freqBins)
        var real = [Float](repeating: 0, count: freqBins)
        var imag = [Float](repeating: 0, count: freqBins)
        var magnitudes = [Float](repeating: 0, count: freqBins)
        var power = [Float](repeating: 0, count: freqBins)
        var segmentCutoffsHz: [Double] = []

        var transformCount = 0
        for start in segmentStarts {
            try Task.checkCancellation()
            let end = start + fftLength
            for channel in audio.channels {
                guard end <= channel.count else { continue }

                var windowed = Array(channel[start..<end])
                vDSP.multiply(windowed, hannWindow, result: &windowed)

                real.withUnsafeMutableBufferPointer { rp in
                    imag.withUnsafeMutableBufferPointer { ip in
                        guard let rb = rp.baseAddress, let ib = ip.baseAddress else { return }
                        var split = DSPSplitComplex(realp: rb, imagp: ib)
                        windowed.withUnsafeBufferPointer { wp in
                            wp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: freqBins) { cp in
                                vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(freqBins))
                            }
                        }
                        fft.forward(input: split, output: &split)
                        vDSP_zvabs(&split, 1, &magnitudes, 1, vDSP_Length(freqBins))
                    }
                }

                // Combining channels in the power domain avoids phase cancellation.
                vDSP.multiply(magnitudes, magnitudes, result: &power)
                vDSP.add(averagedPower, power, result: &averagedPower)
                vDSP.maximum(peakPower, power, result: &peakPower)
                transformCount += 1

                // Per-channel, per-window estimates retain temporal and channel disagreement.
                let localDb = power.map { 10.0 * log10f(max($0, 1.0e-24)) }
                let localSmoothed = movingAverage(localDb, window: max(3, freqBins / 80))
                let localCutoff = cutoffGradient(spectrum: localSmoothed, frequencyResolution: frequencyResolution)
                segmentCutoffsHz.append(localCutoff)
            }
        }

        guard transformCount > 0 else { throw AnalyzerError.noAudioData }
        let scaling = Float(1.0 / Double(transformCount))
        vDSP.multiply(scaling, averagedPower, result: &averagedPower)

        // Convert averaged power to dB
        var spectrumDb = [Float](repeating: 0, count: freqBins)
        for i in 0..<freqBins {
            spectrumDb[i] = 10.0 * log10f(max(averagedPower[i], 1.0e-24))
        }
        let smoothed = movingAverage(spectrumDb, window: max(3, freqBins / 80))

        // --- Multi-method cutoff detection ---
        let cutoffEvidence = cutoffEvidence(
            powerSpectrum: averagedPower,
            spectrumDb: smoothed,
            frequencyResolution: frequencyResolution,
            nyquistHz: nyquistHz
        )
        let fusedCutoffHz = cutoffEvidence.fusedHz
        let cutoffAgreement = cutoffEvidence.agreement
        let codecWalls = codecWalls(peakPower: peakPower, frequencyResolution: frequencyResolution)
        let cutoffRatio = fusedCutoffHz / nyquistHz

        // Shelf sharpness: dB drop across the cutoff region
        let fusedIndex = max(0, min(freqBins - 1, Int((fusedCutoffHz / frequencyResolution).rounded())))
        let shelfSharpness = computeShelfSharpness(spectrum: smoothed, cutoffIndex: fusedIndex)

        // --- Sub-band energy analysis ---
        let subBandResult = subBandAnalysis(powerSpectrum: averagedPower, sampleRate: sampleRate, freqBins: freqBins)

        // --- Stability ---
        let segmentCutoffRatios = segmentCutoffsHz.map { $0 / nyquistHz }
        let stability = stabilityScore(segmentCutoffRatios)
        let temporalCutoffEvidence = temporalCutoffEvidence(
            segmentCutoffsHz: segmentCutoffsHz,
            referenceCutoffHz: fusedCutoffHz
        )
        let sampleSupport = normalized(value: Double(segmentStarts.count), minValue: 6, maxValue: 60)

        // --- Lossless discrimination (multi-feature) ---
        let losslessScore =
            0.25 * normalized(value: cutoffRatio, minValue: 0.90, maxValue: 1.00)
            + 0.20 * (1.0 - shelfSharpness)
            + 0.20 * normalized(value: subBandResult.highBandEnergyRatio, minValue: 0.001, maxValue: 0.02)
            + 0.15 * normalized(value: subBandResult.airBandFlatness, minValue: 0.01, maxValue: 0.5)
            + 0.10 * (1.0 - cutoffAgreement)
            + 0.10 * (1.0 - stability)

        // --- Lossless-container bandwidth evidence ---
        var losslessEvidence: LosslessBandwidthEvidence?
        var losslessAssessment: LosslessBandwidthAssessment?
        var transientBandwidth: TransientBandwidthEvidence?
        if profile == .lossless {
            let edgeSmoothingBins = max(3, Int((110.0 / frequencyResolution).rounded()) | 1)
            let edgeEvidence = losslessBandwidthEvidence(
                spectrumDb: movingAverage(spectrumDb, window: edgeSmoothingBins),
                frequencyResolution: frequencyResolution,
                nyquistHz: nyquistHz
            )
            losslessEvidence = edgeEvidence
            losslessAssessment = assessLosslessBandwidth(edgeEvidence)
            // Only an undecidable long-term edge needs the frame-level check.
            if case .undecidable = losslessAssessment, edgeEvidence.headroomDb >= minimumFloorHeadroomDb {
                let transient = transientBandwidthEvidence(
                    channels: audio.channels,
                    regionRanges: audio.regionRanges,
                    sampleRate: sampleRate,
                    edgeHz: edgeEvidence.edgeHz,
                    limitHz: edgeEvidence.analysisLimitHz
                )
                transientBandwidth = transient
                losslessAssessment = assessLosslessBandwidth(edgeEvidence, transient: transient)
            }
        }

        // --- Spectral Band Replication ---
        // SBR synthesises the high band from the low band, so a decoded
        // HE-AAC stream reaches near-Nyquist and its cutoff says nothing about
        // its bitrate. When the replication signature is present, the
        // crossover frequency replaces the cutoff as the bandwidth evidence.
        let spectralBandReplication = spectralBandReplicationEvidence(
            channels: audio.channels,
            regionRanges: audio.regionRanges,
            sampleRate: sampleRate
        )
        let usesSpectralBandReplication = spectralBandReplication.isDetected
            || audio.aacProfile?.usesSpectralBandReplication == true

        // Replication evidence is direct proof of an HE-AAC ancestor, so in a
        // lossless container it outranks the bandwidth-edge assessment.
        if profile == .lossless, spectralBandReplication.isDetected {
            losslessAssessment = .transcoded
        }

        // --- Earlier encode traces ---
        let encodeTrace = try encodeTraceEvidence(
            channels: audio.channels,
            regionRanges: audio.regionRanges,
            regionStartFrames: audio.regionStartFrames,
            sampleRate: sampleRate
        )

        // --- Opus (CELT) intensity stereo ---
        // Opus keeps a ~20 kHz bandwidth from moderate bitrates upward, so
        // its tier and its presence inside a lossless container both come
        // from the CELT stereo layout rather than the cutoff.
        var opusIntensityStereo = OpusIntensityStereoEvidence.none
        // Another codec's numbers show that its encode came last, and its own
        // joint stereo can look like the Opus layout.
        let isAnotherCodec = profile == .lossless && encodeTrace.coded?.isConclusive == true
        if !usesSpectralBandReplication, !isAnotherCodec, profile == .opus || profile == .lossless {
            opusIntensityStereo = opusIntensityStereoEvidence(
                channels: audio.channels,
                regionRanges: audio.regionRanges,
                sampleRate: sampleRate
            )
        }
        if profile == .lossless, opusIntensityStereo.isDetected {
            losslessAssessment = .transcoded
        }

        // The filterbank grid of an earlier encode is direct evidence of one,
        // so like SBR it outranks the band edge.
        let tracedCodec = usesSpectralBandReplication || opusIntensityStereo.isDetected
            ? nil : encodeTrace.earlierCodec(in: audio.stream.codec)
        if profile == .lossless, tracedCodec != nil {
            losslessAssessment = .transcoded
        }

        // --- Classification ---
        let classification: SourceClassification
        if usesSpectralBandReplication {
            classification = profile.classifyContinuous(
                cutoffHz: fusedCutoffHz,
                sampleRate: sampleRate,
                spectralBandReplication: spectralBandReplication,
                aacProfile: audio.aacProfile
            )
        } else if opusIntensityStereo.isDetected || (profile == .opus && opusIntensityStereo.isMeasurable) {
            classification = profile.classifyContinuous(
                cutoffHz: fusedCutoffHz,
                sampleRate: sampleRate,
                opusIntensityStereo: opusIntensityStereo,
                averageKbps: audio.stream.averageBitrateBps.map { $0 / 1_000 }
            )
        } else if profile == .lossless, losslessAssessment != .transcoded, losslessAssessment != .bandLimited,
                  losslessAssessment == .authentic || losslessScore > 0.65 {
            let floor = losslessAssessment == .authentic ? 0.65 : 0
            classification = SourceClassification(source: .lossless, score: max(floor, min(0.99, losslessScore)))
        } else {
            classification = profile.classify(
                walls: codecWalls, sampleRate: sampleRate, tracedCodec: tracedCodec,
                statedLowpassHz: audio.stream.encoder?.lowpassHz
            )
            .limited(by: encodeTrace.coded, stream: audio.stream)
        }

        // --- Confidence model ---
        let highBandSuppression = 1.0 - normalized(
            value: subBandResult.highBandEnergyRatio, minValue: 0.001, maxValue: 0.10
        )
        let evidenceConfidence = max(0, min(1,
            0.05
            + 0.25 * shelfSharpness
            + 0.20 * stability
            + 0.15 * highBandSuppression
            + 0.15 * cutoffAgreement
            + 0.10 * normalized(value: subBandResult.airBandFlatness, minValue: 0.0, maxValue: 0.3)
            + 0.05 * sampleSupport
            + 0.05 * normalized(value: shelfSharpness, minValue: 0.0, maxValue: 1.0)
        ))

        var confidence: Double
        if classification.source == .lossless {
            let bandwidthSupport = normalized(value: cutoffRatio, minValue: 0.92, maxValue: 1.0)
            let highBandPresence = 1.0 - highBandSuppression
            confidence =
                0.55 * classification.score
                + 0.25 * bandwidthSupport
                + 0.10 * highBandPresence
                + 0.10 * sampleSupport
            if cutoffRatio > 0.995 {
                confidence *= 0.95
            }
        } else {
            confidence = 0.65 * evidenceConfidence + 0.35 * classification.score
            if shelfSharpness < 0.05, stability < 0.10 {
                confidence *= 0.45
            }
            if highBandSuppression < 0.20 {
                confidence *= 0.75
            }
            if cutoffAgreement < 0.30 {
                confidence *= 0.60
            }
            // Bare high tiers only: a tier named after a codec signature is
            // not a cutoff-ladder guess.
            let highBitrateLike = classification.source.lossySource.map {
                $0.labelSuffix.isEmpty && [192, 224, 256, 320].contains($0.kbps)
            } ?? false
            if highBitrateLike, evidenceConfidence < 0.30 {
                confidence *= 0.60
            }
            if cutoffRatio > 0.995 {
                confidence *= 0.90
            }
        }
        if let losslessEvidence, let losslessAssessment {
            switch losslessAssessment {
            case .authentic:
                if let transientBandwidth, losslessEvidence.edgeHz < authenticBandEdgeHz || !losslessEvidence.edgeIsBroadband {
                    // Confirmed by loud frames rather than by the long-term edge.
                    confidence = 0.55
                        + 0.20 * normalized(
                            value: transientBandwidth.upperFrameEdgeHz - authenticBandEdgeHz, minValue: 0, maxValue: 800
                        )
                        + 0.10 * normalized(value: transientBandwidth.exceedingFraction, minValue: 0.05, maxValue: 0.30)
                        + 0.10 * normalized(value: losslessEvidence.headroomDb, minValue: 20, maxValue: 50)
                } else {
                    confidence = 0.60
                        + 0.25 * normalized(value: losslessEvidence.edgeHz - authenticBandEdgeHz, minValue: 0, maxValue: 800)
                        + 0.15 * normalized(value: losslessEvidence.headroomDb, minValue: 20, maxValue: 50)
                }
            case .bandLimited, .transcoded:
                confidence = 0.50
                    + 0.30 * normalized(
                        value: max(losslessEvidence.shelfDropDb ?? 0, losslessEvidence.abruptShelfDropDb),
                        minValue: 10, maxValue: 40
                    )
                    + 0.20 * normalized(
                        value: transcodeBandEdgeHz - losslessEvidence.codecCutoffHz, minValue: 0, maxValue: 3_000
                    )
            case .undecidable:
                confidence = min(confidence, 0.45)
            }
        }
        var isUndecided = false
        if case .undecidable = losslessAssessment { isUndecided = true }
        if spectralBandReplication.isDetected {
            // Shelf, suppression and cutoff-agreement terms describe a
            // lowpass that SBR streams do not have; the replication evidence
            // itself carries the confidence.
            confidence = 0.90 + 0.08 * spectralBandReplication.confidence
        } else if opusIntensityStereo.isDetected {
            // A shared cross-channel shape on the CELT band grid is direct
            // evidence of an Opus encode; the lowpass terms do not apply.
            confidence = 0.6 * opusIntensityStereo.confidence + 0.4 * classification.score
        } else if profile == .opus, opusIntensityStereo.isMeasurable {
            // Stereo frames without intensity regions bound the bitrate from
            // below only, so the layout's own consistency is the confidence.
            confidence = min(0.75, classification.score)
        } else if let lossy = classification.source.lossySource, !isUndecided {
            // How often a wall this far from its tier named the right bitrate
            // in the controlled corpus.
            confidence = CodecProfile.tierConfidence(for: lossy, wallDropDb: codecWalls.first?.dropDb ?? 0)
        } else if tracedCodec != nil {
            confidence = 0.85
        }
        confidence = max(0, min(1, confidence))

        // The wall a tier was read from is the file's cutoff; the fused value
        // stands in where there is none.
        var shownCutoffHz = fusedCutoffHz
        if let lossy = classification.source.lossySource, case .cutoff = lossy.tierBasis, let wallHz = lossy.evidenceHz {
            shownCutoffHz = wallHz
        }

        return BitrateEstimate(
            cutoffHz: shownCutoffHz,
            nyquistHz: nyquistHz,
            inferredBitrate: classification.label,
            dropScore: shelfSharpness,
            stability: stability,
            suppressionScore: highBandSuppression,
            sampleSupport: sampleSupport,
            evidenceConfidence: evidenceConfidence,
            classificationConfidence: classification.score,
            confidence: confidence,
            isLosslessContainer: profile == .lossless,
            cutoffEvidence: cutoffEvidence,
            temporalCutoffEvidence: temporalCutoffEvidence,
            losslessEvidence: losslessEvidence,
            losslessAssessment: losslessAssessment,
            spectralBandReplication: spectralBandReplication,
            opusIntensityStereo: opusIntensityStereo,
            transientBandwidth: transientBandwidth,
            encodeTrace: encodeTrace,
            codecWall: codecWalls.first,
            source: Self.attributingStreamCodecOnlyWhenDeclared(classification.source, stream: audio.stream)
        )
    }

    static func temporalCutoffEvidence(
        segmentCutoffsHz: [Double],
        referenceCutoffHz: Double
    ) -> TemporalCutoffEvidence {
        let sorted = segmentCutoffsHz.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else {
            return TemporalCutoffEvidence(
                sampleCount: 0,
                lowerPercentileHz: 0,
                medianHz: 0,
                upperPercentileHz: 0,
                percentileSpreadHz: 0,
                shelfPersistence: 0
            )
        }

        let lower = percentile(sorted, fraction: 0.10)
        let median = percentile(sorted, fraction: 0.50)
        let upper = percentile(sorted, fraction: 0.90)
        let persistentCount = sorted.reduce(into: 0) { count, cutoff in
            if abs(cutoff - referenceCutoffHz) <= 1_000 {
                count += 1
            }
        }
        return TemporalCutoffEvidence(
            sampleCount: sorted.count,
            lowerPercentileHz: lower,
            medianHz: median,
            upperPercentileHz: upper,
            percentileSpreadHz: max(0, upper - lower),
            shelfPersistence: Double(persistentCount) / Double(sorted.count)
        )
    }

    private static func percentile(_ sortedValues: [Double], fraction: Double) -> Double {
        guard let first = sortedValues.first else { return 0 }
        guard sortedValues.count > 1 else { return first }
        let position = max(0, min(1, fraction)) * Double(sortedValues.count - 1)
        let lowerIndex = Int(position.rounded(.down))
        let upperIndex = Int(position.rounded(.up))
        guard lowerIndex != upperIndex else { return sortedValues[lowerIndex] }
        let interpolation = position - Double(lowerIndex)
        return sortedValues[lowerIndex]
            + interpolation * (sortedValues[upperIndex] - sortedValues[lowerIndex])
    }

    static func analysisWindowStarts(
        regionRanges: [Range<Int>],
        fftLength: Int = analysisFFTLength,
        hopLength: Int = Int(Double(analysisFFTLength) * analysisHopFraction),
        maxWindows: Int = 200
    ) -> [Int] {
        guard fftLength > 0, hopLength > 0, maxWindows > 0 else { return [] }
        let candidates = regionRanges.flatMap { region -> [Int] in
            guard region.count >= fftLength else { return [] }
            return Array(stride(from: region.lowerBound, through: region.upperBound - fftLength, by: hopLength))
        }
        guard candidates.count > maxWindows else { return candidates }
        guard maxWindows > 1 else { return [candidates[candidates.count / 2]] }
        return (0..<maxWindows).map { index in
            let position = Double(index) * Double(candidates.count - 1) / Double(maxWindows - 1)
            return candidates[Int(position.rounded())]
        }
    }

    // MARK: - Codec Walls

    /// Finds the steep drops an encoder's low-pass leaves, highest first.
    ///
    /// It reads the loudest level each frequency reached in any window, not
    /// the average. Quiet passages often keep nothing above an encoder's
    /// scale-factor bands (16 kHz for MP3) and would hide the low-pass, while
    /// a real low-pass holds in every window, the loudest included.
    static func codecWalls(peakPower: [Float], frequencyResolution: Double) -> [CodecWall] {
        let limitHz = min(Double(peakPower.count) * frequencyResolution, 24_000)
        guard frequencyResolution > 0, limitHz > lowestWallHz + 1_000 else { return [] }
        let floored = vDSP.add(1.0e-24, peakPower)
        let levels = vDSP.multiply(10, vForce.log10(floored))
        var sums = [Double](repeating: 0, count: levels.count + 1)
        for (index, level) in levels.enumerated() { sums[index + 1] = sums[index] + Double(level) }
        func bin(_ hz: Double) -> Int { min(levels.count, Int(hz / frequencyResolution)) }
        func mean(_ low: Double, _ high: Double) -> Double {
            let (from, to) = (bin(low), max(bin(low) + 1, bin(high)))
            return (sums[min(to, levels.count)] - sums[from]) / Double(to - from)
        }
        func above(_ hz: Double) -> Double { mean(hz - 500, hz - 100) }
        func below(_ hz: Double) -> Double { mean(hz + 100, hz + 400) }

        var candidates = stride(from: lowestWallHz, to: limitHz - 450, by: frequencyResolution)
            .map { (hz: $0, drop: above($0) - below($0)) }
        let smoothed = movingAverage(levels, window: 9)
        var walls: [CodecWall] = []
        while walls.count < 4, let steepest = candidates.max(by: { $0.drop < $1.drop }),
              steepest.drop >= minimumWallDropDb {
            // The wall is where the level passes halfway down it.
            let halfway = Float((above(steepest.hz) + below(steepest.hz)) / 2)
            let search = bin(steepest.hz - 400)..<bin(steepest.hz + 400)
            let edge = search.last { smoothed[$0] > halfway } ?? search.lowerBound
            // Nothing above a low-pass comes back up near the level below it.
            let beyond = Array(levels[bin(steepest.hz + 200)..<bin(limitHz - 60)])
            if above(steepest.hz) - Double(percentileDb(beyond, fraction: 0.95)) >= minimumWallContrastDb {
                walls.append(CodecWall(hz: Double(edge) * frequencyResolution, dropDb: steepest.drop))
            }
            candidates.removeAll { abs($0.hz - steepest.hz) < 700 }
        }
        return walls.sorted { $0.hz > $1.hz }
    }

    private static let lowestWallHz = 4_000.0
    private static let minimumWallDropDb = 12.0
    private static let minimumWallContrastDb = 10.0

    // MARK: - Cutoff Detection Methods

    static func cutoffEvidence(
        powerSpectrum: [Float],
        spectrumDb: [Float],
        frequencyResolution: Double,
        nyquistHz: Double
    ) -> CutoffEvidence {
        let gradientHz = cutoffGradient(spectrum: spectrumDb, frequencyResolution: frequencyResolution)
        let energyHz = cutoffEnergyRatio(powerSpectrum: powerSpectrum, frequencyResolution: frequencyResolution)
        let noiseFloorHz = cutoffNoiseFloor(
            spectrumDb: spectrumDb,
            frequencyResolution: frequencyResolution,
            nyquistHz: nyquistHz
        )
        let sortedCutoffs = [gradientHz, energyHz, noiseFloorHz].sorted()
        let fusedHz = sortedCutoffs[1]
        let spreadHz = sortedCutoffs[2] - sortedCutoffs[0]
        let meanDeviationHz = [gradientHz, energyHz, noiseFloorHz]
            .map { abs($0 - fusedHz) }
            .reduce(0, +) / 3.0
        return CutoffEvidence(
            gradientHz: gradientHz,
            energyHz: energyHz,
            noiseFloorHz: noiseFloorHz,
            fusedHz: fusedHz,
            spreadHz: spreadHz,
            meanDeviationHz: meanDeviationHz,
            agreement: 1.0 - normalized(value: meanDeviationHz, minValue: 0, maxValue: 2_000)
        )
    }

    /// Method A: Gradient — find frequency with steepest spectral descent
    private static func cutoffGradient(spectrum: [Float], frequencyResolution: Double) -> Double {
        let count = spectrum.count
        guard count > 20 else { return 0 }
        let step = max(4, count / 200)
        var steepestDrop: Float = 0
        var kneeIndex = 0

        // Search from 5% to 95% of spectrum to avoid edges
        let searchLo = max(1, count / 20)
        let searchHi = min(count - step - 1, count * 19 / 20)

        for i in searchLo..<searchHi {
            let drop = spectrum[i] - spectrum[min(i + step, count - 1)]
            if drop > steepestDrop {
                steepestDrop = drop
                kneeIndex = i
            }
        }

        // Require a meaningful drop (at least 3 dB over the step) to declare a cutoff
        if steepestDrop < 3.0 {
            return Double(count - 1) * frequencyResolution  // No clear cutoff → near Nyquist
        }
        return Double(kneeIndex) * frequencyResolution
    }

    /// Method B: Cumulative energy ratio — find frequency containing 99.5% of total energy
    private static func cutoffEnergyRatio(powerSpectrum: [Float], frequencyResolution: Double) -> Double {
        let count = powerSpectrum.count
        guard count > 0 else { return 0 }

        var cumulative = [Double](repeating: 0, count: count)
        cumulative[0] = Double(powerSpectrum[0])
        for i in 1..<count {
            cumulative[i] = cumulative[i - 1] + Double(powerSpectrum[i])
        }

        let totalEnergy = cumulative[count - 1]
        guard totalEnergy > 0 else { return 0 }
        let threshold = totalEnergy * 0.995

        for i in 0..<count where cumulative[i] >= threshold {
            return Double(i) * frequencyResolution
        }
        return Double(count - 1) * frequencyResolution
    }

    /// Method C: Noise floor — scan from top down, find first band above noise floor + margin
    private static func cutoffNoiseFloor(spectrumDb: [Float], frequencyResolution: Double, nyquistHz: Double) -> Double {
        let count = spectrumDb.count
        guard count > 20 else { return 0 }

        // Estimate noise floor from the top 5% of frequency bins
        let noiseStart = count * 95 / 100
        let noiseSlice = Array(spectrumDb[noiseStart..<count])
        let noiseFloor = noiseSlice.reduce(0, +) / Float(max(noiseSlice.count, 1))

        let margin: Float = 10.0  // dB above noise floor
        let bandWidth = max(4, count / 50)  // ~500 Hz bands at typical resolution

        // Scan from high frequency downward
        var bandStart = count - bandWidth
        while bandStart > 0 {
            let bandEnd = min(count, bandStart + bandWidth)
            let bandSlice = Array(spectrumDb[bandStart..<bandEnd])
            let bandMean = bandSlice.reduce(0, +) / Float(bandSlice.count)
            if bandMean > noiseFloor + margin {
                return Double(bandEnd) * frequencyResolution
            }
            bandStart -= bandWidth
        }

        // No distinct shelf above the top-band reference: treat this as bandwidth
        // extending to Nyquist, not as a 0 Hz cutoff outlier.
        return min(nyquistHz, Double(count - 1) * frequencyResolution)
    }

    /// Compute shelf sharpness: normalized dB drop across the cutoff region
    private static func computeShelfSharpness(spectrum: [Float], cutoffIndex: Int) -> Double {
        let count = spectrum.count
        guard count > 20, cutoffIndex > 0, cutoffIndex < count - 1 else { return 0 }

        let width = max(4, count / 100)
        let preStart = max(0, cutoffIndex - width)
        let preEnd = cutoffIndex
        let postStart = min(count - 1, cutoffIndex + 2)
        let postEnd = min(count, postStart + width)

        guard preEnd > preStart, postEnd > postStart else { return 0 }

        let preMean = Array(spectrum[preStart..<preEnd]).reduce(0, +) / Float(preEnd - preStart)
        let postMean = Array(spectrum[postStart..<postEnd]).reduce(0, +) / Float(postEnd - postStart)
        let drop = Double(max(0, preMean - postMean))

        // Normalize: 0 dB drop → 0, ≥20 dB drop → 1
        return normalized(value: drop, minValue: 0, maxValue: 20)
    }

    // MARK: - Lossless Bandwidth Evidence

    /// Content above this edge exceeds the design low-pass of mainstream lossy
    /// encoders at 44.1/48 kHz (about 20–20.5 kHz) plus their transition band.
    static let authenticBandEdgeHz = 21_000.0
    /// A sharp shelf onto a flat floor below this edge is a codec low-pass signature.
    static let transcodeBandEdgeHz = 20_300.0
    static let transcodeShelfDropDb = 10.0
    static let minimumFloorHeadroomDb = 20.0
    /// Shelf-relative test: an abrupt drop of at least this many dB below this
    /// frequency, with everything above it staying at least as far below the
    /// pre-shelf level, is a codec low-pass even when the decoder leaves a
    /// slowly decaying residue instead of a flat floor.
    static let abruptShelfSearchCeilingHz = 19_500.0
    static let abruptShelfDropDb = 25.0
    /// Transient-bandwidth confirmation: the long-term edge must not be a wall
    /// steeper than this, and loud frames must exceed it as described in
    /// `TransientBandwidthEvidence.showsProgrammeBandwidth`.
    static let edgeWallMaximumDropDb = 15.0
    static let transientFrameExcessHz = 500.0
    static let transientMinimumExceedingFraction = 0.05
    static let transientMinimumActiveFrames = 40

    /// Measures where programme content meets the spectral floor and how abruptly.
    ///
    /// The floor is the 2nd-percentile level of the smoothed long-term spectrum
    /// above 1 kHz. The band edge is the highest frequency more than 6 dB above
    /// that floor. A lossy decode leaves a featureless requantisation floor
    /// above its low-pass, so its edge sits at the codec cutoff with a deep,
    /// abrupt shelf. Genuine recordings keep programme or analogue noise above
    /// the floor until the converter's own anti-alias filter near Nyquist, or
    /// roll off gradually without a shelf.
    ///
    /// High-rate files whose content stops at a 44.1/48 kHz source band (an
    /// upsampled master) are measured inside that source band, so the upsampled
    /// copy is judged on the same evidence as its source.
    static func losslessBandwidthEvidence(
        spectrumDb: [Float],
        frequencyResolution: Double,
        nyquistHz: Double
    ) -> LosslessBandwidthEvidence {
        let limitHz = sourceBandLimitHz(
            spectrumDb: spectrumDb,
            frequencyResolution: frequencyResolution,
            nyquistHz: nyquistHz
        )
        let count = spectrumDb.count
        let lowIndex = max(0, Int(1_000 / frequencyResolution))
        let topIndex = min(count, Int(limitHz / frequencyResolution))
        guard topIndex - lowIndex > 20 else {
            return LosslessBandwidthEvidence(
                analysisLimitHz: limitHz, floorDb: 0, edgeHz: 0,
                shelfDropDb: nil, headroomDb: 0, edgeIsBroadband: false, reachesBandLimit: false,
                abruptShelfHz: 0, abruptShelfDropDb: 0, abruptShelfContrastDb: 0
            )
        }

        let band = Array(spectrumDb[lowIndex..<topIndex])
        let floorDb = Double(percentileDb(band, fraction: 0.02))
        let threshold = Float(floorDb + 6)
        let edgeOffset = band.lastIndex(where: { $0 > threshold }) ?? 0
        let edgeHz = Double(lowIndex + edgeOffset) * frequencyResolution
        let headroomDb = Double(band.max() ?? Float(floorDb)) - floorDb

        func medianLevel(fromHz: Double, toHz: Double) -> Double? {
            let start = max(lowIndex, Int(max(1_000, fromHz) / frequencyResolution))
            let end = min(topIndex, Int(min(limitHz - 100, toHz) / frequencyResolution))
            guard end > start else { return nil }
            return Double(percentileDb(Array(spectrumDb[start..<end]), fraction: 0.5))
        }

        var shelfDropDb: Double?
        if edgeHz < limitHz - 400,
           let below = medianLevel(fromHz: edgeHz - 1_000, toHz: edgeHz - 300),
           let above = medianLevel(fromHz: edgeHz + 200, toHz: edgeHz + 1_000) {
            shelfDropDb = below - above
        }
        let edgeIsBroadband = (medianLevel(fromHz: edgeHz - 1_000, toHz: edgeHz) ?? floorDb) > floorDb + 6

        // Content that holds its level up to the band limit has no floor to
        // measure against: the whole band is programme. Requiring the peak to
        // stay near the top-band level separates a flat programme spectrum from
        // bass-heavy material whose 1–16 kHz median is itself the noise floor.
        var reachesBandLimit = false
        if let body = medianLevel(fromHz: 1_000, toHz: 16_000),
           let top = medianLevel(fromHz: limitHz - 1_500, toHz: limitHz - 200),
           let peak = spectrumDb[min(topIndex - 1, Int(20 / frequencyResolution))..<topIndex].max(),
           limitHz >= authenticBandEdgeHz + 1_000 {
            reachesBandLimit = body - top < 10 && Double(peak) - top < minimumFloorHeadroomDb
        }

        let abruptShelf = abruptShelfEvidence(
            spectrumDb: spectrumDb,
            frequencyResolution: frequencyResolution,
            limitHz: limitHz
        )

        return LosslessBandwidthEvidence(
            analysisLimitHz: limitHz,
            floorDb: floorDb,
            edgeHz: reachesBandLimit ? limitHz : edgeHz,
            shelfDropDb: reachesBandLimit ? nil : shelfDropDb,
            headroomDb: headroomDb,
            edgeIsBroadband: edgeIsBroadband || reachesBandLimit,
            reachesBandLimit: reachesBandLimit,
            abruptShelfHz: abruptShelf.hz,
            abruptShelfDropDb: abruptShelf.dropDb,
            abruptShelfContrastDb: abruptShelf.contrastDb,
            edgeWallDropDb: edgeWallDrop(
                spectrumDb: spectrumDb,
                frequencyResolution: frequencyResolution,
                edgeHz: edgeHz,
                limitHz: limitHz
            )
        )
    }

    /// Steepest drop across the long-term band edge: for every frequency from
    /// 1.5 kHz below the edge to 300 Hz above it, the mean level 700–200 Hz
    /// below minus the mean level 200–700 Hz above. Codec low-passes reach
    /// 25–60 dB here; programme roll-offs and most converter skirts stay
    /// below 10 dB at this resolution.
    static func edgeWallDrop(
        spectrumDb: [Float],
        frequencyResolution: Double,
        edgeHz: Double,
        limitHz: Double
    ) -> Double {
        let count = spectrumDb.count
        guard count > 0, frequencyResolution > 0 else { return 0 }
        var prefix = [Double](repeating: 0, count: count + 1)
        for index in 0..<count {
            prefix[index + 1] = prefix[index] + Double(spectrumDb[index])
        }
        func meanLevel(_ fromHz: Double, _ toHz: Double) -> Double {
            let start = max(0, min(count - 1, Int(fromHz / frequencyResolution)))
            let end = max(start + 1, min(count, Int(toHz / frequencyResolution)))
            return (prefix[end] - prefix[start]) / Double(end - start)
        }
        let firstIndex = max(1, Int(((edgeHz - 1_500) / frequencyResolution).rounded(.up)))
        let lastIndex = Int((min(edgeHz + 300, limitHz - 700) / frequencyResolution).rounded(.down))
        guard lastIndex >= firstIndex else { return 0 }
        var steepest = -Double.infinity
        for index in firstIndex...lastIndex {
            let hz = Double(index) * frequencyResolution
            steepest = max(steepest, meanLevel(hz - 700, hz - 200) - meanLevel(hz + 200, hz + 700))
        }
        return steepest
    }

    /// Per-frame band edges of the loud frames, compared with the long-term edge.
    ///
    /// A lossy encoder's low-pass is a hard ceiling: no decoded frame carries
    /// content above it, however loud. A programme roll-off is an average —
    /// transients such as cymbals, sibilants and plucked attacks reach well
    /// past it. Frames are 2048-sample (4096 above 48 kHz) Hann windows with
    /// 50% overlap, power-summed across channels and split into ~250 Hz tiles
    /// from 12 kHz to the analysed band limit. The floor is the median level of
    /// tiles more than 300 Hz above the long-term edge over all frames, and a
    /// frame's edge is the centre of its highest tile more than 6 dB above it.
    static func transientBandwidthEvidence(
        channels: [[Float]],
        regionRanges: [Range<Int>],
        sampleRate: Int,
        edgeHz: Double,
        limitHz: Double,
        maxFrames: Int = 1_500
    ) -> TransientBandwidthEvidence {
        guard sampleRate > 0, !channels.isEmpty else { return .none }
        let fftLength = sampleRate > 48_000 ? 4_096 : 2_048
        let bins = fftLength / 2
        let resolution = Double(sampleRate) / Double(fftLength)
        let tileWidth = max(1, Int((250 / resolution).rounded()))
        let tileLow = Int(12_000 / resolution)
        let tileHigh = min(bins, Int((limitHz - 100) / resolution))
        let tileCount = max(0, (tileHigh - tileLow) / tileWidth)
        let tileCentres = (0..<tileCount).map { (Double(tileLow) + (Double($0) + 0.5) * Double(tileWidth)) * resolution }
        let floorTiles = tileCentres.indices.filter { tileCentres[$0] > edgeHz + 300 }
        let referenceLow = Int(3_000 / resolution)
        let referenceHigh = min(bins, Int(9_000 / resolution))
        guard tileCount >= 3, floorTiles.count >= 2, referenceHigh > referenceLow else { return .none }

        let starts = analysisWindowStarts(
            regionRanges: regionRanges,
            fftLength: fftLength,
            hopLength: fftLength / 2,
            maxWindows: maxFrames
        )
        guard starts.count >= transientMinimumActiveFrames,
              let fft = vDSP.FFT(log2n: vDSP_Length(log2(Double(fftLength))), radix: .radix2, ofType: DSPSplitComplex.self)
        else { return .none }

        var window = [Float](repeating: 0, count: fftLength)
        vDSP_hann_window(&window, vDSP_Length(fftLength), Int32(vDSP_HANN_NORM))
        var windowed = [Float](repeating: 0, count: fftLength)
        var real = [Float](repeating: 0, count: bins)
        var imag = [Float](repeating: 0, count: bins)
        var channelPower = [Float](repeating: 0, count: bins)
        var power = [Float](repeating: 0, count: bins)
        var tileLevels = [Float](repeating: 0, count: starts.count * tileCount)
        var referenceLevels = [Float](repeating: 0, count: starts.count)

        func levelDb(_ values: [Float], _ start: Int, _ length: Int) -> Float {
            var mean: Float = 0
            values.withUnsafeBufferPointer { vDSP_meanv($0.baseAddress! + start, 1, &mean, vDSP_Length(length)) }
            return 10 * log10f(mean + 1.0e-30)
        }

        for (frame, start) in starts.enumerated() {
            vDSP.fill(&power, with: 0)
            for channel in channels where start + fftLength <= channel.count {
                channel.withUnsafeBufferPointer { source in
                    vDSP_vmul(source.baseAddress! + start, 1, window, 1, &windowed, 1, vDSP_Length(fftLength))
                }
                real.withUnsafeMutableBufferPointer { rp in
                    imag.withUnsafeMutableBufferPointer { ip in
                        var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                        windowed.withUnsafeBufferPointer { wp in
                            wp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: bins) { cp in
                                vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(bins))
                            }
                        }
                        fft.forward(input: split, output: &split)
                        vDSP_zvmags(&split, 1, &channelPower, 1, vDSP_Length(bins))
                    }
                }
                vDSP.add(power, channelPower, result: &power)
            }
            referenceLevels[frame] = levelDb(power, referenceLow, referenceHigh - referenceLow)
            for tile in 0..<tileCount {
                tileLevels[frame * tileCount + tile] = levelDb(power, tileLow + tile * tileWidth, tileWidth)
            }
        }

        var floorLevels = [Float]()
        floorLevels.reserveCapacity(starts.count * floorTiles.count)
        for frame in starts.indices {
            for tile in floorTiles {
                floorLevels.append(tileLevels[frame * tileCount + tile])
            }
        }
        let hotLevel = percentileDb(floorLevels, fraction: 0.5) + 6
        let activeLevel = percentileDb(referenceLevels, fraction: 0.90) - 30

        var frameEdges: [Double] = []
        for frame in starts.indices where referenceLevels[frame] > activeLevel {
            let base = frame * tileCount
            let highest = (0..<tileCount).last { tileLevels[base + $0] > hotLevel }
            frameEdges.append(highest.map { tileCentres[$0] } ?? 0)
        }
        guard !frameEdges.isEmpty else { return .none }
        let exceeding = frameEdges.filter { $0 > edgeHz + transientFrameExcessHz }.count
        return TransientBandwidthEvidence(
            activeFrameCount: frameEdges.count,
            exceedingFraction: Double(exceeding) / Double(frameEdges.count),
            upperFrameEdgeHz: percentile(frameEdges.sorted(), fraction: 0.99)
        )
    }

    /// Finds the steepest drop between 4 kHz and the search ceiling: mean level
    /// 700–200 Hz below a frequency minus mean level 200–700 Hz above it.
    /// Contrast is the pre-shelf mean minus the 95th-percentile level of
    /// everything above the shelf, so content that resumes above the drop
    /// (a resonance or a notch) does not count as a shelf.
    static func abruptShelfEvidence(
        spectrumDb: [Float],
        frequencyResolution: Double,
        limitHz: Double
    ) -> (hz: Double, dropDb: Double, contrastDb: Double) {
        let count = spectrumDb.count
        var prefix = [Double](repeating: 0, count: count + 1)
        for index in 0..<count {
            prefix[index + 1] = prefix[index] + Double(spectrumDb[index])
        }
        func meanLevel(_ fromHz: Double, _ toHz: Double) -> Double {
            let start = max(0, min(count, Int(fromHz / frequencyResolution)))
            let end = max(start + 1, min(count, Int(toHz / frequencyResolution)))
            guard end <= count else { return 0 }
            return (prefix[end] - prefix[start]) / Double(end - start)
        }

        let firstIndex = Int(4_000 / frequencyResolution)
        let lastIndex = Int(min(limitHz - 1_000, abruptShelfSearchCeilingHz) / frequencyResolution)
        guard lastIndex > firstIndex else { return (0, 0, 0) }
        var best = (hz: 0.0, dropDb: -Double.infinity)
        for index in firstIndex...lastIndex {
            let hz = Double(index) * frequencyResolution
            let drop = meanLevel(hz - 700, hz - 200) - meanLevel(hz + 200, hz + 700)
            if drop > best.dropDb {
                best = (hz, drop)
            }
        }
        let tailStart = min(count - 1, Int((best.hz + 200) / frequencyResolution))
        let tailEnd = min(count, Int((limitHz - 100) / frequencyResolution))
        guard tailEnd > tailStart else { return (best.hz, best.dropDb, 0) }
        let tailLevel = Double(percentileDb(Array(spectrumDb[tailStart..<tailEnd]), fraction: 0.95))
        return (best.hz, best.dropDb, meanLevel(best.hz - 700, best.hz - 200) - tailLevel)
    }

    /// For sample rates above 48 kHz, finds where the spectrum falls well below
    /// the floor of the 44.1 kHz audio band and stays there for 2 kHz: the
    /// stop band of a resampler that produced the file from a lower-rate source.
    /// Returns Nyquist when the content is genuinely wideband.
    static func sourceBandLimitHz(
        spectrumDb: [Float],
        frequencyResolution: Double,
        nyquistHz: Double
    ) -> Double {
        guard nyquistHz > 24_100 else { return nyquistHz }
        let count = spectrumDb.count
        let lowIndex = Int(1_000 / frequencyResolution)
        let audioBandTop = min(count, Int(22_050 / frequencyResolution))
        guard audioBandTop - lowIndex > 20 else { return nyquistHz }
        let audioBandFloor = percentileDb(Array(spectrumDb[lowIndex..<audioBandTop]), fraction: 0.02)
        let stopBandLevel = audioBandFloor - 6
        let span = max(1, Int(2_000 / frequencyResolution))
        let searchStart = Int(21_000 / frequencyResolution)
        let searchEnd = min(count - span, Int(min(nyquistHz - 2_000, 26_000) / frequencyResolution))
        guard searchEnd > searchStart else { return nyquistHz }
        for index in searchStart..<searchEnd {
            let windowMax = spectrumDb[index..<(index + span)].max() ?? stopBandLevel
            if windowMax < stopBandLevel {
                return Double(index) * frequencyResolution - 300
            }
        }
        return nyquistHz
    }

    /// Lossless-container decision from bandwidth evidence. Transient evidence,
    /// when supplied, can confirm a file whose long-term edge alone is
    /// undecidable; it never overrides a codec-shelf decision.
    static func assessLosslessBandwidth(
        _ evidence: LosslessBandwidthEvidence,
        transient: TransientBandwidthEvidence? = nil
    ) -> LosslessBandwidthAssessment {
        let assessment = assessLongTermBandwidth(evidence)
        guard case .undecidable = assessment,
              evidence.headroomDb >= minimumFloorHeadroomDb,
              evidence.edgeWallDropDb <= edgeWallMaximumDropDb,
              transient?.showsProgrammeBandwidth == true
        else { return assessment }
        return .authentic
    }

    private static func assessLongTermBandwidth(_ evidence: LosslessBandwidthEvidence) -> LosslessBandwidthAssessment {
        if evidence.reachesBandLimit {
            return .authentic
        }
        // Checked before the authentic test: passing a transcode as authentic is the worst error.
        if evidence.hasAbruptCodecShelf {
            return .bandLimited
        }
        guard evidence.headroomDb >= minimumFloorHeadroomDb else {
            return .undecidable(reason: "Inconclusive — too little content above the noise floor")
        }
        if evidence.edgeHz >= authenticBandEdgeHz, evidence.edgeIsBroadband {
            return .authentic
        }
        if evidence.edgeHz < transcodeBandEdgeHz,
           let drop = evidence.shelfDropDb, drop >= transcodeShelfDropDb {
            return .bandLimited
        }
        if evidence.edgeHz >= transcodeBandEdgeHz {
            return .undecidable(reason: "Inconclusive — bandwidth near lossy-encoder limits")
        }
        return .undecidable(reason: "Inconclusive — natural roll-off, no codec shelf")
    }

    private static func percentileDb(_ values: [Float], fraction: Double) -> Float {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let index = Int((max(0, min(1, fraction)) * Double(sorted.count - 1)).rounded())
        return sorted[index]
    }

    // MARK: - Sub-Band Analysis

    private struct SubBandResult {
        let highBandEnergyRatio: Double
        let airBandFlatness: Double
    }

    private static func subBandAnalysis(powerSpectrum: [Float], sampleRate: Int, freqBins: Int) -> SubBandResult {
        let nyquist = Double(sampleRate) / 2.0
        let binHz = nyquist / Double(freqBins)

        // 8 sub-bands (Hz boundaries at 44.1 kHz)
        let bandEdges: [(lo: Double, hi: Double)] = [
            (20, 200), (200, 500), (500, 1500), (1500, 4000),
            (4000, 8000), (8000, 12000), (12000, 16000), (16000, nyquist)
        ]

        var bandEnergies = [Double](repeating: 0, count: bandEdges.count)
        for (idx, band) in bandEdges.enumerated() {
            let loIdx = max(0, Int((band.lo / binHz).rounded()))
            let hiIdx = min(freqBins - 1, Int((band.hi / binHz).rounded()))
            guard hiIdx > loIdx else { continue }
            for i in loIdx...hiIdx {
                bandEnergies[idx] += Double(powerSpectrum[i])
            }
        }

        // High-band energy ratio: bands 7+8 vs bands 1-6
        let lowEnergy = bandEnergies[0..<6].reduce(0, +)
        let highEnergy = bandEnergies[6..<8].reduce(0, +)
        let highBandEnergyRatio = lowEnergy > 1e-12 ? highEnergy / lowEnergy : 0

        // Spectral flatness of air band (band 8): geometric mean / arithmetic mean
        let airLo = max(0, Int((16000.0 / binHz).rounded()))
        let airHi = min(freqBins - 1, freqBins - 1)
        var airBandFlatness = 0.0
        if airHi > airLo {
            let airSlice = Array(powerSpectrum[airLo...airHi]).map { Double(max($0, 1e-24)) }
            let logSum = airSlice.reduce(0.0) { $0 + log($1) }
            let geometricMean = exp(logSum / Double(airSlice.count))
            let arithmeticMean = airSlice.reduce(0, +) / Double(airSlice.count)
            airBandFlatness = arithmeticMean > 1e-24 ? geometricMean / arithmeticMean : 0
        }

        return SubBandResult(highBandEnergyRatio: highBandEnergyRatio, airBandFlatness: airBandFlatness)
    }

    // MARK: - Spectral Band Replication Detection

    /// SBR reconstructs each high-band QMF subband by copying (patching) a
    /// lower subband and rescaling it to a transmitted coarse envelope. The
    /// 64-band complex QMF bank has a bandwidth of fs/128, so every patch is a
    /// frequency translation by an integer number of QMF bands. With a
    /// 2048-point FFT at the same sample rate one QMF band is exactly 16 bins,
    /// whatever the rate, so a replicated region's fine structure (spectrum
    /// with its smooth envelope removed) repeats the low band at lags that
    /// are exact multiples of 16 bins. Natural harmonic structure repeats at
    /// pitch-dependent lags that drift over time and are not locked to that
    /// grid, so the grid-locked correlation is compared against the same
    /// measurement half a QMF band off the grid.
    static let sbrFFTLength = 2048
    static let sbrBinsPerQMFBand = 16

    static func spectralBandReplicationEvidence(
        channels: [[Float]],
        regionRanges: [Range<Int>],
        sampleRate: Int,
        maxFrames: Int = 400
    ) -> SpectralBandReplicationEvidence {
        let fftLength = sbrFFTLength
        let bins = fftLength / 2
        let qmfBins = sbrBinsPerQMFBand
        let correlationBins = 2 * qmfBins
        let windowStep = qmfBins / 2
        let windowCount = (bins - correlationBins) / windowStep + 1
        guard sampleRate > 0, !channels.isEmpty else { return .none }

        let starts = analysisWindowStarts(
            regionRanges: regionRanges,
            fftLength: fftLength,
            hopLength: fftLength,
            maxWindows: maxFrames
        )
        let frameCount = starts.count
        let minimumFrames = 8
        guard frameCount >= minimumFrames,
              let fft = vDSP.FFT(log2n: vDSP_Length(log2(Double(fftLength))), radix: .radix2, ofType: DSPSplitComplex.self)
        else { return .none }

        var window = [Float](repeating: 0, count: fftLength)
        vDSP_hann_window(&window, vDSP_Length(fftLength), Int32(vDSP_HANN_NORM))
        // vDSP's real forward FFT is scaled by 2, so a full-scale sinusoid
        // peaks at sum(window); expressing levels in dBFS keeps the
        // silence thresholds independent of the FFT convention.
        let referenceDb = 20 * log10f(vDSP.sum(window))
        let channelScale = 1 / Float(channels.count)

        var levelsDb = [Float](repeating: 0, count: frameCount * bins)
        var fine = [Float](repeating: 0, count: frameCount * bins)
        var framePeakDb = [Float](repeating: 0, count: frameCount)
        var mid = [Float](repeating: 0, count: fftLength)
        var real = [Float](repeating: 0, count: bins)
        var imag = [Float](repeating: 0, count: bins)
        var power = [Float](repeating: 0, count: bins)
        var levelDb = [Float](repeating: 0, count: bins)
        var binCount = Int32(bins)

        for (frame, start) in starts.enumerated() {
            // A channel average preserves shared replication patches; HE-AAC
            // v2 channels are both rendered from one mono core.
            vDSP.fill(&mid, with: 0)
            mid.withUnsafeMutableBufferPointer { sum in
                for channel in channels where start + fftLength <= channel.count {
                    channel.withUnsafeBufferPointer { source in
                        vDSP_vadd(sum.baseAddress!, 1, source.baseAddress! + start, 1, sum.baseAddress!, 1, vDSP_Length(fftLength))
                    }
                }
            }
            vDSP.multiply(channelScale, mid, result: &mid)
            vDSP.multiply(mid, window, result: &mid)

            real.withUnsafeMutableBufferPointer { rp in
                imag.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    mid.withUnsafeBufferPointer { wp in
                        wp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: bins) { cp in
                            vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(bins))
                        }
                    }
                    fft.forward(input: split, output: &split)
                    vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(bins))
                }
            }
            vDSP.add(1.0e-20, power, result: &power)
            vvlog10f(&levelDb, power, &binCount)
            vDSP.multiply(10, levelDb, result: &levelDb)
            vDSP.add(-referenceDb, levelDb, result: &levelDb)

            let smoothed = movingAverage(levelDb, window: correlationBins + 1)
            let offset = frame * bins
            levelsDb.replaceSubrange(offset..<(offset + bins), with: levelDb)
            fine.replaceSubrange(offset..<(offset + bins), with: vDSP.subtract(levelDb, smoothed))
            framePeakDb[frame] = vDSP.maximum(levelDb)
        }

        // Regions are trusted only well above the file's own noise floor:
        // requantisation to 16 bits buries low-level replicated detail, and
        // decoded float silence carries meaningless numerical structure.
        var sortedLevels = levelsDb
        vDSP.sort(&sortedLevels, sortOrder: .ascending)
        var sortedPeaks = framePeakDb
        vDSP.sort(&sortedPeaks, sortOrder: .ascending)
        let lowLevelPercentile = sortedLevels[Int(Double(sortedLevels.count - 1) * 0.05)]
        let loudFramePeak = sortedPeaks[Int(Double(sortedPeaks.count - 1) * 0.90)]
        let floorDb = max(lowLevelPercentile, loudFramePeak - 100, -174)
        let activeLevelDb = floorDb + 10
        let audibleFramePeakDb: Float = -114

        // Per frame and per 8-bin window offset: mean level, and the sum and
        // sum of squares of fine structure for centred correlation.
        var windowLevel = [Float](repeating: 0, count: frameCount * windowCount)
        var windowSum = [Float](repeating: 0, count: frameCount * windowCount)
        var windowEnergy = [Float](repeating: 0, count: frameCount * windowCount)
        levelsDb.withUnsafeBufferPointer { levels in
            fine.withUnsafeBufferPointer { detail in
                for frame in 0..<frameCount {
                    for index in 0..<windowCount {
                        let base = frame * bins + index * windowStep
                        let slot = frame * windowCount + index
                        var mean: Float = 0
                        var sum: Float = 0
                        var energy: Float = 0
                        vDSP_meanv(levels.baseAddress! + base, 1, &mean, vDSP_Length(correlationBins))
                        vDSP_sve(detail.baseAddress! + base, 1, &sum, vDSP_Length(correlationBins))
                        vDSP_svesq(detail.baseAddress! + base, 1, &energy, vDSP_Length(correlationBins))
                        windowLevel[slot] = mean
                        windowSum[slot] = sum
                        windowEnergy[slot] = energy
                    }
                }
            }
        }
        let frameAudible = framePeakDb.map { $0 > audibleFramePeakDb }
        let binsPerWindow = Float(correlationBins)

        var covariances = [Float](repeating: 0, count: frameCount)
        var normalisers = [Float](repeating: 0, count: frameCount)
        /// Mean centred correlation between the target window and a source
        /// window over frames where both are active; nil without support.
        func meanCorrelation(target: Int, source: Int) -> Float? {
            var used = 0
            fine.withUnsafeBufferPointer { detail in
                for frame in 0..<frameCount where frameAudible[frame] {
                    let targetSlot = frame * windowCount + target
                    let sourceSlot = frame * windowCount + source
                    guard windowLevel[targetSlot] > activeLevelDb, windowLevel[sourceSlot] > activeLevelDb else { continue }
                    var dot: Float = 0
                    vDSP_dotpr(
                        detail.baseAddress! + frame * bins + target * windowStep, 1,
                        detail.baseAddress! + frame * bins + source * windowStep, 1,
                        &dot, vDSP_Length(correlationBins)
                    )
                    let targetSum = windowSum[targetSlot]
                    let sourceSum = windowSum[sourceSlot]
                    covariances[used] = dot - targetSum * sourceSum / binsPerWindow
                    normalisers[used] = max(0, windowEnergy[targetSlot] - targetSum * targetSum / binsPerWindow)
                        * max(0, windowEnergy[sourceSlot] - sourceSum * sourceSum / binsPerWindow)
                    used += 1
                }
            }
            guard used >= minimumFrames else { return nil }
            var count = Int32(used)
            var epsilon: Float = 1.0e-12
            var meanValue: Float = 0
            covariances.withUnsafeMutableBufferPointer { cov in
                normalisers.withUnsafeMutableBufferPointer { norm in
                    vvsqrtf(norm.baseAddress!, norm.baseAddress!, &count)
                    vDSP_vsadd(norm.baseAddress!, 1, &epsilon, norm.baseAddress!, 1, vDSP_Length(used))
                    vDSP_vdiv(norm.baseAddress!, 1, cov.baseAddress!, 1, cov.baseAddress!, 1, vDSP_Length(used))
                    vDSP_meanv(cov.baseAddress!, 1, &meanValue, vDSP_Length(used))
                }
            }
            return meanValue
        }

        // Grid-locked and off-grid peak correlation for each QMF band. The
        // target covers two QMF bands; sources start at least four bands
        // (and one band below the target) lower in frequency.
        let qmfBandCount = bins / qmfBins
        let firstBand = 8
        let lastBand = qmfBandCount - 2
        var bandEvidence: [(band: Int, replicated: Bool, margin: Double)] = []
        for band in firstBand..<lastBand {
            let target = 2 * band
            var gridPeak: Float = -1
            var offGridPeak: Float = -1
            var supported = false
            for lagBands in 4..<(band - 1) {
                let gridSource = target - 2 * lagBands
                if let value = meanCorrelation(target: target, source: gridSource) {
                    gridPeak = max(gridPeak, value)
                    supported = true
                }
                for offGridSource in [gridSource - 1, gridSource + 1] {
                    if let value = meanCorrelation(target: target, source: offGridSource) {
                        offGridPeak = max(offGridPeak, value)
                        supported = true
                    }
                }
            }
            guard supported else { continue }
            let grid = Double(max(0, gridPeak))
            let offGrid = Double(max(0, offGridPeak))
            bandEvidence.append((band, grid >= 0.30 && grid - offGrid >= 0.12, grid - offGrid))
        }
        guard !bandEvidence.isEmpty else { return .none }

        // The crossover is the step that best separates non-replicated bands
        // below from replicated bands above. The AAC core of an SBR stream
        // runs at half the output rate, so the crossover cannot exceed fs/4
        // (QMF band 32).
        let maximumCrossoverBand = qmfBandCount / 2
        var bestCrossover: (score: Int, band: Int)?
        for candidate in bandEvidence where candidate.band <= maximumCrossoverBand {
            let score = bandEvidence.reduce(0) { total, item in
                let vote = item.replicated ? 1 : -1
                return total + (item.band < candidate.band ? -vote : vote)
            }
            if bestCrossover == nil || score > bestCrossover!.score {
                bestCrossover = (score, candidate.band)
            }
        }
        guard let crossoverBand = bestCrossover?.band else { return .none }

        let above = bandEvidence.filter { $0.band >= crossoverBand }
        let below = bandEvidence.filter { $0.band < crossoverBand }
        let replicatedAbove = above.filter(\.replicated).count
        return SpectralBandReplicationEvidence(
            crossoverHz: Double(crossoverBand) * Double(sampleRate) / Double(2 * qmfBandCount),
            replicatedBandFraction: Double(replicatedAbove) / Double(above.count),
            replicatedBandCount: replicatedAbove,
            belowCrossoverFraction: below.isEmpty ? 0 : Double(below.filter(\.replicated).count) / Double(below.count),
            correlationMargin: above.map(\.margin).reduce(0, +) / Double(above.count)
        )
    }

    // MARK: - Opus (CELT) Intensity Stereo Detection

    /// CELT band edges (Hz) for 20 ms frames at 48 kHz: the 21 coded bands of
    /// the Opus reference layout (RFC 6716, section 4.3, Table 55). Edges
    /// are absolute frequencies, so they survive resampling to 44.1 kHz.
    static let celtBandEdgesHz: [Double] = [
        0, 200, 400, 600, 800, 1_000, 1_200, 1_400, 1_600, 2_000, 2_400, 2_800,
        3_200, 4_000, 4_800, 5_600, 6_800, 8_000, 9_600, 12_000, 15_600, 20_000,
    ]
    /// Lowest CELT band examined: below 3.2 kHz bands are too narrow for a
    /// per-frame flatness test at ~11 ms resolution, and the reference
    /// encoder only starts intensity stereo there below ~44 kbps.
    static let celtFirstIntensityBand = 12

    /// CELT codes every band at and above an "intensity" band with one
    /// normalised shape shared by both channels, scaled by each channel's own
    /// band energy (RFC 6716, section 4.3.4.3). Inside such a band the
    /// inter-channel level difference is therefore the same for every bin of
    /// a frame, whereas genuinely different channels disagree bin by bin.
    /// The reference encoder lowers the intensity band as the bitrate falls,
    /// so the band at which the per-frame difference becomes flat both
    /// identifies Opus ancestry in any container and bounds the bitrate.
    static func opusIntensityStereoEvidence(
        channels: [[Float]],
        regionRanges: [Range<Int>],
        sampleRate: Int,
        maxFrames: Int = 6_000
    ) -> OpusIntensityStereoEvidence {
        let edges = celtBandEdgesHz
        let topBand = edges.count - 2
        guard channels.count >= 2, sampleRate > 0, edges[topBand + 1] < Double(sampleRate) / 2 else { return .none }

        // ~11 ms frames: short enough that most transforms see one or two
        // 20 ms CELT frames, long enough for a few bins per narrow band.
        let fftLength = largestPowerOfTwo(atMost: max(256, sampleRate / 80))
        let bins = fftLength / 2
        let binHz = Double(sampleRate) / Double(fftLength)
        let starts = analysisWindowStarts(
            regionRanges: regionRanges,
            fftLength: fftLength,
            hopLength: fftLength / 2,
            maxWindows: maxFrames
        )
        let frameCount = starts.count
        guard frameCount >= opusMinimumEvaluatedFrames,
              let fft = vDSP.FFT(log2n: vDSP_Length(log2(Double(fftLength))), radix: .radix2, ofType: DSPSplitComplex.self)
        else { return .none }

        var window = [Float](repeating: 0, count: fftLength)
        vDSP_hann_window(&window, vDSP_Length(fftLength), Int32(vDSP_HANN_NORM))
        let referenceDb = 20 * log10f(vDSP.sum(window))

        let left = channels[0]
        let right = channels[1]
        var levels = [[Float]](repeating: [Float](repeating: 0, count: frameCount * bins), count: 2)
        var framePeakDb = [Float](repeating: -400, count: frameCount)
        var windowed = [Float](repeating: 0, count: fftLength)
        var real = [Float](repeating: 0, count: bins)
        var imag = [Float](repeating: 0, count: bins)
        var power = [Float](repeating: 0, count: bins)
        var levelDb = [Float](repeating: 0, count: bins)
        var binCount = Int32(bins)

        for (frame, start) in starts.enumerated() {
            for (index, channel) in [left, right].enumerated() {
                guard start + fftLength <= channel.count else { continue }
                channel.withUnsafeBufferPointer { source in
                    vDSP_vmul(source.baseAddress! + start, 1, window, 1, &windowed, 1, vDSP_Length(fftLength))
                }
                real.withUnsafeMutableBufferPointer { rp in
                    imag.withUnsafeMutableBufferPointer { ip in
                        var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                        windowed.withUnsafeBufferPointer { wp in
                            wp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: bins) { cp in
                                vDSP_ctoz(cp, 2, &split, 1, vDSP_Length(bins))
                            }
                        }
                        fft.forward(input: split, output: &split)
                        vDSP_zvmags(&split, 1, &power, 1, vDSP_Length(bins))
                    }
                }
                vDSP.add(1.0e-20, power, result: &power)
                vvlog10f(&levelDb, power, &binCount)
                vDSP.multiply(10, levelDb, result: &levelDb)
                vDSP.add(-referenceDb, levelDb, result: &levelDb)
                levels[index].replaceSubrange((frame * bins)..<((frame + 1) * bins), with: levelDb)
                framePeakDb[frame] = max(framePeakDb[frame], vDSP.maximum(levelDb))
            }
        }

        // The same noise-floor rule as the replication detector: requantised
        // or near-silent regions carry independent noise in each channel.
        var sortedLevels = levels[0] + levels[1]
        vDSP.sort(&sortedLevels, sortOrder: .ascending)
        var sortedPeaks = framePeakDb
        vDSP.sort(&sortedPeaks, sortOrder: .ascending)
        let floorDb = max(
            sortedLevels[Int(Double(sortedLevels.count - 1) * 0.05)],
            sortedPeaks[Int(Double(sortedPeaks.count - 1) * 0.90)] - 100,
            -174
        )
        let activeLevelDb = floorDb + 20

        let difference = vDSP.subtract(levels[0], levels[1])

        /// Interior bins of [lowHz, highHz): one bin is dropped at each end so
        /// window leakage across a band edge does not mix adjacent bands.
        func interiorBins(_ lowHz: Double, _ highHz: Double) -> Range<Int>? {
            let low = Int((lowHz / binHz).rounded(.up)) + 1
            let high = min(bins - 1, Int((highHz / binHz).rounded(.down)) - 1)
            return high - low + 1 >= 2 ? low..<(high + 1) : nil
        }

        /// Per-frame activity and standard deviation of the level difference.
        func bandStatistics(_ range: Range<Int>) -> (active: [Bool], deviation: [Float]) {
            var active = [Bool](repeating: false, count: frameCount)
            var deviation = [Float](repeating: 0, count: frameCount)
            let length = vDSP_Length(range.count)
            levels[0].withUnsafeBufferPointer { leftLevels in
                levels[1].withUnsafeBufferPointer { rightLevels in
                    difference.withUnsafeBufferPointer { diff in
                        for frame in 0..<frameCount {
                            let base = frame * bins + range.lowerBound
                            var leftMean: Float = 0
                            var rightMean: Float = 0
                            vDSP_meanv(leftLevels.baseAddress! + base, 1, &leftMean, length)
                            vDSP_meanv(rightLevels.baseAddress! + base, 1, &rightMean, length)
                            active[frame] = min(leftMean, rightMean) > activeLevelDb
                            var mean: Float = 0
                            var meanSquare: Float = 0
                            vDSP_meanv(diff.baseAddress! + base, 1, &mean, length)
                            vDSP_measqv(diff.baseAddress! + base, 1, &meanSquare, length)
                            deviation[frame] = max(0, meanSquare - mean * mean).squareRoot()
                        }
                    }
                }
            }
            return (active, deviation)
        }

        let bands = Array(celtFirstIntensityBand...topBand)
        var whole: [Int: (active: [Bool], deviation: [Float])] = [:]
        var upperHalf: [Int: [Float]] = [:]
        var lowerPart: [Int: [Float]] = [:]
        for band in bands {
            let low = edges[band]
            let high = edges[band + 1]
            guard let range = interiorBins(low, high),
                  let upper = interiorBins((low + high) / 2, high),
                  let lower = interiorBins(low, low + max(600, (high - low) / 4)) else { return .none }
            whole[band] = bandStatistics(range)
            upperHalf[band] = bandStatistics(upper).deviation
            lowerPart[band] = bandStatistics(lower).deviation
        }

        // Per frame, walk down from the top band while bands stay flat. The
        // lowest flat band is the intensity band only if the transition sits
        // on the CELT edge itself: the band below must be stereo right up to
        // the edge and the band above flat right from it. Other codecs'
        // joint-stereo regions start on their own band grids (for example an
        // MP3 scale-factor band at ~16 kHz). Frames that are flat everywhere
        // (mono material) or silent at the top say nothing.
        let flatDb = opusFlatDifferenceDb
        let stereoDb = opusStereoDifferenceDb
        var counts = [Int](repeating: 0, count: topBand + 2)
        var depths: [Float] = []
        for frame in 0..<frameCount {
            guard let top = whole[topBand], top.active[frame] else { continue }
            if top.deviation[frame] >= flatDb {
                counts[topBand + 1] += 1
                continue
            }
            var band = topBand
            while band - 1 >= bands[0], let below = whole[band - 1],
                  below.active[frame], below.deviation[frame] < flatDb {
                band -= 1
            }
            guard band - 1 >= bands[0], let below = whole[band - 1], below.active[frame],
                  let belowUpper = upperHalf[band - 1], belowUpper[frame] >= stereoDb,
                  let aboveLower = lowerPart[band], aboveLower[frame] < flatDb else { continue }
            counts[band] += 1
            let flatBands = band...topBand
            depths.append(flatBands.reduce(Float(0)) { $0 + (whole[$1]?.deviation[frame] ?? 0) } / Float(flatBands.count))
        }
        var medianDepth: Double?
        if !depths.isEmpty {
            vDSP.sort(&depths, sortOrder: .ascending)
            medianDepth = Double(depths[depths.count / 2])
        }
        return OpusIntensityStereoEvidence(
            startBandCounts: counts,
            firstBand: celtFirstIntensityBand,
            medianFlatDeviationDb: medianDepth
        )
    }

    static let opusMinimumEvaluatedFrames = 200
    static let opusFlatDifferenceDb: Float = 1.0
    static let opusStereoDifferenceDb: Float = 2.5

    // MARK: - Earlier Encode Traces

    /// Finds the frame grid of a lossy encode in decoded audio.
    ///
    /// A transform codec quantises each block's coefficients, and many become
    /// exactly zero. Decoding and transforming the result again with the same
    /// filterbank at the same block positions brings those near-zero values
    /// back; at any other position they are smeared out. The transform is
    /// therefore evaluated at every possible grid offset, and an encode shows
    /// as one offset whose mean log coefficient energy is far below the rest
    /// (the "inverse decoder" analysis described for AAC by Herre and
    /// Schug, 2000). Audio that was never encoded has no such offset.
    ///
    /// The file's own codec leaves a trace too. An earlier encode with the same
    /// codec is a second, separate offset, which a re-encode that reuses the
    /// first grid does not produce, so finding none proves nothing.
    static func encodeTraceEvidence(
        channels: [[Float]],
        regionRanges: [Range<Int>],
        regionStartFrames: [Int],
        sampleRate: Int
    ) throws -> EncodeTraceEvidence {
        guard sampleRate >= 32_000, sampleRate <= 48_000, let left = channels.first,
              regionStartFrames.count == regionRanges.count else { return .none }
        // The mid channel holds the zeros of a block coded as mid and side.
        var signals = [left]
        if channels.count == 2, channels[1].count == left.count {
            signals.append(vDSP.multiply(0.5, vDSP.add(left, channels[1])))
        }
        var evidence = EncodeTraceEvidence.none
        var candidates: [(codec: SourceCodec, offset: Int, window: [Float])] = []
        for signal in signals {
            try Task.checkCancellation()
            let aac = tracePositions(
                in: signal, regionRanges: regionRanges, regionStartFrames: regionStartFrames,
                grid: 1_024, length: 3_071
            )
            let sine = aacTrace(signal, positions: aac, window: AACWindow.sine, sampleRate: sampleRate)
            evidence.aac = evidence.aac.stronger(sine)
            candidates.append((.aac, sine.offset, AACWindow.sine))
            // A third of the blocks is enough here, because a wrong offset
            // yields no coded values.
            try Task.checkCancellation()
            let few = stride(from: 0, to: aac.count, by: 3).map { aac[$0] }
            let derived = aacTrace(signal, positions: few, window: AACWindow.kaiserBesselDerived, sampleRate: sampleRate)
            candidates.append((.aac, derived.offset, AACWindow.kaiserBesselDerived))
            try Task.checkCancellation()
            let mp3 = tracePositions(
                in: signal, regionRanges: regionRanges, regionStartFrames: regionStartFrames,
                grid: 576, length: mp3TraceSpan
            )
            let trace = mp3Trace(signal, positions: mp3, sampleRate: sampleRate)
            evidence.mp3 = evidence.mp3.stronger(trace)
            candidates.append((.mp3, trace.offset, []))
        }
        for candidate in candidates {
            try Task.checkCancellation()
            let coded = codedValues(
                channels: channels, regionRanges: regionRanges, regionStartFrames: regionStartFrames,
                sampleRate: sampleRate, codec: candidate.codec, offset: candidate.offset, window: candidate.window
            )
            if let coded, coded.blockFraction > evidence.coded?.blockFraction ?? 0 { evidence.coded = coded }
        }
        return evidence
    }

    static let traceFrameCount = 48
    private static let traceFloor: Float = 1.0e-14

    /// Block positions with strong high-frequency content, spread through the
    /// audio, each a whole number of blocks from the start of the file so that
    /// offsets from different regions line up.
    private static func tracePositions(
        in signal: [Float],
        regionRanges: [Range<Int>],
        regionStartFrames: [Int],
        grid: Int,
        length: Int
    ) -> [Int] {
        var candidates: [Int] = []
        for (region, start) in zip(regionRanges, regionStartFrames) {
            let first = region.lowerBound + (grid - start % grid) % grid
            candidates += stride(from: first, through: region.upperBound - length, by: grid)
        }
        let wanted = traceFrameCount * 6
        if candidates.count > wanted {
            candidates = (0..<wanted).map { candidates[$0 * (candidates.count - 1) / (wanted - 1)] }
        }
        // Second differences favour the high band the search reads.
        let ranked = candidates.map { position -> (position: Int, level: Float) in
            var level: Float = 0
            for index in stride(from: position, to: position + 2_046, by: 1) {
                let difference = signal[index] - 2 * signal[index + 1] + signal[index + 2]
                level += difference * difference
            }
            return (position, level)
        }
        .filter { $0.level > 0 }
        .sorted { $0.level > $1.level }
        let loud = ranked.prefix(traceFrameCount * 3)
        return stride(from: 0, to: loud.count, by: 3).map { loud[$0].position }
    }

    /// Turns mean log energies (one row per block, one column per offset) into
    /// the two strongest separate offsets. Each block is compared with its own
    /// median over all offsets, and the result with the spread between offsets.
    private static func gridTrace(_ rows: [[Float]], grid: Int) -> EncodeGridTrace {
        guard rows.count >= 12 else { return .none }
        var total = [Float](repeating: 0, count: grid)
        for row in rows {
            let middle = percentileDb(row, fraction: 0.5)
            vDSP.add(total, vDSP.add(-middle, row), result: &total)
        }
        let depth = vDSP.multiply(-1 / Float(rows.count), total)
        let middle = percentileDb(depth, fraction: 0.5)
        let deviation = percentileDb(depth.map { abs($0 - middle) }, fraction: 0.5) * 1.4826 + 1.0e-9
        let scores = depth.map { Double(($0 - middle) / deviation) }

        func strongest(excluding taken: [Int]) -> (offset: Int, score: Double) {
            var best = (offset: 0, score: -Double.infinity)
            for (offset, score) in scores.enumerated() where score > best.score {
                let isSeparate = taken.allSatisfy {
                    let distance = abs(offset - $0)
                    return min(distance, grid - distance) > 2
                }
                if isSeparate { best = (offset, score) }
            }
            return best
        }
        let first = strongest(excluding: [])
        let second = strongest(excluding: [first.offset])
        let third = strongest(excluding: [first.offset, second.offset])
        return EncodeGridTrace(
            offset: first.offset, score: first.score,
            secondOffset: second.offset, secondScore: second.score, backgroundScore: third.score
        )
    }

    /// The two shapes AAC allows for a long block's window.
    private enum AACWindow {
        static let sine = (0..<2_048).map { Float(sin(Double.pi * (Double($0) + 0.5) / 2_048)) }

        static let kaiserBesselDerived: [Float] = {
            // Kaiser window with alpha 4, summed up and normalised.
            func bessel(_ x: Double) -> Double {
                var term = 1.0
                var sum = 1.0
                var index = 1.0
                while term > sum * 1.0e-12 {
                    term *= (x / 2 / index) * (x / 2 / index)
                    sum += term
                    index += 1
                }
                return sum
            }
            var sums: [Double] = []
            var total = 0.0
            for index in 0...1_024 {
                let position = Double(index) / 512 - 1
                total += bessel(4 * Double.pi * max(0, 1 - position * position).squareRoot())
                sums.append(total)
            }
            let rising = sums.dropLast().map { Float(($0 / total).squareRoot()) }
            return rising + rising.reversed()
        }()
    }

    /// AAC-LC long blocks: a 2048-sample windowed MDCT with 1024 offsets.
    private static func aacTrace(
        _ signal: [Float], positions: [Int], window: [Float], sampleRate: Int
    ) -> EncodeGridTrace {
        let half = 1_024
        guard let transform = vDSP.DCT(count: half, transformType: .IV) else { return .none }
        let low = 5_000 * 2 * half / sampleRate
        let count = 14_500 * 2 * half / sampleRate - low
        var windowed = [Float](repeating: 0, count: 2 * half)
        var folded = [Float](repeating: 0, count: half)
        var coefficients = [Float](repeating: 0, count: half)
        var energy = [Float](repeating: 0, count: count)
        var logs = [Float](repeating: 0, count: count)
        let quarter = half / 2

        let rows = positions.map { position in
            (0..<half).map { offset -> Float in
                signal.withUnsafeBufferPointer {
                    vDSP_vmul($0.baseAddress! + position + offset, 1, window, 1, &windowed, 1, vDSP_Length(2 * half))
                }
                // Time-domain aliasing folds the block onto a type IV DCT.
                windowed.withUnsafeBufferPointer { input in
                    folded.withUnsafeMutableBufferPointer { output in
                        let source = input.baseAddress!
                        let target = output.baseAddress!
                        let length = vDSP_Length(quarter)
                        vDSP_vadd(source + 3 * quarter - 1, -1, source + 3 * quarter, 1, target, 1, length)
                        vDSP_vneg(target, 1, target, 1, length)
                        vDSP_vsub(source + 2 * quarter - 1, -1, source, 1, target + quarter, 1, length)
                    }
                }
                transform.transform(folded, result: &coefficients)
                coefficients.withUnsafeBufferPointer {
                    vDSP_vsq($0.baseAddress! + low, 1, &energy, 1, vDSP_Length(count))
                }
                return meanLog(&energy, &logs)
            }
        }
        return gridTrace(rows, grid: half)
    }

    private static func meanLog(_ energy: inout [Float], _ logs: inout [Float]) -> Float {
        vDSP.add(traceFloor, energy, result: &energy)
        vForce.log10(energy, result: &logs)
        return vDSP.mean(logs)
    }

    /// Samples one MP3 block position reads for all 576 offsets.
    private static let mp3TraceSpan = 31 + (17 + 35) * 32 + 512

    /// MP3 long blocks: the 32-band polyphase filterbank, a 36-point MDCT in
    /// each band and the alias reduction between bands, with 576 offsets.
    private static func mp3Trace(_ signal: [Float], positions: [Int], sampleRate: Int) -> EncodeGridTrace {
        let bandHz = Double(sampleRate) / 64
        let firstBand = Int(5_000 / bandHz)
        let endBand = Int(15_000 / bandHz)
        // One band either side feeds the alias reduction.
        let lowBand = firstBand - 1
        let bandCount = endBand - firstBand + 2
        let rowCount = mp3TraceSpan - 511
        let columns = 18 * bandCount
        guard firstBand > 0, endBand < 32 else { return .none }

        let window = MPEGFilterbank.reversedAnalysisWindow
        let modulation = (0..<64).flatMap { index in
            (0..<bandCount).map { band -> Float in
                let phase = (2 * (band + lowBand) + 1) * (47 - index)
                return Float(cos(Double(phase) * Double.pi / 64))
            }
        }
        let mdct = (0..<18).flatMap { line in
            (0..<36).map { time -> Float in
                let phase = Double((2 * time + 19) * (2 * line + 1))
                let taper = sin(Double.pi / 36 * (Double(time) + 0.5))
                return Float(cos(Double.pi / 72 * phase) * taper)
            }
        }
        var product = [Float](repeating: 0, count: 512)
        var folded = [Float](repeating: 0, count: rowCount * 64)
        var bands = [Float](repeating: 0, count: rowCount * bandCount)
        var blocks = [Float](repeating: 0, count: 36 * columns)
        var lines = [Float](repeating: 0, count: 18 * columns)
        var upper = [Float](repeating: 0, count: columns - 1)
        var lower = [Float](repeating: 0, count: columns - 1)
        var logs = [Float](repeating: 0, count: 18 * columns)

        let rows = positions.map { position -> [Float] in
            vDSP.fill(&folded, with: 0)
            signal.withUnsafeBufferPointer { source in
                folded.withUnsafeMutableBufferPointer { target in
                    for row in 0..<rowCount {
                        vDSP_vmul(source.baseAddress! + position + row, 1, window, 1, &product, 1, 512)
                        let out = target.baseAddress! + row * 64
                        for part in 0..<8 {
                            product.withUnsafeBufferPointer {
                                vDSP_vadd($0.baseAddress! + part * 64, 1, out, 1, out, 1, 64)
                            }
                        }
                    }
                }
            }
            vDSP_mmul(folded, 1, modulation, 1, &bands, 1, vDSP_Length(rowCount), vDSP_Length(bandCount), 64)

            var means = [Float](repeating: 0, count: 576)
            for phase in 0..<32 {
                for slot in 0..<18 {
                    for time in 0..<36 {
                        let from = (phase + 32 * (slot + time)) * bandCount
                        let to = time * columns + slot * bandCount
                        for band in 0..<bandCount {
                            // Odd bands are frequency inverted.
                            let isNegated = time & 1 == 1 && (band + lowBand) & 1 == 1
                            blocks[to + band] = isNegated ? -bands[from + band] : bands[from + band]
                        }
                    }
                }
                vDSP_mmul(mdct, 1, blocks, 1, &lines, 1, 18, vDSP_Length(columns), 36)
                // The butterflies also touch the outer guard bands of
                // neighbouring slots, which are never read.
                lines.withUnsafeMutableBufferPointer { buffer in
                    let length = vDSP_Length(columns - 1)
                    for (index, coefficient) in MPEGFilterbank.aliasCoefficients.enumerated() {
                        let below = buffer.baseAddress! + (17 - index) * columns
                        let above = buffer.baseAddress! + index * columns + 1
                        var (cs, ca) = coefficient
                        var negated = -ca
                        vDSP_vsmsma(below, 1, &cs, above, 1, &ca, &upper, 1, length)
                        vDSP_vsmsma(above, 1, &cs, below, 1, &negated, &lower, 1, length)
                        vDSP_mmov(upper, below, length, 1, length, length)
                        vDSP_mmov(lower, above, length, 1, length, length)
                    }
                }
                vDSP.square(lines, result: &lines)
                vDSP.add(traceFloor, lines, result: &lines)
                vForce.log10(lines, result: &logs)
                logs.withUnsafeBufferPointer { values in
                    for slot in 0..<18 {
                        var sum: Float = 0
                        for line in 0..<18 {
                            var part: Float = 0
                            vDSP_sve(
                                values.baseAddress! + line * columns + slot * bandCount + 1, 1,
                                &part, vDSP_Length(bandCount - 2)
                            )
                            sum += part
                        }
                        means[slot * 32 + phase] = sum / Float(18 * (bandCount - 2))
                    }
                }
            }
            return means
        }
        return gridTrace(rows, grid: 576)
    }

    // MARK: - Coded values

    /// Lossy encoders store each coefficient as a whole number, raised to 4/3
    /// and multiplied by a step that a band shares and that is a power of
    /// 2^¼. On the exact grid of an encode, those numbers can be read back
    /// from the decoded audio. How much space they take says what bitrate the
    /// encode had. No other audio gives a block in which the bands fit.
    private static func codedValues(
        channels: [[Float]],
        regionRanges: [Range<Int>],
        regionStartFrames: [Int],
        sampleRate: Int,
        codec: SourceCodec,
        offset: Int,
        window: [Float]
    ) -> CodedValueEvidence? {
        let isAAC = codec == .aac
        let grid = isAAC ? 1_024 : 576
        let span = isAAC ? 2_048 : 35 * 32 + 512
        var candidates: [Int] = []
        for (region, start) in zip(regionRanges, regionStartFrames) {
            let first = region.lowerBound + (grid - start % grid) % grid + offset
            candidates += stride(from: first, through: region.upperBound - span, by: grid)
        }
        let wanted = 128
        guard candidates.count >= 32, let transform = vDSP.DCT(count: 1_024, transformType: .IV) else { return nil }
        let count = min(wanted, candidates.count)
        // A quarter of the blocks first: audio without coded values stops there.
        let order = (0..<count).map { candidates[$0 * (candidates.count - 1) / (count - 1)] }
        let firstPass = stride(from: 0, to: count, by: 4).map { order[$0] }
        let secondPass = (0..<count).filter { $0 % 4 != 0 }.map { order[$0] }

        let used = Array(channels.prefix(2))
        let bands = CodedBands.edges(isAAC: isAAC, sampleRate: sampleRate)
        var readBits: [Float] = []
        func read(_ positions: [Int]) {
            for position in positions {
                let coefficients = used.map { channel in
                    isAAC ? aacCoefficients(channel, at: position, window: window, transform: transform)
                        : mp3Coefficients(channel, at: position)
                }
                if let bits = CodedBands.bits(in: coefficients, bands: bands, isAAC: isAAC) { readBits.append(bits) }
            }
        }
        read(firstPass)
        guard !readBits.isEmpty else { return nil }
        read(secondPass)
        let blockFraction = Double(readBits.count) / Double(count)
        let kbps = Double(vDSP.mean(readBits)) * Double(sampleRate) / Double(grid) / 1_000
        return CodedValueEvidence(codec: codec, blockFraction: blockFraction, valueKbps: kbps, channels: used.count)
    }

    /// One AAC long block, scaled so that steps are whole powers of 2^¼ for
    /// samples in 16-bit units.
    private static func aacCoefficients(
        _ signal: [Float], at position: Int, window: [Float], transform: vDSP.DCT
    ) -> [Float] {
        let quarter = 512
        var windowed = [Float](repeating: 0, count: 2_048)
        signal.withUnsafeBufferPointer {
            vDSP_vmul($0.baseAddress! + position, 1, window, 1, &windowed, 1, 2_048)
        }
        let folded = (0..<1_024).map { index -> Float in
            index < quarter
                ? -windowed[3 * quarter - 1 - index] - windowed[3 * quarter + index]
                : windowed[index - quarter] - windowed[3 * quarter - 1 - index]
        }
        return vDSP.multiply(32_768 * Float(2.0 / 1_024).squareRoot(), transform.transform(folded))
    }

    /// The same for one MP3 long block.
    private static func mp3Coefficients(_ signal: [Float], at position: Int) -> [Float] {
        var bands = [Float](repeating: 0, count: 36 * 32)
        var product = [Float](repeating: 0, count: 512)
        var folded = [Float](repeating: 0, count: 36 * 64)
        for time in 0..<36 {
            signal.withUnsafeBufferPointer {
                vDSP_vmul($0.baseAddress! + position + 32 * time, 1, MPEGFilterbank.reversedAnalysisWindow, 1, &product, 1, 512)
            }
            for index in 0..<512 { folded[time * 64 + index % 64] += product[index] }
        }
        vDSP_mmul(folded, 1, CodedBands.mp3Modulation, 1, &bands, 1, 36, 32, 64)
        for time in stride(from: 1, to: 36, by: 2) {
            for band in stride(from: 1, to: 32, by: 2) { bands[time * 32 + band].negate() }
        }
        var lines = [Float](repeating: 0, count: 18 * 32)
        vDSP_mmul(CodedBands.mp3Transform, 1, bands, 1, &lines, 1, 18, 32, 36)
        for band in 0..<31 {
            for (index, coefficient) in MPEGFilterbank.aliasCoefficients.enumerated() {
                let below = lines[(17 - index) * 32 + band]
                let above = lines[index * 32 + band + 1]
                lines[(17 - index) * 32 + band] = below * coefficient.cs + above * coefficient.ca
                lines[index * 32 + band + 1] = above * coefficient.cs - below * coefficient.ca
            }
        }
        // The filterbank's own gain, which puts the steps on powers of 2^¼.
        let scale = Float(32_768 * pow(2, -22.0 / 128) / 64)
        return (0..<576).map { lines[($0 % 18) * 32 + $0 / 18] * scale }
    }

    // MARK: - Utility Functions

    private static func stabilityScore(_ values: [Double]) -> Double {
        guard values.count > 1 else { return 0.5 }
        let mean = values.reduce(0, +) / Double(values.count)
        guard mean.isFinite, mean > 0 else { return 0.0 }
        let variance = values.reduce(0) { partial, value in
            let diff = value - mean
            return partial + diff * diff
        } / Double(values.count)
        let stdDev = sqrt(variance)
        return max(0, min(1, 1.0 - (stdDev / 0.12)))
    }

    private static func normalized(value: Double, minValue: Double, maxValue: Double) -> Double {
        guard maxValue > minValue else { return 0 }
        let scaled = (value - minValue) / (maxValue - minValue)
        return max(0, min(1, scaled))
    }

    private static func movingAverage(_ input: [Float], window: Int) -> [Float] {
        guard window > 1, input.count >= window else { return input }
        var output = [Float](repeating: .nan, count: input.count)
        var runningSum: Float = 0

        for index in input.indices {
            runningSum += input[index]
            if index >= window {
                runningSum -= input[index - window]
            }
            if index >= (window - 1) {
                output[index - (window / 2)] = runningSum / Float(window)
            }
        }

        var filled = output
        if let firstValid = filled.firstIndex(where: { !$0.isNaN }) {
            for index in 0..<firstValid {
                filled[index] = filled[firstValid]
            }
        }
        if let lastValid = filled.lastIndex(where: { !$0.isNaN }) {
            for index in (lastValid + 1)..<filled.count {
                filled[index] = filled[lastValid]
            }
        }
        return filled.map { $0.isNaN ? input[0] : $0 }
    }

    private static func samplesPerWindow(_ sampleRate: Int) -> Int {
        analysisFFTLength
    }

    private static func largestPowerOfTwo(atMost value: Int) -> Int {
        var power = 1
        while power << 1 <= value {
            power <<= 1
        }
        return power
    }
}

nonisolated struct AudioSamples {
    let sampleRate: Int
    let channels: [[Float]]
    let regionRanges: [Range<Int>]
    /// Position in the file of each region's first frame.
    var regionStartFrames: [Int] = []
    let reportedBitrate: String
    let bitrateMode: String
    let codecProfile: CodecProfile
    /// Stream-level AAC object type when the file is AAC; nil otherwise.
    var aacProfile: AACProfile? = nil
    var stream: StreamProperties = .unknown
}

/// A steep drop in the loudest-window spectrum.
nonisolated struct CodecWall: Equatable, Sendable {
    let hz: Double
    let dropDb: Double
}

/// One codec's strongest grid offsets, scored in robust standard deviations
/// from the typical offset.
nonisolated struct EncodeGridTrace: Equatable, Sendable {
    let offset: Int
    let score: Double
    /// The strongest offset more than two samples away from the first.
    let secondOffset: Int
    let secondScore: Double
    /// The next strongest after those two: the level chance reaches here.
    let backgroundScore: Double

    static let none = EncodeGridTrace(offset: 0, score: 0, secondOffset: 0, secondScore: 0, backgroundScore: 0)

    func stronger(_ other: EncodeGridTrace) -> EncodeGridTrace { other.score > score ? other : self }
}

/// Frame grids of lossy encodes found in the decoded audio.
/// What an encoder's whole numbers, read back from the audio, show.
nonisolated struct CodedValueEvidence: Equatable, Sendable {
    let codec: SourceCodec
    /// Share of the blocks looked at whose bands fit.
    let blockFraction: Double
    /// The space the numbers take by their entropy, before calibration.
    let valueKbps: Double
    let channels: Int

    /// Audio without a matching encode reached 0.7% of blocks above this
    /// rate; near-silent blocks fit more often but hold almost nothing.
    var isConclusive: Bool { blockFraction >= 0.05 && valueKbps >= 30 }

    /// The bitrates whose encodes leave this much, for stereo. MP3 rates run
    /// together at the top, where variable-rate files overlap several.
    var tier: ClosedRange<Int>? {
        guard isConclusive, channels == 2 else { return nil }
        let steps: [(below: Double, tier: ClosedRange<Int>)] = codec == .aac
            ? [
                (70, 0...0), (103, 96...96), (139, 128...128), (168, 160...160), (210, 192...192),
                (275, 256...256), (.infinity, 320...320),
            ]
            : [
                (65, 0...0), (90, 96...112), (111, 128...128), (148, 160...192),
                (168, 160...256), (185, 192...256), (.infinity, 224...320),
            ]
        return steps.first { valueKbps < $0.below }.flatMap { $0.tier.lowerBound > 0 ? $0.tier : nil }
    }
}

/// Reads whole numbers back from the coefficients of one block.
nonisolated enum CodedBands {
    /// Scale-factor bands of long blocks. The first few are left out: they
    /// hold four coefficients each, which can fit a step by chance.
    static func edges(isAAC: Bool, sampleRate: Int) -> [Int] {
        if isAAC {
            return [
                20, 24, 28, 32, 36, 40, 48, 56, 64, 72, 80, 88, 96, 108, 120, 132, 144, 160, 176, 196, 216, 240, 264, 292,
                320, 352, 384, 416, 448, 480, 512, 544, 576, 608, 640, 672, 704, 736, 768, 800, 832, 864, 896, 928,
            ]
        }
        switch sampleRate {
        case 48_000:
            return [16, 20, 24, 30, 36, 42, 50, 60, 72, 88, 106, 128, 156, 190, 230, 276, 330, 384, 576]
        case 32_000:
            return [16, 20, 24, 30, 36, 44, 54, 66, 82, 102, 126, 156, 194, 240, 296, 364, 448, 550, 576]
        default:
            return [16, 20, 24, 30, 36, 44, 52, 62, 74, 90, 110, 134, 162, 196, 238, 288, 342, 418, 576]
        }
    }

    static let mp3Modulation: [Float] = (0..<64).flatMap { index in
        (0..<32).map { band -> Float in
            let phase = Double((2 * band + 1) * (47 - index))
            return Float(cos(phase * Double.pi / 64))
        }
    }

    static let mp3Transform: [Float] = (0..<18).flatMap { line in
        (0..<36).map { time -> Float in
            let taper = sin(Double.pi / 36 * (Double(time) + 0.5))
            let phase = Double((2 * time + 19) * (2 * line + 1))
            return Float(cos(Double.pi / 72 * phase) * taper)
        }
    }

    private static let steps: [Float] = (-24..<64).map { Float(pow(2, Double($0) / 4)) }
    private static let powers: [Float] = (0..<8_192).map { Float(pow(Double($0), 4.0 / 3)) }

    /// What a band holds: nothing, numbers that take `bits`, or no fit.
    private enum Reading {
        case empty
        case bits(Float)
        case unreadable
    }

    private static func read(_ values: ArraySlice<Float>, noise: Float) -> Reading {
        var peak: Float = 0
        var energy: Float = 0
        for value in values {
            peak = max(peak, abs(value))
            energy += value * value
        }
        let count = Float(values.count)
        if peak < 4 * noise, energy < 2.56 * noise * noise * count { return .empty }
        // The largest step that explains every value. Smaller ones, or none,
        // always do once they are lost in the rounding noise.
        for step in steps.reversed() where peak > step / 2 {
            if peak > powers[8_191] * step { break }
            let blur = 1.35 * noise / step
            let limit = min(0.13, (0.0016 + blur * blur).squareRoot())
            let allowed = limit * limit * count
            var error: Float = 0
            var sum: Float = 0
            var nonzero: Float = 0
            for value in values {
                let scaled = abs(value) / step
                let number = (scaled * scaled.squareRoot()).squareRoot().rounded()
                let difference = scaled - powers[min(8_191, Int(number))]
                error += difference * difference
                if error >= allowed { break }
                sum += number
                if number > 0 { nonzero += 1 }
            }
            if error < allowed, nonzero > 0 {
                // Entropy of numbers with this mean, a sign for each, and the
                // band's own step.
                let mean = sum / count
                let entropy: Float = (1 + mean) * log2(1 + mean) - mean * log2(mean)
                return .bits(count * entropy + nonzero + 3)
            }
        }
        return .unreadable
    }

    /// Bits taken by a block's numbers, or nil unless four fifths of what it
    /// holds can be read. A band may be coded as left and right or as mid and
    /// side; the cheaper reading counts.
    static func bits(in channels: [[Float]], bands: [Int], isAAC: Bool) -> Float? {
        guard let left = channels.first else { return nil }
        // Rounding to 16 bits, as it appears in the coefficients.
        let noise: Float = isAAC ? 0.29 : mp3RoundingNoise
        let sideScale: Float = isAAC ? 0.5 : Float(0.5).squareRoot()
        var pairs: [([Float], Float)] = [(left, noise)]
        if channels.count == 2 {
            let sideNoise = noise * sideScale * Float(2).squareRoot()
            pairs.append((channels[1], noise))
            pairs.append((vDSP.multiply(sideScale, vDSP.add(left, channels[1])), sideNoise))
            pairs.append((vDSP.multiply(sideScale, vDSP.subtract(left, channels[1])), sideNoise))
        }
        func total(_ first: Int, _ second: Int, _ range: Range<Int>) -> Float? {
            var sum: Float = 0
            for index in Set([first, second]) {
                switch read(pairs[index].0[range], noise: pairs[index].1) {
                case .empty: break
                case .bits(let bits): sum += bits
                case .unreadable: return nil
                }
            }
            return sum
        }
        var readable = 0
        var unreadable = 0
        var sum: Float = 0
        let ranges = zip(bands, bands.dropFirst()).map { $0..<$1 }
        let width = (bands.last ?? 0) - (bands.first ?? 0)
        for range in ranges {
            let direct = channels.count == 2 ? total(0, 1, range) : total(0, 0, range)
            let joint = channels.count == 2 ? total(2, 3, range) : nil
            switch (direct, joint) {
            case (nil, nil): unreadable += range.count
            case (0?, _): break
            default:
                readable += range.count
                sum += min(direct ?? .infinity, joint ?? .infinity)
            }
            if unreadable * 5 > width { return nil }
        }
        guard readable >= width / 6, readable > 4 * unreadable else { return nil }
        return sum * Float(readable + unreadable) / Float(readable)
    }

    private static let mp3RoundingNoise: Float = 0.068
}

nonisolated struct EncodeTraceEvidence: Equatable, Sendable {
    var aac: EncodeGridTrace
    var mp3: EncodeGridTrace
    var coded: CodedValueEvidence? = nil

    static let none = EncodeTraceEvidence(aac: .none, mp3: .none)

    /// Audio that was never encoded scored at most 7.2 in the controlled
    /// corpus, and audio from another codec at most 8.8.
    static let detectionScore = 10.0
    /// Holes left by a low-bitrate AAC encode raise its MP3 score to 11.8.
    static let mp3InAACScore = 15.0
    /// How far a second MP3 grid must stand above chance; native MP3s reach 1.9.
    static let secondGridMargin = 3.0

    /// The codec of an encode made before the one the file now uses, or nil
    /// when none was found. For a lossless file that is any lossy encode.
    func earlierCodec(in stream: StreamCodec?) -> SourceCodec? {
        let hasAAC = aac.score >= Self.detectionScore
        let hasMP3 = mp3.score >= Self.detectionScore
        switch stream {
        case .mp3:
            if hasAAC { return .aac }
            return hasMP3 && mp3.secondScore - mp3.backgroundScore >= Self.secondGridMargin ? .mp3 : nil
        case .aacLC:
            return mp3.score >= Self.mp3InAACScore ? .mp3 : nil
        case .some(let codec) where codec.isLossless:
            if let coded, coded.isConclusive { return coded.codec }
            if hasAAC, aac.score >= mp3.score { return .aac }
            return hasMP3 ? .mp3 : nil
        default:
            return nil
        }
    }
}

/// How a lossy file's stated bitrate compares with what its audio shows.
nonisolated enum BitrateComparison: String, Equatable, Sendable {
    case consistent
    /// The audio stops well short of what the stated bitrate keeps.
    case belowStated = "below_stated"
    case cannotTell = "cannot_tell"

    /// Nil when there is nothing to compare: a lossless file, or one that
    /// states no bitrate. Only a low-pass can disagree, so HE-AAC and Opus
    /// files, whose own encoder shapes the top band, are never judged.
    init?(stream: StreamProperties?, wallHz: Double?) {
        guard let stream, let codec = stream.codec, !codec.isLossless,
              let stated = stream.claimedBitrateBps.map(Double.init) ?? stream.averageBitrateBps else { return nil }
        guard let wallHz, codec == .mp3 || codec == .aacLC,
              CodecProfile.isReadableWall(wallHz, sampleRate: Int(stream.sampleRateHz ?? 0), isAAC: codec == .aacLC)
        else {
            self = .cannotTell
            return
        }
        let expectedHz: Double
        if let lowpassHz = stream.encoder?.lowpassHz {
            // The encoder wrote down its low-pass, so the bitrate need not
            // stand in for it.
            expectedHz = lowpassHz - 600
        } else {
            // One tier apart is common between encoders.
            let kbps = stated / 1_000 / (codec == .mp3 ? 1.2 : 1.4)
            let tiers = CodecProfile.cutoffTiers(on: codec == .mp3 ? .mp3Reference : .aac)
            let lowest = tiers.first { Double($0.upperKbps ?? $0.kbps) >= kbps } ?? tiers[tiers.count - 1]
            expectedHz = lowest.hz - CodecProfile.tierToleranceHz
        }
        // Many masters stop near 20 kHz whatever they were encoded with.
        self = wallHz < min(expectedHz, Self.ordinaryMasterEdgeHz) ? .belowStated : .consistent
    }

    static let ordinaryMasterEdgeHz = 19_800.0

    var label: String {
        switch self {
        case .consistent: return "Consistent"
        case .belowStated: return "Below stated bitrate"
        case .cannotTell: return "Can't tell"
        }
    }
}

/// Constants of the MPEG-1 layer III hybrid filterbank (ISO/IEC 11172-3).
nonisolated enum MPEGFilterbank {
    /// First half of the 512-tap analysis window, in units of 1/65536. The
    /// second half mirrors it, negated except at multiples of 64.
    private static let halfWindow: [Int32] = [
        0, -1, -1, -1, -1, -1, -1, -2, -2, -2, -2, -3,
        -3, -4, -4, -5, -5, -6, -7, -7, -8, -9, -10, -11,
        -13, -14, -16, -17, -19, -21, -24, -26, -29, -31, -35, -38,
        -41, -45, -49, -53, -58, -63, -68, -73, -79, -85, -91, -97,
        -104, -111, -117, -125, -132, -139, -147, -154, -161, -169, -176, -183,
        -190, -196, -202, -208, 213, 218, 222, 225, 227, 228, 228, 227,
        224, 221, 215, 208, 200, 189, 177, 163, 146, 127, 106, 83,
        57, 29, -2, -36, -72, -111, -153, -197, -244, -294, -347, -401,
        -459, -519, -581, -645, -711, -779, -848, -919, -991, -1064, -1137, -1210,
        -1283, -1356, -1428, -1498, -1567, -1634, -1698, -1759, -1817, -1870, -1919, -1962,
        -2001, -2032, -2057, -2075, -2085, -2087, -2080, -2063, 2037, 2000, 1952, 1893,
        1822, 1739, 1644, 1535, 1414, 1280, 1131, 970, 794, 605, 402, 185,
        -45, -288, -545, -814, -1095, -1388, -1692, -2006, -2330, -2663, -3004, -3351,
        -3705, -4063, -4425, -4788, -5153, -5517, -5879, -6237, -6589, -6935, -7271, -7597,
        -7910, -8209, -8491, -8755, -8998, -9219, -9416, -9585, -9727, -9838, -9916, -9959,
        -9966, -9935, -9863, -9750, -9592, -9389, -9139, -8840, -8492, -8092, -7640, -7134,
        6574, 5959, 5288, 4561, 3776, 2935, 2037, 1082, 70, -998, -2122, -3300,
        -4533, -5818, -7154, -8540, -9975, -11455, -12980, -14548, -16155, -17799, -19478, -21189,
        -22929, -24694, -26482, -28289, -30112, -31947, -33791, -35640, -37489, -39336, -41176, -43006,
        -44821, -46617, -48390, -50137, -51853, -53534, -55178, -56778, -58333, -59838, -61289, -62684,
        -64019, -65290, -66494, -67629, -68692, -69679, -70590, -71420, -72169, -72835, -73415, -73908,
        -74313, -74630, -74856, -74992, 75038,
    ]

    static let reversedAnalysisWindow: [Float] = (0..<512).map { reversed in
        let index = 511 - reversed
        if index <= 256 { return Float(halfWindow[index]) / 65_536 }
        let mirrored = Float(halfWindow[512 - index]) / 65_536
        return index % 64 == 0 ? mirrored : -mirrored
    }

    static let aliasCoefficients: [(cs: Float, ca: Float)] =
        [-0.6, -0.535, -0.33, -0.185, -0.095, -0.041, -0.0142, -0.0037].map { c in
            let scale = 1 / (1 + c * c).squareRoot()
            return (Float(scale), Float(c * scale))
        }
}

/// AAC object type as declared by the stream. HE-AAC v1 adds Spectral Band
/// Replication to an AAC-LC core running at half the output sample rate;
/// HE-AAC v2 additionally codes a mono core with Parametric Stereo.
nonisolated enum AACProfile: Equatable, Sendable {
    case lowComplexity
    case highEfficiency
    case highEfficiencyV2

    static func detect(formatID: AudioFormatID) -> AACProfile? {
        switch formatID {
        case kAudioFormatMPEG4AAC: return .lowComplexity
        case kAudioFormatMPEG4AAC_HE: return .highEfficiency
        case kAudioFormatMPEG4AAC_HE_V2: return .highEfficiencyV2
        default: return nil
        }
    }

    var displayName: String {
        switch self {
        case .lowComplexity: return "AAC-LC"
        case .highEfficiency: return "HE-AAC v1"
        case .highEfficiencyV2: return "HE-AAC v2"
        }
    }

    var usesSpectralBandReplication: Bool {
        self != .lowComplexity
    }
}

/// Signal-level evidence that the high band was synthesised by Spectral Band
/// Replication, measured from decoded PCM so it survives transcoding.
nonisolated struct SpectralBandReplicationEvidence: Equatable, Sendable {
    /// Lowest replicated frequency (the SBR start frequency), quantised to QMF bands.
    let crossoverHz: Double?
    /// Share of measurable bands above the crossover that carry the replication signature.
    let replicatedBandFraction: Double
    let replicatedBandCount: Int
    /// Share of bands below the crossover that carry it (near zero for real SBR).
    let belowCrossoverFraction: Double
    /// Mean grid-locked minus off-grid fine-structure correlation above the crossover.
    let correlationMargin: Double

    static let none = SpectralBandReplicationEvidence(
        crossoverHz: nil,
        replicatedBandFraction: 0,
        replicatedBandCount: 0,
        belowCrossoverFraction: 0,
        correlationMargin: 0
    )

    var isDetected: Bool {
        crossoverHz != nil
            && replicatedBandFraction >= 0.60
            && replicatedBandCount >= 8
            && correlationMargin >= 0.13
            && belowCrossoverFraction <= 0.35
    }

    var confidence: Double {
        guard isDetected else { return 0 }
        func unit(_ value: Double, _ low: Double, _ high: Double) -> Double {
            max(0, min(1, (value - low) / (high - low)))
        }
        let strength = 0.5 * unit(replicatedBandFraction, 0.60, 0.90)
            + 0.5 * unit(correlationMargin, 0.13, 0.35)
        return 0.55 + 0.40 * strength
    }
}

/// Per-frame CELT intensity-stereo layout. `startBandCounts[b]` counts
/// stereo frames whose intensity region starts at CELT band `b`; the last
/// slot (band 21) counts stereo frames with no intensity region at all.
nonisolated struct OpusIntensityStereoEvidence: Equatable, Sendable {
    let startBandCounts: [Int]
    let firstBand: Int
    /// Median, over intensity frames, of the inter-channel level-difference
    /// deviation inside the flat bands (dB): near zero for a shared shape.
    var medianFlatDeviationDb: Double? = nil

    static let none = OpusIntensityStereoEvidence(startBandCounts: [], firstBand: 0)

    /// Index of the "no intensity region" slot.
    var noIntensityBand: Int { max(0, startBandCounts.count - 1) }
    var evaluatedFrames: Int { startBandCounts.reduce(0, +) }
    var intensityFrames: Int { evaluatedFrames - (startBandCounts.last ?? 0) }
    var intensityFraction: Double {
        evaluatedFrames > 0 ? Double(intensityFrames) / Double(evaluatedFrames) : 0
    }

    /// Median intensity start band over frames that have one.
    var medianIntensityBand: Int? {
        guard intensityFrames > 0 else { return nil }
        var remaining = (intensityFrames - 1) / 2
        for band in firstBand..<noIntensityBand {
            remaining -= startBandCounts[band]
            if remaining < 0 { return band }
        }
        return nil
    }

    var medianIntensityStartHz: Double? {
        medianIntensityBand.map { NativeTrueBitrateAnalyzer.celtBandEdgesHz[$0] }
    }

    /// Enough stereo frames to judge the layout at all.
    var isMeasurable: Bool { evaluatedFrames >= NativeTrueBitrateAnalyzer.opusMinimumEvaluatedFrames }

    /// Share of stereo frames whose intensity region starts at or below
    /// 6.8 kHz (CELT band 16), which the reference encoder only does below
    /// ~72 kbps. Low-rate encodes also leave many frames without a usable
    /// shared top band, so this share stands in for `intensityFraction`.
    var lowIntensityFraction: Double {
        guard evaluatedFrames > 0, firstBand <= Self.lowIntensityTopBand else { return 0 }
        let low = startBandCounts[firstBand...Self.lowIntensityTopBand].reduce(0, +)
        return Double(low) / Double(evaluatedFrames)
    }

    /// Stereo frames share one shape across channels above a CELT band edge,
    /// in most frames or in a low-rate layout, and the shared bands are flat
    /// to well below what coincidentally similar channels reach.
    var isDetected: Bool {
        isMeasurable
            && (intensityFraction >= Self.detectionFraction || lowIntensityFraction >= Self.lowIntensityDetectionFraction)
            && (medianFlatDeviationDb ?? 0) <= Self.maximumFlatDeviationDb
    }

    static let detectionFraction = 0.50
    static let lowIntensityTopBand = 16
    static let lowIntensityDetectionFraction = 0.20
    static let maximumFlatDeviationDb = 0.60

    var confidence: Double {
        guard isDetected else { return 0 }
        let share = max(
            (intensityFraction - Self.detectionFraction) / 0.35,
            (lowIntensityFraction - Self.lowIntensityDetectionFraction) / 0.30
        )
        let flatness = 1 - (medianFlatDeviationDb ?? 0) / Self.maximumFlatDeviationDb
        return 0.60 + 0.35 * max(0, min(1, 0.5 * max(0, min(1, share)) + 0.5 * flatness))
    }
}

nonisolated struct CutoffEvidence: Equatable {
    let gradientHz: Double
    let energyHz: Double
    let noiseFloorHz: Double
    let fusedHz: Double
    let spreadHz: Double
    let meanDeviationHz: Double
    let agreement: Double
}

nonisolated struct LosslessBandwidthEvidence: Equatable, Sendable {
    let analysisLimitHz: Double
    let floorDb: Double
    let edgeHz: Double
    /// Median level 1000–300 Hz below the edge minus 200–1000 Hz above it;
    /// nil when the edge is within 400 Hz of the analysed band limit.
    let shelfDropDb: Double?
    let headroomDb: Double
    let edgeIsBroadband: Bool
    /// True when the level near the band limit is within 10 dB of the 1–16 kHz body.
    let reachesBandLimit: Bool
    let abruptShelfHz: Double
    let abruptShelfDropDb: Double
    let abruptShelfContrastDb: Double
    /// Steepest drop (mean 700–200 Hz below minus 200–700 Hz above a frequency)
    /// within 1.5 kHz below to 300 Hz above the edge: a codec low-pass is a
    /// wall here, a content roll-off is not.
    var edgeWallDropDb: Double = 0

    var hasAbruptCodecShelf: Bool {
        abruptShelfHz > 0
            && abruptShelfHz < NativeTrueBitrateAnalyzer.abruptShelfSearchCeilingHz
            && abruptShelfDropDb >= NativeTrueBitrateAnalyzer.abruptShelfDropDb
            && abruptShelfContrastDb >= NativeTrueBitrateAnalyzer.abruptShelfDropDb
    }

    /// Best estimate of the codec low-pass for a transcode verdict.
    var codecCutoffHz: Double {
        hasAbruptCodecShelf ? abruptShelfHz : edgeHz
    }
}

/// Short-time bandwidth of the loud frames, measured against the long-term edge.
nonisolated struct TransientBandwidthEvidence: Equatable, Sendable {
    /// Frames whose 3–9 kHz level is within 30 dB of the loud (90th-percentile) frames.
    let activeFrameCount: Int
    /// Share of active frames whose own band edge lies more than 500 Hz above the long-term edge.
    let exceedingFraction: Double
    /// 99th-percentile per-frame band edge over active frames.
    let upperFrameEdgeHz: Double

    static let none = TransientBandwidthEvidence(activeFrameCount: 0, exceedingFraction: 0, upperFrameEdgeHz: 0)

    /// Loud frames repeatedly carry content past the long-term edge and reach
    /// beyond the coded bandwidth of mainstream lossy encoders, so the edge is
    /// a programme roll-off rather than a codec ceiling.
    var showsProgrammeBandwidth: Bool {
        activeFrameCount >= NativeTrueBitrateAnalyzer.transientMinimumActiveFrames
            && exceedingFraction >= NativeTrueBitrateAnalyzer.transientMinimumExceedingFraction
            && upperFrameEdgeHz >= NativeTrueBitrateAnalyzer.authenticBandEdgeHz
    }
}

nonisolated enum LosslessBandwidthAssessment: Equatable, Sendable {
    case authentic
    /// The band edge has the shape of a codec low-pass and nothing else points
    /// to a codec. Some genuine recordings end the same way.
    case bandLimited
    /// A codec's own trace was found: its block grid or coded values, spectral
    /// band replication, or the Opus stereo layout.
    case transcoded
    case undecidable(reason: String)
}

nonisolated struct TemporalCutoffEvidence: Equatable, Sendable {
    let sampleCount: Int
    let lowerPercentileHz: Double
    let medianHz: Double
    let upperPercentileHz: Double
    let percentileSpreadHz: Double
    let shelfPersistence: Double
}

nonisolated struct FileMetadata: Sendable {
    let reportedBitrate: String
    let bitrateMode: String
    let codecName: String
    let containerName: String
    /// Typed properties the file declares; the strings above are display text.
    var stream: StreamProperties = .unknown

    var displayFormat: String {
        codecName == containerName ? codecName : "\(containerName) · \(codecName)"
    }
}

// MARK: - Music tags

/// The descriptive tags a file carries, as text ready to show. A tag the file
/// lacks is nil.
nonisolated struct MusicTags: Equatable, Sendable {
    var title: String?
    var artist: String?
    var album: String?
    var albumArtist: String?
    var track: String?
    var disc: String?
    var year: String?
    var hasArtwork = false

    /// One tag as stored: a namespaced key such as "id3/TIT2", and its text.
    typealias Item = (key: String, text: String)

    /// Keys for each tag, best first, across Vorbis comments, ID3, iTunes and
    /// the text chunks of WAV and AIFF, then the system's own idea of it.
    private static let titleKeys = ["vorb/title", "id3/tit2", "id3/tt2", "itsk/\u{A9}nam", "caaf/info-title", "common/title"]
    private static let artistKeys = [
        "vorb/artist", "id3/tpe1", "id3/tp1", "itsk/\u{A9}art", "caaf/info-artist", "common/artist",
    ]
    private static let albumKeys = [
        "vorb/album", "id3/talb", "id3/tal", "itsk/\u{A9}alb", "caaf/info-album", "common/albumname",
    ]
    private static let albumArtistKeys = [
        "vorb/albumartist", "vorb/album artist", "vorb/album_artist", "id3/tpe2", "id3/tp2", "itsk/aart",
    ]
    private static let trackKeys = ["vorb/tracknumber", "id3/trck", "id3/trk", "itsk/trkn", "caaf/info-track number"]
    private static let trackTotalKeys = ["vorb/tracktotal", "vorb/totaltracks"]
    private static let discKeys = ["vorb/discnumber", "id3/tpos", "id3/tpa", "itsk/disk"]
    private static let discTotalKeys = ["vorb/disctotal", "vorb/totaldiscs"]
    private static let yearKeys = [
        "vorb/date", "vorb/year", "id3/tdrc", "id3/tyer", "id3/tye", "id3/tdrl", "itsk/\u{A9}day",
        "caaf/info-year", "caaf/info-recorded date",
    ]

    init() {}

    init(items: [Item], hasArtwork: Bool = false) {
        var textsByKey: [String: [String]] = [:]
        for item in items {
            guard let text = Self.cleaned(item.text) else { continue }
            textsByKey[item.key.lowercased(), default: []].append(text)
        }
        func texts(_ keys: [String]) -> [String] { keys.lazy.compactMap { textsByKey[$0.lowercased()] }.first ?? [] }
        func first(_ keys: [String]) -> String? { texts(keys).first }
        // Vorbis comments repeat a key for each artist.
        func all(_ keys: [String]) -> String? {
            var seen = Set<String>()
            let names = texts(keys).filter { seen.insert($0).inserted }
            return Self.cleaned(names.joined(separator: ", "))
        }
        title = first(Self.titleKeys)
        artist = all(Self.artistKeys)
        album = first(Self.albumKeys)
        albumArtist = all(Self.albumArtistKeys)
        track = Self.position(first(Self.trackKeys), total: first(Self.trackTotalKeys))
        disc = Self.position(first(Self.discKeys), total: first(Self.discTotalKeys))
        year = first(Self.yearKeys).map(Self.year)
        self.hasArtwork = hasArtwork
    }

    var isEmpty: Bool { self == MusicTags() }

    /// Everything a search looks through, one tag to a line.
    var searchText: String { [title, artist, albumArtist, album].compactMap { $0 }.joined(separator: "\n") }

    /// On one line, without padding, and short enough to lay out. Tags are not
    /// trusted; a broken one can hold anything.
    static func cleaned(_ text: String) -> String? {
        // Counted in scalars, as one character can hold any number of accents.
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars.prefix(1_000) {
            let isBreak = scalar.properties.generalCategory == .control || CharacterSet.newlines.contains(scalar)
            scalars.append(isBreak ? " " : scalar)
        }
        let line = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        return line.isEmpty ? nil : line
    }

    /// "3/12" or "03" as "3 of 12" or "3". Anything else, such as the "A1" of
    /// a record side, stays as written.
    static func position(_ text: String?, total: String? = nil) -> String? {
        guard let text else { return nil }
        let parts = text.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count <= 2, let number = Int(parts[0]) else { return text }
        guard number > 0 else { return nil }
        let count = (parts.count == 2 ? Int(parts[1]) : nil) ?? total.flatMap { Int($0) } ?? 0
        return count > 0 ? "\(number) of \(count)" : "\(number)"
    }

    /// The year of a full date, written "1999-06-12" or "19990612", or the text as written.
    static func year(_ text: String) -> String {
        let digits = text.prefix { $0.isASCII && $0.isNumber }
        let isCompactDate = digits.count == 8 && (1...12).contains(Int(digits.dropFirst(4).prefix(2)) ?? 0)
            && (1...31).contains(Int(digits.suffix(2)) ?? 0)
        return digits.count == 4 || isCompactDate ? String(digits.prefix(4)) : text
    }
}

/// Reads tags and artwork without changing the file.
nonisolated enum TagReader {
    private static let pictureType = AVMetadataExtraAttributeKey(rawValue: "pictureType")

    private struct Contents: Sendable {
        var items: [MusicTags.Item] = []
        var hasArtwork = false
    }

    /// Reads every tag but the artwork, of which it says only whether there is any.
    static func read(_ file: URL, container: AudioFileTypeID? = nil) async -> MusicTags {
        let flac = container == kAudioFileFLACType ? flacContents(of: file, wantsPicture: false) : nil
        if let flac, !flac.hasID3 { return MusicTags(items: flac.items, hasArtwork: flac.hasPicture) }

        // The system takes minutes over a file with a great many tags, and
        // cannot be interrupted.
        var contents = await limited(to: .seconds(5)) { await systemContents(of: file, container: container) }
            ?? Contents()
        if let flac {
            contents.items += flac.items
            contents.hasArtwork = contents.hasArtwork || flac.hasPicture
        }
        if [kAudioFileWAVEType, kAudioFileRF64Type, kAudioFileBW64Type].contains(container) {
            // The system drops some of these and misreads accents in others.
            let info = waveInfo(of: file)
            let known = Set(info.map(\.key))
            contents.items = info + contents.items.filter { !known.contains($0.key) }
        }
        return MusicTags(items: contents.items, hasArtwork: contents.hasArtwork)
    }

    /// The result of `operation`, or nil once the time is up or the caller is
    /// cancelled. The operation may still be running then; nothing waits for it.
    static func limited<Value: Sendable>(
        to duration: Duration, _ operation: @escaping @Sendable () async -> Value
    ) async -> Value? {
        let (results, continuation) = AsyncStream.makeStream(of: Value.self)
        let work = Task.detached {
            continuation.yield(await operation())
            continuation.finish()
        }
        let timer = Task.detached {
            try? await Task.sleep(for: duration)
            continuation.finish()
        }
        defer {
            work.cancel()
            timer.cancel()
        }
        return await results.first { _ in true }
    }

    private static func systemContents(of file: URL, container: AudioFileTypeID?) async -> Contents {
        var contents = Contents()
        for item in await metadata(of: file, container: container) {
            guard !Task.isCancelled else { break }
            if item.commonKey == .commonKeyArtwork {
                contents.hasArtwork = true
                continue
            }
            // The copyright sign that begins iTunes keys is escaped as Latin-1.
            guard let key = item.identifier?.rawValue
                .replacingOccurrences(of: "%A9", with: "\u{A9}").removingPercentEncoding,
                  let text = await text(of: item, key: key)
            else { continue }
            contents.items.append((key, text))
            if let common = item.commonKey, !key.hasPrefix("caaf/") {
                contents.items.append(("common/\(common.rawValue)", text))
            }
        }
        return contents
    }

    /// The front cover, or the first picture, no larger than it will be shown.
    /// Always runs off the main actor: a large cover takes a while to decode.
    @concurrent
    static func artwork(of file: URL, container: AudioFileTypeID? = nil, maxPixels: Int) async -> CGImage? {
        var data = container == kAudioFileFLACType ? flacContents(of: file, wantsPicture: true)?.picture : nil
        if data == nil {
            for item in await metadata(of: file, container: container) where item.commonKey == .commonKeyArtwork {
                let isFront = (try? await item.load(.extraAttributes))?[pictureType] as? String == "Cover (front)"
                guard data == nil || isFront, let picture = try? await item.load(.dataValue) else { continue }
                data = picture
                if isFront { break }
            }
        }
        guard !Task.isCancelled, let data, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ] as CFDictionary)
    }

    /// The system goes by the file extension and refuses one that is wrong or
    /// unusual, so the second attempt names the type found inside the file.
    private static func metadata(of file: URL, container: AudioFileTypeID?) async -> [AVMetadataItem] {
        if let items = try? await AVURLAsset(url: file).load(.metadata) { return items }
        let mimeType: String
        switch container {
        case kAudioFileM4AType, kAudioFileMPEG4Type, kAudioFileM4BType: mimeType = "audio/mp4"
        case kAudioFileMP3Type: mimeType = "audio/mpeg"
        case kAudioFileFLACType: mimeType = "audio/flac"
        case kAudioFileWAVEType: mimeType = "audio/wav"
        case kAudioFileAIFFType, kAudioFileAIFCType: mimeType = "audio/aiff"
        default: return []
        }
        let asset = AVURLAsset(url: file, options: [AVURLAssetOverrideMIMETypeKey: mimeType])
        return (try? await asset.load(.metadata)) ?? []
    }

    private static func text(of item: AVMetadataItem, key: String) async -> String? {
        if key == "itsk/trkn" || key == "itsk/disk" {
            return (try? await item.load(.dataValue)).flatMap(numberPair)
        }
        guard let text = try? await item.load(.stringValue) else { return nil }
        return key.hasPrefix("caaf/") ? repaired(text) : text
    }

    /// iTunes stores a position and its total as big-endian 16-bit numbers
    /// after two unused bytes.
    static func numberPair(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        guard bytes.count >= 6 else { return nil }
        return "\(Int(bytes[2]) << 8 | Int(bytes[3]))/\(Int(bytes[4]) << 8 | Int(bytes[5]))"
    }

    /// Undoes UTF-8 that was read as Latin-1, as the system does with the text
    /// chunks of AIFF files.
    static func repaired(_ text: String) -> String {
        text.data(using: .isoLatin1).flatMap { String(data: $0, encoding: .utf8) } ?? text
    }

    // MARK: Formats the system reads only in part

    /// The INFO chunks of a WAV file, under the keys the system uses for them.
    static func waveInfo(of file: URL) -> [MusicTags.Item] {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        guard let header = read(12, from: handle), header.count == 12 else { return [] }
        let form = String(decoding: header.prefix(4), as: UTF8.self)
        guard ["RIFF", "RF64", "BW64"].contains(form), header.suffix(4) == Data("WAVE".utf8) else { return [] }
        var items: [MusicTags.Item] = []
        var longDataSize: UInt64?
        // Far more chunks than a real file has, in case one is broken.
        for _ in 0..<1_000 {
            guard let chunk = read(8, from: handle), chunk.count == 8, let start = try? handle.offset() else { break }
            let id = String(decoding: chunk.prefix(4), as: UTF8.self)
            var size = littleEndian(chunk.suffix(4))
            if id == "LIST", size <= 1 << 20, let body = read(Int(size), from: handle) {
                if body.prefix(4) == Data("INFO".utf8) { items += waveInfo(in: body.dropFirst(4)) }
            } else if id == "ds64", let body = read(16, from: handle), body.count == 16 {
                longDataSize = littleEndian(body.suffix(8))
            } else if id == "data", size == UInt64(UInt32.max), let longDataSize {
                // 64-bit files keep the size of their audio in the chunk above.
                size = longDataSize
            }
            guard size < 1 << 62, (try? handle.seek(toOffset: start + size + size % 2)) != nil else { break }
        }
        var known = Set<String>()
        return items.filter { known.insert($0.key).inserted }
    }

    static func waveInfo(in list: Data) -> [MusicTags.Item] {
        let keys = [
            "INAM": "title", "IART": "artist", "IPRD": "album", "ICRD": "recorded date",
            "IPRT": "track number", "ITRK": "track number",
        ]
        var items: [MusicTags.Item] = []
        var rest = list
        while rest.count >= 8 {
            let id = String(decoding: rest.prefix(4), as: UTF8.self)
            let size = Int(littleEndian(rest.dropFirst(4).prefix(4)))
            // Text ends at the first zero; anything after it is left over.
            let value = rest.dropFirst(8).prefix(size).prefix { $0 != 0 }
            if !value.isEmpty, let key = keys[id],
               let text = String(data: value, encoding: .utf8) ?? String(data: value, encoding: .windowsCP1252) {
                items.append(("caaf/info-\(key)", text))
            }
            rest = rest.dropFirst(8 + size)
            // Some writers leave out the zero that should follow an odd size.
            if size % 2 == 1, rest.first == 0 { rest = rest.dropFirst() }
        }
        return items
    }

    struct FLACContents {
        /// Whether an ID3 tag, which does not belong there, precedes the audio.
        var hasID3 = false
        var items: [MusicTags.Item] = []
        var hasPicture = false
        /// The front cover, or the first picture.
        var picture: Data?
    }

    /// The comments and picture of a FLAC file, or nil if it is not one. The
    /// system does not report the pictures, nor the comments behind an ID3 tag.
    static func flacContents(of file: URL, wantsPicture: Bool) -> FLACContents? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard var start = read(10, from: handle), start.count == 10 else { return nil }
        var contents = FLACContents()
        if start.prefix(3) == Data("ID3".utf8) {
            contents.hasID3 = true
            let size = start.suffix(4).reduce(0) { $0 << 7 | UInt64($1 & 0x7F) }
            guard (try? handle.seek(toOffset: 10 + size)) != nil, let next = read(4, from: handle) else { return nil }
            start = next
        } else {
            try? handle.seek(toOffset: 4)
        }
        guard start.prefix(4) == Data("fLaC".utf8) else { return nil }

        for _ in 0..<1_000 {
            guard let header = read(4, from: handle), header.count == 4, let start = try? handle.offset() else { break }
            let size = Int(bigEndian(header) & 0xFF_FFFF)
            switch header[header.startIndex] & 0x7F {
            case 4 where contents.items.isEmpty:
                contents.items = read(size, from: handle).map(vorbisComments) ?? []
                // A few files keep the cover here, where the system does find it.
                if contents.items.contains(where: { $0.key.lowercased() == "vorb/metadata_block_picture" }) {
                    contents.hasPicture = true
                }
            case 6:
                contents.hasPicture = true
                if wantsPicture, let picture = read(size, from: handle).flatMap(picture) {
                    if picture.isFrontCover {
                        contents.picture = picture.data
                        return contents
                    }
                    contents.picture = contents.picture ?? picture.data
                }
            default: break
            }
            guard header[header.startIndex] & 0x80 == 0, (try? handle.seek(toOffset: start + UInt64(size))) != nil
            else { break }
        }
        return contents
    }

    /// The writer's name, a count, then "KEY=value" texts, each after its size.
    static func vorbisComments(in block: Data) -> [MusicTags.Item] {
        var rest = block
        func number() -> Int? {
            guard rest.count >= 4 else { return nil }
            defer { rest = rest.dropFirst(4) }
            return Int(littleEndian(rest.prefix(4)))
        }
        guard let vendor = number(), rest.count >= vendor else { return [] }
        rest = rest.dropFirst(vendor)
        guard let count = number() else { return [] }
        var items: [MusicTags.Item] = []
        // Far more than a real file has.
        for _ in 0..<min(count, 1_000) {
            guard let size = number(), rest.count >= size else { break }
            let comment = rest.prefix(size)
            rest = rest.dropFirst(size)
            guard let equals = comment.firstIndex(of: UInt8(ascii: "=")) else { continue }
            items.append((
                "vorb/" + String(decoding: comment[..<equals], as: UTF8.self),
                String(decoding: comment[(equals + 1)...], as: UTF8.self)
            ))
        }
        return items
    }

    /// Type, MIME type, description, four numbers about the image, then the image.
    static func picture(in block: Data) -> (isFrontCover: Bool, data: Data)? {
        var rest = block
        func number() -> Int? {
            guard rest.count >= 4 else { return nil }
            defer { rest = rest.dropFirst(4) }
            return Int(bigEndian(rest.prefix(4)))
        }
        func field() -> Data? {
            guard let size = number(), rest.count >= size else { return nil }
            defer { rest = rest.dropFirst(size) }
            return rest.prefix(size)
        }
        guard let kind = number(), field() != nil, field() != nil, rest.count >= 16 else { return nil }
        rest = rest.dropFirst(16)
        guard let image = field(), !image.isEmpty else { return nil }
        return (kind == 3, Data(image))
    }

    private static func read(_ count: Int, from handle: FileHandle) -> Data? {
        count == 0 ? Data() : try? handle.read(upToCount: count)
    }

    private static func bigEndian(_ bytes: Data) -> UInt32 { bytes.reduce(0) { $0 << 8 | UInt32($1) } }
    private static func littleEndian(_ bytes: Data) -> UInt64 { bytes.reversed().reduce(0) { $0 << 8 | UInt64($1) } }
}

// MARK: - Explicit stream properties

/// The stream's encoding as Core Audio declares it, from the richest format
/// layer rather than the file extension. Distinct from `CodecProfile`, which
/// routes analysis, and from `FileMetadata.codecName`, which is display text.
nonisolated enum StreamCodec: Equatable, Sendable {
    case linearPCM
    case appleLossless
    case flac
    case mp3
    case aacLC
    case heAACv1
    case heAACv2
    case opus
    /// Any other format ID (ADPCM, µ-law, AC-3, …).
    case other(formatID: UInt32)

    init(formatID: AudioFormatID) {
        switch formatID {
        case kAudioFormatLinearPCM: self = .linearPCM
        case kAudioFormatAppleLossless: self = .appleLossless
        case kAudioFormatFLAC: self = .flac
        case kAudioFormatMPEGLayer3: self = .mp3
        case kAudioFormatMPEG4AAC: self = .aacLC
        case kAudioFormatMPEG4AAC_HE: self = .heAACv1
        case kAudioFormatMPEG4AAC_HE_V2: self = .heAACv2
        case kAudioFormatOpus: self = .opus
        default: self = .other(formatID: formatID)
        }
    }

    var isLossless: Bool {
        switch self {
        case .linearPCM, .appleLossless, .flac: return true
        default: return false
        }
    }

    var isAAC: Bool { self == .aacLC || self == .heAACv1 || self == .heAACv2 }

    /// Stable machine key for CSV export.
    var key: String {
        switch self {
        case .linearPCM: return "pcm"
        case .appleLossless: return "alac"
        case .flac: return "flac"
        case .mp3: return "mp3"
        case .aacLC: return "aac_lc"
        case .heAACv1: return "he_aac_v1"
        case .heAACv2: return "he_aac_v2"
        case .opus: return "opus"
        case .other(let formatID): return "other:" + StreamProperties.fourCharacterCode(formatID)
        }
    }
}

/// Bits per sample the stream declares. Only lossless formats declare one;
/// a lossy decode has no source depth. 16-bit audio padded into a 24-bit
/// container still declares 24.
nonisolated struct DeclaredBitDepth: Equatable, Sendable {
    let bits: Int
    let isFloat: Bool

    var key: String { isFloat ? "\(bits)f" : "\(bits)" }
}

/// Where a claimed bitrate was read from.
nonisolated enum ClaimedBitrateSource: String, Equatable, Sendable {
    /// The average bitrate in an MPEG-4 decoder configuration (AAC in MP4).
    case mpeg4DecoderConfig = "mpeg4_decoder_config"
    /// The frame bitrate of a stream that an `Info` header marks as constant.
    case mpegInfoTaggedStream = "mpeg_info_stream"
    /// The first frame's bitrate in an MPEG stream with no Xing, Info or VBRI
    /// header; nothing says the rest of the stream matches it.
    case mpegFirstFrame = "mpeg_first_frame"
}

/// How the stream spends its bits, as far as its headers say.
nonisolated enum RateControl: String, Equatable, Sendable {
    /// Uncompressed PCM.
    case pcm
    /// Lossless compression (ALAC, FLAC).
    case lossless
    /// An MPEG stream marked constant by its `Info` header.
    case constant
    /// An AAC stream that states an average bitrate: constant and
    /// average-bitrate encodes cannot be told apart from the header.
    case constantOrAverage = "constant_or_average"
    /// An MPEG stream with a Xing or VBRI header, or AAC stating no average.
    case variable
    case unknown
}

/// The encoder extension of a Xing or Info header frame. It describes the last
/// encode only: an earlier, lower-bitrate encode leaves no mark in it.
nonisolated struct MPEGEncoderTag: Equatable, Sendable {
    /// The nine-character encoder text, such as "LAME3.99r".
    let name: String
    /// The low-pass the encoder says it applied; nil when it states none.
    let lowpassHz: Double?
}

/// What the file declares about itself, read from Core Audio properties
/// without decoding. A value that cannot be read is nil; nothing is guessed
/// from the decoded audio.
nonisolated struct StreamProperties: Equatable, Sendable {
    /// Container type (`WAVE`, `AIFF`, `m4af`, `caff`, `flac`, `MPG3`, `adts`, `Oggf`).
    var containerTypeID: UInt32? = nil
    var codec: StreamCodec? = nil
    /// Decoded output rate. HE-AAC reports its output rate, not its core's.
    var sampleRateHz: Double? = nil
    var channelCount: Int? = nil
    /// Channel layout tag, when the file declares a specific layout.
    var channelLayoutTag: UInt32? = nil
    var bitDepth: DeclaredBitDepth? = nil
    /// Decodable frames (the packet table's valid frames where one exists).
    var declaredFrames: Int64? = nil
    /// Bytes of encoded audio, excluding headers and tags.
    var audioDataByteCount: Int64? = nil
    /// The bitrate Core Audio reports: an average over the audio data, which
    /// for PCM is the PCM data rate. The legacy "reported bitrate" text.
    var systemBitrateBps: Int? = nil
    /// The bitrate the stream's own headers state.
    var claimedBitrateBps: Int? = nil
    var claimedBitrateSource: ClaimedBitrateSource? = nil
    var rateControl: RateControl = .unknown
    /// What an MP3's header frame says about the encoder that wrote it.
    var encoder: MPEGEncoderTag? = nil

    static let unknown = StreamProperties()

    var durationSeconds: Double? {
        guard let declaredFrames, declaredFrames > 0, let sampleRateHz, sampleRateHz > 0 else { return nil }
        return Double(declaredFrames) / sampleRateHz
    }

    /// Encoded audio bits over the declared duration.
    var averageBitrateBps: Double? {
        guard let audioDataByteCount, audioDataByteCount > 0, let durationSeconds else { return nil }
        return Double(audioDataByteCount) * 8 / durationSeconds
    }

    /// Uncompressed rate of the declared PCM format: lossless streams only.
    var pcmDataRateBps: Double? {
        guard codec?.isLossless == true, let bitDepth, let sampleRateHz, let channelCount, channelCount > 0 else {
            return nil
        }
        return sampleRateHz * Double(channelCount) * Double(bitDepth.bits)
    }

    var containerKey: String { containerTypeID.map(Self.fourCharacterCode) ?? "" }

    static func fourCharacterCode(_ value: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((value >> UInt32($0)) & 0xFF) }
        return bytes.allSatisfy { (0x20...0x7E).contains($0) }
            ? String(decoding: bytes, as: UTF8.self)
            : String(format: "0x%08x", value)
    }
}

// MARK: - Source hypothesis

/// The codec an estimated source is attributed to.
nonisolated enum SourceCodec: String, Equatable, Sendable {
    /// Bandwidth alone cannot name the earlier codec.
    case unknown
    case mp3
    case aac
    case opus
    /// Spectral Band Replication found; the version is not declared.
    case heAAC = "he_aac"
    case heAACv1 = "he_aac_v1"
    case heAACv2 = "he_aac_v2"
}

/// How the source codec is known.
nonisolated enum SourceCodecBasis: String, Equatable, Sendable {
    /// It is the stream's own codec.
    case stream
    /// A codec signature was found in the decoded audio.
    case signal
    /// No codec evidence: the tier comes from bandwidth only.
    case none
}

/// Cutoff ladders that map a detected bandwidth to a bitrate tier.
nonisolated enum CutoffLadder: String, Equatable, Sendable {
    /// The MP3 reference ladder, also used when the earlier codec is unknown.
    case mp3Reference = "mp3_reference"
    case aac
}

/// The measurement a bitrate tier was read from.
nonisolated enum SourceTierBasis: Equatable, Sendable {
    case cutoff(ladder: CutoffLadder)
    case sbrCrossover
    case opusIntensityStereo
    /// The encoder's own whole numbers, read back from the audio.
    case codedValues

    var key: String {
        switch self {
        case .cutoff(let ladder): return "cutoff_\(ladder.rawValue)"
        case .sbrCrossover: return "sbr_crossover"
        case .opusIntensityStereo: return "opus_intensity_stereo"
        case .codedValues: return "coded_values"
        }
    }
}

/// A lossy source estimate: bitrate tier, codec hypothesis, and what each
/// rests on, kept apart from the detected bandwidth itself.
nonisolated struct LossySource: Equatable, Sendable {
    let kbps: Int
    let codec: SourceCodec
    let codecBasis: SourceCodecBasis
    let tierBasis: SourceTierBasis
    /// The frequency the tier was read from: the cutoff, SBR crossover, or
    /// median Opus intensity start.
    let evidenceHz: Double?
    /// Upper end of the tier when encoders use one low-pass for several
    /// bitrates, so the evidence cannot separate them; nil for a single tier.
    var upperKbps: Int? = nil

    func with(tier: ClosedRange<Int>) -> LossySource {
        LossySource(
            kbps: tier.lowerBound, codec: codec, codecBasis: codecBasis, tierBasis: tierBasis,
            evidenceHz: evidenceHz, upperKbps: tier.count == 1 ? nil : tier.upperBound
        )
    }

    /// Every bitrate the evidence is consistent with.
    var kbpsRange: ClosedRange<Int> { kbps...max(kbps, upperKbps ?? kbps) }

    /// Codec suffix of the display label. A codec is named only when the
    /// stream does not already say it: HE-AAC always, Opus when inferred.
    var labelSuffix: String {
        switch codec {
        case .heAAC: return " HE-AAC"
        case .heAACv1: return " HE-AAC v1"
        case .heAACv2: return " HE-AAC v2"
        case .opus: return codecBasis == .signal ? " Opus" : ""
        case .mp3: return codecBasis == .signal ? " MP3" : ""
        case .aac: return codecBasis == .signal ? " AAC" : ""
        case .unknown: return ""
        }
    }

    var label: String {
        let range = kbpsRange
        let rate = range.count == 1 ? "\(kbps)" : "\(range.lowerBound)–\(range.upperBound)"
        return "\(rate) kbps\(labelSuffix)"
    }
}

/// The estimated source of the decoded audio.
nonisolated enum SourceEstimate: Equatable, Sendable {
    /// No lossy source is evident.
    case lossless
    /// No estimate could be made.
    case unknown
    /// A lossy encode was found, but nothing shows its bitrate.
    case codecOnly(SourceCodec)
    case lossy(LossySource)

    /// The label shown and exported for the estimate.
    var label: String {
        switch self {
        case .lossless: return "lossless"
        case .unknown: return "unknown"
        case .codecOnly(let codec): return codec == .aac ? "AAC" : "MP3"
        case .lossy(let source): return source.label
        }
    }

    var lossySource: LossySource? {
        if case .lossy(let source) = self { return source }
        return nil
    }

    var key: String {
        switch self {
        case .lossless: return "lossless"
        case .unknown: return "unknown"
        case .codecOnly: return "codec_only"
        case .lossy: return "lossy"
        }
    }
}

/// A source estimate with its classification score.
nonisolated struct SourceClassification: Equatable, Sendable {
    let source: SourceEstimate
    let score: Double

    var label: String { source.label }

    /// Combines a tier read from the low-pass with the numbers the latest
    /// encode left. Those say what that encode kept, so they stand where the
    /// low-pass gives no tier, and overrule one well above them. A lower
    /// tier usually stays, as it can come from an encode before the latest.
    func limited(
        by coded: CodedValueEvidence?, stream: StreamProperties
    ) -> SourceClassification {
        let isMono = stream.channelCount == 1
        // Encoders set their low-pass by the bitrate per channel, so a mono
        // file reaches a given one at half the stereo bitrate.
        if isMono, let lossy = source.lossySource, case .cutoff = lossy.tierBasis,
           lossy.codec == .mp3 || lossy.codec == .aac {
            let range = lossy.kbpsRange
            let upper = range.upperBound / 2
            let lower = lossy.codec == .mp3 && range.lowerBound >= 320 ? 128 : range.lowerBound / 2
            return SourceClassification(source: .lossy(lossy.with(tier: lower...upper)), score: score)
        }
        // In a lossy file the numbers are that file's own encode, which only
        // repeats its bitrate and says nothing about an earlier one.
        guard stream.codec?.isLossless == true, let coded, let tier = coded.tier else { return self }
        if let lossy = source.lossySource, Double(lossy.kbps) <= 1.35 * Double(tier.upperBound) {
            // Quiet recordings often end this low by themselves, or because
            // the encoder dropped what nobody would hear. With numbers that
            // took more bits than the tier has, neither reading is safe.
            if case .cutoff = lossy.tierBasis, let hz = lossy.evidenceHz, hz < 15_500,
               coded.valueKbps > 1.1 * Double(lossy.kbpsRange.upperBound) {
                return SourceClassification(source: .codecOnly(coded.codec), score: 0)
            }
            return self
        }
        let read = LossySource(
            kbps: tier.lowerBound,
            codec: coded.codec,
            codecBasis: .signal,
            tierBasis: .codedValues,
            evidenceHz: nil,
            upperKbps: tier.count == 1 ? nil : tier.upperBound
        )
        return SourceClassification(source: .lossy(read), score: 0.9)
    }
}

/// Frequencies measured from the decoded audio, apart from any source
/// estimate drawn from them.
nonisolated struct DetectedBandwidth: Equatable, Sendable {
    /// Median-fused cutoff, the value shown in the Cutoff column.
    let fusedCutoffHz: Double
    let nyquistHz: Double
    /// Floor-relative band edge, for lossless containers.
    let losslessEdgeHz: Double?
    /// Codec low-pass estimate for lossless containers: the abrupt-shelf
    /// frequency when that test fired, otherwise the band edge.
    let codecLowpassHz: Double?
    /// SBR crossover, when replication was detected.
    let sbrCrossoverHz: Double?
    /// Median Opus intensity start, when the intensity layout was detected
    /// or decided the tier.
    let opusIntensityStartHz: Double?
    /// 99th-percentile edge of loud frames, when it was measured.
    let transientUpperEdgeHz: Double?
}

/// CSV columns for the explicit stream and source model, appended to every
/// export after the existing columns.
nonisolated enum ExplicitResultCSV {
    static let header = [
        "container_format",
        "stream_codec",
        "sample_rate_hz",
        "channels",
        "bit_depth",
        "duration_seconds",
        "claimed_kbps",
        "claimed_kbps_source",
        "average_kbps",
        "pcm_kbps",
        "rate_control",
        "source_kind",
        "source_kbps",
        "source_codec",
        "source_codec_basis",
        "source_tier_basis",
        "source_evidence_khz",
        "source_upper_kbps",
        "encoder",
        "encoder_lowpass_khz",
    ] + ["aac", "mp3"].flatMap { codec in
        ["offset", "score", "second_offset", "second_score", "background_score"].map { "\(codec)_grid_\($0)" }
    } + ["earlier_codec", "bitrate_comparison", "codec_wall_khz", "codec_wall_drop_db"]
        + ["coded_codec", "coded_block_fraction", "coded_value_kbps"]

    static func fields(
        stream: StreamProperties?, source: SourceEstimate?, trace: EncodeTraceEvidence? = nil, wall: CodecWall? = nil
    ) -> [String] {
        func number(_ value: Double?, _ format: String) -> String {
            value.map { String(format: format, $0) } ?? ""
        }
        let lossy = source?.lossySource
        var fields: [String] = [
            stream?.containerKey ?? "",
            stream?.codec?.key ?? "",
            number(stream?.sampleRateHz, "%.0f"),
            stream?.channelCount.map(String.init) ?? "",
            stream?.bitDepth?.key ?? "",
            number(stream?.durationSeconds, "%.6f"),
            number(stream?.claimedBitrateBps.map { Double($0) / 1_000 }, "%.3f"),
            stream?.claimedBitrateSource?.rawValue ?? "",
            number(stream?.averageBitrateBps.map { $0 / 1_000 }, "%.3f"),
            number(stream?.pcmDataRateBps.map { $0 / 1_000 }, "%.3f"),
            stream?.rateControl.rawValue ?? "",
            source?.key ?? "",
            lossy.map { String($0.kbps) } ?? "",
            lossy?.codec.rawValue ?? "",
            lossy?.codecBasis.rawValue ?? "",
            lossy?.tierBasis.key ?? "",
            number(lossy?.evidenceHz.map { $0 / 1_000 }, "%.6f"),
            lossy?.upperKbps.map(String.init) ?? "",
            stream?.encoder?.name ?? "",
            number(stream?.encoder?.lowpassHz.map { $0 / 1_000 }, "%.1f"),
        ]
        for grid in [trace?.aac, trace?.mp3] {
            fields += [
                grid.map { String($0.offset) } ?? "",
                number(grid?.score, "%.2f"),
                grid.map { String($0.secondOffset) } ?? "",
                number(grid?.secondScore, "%.2f"),
                number(grid?.backgroundScore, "%.2f"),
            ]
        }
        fields += [
            trace?.earlierCodec(in: stream?.codec)?.rawValue ?? "",
            BitrateComparison(stream: stream, wallHz: wall?.hz)?.rawValue ?? "",
            number(wall.map { $0.hz / 1_000 }, "%.3f"),
            number(wall?.dropDb, "%.1f"),
            trace?.coded?.codec.rawValue ?? "",
            number(trace?.coded?.blockFraction, "%.3f"),
            number(trace?.coded?.valueKbps, "%.1f"),
        ]
        return fields
    }
}

/// The results list as a spreadsheet file, in the table's own wording.
nonisolated enum ResultsCSV {
    static let header = [
        "File Name",
        "Folder",
        "Format",
        "Codec",
        "Bitrate (kbps)",
        "Sample Rate (Hz)",
        "Channels",
        "Duration (seconds)",
        "Verdict",
        "Estimated Source",
        "Against Stated Bitrate",
        "Confidence Score (out of 100, not a probability)",
        "Integrity",
        "Integrity Detail",
        "Detected Cutoff (kHz)",
        "Explanation",
    ]

    /// A cell is empty where the app shows a dash or nothing.
    static func fields(for row: ValidationResult) -> [String] {
        let stream = row.knownStream
        let integrity = row.integrity
        let cutoff = SpectrogramCutoff(
            outcome: row.outcome, isAnalysed: row.analysis != nil, cutoffHz: row.cutoffHz
        )
        func positive(_ value: Int?) -> String { value.flatMap { $0 > 0 ? String($0) : nil } ?? "" }
        func number(_ value: Double?, _ format: String) -> String {
            value.map { String(format: format, $0) } ?? ""
        }
        var integrityDetail = ""
        if case .finding = integrity { integrityDetail = integrity.detail }
        return [
            row.fileURL.lastPathComponent,
            row.fileURL.deletingLastPathComponent().path,
            stream?.containerTypeID.map(ResultInspection.containerName) ?? row.fileType,
            stream?.codec.map(ResultInspection.name) ?? "",
            positive(row.formatSortKey.kbps),
            positive(stream?.sampleRateHz.map { Int($0.rounded()) }),
            positive(stream?.channelCount),
            number(stream?.durationSeconds, "%.1f"),
            row.outcome.label,
            row.analysis?.source == nil ? "" : row.sourceText,
            row.analysis?.bitrateComparison?.label ?? "",
            row.sortConfidencePercent < 0 ? "" : String(row.sortConfidencePercent),
            integrity.label,
            integrityDetail,
            number(cutoff.hz.map { $0 / 1_000 }, "%.1f"),
            row.outcomeDetail,
        ]
    }

    /// UTF-8 with a byte order mark, without which Excel misreads accented
    /// names, and the line endings RFC 4180 asks for.
    ///
    /// File URLs split an accented letter in two. Joining them again lets a
    /// spreadsheet find a name as it is typed, and macOS treats both as one path.
    static func data(for rows: [ValidationResult]) -> Data {
        let lines = [header] + rows.map(fields)
        let text = lines
            .map { line in
                line.map { quoted(inert($0.precomposedStringWithCanonicalMapping)) }.joined(separator: ",") + "\r\n"
            }
            .joined()
        return Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)
    }

    /// Spreadsheets run a cell that begins with one of these as a formula, even
    /// when it is quoted, and file names are not trusted. An apostrophe makes it text.
    static func inert(_ value: String) -> String {
        // Scalars, because a combining mark would hide the sign in a Character.
        guard let first = value.unicodeScalars.first, "=+-@\t\r\n".unicodeScalars.contains(first) else {
            return value
        }
        return "'" + value
    }

    static func quoted(_ value: String) -> String {
        // Literal, or a quote followed by a combining mark would be missed.
        let escaped = value.replacingOccurrences(of: "\"", with: "\"\"", options: .literal)
        return "\"\(escaped)\""
    }

    static func panelMessage(rowCount: Int, totalCount: Int) -> String {
        rowCount == totalCount
            ? "Exports \(BatchSummary.files(rowCount)), in the order shown."
            : "Exports only the \(BatchSummary.files(rowCount)) shown, of \(totalCount) in the list, in the order shown."
    }

    static func defaultFileName(for date: Date = .now, timeZone: TimeZone = .current) -> String {
        let day = date.formatted(Date.ISO8601FormatStyle(timeZone: timeZone).year().month().day())
        return "Bit Check Results \(day).csv"
    }
}

nonisolated private struct QueuedFileCandidate: Sendable {
    let fileURL: URL
    let metadata: FileMetadata
    /// The path from the folder that was added; nil for a file added alone.
    let folder: String?
    let tags: MusicTags
}

nonisolated private struct ImportProgress: Sendable {
    let read: Int
    let total: Int
}

/// What an import found.
nonisolated private struct ImportScan: Sendable {
    let candidates: [QueuedFileCandidate]
    /// Audio files in formats Bit Check does not read.
    let skippedCount: Int

    func message(addedCount: Int) -> String {
        let skipped = skippedCount == 0
            ? ""
            : " Skipped \(BatchSummary.files(skippedCount)) in unsupported formats."
        if candidates.isEmpty { return "No supported audio files found." + skipped }
        return (addedCount == 0 ? "Those files are already in the list." : "Added \(BatchSummary.files(addedCount)).")
            + skipped
    }
}

/// Files taken off the list, kept so the removal can be undone.
private struct RemovedFiles {
    let files: [URL]
    let rows: [ValidationResult]
    let samples: [TrainingSample]
}

nonisolated enum CodecProfile: Equatable, Sendable {
    case mp3
    case aac
    case opus
    case lossless
    case generic

    var displayName: String {
        switch self {
        case .mp3: return "MP3"
        case .aac: return "AAC"
        case .opus: return "Opus"
        case .lossless: return "Lossless"
        case .generic: return "Unknown"
        }
    }

    static func detect(formatID: AudioFormatID?, fileExtension: String) -> CodecProfile {
        if let formatID {
            switch formatID {
            case kAudioFormatMPEGLayer3:
                return .mp3
            case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2:
                return .aac
            case kAudioFormatOpus:
                return .opus
            case kAudioFormatAppleLossless, kAudioFormatFLAC, kAudioFormatLinearPCM:
                return .lossless
            default:
                break
            }
        }

        switch fileExtension.lowercased() {
        case "mp3": return .mp3
        case "aac": return .aac
        case "opus", "ogg": return .opus
        case "flac", "alac", "wav", "aiff", "aif": return .lossless
        default: return .generic
        }
    }

    /// SBR crossover buckets: (lowHz, highHz, centerHz, kbps)
    private typealias Bucket = (lo: Double, hi: Double, center: Double, kbps: Int)

    /// One low-pass position and the bitrates encoders use it for.
    typealias CutoffTier = (hz: Double, kbps: Int, upperKbps: Int?)

    /// The ladder this profile's cutoff is read against. Lossless and unknown
    /// containers have no codec of their own, so they borrow the MP3 ladder.
    var cutoffLadder: CutoffLadder {
        switch self {
        case .mp3, .lossless, .generic, .opus: return .mp3Reference
        case .aac: return .aac
        }
    }

    /// The codec a cutoff tier is attributed to: the stream's own, or unknown
    /// for a lossless or unrecognised container.
    private var cutoffSourceCodec: (codec: SourceCodec, basis: SourceCodecBasis) {
        switch self {
        case .mp3: return (.mp3, .stream)
        case .aac: return (.aac, .stream)
        case .opus: return (.opus, .stream)
        case .lossless, .generic: return (.unknown, .none)
        }
    }

    /// Low-pass positions measured from each codec's encoders (METHODOLOGY.md).
    /// The MP3 ladder is LAME's, whose low-pass depends on the bitrate alone;
    /// it is the same for 224 and 256 kbps. The AAC ladder joins Apple's and
    /// FFmpeg's encoders, which place their low-passes differently, so a
    /// position they use for neighbouring rates is a range. Opus has none: it
    /// keeps the same bandwidth from moderate bitrates upward.
    static func cutoffTiers(on ladder: CutoffLadder) -> [CutoffTier] {
        switch ladder {
        case .mp3Reference:
            return [
                (7_690, 48, nil),
                (9_860, 56, nil),
                (10_980, 64, nil),
                (13_660, 80, nil),
                (15_120, 96, 112),
                (16_730, 128, nil),
                (17_410, 160, nil),
                (18_780, 192, nil),
                (19_470, 224, 256),
                (20_160, 320, nil),
            ]
        case .aac:
            return [
                (12_000, 64, nil),
                (13_850, 80, nil),
                (15_190, 96, nil),
                (15_640, 96, nil),
                (16_270, 112, nil),
                (16_640, 96, 128),
                (17_450, 128, nil),
                (18_250, 128, 160),
                (18_700, 128, 160),
                (19_450, 160, 192),
                (20_000, 192, nil),
                (20_580, 224, 256),
            ]
        }
    }

    /// How far a wall may sit from a tier and still be read as it. Low-passes
    /// land within about 150 Hz of their position; music has edges anywhere.
    static let tierToleranceHz = 250.0

    /// LAME resamples below about 80 kbps, so its lowest tiers only occur at
    /// low sample rates. At higher ones, a wall there is in the music.
    private static let lowestFullRateTierHz = 10_500.0

    /// An MP3 encoder can empty everything above its last scale-factor band
    /// at any bitrate, which leaves a wall at exactly this frequency.
    private static let mp3BandLimitHz = 16_030.0

    /// Whether a wall can be an encoder's low-pass at all.
    static func isReadableWall(_ hz: Double, sampleRate: Int, isAAC: Bool) -> Bool {
        (isAAC || abs(hz - mp3BandLimitHz) >= 120) && (sampleRate < 32_000 || hz >= lowestFullRateTierHz)
    }

    /// Reads the bitrate tier from the highest wall. A file without one, or
    /// with one where no encoder puts its low-pass, gets no estimate.
    /// A codec found in the audio says which ladder applies and is named.
    func classify(
        walls: [CodecWall], sampleRate: Int, tracedCodec: SourceCodec? = nil, statedLowpassHz: Double? = nil
    ) -> SourceClassification {
        let ladder: CutoffLadder = tracedCodec == .aac ? .aac : tracedCodec == .mp3 ? .mp3Reference : cutoffLadder
        let untiered = SourceClassification(source: tracedCodec.map(SourceEstimate.codecOnly) ?? .unknown, score: 0)
        guard self != .opus, let wall = walls.first,
              Self.isReadableWall(wall.hz, sampleRate: sampleRate, isAAC: ladder == .aac) else { return untiered }
        if wall.hz >= BitrateComparison.ordinaryMasterEdgeHz {
            // An edge near 20 kHz may be the master's own. It counts only if
            // the codec is known and does not state a higher low-pass.
            if cutoffSourceCodec.codec == .unknown, tracedCodec == nil { return untiered }
            if let statedLowpassHz, statedLowpassHz > wall.hz + 600 { return untiered }
        }
        let attribution = tracedCodec.map { (codec: $0, basis: SourceCodecBasis.signal) } ?? cutoffSourceCodec
        guard let tier = Self.tier(at: wall.hz, on: ladder, attribution: attribution) else { return untiered }
        return tier
    }

    /// Measured on the training split. By distance, 98% were right within
    /// 70 Hz of the tier and 77% at the edge of the tolerance; by depth, 99%
    /// for walls over 30 dB and 72% under 20 dB. The weaker of the two counts.
    /// Capped, because encoders outside the corpus place their low-passes
    /// elsewhere.
    static func tierConfidence(for source: LossySource, wallDropDb: Double) -> Double {
        if source.tierBasis == .codedValues { return codedValueConfidence }
        guard case .cutoff(let ladder) = source.tierBasis, let hz = source.evidenceHz,
              let distance = cutoffTiers(on: ladder).map({ abs($0.hz - hz) }).min() else { return 0 }
        let byDistance = 0.985 - 0.25 * pow(min(1, distance / tierToleranceHz), 3)
        let byDepth = 0.72 + 0.27 * max(0, min(1, (wallDropDb - 16) / 16))
        return min(0.95, byDistance, byDepth)
    }

    /// Coded values named the right bitrate in 97% of the files used for
    /// tuning and 93% of the others. The lower figure counts.
    static let codedValueConfidence = 0.93

    private static func tier(
        at cutoffHz: Double, on ladder: CutoffLadder, attribution: (codec: SourceCodec, basis: SourceCodecBasis)
    ) -> SourceClassification? {
        guard cutoffHz.isFinite, cutoffHz > 0,
              let nearest = cutoffTiers(on: ladder).min(by: { abs(cutoffHz - $0.hz) < abs(cutoffHz - $1.hz) }),
              abs(cutoffHz - nearest.hz) <= tierToleranceHz else { return nil }
        let source = LossySource(
            kbps: nearest.kbps,
            codec: attribution.codec,
            codecBasis: attribution.basis,
            tierBasis: .cutoff(ladder: ladder),
            evidenceHz: cutoffHz,
            upperKbps: nearest.upperKbps
        )
        return SourceClassification(
            source: .lossy(source), score: distanceScore(cutoffHz, center: nearest.hz, spread: 550)
        )
    }

    /// Classify a cutoff frequency (in Hz) to a bitrate label using Hz-precision thresholds.
    /// Output sample rate is deliberately not used to scale an earlier source's bandwidth.
    ///
    /// Spectral Band Replication makes the decoded bandwidth meaningless, so
    /// when it is detected (or declared by the stream) the SBR crossover is
    /// classified instead, whatever container the audio now sits in.
    func classifyContinuous(
        cutoffHz: Double,
        sampleRate: Int,
        spectralBandReplication: SpectralBandReplicationEvidence? = nil,
        aacProfile: AACProfile? = nil,
        opusIntensityStereo: OpusIntensityStereoEvidence? = nil,
        averageKbps: Double? = nil
    ) -> SourceClassification {
        _ = sampleRate
        if let spectralBandReplication, spectralBandReplication.isDetected,
           let crossoverHz = spectralBandReplication.crossoverHz {
            return Self.classifyHighEfficiencyAAC(crossoverHz: crossoverHz, aacProfile: aacProfile)
        }
        // Opus stays fullband from moderate bitrates upward, so its cutoff
        // carries no tier; the CELT stereo layout does. A declared Opus
        // stream uses it whenever enough stereo frames were measured; any
        // other container only once the intensity signature is detected.
        if let opusIntensityStereo,
           opusIntensityStereo.isDetected || (self == .opus && opusIntensityStereo.isMeasurable),
           let tier = Self.classifyOpusIntensityStereo(opusIntensityStereo) {
            // Below about 50 kbps the layout is often too sparse to show, which
            // looks like none. The file's own size rules that reading out.
            if self == .opus, let averageKbps, Double(tier.range.lowerBound) > 1.35 * averageKbps {
                return SourceClassification(source: .unknown, score: 0)
            }
            let source = LossySource(
                kbps: tier.range.lowerBound,
                codec: .opus,
                codecBasis: self == .opus ? .stream : .signal,
                tierBasis: .opusIntensityStereo,
                evidenceHz: opusIntensityStereo.medianIntensityStartHz,
                upperKbps: tier.range.count == 1 ? nil : tier.range.upperBound
            )
            return SourceClassification(source: .lossy(source), score: tier.score)
        }
        if aacProfile?.usesSpectralBandReplication == true {
            // Declared HE-AAC without a measurable crossover (for example
            // near-silent material): the cutoff would only describe the
            // SBR stop frequency, so no tier is claimed.
            return SourceClassification(source: .unknown, score: 0)
        }
        guard self != .opus,
              let tier = Self.tier(at: cutoffHz, on: cutoffLadder, attribution: cutoffSourceCodec) else {
            return SourceClassification(source: .unknown, score: 0)
        }
        return tier
    }

    /// SBR crossover (start frequency) tiers measured from Apple's HE-AAC
    /// encoder at 44.1 kHz. The core coder's bandwidth, and so the crossover,
    /// rises with the bitrate available per coded channel; HE-AAC v2 codes a
    /// single core channel, so it reaches a given crossover at about half the
    /// stereo bitrate. When the stream's profile is unknown (a transcode),
    /// the combined ladder covers both versions.
    private static func highEfficiencyAACBuckets(for aacProfile: AACProfile?) -> [Bucket] {
        switch aacProfile {
        case .highEfficiency:
            return [
                (0,    8785,  7924,  32),
                (8785, 9130,  8957,  48),
                (9130, 24000, 9647,  64),
            ]
        case .highEfficiencyV2:
            return [
                (0,    7407,  6890,  24),
                (7407, 9130,  8613,  32),
                (9130, 24000, 9647,  48),
            ]
        default:
            return [
                (0,    7407,  6890,  24),
                (7407, 8785,  8269,  32),
                (8785, 9130,  8957,  48),
                (9130, 24000, 9647,  64),
            ]
        }
    }

    private static func classifyHighEfficiencyAAC(crossoverHz: Double, aacProfile: AACProfile?) -> SourceClassification {
        let buckets = highEfficiencyAACBuckets(for: aacProfile)
        guard crossoverHz.isFinite, crossoverHz > 0,
              let bucket = buckets.first(where: { crossoverHz >= $0.lo && crossoverHz < $0.hi })
                ?? buckets.last else {
            return SourceClassification(source: .unknown, score: 0)
        }
        // A stream that declares HE-AAC names its version; otherwise the
        // replication signature shows HE-AAC without saying which version.
        let codec: SourceCodec
        let basis: SourceCodecBasis
        switch aacProfile {
        case .highEfficiency: (codec, basis) = (.heAACv1, .stream)
        case .highEfficiencyV2: (codec, basis) = (.heAACv2, .stream)
        case .lowComplexity, nil: (codec, basis) = (.heAAC, .signal)
        }
        // One QMF band (~345 Hz at 44.1 kHz) is the crossover's resolution.
        let distance = abs(crossoverHz - bucket.center)
        let score = max(0.30, min(0.99, exp(-distance / 690)))
        let source = LossySource(
            kbps: bucket.kbps, codec: codec, codecBasis: basis, tierBasis: .sbrCrossover, evidenceHz: crossoverHz
        )
        return SourceClassification(source: .lossy(source), score: score)
    }

    /// Opus tier for the median intensity start band. The reference encoder
    /// places the intensity band by comparing a frame's bitrate with fixed
    /// thresholds (… 44, 50, 56, 62, 67, 72, 79, 88, 106, 134 kbps for bands
    /// 11–20), so band b means the frame ran between thresholds b−1 and b.
    /// Variable-bitrate encodes spend fewer bits on easy frames, which pulls
    /// the median one band below the target at 96 kbps; the table is the one
    /// measured on the training split (see METHODOLOGY.md). A band that
    /// neighbouring targets share is a range.
    static let opusTierByIntensityBand: [Int: ClosedRange<Int>] = [
        12: 48...48, 13: 56...56, 14: 64...64, 15: 64...64, 16: 64...64,
        17: 80...80, 18: 80...96, 19: 96...112, 20: 112...128,
    ]
    /// Stereo frames mostly without an intensity region ran above 134 kbps.
    static let opusNoIntensityTier = 160...256

    static func opusTier(_ evidence: OpusIntensityStereoEvidence) -> ClosedRange<Int>? {
        guard evidence.isMeasurable else { return nil }
        guard evidence.isDetected, let band = evidence.medianIntensityBand else { return opusNoIntensityTier }
        return opusTierByIntensityBand[band]
    }

    private static func classifyOpusIntensityStereo(
        _ evidence: OpusIntensityStereoEvidence
    ) -> (range: ClosedRange<Int>, score: Double)? {
        guard let tier = opusTier(evidence) else { return nil }
        // The share of intensity frames at the median band measures how
        // consistently the layout points at one tier.
        let score: Double
        if evidence.isDetected, let band = evidence.medianIntensityBand, evidence.intensityFrames > 0 {
            let neighbours = (band - 1...band + 1).reduce(0) { total, item in
                total + (item >= evidence.firstBand && item < evidence.noIntensityBand ? evidence.startBandCounts[item] : 0)
            }
            score = 0.45 + 0.50 * Double(neighbours) / Double(evidence.intensityFrames)
        } else {
            score = 0.45 + 0.50 * (1 - evidence.intensityFraction)
        }
        return (tier, max(0.30, min(0.99, score)))
    }

    private static func distanceScore(_ value: Double, center: Double, spread: Double) -> Double {
        guard spread > 0 else { return 0 }
        let distance = abs(value - center)
        let score = exp(-distance / spread)
        return max(0.30, min(0.99, score))
    }
}

/// Frame-level structure of an MPEG audio stream, read from the file's bytes.
nonisolated struct MPEGFrameIntegrity: Equatable, Sendable {
    nonisolated struct Resync: Equatable, Sendable {
        /// Byte offset where the expected next frame header was missing.
        let byteOffset: Int
        /// Bytes skipped before frames chained again.
        let skippedBytes: Int
        /// Programme time of the resync, from the frames before it.
        let seconds: Double
    }

    let sampleRate: Int
    let samplesPerFrame: Int
    let framesFound: Int
    let samplesFound: Int64
    /// "Xing", "Info" or "VBRI" when the first frame carries one.
    let headerTag: String?
    /// Audio frames the Xing, Info or VBRI header declares.
    let headerFrameCount: Int?
    let leadingJunkBytes: Int
    let midStreamTags: Int
    let resyncs: [Resync]

    /// Header frames not present in the stream. Zero without a header count.
    var missingFrames: Int {
        guard let headerFrameCount else { return 0 }
        return max(0, headerFrameCount - framesFound)
    }

    var missingSeconds: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(missingFrames * samplesPerFrame) / Double(sampleRate)
    }

    var skippedBytes: Int { resyncs.reduce(0) { $0 + $1.skippedBytes } }
}

/// One integrity observation from the full-stream pass. Defects override the
/// spectral verdict; warnings and informational findings are shown alongside
/// it and never change it.
nonisolated struct IntegrityFinding: Equatable, Sendable, Identifiable {
    nonisolated enum Kind: String, Equatable, Sendable, CaseIterable {
        /// The file could not be opened, or no audio decoded before an error.
        /// The system decoder may simply not support a valid stream.
        case unreadable
        /// Decoding failed part-way through the stream.
        case decodeFailure
        /// The stream opened and decoded no frames.
        case emptyStream
        /// Fewer frames decoded than the file's header declares.
        case durationShortfall
        /// MPEG audio frames are missing against the Xing, Info or VBRI count.
        case frameCountShortfall
        /// MPEG frame headers stop chaining mid-stream: bytes were inserted,
        /// deleted or overwritten.
        case frameSyncLoss
        /// Part of the programme contains runs of full-scale samples.
        case clipping
        /// The 4× oversampled signal of a lossless stream exceeds 0 dBTP.
        case interSamplePeaks
        /// A long stretch below the silence level.
        case longSilence
    }

    nonisolated enum Severity: Int, Comparable, Sendable {
        case info = 0
        case warning = 1
        case defect = 2

        static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rawValue < rhs.rawValue }

        var label: String {
            switch self {
            case .info: return "Info"
            case .warning: return "Warning"
            case .defect: return "Defect"
            }
        }

        var symbolName: String {
            switch self {
            case .info: return "info.circle"
            case .warning: return "exclamationmark.triangle.fill"
            case .defect: return "xmark.octagon.fill"
            }
        }

        var tone: ResultTone {
            switch self {
            case .info: return .neutral
            case .warning: return .caution
            case .defect: return .negative
            }
        }
    }

    let kind: Kind
    let severity: Severity
    /// Short name, e.g. "Truncated".
    let title: String
    /// Compact value for a table cell or verdict reason, e.g. "12.3 s missing".
    let summary: String
    /// One or two sentences with the measurement and the threshold it crossed.
    let detail: String

    var id: Kind { kind }

    static let sustainedPeaksTitle = "Sustained inter-sample peaks"
}

nonisolated struct StreamIntegrityEvidence: Equatable, Sendable {
    /// Documented thresholds for every integrity finding. The clipping and
    /// true-peak cut points are judgement calls from synthetic hard-clipping
    /// tests and one 303-file music library, not listening tests.
    nonisolated enum Thresholds {
        /// A sample at or above this magnitude is full scale (−0.0087 dBFS).
        /// Integer PCM peaks at 32767/32768 (−0.0003 dBFS), so this level
        /// catches full scale at any bit depth with a small margin.
        static let clippingLevel: Float = 0.999
        /// Consecutive full-scale samples on one channel that make a clipping
        /// run. One or two can be a legitimate peak; three or more form the
        /// flat top of a waveform that was cut off.
        static let clippedRunMinimumSamples: Int64 = 3
        /// Programme time is measured in blocks of this length.
        static let clippingBlockSeconds = 0.05
        /// Share of blocks containing a clipping run at which lossy files get
        /// an informational finding. Below it, decoded lossy files get none:
        /// in the calibration library a clean master limited near 0 dBFS
        /// reached about 0.24% after encoding.
        static let clippingInfoTimeFraction = 0.005
        /// Share of blocks at which clipping becomes a warning. In the
        /// calibration measurements, hard clipping 3 dB into full scale gave
        /// 1.7–4.8% across sources and encoders, so 5% means clearly clipped
        /// whatever the codec.
        static let clippingWarningTimeFraction = 0.05
        /// 0 dBTP. Oversampled points above it would clip in a D/A converter,
        /// a sample-rate converter, or a lossy encoder's decoder.
        static let truePeakOverLevel: Float = 1.0
        /// A lossless true peak at least this high, with at least
        /// `truePeakNotableOversPerMinute` overs per minute, is described as
        /// sustained. It stays informational: loud masters routinely sit at
        /// +1 to +2 dBTP by choice.
        static let truePeakNotableDBTP = 1.0
        static let truePeakNotableOversPerMinute = 60.0
        /// The system MP3 decoder outputs 16-bit samples clamped to
        /// [−1, 32767/32768]. A decoded MP3 peak at or above this level means
        /// the true peak is out of reach, so peaks are lower bounds.
        static let decoderClampLevel: Float = 32_767.0 / 32_768.0
        /// A duration shortfall must exceed this many seconds…
        static let durationToleranceSeconds = 1.0
        /// …and this fraction of the declared frames, so codec priming,
        /// padding and estimated lengths do not count as truncation.
        static let durationToleranceRatio = 0.005
        /// MPEG frames missing against the Xing, Info or VBRI count that are
        /// tolerated: VBRI encoders count one frame differently.
        static let mpegFrameCountTolerance = 1
        /// Missing MPEG audio beyond this many seconds is a defect; less is a
        /// warning.
        static let mpegMissingDefectSeconds = 1.0
        /// A frame is silent when every channel is below this level (−60 dBFS).
        static let silenceLevel: Float = 0.001
        /// Silence at least this long is reported for information.
        static let longSilenceSeconds = 10.0
    }

    let declaredFrames: AVAudioFramePosition
    let decodedFrames: AVAudioFramePosition
    let sampleRate: Double
    let channelCount: Int
    /// Samples at or above `Thresholds.clippingLevel`, in runs or not.
    let clippedSamples: Int64
    let longestSilentFrames: AVAudioFramePosition
    let peakAmplitude: Float
    /// A non-end-of-file error that stopped opening or decoding.
    let readError: String?
    /// The file could not be opened for reading at all.
    var openFailed = false
    /// Decoding reached end-of-file before the declared frame count.
    var reachedEndOfFileEarly = false
    /// The pass was cancelled; no finding is derived from partial evidence.
    var cancelled = false
    /// Runs of at least `Thresholds.clippedRunMinimumSamples` full-scale samples.
    var clippedRuns: Int64 = 0
    /// Samples inside those runs.
    var clippedRunSamples: Int64 = 0
    /// 4× oversampled peak magnitude (linear, 1.0 = 0 dBTP).
    var truePeakAmplitude: Float = 0
    /// Oversampled points, including input samples, above 0 dBTP.
    var truePeakOvers: Int64 = 0
    /// Codec family of the stream; lossy decodes are graded differently.
    var codec: CodecProfile = .lossless
    /// MPEG audio decoded by the system decoder, which clamps at full scale.
    var isMPEGAudio = false
    /// `clippingBlockSeconds` blocks that a clipping run overlaps.
    var clippedBlocks: Int64 = 0
    var totalBlocks: Int64 = 0
    var longestClippedRunFrames: Int64 = 0
    /// Frame-level structure, for MPEG audio files.
    var mpegFrames: MPEGFrameIntegrity?

    var isLossless: Bool { codec == .lossless }

    /// Every full-stream check finished, so an empty finding list means the
    /// file is clear. MP3 also needs the frame walk, because the system
    /// decoder conceals the damage it looks for.
    var ranToCompletion: Bool {
        !cancelled && !openFailed && readError == nil && !(codec == .mp3 && mpegFrames == nil)
    }

    var missingFrames: AVAudioFramePosition {
        max(0, declaredFrames - decodedFrames)
    }

    var declaredSeconds: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(declaredFrames) / sampleRate
    }

    var decodedSeconds: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(decodedFrames) / sampleRate
    }

    var shortfallSeconds: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(missingFrames) / sampleRate
    }

    var shortfallRatio: Double {
        guard declaredFrames > 0 else { return 0 }
        return Double(missingFrames) / Double(declaredFrames)
    }

    var clippingRatio: Double {
        let decodedSamples = decodedFrames * AVAudioFramePosition(channelCount)
        guard decodedSamples > 0 else { return 0 }
        return Double(clippedSamples) / Double(decodedSamples)
    }

    var clippedRunRatio: Double {
        let decodedSamples = decodedFrames * AVAudioFramePosition(channelCount)
        guard decodedSamples > 0 else { return 0 }
        return Double(clippedRunSamples) / Double(decodedSamples)
    }

    /// Share of programme time, in `clippingBlockSeconds` blocks, containing
    /// a clipping run.
    var clippedTimeFraction: Double {
        guard totalBlocks > 0 else { return 0 }
        return Double(clippedBlocks) / Double(totalBlocks)
    }

    var longestClippedRunSeconds: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(longestClippedRunFrames) / sampleRate
    }

    var longestSilenceSeconds: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(longestSilentFrames) / sampleRate
    }

    /// True when the decoder clamped the output, so sample peak, true peak
    /// and overs understate the stream and are lower bounds.
    var peaksAreLowerBounds: Bool {
        isMPEGAudio && peakAmplitude >= Thresholds.decoderClampLevel
    }

    var samplePeakDBFS: Double? {
        peakAmplitude > 0 ? 20 * log10(Double(peakAmplitude)) : nil
    }

    var truePeakDBTP: Double? {
        truePeakAmplitude > 0 ? 20 * log10(Double(truePeakAmplitude)) : nil
    }

    var truePeakOversPerMinute: Double {
        decodedSeconds > 0 ? Double(truePeakOvers) / (decodedSeconds / 60) : 0
    }

    /// True peak for display, with "≥" when the decoder clamped it.
    var truePeakText: String? {
        truePeakDBTP.map { String(format: "%@%+.1f dBTP", peaksAreLowerBounds ? "≥ " : "", $0) }
    }

    var isDurationTruncated: Bool {
        guard declaredFrames > 0, sampleRate > 0 else { return false }
        let toleranceFrames = max(
            AVAudioFramePosition((sampleRate * Thresholds.durationToleranceSeconds).rounded()),
            AVAudioFramePosition((Double(declaredFrames) * Thresholds.durationToleranceRatio).rounded())
        )
        return missingFrames > toleranceFrames
    }

    /// Every finding, most severe first.
    var findings: [IntegrityFinding] {
        guard !cancelled else { return [] }
        var findings: [IntegrityFinding] = []

        if openFailed || (readError != nil && decodedFrames == 0) {
            findings.append(IntegrityFinding(
                kind: .unreadable,
                severity: .defect,
                title: "Unreadable",
                summary: "stream could not be decoded by the system decoder",
                detail: openFailed
                    ? "The file could not be opened for decoding: \(readError ?? "unknown error")."
                    : "No audio decoded before an error: \(readError ?? "unknown error")."
            ))
            return findings
        }

        if let readError {
            findings.append(IntegrityFinding(
                kind: .decodeFailure,
                severity: .defect,
                title: "Decode failure",
                summary: String(format: "decoding failed at %.1f s", decodedSeconds),
                detail: String(
                    format: "Decoding stopped after %.1f of %.1f declared seconds: %@.",
                    decodedSeconds,
                    declaredSeconds,
                    readError
                )
            ))
        } else if decodedFrames == 0 {
            findings.append(IntegrityFinding(
                kind: .emptyStream,
                severity: .defect,
                title: "Empty stream",
                summary: "no audio frames",
                detail: "The stream opened but contained no audio frames."
            ))
        } else if isDurationTruncated {
            findings.append(IntegrityFinding(
                kind: .durationShortfall,
                severity: .defect,
                title: "Truncated",
                summary: String(format: "decoded duration is %.1f seconds short", shortfallSeconds),
                detail: String(
                    format: "The header declares %.1f s but only %.1f s decodes (%.1f%% missing)%@. "
                        + "The stream is truncated or its header overstates the length.",
                    declaredSeconds,
                    decodedSeconds,
                    shortfallRatio * 100,
                    reachedEndOfFileEarly ? ", ending at end-of-file" : ""
                )
            ))
        }

        if let frames = mpegFrames {
            findings.append(contentsOf: Self.mpegFindings(frames))
        }

        if let clipping = clippingFinding {
            findings.append(clipping)
        }

        // A lossy decode routinely overshoots 0 dBFS, so its true peak is a
        // measurement only. On lossless streams overs are a mastering choice
        // and stay informational.
        if isLossless, truePeakOvers > 0, let truePeakDBTP {
            let sustained = truePeakDBTP >= Thresholds.truePeakNotableDBTP
                && truePeakOversPerMinute >= Thresholds.truePeakNotableOversPerMinute
            findings.append(IntegrityFinding(
                kind: .interSamplePeaks,
                severity: .info,
                title: sustained ? IntegrityFinding.sustainedPeaksTitle : "Inter-sample peaks",
                summary: String(format: "true peak %+.1f dBTP", truePeakDBTP),
                detail: String(
                    format: "The 4× oversampled true peak is %+.2f dBTP against a %.2f dBFS sample peak; "
                        + "%lld oversampled points (%.0f per minute) exceed 0 dBTP and may clip on "
                        + "conversion or lossy encoding.",
                    truePeakDBTP,
                    samplePeakDBFS ?? -.infinity,
                    truePeakOvers,
                    truePeakOversPerMinute
                )
            ))
        }

        if longestSilenceSeconds >= Thresholds.longSilenceSeconds {
            findings.append(IntegrityFinding(
                kind: .longSilence,
                severity: .info,
                title: "Long silence",
                summary: String(format: "%.0f s of silence", longestSilenceSeconds),
                detail: String(
                    format: "The longest run below −60 dBFS lasts %.1f s.",
                    longestSilenceSeconds
                )
            ))
        }

        return findings.sorted { $0.severity > $1.severity }
    }

    /// Lossless streams report any clipping run, because a flat top in PCM is
    /// literal clipping. Lossy decodes report clipping only from
    /// `clippingInfoTimeFraction`, because codec overshoot on a loud master
    /// reaches full scale without the source being clipped.
    private var clippingFinding: IntegrityFinding? {
        guard clippedRuns > 0 else { return nil }
        let fraction = clippedTimeFraction
        let severity: IntegrityFinding.Severity
        if fraction >= Thresholds.clippingWarningTimeFraction {
            severity = .warning
        } else if isLossless || fraction >= Thresholds.clippingInfoTimeFraction {
            severity = .info
        } else {
            return nil
        }
        let percent = fraction * 100
        let summary: String
        if percent >= 1 {
            summary = String(format: "%.1f%% of programme time clipped", percent)
        } else if percent >= 0.01 {
            summary = String(format: "%.2f%% of programme time clipped", percent)
        } else {
            summary = clippedRuns == 1 ? "1 clipping run" : "\(clippedRuns) clipping runs"
        }
        var detail = String(
            format: "%.2f%% of 50 ms blocks contain a run of %lld or more consecutive full-scale samples "
                + "(%lld runs, longest %.1f ms).",
            percent,
            Thresholds.clippedRunMinimumSamples,
            clippedRuns,
            longestClippedRunSeconds * 1000
        )
        if !isLossless {
            detail += " In a decoded lossy file this points to a hot or clipped master, not file damage."
        }
        if peaksAreLowerBounds {
            detail += " The system MP3 decoder clamps its output at full scale, so codec overshoot is counted as clipping."
        }
        return IntegrityFinding(
            kind: .clipping,
            severity: severity,
            title: severity == .warning ? "Clipping" : "Some clipping",
            summary: summary,
            detail: detail
        )
    }

    private static func mpegFindings(_ frames: MPEGFrameIntegrity) -> [IntegrityFinding] {
        var findings: [IntegrityFinding] = []
        if frames.missingFrames > Thresholds.mpegFrameCountTolerance, let declared = frames.headerFrameCount {
            let defect = frames.missingSeconds > Thresholds.mpegMissingDefectSeconds
            // Frames lost inside sync losses are a gap, not a cut-off end.
            let truncated = defect && frames.resyncs.isEmpty
            findings.append(IntegrityFinding(
                kind: .frameCountShortfall,
                severity: defect ? .defect : .warning,
                title: truncated ? "Truncated" : "Missing frames",
                summary: String(format: "MPEG stream is %.1f seconds short of its header", frames.missingSeconds),
                detail: String(
                    format: "The %@ header declares %d audio frames but %d are present (%.1f s missing). %@",
                    frames.headerTag ?? "frame-count",
                    declared,
                    frames.framesFound,
                    frames.missingSeconds,
                    frames.resyncs.isEmpty
                        ? "The file is truncated; the system decoder reports the shorter length as complete."
                        : "Frames were lost where the frame chain breaks; the system decoder conceals the gap."
                )
            ))
        }
        if let first = frames.resyncs.first {
            let count = frames.resyncs.count
            findings.append(IntegrityFinding(
                kind: .frameSyncLoss,
                severity: .warning,
                title: "Frame sync lost",
                summary: "\(count) MPEG sync loss\(count == 1 ? "" : "es")",
                detail: String(
                    format: "MPEG frame headers stop chaining %d time%@, first at %.1f s (byte %d), skipping "
                        + "%d bytes in total. Bytes were inserted, deleted or overwritten; the system decoder "
                        + "conceals the damage.",
                    count,
                    count == 1 ? "" : "s",
                    first.seconds,
                    first.byteOffset,
                    frames.skippedBytes
                )
            ))
        }
        return findings
    }

    /// `severity:kind` pairs separated by semicolons, e.g. `warning:clipping`,
    /// for CSV export.
    var findingKeys: String {
        findings
            .map { "\($0.severity.label.lowercased()):\($0.kind.rawValue)" }
            .joined(separator: ";")
    }

    var defects: [IntegrityFinding] { findings.filter { $0.severity == .defect } }
    var warnings: [IntegrityFinding] { findings.filter { $0.severity == .warning } }

    /// The reason the spectral verdict is overridden, when any defect exists.
    var defectReason: String? {
        defects.first?.summary
    }

    var isTechnicallyDefective: Bool {
        defectReason != nil
    }

    /// Compact text for the results table: defects, else warnings, else a
    /// clean line with the true peak.
    var summary: String {
        if cancelled { return "Cancelled" }
        let current = findings
        let shown = current.filter { $0.severity == .defect }.isEmpty
            ? current.filter { $0.severity == .warning }
            : current.filter { $0.severity == .defect }
        if !shown.isEmpty {
            return shown.map { "\($0.title): \($0.summary)" }.joined(separator: " · ")
        }
        guard let truePeakText else { return "No issues" }
        return "No issues · TP \(truePeakText)"
    }
}

nonisolated struct BitrateEstimate {
    let cutoffHz: Double
    let nyquistHz: Double
    let inferredBitrate: String
    let dropScore: Double
    let stability: Double
    let suppressionScore: Double
    let sampleSupport: Double
    let evidenceConfidence: Double
    let classificationConfidence: Double
    let confidence: Double
    /// True when the audio container is a lossless format (FLAC, WAV, AIFF, ALAC).
    /// When this is true and inferredBitrate is not "lossless", the file is a fake lossless.
    let isLosslessContainer: Bool
    let cutoffEvidence: CutoffEvidence
    let temporalCutoffEvidence: TemporalCutoffEvidence
    /// Present for lossless containers; when set it decides the container verdict.
    var losslessEvidence: LosslessBandwidthEvidence? = nil
    var losslessAssessment: LosslessBandwidthAssessment? = nil
    var spectralBandReplication: SpectralBandReplicationEvidence = .none
    var opusIntensityStereo: OpusIntensityStereoEvidence = .none
    /// Present when a lossless container's long-term edge was undecidable.
    var transientBandwidth: TransientBandwidthEvidence? = nil
    var encodeTrace: EncodeTraceEvidence = .none
    var codecWall: CodecWall? = nil
    /// Typed source estimate; `inferredBitrate` is its label.
    var source: SourceEstimate? = nil

    var detectedBandwidth: DetectedBandwidth {
        DetectedBandwidth(
            fusedCutoffHz: cutoffHz,
            nyquistHz: nyquistHz,
            losslessEdgeHz: losslessEvidence?.edgeHz,
            codecLowpassHz: losslessEvidence?.codecCutoffHz,
            sbrCrossoverHz: spectralBandReplication.isDetected ? spectralBandReplication.crossoverHz : nil,
            opusIntensityStartHz: opusIntensityStereo.isDetected
                || source?.lossySource?.tierBasis == .opusIntensityStereo
                ? opusIntensityStereo.medianIntensityStartHz : nil,
            transientUpperEdgeHz: transientBandwidth.map(\.upperFrameEdgeHz)
        )
    }

    private var roundedCutoffKHz: Int {
        Int(cutoffHz / 1_000.0)
    }

    private var detailedCutoffKHz: String {
        String(format: "%.1f", cutoffHz / 1_000.0)
    }

    var cutoffRatio: Double {
        cutoffHz / nyquistHz
    }

    private var confidencePercent: Int {
        return Int((finalConfidence * 100).rounded())
    }

    var finalConfidence: Double {
        var adjusted = max(0, min(1, confidence))
        if inferredBitrate == "unknown" {
            adjusted = min(adjusted, 0.55)
        }
        let bandwidthRatio = losslessEvidence.map { $0.edgeHz / max(1, $0.analysisLimitHz) } ?? cutoffRatio
        if inferredBitrate == "lossless" && bandwidthRatio < 0.95 {
            adjusted = min(adjusted, 0.70)
        }
        // Fake lossless: cap at 85% — we are confident about the upconversion but
        // cannot be 100% certain without knowing the original encoding history.
        if isLosslessContainer && inferredBitrate != "lossless" {
            adjusted = min(adjusted, 0.85)
        }
        return adjusted
    }

    var actualBitrate: String {
        inferredBitrate
    }

    var frequency: String {
        "\(roundedCutoffKHz) kHz (\(detailedCutoffKHz) kHz)"
    }

    var confidenceText: String {
        "\(confidencePercent)%"
    }

    var features: AnalysisFeatures {
        AnalysisFeatures(
            cutoffKHz: cutoffHz / 1_000.0,
            gradientCutoffKHz: cutoffEvidence.gradientHz / 1_000.0,
            energyCutoffKHz: cutoffEvidence.energyHz / 1_000.0,
            noiseFloorCutoffKHz: cutoffEvidence.noiseFloorHz / 1_000.0,
            cutoffSpreadKHz: cutoffEvidence.spreadHz / 1_000.0,
            cutoffMeanDeviationKHz: cutoffEvidence.meanDeviationHz / 1_000.0,
            cutoffAgreement: cutoffEvidence.agreement,
            temporalCutoffP10KHz: temporalCutoffEvidence.lowerPercentileHz / 1_000.0,
            temporalCutoffMedianKHz: temporalCutoffEvidence.medianHz / 1_000.0,
            temporalCutoffP90KHz: temporalCutoffEvidence.upperPercentileHz / 1_000.0,
            temporalCutoffSpreadKHz: temporalCutoffEvidence.percentileSpreadHz / 1_000.0,
            temporalShelfPersistence: temporalCutoffEvidence.shelfPersistence,
            sbrDetected: spectralBandReplication.isDetected,
            sbrCrossoverKHz: (spectralBandReplication.crossoverHz ?? 0) / 1_000.0,
            sbrReplicatedBandFraction: spectralBandReplication.replicatedBandFraction,
            sbrCorrelationMargin: spectralBandReplication.correlationMargin,
            opusIntensityDetected: opusIntensityStereo.isDetected,
            opusIntensityFraction: opusIntensityStereo.intensityFraction,
            opusIntensityStartKHz: (opusIntensityStereo.medianIntensityStartHz ?? 0) / 1_000.0,
            opusEstimatedKbps: Double(CodecProfile.opusTier(opusIntensityStereo)?.lowerBound ?? 0),
            losslessEdgeKHz: (losslessEvidence?.edgeHz ?? 0) / 1_000.0,
            edgeWallDropDb: losslessEvidence?.edgeWallDropDb ?? 0,
            transientExceedingFraction: transientBandwidth?.exceedingFraction ?? 0,
            transientUpperEdgeKHz: (transientBandwidth?.upperFrameEdgeHz ?? 0) / 1_000.0,
            cutoffRatio: cutoffRatio,
            dropScore: dropScore,
            stability: stability,
            suppressionScore: suppressionScore,
            sampleSupport: sampleSupport,
            evidenceConfidence: evidenceConfidence,
            classificationConfidence: classificationConfidence,
            modelConfidence: confidence,
            finalConfidence: finalConfidence
        )
    }

    var verdict: AnalysisVerdict {
        if !isLosslessContainer {
            let estimatedSource = confidence >= 0.30 && inferredBitrate != "unknown" ? inferredBitrate : nil
            return .lossyAsExpected(estimatedSource: estimatedSource)
        }
        if let losslessAssessment {
            switch losslessAssessment {
            case .authentic:
                return .likelyAuthentic
            case .bandLimited:
                return .bandLimited(estimatedSource: inferredBitrate)
            case .transcoded:
                return .likelyTranscoded(estimatedSource: inferredBitrate)
            case .undecidable(let reason):
                return .inconclusive(reason: reason)
            }
        }
        if confidence < 0.30 {
            return .inconclusive(reason: nil)
        }
        if inferredBitrate == "lossless" {
            if cutoffRatio < 0.95 {
                return .inconclusive(reason: "Possibly lossless (borderline)")
            }
            return .likelyAuthentic
        }
        return .bandLimited(estimatedSource: inferredBitrate)
    }

    var status: String {
        verdict.label
    }
}

nonisolated enum AnalysisVerdict: Equatable, Sendable {
    case likelyAuthentic
    /// A lossless file with a codec's own trace in its audio.
    case likelyTranscoded(estimatedSource: String)
    /// A lossless file that ends like a lossy encode, without such a trace.
    case bandLimited(estimatedSource: String)
    case lossyAsExpected(estimatedSource: String?)
    case technicallyDefective(reason: String)
    case inconclusive(reason: String?)

    var label: String {
        switch self {
        case .likelyAuthentic:
            // Near-transparent encoders (AAC at 256 kbps, LAME V0) keep content
            // to about 21.7 kHz at 44.1 kHz, leaving no spectral evidence that
            // separates their decodes from genuine lossless audio. The label
            // therefore claims only what the evidence shows.
            return "Lossless or high-bitrate lossy"
        case .likelyTranscoded(let estimatedSource):
            // Only a bitrate is approximate; a codec alone or nothing is not.
            guard estimatedSource.first?.isNumber == true else {
                let source = estimatedSource == "unknown" ? "a lossy source" : estimatedSource
                return "Fake lossless — upconverted from \(source)"
            }
            return "Fake lossless — upconverted from ~\(estimatedSource)"
        case .bandLimited(let estimatedSource):
            return "Bandwidth looks lossy" + (estimatedSource.first?.isNumber == true ? " (~\(estimatedSource))" : "")
        case .lossyAsExpected(let estimatedSource):
            return estimatedSource.map { "Likely lossy (\($0))" } ?? "Likely lossy"
        case .technicallyDefective(let reason):
            return "Technically defective — \(reason)"
        case .inconclusive(let reason):
            return reason ?? "Inconclusive"
        }
    }
}

/// The meaning a status colour repeats. Never shown without a symbol and text.
nonisolated enum ResultTone: Equatable {
    case neutral, positive, caution, negative

    var colour: Color {
        switch self {
        case .neutral: return .secondary
        case .positive: return .green
        case .caution: return .orange
        case .negative: return .red
        }
    }
}

/// What the Verdict column and the inspector headline show for a file: the
/// class of its verdict, or its run state when it has none. Declared in sort
/// order, files that need attention first. `AnalysisVerdict.label` keeps the
/// longer wording used in the training CSV.
nonisolated enum ResultOutcome: Int, CaseIterable, Comparable, Sendable {
    case defective
    case transcoded
    /// A lossy file with the trace of an earlier lossy encode.
    case reencoded
    /// A lossless file with the bandwidth of a lossy encode but no codec trace.
    case bandLimited
    /// A lossy file whose bandwidth belongs to a much lower bitrate.
    case belowStatedBitrate
    case inconclusive
    /// The system decoder could not read the file, which may still be valid.
    case undecodable
    /// The file decodes, but no estimate could be made from it.
    case notEstimated
    case noLossyTrace
    case lossyAsExpected
    case analysing
    case waiting
    case cancelled
    case notAnalysed

    static func < (lhs: ResultOutcome, rhs: ResultOutcome) -> Bool { lhs.rawValue < rhs.rawValue }

    init(state: ValidationState, analysis: RunResult?) {
        switch state {
        case .pending: self = .notAnalysed
        case .waiting: self = .waiting
        case .running: self = .analysing
        case .cancelled: self = .cancelled
        case .done, .failed:
            switch analysis?.verdict {
            case .likelyAuthentic: self = .noLossyTrace
            case .likelyTranscoded: self = .transcoded
            case .bandLimited: self = .bandLimited
            case .lossyAsExpected:
                self = analysis?.earlierEncode != nil ? .reencoded
                    : analysis?.bitrateComparison == .belowStated ? .belowStatedBitrate : .lossyAsExpected
            case .technicallyDefective: self = .defective
            case .inconclusive: self = .inconclusive
            case nil:
                // The spectral analysis failed. A defect found by the
                // full-stream pass still says why.
                switch analysis?.technicalEvidence?.defects.first?.kind {
                case .unreadable: self = .undecodable
                case .some: self = .defective
                case nil: self = .notEstimated
                }
            }
        }
    }

    var label: String {
        switch self {
        case .defective: return "Defective"
        case .transcoded: return "Likely transcoded"
        case .reencoded: return "Likely re-encoded"
        case .bandLimited: return "Bandwidth looks lossy"
        case .belowStatedBitrate: return BitrateComparison.belowStated.label
        case .inconclusive: return "Inconclusive"
        // Near-transparent lossy encodes also land here, so the label claims
        // only that nothing was found.
        case .noLossyTrace: return "No lossy trace"
        // An earlier encode can leave nothing to find, so this is no all-clear.
        case .lossyAsExpected: return "Lossy format"
        case .undecodable: return "Could not decode"
        case .notEstimated: return "No estimate"
        case .analysing: return "Analysing"
        case .waiting: return "Waiting"
        case .cancelled: return "Cancelled"
        case .notAnalysed: return "Not analysed"
        }
    }

    var symbolName: String {
        switch self {
        case .defective: return "xmark.octagon.fill"
        case .transcoded: return "exclamationmark.triangle.fill"
        case .reencoded, .bandLimited, .belowStatedBitrate: return "exclamationmark.triangle"
        case .inconclusive: return "questionmark.circle"
        case .noLossyTrace: return "checkmark.circle"
        case .lossyAsExpected: return "waveform"
        case .undecodable, .notEstimated: return "xmark.circle"
        case .analysing: return "hourglass"
        case .waiting, .notAnalysed: return "clock"
        case .cancelled: return "stop.circle"
        }
    }

    var tone: ResultTone {
        switch self {
        case .defective, .transcoded: return .negative
        case .reencoded, .bandLimited, .belowStatedBitrate, .inconclusive, .undecodable, .notEstimated: return .caution
        case .noLossyTrace: return .positive
        case .lossyAsExpected, .analysing, .waiting, .cancelled, .notAnalysed: return .neutral
        }
    }

    /// Whether the outcome alone gives a reason to look at the file.
    var needsReview: Bool {
        switch self {
        case .defective, .transcoded, .reencoded, .bandLimited, .belowStatedBitrate, .inconclusive, .undecodable,
             .notEstimated:
            return true
        case .noLossyTrace, .lossyAsExpected, .analysing, .waiting, .cancelled, .notAnalysed: return false
        }
    }

    var explanation: String? {
        switch self {
        case .noLossyTrace:
            return "No trace of a lossy source was found. High-bitrate lossy encodes can look identical, so this is not proof of a lossless origin."
        case .transcoded:
            return "The file is stored losslessly, but its audio carries a trace that only a lossy codec leaves, so it was very likely made from a lossy file."
        case .bandLimited:
            return "The audio stops abruptly, as it does after a lossy encode, but no trace of a codec was found. Some genuine recordings end the same way, and resampling can remove a trace, so compare another copy before replacing the file."
        case .lossyAsExpected:
            return "The file uses a lossy codec, so reduced bandwidth is normal. No sign of an earlier encode was found, which does not rule one out."
        case .reencoded:
            return "The audio carries the block pattern of a lossy encode made before this file's own, so it was very likely compressed at least twice."
        case .belowStatedBitrate:
            return "The audio stops well below where an encode at the stated bitrate normally does. It may have been re-encoded from a lower bitrate, or the encoder or the master may have used a lower cutoff."
        case .defective:
            return "The full-stream check found a defect, so no spectral verdict is given. See Integrity."
        case .inconclusive:
            return "The measurements do not separate a lossless source from a lossy one for this file."
        case .undecodable:
            return "The system decoder could not read this file. It may be damaged, or use an encoding macOS does not support."
        case .notEstimated: return "No source estimate could be made."
        case .analysing: return nil
        case .waiting: return "This file is queued in the current batch."
        case .cancelled: return "The analysis was cancelled before this file finished."
        case .notAnalysed: return "Run the analysis to see an estimate."
        }
    }
}

/// How a finding is shown. A stream the system decoder cannot read may still
/// be valid, so it is shown as a caution and not called a defect, although it
/// is graded as one.
extension IntegrityFinding {
    nonisolated var heading: String { kind == .unreadable ? title : "\(severity.label): \(title)" }
    nonisolated var symbolName: String { kind == .unreadable ? "xmark.circle" : severity.symbolName }
    nonisolated var tone: ResultTone { kind == .unreadable ? .caution : severity.tone }
}

/// What the Integrity column shows: the worst finding, or whether the
/// full-stream checks ran at all.
nonisolated enum IntegritySummary: Equatable, Comparable {
    case notChecked
    case clear
    case finding(IntegrityFinding)

    init(_ evidence: StreamIntegrityEvidence?) {
        guard let evidence else {
            self = .notChecked
            return
        }
        // Findings are listed most severe first.
        if let worst = evidence.findings.first {
            self = .finding(worst)
        } else {
            self = evidence.ranToCompletion ? .clear : .notChecked
        }
    }

    private var rank: Int {
        switch self {
        case .notChecked: return 0
        case .clear: return 1
        case .finding(let finding): return 2 + finding.severity.rawValue
        }
    }

    /// Worst first; findings of one severity are grouped by name.
    static func < (lhs: IntegritySummary, rhs: IntegritySummary) -> Bool {
        lhs.rank == rhs.rank ? lhs.label < rhs.label : lhs.rank > rhs.rank
    }

    var label: String {
        switch self {
        case .notChecked: return "Not checked"
        case .clear: return "Clear"
        case .finding(let finding): return finding.title
        }
    }

    /// The label for the table, where a narrow column would cut off the longest.
    var shortLabel: String {
        label == IntegrityFinding.sustainedPeaksTitle ? "Sustained peaks" : label
    }

    /// The detail, after the full label where the table shortens it.
    var tooltip: String { shortLabel == label ? detail : "\(label). \(detail)" }

    /// The label with the severity of a finding, as the inspector words it.
    var heading: String {
        if case .finding(let finding) = self { return finding.heading }
        return label
    }

    var detail: String {
        switch self {
        case .notChecked: return "The full-stream checks have not run to completion"
        case .clear: return "No issues found in the full stream"
        case .finding(let finding) where finding.kind == .unreadable: return finding.detail
        case .finding(let finding): return "\(finding.severity.label): \(finding.summary)"
        }
    }

    var symbolName: String {
        switch self {
        case .notChecked: return "minus.circle"
        case .clear: return "checkmark.circle"
        case .finding(let finding): return finding.symbolName
        }
    }

    var tone: ResultTone {
        switch self {
        case .notChecked: return .neutral
        case .clear: return .positive
        case .finding(let finding): return finding.tone
        }
    }
}

/// Which verdicts the table shows.
nonisolated enum VerdictFilter: CaseIterable, Sendable {
    case all, transcoded, reencoded, bandLimited, belowStatedBitrate, defective, inconclusive, noLossyTrace, lossyAsExpected, notAnalysable, unfinished

    /// Nil for the filters that cover more than one outcome.
    private var outcome: ResultOutcome? {
        switch self {
        case .all, .notAnalysable, .unfinished: return nil
        case .transcoded: return .transcoded
        case .reencoded: return .reencoded
        case .bandLimited: return .bandLimited
        case .belowStatedBitrate: return .belowStatedBitrate
        case .defective: return .defective
        case .inconclusive: return .inconclusive
        case .noLossyTrace: return .noLossyTrace
        case .lossyAsExpected: return .lossyAsExpected
        }
    }

    var label: String {
        switch self {
        case .all: return "All Verdicts"
        case .notAnalysable: return "Could not analyse"
        case .unfinished: return "No result yet"
        default: return outcome?.label ?? ""
        }
    }

    func includes(_ candidate: ResultOutcome) -> Bool {
        switch self {
        case .all: return true
        case .notAnalysable: return candidate == .undecodable || candidate == .notEstimated
        case .unfinished: return [.analysing, .waiting, .cancelled, .notAnalysed].contains(candidate)
        default: return outcome == candidate
        }
    }
}

/// Which integrity results the table shows, by the worst finding.
nonisolated enum IntegrityFilter: CaseIterable, Sendable {
    case all, issues, notes, clear, notChecked

    var label: String {
        switch self {
        case .all: return "All Integrity Results"
        case .issues: return "Defects and Warnings"
        case .notes: return "Information Only"
        case .clear: return IntegritySummary.clear.label
        case .notChecked: return IntegritySummary.notChecked.label
        }
    }

    func includes(_ summary: IntegritySummary) -> Bool {
        switch (self, summary) {
        case (.all, _), (.clear, .clear), (.notChecked, .notChecked): return true
        case (.issues, .finding(let finding)): return finding.severity >= .warning
        case (.notes, .finding(let finding)): return finding.severity == .info
        default: return false
        }
    }
}

/// The filename search and category filters applied to the table.
nonisolated struct ResultFilter: Equatable, Sendable {
    var searchText = ""
    /// Every file with something to look at, by verdict or by integrity.
    var needsReview = false
    var verdict = VerdictFilter.all
    var integrity = IntegrityFilter.all

    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    var hasCategoryFilter: Bool { needsReview || verdict != .all || integrity != .all }
    var isActive: Bool { hasCategoryFilter || !query.isEmpty }

    var categoryDescription: String {
        let active = [needsReview ? "Needs Review" : nil, verdict == .all ? nil : verdict.label, integrity == .all ? nil : integrity.label]
        return hasCategoryFilter ? active.compactMap { $0 }.joined(separator: ", ") : "Off"
    }

    /// Integrity is worked out only when a filter asks for it, since grading
    /// findings costs more than the other checks.
    func includes(
        fileName: String, folder: String = "", tags: String = "", outcome: ResultOutcome,
        integrity summary: @autoclosure () -> IntegritySummary
    ) -> Bool {
        verdict.includes(outcome)
            && (query.isEmpty || [fileName, folder, tags].contains { $0.localizedStandardContains(query) })
            && (integrity == .all || integrity.includes(summary()))
            && (!needsReview || outcome.needsReview || IntegrityFilter.issues.includes(summary()))
    }
}

/// How many of the selected files have each verdict and integrity result.
nonisolated struct SelectionSummary {
    nonisolated struct Count: Equatable, Identifiable {
        let label: String
        let symbolName: String
        let tone: ResultTone
        let files: Int

        var id: String { label }
    }

    /// Both in the order the table sorts them, files needing attention first.
    let verdicts: [Count]
    let integrity: [Count]

    @MainActor
    init(results: [ValidationResult]) {
        self.init(outcomes: results.map(\.outcome), integrity: results.map(\.integrity))
    }

    init(outcomes: [ResultOutcome], integrity summaries: [IntegritySummary]) {
        verdicts = BatchSummary(outcomes: outcomes, visibleCount: outcomes.count).counts.map {
            Count(label: $0.outcome.label, symbolName: $0.outcome.symbolName, tone: $0.outcome.tone, files: $0.count)
        }
        // The same finding can be a warning in one file and a note in another,
        // so the heading, which names the severity, tells them apart.
        integrity = Dictionary(grouping: summaries, by: \.heading)
            .compactMap { heading, group in group.first.map { (heading, $0, group.count) } }
            .sorted { $0.1 < $1.1 }
            .map { Count(label: $0, symbolName: $1.symbolName, tone: $1.tone, files: $2) }
    }
}

/// Totals for the whole list, with how many files the filter shows.
nonisolated struct BatchSummary {
    let total: Int
    let visible: Int
    /// Outcomes present, those needing attention first.
    let counts: [(outcome: ResultOutcome, count: Int)]

    init(outcomes: [ResultOutcome], visibleCount: Int) {
        total = outcomes.count
        visible = visibleCount
        counts = Dictionary(grouping: outcomes, by: { $0 })
            .map { (outcome: $0.key, count: $0.value.count) }
            .sorted { $0.outcome < $1.outcome }
    }

    static func files(_ count: Int) -> String { count == 1 ? "1 file" : "\(count) files" }

    var countText: String {
        visible == total ? Self.files(total) : "Showing \(visible) of \(Self.files(total))"
    }

    /// The count, then up to `limit` outcomes: "12 files: 1 defective, 2 inconclusive".
    /// The outcomes always cover the whole list, which the text says while a
    /// filter hides part of it.
    func text(limit: Int? = nil) -> String {
        let shown = counts.prefix(limit ?? counts.count)
        guard !shown.isEmpty else { return countText }
        let parts = shown.map { "\($0.count) \($0.outcome.label.lowercased())" }
        return countText + (visible == total ? ": " : " · Whole list: ") + parts.joined(separator: ", ") + (shown.count < counts.count ? "…" : "")
    }
}

/// Spectrogram work, reported apart from the batch.
nonisolated enum SpectrogramStatus: Equatable, Sendable {
    case rendering(fileNames: [String])
    case failed(fileName: String, message: String)

    var text: String {
        switch self {
        case .rendering(let names):
            return names.count == 1 ? "Drawing spectrogram of \(names[0])…" : "Drawing \(names.count) spectrograms…"
        case .failed(let name, let message):
            return "No spectrogram for \(name): \(message)"
        }
    }
}

private enum AnalyzerError: LocalizedError {
    case invalidSampleRate
    case bufferCreationFailed
    case noAudioData
    case unsupportedPCMFormat
    case insufficientSamples
    case fftSetupFailed
    case multipleOggStreams
    case cannotCopyStream

    var errorDescription: String? {
        switch self {
        case .multipleOggStreams:
            return "The Ogg file holds more than one FLAC stream"
        case .cannotCopyStream:
            return "The audio could not be copied to a temporary file; the disk may be full"
        case .invalidSampleRate:
            return "Unsupported sample rate."
        case .bufferCreationFailed:
            return "Failed to allocate audio buffer."
        case .noAudioData:
            return "No audio data could be read."
        case .unsupportedPCMFormat:
            return "Unsupported PCM format."
        case .insufficientSamples:
            return "Not enough samples for FFT analysis."
        case .fftSetupFailed:
            return "Failed to initialize FFT engine."
        }
    }
}

nonisolated struct RunResult: Sendable {
    let success: Bool
    let actualBitrate: String
    let frequency: String
    let confidence: String
    let analysisStatus: String
    let reportedBitrate: String
    let bitrateMode: String
    let features: AnalysisFeatures?
    let cutoffHz: Double?
    let verdict: AnalysisVerdict?
    let technicalEvidence: StreamIntegrityEvidence?
    /// Typed properties the file declares; nil when it could not be opened.
    let stream: StreamProperties?
    /// Typed source estimate behind `actualBitrate`; nil without analysis.
    let source: SourceEstimate?
    /// Frequencies measured from the audio; nil without analysis.
    let bandwidth: DetectedBandwidth?
    /// Frame grids of lossy encodes; nil without analysis.
    let encodeTrace: EncodeTraceEvidence?
    /// The highest steep drop, whether or not it matches a bitrate tier.
    let codecWall: CodecWall?

    init(
        success: Bool,
        actualBitrate: String,
        frequency: String,
        confidence: String,
        analysisStatus: String,
        reportedBitrate: String,
        bitrateMode: String,
        features: AnalysisFeatures?,
        cutoffHz: Double?,
        verdict: AnalysisVerdict?,
        technicalEvidence: StreamIntegrityEvidence? = nil,
        stream: StreamProperties? = nil,
        source: SourceEstimate? = nil,
        bandwidth: DetectedBandwidth? = nil,
        encodeTrace: EncodeTraceEvidence? = nil,
        codecWall: CodecWall? = nil
    ) {
        self.success = success
        self.actualBitrate = actualBitrate
        self.frequency = frequency
        self.confidence = confidence
        self.analysisStatus = analysisStatus
        self.reportedBitrate = reportedBitrate
        self.bitrateMode = bitrateMode
        self.features = features
        self.cutoffHz = cutoffHz
        self.verdict = verdict
        self.technicalEvidence = technicalEvidence
        self.stream = stream
        self.source = source
        self.bandwidth = bandwidth
        self.encodeTrace = encodeTrace
        self.codecWall = codecWall
    }

    /// The estimate, only where the verdict stands behind it. An inconclusive
    /// or defective file, one judged by its bandwidth alone, or a lossy one
    /// with too little evidence, has none.
    var supportedSource: SourceEstimate? {
        guard source != .unknown else { return nil }
        switch verdict {
        case .likelyAuthentic, .likelyTranscoded, .lossyAsExpected(estimatedSource: .some): return source
        default: return nil
        }
    }

    var bitrateComparison: BitrateComparison? { BitrateComparison(stream: stream, wallHz: codecWall?.hz) }

    /// The codec of an encode made before a lossy file's own.
    var earlierEncode: SourceCodec? {
        guard let codec = stream?.codec, !codec.isLossless else { return nil }
        return encodeTrace?.earlierCodec(in: codec)
    }

    /// Integrity findings from the full-stream pass, most severe first. Empty
    /// when the pass did not run.
    var integrityFindings: [IntegrityFinding] {
        technicalEvidence?.findings ?? []
    }
}

/// Everything the detail inspector shows for one result, as display text.
/// It restates the typed result and derives no new conclusion from it.
nonisolated struct ResultInspection {
    nonisolated struct Row: Equatable, Identifiable {
        let label: String
        let value: String
        /// Secondary text under the label.
        var note: String? = nil

        var id: String { label }
    }

    let headline: String
    let explanation: String?
    let symbolName: String
    let tone: ResultTone
    let source: [Row]
    /// Shown when there are no findings to list, or the checks did not run.
    let integrityStatus: String?
    let findings: [IntegrityFinding]
    let levels: [Row]
    let stream: [Row]
    let bandwidth: [Row]
    let evidence: [Row]
    let tags: [Row]

    @MainActor
    init(result: ValidationResult) {
        self.init(
            state: result.state,
            status: result.analysisStatus,
            // A failed analysis may not have read the stream; the import did.
            stream: result.analysis?.stream ?? result.stream,
            analysis: result.analysis,
            location: result.fileURL.deletingLastPathComponent().path,
            tags: result.tags
        )
    }

    init(
        state: ValidationState, status: String, stream: StreamProperties?, analysis: RunResult?,
        location: String? = nil, tags: MusicTags = MusicTags()
    ) {
        let outcome = ResultOutcome(state: state, analysis: analysis)
        headline = outcome.label
        explanation = Self.explanation(outcome, status: status, analysis: analysis)
        symbolName = outcome.symbolName
        tone = outcome.tone

        source = Self.sourceRows(analysis)
        findings = analysis?.integrityFindings ?? []
        if let technical = analysis?.technicalEvidence {
            if technical.cancelled {
                integrityStatus = "The full-stream check was cancelled."
            } else if findings.isEmpty, !technical.ranToCompletion {
                integrityStatus = "Not fully checked. The MP3 frame check could not run."
            } else {
                integrityStatus = findings.isEmpty ? "No issues found in the full stream." : nil
            }
        } else {
            integrityStatus = analysis == nil
                ? "Not checked yet."
                : "Not checked. Full-stream technical checks were off or could not run."
        }
        levels = Self.levelRows(analysis?.technicalEvidence)
        self.stream = Self.streamRows(stream) + (location.map { [Row(label: "Location", value: $0)] } ?? [])
        bandwidth = Self.bandwidthRows(analysis?.bandwidth)
        evidence = Self.evidenceRows(analysis?.features)
        self.tags = Self.tagRows(tags)
    }

    /// The general explanation, plus what is specific to this file when the
    /// short headline leaves it out.
    static func explanation(_ outcome: ResultOutcome, status: String, analysis: RunResult?) -> String? {
        let specific: String?
        switch (outcome, analysis?.verdict) {
        case (_, .inconclusive(let reason)):
            // Engine reasons repeat the headline before a dash.
            specific = reason.map { $0.replacingOccurrences(of: "Inconclusive — ", with: "") }
        case (.notEstimated, nil):
            specific = status
        default:
            specific = nil
        }
        guard let specific, !specific.isEmpty else { return outcome.explanation }
        let sentence = specific.prefix(1).uppercased() + specific.dropFirst()
        let ending = sentence.hasSuffix(".") ? "" : "."
        return [sentence + ending, outcome.explanation].compactMap { $0 }.joined(separator: " ")
    }

    // MARK: Sections

    static let scoreNote = "Strength of the estimate, not the chance it is right"

    static func score(_ percent: Int) -> String { "\(percent) / 100" }

    /// The Estimated Source wording. A lossless estimate says only that no
    /// lossy source was found.
    static func text(_ source: SourceEstimate?) -> String {
        switch source {
        case nil, .unknown: return "Unclear"
        case .lossless: return "None found"
        case .codecOnly: return "\(source?.label ?? "") (bitrate unclear)"
        case .lossy(let source): return source.label
        }
    }

    /// The same for the table, where a narrow column would cut off the longer
    /// wording.
    static func shortText(_ source: SourceEstimate?) -> String {
        if case .codecOnly = source { return "\(source?.label ?? "") · unclear" }
        return text(source)
    }

    private static func tagRows(_ tags: MusicTags) -> [Row] {
        [
            ("Title", tags.title), ("Artist", tags.artist), ("Album", tags.album),
            // Says nothing new when it only repeats the artist.
            ("Album artist", tags.albumArtist == tags.artist ? nil : tags.albumArtist),
            ("Track", tags.track), ("Disc", tags.disc), ("Year", tags.year),
        ]
        .compactMap { label, value in value.map { Row(label: label, value: $0) } }
    }

    private static func sourceRows(_ analysis: RunResult?) -> [Row] {
        guard let analysis, let source = analysis.source else { return [] }
        let isSupported = analysis.supportedSource != nil
        var rows = [
            !isSupported && source.lossySource != nil
                ? Row(label: "Closest match", value: text(source), note: "Not conclusive")
                : Row(
                    label: "Source",
                    value: analysis.supportedSource == .lossless ? "No lossy source found" : text(analysis.supportedSource)
                )
        ]
        if let lossy = source.lossySource {
            rows.append(Row(label: "Codec", value: name(lossy.codec), note: basisNote(lossy.codecBasis)))
            rows.append(Row(label: "Estimate based on", value: name(lossy.tierBasis)))
            if let hz = lossy.evidenceHz, hz > 0 {
                rows.append(Row(label: "Measured at", value: kHz(hz)))
            }
        }
        if case .codecOnly(let codec) = source {
            rows.append(Row(label: "Codec", value: name(codec), note: basisNote(.signal)))
        }
        if let earlier = analysis.earlierEncode {
            rows.append(Row(label: "Earlier encode", value: name(earlier), note: basisNote(.signal)))
        }
        if let comparison = analysis.bitrateComparison {
            rows.append(Row(label: "Against stated bitrate", value: comparison.label))
        }
        if isSupported, let percent = Int(analysis.confidence.prefix { $0.isNumber }) {
            rows.append(Row(label: "Confidence score", value: score(percent), note: scoreNote))
        }
        return rows
    }

    private static func levelRows(_ evidence: StreamIntegrityEvidence?) -> [Row] {
        guard let evidence, !evidence.cancelled, evidence.decodedFrames > 0 else { return [] }
        var rows: [Row] = []
        let clampNote = evidence.peaksAreLowerBounds ? "The MP3 decoder clamps at full scale" : nil
        if let peak = evidence.samplePeakDBFS {
            rows.append(Row(
                label: "Sample peak",
                value: String(format: "%@%.1f dBFS", evidence.peaksAreLowerBounds ? "≥ " : "", peak),
                note: clampNote
            ))
        }
        if let truePeak = evidence.truePeakText {
            rows.append(Row(label: "True peak", value: truePeak))
        }
        rows.append(Row(
            label: "Clipped time",
            value: String(format: "%.2f%%", evidence.clippedTimeFraction * 100),
            note: "Share of 50 ms blocks with clipping"
        ))
        rows.append(Row(label: "Longest silence", value: String(format: "%.1f s", evidence.longestSilenceSeconds)))
        return rows
    }

    private static func streamRows(_ stream: StreamProperties?) -> [Row] {
        guard let stream else { return [] }
        var rows: [Row] = []
        if let container = stream.containerTypeID {
            rows.append(Row(label: "Container", value: containerName(container)))
        }
        if let codec = stream.codec {
            rows.append(Row(label: "Codec", value: name(codec)))
        }
        if let rate = stream.sampleRateHz, rate > 0 {
            rows.append(Row(label: "Sample rate", value: sampleRate(rate)))
        }
        if let channels = stream.channelCount, channels > 0 {
            rows.append(Row(label: "Channels", value: channels == 1 ? "Mono" : channels == 2 ? "Stereo" : "\(channels)"))
        }
        if let depth = stream.bitDepth {
            rows.append(Row(label: "Bit depth", value: bitDepth(depth)))
        }
        if let seconds = stream.durationSeconds {
            rows.append(Row(label: "Duration", value: duration(seconds)))
        }
        if let average = stream.averageBitrateBps {
            rows.append(Row(label: "Average bitrate", value: kbps(average)))
        }
        if let pcm = stream.pcmDataRateBps, stream.codec != .linearPCM {
            rows.append(Row(label: "Uncompressed rate", value: kbps(pcm)))
        }
        if let claimed = stream.claimedBitrateBps {
            rows.append(Row(
                label: "Stated bitrate",
                value: kbps(Double(claimed)),
                note: stream.claimedBitrateSource.map(claimNote)
            ))
        }
        if let encoder = stream.encoder {
            rows.append(Row(
                label: "Encoder", value: encoder.name,
                note: encoder.lowpassHz.map { "States a \(kHz($0)) low-pass" }
            ))
        }
        if let mode = name(stream.rateControl) {
            rows.append(Row(label: "Bitrate mode", value: mode))
        }
        return rows
    }

    private static func bandwidthRows(_ bandwidth: DetectedBandwidth?) -> [Row] {
        guard let bandwidth else { return [] }
        var rows = [
            Row(label: "Cutoff", value: kHz(bandwidth.fusedCutoffHz)),
            Row(label: "Highest possible", value: kHz(bandwidth.nyquistHz), note: "Half the sample rate"),
        ]
        func add(_ label: String, _ hz: Double?, _ note: String? = nil) {
            guard let hz, hz > 0 else { return }
            rows.append(Row(label: label, value: kHz(hz), note: note))
        }
        add("Band edge", bandwidth.losslessEdgeHz, "Where content meets the noise floor")
        // Without an abrupt shelf the low-pass estimate is the band edge itself.
        if bandwidth.codecLowpassHz != bandwidth.losslessEdgeHz {
            add("Abrupt shelf", bandwidth.codecLowpassHz, "A steep drop typical of a codec low-pass")
        }
        add("Loud-frame edge", bandwidth.transientUpperEdgeHz)
        add("SBR crossover", bandwidth.sbrCrossoverHz, "Content above it is synthesised")
        add("Opus intensity start", bandwidth.opusIntensityStartHz, "Channels share one shape above it")
        return rows
    }

    private static func evidenceRows(_ features: AnalysisFeatures?) -> [Row] {
        guard let features else { return [] }
        func khz(_ value: Double) -> String { kHz(value * 1_000) }
        func percent(_ value: Double) -> String { String(format: "%.0f%%", value * 100) }
        return [
            Row(label: "Gradient cutoff", value: khz(features.gradientCutoffKHz)),
            Row(label: "Energy cutoff", value: khz(features.energyCutoffKHz)),
            Row(label: "Noise-floor cutoff", value: khz(features.noiseFloorCutoffKHz)),
            Row(label: "Method agreement", value: percent(features.cutoffAgreement)),
            Row(
                label: "Cutoff over time",
                value: String(format: "%.1f–%.1f kHz", features.temporalCutoffP10KHz, features.temporalCutoffP90KHz),
                note: "10th to 90th percentile"
            ),
            Row(label: "Shelf persistence", value: percent(features.temporalShelfPersistence)),
            Row(label: "Stability", value: percent(features.stability)),
            Row(label: "Evidence score", value: score(Int((features.evidenceConfidence * 100).rounded()))),
            Row(label: "Classification score", value: score(Int((features.classificationConfidence * 100).rounded()))),
        ]
    }

    // MARK: Names and formatting

    static func sampleRate(_ hz: Double) -> String { String(format: "%g kHz", hz / 1_000) }
    static func bitDepth(_ depth: DeclaredBitDepth) -> String { "\(depth.bits)-bit\(depth.isFloat ? " float" : "")" }
    private static func kHz(_ hz: Double) -> String { String(format: "%.1f kHz", hz / 1_000) }
    private static func kbps(_ bps: Double) -> String { String(format: "%.0f kbps", bps / 1_000) }

    static func duration(_ seconds: Double) -> String {
        // Whole tenths first, so 59.97 s reads 1:00.0 rather than 0:60.0.
        let tenths = Int((seconds * 10).rounded())
        let (hours, minutes) = (tenths / 36_000, tenths / 600 % 60)
        let rest = String(format: "%02d.%d", tenths / 10 % 60, tenths % 10)
        return hours > 0 ? String(format: "%d:%02d:", hours, minutes) + rest : "\(minutes):" + rest
    }

    static func containerName(_ typeID: UInt32) -> String {
        switch typeID {
        case kAudioFileWAVEType: return "WAV"
        case kAudioFileAIFFType: return "AIFF"
        case kAudioFileAIFCType: return "AIFF-C"
        case kAudioFileM4AType: return "M4A"
        case kAudioFileMPEG4Type: return "MP4"
        case kAudioFileCAFType: return "CAF"
        case kAudioFileFLACType: return "FLAC"
        case kAudioFileMP3Type: return "MP3"
        case kAudioFileAAC_ADTSType: return "ADTS"
        default: return StreamProperties.fourCharacterCode(typeID).trimmingCharacters(in: .whitespaces)
        }
    }

    static func name(_ codec: StreamCodec) -> String {
        switch codec {
        case .linearPCM: return "PCM"
        case .appleLossless: return "Apple Lossless"
        case .flac: return "FLAC"
        case .mp3: return "MP3"
        case .aacLC: return "AAC-LC"
        case .heAACv1: return "HE-AAC v1"
        case .heAACv2: return "HE-AAC v2"
        case .opus: return "Opus"
        case .other(let formatID):
            return StreamProperties.fourCharacterCode(formatID).trimmingCharacters(in: .whitespaces)
        }
    }

    private static func name(_ codec: SourceCodec) -> String {
        switch codec {
        case .unknown: return "Not identified"
        case .mp3: return "MP3"
        case .aac: return "AAC"
        case .opus: return "Opus"
        case .heAAC: return "HE-AAC"
        case .heAACv1: return "HE-AAC v1"
        case .heAACv2: return "HE-AAC v2"
        }
    }

    private static func basisNote(_ basis: SourceCodecBasis) -> String {
        switch basis {
        case .stream: return "The file's own codec"
        case .signal: return "Signature found in the audio"
        case .none: return "Bandwidth alone cannot name it"
        }
    }

    private static func name(_ basis: SourceTierBasis) -> String {
        switch basis {
        case .cutoff(.mp3Reference): return "Cutoff, MP3 scale"
        case .cutoff(.aac): return "Cutoff, AAC scale"
        case .sbrCrossover: return "SBR crossover"
        case .opusIntensityStereo: return "Opus stereo layout"
        case .codedValues: return "Encoder's coded values"
        }
    }

    private static func claimNote(_ source: ClaimedBitrateSource) -> String {
        switch source {
        case .mpeg4DecoderConfig: return "From the AAC decoder settings"
        case .mpegInfoTaggedStream: return "From a stream marked constant"
        case .mpegFirstFrame: return "From the first frame only"
        }
    }

    private static func name(_ control: RateControl) -> String? {
        switch control {
        // The codec row already says so.
        case .pcm, .lossless, .unknown: return nil
        case .constant: return "Constant"
        case .constantOrAverage: return "Constant or average"
        case .variable: return "Variable"
        }
    }
}

nonisolated struct AnalysisFeatures: Sendable {
    let cutoffKHz: Double
    let gradientCutoffKHz: Double
    let energyCutoffKHz: Double
    let noiseFloorCutoffKHz: Double
    let cutoffSpreadKHz: Double
    let cutoffMeanDeviationKHz: Double
    let cutoffAgreement: Double
    let temporalCutoffP10KHz: Double
    let temporalCutoffMedianKHz: Double
    let temporalCutoffP90KHz: Double
    let temporalCutoffSpreadKHz: Double
    let temporalShelfPersistence: Double
    let sbrDetected: Bool
    let sbrCrossoverKHz: Double
    let sbrReplicatedBandFraction: Double
    let sbrCorrelationMargin: Double
    let opusIntensityDetected: Bool
    let opusIntensityFraction: Double
    let opusIntensityStartKHz: Double
    let opusEstimatedKbps: Double
    let losslessEdgeKHz: Double
    let edgeWallDropDb: Double
    let transientExceedingFraction: Double
    let transientUpperEdgeKHz: Double
    let cutoffRatio: Double
    let dropScore: Double
    let stability: Double
    let suppressionScore: Double
    let sampleSupport: Double
    let evidenceConfidence: Double
    let classificationConfidence: Double
    let modelConfidence: Double
    let finalConfidence: Double

    var cutoffKHzText: String { Self.format(cutoffKHz) }
    var gradientCutoffKHzText: String { Self.format(gradientCutoffKHz) }
    var energyCutoffKHzText: String { Self.format(energyCutoffKHz) }
    var noiseFloorCutoffKHzText: String { Self.format(noiseFloorCutoffKHz) }
    var cutoffSpreadKHzText: String { Self.format(cutoffSpreadKHz) }
    var cutoffMeanDeviationKHzText: String { Self.format(cutoffMeanDeviationKHz) }
    var cutoffAgreementText: String { Self.format(cutoffAgreement) }
    var temporalCutoffP10KHzText: String { Self.format(temporalCutoffP10KHz) }
    var temporalCutoffMedianKHzText: String { Self.format(temporalCutoffMedianKHz) }
    var temporalCutoffP90KHzText: String { Self.format(temporalCutoffP90KHz) }
    var temporalCutoffSpreadKHzText: String { Self.format(temporalCutoffSpreadKHz) }
    var temporalShelfPersistenceText: String { Self.format(temporalShelfPersistence) }
    var sbrCrossoverKHzText: String { Self.format(sbrCrossoverKHz) }
    var sbrReplicatedBandFractionText: String { Self.format(sbrReplicatedBandFraction) }
    var sbrCorrelationMarginText: String { Self.format(sbrCorrelationMargin) }
    var opusIntensityFractionText: String { Self.format(opusIntensityFraction) }
    var opusIntensityStartKHzText: String { Self.format(opusIntensityStartKHz) }
    var opusEstimatedKbpsText: String { Self.format(opusEstimatedKbps) }
    var losslessEdgeKHzText: String { Self.format(losslessEdgeKHz) }
    var edgeWallDropDbText: String { Self.format(edgeWallDropDb) }
    var transientExceedingFractionText: String { Self.format(transientExceedingFraction) }
    var transientUpperEdgeKHzText: String { Self.format(transientUpperEdgeKHz) }
    var cutoffRatioText: String { Self.format(cutoffRatio) }
    var dropScoreText: String { Self.format(dropScore) }
    var stabilityText: String { Self.format(stability) }
    var suppressionScoreText: String { Self.format(suppressionScore) }
    var sampleSupportText: String { Self.format(sampleSupport) }
    var evidenceConfidenceText: String { Self.format(evidenceConfidence) }
    var classificationConfidenceText: String { Self.format(classificationConfidence) }
    var modelConfidenceText: String { Self.format(modelConfidence) }
    var finalConfidenceText: String { Self.format(finalConfidence) }

    private static func format(_ value: Double) -> String {
        String(format: "%.6f", value)
    }
}

nonisolated struct BatchAnalysisOutput: Sendable {
    let file: URL
    let result: RunResult
}

struct TrainingSample {
    let fileURL: URL
    let fileType: String
    let reportedBitrate: String
    let predictedBitrate: String
    let confidenceText: String
    let analysisStatus: String
    let expectedLabel: String
    let expectationType: String
    let isTrainable: Bool
    let isMatch: Bool?
    let features: AnalysisFeatures?
    let technicalEvidence: StreamIntegrityEvidence?
    var stream: StreamProperties? = nil
    var source: SourceEstimate? = nil
    var encodeTrace: EncodeTraceEvidence? = nil
    var codecWall: CodecWall? = nil
}

nonisolated enum TrainingLabelParser {
    static func parse(fileName: String, reportedBitrate: String) -> (label: String, type: String, isTrainable: Bool) {
        let uppercased = fileName.uppercased()
        if uppercased.contains("[CORRUPTED]") {
            return ("corrupted", "corrupted", false)
        }

        if let realTag = realBitrateTag(from: uppercased) {
            return (realTag, "real_tag", true)
        }

        if uppercased.contains("[REAL") {
            return ("unparsed_tag", "unknown_tag", false)
        }

        _ = reportedBitrate
        return ("", "unlabelled", false)
    }

    static func normalize(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty || trimmed == "n/a" || trimmed == "unknown" || trimmed == "—" {
            return ""
        }
        if trimmed == "lossless" {
            return "lossless"
        }
        // The leading number, or both ends of a range; any codec name follows.
        let rates = trimmed.prefix { $0.isNumber || $0 == "–" }.split(separator: "–").compactMap { Int($0) }
        guard (1...2).contains(rates.count), rates.allSatisfy({ $0 > 0 }) else {
            return ""
        }
        return rates.map(String.init).joined(separator: "–") + " kbps"
    }

    /// Whether a normalised prediction names the expected bitrate, alone or
    /// within a range.
    static func matches(_ prediction: String, expected: String) -> Bool {
        if prediction == expected { return true }
        func rates(_ label: String) -> [Int] {
            label.prefix { $0.isNumber || $0 == "–" }.split(separator: "–").compactMap { Int($0) }
        }
        let range = rates(prediction)
        guard range.count == 2, let rate = rates(expected).first else { return false }
        return range[0] <= rate && rate <= range[1]
    }

    private static func realBitrateTag(from uppercasedName: String) -> String? {
        guard let matchRange = uppercasedName.range(of: #"\[REAL\s+([0-9]{2,4}|LOSSLESS)\]"#, options: .regularExpression) else {
            return nil
        }
        let fullTag = String(uppercasedName[matchRange])
        if fullTag.contains("LOSSLESS") {
            return "lossless"
        }
        let digits = fullTag.filter { $0.isNumber }
        guard let bitrate = Int(digits), bitrate > 0 else {
            return nil
        }
        return "\(bitrate) kbps"
    }
}

nonisolated struct ValidationResult: Identifiable, Sendable {
    // Worked out once: the table reads these for every row at each update.
    let id: String
    let sortFileName: String
    /// Where the file is, as shown and searched: the path from the folder that
    /// was added, or the name of the enclosing folder.
    let folderText: String
    let sortFolder: String
    let sortArtist: String
    let sortAlbum: String
    /// The tags a search looks through.
    let tagText: String

    /// Read when the file was queued.
    let tags: MusicTags
    let fileURL: URL
    var actualBitrate: String
    var frequency: String
    var confidence: String
    var analysisStatus: String
    var state: ValidationState
    var reportedBitrate: String
    var bitrateMode: String
    var fileType: String
    var cutoffHz: Double?
    /// Stream properties read when the file was queued.
    var stream: StreamProperties?
    /// The complete analysis output; nil until the file has been analysed.
    var analysis: RunResult?

    init(
        fileURL: URL,
        folder: String? = nil,
        tags: MusicTags = MusicTags(),
        actualBitrate: String,
        frequency: String,
        confidence: String,
        analysisStatus: String,
        state: ValidationState,
        reportedBitrate: String,
        bitrateMode: String,
        fileType: String,
        cutoffHz: Double? = nil,
        stream: StreamProperties? = nil,
        analysis: RunResult? = nil
    ) {
        id = fileURL.standardizedFileURL.path
        sortFileName = fileURL.lastPathComponent.lowercased()
        folderText = folder ?? fileURL.deletingLastPathComponent().lastPathComponent
        sortFolder = folderText.lowercased()
        sortArtist = tags.artist?.lowercased() ?? ""
        sortAlbum = tags.album?.lowercased() ?? ""
        tagText = tags.searchText
        self.tags = tags
        self.fileURL = fileURL
        self.actualBitrate = actualBitrate
        self.frequency = frequency
        self.confidence = confidence
        self.analysisStatus = analysisStatus
        self.state = state
        self.reportedBitrate = reportedBitrate
        self.bitrateMode = bitrateMode
        self.fileType = fileType
        self.cutoffHz = cutoffHz
        self.stream = stream
        self.analysis = analysis
    }

    /// Drops the analysis and keeps what the import read.
    mutating func reset(to state: ValidationState, status: String) {
        self.state = state
        actualBitrate = "—"
        frequency = "—"
        confidence = "—"
        analysisStatus = status
        cutoffHz = nil
        analysis = nil
    }

    /// Import reads the stream; a failed analysis may not have.
    var knownStream: StreamProperties? { analysis?.stream ?? stream }

    /// Codec and bitrate, e.g. "MP3 · 320 kbps". The stated bitrate is used
    /// when the stream has one, otherwise the measured average.
    var formatText: String {
        guard let codec = formatSortKey.codec else { return fileType }
        let kbps = formatSortKey.kbps
        return kbps > 0 ? "\(codec) · \(kbps) kbps" : codec
    }

    var formatSortKey: FormatSortKey {
        guard let stream = knownStream, let codec = stream.codec else {
            return FormatSortKey(codec: nil, fallback: fileType, kbps: 0)
        }
        let bps = stream.claimedBitrateBps.map(Double.init) ?? stream.averageBitrateBps ?? 0
        let name: String
        switch codec {
        // PCM says little on its own; the container is what people recognise.
        case .linearPCM: name = stream.containerTypeID.map(ResultInspection.containerName) ?? "PCM"
        case .appleLossless: name = "ALAC"
        default: name = ResultInspection.name(codec)
        }
        return FormatSortKey(codec: name, fallback: fileType, kbps: Int((bps / 1_000).rounded()))
    }

    var sourceText: String {
        guard let analysis, analysis.source != nil else { return "—" }
        return ResultInspection.text(analysis.supportedSource)
    }

    /// `sourceText` as the table shows it.
    var shortSourceText: String {
        guard let analysis, analysis.source != nil else { return "—" }
        return ResultInspection.shortText(analysis.supportedSource)
    }

    /// Format, bitrate, sample rate and bit depth, for the inspector's header.
    var formatDetailText: String {
        var parts = [formatText]
        if let rate = knownStream?.sampleRateHz, rate > 0 { parts.append(ResultInspection.sampleRate(rate)) }
        if let depth = knownStream?.bitDepth { parts.append(ResultInspection.bitDepth(depth)) }
        return parts.joined(separator: " · ")
    }

    /// Orders the column as it reads: no estimate, unclear, lossy by bitrate,
    /// then none found.
    var sourceSortKey: Int {
        guard let analysis, analysis.source != nil else { return -1 }
        switch analysis.supportedSource {
        case nil, .unknown: return 0
        case .codecOnly: return 1
        case .lossy(let source): return source.kbps
        case .lossless: return .max
        }
    }

    var outcome: ResultOutcome { ResultOutcome(state: state, analysis: analysis) }

    /// The verdict in a sentence, as the inspector words it.
    var outcomeDetail: String {
        ResultInspection.explanation(outcome, status: analysisStatus, analysis: analysis) ?? outcome.label
    }

    var integrity: IntegritySummary { IntegritySummary(analysis?.technicalEvidence) }

    var cutoffText: String {
        cutoffHz.map { String(format: "%.1f kHz", $0 / 1_000) } ?? "—"
    }

    var sortCutoffHz: Double { cutoffHz ?? -1 }

    /// The score as "85 / 100", or a dash where the verdict supports no estimate.
    var confidenceText: String {
        sortConfidencePercent < 0 ? "—" : ResultInspection.score(sortConfidencePercent)
    }

    var sortConfidencePercent: Int {
        guard analysis?.supportedSource != nil else { return -1 }
        return Int(confidence.prefix { $0.isNumber }) ?? -1
    }
}

/// Orders the Format column by codec name, then bitrate.
nonisolated struct FormatSortKey: Comparable {
    let codec: String?
    let fallback: String
    let kbps: Int

    static func < (lhs: FormatSortKey, rhs: FormatSortKey) -> Bool {
        (lhs.codec ?? lhs.fallback, lhs.kbps) < (rhs.codec ?? rhs.fallback, rhs.kbps)
    }
}

nonisolated enum ValidationState: Sendable {
    /// Queued, with no analysis requested yet.
    case pending
    /// Part of the current batch, not started.
    case waiting
    case running
    case cancelled
    case done
    case failed

    /// Whether the analysis ran to its end, with or without a verdict.
    var isFinished: Bool { self == .done || self == .failed }
}

#Preview("Result inspector") {
    ResultInspectorView(
        results: [
            ValidationResult(
                fileURL: URL(fileURLWithPath: "/tmp/Example Track.flac"),
                actualBitrate: "128 kbps",
                frequency: "16 kHz (16.0 kHz)",
                confidence: "85%",
                analysisStatus: "Done",
                state: .done,
                reportedBitrate: "900 kbps",
                bitrateMode: "Lossless",
                fileType: "FLAC",
                analysis: RunResult(
                    success: true,
                    actualBitrate: "128 kbps",
                    frequency: "16 kHz (16.0 kHz)",
                    confidence: "85%",
                    analysisStatus: "Done",
                    reportedBitrate: "900 kbps",
                    bitrateMode: "Lossless",
                    features: nil,
                    cutoffHz: 16_000,
                    verdict: .likelyTranscoded(estimatedSource: "128 kbps"),
                    technicalEvidence: StreamIntegrityEvidence(
                        declaredFrames: 9_702_000,
                        decodedFrames: 9_702_000,
                        sampleRate: 44_100,
                        channelCount: 2,
                        clippedSamples: 40_000,
                        longestSilentFrames: 22_050,
                        peakAmplitude: 1,
                        readError: nil,
                        clippedRuns: 6_000,
                        clippedRunSamples: 30_000,
                        truePeakAmplitude: 1.15,
                        truePeakOvers: 9_000,
                        clippedBlocks: 400,
                        totalBlocks: 4_400,
                        longestClippedRunFrames: 40
                    ),
                    stream: StreamProperties(
                        containerTypeID: kAudioFileFLACType,
                        codec: .flac,
                        sampleRateHz: 44_100,
                        channelCount: 2,
                        bitDepth: DeclaredBitDepth(bits: 16, isFloat: false),
                        declaredFrames: 9_702_000,
                        audioDataByteCount: 24_750_000,
                        rateControl: .lossless
                    ),
                    source: .lossy(LossySource(
                        kbps: 128,
                        codec: .unknown,
                        codecBasis: .none,
                        tierBasis: .cutoff(ladder: .mp3Reference),
                        evidenceHz: 16_000
                    )),
                    bandwidth: DetectedBandwidth(
                        fusedCutoffHz: 16_000,
                        nyquistHz: 22_050,
                        losslessEdgeHz: 16_100,
                        codecLowpassHz: 16_000,
                        sbrCrossoverHz: nil,
                        opusIntensityStartHz: nil,
                        transientUpperEdgeHz: nil
                    )
                )
            )
        ],
        showSpectrogram: { _ in },
        showInFinder: { _ in },
        analyse: { _ in },
        canAnalyse: true
    )
    .frame(width: 320, height: 1_150)
}
