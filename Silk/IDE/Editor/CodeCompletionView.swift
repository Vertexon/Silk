import Foundation
import Observation
import SwiftUI

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Completion controller

/// Drives Spyder-style code completion state for an editor pane:
/// instant local static completions merged with debounced live Pyodide
/// introspection, wrap-around keyboard selection, and exact-match dismissal.
@MainActor
@Observable
final class CodeCompletionController {
    private(set) var isPresented = false
    private(set) var items: [CompletionItem] = []
    private(set) var selectedIndex = 0
    private(set) var anchorRect: CGRect = .zero
    private(set) var activeContext: CompletionContext?
    private(set) var isLoadingRuntime = false
    private(set) var isCalltipExpanded = false

    /// Called by the popup UI when the user clicks/taps an item, wired by
    /// `PythonTextEditor` to apply the edit in the native text view.
    @ObservationIgnored var onAcceptItem: ((CompletionItem) -> Void)?

    @ObservationIgnored private var runtimeTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var localSnapshot: [CompletionItem] = []

    var selectedItem: CompletionItem? {
        guard isPresented, items.indices.contains(selectedIndex) else { return nil }
        return items[selectedIndex]
    }

    /// Updates completion suggestions after a text edit or manual trigger (`Ctrl+Space` / `Tab`).
    func update(
        source: String,
        utf16Offset: Int,
        line: Int,
        column: Int,
        anchorRect: CGRect,
        autoEnabled: Bool,
        isManual: Bool,
        workspaceVariables: [PythonVariable],
        runtimeProvider: ((CompletionContext, Int, Int) async -> [CompletionItem])?
    ) {
        runtimeTask?.cancel()
        runtimeTask = nil
        generation += 1
        let currentGeneration = generation

        guard let context = CompletionAnalyzer.context(in: source, atUTF16Offset: utf16Offset) else {
            dismiss()
            return
        }

        if isManual {
            // Even on manual trigger, suppress inside comments/strings.
            guard !context.isInStringOrComment else {
                dismiss()
                return
            }
        } else {
            guard autoEnabled, context.isAutomaticEligible(minimumChars: 1) else {
                dismiss()
                return
            }
        }

        let localItems = CompletionAnalyzer.localCompletions(
            in: source,
            context: context,
            workspaceVariables: workspaceVariables
        )
        localSnapshot = localItems
        activeContext = context
        self.anchorRect = anchorRect

        // Apply instant local results immediately so there is zero typing lag.
        if !localItems.isEmpty {
            applyRankedItems(localItems, prefix: context.prefix, isManual: isManual)
        } else if !isManual, case .identifier = context.trigger {
            isPresented = false
            items = []
        }

        // Schedule live Python runtime introspection (Pyodide) for rich member/
        // signature/import/kwarg completions.
        guard let runtimeProvider else {
            isLoadingRuntime = false
            if localItems.isEmpty {
                dismiss()
            }
            return
        }

        // Shorter debounce for `.` / manual triggers, Spyder-style ~180ms while typing words.
        let delayMs: Int
        if isManual {
            delayMs = 0
        } else if case .attribute = context.trigger {
            delayMs = 60
        } else if case .importModule = context.trigger {
            delayMs = 80
        } else if case .fromImport = context.trigger {
            delayMs = 80
        } else {
            delayMs = 170
        }

        isLoadingRuntime = true
        runtimeTask = Task { @MainActor [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard !Task.isCancelled else { return }

            let runtimeItems = await runtimeProvider(context, line, column)
            guard !Task.isCancelled, let self, self.generation == currentGeneration else { return }

            self.isLoadingRuntime = false
            let merged = CompletionAnalyzer.filterAndRank(
                runtimeItems + self.localSnapshot,
                prefix: context.prefix
            )
            self.applyRankedItems(merged, prefix: context.prefix, isManual: isManual)
        }
    }

    /// Updates the popup anchor without re-querying completions (e.g. during scroll).
    func updateAnchor(_ rect: CGRect) {
        guard isPresented else { return }
        anchorRect = rect
    }

    /// Moves selection up or down with Spyder-style wrap-around.
    func moveSelection(delta: Int) {
        guard isPresented, !items.isEmpty else { return }
        let count = items.count
        selectedIndex = ((selectedIndex + delta) % count + count) % count
    }

    /// Jumps selection by a visible page (clamped to ends).
    func pageSelection(delta: Int) {
        guard isPresented, !items.isEmpty else { return }
        selectedIndex = min(max(0, selectedIndex + delta), items.count - 1)
    }

    func select(index: Int) {
        guard items.indices.contains(index) else { return }
        selectedIndex = index
    }

    func acceptSelected() {
        guard let item = selectedItem else { return }
        onAcceptItem?(item)
    }

    func accept(_ item: CompletionItem) {
        onAcceptItem?(item)
    }

    func toggleCalltipExpanded() {
        isCalltipExpanded.toggle()
    }

    func dismiss() {
        runtimeTask?.cancel()
        runtimeTask = nil
        generation += 1
        isPresented = false
        isLoadingRuntime = false
        isCalltipExpanded = false
        items = []
        selectedIndex = 0
        activeContext = nil
        localSnapshot = []
    }

    /// Dismisses when the caret navigates outside the active completion prefix.
    func handleSelectionChange(utf16Range: NSRange) {
        guard isPresented, let context = activeContext else { return }
        if utf16Range.length > 0 {
            dismiss()
            return
        }
        let start = context.replacementRange.location
        let end = NSMaxRange(context.replacementRange)
        if utf16Range.location < start || utf16Range.location > end {
            dismiss()
        }
    }

    private func applyRankedItems(_ ranked: [CompletionItem], prefix: String, isManual: Bool) {
        // Spyder exact-match auto-dismiss: if there is only one match and it's
        // already typed verbatim, don't block the editor with a redundant popup.
        if !isManual, ranked.count == 1, ranked[0].insertText == prefix {
            isPresented = false
            items = []
            selectedIndex = 0
            return
        }

        guard !ranked.isEmpty else {
            isPresented = false
            items = []
            selectedIndex = 0
            return
        }

        let previousSelectedID = items.indices.contains(selectedIndex) ? items[selectedIndex].id : nil
        items = ranked
        if let previousSelectedID, let preservedIndex = ranked.firstIndex(where: { $0.id == previousSelectedID }) {
            selectedIndex = preservedIndex
        } else {
            selectedIndex = 0
        }
        isPresented = true
    }
}

// MARK: - Calltip truncation measurement

/// Measures whether a completion calltip's signature (1-line) or documentation
/// (2-line) overflows the collapsed footer width so the expand chevron is only
/// displayed when text is actually cut off.
enum CalltipTextMetrics {
    static func isTruncated(
        signature: String,
        documentation: String,
        availableWidth: CGFloat
    ) -> Bool {
        let width = max(1, availableWidth)
        if !signature.isEmpty, isSignatureTruncated(signature, availableWidth: width) {
            return true
        }
        if !documentation.isEmpty, isDocumentationTruncated(documentation, availableWidth: width) {
            return true
        }
        return false
    }

    private static func isSignatureTruncated(_ signature: String, availableWidth: CGFloat) -> Bool {
        if signature.contains("\n") { return true }
        #if canImport(UIKit)
        let font = UIFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        #elseif canImport(AppKit)
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        #else
        return signature.count > Int(availableWidth / 6.6)
        #endif

        #if canImport(UIKit) || canImport(AppKit)
        let measured = (signature as NSString).size(withAttributes: [.font: font]).width
        return ceil(measured) > availableWidth - 1
        #endif
    }

    private static func isDocumentationTruncated(_ documentation: String, availableWidth: CGFloat) -> Bool {
        #if canImport(UIKit)
        let font = UIFont.systemFont(ofSize: 10.5)
        #elseif canImport(AppKit)
        let font = NSFont.systemFont(ofSize: 10.5)
        #else
        return documentation.count > Int((availableWidth / 5.8) * 2)
        #endif

        #if canImport(UIKit) || canImport(AppKit)
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let bounds = CGSize(width: availableWidth, height: .greatestFiniteMagnitude)
        let fullHeight = (documentation as NSString)
            .boundingRect(with: bounds, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes, context: nil)
            .height
        let twoLineHeight = ("Ag\nAg" as NSString)
            .boundingRect(with: bounds, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes, context: nil)
            .height
        return fullHeight > twoLineHeight + 1
        #endif
    }
}

// MARK: - Spyder-style dropdown popup view

/// Floating code-completion dropdown anchored to the caret token start, with
/// Spyder-style kind badges, matched-letter emphasis, keyboard scroll tracking,
/// and an integrated signature/documentation calltip footer.
struct CodeCompletionPopupView: View {
    let controller: CodeCompletionController

    @State private var expandedCalltipContentHeight: CGFloat = 90

    #if os(macOS)
    private let rowHeight: CGFloat = 26
    private let popupWidth: CGFloat = 330
    #else
    private let rowHeight: CGFloat = 32
    private let popupWidth: CGFloat = 310
    #endif

    private let maxVisibleRows = 8

    var body: some View {
        GeometryReader { proxy in
            if controller.isPresented, !controller.items.isEmpty {
                let effectiveWidth = min(popupWidth, max(220, proxy.size.width - 16))
                let visibleRows = min(controller.items.count, maxVisibleRows)
                let baseListHeight = CGFloat(visibleRows) * rowHeight + 8
                let hasCalltip = controller.selectedItem?.hasCalltip == true
                let isCalltipTruncated = controller.selectedItem.map {
                    CalltipTextMetrics.isTruncated(
                        signature: $0.signature,
                        documentation: $0.documentation,
                        availableWidth: max(80, effectiveWidth - 20)
                    )
                } ?? false
                let isCalltipExpanded = hasCalltip && isCalltipTruncated && controller.isCalltipExpanded
                let listHeight = isCalltipExpanded
                    ? min(baseListHeight, max(rowHeight * 3 + 8, proxy.size.height * 0.48))
                    : baseListHeight
                let maxExpandedHeight = max(84, min(210, proxy.size.height - listHeight - 36))
                let calltipHeight: CGFloat = {
                    guard hasCalltip else { return 0 }
                    if isCalltipExpanded {
                        return min(max(expandedCalltipContentHeight, 28), maxExpandedHeight) + 16
                    }
                    return 58
                }()
                let totalHeight = listHeight + calltipHeight
                let origin = popupOrigin(
                    anchor: controller.anchorRect,
                    popupSize: CGSize(width: effectiveWidth, height: totalHeight),
                    containerSize: proxy.size
                )

                popupCard(
                    width: effectiveWidth,
                    listHeight: listHeight,
                    maxExpandedHeight: maxExpandedHeight,
                    isCalltipTruncated: isCalltipTruncated,
                    isCalltipExpanded: isCalltipExpanded
                )
                .offset(x: origin.x, y: origin.y)
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .topLeading)))
            }
        }
        .allowsHitTesting(controller.isPresented && !controller.items.isEmpty)
        .animation(.easeOut(duration: 0.10), value: controller.isPresented)
        .animation(.easeOut(duration: 0.14), value: controller.isCalltipExpanded)
    }

    private func popupCard(
        width: CGFloat,
        listHeight: CGFloat,
        maxExpandedHeight: CGFloat,
        isCalltipTruncated: Bool,
        isCalltipExpanded: Bool
    ) -> some View {
        let prefix = controller.activeContext?.prefix ?? ""

        return VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { scrollProxy in
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(controller.items.enumerated()), id: \.element.id) { index, item in
                            CompletionRowView(
                                item: item,
                                prefix: prefix,
                                isSelected: index == controller.selectedIndex,
                                rowHeight: rowHeight
                            )
                            .id(item.id)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                controller.accept(item)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 4)
                }
                .scrollIndicators(.automatic)
                .frame(height: listHeight)
                .onChange(of: controller.selectedIndex) { _, newIndex in
                    if controller.items.indices.contains(newIndex) {
                        scrollProxy.scrollTo(controller.items[newIndex].id, anchor: .center)
                    }
                }
            }

            if let selected = controller.selectedItem, selected.hasCalltip {
                IDEHairline()
                calltipFooter(
                    for: selected,
                    maxExpandedHeight: maxExpandedHeight,
                    isTruncated: isCalltipTruncated,
                    isExpanded: isCalltipExpanded
                )
            }
        }
        .frame(width: width)
        .background(IDEPalette.header.opacity(0.98), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.45), radius: 14, x: 0, y: 8)
    }

    private func calltipFooter(
        for item: CompletionItem,
        maxExpandedHeight: CGFloat,
        isTruncated: Bool,
        isExpanded: Bool
    ) -> some View {
        HStack(alignment: .top, spacing: 6) {
            if isExpanded {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 5) {
                        if !item.signature.isEmpty {
                            Text(item.signature)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(IDEPalette.accent)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !item.documentation.isEmpty {
                            Text(item.documentation)
                                .font(.system(size: 10.5))
                                .foregroundStyle(IDEPalette.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { geo in
                        geo.size.height
                    } action: { newHeight in
                        if abs(expandedCalltipContentHeight - newHeight) > 0.5 {
                            expandedCalltipContentHeight = newHeight
                        }
                    }
                }
                .scrollIndicators(.automatic)
                .frame(height: min(max(expandedCalltipContentHeight, 28), maxExpandedHeight))
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    if !item.signature.isEmpty {
                        Text(item.signature)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(IDEPalette.accent)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if !item.documentation.isEmpty {
                        Text(item.documentation)
                            .font(.system(size: 10.5))
                            .foregroundStyle(IDEPalette.secondaryText)
                            .lineLimit(2)
                            .truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard isTruncated else { return }
                    controller.toggleCalltipExpanded()
                }
            }

            if isTruncated {
                calltipExpandButton(isExpanded: isExpanded)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(IDEPalette.panel.opacity(0.92))
        .clipShape(
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 10,
                bottomTrailingRadius: 10,
                topTrailingRadius: 0,
                style: .continuous
            )
        )
    }

    private func calltipExpandButton(isExpanded: Bool) -> some View {
        Button {
            controller.toggleCalltipExpanded()
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(isExpanded ? IDEPalette.accent : IDEPalette.secondaryText)
                .rotationEffect(.degrees(isExpanded ? 180 : 0))
                .frame(width: 20, height: 20)
                .background(
                    Color.white.opacity(isExpanded ? 0.12 : 0.06),
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .help(isExpanded ? "Collapse parameters" : "Show all parameters")
        .accessibilityLabel(isExpanded ? "Collapse parameters" : "Show all parameters")
    }

    /// Positions the popup aligned with the token start directly below the caret,
    /// flipping above the caret when near the bottom edge and clamping horizontally.
    private func popupOrigin(
        anchor: CGRect,
        popupSize: CGSize,
        containerSize: CGSize
    ) -> CGPoint {
        let padding: CGFloat = 8
        let gap: CGFloat = 4
        // Align label text directly under the token start (offset for leading badge).
        let desiredX = anchor.minX - 28
        let maxX = max(padding, containerSize.width - popupSize.width - padding)
        let x = min(max(padding, desiredX), maxX)

        let belowY = anchor.maxY + gap
        let fitsBelow = (belowY + popupSize.height + padding) <= containerSize.height
        let aboveY = anchor.minY - popupSize.height - gap
        let fitsAbove = aboveY >= padding

        let y: CGFloat
        if fitsBelow {
            y = belowY
        } else if fitsAbove {
            y = aboveY
        } else {
            // Pick whichever side has more room and clamp inside container.
            let spaceBelow = containerSize.height - anchor.maxY
            let spaceAbove = anchor.minY
            if spaceBelow >= spaceAbove {
                y = min(belowY, max(padding, containerSize.height - popupSize.height - padding))
            } else {
                y = max(padding, aboveY)
            }
        }

        return CGPoint(x: x, y: y)
    }
}

// MARK: - Row view

private struct CompletionRowView: View {
    let item: CompletionItem
    let prefix: String
    let isSelected: Bool
    let rowHeight: CGFloat

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Text(item.kind.badgeLetter)
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundStyle(item.kind.tintColor)
                .frame(width: 19, height: 19)
                .background(item.kind.tintColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 5, style: .continuous))

            Text(highlightedLabel)
                .font(.system(size: 12.5, weight: .regular, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 6)

            Text(item.detail)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(isSelected ? IDEPalette.text.opacity(0.78) : IDEPalette.secondaryText.opacity(0.85))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 7)
        .frame(height: rowHeight)
        .background(rowBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .onHover { hovering in
            isHovered = hovering
        }
    }

    private var rowBackground: Color {
        if isSelected {
            return IDEPalette.accent.opacity(0.22)
        }
        if isHovered {
            return Color.white.opacity(0.06)
        }
        return .clear
    }

    private var highlightedLabel: AttributedString {
        var result = AttributedString(item.label)
        result.foregroundColor = isSelected ? IDEPalette.text : IDEPalette.text.opacity(0.92)

        let matched = CompletionAnalyzer.matchedCharacterIndices(in: item.label, prefix: prefix)
        guard !matched.isEmpty else { return result }

        for (index, charIndex) in result.characters.indices.enumerated() where matched.contains(index) {
            let next = result.characters.index(after: charIndex)
            result[charIndex..<next].foregroundColor = IDEPalette.accent
            result[charIndex..<next].inlinePresentationIntent = .stronglyEmphasized
        }
        return result
    }
}
