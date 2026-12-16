import AppKit
import Logging
import Plume
import SwiftUI

/// The "Variables in Request" inspector on the right edge of the detail area.
///
/// With a request selected it leads with the resolution outcome for what the
/// request references - the flattened "Resolved Variables" summary of the
/// values the wire will carry, then "Unresolved Variables" for placeholders
/// that are undefined or stuck in a reference cycle - followed by every
/// variable in scope, grouped by scope from highest to lowest precedence
/// (environment → collection → workspace). Disabled rows are excluded from
/// resolution, overridden rows are annotated with the scope that wins, and
/// secrets are masked.
///
/// Scope values are editable in place - modification only. Every keystroke
/// updates memory so the resolution preview stays live; the edit lands on
/// disk as soon as the field commits (blur or Enter) - no Save button:
/// adding, deleting, reordering, renaming, and the secret flag stay in the
/// full editors, reachable from the empty-scope hints and each owner's home
/// screen.
///
/// Without a request it falls back to Postman's "All variables" view: the
/// workspace- and environment-level scopes with actionable empty states, so
/// the panel is never a dead end.
struct VariablesSidebarView: View {
    @Environment(AppStore.self) private var store
    @State private var filter = ""
    @State private var revealedSecrets: Set<UUID> = []

    var body: some View {
        VStack(spacing: 0) {
            header
            if let request = store.selectedRequest {
                requestContent(for: request)
            } else {
                workspaceContent
            }
        }
        // Greedy in both dimensions - without this the VStack hugs its ideal
        // height and centers inside the pane, leaving a void above the header.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppColor.primaryBackground)
        // The inspector outlives request switches (it sits outside the
        // detail pane), so reset per-request state explicitly: otherwise a
        // filter typed for one request yields a bogus "No Results" on the
        // next, and revealed secrets linger across requests.
        .onChange(of: store.selectedRequest?.id) { _, _ in
            filter = ""
            revealedSecrets = []
        }
    }

    // MARK: - Header

    private var header: some View {
        InspectorHeader(
            title: store.selectedRequest == nil ? "All Variables" : "Variables in Request",
            closeHelp: "Hide Variables in Request (⇧⌘V)",
            onClose: { store.showVariablesSidebar = false }
        )
    }

    // MARK: - Request context

    private var query: String {
        filter.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func requestContent(for request: Request) -> some View {
        let scopes = store.variableScopesForRequest(request)
        let displayScopes = Array(scopes.reversed())
        let usedKeys = Set(store.placeholdersUsedByRequest(request))
        let resolvedVars = store.variablesForRequest(request)
        let resolvedKeys = Set(resolvedVars.keys)
        // Dynamic variables ({{$guid}} & co) always resolve fresh at send
        // time with no definition, so they are neither resolved rows nor
        // unresolved warnings - they simply do not appear here.
        let unresolvedAll =
            usedKeys
            .subtracting(resolvedKeys)
            .filter { !DynamicVariables.isDynamic($0) }
            .sorted()
        let unresolved = query.isEmpty ? unresolvedAll : unresolvedAll.filter { $0.localizedCaseInsensitiveContains(query) }
        // Placeholders that resolve toward a reference cycle: defined, so
        // not "unresolved", but the wire still carries literal `{{...}}`.
        let blockedSet = VariableResolver.keysBlockedByCycle(used: usedKeys, variables: resolvedVars)
        let blockedAll = blockedSet.sorted()
        let blocked = query.isEmpty ? blockedAll : blockedAll.filter { $0.localizedCaseInsensitiveContains(query) }
        // Used keys that do resolve, flattened to the winning value per key.
        let resolvedAll = resolvedEntries(usedKeys: usedKeys, resolvedVars: resolvedVars, blocked: blockedSet, scopes: scopes)
        let suggestions = VariableSuggestion.suggestions(from: scopes)
        let resolved =
            query.isEmpty
            ? resolvedAll
            : resolvedAll.filter { $0.key.localizedCaseInsensitiveContains(query) || $0.value.localizedCaseInsensitiveContains(query) }
        return VStack(spacing: 0) {
            filterField
            ScrollView {
                VStack(spacing: 0) {
                    if !resolved.isEmpty {
                        ResolvedSection(
                            entries: resolved,
                            showsTrailingDivider: unresolved.isEmpty && blocked.isEmpty,
                            revealedSecrets: $revealedSecrets
                        )
                    }
                    if !unresolved.isEmpty || !blocked.isEmpty {
                        UnresolvedSection(keys: unresolved, cyclicKeys: Set(blocked))
                    }
                    ForEach(displayScopes) { scope in
                        ScopeSection(
                            scope: scope,
                            query: query,
                            usedKeys: usedKeys,
                            overrideLabels: overrideLabels(for: scope, in: scopes),
                            resolvedVariables: resolvedVars,
                            suggestions: suggestions,
                            revealedSecrets: $revealedSecrets,
                            onEdit: { openEditor(for: scope) }
                        )
                    }
                }
            }
            .overlay {
                if !query.isEmpty && totalVisibleRows(in: scopes) == 0 && unresolved.isEmpty && blocked.isEmpty && resolved.isEmpty {
                    ContentUnavailableView(
                        "No Results",
                        systemImage: "magnifyingglass",
                        description: Text("No variables match the current filter.")
                    )
                }
            }
        }
    }

    private var filterField: some View {
        FilterField(text: $filter, placeholder: "Filter Variables", isBoxed: true)
            .padding(.vertical, AppSpacing.xSmall)
    }

    // MARK: - No request context (Postman's "All variables" view)

    private var workspaceContent: some View {
        let scopes = store.workspaceVariableScopes()
        let displayScopes = Array(scopes.reversed())
        let suggestions = VariableSuggestion.suggestions(from: scopes)
        var resolvedVariables: [String: String] = [:]
        for scope in scopes {
            resolvedVariables = scope.variables.resolvingDictionary(into: resolvedVariables)
        }
        // Deliberately NOT filtered, unlike the request branch: this fallback
        // exists for its actionable hints - "Select environment" for an
        // unselected one, "Add Variables" for an empty scope. A filter here
        // would hide the very row that unblocks the scope (the environment
        // section has zero variables, so any filter empties it), trading a
        // long list for a dead end.
        return VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(displayScopes) { scope in
                        ScopeSection(
                            scope: scope,
                            query: "",
                            usedKeys: [],
                            overrideLabels: overrideLabels(for: scope, in: scopes),
                            resolvedVariables: resolvedVariables,
                            suggestions: suggestions,
                            revealedSecrets: $revealedSecrets,
                            onEdit: { openEditor(for: scope) }
                        )
                    }
                }
            }
            Divider()
            Text("Select a request to see its collection variables.")
                .font(AppFont.emptyStateBody)
                .foregroundStyle(AppColor.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, AppSpacing.medium)
                .padding(.vertical, AppSpacing.small)
        }
    }

    // MARK: - Helpers

    /// For each key, the highest-precedence scope that defines it (the scope
    /// whose value actually wins). Scopes arrive lowest-first, so walking
    /// upward lets a higher scope overwrite a lower one.
    private func overrideLabels(for scope: VariableScope, in scopes: [VariableScope]) -> [String: String] {
        guard let index = scopes.firstIndex(where: { $0.id == scope.id }) else { return [:] }
        var labels: [String: String] = [:]
        for higher in scopes.dropFirst(index + 1) {
            for variable in higher.variables where variable.isEnabled {
                let key = variable.key.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { continue }
                labels[key] = higher.kind.rawValue
            }
        }
        return labels
    }

    private func openEditor(for scope: VariableScope) {
        guard let ownerID = scope.ownerID else { return }
        switch scope.kind {
        case .workspace: store.openWorkspaceVariables(ownerID)
        case .collection: store.openCollectionVariables(ownerID)
        case .environment: store.openEnvironment(ownerID)
        }
    }

    /// The flattened resolution outcome for keys the request references:
    /// per key the variable that wins and its scope, ordered by key. Scopes
    /// arrive lowest-first, so within a scope the last enabled definition
    /// wins and across scopes the later (higher) scope does - matching
    /// `variablesForRequest`. Cyclic keys are excluded (defined, but they
    /// never expand); every row carries its winning scope as the source.
    private func resolvedEntries(
        usedKeys: Set<String>,
        resolvedVars: [String: String],
        blocked: Set<String>,
        scopes: [VariableScope]
    ) -> [ResolvedEntry] {
        var winners: [String: (variable: Variable, source: VariableScope.Kind)] = [:]
        for scope in scopes.reversed() {
            var scopeWinners: [String: Variable] = [:]
            for variable in scope.variables where variable.isEnabled {
                let key = variable.key.trimmingCharacters(in: .whitespacesAndNewlines)
                guard usedKeys.contains(key), resolvedVars[key] != nil, !blocked.contains(key) else { continue }
                scopeWinners[key] = variable
            }
            for (key, variable) in scopeWinners where winners[key] == nil {
                winners[key] = (variable, scope.kind)
            }
        }
        return
            winners
            .map { key, winner in
                ResolvedEntry(
                    key: key,
                    value: resolvedVars[key] ?? "",
                    variable: winner.variable,
                    source: winner.source
                )
            }
            .sorted { $0.key < $1.key }
    }

    private func totalVisibleRows(in scopes: [VariableScope]) -> Int {
        guard !query.isEmpty else { return 0 }
        return scopes.reduce(0) { count, scope in
            guard scope.ownerID != nil else { return count }
            return count + scope.variables.filter { variableMatchesFilter($0, query: query) }.count
        }
    }
}

/// Case-insensitive match of a variable's key or value against the filter.
private func variableMatchesFilter(_ variable: Variable, query: String) -> Bool {
    guard !query.isEmpty else { return true }
    return variable.key.localizedCaseInsensitiveContains(query)
        || variable.value.localizedCaseInsensitiveContains(query)
}

// MARK: - Scope section

/// One scope (workspace, collection, or environment): header with the scope
/// label and a row count, then its rows with inline value editing or a
/// Postman-style hint with an actionable link.
private struct ScopeSection: View {
    @Environment(AppStore.self) private var store
    let scope: VariableScope
    let query: String
    let usedKeys: Set<String>
    let overrideLabels: [String: String]
    /// Merged resolution in effect for `{{}}` highlighting in the editors.
    let resolvedVariables: [String: String]
    /// Completion candidates for the inline editors.
    let suggestions: [VariableSuggestion]?
    @Binding var revealedSecrets: Set<UUID>
    let onEdit: () -> Void
    /// Header hover state for the script-revert action: like the row
    /// actions, it stays visually hidden until hovered or focused - but
    /// focus can always land on it, so keyboard users can reach it too.
    @State private var isHeaderHovering = false
    @FocusState private var isRevertFocused: Bool

    private enum HintAction {
        /// Opens the scope's variable editor in a tab.
        case openEditor
        /// Offers a menu to pick the active environment.
        case selectEnvironment
    }

    private var isFiltering: Bool { !query.isEmpty }

    private var visibleVariables: [Variable] {
        guard isFiltering else { return scope.variables }
        return scope.variables.filter { variableMatchesFilter($0, query: query) }
    }

    /// Postman-style empty state: a sentence plus an actionable link.
    private var hint: (message: String, action: HintAction?)? {
        if scope.kind == .environment && scope.ownerID == nil {
            return ("No environment selected.", .selectEnvironment)
        }
        if scope.kind == .workspace && scope.ownerID == nil {
            return ("No active workspace.", nil)
        }
        if scope.variables.isEmpty {
            return ("No variables defined.", scope.ownerID == nil ? nil : .openEditor)
        }
        return nil
    }

    var body: some View {
        if isFiltering {
            if !visibleVariables.isEmpty {
                section
            }
        } else {
            section
        }
    }

    /// No trailing hairline: only the top summary block (Resolved /
    /// Unresolved) draws a divider, so the scope groups below it read as one
    /// continuous list headed by their own labels.
    private var section: some View {
        VStack(spacing: 0) {
            header
            if let hint {
                hintRow(hint)
            } else {
                rows
            }
        }
    }

    private var header: some View {
        HStack(spacing: AppSpacing.xSmall) {
            Image(systemName: scope.kind.systemImage)
                .font(AppFont.small)
                .foregroundStyle(AppColor.accent)
            Text(scope.kind.rawValue.uppercased())
                .font(AppFont.microHeader)
                .foregroundStyle(AppColor.textSecondary)
            Spacer(minLength: 0)
            // Revert-to-stored-values: drops the script overrides this scope
            // carries (values the send pipeline persisted from
            // pm.environment.set & co), so resolution falls back to the
            // vault files. Hover-gated like the row actions; only shown
            // when script data exists.
            if scope.hasScriptData, let ownerID = scope.ownerID {
                Button {
                    store.clearVariableOverrides(kind: scope.kind, ownerID: ownerID)
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 11, height: 11)
                }
                .buttonStyle(IconButtonStyle(inset: 0))
                .foregroundStyle(AppColor.textSecondary)
                .focused($isRevertFocused)
                .accessibilityLabel("Revert Script Values")
                .help(
                    "Revert script-set values to the stored ones"
                        + " - drop what request scripts wrote for this scope"
                )
                .opacity(isHeaderHovering || isRevertFocused ? 1 : 0)
                // An invisible button must not keep hit-testing (stray
                // clicks would wipe the scope's script values unseen).
                .allowsHitTesting(isHeaderHovering || isRevertFocused)
            }
            Text("\(isFiltering ? visibleVariables.count : scope.variables.count)")
                .font(AppFont.countBadge)
                .monospacedDigit()
                .foregroundStyle(AppColor.textSecondary)
        }
        .onHover { isHeaderHovering = $0 }
        .padding(.leading, AppSpacing.medium)
        .padding(.trailing, AppSpacing.medium)
        .padding(.top, AppSpacing.small)
        .padding(.bottom, AppSpacing.small)
    }

    private var rows: some View {
        // No hairlines between rows: the variables within a section read as
        // one compact list.
        ForEach(visibleVariables) { variable in
            let isScriptSet = scope.scriptSetKeys.contains(variable.key)
            VariableRow(
                variable: variable,
                // Disabled rows are excluded from resolution, so they never
                // earn the referenced-in-request marker.
                isUsed: variable.isEnabled && usedKeys.contains(variable.key.trimmingCharacters(in: .whitespacesAndNewlines)),
                overriddenBy: overrideLabels[variable.key.trimmingCharacters(in: .whitespacesAndNewlines)],
                isScriptSet: isScriptSet,
                // Script rows edit like any other row - the edit lands in the
                // overrides layer (the value the row shows), not the vault row
                // underneath. Only their enable/disable toggle is hidden:
                // that flag lives on the vault row.
                isEditable: true,
                resolvedVariables: resolvedVariables,
                suggestions: suggestions,
                onUpdate: { updated in
                    guard let ownerID = scope.ownerID else { return }
                    store.updateVariable(updated, kind: scope.kind, ownerID: ownerID)
                },
                onCommit: { edited in
                    guard let ownerID = scope.ownerID else { return }
                    store.persistVariableEdit(edited, kind: scope.kind, ownerID: ownerID)
                },
                onRevert: isScriptSet
                    ? {
                        guard let ownerID = scope.ownerID else { return }
                        store.removeVariableOverride(
                            kind: scope.kind, ownerID: ownerID, key: variable.key)
                    } : nil,
                revealedSecrets: $revealedSecrets
            )
        }
    }

    private func hintRow(_ hint: (message: String, action: HintAction?)) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: AppSpacing.xSmall) {
            Color.clear
                .frame(width: 5, height: 5)
            VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                Text(hint.message)
                    .font(AppFont.emptyStateBody)
                    .foregroundStyle(AppColor.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                switch hint.action {
                case .openEditor:
                    linkButton("Add Variables") { onEdit() }
                case .selectEnvironment:
                    SelectEnvironmentMenu()
                case nil:
                    EmptyView()
                }
            }
        }
        .padding(.leading, AppSpacing.large)
        .padding(.trailing, AppSpacing.medium)
        .padding(.bottom, AppSpacing.small)
    }

    private func linkButton(_ title: String, action: @escaping () -> Void) -> some View {
        LinkButton(title, font: AppFont.small.weight(.medium), action: action)
    }
}

/// Underlined link that switches the active environment, Postman's
/// "Select environment" action - opening the shared dropdown panel.
private struct SelectEnvironmentMenu: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        DropdownLinkButton(
            id: "variables.selectEnvironment",
            label: "Select Environment",
            width: 220,
            help: "Switch the active environment"
        ) {
            var rows: [DropdownRow] = [
                DropdownRow.action("No Environment", isSelected: store.activeEnvironment == nil) {
                    store.setActiveEnvironment(nil)
                }
            ]
            if !store.activeWorkspaceEnvironments.isEmpty {
                rows.append(.divider())
            }
            rows += store.activeWorkspaceEnvironments.map { env in
                DropdownRow.action(env.name, isSelected: store.activeEnvironment?.id == env.id) {
                    store.setActiveEnvironment(env.id)
                }
            }
            return rows
        }
    }
}

// MARK: - Variable row

/// One variable row: used-in-request marker, key, value (masked until
/// revealed for secrets), state badges, and hover actions. Scope sections
/// pass `isEditable` and get an inline value editor instead of static text
/// - every keystroke pushes an edited copy through `onUpdate` to the
/// owning scope (values only: names never change here, and adding or
/// deleting stays in the full editors).
private struct VariableRow: View {
    let variable: Variable
    let isUsed: Bool
    let overriddenBy: String?
    /// The row's value comes from the script overrides layer (see
    /// `VariableOverrides`): shown with a badge and read-only.
    var isScriptSet = false
    /// Value the row shows and copies - defaults to the variable's raw
    /// value; the resolved section passes the fully expanded value instead.
    /// Non-nil also makes the row read-only: resolved rows are derived.
    var displayValue: String?
    /// Optional scope icon next to the key (the resolved section marks the
    /// winning scope with the same icon its section header uses below).
    var source: VariableScope.Kind?
    /// Scope rows edit the value in place (the key is fixed); resolved
    /// rows are read-only.
    var isEditable = false
    /// Merged resolution in effect for `{{}}` highlighting in the editor.
    var resolvedVariables: [String: String] = [:]
    /// Completion candidates for the inline editors.
    var suggestions: [VariableSuggestion]?
    /// Pushes an edited copy of the variable to its owning scope (per
    /// keystroke, so the resolution preview stays live). Nil for read-only
    /// rows.
    var onUpdate: ((Variable) -> Void)?
    /// Fires when the field commits (Enter or focus loss): that one row is
    /// persisted to disk right away, leaving any editor draft in a tab
    /// untouched. Script-set rows no-op here - their edits live in the
    /// overrides layer, written per keystroke.
    var onCommit: ((Variable) -> Void)?
    /// Removes this row's script override (per-row revert): script-created
    /// variables disappear entirely, vault rows fall back to their stored
    /// values. Nil for non-script rows.
    var onRevert: (() -> Void)?
    @Binding var revealedSecrets: Set<UUID>
    @State private var isHovering = false
    /// This row's copy acknowledgement (the glyph turns into a checkmark
    /// for a moment). Row-local, like the hover state: every row owns its
    /// own copy button. ForEach identity alone is NOT enough to keep the
    /// ack on the right row - a Resolved Variables row is keyed by the
    /// placeholder string, and its displayed value can change under a
    /// stable key - so the ack is also cleared whenever the value on
    /// screen changes (see the `onChange` below). A green checkmark must
    /// never certify a value that was not the one copied.
    @State private var copyAck = CopyAcknowledgement()
    /// Per-field chrome states: the hover tier and the focused accent ring
    /// come from the field itself (AppKit first-responder), not the row.
    @State private var isValueFocused = false
    @State private var isValueHovered = false
    /// Local left-mouse-down monitor that ends the AppKit editing session
    /// when a click lands outside the field: AppKit field editors don't
    /// blur on background clicks on their own (the same hand-rolled monitor
    /// the inline name field uses; `@FocusState` cannot drive these
    /// AppKit-backed editors). Observes without consuming, so clicks into
    /// other fields still land normally.
    @State private var valueBlurMonitor: Any?
    /// Which hover action owns keyboard focus, if any. The actions stay
    /// visually hidden until hovered or focused - but unlike `disabled`,
    /// focus can always land on them, so keyboard and VoiceOver users can
    /// toggle, reveal and copy too.
    @FocusState private var focusedAction: ActionFocus?

    private enum ActionFocus: Hashable {
        case toggle, revert, reveal, copy
    }

    private var trimmedKey: String {
        variable.key.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var shownValue: String {
        displayValue ?? variable.value
    }

    private var isRevealed: Bool {
        revealedSecrets.contains(variable.id)
    }

    private var isMasked: Bool {
        variable.isSecret && !isRevealed
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: AppSpacing.xSmall) {
            Circle()
                .fill(isUsed ? AppColor.accent : Color.clear)
                .frame(width: 5, height: 5)
                .helpIf(!trimmedKey.isEmpty && isUsed, "Referenced by this request")

            VStack(alignment: .leading, spacing: AppSpacing.compact) {
                HStack(spacing: AppSpacing.xSmall) {
                    keyText
                    if !variable.isEnabled {
                        // Compact: the default pill's vertical padding makes
                        // the key line - and with it the whole row - taller
                        // than its neighbors the moment it appears.
                        Badge(text: "Disabled", isCompact: true)
                    }
                    if isScriptSet {
                        Badge(text: "Script", isCompact: true)
                            .help(
                                "Value written by a request script - stored on this Mac"
                                    + " (never in the vault files). Edit the value to adjust it;"
                                    + " the hover revert action drops it (script-created variables"
                                    + " disappear, vault rows fall back to their stored values)")
                    }
                    if let source {
                        Image(systemName: source.systemImage)
                            .font(AppFont.small)
                            .foregroundStyle(AppColor.accent)
                            .frame(width: 14, height: 14)
                            .contentShape(Rectangle())
                            .help("From \(source.rawValue)")
                    }
                }
                valueView
                if !variable.description.isEmpty {
                    Text(variable.description)
                        .font(AppFont.small)
                        .foregroundStyle(AppColor.tertiaryText)
                        .lineLimit(2)
                        .textSelection(.enabled)
                        .help(variable.description)
                }
                if let overriddenBy {
                    Badge(text: "Overridden by \(overriddenBy)")
                        .help("A higher-precedence scope defines this key, so this value is never used.")
                }
            }

            Spacer(minLength: 0)

            HStack(spacing: AppSpacing.xSmall) {
                if isEditable, !isScriptSet, let onUpdate {
                    // Script-set rows carry no toggle: the overrides layer has
                    // no enabled flag - that lives on the vault row underneath
                    // (owning editor, or the scope's revert button).
                    Button {
                        onUpdate(updating(isEnabled: !variable.isEnabled))
                        onCommit?(variable)
                    } label: {
                        hoverGlyph(variable.isEnabled ? "checkmark.square" : "square")
                    }
                    .buttonStyle(IconButtonStyle(inset: 0))
                    .foregroundStyle(AppColor.textSecondary)
                    .focused($focusedAction, equals: .toggle)
                    .accessibilityLabel(variable.isEnabled ? "Disable Variable" : "Enable Variable")
                    .help(variable.isEnabled ? "Disable Variable" : "Enable Variable")
                }
                if variable.isSecret {
                    Button {
                        if isRevealed {
                            revealedSecrets.remove(variable.id)
                        } else {
                            revealedSecrets.insert(variable.id)
                        }
                    } label: {
                        hoverGlyph(isRevealed ? "eye.slash" : "eye")
                    }
                    .buttonStyle(IconButtonStyle(inset: 0))
                    .foregroundStyle(AppColor.textSecondary)
                    .focused($focusedAction, equals: .reveal)
                    .accessibilityLabel(isRevealed ? "Hide value" : "Reveal value")
                    .help(isRevealed ? "Hide value" : "Reveal value")
                }
                if let onRevert {
                    Button {
                        onRevert()
                    } label: {
                        hoverGlyph("arrow.uturn.backward")
                    }
                    .buttonStyle(IconButtonStyle(inset: 0))
                    .foregroundStyle(AppColor.textSecondary)
                    .focused($focusedAction, equals: .revert)
                    .accessibilityLabel("Revert Script Value")
                    .help(
                        "Revert to the stored value - drop what the script"
                            + " wrote for this variable")
                }
                Button {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(shownValue, forType: .string)
                    copyAck.acknowledge()
                } label: {
                    hoverGlyph(copyAck.didCopy ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(IconButtonStyle(inset: 0))
                .foregroundStyle(copyAck.didCopy ? AppColor.success : AppColor.textSecondary)
                .focused($focusedAction, equals: .copy)
                .accessibilityLabel(copyAck.didCopy ? "Copied" : "Copy value")
                .help(copyAck.didCopy ? "Copied" : "Copy value")
            }
            .font(AppFont.small)
            .opacity(isHovering || focusedAction != nil ? 1 : 0)
            // The buttons fade with the row hover; an invisible button must
            // not keep hit-testing (stray clicks could reveal a secret or
            // overwrite the pasteboard with no visible control).
            .allowsHitTesting(isHovering || focusedAction != nil)
        }
        .padding(.leading, AppSpacing.large)
        .padding(.trailing, AppSpacing.medium)
        .padding(.vertical, AppSpacing.xSmall)
        .onHover { isHovering = $0 }
        // The acknowledgement belongs to the value that was on the pasteboard:
        // if the row starts showing something else - the scope editor is live,
        // or a different variable started winning the key - drop it rather than
        // tick over a value nobody copied.
        .onChange(of: shownValue) { _, _ in
            copyAck.clear()
        }
    }

    /// Optically uniform glyph for the row's hover actions: at one shared
    /// font size the SF Symbols still draw at different heights (the copy
    /// glyph's stacked sheets tower over the checkbox square), which reads
    /// as mismatched buttons. Every action glyph is fit into one shared
    /// square instead, centered in the icon button's glyph box.
    private func hoverGlyph(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .resizable()
            .scaledToFit()
            .frame(width: AppSize.hoverGlyphSide, height: AppSize.hoverGlyphSide)
    }

    private var keyText: some View {
        Text(trimmedKey.isEmpty ? "(blank key)" : trimmedKey)
            .font(AppFont.small)
            .fontWeight(.semibold)
            .foregroundStyle(variable.isEnabled ? AppColor.textPrimary : AppColor.tertiaryText)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
    }

    @ViewBuilder private var valueView: some View {
        if isEditable, onUpdate != nil, !isMasked {
            valueField
        } else {
            valueText
        }
    }

    /// Inline value editor with the InlineNameField language: quiet text at
    /// rest, a brighter pill on hover, and the brightest fill plus an accent
    /// hairline while focused (click to edit). One persistent editor - no
    /// view swap on state change - so caret and undo survive the transitions.
    private var valueField: some View {
        VariableHighlightEditor(
            text: Binding(
                get: { variable.value },
                set: { onUpdate?(updating(value: $0)) }
            ),
            variables: resolvedVariables,
            suggestions: suggestions,
            singleLineMinHeight: 18,
            font: .systemSubheadline,
            placeholder: "value",
            onFocusChange: { focused in
                isValueFocused = focused
                // Leaving the field is a commit too: whatever is in memory
                // lands on disk, matching Enter.
                if !focused { onCommit?(variable) }
            },
            onCommit: { commitAndExitEditing() },
            onHoverChanged: { isValueHovered = $0 }
        )
        .padding(.horizontal, AppSpacing.compact)
        .padding(.vertical, AppSpacing.xSmall)
        // Rest is clear on the gray sidebar: hover/focus lift to a brighter
        // fill (not the darker `subtleBackground` wash).
        .background(
            RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                .fill(
                    isValueFocused
                        ? AppColor.fieldFocusBackground
                        : (isValueHovered ? AppColor.fieldHoverBackground : .clear)
                )
        )
        .overlay {
            // Borderless at rest: field border on hover/focus, on the shared
            // language's hover token (same value as `BorderlessFieldChromeModifier`
            // and the InlineNameField this row imitates).
            if isValueFocused || isValueHovered {
                RoundedRectangle(cornerRadius: AppRadius.medium, style: .continuous)
                    .strokeBorder(
                        isValueFocused ? AppColor.accent : AppColor.fieldHoverBorder,
                        lineWidth: isValueFocused ? AppLine.focusedField : AppLine.field
                    )
            }
        }
        .onAppear { installValueBlurMonitor() }
        .onDisappear { removeValueBlurMonitor() }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Enter is a commit AND an exit: persist, then resign the field editor
    /// (deferred out of the key-command stack) so the accent ring drops and
    /// the row falls back to quiet text. The resign fires the blur commit,
    /// which is a no-op once saved.
    private func commitAndExitEditing() {
        onCommit?(variable)
        DispatchQueue.main.async {
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
    }

    private func installValueBlurMonitor() {
        guard valueBlurMonitor == nil else { return }
        valueBlurMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            MainActor.assumeIsolated {
                guard isValueFocused, let window = event.window else { return }
                // Spare clicks on the focused editor itself. The field editor
                // (or the text field) is an AppKit view in window space, so a
                // direct bounds test replaces the .global frame conversion that
                // made double-clicks on an already-focused value read outside.
                if let responder = window.firstResponder as? NSView, responder.window === window {
                    let point = responder.convert(event.locationInWindow, from: nil)
                    if responder.bounds.contains(point) {
                        return
                    }
                }
                window.makeFirstResponder(nil)
            }
            return event
        }
    }

    private func removeValueBlurMonitor() {
        if let valueBlurMonitor {
            NSEvent.removeMonitor(valueBlurMonitor)
            self.valueBlurMonitor = nil
        }
    }

    private var valueText: some View {
        Group {
            if isMasked {
                Text("••••••••")
            } else {
                Text(shownValue)
            }
        }
        .font(AppFont.small)
        .foregroundStyle(isDimmed ? AnyShapeStyle(AppColor.tertiaryText) : AnyShapeStyle(AppColor.textSecondary))
        .lineLimit(2)
        .truncationMode(.middle)
        .textSelection(.enabled)
    }

    /// Copy of the row's variable with one field replaced - the id and the
    /// remaining fields are preserved so the store can find the row.
    private func updating(value: String? = nil, isEnabled: Bool? = nil) -> Variable {
        var copy = variable
        if let value { copy.value = value }
        if let isEnabled { copy.isEnabled = isEnabled }
        return copy
    }

    private var isDimmed: Bool {
        !variable.isEnabled || overriddenBy != nil
    }
}

// MARK: - Resolved variables

/// One flattened resolution outcome: a key the request references, the final
/// value the wire will carry, the winning variable (its identity drives
/// secret masking and reveal), and the scope that wins - marked on every
/// resolved row with the scope's icon (hover for the name).
private struct ResolvedEntry: Identifiable {
    let key: String
    let value: String
    let variable: Variable
    let source: VariableScope.Kind

    var id: String { key }
}

/// The counterpart of the unresolved section: keys the request references
/// that do resolve, shown with the value they expand to at send time.
/// Hidden entirely when the request references nothing that resolves.
private struct ResolvedSection: View {
    let entries: [ResolvedEntry]
    /// The trailing hairline separates the summary from the scope groups
    /// below - omitted when the unresolved section follows and draws its own.
    let showsTrailingDivider: Bool
    @Binding var revealedSecrets: Set<UUID>

    var body: some View {
        VStack(spacing: 0) {
            Label("Resolved Variables", systemImage: "checkmark.circle.fill")
                .font(AppFont.microHeader)
                .foregroundStyle(AppColor.success)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, AppSpacing.medium)
                .padding(.top, AppSpacing.small)
                .help("The values these placeholders expand to at send time; secrets stay masked until revealed.")
            ForEach(entries) { entry in
                VariableRow(
                    variable: entry.variable,
                    isUsed: true,
                    overriddenBy: nil,
                    displayValue: entry.value,
                    source: entry.source,
                    revealedSecrets: $revealedSecrets
                )
            }
            if showsTrailingDivider {
                Divider()
            }
        }
        .padding(.bottom, AppSpacing.small)
    }
}

// MARK: - Unresolved variables

/// Keys the request references but no enabled variable in any scope
/// defines - they will be sent literally instead of substituted - plus
/// placeholders stuck in a variable reference cycle, which also arrive on
/// the wire unsubstituted.
private struct UnresolvedSection: View {
    let keys: [String]
    var cyclicKeys: Set<String> = []

    private var orderedKeys: [String] {
        // Cyclic entries sort with the rest; the per-row label tells them
        // apart. `keys` and `cyclicKeys` are disjoint by construction, but
        // union defensively so a key never renders twice.
        Array(Set(keys).union(cyclicKeys)).sorted()
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                Label("Unresolved Variables", systemImage: "exclamationmark.triangle.fill")
                    .font(AppFont.microHeader)
                    .foregroundStyle(AppColor.warning)
                ForEach(orderedKeys, id: \.self) { key in
                    HStack(spacing: AppSpacing.xSmall) {
                        Text(key)
                            .font(AppFont.small)
                            .fontWeight(.semibold)
                            .foregroundStyle(AppColor.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Spacer(minLength: 0)
                        if cyclicKeys.contains(key) {
                            Text("Cyclic reference")
                                .font(AppFont.small)
                                .foregroundStyle(AppColor.warning)
                        } else {
                            Text("Not defined")
                                .font(AppFont.small)
                                .foregroundStyle(AppColor.warning)
                        }
                    }
                }
            }
            .padding(.horizontal, AppSpacing.medium)
            .padding(.vertical, AppSpacing.small)
            Divider()
        }
        .padding(.bottom, AppSpacing.small)
        .help("These variables are undefined or resolve toward a reference cycle, and will be sent literally.")
    }
}
