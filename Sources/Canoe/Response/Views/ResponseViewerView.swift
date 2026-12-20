import AppKit
import Logging
import Plume
import SwiftUI

struct ResponseViewerView: View {
    /// Shorthand for the response data type (defined on the model).
    typealias BodyLanguage = ResponseModel.BodyLanguage

    /// The request whose response this viewer shows: Copy as cURL needs the
    /// same definition the send path resolved.
    let request: Request

    @Environment(AppStore.self) private var store
    @State private var bodyMode: BodyMode = .pretty
    /// Data type selector (Postman): auto-detect by default; user can pin
    /// JSON/XML/HTML/Text. Only affects Pretty mode rendering.
    @State private var bodyLanguage: BodyLanguage = .auto
    @State private var wordWrap = false
    @State private var responseSection: ResponseSection = .body
    /// Render cache keyed by response + body mode + language: the display
    /// text plus the same render as an attributed string - the find overlay
    /// needs attribute access (match backgrounds) without re-running the
    /// tree-sitter parse per keystroke. `bodyRenderOrder` drives eviction
    /// (oldest first) past `bodyRenderCacheLimit`.
    @State private var bodyRenderCache: [String: BodyRender] = [:]
    @State private var bodyRenderOrder: [String] = []
    /// One-shot per-response results: the Auto-language sniff and the hex
    /// dump are both full-body walks, and redoing either per render (hover
    /// panels, copy acks, find toggles, the data-type dropdown) stalled
    /// large panes. Both compute off the main thread in the `.task(id:)`
    /// modifiers on the detail pane - state is never written during view
    /// evaluation - and the map is capped like the render cache.
    @State private var responseExtras: [UUID: ResponseExtras] = [:]
    @State private var responseExtrasOrder: [UUID] = []
    @State private var saveError: String?
    /// Copy Body's and Copy as cURL's in-place acknowledgements: the glyph
    /// turns into a checkmark for a moment. Same language as every other
    /// copy control in the app (`CopyAcknowledgement`: the code-snippet
    /// pane, the console's Copy action, the License panel, the workspace-ID
    /// card) - a copy that overwrites the pasteboard silently gives the
    /// user nothing to confirm it ran.
    @State private var bodyCopyAck = CopyAcknowledgement()
    @State private var cURLCopyAck = CopyAcknowledgement()
    /// Response-body find (⌘F): query, bar visibility, and which match is
    /// the current one (index into the match list, cycled by ⌘G/⇧⌘G).
    @State private var findVisible = false
    @State private var findQuery = ""
    @State private var findCurrentIndex = 0
    @FocusState private var findFieldFocused: Bool
    /// Find render cache (see bodyContent): keyed by response/mode/query/
    /// current index, so unrelated state changes (word wrap, banner) reuse
    /// it instead of rescanning a 200K body.
    @State private var findMatchRangesKey = ""
    @State private var findMatchRanges: [Range<String.Index>] = []
    /// Per-tab response-history dropdown (Postman's history switcher):
    /// open state only - the entries and the selection live in the store,
    /// keyed by tab, so no per-tab view state is duplicated here.
    @State private var isHistoryPanelOpen = false
    /// Whether the body scroll view has moved away from the top: drives the
    /// toolbar/content hairline (Postman draws the same line once the
    /// content scrolls under the toolbar).
    @State private var isBodyScrolledPastTop = false
    /// Media staging for the Preview pane (audio / video / PDF): the temp
    /// file the player or PDF view reads from, the response it was staged
    /// for (guards against re-staging on task restarts), and whether the
    /// last stage attempt failed. See `stageMediaForPreview`.
    @State private var stagedMediaID: UUID?
    @State private var stagedMediaURL: URL?
    @State private var mediaStageFailed = false
    /// Hover-panel machinery shared by the metrics-row entries (network
    /// chip, time metric, size metric): a panel stays up while its anchor
    /// or itself is under the cursor, and hides after a short grace once
    /// both have left, so crossing the gap does not flicker it away. Only
    /// one panel is ever up - they share the same top-trailing overlay
    /// slot, so showing one replaces any other.
    private enum HoverPanelKind: Equatable {
        case network, size, time
    }

    /// Per-anchor hover flags - independent booleans, because exit/enter
    /// events of adjacent chips can interleave and a single "which anchor"
    /// slot would lose the still-hovered one.
    @State private var networkStatusHovered = false
    @State private var sizeMetricHovered = false
    @State private var timeMetricHovered = false
    /// Which panel (if any) is under the cursor / currently shown. Only
    /// one panel is on screen at a time, so a single slot each is safe.
    @State private var hoveredPanel: HoverPanelKind?
    @State private var visiblePanel: HoverPanelKind?
    @State private var panelHideTask: Task<Void, Never>?
    /// Postman's Test Results "Result type" checkboxes: each checked type
    /// keeps only its rows; an empty set shows the unfiltered list (the
    /// default view).
    @State private var testResultsTypeFilter: Set<TestResultType> = []

    /// The three states a `pm.test` can conclude in (Postman's "Result
    /// type" filter).
    enum TestResultType {
        case passed
        case skipped
        case failed
    }

    /// Max characters rendered in the body pane. Beyond this a single SwiftUI
    /// `Text` becomes sluggish, so the view shows a prefix plus a notice.
    nonisolated private static let bodyDisplayLimit = 200_000

    enum BodyMode: String, CaseIterable, Identifiable {
        case pretty = "Pretty"
        case raw = "Raw"
        case preview = "Preview"
        case hex = "Hex"
        var id: String { rawValue }
    }

    enum ResponseSection: String, CaseIterable, Identifiable {
        // Postman order: Body first and selected by default, then Cookies,
        // then Headers. Test Results only exists on responses the
        // post-response script ran on (the tab is added conditionally).
        case body = "Body"
        case cookies = "Cookies"
        case headers = "Headers"
        case testResults = "Test Results"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 0) {
            // The title bar only exists before the first response arrives:
            // once there is a response the tab bar (status capsule + metrics)
            // becomes the top row, so a "Response" heading would waste a row.
            if store.displayedResponse == nil {
                statusBar
            }
            content
        }
        .background(AppColor.controlBackground)
        // Click-away catcher for the History dropdown: applied first, so it
        // sits under every panel and above the content. It swallows any
        // click outside the panel - the entry button included, so a second
        // press there reads as toggle-close.
        .overlay {
            if isHistoryPanelOpen {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { isHistoryPanelOpen = false }
            }
        }
        // The dropdown anchors under whichever row hosts the History entry:
        // flush leading in the pre-response bar ("History ∨" beside the
        // title), trailing in the response metrics row (the icon button).
        .overlay(alignment: historyPanelAnchor) {
            if isHistoryPanelOpen {
                historyPanel
                    .padding(.top, AppSize.toolbarHeight + AppSpacing.xSmall)
                    .padding(
                        historyPanelAnchor == .topLeading ? .leading : .trailing,
                        AppSpacing.medium
                    )
                    .zIndex(2)
            }
        }
    }

    /// Which edge the dropdown hangs from: the pre-response bar's History
    /// control sits at the leading edge, the response view's at the
    /// trailing metrics.
    private var historyPanelAnchor: Alignment {
        store.displayedResponse == nil ? Alignment.topLeading : Alignment.topTrailing
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if store.isSending {
            LoadingState(message: "Sending request…")
        } else if let error = store.sendError {
            ErrorBanner(message: error) { store.sendError = nil }
                .padding(AppSpacing.medium)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        } else if let response = store.displayedResponse {
            responseDetail(response)
        } else {
            emptyState
        }
    }

    private var emptyState: some View {
        // The system empty state, like the console's and the inspectors':
        // the send shortcut rides in its action slot.
        ContentUnavailableView {
            Label("Send a request to get a response", systemImage: "arrow.up.circle")
        } actions: {
            HStack(spacing: AppSpacing.xSmall) {
                keyChip("⌘")
                keyChip("↩")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func keyChip(_ label: String) -> some View {
        Text(label)
            .font(AppFont.small.weight(.medium))
            .monospaced()
            .foregroundStyle(AppColor.textSecondary)
            .padding(.horizontal, AppSpacing.compact)
            .padding(.vertical, AppSpacing.xxSmall)
            .background(
                RoundedRectangle(cornerRadius: AppRadius.small, style: .continuous)
                    .fill(AppColor.subtleBackground)
            )
    }

    // MARK: - Status bar

    /// Pre-response header: the panel title plus the sending indicator.
    /// Hidden entirely once a response exists - its other content (history
    /// menu, status capsule, metrics) has moved to the tab bar or away.
    private var statusBar: some View {
        HStack(spacing: AppSpacing.medium) {
            // Same title token and band as the Console panel it is stacked
            // with (and as the inspectors' headers).
            Text("Response")
                .font(AppFont.panelTitle)
            // Postman keeps the history entry here too: icon + label +
            // chevron beside the title, same dropdown as the response
            // view's icon button. Available before the first send so the
            // entry point never moves between the two states.
            historyEntryButton(showsLabel: true)
            if store.isSending {
                statusDot
                ProgressView().controlSize(.small)
                Text("Sending…")
                    .font(AppFont.small)
                    .foregroundStyle(AppColor.textSecondary)
            }
            Spacer()
        }
        .panelToolbar(horizontalPadding: AppSpacing.medium)
        .background(AppColor.controlBackground)
    }

    private var statusDot: some View {
        Text("\u{00B7}")
            .font(AppFont.small)
            .foregroundStyle(AppColor.tertiaryText)
    }

    // MARK: - Test Results

    /// Whether the Test Results tab exists for this response: result rows
    /// or console lines from the post-response script's run.
    private func hasScriptResults(_ response: ResponseModel) -> Bool {
        response.scriptResults?.isEmpty == false || response.scriptLogs?.isEmpty == false
    }

    /// The tab's "passed/total" badge; nil when the run only printed to the
    /// console (no `pm.test` rows to count).
    private func scriptResultsBadge(_ response: ResponseModel) -> String? {
        let results = response.scriptResults ?? []
        guard !results.isEmpty else { return nil }
        return "\(results.filter { $0.status == .passed }.count)/\(results.count)"
    }

    private func scriptResultsBadgeColor(_ response: ResponseModel) -> Color {
        let results = response.scriptResults ?? []
        return results.contains { $0.status == .failed } ? AppColor.error : AppColor.success
    }

    /// Filters the results by the checked "Result type" checkboxes: none
    /// checked keeps the unfiltered list.
    private func filteredTestResults(_ all: [ScriptTestResult]) -> [ScriptTestResult] {
        guard !testResultsTypeFilter.isEmpty else { return all }
        return all.filter { testResultsTypeFilter.contains($0.status.resultType) }
    }

    private func toggleResultType(_ type: TestResultType) {
        if testResultsTypeFilter.contains(type) {
            testResultsTypeFilter.remove(type)
        } else {
            testResultsTypeFilter.insert(type)
        }
    }

    /// Postman's Test Results pane: the "Filter results" dropdown with the
    /// three "Result type" checkboxes, one row per `pm.test` outcome (a
    /// status pill + the name, the assertion message under failures), then
    /// the console lines both phases printed.
    private func testResultsPane(_ response: ResponseModel) -> some View {
        let all = response.scriptResults ?? []
        let results = filteredTestResults(all)
        let logs = response.scriptLogs ?? []
        return VStack(spacing: 0) {
            DropdownFieldButton(
                id: "response.test-results.filter",
                label: "Filter results",
                showsSelection: false,
                width: 136
            ) {
                [
                    DropdownRow.action("Result type", isDisabled: true),
                    DropdownRow.action(
                        "Passed",
                        systemImage: testResultsTypeFilter.contains(.passed)
                            ? "checkmark.square.fill" : "square",
                        isSelected: testResultsTypeFilter.contains(.passed)
                    ) {
                        toggleResultType(.passed)
                    },
                    DropdownRow.action(
                        "Skipped",
                        systemImage: testResultsTypeFilter.contains(.skipped)
                            ? "checkmark.square.fill" : "square",
                        isSelected: testResultsTypeFilter.contains(.skipped)
                    ) {
                        toggleResultType(.skipped)
                    },
                    DropdownRow.action(
                        "Failed",
                        systemImage: testResultsTypeFilter.contains(.failed)
                            ? "checkmark.square.fill" : "square",
                        isSelected: testResultsTypeFilter.contains(.failed)
                    ) {
                        toggleResultType(.failed)
                    },
                ]
            }
            .help("Filter the results by type")
            .padding(.horizontal, AppSpacing.medium)
            .padding(.vertical, AppSpacing.xSmall)
            .frame(maxWidth: .infinity, alignment: .leading)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if results.isEmpty {
                        Text(
                            all.isEmpty
                                ? "No test results - add pm.test(...) to the After response script."
                                : "No results match the checked result types."
                        )
                        .font(AppFont.small)
                        .foregroundStyle(AppColor.textSecondary)
                        .padding(.horizontal, AppSpacing.medium)
                        .padding(.vertical, AppSpacing.medium)
                    }
                    ForEach(Array(results.enumerated()), id: \.offset) { _, result in
                        HStack(alignment: .top, spacing: AppSpacing.small) {
                            Text(result.status.resultPillLabel)
                                .font(AppFont.countBadge.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, AppSpacing.small)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: AppRadius.small, style: .continuous)
                                        .fill(result.status.resultPillColor)
                                )
                            VStack(alignment: .leading, spacing: AppSpacing.xxSmall) {
                                Text(result.name)
                                    .font(AppFont.rowTitle)
                                    .foregroundStyle(AppColor.textPrimary)
                                let failure = result.status == .failed ? result.message : nil
                                if let failure, !failure.isEmpty {
                                    Text(failure)
                                        .font(AppFont.monoCaption)
                                        .foregroundStyle(AppColor.error)
                                        .textSelection(.enabled)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, AppSpacing.medium)
                        .padding(.vertical, AppSpacing.xSmall)
                    }
                    if !logs.isEmpty {
                        Divider()
                            .padding(.horizontal, AppSpacing.medium)
                            .padding(.vertical, AppSpacing.xSmall)
                        Text("Console output")
                            .font(AppFont.sectionTitle)
                            .foregroundStyle(AppColor.textSecondary)
                            .padding(.horizontal, AppSpacing.medium)
                            .padding(.bottom, AppSpacing.xSmall)
                        ForEach(Array(logs.enumerated()), id: \.offset) { _, line in
                            HStack(alignment: .top, spacing: AppSpacing.compact) {
                                Image(
                                    systemName: {
                                        switch line.level {
                                        case .log: "text.bubble"
                                        case .warn: "exclamationmark.bubble"
                                        case .error: "xmark.bubble"
                                        }
                                    }()
                                )
                                .font(AppFont.small)
                                .foregroundStyle(
                                    {
                                        switch line.level {
                                        case .log: AppColor.textSecondary
                                        case .warn: AppColor.warning
                                        case .error: AppColor.error
                                        }
                                    }())
                                Text(line.message)
                                    .font(AppFont.monoCaption)
                                    .foregroundStyle(AppColor.textSecondary)
                                    .textSelection(.enabled)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, AppSpacing.medium)
                            .padding(.vertical, AppSpacing.xxSmall)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// One trailing metric in the tab bar ("261 ms"). `onHover` opts a
    /// metric into the hover-panel behavior (the time and size breakdowns);
    /// the pill itself makes the panel discoverable.
    private func statusMetric(
        _ value: String,
        systemImage: String,
        onHover: ((Bool) -> Void)? = nil
    ) -> some View {
        MetricHoverChip(
            onHover: onHover,
            content: {
                Label(value, systemImage: systemImage)
                    .font(AppFont.small)
                    .monospacedDigit()
                    .foregroundStyle(AppColor.textSecondary)
            }
        )
    }

    // MARK: - Response detail (Headers | Body tab bar)

    private func responseDetail(_ response: ResponseModel) -> some View {
        // Pretty-printing and tree-sitter highlighting a large body costs
        // hundreds of ms (measured ~80ms + ~90ms at 2MB, plus layout of the
        // resulting Text). Redoing it on every render - header-filter
        // keystrokes, switching tabs back and forth - is the visible lag, so
        // each response+mode renders once and reuses the result: a cache hit
        // reuses the stored render, a small-body miss computes synchronously
        // so the first paint is correct, and a heavy-body miss defers to the
        // task below (loading state first, compute off the main thread).
        // State is only written from the task, never during view evaluation.
        // Preview mode renders in a player / PDF view / image view and needs
        // no text, so it skips the decode entirely.
        let key = "\(response.id)-\(bodyMode)-\(bodyLanguage)"
        // A text/event-stream body renders as the event log (`EventStreamView`),
        // derived straight from the body + arrival timeline - the text modes'
        // render pipeline (decode, pretty, tree-sitter) would only be a
        // pointless multi-megabyte pass for it.
        let isEventStream = response.isEventStream
        let isPreview = bodyMode == .preview
        let isHex = bodyMode == .hex
        let cached = bodyRenderCache[key]
        let deferred =
            !isEventStream && cached == nil && !isPreview && !isHex
            && response.body.count > Self.syncRenderBodyBytes
        let render: BodyRender?
        if let cached {
            render = cached
        } else if isPreview || isHex || deferred || isEventStream {
            render = nil
        } else {
            // Small bodies compute synchronously: the decode is cheap, and
            // the paint walks run on the main actor over the capped text.
            let display = Self.computeBodyRender(
                response, prettify: bodyMode == .pretty, language: bodyLanguage)
            render = BodyRender(
                display: display,
                attributed: SyntaxHighlight.attributedText(
                    display.text, syntax: display.syntax))
        }
        let display = render?.display ?? BodyDisplay(text: "", totalCount: nil, language: .text)
        let renderedAttributed = render?.attributed ?? AttributedString("")
        return VStack(spacing: 0) {
            sectionBar(response)
            // Same gutter as the request editor's tab bar (labels, underline,
            // divider, content all on one column).
            Divider()
                .padding(.horizontal, AppSpacing.medium)
            if responseSection == .testResults && hasScriptResults(response) {
                testResultsPane(response)
            } else if responseSection == .headers {
                headersPane(response)
            } else if responseSection == .cookies {
                cookiesPane(response)
            } else if isEventStream {
                EventStreamView(response: response)
            } else if isPreview {
                previewContent(response, display: display)
            } else if isHex {
                hexContent(response, display: display)
            } else {
                bodyContent(response, display, attributed: renderedAttributed, renderPending: deferred)
            }
        }
        .task(id: key) {
            // Publish what this frame computed; never recompute it. The body
            // is decoded and pretty-printed once per key, and a second pass
            // here would pay for values already in hand. A task cancelled
            // before it first ran still executes its body, so the stale ones
            // (the id moved on) must not land in the cache.
            guard !Task.isCancelled else { return }
            if bodyRenderCache[key] == nil {
                if !isPreview && !isHex && !isEventStream {
                    if deferred {
                        // The synchronous pipeline would stall the pane; run
                        // it off the main thread and publish when it lands.
                        // A key switch cancels this task, and the cancelled
                        // check drops results for keys that moved on.
                        let prettify = bodyMode == .pretty
                        let language = bodyLanguage
                        let rendered = await Task.detached(priority: .userInitiated) { () -> BodyDisplay in
                            Self.computeBodyRender(
                                response, prettify: prettify, language: language)
                        }.value
                        // Paint after the detached decode: Plume's paint walks
                        // are main-actor isolated, and the input is capped at
                        // `bodyDisplayLimit`, so this stays cheap on the main
                        // thread the decode already paid for.
                        let attributed = SyntaxHighlight.attributedText(
                            rendered.text, syntax: rendered.syntax)
                        if !Task.isCancelled {
                            bodyRenderPublish(
                                key, BodyRender(display: rendered, attributed: attributed))
                        }
                    } else {
                        bodyRenderPublish(
                            key, BodyRender(display: display, attributed: renderedAttributed))
                    }
                }
            }
            // Media previews stream from a staged file, not from `body`
            // (see `stageMediaForPreview`). Runs on every task start so a
            // file removed on disappear is re-staged on reappear, even when
            // the render cache above is already current.
            await stageMediaForPreview(response)
        }
        .task(id: response.id) {
            // One-shot Auto-language sniff (see `responseExtras`): the
            // toolbar label and the data-type dropdown otherwise re-decode
            // the whole body on every render.
            let id = response.id
            if responseExtras[id]?.autoLanguage == nil {
                let resolved = await Task.detached(priority: .userInitiated) {
                    response.resolvedBodyLanguage(.auto)
                }.value
                if !Task.isCancelled {
                    publishResponseExtras(id) { $0.autoLanguage = resolved }
                }
            }
        }
        .task(id: bodyMode == .hex && !isEventStream ? response.id : nil) {
            // One-shot hex dump (see `responseExtras`): keyed on the mode
            // so bodies never viewed as hex never pay for the walk. Runs
            // off the main thread - 5 MB expands to ~327k rows. An event
            // stream never shows hex (its Body pane is the event log), so
            // its multi-megabyte body never gets a dump either.
            let id = response.id
            guard !isEventStream, response.body.count <= Self.maxHexBodyBytes,
                responseExtras[id]?.hexRows == nil
            else { return }
            let body = response.body
            let rows = await Task.detached(priority: .userInitiated) {
                Self.makeHexRows(body)
            }.value
            if !Task.isCancelled {
                publishResponseExtras(id) { $0.hexRows = rows }
            }
        }
        .onChange(of: response.id) { _, _ in
            saveError = nil
            // The acknowledgement belongs to the response it was copied
            // from: a fresh response must not wear a stale checkmark.
            bodyCopyAck.clear()
            cURLCopyAck.clear()
            // The staged media file belongs to the old response; the next
            // preview (if media again) stages its own.
            removeStagedMedia()
            findVisible = false
            findQuery = ""
            findCurrentIndex = 0
            // The dropdown is stale the moment the response under it
            // changes: a pick, or a finished send replacing the newest
            // entry (the store shifts the selection, the menu rows move).
            isHistoryPanelOpen = false
            dismissPanels()

            testResultsTypeFilter = []
            if responseSection == .testResults && !hasScriptResults(response) { responseSection = .body }
        }
        .onDisappear {
            // Stop playback and drop the staged file; a reappear re-stages
            // it (the render task above runs on every task start).
            removeStagedMedia()
        }
        .overlay(alignment: .topTrailing) {
            switch visiblePanel {
            case .network:
                hoverPanel(networkPanel(response), kind: .network)
            case .size:
                hoverPanel(sizePanel(response), kind: .size)
            case .time:
                hoverPanel(timePanel(response), kind: .time)
            case .none:
                EmptyView()
            }
        }
    }

    /// Shared chrome for the hover panels: under the section bar (status
    /// row), clear of the trailing metrics - the anchor that opened the
    /// panel lives there - above other content; hovering the panel itself
    /// keeps it open. The hover tracking wraps ONLY the card: the outer
    /// padding must stay hover-inert, or the panel's frame would reach up
    /// into the metrics row and swallow the neighboring anchors' hover
    /// events (panels could then never hand off to each other).
    private func hoverPanel(_ panel: some View, kind: HoverPanelKind) -> some View {
        panel
            .contentShape(Rectangle())
            .onHover { hovering in
                hoveredPanel = hovering ? kind : nil
                refreshPanel(kind)
            }
            .padding(.top, AppSize.toolbarHeight + AppSpacing.xSmall)
            .padding(.trailing, AppSpacing.small)
            .zIndex(1)
    }

    /// Show the panel for `kind` while its anchor chip or the panel itself
    /// is hovered; hide after the short grace once both have left.
    private func refreshPanel(_ kind: HoverPanelKind) {
        panelHideTask?.cancel()
        if isAnchorHovered(kind) || hoveredPanel == kind {
            visiblePanel = kind
        } else if visiblePanel == kind {
            panelHideTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(AppMotion.hoverHideGrace))
                if !Task.isCancelled, !isAnchorHovered(kind), hoveredPanel != kind, visiblePanel == kind {
                    visiblePanel = nil
                }
            }
        }
    }

    private func isAnchorHovered(_ kind: HoverPanelKind) -> Bool {
        switch kind {
        case .network: networkStatusHovered
        case .size: sizeMetricHovered
        case .time: timeMetricHovered
        }
    }

    private func dismissPanels() {
        panelHideTask?.cancel()
        networkStatusHovered = false
        sizeMetricHovered = false
        timeMetricHovered = false
        hoveredPanel = nil
        visiblePanel = nil
    }

    /// Response tab bar - and the panel's top row while a response exists:
    /// Headers/Body tabs leading, the status capsule and send metrics
    /// (duration, size) trailing, mirroring the old title bar's summary.
    private func sectionBar(_ response: ResponseModel) -> some View {
        HStack(spacing: AppSpacing.large) {
            // Postman order: Body leads, then Cookies, then Headers.
            UnderlineTab(
                title: ResponseSection.body.rawValue,
                count: nil,
                labelInset: 0,
                isSelected: responseSection == .body,
                action: { responseSection = .body }
            )
            UnderlineTab(
                title: ResponseSection.cookies.rawValue,
                count: response.cookies.isEmpty ? nil : response.cookies.count,
                labelInset: 0,
                isSelected: responseSection == .cookies,
                action: { responseSection = .cookies }
            )
            UnderlineTab(
                title: ResponseSection.headers.rawValue,
                count: response.headers.isEmpty ? nil : response.headers.count,
                labelInset: 0,
                isSelected: responseSection == .headers,
                action: { responseSection = .headers }
            )
            // Postman keeps the Test Results tab out of plain sends: it
            // exists once the post-response script produced result rows or
            // console lines. The trailing "1/1" is green while everything
            // passed and the error hue once anything failed.
            if hasScriptResults(response) {
                UnderlineTab(
                    title: ResponseSection.testResults.rawValue,
                    count: nil,
                    countText: scriptResultsBadge(response),
                    countTextColor: scriptResultsBadgeColor(response),
                    labelInset: 0,
                    isSelected: responseSection == .testResults,
                    action: { responseSection = .testResults }
                )
            }
            Spacer()
            HStack(spacing: AppSpacing.small) {
                StatusCapsule(statusCode: response.statusCode, statusText: response.statusText)
                statusDot
                statusMetric(
                    response.formattedDuration, systemImage: "clock",
                    onHover: { hovering in
                        timeMetricHovered = hovering
                        refreshPanel(.time)
                    })
                statusDot
                statusMetric(
                    response.formattedSize, systemImage: "doc",
                    onHover: { hovering in
                        sizeMetricHovered = hovering
                        refreshPanel(.size)
                    })
                statusDot
                networkStatus
                statusDot
                // The history entry closes the metrics row, after the
                // network icon - always present once a response exists (the
                // dropdown's "Current" row alone still answers "what did the
                // tab show before this one?").
                historyEntryButton(showsLabel: false)
            }
        }
        .padding(.horizontal, AppSpacing.medium)
    }

    /// Network details entry in the metrics row - icon only. Not a button:
    /// hovering it reveals the Network details panel (chip wash makes the
    /// affordance visible).
    private var networkStatus: some View {
        MetricHoverChip(
            onHover: { hovering in
                networkStatusHovered = hovering
                refreshPanel(.network)
            },
            content: {
                Image(systemName: "network")
                    .font(AppFont.small)
                    .foregroundStyle(AppColor.textSecondary)
            }
        )
    }

    // MARK: - Response history (per tab)

    /// The History entry point, styled per context like Postman's: an icon
    /// alone leading the response metrics row (a response is on screen),
    /// icon + label + chevron beside the "Response" title in the
    /// pre-response bar. Both open the same dropdown.
    private func historyEntryButton(showsLabel: Bool) -> some View {
        HistoryEntryButton(
            showsLabel: showsLabel,
            isMarked: !store.isViewingLatestResponse,
            isOpen: isHistoryPanelOpen
        ) {
            isHistoryPanelOpen.toggle()
        }
    }

    /// Postman-style per-tab response history: every retained response for
    /// the selected tab, newest first, with the one on screen highlighted.
    /// The top row is the response the viewer shows by default (Postman's
    /// "Current"), so picking it clears the selection (index nil) rather
    /// than pinning "row zero" - keeps isViewingLatestResponse honest.
    private var historyPanel: some View {
        let history = store.responseHistoryForSelectedTab
        let currentID = store.displayedResponse?.id
        return VStack(alignment: .leading, spacing: 0) {
            if history.isEmpty {
                // Reachable only from the pre-response bar, before this
                // tab has ever sent a request.
                Text("Responses sent from this tab will appear here.")
                    .font(AppFont.small)
                    .foregroundStyle(AppColor.textSecondary)
                    .padding(.horizontal, AppSpacing.medium)
                    .padding(.vertical, AppSpacing.small)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(history.enumerated()), id: \.element.id) { index, entry in
                            historyRow(index: index, entry: entry, isCurrent: entry.id == currentID)
                            if index < history.count - 1 {
                                Divider()
                            }
                        }
                    }
                }
                // A handful of rows reads as a menu; the cap keeps 20
                // entries from towering over the pane below the toolbar.
                .frame(maxHeight: 336)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous))
        .frame(width: AppSize.responsePanelWidth, alignment: .leading)
        .popupPanel()
        .onExitCommand { isHistoryPanelOpen = false }
    }

    private func historyRow(index: Int, entry: ResponseModel, isCurrent: Bool) -> some View {
        Button {
            store.selectResponseHistoryEntry(at: index == 0 ? nil : index)
            isHistoryPanelOpen = false
        } label: {
            HStack(spacing: AppSpacing.small) {
                if index == 0 {
                    // Postman's wording: the newest entry is "Current".
                    Text("Current")
                        .font(AppFont.small.weight(.medium))
                        .foregroundStyle(AppColor.textPrimary)
                } else {
                    Text(Self.historyDateLabel(entry.timestamp))
                        .font(AppFont.small)
                        .foregroundStyle(AppColor.textSecondary)
                }
                Spacer(minLength: AppSpacing.medium)
                Text("\(entry.statusCode)")
                    .font(AppFont.small.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(AppColor.statusColor(entry.statusCode))
            }
            .padding(.horizontal, AppSpacing.medium)
            .padding(.vertical, AppSpacing.compact)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                if isCurrent {
                    AppColor.subtleBackground
                        .padding(.horizontal, AppSpacing.xSmall)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickCursor(isEnabled: true)
        .accessibilityLabel(
            index == 0
                ? "Current response"
                : "View response from \(Self.historyDateLabel(entry.timestamp))"
        )
    }

    /// Postman row wording: today collapses to "Today, 10:27 AM"; anything
    /// older reads like "11 Oct 2026, 5:13 PM" (localized templates).
    private static let historyTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("jm")
        return formatter
    }()

    private static let historyDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("dMMM y")
        return formatter
    }()

    private static func historyDateLabel(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return "Today, \(historyTimeFormatter.string(from: date))"
        }
        return "\(historyDayFormatter.string(from: date)), \(historyTimeFormatter.string(from: date))"
    }

    /// Postman-style Network panel: connection details for the displayed
    /// response. Empty sections are omitted. Hover-driven - no close button.
    private func networkPanel(_ response: ResponseModel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: AppSpacing.small) {
                Image(systemName: "network")
                    .foregroundStyle(AppColor.textSecondary)
                Text("Network")
                    .font(AppFont.small.weight(.semibold))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, AppSpacing.medium)
            .padding(.vertical, AppSpacing.small)

            if let network = response.network {
                let connectionRows: [(String, String?)] = [
                    ("HTTP Version", network.httpVersion),
                    ("Redirects", network.redirects > 0 ? "\(network.redirects) followed" : nil),
                    ("Local Address", network.localAddress),
                    ("Remote Address", network.remoteAddress),
                ]
                let tlsRows: [(String, String?)] = [
                    ("TLS Protocol", network.tlsProtocol),
                    ("Cipher Name", network.cipherName),
                ]
                let certRows: [(String, String?)] = [
                    ("Certificate CN", network.certificateCN),
                    ("Issuer CN", network.issuerCN),
                    ("Valid Until", network.formattedValidUntil),
                ]
                let hasConnection = connectionRows.contains { $0.1 != nil }
                let hasTLS = tlsRows.contains { $0.1 != nil }
                let hasCert = certRows.contains { $0.1 != nil }
                if hasConnection {
                    Divider()
                    networkSection(connectionRows)
                }
                if hasTLS {
                    Divider()
                    networkSection(tlsRows)
                }
                if hasCert {
                    Divider()
                    networkSection(certRows)
                }
                if !hasConnection, !hasTLS, !hasCert {
                    Text("No network details captured for this response.")
                        .font(AppFont.emptyStateBody)
                        .foregroundStyle(AppColor.textSecondary)
                        .padding(AppSpacing.medium)
                }
            } else {
                Text("No network details captured for this response.")
                    .font(AppFont.emptyStateBody)
                    .foregroundStyle(AppColor.textSecondary)
                    .padding(AppSpacing.medium)
            }
        }
        // Same measure as the other floating response panels (and the right
        // inspector), so every hover card reads as one family.
        .frame(width: AppSize.responsePanelWidth, alignment: .leading)
        .popupPanel()
    }

    private func networkSection(_ rows: [(String, String?)]) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.small) {
            ForEach(rows, id: \.0) { label, value in
                if let value {
                    HStack(alignment: .firstTextBaseline, spacing: AppSpacing.medium) {
                        Text(label)
                            .foregroundStyle(AppColor.textSecondary)
                            .frame(width: 110, alignment: .leading)
                        Text(value)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .font(AppFont.small)
        .padding(.horizontal, AppSpacing.medium)
        .padding(.vertical, AppSpacing.small)
    }

    /// Postman-style Size panel: the displayed response's byte breakdown -
    /// what came back (headers + body) and what went out. Hover-driven - no
    /// close button.
    private func sizePanel(_ response: ResponseModel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let size = response.size {
                hoverSection(
                    icon: "arrow.down", tint: AppColor.accent, title: "Response Size",
                    total: Int64(size.responseTotal).formattedByteCount,
                    rows: [
                        ("Headers", Int64(size.responseHeaders).formattedByteCount),
                        ("Body", Int64(size.responseBody).formattedByteCount),
                    ]
                )
                Divider()
                hoverSection(
                    icon: "arrow.up", tint: AppColor.accent, title: "Request Size",
                    total: Int64(size.requestTotal).formattedByteCount,
                    rows: [
                        ("Headers", Int64(size.requestHeaders).formattedByteCount),
                        ("Body", Int64(size.requestBody).formattedByteCount),
                    ]
                )
            } else {
                Text("No size details captured for this response.")
                    .font(AppFont.emptyStateBody)
                    .foregroundStyle(AppColor.textSecondary)
                    .padding(AppSpacing.medium)
            }
        }
        .frame(width: AppSize.responsePanelWidth, alignment: .leading)
        .popupPanel()
    }

    /// Chrome DevTools-style Time panel: where the displayed response's
    /// time went - DNS, connection, TLS, upload, wait, download. Hover-
    /// driven - no close button. Absent phases (a reused connection skips
    /// DNS/TCP/TLS) are omitted; the total matches the status bar metric.
    private func timePanel(_ response: ResponseModel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let timing = response.timing {
                let rows: [(String, String)] = [
                    ("DNS Lookup", timing.dns?.formattedPhaseDuration),
                    ("TCP Handshake", timing.tcp?.formattedPhaseDuration),
                    ("TLS Handshake", timing.tls?.formattedPhaseDuration),
                    ("Request Sent", timing.requestSent?.formattedPhaseDuration),
                    ("Waiting (TTFB)", timing.waiting?.formattedPhaseDuration),
                    ("Content Download", timing.download?.formattedPhaseDuration),
                ]
                .compactMap { label, value in value.map { (label, $0) } }
                if rows.isEmpty {
                    Text("No timing phases captured for this response.")
                        .font(AppFont.emptyStateBody)
                        .foregroundStyle(AppColor.textSecondary)
                        .padding(AppSpacing.medium)
                } else {
                    hoverSection(
                        icon: "clock", tint: AppColor.done, title: "Time",
                        total: response.formattedDuration, rows: rows
                    )
                }
            } else {
                Text("No timing details captured for this response.")
                    .font(AppFont.emptyStateBody)
                    .foregroundStyle(AppColor.textSecondary)
                    .padding(AppSpacing.medium)
            }
        }
        .frame(width: AppSize.responsePanelWidth, alignment: .leading)
        .popupPanel()
    }

    /// One hover-panel block (Size, Time): tinted icon chip, title, and
    /// bold total on the first row; the label/value rows indented to align
    /// with the title under it (Postman layout).
    private func hoverSection(
        icon: String, tint: Color, title: String, total: String, rows: [(String, String)]
    ) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.small) {
            HStack(spacing: AppSpacing.small) {
                Image(systemName: icon)
                    .font(AppFont.small.weight(.bold))
                    .foregroundStyle(tint)
                    .frame(width: AppSize.statusChipGlyphBox, height: AppSize.statusChipGlyphBox)
                    .background(
                        RoundedRectangle(cornerRadius: AppRadius.small, style: .continuous)
                            // The shared badge wash, so a status chip here
                            // matches every other tinted chip in the app.
                            .fill(AppColor.badgeBackground(tint))
                    )
                Text(title)
                    .font(AppFont.small.weight(.semibold))
                Spacer(minLength: 0)
                Text(total)
                    .font(AppFont.small.weight(.semibold))
                    .monospacedDigit()
            }
            ForEach(rows, id: \.0) { label, value in
                HStack {
                    Text(label)
                        .foregroundStyle(AppColor.textSecondary)
                        .padding(.leading, AppSize.statusChipGlyphBox + AppSpacing.small)
                    Spacer(minLength: 0)
                    Text(value)
                        .monospacedDigit()
                        .foregroundStyle(AppColor.textSecondary)
                }
            }
        }
        .font(AppFont.small)
        .padding(.horizontal, AppSpacing.medium)
        .padding(.vertical, AppSpacing.small)
    }

    /// Find's resolved state for the body text: the match list and the
    /// current one. Grouped so the body render hands one value around
    /// instead of three parallel parameters.
    private struct BodyFindState {
        let matchRanges: [Range<String.Index>]
        let currentIndex: Int?

        var matchCount: Int { matchRanges.count }

        /// The current match as an NSRange in the display text (String and
        /// NSRange index spaces must stay in step), or nil when find is
        /// idle or has no matches.
        func revealIndex(in text: String) -> NSRange? {
            guard let currentIndex, matchRanges.indices.contains(currentIndex) else {
                return nil
            }
            return NSRange(matchRanges[currentIndex], in: text)
        }
    }

    private func bodyContent(
        _ response: ResponseModel, _ display: BodyDisplay,
        attributed: AttributedString, renderPending: Bool
    ) -> some View {
        // Find state resolves here (the display text lives in this scope):
        // the render swaps to the match-highlighted variant only while the
        // bar is open with a query - the cached no-find render stays the
        // default path for large bodies.
        let findActive = findVisible && !findQuery.isEmpty
        // Language is part of the key: the data-type selector changes the
        // display text (pretty-printed JSON vs raw), so ranges computed on
        // one language do not index into another.
        let rangesKey = "\(response.id)-\(bodyMode)-\(bodyLanguage)-\(findQuery)"
        // Match list cached per response/mode/query (keyed task below warms
        // it, sync-on-miss keeps the first paint correct): word-wrap toggles,
        // banners, and other unrelated state changes reuse it instead of
        // rescanning a 200K body.
        let matchRanges: [Range<String.Index>] =
            findActive
            ? (rangesKey == findMatchRangesKey
                ? findMatchRanges
                : computeMatches(in: display.text, query: findQuery))
            : []
        let matchCount = matchRanges.count
        let currentIndex: Int? = matchCount > 0 ? abs(findCurrentIndex) % matchCount : nil
        let find = BodyFindState(matchRanges: matchRanges, currentIndex: currentIndex)
        // Highlight all matches amber and the current one accent. The
        // highlight joins the cached attributed render (COW - no tree-sitter
        // re-parse) before the AppKit text view takes it, so its scroll
        // cursor (the reveal range) and the ruber bands come from the same
        // string the view lays out.
        let highlighted: AttributedString =
            findActive
            ? findHighlightedAttributed(
                attributed: attributed, query: findQuery, currentIndex: currentIndex)
            : attributed
        let attributedBody = highlighted
        return Group {
            if display.text.isEmpty {
                if renderPending {
                    // A heavy body is rendering off the main thread; the
                    // real content lands when the task publishes it.
                    LoadingState(message: "Rendering body…")
                } else {
                    ContentUnavailableView(
                        "Empty Response Body",
                        systemImage: "doc.text",
                        description: Text("This response did not return any body content.")
                    )
                }
            } else {
                VStack(spacing: 0) {
                    if let saveError {
                        ErrorBanner(message: saveError) { self.saveError = nil }
                            .padding(.horizontal, AppSpacing.medium)
                            .padding(.top, AppSpacing.xSmall)
                    }
                    bodyToolbar(response, display: display)
                    bodyScroll(response, display, attributed: attributedBody, find: find)
                    // ⌘F: open the find bar. Lives inside the body content, so
                    // the shortcut exists exactly while a body is on screen.
                    // The shortcut buttons MUST stay inside this VStack as
                    // zero-size rows: as Group siblings of the VStack they
                    // would each become their own flexible row under the
                    // shared .frame(maxHeight: .infinity) below, splitting the
                    // pane's height four ways and collapsing the body
                    // viewport to a quarter of the response pane.
                    Button("Find in Response") {
                        findVisible = true
                    }
                    .keyboardShortcut("f", modifiers: .command)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
                    // ⌘G / ⇧⌘G: next / previous match (VS Code convention).
                    // No-op while find is closed (no matches counted).
                    Button("Next Match") {
                        stepFind(1, matchCount: matchCount)
                    }
                    .keyboardShortcut("g", modifiers: .command)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
                    Button("Previous Match") {
                        stepFind(-1, matchCount: matchCount)
                    }
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
                }
                .task(id: rangesKey) {
                    guard findActive else {
                        if !findMatchRangesKey.isEmpty {
                            findMatchRangesKey = ""
                            findMatchRanges = []
                        }
                        return
                    }
                    guard rangesKey != findMatchRangesKey else { return }
                    findMatchRanges = computeMatches(in: display.text, query: findQuery)
                    findMatchRangesKey = rangesKey
                }
                .onChange(of: findVisible) { _, visible in
                    if visible { findFieldFocused = true }
                }
                // Editing the query rewinds to the first match (VS Code
                // behavior); the old current index means nothing to a new
                // match list.
                .onChange(of: findQuery) { _, _ in
                    findCurrentIndex = 0
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    /// Body tools inside the content area (not on the tab row): the format
    /// switcher leads, per-body actions trail. Hidden for an empty body -
    /// the tools have nothing to act on. Copy writes the full body (not the
    /// truncated preview); Save writes the full bytes to a file.
    private func bodyToolbar(_ response: ResponseModel, display: BodyDisplay) -> some View {
        HStack(spacing: AppSpacing.small) {
            Picker("Body Mode", selection: $bodyMode) {
                ForEach(BodyMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            // Pin the segmented control to the data-type dropdown's height
            // token (below): without it the AppKit control's own size is the
            // row height, so picking Pretty (dropdown appears) makes the
            // whole toolbar row grow.
            .frame(height: AppSize.controlHeight)
            // Postman's data type selector (Pretty mode only): Auto resolves
            // to the detected type; JSON/XML/HTML highlight via the shared
            // tree-sitter grammars, Text stays plain.
            if bodyMode == .pretty {
                DropdownFieldButton(
                    id: "response.body.language",
                    label: bodyLanguageLabel,
                    width: 128
                ) {
                    ResponseModel.BodyLanguage.allCases.map { language in
                        DropdownRow.action(
                            language == .auto
                                ? (detectedAutoLanguage(for: response).map { "Auto (\($0.rawValue))" } ?? "Auto")
                                : language.rawValue,
                            isSelected: language == bodyLanguage
                        ) {
                            bodyLanguage = language
                        }
                    }
                }
                .help("Response data type (sets the syntax highlighting)")
            }
            Spacer()
            HStack(spacing: AppSpacing.small) {
                // Word wrap and find are text-mode tools: hidden in Preview
                // (the web view wraps its own content and has its own find)
                // and in Hex (fixed-width columns).
                if bodyMode != .preview && bodyMode != .hex {
                    // `text.wordwrap` does not exist in this OS's SF Symbols set
                    // (the button renders an empty glyph); `arrow.turn.down.left`
                    // is the wrap-arrow editors use.
                    Button("Toggle Word Wrap", systemImage: "arrow.turn.down.left") {
                        wordWrap.toggle()
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(IconButtonStyle())
                    .foregroundStyle(wordWrap ? AppColor.accent : AppColor.textSecondary)
                    .help(wordWrap ? "Disable word wrap" : "Enable word wrap")
                    Button("Find in Response", systemImage: "magnifyingglass") {
                        findVisible = true
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(IconButtonStyle())
                    .foregroundStyle(findVisible ? AppColor.accent : AppColor.textSecondary)
                    .help("Find in Response (⌘F)")
                }
                Button("Copy as cURL", systemImage: cURLCopyAck.didCopy ? "checkmark" : "terminal") {
                    copyCURL()
                }
                .labelStyle(.iconOnly)
                .buttonStyle(IconButtonStyle())
                .foregroundStyle(cURLCopyAck.didCopy ? AppColor.success : AppColor.textPrimary)
                .help("Copy the request as a cURL command (resolved like a send)")
                Button("Copy Body", systemImage: bodyCopyAck.didCopy ? "checkmark" : "doc.on.doc") {
                    if bodyMode == .hex {
                        copyBody(hexCopyText(for: response))
                    } else if bodyMode == .preview {
                        copyBody(response.bodyString)
                    } else {
                        copyBody(fullBodyText(response, display: display))
                    }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(IconButtonStyle())
                .foregroundStyle(bodyCopyAck.didCopy ? AppColor.success : AppColor.textPrimary)
                .disabled(copyBodyUnavailable(for: response))
                .help(
                    bodyCopyAck.didCopy
                        ? "Copied"
                        : (copyBodyUnavailable(for: response)
                            ? (bodyMode == .hex
                                ? "Building hex dump…"
                                : "Binary body: use Save Response to export the bytes")
                            : (bodyMode == .hex
                                ? "Copy the response body as a hex dump"
                                : (response.bodyTruncated
                                    ? "Copy response body (truncated)"
                                    : "Copy full response body"))))
                Button("Save Response", systemImage: "square.and.arrow.down") {
                    saveResponse(response)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(IconButtonStyle())
                .help("Save response body to a file…")
            }
        }
        .padding(.horizontal, AppSpacing.medium)
        .padding(.vertical, AppSpacing.xSmall)
    }

    /// Label of the data-type selector: Auto shows the detected type in
    /// parentheses (Postman auto-selects by Content-Type), a manual pick
    /// shows its own name.
    private var bodyLanguageLabel: String {
        guard bodyLanguage == .auto, let response = store.displayedResponse else {
            return bodyLanguage.rawValue
        }
        // The sniff decodes the FULL body when the Content-Type does not
        // name a type (String decode + JSONSerialization over up to the
        // response cap) - it must not rerun per toolbar render. Until the
        // one-shot task has landed, the bare "Auto" stands in for a frame.
        return detectedAutoLanguage(for: response).map { "Auto (\($0.rawValue))" } ?? bodyLanguage.rawValue
    }

    /// The detected language behind the "Auto (JSON)" labels, resolved once
    /// per response (see `responseExtras`); nil until that task lands.
    private func detectedAutoLanguage(for response: ResponseModel) -> BodyLanguage? {
        responseExtras[response.id]?.autoLanguage
    }

    /// The body's scroll area: the AppKit text view plus the banner rows
    /// that describe its limits.
    private func bodyScroll(
        _ response: ResponseModel, _ display: BodyDisplay,
        attributed: AttributedString, find: BodyFindState
    ) -> some View {
        VStack(spacing: 0) {
            if response.bodyTruncated {
                // The transport-level cap (HTTPClient.maxResponseBytes), not
                // the render limit below: the bytes past it were never kept,
                // so "save the body" cannot recover them either.
                HStack {
                    Image(systemName: "exclamationmark.triangle")
                        .font(AppFont.small)
                    Text(
                        "Response body exceeded \(Int64(HTTPClient.maxResponseBytes).formattedByteCount) and was truncated."
                    )
                    .font(AppFont.small)
                }
                .foregroundStyle(AppColor.textSecondary)
                .padding(.horizontal, AppSpacing.medium)
                .padding(.vertical, AppSpacing.xSmall)
                Divider()
            }
            if let totalCount = display.totalCount {
                let shown = display.text.utf16.count.formatted()
                let total = totalCount.formatted()
                HStack {
                    Image(systemName: "info.circle")
                        .font(AppFont.small)
                    // "Save the body" is only true for the render limit - a
                    // body cut at the transport cap has nothing more to save,
                    // and saying otherwise would send the user to a file that
                    // is missing the tail.
                    Text(
                        response.bodyTruncated
                            ? "Showing the first \(shown) of \(total) characters."
                            : "Showing the first \(shown) of \(total) characters. Save the body to keep it all."
                    )
                    .font(AppFont.small)
                }
                .foregroundStyle(AppColor.textSecondary)
                .padding(.horizontal, AppSpacing.medium)
                .padding(.vertical, AppSpacing.xSmall)
                Divider()
            }
            // Find's current match, in the text the view laid out (String
            // and NSRange index spaces must stay in step).
            let reveal = find.revealIndex(in: display.text)
            BodyTextView(
                attributed: attributed,
                wordWrap: wordWrap,
                reveal: reveal,
                onScrolledPastTop: { pastTop in
                    isBodyScrolledPastTop = pastTop
                }
            )
            .background(AppColor.codeBackground)
            // Postman-style scrolled-under affordance: hairline plus a short
            // shadow fading over the content. Overlaid, not laid out, so
            // crossing the scroll threshold never shifts the content.
            .overlay(alignment: .top) {
                if isBodyScrolledPastTop {
                    ScrolledUnderEdgeShadow()
                }
            }
            // The find widget overlays the body area itself (below the
            // toolbar/banner): an ErrorBanner's dismiss stays clickable while
            // find is open.
            .overlay(alignment: .topTrailing) {
                if findVisible {
                    findBar(matchCount: find.matchCount, currentIndex: find.currentIndex)
                        .padding(AppSpacing.medium)
                }
            }
            // A line longer than the pane gets cut at the scroll's edge
            // while panning; not wrapping, that cut sits flush on the pane
            // edge and the body's spacing disappears from read. The outer
            // margin keeps a visible border while panning (wrapped rows
            // fill the pane edge by design and stay flush).
            .padding(.trailing, wordWrap ? 0 : AppSpacing.medium)
        }
    }

    // MARK: - Find in response body

    /// Case-insensitive, in-order occurrences of `query` in `text` (the
    /// match list both the count display and the highlights are built from,
    /// so "N of M" can never disagree with what's on screen).
    private func computeMatches(in text: String, query: String) -> [Range<String.Index>] {
        guard !query.isEmpty else { return [] }
        var ranges: [Range<String.Index>] = []
        var searchStart = text.startIndex
        while let range = text.range(
            of: query,
            options: [.caseInsensitive, .diacriticInsensitive],
            range: searchStart..<text.endIndex
        ) {
            ranges.append(range)
            searchStart = range.upperBound
            guard searchStart < text.endIndex else { break }
        }
        return ranges
    }

    /// The body with every match of the find query backed in amber and the
    /// current one in accent. Single pass over a COPY of the cached
    /// attributed render (COW - no tree-sitter re-parse); the search runs in
    /// attributed space so highlight ranges never need index conversion.
    private func findHighlightedAttributed(
        attributed base: AttributedString,
        query: String,
        currentIndex: Int?
    ) -> AttributedString {
        var attributed = base
        var searchRange = attributed.startIndex..<attributed.endIndex
        var index = 0
        while !searchRange.isEmpty {
            guard
                let found = attributed[searchRange].range(
                    of: query,
                    options: [.caseInsensitive, .diacriticInsensitive]
                )
            else { break }
            attributed[found].backgroundColor =
                index == currentIndex
                ? AppColor.accent.opacity(AppOpacity.searchHighlight) : AppColor.warning.opacity(AppOpacity.searchHighlight)
            searchRange = found.upperBound..<attributed.endIndex
            index += 1
        }
        return attributed
    }

    /// Steps the current match (⌘G / ⇧⌘G / chevrons / Return), wrapping at
    /// both ends.
    private func stepFind(_ delta: Int, matchCount: Int) {
        guard matchCount > 0 else { return }
        findCurrentIndex = (findCurrentIndex + delta + matchCount) % matchCount
    }

    private func closeFind() {
        findVisible = false
        findFieldFocused = false
    }

    /// VS Code-style find widget, overlaid on the body's top-trailing
    /// corner: query field, match count, prev/next, close.
    private func findBar(matchCount: Int, currentIndex: Int?) -> some View {
        HStack(spacing: AppSpacing.xSmall) {
            Image(systemName: "magnifyingglass")
                .font(AppFont.small)
                .foregroundStyle(AppColor.tertiaryText)
            TextField("Find", text: $findQuery)
                .borderlessFieldChrome(isFocused: findFieldFocused)
                .font(AppFont.small)
                .frame(width: 150)
                .focused($findFieldFocused)
                .onSubmit { stepFind(1, matchCount: matchCount) }
                .onKeyPress(keys: [.return]) { press in
                    if press.modifiers.contains(.shift) {
                        stepFind(-1, matchCount: matchCount)
                        return .handled
                    }
                    return .ignored
                }
                .onExitCommand { closeFind() }
            Group {
                if findQuery.isEmpty {
                    Text("Type to search")
                } else if matchCount == 0 {
                    Text("No Results")
                } else if let currentIndex {
                    Text("\(currentIndex + 1) of \(matchCount)")
                }
            }
            .font(AppFont.small)
            .monospacedDigit()
            .foregroundStyle(AppColor.textSecondary)
            Button {
                stepFind(-1, matchCount: matchCount)
            } label: {
                Image(systemName: "chevron.up")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(IconButtonStyle())
            .disabled(matchCount == 0)
            .accessibilityLabel("Previous Match")
            .help("Previous Match (⇧⌘G)")
            Button {
                stepFind(1, matchCount: matchCount)
            } label: {
                Image(systemName: "chevron.down")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(IconButtonStyle())
            .disabled(matchCount == 0)
            .accessibilityLabel("Next Match")
            .help("Next Match (⌘G)")
            Button {
                closeFind()
            } label: {
                Image(systemName: "xmark")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(IconButtonStyle())
            .accessibilityLabel("Close Find")
            .help("Close Find (Esc)")
        }
        .padding(.horizontal, AppSpacing.small)
        .padding(.vertical, AppSpacing.compact)
        .popupPanel()
    }

    private nonisolated struct BodyDisplay {
        let text: String
        let totalCount: Int?
        /// The resolved display language: decides the highlight grammar.
        let language: ResponseModel.BodyLanguage

        /// The tree-sitter grammar for this language: JSON and XML have
        /// their own; HTML shares the XML one (SGML-style tags); Text is
        /// plain.
        var syntax: BodySyntax {
            switch language {
            case .json: .json
            case .xml, .html: .xml
            case .auto, .text: .plain
            }
        }
    }

    /// The body as this pane shows it: the current mode's text (with the
    /// data-type selector applied), capped at `bodyDisplayLimit` characters.
    /// Bodies above this size render off the main thread: the synchronous
    /// pipeline (decode + JSON round-trip + reindent + tree-sitter) stalls
    /// the pane for hundreds of ms, so the pane shows a loading state and
    /// the task below publishes when it lands. Smaller bodies keep the
    /// synchronous first paint - a same-frame compute costs less than a
    /// loading flash would.
    private static let syncRenderBodyBytes = 262_144

    /// How many response+mode renders stay cached: Pretty/Raw toggling and
    /// switching back to a recent response must stay instant (a single-slot
    /// cache thrashes on exactly those round trips).
    private static let bodyRenderCacheLimit = 4

    /// One cached body render: the display (text + truncation info) plus
    /// the same text with syntax colors - the find overlay needs attribute
    /// access without re-running the tree-sitter parse per keystroke.
    private struct BodyRender {
        let display: BodyDisplay
        let attributed: AttributedString
    }

    /// Per-response one-shot results shared by the toolbar labels and the
    /// hex dump (see `responseExtras`). Both fields fill independently:
    /// the language on every response, the dump only when Hex mode asks.
    private struct ResponseExtras {
        var autoLanguage: BodyLanguage?
        var hexRows: [HexRow]?
    }

    /// The body text as this pane shows it, computed once per render key:
    /// the current mode's text (data-type selector applied, capped at
    /// `bodyDisplayLimit` characters). Pure over value inputs, so the heavy
    /// decode runs on a background task; syntax painting (Plume's paint
    /// walks are main-actor) happens on the caller side over the capped
    /// text.
    nonisolated private static func computeBodyRender(
        _ response: ResponseModel, prettify: Bool, language: BodyLanguage
    ) -> BodyDisplay {
        // One decode answers both questions the pane has - the resolved
        // language and its text - so they come from one parse.
        let decoded = response.bodyText(prettify: prettify, language: language)
        // UTF-16 units, not `String.count`: counting grapheme clusters walks
        // the whole (multi-MB) pretty text with cluster breaking and stalls
        // the main thread for seconds; the number only feeds the truncation
        // banner, where the two measures differ solely on astral-plane
        // characters.
        let utf16Count = decoded.text.utf16.count
        let display: BodyDisplay
        if utf16Count > bodyDisplayLimit {
            display = BodyDisplay(
                text: String(decoded.text.prefix(bodyDisplayLimit)),
                totalCount: utf16Count,
                language: decoded.language
            )
        } else {
            display = BodyDisplay(text: decoded.text, totalCount: nil, language: decoded.language)
        }
        return display
    }

    /// Caches a finished render and evicts the oldest past the limit. The
    /// guard keeps a re-publish from moving an existing key to the back of
    /// the eviction order.
    private func bodyRenderPublish(_ key: String, _ render: BodyRender) {
        guard bodyRenderCache[key] == nil else { return }
        bodyRenderCache[key] = render
        bodyRenderOrder.append(key)
        while bodyRenderOrder.count > Self.bodyRenderCacheLimit {
            let evicted = bodyRenderOrder.removeFirst()
            bodyRenderCache[evicted] = nil
        }
    }

    /// Merges one field into a response's extras and caps the map (oldest
    /// response first), like `bodyRenderPublish`. Called only from the
    /// `.task(id:)` modifiers - never during view evaluation.
    private func publishResponseExtras(_ id: UUID, _ update: (inout ResponseExtras) -> Void) {
        var extras = responseExtras[id] ?? ResponseExtras()
        update(&extras)
        responseExtras[id] = extras
        if !responseExtrasOrder.contains(id) {
            responseExtrasOrder.append(id)
        }
        while responseExtrasOrder.count > Self.bodyRenderCacheLimit {
            let evicted = responseExtrasOrder.removeFirst()
            responseExtras[evicted] = nil
        }
    }

    // MARK: - Preview (image / audio / video / PDF)

    /// Bodies above this skip the image render: a preview is a rendering
    /// convenience, not a reason to decode a 50 MB bitmap into memory.
    /// Audio/video/PDF previews are exempt - they stream from a staged
    /// file instead of decoding the whole body.
    private static let maxPreviewBodyBytes = 4 * 1024 * 1024

    /// Postman-style Preview: images render through `NSImage` (pure
    /// native, decode-capped), audio/video through the system player and
    /// PDFs through PDFKit (both streaming from a staged temp file);
    /// everything else points back to Pretty/Raw.
    ///
    /// The body toolbar renders above the mode content for every
    /// non-empty body - unavailable previews included - so the mode
    /// switcher the user just clicked stays on screen to switch back
    /// with; only a truly empty body hides it (nothing to act on).
    private func previewContent(_ response: ResponseModel, display: BodyDisplay) -> some View {
        VStack(spacing: 0) {
            if !response.body.isEmpty {
                bodyToolbar(response, display: display)
            }
            // The frame, not the stack, expands: the toolbar stacks from
            // the top, and the empty state centers in the space beneath
            // it. Letting the stack itself fill would center the whole
            // thing, floating dead space between the divider and the
            // toolbar.
            previewBody(response)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func previewBody(_ response: ResponseModel) -> some View {
        if response.body.isEmpty {
            ContentUnavailableView(
                "Empty Response Body",
                systemImage: "doc.text",
                description: Text("This response did not return any body content.")
            )
        } else if response.bodyTruncated {
            ContentUnavailableView(
                "Preview Unavailable",
                systemImage: "eye.slash",
                description: Text(
                    "The body was truncated at \(Int64(HTTPClient.maxResponseBytes).formattedByteCount);"
                        + " preview needs the complete content."
                )
            )
        } else if response.isVideoBody || response.isAudioBody {
            if MediaPlayerPreview.isPlayable(mimeType: response.mimeType) {
                mediaPreview(response)
            } else {
                ContentUnavailableView(
                    "Preview Unavailable",
                    systemImage: "eye.slash",
                    description: Text(
                        "The system cannot decode \(response.mimeType ?? "this media type") content; use Raw to inspect it."
                    )
                )
            }
        } else if response.isPDFBody {
            mediaPreview(response)
        } else if response.isImageBody {
            if response.body.count > Self.maxPreviewBodyBytes {
                ContentUnavailableView(
                    "Preview Unavailable",
                    systemImage: "eye.slash",
                    description: Text(
                        "The image is larger than \(Int64(Self.maxPreviewBodyBytes).formattedByteCount); use Raw to inspect it."
                    )
                )
            } else if let image = NSImage(data: response.body) {
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(minWidth: 100, maxWidth: .infinity, minHeight: 100, maxHeight: .infinity)
                        .padding(AppSpacing.medium)
                }
                .background(AppColor.codeBackground)
            } else {
                // Image-typed but undecodable (corrupt bytes).
                ContentUnavailableView(
                    "Preview Unavailable",
                    systemImage: "eye.slash",
                    description: Text("The image data could not be decoded; use Raw to inspect it.")
                )
            }
        } else {
            ContentUnavailableView(
                "Preview Unavailable",
                systemImage: "eye.slash",
                description: Text(
                    "Canoe previews image, audio, video, and PDF responses."
                        + " This body is \(response.mimeType ?? "of unknown type"); use Pretty or Raw."
                )
            )
        }
    }

    /// The staged-media preview: the player (audio/video) or PDF view once
    /// the body has landed in its temp file, a loading state while the
    /// write runs, and a failure notice if it never does.
    @ViewBuilder
    private func mediaPreview(_ response: ResponseModel) -> some View {
        if let url = stagedMediaURL, stagedMediaID == response.id {
            if response.isPDFBody {
                PDFPreview(url: url)
            } else {
                MediaPlayerPreview(url: url)
            }
        } else if mediaStageFailed {
            ContentUnavailableView(
                "Preview Unavailable",
                systemImage: "eye.slash",
                description: Text("The media could not be staged for playback; use Raw to inspect it.")
            )
        } else {
            LoadingState(message: "Preparing preview…")
        }
    }

    // MARK: - Media staging (audio / video / PDF)

    /// Writes the body to a temp file so AVKit and PDFKit can read it (they
    /// load from URLs, not in-memory `Data`). Called from the body render
    /// task; the write itself hops to a detached task, so a 50 MB body
    /// never blocks the main actor. The previous response's file is removed
    /// first, so staged files don't pile up, and re-staging is skipped while
    /// this response's file still exists (task restarts on mode switches
    /// would otherwise rewrite it on every toggle).
    private func stageMediaForPreview(_ response: ResponseModel) async {
        guard bodyMode == .preview,
            response.isVideoBody || response.isAudioBody || response.isPDFBody
        else { return }
        if stagedMediaID == response.id,
            let url = stagedMediaURL,
            FileManager.default.fileExists(atPath: url.path)
        {
            return
        }
        removeStagedMedia()
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "canoe-response-\(response.id).\(MediaPlayerPreview.fileExtension(forMimeType: response.mimeType))"
            )
        let body = response.body
        let wrote = await Task.detached(priority: .userInitiated) {
            (try? body.write(to: url, options: .atomic)) != nil
        }.value
        guard !Task.isCancelled else {
            // Stale stage (the response or mode moved on while the write
            // ran): drop the file so it doesn't linger unnoticed.
            try? FileManager.default.removeItem(at: url)
            return
        }
        if wrote {
            stagedMediaURL = url
            stagedMediaID = response.id
            mediaStageFailed = false
        } else {
            mediaStageFailed = true
        }
    }

    /// Deletes the staged file (if any) and forgets it: before a new stage,
    /// when the response changes, and when the viewer goes away.
    private func removeStagedMedia() {
        if let url = stagedMediaURL {
            try? FileManager.default.removeItem(at: url)
        }
        stagedMediaURL = nil
        stagedMediaID = nil
        mediaStageFailed = false
    }

    // MARK: - Hex dump

    /// Hex dump is only offered for bodies up to this size: a 50 MB body
    /// would expand to millions of rows and freeze the renderer, and the
    /// Copy Body text would be ~180 MB. Use Raw for anything larger.
    private static let maxHexBodyBytes = 5 * 1024 * 1024

    /// One line of the hex dump: 8-byte-grouped hex bytes plus an ASCII
    /// column (non-printable shown as `.`). Sendable: the dump task returns
    /// rows across an actor boundary.
    private struct HexRow: Sendable {
        let offset: String
        let hex: String
        let ascii: String
    }

    /// Splits `data` into 16-byte hex-dump rows. Pure over its input and
    /// nonisolated, so the one-shot task can run it off the main thread.
    nonisolated private static func makeHexRows(_ data: Data) -> [HexRow] {
        var rows: [HexRow] = []
        for offset in stride(from: 0, to: data.count, by: 16) {
            let end = min(offset + 16, data.count)
            let bytes = data[offset..<end]
            var hexParts: [String] = []
            for (index, byte) in bytes.enumerated() {
                if index > 0 {
                    hexParts.append(index % 8 == 0 ? "  " : " ")
                }
                hexParts.append(String(format: "%02X", byte))
            }
            let hex = hexParts.joined()
            let ascii = String(
                bytes.map { byte in
                    (32...126).contains(byte) ? Character(UnicodeScalar(byte)) : "."
                }
            )
            rows.append(
                HexRow(
                    offset: String(format: "%08X", offset),
                    hex: hex,
                    ascii: ascii
                )
            )
        }
        return rows
    }

    /// Hex-dump rendering of the response body: offset, 16 bytes per row,
    /// with an ASCII column. Mirrors the layout Postman shows for binary
    /// bodies in its response viewer. The body toolbar renders above the
    /// mode content for every non-empty body - oversized dumps included -
    /// so the mode switcher the user just clicked stays on screen to
    /// switch back with; only a truly empty body hides it.
    private func hexContent(_ response: ResponseModel, display: BodyDisplay) -> some View {
        VStack(spacing: 0) {
            if !response.body.isEmpty {
                bodyToolbar(response, display: display)
            }
            hexDump(response)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func hexDump(_ response: ResponseModel) -> some View {
        if response.body.isEmpty {
            ContentUnavailableView(
                "Empty Response Body",
                systemImage: "doc.text",
                description: Text("This response did not return any body content.")
            )
        } else if response.body.count > Self.maxHexBodyBytes {
            ContentUnavailableView(
                "Hex Dump Unavailable",
                systemImage: "eye.slash",
                description: Text(
                    "The body is larger than \(Int64(Self.maxHexBodyBytes).formattedByteCount); use Raw to inspect it."
                )
            )
        } else if let rows = responseExtras[response.id]?.hexRows {
            VStack(spacing: 0) {
                if response.bodyTruncated {
                    HStack {
                        Image(systemName: "exclamationmark.triangle")
                            .font(AppFont.small)
                        Text(
                            "Response body exceeded \(Int64(HTTPClient.maxResponseBytes).formattedByteCount) and was truncated."
                        )
                        .font(AppFont.small)
                    }
                    .foregroundStyle(AppColor.textSecondary)
                    .padding(.horizontal, AppSpacing.medium)
                    .padding(.vertical, AppSpacing.xSmall)
                    Divider()
                }
                ScrollView([.vertical, .horizontal]) {
                    // Lazy: a 5 MB body expands to ~327k rows; a plain
                    // VStack materializes all of them - and the cached rows
                    // avoid re-walking the body on every parent re-render
                    // (hover panels, copy acks, find toggles).
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            HStack(spacing: 0) {
                                // Postman renders the hex view at the
                                // body pane's size (13 mono).
                                Text(row.offset)
                                    .font(AppFont.monoBody)
                                    .foregroundStyle(AppColor.textSecondary)
                                    .frame(width: 80, alignment: .leading)
                                Text(row.hex)
                                    .font(AppFont.monoBody)
                                    .foregroundStyle(AppColor.textPrimary)
                                Spacer(minLength: 0)
                                Text(row.ascii)
                                    .font(AppFont.monoBody)
                                    .foregroundStyle(AppColor.textSecondary)
                                    .frame(minWidth: 16, alignment: .leading)
                            }
                            .padding(.horizontal, AppSpacing.medium)
                            .padding(.vertical, 1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(AppColor.codeBackground)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // The one-shot dump task has not landed yet (see
            // `responseExtras`); Copy Body disables itself meanwhile.
            VStack(spacing: AppSpacing.small) {
                ProgressView()
                    .controlSize(.small)
                Text("Building hex dump…")
                    .font(AppFont.emptyStateBody)
                    .foregroundStyle(AppColor.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Whether Copy Body currently has nothing honest to put on a string
    /// pasteboard: Hex mode before the one-shot dump has landed (or for an
    /// oversized body, which never gets rows), or a non-UTF-8 body in a
    /// text mode - the display is a placeholder and a string write would
    /// be a lossy decode. Save Response writes the real bytes either way.
    private func copyBodyUnavailable(for response: ResponseModel) -> Bool {
        if bodyMode == .hex {
            return responseExtras[response.id]?.hexRows == nil
        }
        return String(data: response.body, encoding: .utf8) == nil
    }

    /// Hex string of the full body for the Copy Body action in Hex mode.
    /// Empty until the one-shot dump task has landed; the Copy Body button
    /// disables itself while it is (and for oversized bodies, which never
    /// get rows).
    private func hexCopyText(for response: ResponseModel) -> String {
        guard let rows = responseExtras[response.id]?.hexRows else { return "" }
        return rows.map { row in
            "\(row.offset)  \(row.hex)  \(row.ascii)"
        }.joined(separator: "\n")
    }

    // MARK: - Cookies

    /// Postman-style response Cookies view: every cookie the response set,
    /// one row per cookie with its attributes. Read-only - these describe
    /// what the server asked for. Stored cookies are managed from the Cookie Jar.
    private var manageCookiesLink: some View {
        LinkButton("Manage Cookies…") {
            (NSApp.delegate as? AppDelegate)?.openCookies()
        }
        .help("Manage stored cookies")
    }

    @ViewBuilder
    private func cookiesPane(_ response: ResponseModel) -> some View {
        let cookies = response.cookies
        if cookies.isEmpty {
            VStack(spacing: AppSpacing.small) {
                ContentUnavailableView(
                    "No Cookies",
                    systemImage: "cookie",
                    description: Text("This response did not set any cookies.")
                )
                manageCookiesLink
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                HStack {
                    Spacer(minLength: 0)
                    manageCookiesLink
                }
                .padding(.horizontal, AppSpacing.medium)
                .padding(.bottom, AppSpacing.xSmall)
                HStack(spacing: 0) {
                    cookieColumnHeader("Name", width: 160)
                    cookieColumnHeader("Value", width: nil)
                    cookieColumnHeader("Domain", width: 140)
                    cookieColumnHeader("Path", width: 110)
                    cookieColumnHeader("Expires", width: 150)
                    cookieColumnHeader("Flags", width: 130)
                }
                .frame(height: AppSize.tableRowHeight)
                .background(AppColor.tableHeaderBackground)
                Rectangle()
                    .fill(AppColor.tableBorder)
                    .frame(height: AppLine.hairline)
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(cookies.enumerated()), id: \.offset) { index, cookie in
                            cookieRow(cookie)
                            if index < cookies.count - 1 {
                                Rectangle()
                                    .fill(AppColor.tableBorder)
                                    .frame(height: AppLine.hairline)
                            }
                        }
                    }
                }
            }
            .contextMenu {
                Button("Copy All as Text") {
                    copyToPasteboard(cookies.map { self.cookieText($0) }.joined(separator: "\n"))
                }
            }
        }
    }

    private func cookieColumnHeader(_ text: String, width: CGFloat?) -> some View {
        cookieTextColumn(text: text, mono: false, width: width)
            .font(AppFont.columnHeader)
            .foregroundStyle(AppColor.textSecondary)
    }

    /// One fixed-width (or flexible, `width` = nil) text cell of the
    /// cookies table.
    private func cookieTextColumn(text: String, mono: Bool, width: CGFloat?) -> some View {
        Group {
            if let width {
                Text(text).frame(width: width, alignment: .leading)
            } else {
                Text(text).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(mono ? AppFont.monoSubheadline : AppFont.small)
        .lineLimit(1)
        .truncationMode(.middle)
        .textSelection(.enabled)
        .padding(.horizontal, AppSpacing.small)
    }

    private func cookieRow(_ cookie: HTTPCookie) -> some View {
        HStack(spacing: 0) {
            cookieTextColumn(text: cookie.name, mono: true, width: 160)
            cookieTextColumn(text: cookie.value, mono: true, width: nil)
            cookieTextColumn(text: cookie.domain, mono: false, width: 140)
            cookieTextColumn(text: cookie.path, mono: false, width: 110)
            cookieTextColumn(
                text: cookie.expiresDate.map { formatter.string(from: $0) } ?? "Session",
                mono: false,
                width: 150
            )
            HStack(spacing: AppSpacing.xxSmall) {
                FlagLabel(label: "Secure", isOn: cookie.isSecure)
                FlagLabel(label: "HttpOnly", isOn: cookie.isHTTPOnly)
                if cookie.expiresDate.map({ $0 <= Date() }) ?? false {
                    FlagLabel(label: "Expired", isOn: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, AppSpacing.small)
            .frame(width: 130, alignment: .leading)
        }
        .frame(height: AppSize.tableRowHeight)
        .help(cookieText(cookie))
    }

    /// The Netscape-ish text form used by the copy action and the row help.
    private func cookieText(_ cookie: HTTPCookie) -> String {
        var parts = ["\(cookie.name)=\(cookie.value)", "Domain=\(cookie.domain)", "Path=\(cookie.path)"]
        if let expires = cookie.expiresDate {
            parts.append("Expires=\(formatter.string(from: expires))")
        }
        if cookie.isSecure { parts.append("Secure") }
        if cookie.isHTTPOnly { parts.append("HttpOnly") }
        return parts.joined(separator: "; ")
    }

    private var formatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        // Same precision the Cookie Jar shows for its Expires column.
        formatter.timeStyle = .short
        return formatter
    }

    // MARK: - Headers

    @ViewBuilder
    private func headersPane(_ response: ResponseModel) -> some View {
        if response.headers.isEmpty && !response.usesPseudoHeaders {
            ContentUnavailableView(
                "No Headers",
                systemImage: "list.bullet.indent",
                description: Text("This response did not return any headers.")
            )
        } else {
            // Same grid as the request editor's headers table, in its bare
            // two-column form (no checkbox/action columns, no ghost row): a
            // pure content display whose leading edge sits on the shared
            // 12pt gutter. The 8pt top pad keeps it from crowding the
            // section-bar divider.
            KeyValueEditor(
                items: .constant([]),
                makeNew: { HTTPHeader() },
                readOnlyItems: headerRows(for: response),
                showsGhostRow: false,
                showsIconColumns: false,
                // Response tables skip the header wash.
                headerBackground: nil
            )
            .padding(.top, AppSpacing.small)
            .contextMenu {
                Button("Copy All as Text") {
                    copyToPasteboard(
                        headerRows(for: response)
                            .map { "\($0.key): \($0.value)" }.joined(separator: "\n"))
                }
            }
        }
    }

    /// The rows shown above, in display order: HTTP/2+ leads with `:status`,
    /// which is where the HTTP/1.x status line went (RFC 9113 §8.2.2).
    private func headerRows(for response: ResponseModel) -> [KeyValueReadOnlyItem] {
        var rows: [KeyValueReadOnlyItem] = response.headers.map {
            KeyValueReadOnlyItem(
                id: $0.id.uuidString,
                key: $0.key,
                value: $0.value,
                showsKeyInfo: false
            )
        }
        guard response.usesPseudoHeaders else { return rows }
        rows.insert(
            KeyValueReadOnlyItem(
                id: ":status",
                key: ":status",
                value: "\(response.statusCode)",
                showsKeyInfo: false
            ),
            at: 0
        )
        return rows
    }

    // MARK: - Helpers

    private func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    /// Copy plus the in-place acknowledgement.
    private func copyBody(_ text: String) {
        copyToPasteboard(text)
        bodyCopyAck.acknowledge()
    }

    /// The request Copy as cURL mirrors: the editor's live draft (the
    /// store's pending snapshot - exactly what Send would put on the wire),
    /// falling back to the vault copy for a clean request.
    private var cURLSourceRequest: Request {
        store.pendingRequestSnapshots[request.id] ?? request
    }

    /// Copies the request as a cURL command (Postman's Copy as cURL),
    /// resolved through the same variable scope and auth inheritance a real
    /// send uses.
    private func copyCURL() {
        let source = cURLSourceRequest
        let command = CodeSnippetGenerator.generate(
            request: source,
            variables: store.variablesForRequest(source),
            authorization: store.authorizationForRequest(source),
            language: .curl
        )
        copyToPasteboard(command)
        cURLCopyAck.acknowledge()
    }

    /// The full body text for the current mode (not the truncated preview):
    /// Copy and Save both act on everything the server returned.
    private func fullBodyText(_ response: ResponseModel, display: BodyDisplay) -> String {
        if display.totalCount == nil { return display.text }
        return response.bodyText(prettify: bodyMode == .pretty, language: bodyLanguage).text
    }

    /// Saves the response body to a file, like Postman's "Save Response".
    /// "Full" means everything this response holds: a body cut at the
    /// transport cap (`HTTPClient.maxResponseBytes`) is saved as the prefix
    /// that survived - the panel's truncation banner is the user's warning
    /// that the file is partial. The suggested extension follows the
    /// response MIME. The id suffix keeps two saves within the same second
    /// from suggesting the same filename and silently overwriting each other.
    private func saveResponse(_ response: ResponseModel) {
        saveError = nil
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        let timestamp = Int(response.timestamp.timeIntervalSince1970)
        let idSuffix = response.id.uuidString.prefix(8)
        let ext = response.fileExtension
        panel.nameFieldStringValue = "response-\(response.statusCode)-\(timestamp)-\(idSuffix).\(ext)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try response.body.write(to: url)
            saveError = nil
        } catch {
            AppLogger.response.error("Failed to save response body: \(error)")
            saveError = "Could not save the response body: \(error.localizedDescription)"
        }
    }
}

/// Metric chip that opens a hover panel: row-token wash on hover so the
/// panel is discoverable. `onHover` also feeds the panel's anchor state.
private struct MetricHoverChip<Content: View>: View {
    var onHover: ((Bool) -> Void)?
    @ViewBuilder var content: Content
    @State private var isHovering = false

    var body: some View {
        content
            .padding(.horizontal, AppSpacing.xxSmall)
            .padding(.vertical, AppSpacing.xxSmall)
            .background(
                RoundedRectangle(cornerRadius: AppRadius.small, style: .continuous)
                    .fill(isHovering ? AppColor.subtleBackground : .clear)
            )
            .contentShape(Rectangle())
            .onHover { hovering in
                isHovering = hovering
                onHover?(hovering)
            }
            .animation(AppMotion.quick, value: isHovering)
    }
}

/// The response-history entry point, styled per context like Postman: an
/// icon-only button leading the response metrics row (while a response is
/// on screen), or icon + label + chevron beside the "Response" title in
/// the pre-response bar. Both open the same dropdown. The wash stays on
/// while the panel is up; the icon tints accent while an older entry is
/// on screen.
private struct HistoryEntryButton: View {
    var showsLabel: Bool
    /// True while an older entry is on screen - the icon reads accent.
    var isMarked: Bool
    var isOpen: Bool
    var action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: AppSpacing.xSmall) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(AppFont.iconCompact)
                    .foregroundStyle(isMarked ? AppColor.accent : AppColor.textSecondary)
                if showsLabel {
                    Text("History")
                        .font(AppFont.small)
                        .foregroundStyle(AppColor.textPrimary)
                    Image(systemName: "chevron.down")
                        .font(AppFont.completionMeta)
                        .foregroundStyle(AppColor.tertiaryText)
                }
            }
            .padding(.horizontal, AppSpacing.compact)
            .padding(.vertical, AppSpacing.compact)
            .background(
                RoundedRectangle(cornerRadius: AppRadius.small, style: .continuous)
                    .fill(isHovering || isOpen ? AppColor.subtleBackground : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickCursor(isEnabled: true)
        .onHover { isHovering = $0 }
        .animation(AppMotion.quick, value: isHovering)
        .help("Switch between this tab's response history")
    }
}

/// Pill text and color for a test results row, and the filter type each
/// status maps to (skipped reads neutral like Postman's gray skipped pill).
extension ScriptTestResult.Status {
    fileprivate var resultType: ResponseViewerView.TestResultType {
        switch self {
        case .passed: .passed
        case .skipped: .skipped
        case .failed: .failed
        }
    }

    fileprivate var resultPillLabel: String {
        switch self {
        case .passed: "PASSED"
        case .skipped: "SKIPPED"
        case .failed: "FAILED"
        }
    }

    fileprivate var resultPillColor: Color {
        switch self {
        case .passed: AppColor.success
        case .skipped: AppColor.textSecondary
        case .failed: AppColor.error
        }
    }
}
